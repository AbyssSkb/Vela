import 'dart:ui' show Locale;

import 'package:flutter/services.dart';

import 'l10n/generated/app_localizations.dart';
import 'receive_journal.dart';
import 'transfer_failure.dart';

TransferFailure transferFailure(Object error) => classifyTransferFailure(
  error,
  platformCode: error is PlatformException ? error.code : null,
);

String transferErrorMessage(Object error, [AppLocalizations? translations]) {
  final t = translations ?? lookupAppLocalizations(const Locale('zh'));
  if (error is ReceiveRecoveryLimitExceeded) return t.transferRecoveryLimit;
  final failure = transferFailure(error);
  if (failure == TransferFailure.unknown && error is StateError) {
    return error.message.toString();
  }
  return switch (failure) {
    TransferFailure.cancelled => t.transferCancelled,
    TransferFailure.declined => t.transferDeclined,
    TransferFailure.saveFailed => t.saveFailed,
    TransferFailure.permissionDenied => t.transferPermissionDenied,
    TransferFailure.storageFull => t.transferStorageFull,
    TransferFailure.sourceChanged => t.transferSourceChanged,
    TransferFailure.network => t.transferNetworkFailed,
    TransferFailure.timeout => t.transferTimedOut,
    TransferFailure.nodeClosed => t.transferNodeClosed,
    TransferFailure.resultUnknown => t.transferResultUnknown,
    _ => t.transferInterrupted,
  };
}

String sendErrorMessage(
  Object error, {
  required bool transferStarted,
  required bool clipboard,
  required bool shared,
  required AppLocalizations translations,
}) {
  if (transferStarted || transferFailure(error) != TransferFailure.unknown) {
    return transferErrorMessage(error, translations);
  }
  if (error is StateError) return error.message.toString();
  if (clipboard) return translations.readClipboardFailed;
  if (shared) return translations.readSharedFailed;
  return translations.sendFailed;
}
