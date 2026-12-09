import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:fms/core/utils/user_message.dart';
import 'package:flutter/services.dart';
import 'package:get/get.dart';
import 'package:image_picker/image_picker.dart';

import '../../../core/dispatch/dispatch_api_client.dart';
import '../../../core/dispatch/dispatch_constants.dart';
import '../../../core/dispatch/dispatch_finish_draft.dart';
import '../../../core/theme/dispatch_palette.dart';
import '../../../core/widgets/detail_widgets.dart';
import '../controller/dispatch_jobs_controller.dart';
import '../service/dispatch_notice_service.dart';

/// Photos (≤ 5, ≤ 4 MB each, image only) + optional notes, then submit.
///
/// Palette-driven layout matching the profile / history / overview pages —
/// hairline app bar, section labels, bordered card blocks.
class DispatchFinishJobPage extends StatefulWidget {
  const DispatchFinishJobPage({
    super.key,
    required this.jobId,
    @visibleForTesting this.picker,
  });

  final int jobId;
  final ImagePicker? picker;

  /// True while a Finish form is on the stack. Anything that pops back to
  /// the map on its own (a tapped job push) checks it first: popUntil skips
  /// this page's "Discard this finish?" prompt.
  static bool isOpen = false;

  @override
  State<DispatchFinishJobPage> createState() => _DispatchFinishJobPageState();
}

class _DispatchFinishJobPageState extends State<DispatchFinishJobPage> {
  late final _picker = widget.picker ?? ImagePicker();
  final _notesCtrl = TextEditingController();
  final _meterCtrl = TextEditingController();
  final List<File> _photos = [];
  bool _submitting = false;

  DispatchNoticeController get _notices =>
      Get.find<DispatchNoticeController>();

  bool get _hasEnoughPhotos => _photos.length >= DispatchConstants.minPhotos;
  bool get _hasMeter => _meterCtrl.text.trim().isNotEmpty;
  bool get _canSubmit => _hasEnoughPhotos && _hasMeter && !_submitting;
  bool get _hasInput =>
      _photos.isNotEmpty || _hasMeter || _notesCtrl.text.trim().isNotEmpty;

