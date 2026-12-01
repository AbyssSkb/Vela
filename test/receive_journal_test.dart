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
import 'package:vela/src/rust/api/node.dart';
import 'package:vela/transfer_history.dart';
import 'package:vela/transfer_history_store.dart';

import 'support/fakes.dart';

class UnstartedOffer implements IncomingRequest {
  var declines = 0;

  @override
  Future<void> decline() async {
    declines++;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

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

  test('full recovery metadata declines an offer before transport without deleting retained data', () async {
    final journal = await intent();
    final paths = await commitTransport(journal);
    final root = await ReceiveJournal.root(profile);
    for (var i = 1; i < ReceiveJournal.maxPending; i++) {
      await Directory('${root.path}/receive-unreadable-$i').create();
    }
    final offer = UnstartedOffer();
    await expectLater(
      receiveAcceptedContent(
        offer: offer,
        job: FakeTransferJob(),
        profile: profile,
        kind: TransferKind.file,
        offeredName: 'file.txt',
        contentName: 'file.txt',
        senderName: () => 'Phone',
        batchId: null,
        expectedCount: 1,
        history: history,
        storage: storage,
        stillAuthorized: () => true,
        onTransportComplete: (_) => fail('transport must not start'),
        onSaved: () => fail('new file must not be saved'),
        isCancelled: () => false,
      ),
      throwsA(isA<ReceiveRecoveryLimitExceeded>()),
    );
    expect(offer.declines, 1);
    for (final path in paths) expect(await File(path).exists(), isTrue);
    expect((await root.list().toList()).length, ReceiveJournal.maxPending);
    expect(await recover(), (recovered: 1, savedPrivately: true, failed: true));
    expect(history.records.value.length, 2);
    for (final path in paths) expect(await File(path).exists(), isTrue);
    final next = await intent();
    expect(await next.directory.exists(), isTrue);
  });

  test(
    'oversized completion metadata is retained as a failed recovery',
    () async {
      final journal = await intent();
      final paths = await commitTransport(journal);
      final file = await File(journal.completionPath)
          .open(mode: FileMode.append);
      try {
        await file.truncate(8 * 1024 * 1024 + 1);
      } finally {
        await file.close();
      }
      expect(await recover(), (
        recovered: 0,
        savedPrivately: false,
        failed: true,
      ));
      expect(await File(journal.completionPath).exists(), isTrue);
      for (final path in paths) expect(await File(path).exists(), isTrue);
      expect(history.records.value, isEmpty);
    },
  );
}
