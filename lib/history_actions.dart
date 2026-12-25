import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'app_platform.dart';
import 'clipboard_content.dart';
import 'l10n/generated/app_localizations.dart';
import 'notice.dart';
import 'received_storage.dart';
import 'transfer_history.dart';
import 'transfer_history_store.dart';

class HistoryActions {
  HistoryActions(
    this.context,
    this.historyStore,
    this.receivedStorage,
    this.clipboard,
    this.restoreReceivedFolder,
    this._message,
  );

  final BuildContext context;
  final TransferHistoryStore historyStore;
  final ReceivedStorage receivedStorage;
  final PlatformClipboard clipboard;
  final Future<void> Function(String) restoreReceivedFolder;
  final void Function(String, {required NoticeKind kind}) _message;
  AppLocalizations get t => AppLocalizations.of(context)!;
  bool get mounted => context.mounted;

  Future<void> _removeHistory(
    Iterable<TransferRecord> records, {
    bool deleteFiles = false,
  }) async {
    final failed = await historyStore.remove(
      records,
      deleteFiles: deleteFiles,
      deleteFile: receivedStorage.delete,
    );
    if (failed) throw StateError(t.deleteFilesFailed);
  }

  Future<void> openLink(String url) async {
    try {
      await AppPlatform.openLink(url);
    } catch (_) {
      if (mounted) _message(t.openLinkFailed, kind: NoticeKind.error);
    }
  }

  Future<void> showText(
    String text, {
    HistoryKind? kind,
    String? sender,
  }) async {
    final link = detectHttpLink(text);
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    kind == HistoryKind.text ? t.historyText : t.textContent,
                  ),
                  if (sender != null)
                    Text(
                      t.historyReceivedFrom(sender),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.bodyMedium,
                    ),
                ],
              ),
            ),
            IconButton(
              tooltip: t.close,
              onPressed: () => Navigator.pop(context),
              icon: const Icon(Icons.close_rounded),
            ),
          ],
        ),
        content: SizedBox(
          width: 400,
          child: SingleChildScrollView(child: SelectableText(text)),
        ),
        actions: [
          if (link != null)
            TextButton(
              onPressed: () => openLink(link),
              child: Text(t.openLink),
            ),
          FilledButton(
            onPressed: () async {
              try {
                await Clipboard.setData(ClipboardData(text: text));
                if (context.mounted) {
                  Navigator.pop(context);
                  _message(t.historyCopied, kind: NoticeKind.success);
                }
              } catch (_) {
                if (context.mounted) {
                  _message(t.historyCopyFailed, kind: NoticeKind.error);
                }
              }
            },
            child: Text(t.historyCopy),
          ),
        ],
      ),
    );
  }

  Future<void> _openHistory(TransferRecord record) async {
    final reference = record.fileReference;
    if (reference == null || !await _receivedExists(reference)) {
      _message(t.historyMissing, kind: NoticeKind.error);
      return;
    }
    if (record.kind.canRestoreFolder) {
      await restoreReceivedFolder(reference);
      return;
    }
    if (!record.kind.isText) {
      await openReceived(reference);
      return;
    }
    try {
      final text = await File(reference).readAsString();
      if (!mounted) return;
      await showText(text, kind: record.kind, sender: record.peer);
    } catch (_) {
      if (mounted) _message(t.openFailed, kind: NoticeKind.error);
    }
  }

  Future<void> _exportHistory(TransferRecord record) async {
    final reference = record.fileReference;
    if (reference == null || !await _receivedExists(reference)) {
      _message(t.historyMissing, kind: NoticeKind.error);
      return;
    }
    try {
      if (await receivedStorage.export(reference, record.name)) {
        _message(t.savedFile, kind: NoticeKind.success);
      }
    } catch (e) {
      debugPrint('Export failed: ${e.runtimeType}');
      if (mounted) _message(t.saveFileFailed, kind: NoticeKind.error);
    }
  }

  void showHistory({String? batchId}) {
    ScaffoldMessenger.of(context).removeCurrentSnackBar();
    Navigator.push(
      context,
      MaterialPageRoute<void>(
        builder: (_) => TransferHistoryPage(
          records: historyStore.records,
          batchId: batchId,
          open: _openHistory,
          export: _exportHistory,
          remove: _removeHistory,
          copyFiles: (records) async {
            final references = <String>[];
            for (final record in records) {
              final reference = record.fileReference;
              if (reference == null || !await _receivedExists(reference)) {
                throw StateError(t.historyMissing);
              }
              references.add(reference);
            }
            try {
              await clipboard.writeFiles(references);
            } catch (_) {
              throw StateError(t.historyCopyFailed);
            }
          },
          openFolder: () => receivedStorage.openFolder(),
          reveal: (record) async {
            final reference = record.fileReference;
            if (reference == null || !await _receivedExists(reference)) {
              throw StateError(t.historyMissing);
            }
            await receivedStorage.openFolder(reference: reference);
          },
        ),
      ),
    );
  }

  Future<bool> _receivedExists(String reference) async {
    try {
      return await receivedStorage.exists(reference);
    } catch (_) {
      return false;
    }
  }

  Future<void> openReceived(String reference) async {
    try {
      await receivedStorage.open(reference);
    } on PlatformException catch (e) {
      _message(
        e.code == 'no_app' ? t.openNoApp : t.openFailed,
        kind: NoticeKind.error,
      );
    } catch (e) {
      debugPrint('Open failed: ${e.runtimeType}');
      _message(t.openFailed, kind: NoticeKind.error);
    }
  }
}
