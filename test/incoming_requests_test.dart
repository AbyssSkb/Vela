import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:vela/incoming_requests.dart';
import 'package:vela/src/rust/api/node.dart';

import 'support/fakes.dart';

class _Reader extends FakeNode {
  final pending = <Completer<IncomingRequest>>[];
  final queued = <_Offer>[];

  @override
  Future<IncomingRequest> nextRequest() {
    if (queued.isNotEmpty) return Future.value(queued.removeAt(0));
    pending.add(Completer<IncomingRequest>());
    return pending.last.future;
  }

  @override
  void pauseObservers({required bool paused}) {
    if (paused && pending.isNotEmpty && !pending.last.isCompleted) {
      pending.last.completeError(StateError('UI detached'));
    }
  }
}

class _Offer implements IncomingRequest {
  int deferrals = 0;

  @override
  IncomingRequestInfo info() => IncomingRequestInfo(
    sender: peerId,
    name: 'note.txt',
    kind: 'file',
    size: BigInt.one,
    files: const [],
  );

  @override
  Future<void> defer() async {
    deferrals++;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  late _Reader node;
  late IncomingRequests reader;
  late List<IncomingRequest> accepted;
  late List<Object> errors;
  late int pending;
  late bool enabled;
  Completer<void>? readingPolicy, policy, receiveGate;

  setUp(() {
    node = _Reader();
    accepted = [];
    errors = [];
    pending = 0;
    enabled = true;
    readingPolicy = policy = receiveGate = null;
    reader = IncomingRequests(
      source: node,
      current: () => true,
      canReceive: () async {
        if (policy != null) {
          readingPolicy!.complete();
          await policy!.future;
        }
        return enabled;
      },
      onPair: (_, _, _) async => fail('Unexpected pairing'),
      onPending: (delta) => pending += delta,
      onTransfer: (_, offer, _) async {
        accepted.add(offer);
        await receiveGate?.future;
      },
      onFailure: (error) async => errors.add(error),
    );
  });

  test(
    'cancelling an empty subscription does not trigger a node restart',
    () async {
      reader.start();
      expect(await reader.pause(), isTrue);
      expect(errors, isEmpty);
      expect(node.closed, isFalse);
    },
  );

  for (final duringPolicy in [false, true]) {
    test(
      'handoff keeps an already delivered handle (checking policy: $duringPolicy)',
      () async {
        reader.start();
        final offer = _Offer();
        if (duringPolicy) {
          policy = Completer<void>();
          readingPolicy = Completer<void>();
        }
        node.pending.single.complete(offer);
        if (duringPolicy) await readingPolicy!.future;
        final parked = reader.pause();
        policy?.complete();
        expect(await parked, isFalse);
        expect(accepted, isEmpty);
        policy = null;
        reader.start();
        await pumpEventQueue();
        expect(await reader.pause(), isTrue);
        expect(accepted, [same(offer)]);
        expect(offer.deferrals, 0);
        expect(pending, 0);
        expect(errors, isEmpty);
      },
    );
  }

  test(
    'disabled background reception defers instead of consuming the offer',
    () async {
      enabled = false;
      final offer = _Offer();
      node.queued.add(offer);
      reader.start();
      await pumpEventQueue();
      expect(await reader.pause(), isTrue);
      expect(offer.deferrals, 1);
      expect(accepted, isEmpty);
      expect(errors, isEmpty);
    },
  );

  test('one active offer, sixteen waiting, overflow deferred; shutdown drains in order', () async {
    final offers = List.generate(18, (_) => _Offer());
    receiveGate = Completer<void>();
    node.queued.add(offers.first);
    reader.start();
    await pumpEventQueue();
    node.queued.addAll(offers.skip(2));
    node.pending.single.complete(offers[1]);
    await pumpEventQueue();
    expect(pending, 17);
    expect(accepted, [offers.first]);
    expect(offers.last.deferrals, 1);
    final parked = reader.pause();
    receiveGate!.complete();
    expect(await parked, isTrue);
    expect(accepted, offers.take(17));
    expect(pending, 0);
    expect(errors, isEmpty);
  });
}
