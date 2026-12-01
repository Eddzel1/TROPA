import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';

import '../core/design_system.dart';
import '../core/image_compress.dart';
import '../core/motion.dart';
import '../core/ph_time.dart';
import '../models/models.dart';
import '../providers/auth_provider.dart';
import '../providers/voter_provider.dart';
import '../views/settings/settings_common.dart' show confirmAction;
import 'form_fields.dart';

/// Tropa Finder: puts [voter] on the blocklist (HOLD) with a reason and an optional evidence photo.
/// The photo is compressed on the device before upload. Returns true once blocklisted.
Future<bool> showBlocklistVoterDialog(BuildContext context, Voter voter) async =>
    await showTropaDialog<bool>(context: context, builder: (_) => _BlocklistVoterDialog(voter: voter)) ?? false;

/// Tropa Finder: why [voter] is on HOLD, with the evidence photo; admins can remove them.
Future<void> showBlocklistDetailsDialog(BuildContext context, Voter voter) =>
    showTropaDialog<void>(context: context, builder: (_) => _BlocklistDetailsDialog(voter: voter));

String _kb(int bytes) =>
    bytes >= 1024 * 1024 ? '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB' : '${(bytes / 1024).ceil()} KB';

class _BlocklistVoterDialog extends ConsumerStatefulWidget {
  final Voter voter;
  const _BlocklistVoterDialog({required this.voter});

  @override
  ConsumerState<_BlocklistVoterDialog> createState() => _BlocklistVoterDialogState();
}

class _BlocklistVoterDialogState extends ConsumerState<_BlocklistVoterDialog> {
  final _reasonCtrl = TextEditingController(text: 'DUAL PRECINCT REGISTRATION HOLD');
  Uint8List? _photo;
  int? _originalSize;
  bool _compressing = false;
  bool _saving = false;
  String? _error;

  @override
  void dispose() {
    _reasonCtrl.dispose();
    super.dispose();
  }

  Future<void> _pickPhoto() async {
    final result = await FilePicker.platform.pickFiles(
      type: FileType.custom,
      allowedExtensions: ['jpg', 'jpeg', 'png'],
      withData: true,
    );
    final raw = result?.files.first.bytes;
    if (raw == null) return;
    setState(() {
      _compressing = true;
      _error = null;
    });
    try {
      final compressed = await compressPhoto(raw, maxSide: 1280);
      if (!mounted) return;
      setState(() {
        _photo = compressed;
        _originalSize = raw.length;
      });
    } catch (_) {
      if (mounted) setState(() => _error = 'That photo could not be read. Try a different JPG or PNG.');
    } finally {
      if (mounted) setState(() => _compressing = false);
    }
  }

