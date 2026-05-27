import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'package:flutter/foundation.dart';
import 'package:image/image.dart' as img;
import 'package:opencv_dart/opencv_dart.dart' as cv;
import 'package:path_provider/path_provider.dart';

/// 이미지 품질 평가 결과 — 캡처 직후 OCR 전 의사 결정에 사용한다.
class ImageQuality {
  /// Laplacian variance. 값이 클수록 선명하다. 명함 기준 약 60 이상이면 OK.
  final double blurScore;

  /// 평균 luminance (0–255). 너무 어두우면 OCR 정확도 급락.
  final double brightness;

  /// luminance 표준편차. 너무 작으면 컨트라스트 부족(저조도/뿌연 사진).
  final double contrast;

  const ImageQuality({
    required this.blurScore,
    required this.brightness,
    required this.contrast,
  });

  /// 명함 OCR 에 충분한 품질인지 보수적으로 판정.
  /// (사용자가 결정할 수 있도록 임계치는 외부에서 override 가능.)
  bool isAcceptable({
    double minBlur = 60.0,
    double minBrightness = 40.0,
    double maxBrightness = 240.0,
    double minContrast = 25.0,
  }) {
    return blurScore >= minBlur &&
        brightness >= minBrightness &&
        brightness <= maxBrightness &&
        contrast >= minContrast;
  }

  /// 사용자 친화적 실패 사유 (모두 통과면 null).
  String? failureReason() {
    if (blurScore < 60) return '사진이 흔들렸거나 초점이 맞지 않습니다';
    if (brightness < 40) return '너무 어둡습니다 — 더 밝은 곳에서 찍어주세요';
    if (brightness > 240) return '너무 밝거나 빛 반사가 심합니다';
    if (contrast < 25) return '대비가 부족합니다 — 명함을 다시 정렬해주세요';
    return null;
  }

  @override
  String toString() =>
      'ImageQuality(blur=${blurScore.toStringAsFixed(1)}, '
      'brightness=${brightness.toStringAsFixed(1)}, '
      'contrast=${contrast.toStringAsFixed(1)})';
}

/// Service for advanced business card image processing using OpenCV native:
/// - Perspective correction (flatten warped/tilted cards)
/// - Contour-based auto edge detection
/// - Dust & noise removal (median filter + morphological open)
/// - Shadow removal & illumination normalization
/// - CLAHE adaptive contrast
/// - Color & light normalization
/// - OCR-optimized preprocessing
class ImageProcessingService {
  // ──────────────────────────────────────────────
  // Public API
  // ──────────────────────────────────────────────

  /// Detect card edges automatically from image bytes or img.Image.
  /// Returns 4 corner points [topLeft, topRight, bottomRight, bottomLeft]
  /// in image pixel coordinates, or null if detection fails.
  /// Accepts either Uint8List (JPEG/PNG bytes) or img.Image.
  List<math.Point<double>>? detectCardEdges(dynamic image) {
    try {
      Uint8List bytes;
      if (image is Uint8List) {
        bytes = image;
      } else if (image is img.Image) {
        bytes = Uint8List.fromList(img.encodeJpg(image, quality: 85));
      } else {
        return null;
      }
      return _detectCardEdgesImpl(bytes);
    } catch (_) {
      return null;
    }
  }

  /// Apply perspective correction using 4 source corner points.
  /// [srcCorners] are the 4 corners of the detected card in the original image
  /// in order: topLeft, topRight, bottomRight, bottomLeft.
  /// Returns a new file with the perspective-corrected image.
  Future<File> perspectiveCorrect(
      File imageFile,
      List<math.Point<double>> srcCorners, {
        int? outputWidth,
        int? outputHeight,
      }) async {
    final bytes = await imageFile.readAsBytes();
    final resultBytes = _perspectiveCorrectImpl(
      bytes,
      srcCorners,
      outputWidth: outputWidth,
      outputHeight: outputHeight,
    );
    return _writeTempFile(resultBytes, 'perspective');
  }

  /// Pro-level enhancement pipeline for saved card images (vFlat Scan quality).
  /// Stages: shadow removal → white balance → CLAHE → sharpening → background cleanup.
  /// Runs OpenCV work in a background isolate to keep UI smooth.
  Future<File> enhanceCardImagePro(File imageFile) async {
    final bytes = await imageFile.readAsBytes();
    final resultBytes = await compute(_enhanceCardImageProImpl, bytes);
    return _writeTempFile(resultBytes, 'enhanced_pro');
  }

  /// Standard enhancement (lighter than Pro). Used by CardCropScreen.
  /// Stages: white balance → CLAHE → light sharpening.
  Future<File> enhanceCardImage(File imageFile) async {
    final bytes = await imageFile.readAsBytes();
    final resultBytes = await compute(_enhanceCardImageImpl, bytes);
    return _writeTempFile(resultBytes, 'enhanced');
  }

