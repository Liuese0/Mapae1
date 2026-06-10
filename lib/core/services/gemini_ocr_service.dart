import 'dart:convert';
import 'dart:io';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_image_compress/flutter_image_compress.dart';
import 'package:path_provider/path_provider.dart';
import '../constants/app_constants.dart';
import 'ocr_service.dart';

/// Business card OCR using the Gemini Vision REST API.
/// Sends card image + optional Azure DI reference text
/// to Gemini for text extraction and field parsing.
///
/// Calls REST directly (instead of the deprecated google_generative_ai
/// package) so we can disable thinking (thinkingBudget: 0) and request
/// JSON output — both significantly reduce latency and parse failures.
class GeminiOcrService {
  static const _model = 'gemini-2.5-flash';
  static const _endpoint =
      'https://generativelanguage.googleapis.com/v1beta/models/$_model:generateContent';

  final Dio _dio = Dio(BaseOptions(
    connectTimeout: const Duration(seconds: 5),
    sendTimeout: const Duration(seconds: 15),
    receiveTimeout: const Duration(seconds: 20),
  ));

  static const _basePrompt = '''
You are a world-class business card information extractor with 99.9% accuracy. Given an image of a business card, extract ALL contact information into structured JSON.

RULES:
1. Read ALL text on the card carefully, character by character. Cards contain Korean and/or English text ONLY. Do NOT attempt to read Chinese characters — any Chinese-like glyphs on Korean business cards are decorative or stylized Korean.
2. Use visual cues: person's name is usually the LARGEST text. Company name/logo is often at top or bottom. Contact details cluster together in smaller text.
3. Phone numbers: output only digits with leading + if present. Korean mobile = 010-xxxx-xxxx, Seoul office = 02-xxxx-xxxx.
4. Distinguish phone types by labels (T/Tel/전화→phone, M/Mobile/휴대폰→mobile, F/Fax/팩스→fax). Unlabeled 010 numbers are mobile.
5. Addresses: combine all parts into one string, preserve original language.
6. Websites: include full URL. Prepend "https://" if missing.
7. Omit fields not found on the card (do not include null or empty string).
8. If both Korean and English names exist, use Korean for "name".
9. In numeric contexts, interpret ambiguous characters as digits (O→0, l/I→1).
10. Split combined fields: if name and position appear together (e.g. "홍길동 부장"), separate them.
11. When reference OCR text is provided below, cross-check your readings against it. The reference text is machine-extracted and may contain errors, but use it to verify ambiguous characters — especially digits in phone numbers, email addresses, and Korean names.
12. For blurry or low-contrast text, zoom in mentally on each character. Double-check every digit in phone numbers and every character in email addresses.
13. Pay special attention to commonly confused characters: 0/O, 1/l/I, rn/m, cl/d, 가/카, 나/다.
14. IGNORE all icons, logos, decorative graphics, and small symbols (e.g. social media icons, QR codes, design elements). Only extract actual readable TEXT — do not guess text from icons or images.

OUTPUT: Return ONLY valid JSON, no markdown fencing, no explanation.
Fields: name, company, position, department, email, phone, mobile, fax, address, website, instagram

EXAMPLE:
Card: "삼성전자" top, "김민수" large, "수석연구원 AI연구소", T.02-1234-5678, M.010-9876-5432, minsu.kim@samsung.com, 서울시 강남구 삼성로 123
→ {"name":"김민수","company":"삼성전자","position":"수석연구원","department":"AI연구소","phone":"0212345678","mobile":"01098765432","email":"minsu.kim@samsung.com","address":"서울시 강남구 삼성로 123"}
''';

