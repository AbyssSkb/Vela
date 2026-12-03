import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'l10n/generated/app_localizations.dart';
import 'notice.dart';
import 'page_layout.dart';
import 'settings_row_title.dart';

enum IncomingAlertIssue {
  permission,
  appSettings,
  channelSettings,
  muted;

  static IncomingAlertIssue? _systemIssue(Map<Object?, Object?> status) =>
      switch (status) {
        {'allNotifications': false, 'canRequestNotifications': true} =>
          permission,
        {'allNotifications': false} => appSettings,
        {'requestNotifications': false} => channelSettings,
        _ => null,
      };

  static IncomingAlertIssue? from(Map<Object?, Object?> status) =>
      status['showRequests'] == false ? muted : _systemIssue(status);

  String message(AppLocalizations t) => switch (this) {
    permission => t.backgroundAlertInvitation,
    appSettings => t.backgroundAppNotificationsOff,
    channelSettings || muted => t.backgroundAllowRequests,
  };

  String action(AppLocalizations t) => switch (this) {
    permission || muted => t.backgroundEnableAlerts,
    appSettings || channelSettings => t.backgroundOpenAlertSettings,
  };

  // Only called by a user action. A denial never falls through to Settings.
  static Future<void> enable(Map<Object?, Object?> status) async {
    const channel = BackgroundReceiving.channel;
    if (status['showRequests'] == false) {
      await channel.invokeMethod<void>('setNotificationPreference', {
        'category': 'showRequests',
        'enabled': true,
      });
    }
    switch (_systemIssue(status)) {
      case permission:
        await channel.invokeMethod<bool>('requestNotifications');
      case appSettings:
      case channelSettings:
        await channel.invokeMethod<void>('settings', {
          'section': status['allNotifications'] == false
              ? 'notification_app'
              : 'notification_requests',
        });
      case muted:
      case null:
        break;
    }
  }
}

enum BackgroundReceiving {
  androidService('status'),
  macKeepAwake('macBackgroundStatus'),
  desktopTray('desktopStatus');

  const BackgroundReceiving(this.statusMethod);
  final String statusMethod;
  static const channel = MethodChannel('vela/background');

  static BackgroundReceiving? forOS(String os) => switch (os) {
    'android' => androidService,
    'macos' => macKeepAwake,
    'windows' || 'linux' => desktopTray,
    _ => null,
  };

  static BackgroundReceiving? get current => forOS(Platform.operatingSystem);

  String preferenceKey(String profile) => switch (this) {
    androidService => 'background_receive_$profile',
    macKeepAwake => 'mac_background_receiving',
    desktopTray => 'desktop_background_receiving',
  };

  bool get defaultEnabled => true;
  bool enabled(SharedPreferences? prefs, String profile) =>
      prefs?.getBool(preferenceKey(profile)) ?? defaultEnabled;

  Future<Map<Object?, Object?>> readStatus() async =>
      await channel.invokeMapMethod<Object?, Object?>(statusMethod) ?? {};

  String? recoverySettings(Map<Object?, Object?> status) {
    if (this != androidService) return null;
    return switch (status) {
      {'restricted': true} => 'battery',
      {'running': false} || {'nodeReady': false} => null,
      {'batteryExempt': false} => 'battery_exemption',
      _ => null,
    };
  }

  static bool _lowPowerStandbyRestricts(Map<Object?, Object?> status) =>
      status['lowPowerStandbyEnabled'] == true &&
      status['lowPowerStandbyExempt'] == false;

  bool needsAttention(bool? enabled, Map<Object?, Object?> status) =>
      enabled == true &&
      switch (this) {
        androidService =>
          recoverySettings(status) != null ||
              status['running'] == false ||
              status['nodeReady'] == false ||
              status['networkBlocked'] == true ||
              _lowPowerStandbyRestricts(status),
        macKeepAwake => status['active'] == false,
        desktopTray => status['trayAvailable'] == false,
      };

  IncomingAlertIssue? alertIssue(
    bool? enabled,
    Map<Object?, Object?> status, {
    required bool manual,
  }) {
    if (this != androidService ||
        enabled != true ||
        !manual ||
        status['running'] == false ||
        status['nodeReady'] == false ||
        status['networkBlocked'] == true ||
        status['restricted'] == true) {
      return null;
    }
    return IncomingAlertIssue.from(status);
  }

