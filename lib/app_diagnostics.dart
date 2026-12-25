import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:intl/intl.dart';
import 'package:path_provider/path_provider.dart';

import 'diagnostic_journal.dart';
import 'diagnostics_page.dart';
import 'l10n/generated/app_localizations.dart';
import 'node_activity.dart';
import 'peer_state.dart';
import 'presence_controller.dart';
import 'src/rust/api/node.dart';
import 'transfer_failure.dart';

class _DiagnosticEntry {
  _DiagnosticEntry(this.kind, this.monotonicMs, [this.peer, this.peerName])
    : time = DateTime.now();
  final DateTime time;
  final int monotonicMs;
  final String kind;
  final String? peer;
  final String? peerName;
}

/// Local display entries may contain peer labels. Persist only allowlisted phases
/// and structured counters; exported reports never reuse the display strings.
class AppDiagnostics {
  AppDiagnostics(String profile, {required this.enabled, required this.devices})
    : journal = DiagnosticJournal(
        directory: () async => Directory(
          '${(await getApplicationSupportDirectory()).path}/Vela/$profile/diagnostics',
        ),
      );

  final bool Function() enabled;
  final PeerState Function() devices;
  final DiagnosticJournal journal;
  final _events = Queue<_DiagnosticEntry>();

  Future<void> clear(VelaNode? node) async {
    await journal.clear();
    _events.clear();
    node?.clearDiagnostics();
  }

  DiagnosticOperation? begin(String kind, {String? peer}) {
    if (!enabled()) return null;
    final operation = journal.beginOperation();
    record(kind, peer: peer, operation: operation);
    return operation;
  }

  void record(
    String kind, {
    String? peer,
    DiagnosticOperation? operation,
    TransferFailure? failure,
    int? count,
  }) {
    if (!enabled() || !DiagnosticJournal.isPhaseAllowed(kind)) return;
    journal.record(kind, operation: operation, failure: failure, count: count);
    final peerState = devices();
    final name = peer == null || !peerState.containsDevice(peer)
        ? null
        : peerState.displayName(peer);
    final event = _DiagnosticEntry(
      kind,
      diagnosticsMonotonicMs().toInt(),
      peer,
      name,
    );
    _events.addLast(event);
    if (_events.length > 2000) _events.removeFirst();
    debugPrint(
      'VelaDiag epoch_ms=${event.time.millisecondsSinceEpoch} mono_ms=${event.monotonicMs} event=$kind',
    );
  }

  Future<DiagnosticsSnapshot> snapshot(
    AppLocalizations t,
    VelaNode? currentNode,
    Map<String, PeerPresence> presence,
  ) async {
    final chinese = t.localeName.startsWith('zh');
    final peerState = devices();
    final peers = peerState.peers;
    final entries = <(int, DateTime, String)>[];
    for (final event in _events) {
      final peerName =
          event.peerName ??
          (event.peer != null && peers.containsKey(event.peer)
              ? peerState.displayName(event.peer!)
              : t.device);
      final label = switch (event.kind) {
        'starting' => chinese ? '应用启动中' : 'App starting',
        'ready' => chinese ? '应用已就绪' : 'App ready',
        'startupFailed' => chinese ? '应用启动失败' : 'App failed to start',
        'networkChanged' =>
          chinese ? '网络已变化，正在检查设备' : 'Network changed; checking devices',
        'systemWake' =>
          chinese ? '恢复运行，正在检查设备' : 'App resumed; checking devices',
        'manualRefresh' => chinese ? '正在刷新设备状态' : 'Refreshing device status',
        'online' => chinese ? '$peerName 已连接' : '$peerName connected',
        'offline' => chinese ? '$peerName 暂时无法连接' : '$peerName is unavailable',
        'sent' => chinese ? '$peerName：发送完成' : '$peerName: sent',
        'queued' => t.queuedFor(peerName),
        'sendFailed' => chinese ? '$peerName：发送失败' : '$peerName: send failed',
        'sendUnknown' =>
          chinese ? '$peerName：发送结果未知' : '$peerName: send result unknown',
        'sendCancelled' =>
          chinese ? '$peerName：发送已取消' : '$peerName: send cancelled',
        'received' => chinese ? '$peerName：接收完成' : '$peerName: received',
        'receiveFailed' =>
          chinese ? '$peerName：接收失败' : '$peerName: receive failed',
        'receiveCancelled' =>
          chinese ? '$peerName：接收已取消' : '$peerName: receive cancelled',
        'recoveryComplete' => chinese ? '接收恢复完成' : 'Receive recovery complete',
        'recoveryFailed' => chinese ? '接收恢复未完成' : 'Receive recovery incomplete',
        'receiveHistoryFailed' =>
          chinese ? '接收历史记录保存失败' : 'Received history could not be saved',
        'receiveClipboardFailed' =>
          chinese ? '接收内容写入剪贴板失败' : 'Received content could not be copied',
        'receivePrivateFallback' || 'recoveryPrivate' =>
          chinese ? '接收文件已保留在应用内' : 'Received files retained privately',
        'receiveCleanupFailed' || 'startupCleanupFailed' || 'cleanupFailed' =>
          chinese ? '临时资源清理未完成' : 'Temporary resource cleanup incomplete',
        'shutdownFailed' => chinese ? '退出未完成' : 'Shutdown incomplete',
        _ => null,
      };
      if (label != null) entries.add((event.monotonicMs, event.time, label));
    }
    final rustEvents = currentNode?.diagnosticsEvents() ?? const [];
    if (rustEvents.isNotEmpty) {
      entries.addAll(
        describeConnectionEvents(rustEvents, {
          for (final id in peers.keys) id: peerState.displayName(id),
        }, chinese: chinese),
      );
    }
    entries.sort((a, b) => a.$1.compareTo(b.$1));
    final recent = entries.length > 2000
        ? entries.sublist(entries.length - 2000)
        : entries;
    final format = DateFormat('yyyy-MM-dd HH:mm:ss');
    return DiagnosticsSnapshot(
      activity: await loadNodeActivity(
        currentNode,
        android: Platform.isAndroid,
      ),
      nodeReady: currentNode != null,
      peerCount: peers.length,
      reachableCount: peers.keys
          .where((id) => presence[id] == PeerPresence.reachable)
          .length,
      unreachableDeviceNames: [
        for (final id in peers.keys)
          if (presence[id] == PeerPresence.unavailable)
            peerState.displayName(id),
      ],
      relayCount: currentNode?.diagnosticsTotalRelayCount() ?? 0,
      readyRelayCount: currentNode?.diagnosticsConnectedRelayCount(),
      events: [
        for (final event in recent)
          '${format.format(event.$2.toLocal())}  ${event.$3}',
      ],
      reportEvents: [
        for (final event in _events)
          jsonEncode({
            'time': event.time.toUtc().toIso8601String(),
            'phase': event.kind,
          }),
        ...safeConnectionReport(rustEvents),
      ],
    );
  }
}
