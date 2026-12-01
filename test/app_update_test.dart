import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' as crypto;
import 'package:cryptography/cryptography.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela/app_update.dart';
import 'package:vela/app_update_tile.dart';
import 'package:vela/l10n/generated/app_localizations.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('vela/update-test');
  const repository = 'AbyssSkb/Vela';
  const assetUrl =
      'https://github.com/AbyssSkb/Vela/releases/download/v1.1.0/Vela-1.1.0-linux-x64.AppImage';
  final bytes = utf8.encode('verified update fixture');
  late SimpleKeyPair keyPair;
  late String publicKey;

  Future<List<int>> envelope(Map<String, dynamic> payload) async {
    final encoded = utf8.encode(jsonEncode(payload));
    final signature = await Ed25519().sign(encoded, keyPair: keyPair);
    return utf8.encode(
      jsonEncode({
        'payload': base64Encode(encoded),
        'signature': base64Encode(signature.bytes),
      }),
    );
  }

  Map<String, dynamic> payload({
    String version = '1.1.0',
    int build = 6,
    String platform = 'linux',
    String arch = 'x64',
    String? url,
    String? sha256,
    int? size,
  }) => {
    'version': version,
    'build': build,
    'platform': platform,
    'arch': arch,
    'url':
        url ??
        'https://github.com/$repository/releases/download/v$version/Vela-$version-$platform-$arch${switch (platform) {
          'android' => '.apk',
          'linux' => '.AppImage',
          'macos' => '.zip',
          'windows' => '-setup.exe',
          _ => '',
        }}',
    'sha256': sha256 ?? crypto.sha256.convert(bytes).toString(),
    'size': size ?? bytes.length,
  };

  Future<AppUpdateManifest> verify(List<int> data) => AppUpdateManifest.verify(
    data,
    publicKey: publicKey,
    platform: 'linux',
    arch: 'x64',
    repository: repository,
  );

  Future<dynamic> nativeCall(String method, [Object? arguments]) {
    const codec = StandardMethodCodec();
    final result = Completer<dynamic>();
    ServicesBinding.instance.channelBuffers.push(
      channel.name,
      codec.encodeMethodCall(MethodCall(method, arguments)),
      (ByteData? reply) {
        try {
          result.complete(codec.decodeEnvelope(reply!));
        } catch (error, stack) {
          result.completeError(error, stack);
        }
      },
    );
    return result.future;
  }

  setUpAll(() async {
    keyPair = await Ed25519().newKeyPairFromSeed(
      List<int>.generate(32, (i) => i),
    );
    publicKey = base64Encode((await keyPair.extractPublicKey()).bytes);
  });

  test(
    'signed metadata validates platform, URL and monotonic versions',
    () async {
      final manifest = await verify(await envelope(payload()));
      expect(manifest.newerThan('1.0.0', 5), isTrue);
      expect(manifest.newerThan('1.1.0', 6), isFalse);
      expect(manifest.newerThan('1.2.0', 5), isFalse);
      expect(manifest.newerThan('1.0.0', 7), isFalse);
      expect(manifest.newerThan('1.1.0-beta.1', 5), isFalse);
      final prerelease = await verify(
        await envelope(payload(version: '1.1.0-beta.2', build: 7)),
      );
      expect(prerelease.newerThan('1.1.0-beta.1', 6), isTrue);
      expect(prerelease.newerThan('1.1.0', 6), isFalse);
    },
  );

  test('modified signed payload is rejected before trusting fields', () async {
    final original = jsonDecode(utf8.decode(await envelope(payload()))) as Map;
    original['payload'] = base64Encode(
      utf8.encode(jsonEncode(payload(version: '9.0.0'))),
    );
    await expectLater(
      verify(utf8.encode(jsonEncode(original))),
      throwsFormatException,
    );
  });

  test('even signed metadata cannot target another platform or URL', () async {
    for (final invalid in [
      payload(platform: 'windows'),
      payload(arch: 'arm64'),
      payload(
        url: 'http://github.com/AbyssSkb/Vela/releases/download/v1/a.AppImage',
      ),
      payload(url: 'https://example.com/a.AppImage'),
      payload(
        url: 'https://github.com/another/project/releases/download/v1/a.AppImage',
      ),
      payload(url: '$assetUrl?redirect=elsewhere'),
      payload(url: '$assetUrl.exe'),
      payload(url: assetUrl.replaceFirst('/v1.1.0/', '/v1.2.0/')),
      payload(url: assetUrl.replaceFirst('Vela-1.1.0', 'Vela-1.2.0')),
      payload(url: assetUrl.replaceFirst('-x64.', '-arm64.')),
      payload(build: 65536),
      payload(size: 1024 * 1024 * 1024 + 1),
      payload(sha256: 'invalid'),
    ]) {
      await expectLater(verify(await envelope(invalid)), throwsFormatException);
    }
  });

  test(
    'macOS metadata requires a correctly encoded Sparkle archive signature',
    () async {
      for (final signature in [null, 'AA==']) {
        final metadata = {
          ...payload(
            platform: 'macos',
            arch: 'arm64',
            url: 'https://github.com/AbyssSkb/Vela/releases/download/v1.1.0/Vela-1.1.0-macos-arm64.zip',
          ),
          'edSignature': signature,
        };
        await expectLater(
          AppUpdateManifest.verify(
            await envelope(metadata),
            publicKey: publicKey,
            platform: 'macos',
            arch: 'arm64',
            repository: repository,
          ),
          throwsFormatException,
        );
      }
    },
  );

  group('download and installation', () {
    late Directory cache;
    late List<MethodCall> calls;
    late AppUpdateController controller;
    late List<int> signed;
    late List<int> downloaded;
    late int requests;

    setUp(() async {
      cache = await Directory.systemTemp.createTemp('vela-update-test-');
      calls = [];
      requests = 0;
      signed = await envelope(payload());
      downloaded = bytes;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            calls.add(call);
            if (call.method == 'getUpdateDirectory') return cache.path;
            return null;
          });
      controller = AppUpdateController(
        platform: 'linux',
        arch: 'x64',
        version: '1.0.0',
        build: 5,
        publicKey: publicKey,
        channel: channel,
        readUrl: (url) {
          requests++;
          return Stream.value(url.path.endsWith('.json') ? signed : downloaded);
        },
      );
    });

    tearDown(() async {
      controller.dispose();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
      await cache.delete(recursive: true);
    });

    for (final (installed, offered, feed, expected) in [
      ('1.0.0-beta.1', '1.1.0-beta.2', 'updates', AppUpdateState.ready),
      ('1.0.0', '1.1.0', 'updates-stable', AppUpdateState.ready),
      ('1.0.0', '1.1.0-beta.2', 'updates-stable', AppUpdateState.error),
      ('1.0.0-beta.1', '1.1.0', 'updates', AppUpdateState.error),
    ]) {
      test(
        '$installed only accepts its own update channel ($offered)',
        () async {
          controller.dispose();
          signed = await envelope(payload(version: offered));
          final urls = <Uri>[];
          controller = AppUpdateController(
            platform: 'linux',
            arch: 'x64',
            version: installed,
            build: 5,
            publicKey: publicKey,
            channel: channel,
            readUrl: (url) {
              urls.add(url);
              return Stream.value(url.path.endsWith('.json') ? signed : bytes);
            },
          );
          await controller.start();
          expect(
            urls.first.path,
            '/$repository/releases/download/$feed/linux-x64.json',
          );
          expect(controller.state, expected);
          if (expected == AppUpdateState.error) {
            expect(controller.errorCode, 'verification_failed');
            expect(urls, hasLength(1));
          } else {
            expect(urls, hasLength(2));
          }
        },
      );
    }

    test('Linux rollback is reported before checking again', () async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            if (call.method == 'takeRollback') return true;
            if (call.method == 'getUpdateDirectory') return cache.path;
            return null;
          });
      await controller.start();
      expect(controller.state, AppUpdateState.error);
      expect(controller.errorCode, 'rolled_back');
      expect(requests, 0);
      expect(controller.canCheck, isTrue);
      await controller.check();
      expect(controller.state, AppUpdateState.ready);
      expect(requests, 2);
    });

    test(
      'downloads automatically but installation waits for an idle app',
      () async {
        await controller.start();
        expect(controller.state, AppUpdateState.ready);
        expect(requests, 2);
        expect(controller.busy, isTrue);
        await expectLater(controller.install(), throwsStateError);
        expect(calls.where((c) => c.method == 'installDownloaded'), isEmpty);
        await controller.setBusy(false);
        await controller.install();
        final installed = calls.singleWhere(
          (c) => c.method == 'installDownloaded',
        );
        final args = installed.arguments as Map;
        expect(args['sha256'], crypto.sha256.convert(bytes).toString());
        expect(await File(args['path'] as String).readAsBytes(), bytes);
      },
    );

    test(
      'tampered download is rejected and partial content is removed',
      () async {
        downloaded = List<int>.filled(bytes.length, 0);
        await controller.start();
        expect(controller.state, AppUpdateState.error);
        expect(controller.errorCode, 'verification_failed');
        expect(await cache.list().toList(), isEmpty);
        expect(calls.where((c) => c.method == 'installDownloaded'), isEmpty);
      },
    );

    test(
      'oversized download is rejected before it can fill the cache',
      () async {
        downloaded = List<int>.filled(bytes.length + 1, 0);
        await controller.start();
        expect(controller.state, AppUpdateState.error);
        expect(await cache.list().toList(), isEmpty);
      },
    );

    test(
      'cached update is checked again immediately before installing',
      () async {
        await controller.start();
        await controller.setBusy(false);
        final file = (await cache.list().toList()).single as File;
        await file.writeAsString('replaced after download');
        await controller.install();
        expect(controller.state, AppUpdateState.error);
        expect(controller.errorCode, 'verification_failed');
        expect(calls.where((c) => c.method == 'installDownloaded'), isEmpty);
        expect(controller.canCheck, isTrue);
        await controller.check();
        expect(controller.state, AppUpdateState.ready);
        expect(requests, 4);
        expect(await file.readAsBytes(), bytes);
      },
    );

    test(
      'removed update cache can be downloaded again without restarting',
      () async {
        await controller.start();
        await controller.setBusy(false);
        final file = (await cache.list().toList()).single as File;
        await file.delete();

        await controller.install();
        expect(controller.state, AppUpdateState.error);
        expect(controller.errorCode, 'update_failed');
        expect(controller.canCheck, isTrue);
        expect(controller.canInstall, isFalse);
        expect(calls.where((c) => c.method == 'installDownloaded'), isEmpty);

        await controller.check();
        expect(controller.state, AppUpdateState.ready);
        expect(requests, 4);
        await controller.install();
        final installed = calls.singleWhere(
          (c) => c.method == 'installDownloaded',
        );
        final args = installed.arguments as Map;
        expect(await File(args['path'] as String).readAsBytes(), bytes);
      },
    );

    test('truncated update cache can be downloaded again', () async {
      await controller.start();
      await controller.setBusy(false);
      final file = (await cache.list().toList()).single as File;
      await file.writeAsBytes([0]);
      await controller.install();
      expect(controller.state, AppUpdateState.error);
      expect(controller.errorCode, 'verification_failed');
      expect(calls.where((c) => c.method == 'installDownloaded'), isEmpty);
      await controller.check();
      expect(controller.state, AppUpdateState.ready);
      expect(requests, 4);
      expect(await file.readAsBytes(), bytes);
    });

    test(
      'abandoned staging directories are reclaimed before downloading',
      () async {
        final stage = await Directory('${cache.path}/download-abandoned')
            .create();
        await File('${stage.path}/.lock').writeAsString('');
        await File('${stage.path}/payload').writeAsBytes(bytes);
        await controller.start();
        expect(controller.state, AppUpdateState.ready);
        expect(await stage.exists(), isFalse);
        expect(await cache.list().toList(), hasLength(1));
      },
    );

    test('missing release key leaves development builds offline', () async {
      controller.dispose();
      controller = AppUpdateController(
        platform: 'linux',
        arch: 'x64',
        version: '1.0.0',
        build: 5,
        publicKey: '',
        channel: channel,
        readUrl: (_) {
          requests++;
          throw StateError('Must not request updates');
        },
      );
      await controller.start();
      expect(controller.state, AppUpdateState.disabled);
      expect(requests, 0);
    });

    test('macOS waits for consent and drains the app before install', () async {
      controller.dispose();
      var prepared = 0;
      final archiveSignature = await Ed25519().sign(bytes, keyPair: keyPair);
      signed = await envelope({
        ...payload(
          platform: 'macos',
          arch: 'arm64',
          url: 'https://github.com/AbyssSkb/Vela/releases/download/v1.1.0/Vela-1.1.0-macos-arm64.zip',
        ),
        'edSignature': base64Encode(archiveSignature.bytes),
      });
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            calls.add(call);
            if (call.method == 'getUpdateDirectory') return cache.path;
            if (call.method == 'installDownloaded') {
              expect(controller.installing, isTrue);
              expect(await nativeCall('prepareInstall'), isTrue);
              final args = call.arguments as Map;
              final feed = Uri.parse(args['feedUrl'] as String);
              expect(args['publicKey'], publicKey);
              expect(feed.scheme, 'http');
              expect(feed.host, '127.0.0.1');
              expect(
                feed.path,
                matches(RegExp(r'^/[a-f0-9]{64}/appcast\.xml$')),
              );
              final client = _LoopbackHttpOverrides().createHttpClient(null);
              try {
                final response = await (await client.getUrl(feed)).close();
                expect(response.statusCode, HttpStatus.ok);
                final xml = await response.transform(utf8.decoder).join();
                expect(xml, contains('sparkle:version="6"'));
                expect(
                  xml,
                  contains(
                    'sparkle:edSignature="${base64Encode(archiveSignature.bytes)}"',
                  ),
                );
                final asset = feed.replace(
                  path: feed.path.replaceFirst('appcast.xml', 'payload.zip'),
                );
                final content = await (await client.getUrl(asset)).close();
                expect(
                  await content.fold<List<int>>(
                    [],
                    (buffer, chunk) => buffer..addAll(chunk),
                  ),
                  bytes,
                );
                final denied = await (await client.getUrl(
                  feed.replace(path: '/appcast.xml'),
                )).close();
                expect(denied.statusCode, HttpStatus.notFound);
                await denied.drain<void>();
                final readOnly = await (await client.postUrl(feed)).close();
                expect(readOnly.statusCode, HttpStatus.methodNotAllowed);
                await readOnly.drain<void>();
              } finally {
                client.close(force: true);
              }
            }
            return null;
          });
      controller = AppUpdateController(
        platform: 'macos',
        arch: 'arm64',
        version: '1.0.0',
        build: 5,
        publicKey: publicKey,
        channel: channel,
        readUrl: (url) =>
            Stream.value(url.path.endsWith('.json') ? signed : bytes),
        prepareInstall: () async {
          prepared++;
        },
      );
      await controller.start();
      expect(controller.state, AppUpdateState.ready);
      expect(prepared, 0);
      expect(
        calls.where((call) => call.method == 'installDownloaded'),
        isEmpty,
      );
      expect(await nativeCall('prepareInstall'), isFalse);
      await controller.setBusy(false);
      expect(await nativeCall('prepareInstall'), isFalse);
      await controller.install();
      expect(prepared, 1);
      expect(controller.state, AppUpdateState.installing);
      expect(
        calls.where((call) => call.method == 'installDownloaded'),
        hasLength(1),
      );
    });

    test('install distinguishes a busy app from a failed shutdown', () async {
      Object failure = PlatformException(code: 'busy');
      controller.dispose();
      controller = AppUpdateController(
        platform: 'linux',
        arch: 'x64',
        version: '1.0.0',
        build: 5,
        publicKey: publicKey,
        channel: channel,
        readUrl: (url) =>
            Stream.value(url.path.endsWith('.json') ? signed : bytes),
        prepareInstall: () async => throw failure,
      );
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            if (call.method == 'getUpdateDirectory') return cache.path;
            if (call.method == 'installDownloaded' &&
                await nativeCall('prepareInstall') != true) {
              throw PlatformException(code: 'update_failed');
            }
            return null;
          });
      await controller.start();
      await controller.setBusy(false);
      await controller.install();
      expect(controller.errorCode, 'busy');
      expect(controller.canInstall, isTrue);

      failure = StateError('could not close node');
      await controller.install();
      expect(controller.errorCode, 'update_failed');
      expect(controller.canInstall, isTrue);
    });

    test('failed macOS handoff closes the temporary local feed', () async {
      controller.dispose();
      Uri? feed;
      final archiveSignature = await Ed25519().sign(bytes, keyPair: keyPair);
      signed = await envelope({
        ...payload(
          platform: 'macos',
          arch: 'arm64',
          url: 'https://github.com/AbyssSkb/Vela/releases/download/v1.1.0/Vela-1.1.0-macos-arm64.zip',
        ),
        'edSignature': base64Encode(archiveSignature.bytes),
      });
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            if (call.method == 'getUpdateDirectory') return cache.path;
            if (call.method == 'installDownloaded') {
              feed = Uri.parse((call.arguments as Map)['feedUrl'] as String);
              throw PlatformException(code: 'update_failed');
            }
            return null;
          });
      controller = AppUpdateController(
        platform: 'macos',
        arch: 'arm64',
        version: '1.0.0',
        build: 5,
        publicKey: publicKey,
        channel: channel,
        readUrl: (url) =>
            Stream.value(url.path.endsWith('.json') ? signed : bytes),
      );
      await controller.start();
      await controller.setBusy(false);
      await controller.install();
      expect(controller.state, AppUpdateState.ready);
      final client = _LoopbackHttpOverrides().createHttpClient(null)
        ..connectionTimeout = const Duration(seconds: 1);
      try {
        await expectLater(
          client.getUrl(feed!),
          throwsA(isA<SocketException>()),
        );
      } finally {
        client.close(force: true);
      }
    });

    Widget updatePage(AppUpdateController controller, {double scale = 1}) =>
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: TextScaler.linear(scale)),
            child: child!,
          ),
          home: Scaffold(body: AppUpdateTile(controller: controller)),
        );

    testWidgets('check and retry work in a narrow window with large text', (
      tester,
    ) async {
      await tester.binding.setSurfaceSize(const Size(320, 480));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      var checks = 0;
      final offline = AppUpdateController(
        version: '1.0.0',
        readUrl: (_) {
          checks++;
          throw const SocketException('offline');
        },
      )..state = AppUpdateState.current;
      addTearDown(offline.dispose);
      await tester.pumpWidget(updatePage(offline, scale: 1.5));
      expect(find.text('Up to date'), findsOneWidget);
      final check = find.widgetWithText(TextButton, 'Check');
      expect(check.hitTestable(), findsOneWidget);

      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(checks, 1);
      expect(find.text('Could not update.'), findsOneWidget);

      await tester.tap(find.widgetWithText(TextButton, 'Retry'));
      await tester.pumpAndSettle();
      expect(checks, 2);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('installed version is visible when updates are disabled', (
      tester,
    ) async {
      final preview = AppUpdateController(version: '1.0.0-beta.5', build: 10);
      addTearDown(preview.dispose);
      await tester.pumpWidget(updatePage(preview));
      expect(find.text('1.0.0-beta.5'), findsOneWidget);
      expect(
        find.byTooltip('Updates are unavailable in this build'),
        findsNothing,
      );
      expect(find.byType(TextButton), findsNothing);
      expect(
        tester.getCenter(find.text('Version')).dy,
        tester.getCenter(find.text('1.0.0-beta.5')).dy,
      );
    });

    testWidgets('ready updates require explicit confirmation', (tester) async {
      await tester.runAsync(controller.start);
      await controller.setBusy(false);
      await tester.pumpWidget(updatePage(controller));
      final install = find.byKey(const ValueKey('install-update'));
      expect(find.text('1.1.0'), findsOneWidget);
      expect(find.byType(TextButton), findsNothing);
      expect(
        tester.getCenter(find.text('1.1.0')).dy,
        tester.getCenter(install).dy,
      );
      await tester.tap(install);
      await tester.pumpAndSettle();
      expect(find.text('Install update?'), findsOneWidget);
      expect(calls.where((c) => c.method == 'installDownloaded'), isEmpty);
      await tester.tap(find.text('Later'));
      await tester.pumpAndSettle();
      expect(calls.where((c) => c.method == 'installDownloaded'), isEmpty);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('an incoming transfer while confirming prevents installation', (
      tester,
    ) async {
      await tester.runAsync(controller.start);
      await controller.setBusy(false);
      await tester.pumpWidget(updatePage(controller));
      await tester.tap(find.byKey(const ValueKey('install-update')));
      await tester.pumpAndSettle();
      await controller.setBusy(true);
      await tester.tap(find.widgetWithText(FilledButton, 'Install').last);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(
        calls.where((call) => call.method == 'installDownloaded'),
        isEmpty,
      );
      expect(find.text('Finish the current operation first'), findsWidgets);
      expect(
        tester
            .widget<FilledButton>(find.byKey(const ValueKey('install-update')))
            .onPressed,
        isNull,
      );
      await tester.pumpWidget(const SizedBox.shrink());
    });
  });
}

// Widget tests replace HttpClient; these two checks exercise a real loopback server.
class _LoopbackHttpOverrides extends HttpOverrides {}
