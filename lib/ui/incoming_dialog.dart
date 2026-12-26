import 'dart:typed_data';

import 'dart:async';

import 'package:flutter/material.dart';

import 'package:wraith_core/risk.dart';
import 'package:wraith_core/transfer.dart';
import 'package:wraith_core/util.dart';

import '../app/scope.dart';
import 'glass.dart';
import 'theme.dart';

/// Colour for one file's risk level, or null when there is nothing to flag.
Color? _riskColor(String name) => switch (assessRisk(name).level) {
      RiskLevel.danger => AppColors.danger,
      RiskLevel.caution => AppColors.amber,
      RiskLevel.none => null,
    };

/// The most serious risk across all files in a request.
Color? _worstRisk(Iterable<String> names) {
  Color? worst;
  for (final n in names) {
    final c = _riskColor(n);
    if (c == AppColors.danger) return AppColors.danger;
    if (c != null) worst = c;
  }
  return worst;
}

/// Shows the accept/decline dialog. Closes by itself if the request times out.
Future<void> showIncomingDialog(BuildContext context, IncomingRequest request,
    {Future<bool> Function(IncomingRequest r)? onAcceptSync}) async {
  final navigator = Navigator.of(context);
  var open = true;
  unawaited(request.decision.then((_) {
    if (open && navigator.mounted) {
      open = false;
      navigator.pop();
    }
  }));
  await showDialog<void>(
    context: context,
    barrierDismissible: false,
    barrierColor: Colors.black.withValues(alpha: 0.6),
    builder: (_) => _IncomingDialog(
      request: request,
      onAcceptSync: onAcceptSync,
      onDecide: (accept, trust, block) {
        if (!open) return;
        open = false;
        navigator.pop();
        request.respond(accept, trust: trust, block: block);
      },
    ),
  );
  open = false;
  request.respond(false); // no-op if already answered
}

class _IncomingDialog extends StatefulWidget {
  const _IncomingDialog({required this.request, required this.onDecide, this.onAcceptSync});

  final IncomingRequest request;
  final Future<bool> Function(IncomingRequest r)? onAcceptSync;
  final void Function(bool accept, bool trust, bool block) onDecide;

  @override
  State<_IncomingDialog> createState() => _IncomingDialogState();
}

class _IncomingDialogState extends State<_IncomingDialog> {
  bool _trust = false;

