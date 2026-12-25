import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela/device_pair_dialog.dart';
import 'package:vela/transfer_messages.dart';
import 'package:vela/l10n/generated/app_localizations.dart';
import 'package:vela/receive_journal.dart';
import 'package:flutter/material.dart';

void main() {
  testWidgets('Android scanner offers app settings after permission denial', (
    tester,
  ) async {
    const scanner = 'dev.steenbakker.mobile_scanner/scanner';
    final messenger = tester.binding.defaultBinaryMessenger;
    var attempts = 0;
    Object? settingsArguments;
    final channels = <MethodChannel, Object? Function(MethodCall)>{
      const MethodChannel('$scanner/method'): (call) {
        if (call.method == 'state') {
          attempts++;
          return 0;
        }
        return call.method == 'request' ? false : null;
      },
      const MethodChannel('$scanner/event'): (_) => null,
      const MethodChannel('$scanner/deviceOrientation'): (_) => null,
      const MethodChannel('vela/background'): (call) {
        settingsArguments = call.arguments;
        return null;
      },
    };
    for (final entry in channels.entries) {
      messenger.setMockMethodCallHandler(
        entry.key,
        (call) async => entry.value(call),
      );
    }
    addTearDown(() {
      for (final channel in channels.keys) {
        messenger.setMockMethodCallHandler(channel, null);
      }
    });
    await tester.pumpWidget(
      const MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(body: AddDeviceDialog()),
      ),
    );
    final t = lookupAppLocalizations(const Locale('en'));
    await tester.tap(find.byTooltip(t.scanCode));
    await tester.pumpAndSettle();
    expect(find.text(t.cameraPermissionNeeded), findsOneWidget);
    await tester.tap(find.text(t.backgroundOpenBatterySettings));
    expect(settingsArguments, {'section': 'app'});
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(attempts, 2);
    await tester.tap(find.text(t.enterCodeManually));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('peer-id')), findsOneWidget);
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets('invalid device code feedback fits a narrow dialog', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(320, 480));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final t = lookupAppLocalizations(const Locale('en'));
    await tester.pumpWidget(
      const MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(body: AddDeviceDialog()),
      ),
    );
    final field = find.byKey(const ValueKey('peer-id'));
    await tester.showKeyboard(field);
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    final error = find.text(t.invalidDeviceCode);
    expect(error, findsOneWidget);
    expect(
      tester.renderObject<RenderParagraph>(error).didExceedMaxLines,
      false,
    );
    await tester.enterText(field, 'ab' * 32);
    await tester.pumpAndSettle();
    expect(error, findsNothing);
  });

  test('accepts only Vela device codes', () {
    final id = 'ab' * 32;
    expect(deviceIdFromQr('vela:1:$id'), id);
    expect(deviceIdFromQr(id), isNull);
    expect(deviceIdFromQr('vela:1:${'z' * 64}'), isNull);
    expect(deviceIdFromQr('vela:2:$id'), isNull);
    expect(deviceIdFromQr('vela:1:${id}0'), isNull);
  });

  test('clipboard preparation errors describe the cause without implying a transfer started', () {
    final t = lookupAppLocalizations(const Locale('zh'));
    expect(
      sendErrorMessage(
        StateError(t.emptyClipboard),
        transferStarted: false,
        clipboard: true,
        shared: false,
        translations: t,
      ),
      '剪贴板没有可发送的内容',
    );
    expect(
      sendErrorMessage(
        Exception('permission denied'),
        transferStarted: false,
        clipboard: true,
        shared: false,
        translations: t,
      ),
      '无法读取剪贴板，请重新复制后重试',
    );
    expect(
      sendErrorMessage(
        Exception('[vela:declined] transfer declined'),
        transferStarted: true,
        clipboard: true,
        shared: false,
        translations: t,
      ),
      '对方拒绝了接收',
    );
  });

  test('device codes and transfer errors have useful feedback', () {
    expect(isDeviceId('ab' * 32), isTrue);
    expect(isDeviceId('ab' * 31), isFalse);
    expect(isDeviceId('z' * 64), isFalse);
    expect(
      transferErrorMessage(Exception('[vela:declined] changed wording')),
      '对方拒绝了接收',
    );
    expect(transferErrorMessage(StateError('剪贴板为空')), '剪贴板为空');
    expect(transferErrorMessage(Exception('/private/path')), '传输中断，请重试');
    final zh = lookupAppLocalizations(const Locale('zh'));
    final en = lookupAppLocalizations(const Locale('en'));
    for (final (code, zhMessage, enMessage) in [
      (
        'permission_denied',
        zh.transferPermissionDenied,
        en.transferPermissionDenied,
      ),
      ('storage_full', zh.transferStorageFull, en.transferStorageFull),
      ('source_changed', zh.transferSourceChanged, en.transferSourceChanged),
      ('network', zh.transferNetworkFailed, en.transferNetworkFailed),
      ('timeout', zh.transferTimedOut, en.transferTimedOut),
      ('node_closed', zh.transferNodeClosed, en.transferNodeClosed),
      ('result_unknown', zh.transferResultUnknown, en.transferResultUnknown),
    ]) {
      final error = Exception('[vela:$code] /private/path');
      expect(transferErrorMessage(error, zh), zhMessage);
      expect(transferErrorMessage(error, en), enMessage);
      expect(transferErrorMessage(error, en), isNot(contains('/private/path')));
    }
    expect(
      transferErrorMessage(PlatformException(code: 'permission'), en),
      en.transferPermissionDenied,
    );
    expect(
      transferErrorMessage(PlatformException(code: 'no_space'), en),
      en.transferStorageFull,
    );
    expect(
      transferErrorMessage(const ReceiveRecoveryLimitExceeded(), en),
      en.transferRecoveryLimit,
    );
    expect(
      transferErrorMessage(const ReceiveRecoveryLimitExceeded(), zh),
      zh.transferRecoveryLimit,
    );
  });
}
