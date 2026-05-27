import 'dart:io';
import 'dart:typed_data';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:image/image.dart' as img;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:image_picker/image_picker.dart';
import 'package:uuid/uuid.dart';
import '../../../core/providers/app_providers.dart';
import '../../../core/services/image_processing_service.dart';
import '../../../core/services/ocr_service.dart';
import '../../../core/utils/save_to_contacts_dialog.dart';
import '../../../l10n/generated/app_localizations.dart';
import '../../shared/models/collected_card.dart';
import '../../shared/models/context_tag.dart';
import '../screens/card_crop_screen.dart';

/// 템플릿 필드 이름 → 표준 CollectedCard 필드 매핑 (커스텀 필드 판별용)
const _standardFieldNames = <String>{
  '이름', 'name', '회사명', '회사', 'company', '직급', '직함', 'position',
  '부서', 'department', '이메일', 'email', '전화번호', '전화', 'phone',
  '휴대폰', '핸드폰', 'mobile', '팩스', 'fax', '주소', 'address',
  '웹사이트', '홈페이지', 'website', '메모', 'memo',
  '인스타', '인스타그램', 'instagram', 'sns',
};

/// 템플릿 필드명 → OcrResult 표준 필드 키 매핑 (한/영 변형 포함)
const _templateFieldToStandard = <String, String>{
  '인스타': 'instagram', '인스타그램': 'instagram',
  'instagram': 'instagram', 'sns': 'instagram',
  '이름': 'name', 'name': 'name',
  '회사': 'company', '회사명': 'company', 'company': 'company',
  '직급': 'position', '직함': 'position', 'position': 'position',
  '부서': 'department', 'department': 'department',
  '이메일': 'email', 'email': 'email',
  '전화번호': 'phone', '전화': 'phone', 'phone': 'phone',
  '휴대폰': 'mobile', '핸드폰': 'mobile', 'mobile': 'mobile',
  '팩스': 'fax', 'fax': 'fax',
  '주소': 'address', 'address': 'address',
  '웹사이트': 'website', '홈페이지': 'website', 'website': 'website',
  '메모': 'memo', 'memo': 'memo',
};

/// OcrResult의 표준 필드에서 값을 조회
String? _getStandardField(OcrResult result, String key) {
  switch (key) {
    case 'name': return result.name;
    case 'company': return result.company;
    case 'position': return result.position;
    case 'department': return result.department;
    case 'email': return result.email;
    case 'phone': return result.phone;
    case 'mobile': return result.mobile;
    case 'fax': return result.fax;
    case 'address': return result.address;
    case 'website': return result.website;
    case 'instagram': return result.instagram;
    default: return null;
  }
}

class ScanCardSheet extends ConsumerStatefulWidget {
  final VoidCallback? onScanComplete;

  const ScanCardSheet({super.key, this.onScanComplete});

  @override
  ConsumerState<ScanCardSheet> createState() => _ScanCardSheetState();
}

class _ScanCardSheetState extends ConsumerState<ScanCardSheet> {
  bool _isProcessing = false;
  String _processingStatus = '';
  List<TagTemplate> _templates = [];
  TagTemplate? _selectedTemplate;
  bool _templatesLoaded = false;

  @override
  void initState() {
    super.initState();
    _loadTemplates();
  }

  Future<void> _loadTemplates() async {
    final supabaseService = ref.read(supabaseServiceProvider);
    final user = supabaseService.currentUser;
    if (user == null) return;

    final templates = await supabaseService.getTagTemplates(user.id);
    final defaultId = ref.read(defaultTemplateIdProvider);

    if (mounted) {
      setState(() {
        _templates = templates;
        _templatesLoaded = true;
        if (defaultId != null) {
          _selectedTemplate = templates.cast<TagTemplate?>().firstWhere(
                (t) => t?.id == defaultId,
            orElse: () => null,
          );
        }
      });
    }
  }

  Future<void> _scanWithDocumentScanner() async {
    final scannerService = ref.read(documentScannerServiceProvider);
    final scannedFile = await scannerService.scanDocument();
    if (scannedFile != null && mounted) {
      // Doc Scanner 출력은 이미 정렬돼 있어 자동 보정 생략.
      await _processImage(scannedFile, alreadyCropped: true);
    }
  }

