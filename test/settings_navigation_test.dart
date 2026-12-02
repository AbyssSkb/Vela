import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela/main.dart';
import 'package:vela/peer_state.dart';
import 'package:vela/settings_page.dart';

import 'support/fakes.dart';
import 'support/home_environment.dart';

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
        Future<void> command() async {
          await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
            'vela/background',
            const StandardMethodCodec().encodeMethodCall(
              const MethodCall('openSettings'),
            ),
            (_) {},
          );
          await tester.pumpAndSettle();
        }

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
}