  Future<void> _save() async {
    final reason = _reasonCtrl.text.trim();
    if (reason.isEmpty) {
      setState(() => _error = 'Enter the reason for blocklisting.');
      return;
    }
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      String? photoPath;
      if (_photo != null) {
        photoPath = await ref
            .read(supabaseServiceProvider)
            .uploadBlocklistPhoto(voterId: widget.voter.id, bytes: _photo!);
      }
      await ref.read(voterNotifierProvider.notifier).flagVoter(widget.voter.id, reason, photoPath: photoPath);
      if (mounted) Navigator.pop(context, true);
    } catch (e) {
      if (mounted) {
        setState(() {
          _saving = false;
          _error = 'Could not blocklist: ${e.toString().replaceFirst('Exception: ', '')}'
              '${_photo != null ? '. Remove the photo to blocklist offline.' : ''}';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final errorCol = TropaColors.errorOf(context);
    final textCol = TropaColors.textHigh(context);
    final subtextCol = TropaColors.textMedium(context);
    final borderCol = TropaColors.borderOf(context);
    final busy = _saving || _compressing;

    return AlertDialog(
      backgroundColor: TropaColors.cardOf(context),
      title: Text('Blocklist Voter', style: TropaText.dialogTitle(errorCol)),
      content: SizedBox(
        width: 440,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(widget.voter.fullName, style: TropaText.bodyStrong(textCol)),
              Text(
                [widget.voter.purok, widget.voter.barangay, widget.voter.lgu]
                    .where((x) => (x ?? '').trim().isNotEmpty)
                    .join(', '),
                style: TropaText.meta(subtextCol),
              ),
              const SizedBox(height: 6),
              Text('Blocklisted voters show HOLD in Tropa Finder on every device.',
                  style: TropaText.caption(subtextCol)),
              const SizedBox(height: 16),
              LabeledField(
                label: 'Reason *',
                child: TextField(
                  controller: _reasonCtrl,
                  enabled: !busy,
                  maxLines: 3,
                  minLines: 1,
                  inputFormatters: const [UpperCaseFormatter()],
                  textCapitalization: TextCapitalization.characters,
                  style: TropaStyles.fieldText(context),
                  decoration: TropaStyles.formField(context),
                ),
              ),
              const SizedBox(height: 16),
              LabeledField(
                label: 'Evidence photo (optional)',
                child: _photo == null
                    ? OutlinedButton.icon(
                        style: TropaStyles.secondaryAction(context),
                        icon: _compressing
                            ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                            : const Icon(Icons.add_a_photo_outlined, size: 18),
                        label: Text(_compressing ? 'Compressing…' : 'Attach photo'),
                        onPressed: busy ? null : _pickPhoto,
                      )
                    : Container(
                        padding: const EdgeInsets.all(8),
                        decoration: BoxDecoration(
                          border: Border.all(color: borderCol),
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: Row(
                          children: [
                            ClipRRect(
                              borderRadius: BorderRadius.circular(6),
                              child: Image.memory(_photo!, width: 72, height: 72, fit: BoxFit.cover),
                            ),
                            const SizedBox(width: 12),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text('Photo attached', style: TropaText.bodyStrong(textCol)),
                                  Text(
                                    'Compressed to ${_kb(_photo!.length)}'
                                    '${_originalSize != null ? ' (from ${_kb(_originalSize!)})' : ''}',
                                    style: TropaText.meta(subtextCol),
                                  ),
                                ],
                              ),
                            ),
                            IconButton(
                              tooltip: 'Replace photo',
                              icon: const Icon(Icons.swap_horiz, size: 20),
                              onPressed: busy ? null : _pickPhoto,
                            ),
                            IconButton(
                              tooltip: 'Remove photo',
                              icon: Icon(Icons.close, size: 20, color: subtextCol),
                              onPressed: busy ? null : () => setState(() => _photo = null),
                            ),
                          ],
                        ),
                      ),
              ),
              if (_error != null) ...[
                const SizedBox(height: 12),
                Text(_error!, style: TropaText.meta(errorCol)),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(onPressed: _saving ? null : () => Navigator.pop(context, false), child: const Text('Cancel')),
        ElevatedButton.icon(
          style: ElevatedButton.styleFrom(backgroundColor: errorCol, foregroundColor: TropaColors.onErrorOf(context)),
          icon: _saving
              ? SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(strokeWidth: 2, color: TropaColors.onErrorOf(context)))
              : const Icon(Icons.block, size: 18),
          label: const Text('Blocklist'),
          onPressed: busy ? null : _save,
        ),
      ],
    );
  }
}

class _BlocklistDetailsDialog extends ConsumerStatefulWidget {
  final Voter voter;
  const _BlocklistDetailsDialog({required this.voter});

  @override
  ConsumerState<_BlocklistDetailsDialog> createState() => _BlocklistDetailsDialogState();
}

class _BlocklistDetailsDialogState extends ConsumerState<_BlocklistDetailsDialog> {
  late final Future<List<VoterFlag>> _flags =
      ref.read(supabaseServiceProvider).getVoterFlags(widget.voter.id).catchError((_) => <VoterFlag>[]);
  bool _removing = false;
  String? _error;

