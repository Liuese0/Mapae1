import 'dart:io';
import 'package:flutter/foundation.dart';
import 'azure_ocr_service.dart';
import 'gemini_ocr_service.dart';
import 'mlkit_ocr_service.dart';
import 'ocr_service.dart';

/// 다중 엔진 OCR 파이프라인 (병렬 + 필드 머지).
///
/// 호출자는 이미 OCR-최적화된(File) 이미지를 넘겨야 한다 — 본 서비스는
/// 전처리를 수행하지 않는다. 이미지 전처리는
/// `ImageProcessingService.enhanceForOcr` 호출자 측 책임.
///
/// 흐름:
///   1. ML Kit (on-device) / Azure DI Read / Gemini Vision 을 동시에 호출.
///   2. ML Kit 결과가 가장 빠르게 (보통 < 1s) 도착 → onPreliminary 콜백으로
///      UI 를 미리 채운다 (phone/email 정도는 정규식으로 곧바로 사용 가능).
///   3. 세 엔진 모두 끝나면 필드별 우선순위로 머지 (Gemini > Azure 정규식 > ML Kit 정규식).
///   4. 모두 실패하면 OCR.space 폴백.
class SmartOcrService {
  final GeminiOcrService _gemini;
  final OcrService _fallback;
  final AzureOcrService _azure;
  final MlkitOcrService _mlkit;

  SmartOcrService(this._gemini, this._fallback, this._azure, this._mlkit);

  /// 명함 이미지에서 필드 추출. [imageFile] 은 OCR-친화 전처리 완료 상태여야 함.
  /// [onPreliminary] 가 주어지면 ML Kit 1차 결과를 즉시 전달한다.
  Future<OcrResult> scanBusinessCard(
    File imageFile, {
    String language = 'kor',
    List<String>? templateFieldNames,
    void Function(OcrResult preliminary)? onPreliminary,
  }) async {
    final sw = Stopwatch()..start();

    // ─── 병렬 실행 ───────────────────────────────────────────
    // 각 엔진의 실패/타임아웃은 null 로 흡수해 머지 단계로 전달.

    final mlkitFuture = _mlkit
        .extractText(imageFile)
        .timeout(const Duration(seconds: 6), onTimeout: () {
      debugPrint('[SmartOCR] ML Kit timed out');
      return null;
    }).then((text) {
      debugPrint('[SmartOCR] ML Kit done in ${sw.elapsedMilliseconds}ms '
          '(${text?.length ?? 0} chars)');

      // 1차 결과를 UI 에 빠르게 노출 — 정규식으로 phone/email 추출.
      if (text != null && text.isNotEmpty && onPreliminary != null) {
        try {
          final preliminary = _parseTextWithRegex(text);
          if (preliminary != null) onPreliminary(preliminary);
        } catch (e) {
          debugPrint('[SmartOCR] preliminary parse failed: $e');
        }
      }
      return text;
    }).catchError((e) {
      debugPrint('[SmartOCR] ML Kit error: $e');
      return null;
    });

    final azureFuture = _azure
        .extractText(imageFile)
        .timeout(const Duration(seconds: 10), onTimeout: () {
      debugPrint('[SmartOCR] Azure timed out');
      return null;
    }).then((text) {
      debugPrint('[SmartOCR] Azure done in ${sw.elapsedMilliseconds}ms '
          '(${text?.length ?? 0} chars)');
      return text;
    }).catchError((e) {
      debugPrint('[SmartOCR] Azure error: $e');
      return null;
    });

    final geminiFuture = _gemini
        .scanBusinessCard(imageFile, templateFieldNames: templateFieldNames)
        .timeout(const Duration(seconds: 14))
        .then((result) {
      debugPrint('[SmartOCR] Gemini done in ${sw.elapsedMilliseconds}ms '
          '(name=${result.name})');
      return result;
    }).catchError((e) {
      debugPrint('[SmartOCR] Gemini error: $e');
      return null;
    });

    final results = await Future.wait([mlkitFuture, azureFuture, geminiFuture]);
    final mlkitText = results[0] as String?;
    final azureText = results[1] as String?;
    final geminiResult = results[2] as OcrResult?;

    debugPrint('[SmartOCR] all engines done in ${sw.elapsedMilliseconds}ms');

    // ─── 필드 머지 ───────────────────────────────────────────
    // Gemini 가 있으면 그것을 베이스로 사용하고, 빠진 필드만 Azure/ML Kit
    // 정규식 결과로 보강한다. Gemini 가 없으면 Azure/ML Kit 텍스트만으로 폴백.

    if (geminiResult != null) {
      return _mergeWithGemini(geminiResult, azureText, mlkitText);
    }

    // Gemini 실패 → Azure 텍스트로 (OcrService 의 정규식 파서 재사용)
    final fallbackText = azureText ?? mlkitText;
    if (fallbackText != null && fallbackText.isNotEmpty) {
      final parsed = _parseTextWithRegex(fallbackText);
      if (parsed != null) return parsed;
    }

    // 모두 실패 → 마지막 폴백 (OCR.space 가 원본 이미지로 처음부터 시도)
    debugPrint('[SmartOCR] all engines failed, falling back to OCR.space');
    return _fallback.scanBusinessCard(imageFile, language: language);
  }

