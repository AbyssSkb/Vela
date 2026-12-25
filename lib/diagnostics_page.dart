import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'diagnostic_journal.dart';
import 'l10n/generated/app_localizations.dart';
import 'notice.dart';
import 'page_layout.dart';
import 'src/rust/api/node.dart';

List<(int, DateTime, String)> describeConnectionEvents(
  List<DiagnosticEvent> events,
  Map<String, String> peerNames, {
  required bool chinese,
}) {
  final namesByTrace = <BigInt, String>{};
  for (final event in events) {
    if (event.kind != 'dial_start' || event.details.isEmpty) continue;
    try {
      final details = jsonDecode(event.details);
      if (details is Map && details['peer_id'] is String) {
        final name = peerNames[details['peer_id']];
        if (name != null && name.isNotEmpty) namesByTrace[event.trace] = name;
      }
    } catch (_) {}
  }
  final result = <(int, DateTime, String)>[];
  for (final event in events) {
    final peer = namesByTrace[event.trace];
    final label = switch (event.kind) {
      'dial_connected' =>
        chinese
            ? (peer == null ? '已建立设备连接' : '$peer：连接已建立')
            : (peer == null
                  ? 'Device connection established'
                  : '$peer: connection established'),
      'dial_failed' =>
        chinese
            ? (peer == null ? '设备连接失败' : '$peer：连接失败')
            : (peer == null
                  ? 'Device connection failed'
                  : '$peer: connection failed'),
      'dial_timeout' =>
        chinese
            ? (peer == null ? '设备连接超时' : '$peer：连接超时')
            : (peer == null
                  ? 'Device connection timed out'
                  : '$peer: connection timed out'),
      'session_closed' =>
        chinese
            ? (peer == null ? '设备连接已断开' : '$peer：连接已断开')
            : (peer == null
                  ? 'Device connection closed'
                  : '$peer: connection closed'),
      'session_expired' || 'session_proof_expired' =>
        chinese
            ? (peer == null ? '设备状态检测超时' : '$peer：状态检测超时')
            : (peer == null
                  ? 'Device status check timed out'
                  : '$peer: status check timed out'),
      _ => null,
    };
    if (label != null) {
      result.add((
        event.monotonicMs.toInt(),
        DateTime.fromMillisecondsSinceEpoch(event.timestampMs.toInt()),
        label,
      ));
    }
  }
  return result;
}

List<String> safeConnectionReport(List<DiagnosticEvent> events) {
  const phases = {
    'network_changed',
    'system_wake',
    'dial_start',
    'dial_setup_done',
    'dial_connected',
    'dial_failed',
    'dial_network_changed',
    'dial_timeout',
    'dial_inactive',
    'first_pong',
    'first_pong_inbound',
    'first_ping_inbound_queued',
    'first_ping_inbound_failed',
    'first_ping_queued',
    'first_ping_failed',
    'session_expired',
    'session_inactive',
    'session_closed',
    'session_revoked',
    'session_replaced',
    'session_proof_expired',
    'session_unproven',
    'backup_expired',
    'backup_closed',
    'backup_inactive',
    'backup_revoked',
    'backup_superseded',
    'backup_stale',
    'path_ip',
    'path_relay',
    'path_unknown',
    'home_relay_snapshot',
  };
  return [
    for (final event in events)
      if (phases.contains(event.kind))
        jsonEncode({
          'time': DateTime.fromMillisecondsSinceEpoch(
            event.timestampMs.toInt(),
            isUtc: true,
          ).toIso8601String(),
          'phase': event.kind,
          'trace': event.trace.toString(),
          'attempt': event.attempt.toString(),
          'elapsedMs': event.elapsedMs.toString(),
          'rttMs': event.rttMs.toString(),
          'pingFailures': event.pingFailures.toString(),
          'relaysBefore': event.relaysBefore,
          'relaysAfter': event.relaysAfter,
        }),
  ];
}

