import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela/home_page.dart';
import 'package:vela/main.dart';
import 'package:vela/peer_state.dart';
import 'package:vela/settings_page.dart';

import 'support/fakes.dart';
import 'support/home_environment.dart';

Future<void> _nativeCommand(WidgetTester tester, String method) async {
  await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
    'vela/background',
    const StandardMethodCodec().encodeMethodCall(MethodCall(method)),
    (_) {},
  );
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('the native settings command reuses the gear route', (
    tester,
  ) async {
    await withHomeTestEnvironment(
      tester,
      devices: PeerState(),
      api: FakeRustApi(FakeNode()),
      run: (_) async {
        await tester.pumpWidget(
          const VelaApp(
            profile: 'test',
            initialLanguage: 'en',
            initialAppearance: 'light',
            initialDiagnosticsEnabled: false,
          ),
        );
        final dynamic home = tester.state(find.byType(HomePage));
        await waitForHome(
          tester,
          () => home.node != null && home.prefs != null,
        );
        Future<void> command() => _nativeCommand(tester, 'openSettings');

        final settings = find.byType(SettingsPage);
        await tester.tap(find.byTooltip('Settings'));
        await tester.pumpAndSettle();
        final original = tester.state(settings);
        await command();
        expect(tester.state(settings), same(original));

        await tester.tap(find.text('Device name'));
        await tester.pumpAndSettle();
        await tester.enterText(find.byType(TextField), 'Unsaved laptop');
        await command();
        expect(find.text('Unsaved laptop'), findsOneWidget);
        await tester.tap(find.text('Cancel'));
        await tester.pumpAndSettle();

        final relay = find.text('Relay servers');
        await tester.ensureVisible(relay);
        await tester.tap(relay);
        await tester.pumpAndSettle();
        expect(settings, findsNothing);
        await command();
        expect(tester.state(settings), same(original));
        await tester.pageBack();
        await tester.pumpAndSettle();
        expect(find.byTooltip('Settings'), findsOneWidget);

        await tester.tap(find.byTooltip('Received'));
        await tester.pumpAndSettle();
        await command();
        expect(settings, findsOneWidget);
        await command();
        await tester.pageBack();
        await tester.pumpAndSettle();
        expect(find.text('Received'), findsOneWidget);
        expect(find.byType(SettingsPage, skipOffstage: false), findsNothing);
        await tester.pageBack();
        await tester.pumpAndSettle();
        await command();
        expect(settings, findsOneWidget);
      },
    );
  });

  testWidgets('native Add device preserves the code and previous screen', (
    tester,
  ) async {
    await withHomeTestEnvironment(
      tester,
      devices: PeerState(),
      api: FakeRustApi(FakeNode()),
      run: (_) async {
        await tester.pumpWidget(
          const VelaApp(
            profile: 'test',
            initialLanguage: 'en',
            initialAppearance: 'light',
            initialDiagnosticsEnabled: false,
          ),
        );
        final dynamic home = tester.state(find.byType(HomePage));
        await waitForHome(
          tester,
          () => home.node != null && home.prefs != null,
        );
        await tester.tap(find.byTooltip('Received'));
        await tester.pumpAndSettle();
        await _nativeCommand(tester, 'openAddDevice');
        final code = find.byKey(const ValueKey('peer-id'));
        await tester.enterText(code, 'abcd1234');
        await _nativeCommand(tester, 'openAddDevice');
        expect(tester.widget<TextField>(code).controller!.text, 'abcd1234');
        await tester.tap(find.text('Cancel'));
        await tester.pumpAndSettle();
        expect(code, findsNothing);
        expect(find.text('Received'), findsOneWidget);
        expect(home.pendingShare, isNull);
        expect(home.peers, isEmpty);
      },
    );
  });
}