  /// OCR-tuned enhancement (faster than Pro, no color/edge cleanup).
  /// Stages: shadow removal → CLAHE (stronger) → light denoise → sharpen.
  /// Target 1800px, JPEG q92 — sweet spot for cloud OCR accuracy.
  Future<File> enhanceForOcr(File imageFile) async {
    final bytes = await imageFile.readAsBytes();
    final resultBytes = await compute(_enhanceForOcrImpl, bytes);
    return _writeTempFile(resultBytes, 'enhanced_ocr');
  }

  /// Deskew: detect dominant line angle via Hough Transform and rotate to correct tilt.
  /// Only corrects angles within ±15°. Returns original file if no correction needed.
  Future<File> deskew(File imageFile) async {
    final bytes = await imageFile.readAsBytes();
    final resultBytes = await compute(_deskewImpl, bytes);
    if (resultBytes == null) return imageFile;
    return _writeTempFile(resultBytes, 'deskewed');
  }

  /// Lightweight preprocessing for OCR: contrast stretching + resize.
  Future<File> preprocessForOcr(File imageFile) async {
    final bytes = await imageFile.readAsBytes();
    final resultBytes = await compute(_preprocessForOcrImpl, bytes);
    return _writeTempFile(resultBytes, 'ocr_preprocessed');
  }

  /// 캡처 이미지 품질 평가 (블러/밝기/대비). isolate 에서 실행.
  Future<ImageQuality> assessQuality(File imageFile) async {
    final bytes = await imageFile.readAsBytes();
    return compute(_assessQualityImpl, bytes);
  }

  /// 자동 엣지 검출 + 원근 보정을 한 번에. 엣지 검출 실패 시 원본 그대로 반환.
  /// 이미 정렬된 (Doc Scanner 출력) 이미지에도 안전하게 호출 가능.
  Future<File> autoCropAndCorrect(File imageFile) async {
    final bytes = await imageFile.readAsBytes();
    final resultBytes = await compute(_autoCropAndCorrectImpl, bytes);
    if (resultBytes == null) return imageFile;
    return _writeTempFile(resultBytes, 'autocropped');
  }

  /// Detect edges from camera frame bytes (YUV420 or raw).
  /// Used for real-time camera preview overlay.
  /// Returns corners in the frame's coordinate space, or null.
  List<math.Point<double>>? detectCardEdgesFromFrame(
      Uint8List yPlane,
      int width,
      int height,
      ) {
    return _detectEdgesFromYPlane(yPlane, width, height);
  }

  // ──────────────────────────────────────────────
  // Static implementations (isolate-safe)
  // ──────────────────────────────────────────────

  /// Edge detection using Canny + findContours + approxPolyDP.
  static List<math.Point<double>>? _detectCardEdgesImpl(Uint8List imageBytes) {
    final mat = cv.imdecode(imageBytes, cv.IMREAD_COLOR);
    if (mat.isEmpty) return null;

    try {
      final result = _detectEdgesFromMat(mat);
      return result;
    } finally {
      mat.dispose();
    }
  }

  /// Core edge detection logic on a cv.Mat.
  static List<math.Point<double>>? _detectEdgesFromMat(cv.Mat mat) {
    // Downscale for faster processing
    final scale = math.min(1.0, 500.0 / math.max(mat.cols, mat.rows));
    cv.Mat working;
    if (scale < 1.0) {
      working = cv.resize(mat, (
      (mat.cols * scale).round(),
      (mat.rows * scale).round(),
      ));
    } else {
      working = mat.clone();
    }

    late cv.Mat gray;
    late cv.Mat blurred;
    late cv.Mat edges;

    try {
      // Grayscale → Blur → Canny
      gray = cv.cvtColor(working, cv.COLOR_BGR2GRAY);
      blurred = cv.gaussianBlur(gray, (5, 5), 1.0);
      edges = cv.canny(blurred, 50, 150);

      // Dilate to close gaps in edges
      final kernel = cv.getStructuringElement(cv.MORPH_RECT, (3, 3));
      final dilated = cv.dilate(edges, kernel);
      kernel.dispose();
      edges.dispose();
      edges = dilated;

      // Find contours
      final (contours, hierarchy) =
      cv.findContours(edges, cv.RETR_EXTERNAL, cv.CHAIN_APPROX_SIMPLE);

      // Find largest quadrilateral contour
      List<math.Point<double>>? bestCorners;
      double maxArea = working.cols * working.rows * 0.15; // Minimum 15% of image

      for (int i = 0; i < contours.length; i++) {
        final area = cv.contourArea(contours[i]);
        if (area < maxArea) continue;

        final peri = cv.arcLength(contours[i], true);
        final approx = cv.approxPolyDP(contours[i], 0.02 * peri, true);

        if (approx.length == 4) {
          // Validate aspect ratio (card is roughly 1.4:1 to 2.2:1)
          final corners = _vecPointToList(approx);
          final sorted = _orderCorners(corners);
          if (sorted != null) {
            final w = _distance(sorted[0], sorted[1]);
            final h = _distance(sorted[0], sorted[3]);
            final aspect = w > h ? w / h : h / w;
            if (aspect >= 1.3 && aspect <= 2.5) {
              maxArea = area;
              bestCorners = sorted;
            }
          }
        }
        approx.dispose();
      }

      contours.dispose();
      hierarchy.dispose();

      if (bestCorners == null) return null;

      // Scale corners back to original image coordinates
      final invScale = 1.0 / scale;
      return bestCorners
          .map((p) => math.Point<double>(p.x * invScale, p.y * invScale))
          .toList();
    } finally {
      working.dispose();
      gray.dispose();
      blurred.dispose();
      edges.dispose();
    }
  }