  /// Gemini 결과를 베이스로, 빠진 필드만 Azure/ML Kit 정규식 추출 결과로 채운다.
  OcrResult _mergeWithGemini(
    OcrResult gemini,
    String? azureText,
    String? mlkitText,
  ) {
    // Gemini 에 phone/email/website 가 빠졌으면 raw text 에서 정규식으로 추출.
    final sources = [azureText, mlkitText].whereType<String>().toList();
    if (sources.isEmpty) return gemini;

    String? email = gemini.email;
    String? phone = gemini.phone;
    String? mobile = gemini.mobile;
    String? fax = gemini.fax;
    String? website = gemini.website;

    for (final src in sources) {
      email ??= _firstMatch(_emailRegex, src);
      website ??= _firstMatch(_websiteRegex, src);

      if (phone == null || mobile == null || fax == null) {
        for (final n in _extractPhonesFromText(src)) {
          final type = _phoneType(n);
          if (type == 'mobile' && mobile == null) {
            mobile = n;
          } else if (type == 'fax' && fax == null) {
            fax = n;
          } else if (type == 'phone' && phone == null) {
            phone = n;
          }
        }
      }
    }

    return OcrResult(
      name: gemini.name,
      company: gemini.company,
      position: gemini.position,
      department: gemini.department,
      email: email,
      phone: phone,
      mobile: mobile,
      fax: fax,
      address: gemini.address,
      website: website,
      instagram: gemini.instagram,
      rawText: gemini.rawText,
      confidence: gemini.confidence,
      extraFields: gemini.extraFields,
    );
  }

  /// Azure/ML Kit raw text 만으로 OcrResult 생성 (Gemini 폴백 경로).
  /// 이름/회사 휴리스틱은 약하지만 phone/email/website 는 충분히 정확.
  OcrResult? _parseTextWithRegex(String text) {
    if (text.trim().isEmpty) return null;

    final email = _firstMatch(_emailRegex, text);
    final website = _firstMatch(_websiteRegex, text);

    String? phone, mobile, fax;
    for (final n in _extractPhonesFromText(text)) {
      final type = _phoneType(n);
      if (type == 'mobile') {
        mobile ??= n;
      } else if (type == 'fax') {
        fax ??= n;
      } else {
        phone ??= n;
      }
    }

    if (email == null && phone == null && mobile == null && website == null) {
      return null;
    }

    return OcrResult(
      email: email,
      phone: phone,
      mobile: mobile,
      fax: fax,
      website: website,
      rawText: text,
      confidence: 0.5,
    );
  }

  // ─── 정규식 / 휴리스틱 헬퍼 (간소화 버전) ─────────────────────

  static final _emailRegex = RegExp(r'[\w.+-]+@[\w-]+\.[\w.-]+');

  static final _websiteRegex = RegExp(
    r'(https?://)?(www\.)?[\w-]+\.(com|net|org|co\.kr|kr|io|ai|app|dev)(/[\w./?=&%-]*)?',
    caseSensitive: false,
  );

  static final _phoneRegex = RegExp(r'(?:\+?\d{1,3}[-.\s]?)?\(?\d{2,4}\)?[-.\s]?\d{3,4}[-.\s]?\d{4}');

  static String? _firstMatch(RegExp re, String text) {
    final m = re.firstMatch(text);
    return m?.group(0)?.trim();
  }

  /// 텍스트에서 전화번호 후보를 추출하고 normalize (digits + leading +).
  static List<String> _extractPhonesFromText(String text) {
    final matches = _phoneRegex.allMatches(text);
    final out = <String>[];
    for (final m in matches) {
      final raw = m.group(0)!;
      final hasPlus = raw.startsWith('+');
      final digits = raw.replaceAll(RegExp(r'[^\d]'), '');
      // 너무 짧거나 너무 긴 번호는 false positive (제품 코드 등)
      if (digits.length < 8 || digits.length > 13) continue;
      out.add(hasPlus ? '+$digits' : digits);
    }
    return out;
  }

  /// 전화번호 타입 판정 (한국 기준).
  static String _phoneType(String number) {
    final n = number.replaceAll('+', '');
    if (RegExp(r'^01[016789]').hasMatch(n)) return 'mobile';
    if (RegExp(r'^050[456]').hasMatch(n)) return 'fax';
    if (RegExp(r'^0[2-6]\d').hasMatch(n)) return 'phone';
    return 'phone';
  }
}
