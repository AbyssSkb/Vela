import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:vela/paired_devices.dart';
import 'package:vela/peer_state.dart';
import 'package:vela/presence_controller.dart';
import 'package:vela/src/rust/api/node.dart';
import 'package:vela/src/rust/frb_generated.dart';

import 'support/fakes.dart';

class _RecordingNode extends FakeNode {
  _RecordingNode({super.enableGate});

  final checkedPeers = <String>[];
  final monitoringCalls = <bool>[];
  final networkChanges = <bool>[];

  @override
  Future<void> setPresenceMonitoring({required bool enabled}) {
    monitoringCalls.add(enabled);
    return super.setPresenceMonitoring(enabled: enabled);
  }

  @override
  Future<void> networkChange({required bool resumed}) async {
    networkChanges.add(resumed);
  }

  @override
  Future<DeviceInfo> checkPeerFresh({required String peerId}) {
    checkedPeers.add(peerId);
    return super.checkPeerFresh(peerId: peerId);
  }
}

Future<void> _flush() async {
  for (var i = 0; i < 20; i++) {
    await Future<void>.value();
  }
}

void main() {
  late FakeNode node;
  late PresenceController controller;
  late PairedDevices devices;

  PairedDevices trustedDevices(FakeNode node, {String? otherPeer}) =>
      PairedDevices(
        node: node,
        store: MemoryPeerStore(),
        initialState: PeerState(
          peers: {peerId: 'Phone', if (otherPeer != null) otherPeer: 'Laptop'},
          types: {peerId: 'mobile'},
        ),
        onMembershipChanging: (_, changed) =>
            controller.membershipChanging(changed),
        onStateChanged: controller.membershipPublished,
        onMembershipWriteFinished: controller.membershipWriteFinished,
      );

  Future<_RecordingNode> replaceNode({Completer<void>? gate}) async {
    final old = node;
    await devices.close();
    final recording = _RecordingNode(enableGate: gate);
    node = recording;
    devices = trustedDevices(node);
    controller.attach(devices);
    await old.close();
    return recording;
  }

  // Construct and close every Future and Completer within the test's own
  // clock. A widget test's fake clock is gone by the time tearDown runs.
  Future<void> withController(Future<void> Function() body) async {
    node = FakeNode();
    RustLib.initMock(api: FakeRustApi(node));
    controller = PresenceController(
      pairingActive: (_) => false,
      canPersistInfo: () => true,
      recordDiagnostic: (_, [__]) {},
      removeUnpaired: (_, __, ___) async {},
    );
    devices = trustedDevices(node);
    controller.attach(devices);
    try {
      await body();
    } finally {
      controller.dispose();
      await devices.close();
      await node.close();
      RustLib.dispose();
    }
  }

  void scenario(String name, Future<void> Function() body) =>
      test(name, () => withController(body));

  void timedScenario(String name, WidgetTesterCallback body) =>
      testWidgets(name, (tester) => withController(() => body(tester)));

  scenario('reading a snapshot never starts a network probe', () async {
    await controller.syncMonitoring(enabled: true);
    await controller.readCurrentSnapshot();
    expect(node.freshCalls, isEmpty);

    final probe = controller.requestPeerProbes(userInitiated: true);
    await _flush();
    expect(node.freshCalls, hasLength(1));
    expect(controller.checkingPeers, isTrue);
    node.fresh.complete(const DeviceInfo(name: 'Phone', deviceType: 'mobile'));
    await probe;

    expect(controller.checkingPeers, isFalse);
    expect(controller.values, isEmpty);
  });

  const online = DeviceInfo(name: 'Phone', deviceType: 'mobile');

  timedScenario('a visible page becomes idle and refresh reopens it', (
    tester,
  ) async {
    final recording = await replaceNode();
    await controller.syncMonitoring(enabled: true);
    final first = controller.requestPeerProbes();
    await tester.pump();
    expect(recording.monitoringCalls, [true]);
    expect(recording.checkedPeers, [peerId]);

    await tester.pump(const Duration(seconds: 12));
    await first;
    expect(node.monitoring, isFalse);
    expect(controller.checkingPeers, isFalse);
    expect(controller.visibleChecks, isEmpty);
    expect(controller.values, isEmpty);

    await controller.readCurrentSnapshot();
    await controller.syncMonitoring(enabled: true);
    await tester.pump(const Duration(minutes: 1));
    expect(recording.monitoringCalls, [true, false]);
    expect(recording.checkedPeers, [peerId]);

    final second = controller.requestPeerProbe(peerId);
    await tester.pump();
    expect(recording.monitoringCalls, [true, false, true]);
    expect(recording.checkedPeers, [peerId, peerId]);
    node.fresh.completeError(TimeoutException('old window'));
    await tester.pump();
    expect(controller.visibleChecks, contains(peerId));
    expect(controller.values, isEmpty);

    node.publish(info: online, proofValidUntilNs: BigInt.from(9000000000));
    node.freshCalls.last.complete(online);
    await second;
    expect(controller.values[peerId], PeerPresence.reachable);
    await tester.pump(const Duration(seconds: 12));
    expect(controller.values, isEmpty);
    expect(node.monitoring, isFalse);
  });

  timedScenario('a failed fresh check is temporary; missing proof is idle', (
    tester,
  ) async {
    await replaceNode();
    await controller.syncMonitoring(enabled: true);
    final probe = controller.requestPeerProbes();
    await tester.pump();
    node.fresh.completeError(TimeoutException('no response'));
    await probe;
    expect(controller.values[peerId], PeerPresence.unavailable);
    expect(controller.visibleChecks, isEmpty);
    await tester.pump(const Duration(seconds: 6));
    expect(controller.values, isEmpty);
    expect(node.monitoring, isTrue);

    node.publish(info: online, proofValidUntilNs: BigInt.from(9000000000));
    await tester.pump();
    expect(controller.values[peerId], PeerPresence.reachable);
    node.publish(info: null, proofValidUntilNs: null);
    await tester.pump();
    expect(controller.values, isEmpty);
    await controller.syncMonitoring(enabled: false);
  });

  scenario('late failure cannot overwrite authenticated evidence', () async {
    await controller.syncMonitoring(enabled: true);
    final probe = controller.requestPeerProbes();
    await _flush();
    node.publish(info: online, proofValidUntilNs: BigInt.from(9000000000));
    await controller.readCurrentSnapshot();
    node.fresh.completeError(TimeoutException('late failure'));
    await probe;
    expect(controller.values[peerId], PeerPresence.reachable);
    expect(controller.visibleChecks, isEmpty);
  });

  scenario('proof expiry does not revive an older failure', () async {
    await controller.syncMonitoring(enabled: true);
    final probe = controller.requestPeerProbe(peerId);
    await _flush();
    node.publish(info: online, proofValidUntilNs: BigInt.from(9000000000));
    await controller.readCurrentSnapshot();
    node.publish(info: null, proofValidUntilNs: null);
    node.fresh.completeError(TimeoutException('late failure'));
    await probe;
    expect(controller.values, isEmpty);
    expect(controller.visibleChecks, isEmpty);
  });

  scenario(
    'a delayed proof cannot replace its same-revision renewal',
    () async {
      await controller.syncMonitoring(enabled: true);
      await _flush();
      node.holdWatch = true;
      node.publish(info: online, proofValidUntilNs: BigInt.from(999999999));
      await _flush();
      expect(node.watchHeld, isTrue);
      node.snapshot = PresenceSnapshot(
        revision: node.snapshot.revision,
        peers: [
          PeerPresenceSnapshot(
            peerId: peerId,
            info: online,
            proofValidUntilNs: BigInt.from(9000000000),
            unpaired: false,
          ),
        ],
      );
      await controller.readCurrentSnapshot();
      node.releaseWatch.complete();
      await _flush();
      expect(controller.values[peerId], PeerPresence.reachable);
    },
  );

  scenario('hidden network events never restart a check', () async {
    final recording = await replaceNode();
    await controller.syncMonitoring(enabled: true);
    final probe = controller.requestPeerProbes();
    await _flush();
    await controller.syncMonitoring(enabled: false);
    await probe;
    await controller.handleNetworkEvent(PresenceNetworkEvent.systemWake);
    await controller.requestPeerProbe(peerId);
    expect(recording.monitoringCalls, [true, false]);
    expect(recording.checkedPeers, [peerId]);
    expect(controller.visibleChecks, isEmpty);

    controller.requestMonitoring(enabled: true);
    final resumed = controller.requestPeerProbes();
    await _flush();
    expect(recording.checkedPeers, [peerId, peerId]);
    await controller.handleNetworkEvent(
      PresenceNetworkEvent.configurationChanged,
    );
    await resumed;
    await _flush();
    expect(recording.networkChanges, [true, false]);
    expect(recording.checkedPeers, [peerId, peerId, peerId]);
    expect(node.monitoring, isTrue);
    for (final check in node.freshCalls) {
      check.complete(online);
    }
    await _flush();
    expect(controller.visibleChecks, isEmpty);
  });

  scenario(
    'hide then show orders a late enable before the new window',
    () async {
      final gate = Completer<void>();
      final recording = await replaceNode(gate: gate);
      controller.requestMonitoring(enabled: true);
      final first = controller.requestPeerProbes();
      await node.enableStarted.future;
      controller.requestMonitoring(enabled: false);
      await first;
      expect(controller.visibleChecks, isEmpty);
      controller.requestMonitoring(enabled: true);
      final second = controller.requestPeerProbes();
      gate.complete();
      await _flush();
      expect(recording.monitoringCalls, [true, false, true]);
      expect(recording.checkedPeers, [peerId]);
      node.fresh.complete(online);
      await second;
      expect(node.monitoring, isTrue);
    },
  );

  timedScenario('a late enable cannot outlive its deadline', (tester) async {
    final gate = Completer<void>();
    final recording = await replaceNode(gate: gate);
    controller.requestMonitoring(enabled: true);
    final pending = controller.requestPeerProbes();
    await node.enableStarted.future;
    await tester.pump(const Duration(seconds: 12));
    await pending;
    expect(controller.visibleChecks, isEmpty);
    gate.complete();
    await tester.pump();
    expect(recording.monitoringCalls, [true, false]);
    expect(recording.checkedPeers, isEmpty);
    expect(node.monitoring, isFalse);
  });

  scenario('a pending enable is stopped even after disposal', () async {
    final gate = Completer<void>();
    final recording = await replaceNode(gate: gate);
    controller.requestMonitoring(enabled: true);
    final pending = controller.requestPeerProbes();
    await node.enableStarted.future;
    controller.dispose();
    await pending;
    gate.complete();
    await _flush();
    expect(recording.monitoringCalls, [true, false]);
    expect(node.monitoring, isFalse);
    expect(recording.checkedPeers, isEmpty);
  });

  timedScenario('pairing after idle checks the newly trusted device', (
    tester,
  ) async {
    final recording = await replaceNode();
    await controller.syncMonitoring(enabled: true);
    await tester.pump(const Duration(seconds: 12));
    final otherPeer = 'c' * 64;
    await devices.pair(otherPeer, 'Other', 'mobile');
    await tester.pump();
    expect(node.monitoring, isTrue);
    expect(recording.checkedPeers, [otherPeer]);
    await controller.syncMonitoring(enabled: false);
    node.fresh.complete(online);
    await tester.pump();
    expect(controller.values, isEmpty);
  });

  scenario('refreshing one device probes only that device', () async {
    await devices.close();
    final old = node;
    final recording = _RecordingNode();
    node = recording;
    final otherPeer = 'b' * 64;
    devices = trustedDevices(node, otherPeer: otherPeer);
    controller.attach(devices);
    await old.close();
    await controller.syncMonitoring(enabled: true);
    const info = DeviceInfo(name: 'Phone', deviceType: 'mobile');
    final initial = controller.requestPeerProbes();
    await _flush();
    for (final call in recording.freshCalls) {
      call.complete(info);
    }
    await initial;
    recording.checkedPeers.clear();

    final refresh = controller.requestPeerProbe(peerId);
    await _flush();
    await controller.requestPeerProbe(peerId);
    expect(recording.checkedPeers, [peerId]);
    expect(controller.visibleChecks, contains(peerId));
    expect(controller.checkingPeers, isFalse);
    recording.freshCalls.last.complete(info);
    await refresh;
    expect(controller.visibleChecks, isNot(contains(peerId)));
  });

  scenario('reset discards a delayed snapshot from the old node', () async {
    await controller.syncMonitoring(enabled: true);
    await _flush();
    node.holdWatch = true;
    node.publish(
      info: const DeviceInfo(name: 'Phone', deviceType: 'mobile'),
      proofValidUntilNs: BigInt.from(9000000000),
    );
    await _flush();
    expect(node.watchHeld, isTrue);

    final old = node;
    await devices.close();
    node = FakeNode();
    devices = trustedDevices(node);
    controller.attach(devices);
    await controller.syncMonitoring(enabled: true);
    await controller.readCurrentSnapshot();
    old.releaseWatch.complete();
    await _flush();

    expect(controller.values, isEmpty);
    await old.close();
  });

  scenario(
    'membership interruption does not start another network probe',
    () async {
      await controller.syncMonitoring(enabled: true);
      final probe = controller.requestPeerProbes();
      await _flush();
      expect(node.freshCalls, hasLength(1));

      controller.membershipChanging({peerId});
      await probe;
      await _flush();
      expect(node.freshCalls, hasLength(1));

      node.fresh.complete(
        const DeviceInfo(name: 'Phone', deviceType: 'mobile'),
      );
      await _flush();
    },
  );

  scenario('only a membership change clears a peer’s online status', () async {
    await controller.syncMonitoring(enabled: true);
    node.publish(
      info: const DeviceInfo(name: 'Phone', deviceType: 'mobile'),
      proofValidUntilNs: BigInt.from(9000000000),
    );
    await controller.readCurrentSnapshot();
    expect(controller.values[peerId], PeerPresence.reachable);
    await devices.setAlias(peerId, 'Work');
    expect(controller.values[peerId], PeerPresence.reachable);
    await devices.remove(peerId);
    expect(controller.values, isNot(contains(peerId)));
  });
}
