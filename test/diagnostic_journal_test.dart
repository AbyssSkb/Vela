import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:vela/diagnostic_journal.dart';
import 'package:vela/transfer_failure.dart';

void main() {
  late Directory root;
  setUp(
    () async =>
        root = await Directory.systemTemp.createTemp('vela-diagnostics-'),
  );
  tearDown(() async => root.delete(recursive: true));

  List<Map<String, dynamic>> decode(DiagnosticJournalSnapshot snapshot) => [
    for (final line in snapshot.lines) jsonDecode(line) as Map<String, dynamic>,
  ];

  test('rotates within the byte budget and restores the recent operation after restart', () async {
    const limit = 1024;
    final journal = DiagnosticJournal(
      directory: () async => root,
      segmentBytes: limit,
    );
    late DiagnosticOperation last;
    for (var i = 0; i < 20; i++) {
      last = journal.beginOperation();
      journal.record('sendStarted', operation: last, count: i);
      journal.record(
        'sendFailed',
        operation: last,
        failure: TransferFailure.network,
        count: i,
      );
      await journal.snapshot();
    }
    final files = await root
        .list()
        .where((entry) => entry is File)
        .cast<File>()
        .toList();
    expect(files.length, 2);
    for (final file in files)
      expect(await file.length(), lessThanOrEqualTo(limit));
    final reopened = DiagnosticJournal(
      directory: () async => root,
      segmentBytes: limit,
    );
    final snapshot = await reopened.snapshot();
    final records = decode(snapshot);
    expect(snapshot.unavailable, isFalse);
    expect(records.first['count'], greaterThan(0));
    final latest = records
        .where((record) => record['operation'] == last.id)
        .toList();
    expect(latest.map((record) => record['phase']), [
      'sendStarted',
      'sendFailed',
    ]);
    expect(latest.last['code'], 'network');
    expect(
      latest.last['elapsedMs'],
      greaterThanOrEqualTo(latest.first['elapsedMs'] as int),
    );
  });

  test('exports only allowed fields, even when stored records contain private values', () async {
    final journal = DiagnosticJournal(directory: () async => root);
    journal.record('startup_node_begin');
    journal.record('/private/filename.txt');
    await journal.snapshot();
    final current = File('${root.path}/current.jsonl');
    await current.writeAsString(
      '${jsonEncode({'time': DateTime.now().toUtc().toIso8601String(), 'platform': Platform.operatingSystem, 'phase': 'receiveFailed', 'code': 'file:///private/secret.txt', 'operation': 42, 'ip': '192.0.2.5', 'name': 'Personal phone'})}\nnot JSON\n',
      mode: FileMode.append,
    );
    final snapshot = await journal.snapshot();
    expect(snapshot.lines.join(), isNot(contains('/private/')));
    expect(snapshot.lines.join(), isNot(contains('192.0.2.5')));
    expect(snapshot.lines.join(), isNot(contains('Personal phone')));
    final records = decode(snapshot);
    expect(records.map((record) => record['phase']), [
      'startup_node_begin',
      'receiveFailed',
    ]);
    expect(records.last['operation'], 42);
    expect(records.last.containsKey('code'), isFalse);
  });

  test('failed storage is best effort and later recording resumes', () async {
    final blocker = File('${root.path}/blocked')
      ..writeAsStringSync('not a directory');
    var directory = Directory(blocker.path);
    final journal = DiagnosticJournal(directory: () async => directory);
    journal.record('starting');
    final failed = await journal.snapshot();
    expect(failed.unavailable, isTrue);
    expect(failed.dropped, 1);
    directory = Directory('${root.path}/recovered');
    journal.record('ready');
    final resumed = await journal.snapshot();
    expect(resumed.unavailable, isFalse);
    expect(resumed.dropped, 1);
    expect(decode(resumed).single['phase'], 'ready');
  });

  test(
    'clear removes queued and stored records but allows new events',
    () async {
      final journal = DiagnosticJournal(directory: () async => root);
      journal.record('starting');
      await journal.snapshot();
      journal.record('ready');
      await journal.clear();
      expect((await journal.snapshot()).lines, isEmpty);
      journal.record('networkChanged');
      expect(
        decode(await journal.snapshot()).single['phase'],
        'networkChanged',
      );
    },
  );
}