  Future<void> _pickFromGallery() async {
    final picker = ImagePicker();
    final picked = await picker.pickImage(source: ImageSource.gallery);
    if (picked == null || !mounted) return;

    final imageFile = File(picked.path);

    // Show CardCropScreen for manual perspective correction
    final croppedFile = await Navigator.of(context).push<File>(
      MaterialPageRoute(
        builder: (_) => CardCropScreen(imageFile: imageFile),
      ),
    );

    if (croppedFile != null && mounted) {
      // CardCropScreen 이 이미 원근/회전 보정을 마쳤으므로 자동 보정은 생략.
      await _processImage(croppedFile, alreadyCropped: true);
    }
  }

  void _updateStatus(String status) {
    if (mounted) setState(() => _processingStatus = status);
  }

  /// 품질 게이트 실패 시 사용자에게 다시 찍을지 진행할지 묻는다.
  Future<bool?> _showQualityWarning(String reason) {
    return showDialog<bool>(
      context: context,
      builder: (ctx) {
        final theme = Theme.of(ctx);
        return AlertDialog(
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(16),
          ),
          title: const Text('이미지 품질이 낮습니다'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                reason,
                style: theme.textTheme.bodyMedium,
              ),
              const SizedBox(height: 12),
              Text(
                '이대로 진행하면 OCR 인식 정확도가 떨어질 수 있습니다.',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurface.withValues(alpha: 0.6),
                ),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('다시 찍기'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('이대로 진행'),
            ),
          ],
        );
      },
    );
  }

  Future<void> _processImage(
      File imageFile, {
        bool alreadyCropped = false,
      }) async {
    final l10n = AppLocalizations.of(context);
    setState(() {
      _isProcessing = true;
      _processingStatus = l10n.processingCard;
    });

    final pipelineSw = Stopwatch()..start();

    try {
      final ocrService = ref.read(ocrServiceProvider);
      final supabaseService = ref.read(supabaseServiceProvider);
      final user = supabaseService.currentUser;
      if (user == null) {
        throw Exception(l10n.loginRequired);
      }

      await supabaseService.ensureUserProfile();
      final locale = ref.read(localeProvider).languageCode;
      final imageProcessor = ref.read(imageProcessingServiceProvider);

      // ── 1단계: 자동 원근 보정 (이미 크롭된 입력에서는 skip — 내부 텍스트를
      //         카드 경계로 오인할 위험 방지).
      _updateStatus(l10n.processingCard);
      File processedFile = imageFile;
      if (!alreadyCropped) {
        final cropped = await imageProcessor.autoCropAndCorrect(imageFile);
        processedFile = cropped;
      }

      // ── 2단계: 잔여 기울기 (±15°) 자동 deskew.
      processedFile = await imageProcessor.deskew(processedFile);

      // ── 3단계: 품질 게이트. 임계치 미달 시 사용자에게 진행 여부 확인.
      final quality = await imageProcessor.assessQuality(processedFile);
      debugPrint('[Pipeline] quality=$quality (${pipelineSw.elapsedMilliseconds}ms)');
      if (!quality.isAcceptable() && mounted) {
        final reason = quality.failureReason() ?? '품질이 낮습니다';
        final proceed = await _showQualityWarning(reason);
        if (proceed != true) {
          if (mounted) setState(() => _isProcessing = false);
          return;
        }
      }

      // ── 4단계: 두 갈래 전처리 (병렬).
      //   · storageBytes : 사용자 보관용 — Pro 보정 + 2000px / q90
      //   · ocrFile      : OCR 입력용 — OCR 친화 보정 + 1800px / q92 (메모리상)
      final fileName = '${const Uuid().v4()}.jpg';

      final prepFutures = await Future.wait([
        imageProcessor.enhanceCardImagePro(processedFile),
        imageProcessor.enhanceForOcr(processedFile),
      ]);
      final storageFile = prepFutures[0];
      final ocrFile = prepFutures[1];
      debugPrint('[Pipeline] enhance done (${pipelineSw.elapsedMilliseconds}ms)');

      final storageRawBytes = await storageFile.readAsBytes();
      final storageBytes = await compute(_compressForUpload, storageRawBytes);
      debugPrint('[Pipeline] storage size=${storageBytes.length} bytes');

      // ── 5단계: 템플릿 커스텀 필드.
      final defaultTemplate = _selectedTemplate;
      List<String>? customFieldNames;
      if (defaultTemplate != null) {
        customFieldNames = defaultTemplate.fields
            .where((f) => !_standardFieldNames.contains(f.name.toLowerCase()) &&
            !_standardFieldNames.contains(f.name))
            .map((f) => f.name)
            .toList();
        if (customFieldNames.isEmpty) customFieldNames = null;
      }

      // ── 6단계: 업로드 + 다중 엔진 OCR 병렬.
      _updateStatus(l10n.recognizingText);

      Future<String> uploadFuture() async {
        for (int attempt = 0; attempt < 3; attempt++) {
          try {
            return await supabaseService.uploadCardImage(fileName, storageBytes);
          } catch (e) {
            debugPrint('Upload attempt ${attempt + 1} failed: $e');
            if (attempt == 2) rethrow;
            await Future.delayed(Duration(seconds: attempt + 1));
          }
        }
        throw Exception('Upload failed');
      }

      final results = await Future.wait([
        uploadFuture(),
        ocrService.scanBusinessCard(
          ocrFile,
          language: locale,
          templateFieldNames: customFieldNames,
          onPreliminary: (preliminary) {
            // ML Kit 1차 결과 — 사용자에게 진행 중임을 보여주는 신호.
            debugPrint('[Pipeline] preliminary received '
                '(${pipelineSw.elapsedMilliseconds}ms): '
                'phone=${preliminary.phone}, email=${preliminary.email}');
          },
        ),
      ]);

      final imageUrl = results[0] as String;
      final result = results[1] as OcrResult;
      debugPrint('[Pipeline] total ${pipelineSw.elapsedMilliseconds}ms');

      _updateStatus(l10n.savingInfo);

      // Create collected card
      final card = CollectedCard(
        id: const Uuid().v4(),
        userId: user.id,
        name: result.name,
        company: result.company,
        position: result.position,
        department: result.department,
        email: result.email,
        phone: result.phone,
        mobile: result.mobile,
        fax: result.fax,
        address: result.address,
        website: result.website,
        snsUrl: result.instagram,
        imageUrl: imageUrl,
        createdAt: DateTime.now(),
        updatedAt: DateTime.now(),
      );

      // Duplicate check
      final duplicates = await supabaseService.findDuplicates(
        user.id,
        email: result.email,
        phone: result.phone,
        mobile: result.mobile,
      );

      final newPhones = <String>{
        if ((result.phone ?? '').isNotEmpty) result.phone!,
        if ((result.mobile ?? '').isNotEmpty) result.mobile!,
      };
      final hasPhoneDuplicate = newPhones.isNotEmpty &&
          duplicates.any((d) =>
          (d.phone != null && newPhones.contains(d.phone)) ||
              (d.mobile != null && newPhones.contains(d.mobile)));

      if (duplicates.isNotEmpty && mounted) {
        final proceed = await showDialog<bool>(
          context: context,
          builder: (ctx) {
            final theme = Theme.of(ctx);
            final colorScheme = theme.colorScheme;
            return Dialog(
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(20),
              ),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(24, 24, 24, 16),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Center(
                      child: Container(
                        width: 64,
                        height: 64,
                        decoration: BoxDecoration(
                          color: colorScheme.tertiaryContainer,
                          shape: BoxShape.circle,
                        ),
                        child: Icon(
                          Icons.copy_all_rounded,
                          size: 32,
                          color: colorScheme.onTertiaryContainer,
                        ),
                      ),
                    ),
                    const SizedBox(height: 16),
                    Text(
                      l10n.duplicateCard,
                      textAlign: TextAlign.center,
                      style: theme.textTheme.titleLarge?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Text(
                      l10n.duplicateCardConfirm,
                      textAlign: TextAlign.center,
                      style: theme.textTheme.bodyMedium?.copyWith(
                        color: colorScheme.onSurface.withValues(alpha: 0.7),
                        height: 1.4,
                      ),
                    ),
                    const SizedBox(height: 16),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 14,
                        vertical: 10,
                      ),
                      decoration: BoxDecoration(
                        color: colorScheme.surfaceContainerHighest,
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          for (var i = 0; i < duplicates.take(3).length; i++) ...[
                            if (i > 0) const SizedBox(height: 6),
                            Row(
                              children: [
                                Container(
                                  width: 28,
                                  height: 28,
                                  decoration: BoxDecoration(
                                    color: colorScheme.primary
                                        .withValues(alpha: 0.12),
                                    shape: BoxShape.circle,
                                  ),
                                  child: Icon(
                                    Icons.person_rounded,
                                    size: 16,
                                    color: colorScheme.primary,
                                  ),
                                ),
                                const SizedBox(width: 10),
                                Expanded(
                                  child: Text(
                                    duplicates[i].company != null &&
                                        duplicates[i].company!.isNotEmpty
                                        ? '${duplicates[i].name ?? ''} (${duplicates[i].company})'
                                        : (duplicates[i].name ?? ''),
                                    style: theme.textTheme.bodyMedium?.copyWith(
                                      fontWeight: FontWeight.w500,
                                    ),
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                ),
                              ],
                            ),
                          ],
                        ],
                      ),
                    ),
                    const SizedBox(height: 24),
                    Row(
                      children: [
                        Expanded(
                          child: OutlinedButton(
                            onPressed: () => Navigator.pop(ctx, false),
                            style: OutlinedButton.styleFrom(
                              padding: const EdgeInsets.symmetric(vertical: 12),
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(12),
                              ),
                            ),
                            child: Text(l10n.cancel),
                          ),
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: FilledButton(
                            onPressed: () => Navigator.pop(ctx, true),
                            style: FilledButton.styleFrom(
                              padding: const EdgeInsets.symmetric(vertical: 12),
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(12),
                              ),
                            ),
                            child: Text(l10n.confirm),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            );
          },
        );

        if (proceed != true) {
          if (mounted) setState(() => _isProcessing = false);
          return;
        }
      }

      final savedCard = await supabaseService.addCollectedCard(card);

      // Auto-create ContextTag when template is selected
      if (defaultTemplate != null && defaultTemplate.id.isNotEmpty) {
        final tagValues = <String, dynamic>{};
        for (final field in defaultTemplate.fields) {
          // extraFields에서 먼저 조회, 없으면 표준 필드 매핑에서 조회
          var extracted = result.extraFields[field.name];
          if (extracted == null) {
            final standardKey = _templateFieldToStandard[field.name] ??
                _templateFieldToStandard[field.name.toLowerCase()];
            if (standardKey != null) {
              extracted = _getStandardField(result, standardKey);
            }
          }
          if (extracted != null) {
            tagValues[field.name] = extracted;
          }
        }
        await supabaseService.addContextTag(ContextTag(
          id: const Uuid().v4(),
          cardId: savedCard.id,
          templateId: defaultTemplate.id,
          values: tagValues,
          createdAt: DateTime.now(),
          updatedAt: DateTime.now(),
        ));
      }

      if (mounted) {
        final l10nCurrent = AppLocalizations.of(context);
        // 다이얼로그 + 스낵바를 sheet 가 살아있는 동안 먼저 처리해야 messenger /
        // dialog navigator 가 dispose 되지 않는다. pop 은 모든 후속 작업 후에.
        await promptSaveToContacts(
          context,
          ref,
          savedCard,
          skipPrompt: hasPhoneDuplicate,
        );
        if (!mounted) return;

        Navigator.of(context).pop();
        widget.onScanComplete?.call();

        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(l10nCurrent.cardAdded)),
        );

        // Navigate to edit to review OCR results
        context.push('/card/${savedCard.id}/edit');
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
              content: Text(
                  AppLocalizations.of(context).recognitionFailed(e.toString()))),
        );
      }
    } finally {
      if (mounted) setState(() => _isProcessing = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final l10n = AppLocalizations.of(context);

    final bottomPadding = MediaQuery.of(context).viewPadding.bottom;

    return Container(
      decoration: BoxDecoration(
        color: theme.bottomSheetTheme.backgroundColor,
        borderRadius: const BorderRadius.vertical(top: Radius.circular(20)),
      ),
      padding: EdgeInsets.fromLTRB(24, 24, 24, 24 + bottomPadding),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          // Handle
          Container(
            width: 40,
            height: 4,
            decoration: BoxDecoration(
              color: theme.colorScheme.onSurface.withValues(alpha: 0.2),
              borderRadius: BorderRadius.circular(2),
            ),
          ),
          const SizedBox(height: 24),

          if (_isProcessing) ...[
            const SizedBox(height: 24),
            const CircularProgressIndicator(),
            const SizedBox(height: 16),
            Text(
              _processingStatus,
              style: TextStyle(
                color: theme.colorScheme.onSurface.withValues(alpha: 0.6),
              ),
            ),
            const SizedBox(height: 32),
          ] else ...[
            Text(
              l10n.addCard,
              style: theme.textTheme.titleMedium?.copyWith(
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(height: 16),

            // Template selector
            if (_templatesLoaded && _templates.isNotEmpty)
              Container(
                margin: const EdgeInsets.only(bottom: 16),
                padding: const EdgeInsets.symmetric(horizontal: 12),
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: theme.colorScheme.outline),
                ),
                child: DropdownButtonHideUnderline(
                  child: DropdownButton<String?>(
                    value: _selectedTemplate?.id,
                    isExpanded: true,
                    icon: Icon(Icons.label_outlined, size: 18, color: theme.colorScheme.primary),
                    hint: Text(l10n.tagTemplate, style: TextStyle(fontSize: 13, color: theme.colorScheme.onSurface.withValues(alpha: 0.5))),
                    items: [
                      DropdownMenuItem<String?>(
                        value: null,
                        child: Text(l10n.defaultLabel, style: const TextStyle(fontSize: 13)),
                      ),
                      ..._templates.map((t) => DropdownMenuItem<String?>(
                        value: t.id,
                        child: Text(t.name, style: const TextStyle(fontSize: 13)),
                      )),
                    ],
                    onChanged: (value) {
                      setState(() {
                        _selectedTemplate = value == null
                            ? null
                            : _templates.firstWhere((t) => t.id == value);
                      });
                      // Save as default
                      ref.read(defaultTemplateIdProvider.notifier).setDefaultTemplateId(value);
                    },
                  ),
                ),
              ),

            // Document Scanner option
            _OptionTile(
              icon: Icons.document_scanner_outlined,
              title: l10n.scanCard,
              subtitle: l10n.scanCardSubtitle,
              onTap: _scanWithDocumentScanner,
            ),
            const SizedBox(height: 12),

            // Gallery import option
            _OptionTile(
              icon: Icons.photo_library_outlined,
              title: l10n.chooseFromGallery,
              subtitle: l10n.scanCardSubtitle,
              onTap: _pickFromGallery,
            ),
            const SizedBox(height: 16),
          ],
        ],
      ),
    );
  }
}

