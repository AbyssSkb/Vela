import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'background_settings.dart';
import 'desktop_platform.dart';
import 'dev_pair_test.dart';
import 'home_page.dart';
import 'l10n/generated/app_localizations.dart';
import 'src/rust/api/node.dart';
import 'src/rust/frb_generated.dart';

Future<void> main(List<String> args) async {
  final driverKey = kDebugMode && args.contains('--driver-test')
      ? registerDebugDriver()
      : null;
  WidgetsFlutterBinding.ensureInitialized();
  await RustLib.init();
  if (kDebugMode && args.contains('--peer-test')) {
    final role = args.firstWhere((a) => a.startsWith('--role=')).substring(7);
    final runId = args.firstWhere((a) => a.startsWith('--run=')).substring(6);
    try {
      await runPeerTest(role, runId);
      exit(0);
    } catch (e, stack) {
      stderr.writeln('$e\n$stack');
      exit(1);
    }
  }
  final profile =
      args
          .where((arg) => arg.startsWith('--device='))
          .firstOrNull
          ?.substring('--device='.length) ??
      'default';
  final settings = await SharedPreferences.getInstance();
  if (DesktopPlatform.isWindowsOrLinux) {
    await _restoreDesktopTraySetting(settings, profile);
  }
  final language =
      settings.getString('language_$profile') ??
      (driverKey != null ? 'zh' : 'system');
  final appearance = settings.getString('appearance_$profile') ?? 'system';
  final diagnosticsEnabled = settings.getBool('diagnostics_enabled') ?? false;
  setDiagnosticsEnabled(enabled: diagnosticsEnabled);
  runApp(
    VelaApp(
      profile: profile,
      driverKey: driverKey,
      initialLanguage: language,
      initialAppearance: appearance,
      initialDiagnosticsEnabled: diagnosticsEnabled,
    ),
  );
}

Future<void> _restoreDesktopTraySetting(
  SharedPreferences settings,
  String profile,
) async {
  const tray = BackgroundReceiving.desktopTray;
  Future<bool> apply() async {
    try {
      await tray.setEnabled(tray.enabled(settings, profile));
      return true;
    } catch (error) {
      debugPrint(
        'Could not restore desktop tray setting: ${error.runtimeType}',
      );
      return false;
    }
  }

  if (!await apply()) {
    WidgetsBinding.instance.addPostFrameCallback((_) => apply());
  }
}

class VelaApp extends StatefulWidget {
  const VelaApp({
    super.key,
    required this.profile,
    this.driverKey,
    required this.initialLanguage,
    required this.initialAppearance,
    required this.initialDiagnosticsEnabled,
  });
  final String profile;
  final GlobalKey? driverKey;
  final String initialLanguage;
  final String initialAppearance;
  final bool initialDiagnosticsEnabled;
  @override
  State<VelaApp> createState() => _VelaAppState();
}

class _VelaAppState extends State<VelaApp> {
  late String language = widget.initialLanguage;
  late String appearance = widget.initialAppearance;
  late bool diagnosticsEnabled = widget.initialDiagnosticsEnabled;
  final liveActivity = ValueNotifier<Widget?>(null);

  @override
  void dispose() {
    liveActivity.dispose();
    super.dispose();
  }

  Future<void> _changeDiagnosticsEnabled(bool value) async {
    final preferences = await SharedPreferences.getInstance();
    if (!await preferences.setBool('diagnostics_enabled', value)) {
      throw StateError('Could not save setting');
    }
    setDiagnosticsEnabled(enabled: value);
    if (mounted) setState(() => diagnosticsEnabled = value);
  }

  Future<void> _changeSetting(String key, String value) async {
    final preferences = await SharedPreferences.getInstance();
    if (!await preferences.setString('${key}_${widget.profile}', value)) {
      throw StateError('Could not save setting');
    }
    if (mounted) {
      setState(() {
        if (key == 'language') {
          language = value;
        } else {
          appearance = value;
        }
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    const seed = Color(0xff5367ca);
    ThemeData theme(Brightness brightness) {
      final scheme = ColorScheme.fromSeed(
        seedColor: seed,
        brightness: brightness,
      );
      return ThemeData(
        useMaterial3: true,
        colorScheme: scheme,
        inputDecorationTheme: InputDecorationThemeData(
          filled: true,
          fillColor: scheme.surfaceContainerLowest,
          contentPadding: const EdgeInsets.all(14),
          border: const OutlineInputBorder(
            borderRadius: BorderRadius.all(Radius.circular(14)),
          ),
        ),
        scaffoldBackgroundColor: brightness == Brightness.light
            ? const Color(0xfff8f9fd)
            : scheme.surface,
      );
    }

    return MaterialApp(
      title: 'Vela',
      debugShowCheckedModeBanner: false,
      scrollBehavior: const MaterialScrollBehavior().copyWith(
        scrollbars: false,
      ),
      locale: language == 'system' ? null : Locale(language),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      theme: theme(Brightness.light),
      darkTheme: theme(Brightness.dark),
      themeMode: appearance == 'light'
          ? ThemeMode.light
          : appearance == 'dark'
          ? ThemeMode.dark
          : ThemeMode.system,
      builder: (context, child) => Overlay.wrap(
        child: ValueListenableBuilder(
          valueListenable: liveActivity,
          builder: (context, notice, _) {
            final visible = MediaQuery.viewInsetsOf(context).bottom > 0
                ? null
                : notice;
            return Stack(
              fit: StackFit.expand,
              children: [
                child!,
                if (visible != null)
                  Positioned(left: 0, right: 0, bottom: 0, child: visible),
              ],
            );
          },
        ),
      ),
      home: HomePage(
        key: widget.driverKey,
        testIdentity: widget.driverKey != null,
        profile: widget.profile,
        language: language,
        appearance: appearance,
        changeSetting: _changeSetting,
        diagnosticsEnabled: diagnosticsEnabled,
        changeDiagnosticsEnabled: _changeDiagnosticsEnabled,
        showLiveActivity: (notice) => liveActivity.value = notice,
      ),
    );
  }
}
