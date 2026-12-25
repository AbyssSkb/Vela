import 'dart:async';
import 'dart:collection';

import 'package:flutter/foundation.dart';

import 'paired_devices.dart';
import 'peer_state.dart';
import 'presence_probe.dart';
import 'src/rust/api/node.dart';

enum PeerPresence { reachable, unavailable }

enum PresenceNetworkEvent { configurationChanged, systemWake }

class _PeerCheck {
  _PeerCheck(this.group);

  final done = Completer<void>();
  bool group;
  bool sawEvidence = false;
}

class PresenceController extends ChangeNotifier {
  PresenceController({
    required this.pairingActive,
    required this.canPersistInfo,
    required this.recordDiagnostic,
    required this.removeUnpaired,
  });

  final bool Function(String) pairingActive;
  final bool Function() canPersistInfo;
  final void Function(String, [String?]) recordDiagnostic;
  final Future<void> Function(VelaNode, String, Object) removeUnpaired;

  VelaNode? _node;
  PairedDevices? _devices;
  bool _disposed = false;
  Object _lifetime = Object();
  // Visibility permits demand; only an open window owns native monitoring.
  static const _windowDuration = Duration(seconds: 8);
  static const _failureCooldown = Duration(seconds: 5);
  bool _visible = false;
  Completer<bool>? _window;
  Timer? _deadline;
  final _monitoringTails = Expando<Future<void>>();
  Timer? _monitoringRetry;
  Timer? _snapshotRetry;
  Timer? _watchRetry;
  bool _watching = false;
  BigInt? _expiredRevision;
  BigInt _appliedRevision = BigInt.zero;
  Object _snapshotToken = Object();
  int _pendingSystemWakes = 0;
  int _pendingNetworkChanges = 0;
  int _groupChecks = 0;
  final Map<String, PeerPresence> _values = {};
  final Map<String, BigInt> _proofDeadlines = {};
  final Map<String, Timer> _failures = {};
  final Set<String> _visibleChecks = {};
  final Map<String, _PeerCheck> _probes = {};
  final Set<String> _trustPending = {};
  final Set<String> _updatingInfo = {};
  final Map<String, ({VelaNode node, Object pairingRevision, DeviceInfo info})>
  _pendingInfo = {};
  final Map<String, Timer> _infoRetries = {};

  bool get _alive => !_disposed;
  static final _emptyPeerState = PeerState();
  PeerState get _peerState => _devices?.state ?? _emptyPeerState;
  Map<String, PeerPresence> get values => UnmodifiableMapView(_values);
  Set<String> get visibleChecks => UnmodifiableSetView(_visibleChecks);
  bool get checkingPeers => _groupChecks > 0;
  bool get probing => checkingPeers;
  bool get monitorEnabled => _window?.isCompleted ?? false;
  int get pendingSystemWakes => _pendingSystemWakes;

  bool _current(VelaNode source) => _alive && identical(_node, source);

  bool get _canCheck =>
      _alive && _visible && _node != null && _pendingNetworkChanges == 0;

  bool _eligible(String id) =>
      _peerState.containsDevice(id) &&
      !_trustPending.contains(id) &&
      !pairingActive(id);

  void attach(PairedDevices devices) {
    reset();
    _node = devices.node;
    _devices = devices;
    notifyListeners();
  }

  void pairingStarted(String id) {
    _invalidatePeer(id);
    notifyListeners();
  }

  void _invalidatePeer(String id) {
    _snapshotToken = Object();
    _finishCheck(id);
    _setPresence(id, null);
    _infoRetries.remove(id)?.cancel();
    _pendingInfo.remove(id);
  }

  void membershipChanging(Set<String> changed) {
    _trustPending.addAll(changed);
    for (final id in changed) {
      _invalidatePeer(id);
    }
    notifyListeners();
  }

  void membershipPublished(PeerState state, Set<String> changed) {
    if (state.deviceIds.isEmpty) _closeWindow();
  }

  void membershipWriteFinished(Set<String> changed) {
    _trustPending.removeAll(changed);
    if (changed.isEmpty || !_alive || _node == null) return;
    _snapshotToken = Object();
    for (final id in changed) {
      if (_eligible(id)) {
        unawaited(requestPeerProbe(id, userInitiated: false));
      }
    }
  }

  Future<void> readCurrentSnapshot() async {
    final source = _node;
    if (source != null && monitorEnabled) {
      await _readCurrentSnapshot(source);
    }
  }

  Future<void> syncMonitoring({required bool enabled}) async {
    final source = _node;
    if (!_alive || source == null) return;
    if (_visible != enabled) {
      _visible = enabled;
      if (!enabled) {
        _closeWindow();
      } else if (_canCheck && _peerState.deviceIds.isNotEmpty) {
        _openWindow(source);
      }
    }
    await _monitoringTails[source];
  }