  String statusText(
    AppLocalizations t,
    bool? enabled,
    Map<Object?, Object?> status, {
    bool manual = true,
  }) =>
      alertIssue(enabled, status, manual: manual)?.message(t) ??
      switch ((this, enabled)) {
        (_, null) => t.unknown,
        (macKeepAwake, false) => t.backgroundMacMaySleep,
        (macKeepAwake, true) => switch (status['active']) {
          true => t.backgroundMacAwake,
          false => t.backgroundMacInactive,
          _ => t.unknown,
        },
        (_, false) => t.backgroundStartHint,
        (desktopTray, true) => switch (status['trayAvailable']) {
          false => t.backgroundTrayUnavailable,
          true when status['running'] == true => t.backgroundTrayReady,
          _ => t.unknown,
        },
        (androidService, true)
            when status['running'] == true &&
                status['nodeReady'] == true &&
                status['networkBlocked'] == true =>
          t.backgroundNetworkBlocked,
        (androidService, true) => switch (recoverySettings(status)) {
          'battery' => t.backgroundCheckBattery,
          'battery_exemption' => t.backgroundBatteryLimitsLockedReceiving,
          _ => switch (status) {
            {'running': false} ||
            {'nodeReady': false} => t.backgroundServiceStopped,
            _ when _lowPowerStandbyRestricts(status) =>
              t.backgroundLowPowerStandbyRestricted,
            {'running': true, 'nodeReady': true} => t.backgroundServiceReady,
            _ => t.unknown,
          },
        },
      };

  Future<void> setPreferenceEnabled(
    String profile,
    bool value, {
    String? readyMessage,
    Future<void> Function()? onChanged,
    Future<void> Function()? verify,
  }) async {
    final key = preferenceKey(profile);
    final prefs = await SharedPreferences.getInstance();
    if (this == androidService) {
      await setEnabled(value, readyMessage: readyMessage);
      await prefs.reload();
      await onChanged?.call();
      await verify?.call();
      return;
    }
    final previous = prefs.getBool(key);
    var serviceAttempted = false;
    var notified = false;
    try {
      if (!await prefs.setBool(key, value)) throw StateError('settings failed');
      serviceAttempted = true;
      await setEnabled(value, readyMessage: readyMessage);
      notified = onChanged != null;
      await onChanged?.call();
      await verify?.call();
    } catch (_) {
      try {
        if (previous == null) {
          await prefs.remove(key);
        } else {
          await prefs.setBool(key, previous);
        }
      } catch (_) {}
      if (serviceAttempted) {
        try {
          await setEnabled(
            previous ?? defaultEnabled,
            readyMessage: readyMessage,
          );
        } catch (_) {}
      }
      if (notified) {
        try {
          await onChanged?.call();
        } catch (_) {}
      }
      rethrow;
    }
  }

  Future<void> setEnabled(bool value, {String? readyMessage}) async {
    switch (this) {
      case macKeepAwake:
        await channel.invokeMethod<void>('setMacBackground', value);
      case desktopTray:
        await channel.invokeMethod<void>('setDesktopBackground', value);
      case androidService:
        await channel.invokeMethod<void>('setReceivingEnabled', {
          'enabled': value,
          'message': readyMessage,
        });
    }
  }
}

class BackgroundSettingsPage extends StatefulWidget {
  const BackgroundSettingsPage({
    super.key,
    required this.profile,
    this.onChanged,
  });
  final String profile;
  final Future<void> Function()? onChanged;
  @override
  State<BackgroundSettingsPage> createState() => _BackgroundSettingsPageState();
}

