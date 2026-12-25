import 'dart:async';
import 'dart:io';

import 'package:desktop_drop/desktop_drop.dart';
import 'package:flutter/services.dart';
import 'package:flutter/foundation.dart';

import 'background_settings.dart';
import 'desktop_platform.dart';
import 'incoming_offer_prompt.dart';
import 'l10n/generated/app_localizations.dart';
import 'presence_controller.dart';

enum AppSignal {
  settings,
  addDevice,
  reloadPreferences,
  resumeReceiver,
  shutdown,
  visible,
  hidden,
  shared,
  confirmedShare,
}

/// Owns channel names, platform support and the wire representation of OS events.
/// The UI decides what to do with an event; only the two decision calls return data.
class AppPlatform {
  static const _background = BackgroundReceiving.channel;
  static const _share = MethodChannel('vela/share');
  static bool get hasReceiver => Platform.isAndroid;
  static bool get hasShareSource => Platform.isAndroid || Platform.isMacOS;
  static bool get _hasWindow => hasReceiver || DesktopPlatform.isDesktop;

  static void bind({
    required Future<void> Function(AppSignal) signal,
    required Future<bool> Function(bool) park,
    required void Function(bool) power,
    required Future<void> Function(PresenceNetworkEvent) network,
    required bool Function(Object?) decide,
    required void Function(String) cancel,
    required void Function(Iterable<String>) cancelShares,
    required Future<void> Function(String?, List<DropItemFile>) menuFiles,
    required String Function() unavailable,
  }) {
    if (_hasWindow) {
      _background.setMethodCallHandler((call) async {
        switch (call.method) {
          case 'parkReceiver' when hasReceiver:
            return park(call.arguments == true);
          case 'resumeReceiver' when hasReceiver:
            await signal(AppSignal.resumeReceiver);
          case 'openSettings':
            unawaited(signal(AppSignal.settings));
          case 'openAddDevice':
            unawaited(signal(AppSignal.addDevice));
          case 'receivePolicyChanged' when hasReceiver:
            power(call.arguments == true);
          case 'backgroundPreferenceChanged' when hasReceiver:
            await signal(AppSignal.reloadPreferences);
          case 'shutdown' when DesktopPlatform.isDesktop:
            await signal(AppSignal.shutdown);
          case 'networkChanged':
            await network(PresenceNetworkEvent.configurationChanged);
          case 'systemWake':
            await network(PresenceNetworkEvent.systemWake);
          case 'offerDecision':
            return decide(call.arguments);
          case 'cancelTransfer' when hasReceiver && call.arguments is String:
            cancel(call.arguments as String);
          case 'visible':
            await signal(AppSignal.visible);
          case 'hidden':
            await signal(AppSignal.hidden);
        }
        return null;
      });
    }
    if (hasShareSource) {
      _share.setMethodCallHandler((call) async {
        switch (call.method) {
          case 'available':
            await signal(AppSignal.shared);
          case 'confirmedAvailable':
            await signal(AppSignal.confirmedShare);
          case 'confirmedCancelled' when call.arguments is List:
            cancelShares((call.arguments as List).whereType<String>());
          case 'sendMenuFiles' when Platform.isMacOS:
            Never invalid() =>
                throw PlatformException(code: 'files', message: unavailable());
            final args = call.arguments;
            if (args is! Map ||
                (args['peer'] != null && args['peer'] is! String) ||
                args['files'] is! List) {
              invalid();
            }
            final items = <DropItemFile>[];
            for (final file in args['files'] as List) {
              if (file is! Map || file['path'] is! String) invalid();
              items.add(
                DropItemFile(
                  file['path'] as String,
                  extraAppleBookmark: file['bookmark'] as Uint8List?,
                ),
              );
            }
            await menuFiles(args['peer'] as String?, items);
        }
        return null;
      });
    }
  }

  static void unbind() {
    if (hasShareSource) _share.setMethodCallHandler(null);
    if (_hasWindow) _background.setMethodCallHandler(null);
  }

  static Future<void> idle(bool value) =>
      _background.invokeMethod<void>('receiverIdle', value);
  static Future<bool?> windowShown() =>
      _background.invokeMethod<bool>('getWindowVisible');
  static Future<bool?> visible() async =>
      _hasWindow ? _background.invokeMethod<bool>('isVisible') : true;
  static Future<void> stopMacBackground() async {
    if (!Platform.isMacOS) return;
    try {
      await _background.invokeMethod<void>('setMacBackground', false);
    } catch (e) {
      debugPrint('Could not stop background receiving: ${e.runtimeType}');
    }
  }

  static void _post(String method, [Object? value]) {
    unawaited(
      _background.invokeMethod<void>(method, value).catchError((Object error) {
        debugPrint('Could not post $method: ${error.runtimeType}');
      }),
    );
  }

  static void _desktop(String method, Object value) {
    if (DesktopPlatform.isDesktop) _post(method, value);
  }

