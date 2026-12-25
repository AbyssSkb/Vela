import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'l10n/generated/app_localizations.dart';
import 'notice.dart';
import 'page_layout.dart';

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

  static bool _lowPowerStandbyRestricts(Map<Object?, Object?> status) =>
      status['lowPowerStandbyEnabled'] == true &&
      status['lowPowerStandbyExempt'] == false;

  bool needsAttention(bool? enabled, Map<Object?, Object?> status) =>
      enabled == true &&
      switch (this) {
        androidService =>
          status['restricted'] == true ||
              status['running'] == false ||
              status['nodeReady'] == false ||
              status['networkBlocked'] == true,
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
        (androidService, true) => switch (status) {
          {'restricted': true} => t.backgroundCheckBattery,
          {'running': false} ||
          {'nodeReady': false} => t.backgroundServiceStopped,
          {'running': true, 'nodeReady': true} => t.backgroundServiceReady,
          _ => t.unknown,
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

enum _ReceiveMode {
  saver,
  balanced,
  continuous;

  static final byName = values.asNameMap();

  String title(AppLocalizations t) => switch (this) {
    saver => t.backgroundModeSaver,
    balanced => t.backgroundModeBalanced,
    continuous => t.backgroundModeContinuous,
  };

  String hint(AppLocalizations t) => switch (this) {
    saver => t.backgroundModeSaverHint,
    balanced => t.backgroundModeBalancedHint,
    continuous => t.backgroundModeContinuousHint,
  };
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

  Future<void> _chooseMode(_ReceiveMode current) async {
    final t = AppLocalizations.of(context)!;
    final selected = await showDialog<_ReceiveMode>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(t.backgroundReceiveMode),
        scrollable: true,
        contentPadding: const EdgeInsets.fromLTRB(8, 12, 8, 8),
        content: SizedBox(
          width: 320,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (final mode in _ReceiveMode.values)
                ListTile(
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(12),
                  ),
                  title: Text(mode.title(t)),
                  subtitle: Text(mode.hint(t)),
                  selected: mode == current,
                  trailing: mode == current
                      ? const Icon(Icons.check_rounded)
                      : null,
                  onTap: () => Navigator.pop(context, mode),
                ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(t.cancel),
          ),
        ],
      ),
    );
    if (!mounted || selected == null || selected == current) return;
    setState(() => changing = true);
    try {
      await channel.invokeMethod<void>('setReceiveMode', selected.name);
    } on PlatformException {
      if (mounted) showNotice(context, t.storageFailed, kind: NoticeKind.error);
    } finally {
      if (mounted) await _refresh();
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
    final manufacturer = (status['manufacturer'] as String? ?? '')
        .toLowerCase();
    final vendorHint = switch (manufacturer) {
      'oneplus' || 'oppo' || 'realme' => t.backgroundColorOsHint,
      'xiaomi' || 'redmi' || 'poco' => t.backgroundHyperOsHint,
      'samsung' => t.backgroundGalaxyHint,
      _ => null,
    };
    final running = status['running'] as bool?;
    final nodeReady = status['nodeReady'] as bool?;
    final alert = setting.alertIssue(enabled, status, manual: !autoAccept);
    final restricted = status['restricted'] == true;
    final needsRetry =
        enabled == true &&
        !restricted &&
        (running == false || nodeReady == false);
    Widget recoveryButton(String label, VoidCallback? onPressed) => Padding(
      padding: const EdgeInsetsDirectional.fromSTEB(16, 0, 16, 8),
      child: Align(
        alignment: AlignmentDirectional.centerEnd,
        child: TextButton(onPressed: onPressed, child: Text(label)),
      ),
    );
    final exempt = status['batteryExempt'] as bool?;
    final mode = _ReceiveMode.byName[status['receiveMode']];
    final screenOffHint = BackgroundReceiving._lowPowerStandbyRestricts(status)
        ? t.backgroundLowPowerStandbyRestricted
        : exempt == false
        ? t.backgroundBatteryLimitsLockedReceiving
        : null;
    final theme = Theme.of(context);
    Widget batteryHint(String text) => Padding(
      padding: const EdgeInsetsDirectional.fromSTEB(16, 0, 16, 14),
      child: Text(
        text,
        style: theme.textTheme.bodyMedium?.copyWith(
          color: theme.colorScheme.onSurfaceVariant,
        ),
      ),
    );
    return Scaffold(
      body: PageLayout(
        header: PageHeader(t.backgroundReceiving),
        body: ListView(
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 24),
          children: [
            PageStatus(
              icon: Icons.settings_input_antenna_rounded,
              title: setting.statusText(
                t,
                enabled,
                status,
                manual: !autoAccept,
              ),
              detail: alert != null && running == true && nodeReady == true
                  ? t.backgroundServiceReady
                  : null,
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
                  const Divider(height: 1, indent: 16, endIndent: 16),
                  ListTile(
                    title: Text(t.backgroundReceiveMode),
                    subtitle: Text(mode?.title(t) ?? t.backgroundUnknown),
                    trailing: const Icon(Icons.chevron_right_rounded),
                    onTap: changing || mode == null
                        ? null
                        : () => _chooseMode(mode),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 12),
            PageGroup(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  ListTile(
                    leading: const Icon(Icons.bedtime_outlined),
                    title: Text(t.backgroundBattery),
                    subtitle: Text(switch (exempt) {
                      true => t.backgroundBatteryExempt,
                      false => t.backgroundBatteryOptimized,
                      null => t.backgroundUnknown,
                    }),
                    trailing: const Icon(Icons.chevron_right_rounded),
                    onTap: () => _openSettings('battery_exemption'),
                  ),
                  if (screenOffHint != null && mode != _ReceiveMode.saver)
                    batteryHint(screenOffHint),
                  if (restricted) ...[
                    const Divider(height: 1, indent: 16, endIndent: 16),
                    ListTile(
                      title: Text(t.backgroundRestricted),
                      subtitle: Text(t.backgroundBatteryRestricted),
                      trailing: const Icon(Icons.chevron_right_rounded),
                      onTap: () => _openSettings('battery'),
                    ),
                    batteryHint(t.backgroundBatteryHint),
                  ],
                ],
              ),
            ),
            const SizedBox(height: 12),
            PageGroup(
              child: Column(
                children: [
                  ListTile(
                    leading: const Icon(Icons.restart_alt_rounded),
                    title: Text(t.backgroundAfterRestart),
                    subtitle: Text(t.backgroundRestartHint),
                  ),
                  if (vendorHint != null) ...[
                    const Divider(height: 1, indent: 16, endIndent: 16),
                    ListTile(
                      title: Text(
                        manufacturer == 'samsung'
                            ? t.backgroundGalaxySettings
                            : t.backgroundOpenBatterySettings,
                      ),
                      subtitle: Text(vendorHint),
                      trailing: const Icon(Icons.chevron_right_rounded),
                      onTap: () => _openSettings(
                        manufacturer == 'samsung' ? 'galaxy_sleep' : 'battery',
                      ),
                    ),
                  ],
                  const Divider(height: 1, indent: 16, endIndent: 16),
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