  /// Build prompt with optional reference text from Azure DI
  /// and optional template custom field names.
  String _buildPrompt(String? referenceText, {List<String>? templateFieldNames}) {
    final buf = StringBuffer(_basePrompt);

    if (templateFieldNames != null && templateFieldNames.isNotEmpty) {
      buf.writeln();
      buf.writeln('ADDITIONAL CUSTOM FIELDS to extract (if visible on the card): ${templateFieldNames.join(', ')}');
      buf.writeln('Include these in the JSON output using their original field names as keys. If a field is not found on the card, omit it.');
    }

    if (referenceText != null && referenceText.trim().length >= 10) {
      buf.writeln();
      buf.writeln('REFERENCE OCR TEXT (from on-device recognition — use to cross-verify your readings):');
      buf.writeln('"""');
      buf.writeln(referenceText.trim());
      buf.writeln('"""');
    }

    return buf.toString();
  }

  /// Downscale/compress the card image for OCR upload.
  /// 1600px / quality 85 keeps card text fully readable while cutting
  /// multi-MB camera output to a few hundred KB — the same bytes are
  /// shared by Azure DI and Gemini, so this directly cuts upload time.
  Future<Uint8List> prepareImageBytes(File imageFile) async {
    final fileSize = await imageFile.length();
    if (fileSize <= 300 * 1024) return imageFile.readAsBytes();

    try {
      final tempDir = await getTemporaryDirectory();
      final targetPath =
          '${tempDir.path}/ocr_${DateTime.now().millisecondsSinceEpoch}.jpg';

      final result = await FlutterImageCompress.compressAndGetFile(
        imageFile.absolute.path,
        targetPath,
        quality: 85,
        minWidth: 1600,
        minHeight: 1600,
      );
      if (result != null) {
        return File(result.path).readAsBytes();
      }
    } catch (e) {
      debugPrint('[GeminiOCR] Compression failed, using original: $e');
    }

    return imageFile.readAsBytes(); // fallback to original
  }

  /// Max retry attempts for rate-limited (429) requests.
  static const _maxRetries = 3;

  /// Scan a business card image using Gemini Vision.
  /// [referenceText] is optional reference OCR text for cross-verification.
  Future<OcrResult> scanBusinessCard(File imageFile, {String? referenceText, List<String>? templateFieldNames}) async {
    final imageBytes = await prepareImageBytes(imageFile);
    return scanBusinessCardBytes(
      imageBytes,
      referenceText: referenceText,
      templateFieldNames: templateFieldNames,
    );
  }

  /// Scan pre-compressed image bytes using Gemini Vision.
  Future<OcrResult> scanBusinessCardBytes(Uint8List imageBytes, {String? referenceText, List<String>? templateFieldNames}) async {
    if (AppConstants.geminiApiKey.isEmpty) {
      throw Exception('Gemini API key not configured');
    }

    final prompt = _buildPrompt(referenceText, templateFieldNames: templateFieldNames);

    // Retry with exponential backoff on 429 (rate limit)
    for (var attempt = 0; attempt < _maxRetries; attempt++) {
      try {
        final text = await _generateContent(prompt, imageBytes);
        return _parseResponse(text, templateFieldNames: templateFieldNames);
      } catch (e) {
        if (!_isRateLimited(e) || attempt == _maxRetries - 1) rethrow;
        // Exponential backoff: 2s, 4s
        await Future.delayed(Duration(seconds: 2 << attempt));
      }
    }

    throw Exception('Gemini request failed after $_maxRetries retries');
  }

