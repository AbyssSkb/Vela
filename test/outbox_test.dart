import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela/l10n/generated/app_localizations.dart';
import 'package:vela/outbox.dart';
import 'package:vela/outbox_page.dart';
import 'package:vela/src/rust/api/node.dart';

import 'support/fakes.dart';

class _OutboxNode extends FakeNode {
  final reads = <BigInt>[];
  late Completer<OutboxSnapshot> read;
  final commands = <String>[];
  late Completer<void> command;

  @override
  Future<OutboxSnapshot> waitOutbox({required BigInt afterRevision}) {
    reads.add(afterRevision);
    read = Completer<OutboxSnapshot>();
    return read.future;
  }

  void reply(int revision, List<OutboxItem> entries) => read.complete(
    OutboxSnapshot(revision: BigInt.from(revision), entries: entries),
  );

  Future<void> _record(String request) {
    commands.add(request);
    command = Completer<void>();
    return command.future;
  }

  @override
  Future<void> cancelDelivery({required String id}) => _record('cancel $id');

  @override
  Future<void> retryDelivery({required String id}) => _record('retry $id');

  @override
  Future<void> dismissDelivery({required String id}) => _record('dismiss $id');
}

OutboxItem _item(
  String status, {
  String id = 'job',
  String kind = 'file',
  String name = 'report.pdf',
  int done = 0,
  String? error,
}) => OutboxItem(
  id: id,
  peerId: peerId,
  kind: kind,
  name: name,
  count: 1,
  size: BigInt.from(100),
  done: BigInt.from(done),
  createdMs: BigInt.from(DateTime(2026, 1, 4, 10).millisecondsSinceEpoch),
  status: status,
  nextAttemptMs: status == 'waiting'
      ? BigInt.from(DateTime(2026, 1, 4, 10, 25).millisecondsSinceEpoch)
      : null,
  errorCode: error,
);

OutboxController _attach(_OutboxNode node) {
  final controller = OutboxController()..attach(node);
  addTearDown(controller.dispose);
  return controller;
}