  /// Detect edges from Y plane (camera frame) for real-time preview.
  static List<math.Point<double>>? _detectEdgesFromYPlane(
      Uint8List yPlane,
      int width,
      int height,
      ) {
    // Create grayscale Mat from Y plane
    final mat = cv.Mat.create(rows: height, cols: width, type: cv.MatType.CV_8UC1);
    mat.data.setAll(0, yPlane);

    try {
      // Downscale to ~300px for speed
      final scale = math.min(1.0, 300.0 / math.max(width, height));
      final small = scale < 1.0
          ? cv.resize(mat, (
      (width * scale).round(),
      (height * scale).round(),
      ))
          : mat.clone();

      final blurred = cv.gaussianBlur(small, (5, 5), 1.0);
      final edges = cv.canny(blurred, 50, 150);

      final kernel = cv.getStructuringElement(cv.MORPH_RECT, (3, 3));
      final dilated = cv.dilate(edges, kernel);

      final (contours, hierarchy) =
      cv.findContours(dilated, cv.RETR_EXTERNAL, cv.CHAIN_APPROX_SIMPLE);

      List<math.Point<double>>? bestCorners;
      double maxArea = small.cols * small.rows * 0.15;

      for (int i = 0; i < contours.length; i++) {
        final area = cv.contourArea(contours[i]);
        if (area < maxArea) continue;

        final peri = cv.arcLength(contours[i], true);
        final approx = cv.approxPolyDP(contours[i], 0.02 * peri, true);

        if (approx.length == 4) {
          final corners = _vecPointToList(approx);
          final sorted = _orderCorners(corners);
          if (sorted != null) {
            maxArea = area;
            bestCorners = sorted;
          }
        }
        approx.dispose();
      }

      contours.dispose();
      hierarchy.dispose();
      small.dispose();
      blurred.dispose();
      edges.dispose();
      kernel.dispose();
      dilated.dispose();

      if (bestCorners == null) return null;

      // Scale back to original frame coordinates
      final invScale = 1.0 / scale;
      return bestCorners
          .map((p) => math.Point<double>(p.x * invScale, p.y * invScale))
          .toList();
    } finally {
      mat.dispose();
    }
  }

  /// Perspective correction implementation.
  static Uint8List _perspectiveCorrectImpl(
      Uint8List imageBytes,
      List<math.Point<double>> srcCorners, {
        int? outputWidth,
        int? outputHeight,
      }) {
    final mat = cv.imdecode(imageBytes, cv.IMREAD_COLOR);
    if (mat.isEmpty) throw Exception('이미지를 디코딩할 수 없습니다');

    try {
      // Calculate output dimensions from card corners if not specified
      final topEdge = _distance(srcCorners[0], srcCorners[1]);
      final bottomEdge = _distance(srcCorners[3], srcCorners[2]);
      final leftEdge = _distance(srcCorners[0], srcCorners[3]);
      final rightEdge = _distance(srcCorners[1], srcCorners[2]);

      final outW = outputWidth ?? math.max(topEdge, bottomEdge).round();
      final outH = outputHeight ?? math.max(leftEdge, rightEdge).round();

      // Source points (getPerspectiveTransform requires VecPoint)
      final srcPts = srcCorners
          .map((p) => cv.Point(p.x.round(), p.y.round()))
          .toList();

      // Destination points (flat rectangle)
      final dstPts = [
        cv.Point(0, 0),
        cv.Point(outW, 0),
        cv.Point(outW, outH),
        cv.Point(0, outH),
      ];

      final srcMat = cv.VecPoint.fromList(srcPts);
      final dstMat = cv.VecPoint.fromList(dstPts);

      final M = cv.getPerspectiveTransform(srcMat, dstMat);
      final warped = cv.warpPerspective(
        mat,
        M,
        (outW, outH),
        borderValue: cv.Scalar(255, 255, 255, 255),
      );

      final (success, encoded) = cv.imencode('.jpg', warped, params: cv.VecI32.fromList([cv.IMWRITE_JPEG_QUALITY, 85]));

      srcMat.dispose();
      dstMat.dispose();
      M.dispose();
      warped.dispose();

      if (!success) throw Exception('이미지 인코딩 실패');
      return encoded;
    } finally {
      mat.dispose();
    }
  }