  static void setMenuLanguage(String language) =>
      _desktop('setMenuLanguage', language);
  static void setTrayLabels(Map<String, String> labels) =>
      _desktop('setTrayLabels', labels);
  static void menuDevices(List<Map<String, String>> devices) =>
      _desktop('setMenuDevices', devices);
  static void menuReceipt(Map<String, Object?> data) =>
      _desktop('receivedMenuContent', data);
  static void transferring(bool active) => _desktop('setTransferring', active);
  static void transferred(bool showWindow) =>
      _desktop('transferCompleted', showWindow);
  static void starting() {
    _desktop('setNodeStatus', 'starting');
    if (hasReceiver) _post('nodeStarting');
  }

  static void failed() {
    _desktop('setNodeStatus', 'failed');
    if (hasReceiver) _post('nodeFailed');
  }

  static Future<void> ready(String message, {required bool resume}) async {
    _desktop('setNodeStatus', 'ready');
    if (!hasReceiver) return;
    // Post stale-notification cleanup before the new reader can publish its
    // first offer. A channel reply must not clear a newer notification.
    final announced = _background.invokeMethod<void>('nodeReady', {
      'message': message,
    });
    _post('clearTransfer');
    _post('clearOffer');
    try {
      await announced;
    } catch (e) {
      debugPrint('Could not publish listener status: ${e.runtimeType}');
    }
    if (resume) {
      try {
        await _background.invokeMethod<bool>('resume', {'message': message});
      } catch (e) {
        debugPrint('Could not resume background receiving: ${e.runtimeType}');
      }
    }
  }

  static void clearOffer({required bool pending}) {
    if (_hasWindow && !(hasReceiver && pending)) _post('clearOffer');
  }

  static IncomingOfferPrompt prompt({
    required bool automatic,
    required bool foreground,
  }) => IncomingOfferPrompt(
    _background,
    notificationId:
        !automatic && (hasReceiver || (!foreground && Platform.isMacOS))
        ? DateTime.now().microsecondsSinceEpoch.toString()
        : null,
    migrateNotifications: hasReceiver,
  );

  static Future<T> receive<T>(Future<T> Function() save) async {
    if (!hasReceiver) return save();
    await _background.invokeMethod<void>('receiveActive', true);
    try {
      return await save();
    } finally {
      await _background.invokeMethod<void>('receiveActive', false);
    }
  }

  static Future<({String? batchId, String? path})> takeReceipt() async {
    final batchId = await _share.invokeMethod<String>('takeReceivedBatch');
    final path = batchId == null
        ? await _share.invokeMethod<String>('takeTextPreview')
        : null;
    return (batchId: batchId, path: path);
  }

  static Future<Map<String, dynamic>?> takeShare({bool confirmed = false}) =>
      _share.invokeMapMethod<String, dynamic>(
        confirmed ? 'takeConfirmed' : 'take',
      );
  static Future<void> completeShare(String request) =>
      _share.invokeMethod<void>('completeConfirmed', request);
  static Future<void> releaseShare(String stage) =>
      _share.invokeMethod<void>('cleanup', {'stage': stage});
  static Future<void> shareTargets(Map<String, Map<String, String?>> targets) =>
      _share.invokeMethod<void>('setTargets', targets);

  static Future<void> openLink(String url) =>
      const MethodChannel('vela/files')
          .invokeMethod<void>('openUrl', {'url': url});
}

/// Each operation owns an ID even when notifications are unavailable: received
/// batches and history use it to identify the same operation across surfaces.
class TransferNotifications {
  String? id;
  String? _peerType;
  int _lastUpdate = 0;

  void begin(String? peerType) {
    id = DateTime.now().microsecondsSinceEpoch.toString();
    _peerType = peerType;
    _lastUpdate = 0;
  }

  void progress(
    AppLocalizations t, {
    required bool sending,
    required String deviceType,
    required bool cancelling,
    required bool transferring,
    required double? value,
    required String? processing,
  }) {
    if (!AppPlatform.hasReceiver) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    if (now - _lastUpdate < 1000) return;
    _lastUpdate = now;
    final status = cancelling
        ? t.cancelling
        : transferring
        ? t.notificationTransferring
        : processing ?? t.connectingShort;
    AppPlatform._post('transfer', {
      'title': status,
      'sourceType': sending ? deviceType : _peerType,
      'destinationType': sending ? _peerType : deviceType,
      'shortText': status == t.notificationTransferring
          ? t.notificationTransferringShort
          : status,
      'id': id,
      'cancel': t.cancel,
      'cancelling': cancelling,
      'progress': value == null ? null : (value * 100).floor(),
    });
  }

  void finish(
    AppLocalizations? t,
    String? message, {
    String? path,
    String? name,
    String? url,
    String? previewTextPath,
    String? batchId,
    String? openLabel,
    bool completed = false,
  }) {
    final transfer = id;
    id = null;
    if (!AppPlatform.hasReceiver || t == null) return;
    AppPlatform._post(message == null ? 'clearTransfer' : 'finishTransfer', {
      'id': transfer,
      'text': message,
      'path': path,
      'name': name,
      'url': url,
      'previewTextPath': previewTextPath,
      'batchId': batchId,
      'open': openLabel ?? t.open,
      'completed': completed,
      'title': completed ? t.notificationCompleted : null,
      'shortText': completed ? t.notificationCompletedShort : null,
    });
  }
}