  void requestMonitoring({required bool enabled}) {
    unawaited(syncMonitoring(enabled: enabled));
  }

  void resumeInfoUpdates() {
    final source = _node;
    if (!_alive || source == null) return;
    for (final entry in _pendingInfo.entries.toList()) {
      final next = entry.value;
      if (identical(next.node, source)) {
        _queueInfo(source, entry.key, next.pairingRevision, next.info);
      }
    }
    unawaited(readCurrentSnapshot());
  }

  Future<void> handleNetworkEvent(PresenceNetworkEvent event) async {
    final source = _node;
    if (source == null || !_alive) return;
    final lifetime = _lifetime;
    bool current() => identical(_lifetime, lifetime);
    final resumed = event == PresenceNetworkEvent.systemWake;
    if (resumed) _pendingSystemWakes++;
    _pendingNetworkChanges++;
    _closeWindow();
    var recovered = false;
    try {
      if (resumed) {
        recovered = await retryNetworkChangeAfterWake(
          () => source.networkChange(resumed: true),
          shouldRetry: current,
          onFailure: () => debugPrint('Could not invalidate status on wake'),
        );
      } else {
        await source.networkChange(resumed: false);
        recovered = true;
      }
    } finally {
      if (current()) {
        if (resumed) _pendingSystemWakes--;
        _pendingNetworkChanges--;
        if (recovered && _canCheck) unawaited(requestPeerProbes());
      }
    }
  }

  void reset() {
    _visible = false;
    _closeWindow(notify: false);
    _lifetime = Object();
    _snapshotToken = Object();
    _node = null;
    _devices = null;
    _watching = false;
    _monitoringRetry?.cancel();
    for (final timer in _infoRetries.values) {
      timer.cancel();
    }
    _infoRetries.clear();
    _pendingInfo.clear();
    _updatingInfo.clear();
    _appliedRevision = BigInt.zero;
    _trustPending.clear();
    _pendingSystemWakes = 0;
    _pendingNetworkChanges = 0;
  }

  @override
  void dispose() {
    if (_disposed) return;
    reset();
    _disposed = true;
    super.dispose();
  }

  bool _setPresence(String id, PeerPresence? value) {
    if (_values[id] == value) return false;
    _failures.remove(id)?.cancel();
    if (value != PeerPresence.reachable) _proofDeadlines.remove(id);
    if (value == null) {
      _values.remove(id);
      return true;
    }
    _values[id] = value;
    if (value == PeerPresence.unavailable) {
      _failures[id] = Timer(_failureCooldown, () {
        _failures.remove(id);
        _values.remove(id);
        notifyListeners();
      });
    }
    recordDiagnostic(
      value == PeerPresence.reachable ? 'online' : 'offline',
      id,
    );
    return true;
  }

  void _queueInfo(
    VelaNode source,
    String id,
    Object pairingRevision,
    DeviceInfo info,
  ) {
    _infoRetries.remove(id)?.cancel();
    _pendingInfo[id] = (
      node: source,
      pairingRevision: pairingRevision,
      info: info,
    );
    if (!_updatingInfo.add(id)) return;
    final lifetime = _lifetime;
    unawaited(() async {
      try {
        while (_alive &&
            identical(lifetime, _lifetime) &&
            _pendingInfo.containsKey(id)) {
          final next = _pendingInfo.remove(id)!;
          bool current() =>
              _current(next.node) &&
              _devices!.isCurrentPairingRevision(id, next.pairingRevision);
          if (!current()) continue;
          if (!canPersistInfo()) {
            _pendingInfo.putIfAbsent(id, () => next);
            break;
          }
          try {
            await _devices!.update(
              (state) => current() && canPersistInfo()
                  ? state.updateInfo(id, next.info.name, next.info.deviceType)
                  : state,
            );
          } catch (e) {
            debugPrint('Could not save device information: ${e.runtimeType}');
            if (current() && canPersistInfo()) {
              _pendingInfo.putIfAbsent(id, () => next);
              _infoRetries[id] = Timer(const Duration(seconds: 1), () {
                _infoRetries.remove(id);
                final retry = _pendingInfo.remove(id);
                if (retry != null) {
                  _queueInfo(retry.node, id, retry.pairingRevision, retry.info);
                }
              });
              break;
            }
          }
        }
      } finally {
        if (identical(lifetime, _lifetime)) _updatingInfo.remove(id);
      }
    }());
  }