  Future<void> _remove() async {
    final ok = await confirmAction(
      context,
      title: 'Remove from blocklist?',
      message: '${widget.voter.fullName} will no longer show HOLD in Tropa Finder.',
      confirmLabel: 'Remove',
      destructive: true,
    );
    if (!ok || !mounted) return;
    setState(() {
      _removing = true;
      _error = null;
    });
    try {
      await ref.read(voterNotifierProvider.notifier).unflagVoter(widget.voter.id);
      if (!mounted) return;
      final messenger = ScaffoldMessenger.of(context);
      Navigator.pop(context);
      messenger.showSnackBar(SnackBar(content: Text('${widget.voter.fullName} removed from the blocklist')));
    } catch (e) {
      if (mounted) {
        setState(() {
          _removing = false;
          _error = 'Could not remove: $e';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final errorCol = TropaColors.errorOf(context);
    final textCol = TropaColors.textHigh(context);
    final subtextCol = TropaColors.textMedium(context);
    final isAdmin = ref.watch(canPermissionProvider(AppPermissions.systemAdmin));

    return AlertDialog(
      backgroundColor: TropaColors.cardOf(context),
      title: Row(
        children: [
          Expanded(child: Text('Blocklisted Voter', style: TropaText.dialogTitle(errorCol))),
          const TropaBadge('HOLD', color: TropaColors.error),
        ],
      ),
      content: SizedBox(
        width: 600,
        child: SingleChildScrollView(
          child: FutureBuilder<List<VoterFlag>>(
            future: _flags,
            builder: (context, snap) {
              final flags = snap.data ?? const <VoterFlag>[];
              return Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(widget.voter.fullName, style: TropaText.bodyStrong(textCol)),
                  Text(
                    [widget.voter.purok, widget.voter.barangay, widget.voter.lgu]
                        .where((x) => (x ?? '').trim().isNotEmpty)
                        .join(', '),
                    style: TropaText.meta(subtextCol),
                  ),
                  const SizedBox(height: 16),
                  if (snap.connectionState != ConnectionState.done)
                    const Center(child: Padding(padding: EdgeInsets.all(16), child: CircularProgressIndicator()))
                  else if (flags.isEmpty)
                    // Flagged on the server, but the entry hasn't synced to this device yet.
                    LabeledField(
                      label: 'Reason',
                      child: Text(widget.voter.flagReason ?? '—', style: TropaText.body(textCol)),
                    )
                  else
                    for (final f in flags) _FlagEntry(flag: f),
                  if (_error != null) ...[
                    const SizedBox(height: 12),
                    Text(_error!, style: TropaText.meta(errorCol)),
                  ],
                ],
              );
            },
          ),
        ),
      ),
      actions: [
        if (isAdmin)
          TextButton.icon(
            style: TextButton.styleFrom(foregroundColor: errorCol),
            icon: _removing
                ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                : const Icon(Icons.remove_circle_outline, size: 18),
            label: const Text('Remove from blocklist'),
            onPressed: _removing ? null : _remove,
          ),
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('Close')),
      ],
    );
  }
}

/// One blocklist entry: reason, who and when, and the evidence photo (loaded on demand).
class _FlagEntry extends ConsumerStatefulWidget {
  final VoterFlag flag;
  const _FlagEntry({required this.flag});

  @override
  ConsumerState<_FlagEntry> createState() => _FlagEntryState();
}

class _FlagEntryState extends ConsumerState<_FlagEntry> {
  late final Future<String>? _photoUrl = widget.flag.photoPath == null
      ? null
      : ref.read(supabaseServiceProvider).blocklistPhotoUrl(widget.flag.photoPath!);

  @override
  Widget build(BuildContext context) {
    final flag = widget.flag;
    final textCol = TropaColors.textHigh(context);
    final subtextCol = TropaColors.textMedium(context);
    final chipBg = TropaColors.chipOf(context);
    final when = flag.createdAt == null ? null : formatPh(DateFormat('MMM d, y · h:mm a'), flag.createdAt!);
    final by = [if (flag.flaggedBy != null) flag.flaggedBy!, if (when != null) when].join(' · ');

    return Padding(
      padding: const EdgeInsets.only(bottom: 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // The evidence comes first and whole (letterboxed, never cropped); click to zoom.
          if (_photoUrl != null) ...[
            FutureBuilder<String>(
              future: _photoUrl,
              builder: (context, snap) {
                Widget frame(Widget child) => Container(
                      height: _photoHeight,
                      width: double.infinity,
                      decoration: BoxDecoration(color: chipBg, borderRadius: BorderRadius.circular(10)),
                      alignment: Alignment.center,
                      clipBehavior: Clip.antiAlias,
                      child: child,
                    );
                if (snap.hasError) {
                  return frame(Text('Photo needs an internet connection', style: TropaText.meta(subtextCol)));
                }
                if (!snap.hasData) return frame(const CircularProgressIndicator());
                final url = snap.data!;
                return Tooltip(
                  message: 'Click to zoom',
                  child: MouseRegion(
                    cursor: SystemMouseCursors.zoomIn,
                    child: GestureDetector(
                      onTap: () => showBlocklistPhotoViewer(context, url),
                      child: frame(Stack(
                        fit: StackFit.expand,
                        children: [
                          Image.network(
                            url,
                            fit: BoxFit.contain,
                            loadingBuilder: (_, child, progress) =>
                                progress == null ? child : const Center(child: CircularProgressIndicator()),
                            errorBuilder: (_, __, ___) => Center(
                                child: Text('Photo could not be loaded', style: TropaText.meta(subtextCol))),
                          ),
                          Positioned(
                            right: 8,
                            bottom: 8,
                            child: Container(
                              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                              decoration: BoxDecoration(
                                color: Colors.black.withValues(alpha: 0.55),
                                borderRadius: BorderRadius.circular(14),
                              ),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  const Icon(Icons.zoom_in, size: 14, color: Colors.white),
                                  const SizedBox(width: 4),
                                  Text('Zoom', style: TropaText.caption(Colors.white)),
                                ],
                              ),
                            ),
                          ),
                        ],
                      )),
                    ),
                  ),
                );
              },
            ),
            const SizedBox(height: 12),
          ],
          LabeledField(
            label: 'Reason',
            child: Text(flag.reason ?? '—', style: TropaText.bodyStrong(textCol)),
          ),
          if (by.isNotEmpty) ...[
            const SizedBox(height: 4),
            Text('Blocklisted by $by', style: TropaText.caption(subtextCol)),
          ],
        ],
      ),
    );
  }

  static const double _photoHeight = 340;
}