  /// Pro enhancement pipeline implementation (runs in isolate).
  static Uint8List _enhanceCardImageProImpl(Uint8List imageBytes) {
    var mat = cv.imdecode(imageBytes, cv.IMREAD_COLOR);
    if (mat.isEmpty) throw Exception('이미지를 디코딩할 수 없습니다');

    try {
      // Downscale if too large
      final maxDim = math.max(mat.cols, mat.rows);
      if (maxDim > 2000) {
        final scale = 2000.0 / maxDim;
        final resized = cv.resize(mat, (
        (mat.cols * scale).round(),
        (mat.rows * scale).round(),
        ), interpolation: cv.INTER_AREA);
        mat.dispose();
        mat = resized;
      }

      // Stage 0: Dust & noise removal
      final denoised = _removeDustAndNoise(mat);
      mat.dispose();
      mat = denoised;

      // Compute average luminance to detect dark cards
      final avgLum = _computeAvgLuminance(mat);
      final isDark = avgLum < 60;

      // Stage 1: Shadow removal (skip for dark background cards)
      if (!isDark) {
        final shadowRemoved = _removeShadows(mat);
        mat.dispose();
        mat = shadowRemoved;
      }

      // Stage 2: White balance (gray world)
      final balanced = _whiteBalance(mat, isDark);
      mat.dispose();
      mat = balanced;

      // Stage 3: CLAHE adaptive contrast
      final claheResult = _applyCLAHE(mat, isDark);
      mat.dispose();
      mat = claheResult;

      // Stage 4: Sharpening (unsharp mask)
      final sharpened = _sharpen(mat);
      mat.dispose();
      mat = sharpened;

      // Stage 5: Background edge cleanup + scan margin
      if (!isDark) {
        final cleaned = _cleanEdgesAndAddMargin(mat);
        mat.dispose();
        mat = cleaned;
      }

      final (success, encoded) = cv.imencode('.jpg', mat, params: cv.VecI32.fromList([cv.IMWRITE_JPEG_QUALITY, 85]));
      if (!success) throw Exception('이미지 인코딩 실패');
      return encoded;
    } finally {
      mat.dispose();
    }
  }

  /// Standard enhancement implementation (lighter than Pro).
  static Uint8List _enhanceCardImageImpl(Uint8List imageBytes) {
    var mat = cv.imdecode(imageBytes, cv.IMREAD_COLOR);
    if (mat.isEmpty) throw Exception('이미지를 디코딩할 수 없습니다');

    try {
      // Downscale if too large
      final maxDim = math.max(mat.cols, mat.rows);
      if (maxDim > 2000) {
        final scale = 2000.0 / maxDim;
        final resized = cv.resize(mat, (
        (mat.cols * scale).round(),
        (mat.rows * scale).round(),
        ), interpolation: cv.INTER_AREA);
        mat.dispose();
        mat = resized;
      }

      // Dust & noise removal
      final denoised = _removeDustAndNoise(mat);
      mat.dispose();
      mat = denoised;

      final isDark = _computeAvgLuminance(mat) < 60;

      // White balance
      final balanced = _whiteBalance(mat, isDark);
      mat.dispose();
      mat = balanced;

      // CLAHE
      final claheResult = _applyCLAHE(mat, isDark);
      mat.dispose();
      mat = claheResult;

      // Light sharpening
      final sharpened = _sharpen(mat);
      mat.dispose();
      mat = sharpened;

      final (success, encoded) = cv.imencode('.jpg', mat, params: cv.VecI32.fromList([cv.IMWRITE_JPEG_QUALITY, 90]));
      if (!success) throw Exception('이미지 인코딩 실패');
      return encoded;
    } finally {
      mat.dispose();
    }
  }