Future<void> _show(
  WidgetTester tester,
  OutboxController controller, {
  String locale = 'en',
  String peer = 'Phone',
}) async {
  await tester.pumpWidget(
    MaterialApp(
      locale: Locale(locale),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: OutboxPage(controller: controller, peerName: (_) => peer),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('old reads and commands cannot affect a new attachment', (
    tester,
  ) async {
    final first = _OutboxNode();
    final controller = _attach(first);
    first.reply(1, [_item('waiting')]);
    await tester.pump();
    final oldCancel = controller.cancel('job');
    final next = _OutboxNode();
    controller.attach(next);
    expect(controller.entries, isEmpty);
    next.reply(1, [_item('sending'), _item('waiting', id: 'other')]);
    await tester.pump();
    final currentCancel = controller.cancel('job');
    first.reply(99, [_item('delivered')]);
    first.command.completeError(StateError('closed'));
    await oldCancel;
    await tester.pump();
    expect(controller.pendingCount, 2);
    expect(controller.sending, isTrue);
    expect(controller.actionFor('job'), OutboxAction.cancel);
    expect(controller.errorFor('job'), isNull);
    expect(first.reads, [BigInt.zero, BigInt.one]);
    next.command.complete();
    await currentCancel;
    expect(controller.pendingCount, 2);

    final detached = next.read;
    controller.detach();
    expect(controller.sending, isFalse);
    controller.attach(next);
    next.reply(2, []);
    detached.completeError(StateError('late failure'));
    await tester.pump(const Duration(hours: 1));
    expect(controller.refreshFailed, isFalse);
    expect(controller.entries, isEmpty);
    expect(next.reads, [BigInt.zero, BigInt.one, BigInt.zero, BigInt.two]);
  });

  testWidgets(
    'idle watches sleep, broken waits back off and eventually pause',
    (tester) async {
      final node = _OutboxNode();
      final controller = _attach(node);
      final entries = [_item('waiting')];
      node.reply(1, entries);
      await tester.pump();
      await tester.pump(const Duration(hours: 1));
      expect(node.reads, [BigInt.zero, BigInt.one]);
      // Simulate a working snapshot endpoint with a persistently broken wait.
      for (var attempt = 0; attempt < 10; attempt++) {
        node.read.completeError(StateError('disconnected'));
        await tester.pump();
        expect(controller.pendingCount, 1);
        expect(controller.refreshFailed, isTrue);
        final before = node.reads.length;
        await tester.pump(const Duration(minutes: 1));
        if (node.reads.length == before) break;
        expect(node.reads.last, BigInt.zero);
        node.reply(1, entries);
        await tester.pump();
      }
      expect(node.reads.length, greaterThan(2));
      expect(controller.refreshFailed, isTrue);
      final paused = node.reads.length;
      await tester.pump(const Duration(hours: 1));
      expect(node.reads, hasLength(paused));
      controller.refresh();
      controller.refresh();
      expect(node.reads, hasLength(paused + 1));
      node.reply(2, [_item('delivered')]);
      await tester.pump();
      expect(controller.refreshFailed, isFalse);
      expect(controller.pendingCount, 0);
      expect(node.reads.last, BigInt.two);
    },
  );

  testWidgets('a receipt wins a cancel race, never progress alone', (
    tester,
  ) async {
    final node = _OutboxNode();
    final controller = _attach(node);
    node.reply(1, [_item('sending', done: 50)]);
    await _show(tester, controller);
    final bar = tester.widget<LinearProgressIndicator>(
      find.byType(LinearProgressIndicator),
    );
    expect(bar.value, .5);
    expect(find.text('Retry now'), findsNothing);
    node.reply(2, [_item('sending', done: 100)]);
    await tester.pumpAndSettle();
    expect(find.text('Waiting for receipt'), findsOneWidget);
    expect(find.textContaining('Delivered'), findsNothing);
    await tester.tap(find.text('Cancel'));
    await tester.pump();
    expect(find.text('Cancelling'), findsOneWidget);
    final duplicate = controller.cancel('job');
    expect(node.commands, ['cancel job']);
    await duplicate;
    node.reply(3, [_item('delivered', done: 100)]);
    await tester.pump();
    node.command.completeError(StateError('already delivered'));
    await tester.pumpAndSettle();
    expect(find.text('Delivered · Receipt confirmed'), findsOneWidget);
    expect(find.textContaining('Couldn’t cancel'), findsNothing);
    expect(controller.pendingCount, 0);
    await tester.tap(find.text('Remove record'));
    expect(node.commands.last, 'dismiss job');
    node.command.complete();
    node.reply(4, []);
    await tester.pumpAndSettle();
    expect(find.text('Your outbox is empty'), findsOneWidget);
    expect(find.textContaining('7 days'), findsOneWidget);
  });

  testWidgets('operational errors keep the pending item and offer recovery', (
    tester,
  ) async {
    final node = _OutboxNode();
    final controller = _attach(node);
    node.reply(1, [_item('waiting', error: 'network')]);
    await _show(tester, controller);
    await tester.tap(find.text('Cancel'));
    node.command.completeError(StateError('/private/location'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Couldn’t cancel'), findsOneWidget);
    expect(find.text('Waiting to send'), findsOneWidget);
    node.read.completeError(StateError('/private/location'));
    await tester.pump(const Duration(milliseconds: 1));
    expect(find.textContaining('Couldn’t refresh'), findsOneWidget);
    expect(find.textContaining('/private/location'), findsNothing);
    await tester.tap(find.byTooltip('Retry'));
    node.reply(2, [_item('sending')]);
    await tester.pumpAndSettle();
    expect(find.textContaining('Couldn’t'), findsNothing);
    expect(find.text('Sending'), findsOneWidget);
    await tester.pump(const Duration(minutes: 5));
    expect(node.reads, [BigInt.zero, BigInt.one, BigInt.zero, BigInt.two]);
  });

  testWidgets('unsuccessful final states cannot be retried or cancelled', (
    tester,
  ) async {
    final node = _OutboxNode();
    final controller = _attach(node);
    node.reply(1, []);
    await _show(tester, controller);
    var revision = 1;
    for (final (status, label, detail) in [
      ('failed', 'Could not send', 'Not enough storage space'),
      ('expired', 'Expired', 'Select the content again'),
      ('unknown', 'Delivery unconfirmed', 'Check the receiving device'),
      ('declined', 'Declined', null),
    ]) {
      node.reply(++revision, [
        _item(
          status,
          id: status,
          error: status == 'failed' ? 'storage_full' : null,
        ),
      ]);
      await tester.pumpAndSettle();
      expect(find.text(label), findsOneWidget);
      if (detail != null) expect(find.textContaining(detail), findsOneWidget);
      expect(find.text('Remove record'), findsOneWidget);
      expect(find.text('Retry now'), findsNothing);
      expect(find.text('Cancel'), findsNothing);
      expect(find.textContaining('Delivered'), findsNothing);
      final retry = controller.retry(status);
      final cancel = controller.cancel(status);
      expect(node.commands, isEmpty);
      await retry;
      await cancel;
    }
  });

  testWidgets(
    'private pending items keep usable controls on narrow Android screens',
    (tester) async {
      tester.view.physicalSize = const Size(320, 520);
      tester.view.devicePixelRatio = 1;
      tester.platformDispatcher.textScaleFactorTestValue = 1.6;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      final node = _OutboxNode();
      final controller = _attach(node);
      node.reply(1, []);
      await _show(tester, controller, locale: 'zh', peer: '很长的设备名称' * 12);
      expect(find.textContaining('剪贴板内容'), findsOneWidget);
      var revision = 1;
      for (final (kind, label) in [
        ('text', '剪贴板文字'),
        ('image', '剪贴板图片'),
        ('clipboard_file', '剪贴板文件'),
        ('typed_text', '文字'),
      ]) {
        node.reply(++revision, [
          _item('waiting', kind: kind, name: 'secret', error: 'secret'),
        ]);
        await tester.pumpAndSettle();
        expect(find.text(label), findsOneWidget);
        final retry = find.text('立即重试');
        await tester.ensureVisible(retry);
        await tester.pumpAndSettle();
        expect(find.textContaining('10:25'), findsOneWidget);
        expect(find.textContaining('secret'), findsNothing);
        expect(find.bySemanticsLabel(RegExp('secret')), findsNothing);
        expect(find.bySemanticsLabel(RegExp('立即重试.*$label')), findsOneWidget);
        expect(retry.hitTestable(), findsOneWidget);
        expect(find.text('取消'), findsOneWidget);
      }
      await tester.tap(find.text('立即重试'));
      expect(node.commands, ['retry job']);
      node.command.complete();
      await tester.pump();
      expect(controller.pendingCount, 1);
      expect(find.textContaining('已送达'), findsNothing);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );
}