  void _applySnapshot(
    VelaNode source,
    PresenceSnapshot snapshot, {
    String? failedPeer,
  }) {
    if (!monitorEnabled || snapshot.revision < _appliedRevision) return;
    final sameRevision = snapshot.revision == _appliedRevision;
    _appliedRevision = snapshot.revision;
    final now = proofClockNowNs();
    final clockUnavailable = now == (BigInt.one << 64) - BigInt.one;
    var changed = false;
    var expired = false;
    for (final peer in snapshot.peers) {
      final id = peer.peerId;
      final pairingRevision = _devices!.pairingRevisionFor(id);
      if (pairingRevision == null || !_eligible(id)) continue;
      final check = _probes[id];
      if (peer.unpaired) {
        check?.sawEvidence = true;
        changed = _setPresence(id, null) || changed;
        unawaited(removeUnpaired(source, id, pairingRevision));
        continue;
      }
      final info = peer.info;
      final until = peer.proofValidUntilNs;
      // Proofs can renew without a revision bump when device info is unchanged.
      final knownUntil = _proofDeadlines[id];
      if (sameRevision &&
          knownUntil != null &&
          until != null &&
          until < knownUntil &&
          now < knownUntil) {
        continue;
      }
      if (info != null && until != null && !clockUnavailable && now < until) {
        _proofDeadlines[id] = until;
        check?.sawEvidence = true;
        changed = _setPresence(id, PeerPresence.reachable) || changed;
        if (_updatingInfo.contains(id) ||
            _infoRetries.containsKey(id) ||
            _peerState.reportedName(id) != info.name ||
            _peerState.deviceType(id) != info.deviceType) {
          _queueInfo(source, id, pairingRevision, info);
        }
      } else {
        if (info != null) expired = true;
        // No proof means unknown. Only a current, failed fresh check may
        // produce a temporary negative result, never a delayed snapshot.
        if (failedPeer == id &&
            check != null &&
            !check.sawEvidence &&
            !clockUnavailable &&
            info == null) {
          changed = _setPresence(id, PeerPresence.unavailable) || changed;
        } else if (_values[id] == PeerPresence.reachable) {
          changed = _setPresence(id, null) || changed;
        }
      }
    }
    if (clockUnavailable && expired) {
      _scheduleSnapshotRead(source, const Duration(milliseconds: 250));
    } else if (expired && _expiredRevision != snapshot.revision) {
      _expiredRevision = snapshot.revision;
      _scheduleSnapshotRead(source, Duration.zero);
    }
    if (changed) notifyListeners();
  }

  Future<void> _readCurrentSnapshot(
    VelaNode source, {
    String? failedPeer,
  }) async {
    final token = _snapshotToken;
    final PresenceSnapshot snapshot;
    try {
      snapshot = await source.waitPresenceSnapshot(afterRevision: BigInt.zero);
    } catch (e) {
      if (identical(token, _snapshotToken)) {
        debugPrint('Could not read device status: ${e.runtimeType}');
        _scheduleSnapshotRead(source, const Duration(milliseconds: 250));
      }
      return;
    }
    if (identical(token, _snapshotToken)) {
      _applySnapshot(source, snapshot, failedPeer: failedPeer);
    }
  }

  void _scheduleSnapshotRead(VelaNode source, Duration delay) {
    _snapshotRetry?.cancel();
    _snapshotRetry = Timer(delay, () {
      if (_current(source) && monitorEnabled) {
        unawaited(_readCurrentSnapshot(source));
      }
    });
  }

  // A wait already in FFI cannot be cancelled. Reuse it across windows,
  // discarding stale deliveries rather than stacking new long polls.
  Future<void> _watchSnapshotUpdates(VelaNode source) async {
    final lifetime = _lifetime;
    _watching = true;
    var revision = BigInt.zero;
    try {
      while (identical(lifetime, _lifetime) && monitorEnabled) {
        final token = _snapshotToken;
        final PresenceSnapshot snapshot;
        try {
          snapshot = await source.waitPresenceSnapshot(afterRevision: revision);
        } catch (e) {
          if (!identical(lifetime, _lifetime) || !monitorEnabled) return;
          debugPrint('Device status stream failed: ${e.runtimeType}');
          _watchRetry = Timer(const Duration(seconds: 1), () {
            unawaited(_watchSnapshotUpdates(source));
          });
          return;
        }
        if (!identical(token, _snapshotToken)) {
          revision = BigInt.zero;
          continue;
        }
        revision = snapshot.revision;
        _applySnapshot(source, snapshot);
      }
    } finally {
      if (identical(lifetime, _lifetime)) _watching = false;
    }
  }