  /// Deskew implementation: Hough Line Transform → median angle → rotate.
  static Uint8List? _deskewImpl(Uint8List imageBytes) {
    final mat = cv.imdecode(imageBytes, cv.IMREAD_COLOR);
    if (mat.isEmpty) return null;

    try {
      // Downscale for faster line detection
      final scale = math.min(1.0, 800.0 / math.max(mat.cols, mat.rows));
      cv.Mat working;
      if (scale < 1.0) {
        working = cv.resize(mat, (
        (mat.cols * scale).round(),
        (mat.rows * scale).round(),
        ));
      } else {
        working = mat.clone();
      }

      // Grayscale → Blur → Canny
      final gray = cv.cvtColor(working, cv.COLOR_BGR2GRAY);
      final blurred = cv.gaussianBlur(gray, (5, 5), 1.0);
      final edges = cv.canny(blurred, 50, 150);
      working.dispose();
      gray.dispose();
      blurred.dispose();

      // Hough Line Transform (probabilistic)
      final lines = cv.HoughLinesP(
        edges,
        1,            // rho resolution (pixels)
        math.pi / 180, // theta resolution (1 degree)
        50,           // threshold
        minLineLength: (edges.cols * 0.1).roundToDouble(), // min 10% of width
        maxLineGap: 10.0,
      );
      edges.dispose();

      if (lines.rows == 0) {
        lines.dispose();
        return null;
      }

      // Collect angles of near-horizontal and near-vertical lines
      final angles = <double>[];
      for (int i = 0; i < lines.rows; i++) {
        final x1 = lines.at<int>(i, 0);
        final y1 = lines.at<int>(i, 1);
        final x2 = lines.at<int>(i, 2);
        final y2 = lines.at<int>(i, 3);

        final dx = (x2 - x1).toDouble();
        final dy = (y2 - y1).toDouble();
        var angle = math.atan2(dy, dx) * 180 / math.pi; // -180 ~ 180

        // Normalize: near-horizontal lines → small angle from 0°
        // near-vertical lines → small angle from 90°
        if (angle > 45) {
          angle -= 90;
        } else if (angle < -45) {
          angle += 90;
        }

        // Only consider small tilt angles (within ±15°)
        if (angle.abs() <= 15) {
          angles.add(angle);
        }
      }
      lines.dispose();

      if (angles.length < 3) return null; // not enough lines to be confident

      // Use median angle for robustness against outliers
      angles.sort();
      final medianAngle = angles[angles.length ~/ 2];

      // Skip if tilt is negligible (< 0.3°)
      if (medianAngle.abs() < 0.3) return null;

      // Rotate the original (full resolution) image
      final center = cv.Point2f(mat.cols / 2.0, mat.rows / 2.0);
      final rotMat = cv.getRotationMatrix2D(center, medianAngle, 1.0);

      // Calculate new bounding size to avoid cropping corners
      final cos = medianAngle.abs() * math.pi / 180;
      final sin = medianAngle.abs() * math.pi / 180;
      final newW = (mat.cols * math.cos(cos) + mat.rows * math.sin(sin)).round();
      final newH = (mat.cols * math.sin(sin) + mat.rows * math.cos(cos)).round();

      // Adjust rotation matrix for the new center
      rotMat.set<double>(0, 2, rotMat.at<double>(0, 2) + (newW - mat.cols) / 2.0);
      rotMat.set<double>(1, 2, rotMat.at<double>(1, 2) + (newH - mat.rows) / 2.0);

      final rotated = cv.warpAffine(
        mat,
        rotMat,
        (newW, newH),
        borderValue: cv.Scalar(255, 255, 255, 255),
      );
      rotMat.dispose();

      final (success, encoded) = cv.imencode(
        '.jpg',
        rotated,
        params: cv.VecI32.fromList([cv.IMWRITE_JPEG_QUALITY, 90]),
      );
      rotated.dispose();

      if (!success) return null;
      return encoded;
    } finally {
      mat.dispose();
    }
  }

  /// OCR preprocessing implementation.
  static Uint8List _preprocessForOcrImpl(Uint8List imageBytes) {
    var mat = cv.imdecode(imageBytes, cv.IMREAD_COLOR);
    if (mat.isEmpty) return imageBytes;

    try {
      // Downscale large images
      final maxDim = math.max(mat.cols, mat.rows);
      if (maxDim > 2000) {
        final scale = 2000.0 / maxDim;
        final resized = cv.resize(mat, (
        (mat.cols * scale).round(),
        (mat.rows * scale).round(),
        ), interpolation: cv.INTER_AREA);
        mat.dispose();
        mat = resized;
      }

      // Ensure minimum resolution
      final minDim = math.min(mat.cols, mat.rows);
      if (minDim < 800) {
        final scale = 800.0 / minDim;
        final resized = cv.resize(mat, (
        (mat.cols * scale).round(),
        (mat.rows * scale).round(),
        ), interpolation: cv.INTER_CUBIC);
        mat.dispose();
        mat = resized;
      }

      // Dust & noise removal (critical for OCR — prevents dust as stray characters)
      final denoised = _removeDustAndNoise(mat);
      mat.dispose();
      mat = denoised;

      // CLAHE for contrast enhancement
      final enhanced = _applyCLAHE(mat, false);
      mat.dispose();
      mat = enhanced;

      final (success, encoded) = cv.imencode('.jpg', mat, params: cv.VecI32.fromList([cv.IMWRITE_JPEG_QUALITY, 90]));
      if (!success) return imageBytes;
      return encoded;
    } finally {
      mat.dispose();
    }
  }

  // ──────────────────────────────────────────────
  // Private: Enhancement stages
  // ──────────────────────────────────────────────

  /// Remove dust particles and small noise spots from scanned card images.
  /// Two-stage pipeline:
  ///   1. Median filter (ksize=3) — salt-and-pepper dust, edge-preserving
  ///   2. Morphological open (2×2 ellipse) — erases isolated 1-2px spots
  static cv.Mat _removeDustAndNoise(cv.Mat mat) {
    // Stage 1: Median filter — removes salt-and-pepper noise
    final median = cv.medianBlur(mat, 3);

    // Stage 2: Morphological open (erode → dilate) — removes small isolated spots
    final kernel = cv.getStructuringElement(cv.MORPH_ELLIPSE, (2, 2));
    final eroded = cv.erode(median, kernel);
    median.dispose();
    final result = cv.dilate(eroded, kernel);
    kernel.dispose();
    eroded.dispose();

    return result;
  }