// The same allowlist drives the local display and the copied report.
const _nodeActivity = {
  'uptimeMs': ('节点运行时间', 'Node uptime'),
  'backgroundMs': ('后台时间', 'Time in background'),
  'probesSent': ('发出的在线探测', 'Presence probes sent'),
  'probesReceived': ('收到的在线探测', 'Presence probes received'),
  'responsesSent': ('发出的探测响应', 'Probe responses sent'),
  'relayReconnects': ('中继重连次数', 'Relay reconnects'),
  'rebinds': ('网络重新绑定次数', 'Network rebinds'),
  'received': ('接收成功次数', 'Successful receives'),
  'receiveFailures': ('接收失败次数', 'Receive failures'),
  'sentBytes': ('发出的文件数据', 'File payload sent'),
  'receivedBytes': ('收到的文件数据', 'File payload received'),
};
const _androidActivity = {
  'wakeLockMs': ('接收唤醒锁持有时间', 'Receive wake lock held'),
  'networkCallbacks': ('网络回调次数', 'Network callbacks'),
};

String _activityTitle(bool chinese) => chinese ? '后台活动' : 'Background activity';

String _nodeScope(bool chinese) =>
    chinese ? '节点启动以来（含前台）' : 'Since node start, including foreground';

String _androidScope(bool chinese) =>
    chinese ? 'Android 进程启动以来' : 'Since Android process start';

class DiagnosticsSnapshot {
  const DiagnosticsSnapshot({
    required this.nodeReady,
    required this.peerCount,
    required this.reachableCount,
    required this.relayCount,
    required this.readyRelayCount,
    required this.events,
    this.unreachableDeviceNames = const [],
    this.reportEvents = const [],
    this.activity,
  });

  final bool nodeReady;
  final int peerCount;
  final int reachableCount;
  final int relayCount;
  final int? readyRelayCount;
  final List<String> events;
  final List<String> unreachableDeviceNames;
  // Live UI labels can name paired devices. The exported report cannot.
  final List<String> reportEvents;
  final Map<String, int>? activity;

  String report(bool chinese, {DiagnosticJournalSnapshot? journal}) {
    final node = nodeReady
        ? (chinese ? '就绪' : 'Ready')
        : (chinese ? '未就绪' : 'Not ready');
    final relay = '${readyRelayCount ?? '—'} / $relayCount';
    final counters = activity;
    Map<String, int> counts(Iterable<String> keys) => {
      for (final key in keys) key: ?counters?[key],
    };
    final nodeCounts = counts(_nodeActivity.keys);
    final androidCounts = counts(_androidActivity.keys);
    return [
      'Vela ${chinese ? '诊断' : 'diagnostics'}',
      '${chinese ? '平台' : 'Platform'}: ${Platform.operatingSystem}',
      '${chinese ? '节点' : 'Node'}: $node',
      '${chinese ? '在线设备' : 'Reachable devices'}: $reachableCount / $peerCount',
      '${chinese ? '就绪中继' : 'Ready relays'}: $relay',
      if (nodeCounts.isNotEmpty || androidCounts.isNotEmpty) ...[
        '',
        '${_activityTitle(chinese)}:',
        if (nodeCounts.isNotEmpty)
          '${_nodeScope(chinese)}: ${jsonEncode(nodeCounts)}',
        if (androidCounts.isNotEmpty)
          '${_androidScope(chinese)}: ${jsonEncode(androidCounts)}',
      ],
      '',
      '${chinese ? '近期事件' : 'Recent events'}:',
      ...reportEvents,
      if (journal != null) ...[
        '',
        '${chinese ? '本地诊断记录（最多 128 KiB）' : 'Local diagnostic journal (up to 128 KiB)'}:',
        ...journal.lines,
        if (journal.unavailable)
          chinese
              ? '本地诊断记录部分不可用'
              : 'Local diagnostic journal is partly unavailable',
        if (journal.dropped > 0)
          '${chinese ? '未能记录的事件' : 'Events not recorded'}: ${journal.dropped}',
      ],
    ].join('\n');
  }
}