  /// Back with a half-filled form asks first instead of silently dropping
  /// the photos, meter number and notes. Blocked outright mid-submit.
  Future<void> _onBack(bool didPop, Object? _) async {
    if (didPop || _submitting) return;
    if (!_hasInput) {
      Navigator.of(context).pop();
      return;
    }
    final discard = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Discard this finish?'),
        content: const Text(
          'Your photos, meter number and notes will be lost.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Keep editing'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Discard'),
          ),
        ],
      ),
    );
    if (discard == true && mounted) Navigator.of(context).pop();
  }

  @override
  void initState() {
    super.initState();
    DispatchFinishJobPage.isOpen = true;
    // Submit button reacts to meter input live (notes don't gate submit).
    _meterCtrl.addListener(_onMeterChanged);
    _notesCtrl.addListener(_saveTyped);
    _restoreDraft();
  }

  /// Android may kill the app while it is in the background, most often
  /// while the camera or gallery is up (#78). The draft is the form as it
  /// stands: saved on every change, and put back here on the next open,
  /// plus the capture image_picker kept for us.
  Future<void> _saveDraft() => DispatchFinishDraft(
        jobId: widget.jobId,
        photoPaths: [for (final f in _photos) f.path],
        meter: _meterCtrl.text,
        notes: _notesCtrl.text,
      ).save();

  Future<void> _restoreDraft() async {
    final draft = await DispatchFinishDraft.load();
    if (draft == null || draft.jobId != widget.jobId) return;
    // Counted, so the banner never claims a photo that did not come back.
    var lostPhotos = 0;
    for (final path in draft.photoPaths) {
      final file = File(path);
      file.existsSync() ? _photos.add(file) : lostPhotos++;
    }
    _meterCtrl.text = draft.meter;
    _notesCtrl.text = draft.notes;
    if (!mounted) return;
    // The form first; the lost capture follows once the plugin answers.
    setState(() {});
    try {
      final lost = await _picker.retrieveLostData();
      for (final x in lost.files ?? const <XFile>[]) {
        if (_photos.length >= DispatchConstants.maxPhotos) break;
        var added = false;
        try {
          added = await _maybeAdd(File(x.path), quiet: true);
        } on FileSystemException {
          // The capture was cleared from the cache before we got to it.
        }
        if (!added) lostPhotos++;
      }
      if (lost.exception != null) lostPhotos++;
    } catch (_) {
      // Not Android, or nothing kept — the draft alone is still worth having.
    }
    if (!mounted) return;
    setState(() {});
    unawaited(_saveDraft());
    _notices.info(switch (lostPhotos) {
      0 => 'Your photos and notes were restored.',
      1 => 'Your notes were restored, but 1 photo was lost. '
          'Please take it again.',
      _ => 'Your notes were restored, but $lostPhotos photos were lost. '
          'Please take them again.',
    });
  }

  void _onMeterChanged() {
    if (!mounted) return;
    setState(() {});
    _saveTyped();
  }

  /// A text field notifies for a tap (focus, cursor) as it does for typing;
  /// only a change of text is worth a save. An empty draft would reopen this
  /// form at the next start and announce a restore of nothing.
  String _typed = '\n';
  void _saveTyped() {
    final typed = '${_meterCtrl.text}\n${_notesCtrl.text}';
    if (typed == _typed) return;
    _typed = typed;
    _saveDraft();
  }

  @override
  void dispose() {
    DispatchFinishJobPage.isOpen = false;
    _meterCtrl.removeListener(_onMeterChanged);
    _notesCtrl.removeListener(_saveTyped);
    _notesCtrl.dispose();
    _meterCtrl.dispose();
    // Submit, Discard or an empty Back all end here: the draft is done with.
    unawaited(DispatchFinishDraft.clear());
    super.dispose();
  }

  Future<void> _pick(ImageSource source) async {
    if (_photos.length >= DispatchConstants.maxPhotos) {
      _notices.info('Maximum ${DispatchConstants.maxPhotos} photos.');
      return;
    }
    await _saveDraft();
    try {
      if (source == ImageSource.gallery) {
        final picked = await _picker.pickMultiImage(
          maxWidth: 2048,
          imageQuality: 85,
        );
        for (final x in picked) {
          if (_photos.length >= DispatchConstants.maxPhotos) break;
          await _maybeAdd(File(x.path));
        }
      } else {
        final x = await _picker.pickImage(
          source: source,
          maxWidth: 2048,
          imageQuality: 85,
        );
        if (x != null) await _maybeAdd(File(x.path));
      }
      // Gone while the picker was up (sign-out, session expiry): the draft
      // was cleared on the way out and must not come back for the next rider.
      if (!mounted) return;
      setState(() {});
      await _saveDraft();
    } catch (e) {
      // Usually a denied camera or photos permission.
      _notices.error(
        "Couldn't open the camera or gallery. "
        'Allow camera and photo access in Settings and try again.',
      );
    }
  }

  /// Adds [file] unless it is over the size limit; says why unless [quiet].
  /// Returns whether it was added.
  Future<bool> _maybeAdd(File file, {bool quiet = false}) async {
    final size = file.lengthSync();
    if (size > DispatchConstants.maxPhotoBytes) {
      if (!quiet) {
        _notices.info(
          '${file.uri.pathSegments.last} is over '
          '${(DispatchConstants.maxPhotoBytes / 1024 / 1024).toStringAsFixed(0)} MB.',
        );
      }
      return false;
    }
    _photos.add(file);
    return true;
  }

  Future<void> _submit() async {
    if (!_hasEnoughPhotos) {
      _notices.info(
        'Add at least ${DispatchConstants.minPhotos} photos.',
      );
      return;
    }
    if (!_hasMeter) {
      _notices.info('Enter the meter number.');
      return;
    }
    setState(() => _submitting = true);
    try {
      final meter = _meterCtrl.text.trim();
      await Get.find<DispatchJobsController>().finishJob(
        widget.jobId,
        notes: _notesCtrl.text.trim().isEmpty ? null : _notesCtrl.text.trim(),
        meterNumber: meter.isEmpty ? null : meter,
        photos: _photos,
      );
      if (!mounted) return;
      _notices.success('Job finished.');
      Navigator.of(context).pop(true);
    } on DispatchQueuedException {
      if (!mounted) return;
      _notices.info('Saved offline. Will sync when online.');
      Navigator.of(context).pop(true);
    } on DispatchApiException catch (e) {
      if (!mounted) return;
      if (e.isConflict) {
        _notices.info(userMessage(e));
      } else {
        _notices.error(userMessage(e));
      }
    } catch (e) {
      if (!mounted) return;
      _notices.error(userMessage(e));
    } finally {
      if (mounted) setState(() => _submitting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: _onBack,
      child: DetailScaffold(
        title: 'Finish job',
        body: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(16, 20, 16, 28),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const _SectionLabel('Proof of work'),
              _PhotoGrid(
                photos: _photos,
                onRemove: (f) {
                  setState(() => _photos.remove(f));
                  _saveDraft();
                },
              ),
              const SizedBox(height: 12),
              Row(
                children: [
                  Expanded(
                    child: _PhotoPickButton(
                      icon: Icons.photo_camera_outlined,
                      label: 'Camera',
                      onPressed: _submitting
                          ? null
                          : () => _pick(ImageSource.camera),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: _PhotoPickButton(
                      icon: Icons.photo_library_outlined,
                      label: 'Gallery',
                      onPressed: _submitting
                          ? null
                          : () => _pick(ImageSource.gallery),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              _PhotoCounter(
                count: _photos.length,
                min: DispatchConstants.minPhotos,
                max: DispatchConstants.maxPhotos,
              ),
              const SizedBox(height: 22),
              const _SectionLabel('Meter number'),
              _PaletteTextField(
                controller: _meterCtrl,
                hint: 'Enter meter reading',
                maxLength: 64,
                inputFormatters: [LengthLimitingTextInputFormatter(64)],
              ),
              const SizedBox(height: 22),
              const _SectionLabel('Notes (optional)'),
              _PaletteTextField(
                controller: _notesCtrl,
                hint: 'Add a note about this job',
                maxLines: 4,
                maxLength: DispatchConstants.maxNotesLength,
                inputFormatters: [
                  LengthLimitingTextInputFormatter(
                    DispatchConstants.maxNotesLength,
                  ),
                ],
              ),
              const SizedBox(height: 26),
              SizedBox(
                height: 50,
                child: FilledButton.icon(
                  style: FilledButton.styleFrom(
                    backgroundColor: DispatchColors.brand,
                    foregroundColor: DispatchColors.onBrand,
                    disabledBackgroundColor:
                        DispatchColors.brand.withValues(alpha: 0.4),
                    disabledForegroundColor:
                        DispatchColors.onBrand.withValues(alpha: 0.8),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(12),
                    ),
                    textStyle: Theme.of(context).textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  onPressed: _canSubmit ? _submit : null,
                  icon: _submitting
                      ? const SizedBox(
                          height: 18,
                          width: 18,
                          child: CircularProgressIndicator(
                            strokeWidth: 2.2,
                            color: DispatchColors.onBrand,
                          ),
                        )
                      : const Icon(Icons.check, size: 20),
                  label: const Text('Finish job'),
                ),
              ),
              if (!_hasEnoughPhotos || !_hasMeter) ...[
                const SizedBox(height: 10),
                _MissingRequirementsHint(
                  needsPhotos: !_hasEnoughPhotos,
                  needsMeter: !_hasMeter,
                  minPhotos: DispatchConstants.minPhotos,
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// Small all-caps section heading — matches the profile / history pages.
class _SectionLabel extends StatelessWidget {
  const _SectionLabel(this.text);
  final String text;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(left: 4, bottom: 8),
      child: Text(
        text.toUpperCase(),
        style: Theme.of(context).textTheme.labelSmall?.copyWith(
          letterSpacing: 0.6,
        ),
      ),
    );
  }
}

/// Tiny "n/max photos" indicator that turns green once the rider has reached
/// the minimum, so the gating threshold is obvious.
class _PhotoCounter extends StatelessWidget {
  const _PhotoCounter({
    required this.count,
    required this.min,
    required this.max,
  });

  final int count;
  final int min;
  final int max;

  @override
  Widget build(BuildContext context) {
    final palette = context.dispatch;
    final met = count >= min;
    return Row(
      children: [
        Icon(
          met ? Icons.check_circle : Icons.info_outline,
          size: 14,
          color: met ? Theme.of(context).colorScheme.primary : palette.subtle,
        ),
        const SizedBox(width: 6),
        Text(
          '$count/$max photos',
          style: Theme.of(context).textTheme.bodySmall?.copyWith(
            color: met ? Theme.of(context).colorScheme.primary : palette.subtle,
            fontWeight: FontWeight.w600,
          ),
        ),
        const SizedBox(width: 6),
        Text(
          '(min $min)',
          style: Theme.of(context).textTheme.bodySmall,
        ),
      ],
    );
  }
}

/// Subtle reminder shown beneath the submit button explaining which
/// requirements are not yet met. Replaces the silent disabled state.
class _MissingRequirementsHint extends StatelessWidget {
  const _MissingRequirementsHint({
    required this.needsPhotos,
    required this.needsMeter,
    required this.minPhotos,
  });

  final bool needsPhotos;
  final bool needsMeter;
  final int minPhotos;

  @override
  Widget build(BuildContext context) {
    final palette = context.dispatch;
    final missing = <String>[
      if (needsPhotos) 'at least $minPhotos photos',
      if (needsMeter) 'a meter number',
    ];
    if (missing.isEmpty) return const SizedBox.shrink();
    final text = 'Add ${missing.join(' and ')} to finish this job.';
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Icon(Icons.info_outline, size: 14, color: palette.subtle),
        const SizedBox(width: 6),
        Expanded(
          child: Text(
            text,
            style: Theme.of(context).textTheme.bodySmall?.copyWith(
              height: 1.3,
            ),
          ),
        ),
      ],
    );
  }
}

/// A palette-styled outlined button used for the camera / gallery pickers.
class _PhotoPickButton extends StatelessWidget {
  const _PhotoPickButton({
    required this.icon,
    required this.label,
    required this.onPressed,
  });

  final IconData icon;
  final String label;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    final palette = context.dispatch;
    final disabled = onPressed == null;
    final tint = disabled
        ? palette.subtle
        : DispatchColors.brand;
    return SizedBox(
      height: 44,
      child: OutlinedButton.icon(
        onPressed: onPressed,
        style: OutlinedButton.styleFrom(
          foregroundColor: tint,
          side: BorderSide(color: palette.cardBorder),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(10),
          ),
          textStyle: Theme.of(context).textTheme.titleSmall,
        ),
        icon: Icon(icon, size: 18),
        label: Text(label),
      ),
    );
  }
}

/// A palette-styled `TextField`.
class _PaletteTextField extends StatelessWidget {
  const _PaletteTextField({
    required this.controller,
    required this.hint,
    this.maxLines = 1,
    this.maxLength,
    this.inputFormatters,
  });

  final TextEditingController controller;
  final String hint;
  final int maxLines;
  final int? maxLength;
  final List<TextInputFormatter>? inputFormatters;

  @override
  Widget build(BuildContext context) {
    final palette = context.dispatch;
    return TextField(
      controller: controller,
      maxLines: maxLines,
      maxLength: maxLength,
      inputFormatters: inputFormatters,
      cursorColor: DispatchColors.brand,
      style: Theme.of(context).textTheme.bodyMedium?.copyWith(
        color: palette.ink,
      ),
      decoration: InputDecoration(
        counterStyle: Theme.of(context).textTheme.labelSmall?.copyWith(
          fontWeight: FontWeight.w400,
        ),
        hintText: hint,
        hintStyle: Theme.of(context).textTheme.bodyMedium,
        filled: true,
        fillColor: palette.pageSurface,
        isDense: true,
        contentPadding:
            const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(10),
          borderSide: BorderSide(color: palette.cardBorder),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(10),
          borderSide: BorderSide(color: palette.cardBorder),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(10),
          borderSide: const BorderSide(color: DispatchColors.brand, width: 1.5),
        ),
      ),
    );
  }
}

class _PhotoGrid extends StatelessWidget {
  const _PhotoGrid({required this.photos, required this.onRemove});
  final List<File> photos;
  final void Function(File) onRemove;

  @override
  Widget build(BuildContext context) {
    final palette = context.dispatch;
    if (photos.isEmpty) {
      return Container(
        height: 96,
        decoration: BoxDecoration(
          color: palette.pageSurface,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: palette.cardBorder),
        ),
        alignment: Alignment.center,
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(Icons.image_outlined, size: 28, color: palette.subtle),
            const SizedBox(height: 6),
            Text(
              'No photos yet',
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ],
        ),
      );
    }
    return GridView.builder(
      shrinkWrap: true,
      physics: const NeverScrollableScrollPhysics(),
      itemCount: photos.length,
      gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: 3,
        crossAxisSpacing: 8,
        mainAxisSpacing: 8,
      ),
      itemBuilder: (context, i) {
        final f = photos[i];
        return Stack(
          fit: StackFit.expand,
          children: [
            ClipRRect(
              borderRadius: BorderRadius.circular(10),
              child: Image.file(f, fit: BoxFit.cover),
            ),
            // 48dp target in the corner; the 22px badge keeps its 4px inset.
            Positioned(
              top: 0,
              right: 0,
              child: IconButton(
                tooltip: 'Remove photo',
                onPressed: () => onRemove(f),
                alignment: Alignment.topRight,
                padding: const EdgeInsets.all(4),
                constraints:
                    const BoxConstraints.tightFor(width: 48, height: 48),
                icon: const DecoratedBox(
                  decoration: BoxDecoration(
                    color: Colors.black54,
                    shape: BoxShape.circle,
                  ),
                  child: Padding(
                    padding: EdgeInsets.all(4),
                    child: Icon(Icons.close, size: 14, color: Colors.white),
                  ),
                ),
              ),
            ),
          ],
        );
      },
    );
  }
}