  /// Shadow removal using morphological divide technique.
  /// Creates illumination estimate via dilate+medianBlur, then divides original.
  static cv.Mat _removeShadows(cv.Mat mat) {
    final gray = cv.cvtColor(mat, cv.COLOR_BGR2GRAY);

    // Estimate illumination field: dilate → medianBlur
    final kernel = cv.getStructuringElement(cv.MORPH_ELLIPSE, (31, 31));
    final dilated = cv.dilate(gray, kernel);
    kernel.dispose();

    final bg = cv.medianBlur(dilated, 21);
    dilated.dispose();

    // Divide: result = gray / bg * 255
    // This normalizes illumination
    final divided = cv.divide(gray, bg, scale: 255.0);
    gray.dispose();
    bg.dispose();

    // Normalize to full range
    final normDst = cv.Mat.empty();
    final normalized = cv.normalize(divided, normDst, alpha: 0, beta: 255, normType: cv.NORM_MINMAX, dtype: cv.MatType.CV_8UC1.value);
    divided.dispose();

    // Convert back to BGR for downstream stages
    final result = cv.cvtColor(normalized, cv.COLOR_GRAY2BGR);
    normalized.dispose();

    return result;
  }

  /// White balance using gray world assumption.
  /// Splits into channels, scales each by avgGray/channelMean, merges back.
  static cv.Mat _whiteBalance(cv.Mat mat, bool isDark) {
    final avgLum = _computeAvgLuminance(mat);
    if (isDark || avgLum < 80) return mat.clone();

    // Split channels
    final channels = cv.split(mat);
    if (channels.length < 3) {
      for (final c in channels) {
        c.dispose();
      }
      return mat.clone();
    }

    // Compute mean of each channel
    final meanB = cv.mean(channels[0]).val1;
    final meanG = cv.mean(channels[1]).val1;
    final meanR = cv.mean(channels[2]).val1;
    final avgGray = (meanB + meanG + meanR) / 3.0;

    if (avgGray < 1) {
      for (final c in channels) {
        c.dispose();
      }
      return mat.clone();
    }

    // Scale factors (clamped to prevent aggressive shifts)
    final scaleB = (avgGray / (meanB < 1 ? 1 : meanB)).clamp(0.85, 1.2);
    final scaleG = (avgGray / (meanG < 1 ? 1 : meanG)).clamp(0.85, 1.2);
    final scaleR = (avgGray / (meanR < 1 ? 1 : meanR)).clamp(0.85, 1.2);

    // Apply scaling using convertTo (alpha=scale, beta=0)
    final scaledB = channels[0].convertTo(cv.MatType.CV_8UC1, alpha: scaleB);
    final scaledG = channels[1].convertTo(cv.MatType.CV_8UC1, alpha: scaleG);
    final scaledR = channels[2].convertTo(cv.MatType.CV_8UC1, alpha: scaleR);

    for (final c in channels) {
      c.dispose();
    }

    // Merge channels back
    final merged = cv.merge(cv.VecMat.fromList([scaledB, scaledG, scaledR]));
    scaledB.dispose();
    scaledG.dispose();
    scaledR.dispose();

    return merged;
  }

  /// CLAHE adaptive contrast enhancement.
  static cv.Mat _applyCLAHE(cv.Mat mat, bool isDark) {
    // Convert to LAB color space for luminance-only enhancement
    final lab = cv.cvtColor(mat, cv.COLOR_BGR2Lab);
    final channels = cv.split(lab);
    lab.dispose();

    if (channels.length < 3) {
      for (final c in channels) {
        c.dispose();
      }
      return mat.clone();
    }

    // Apply CLAHE to L channel only
    final clipLimit = isDark ? 1.5 : 2.5;
    final clahe = cv.CLAHE.create(clipLimit, (8, 8));
    final enhancedL = clahe.apply(channels[0]);
    clahe.dispose();
    channels[0].dispose();

    // Merge back
    final merged = cv.merge(cv.VecMat.fromList([enhancedL, channels[1], channels[2]]));
    enhancedL.dispose();
    channels[1].dispose();
    channels[2].dispose();

    // Convert back to BGR
    final result = cv.cvtColor(merged, cv.COLOR_Lab2BGR);
    merged.dispose();

    return result;
  }

  /// Unsharp mask sharpening using GaussianBlur + addWeighted.
  static cv.Mat _sharpen(cv.Mat mat) {
    final blurred = cv.gaussianBlur(mat, (0, 0), 3.0);

    // unsharp mask: result = original * (1 + amount) - blurred * amount
    // Using addWeighted: alpha=1.5, beta=-0.5, gamma=0
    final sharpened = cv.addWeighted(mat, 1.5, blurred, -0.5, 0);
    blurred.dispose();

    return sharpened;
  }