class DiagnosticsPage extends StatefulWidget {
  const DiagnosticsPage({
    super.key,
    required this.load,
    required this.clear,
    required this.initialEnabled,
    required this.setEnabled,
    this.retryStartup,
    this.refreshDevices,
    this.openGuide,
    this.loadJournal,
  });

  final Future<DiagnosticsSnapshot> Function() load;
  final Future<void> Function() clear;
  final bool initialEnabled;
  final Future<void> Function(bool) setEnabled;
  final Future<void> Function()? retryStartup, refreshDevices;
  final VoidCallback? openGuide;
  final Future<DiagnosticJournalSnapshot> Function()? loadJournal;

  @override
  State<DiagnosticsPage> createState() => _DiagnosticsPageState();
}

class _DiagnosticsPageState extends State<DiagnosticsPage>
    with WidgetsBindingObserver {
  DiagnosticsSnapshot? snapshot;
  TimeOfDay? refreshedAt;
  Timer? timer;
  bool routeVisible = false;
  bool refreshing = false;
  bool loading = false;
  bool reload = false;
  bool clearing = false;
  bool failed = false;
  late bool enabled = widget.initialEnabled;
  bool changingEnabled = false;
  bool recovering = false;
  int version = 0;

  bool get chinese => Localizations.localeOf(context).languageCode == 'zh';
  String text(String zh, String en) => chinese ? zh : en;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // Navigator disables tickers for routes covered by an opaque page.
    routeVisible = TickerMode.valuesOf(context).enabled;
    _updateRefresh(WidgetsBinding.instance.lifecycleState);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _updateRefresh(state);
  }

  void _updateRefresh(AppLifecycleState? state) {
    final active =
        routeVisible && (state == null || state == AppLifecycleState.resumed);
    if (active == refreshing) return;
    refreshing = active;
    if (!active) {
      timer?.cancel();
      version++;
    } else if (loading) {
      reload = true;
    } else {
      unawaited(_load());
    }
  }

  Future<void> _load() async {
    if (loading || !refreshing) return;
    timer?.cancel();
    loading = true;
    final request = version;
    try {
      final next = await widget.load();
      if (mounted && request == version) {
        setState(() {
          snapshot = next;
          refreshedAt = TimeOfDay.now();
          failed = false;
        });
      }
    } catch (_) {
      if (mounted && request == version) setState(() => failed = true);
    } finally {
      loading = false;
      if (mounted && refreshing) {
        if (reload) {
          reload = false;
          unawaited(_load());
        } else {
          timer = Timer(const Duration(seconds: 2), _load);
        }
      } else {
        reload = false;
      }
    }
  }

  Future<void> _clear() async {
    if (clearing) return;
    final t = AppLocalizations.of(context)!;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        scrollable: true,
        title: Text(t.diagnosticsClearQuestion),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(t.cancel),
          ),
          FilledButton(
            key: const ValueKey('diagnostics-confirm-clear'),
            onPressed: () => Navigator.pop(context, true),
            child: Text(t.diagnosticsClearEvents),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted || clearing) return;
    setState(() => clearing = true);
    version++;
    try {
      await widget.clear();
      if (!mounted) return;
      version++;
      final current = snapshot;
      if (current != null) {
        setState(() {
          snapshot = DiagnosticsSnapshot(
            nodeReady: current.nodeReady,
            peerCount: current.peerCount,
            reachableCount: current.reachableCount,
            relayCount: current.relayCount,
            readyRelayCount: current.readyRelayCount,
            unreachableDeviceNames: current.unreachableDeviceNames,
            activity: current.activity,
            events: const [],
          );
        });
      }
      if (loading) {
        reload = true;
      } else {
        await _load();
      }
    } catch (_) {
      if (mounted) {
        showNotice(
          context,
          text('清空失败', 'Could not clear events'),
          kind: NoticeKind.error,
        );
      }
    } finally {
      if (mounted) setState(() => clearing = false);
    }
  }

  Future<void> _recover(Future<void> Function() action) async {
    setState(() => recovering = true);
    try {
      await action();
      if (!mounted) return;
      if (loading) {
        reload = true;
      } else {
        await _load();
      }
    } catch (_) {
      if (mounted) {
        showNotice(
          context,
          AppLocalizations.of(context)!.diagnosticsRecoveryFailed,
          kind: NoticeKind.error,
        );
      }
    } finally {
      if (mounted) setState(() => recovering = false);
    }
  }

  Future<void> _copy() async {
    final current = snapshot;
    if (current == null) return;
    try {
      final journal = await widget.loadJournal?.call();
      if (!mounted) return;
      await Clipboard.setData(
        ClipboardData(text: current.report(chinese, journal: journal)),
      );
      if (mounted) {
        showNotice(context, text('已复制', 'Copied'), kind: NoticeKind.success);
      }
    } catch (_) {
      if (mounted) {
        showNotice(
          context,
          text('复制失败', 'Could not copy'),
          kind: NoticeKind.error,
        );
      }
    }
  }

  Future<void> _setEnabled(bool value) async {
    if (changingEnabled) return;
    final previous = enabled;
    setState(() {
      enabled = value;
      changingEnabled = true;
    });
    try {
      await widget.setEnabled(value);
    } catch (_) {
      if (mounted) {
        setState(() => enabled = previous);
        showNotice(
          context,
          text('设置保存失败', 'Could not save setting'),
          kind: NoticeKind.error,
        );
      }
    } finally {
      if (mounted) setState(() => changingEnabled = false);
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final t = AppLocalizations.of(context)!;
    final colors = Theme.of(context).colorScheme;
    final current = snapshot;
    final activity = current?.activity;
    final notStarted = current?.nodeReady == false;
    final unreachable = current?.unreachableDeviceNames ?? const <String>[];
    final peersUnavailable =
        current != null &&
        current.nodeReady &&
        current.peerCount > 0 &&
        (current.reachableCount < current.peerCount || unreachable.isNotEmpty);
    final recovery = notStarted ? widget.retryStartup : widget.refreshDevices;
    final updated = refreshedAt?.format(context);
    final String conclusion;
    if (failed) {
      conclusion = text('无法获取诊断信息', 'Diagnostics unavailable');
    } else if (current == null) {
      conclusion = text('正在检查连接', 'Checking connections');
    } else if (notStarted) {
      conclusion = t.diagnosticsStartupHelp;
    } else if (current.peerCount == 0) {
      conclusion = text('服务已就绪，尚未配对设备', 'Service ready · No paired devices');
    } else if (peersUnavailable) {
      conclusion = unreachable.isEmpty
          ? text('有设备暂时无法连接', 'Some devices are unreachable')
          : t.diagnosticsUnreachableDevices(unreachable.join(', '));
    } else {
      conclusion = text('已配对设备均可连接', 'Paired devices are reachable');
    }
    Widget status(String label, String value) => Padding(
      padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 12),
      child: Row(
        children: [
          Expanded(child: Text(label)),
          Text(value, style: TextStyle(color: colors.onSurfaceVariant)),
        ],
      ),
    );
    Widget divider() => Divider(
      height: 1,
      indent: 18,
      endIndent: 18,
      color: colors.outlineVariant.withValues(alpha: .45),
    );
    return Scaffold(
      body: PageLayout(
        header: PageHeader(
          t.diagnostics,
          actions: [
            if (current != null)
              PopupMenuButton<void>(
                key: const ValueKey('diagnostics-actions'),
                tooltip: t.moreOptions,
                icon: const Icon(Icons.more_vert_rounded),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(14),
                ),
                itemBuilder: (_) => [
                  PopupMenuItem<void>(
                    key: const ValueKey('diagnostics-copy'),
                    onTap: _copy,
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const Icon(Icons.copy_rounded, size: 20),
                        const SizedBox(width: 12),
                        Flexible(child: Text(text('复制报告', 'Copy report'))),
                      ],
                    ),
                  ),
                  if (current.events.isNotEmpty || widget.loadJournal != null)
                    PopupMenuItem<void>(
                      key: const ValueKey('diagnostics-clear'),
                      enabled: !clearing,
                      onTap: _clear,
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Icon(Icons.playlist_remove_rounded, size: 20),
                          const SizedBox(width: 12),
                          Flexible(child: Text(t.diagnosticsClearEvents)),
                        ],
                      ),
                    ),
                ],
              ),
          ],
        ),
        body: CustomScrollView(
          slivers: [
            SliverPadding(
              padding: const EdgeInsets.symmetric(horizontal: 20),
              sliver: SliverToBoxAdapter(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Semantics(
                      liveRegion: failed,
                      child: PageStatus(
                        icon: failed || notStarted || peersUnavailable
                            ? Icons.info_outline_rounded
                            : Icons.devices_rounded,
                        title: conclusion,
                        detail: updated == null
                            ? null
                            : failed
                            ? t.diagnosticsStale(updated)
                            : t.diagnosticsUpdated(updated),
                        attention: failed || notStarted || peersUnavailable,
                      ),
                    ),
                    if (!failed && peersUnavailable)
                      Padding(
                        padding: const EdgeInsets.fromLTRB(4, 12, 4, 0),
                        child: Text(t.diagnosticsDeviceHelp),
                      ),
                    if (failed || notStarted || peersUnavailable)
                      Wrap(
                        spacing: 8,
                        children: [
                          if (failed)
                            TextButton(onPressed: _load, child: Text(t.retry))
                          else if (recovery != null)
                            TextButton(
                              onPressed: recovering
                                  ? null
                                  : () => _recover(recovery),
                              child: Text(
                                recovering
                                    ? t.checking
                                    : notStarted
                                    ? t.diagnosticsRetryStartup
                                    : t.refreshDevices,
                              ),
                            ),
                          if (widget.openGuide != null)
                            TextButton(
                              onPressed: widget.openGuide,
                              child: Text(t.userGuide),
                            ),
                        ],
                      ),
                    const SizedBox(height: 16),
                    if (current != null) ...[
                      PageGroup(
                        child: Column(
                          children: [
                            status(
                              text('在线设备', 'Reachable devices'),
                              '${current.reachableCount} / ${current.peerCount}',
                            ),
                            divider(),
                            status(
                              text('就绪中继', 'Ready relays'),
                              '${current.readyRelayCount ?? '—'} / ${current.relayCount}',
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 16),
                    ],
                    PageGroup(
                      child: SwitchListTile(
                        key: const ValueKey('diagnostics-enabled'),
                        contentPadding: const EdgeInsets.symmetric(
                          horizontal: 18,
                          vertical: 4,
                        ),
                        title: Text(
                          text('调试日志', 'Debug logging'),
                          style: const TextStyle(fontWeight: FontWeight.w600),
                        ),
                        value: enabled,
                        onChanged: changingEnabled ? null : _setEnabled,
                      ),
                    ),
                    if (activity != null &&
                        (_nodeActivity.keys.any(activity.containsKey) ||
                            _androidActivity.keys.any(
                              activity.containsKey,
                            ))) ...[
                      const SizedBox(height: 16),
                      PageGroup(
                        child: ExpansionTile(
                          shape: const Border(),
                          collapsedShape: const Border(),
                          tilePadding: const EdgeInsets.symmetric(
                            horizontal: 18,
                          ),
                          title: Text(
                            _activityTitle(chinese),
                            style: const TextStyle(fontWeight: FontWeight.w600),
                          ),
                          children: [_ActivityDetails(activity, chinese)],
                        ),
                      ),
                    ],
                    if (current != null) ...[
                      Padding(
                        padding: const EdgeInsets.fromLTRB(4, 24, 4, 12),
                        child: Text(
                          text('近期事件', 'Recent events'),
                          style: Theme.of(context).textTheme.titleSmall
                              ?.copyWith(fontWeight: FontWeight.w700),
                        ),
                      ),
                      if (current.events.isEmpty)
                        Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 4),
                          child: Text(
                            text('暂无事件', 'No events'),
                            style: TextStyle(color: colors.onSurfaceVariant),
                          ),
                        ),
                    ],
                  ],
                ),
              ),
            ),
            if (current != null && current.events.isNotEmpty)
              SliverPadding(
                padding: const EdgeInsets.symmetric(horizontal: 20),
                sliver: SliverList.builder(
                  itemCount: current.events.length,
                  itemBuilder: (context, index) {
                    final first = index == 0;
                    final last = index == current.events.length - 1;
                    return Material(
                      color: colors.surfaceContainerLow,
                      borderRadius: BorderRadius.vertical(
                        top: first ? const Radius.circular(18) : Radius.zero,
                        bottom: last ? const Radius.circular(18) : Radius.zero,
                      ),
                      clipBehavior: Clip.antiAlias,
                      child: Padding(
                        padding: EdgeInsets.fromLTRB(
                          18,
                          first ? 14 : 10,
                          18,
                          last ? 14 : 0,
                        ),
                        child: SelectableText(
                          current.events[current.events.length - 1 - index],
                          style: Theme.of(context).textTheme.bodySmall
                              ?.copyWith(color: colors.onSurfaceVariant),
                        ),
                      ),
                    );
                  },
                ),
              ),
            const SliverToBoxAdapter(child: SizedBox(height: 24)),
          ],
        ),
      ),
    );
  }
}