class _BackgroundSettingsPageState extends State<BackgroundSettingsPage>
    with WidgetsBindingObserver {
  static const channel = BackgroundReceiving.channel;
  Map<Object?, Object?> status = {};
  bool? enabled;
  bool autoAccept = false;
  bool changing = false;
  static const setting = BackgroundReceiving.androidService;
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(_refresh());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) unawaited(_refresh());
  }

  Future<void> _refresh({bool strict = false}) async {
    Map<Object?, Object?> current = {};
    SharedPreferences? prefs;
    try {
      prefs = await SharedPreferences.getInstance();
      if (setting == BackgroundReceiving.androidService) await prefs.reload();
      current = await setting.readStatus();
    } catch (error) {
      if (strict) rethrow;
      debugPrint('Could not read background status: ${error.runtimeType}');
    }
    if (mounted) {
      setState(() {
        enabled =
            current['enabled'] as bool? ??
            (prefs == null ? null : setting.enabled(prefs, widget.profile));
        autoAccept = prefs?.getBool('auto_accept_${widget.profile}') ?? false;
        status = current;
      });
    }
  }

  Future<void> _toggle(bool value) async {
    setState(() => changing = true);
    final readyMessage = AppLocalizations.of(context)!.backgroundReady;
    try {
      await setting.setPreferenceEnabled(
        widget.profile,
        value,
        readyMessage: readyMessage,
        onChanged: widget.onChanged,
        verify: () => _refresh(strict: true),
      );
    } catch (_) {
      if (mounted) {
        await _refresh();
        if (mounted) {
          showNotice(
            context,
            AppLocalizations.of(context)!.backgroundUnavailable,
            kind: NoticeKind.error,
          );
        }
      }
    } finally {
      if (mounted) setState(() => changing = false);
    }
  }

  Future<void> _enableAlerts() async {
    setState(() => changing = true);
    try {
      await IncomingAlertIssue.enable(status);
    } on PlatformException {
      if (mounted) {
        showNotice(
          context,
          AppLocalizations.of(context)!.backgroundSettingsOpenFailed,
          kind: NoticeKind.error,
        );
      }
    } finally {
      if (mounted) await _refresh();
      if (mounted) setState(() => changing = false);
    }
  }

  Future<void> _openSettings(String section) async {
    try {
      await channel.invokeMethod<void>('settings', {'section': section});
    } catch (_) {
      if (mounted) {
        showNotice(
          context,
          AppLocalizations.of(context)!.backgroundSettingsOpenFailed,
          kind: NoticeKind.error,
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = AppLocalizations.of(context)!;
    final colors = Theme.of(context).colorScheme;
    final manufacturer = (status['manufacturer'] as String? ?? '')
        .toLowerCase();
    final isOplus = ['oneplus', 'oppo', 'realme'].contains(manufacturer);
    final running = status['running'] as bool?;
    final nodeReady = status['nodeReady'] as bool?;
    final alert = setting.alertIssue(enabled, status, manual: !autoAccept);
    final serviceTitle = switch ((running, nodeReady)) {
      (true, true) => t.backgroundServiceReady,
      (false, _) when enabled == false => t.backgroundStartHint,
      (false, _) || (_, false) => t.backgroundServiceStopped,
      _ => t.unknown,
    };
    final needsRetry =
        enabled == true && (running == false || nodeReady == false);
    final serviceLimit = switch (status) {
      {'networkBlocked': true} => t.backgroundNetworkBlocked,
      {'restricted': true} => t.backgroundBatteryHint,
      _ when BackgroundReceiving._lowPowerStandbyRestricts(status) =>
        t.backgroundLowPowerStandbyRestricted,
      {'batteryExempt': false} => t.backgroundBatteryLimitsLockedReceiving,
      _ => null,
    };
    final restricted = status['restricted'] == true;
    Widget recoveryButton(String label, VoidCallback? onPressed) => Padding(
      padding: const EdgeInsetsDirectional.fromSTEB(16, 0, 16, 8),
      child: Align(
        alignment: AlignmentDirectional.centerEnd,
        child: TextButton(onPressed: onPressed, child: Text(label)),
      ),
    );
    final exempt = status['batteryExempt'] as bool?;
    return Scaffold(
      body: PageLayout(
        header: PageHeader(t.backgroundReceiving),
        body: ListView(
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 24),
          children: [
            PageStatus(
              icon: Icons.settings_input_antenna_rounded,
              title: alert?.message(t) ?? serviceTitle,
              detail: alert == null ? serviceLimit : serviceTitle,
              attention:
                  (alert != null && alert != IncomingAlertIssue.muted) ||
                  setting.needsAttention(enabled, status),
            ),
            const SizedBox(height: 12),
            PageGroup(
              child: Column(
                children: [
                  SwitchListTile(
                    title: Text(t.enableBackgroundReceiving),
                    value: enabled ?? false,
                    onChanged: changing || enabled == null ? null : _toggle,
                  ),
                  if (alert != null)
                    recoveryButton(
                      alert.action(t),
                      changing ? null : _enableAlerts,
                    ),
                  if (needsRetry)
                    recoveryButton(
                      t.retry,
                      changing ? null : () => _toggle(true),
                    ),
                ],
              ),
            ),
            const SizedBox(height: 12),
            PageGroup(
              child: Column(
                children: [
                  ListTile(
                    leading: Icon(
                      exempt == true
                          ? Icons.check_circle_outline_rounded
                          : Icons.info_outline_rounded,
                      color: exempt == true
                          ? colors.primary
                          : colors.onSurfaceVariant,
                    ),
                    title: SettingsRowTitle(
                      t.backgroundBattery,
                      value: Text(switch (exempt) {
                        true => t.backgroundBatteryExempt,
                        false => t.backgroundBatteryOptimized,
                        null => t.backgroundUnknown,
                      }),
                    ),
                    trailing: const Icon(Icons.chevron_right_rounded),
                    onTap: () => _openSettings('battery_exemption'),
                  ),
                  if (restricted || isOplus) ...[
                    const Divider(height: 1, indent: 16, endIndent: 16),
                    ListTile(
                      title: SettingsRowTitle(
                        isOplus
                            ? t.backgroundBatteryManagement
                            : t.backgroundRestricted,
                        value: restricted
                            ? Text(t.backgroundBatteryRestricted)
                            : null,
                      ),
                      trailing: const Icon(Icons.chevron_right_rounded),
                      onTap: () => _openSettings('battery'),
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(height: 12),
            PageGroup(
              child: Column(
                children: [
                  if (!isOplus) ...[
                    ListTile(
                      title: Text(t.backgroundAutoStart),
                      trailing: const Icon(Icons.open_in_new_rounded),
                      onTap: () => _openSettings('autostart'),
                    ),
                    const Divider(height: 1, indent: 16, endIndent: 16),
                  ],
                  ListTile(
                    title: Text(t.backgroundVendorGuide),
                    trailing: const Icon(Icons.open_in_new_rounded),
                    onTap: () => _openSettings('guide'),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