  /// OCR-tuned enhancement: shadow removal → strong CLAHE → mild denoise → sharpen.
  /// 색 보정 / 배경 정리는 생략 (OCR 정확도에는 무의미).
  static Uint8List _enhanceForOcrImpl(Uint8List imageBytes) {
    var mat = cv.imdecode(imageBytes, cv.IMREAD_COLOR);
    if (mat.isEmpty) throw Exception('이미지를 디코딩할 수 없습니다');

    try {
      // 1800px 타겟 — OCR 엔진은 1500–2000px 범위에서 최고 성능
      const target = 1800;
      final maxDim = math.max(mat.cols, mat.rows);
      final minDim = math.min(mat.cols, mat.rows);
      if (maxDim > target) {
        final scale = target / maxDim;
        final resized = cv.resize(
          mat,
          ((mat.cols * scale).round(), (mat.rows * scale).round()),
          interpolation: cv.INTER_AREA,
        );
        mat.dispose();
        mat = resized;
      } else if (minDim < 900) {
        // 너무 작은 이미지는 업스케일 — 작은 한글 글자의 stroke 보존
        final scale = 900.0 / minDim;
        final resized = cv.resize(
          mat,
          ((mat.cols * scale).round(), (mat.rows * scale).round()),
          interpolation: cv.INTER_CUBIC,
        );
        mat.dispose();
        mat = resized;
      }

      final avgLum = _computeAvgLuminance(mat);
      final isDark = avgLum < 60;

      // 가벼운 denoise (먼지/얼룩 제거) — 글자 stroke 손상 최소화 위해 median 1회만
      final denoised = cv.medianBlur(mat, 3);
      mat.dispose();
      mat = denoised;

      // 그림자 제거 — 어두운 명함은 스킵 (배경이 검정인 경우 잘못 정규화됨)
      if (!isDark) {
        final shadowRemoved = _removeShadows(mat);
        mat.dispose();
        mat = shadowRemoved;
      }

      // CLAHE — OCR 에서는 좀 더 공격적으로 (clipLimit 3.0)
      final lab = cv.cvtColor(mat, cv.COLOR_BGR2Lab);
      final channels = cv.split(lab);
      lab.dispose();
      if (channels.length >= 3) {
        final clahe = cv.CLAHE.create(isDark ? 2.0 : 3.0, (8, 8));
        final enhL = clahe.apply(channels[0]);
        clahe.dispose();
        channels[0].dispose();
        final merged = cv.merge(cv.VecMat.fromList([enhL, channels[1], channels[2]]));
        enhL.dispose();
        channels[1].dispose();
        channels[2].dispose();
        final bgr = cv.cvtColor(merged, cv.COLOR_Lab2BGR);
        merged.dispose();
        mat.dispose();
        mat = bgr;
      } else {
        for (final c in channels) {
          c.dispose();
        }
      }

      // unsharp mask — 작은 글자 edge 강화
      final blurred = cv.gaussianBlur(mat, (0, 0), 1.5);
      final sharpened = cv.addWeighted(mat, 1.6, blurred, -0.6, 0);
      blurred.dispose();
      mat.dispose();
      mat = sharpened;

      final (success, encoded) = cv.imencode(
        '.jpg',
        mat,
        params: cv.VecI32.fromList([cv.IMWRITE_JPEG_QUALITY, 92]),
      );
      if (!success) throw Exception('이미지 인코딩 실패');
      return encoded;
    } finally {
      mat.dispose();
    }
  }