  Completer<bool> _openWindow(VelaNode source) {
    _deadline?.cancel();
    _deadline = Timer(_windowDuration, _closeWindow);
    final active = _window;
    if (active != null) return active;
    final window = _window = Completer<bool>();
    _queueMonitoring(source, window);
    return window;
  }

  void _closeWindow({bool notify = true}) {
    final window = _window;
    if (window == null) return;
    _window = null;
    if (!window.isCompleted) window.complete(false);
    _deadline?.cancel();
    _snapshotRetry?.cancel();
    _watchRetry?.cancel();
    _snapshotToken = Object();
    _expiredRevision = null;
    for (final check in _probes.values) {
      check.done.complete();
    }
    _probes.clear();
    _visibleChecks.clear();
    _groupChecks = 0;
    for (final timer in _failures.values) {
      timer.cancel();
    }
    _failures.clear();
    _values.clear();
    _proofDeadlines.clear();
    _queueMonitoring(_node!, null);
    if (notify) notifyListeners();
  }

  // Pair each enable with an ordered stop, even when the enable returns
  // after hiding, detaching or opening another window on the same node.
  void _queueMonitoring(
    VelaNode source,
    Completer<bool>? window, {
    bool retry = true,
  }) {
    _monitoringRetry?.cancel();
    final previous = _monitoringTails[source] ?? Future<void>.value();
    final lifetime = _lifetime;
    bool current() =>
        identical(lifetime, _lifetime) && identical(window, _window);
    _monitoringTails[source] = previous.then((_) async {
      if (window != null && !current()) return;
      try {
        await source.setPresenceMonitoring(enabled: window != null);
      } catch (e) {
        debugPrint('Could not update device monitoring: ${e.runtimeType}');
        if (current() && retry) {
          _monitoringRetry = Timer(const Duration(seconds: 1), () {
            if (current()) _queueMonitoring(source, window, retry: false);
          });
        } else if (current() && window != null) {
          _closeWindow();
        }
        return;
      }
      if (window == null || !current()) return;
      window.complete(true);
      if (_watching) {
        unawaited(_readCurrentSnapshot(source));
      } else {
        unawaited(_watchSnapshotUpdates(source));
      }
    });
  }

  Future<void> requestPeerProbe(String id, {bool userInitiated = true}) async {
    if (!_canCheck || !_eligible(id) || _probes.containsKey(id)) return;
    if (userInitiated) recordDiagnostic('manualRefresh', id);
    final source = _node!;
    final task = _startCheck(source, id, _openWindow(source), group: false);
    notifyListeners();
    await task;
  }

  Future<void> requestPeerProbes({bool userInitiated = false}) async {
    if (!_canCheck || _peerState.deviceIds.isEmpty) return;
    if (userInitiated) recordDiagnostic('manualRefresh');
    final source = _node!;
    final tasks = <Future<void>>[];
    Completer<bool>? window;
    for (final id in _peerState.deviceIds) {
      if (!_eligible(id)) continue;
      final existing = _probes[id];
      if (existing != null) {
        if (!existing.group) {
          existing.group = true;
          _groupChecks++;
        }
        tasks.add(existing.done.future);
      } else {
        window ??= _openWindow(source);
        tasks.add(_startCheck(source, id, window, group: true));
      }
    }
    if (tasks.isEmpty) return;
    notifyListeners();
    await Future.wait(tasks);
  }

  Future<void> _startCheck(
    VelaNode source,
    String id,
    Completer<bool> window, {
    required bool group,
  }) {
    final check = _probes[id] = _PeerCheck(group);
    if (group) _groupChecks++;
    _visibleChecks.add(id);
    if (_values[id] == PeerPresence.unavailable) _setPresence(id, null);
    unawaited(_runCheck(source, id, check, window));
    return check.done.future;
  }

  Future<void> _runCheck(
    VelaNode source,
    String id,
    _PeerCheck check,
    Completer<bool> window,
  ) async {
    final revision = _devices!.pairingRevisionFor(id);
    bool current() =>
        identical(_probes[id], check) &&
        _devices!.isCurrentPairingRevision(id, revision) &&
        _eligible(id);
    try {
      if (!await window.future || !current()) return;
      var failed = false;
      try {
        await source.checkPeerFresh(peerId: id);
      } catch (_) {
        failed = true;
      }
      if (current()) {
        await _readCurrentSnapshot(source, failedPeer: failed ? id : null);
      }
    } finally {
      if (identical(_probes[id], check)) {
        _finishCheck(id);
        notifyListeners();
      }
    }
  }

  void _finishCheck(String id) {
    final check = _probes.remove(id);
    if (check == null) return;
    if (check.group) _groupChecks--;
    _visibleChecks.remove(id);
    check.done.complete();
  }
}
