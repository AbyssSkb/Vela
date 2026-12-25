import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

import 'content_kind.dart';
import 'l10n/generated/app_localizations.dart';
import 'outbox.dart';
import 'page_layout.dart';
import 'src/rust/api/node.dart';

class OutboxPage extends StatelessWidget {
  const OutboxPage({
    super.key,
    required this.controller,
    required this.peerName,
  });

  final OutboxController controller;
  final String Function(String) peerName;

  @override
  Widget build(BuildContext context) {
    final t = AppLocalizations.of(context)!;
    final format = DateFormat.yMMMd(t.localeName).add_Hm();
    return Scaffold(
      body: ListenableBuilder(
        listenable: controller,
        builder: (context, _) {
          final entries = controller.entries;
          return PageLayout(
            header: PageHeader(
              t.outbox,
              actions: [
                if (controller.refreshFailed)
                  IconButton(
                    tooltip: t.retry,
                    onPressed: controller.refreshing
                        ? null
                        : controller.refresh,
                    icon: const Icon(Icons.refresh_rounded),
                  ),
              ],
            ),
            body: ListView.builder(
              padding: const EdgeInsets.fromLTRB(20, 8, 20, 24),
              itemCount: entries.length + 1,
              itemBuilder: (context, index) {
                if (index == 0) return _intro(context, t);
                final item = entries[index - 1];
                return _OutboxRow(
                  key: ValueKey(item.id),
                  controller: controller,
                  item: item,
                  peer: peerName(item.peerId),
                  format: format,
                );
              },
            ),
          );
        },
      ),
    );
  }

  Widget _intro(BuildContext context, AppLocalizations t) {
    if (!controller.attached || controller.refreshFailed) {
      return Semantics(
        liveRegion: true,
        child: PageStatus(
          icon: Icons.sync_problem_rounded,
          attention: true,
          title: controller.attached
              ? t.outboxRefreshFailed
              : t.diagnosticsStartupHelp,
          detail: t.outboxHint,
        ),
      );
    }
    if (controller.refreshing) {
      return LinearProgressIndicator(semanticsLabel: t.outbox);
    }
    if (controller.entries.isEmpty) {
      return PageStatus(
        icon: Icons.outbox_outlined,
        title: t.outboxEmpty,
        detail: t.outboxHint,
      );
    }
    final theme = Theme.of(context);
    return Text(
      t.outboxHint,
      style: theme.textTheme.bodyMedium?.copyWith(
        color: theme.colorScheme.onSurfaceVariant,
      ),
    );
  }
}

class _OutboxRow extends StatelessWidget {
  const _OutboxRow({
    super.key,
    required this.controller,
    required this.item,
    required this.peer,
    required this.format,
  });

  final OutboxController controller;
  final OutboxItem item;
  final String peer;
  final DateFormat format;

  // Only ordinary files have display names. Never preview text or clipboard
  // data, including in accessibility labels.
  String _content(AppLocalizations t) =>
      switch (TransferKind.fromWire(item.kind)) {
        TransferKind.file => item.name,
        TransferKind.batch => '${t.filesCount(item.count)} · ${item.name}',
        TransferKind.text => t.clipboardText,
        TransferKind.typedText => t.textContent,
        TransferKind.image => t.clipboardImage,
        TransferKind.clipboardFile => t.outboxClipboardFile,
      };

  String? _detail(AppLocalizations t) => switch (item.status) {
    'waiting' => switch (item.errorCode) {
      'network' => t.unreachable,
      'timeout' => t.transferTimedOut,
      'result_unknown' => t.outboxConfirming,
      _ => null,
    },
    'failed' => switch (item.errorCode) {
      'permission' || 'permission_denied' => t.transferPermissionDenied,
      'storage_full' || 'no_space' => t.transferStorageFull,
      'storage' || 'save_failed' => t.saveFailed,
      'source_changed' => t.transferSourceChanged,
      'network' => t.transferNetworkFailed,
      'timeout' => t.transferTimedOut,
      'node_closed' => t.transferNodeClosed,
      'result_unknown' => t.transferResultUnknown,
      _ => t.outboxReselect,
    },
    'expired' => t.outboxReselect,
    'unknown' => t.transferResultUnknown,
    _ => null,
  };

