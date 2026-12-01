import 'dart:io';

import 'package:flutter/foundation.dart';

import 'clipboard_content.dart';
import 'content_kind.dart';
import 'receive_journal.dart';
import 'received_storage.dart';
import 'src/rust/api/node.dart';
import 'transfer_history.dart';
import 'transfer_history_store.dart';

typedef ReceivedContent = ({
  String? text,
  String? link,
  bool clipboardFailed,
  bool historySaved,
});

Future<
  ({
    List<SavedReceivedFile> files,
    ReceivedContent content,
    bool savedPrivately,
  })?
>
receiveAcceptedContent({
  required IncomingRequest offer,
  required TransferJob job,
  required String profile,
  required TransferKind kind,
  required String offeredName,
  required String contentName,
  required String Function() senderName,
  required String? batchId,
  required int expectedCount,
  required TransferHistoryStore history,
  required ReceivedStorage storage,
  required bool Function() stillAuthorized,
  required void Function(bool savingFromStaging) onTransportComplete,
  required VoidCallback onSaved,
  required bool Function() isCancelled,
  VoidCallback? onCleanupFailed,
}) async {
  final ({String path, bool privateFallback, bool publishFromStaging})
  destination;
  try {
    destination = await storage.receiveDirectory(profile, kind);
  } catch (_) {
    await _declineUnstartedOffer(offer);
    rethrow;
  }
  if (!stillAuthorized()) {
    await offer.decline();
    return null;
  }
  final ReceiveJournal journal;
  try {
    journal = await ReceiveJournal.begin(
      profile: profile,
      destination: destination.path,
      staging: destination.publishFromStaging,
      kind: kind,
      offeredName: offeredName,
      contentName: contentName,
      sender: senderName(),
      batchId: batchId,
      count: expectedCount,
    );
  } catch (_) {
    await _declineUnstartedOffer(offer);
    rethrow;
  }
  try {
    if (!stillAuthorized()) {
      await offer.decline();
      await journal.discardIfUncommitted();
      return null;
    }
    final staged = kind == TransferKind.batch
        ? await offer.receiveFiles(
            directory: journal.destination,
            job: job,
            completionPath: journal.completionPath,
          )
        : [
            await offer.receiveFile(
              directory: journal.destination,
              job: job,
              completionPath: journal.completionPath,
            ),
          ];
    final publish = destination.publishFromStaging;
    onTransportComplete(publish);
    final saved = await storage.finishReceive(
      staged,
      publishFromStaging: publish,
      isCancelled: isCancelled,
      beforePublishCleanup: journal.recordPublished,
      beforeCancelCleanup: journal.recordCancelled,
      onCleanupFailed: onCleanupFailed,
    );
    if (publish) onSaved();
    final content = await copyAndRecordReceivedContent(
      files: saved.files,
      journal: journal,
      history: history,
    );
    if (content.historySaved) {
      await _finishJournal(
        journal,
        removeStaging: publish && !saved.savedPrivately,
        onCleanupFailed: onCleanupFailed,
      );
    }
    return (
      files: saved.files,
      content: content,
      savedPrivately: destination.privateFallback || saved.savedPrivately,
    );
  } catch (_) {
    try {
      await journal.discardIfUncommitted();
    } catch (error) {
      onCleanupFailed?.call();
      debugPrint('Could not clean receive intent: ${error.runtimeType}');
    }
    rethrow;
  }
}

Future<void> _declineUnstartedOffer(IncomingRequest offer) async {
  try {
    await offer.decline();
  } catch (error) {
    // Preserve the local preflight error if the sender has already disconnected.
    debugPrint('Could not decline unstarted receive: ${error.runtimeType}');
  }
}

Future<ReceivedContent> copyAndRecordReceivedContent({
  required List<SavedReceivedFile> files,
  required ReceiveJournal journal,
  required TransferHistoryStore history,
}) async {
  const clipboard = PlatformClipboard();
  final kind = journal.kind;
  String? text;
  String? preview;
  String? link;
  if (kind.isText) {
    text = await File(files.first.reference).readAsString();
    preview = String.fromCharCodes(text.trim().runes.take(120));
    link = detectHttpLink(text);
  }

  final historySaved = await _recordHistory(files, journal, history, preview);

  var clipboardFailed = false;
  try {
    if (kind == TransferKind.text) {
      await clipboard.writeText(text!);
    } else if (kind == TransferKind.image) {
      await clipboard.writeImageFile(File(files.first.reference));
    } else if (kind == TransferKind.clipboardFile) {
      await clipboard.writeFiles(files.map((file) => file.reference).toList());
    }
  } catch (error) {
    clipboardFailed = true;
    debugPrint('Could not copy received content: ${error.runtimeType}');
  }

  return (
    text: text,
    link: link,
    clipboardFailed: clipboardFailed,
    historySaved: historySaved,
  );
}

Future<bool> _recordHistory(
  List<SavedReceivedFile> files,
  ReceiveJournal journal,
  TransferHistoryStore history,
  String? preview,
) async {
  try {
    final kind = journal.kind;
    await history.addAll([
      for (final file in files)
        TransferRecord(
          name: kind.isFile ? file.name : journal.contentName,
          peer: journal.sender,
          time: journal.time,
          kind: kind.historyKind(journal.offeredName),
          received: true,
          fileReference: file.reference,
          size: file.size,
          preview: preview,
          batchId: journal.batchId,
          receiveId: journal.id,
        ),
    ]);
    return true;
  } catch (error) {
    debugPrint('Could not save history: ${error.runtimeType}');
    return false;
  }
}

Future<void> _finishJournal(
  ReceiveJournal journal, {
  required bool removeStaging,
  VoidCallback? onCleanupFailed,
}) async {
  try {
    await journal.finish(removeStaging: removeStaging);
  } catch (error) {
    onCleanupFailed?.call();
    debugPrint('Could not finish receive recovery: ${error.runtimeType}');
  }
}

/// Restore history without repeating provider writes or clipboard actions. An
/// interrupted Android publication has an uncertain outcome, so the verified
/// private files are retained rather than automatically publishing again.
Future<({int recovered, bool savedPrivately, bool failed})>
recoverReceivedContent({
  required String profile,
  required TransferHistoryStore history,
  required ReceivedStorage storage,
  VoidCallback? onCleanupFailed,
}) async {
  var recovered = 0;
  var savedPrivately = false;
  var failed = false;
  for (final journal in await ReceiveJournal.pending(
    profile,
    onUnreadable: () => failed = true,
  )) {
    try {
      if (await journal.discardIfUncommitted()) continue;
      final published = await journal.publishedFiles(storage);
      final files = published ?? await journal.verifiedFiles();
      final text = journal.kind.isText
          ? await File(files.first.reference).readAsString()
          : null;
      final preview = text == null
          ? null
          : String.fromCharCodes(text.trim().runes.take(120));
      if (!await _recordHistory(files, journal, history, preview)) {
        failed = true;
        continue;
      }
      recovered++;
      savedPrivately |= published == null && journal.ownsStaging;
      await _finishJournal(
        journal,
        removeStaging: published != null,
        onCleanupFailed: onCleanupFailed,
      );
    } catch (error) {
      failed = true;
      debugPrint('Could not recover receive history: ${error.runtimeType}');
    }
  }
  return (recovered: recovered, savedPrivately: savedPrivately, failed: failed);
}
