import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'l10n/generated/app_localizations.dart';
import 'notice.dart';
import 'peer_confirmation.dart';
import 'src/rust/api/node.dart';

enum BackgroundOfferAction { accept, decline, showDialog, connectionClosed }

/// Owns the notification, button ID and foreground dialog for one offer.
class IncomingOfferPrompt {
  IncomingOfferPrompt(
    this._channel, {
    this.notificationId,
    this.migrateNotifications = false,
  });

  final MethodChannel _channel;
  final String? notificationId;
  final bool migrateNotifications;
  final _backgroundAction = Completer<BackgroundOfferAction>();
  Future<BackgroundOfferAction>? get decidedAction =>
      _backgroundAction.isCompleted ? _backgroundAction.future : null;
  bool openedDialog = false;
  bool _notificationShown = false;
  Map<String, Object?>? _migratingNotification;

  void becameVisible() {
    if (migrateNotifications) {
      unawaited(clearNotification());
      return;
    }
    if (!_backgroundAction.isCompleted) {
      _backgroundAction.complete(BackgroundOfferAction.showDialog);
    }
  }

  void becameHidden() {
    final notification = _migratingNotification;
    if (notification != null && !_backgroundAction.isCompleted) {
      unawaited(_showNotification(notification));
    }
  }

  bool notificationDecision(Object? arguments) {
    if (arguments case {'id': final String id, 'accepted': final bool accepted}
        when id == notificationId &&
            !_backgroundAction.isCompleted &&
            (!migrateNotifications || _notificationShown)) {
      return _resolve(accepted);
    }
    return false;
  }

  bool _resolve(bool accepted) {
    if (_backgroundAction.isCompleted) return false;
    _backgroundAction.complete(
      accepted ? BackgroundOfferAction.accept : BackgroundOfferAction.decline,
    );
    return true;
  }

  Future<void> _showNotification(Map<String, Object?> notification) async {
    if (_notificationShown) return;
    _notificationShown = true;
    try {
      await _channel.invokeMethod<void>('offer', notification);
    } catch (e) {
      debugPrint('Could not show incoming notification: ${e.runtimeType}');
    }
  }

  Future<PeerDecision> confirm(
    BuildContext context, {
    required IncomingRequest offer,
    required String Function() senderName,
    required String contentName,
    required List<String> batchFiles,
    required String size,
    required bool inBackground,
    required bool autoAccept,
    bool updatesClipboard = false,
  }) async {
    final t = AppLocalizations.of(context)!;
    final android = Platform.isAndroid || migrateNotifications;
    final notification = <String, Object?>{
      'title': android ? t.shareFrom(senderName()) : senderName(),
      'message': android
          ? [
              '$contentName · $size',
              if (updatesClipboard) t.incomingClipboardHint,
            ].join('\n')
          : t.backgroundOffer,
      'shortText': t.incomingShort,
      if (!android && Platform.isMacOS) ...{
        'detail': '$contentName · $size',
        if (updatesClipboard) 'clipboardHint': t.incomingClipboardHint,
      },
      'id': notificationId,
      'accept': t.receive,
      'reject': t.reject,
    };
    final migrating = migrateNotifications && !autoAccept;
    if (migrating) {
      _migratingNotification = notification;
      if (inBackground) unawaited(_showNotification(notification));
    } else if (inBackground && (!autoAccept || android)) {
      await _showNotification(notification);
      if (!autoAccept) {
        final action = await Future.any([
          _backgroundAction.future,
          offer.waitForConnectionClose().then(
            (_) => BackgroundOfferAction.connectionClosed,
          ),
        ]);
        await clearNotification();
        switch (action) {
          case BackgroundOfferAction.accept:
            return PeerDecision.accepted;
          case BackgroundOfferAction.decline:
            return PeerDecision.declined;
          case BackgroundOfferAction.connectionClosed:
            return PeerDecision.connectionClosed;
          case BackgroundOfferAction.showDialog:
            break;
        }
      }
    }
    if (autoAccept) return PeerDecision.accepted;
    if (!context.mounted) {
      _migratingNotification = null;
      await clearNotification();
      return PeerDecision.connectionClosed;
    }
    openedDialog = true;
    var showingAllFiles = false;
    try {
      return await showPeerConfirmation(
        context,
        peerClosed: offer.waitForConnectionClose(),
        externalDecision: migrating
            ? _backgroundAction.future.then(
                (action) => action == BackgroundOfferAction.accept
                    ? PeerDecision.accepted
                    : PeerDecision.declined,
              )
            : null,
        builder: (context) => StatefulBuilder(
          builder: (context, setDialogState) => NoticePrompt(
            title: t.shareFrom(senderName()),
            inlineActions: batchFiles.isEmpty && !updatesClipboard,
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '$contentName · $size',
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
                if (updatesClipboard) ...[
                  const SizedBox(height: 8),
                  Text(t.incomingClipboardHint),
                ],
                if (batchFiles.isNotEmpty) ...[
                  const SizedBox(height: 8),
                  Text(batchFiles.take(3).join('\n')),
                  if (batchFiles.length > 3)
                    TextButton(
                      onPressed: () => setDialogState(
                        () => showingAllFiles = !showingAllFiles,
                      ),
                      child: Text(
                        showingAllFiles
                            ? t.showFewerOfferedFiles
                            : t.showMoreOfferedFiles(batchFiles.length - 3),
                      ),
                    ),
                  if (showingAllFiles) Text(batchFiles.skip(3).join('\n')),
                ],
              ],
            ),
            actions: [
              TextButton(
                onPressed: () {
                  if (migrating) {
                    _resolve(false);
                  } else {
                    Navigator.pop(context, false);
                  }
                },
                child: Text(t.reject),
              ),
              FilledButton(
                key: const ValueKey('accept-offer'),
                onPressed: () {
                  if (migrating) {
                    _resolve(true);
                  } else {
                    Navigator.pop(context, true);
                  }
                },
                child: Text(t.receive),
              ),
            ],
          ),
        ),
      );
    } finally {
      if (migrating) {
        _migratingNotification = null;
        await clearNotification();
      }
    }
  }

  Future<void> clearNotification() async {
    if (!_notificationShown) return;
    _notificationShown = false;
    try {
      await _channel.invokeMethod<void>('clearOffer');
    } catch (_) {}
  }
}