  String _time(BigInt ms) =>
      format.format(DateTime.fromMillisecondsSinceEpoch(ms.toInt()));

  String _size(BigInt bytes) {
    const units = ['B', 'KB', 'MB', 'GB', 'TB'];
    var size = bytes.toDouble();
    var unit = 0;
    while (size >= 1024 && unit < units.length - 1) {
      size /= 1024;
      unit++;
    }
    final decimals = unit > 0 && size < 10 ? 1 : 0;
    return '${size.toStringAsFixed(decimals)} ${units[unit]}';
  }

  @override
  Widget build(BuildContext context) {
    final t = AppLocalizations.of(context)!;
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final caption = theme.textTheme.bodySmall?.copyWith(
      color: colors.onSurfaceVariant,
    );
    final content = _content(t);
    final recipient = t.outboxRecipient(
      peer.isEmpty ? t.historyUnknownDevice : peer,
    );
    final progress = item.status == 'sending' && item.size > BigInt.zero
        ? item.done / item.size
        : null;
    final (status, icon, color) = switch (item.status) {
      'waiting' => (t.outboxWaiting, Icons.schedule_rounded, colors.primary),
      'sending' when progress == 1 => (
        t.outboxConfirming,
        Icons.schedule_rounded,
        colors.primary,
      ),
      'sending' => (t.outboxSending, Icons.upload_rounded, colors.primary),
      'delivered' => (
        t.outboxDelivered,
        Icons.done_all_rounded,
        colors.primary,
      ),
      'declined' => (t.outboxDeclined, Icons.block_rounded, colors.onSurface),
      'expired' => (
        t.outboxExpired,
        Icons.timer_off_outlined,
        colors.onSurface,
      ),
      'failed' => (t.sendFailed, Icons.error_outline_rounded, colors.error),
      _ => (t.outboxUnknown, Icons.help_outline_rounded, colors.onSurface),
    };
    final action = controller.actionFor(item.id);
    final error = switch (controller.errorFor(item.id)) {
      OutboxAction.cancel => t.outboxCancelFailed,
      OutboxAction.retry => t.outboxRetryFailed,
      OutboxAction.dismiss => t.outboxDismissFailed,
      null => null,
    };
    final size = _size(item.size);
    final bytes = progress == null ? size : '${_size(item.done)} / $size';
    final next = item.nextAttemptMs;

    Widget button(String label, Future<void> Function(String) run) =>
        TextButton(
          onPressed: action == null ? () => run(item.id) : null,
          child: Text(label, semanticsLabel: '$label · $recipient · $content'),
        );

    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: PageGroup(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 14, 16, 4),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Icon(icon, size: 20, color: color),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      status,
                      style: theme.textTheme.labelLarge?.copyWith(color: color),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Text(
                content,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodyLarge?.copyWith(
                  fontWeight: FontWeight.w600,
                ),
              ),
              Text(recipient, maxLines: 2, overflow: TextOverflow.ellipsis),
              const SizedBox(height: 4),
              Text(
                '$bytes · ${t.outboxAdded(_time(item.createdMs))}',
                style: caption,
              ),
              if (progress != null)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 8),
                  child: LinearProgressIndicator(
                    value: progress,
                    semanticsLabel:
                        '${t.outboxSending} · $recipient · $content',
                  ),
                ),
              if (_detail(t) case final detail?) Text(detail),
              if (item.status == 'waiting' && next != null)
                Text(t.outboxNextAttempt(_time(next)), style: caption),
              if (error != null)
                Semantics(
                  liveRegion: true,
                  child: Text(error, style: TextStyle(color: colors.error)),
                ),
              Wrap(
                alignment: WrapAlignment.end,
                spacing: 8,
                children: [
                  if (item.allows(OutboxAction.retry))
                    button(t.outboxRetryNow, controller.retry),
                  if (item.pending)
                    button(
                      action == OutboxAction.cancel ? t.cancelling : t.cancel,
                      controller.cancel,
                    )
                  else
                    button(t.removeRecord, controller.dismiss),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