/// Full-size view of a blocklist evidence photo: zoom with the buttons, the mouse wheel or a pinch,
/// double-click to zoom in on a spot (again to fit), and drag to pan.
Future<void> showBlocklistPhotoViewer(BuildContext context, String url) =>
    showTropaDialog<void>(context: context, builder: (_) => _PhotoViewer(url: url));

class _PhotoViewer extends StatefulWidget {
  final String url;
  const _PhotoViewer({required this.url});

  @override
  State<_PhotoViewer> createState() => _PhotoViewerState();
}

class _PhotoViewerState extends State<_PhotoViewer> {
  static const double _minScale = 1, _maxScale = 8, _step = 1.5;
  final _ctrl = TransformationController();
  Size _viewport = Size.zero;
  Offset? _doubleTapAt;

  double get _scale => _ctrl.value.getMaxScaleOnAxis();

  @override
  void initState() {
    super.initState();
    _ctrl.addListener(_onChange);
  }

  void _onChange() => setState(() {});

  @override
  void dispose() {
    _ctrl.removeListener(_onChange);
    _ctrl.dispose();
    super.dispose();
  }

  /// Zooms to [target] keeping the viewport point [at] (default: the centre) in place.
  void _zoomTo(double target, [Offset? at]) {
    final s = target.clamp(_minScale, _maxScale) / _scale;
    if (s == 1) return;
    if (target <= _minScale) {
      _ctrl.value = Matrix4.identity();
      return;
    }
    final c = at ?? _viewport.center(Offset.zero);
    _ctrl.value = Matrix4.translationValues(c.dx, c.dy, 0)
        .multiplied(Matrix4.diagonal3Values(s, s, 1))
        .multiplied(Matrix4.translationValues(-c.dx, -c.dy, 0))
        .multiplied(_ctrl.value);
  }

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    const fg = Colors.white;
    Widget tool(IconData icon, String tip, VoidCallback? onTap) => IconButton(
          tooltip: tip,
          icon: Icon(icon, size: 20),
          color: fg,
          disabledColor: fg.withValues(alpha: 0.3),
          onPressed: onTap,
        );

    return Dialog(
      backgroundColor: Colors.black,
      insetPadding: EdgeInsets.all(size.width < 600 ? 8 : 32),
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
      child: SizedBox(
        width: size.width,
        height: size.height,
        child: Column(
          children: [
            Expanded(
              child: LayoutBuilder(builder: (context, constraints) {
                _viewport = constraints.biggest;
                return GestureDetector(
                  onDoubleTapDown: (d) => _doubleTapAt = d.localPosition,
                  onDoubleTap: () => _scale > 1.01 ? _zoomTo(_minScale) : _zoomTo(2.5, _doubleTapAt),
                  child: InteractiveViewer(
                    transformationController: _ctrl,
                    minScale: _minScale,
                    maxScale: _maxScale,
                    child: SizedBox(
                      width: constraints.maxWidth,
                      height: constraints.maxHeight,
                      child: Image.network(
                        widget.url,
                        fit: BoxFit.contain,
                        loadingBuilder: (_, child, progress) => progress == null
                            ? child
                            : const Center(child: CircularProgressIndicator(color: fg)),
                        errorBuilder: (_, __, ___) =>
                            Center(child: Text('Photo could not be loaded', style: TropaText.meta(fg))),
                      ),
                    ),
                  ),
                );
              }),
            ),
            Container(
              color: Colors.black,
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
              child: Row(
                children: [
                  tool(Icons.zoom_out, 'Zoom out', _scale > _minScale + 0.01 ? () => _zoomTo(_scale / _step) : null),
                  SizedBox(
                    width: 52,
                    child: Text('${(_scale * 100).round()}%',
                        textAlign: TextAlign.center, style: TropaText.meta(fg)),
                  ),
                  tool(Icons.zoom_in, 'Zoom in', _scale < _maxScale - 0.01 ? () => _zoomTo(_scale * _step) : null),
                  tool(Icons.fit_screen_outlined, 'Fit to screen',
                      _scale > _minScale + 0.01 ? () => _zoomTo(_minScale) : null),
                  const Spacer(),
                  Flexible(
                    child: Text('Scroll or pinch to zoom · drag to pan · double-click to zoom in',
                        overflow: TextOverflow.ellipsis, style: TropaText.caption(fg.withValues(alpha: 0.6))),
                  ),
                  const SizedBox(width: 8),
                  tool(Icons.close, 'Close', () => Navigator.pop(context)),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
