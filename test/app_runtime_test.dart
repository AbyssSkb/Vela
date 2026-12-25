import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite/sqflite.dart';
// ignore: implementation_imports, depend_on_referenced_packages
import 'package:sqflite_common/src/factory.dart';
import 'package:vela/app_runtime.dart';
import 'package:vela/src/rust/api/node.dart';
import 'package:vela/src/rust/frb_generated.dart';

import 'support/fakes.dart';

class _MemoryDatabase implements Database {
  final writeStarted = Completer<void>();
  final releaseWrite = Completer<void>();
  bool holdWrite = false;
  bool closed = false;
  int failedCloses = 0;
  bool failClose = false;

  @override
  Future<List<Map<String, Object?>>> rawQuery(
    String sql, [
    List<Object?>? arguments,
  ]) async => [];

  @override
  Future<void> execute(String sql, [List<Object?>? arguments]) async {}

  @override
  Future<List<Map<String, Object?>>> query(
    String table, {
    bool? distinct,
    List<String>? columns,
    String? where,
    List<Object?>? whereArgs,
    String? groupBy,
    String? having,
    String? orderBy,
    int? limit,
    int? offset,
  }) async => [];

  @override
  Future<int> insert(
    String table,
    Map<String, Object?> values, {
    String? nullColumnHack,
    ConflictAlgorithm? conflictAlgorithm,
  }) async {
    if (holdWrite) {
      writeStarted.complete();
      await releaseWrite.future;
    }
    return 1;
  }