  @override
  Widget build(BuildContext context) {
    final r = widget.request;
    final shown = r.files.take(4).toList();
    final more = r.files.length - shown.length;
    final invite = r.syncInvite;
    final previews = AppScope.of(context).previewsShow ? r.previews : const <int, Uint8List>{};
    final label = invite != null
        ? 'incoming_sync'
        : r.chat
            ? 'incoming_chat'
            : r.text != null
                ? 'incoming_text'
                : 'incoming_transfer';
    return GlassDialog(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              IconBadge(icon: platformIcon(r.peerPlatform), color: platformColor(r.peerPlatform), size: 50),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(context.tr(label),
                        style: const TextStyle(color: AppColors.muted, fontSize: 11.5, fontWeight: FontWeight.w800, letterSpacing: 1.4)),
                    const SizedBox(height: 2),
                    Text(r.peerName,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 19, fontWeight: FontWeight.w900)),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Text('${groupFingerprint(r.fingerprint)} · ${r.peerAddress}',
              textDirection: TextDirection.ltr, style: kMono.copyWith(color: AppColors.muted, fontSize: 11.5)),
          const SizedBox(height: 16),
          if (r.trusted)
            Row(
              children: [
                const Icon(Icons.verified_user_rounded, color: AppColors.mint, size: 20),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(context.tr('trusted_proven'),
                      style: const TextStyle(color: AppColors.mint, fontWeight: FontWeight.w700)),
                ),
              ],
            )
          else
            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(vertical: 14, horizontal: 12),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(18),
                color: AppColors.amber.withValues(alpha: 0.07),
                border: Border.all(color: AppColors.amber.withValues(alpha: 0.35)),
              ),
              child: Column(
                children: [
                  // The one string in the app that has to be read digit by
                  // digit, so it scales down rather than clipping or wrapping
                  // at large system font sizes — and is announced digit by
                  // digit to a screen reader rather than as one number.
                  Semantics(
                    label: context.tr('sas_label'),
                    value: r.sas.split('').join(' '),
                    excludeSemantics: true,
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Text(formatSas(r.sas),
                          textDirection: TextDirection.ltr,
                          maxLines: 1,
                          style: kMono.copyWith(fontSize: 38, fontWeight: FontWeight.w900, letterSpacing: 6)),
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    context.tr('sas_hint_receiver'),
                    textAlign: TextAlign.center,
                    style: const TextStyle(color: AppColors.amber, fontSize: 12.5, fontWeight: FontWeight.w600),
                  ),
                ],
              ),
            ),
          const SizedBox(height: 16),
          if (invite != null)
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(14),
                color: AppColors.violet.withValues(alpha: 0.08),
                border: Border.all(color: AppColors.violet.withValues(alpha: 0.3)),
              ),
              child: Row(
                children: [
                  const Icon(Icons.folder_copy_rounded, color: AppColors.violet),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(context.tr('sync_invite_body', {'name': invite.name}),
                        style: const TextStyle(fontSize: 13.5, height: 1.4)),
                  ),
                ],
              ),
            ),
          if (previews.isNotEmpty) ...[
            SizedBox(
              height: 84,
              child: ListView(
                scrollDirection: Axis.horizontal,
                children: [
                  for (final e in previews.entries)
                    Padding(
                      padding: const EdgeInsetsDirectional.only(end: 8),
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(12),
                        child: Image.memory(
                          e.value,
                          height: 84,
                          // Decode at the size actually shown. The bytes come
                          // from a device that has not been accepted yet, and
                          // a 100 KB PNG can declare 12000x12000 pixels —
                          // ~576 MB of RGBA decoded on the UI isolate while
                          // this very dialog is being built.
                          cacheHeight: (84 * MediaQuery.devicePixelRatioOf(context)).round(),
                          fit: BoxFit.cover,
                          gaplessPlayback: true,
                          errorBuilder: (_, __, ___) => const SizedBox(
                            width: 84,
                            child: Icon(Icons.broken_image_rounded, color: AppColors.muted),
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
            const SizedBox(height: 10),
          ],
          if (r.text != null)
            Container(
              width: double.infinity,
              constraints: const BoxConstraints(maxHeight: 160),
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(14),
                color: Colors.black.withValues(alpha: 0.2),
                border: Border.all(color: Colors.white.withValues(alpha: 0.08)),
              ),
              child: SingleChildScrollView(
                child: Text(
                  r.text!.length > 1000 ? '${r.text!.substring(0, 1000)}…' : r.text!,
                  style: const TextStyle(fontSize: 13.5, height: 1.4),
                ),
              ),
            ),
          for (final f in shown)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 4),
              child: Row(
                children: [
                  Icon(fileIcon(f.name), size: 18, color: _riskColor(f.name) ?? AppColors.muted),
                  const SizedBox(width: 10),
                  // A sender controls this string and can make it thousands
                  // of characters long: one line, truncated in the middle so
                  // the extension stays visible, instead of a dialog that
                  // pushes Accept and Decline far below the fold.
                  Expanded(
                    child: Text(
                      f.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      softWrap: false,
                    ),
                  ),
                  Text(formatBytes(f.size), style: const TextStyle(color: AppColors.muted, fontSize: 12.5)),
                ],
              ),
            ),
          // Risk is assessed here, at the moment of consent, rather than only
          // when the file is later opened from inside the app.
          if (_worstRisk(r.files.map((f) => f.name)) != null)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Container(
                width: double.infinity,
                padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 12),
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(14),
                  color: _worstRisk(r.files.map((f) => f.name))!.withValues(alpha: 0.08),
                  border: Border.all(color: _worstRisk(r.files.map((f) => f.name))!.withValues(alpha: 0.4)),
                ),
                child: Row(
                  children: [
                    Icon(Icons.warning_amber_rounded, size: 18, color: _worstRisk(r.files.map((f) => f.name))),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        context.tr('risk_warning_incoming'),
                        style: TextStyle(
                          color: _worstRisk(r.files.map((f) => f.name)),
                          fontSize: 12.5,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          if (more > 0)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(context.tr('n_more', {'n': more}), style: const TextStyle(color: AppColors.muted, fontSize: 12.5)),
            ),
          if (r.files.isNotEmpty) ...[
            const SizedBox(height: 6),
            Text(context.tr('total', {'size': formatBytes(r.totalBytes)}),
                style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 13)),
          ],
          if (!r.trusted && invite == null) ...[
            const SizedBox(height: 10),
            InkWell(
              borderRadius: BorderRadius.circular(10),
              onTap: () => setState(() => _trust = !_trust),
              child: Row(
                children: [
                  Checkbox(value: _trust, onChanged: (v) => setState(() => _trust = v ?? false)),
                  Expanded(
                    child: Text(context.tr('trust_this'), style: const TextStyle(fontSize: 13)),
                  ),
                ],
              ),
            ),
          ],
          const SizedBox(height: 16),
          Row(
            children: [
              Expanded(
                child: GhostButton(
                  label: context.tr('decline'),
                  color: AppColors.danger,
                  expand: true,
                  onPressed: () => widget.onDecide(false, false, false),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: invite != null
                    ? GlowButton(
                        label: context.tr('sync_choose_folder'),
                        icon: Icons.folder_open_rounded,
                        expand: true,
                        // The picker opens over this dialog; accepting answers
                        // the request, which closes the dialog by itself.
                        onPressed: widget.onAcceptSync == null ? null : () => widget.onAcceptSync!(r),
                      )
                    : GlowButton(
                        label: context.tr('accept'),
                        icon: Icons.download_rounded,
                        expand: true,
                        onPressed: () => widget.onDecide(true, _trust, false),
                      ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Center(
            child: TextButton.icon(
              onPressed: () async {
                final confirmed = await showDialog<bool>(
                  context: context,
                  builder: (ctx) => GlassDialog(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(context.tr('block_confirm', {'name': r.peerName}), textAlign: TextAlign.center),
                        const SizedBox(height: 16),
                        Row(
                          children: [
                            Expanded(
                                child: GhostButton(
                                    label: context.tr('cancel'), expand: true, onPressed: () => Navigator.pop(ctx, false))),
                            const SizedBox(width: 12),
                            Expanded(
                              child: GhostButton(
                                label: context.tr('block'),
                                color: AppColors.danger,
                                expand: true,
                                onPressed: () => Navigator.pop(ctx, true),
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                );
                if (confirmed == true) widget.onDecide(false, false, true);
              },
              icon: const Icon(Icons.block_rounded, size: 16, color: AppColors.muted),
              label: Text(context.tr('block'), style: const TextStyle(color: AppColors.muted)),
            ),
          ),
        ],
      ),
    );
  }
}
