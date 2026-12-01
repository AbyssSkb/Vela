import 'dart:convert';

import '../lib/content_kind.dart';
import '../lib/peer_state.dart';
import '../lib/prepared_transfer.dart';
import '../lib/send_session.dart';
import '../lib/transfer_failure.dart';

class MemoryContent extends PreparedTransfer {
  MemoryContent() : super(paths: const ['/user/original']);
  int cleanups = 0;

  @override
  Future<void> deleteOwnedTemporaryFiles() async => cleanups++;
}

void check(bool condition, String message) {
  if (!condition) throw StateError(message);
}

Future<void> main() async {
  // Literal names from v0.1.0-beta.12: a simultaneous encoder/decoder rename
  // must not make an incompatible wire or persisted value look correct.
  for (final entry in const {
    'file': TransferKind.file,
    'text': TransferKind.text,
    'typed_text': TransferKind.typedText,
    'image': TransferKind.image,
    'clipboard_file': TransferKind.clipboardFile,
    'batch': TransferKind.batch,
  }.entries) {
    check(
      TransferKind.fromWire(entry.key) == entry.value &&
          entry.value.wireName == entry.key,
      'beta.12 transfer kind ${entry.key}',
    );
  }
  for (final entry in const {
    'file': HistoryKind.file,
    'text': HistoryKind.text,
    'typed_text': HistoryKind.typedText,
    'image': HistoryKind.image,
    'clipboard_file': HistoryKind.clipboardFile,
    'folder_archive': HistoryKind.folderArchive,
  }.entries) {
    check(
      HistoryKind.fromStorage(entry.key) == entry.value &&
          entry.value.storageName == entry.key,
      'beta.12 history kind ${entry.key}',
    );
  }
  const oldPeers =
      '{"version":2,"peers":{"a":"Phone","b":"Laptop"},"types":{"a":"mobile","b":"desktop"},"aliases":{"a":"Travel phone"}}';
  final peers = PeerState.decode(oldPeers);
  final encodedPeers = jsonDecode(peers.encode()) as Map;
  check(
    peers.containsDevice('a') &&
        peers.reportedName('a') == 'Phone' &&
        peers.deviceType('b') == 'desktop' &&
        peers.displayName('a') == 'Travel phone' &&
        encodedPeers['version'] == 2 &&
        encodedPeers['peers']['a'] == 'Phone' &&
        encodedPeers['peers']['b'] == 'Laptop' &&
        encodedPeers['types']['a'] == 'mobile' &&
        encodedPeers['types']['b'] == 'desktop' &&
        encodedPeers['aliases']['a'] == 'Travel phone',
    'beta.12 peer membership and aliases survive upgrade and remain readable by beta.12',
  );
  check(
    TransferKind.batch.historyKind('x') == HistoryKind.file,
    'Batch history',
  );
  check(
    TransferKind.file.historyKind('x$folderArchiveSuffix') ==
        HistoryKind.folderArchive,
    'Folder archive recognition',
  );
  check(
    TransferKind.text.historyKind('x$folderArchiveSuffix') == HistoryKind.text,
    'Only file transfers are folder archives',
  );
  check(
    TransferKind.values
            .where((kind) => kind.updatesClipboard)
            .toSet()
            .containsAll({
              TransferKind.text,
              TransferKind.image,
              TransferKind.clipboardFile,
            }) &&
        TransferKind.values.where((kind) => kind.updatesClipboard).length == 3,
    'Only clipboard shares replace the clipboard',
  );
  for (final entry in {
    'cancelled': TransferFailure.cancelled,
    'declined': TransferFailure.declined,
    'save_failed': TransferFailure.saveFailed,
    'pairing_declined': TransferFailure.pairingDeclined,
    'permission_denied': TransferFailure.permissionDenied,
    'storage_full': TransferFailure.storageFull,
    'source_changed': TransferFailure.sourceChanged,
    'network': TransferFailure.network,
    'timeout': TransferFailure.timeout,
    'node_closed': TransferFailure.nodeClosed,
    'result_unknown': TransferFailure.resultUnknown,
  }.entries) {
    check(
      classifyTransferFailure(
            Exception('[vela:${entry.key}] changed wording'),
          ) ==
          entry.value,
      'Stable error code ${entry.key}',
    );
  }
  check(
    classifyTransferFailure(Exception('transfer declined')) ==
        TransferFailure.unknown,
    'Human-readable text is not an error code',
  );
  check(
    classifyTransferFailure(
          Exception('platform error'),
          platformCode: 'permission',
        ) ==
        TransferFailure.permissionDenied,
    'Native permission errors have the same category',
  );

  final content = MemoryContent();
  var sourceReleases = 0;
  final session = SendSession(
    content,
    releaseSource: () async => sourceReleases++,
  );
  final firstRetry = session.allowRetry();
  check(
    identical(firstRetry.take(), session),
    'Retry reuses the same prepared content',
  );
  final secondRetry = session.allowRetry();
  await firstRetry.dismiss();
  check(content.cleanups == 0, 'An old retry cannot release a new retry');
  check(firstRetry.take() == null, 'Retry is single use');
  await secondRetry.dismiss();
  await secondRetry.dismiss();
  await session.discardPreparedFiles();
  check(
    content.cleanups == 1,
    'Abandon deletes owned temporary files exactly once',
  );
  check(sourceReleases == 0, 'Failed attempt keeps the pending source');

  final sent = MemoryContent();
  final completed = SendSession(
    sent,
    releaseSource: () async => sourceReleases++,
  );
  await completed.release();
  await completed.discardPreparedFiles();
  check(
    sourceReleases == 1 && sent.cleanups == 1,
    'Success releases both owners',
  );

  final failedRelease = MemoryContent();
  try {
    await SendSession(
      failedRelease,
      releaseSource: () async => throw StateError('Source release failed'),
    ).release();
    throw StateError('Expected source release failure');
  } catch (error) {
    check(
      error.toString().contains('Source release failed'),
      'Failure is retained',
    );
  }
  check(
    failedRelease.cleanups == 1,
    'Source release failure still frees snapshot',
  );
  print('Core contracts passed (memory only; no files created).');
}
