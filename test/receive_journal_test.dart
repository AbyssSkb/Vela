import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:vela/content_kind.dart';
import 'package:vela/receive_journal.dart';
import 'package:vela/received_content.dart';
import 'package:vela/received_storage.dart';
import 'package:vela/transfer_history.dart';
import 'package:vela/transfer_history_store.dart';

import 'support/fakes.dart';

class RejectFirstHistoryWrite extends InMemorySharedPreferencesStore {
  RejectFirstHistoryWrite() : super.empty();
  bool reject = true;

  @override
  Future<bool> setValue(String valueType, String key, Object value) async {
    if (reject && key == 'flutter.history_crash-test') {
      reject = false;
      return false;
    }
    return super.setValue(valueType, key, value);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const pathProvider = MethodChannel('plugins.flutter.io/path_provider');
  const filesChannel = MethodChannel('vela/files');
  const storageChannel = MethodChannel('vela/storage');
  const profile = 'crash-test';
  const storage = ReceivedStorage(platform: TargetPlatform.android);
  late Directory base;
  late SharedPreferences prefs;
  late TransferHistoryStore history;
  late List<MethodCall> storageCalls;
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  setUp(() async {
    base = await Directory.systemTemp.createTemp('vela-receive-journal-');
    SharedPreferences.setMockInitialValues({});
    prefs = await SharedPreferences.getInstance();
    history = TransferHistoryStore(profile)..load(prefs);
    storageCalls = [];
    messenger.setMockMethodCallHandler(pathProvider, (_) async => base.path);
    messenger.setMockMethodCallHandler(storageChannel, (call) async {
      storageCalls.add(call);
      throw StateError('Recovery must not publish again');
    });
    messenger.setMockMethodCallHandler(filesChannel, (call) async {
      if (call.method == 'existsUri') return true;
      return null;
    });
  });

  tearDown(() async {
    messenger.setMockMethodCallHandler(pathProvider, null);
    messenger.setMockMethodCallHandler(storageChannel, null);
    messenger.setMockMethodCallHandler(filesChannel, null);
    await base.delete(recursive: true);
  });

  Future<ReceiveJournal> intent({bool staging = true}) async {
    final destination = (await storage.receiveDirectory(
      profile,
      TransferKind.batch,
    )).path;
    return ReceiveJournal.begin(
      profile: profile,
      destination: destination,
      staging: staging,
      kind: TransferKind.batch,
      offeredName: '',
      contentName: '2 files',
      sender: 'Phone',
      batchId: 'batch',
      count: 2,
    );
  }

  Future<List<String>> commitTransport(ReceiveJournal journal) async {
    final paths = <String>[];
    for (final name in ['a.txt', 'b.txt']) {
      final file = File('${journal.destination}/$name');
      await file.writeAsString(name, flush: true);
      paths.add(file.path);
    }
    await writeReceiveCompletion(journal.completionPath, paths);
    return paths;
  }

  Future<({int recovered, bool savedPrivately, bool failed})> recover() =>
      recoverReceivedContent(
        profile: profile,
        history: history,
        storage: storage,
      );

  test(
    'unfinished private receive is cleaned without importing partial files',
    () async {
      final journal = await intent();
      final partial = File('${journal.destination}/a.txt');
      await partial.writeAsString('partial');
      expect(await recover(), (
        recovered: 0,
        savedPrivately: false,
        failed: false,
      ));
      expect(await partial.exists(), isFalse);
      expect(history.records.value, isEmpty);
      expect(await ReceiveJournal.pending(profile), isEmpty);
    },
  );

  test('a transport-complete batch restores private history without a second publish', () async {
    final journal = await intent();
    final paths = await commitTransport(journal);
    expect(await recover(), (
      recovered: 1,
      savedPrivately: true,
      failed: false,
    ));
    expect(
      history.records.value.map((record) => record.fileReference).toSet(),
      paths.toSet(),
    );
    expect(history.records.value.map((record) => record.receiveId).toSet(), {
      journal.id,
    });
    expect(history.records.value.map((record) => record.batchId).toSet(), {
      'batch',
    });
    for (final path in paths) expect(await File(path).exists(), isTrue);
    history = TransferHistoryStore(profile)..load(prefs);
    expect(await recover(), (
      recovered: 0,
      savedPrivately: false,
      failed: false,
    ));
    expect(history.records.value.length, 2);
    expect(storageCalls, isEmpty);
  });

  test(
    'a failed history write retains the verified journal across restart',
    () async {
      SharedPreferencesStorePlatform.instance = RejectFirstHistoryWrite();
      final journal = await intent();
      final paths = await commitTransport(journal);
      expect(await recover(), (
        recovered: 0,
        savedPrivately: false,
        failed: true,
      ));
      expect(history.records.value, isEmpty);
      expect(await journal.hasCompletion, isTrue);
      await prefs.reload();
      history = TransferHistoryStore(profile)..load(prefs);
      expect(await recover(), (
        recovered: 1,
        savedPrivately: true,
        failed: false,
      ));
      expect(
        history.records.value.map((record) => record.fileReference).toSet(),
        paths.toSet(),
      );
      expect(await ReceiveJournal.pending(profile), isEmpty);
    },
  );

  test(
    'changed staged contents are not mistaken for the verified batch',
    () async {
      final journal = await intent();
      final paths = await commitTransport(journal);
      await File(paths.first).writeAsString('other');
      expect(await recover(), (
        recovered: 0,
        savedPrivately: false,
        failed: true,
      ));
      expect(history.records.value, isEmpty);
      expect(await File(paths.first).exists(), isTrue);
      expect((await ReceiveJournal.pending(profile)).single.id, journal.id);
    },
  );

  test(
    'publication references survive staging removal and history replay',
    () async {
      final journal = await intent();
      final paths = await commitTransport(journal);
      const saved = [
        SavedReceivedFile(
          reference: 'content://test/1',
          name: 'a.txt',
          size: 5,
        ),
        SavedReceivedFile(
          reference: 'content://test/2',
          name: 'b.txt',
          size: 5,
        ),
      ];
      await journal.recordPublished(saved);
      for (final path in paths) await File(path).delete();
      // Simulate exit after durable history commit but before journal cleanup.
      await history.addAll([
        for (final file in saved)
          TransferRecord(
            name: file.name,
            peer: journal.sender,
            time: journal.time,
            kind: HistoryKind.file,
            received: true,
            fileReference: file.reference,
            size: file.size,
            batchId: journal.batchId,
            receiveId: journal.id,
          ),
      ]);
      history = TransferHistoryStore(profile)..load(prefs);
      expect(await recover(), (
        recovered: 1,
        savedPrivately: false,
        failed: false,
      ));
      expect(history.records.value.length, 2);
      expect(
        history.records.value.map((record) => record.fileReference).toSet(),
        saved.map((file) => file.reference).toSet(),
      );
      expect(await ReceiveJournal.pending(profile), isEmpty);
      expect(storageCalls, isEmpty);
    },
  );

  test(
    'confirmed cancellation never recovers discarded private files',
    () async {
      final journal = await intent();
      final paths = await commitTransport(journal);
      await journal.recordCancelled();
      expect(await recover(), (
        recovered: 0,
        savedPrivately: false,
        failed: false,
      ));
      expect(history.records.value, isEmpty);
      for (final path in paths) expect(await File(path).exists(), isFalse);
    },
  );

  test(
    'unreadable recovery intent is reported without deleting private data',
    () async {
      final journal = await intent();
      final partial = File('${journal.destination}/a.txt');
      await partial.writeAsString('retain this');
      await File('${journal.directory.path}/intent.json')
          .writeAsString('not JSON');
      expect(await recover(), (
        recovered: 0,
        savedPrivately: false,
        failed: true,
      ));
      expect(await partial.readAsString(), 'retain this');
      expect(history.records.value, isEmpty);
    },
  );
}
