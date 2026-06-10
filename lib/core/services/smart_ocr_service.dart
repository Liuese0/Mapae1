import 'dart:io';
import 'package:flutter/foundation.dart';
import 'azure_ocr_service.dart';
import 'gemini_ocr_service.dart';
import 'ocr_service.dart';

/// Multi-stage OCR pipeline:
/// 1. Azure DI Read → high-accuracy text extraction (Korean supported)
/// 2. Gemini Vision → semantic interpretation with image + reference text
/// 3. OCR.space → fallback on failure
///
/// The image is compressed once up front and the same bytes are sent to
/// both Azure and Gemini, keeping network payloads small on both calls.
class SmartOcrService {
  final GeminiOcrService _gemini;
  final OcrService _fallback;
  final AzureOcrService _azure;

  SmartOcrService(this._gemini, this._fallback, this._azure);

  /// Scan a business card image using the multi-stage pipeline.
  Future<OcrResult> scanBusinessCard(File imageFile, {String language = 'kor', List<String>? templateFieldNames}) async {
    final sw = Stopwatch()..start();
    try {
      // Step 0: Compress once — shared by Azure and Gemini
      final imageBytes = await _gemini.prepareImageBytes(imageFile);
      debugPrint('[SmartOCR] Image prep: ${sw.elapsedMilliseconds}ms, ${imageBytes.length} bytes');

      // Step 1: Extract text using Azure DI Read (Korean supported, ~1-3s)
      String? referenceText;
      try {
        referenceText = await _azure.extractTextFromBytes(imageBytes);
        debugPrint('[SmartOCR] Azure DI done at ${sw.elapsedMilliseconds}ms: '
            '${referenceText != null ? "${referenceText.length} chars" : "null"}');
      } catch (e) {
        debugPrint('[SmartOCR] Azure DI error: $e');
      }

      // Step 2: Send image + Azure text to Gemini for field structuring
      final result = await _gemini
          .scanBusinessCardBytes(imageBytes, referenceText: referenceText, templateFieldNames: templateFieldNames)
          .timeout(const Duration(seconds: 20));
      debugPrint('[SmartOCR] Gemini done at ${sw.elapsedMilliseconds}ms: '
          'name=${result.name}, company=${result.company}, phone=${result.phone}');
      return result;
    } catch (e) {
      debugPrint('[SmartOCR] Gemini failed: $e');
      debugPrint('[SmartOCR] Falling back to OCR.space at ${sw.elapsedMilliseconds}ms...');
      return _fallback.scanBusinessCard(imageFile, language: language);
    }
  }
}