  @override
  Future<void> close() async {
    if (failClose) {
      failedCloses++;
      throw StateError('could not close database');
    }
    closed = true;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _MemoryFactory implements SqfliteDatabaseFactory {
  _MemoryFactory(this.database);
  final _MemoryDatabase database;
  int opens = 0;

  @override
  Future<Database> openDatabase(
    String path, {
    OpenDatabaseOptions? options,
  }) async {
    opens++;
    await options?.onConfigure?.call(database);
    return database;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _RetryCloseNode extends FakeNode {
  bool parked = false;
  bool failPark = false;

  @override
  Future<void> parkReceiver() async {
    if (failPark) throw StateError('native listener unavailable');
    parked = true;
  }

  bool failClose = false;
  int failedCloses = 0;

  @override
  Future<void> close() async {
    if (failClose) {
      failedCloses++;
      throw StateError('could not close node');
    }
    await super.close();
  }
}

class _GatedStart extends FakeRustApi {
  _GatedStart(super.node);
  final started = Completer<void>();
  final release = Completer<void>();

  @override
  Future<VelaNode> crateApiNodeStartNode({required List<int> secret}) async {
    started.complete();
    await release.future;
    return node;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const paths = MethodChannel('plugins.flutter.io/path_provider');
  const device = MethodChannel('vela/device');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late _MemoryDatabase database;
  late _MemoryFactory factory;
  late AppRuntime runtime;
  late _RetryCloseNode node;

  setUp(() {
    database = _MemoryDatabase();
    factory = _MemoryFactory(database);
    databaseFactory = factory;
    SharedPreferences.setMockInitialValues({});
    node = _RetryCloseNode();
    RustLib.initMock(api: FakeRustApi(node));
    messenger.setMockMethodCallHandler(
      paths,
      (_) async => '/virtual/vela-runtime',
    );
    messenger.setMockMethodCallHandler(
      device,
      (_) async => {'name': 'Test', 'type': 'desktop'},
    );
    runtime = AppRuntime(
      profile: 'test',
      testIdentity: true,
      recordDiagnostic: (_) {},
      onStartupFailure: (_) {},
      onMembershipChanging: (_, __) {},
      onStateChanged: (_, __) {},
      onMembershipWriteFinished: (_) {},
    );
  });

  tearDown(() async {
    await runtime.dispose();
    RustLib.dispose();
    messenger.setMockMethodCallHandler(paths, null);
    messenger.setMockMethodCallHandler(device, null);
  });

  test('discovery stays private until enabled for this identity', () async {
    SharedPreferences.setMockInitialValues({'lan_discovery_other': true});
    await runtime.start();
    expect(node.lanDiscovery, isFalse);
    await runtime.setLanDiscovery(true);
    expect(node.lanDiscovery, isTrue);
    final settings = await SharedPreferences.getInstance();
    expect(settings.getBool('lan_discovery_test'), isTrue);
    await runtime.setLanDiscovery(false);
    expect(node.lanDiscovery, isFalse);
    expect(settings.getBool('lan_discovery_test'), isFalse);
    expect(settings.getBool('lan_discovery_other'), isTrue);
  });

  test('startup restores explicit local discovery consent', () async {
    SharedPreferences.setMockInitialValues({'lan_discovery_test': true});
    await runtime.start();
    expect(node.lanDiscovery, isTrue);
    expect(runtime.lanDiscovery, isTrue);
  });

  test('repeated start keeps the same node and store', () async {
    final first = await runtime.start();
    expect(await runtime.start(), same(first));
    expect(factory.opens, 1);
  });

  test(
    'close drains persisted device changes before closing the node',
    () async {
      await runtime.start();
      database.holdWrite = true;
      final write = runtime.devices!.pair(peerId, 'Phone', 'mobile');
      await database.writeStarted.future;
      final closing = runtime.close();
      expect(runtime.node, isNull);
      expect(node.closed, isFalse);
      expect(database.closed, isFalse);
      database.releaseWrite.complete();
      await write;
      await closing;
      expect(database.closed, isTrue);
      expect(node.closed, isTrue);
    },
  );

  test('handoff drains trust writes before retaining the receiver across UI disposal', () async {
    await runtime.start();
    database.holdWrite = true;
    final write = runtime.devices!.pair(peerId, 'Phone', 'mobile');
    await database.writeStarted.future;
    final parking = runtime.close(keepReceiving: true);
    expect(node.parked, isFalse);
    expect(runtime.node, isNull);
    database.releaseWrite.complete();
    await write;
    await parking;
    await runtime.dispose();
    expect(database.closed, isTrue);
    expect(node.parked, isTrue);
    expect(node.closed, isFalse);
  });

  test(
    'failed handoff closes the endpoint so a fresh listener can bind',
    () async {
      await runtime.start();
      node.failPark = true;
      await expectLater(runtime.close(keepReceiving: true), throwsStateError);
      expect(database.closed, isTrue);
      expect(node.closed, isTrue);
      expect(node.parked, isFalse);
    },
  );

  test(
    'failed close retains the node and prevents replacement until retry',
    () async {
      await runtime.start();
      node.failClose = true;
      await expectLater(runtime.close(), throwsStateError);
      expect(runtime.node, isNull);
      expect(database.closed, isTrue);

      await expectLater(runtime.start(), throwsStateError);
      expect(node.failedCloses, 2);
      expect(factory.opens, 1);

      node.failClose = false;
      await runtime.close();
      expect(node.closed, isTrue);
      RustLib.dispose();
      final replacement = FakeNode();
      RustLib.initMock(api: FakeRustApi(replacement));
      expect((await runtime.start())?.node, same(replacement));
      expect(factory.opens, 2);
    },
  );

  test(
    'failed store close can be retried without reopening the node',
    () async {
      await runtime.start();
      database.failClose = true;
      await expectLater(runtime.close(), throwsStateError);
      expect(database.failedCloses, 1);
      expect(node.closed, isTrue);
      expect(database.closed, isFalse);
      expect(runtime.node, isNull);

      database.failClose = false;
      await runtime.close();
      expect(database.closed, isTrue);
      expect(factory.opens, 1);
    },
  );

  test('dispose rejects and cleans a late startup result', () async {
    RustLib.dispose();
    final api = _GatedStart(node);
    RustLib.initMock(api: api);
    final opening = runtime.start();
    await api.started.future;
    final closing = runtime.dispose();
    api.release.complete();
    expect(await opening, isNull);
    await closing;
    expect(runtime.node, isNull);
    expect(database.closed, isTrue);
    expect(node.closed, isTrue);
  });
}