  /// Call the Gemini generateContent REST endpoint and return response text.
  Future<String> _generateContent(String prompt, Uint8List imageBytes) async {
    final response = await _dio.post(
      _endpoint,
      options: Options(headers: {
        'x-goog-api-key': AppConstants.geminiApiKey,
        'Content-Type': 'application/json',
      }),
      data: {
        'contents': [
          {
            'parts': [
              {'text': prompt},
              {
                'inline_data': {
                  'mime_type': 'image/jpeg',
                  'data': base64Encode(imageBytes),
                }
              },
            ],
          },
        ],
        'generationConfig': {
          'temperature': 0.1,
          'maxOutputTokens': 2048,
          'responseMimeType': 'application/json',
          // Disable thinking — dynamic thinking adds seconds of latency
          // and is unnecessary for structured extraction.
          'thinkingConfig': {'thinkingBudget': 0},
        },
      },
    );

    final data = response.data as Map<String, dynamic>;

    final blockReason =
        (data['promptFeedback'] as Map?)?['blockReason'] as String?;
    if (blockReason != null) {
      throw Exception('Gemini blocked request: $blockReason');
    }

    final candidates = data['candidates'] as List?;
    if (candidates == null || candidates.isEmpty) {
      throw Exception('Gemini returned no candidates');
    }

    final candidate = candidates.first as Map<String, dynamic>;
    final finishReason = candidate['finishReason'] as String?;
    final parts = (candidate['content'] as Map?)?['parts'] as List?;
    final text = parts
            ?.map((p) => (p as Map)['text'] as String? ?? '')
            .join() ??
        '';

    if (text.trim().isEmpty) {
      throw Exception('Gemini returned empty response (finishReason=$finishReason)');
    }
    if (finishReason == 'MAX_TOKENS') {
      throw Exception('Gemini response truncated (MAX_TOKENS)');
    }

    return text;
  }

  /// Whether the error is a rate-limit (429 / RESOURCE_EXHAUSTED) worth retrying.
  bool _isRateLimited(Object e) {
    if (e is! DioException) return false;
    if (e.response?.statusCode == 429) return true;
    final body = e.response?.data;
    if (body is Map) {
      final status = (body['error'] as Map?)?['status'];
      if (status == 'RESOURCE_EXHAUSTED') return true;
    }
    return false;
  }

  /// Parse JSON response from Gemini into OcrResult.
  OcrResult _parseResponse(String responseText, {List<String>? templateFieldNames}) {
    // Strip markdown code fences if present
    var jsonStr = responseText.trim();
    if (jsonStr.startsWith('```')) {
      jsonStr = jsonStr.replaceAll(RegExp(r'^```\w*\n?'), '').replaceAll(RegExp(r'\n?```$'), '');
    }

    // Try direct JSON parse first
    Map<String, dynamic>? parsed;
    try {
      parsed = jsonDecode(jsonStr) as Map<String, dynamic>;
    } catch (_) {
      // Try extracting JSON object from response
      final match = RegExp(r'\{[\s\S]*\}').firstMatch(jsonStr);
      if (match != null) {
        try {
          parsed = jsonDecode(match.group(0)!) as Map<String, dynamic>;
        } catch (_) {
          throw Exception('Failed to parse Gemini response as JSON');
        }
      }
    }

    if (parsed == null) {
      throw Exception('No valid JSON in Gemini response');
    }

    String? getString(String key) {
      final v = parsed![key];
      if (v == null) return null;
      final s = v.toString().trim();
      return s.isEmpty ? null : s;
    }

    // Clean phone numbers: keep only digits and leading +
    String? cleanPhone(String? raw) {
      if (raw == null) return null;
      final trimmed = raw.trim();
      if (trimmed.isEmpty) return null;
      final prefix = trimmed.startsWith('+') ? '+' : '';
      final digits = trimmed.replaceAll(RegExp(r'[^\d]'), '');
      return digits.isEmpty ? null : '$prefix$digits';
    }

    // Collect extra template fields
    final extraFields = <String, String>{};
    if (templateFieldNames != null) {
      for (final fieldName in templateFieldNames) {
        final value = getString(fieldName);
        if (value != null) {
          extraFields[fieldName] = value;
        }
      }
    }

    return OcrResult(
      name: getString('name'),
      company: getString('company'),
      position: getString('position'),
      department: getString('department'),
      email: getString('email'),
      phone: cleanPhone(getString('phone')),
      mobile: cleanPhone(getString('mobile')),
      fax: cleanPhone(getString('fax')),
      address: getString('address'),
      website: getString('website'),
      instagram: getString('instagram'),
      rawText: responseText,
      confidence: 0.95,
      extraFields: extraFields,
    );
  }
}