class _OptionTile extends StatelessWidget {
  final IconData icon;
  final String title;
  final String subtitle;
  final VoidCallback onTap;

  const _OptionTile({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(12),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: theme.colorScheme.outline),
        ),
        child: Row(
          children: [
            Icon(icon, size: 24),
            const SizedBox(width: 16),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(title,
                      style: const TextStyle(
                          fontWeight: FontWeight.w600, fontSize: 15)),
                  Text(
                    subtitle,
                    style: TextStyle(
                      fontSize: 12,
                      color:
                      theme.colorScheme.onSurface.withValues(alpha: 0.5),
                    ),
                  ),
                ],
              ),
            ),
            Icon(
              Icons.chevron_right,
              color: theme.colorScheme.onSurface.withValues(alpha: 0.3),
            ),
          ],
        ),
      ),
    );
  }
}

/// 저장용 명함 이미지 압축. 2000px / JPEG q90 — 사용자 보관용으로
/// 작은 한글 글자/디테일 보존이 중요하므로 q80 → q90, 1200 → 2000 으로 상향.
/// Runs in a separate isolate via compute().
Uint8List _compressForUpload(Uint8List bytes) {
  final decoded = img.decodeImage(bytes);
  if (decoded == null) return bytes;

  var image = decoded;
  const maxDim = 2000;
  if (image.width > maxDim || image.height > maxDim) {
    if (image.width > image.height) {
      image = img.copyResize(image, width: maxDim);
    } else {
      image = img.copyResize(image, height: maxDim);
    }
  }

  return Uint8List.fromList(img.encodeJpg(image, quality: 90));
}