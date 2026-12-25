import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:vela/relay_configuration.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const first = 'https://one.invalid/';
  const second = 'https://two.invalid/';
  const storage = FlutterSecureStorage();
  late SharedPreferences preferences;
  late RelayConfiguration config;
  late int starts;

  Future<void> start() async {
    starts++;
  }

  Future<void> unavailable() async => throw StateError('could not start');

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    preferences = await SharedPreferences.getInstance();
    config = RelayConfiguration(preferences, storage, 'desktop');
    starts = 0;
    await config.put(first, 'original', start);
  });

  test(
    'failed edits restore credentials and the original route on restart',
    () async {
      for (final url in [first, second]) {
        await expectLater(
          config.put(url, 'replacement', unavailable, replaces: first),
          throwsStateError,
        );
        final reopened = RelayConfiguration(preferences, storage, 'desktop');
        expect(reopened.relays, [first]);
        expect(await reopened.readToken(first), 'original');
        expect(await reopened.readToken(second), isNull);
      }
      await expectLater(config.remove(first, unavailable), throwsStateError);
      expect(config.relays, [first]);
      expect(await config.readToken(first), 'original');
      await expectLater(
        config.setEnabled(false, unavailable),
        throwsStateError,
      );
      expect(config.enabled, isTrue);
    },
  );

  test(
    'disabled configuration can be edited without disturbing the live endpoint',
    () async {
      await config.setEnabled(false, start);
      await config.put(second, 'replacement', start, replaces: first);
      expect(starts, 2);
      expect(config.relays, [second]);
      expect(await config.readToken(first), isNull);
      expect(await config.readToken(second), 'replacement');
      final other = RelayConfiguration(preferences, storage, 'mobile');
      expect(other.relays, isEmpty);
      expect(await other.readToken(second), isNull);
      await config.setEnabled(true, start);
      expect(starts, 3);
      await config.remove(second, start);
      expect(config.relays, isEmpty);
      expect(await config.readToken(second), isNull);
      expect(starts, 4);
    },
  );

  test('a duplicate origin cannot overwrite a working relay token', () async {
    await expectLater(
      config.put('https://one.invalid', 'other', start),
      throwsStateError,
    );
    expect(await config.readToken(first), 'original');
    expect(starts, 1);
  });
}
