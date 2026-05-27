import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:google_mlkit_text_recognition/google_mlkit_text_recognition.dart';

/// On-device text recognition via Google ML Kit.
/// 한국어 명함은 `TextRecognitionScript.korean` 인식기로 처리하고,
/// 결과가 비어 있으면 라틴(영문/숫자) 인식기로 한 번 더 시도해 합친다.
///
/// 평균 응답 시간: 400–800ms (기기 성능에 따라). 네트워크 불필요.
/// 클라우드 OCR(Azure/Gemini)이 끝나기 전 1차 결과를 UI 에 노출하기 위한 빠른 경로.
class MlkitOcrService {
  TextRecognizer? _korean;
  TextRecognizer? _latin;

  TextRecognizer get _koreanRecognizer =>
      _korean ??= TextRecognizer(script: TextRecognitionScript.korean);

  TextRecognizer get _latinRecognizer =>
      _latin ??= TextRecognizer(script: TextRecognitionScript.latin);

  /// 명함 이미지에서 raw 텍스트만 추출한다. 실패 시 null.
  Future<String?> extractText(File imageFile) async {
    try {
      final input = InputImage.fromFile(imageFile);

      final koreanResult = await _koreanRecognizer.processImage(input);
      final koreanText = koreanResult.text.trim();

      // 한국어 인식기가 라틴 글자도 어느 정도 잡지만, 디지트/이메일 정확도가 떨어질 수 있어
      // 라틴 인식기를 보조로 한 번 더 돌려 합친다.
      String latinText = '';
      try {
        final latinResult = await _latinRecognizer.processImage(input);
        latinText = latinResult.text.trim();
      } catch (e) {
        debugPrint('[MLKit] latin recognizer failed: $e');
      }

      final combined = _mergeUnique(koreanText, latinText);
      return combined.isEmpty ? null : combined;
    } catch (e) {
      debugPrint('[MLKit] extractText failed: $e');
      return null;
    }
  }

  /// 두 OCR 텍스트를 line 단위로 합치되 중복 라인은 제거.
  String _mergeUnique(String a, String b) {
    final seen = <String>{};
    final out = <String>[];
    for (final src in [a, b]) {
      for (final line in src.split('\n')) {
        final t = line.trim();
        if (t.isEmpty) continue;
        if (seen.add(t)) out.add(t);
      }
    }
    return out.join('\n');
  }

  Future<void> dispose() async {
    await _korean?.close();
    await _latin?.close();
    _korean = null;
    _latin = null;
  }
}
