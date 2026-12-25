import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:vela/home_device_widgets.dart';
import 'package:vela/home_page.dart';
import 'package:vela/l10n/generated/app_localizations.dart';
import 'package:vela/main.dart' as vela;

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('starts the Vela node and detects the iOS device', (
    tester,
  ) async {
    // XCTest can enable platform semantics while the startup test is running.
    tester.platformDispatcher.semanticsEnabledTestValue = false;
    addTearDown(tester.platformDispatcher.clearSemanticsEnabledTestValue);
    await vela.main([]);
    final ready = find.byType(EmptyDevicesSliver);
    Future<void> waitFor(bool Function() condition) async {
      final deadline = DateTime.now().add(const Duration(seconds: 90));
      while (!condition() && DateTime.now().isBefore(deadline)) {
        await tester.pump(const Duration(milliseconds: 250));
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(condition(), isTrue);
    }

    await waitFor(() => ready.evaluate().isNotEmpty);
    expect(ready, findsOneWidget);

    final device = await const MethodChannel('vela/device')
        .invokeMapMethod<String, String>('info');
    const expected = String.fromEnvironment('VELA_SIMULATOR_DEVICE');
    expect(device?['type'], expected);
    expect(device?['name'], isNotEmpty);

    // Use an actual node replacement rather than a mocked lifecycle event.
    // Toggling custom relay use restarts the node even with the default list.
    final dynamic home = tester.state(find.byType(HomePage));
    final originalNode = home.node;
    final translations = AppLocalizations.of(tester.element(ready))!;
    await tester.tap(find.byKey(const ValueKey('home-settings')));
    await tester.pumpAndSettle();
    final relays = find.text(translations.relaySettings);
    await tester.ensureVisible(relays);
    await tester.tap(relays);
    await tester.pumpAndSettle();
    final toggle = find.byKey(const ValueKey('relay-enabled'));
    final initial = tester.widget<SwitchListTile>(toggle).value;
    await tester.tap(toggle);
    await tester.pump();
    await waitFor(
      () =>
          home.node != null &&
          !identical(home.node, originalNode) &&
          tester.widget<SwitchListTile>(toggle).value != initial,
    );
    await tester.pageBack();
    await tester.pumpAndSettle();
    await tester.pageBack();
    await tester.pumpAndSettle();
    await waitFor(() => ready.evaluate().isNotEmpty);
  }, semanticsEnabled: false);
}
