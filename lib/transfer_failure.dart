import 'dart:async';
import 'dart:io';

enum TransferFailure {
  cancelled,
  declined,
  saveFailed,
  pairingDeclined,
  permissionDenied,
  storageFull,
  sourceChanged,
  network,
  timeout,
  nodeClosed,
  resultUnknown,
  unknown,
}

// These codes are emitted by Rust; the explanation after them is diagnostic text.
TransferFailure classifyTransferFailure(Object error, {String? platformCode}) {
  final match = RegExp(r'\[vela:([a-z_]+)\]').firstMatch(error.toString());
  final code = match?.group(1) ?? platformCode;
  if (error is TimeoutException) return TransferFailure.timeout;
  if (error is SocketException) return TransferFailure.network;
  if (error is FileSystemException) {
    final osCode = error.osError?.errorCode;
    if (Platform.isWindows
        ? osCode == 5
        : osCode == 1 || osCode == 13 || osCode == 30) {
      return TransferFailure.permissionDenied;
    }
    if (Platform.isWindows ? osCode == 39 || osCode == 112 : osCode == 28) {
      return TransferFailure.storageFull;
    }
  }
  return switch (code) {
    'cancelled' => TransferFailure.cancelled,
    'declined' => TransferFailure.declined,
    'save_failed' => TransferFailure.saveFailed,
    'pairing_declined' => TransferFailure.pairingDeclined,
    'storage' => TransferFailure.saveFailed,
    'permission' || 'permission_denied' => TransferFailure.permissionDenied,
    'storage_full' || 'no_space' => TransferFailure.storageFull,
    'source_changed' => TransferFailure.sourceChanged,
    'network' => TransferFailure.network,
    'timeout' => TransferFailure.timeout,
    'node_closed' => TransferFailure.nodeClosed,
    'result_unknown' => TransferFailure.resultUnknown,
    _ => TransferFailure.unknown,
  };
}