  /// 캡처 이미지 품질 평가: Laplacian variance + luminance mean/stddev.
  /// 순수 Dart 구현 (image 패키지) — opencv_dart 의 ddepth/Scalar API
  /// 시그니처 변동에 영향받지 않도록 격리. 800px 다운스케일 후 처리하므로 ~100ms.
  static ImageQuality _assessQualityImpl(Uint8List imageBytes) {
    final decoded = img.decodeImage(imageBytes);
    if (decoded == null) {
      return const ImageQuality(blurScore: 0, brightness: 0, contrast: 0);
    }

    // 평가용 다운스케일 (속도 + 픽셀 노이즈 평탄화)
    const target = 800;
    final maxDim = math.max(decoded.width, decoded.height);
    final scaled = maxDim > target
        ? img.copyResize(
            decoded,
            width: decoded.width > decoded.height
                ? target
                : (decoded.width * target / decoded.height).round(),
            height: decoded.width > decoded.height
                ? (decoded.height * target / decoded.width).round()
                : target,
          )
        : decoded;

    final gray = img.grayscale(scaled);
    final w = gray.width;
    final h = gray.height;

    // 한 채널만 추출 (grayscale 이므로 R=G=B)
    final lumBytes = gray.getBytes(order: img.ChannelOrder.red);
    final n = lumBytes.length;
    if (n == 0) {
      return const ImageQuality(blurScore: 0, brightness: 0, contrast: 0);
    }

    // 1) 밝기 mean / 대비 stddev
    double sum = 0;
    double sumSq = 0;
    for (int i = 0; i < n; i++) {
      final v = lumBytes[i].toDouble();
      sum += v;
      sumSq += v * v;
    }
    final brightness = sum / n;
    final lumVar = (sumSq / n) - (brightness * brightness);
    final contrast = math.sqrt(lumVar < 0 ? 0 : lumVar);

    // 2) Laplacian variance (블러 메트릭, Pech-Pacheco 1998).
    //    3x3 cross kernel: lap = 4·c - l - r - u - d
    if (w < 3 || h < 3) {
      return ImageQuality(
        blurScore: 0,
        brightness: brightness,
        contrast: contrast,
      );
    }
    double lapSum = 0;
    double lapSumSq = 0;
    int lapN = 0;
    for (int y = 1; y < h - 1; y++) {
      final row = y * w;
      for (int x = 1; x < w - 1; x++) {
        final i = row + x;
        final lap = 4.0 * lumBytes[i] -
            lumBytes[i - 1] -
            lumBytes[i + 1] -
            lumBytes[i - w] -
            lumBytes[i + w];
        lapSum += lap;
        lapSumSq += lap * lap;
        lapN++;
      }
    }
    final lapMean = lapSum / lapN;
    final blurScore = (lapSumSq / lapN) - (lapMean * lapMean);

    return ImageQuality(
      blurScore: blurScore < 0 ? 0 : blurScore,
      brightness: brightness,
      contrast: contrast,
    );
  }

  /// 엣지 검출 + 원근 보정을 한 단계로. 검출 실패 시 null 반환 (호출자가 원본 사용).
  static Uint8List? _autoCropAndCorrectImpl(Uint8List imageBytes) {
    final corners = _detectCardEdgesImpl(imageBytes);
    if (corners == null) return null;

    try {
      return _perspectiveCorrectImpl(imageBytes, corners);
    } catch (e) {
      return null;
    }
  }

  /// Clean edges and add white scan margin for clean "scanned" look.
  static cv.Mat _cleanEdgesAndAddMargin(cv.Mat mat) {
    // Add 2% white margin on all sides
    final marginH = (mat.cols * 0.02).round().clamp(4, 20);
    final marginV = (mat.rows * 0.02).round().clamp(4, 20);

    final result = cv.copyMakeBorder(
      mat,
      marginV,
      marginV,
      marginH,
      marginH,
      cv.BORDER_CONSTANT,
      value: cv.Scalar(255, 255, 255, 255),
    );

    return result;
  }

  // ──────────────────────────────────────────────
  // Private: Utility helpers
  // ──────────────────────────────────────────────

  /// Compute average luminance by sampling pixels.
  static double _computeAvgLuminance(cv.Mat mat) {
    final gray = cv.cvtColor(mat, cv.COLOR_BGR2GRAY);
    final mean = cv.mean(gray);
    gray.dispose();
    return mean.val1;
  }

  /// Convert VecPoint to list of Point<double>.
  static List<math.Point<double>> _vecPointToList(cv.VecPoint vec) {
    final result = <math.Point<double>>[];
    for (int i = 0; i < vec.length; i++) {
      final p = vec[i];
      result.add(math.Point<double>(p.x.toDouble(), p.y.toDouble()));
    }
    return result;
  }

  /// Order 4 corners as: topLeft, topRight, bottomRight, bottomLeft.
  static List<math.Point<double>>? _orderCorners(
      List<math.Point<double>> corners) {
    if (corners.length != 4) return null;

    // Sum and diff to identify corners
    // topLeft has smallest sum (x+y)
    // bottomRight has largest sum (x+y)
    // topRight has smallest diff (y-x)
    // bottomLeft has largest diff (y-x)
    final sorted = List<math.Point<double>>.from(corners);

    sorted.sort((a, b) => (a.x + a.y).compareTo(b.x + b.y));
    final topLeft = sorted[0];
    final bottomRight = sorted[3];

    sorted.sort((a, b) => (a.y - a.x).compareTo(b.y - b.x));
    final topRight = sorted[0];
    final bottomLeft = sorted[3];

    return [topLeft, topRight, bottomRight, bottomLeft];
  }

  /// Euclidean distance between two points.
  static double _distance(math.Point<double> a, math.Point<double> b) {
    return math.sqrt(math.pow(a.x - b.x, 2) + math.pow(a.y - b.y, 2));
  }

  /// Write bytes to a temp file.
  static Future<File> _writeTempFile(Uint8List bytes, String prefix) async {
    final tempDir = await getTemporaryDirectory();
    final outPath =
        '${tempDir.path}/${prefix}_${DateTime.now().millisecondsSinceEpoch}.jpg';
    final outFile = File(outPath);
    await outFile.writeAsBytes(bytes);
    return outFile;
  }
}