class _ActivityDetails extends StatelessWidget {
  const _ActivityDetails(this.activity, this.chinese);

  final Map<String, int> activity;
  final bool chinese;

  String _value(String key, int count) {
    if (key.endsWith('Ms')) {
      if (count < 1000) return '$count ms';
      final seconds = count ~/ 1000;
      if (seconds < 60) return '$seconds s';
      final minutes = seconds ~/ 60;
      if (minutes < 60) return '$minutes min ${seconds % 60} s';
      return '${minutes ~/ 60} h ${minutes % 60} min';
    }
    if (key.endsWith('Bytes')) {
      const units = ['B', 'KiB', 'MiB', 'GiB', 'TiB'];
      var unit = 0;
      var size = count.toDouble();
      while (size >= 1024 && unit < units.length - 1) {
        size /= 1024;
        unit++;
      }
      return '${size.toStringAsFixed(unit == 0 ? 0 : 1)} ${units[unit]}';
    }
    return '$count';
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    Widget group(String scope, Map<String, (String, String)> labels) => Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 8),
          child: Text(
            scope,
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        ),
        for (final entry in labels.entries)
          if (activity[entry.key] case final count?)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 6),
              child: Wrap(
                alignment: WrapAlignment.spaceBetween,
                spacing: 12,
                children: [
                  Text(chinese ? entry.value.$1 : entry.value.$2),
                  Text(
                    _value(entry.key, count),
                    style: theme.textTheme.labelLarge,
                  ),
                ],
              ),
            ),
      ],
    );

    return Padding(
      padding: const EdgeInsets.fromLTRB(18, 0, 18, 12),
      child: Column(
        children: [
          if (_nodeActivity.keys.any(activity.containsKey))
            group(_nodeScope(chinese), _nodeActivity),
          if (_androidActivity.keys.any(activity.containsKey))
            group(_androidScope(chinese), _androidActivity),
        ],
      ),
    );
  }
}
