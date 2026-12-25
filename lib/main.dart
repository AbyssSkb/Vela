import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:desktop_drop/desktop_drop.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart' show HitTestResult;
// Debug-only integration driver for exercising two running desktop instances.
// ignore: depend_on_referenced_packages
import 'package:flutter_driver/driver_extension.dart';
import 'package:flutter/services.dart';
import 'package:intl/intl.dart';
import 'package:path_provider/path_provider.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'dev_pair_test.dart';
import 'clipboard_content.dart';
import 'src/rust/api/node.dart';
import 'src/rust/api/folder.dart';
import 'src/rust/frb_generated.dart';
import 'l10n/generated/app_localizations.dart';
import 'peer_state.dart';
import 'app_runtime.dart';
import 'node_activity.dart';
import 'outbox.dart';
import 'outbox_page.dart';
import 'presence_controller.dart';
import 'content_kind.dart';
import 'transfer_failure.dart';
import 'received_storage.dart';
import 'incoming_offer_prompt.dart';
import 'incoming_requests.dart';
import 'received_content.dart';
import 'receive_journal.dart';
import 'send_session.dart';
import 'paired_devices.dart';
import 'pending_share.dart';
import 'prepared_transfer.dart';
import 'pairing_session.dart';
import 'peer_confirmation.dart';
import 'presence_probe.dart';
import 'notice.dart';
import 'transfer_rate.dart';
import 'transfer_history.dart';
import 'transfer_history_store.dart';
import 'background_settings.dart';
import 'diagnostic_journal.dart';
import 'diagnostics_page.dart';
import 'relay_settings.dart';
import 'device_graph.dart';
import 'home_responsive_layout.dart';
import 'home_device_widgets.dart';
import 'home_toolbar.dart';
import 'page_layout.dart';
import 'device_pair_dialog.dart';
import 'settings_page.dart';
import 'app_update.dart';
import 'app_update_tile.dart';
import 'desktop_platform.dart';

export 'home_responsive_layout.dart';
export 'presence_controller.dart' show PeerPresence;
export 'device_pair_dialog.dart' show isDeviceId, deviceIdFromQr;

part 'debug_driver.dart';

final _testHome = GlobalKey<_HomePageState>();
bool _driverMode = false;

Future<void> main(List<String> args) async {
  if (kDebugMode && args.contains('--driver-test')) {
    _registerDebugDriver();
  }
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
      (kDebugMode && _driverMode ? 'zh' : 'system');
  final appearance = settings.getString('appearance_$profile') ?? 'system';
  final diagnosticsEnabled = settings.getBool('diagnostics_enabled') ?? false;
  setDiagnosticsEnabled(enabled: diagnosticsEnabled);
  runApp(
    VelaApp(
      profile: profile,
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
    required this.initialLanguage,
    required this.initialAppearance,
    required this.initialDiagnosticsEnabled,
  });
  final String profile;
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
        key: _testHome,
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

class HomePage extends StatefulWidget {
  const HomePage({
    super.key,
    required this.profile,
    required this.language,
    required this.appearance,
    required this.changeSetting,
    required this.diagnosticsEnabled,
    required this.changeDiagnosticsEnabled,
    this.showLiveActivity,
  });
  final String profile;
  final String language;
  final String appearance;
  final Future<void> Function(String, String) changeSetting;
  final bool diagnosticsEnabled;
  final Future<void> Function(bool) changeDiagnosticsEnabled;
  final ValueChanged<Widget?>? showLiveActivity;
  @override
  State<HomePage> createState() => _HomePageState();
}

enum ContentProcessing { preparingFolder, restoringFolder, savingReceived }

class _DiagnosticEntry {
  _DiagnosticEntry(this.kind, this.monotonicMs, [this.peer, this.peerName])
    : time = DateTime.now();
  final DateTime time;
  final int monotonicMs;
  final String kind;
  final String? peer;
  final String? peerName;
}

class _HomePageState extends State<HomePage> with WidgetsBindingObserver {
  late final updates = AppUpdateController(
    prepareInstall: _prepareUpdateInstall,
  );
  static const storage = AppRuntime.secureStorage;
  static const receivedStorage = ReceivedStorage();
  static const clipboard = PlatformClipboard();
  static const clipboardChannel = PlatformClipboard.channel;
  static const shareChannel = MethodChannel('vela/share');
  static const backgroundChannel = MethodChannel('vela/background');
  ({bool enabled, bool manualAlerts, Map<Object?, Object?> status})?
  _backgroundAvailability;
  String? _dismissedBackgroundNotice;
  bool _openingIncomingAlerts = false;
  int _backgroundStatusRequest = 0;
  late final runtime = AppRuntime(
    profile: widget.profile,
    testIdentity: kDebugMode && _driverMode,
    recordDiagnostic: _recordDiagnostic,
    onStartupFailure: _showStartupFailure,
    onMembershipChanging: _invalidatePeerMembership,
    onStateChanged: _publishPeerState,
    onMembershipWriteFinished: presenceController.membershipWriteFinished,
  );
  VelaNode? get node => runtime.node;
  TransferJob? activeTransfer;
  FolderArchiveJob? folderJob;
  bool _folderOperation = false;
  bool get folderOperation => _folderOperation;
  set folderOperation(bool value) {
    _folderOperation = value;
    _workChanged();
  }

  SharedPreferences? prefs;
  PairedDevices? get pairedDevices => runtime.devices;
  PeerState get peerState => pairedDevices?.state ?? PeerState();
  Map<String, String> get peers => peerState.peers;
  Map<String, String> get peerTypes => peerState.types;
  Timer? startupRetry;
  bool legacyNoticePending = false;
  bool legacyNoticeShowing = false;
  Future<void>? startup;
  int startupFailures = 0;
  bool shuttingDown = false;
  bool closingForUpdate = false;
  AppUpdateState? lastUpdateState;
  bool _updatePromptPending = false;
  late final PresenceController presenceController = PresenceController(
    pairingActive: (id) => pairings.isActiveFor(id),
    canPersistInfo: () => !changingRelay,
    recordDiagnostic: _recordDiagnostic,
    removeUnpaired: _removeUnpaired,
  );
  Map<String, PeerPresence> get presence => presenceController.values;
  Set<String> get visiblePresenceChecks => presenceController.visibleChecks;
  bool get refreshingPresence => presenceController.probing;
  bool get checkingPeers => presenceController.checkingPeers;
  bool foreground = true;
  AppLifecycleState? presenceLifecycle = WidgetsBinding.instance.lifecycleState;
  bool presenceWindowHidden = false;
  int windowVisibilityRevision = 0;
  bool get presenceVisible =>
      isPresenceVisible(presenceLifecycle, windowHidden: presenceWindowHidden);
  final _nodeActivity = NodeActivity();
  final _outbox = OutboxController();
  int _pendingCount = 0;
  bool _sendingQueued = false;

  void _outboxChanged() {
    if (disposed || !mounted) return;
    if (_pendingCount == _outbox.pendingCount &&
        _sendingQueued == _outbox.sending) {
      return;
    }
    setState(() {
      _pendingCount = _outbox.pendingCount;
      _sendingQueued = _outbox.sending;
    });
    _workChanged();
  }

  IncomingRequests? _requests;
  bool _parking = false;
  bool? _reportedIdle;

  void _detachNode() {
    _requests = null;
    _nodeActivity.detach();
    _outbox.detach();
    presenceController.reset();
  }

  bool get _canPark =>
      node != null &&
      !_updateBusy &&
      !_confirmedShareActive &&
      pendingShare == null &&
      !updates.installing &&
      updates.state != AppUpdateState.downloading &&
      updates.state != AppUpdateState.checking;

  void _reportIdle() {
    if (!Platform.isAndroid || _parking) return;
    final idle = _canPark;
    if (idle == _reportedIdle) return;
    _reportedIdle = idle;
    unawaited(
      backgroundChannel.invokeMethod<void>('receiverIdle', idle).catchError((
        Object error,
      ) {
        _reportedIdle = null;
        debugPrint('Could not update receiver state: ${error.runtimeType}');
      }),
    );
  }

  Future<bool> _parkReceiver(bool keepReceiving) async {
    final requests = _requests;
    if (_parking || !_canPark || requests == null) return false;
    _parking = true;
    _reportedIdle = null;
    try {
      _detachNode();
      final drained = await requests.pause();
      await _outbox.drained;
      await _nodeActivity.drained;
      if (disposed || !identical(node, requests.source)) return false;
      if (!drained || !_canPark) {
        _requests = requests;
        requests.start();
        presenceController.attach(pairedDevices!);
        _outbox.attach(requests.source);
        presenceController.requestMonitoring(enabled: presenceVisible);
        return false;
      }
      await runtime.close(keepReceiving: keepReceiving);
      await diagnosticJournal.flush().catchError((Object e) {
        debugPrint('Could not flush the receiver log: ${e.runtimeType}');
      });
      return true;
    } catch (error) {
      debugPrint('Could not release receiver UI: ${error.runtimeType}');
      if (!disposed && mounted) {
        await runtime.close();
        unawaited(_startNode());
      }
      return false;
    } finally {
      _parking = false;
      _workChanged();
    }
  }

  bool _receiveSleeping = false;
  int _receivePolicyRevision = 0;

  void _visibilityChanged(bool wasVisible) {
    if (wasVisible != presenceVisible) {
      presenceController.requestMonitoring(enabled: presenceVisible);
    }
    _workChanged();
  }

  IncomingOfferPrompt? incomingPrompt;
  final Queue<_DiagnosticEntry> diagnosticEvents = Queue();
  late final diagnosticJournal = _createDiagnosticJournal(widget.profile);
  static DiagnosticJournal _createDiagnosticJournal(
    String profile,
  ) => DiagnosticJournal(
    directory: () async => Directory(
      '${(await getApplicationSupportDirectory()).path}/Vela/$profile/diagnostics',
    ),
  );
  DiagnosticOperation? _startupDiagnostic;
  final Set<String> selectedPeers = {};
  bool selectingPeers = false;
  String? deviceView;
  bool? automaticGraph;
  String deviceName = '设备';
  String systemDeviceName = '设备';
  String deviceType = 'other';
  String? error;
  bool _contentOperationActive = false;
  bool get contentOperationActive => _contentOperationActive;
  set contentOperationActive(bool active) {
    if (active == _contentOperationActive) return;
    _contentOperationActive = active;
    progressTimer?.cancel();
    progressTimer = active && !disposed
        ? Timer.periodic(const Duration(milliseconds: 300), _refreshProgress)
        : null;
    _workChanged();
  }

  bool _publishedLiveActivity = false;
  late final PairingSessions pairings = PairingSessions(
    currentDevices: () => mounted ? pairedDevices : null,
    localInfo: () => DeviceInfo(name: deviceName, deviceType: deviceType),
    onPairingStarted: (id) {
      presenceController.pairingStarted(id);
      _workChanged();
    },
  );
  String? activePairingPeer;
  bool _addDeviceDialogShowing = false;
  DialogRoute<void>? _deviceCodeRoute;
  MaterialPageRoute<void>? _settingsRoute;
  bool get outgoingPairingUiActive => activePairingPeer != null;
  bool get awaitingOfferDecision => incomingPrompt?.openedDialog ?? false;
  bool changingRelay = false;
  int incomingOffersPending = 0;
  int activeSendOperations = 0;
  String? activity;
  AppLocalizations get t => AppLocalizations.of(context)!;
  String? lastMessage;
  ScaffoldFeatureController<SnackBar, SnackBarClosedReason>? _messageNotice;
  ({String message, String content, bool sent})? _sendReceipt;
  Timer? _sendReceiptTimer;
  String? receivedPath;
  bool disposed = false;
  Timer? progressTimer;
  double? transferProgress;
  TransferRate? transferRate;
  Stopwatch? transferClock;
  bool cancelling = false;
  ContentProcessing? contentProcessing;
  bool get processingLocalContent => contentProcessing != null;
  String? get contentProcessingLabel => switch (contentProcessing) {
    ContentProcessing.preparingFolder => t.preparingFolder,
    ContentProcessing.restoringFolder => t.restoringFolder,
    ContentProcessing.savingReceived => t.savingFile,
    null => null,
  };
  String connectionRoute = '';
  bool hasTransferred = false;
  int transferredBytes = 0;
  int totalBytes = 0;
  int lastSystemTransferUpdate = 0;
  String? sendingTo;
  String? notificationContentName;
  String? notificationPeerType;
  String? notificationTransferId;
  PendingShare? pendingShare;
  PendingShare? _presentedShare;
  bool _sharePresentationScheduled = false;
  final _shareItemNames = Expando<Future<List<String>>>();
  Future<void> _shareReads = Future.value();
  bool _confirmedShareAvailable = Platform.isAndroid;
  bool _confirmedShareActive = false;
  final _cancelledConfirmedRequests = <String>{};
  String? _confirmedServiceRequest;
  TransferJob? _confirmedServiceJob;
  ({
    String name,
    Future<String>? resolvedName,
    bool backToText,
    Completer<String?> recipient,
  })?
  _homeSend;
  ({
    String peer,
    Object? revision,
    String message,
    bool uncertain,
    PreparedTransfer content,
    SendRetry retry,
  })?
  _failedSend;
  final _queuedLocalShares = Queue<PendingShare>();
  final _stagedShares = <PendingShare, PreparedTransfer>{};
  final _dropResources =
      <PendingShare, ({List<Uint8List> bookmarks, List<String> files})>{};
  final _dropTargets = <String, GlobalKey>{};
  Future<void> _dropReads = Future.value();
  int _dropsInProgress = 0;
  bool dropHover = false;
  late final historyStore = TransferHistoryStore(widget.profile);
  bool _receiveRecoveryScanned = false;

  bool _workScheduled = false;
  Completer<void>? _receiveCanStart;

  // Only actual transitions schedule work. Multiple mutations in one stack
  // frame (e.g. replacing a send with a retry prompt) are one transition.
  void _workChanged() {
    if (_workScheduled || disposed) return;
    _workScheduled = true;
    scheduleMicrotask(() {
      _workScheduled = false;
      if (!mounted || disposed) return;
      if (!contentOperationActive && !_confirmedShareActive) {
        _receiveCanStart?.complete();
        _receiveCanStart = null;
      }
      _reportIdle();
      if (_parking) return;
      if (!updates.installing) unawaited(updates.setBusy(_updateBusy));
      _maybePromptForUpdate();
      if (_confirmedShareAvailable && startup == null) {
        unawaited(_sendNextConfirmedShare());
      }
      final current = node;
      if (current != null && !shuttingDown) {
        _nodeActivity.update(
          current,
          background: !presenceVisible,
          sleeping:
              _receiveSleeping && canRestartNode && !_confirmedShareActive,
        );
      }
    });
  }

  bool get _updateBusy =>
      !canRestartNode ||
      startup != null ||
      folderOperation ||
      _dropsInProgress != 0 ||
      _failedSend != null ||
      shuttingDown;

  Future<void> _prepareUpdateInstall() async {
    if (_updateBusy) throw PlatformException(code: 'busy');
    closingForUpdate = true;
    shuttingDown = true;
    startupRetry?.cancel();
    _detachNode();
    try {
      await runtime.close();
    } catch (_) {
      closingForUpdate = false;
      shuttingDown = false;
      unawaited(_startNode());
      rethrow;
    }
  }

  void _updatesChanged() {
    if (!mounted) return;
    if (closingForUpdate && shuttingDown && !updates.installing) {
      closingForUpdate = false;
      shuttingDown = false;
      unawaited(_startNode());
    }
    if (updates.state != AppUpdateState.ready) {
      _updatePromptPending = false;
    } else if (lastUpdateState == AppUpdateState.downloading) {
      _updatePromptPending = true;
    }
    if (lastUpdateState == AppUpdateState.installing && !updates.installing) {
      _workChanged();
    }
    lastUpdateState = updates.state;
    _reportIdle();
    setState(() {});
    _maybePromptForUpdate();
  }

  bool get _canPromptForUpdate =>
      _updatePromptPending &&
      foreground &&
      !presenceWindowHidden &&
      updates.canInstall &&
      !_updateBusy;

  void _maybePromptForUpdate() {
    if (!_canPromptForUpdate) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_canPromptForUpdate) return;
      _updatePromptPending = false;
      unawaited(confirmAppUpdate(context, updates, isBusy: () => _updateBusy));
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (defaultTargetPlatform == TargetPlatform.macOS) {
      _updateDesktopStatus('setMenuLanguage', t.localeName);
      _publishMacMenuDevices();
    } else if (defaultTargetPlatform == TargetPlatform.windows ||
        defaultTargetPlatform == TargetPlatform.linux) {
      _updateDesktopStatus('setTrayLabels', {
        'open': t.trayOpen,
        'quit': t.trayQuit,
        'transferring': t.notificationTransferring,
        'completed': t.notificationCompleted,
        'incoming': t.incomingShort,
      });
    }
  }

  @override
  void initState() {
    super.initState();
    updates.addListener(_updatesChanged);
    if (Platform.isAndroid && presenceLifecycle != AppLifecycleState.resumed) {
      foreground = false;
      presenceLifecycle ??= AppLifecycleState.detached;
    } else {
      unawaited(updates.start());
    }
    presenceController.addListener(_presenceChanged);
    _outbox.addListener(_outboxChanged);
    WidgetsBinding.instance.addObserver(this);
    if (Platform.isAndroid ||
        Platform.isMacOS ||
        DesktopPlatform.isWindowsOrLinux) {
      backgroundChannel.setMethodCallHandler((call) async {
        if (Platform.isAndroid && call.method == 'parkReceiver') {
          return _parkReceiver(call.arguments == true);
        }
        if (Platform.isAndroid && call.method == 'resumeReceiver') {
          if (node == null) await _startNode();
          return null;
        }
        if (call.method == 'openSettings') {
          unawaited(_showSettings());
          return null;
        }
        if (call.method == 'openAddDevice') {
          unawaited(_addDevice());
          return null;
        }
        if (call.method == 'receivePolicyChanged' && Platform.isAndroid) {
          _receivePolicyRevision++;
          _receiveSleeping = call.arguments == true;
          _workChanged();
          return null;
        }
        if (call.method == 'backgroundPreferenceChanged' &&
            Platform.isAndroid) {
          final preferences = await SharedPreferences.getInstance();
          await preferences.reload();
          await _backgroundPresenceChanged();
          await _refreshBackgroundAvailability();
          return null;
        }
        if (call.method == 'shutdown' && DesktopPlatform.isDesktop) {
          final shutdownDiagnostic = _beginDiagnosticOperation(
            'shutdownStarted',
          );
          shuttingDown = true;
          try {
            startupRetry?.cancel();
            activeTransfer?.cancel();
            await folderJob?.cancel();
            if (_failedSend case final failed?
                when !Platform.isMacOS || failed.content.share?.stage == null) {
              if (failed.retry.take() case final session?) {
                await _releaseSendSession(session);
              }
            }
            try {
              if (Platform.isMacOS) {
                await backgroundChannel.invokeMethod<void>(
                  'setMacBackground',
                  false,
                );
              }
            } catch (e) {
              debugPrint(
                'Could not stop background receiving: ${e.runtimeType}',
              );
            }
            _detachNode();
            await runtime.close();
            _recordDiagnosticEvent(
              'shutdownComplete',
              operation: shutdownDiagnostic,
            );
            if (shutdownDiagnostic != null) {
              await diagnosticJournal.flush().timeout(
                const Duration(milliseconds: 500),
                onTimeout: () {},
              );
            }
            return null;
          } catch (_) {
            _recordDiagnosticEvent(
              'shutdownFailed',
              operation: shutdownDiagnostic,
            );
            shuttingDown = false;
            if (mounted && node == null) unawaited(_startNode());
            rethrow;
          }
        }
        if (call.method == 'networkChanged' || call.method == 'systemWake') {
          final resumed = call.method == 'systemWake';
          try {
            _recordDiagnostic(resumed ? 'systemWake' : 'networkChanged');
          } catch (_) {
            debugPrint('Network event: diagnostics unavailable');
          }
          if (node == null && startupRetry?.isActive == true) {
            startupRetry?.cancel();
            unawaited(_retryStartup());
          }
          await presenceController.handleNetworkEvent(
            resumed
                ? PresenceNetworkEvent.systemWake
                : PresenceNetworkEvent.configurationChanged,
          );
        }
        if (call.method == 'offerDecision') {
          return incomingPrompt?.notificationDecision(call.arguments) ?? false;
        }
        if (call.method == 'cancelTransfer' &&
            Platform.isAndroid &&
            call.arguments == notificationTransferId &&
            contentOperationActive &&
            !cancelling) {
          _cancelTransfer();
        }
        if (call.method == 'hidden') {
          windowVisibilityRevision++;
          final wasVisible = presenceVisible;
          foreground = false;
          presenceWindowHidden = true;
          incomingPrompt?.becameHidden();
          _visibilityChanged(wasVisible);
        }
        if (call.method == 'visible') {
          unawaited(_refreshBackgroundAvailability());
          windowVisibilityRevision++;
          final wasVisible = presenceVisible;
          final wasHidden = !wasVisible;
          presenceWindowHidden = false;
          foreground = true;
          unawaited(_showLegacyPairingNotice());
          _visibilityChanged(wasVisible);
          incomingPrompt?.becameVisible();
          if (shouldRefreshForVisibility(
            visible: presenceVisible,
            becameVisible: wasHidden,
            refreshing: refreshingPresence,
          )) {
            unawaited(
              (wasHidden
                  ? presenceController.requestPeerProbes()
                  : presenceController.readCurrentSnapshot()),
            );
          }
        }
        return null;
      });
    }
    if (Platform.isAndroid || Platform.isMacOS) {
      shareChannel.setMethodCallHandler((call) async {
        if (call.method == 'available') {
          if (Platform.isAndroid) await _showPendingReceipt();
          await _takePendingShare();
        } else if (call.method == 'confirmedAvailable') {
          _confirmedShareAvailable = true;
          // Explicit sharing can retry startup even with background receiving off.
          // If startup fails again the native service is notified by nodeFailed.
          if (node == null &&
              error != null &&
              !changingRelay &&
              !updates.installing) {
            await _retryFromUI();
          }
          unawaited(_sendNextConfirmedShare());
        } else if (call.method == 'confirmedCancelled') {
          if (_confirmedShareActive && call.arguments is List) {
            _cancelledConfirmedRequests.addAll(
              (call.arguments as List).whereType<String>(),
            );
            if (_cancelledConfirmedRequests.contains(
                  _confirmedServiceRequest,
                ) &&
                _confirmedServiceJob != null &&
                identical(activeTransfer, _confirmedServiceJob)) {
              if (mounted) setState(() => cancelling = true);
              _confirmedServiceJob!.cancel();
            }
          }
        } else if (call.method == 'sendMenuFiles' && Platform.isMacOS) {
          await _sendMenuFiles(call.arguments);
        }
      });
      if (Platform.isAndroid) unawaited(_showPendingReceipt());
      unawaited(_takePendingShare());
    }
    if (DesktopPlatform.isDesktop) unawaited(_syncInitialWindowVisibility());
    if (Platform.isMacOS) {
      unawaited(
        _restoreMacKeepAwake()
            .catchError((Object e) {
              debugPrint(
                'Could not restore background receiving: ${e.runtimeType}',
              );
            })
            .whenComplete(_refreshBackgroundAvailability),
      );
    }
    _startNode();
  }

  void _refreshProgress(Timer _) {
    final job = activeTransfer;
    if (!mounted ||
        !contentOperationActive ||
        (job == null && !processingLocalContent)) {
      return;
    }
    final p = job?.progress();
    final routeChanged = p != null && p.path != connectionRoute;
    final done = p?.done.toInt() ?? 0;
    final total = p?.total.toInt() ?? 0;
    final value = processingLocalContent || total == 0
        ? null
        : (done / total).clamp(0.0, 1.0);
    final started = !processingLocalContent && done > 0 && !hasTransferred;
    final rateBytes = transferRateBytes(
      sending: sendingTo != null,
      transferred: done,
      udpBytesSent: p?.udpBytesSent.toInt() ?? 0,
    );
    if (started) {
      transferRate = TransferRate(initialBytes: rateBytes);
      transferClock = Stopwatch()..start();
    }
    final updatedRate =
        !started &&
        (transferRate?.update(
              rateBytes,
              transferClock?.elapsedMilliseconds ?? 0,
            ) ??
            false);
    if (!processingLocalContent &&
        (value != transferProgress || updatedRate || started || routeChanged)) {
      setState(() {
        if (routeChanged) connectionRoute = p.path;
        transferProgress = value;
        transferredBytes = done;
        totalBytes = total;
        if (started) hasTransferred = true;
        if (sendingTo case final target?) {
          activity = hasTransferred
              ? t.sendingTo(target)
              : connectionRoute.isNotEmpty
              ? t.waitingForRecipient(target)
              : t.connectingTo(target);
        }
      });
    }
    final now = DateTime.now().millisecondsSinceEpoch;
    if (Platform.isAndroid && now - lastSystemTransferUpdate >= 1000) {
      lastSystemTransferUpdate = now;
      final status = cancelling
          ? t.cancelling
          : hasTransferred ||
                contentProcessing == ContentProcessing.savingReceived
          ? t.notificationTransferring
          : processingLocalContent
          ? contentProcessingLabel!
          : t.connectingShort;
      unawaited(
        backgroundChannel
            .invokeMethod<void>('transfer', {
              'title': status,
              'sourceType': sendingTo != null
                  ? deviceType
                  : notificationPeerType,
              'destinationType': sendingTo != null
                  ? notificationPeerType
                  : deviceType,
              'shortText': status == t.notificationTransferring
                  ? t.notificationTransferringShort
                  : status,
              'id': notificationTransferId,
              'cancel': t.cancel,
              'cancelling': cancelling,
              'progress':
                  !processingLocalContent && hasTransferred && value != null
                  ? (value * 100).floor()
                  : null,
            })
            .catchError((Object e) {
              debugPrint(
                'Could not update transfer notification: ${e.runtimeType}',
              );
            }),
      );
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final wasVisible = presenceVisible;
    presenceLifecycle = state;
    if (foreground != (state == AppLifecycleState.resumed)) {
      windowVisibilityRevision++;
    }
    foreground = state == AppLifecycleState.resumed;
    _visibilityChanged(wasVisible);
    if (foreground) {
      if (Platform.isAndroid) unawaited(updates.start());
      if (pairedDevices != null) unawaited(_publishShareTargets());
      unawaited(_refreshBackgroundAvailability());
      unawaited(_showLegacyPairingNotice());
      incomingPrompt?.becameVisible();
      final ownsOfferNotification =
          Platform.isAndroid && incomingPrompt != null;
      if (!ownsOfferNotification &&
          (Platform.isAndroid ||
              Platform.isMacOS ||
              DesktopPlatform.isWindowsOrLinux)) {
        unawaited(
          backgroundChannel
              .invokeMethod<void>('clearOffer')
              .catchError((Object _) {}),
        );
      }
    } else {
      incomingPrompt?.becameHidden();
    }
    if ((!wasVisible || foreground) &&
        shouldRefreshForVisibility(
          visible: presenceVisible,
          becameVisible: !wasVisible,
          refreshing: refreshingPresence,
        )) {
      unawaited(
        (!wasVisible
            ? presenceController.requestPeerProbes()
            : presenceController.readCurrentSnapshot()),
      );
    }
  }

  TransferJob _beginTransfer({
    String? target,
    String? contentName,
    String? peerType,
  }) {
    if (shuttingDown || updates.installing) throw StateError(t.transferBusy);
    ScaffoldMessenger.of(context).clearSnackBars();
    _clearSendReceipt();
    final job = node!.newTransferJob();
    activeTransfer = job;
    _setTransferring(true);
    _resetTransferPresentation(target, contentName, peerType);
    contentProcessing = null;
    transferRate = TransferRate();
    transferClock = Stopwatch()..start();
    return job;
  }

  void _resetTransferPresentation(
    String? target,
    String? contentName,
    String? peerType,
  ) {
    cancelling = false;
    connectionRoute = '';
    hasTransferred = false;
    sendingTo = target;
    notificationContentName = contentName;
    notificationPeerType = peerType;
    notificationTransferId = DateTime.now().microsecondsSinceEpoch.toString();
    transferProgress = null;
    transferredBytes = 0;
    totalBytes = 0;
    transferRate = null;
    transferClock = null;
    lastSystemTransferUpdate = 0;
  }

  void _setNodeStatus(String status) =>
      _updateDesktopStatus('setNodeStatus', status);

  void _setTransferring(bool transferring) =>
      _updateDesktopStatus('setTransferring', transferring);

  void _updateDesktopStatus(String method, Object value) {
    if (!DesktopPlatform.isDesktop) return;
    unawaited(
      backgroundChannel.invokeMethod<void>(method, value).catchError((
        Object e,
      ) {
        debugPrint('Could not update menu status: ${e.runtimeType}');
      }),
    );
  }

  void _cancelTransfer() {
    setState(() => cancelling = true);
    final archive = folderJob;
    if (folderOperation) {
      if (archive != null) unawaited(archive.cancel());
      if (Platform.isAndroid) {
        unawaited(
          const MethodChannel('vela/files')
              .invokeMethod<void>('cancelFolder')
              .catchError((Object _) {}),
        );
      }
      return;
    }
    activeTransfer?.cancel();
    if (Platform.isAndroid) {
      unawaited(receivedStorage.cancelSave().catchError((Object _) {}));
    }
  }

  void _finishSystemTransfer(
    String? message, {
    String? path,
    String? name,
    String? url,
    String? previewTextPath,
    String? batchId,
    String? openLabel,
    bool completed = false,
  }) {
    final id = notificationTransferId;
    notificationTransferId = null;
    if (!Platform.isAndroid || !mounted) return;
    unawaited(
      backgroundChannel
          .invokeMethod<void>(
            message != null ? 'finishTransfer' : 'clearTransfer',
            {
              'id': id,
              'text': message,
              'path': path,
              'name': name,
              'url': url,
              'previewTextPath': previewTextPath,
              'batchId': batchId,
              'open': openLabel ?? t.open,
              'completed': completed,
              'title': completed ? t.notificationCompleted : null,
              'shortText': completed ? t.notificationCompletedShort : null,
            },
          )
          .catchError((Object e) {
            debugPrint(
              'Could not finish transfer notification: ${e.runtimeType}',
            );
          }),
    );
  }

  Future<void> _releaseDrop(
    List<Uint8List> bookmarks,
    List<String> files,
  ) async {
    for (final bookmark in bookmarks) {
      try {
        await DesktopDrop.instance.stopAccessingSecurityScopedResource(
          bookmark: bookmark,
        );
      } catch (e) {
        _recordDiagnosticEvent('cleanupFailed', failure: _transferFailure(e));
        debugPrint('Could not release dropped file: ${e.runtimeType}');
      }
    }
    for (final path in files) {
      try {
        await File(path).delete();
      } catch (e) {
        _recordDiagnosticEvent('cleanupFailed', failure: _transferFailure(e));
        debugPrint('Could not remove temporary dropped file: ${e.runtimeType}');
      }
    }
  }

  String? _dropRecipient(Offset position) {
    if (selectingPeers || ModalRoute.of(context)?.isCurrent != true) {
      return null;
    }
    final hit = HitTestResult();
    WidgetsBinding.instance.hitTestInView(
      hit,
      position,
      View.of(context).viewId,
    );
    final targets = hit.path.map((entry) => entry.target).toSet();
    for (final id in peers.keys) {
      if (targets.contains(
        _dropTargets[id]?.currentContext?.findRenderObject(),
      )) {
        return id;
      }
    }
    return null;
  }

  Future<void> _receiveDrop(DropDoneDetails details) {
    if (!mounted || shuttingDown || updates.installing) return Future.value();
    final recipient = _dropRecipient(details.globalPosition);
    setState(() => dropHover = false);
    _dropsInProgress++;
    _workChanged();
    return _dropReads = _dropReads.then((_) async {
      try {
        await _queueDrop(details.files, recipient);
      } finally {
        _dropsInProgress--;
        _workChanged();
      }
    });
  }

  Future<void> _sendMenuFiles(Object? arguments) async {
    if (arguments is! Map ||
        (arguments['peer'] != null && arguments['peer'] is! String) ||
        arguments['files'] is! List) {
      throw PlatformException(code: 'files', message: t.fileUnavailable);
    }
    final recipient = arguments['peer'] as String?;
    if (recipient != null && !peers.containsKey(recipient)) {
      throw PlatformException(code: 'peer', message: t.sendDeviceChanged);
    }
    if (!mounted ||
        !_canResumeSend ||
        activeSendOperations != 0 ||
        incomingOffersPending != 0 ||
        _dropsInProgress != 0) {
      throw PlatformException(code: 'busy', message: t.transferBusy);
    }
    final items = <DropItemFile>[];
    for (final file in arguments['files'] as List) {
      if (file is! Map || file['path'] is! String) {
        throw PlatformException(code: 'files', message: t.fileUnavailable);
      }
      items.add(
        DropItemFile(
          file['path'] as String,
          extraAppleBookmark: file['bookmark'] as Uint8List?,
        ),
      );
    }
    _dropsInProgress++;
    _workChanged();
    try {
      final error = await _queueDrop(
        items,
        recipient,
        confirmed: recipient != null,
      );
      if (error != null) throw PlatformException(code: 'send', message: error);
    } finally {
      _dropsInProgress--;
      _workChanged();
    }
  }

  Future<String?> _queueDrop(
    List<DropItem> items,
    String? recipient, {
    bool confirmed = false,
  }) async {
    if (items.isEmpty) return confirmed ? t.fileUnavailable : null;
    final revision = confirmed
        ? pairedDevices?.pairingRevisionFor(recipient!)
        : null;
    final files = [
      for (final item in items)
        if (item.fromPromise) item.path,
    ];
    final bookmarks = <Uint8List>[];
    try {
      if (!mounted || shuttingDown || updates.installing) {
        await _releaseDrop(bookmarks, files);
        return null;
      }
      if (items.length > 100 || items.any((item) => item is! DropItemFile)) {
        final error = items.length > 100 ? t.tooManyFiles : t.dropFilesOnly;
        await _releaseDrop(bookmarks, files);
        if (confirmed) return error;
        _message(error, kind: NoticeKind.error);
        return null;
      }
      for (final item in items) {
        final bookmark = item.extraAppleBookmark;
        if (bookmark != null && bookmark.isNotEmpty) {
          if (await DesktopDrop.instance.startAccessingSecurityScopedResource(
            bookmark: bookmark,
          )) {
            bookmarks.add(bookmark);
          }
        }
        if (!await File(item.path).exists()) {
          throw StateError('Dropped file unavailable');
        }
      }
      if (!mounted || shuttingDown || updates.installing) {
        await _releaseDrop(bookmarks, files);
        return null;
      }
      if (confirmed && !_canSendTo(recipient!, revision)) {
        await _releaseDrop(bookmarks, files);
        return t.sendDeviceChanged;
      }
      final share = PendingShare(
        paths: items.map((item) => item.path).toList(),
        drop: true,
        preferredPeer: recipient,
      );
      _dropResources[share] = (bookmarks: bookmarks, files: files);
      if (confirmed) {
        final content = await _prepareShare(share);
        final session = _createSendSession(content);
        String? error;
        await _send(
          recipient!,
          _sendDeviceName(recipient),
          session,
          confirmedShare: true,
          onFailure: (message) => error = message,
        );
        if (!identical(_failedSend?.content, content)) {
          await _releaseSendSession(session);
        }
        return error;
      }
      _queuedLocalShares.addLast(share);
      await _takePendingShare();
    } catch (e) {
      debugPrint('Could not receive dropped files: ${e.runtimeType}');
      await _releaseDrop(bookmarks, files);
      if (confirmed) return mounted ? t.fileUnavailable : null;
      if (mounted) _message(t.fileUnavailable, kind: NoticeKind.error);
    }
    return null;
  }

  Future<void> _showPendingReceipt() async {
    try {
      final batchId = await shareChannel.invokeMethod<String>(
        'takeReceivedBatch',
      );
      final path = batchId == null
          ? await shareChannel.invokeMethod<String>('takeTextPreview')
          : null;
      if (!mounted || (batchId == null && path == null)) return;
      final preferences = await SharedPreferences.getInstance();
      if (!mounted) return;
      historyStore.load(preferences);
      final text = path == null ? null : await File(path).readAsString();
      final record = path == null
          ? null
          : historyStore.records.value
                .where(
                  (item) =>
                      item.received &&
                      item.kind.isText &&
                      item.fileReference == path,
                )
                .firstOrNull;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        if (batchId != null) {
          _showHistory(batchId: batchId);
        } else if (text != null) {
          unawaited(
            _showTextContent(text, kind: record?.kind, sender: record?.peer),
          );
        }
      });
      WidgetsBinding.instance.ensureVisualUpdate();
    } catch (e) {
      debugPrint('Could not view received content: ${e.runtimeType}');
      if (mounted) _message(t.historyMissing, kind: NoticeKind.error);
    }
  }

  Future<void> _takePendingShare() => _shareReads = _shareReads.then((_) async {
    if (!mounted || disposed || shuttingDown || pendingShare != null) return;
    Map<String, dynamic>? payload;
    try {
      if (_queuedLocalShares.isNotEmpty) {
        setState(() => pendingShare = _queuedLocalShares.removeFirst());
      } else if (Platform.isAndroid || Platform.isMacOS) {
        payload = await shareChannel.invokeMapMethod<String, dynamic>('take');
        if (mounted && payload != null) {
          final share = PendingShare.fromMap(payload);
          setState(() => pendingShare = share);
        }
      }
    } catch (e) {
      debugPrint('Could not read shared content: ${e.runtimeType}');
      if (mounted && payload != null) {
        _message(t.readSharedFailed, kind: NoticeKind.error);
      }
    }
  });

  Future<void> _sendNextConfirmedShare() async {
    if (!mounted ||
        !_confirmedShareAvailable ||
        _confirmedShareActive ||
        !_canResumeSend ||
        activeSendOperations != 0 ||
        incomingOffersPending != 0) {
      return;
    }
    _confirmedShareAvailable = false;
    _confirmedShareActive = true;
    try {
      await _duringSendSelection(() async {
        String? request;
        try {
          final payload = await shareChannel.invokeMapMethod<String, dynamic>(
            'takeConfirmed',
          );
          if (payload == null) return;
          _confirmedShareAvailable = true;
          request = payload['serviceRequest'] as String?;
          _confirmedServiceRequest = request;
          if (mounted && !_cancelledConfirmedRequests.contains(request)) {
            await _sendConfirmedShare(PendingShare.fromMap(payload), request);
          }
        } catch (e) {
          debugPrint(
            'Could not send content from another app: ${e.runtimeType}',
          );
          if (mounted) {
            final cancelled = _cancelledConfirmedRequests.contains(request);
            final message = cancelled
                ? t.transferCancelled
                : sendErrorMessage(
                    e,
                    transferStarted: false,
                    clipboard: false,
                    shared: true,
                    translations: t,
                  );
            _finishSystemTransfer(message);
            _message(
              message,
              kind: cancelled ? NoticeKind.info : NoticeKind.error,
            );
          }
        } finally {
          if (request != null) {
            try {
              await shareChannel.invokeMethod<void>(
                'completeConfirmed',
                request,
              );
            } catch (e) {
              debugPrint(
                'Could not finish external transfer service: ${e.runtimeType}',
              );
            }
          }
        }
      });
    } finally {
      _confirmedShareActive = false;
      _workChanged();
      _confirmedServiceRequest = null;
      _confirmedServiceJob = null;
      _cancelledConfirmedRequests.clear();
    }
  }

  Future<void> _sendConfirmedShare(PendingShare share, String? request) async {
    final recipient = share.preferredPeer;
    if (recipient == null) throw const FormatException('Missing share device');
    final revision = pairedDevices?.pairingRevisionFor(recipient);
    final prepared = await _prepareShare(
      share,
      isCancelled: () => _cancelledConfirmedRequests.contains(request),
    );
    if (!mounted || _cancelledConfirmedRequests.contains(request)) {
      await _cleanupPrepared(prepared);
      if (mounted) _message(t.transferCancelled);
      return;
    }
    if (!_canSendTo(recipient, revision)) {
      final draft = share.hasFiles
          ? PendingShare(paths: prepared.paths, preferredPeer: recipient)
          : share;
      if (share.hasFiles) {
        _stagedShares[draft] = prepared;
      } else {
        await _cleanupPrepared(prepared);
      }
      _queuedLocalShares.addLast(draft);
      await _takePendingShare();
      if (mounted) _finishSystemTransfer(t.originalSendDeviceUnavailable);
      return;
    }
    await _send(
      recipient,
      _sendDeviceName(recipient),
      _createSendSession(prepared),
      confirmedShare: true,
      serviceRequest: request,
    );
  }

  bool get _canPresentShare =>
      !_sendUnavailable &&
      activeSendOperations == 0 &&
      !selectingPeers &&
      incomingOffersPending == 0 &&
      !awaitingOfferDecision &&
      ModalRoute.of(context)?.isCurrent == true;

  void _scheduleSharePresentation(PendingShare share) {
    if (_sharePresentationScheduled ||
        identical(share, _presentedShare) ||
        peers.length < 2 ||
        share.quickSendRecipient(peers.keys) != null ||
        !_canPresentShare) {
      return;
    }
    _sharePresentationScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _sharePresentationScheduled = false;
      if (!mounted || !identical(share, pendingShare) || !_canPresentShare) {
        return;
      }
      _presentedShare = share;
      unawaited(_chooseAndSendShare(share));
    });
  }

  Future<void> _startNode() {
    if (!mounted || shuttingDown) return Future.value();
    if (startup != null) return startup!;
    startupRetry?.cancel();
    final attempt = _startNodeAttempt();
    startup = attempt;
    _workChanged();
    return attempt.whenComplete(() {
      if (identical(startup, attempt)) startup = null;
      _workChanged();
    });
  }

  Future<bool> _backgroundReceivingEnabled() async {
    final setting = BackgroundReceiving.current;
    if (setting == null) return false;
    return setting.enabled(
      await SharedPreferences.getInstance(),
      widget.profile,
    );
  }

  Future<void> _syncInitialWindowVisibility() async {
    final revision = windowVisibilityRevision;
    try {
      final windowShown = await backgroundChannel.invokeMethod<bool>(
        'getWindowVisible',
      );
      if (!mounted ||
          windowVisibilityRevision != revision ||
          windowShown != false) {
        return;
      }
      final wasVisible = presenceVisible;
      foreground = false;
      presenceWindowHidden = true;
      _visibilityChanged(wasVisible);
    } catch (e) {
      debugPrint('Could not read window visibility: ${e.runtimeType}');
    }
  }

  Future<void> _restoreMacKeepAwake() async {
    final enabled = await _backgroundReceivingEnabled();
    if (!mounted || shuttingDown) return;
    await BackgroundReceiving.macKeepAwake.setEnabled(enabled);
  }

  Future<void> _retryStartup() async {
    if (!mounted || shuttingDown || node != null) return;
    try {
      if (!await _backgroundReceivingEnabled() ||
          !mounted ||
          shuttingDown ||
          node != null) {
        return;
      }
      if (changingRelay) {
        _scheduleStartupRetry();
        return;
      }
      await _startNode();
    } catch (e) {
      debugPrint('Could not retry initialization: ${e.runtimeType}');
    }
  }

  void _scheduleStartupRetry() {
    if (!mounted ||
        shuttingDown ||
        node != null ||
        startupRetry?.isActive == true) {
      return;
    }
    final seconds = 1 << (startupFailures.clamp(1, 6) - 1);
    startupRetry = Timer(Duration(seconds: seconds), () {
      unawaited(_retryStartup());
    });
  }

  Future<void> _retryFromUI() async {
    if (!mounted || shuttingDown || node != null) return;
    if (error != null) setState(() => error = null);
    final pending = startup;
    if (pending != null) {
      await pending;
      if (identical(startup, pending)) startup = null;
    }
    if (mounted && !shuttingDown && node == null) await _startNode();
  }

  Future<void> _startNodeAttempt() async {
    _setNodeStatus('starting');
    if (Platform.isAndroid) {
      unawaited(
        backgroundChannel
            .invokeMethod<void>('nodeStarting')
            .catchError((Object _) {}),
      );
    }
    _startupDiagnostic = _beginDiagnosticOperation('starting');
    try {
      final ready = await runtime.start();
      if (ready == null ||
          !mounted ||
          shuttingDown ||
          !identical(node, ready.node))
        return;
      final n = ready.node;
      final p = ready.preferences;
      historyStore.load(p);
      if (!_receiveRecoveryScanned) {
        _recordDiagnosticEvent(
          'recoveryStarted',
          operation: _startupDiagnostic,
        );
        try {
          final recovery = await recoverReceivedContent(
            profile: widget.profile,
            history: historyStore,
            storage: receivedStorage,
            onCleanupFailed: () => _recordDiagnosticEvent(
              'receiveCleanupFailed',
              operation: _startupDiagnostic,
            ),
          );
          _receiveRecoveryScanned = true;
          _recordDiagnosticEvent(
            recovery.failed ? 'recoveryFailed' : 'recoveryComplete',
            operation: _startupDiagnostic,
            count: recovery.recovered,
          );
          if (recovery.savedPrivately) {
            _recordDiagnosticEvent(
              'recoveryPrivate',
              operation: _startupDiagnostic,
            );
          }
          if (mounted && (recovery.recovered > 0 || recovery.failed)) {
            final message = recovery.failed
                ? t.historySaveFailed
                : recovery.savedPrivately
                ? t.savedPrivately
                : t.savedFile;
            _message(
              message,
              kind: recovery.failed ? NoticeKind.error : NoticeKind.info,
              actionLabel: t.viewHistory,
              onAction: () => _showHistory(),
            );
          }
        } catch (error) {
          _recordDiagnosticEvent(
            'recoveryFailed',
            operation: _startupDiagnostic,
            failure: _transferFailure(error),
          );
          debugPrint('Could not scan receive recovery: ${error.runtimeType}');
          if (mounted) _message(t.historySaveFailed, kind: NoticeKind.error);
        }
        if (!mounted || shuttingDown || !identical(node, n)) return;
      }
      final storedView = p.getString('device_view_${widget.profile}');
      _recordDiagnostic('startup_complete_begin');
      setState(() {
        error = null;
        prefs = p;
        deviceName = ready.deviceName;
        systemDeviceName = ready.systemDeviceName;
        deviceType = ready.deviceType;
        deviceView = storedView == 'graph' || storedView == 'list'
            ? storedView
            : null;
      });
      presenceController.attach(pairedDevices!);
      _outbox.attach(n);
      _recordDiagnostic('startup_complete_done');
      _recordDiagnostic('ready');
      startupFailures = 0;
      _setNodeStatus('ready');
      if (Platform.isAndroid) {
        unawaited(_publishShareTargets());
        unawaited(
          backgroundChannel
              .invokeMethod<void>('nodeReady', {'message': t.backgroundReady})
              .catchError((Object _) {})
              .whenComplete(_refreshBackgroundAvailability),
        );
      } else {
        unawaited(_refreshBackgroundAvailability());
      }
      if (ready.legacyStateDetected &&
          !(p.getBool('legacy_pairing_notice_${widget.profile}') ?? false)) {
        legacyNoticePending = true;
        WidgetsBinding.instance.addPostFrameCallback(
          (_) => unawaited(_showLegacyPairingNotice()),
        );
      }
      if (Platform.isAndroid) {
        unawaited(
          backgroundChannel
              .invokeMethod<void>('clearTransfer')
              .catchError((Object _) {}),
        );
        unawaited(
          backgroundChannel
              .invokeMethod<void>('clearOffer')
              .catchError((Object _) {}),
        );
        if (BackgroundReceiving.androidService.enabled(p, widget.profile)) {
          unawaited(
            backgroundChannel
                .invokeMethod<bool>('resume', {'message': t.backgroundReady})
                .catchError((Object e) {
                  debugPrint(
                    'Could not resume background receiving: ${e.runtimeType}',
                  );
                  return false;
                })
                .whenComplete(_refreshBackgroundAvailability),
          );
        }
      }
      _requests = IncomingRequests(
        source: n,
        current: () => !disposed && identical(node, n),
        canReceive: _canReceiveRequest,
        onPair: _handlePair,
        onTransfer: _receiveOffer,
        onPending: (delta) {
          incomingOffersPending += delta;
          _workChanged();
        },
        onFailure: _listenerFailed,
      )..start();
      presenceController.requestMonitoring(enabled: presenceVisible);
      unawaited(presenceController.requestPeerProbes());
    } catch (e) {
      if (mounted && error != e.toString()) _showStartupFailure(e);
      if (runtime.startupCleanupComplete &&
          mounted &&
          !shuttingDown &&
          node == null) {
        startupFailures++;
        try {
          if (await _backgroundReceivingEnabled()) _scheduleStartupRetry();
        } catch (e) {
          debugPrint('Could not check background receiving: ${e.runtimeType}');
        }
      }
    }
  }

  void _showStartupFailure(Object error) {
    _recordDiagnosticEvent(
      'startupFailed',
      operation: _startupDiagnostic,
      failure: _transferFailure(error),
    );
    debugPrint('Device initialization failed: ${error.runtimeType}');
    _setNodeStatus('failed');
    if (Platform.isAndroid) {
      unawaited(
        backgroundChannel
            .invokeMethod<void>('nodeFailed')
            .catchError((Object _) {}),
      );
    }
    if (mounted) setState(() => this.error = error.toString());
  }

  void _presenceChanged() {
    if (!mounted) return;
    setState(() {});
    _publishMacMenuDevices();
  }

  void _publishMacMenuDevices() {
    if (!Platform.isMacOS) return;
    _updateDesktopStatus('setMenuDevices', [
      for (final id in peers.keys) _macMenuDevice(id),
    ]);
  }

  Map<String, String> _macMenuDevice(String id) {
    final (:value, :label, checking: _) = _visiblePresence(id);
    return {
      'id': id,
      'name': _sendDeviceName(id),
      'presence': value?.name ?? 'unknown',
      'label': label,
    };
  }

  Future<void> _showLegacyPairingNotice() async {
    if (!legacyNoticePending ||
        legacyNoticeShowing ||
        !mounted ||
        !foreground ||
        prefs == null) {
      return;
    }
    legacyNoticeShowing = true;
    try {
      await Navigator.of(context, rootNavigator: true).push(
        bottomNoticeRoute<void>(
          context,
          builder: (context) => NoticePrompt(
            title: t.legacyPairingsNotice,
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context),
                child: Text(t.close),
              ),
            ],
          ),
        ),
      );
      if (mounted) {
        await prefs!.setBool('legacy_pairing_notice_${widget.profile}', true);
        legacyNoticePending = false;
      }
    } finally {
      legacyNoticeShowing = false;
    }
  }

  Future<void> _handlePair(
    VelaNode source,
    IncomingRequest offer,
    IncomingRequestInfo info,
  ) async {
    final devices = pairedDevices;
    if (devices == null ||
        !mounted ||
        !identical(devices.node, source) ||
        shuttingDown ||
        updates.installing) {
      await offer.decline();
      return;
    }
    final id = info.sender;
    final device = info.pairing!;
    final deviceCodeRoute = _deviceCodeRoute;
    try {
      final added = await pairings.receive(
        devices,
        offer,
        id,
        device,
        confirm: (closed) => showPeerConfirmation(
          context,
          peerClosed: closed,
          asDialog: true,
          builder: (context) => AlertDialog(
            title: Text(t.pairRequest),
            scrollable: true,
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  device.name,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.titleMedium,
                ),
                const SizedBox(height: 8),
                Text(t.confirmOwnDevice),
                const SizedBox(height: 8),
                SelectableText(
                  t.deviceCodeShort(shortDeviceCode(id)),
                  style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                    fontFamily: 'monospace',
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ],
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context, false),
                child: Text(t.reject),
              ),
              FilledButton(
                key: const ValueKey('accept-pair'),
                onPressed: () => Navigator.pop(context, true),
                child: Text(t.add),
              ),
            ],
          ),
        ),
      );
      if (added && mounted) {
        if (deviceCodeRoute != null && deviceCodeRoute.isActive) {
          deviceCodeRoute.navigator?.removeRoute(deviceCodeRoute);
        }
        unawaited(
          presenceController.requestPeerProbe(id, userInitiated: false),
        );
        _message(t.addedPeer(device.name), kind: NoticeKind.success);
      }
    } catch (e) {
      debugPrint('Could not send pairing reply: ${e.runtimeType}');
      if (mounted) _message(t.pairFailed, kind: NoticeKind.error);
    } finally {
      _workChanged();
    }
  }

  Future<bool> _canReceiveRequest() async {
    if (changingRelay || shuttingDown || updates.installing) return false;
    if (!Platform.isAndroid ||
        BackgroundReceiving.androidService.enabled(prefs, widget.profile)) {
      return true;
    }
    return await backgroundChannel.invokeMethod<bool>('isVisible') == true;
  }

  Future<void> _listenerFailed(Object error) async {
    debugPrint('Offer listener stopped: ${error.runtimeType}');
    if (!Platform.isAndroid ||
        !mounted ||
        changingRelay ||
        shuttingDown ||
        updates.installing) {
      return;
    }
    _showStartupFailure(error);
    _detachNode();
    try {
      await runtime.close();
      if (await _backgroundReceivingEnabled()) _scheduleStartupRetry();
    } catch (error) {
      debugPrint(
        'Could not restart the receiving listener: ${error.runtimeType}',
      );
    }
  }

  Future<void> _receiveOffer(
    VelaNode source,
    IncomingRequest offer,
    IncomingRequestInfo info,
  ) async {
    TransferJob? job;
    DiagnosticOperation? receiveDiagnostic;
    IncomingOfferPrompt? prompt;
    var receivedFromPeer = false;
    void releaseJob({bool completed = false}) {
      final ownedJob = job;
      if (ownedJob == null) return;
      job = null;
      if (!receivedFromPeer) ownedJob.cancel();
      if (!identical(activeTransfer, ownedJob)) return;
      activeTransfer = null;
      contentProcessing = null;
      if (mounted) {
        setState(() {
          contentOperationActive = false;
          activity = null;
        });
      }
      if (completed && mounted) {
        if (!Platform.isMacOS) {
          _updateDesktopStatus(
            'transferCompleted',
            prefs?.getBool(
                  DesktopPlatform.openAfterReceiveKey(widget.profile),
                ) ??
                false,
          );
        }
      } else {
        _setTransferring(false);
      }
    }

    bool currentNode() => mounted && !disposed && identical(node, source);
    try {
      while ((contentOperationActive || _confirmedShareActive) &&
          currentNode()) {
        await (_receiveCanStart ??= Completer<void>()).future;
      }
      if (!currentNode()) return;
      if (Platform.isMacOS &&
          !BackgroundReceiving.macKeepAwake.enabled(prefs, widget.profile)) {
        final windowVisible = await backgroundChannel.invokeMethod<bool>(
          'getWindowVisible',
        );
        if (!currentNode()) return;
        if (windowVisible == false) {
          await offer.defer();
          return;
        }
      }
      final devices = pairedDevices!;
      final sender = info.sender;
      final pairingRevision = devices.pairingRevisionFor(sender);
      bool stillAuthorized() =>
          identical(pairedDevices, devices) &&
          devices.state.containsDevice(sender) &&
          devices.isCurrentPairingRevision(sender, pairingRevision);
      if (!stillAuthorized()) {
        await offer.defer();
        return;
      }
      unawaited(presenceController.readCurrentSnapshot());
      String senderName() => devices.state.containsDevice(sender)
          ? devices.state.displayName(sender)
          : t.device;
      final kind = TransferKind.fromWire(info.kind);
      final contentName = switch (kind) {
        TransferKind.typedText => t.textContent,
        TransferKind.text => t.clipboardText,
        TransferKind.image => t.clipboardImage,
        TransferKind.batch => t.filesCount(info.files.length),
        _ => info.name,
      };
      final autoAccept =
          offer.previouslyAccepted() ||
          (prefs?.getBool('auto_accept_${widget.profile}') ?? false);
      final visibilityRevision = windowVisibilityRevision;
      final observedVisibility = Platform.isAndroid || DesktopPlatform.isDesktop
          ? await backgroundChannel.invokeMethod<bool>('isVisible')
          : true;
      // A native visibility event or lifecycle transition while the query is
      // in flight is newer than its result. Use that event for the prompt.
      final appForeground = visibilityRevision == windowVisibilityRevision
          ? observedVisibility ?? foreground
          : foreground;
      if (!mounted || !identical(node, source)) return;
      prompt = IncomingOfferPrompt(
        backgroundChannel,
        notificationId:
            !autoAccept &&
                (Platform.isAndroid || (!appForeground && Platform.isMacOS))
            ? DateTime.now().microsecondsSinceEpoch.toString()
            : null,
        migrateNotifications: Platform.isAndroid,
      );
      incomingPrompt = prompt;
      final PeerDecision decision;
      try {
        decision = await prompt.confirm(
          context,
          offer: offer,
          senderName: senderName,
          contentName: contentName,
          batchFiles: kind == TransferKind.batch ? info.files : const [],
          size: _size(info.size.toInt()),
          inBackground: !appForeground,
          autoAccept: autoAccept,
          updatesClipboard: kind.updatesClipboard,
        );
      } finally {
        if (identical(incomingPrompt, prompt)) incomingPrompt = null;
      }
      if (!mounted || !identical(node, source)) return;
      if (decision == PeerDecision.connectionClosed) {
        if (prompt.openedDialog) _message(t.transferCancelled);
        return;
      }
      if (decision == PeerDecision.declined) {
        await offer.decline();
        return;
      }
      while (contentOperationActive && currentNode()) {
        await (_receiveCanStart ??= Completer<void>()).future;
      }
      if (!currentNode()) return;
      if (!stillAuthorized()) {
        await offer.defer();
        return;
      }
      final receivingJob = _beginTransfer(
        contentName: contentName,
        peerType: peerTypes[sender],
      );
      final batchId = kind == TransferKind.batch
          ? notificationTransferId
          : null;
      job = receivingJob;
      receiveDiagnostic = _beginDiagnosticOperation(
        'receiveStarted',
        peer: sender,
      );
      setState(() {
        contentOperationActive = true;
        activity = t.receiving(contentName);
        receivedPath = null;
      });
      if (Platform.isAndroid) {
        await backgroundChannel.invokeMethod<void>('receiveActive', true);
      }
      final saving = receiveAcceptedContent(
        offer: offer,
        job: receivingJob,
        profile: widget.profile,
        kind: kind,
        offeredName: info.name,
        contentName: contentName,
        senderName: senderName,
        batchId: batchId,
        expectedCount: kind == TransferKind.batch ? info.files.length : 1,
        history: historyStore,
        storage: receivedStorage,
        stillAuthorized: stillAuthorized,
        onTransportComplete: (savingFromStaging) {
          receivedFromPeer = true;
          _recordDiagnosticEvent(
            'transportCommitted',
            operation: receiveDiagnostic,
          );
          if (savingFromStaging && mounted) {
            setState(() {
              contentProcessing = ContentProcessing.savingReceived;
              activity = t.savingFile;
              transferProgress = null;
            });
          }
        },
        onSaved: () => contentProcessing = null,
        isCancelled: () => cancelling,
        onCleanupFailed: () => _recordDiagnosticEvent(
          'receiveCleanupFailed',
          operation: receiveDiagnostic,
        ),
      );
      final received = Platform.isAndroid
          ? await saving.whenComplete(
              () =>
                  backgroundChannel.invokeMethod<void>('receiveActive', false),
            )
          : await saving;
      if (received == null) {
        _recordDiagnosticEvent(
          'receiveCancelled',
          operation: receiveDiagnostic,
          failure: TransferFailure.cancelled,
        );
        return;
      }
      releaseJob(completed: true);
      _recordDiagnosticEvent(
        'received',
        peer: sender,
        operation: receiveDiagnostic,
        count: received.files.length,
      );
      if (!received.content.historySaved) {
        _recordDiagnosticEvent(
          'receiveHistoryFailed',
          operation: receiveDiagnostic,
        );
      }
      if (received.content.clipboardFailed) {
        _recordDiagnosticEvent(
          'receiveClipboardFailed',
          operation: receiveDiagnostic,
        );
      }
      if (received.savedPrivately) {
        _recordDiagnosticEvent(
          'receivePrivateFallback',
          operation: receiveDiagnostic,
        );
      }
      if (mounted) {
        _showReceivedContent(
          kind,
          info.name,
          received.files,
          received.content,
          sender: senderName(),
          batchId: batchId,
          savedPrivately: received.savedPrivately,
        );
      }
    } catch (error) {
      if (!identical(node, source) || disposed || !mounted) return;
      debugPrint('Receive failed: ${error.runtimeType}');
      final failure = _transferFailure(error);
      final cancelled = cancelling || failure == TransferFailure.cancelled;
      final message = cancelled
          ? t.transferCancelled
          : transferErrorMessage(error, t);
      if (job != null) {
        releaseJob();
        _recordDiagnosticEvent(
          cancelled ? 'receiveCancelled' : 'receiveFailed',
          peer: info.sender,
          operation: receiveDiagnostic,
          failure: cancelled ? TransferFailure.cancelled : failure,
        );
        _finishSystemTransfer(message);
      }
      _message(message, kind: cancelled ? NoticeKind.info : NoticeKind.error);
      await Future<void>.delayed(const Duration(seconds: 1));
    } finally {
      releaseJob();
      await prompt?.clearNotification();
    }
  }

  void _showReceivedContent(
    TransferKind kind,
    String offeredName,
    List<SavedReceivedFile> files,
    ReceivedContent content, {
    required String sender,
    required String? batchId,
    required bool savedPrivately,
  }) {
    final first = files.first;
    if (Platform.isMacOS) {
      _updateDesktopStatus('receivedMenuContent', {
        'title': switch (kind) {
          TransferKind.batch => t.filesReceived(files.length),
          _ when content.link != null => content.link!,
          _ when content.text != null => t.textReceived,
          _ => t.received(first.name),
        },
        'paths': files.map((file) => file.reference).toList(),
        'isText': content.text != null,
        'link': content.link,
        'showWindow':
            prefs?.getBool(
              DesktopPlatform.openAfterReceiveKey(widget.profile),
            ) ??
            false,
      });
    }
    final message = !content.historySaved
        ? t.historySaveFailed
        : savedPrivately && content.clipboardFailed
        ? '${t.savedPrivately} ${t.writeClipboardFailed}'
        : savedPrivately
        ? t.savedPrivately
        : content.clipboardFailed
        ? t.writeClipboardFailed
        : switch (kind) {
            TransferKind.typedText => t.textReceived,
            TransferKind.batch => t.filesReceived(files.length),
            TransferKind.file => t.received(first.name),
            _ => t.clipboardReceived,
          };
    final openable =
        kind == TransferKind.file ||
        kind == TransferKind.clipboardFile ||
        kind == TransferKind.image;
    final openLabel = batchId != null
        ? t.viewReceivedBatch
        : content.link != null
        ? t.openLink
        : content.text != null
        ? t.viewText
        : t.openFile;
    final historyKind = kind.historyKind(offeredName);
    final restoreFolder = historyKind.canRestoreFolder;
    setState(() {
      activity = message;
      receivedPath = openable ? first.reference : null;
    });
    _finishSystemTransfer(
      message,
      path: openable ? first.reference : null,
      name: first.name,
      url: content.link,
      previewTextPath: content.text != null && content.link == null
          ? first.reference
          : null,
      batchId: content.historySaved ? batchId : null,
      openLabel: openLabel,
      completed: true,
    );
    _message(
      message,
      kind: content.historySaved && !savedPrivately && !content.clipboardFailed
          ? NoticeKind.success
          : NoticeKind.info,
      actionLabel: restoreFolder ? t.restoreFolder : openLabel,
      onAction: restoreFolder
          ? () => restoreReceivedFolder(first.reference)
          : batchId != null
          ? () => _showHistory(batchId: batchId)
          : content.link != null
          ? () => _openLink(content.link!)
          : content.text != null
          ? () => _showTextContent(
              content.text!,
              kind: historyKind,
              sender: sender,
            )
          : () => _openReceived(first.reference),
    );
  }

  void _invalidatePeerMembership(PeerState updated, Set<String> changed) {
    presenceController.membershipChanging(changed);
    for (final id in changed) {
      if (!updated.containsDevice(id)) pairings.cancel(id);
    }
  }

  void _publishPeerState(PeerState state, Set<String> changed) {
    presenceController.membershipPublished(state, changed);
    if (state.peers.isEmpty) _finishHomeSelection();
    if (mounted) {
      setState(() {
        selectedPeers.removeWhere((id) => !state.containsDevice(id));
        _dropTargets.removeWhere((id, _) => !state.containsDevice(id));
      });
      unawaited(_publishShareTargets());
    }
  }

  Future<void> _publishShareTargets() async {
    if (!Platform.isAndroid) return;
    try {
      await shareChannel.invokeMethod<void>('setTargets', {
        for (final id in peers.keys)
          id: {'name': _sendDeviceName(id), 'type': peerTypes[id]},
      });
    } catch (e) {
      debugPrint('Could not update Android share shortcuts: ${e.runtimeType}');
    }
  }

  void _recordDiagnostic(String kind, [String? peer]) => _recordDiagnosticEvent(
    kind,
    peer: peer,
    operation:
        kind.startsWith('startup_') ||
            kind == 'ready' ||
            kind == 'startupCleanupFailed'
        ? _startupDiagnostic
        : null,
  );

  DiagnosticOperation? _beginDiagnosticOperation(String kind, {String? peer}) {
    if (!mounted || !widget.diagnosticsEnabled) return null;
    final operation = diagnosticJournal.beginOperation();
    _recordDiagnosticEvent(kind, peer: peer, operation: operation);
    return operation;
  }

  void _recordDiagnosticEvent(
    String kind, {
    String? peer,
    DiagnosticOperation? operation,
    TransferFailure? failure,
    int? count,
  }) {
    if (!mounted ||
        !widget.diagnosticsEnabled ||
        !DiagnosticJournal.isPhaseAllowed(kind))
      return;
    diagnosticJournal.record(
      kind,
      operation: operation,
      failure: failure,
      count: count,
    );
    final name = peer == null || !peers.containsKey(peer)
        ? null
        : peerState.displayName(peer);
    final event = _DiagnosticEntry(
      kind,
      diagnosticsMonotonicMs().toInt(),
      peer,
      name,
    );
    diagnosticEvents.addLast(event);
    if (diagnosticEvents.length > 2000) diagnosticEvents.removeFirst();
    debugPrint(
      'VelaDiag epoch_ms=${event.time.millisecondsSinceEpoch} mono_ms=${event.monotonicMs} event=$kind',
    );
  }

  Future<void> _removeUnpaired(
    VelaNode source,
    String id,
    Object pairingRevision,
  ) => pairings.serialize(id, () async {
    final devices = pairedDevices;
    if (!mounted || devices == null || !identical(devices.node, source)) return;
    final name = devices.state.displayName(id);
    try {
      final removed = await devices.removeIfUnpaired(
        id,
        pairingRevision,
        pairingActive: () => pairings.isActiveFor(id),
      );
      if (mounted && removed) _message(t.peerUnpaired(name));
    } catch (error) {
      debugPrint('Could not update unpaired device: ${error.runtimeType}');
    }
  });

  Future<void> _addDevice({String initialCode = ''}) async {
    if (node == null) await startup;
    if (!mounted ||
        node == null ||
        shuttingDown ||
        updates.installing ||
        _deviceActionsBlocked ||
        changingRelay ||
        awaitingOfferDecision ||
        _addDeviceDialogShowing) {
      return;
    }
    _addDeviceDialogShowing = true;
    final id =
        await showDialog<String>(
          context: context,
          builder: (_) => AddDeviceDialog(initialCode: initialCode),
        ).whenComplete(() {
          _addDeviceDialogShowing = false;
        });
    if (id == null || node == null || changingRelay || !mounted) return;
    if (id == node!.id()) {
      _message(
        t.cannotAddSelf,
        kind: NoticeKind.error,
        actionLabel: t.retry,
        onAction: () => _addDevice(initialCode: id),
      );
      return;
    }
    if (pairings.isActiveFor(id)) {
      _message(t.pairConflict, kind: NoticeKind.error);
      return;
    }
    final devices = pairedDevices;
    if (devices == null || shuttingDown || updates.installing) return;
    setState(() => activePairingPeer = id);
    _workChanged();
    try {
      final peer = await pairings.request(devices, id);
      if (peer != null && mounted) {
        unawaited(
          presenceController.requestPeerProbe(id, userInitiated: false),
        );
        _message(t.addedPeer(peer.name), kind: NoticeKind.success);
      }
    } catch (e) {
      debugPrint('Pairing failed: ${e.runtimeType}');
      if (mounted) {
        final declined = _transferFailure(e) == TransferFailure.pairingDeclined;
        _message(
          declined ? t.pairDeclined : t.pairFailed,
          kind: NoticeKind.error,
          actionLabel: declined ? null : t.retry,
          onAction: declined ? null : () => _addDevice(initialCode: id),
        );
      }
    } finally {
      if (mounted) {
        setState(() => activePairingPeer = null);
        _workChanged();
        unawaited(presenceController.readCurrentSnapshot());
      }
    }
  }

  void _cancelPairing() {
    final id = activePairingPeer;
    if (id == null) return;
    pairings.cancelOutgoing(id);
  }

  Future<void> _confirmAndRemovePeer(String id) async {
    if (!peers.containsKey(id)) return;
    final name = peerState.displayName(id);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        scrollable: true,
        title: Text(t.removeDeviceQuestion),
        content: Text(t.removeDeviceBody(name)),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(t.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(t.remove),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    await pairedDevices!.remove(id);
    _message(t.deviceRemoved);
  }

  void _togglePeerSelection(String id) {
    if (_homeSend != null) return;
    setState(() {
      selectingPeers = true;
      if (!selectedPeers.add(id)) selectedPeers.remove(id);
    });
  }

  Future<void> _removeSelectedPeers() async {
    final ids = selectedPeers.where(peers.containsKey).toList();
    if (ids.isEmpty) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        scrollable: true,
        title: Text(t.removeDevicesQuestion(ids.length)),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(t.removeDevicesBody),
            const SizedBox(height: 12),
            for (final id in ids) Text(peerState.displayName(id)),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(t.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(t.remove),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    try {
      await pairedDevices!.update((state) {
        for (final id in ids) {
          state = state.remove(id);
        }
        return state;
      });
      if (mounted) {
        setState(() {
          selectedPeers.clear();
          selectingPeers = false;
        });
        _message(t.deviceRemoved);
      }
    } catch (e) {
      debugPrint('Could not remove devices: ${e.runtimeType}');
      if (mounted) _message(t.storageFailed, kind: NoticeKind.error);
    }
  }

  ({PeerPresence? value, String label, bool checking}) _visiblePresence(
    String id,
  ) {
    final checking = visiblePresenceChecks.contains(id);
    final value = checking ? null : presence[id];
    final label = switch (value) {
      PeerPresence.reachable => t.reachable,
      PeerPresence.unavailable => t.unreachable,
      null => checking ? t.checking : t.presenceIdle,
    };
    return (value: value, label: label, checking: checking);
  }

  Widget _presenceIcon(String id) {
    final (:value, :label, :checking) = _visiblePresence(id);
    return Tooltip(
      message: label,
      excludeFromSemantics: true,
      child: Semantics(
        label: label,
        child: SizedBox.square(
          dimension: 12,
          key: checking ? const ValueKey('device-presence-check') : null,
          child: value == null
              ? null
              : Icon(
                  Icons.circle,
                  size: 10,
                  color: value == PeerPresence.reachable
                      ? Colors.green.shade700
                      : Colors.red.shade600,
                ),
        ),
      ),
    );
  }

  IconData _iconForType(String? type) => switch (type) {
    'mobile' => Icons.phone_android_rounded,
    'tablet' => Icons.tablet_android_rounded,
    'desktop' => Icons.computer_rounded,
    _ => Icons.devices_other_rounded,
  };
  IconData _deviceIcon(String id) => _iconForType(peerTypes[id]);

  Future<void> _toggleDeviceView(bool showingGraph) async {
    final next = showingGraph ? 'list' : 'graph';
    setState(() => deviceView = next);
    try {
      if (!await prefs!.setString('device_view_${widget.profile}', next)) {
        throw StateError('Could not save view');
      }
    } catch (_) {
      if (mounted) _message(t.storageFailed, kind: NoticeKind.error);
    }
  }

  String _sendDeviceName(String id) {
    final name = peerState.displayName(id);
    final code = peerState.distinguishingCode(id);
    return code == null ? name : '$name · $code';
  }

  Future<String?> _choosePeer(
    String contentName, {
    PreparedTransfer? prepared,
    PendingShare? share,
    Future<List<String>>? itemNames,
  }) async {
    if (peers.isEmpty) return null;
    final largeText = HomeSendButton.usesLargeLabels(context);
    final textPreview =
        prepared?.textPreview ?? prepared?.share?.text ?? share?.text;
    final imagePreview = prepared?.kind == TransferKind.image;
    final paths = prepared?.paths ?? share?.paths ?? const <String>[];
    return showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      builder: (context) => SafeArea(
        child: ListenableBuilder(
          listenable: presenceController,
          builder: (context, _) => FutureBuilder<List<String>>(
            future: itemNames,
            builder: (context, snapshot) {
              final fileNames = paths.length > 1
                  ? paths.map((path) => File(path).uri.pathSegments.last)
                  : snapshot.data ?? const <String>[];
              final label = snapshot.hasData
                  ? share == null
                        ? snapshot.data!.firstOrNull ?? contentName
                        : _sharedContentName(share, snapshot.data!)
                  : contentName;
              return ListView(
                shrinkWrap: true,
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(24, 0, 24, 8),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Expanded(
                              child: Semantics(
                                header: true,
                                child: Text(
                                  t.chooseDevice,
                                  style: Theme.of(context).textTheme.titleLarge,
                                ),
                              ),
                            ),
                            IconButton(
                              tooltip: t.cancel,
                              onPressed: () => Navigator.pop(context),
                              icon: const Icon(Icons.close_rounded),
                            ),
                          ],
                        ),
                        Text(
                          t.pendingContent(label),
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                        if (share?.preferredPeer case final preferred?
                            when !peers.containsKey(preferred))
                          Text(t.originalSendDeviceUnavailable),
                      ],
                    ),
                  ),
                  if (textPreview != null ||
                      imagePreview ||
                      fileNames.length > 1 ||
                      label.length > 40)
                    ExpansionTile(
                      title: Text(t.reviewSendContent),
                      tilePadding: const EdgeInsets.symmetric(horizontal: 24),
                      childrenPadding: const EdgeInsets.fromLTRB(24, 0, 24, 12),
                      expandedCrossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        if (textPreview != null)
                          Text(_textPreview(textPreview, 240))
                        else if (imagePreview)
                          ConstrainedBox(
                            constraints: const BoxConstraints(maxHeight: 180),
                            child: Image.file(
                              File(paths.single),
                              cacheWidth: 480,
                              semanticLabel: t.clipboardImage,
                              errorBuilder: (_, _, _) =>
                                  Text(t.fileUnavailable),
                            ),
                          )
                        else if (fileNames.isEmpty)
                          Text(label)
                        else
                          for (final name in fileNames) Text(name),
                      ],
                    ),
                  for (final peer in peers.keys)
                    ListTile(
                      key: ValueKey('send-recipient-$peer'),
                      leading: largeText ? null : Icon(_deviceIcon(peer)),
                      title: Text(t.sendToDevice(peerState.displayName(peer))),
                      subtitle: switch (peerState.distinguishingCode(peer)) {
                        final code? => Text(t.deviceCodeShort(code)),
                        null => null,
                      },
                      trailing: _presenceIcon(peer),
                      onTap: () => Navigator.pop(context, peer),
                    ),
                ],
              );
            },
          ),
        ),
      ),
    );
  }

  Future<String?> _chooseHomePeer(
    String name, {
    Future<String>? resolvedName,
    bool backToText = false,
  }) async {
    if (!mounted || peers.isEmpty || _sendUnavailable) return null;
    final recipient = Completer<String?>();
    setState(() {
      _homeSend = (
        name: name,
        resolvedName: resolvedName,
        backToText: backToText,
        recipient: recipient,
      );
    });
    final route = ModalRoute.of(context);
    bool escape(KeyEvent event) {
      if (event is! KeyDownEvent ||
          event.logicalKey != LogicalKeyboardKey.escape ||
          route?.isCurrent != true) {
        return false;
      }
      _finishHomeSelection();
      return true;
    }

    HardwareKeyboard.instance.addHandler(escape);
    try {
      return await recipient.future;
    } finally {
      HardwareKeyboard.instance.removeHandler(escape);
      if (mounted) setState(() => _homeSend = null);
    }
  }

  void _finishHomeSelection([String? peer]) {
    final recipient = _homeSend?.recipient;
    if (recipient != null && !recipient.isCompleted) recipient.complete(peer);
  }

  Future<void> _chooseAndSend({
    bool clipboard = false,
    bool media = false,
  }) async {
    if (_sendUnavailable || activeSendOperations != 0) return;
    if (media && !Platform.isIOS) {
      try {
        final uris =
            await _duringSendSelection(
              () =>
                  const MethodChannel('vela/files')
                      .invokeListMethod<String>('pickMedia'),
            ) ??
            [];
        if (!mounted || uris.isEmpty) return;
        if (uris.length > 100) {
          _message(t.tooManyFiles, kind: NoticeKind.error);
          return;
        }
        final share = PendingShare(uris: uris);
        final id = await _duringSendSelection(
          () => _chooseHomePeer(
            _sharedContentName(share),
            resolvedName: _sharedItemNames(uris)
                .then((names) => _sharedContentName(share, names)),
          ),
        );
        if (id != null && mounted) await _sendShare(id, share);
      } catch (e) {
        debugPrint('Media selection failed: ${e.runtimeType}');
        if (mounted) _message(t.mediaPickFailed, kind: NoticeKind.error);
      }
    } else {
      await _prepareAndSend(
        clipboard ? _prepareClipboard : () => _pickFiles(media: media),
        clipboard: clipboard,
      );
    }
  }

  Future<void> _composeAndSendText() async {
    if (_sendUnavailable || activeSendOperations != 0) return;
    final selection = await _duringSendSelection(() async {
      var draft = '';
      while (mounted && !_sendUnavailable && peers.isNotEmpty) {
        final text = await showDialog<String>(
          context: context,
          builder: (_) => _TextComposeDialog(draft),
        );
        if (text == null || !mounted) return null;
        draft = text;
        final peer = await _chooseHomePeer(
          _textPreview(text, 100).replaceAll(RegExp(r'\s+'), ' '),
          backToText: true,
        );
        if (peer != null) return (peer: peer, text: text);
      }
      return null;
    });
    if (selection != null && mounted) {
      await _sendShare(
        selection.peer,
        PendingShare(text: selection.text, typed: true),
      );
    }
  }

  Future<void> _chooseAndSendFolder() async {
    if (_sendUnavailable || activeSendOperations != 0) return;
    await _duringSendSelection(_pickAndSendFolder);
  }

  Future<void> _pickAndSendFolder() async {
    String? source;
    try {
      source = Platform.isAndroid
          ? await const MethodChannel('vela/files')
                .invokeMethod<String>('pickFolder')
          : await FilePicker.getDirectoryPath();
    } catch (e) {
      debugPrint('Could not choose folder: ${e.runtimeType}');
      if (mounted) _message(t.folderPrepareFailed, kind: NoticeKind.error);
      return;
    }
    if (source == null || !mounted) return;
    final folderName = Platform.isAndroid
        ? t.folder
        : Directory(source).uri.pathSegments
                  .where((part) => part.isNotEmpty)
                  .lastOrNull ??
              t.folder;
    final id = await _chooseHomePeer(
      folderName,
      resolvedName: Platform.isAndroid
          ? _sharedItemNames([source])
                .then((names) => names.firstOrNull ?? folderName)
          : null,
    );
    if (!mounted ||
        id == null ||
        !peers.containsKey(id) ||
        shuttingDown ||
        updates.installing) {
      return;
    }
    if (_sendUnavailable) {
      _message(t.transferBusy, kind: NoticeKind.error);
      return;
    }
    String? archive;
    String? stagedFolder;
    var preparing = true;
    String? preparationResult;
    final translations = t;
    final folderDiagnostic = _beginDiagnosticOperation('folderStarted');
    TransferFailure? folderFailure;
    try {
      setState(() {
        contentOperationActive = true;
        _resetTransferPresentation(
          _sendDeviceName(id),
          folderName,
          peerTypes[id],
        );
        contentProcessing = ContentProcessing.preparingFolder;
        activity = t.preparingFolder;
      });
      folderOperation = true;
      _setTransferring(true);
      if (Platform.isAndroid) {
        final staged = await const MethodChannel('vela/files')
            .invokeMapMethod<String, String>('stageFolder', {'tree': source});
        if (staged == null) throw StateError('Could not read selected folder');
        stagedFolder = staged['temporary'];
        source = staged['path'];
        if (source == null || cancelling) {
          throw StateError('folder operation cancelled');
        }
      }
      final job = await newFolderArchiveJob();
      folderJob = job;
      if (!mounted || shuttingDown || cancelling) {
        preparationResult = cancelling ? translations.transferCancelled : null;
        await job.cancel();
        if (mounted && cancelling) _message(t.transferCancelled);
        return;
      }
      final temporary = await getTemporaryDirectory();
      archive = await job.pack(source: source, outputDir: temporary.path);
      folderJob = null;
      folderOperation = false;
      if (mounted && cancelling) {
        preparationResult = t.transferCancelled;
        _message(t.transferCancelled);
        return;
      }
      if (!mounted || cancelling || node == null) return;
      setState(() {
        contentOperationActive = false;
        contentProcessing = null;
        activity = null;
      });
      preparing = false;
      _recordDiagnosticEvent('folderComplete', operation: folderDiagnostic);
      _finishSystemTransfer(null);
      _setTransferring(false);
      final path = archive;
      archive = null;
      await _send(
        id,
        _sendDeviceName(id),
        _createSendSession(
          PreparedTransfer(
            paths: [path],
            ownedTemporaryPaths: [path],
            displayName: folderName,
          ),
        ),
      );
    } catch (e) {
      folderFailure = _transferFailure(e);
      debugPrint('Could not prepare folder: ${e.runtimeType}');
      preparationResult = cancelling
          ? translations.transferCancelled
          : translations.folderPrepareFailed;
      if (mounted) {
        _message(
          cancelling ? t.transferCancelled : t.folderPrepareFailed,
          kind: cancelling ? NoticeKind.info : NoticeKind.error,
        );
      }
    } finally {
      if (preparing) {
        _recordDiagnosticEvent(
          'folderFailed',
          operation: folderDiagnostic,
          failure: cancelling
              ? TransferFailure.cancelled
              : folderFailure ?? TransferFailure.unknown,
        );
      }
      if (archive != null) {
        try {
          await File(archive).delete();
        } catch (e) {
          _recordDiagnosticEvent(
            'cleanupFailed',
            operation: folderDiagnostic,
            failure: _transferFailure(e),
          );
          debugPrint('Could not remove folder archive: ${e.runtimeType}');
        }
      }
      if (stagedFolder != null) {
        try {
          await Directory(stagedFolder).delete(recursive: true);
        } catch (e) {
          _recordDiagnosticEvent(
            'cleanupFailed',
            operation: folderDiagnostic,
            failure: _transferFailure(e),
          );
          debugPrint('Could not remove temporary folder: ${e.runtimeType}');
        }
      }
      if (preparing) {
        folderJob = null;
        folderOperation = false;
        _finishSystemTransfer(preparationResult);
        if (mounted) {
          setState(() {
            contentOperationActive = false;
            contentProcessing = null;
            activity = null;
          });
        }
        _setTransferring(false);
      }
    }
  }

  Future<void> restoreReceivedFolder(
    String archive, {
    Future<String?> Function()? chooseDestination,
  }) async {
    if (contentOperationActive || shuttingDown || updates.installing) {
      _message(t.transferBusy, kind: NoticeKind.error);
      return;
    }
    String? tree;
    if (chooseDestination != null || Platform.isAndroid) {
      try {
        final pick =
            chooseDestination ??
            () =>
                const MethodChannel('vela/files')
                    .invokeMethod<String>('pickFolder', {'write': true});
        tree = await pick();
      } catch (e) {
        debugPrint('Could not choose destination: ${e.runtimeType}');
        if (mounted) _message(t.folderRestoreFailed, kind: NoticeKind.error);
        return;
      }
      if (tree == null || !mounted) return;
    }
    if (shuttingDown || updates.installing) return;
    if (contentOperationActive) {
      _message(t.transferBusy, kind: NoticeKind.error);
      return;
    }
    String? stagedArchive;
    Directory? restoredTemp;
    String? restorationResult;
    var restoredSuccessfully = false;
    final translations = t;
    final folderDiagnostic = _beginDiagnosticOperation('folderStarted');
    TransferFailure? folderFailure;
    try {
      setState(() {
        contentOperationActive = true;
        _resetTransferPresentation(null, null, null);
        contentProcessing = ContentProcessing.restoringFolder;
        activity = t.restoringFolder;
      });
      folderOperation = true;
      _setTransferring(true);
      var source = archive;
      var outputDir = File(archive).parent.path;
      if (Platform.isAndroid) {
        final staged = await const MethodChannel('vela/files')
            .invokeMapMethod<String, String>('stageFolderArchive', {
              'path': archive,
            });
        if (staged == null ||
            staged['path'] == null ||
            staged['temporary'] == null) {
          throw StateError('Could not read archive');
        }
        stagedArchive = staged['temporary'];
        source = staged['path']!;
        restoredTemp = await (await getTemporaryDirectory()).createTemp(
          'vela-restore-',
        );
        outputDir = restoredTemp.path;
        if (cancelling) throw StateError('folder operation cancelled');
      }
      final job = await newFolderArchiveJob();
      folderJob = job;
      if (!mounted || shuttingDown || cancelling) {
        restorationResult = cancelling ? translations.transferCancelled : null;
        await job.cancel();
        if (mounted && cancelling) _message(t.transferCancelled);
        return;
      }
      final restored = await job.restore(archive: source, outputDir: outputDir);
      folderJob = null;
      if (Platform.isAndroid && cancelling) {
        throw StateError('folder operation cancelled');
      }
      final path = Platform.isAndroid
          ? await const MethodChannel('vela/files').invokeMethod<String>(
              'saveFolder',
              {'tree': tree, 'path': restored},
            )
          : restored;
      if (path == null) throw StateError('Could not save folder');
      restorationResult = translations.folderRestored;
      restoredSuccessfully = true;
      if (mounted) {
        _message(
          t.folderRestored,
          kind: NoticeKind.success,
          actionLabel: t.open,
          onAction: () => _openReceived(path),
        );
      }
    } catch (e) {
      folderFailure = _transferFailure(e);
      debugPrint('Could not restore folder: ${e.runtimeType}');
      restorationResult = cancelling
          ? translations.transferCancelled
          : translations.folderRestoreFailed;
      if (mounted) {
        _message(
          cancelling ? t.transferCancelled : t.folderRestoreFailed,
          kind: cancelling ? NoticeKind.info : NoticeKind.error,
        );
      }
    } finally {
      _recordDiagnosticEvent(
        restoredSuccessfully ? 'folderComplete' : 'folderFailed',
        operation: folderDiagnostic,
        failure: restoredSuccessfully
            ? null
            : cancelling
            ? TransferFailure.cancelled
            : folderFailure ?? TransferFailure.unknown,
      );
      if (stagedArchive != null) {
        try {
          await Directory(stagedArchive).delete(recursive: true);
        } catch (e) {
          _recordDiagnosticEvent(
            'cleanupFailed',
            operation: folderDiagnostic,
            failure: _transferFailure(e),
          );
          debugPrint('Could not remove temporary archive: ${e.runtimeType}');
        }
      }
      if (restoredTemp != null) {
        try {
          await restoredTemp.delete(recursive: true);
        } catch (e) {
          _recordDiagnosticEvent(
            'cleanupFailed',
            operation: folderDiagnostic,
            failure: _transferFailure(e),
          );
          debugPrint('Could not remove temporary folder: ${e.runtimeType}');
        }
      }
      folderJob = null;
      folderOperation = false;
      _finishSystemTransfer(restorationResult, completed: restoredSuccessfully);
      if (mounted) {
        setState(() {
          contentOperationActive = false;
          contentProcessing = null;
          activity = null;
        });
      }
      _setTransferring(false);
    }
  }

  Future<String?> _editName(String title, String current, {String? hint}) =>
      showDialog<String>(
        context: context,
        builder: (_) => NameDialog(title: title, current: current, hint: hint),
      );

  Future<void> _showDeviceDetails(String id) async {
    if (!peers.containsKey(id)) return;
    final action = await showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      constraints: const BoxConstraints(maxWidth: 560),
      builder: (context) => SafeArea(
        child: ListTileTheme(
          contentPadding: const EdgeInsets.symmetric(horizontal: 24),
          minLeadingWidth: 24,
          horizontalTitleGap: 16,
          child: ListenableBuilder(
            listenable: presenceController,
            builder: (context, _) => ListView(
              shrinkWrap: true,
              children: [
                ListTile(
                  leading: Icon(_deviceIcon(id)),
                  title: Text(peerState.displayName(id)),
                  trailing: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      IconButton(
                        tooltip: t.refreshThisDevice,
                        onPressed:
                            !peers.containsKey(id) ||
                                visiblePresenceChecks.contains(id)
                            ? null
                            : () => presenceController.requestPeerProbe(id),
                        icon: const Icon(Icons.refresh_rounded),
                      ),
                      Semantics(liveRegion: true, child: _presenceIcon(id)),
                    ],
                  ),
                ),
                ListTile(
                  leading: const Icon(Icons.fingerprint_rounded),
                  title: Text(t.deviceCode),
                  subtitle: Text(
                    shortDeviceCode(id),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  trailing: SizedBox(
                    width: 48,
                    height: 48,
                    child: IconButton(
                      tooltip: t.copyDeviceCode,
                      icon: const Icon(Icons.copy_rounded),
                      onPressed: () => Navigator.pop(context, 'copy'),
                    ),
                  ),
                ),
                const Divider(),
                ListTile(
                  leading: const Icon(Icons.edit_outlined),
                  title: Text(t.renameDevice),
                  onTap: () => Navigator.pop(context, 'rename'),
                ),
                if (peers[id] case final original?
                    when peerState.aliases.containsKey(id))
                  ListTile(
                    leading: const Icon(Icons.restore_rounded),
                    title: Text(t.useDeviceName),
                    subtitle: Text(original),
                    onTap: () => Navigator.pop(context, 'reset'),
                  ),
                ListTile(
                  leading: const Icon(Icons.link_off_rounded),
                  title: Text(t.removeDevice),
                  onTap: () => Navigator.pop(context, 'remove'),
                ),
                const SizedBox(height: 8),
              ],
            ),
          ),
        ),
      ),
    );
    if (!mounted || !peers.containsKey(id)) return;
    if (action == 'copy') {
      await Clipboard.setData(ClipboardData(text: id));
      if (mounted) _message(t.deviceCodeCopied, kind: NoticeKind.success);
      return;
    }
    if (action == 'remove') {
      await _confirmAndRemovePeer(id);
      return;
    }
    if (action == 'reset') {
      await pairedDevices!.setAlias(id, null);
      return;
    }
    if (action == 'rename') {
      final name = await _editName(
        t.renameDevice,
        peerState.displayName(id),
        hint: t.deviceAliasHint,
      );
      if (name != null && mounted) {
        await pairedDevices!.setAlias(id, name);
      }
    }
  }

  Future<DiagnosticsSnapshot> _diagnosticsSnapshot() async {
    final chinese = Localizations.localeOf(context).languageCode == 'zh';
    final currentNode = node;
    final entries = <(int, DateTime, String)>[];
    for (final event in diagnosticEvents) {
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
          '${DateFormat('yyyy-MM-dd HH:mm:ss').format(event.$2.toLocal())}  ${event.$3}',
      ],
      reportEvents: [
        for (final event in diagnosticEvents)
          jsonEncode({
            'time': event.time.toUtc().toIso8601String(),
            'phase': event.kind,
          }),
        ...safeConnectionReport(rustEvents),
      ],
    );
  }

  Future<void> _showDiagnostics() => Navigator.push(
    context,
    MaterialPageRoute<void>(
      builder: (_) => DiagnosticsPage(
        load: _diagnosticsSnapshot,
        retryStartup: _retryFromUI,
        refreshDevices: () =>
            presenceController.requestPeerProbes(userInitiated: true),
        openGuide: _openTroubleshootingGuide,
        loadJournal: diagnosticJournal.snapshot,
        clear: () async {
          await diagnosticJournal.clear();
          diagnosticEvents.clear();
          node?.clearDiagnostics();
        },
        initialEnabled: widget.diagnosticsEnabled,
        setEnabled: widget.changeDiagnosticsEnabled,
      ),
    ),
  );

  Future<void> _backgroundPresenceChanged() async {
    if (!await _backgroundReceivingEnabled()) {
      startupRetry?.cancel();
    } else if (node == null && startup == null) {
      unawaited(_retryStartup());
    }
    if (mounted) _workChanged();
  }

  BackgroundReceiving? get _backgroundSetting =>
      BackgroundReceiving.forOS(defaultTargetPlatform.name.toLowerCase());

  Future<void> _enableIncomingAlerts(Map<Object?, Object?> status) async {
    setState(() => _openingIncomingAlerts = true);
    try {
      await IncomingAlertIssue.enable(status);
    } on PlatformException {
      if (mounted) _message(t.backgroundSettingsOpenFailed);
    } finally {
      if (mounted) await _refreshBackgroundAvailability();
      if (mounted) setState(() => _openingIncomingAlerts = false);
    }
  }

  Future<void> _refreshBackgroundAvailability() async {
    final setting = _backgroundSetting;
    final preferences = prefs;
    if (!mounted || setting == null || preferences == null) return;
    final request = ++_backgroundStatusRequest;
    final policyRevision = _receivePolicyRevision;
    Map<Object?, Object?> status;
    try {
      status = await setting.readStatus();
    } catch (_) {
      status = {};
    }
    if (!mounted || request != _backgroundStatusRequest) return;
    if (Platform.isAndroid &&
        _receivePolicyRevision == policyRevision &&
        status.containsKey('receiveSleeping')) {
      _receiveSleeping = status['receiveSleeping'] == true;
      _workChanged();
    }
    final enabled =
        status['enabled'] as bool? ??
        setting.enabled(preferences, widget.profile);
    // A user who muted request alerts in Vela should not be nagged on Home.
    final manualAlerts =
        !(preferences.getBool('auto_accept_${widget.profile}') ?? false) &&
        status['showRequests'] != false;
    setState(() {
      if (status.isNotEmpty &&
          !setting.needsAttention(enabled, status) &&
          setting.alertIssue(enabled, status, manual: manualAlerts) == null) {
        _dismissedBackgroundNotice = null;
      }
      _backgroundAvailability = status.isEmpty
          ? null
          : (enabled: enabled, manualAlerts: manualAlerts, status: status);
    });
  }

  Future<void> _showBackgroundSettings() async {
    if (_backgroundSetting != BackgroundReceiving.androidService) {
      await _showSettings();
      return;
    }
    await Navigator.push(
      context,
      MaterialPageRoute<void>(
        builder: (_) => BackgroundSettingsPage(
          profile: widget.profile,
          onChanged: _backgroundPresenceChanged,
        ),
      ),
    );
    await _refreshBackgroundAvailability();
  }

  Future<void> _showSettings() async {
    if (node == null || prefs == null) await startup;
    if (!mounted || shuttingDown || node == null || prefs == null) return;
    final navigator = Navigator.of(context);
    final existing = _settingsRoute;
    if (existing != null && existing.isActive) {
      // Leave a modal decision or partially edited field in place.
      navigator.popUntil((route) => route == existing || route is PopupRoute);
      return;
    }
    final route = MaterialPageRoute<void>(
      builder: (_) => SettingsPage(
        profile: widget.profile,
        language: widget.language,
        appearance: widget.appearance,
        deviceName: deviceName,
        systemDeviceName: systemDeviceName,
        changeSetting: widget.changeSetting,
        relaySettings: _showRelaySettings,
        lanDiscovery: runtime.lanDiscovery,
        changeLanDiscovery: Platform.isAndroid || Platform.isMacOS
            ? runtime.setLanDiscovery
            : null,
        diagnostics: _showDiagnostics,
        openGuide: _openTroubleshootingGuide,
        backgroundChanged: _backgroundPresenceChanged,
        updates: updates,
        rename: (name) async {
          if (!await prefs!.setString('device_name_${widget.profile}', name)) {
            throw StateError('save failed');
          }
          await node!.setDeviceInfo(name: name, deviceType: deviceType);
          if (mounted) setState(() => deviceName = name);
        },
      ),
    );
    _settingsRoute = route;
    try {
      await navigator.push(route);
    } finally {
      if (identical(_settingsRoute, route)) _settingsRoute = null;
    }
    if (mounted) await _refreshBackgroundAvailability();
  }

  String _relayTokenKey(String url) => runtime.relayTokenKey(url);

  bool get canRestartNode =>
      !changingRelay &&
      !_sendingQueued &&
      !contentOperationActive &&
      activeSendOperations == 0 &&
      !outgoingPairingUiActive &&
      !awaitingOfferDecision &&
      incomingOffersPending == 0 &&
      !pairings.isActive;

  Future<T> _withRelayChange<T>(Future<T> Function() change) async {
    if (!canRestartNode || shuttingDown || updates.installing) {
      throw RelayBusyException();
    }
    changingRelay = true;
    _workChanged();
    try {
      await pairedDevices?.idle;
      return await change();
    } finally {
      changingRelay = false;
      _workChanged();
      if (node == null && startupRetry?.isActive == true) {
        startupRetry?.cancel();
        unawaited(_retryStartup());
      }
      final current = node;
      if (mounted && current != null) {
        presenceController.resumeInfoUpdates();
      }
    }
  }

  Future<void> _restartForRelayChange() async {
    await startup;
    if (!mounted || shuttingDown) return;
    _setNodeStatus('starting');
    _detachNode();
    final closing = runtime.close();
    setState(() {});
    await closing;
    if (mounted) await _startNode();
    if (mounted && node == null) throw StateError('Restart failed');
  }

  Future<void> _showRelaySettings() async {
    final preferences = prefs!;
    final current =
        preferences.getStringList('custom_relays_${widget.profile}') ??
        <String>[];
    Future<void> restoreNode() async {
      if (mounted && node == null) {
        await runtime.close();
        await _startNode();
      }
    }

    await Navigator.push(
      context,
      MaterialPageRoute<void>(
        builder: (_) => RelaySettingsPage(
          relays: current,
          enabled:
              preferences.getBool('custom_relays_enabled_${widget.profile}') ??
              true,
          setEnabled: (enabled) => _withRelayChange(() async {
            final previous =
                preferences.getBool(
                  'custom_relays_enabled_${widget.profile}',
                ) ??
                true;
            var saved = false;
            try {
              if (!await preferences.setBool(
                'custom_relays_enabled_${widget.profile}',
                enabled,
              )) {
                throw StateError('Save failed');
              }
              saved = true;
              await _restartForRelayChange();
            } catch (_) {
              if (saved) {
                try {
                  if (!await preferences.setBool(
                    'custom_relays_enabled_${widget.profile}',
                    previous,
                  )) {
                    throw StateError('Restore failed');
                  }
                  await restoreNode();
                } catch (e) {
                  debugPrint(
                    'Could not restore relay settings: ${e.runtimeType}',
                  );
                }
              }
              rethrow;
            }
          }),
          test: (url, token) => testRelay(url: url, token: token),
          add: (url, token) => _withRelayChange(() async {
            final normalized = Uri.parse(url).replace(path: '/').toString();
            if (current.contains(normalized)) {
              throw StateError('Duplicate relay');
            }
            final canonical = normalized;
            var saved = false;
            try {
              if (token != null) {
                await storage.write(
                  key: _relayTokenKey(canonical),
                  value: token,
                );
              }
              if (!await preferences.setStringList(
                'custom_relays_${widget.profile}',
                [...current, canonical],
              )) {
                throw StateError('Save failed');
              }
              saved = true;
              if (preferences.getBool(
                    'custom_relays_enabled_${widget.profile}',
                  ) ??
                  true) {
                await _restartForRelayChange();
              }
              current.add(canonical);
            } catch (_) {
              try {
                if (saved &&
                    !await preferences.setStringList(
                      'custom_relays_${widget.profile}',
                      current,
                    )) {
                  throw StateError('Restore failed');
                }
                await storage.delete(key: _relayTokenKey(canonical));
                await restoreNode();
              } catch (e) {
                debugPrint(
                  'Could not restore relay settings: ${e.runtimeType}',
                );
              }
              rethrow;
            }
            return canonical;
          }),
          readToken: (url) => storage.read(key: _relayTokenKey(url)),
          update: (oldUrl, url, token) => _withRelayChange(() async {
            final normalized = Uri.parse(url).replace(path: '/').toString();
            if (normalized != oldUrl && current.contains(normalized)) {
              throw StateError('Duplicate relay');
            }
            final oldToken = await storage.read(key: _relayTokenKey(oldUrl));
            final canonical = normalized;
            var saved = false;
            try {
              if (token == null) {
                await storage.delete(key: _relayTokenKey(canonical));
              } else {
                await storage.write(
                  key: _relayTokenKey(canonical),
                  value: token,
                );
              }
              final next = current
                  .map((item) => item == oldUrl ? canonical : item)
                  .toList();
              if (!await preferences.setStringList(
                'custom_relays_${widget.profile}',
                next,
              )) {
                throw StateError('Save failed');
              }
              saved = true;
              if (preferences.getBool(
                    'custom_relays_enabled_${widget.profile}',
                  ) ??
                  true) {
                await _restartForRelayChange();
              }
            } catch (_) {
              try {
                if (saved &&
                    !await preferences.setStringList(
                      'custom_relays_${widget.profile}',
                      current,
                    )) {
                  throw StateError('Restore failed');
                }
                if (canonical == oldUrl) {
                  if (oldToken == null) {
                    await storage.delete(key: _relayTokenKey(oldUrl));
                  } else {
                    await storage.write(
                      key: _relayTokenKey(oldUrl),
                      value: oldToken,
                    );
                  }
                } else {
                  await storage.delete(key: _relayTokenKey(canonical));
                }
                await restoreNode();
              } catch (e) {
                debugPrint(
                  'Could not restore relay settings: ${e.runtimeType}',
                );
              }
              rethrow;
            }
            if (canonical != oldUrl) {
              try {
                await storage.delete(key: _relayTokenKey(oldUrl));
              } catch (_) {
                debugPrint('Could not delete an unused relay token');
              }
            }
            current[current.indexOf(oldUrl)] = canonical;
            return canonical;
          }),
          remove: (url) => _withRelayChange(() async {
            final next = current.where((item) => item != url).toList();
            if (!await preferences.setStringList(
              'custom_relays_${widget.profile}',
              next,
            )) {
              throw StateError('Save failed');
            }
            try {
              if (preferences.getBool(
                    'custom_relays_enabled_${widget.profile}',
                  ) ??
                  true) {
                await _restartForRelayChange();
              }
            } catch (_) {
              try {
                if (!await preferences.setStringList(
                  'custom_relays_${widget.profile}',
                  current,
                )) {
                  throw StateError('Restore failed');
                }
                await restoreNode();
              } catch (e) {
                debugPrint(
                  'Could not restore relay settings: ${e.runtimeType}',
                );
              }
              rethrow;
            }
            current.remove(url);
            try {
              await storage.delete(key: _relayTokenKey(url));
            } catch (_) {
              debugPrint('Could not delete an unused relay token');
            }
          }),
        ),
      ),
    );
  }

  void _showMyDeviceDialog() {
    if (_deviceCodeRoute?.isActive == true) return;
    if (runtime.lanDiscovery) unawaited(node!.discoverLan());
    final id = node!.id();
    final navigator = Navigator.of(context, rootNavigator: true);
    String? copyStatus;
    final route = DialogRoute<void>(
      context: context,
      themes: InheritedTheme.capture(from: context, to: navigator.context),
      barrierColor:
          DialogTheme.of(context).barrierColor ??
          Theme.of(context).dialogTheme.barrierColor ??
          Colors.black54,
      traversalEdgeBehavior: TraversalEdgeBehavior.closedLoop,
      builder: (context) => StatefulBuilder(
        builder: (context, update) => AlertDialog(
          title: Text(t.deviceCode),
          scrollable: true,
          content: SizedBox(
            width: 380,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(t.showDeviceCode),
                const SizedBox(height: 12),
                Center(
                  child: SizedBox.square(
                    dimension: 192,
                    child: QrImageView(
                      data: 'vela:1:$id',
                      backgroundColor: Colors.white,
                      semanticsLabel: t.deviceCode,
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                SelectableText.rich(
                  TextSpan(
                    children: [
                      TextSpan(
                        text: id.substring(0, 8),
                        style: const TextStyle(fontWeight: FontWeight.bold),
                      ),
                      TextSpan(text: id.substring(8, id.length - 8)),
                      TextSpan(
                        text: id.substring(id.length - 8),
                        style: const TextStyle(fontWeight: FontWeight.bold),
                      ),
                    ],
                  ),
                  key: const ValueKey('device-id'),
                  style: Theme.of(context).textTheme.bodySmall
                      ?.copyWith(fontFamily: 'monospace'),
                ),
                if (copyStatus != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: Semantics(
                      liveRegion: true,
                      child: Text(copyStatus!),
                    ),
                  ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: Text(t.close),
            ),
            FilledButton.icon(
              onPressed: () async {
                String message;
                try {
                  await Clipboard.setData(ClipboardData(text: id));
                  message = t.deviceCodeCopied;
                } catch (_) {
                  message = t.copyDeviceCodeFailed;
                }
                if (context.mounted) update(() => copyStatus = message);
              },
              icon: const Icon(Icons.copy_rounded, size: 18),
              label: Text(t.copyDeviceCode),
            ),
          ],
        ),
      ),
    );
    _deviceCodeRoute = route;
    unawaited(
      navigator.push(route).whenComplete(() {
        if (identical(_deviceCodeRoute, route)) _deviceCodeRoute = null;
      }),
    );
  }

  Future<void> _prepareAndSend(
    Future<PreparedTransfer?> Function() prepare, {
    String? id,
    bool clipboard = false,
    PendingShare? share,
  }) async {
    if (_sendUnavailable || activeSendOperations != 0) {
      return;
    }
    final revision = id == null ? null : pairedDevices?.pairingRevisionFor(id);
    await _duringSendSelection(() async {
      PreparedTransfer? content;
      try {
        content = await prepare();
      } catch (e) {
        debugPrint('Could not prepare content: ${e.runtimeType}');
        if (mounted) {
          _message(
            sendErrorMessage(
              e,
              transferStarted: false,
              clipboard: clipboard,
              shared: share != null,
              translations: t,
            ),
            kind: NoticeKind.error,
          );
        }
      }
      if (content == null) return;
      final target =
          id ??
          await _chooseHomePeer(
            clipboard
                ? _sendReceiptContent(content)
                : _preparedContentName(content),
          );
      if (target == null ||
          !mounted ||
          !peers.containsKey(target) ||
          (id != null && !_canSendTo(id, revision))) {
        await _cleanupPrepared(content);
        return;
      }
      await _send(target, _sendDeviceName(target), _createSendSession(content));
    });
  }

  Future<T> _duringSendSelection<T>(Future<T> Function() action) async {
    setState(() => activeSendOperations++);
    _workChanged();
    try {
      return await action();
    } finally {
      if (mounted) {
        setState(() => activeSendOperations--);
        _workChanged();
      } else {
        activeSendOperations--;
      }
    }
  }

  Future<PreparedTransfer?> _pickFiles({bool media = false}) async {
    final picked = await FilePicker.pickFiles(
      type: media ? FileType.media : FileType.any,
    );
    if (picked.any((file) => file.path == null)) {
      throw StateError(t.fileUnavailable);
    }
    final paths = picked.map((file) => file.path!).toList();
    if (paths.isEmpty) return null;
    if (paths.length > 100) throw StateError(t.tooManyFiles);
    return PreparedTransfer(paths: paths);
  }

  Future<PreparedTransfer> _writeTemporaryContent(
    List<int> bytes,
    TransferKind kind, {
    bool clipboard = false,
    PendingShare? share,
    String? textPreview,
  }) async {
    final dir = await getTemporaryDirectory();
    await dir.create(recursive: true);
    final file = File(
      '${dir.path}/vela_${DateTime.now().microsecondsSinceEpoch}.${kind == TransferKind.image ? 'png' : 'txt'}',
    );
    try {
      await file.writeAsBytes(bytes, flush: true);
      return PreparedTransfer(
        paths: [file.path],
        ownedTemporaryPaths: [file.path],
        kind: kind,
        fromClipboard: clipboard,
        share: share,
        textPreview: textPreview,
      );
    } catch (_) {
      if (await file.exists()) await file.delete();
      rethrow;
    }
  }

  Future<PreparedTransfer> _materializeUris(
    List<String> uris, {
    TransferKind kind = TransferKind.file,
    bool clipboard = false,
    PendingShare? share,
    bool Function()? isCancelled,
  }) async {
    final paths = <String>[];
    try {
      for (final uri in uris) {
        if (isCancelled?.call() == true) {
          throw StateError('[vela:cancelled] sharing service stopped');
        }
        final path = await clipboardChannel.invokeMethod<String>(
          'materialize',
          {'uri': uri},
        );
        if (path == null) {
          throw StateError(
            clipboard ? t.readClipboardFailed : t.readSharedFailed,
          );
        }
        paths.add(path);
      }
      return PreparedTransfer(
        paths: paths,
        ownedTemporaryPaths: paths,
        kind: kind,
        fromClipboard: clipboard,
        share: share,
      );
    } catch (_) {
      if (paths.isNotEmpty) {
        await _cleanupPrepared(
          PreparedTransfer(paths: paths, ownedTemporaryPaths: paths),
        );
      }
      rethrow;
    }
  }

  Future<PreparedTransfer> _prepareShare(
    PendingShare share, {
    bool Function()? isCancelled,
  }) {
    if (share.paths != null) {
      return Future.value(PreparedTransfer(paths: share.paths!, share: share));
    }
    if (share.uris case final uris?) {
      return _materializeUris(uris, share: share, isCancelled: isCancelled);
    }
    return _writeTemporaryContent(
      utf8.encode(share.text!),
      share.typed ? TransferKind.typedText : TransferKind.text,
      share: share,
    );
  }

  Future<PreparedTransfer> _prepareClipboard() async {
    final (:files, :image, :text) = await clipboard.read();
    if (files.isNotEmpty) {
      if (files.length != 1) throw StateError(t.singleClipboardFile);
      if (files.single.startsWith('content:')) {
        return _materializeUris(
          files,
          kind: TransferKind.clipboardFile,
          clipboard: true,
        );
      }
      return PreparedTransfer(
        paths: files,
        kind: TransferKind.clipboardFile,
        fromClipboard: true,
      );
    }
    if (image != null) {
      return _writeTemporaryContent(image, TransferKind.image, clipboard: true);
    }
    if (text == null || text.isEmpty) throw StateError(t.emptyClipboard);
    return _writeTemporaryContent(
      utf8.encode(text),
      TransferKind.text,
      clipboard: true,
      textPreview: _textPreview(text, 240),
    );
  }

  String _fileSummary(String? first, int count) {
    final total = t.filesCount(count);
    if (first == null) return total;
    return count == 1 ? first : '$total · $first';
  }

  String _fileContentName(List<String> paths) =>
      _fileSummary(File(paths.first).uri.pathSegments.last, paths.length);

  String _sharedContentName(
    PendingShare share, [
    List<String> names = const [],
  ]) => switch ((share.paths, share.uris)) {
    (final paths?, _) => _fileContentName(paths),
    (_, final uris?) => _fileSummary(names.firstOrNull, uris.length),
    _ => t.textContent,
  };

  String _preparedContentName(PreparedTransfer content) =>
      content.displayName ??
      switch (content.kind) {
        TransferKind.text => t.clipboardText,
        TransferKind.typedText => t.textContent,
        TransferKind.image => t.clipboardImage,
        _ => _fileContentName(content.paths),
      };

  String _sendReceiptContent(PreparedTransfer content) {
    final preview = (content.share?.text ?? content.textPreview)?.trim();
    if (preview != null && preview.isNotEmpty) {
      return _textPreview(preview.replaceAll(RegExp(r'\s+'), ' '), 80);
    }
    return _preparedContentName(content);
  }

  String _textPreview(String text, int limit) {
    final runes = text.trim().runes.take(limit + 1).toList();
    return runes.length <= limit
        ? String.fromCharCodes(runes)
        : '${String.fromCharCodes(runes.take(limit))}…';
  }

  Future<List<String>> _sharedItemNames(List<String> uris) async {
    try {
      final names = await const MethodChannel('vela/files')
          .invokeListMethod<String?>('itemNames', {'sources': uris});
      return names?.whereType<String>().toList() ?? [];
    } catch (e) {
      debugPrint('Could not read shared item names: ${e.runtimeType}');
      return [];
    }
  }

  Future<List<String>>? _itemNamesForShare(PendingShare share) {
    final uris = share.uris;
    return uris == null
        ? null
        : _shareItemNames[share] ??= _sharedItemNames(uris);
  }

  Future<void> _chooseAndSendShare(PendingShare share) async {
    if (_sendUnavailable || activeSendOperations != 0) return;
    final id = await _duringSendSelection(
      () => _choosePeer(
        _sharedContentName(share),
        share: share,
        itemNames: _itemNamesForShare(share),
      ),
    );
    if (id != null && mounted) await _sendShare(id, share);
  }

  Future<void> _sendShare(String id, PendingShare share) =>
      _prepareAndSend(() => _prepareShare(share), id: id, share: share);

  Future<void> _cleanupPrepared(PreparedTransfer content) async {
    try {
      await content.deleteOwnedTemporaryFiles();
    } catch (e) {
      _recordDiagnosticEvent('cleanupFailed', failure: _transferFailure(e));
      debugPrint('Could not remove temporary content: ${e.runtimeType}');
    }
  }

  Future<void> _releaseShare(PendingShare share) async {
    if (_dropResources.remove(share) case final drop?) {
      await _releaseDrop(drop.bookmarks, drop.files);
    }
    if (_stagedShares.remove(share) case final staged?) {
      await _cleanupPrepared(staged);
    }
    if (Platform.isMacOS && share.stage != null) {
      try {
        await shareChannel.invokeMethod<void>('cleanup', {
          'stage': share.stage,
        });
      } catch (e) {
        _recordDiagnosticEvent('cleanupFailed', failure: _transferFailure(e));
        debugPrint('Could not remove shared content: ${e.runtimeType}');
      }
    }
    await _takePendingShare();
  }

  SendSession _createSendSession(PreparedTransfer content) => SendSession(
    content,
    releaseSource: content.share == null
        ? null
        : () => _releaseShare(content.share!),
  );

  Future<void> _discardPreparedSendFiles(SendSession session) async {
    try {
      await session.discardPreparedFiles();
    } catch (e) {
      _recordDiagnosticEvent('cleanupFailed', failure: _transferFailure(e));
      debugPrint('Could not remove temporary content: ${e.runtimeType}');
    }
  }

  Future<void> _releaseSendSession(SendSession session) async {
    try {
      await session.release();
    } catch (error) {
      _recordDiagnosticEvent('cleanupFailed', failure: _transferFailure(error));
      debugPrint('Could not release send content: ${error.runtimeType}');
    }
  }

  bool _canSendTo(String id, Object? revision) =>
      peers.containsKey(id) &&
      (pairedDevices?.isCurrentPairingRevision(id, revision) ?? false);

  bool get _sendUnavailable => _failedSend != null || !_canResumeSend;

  Future<void> _discardFailedSend(SendRetry retry) async {
    if (!identical(_failedSend?.retry, retry)) return;
    final session = retry.take();
    if (session == null) return;
    setState(() {
      _failedSend = null;
      if (identical(pendingShare, session.content.share)) pendingShare = null;
    });
    _workChanged();
    await _releaseSendSession(session);
  }

  bool get _canResumeSend =>
      node != null &&
      !_deviceActionsBlocked &&
      !changingRelay &&
      !shuttingDown &&
      !updates.installing;

  Future<void> _resumeFailedSend({
    bool chooseDevice = false,
    String? replacement,
  }) async {
    final failed = _failedSend;
    if (failed == null || !_canResumeSend) return;
    final target = chooseDevice
        ? await _duringSendSelection(
            () => _choosePeer(
              _preparedContentName(failed.content),
              prepared: failed.content,
            ),
          )
        : replacement ?? failed.peer;
    if (target == failed.peer && failed.uncertain && mounted) {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text(t.transferResultUnknown),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: Text(t.cancel),
            ),
            FilledButton(
              key: const ValueKey('confirm-unknown-retry'),
              onPressed: () => Navigator.pop(context, true),
              child: Text(t.retry),
            ),
          ],
        ),
      );
      if (confirmed != true) return;
    }
    if (target == null ||
        !mounted ||
        !_canResumeSend ||
        !identical(_failedSend?.retry, failed.retry) ||
        !peers.containsKey(target) ||
        (!chooseDevice &&
            replacement == null &&
            !_canSendTo(target, failed.revision))) {
      return;
    }
    final session = failed.retry.take();
    if (session == null) return;
    setState(() => _failedSend = null);
    await _send(target, _sendDeviceName(target), session);
  }

  Future<void> _send(
    String id,
    String name,
    SendSession session, {
    bool confirmedShare = false,
    String? serviceRequest,
    void Function(String)? onFailure,
  }) async {
    final content = session.content;
    final share = content.share;
    final revision = pairedDevices?.pairingRevisionFor(id);
    var transferStarted = false;
    DiagnosticOperation? sendDiagnostic;
    TransferJob? sendingJob;
    var sendCompleted = false;
    var delivered = false;
    var declined = false;
    var resultUnknown = false;
    String? resultMessage;
    var resultKind = NoticeKind.success;
    SendRetry? retry;
    activeSendOperations++;
    _workChanged();
    try {
      if (!mounted) return;
      if (_cancelledConfirmedRequests.contains(serviceRequest)) {
        throw StateError('[vela:cancelled] sharing service stopped');
      }
      if (!_canResumeSend || (!confirmedShare && _failedSend != null)) {
        throw StateError(t.transferBusy);
      }
      if (!_canSendTo(id, revision)) throw StateError(t.sendDeviceChanged);
      final path = content.paths.first;
      if (!await File(path).exists()) throw StateError(t.fileUnavailable);
      if (!mounted) return;
      if (_cancelledConfirmedRequests.contains(serviceRequest)) {
        throw StateError('[vela:cancelled] sharing service stopped');
      }
      if (!_canResumeSend || (!confirmedShare && _failedSend != null)) {
        throw StateError(t.transferBusy);
      }
      if (!_canSendTo(id, revision)) throw StateError(t.sendDeviceChanged);
      final contentName = _preparedContentName(content);
      sendingJob = _beginTransfer(
        target: name,
        contentName: contentName,
        peerType: peerTypes[id],
      );
      if (serviceRequest != null) _confirmedServiceJob = sendingJob;
      setState(() {
        contentOperationActive = true;
        activity = t.connectingTo(name);
        receivedPath = null;
      });
      transferStarted = true;
      sendDiagnostic = _beginDiagnosticOperation('sendStarted', peer: id);
      delivered = await sendingJob.submit(
        peerId: id,
        paths: content.paths,
        kind: content.paths.length > 1
            ? TransferKind.batch.wireName
            : content.kind.wireName,
      );
      if (serviceRequest != null) _confirmedServiceJob = null;
      sendCompleted = true;
      _recordDiagnosticEvent(
        delivered ? 'sent' : 'queued',
        peer: id,
        operation: sendDiagnostic,
        count: content.paths.length,
      );
      if (mounted) {
        final message = delivered ? t.sentTo(name) : t.queuedFor(name);
        setState(() {
          hasTransferred = delivered;
          activity = message;
          _showSendReceipt(message, content, sent: delivered);
          if (identical(pendingShare, share)) pendingShare = null;
        });
        unawaited(presenceController.readCurrentSnapshot());
        resultMessage = message;
      }
      await _releaseSendSession(session);
    } catch (e) {
      debugPrint('Send failed: ${e.runtimeType}');
      if (mounted) {
        setState(() => activity = null);
        final failure = _transferFailure(e);
        resultUnknown = failure == TransferFailure.resultUnknown;
        final cancelled =
            !resultUnknown &&
            (cancelling || failure == TransferFailure.cancelled);
        declined =
            !cancelled &&
            transferStarted &&
            failure == TransferFailure.declined;
        if (transferStarted) {
          _recordDiagnosticEvent(
            resultUnknown
                ? 'sendUnknown'
                : cancelled
                ? 'sendCancelled'
                : 'sendFailed',
            peer: id,
            operation: sendDiagnostic,
            failure: cancelled ? TransferFailure.cancelled : failure,
          );
        }
        resultMessage = cancelled
            ? t.transferCancelled
            : declined
            ? t.sendDeclinedBy(name)
            : sendErrorMessage(
                e,
                transferStarted: transferStarted,
                clipboard: content.fromClipboard,
                shared: share != null,
                translations: t,
              );
        resultKind = cancelled ? NoticeKind.info : NoticeKind.error;
        if (declined) {
          setState(() {
            _showSendReceipt(resultMessage!, content, sent: false);
            if (identical(pendingShare, share)) pendingShare = null;
          });
        } else if (!cancelled &&
            failure != TransferFailure.sourceChanged &&
            transferStarted &&
            !sendCompleted &&
            _failedSend == null &&
            !shuttingDown) {
          retry = session.allowRetry();
        }
      }
    } finally {
      activeSendOperations--;
      _workChanged();
      if (!sendCompleted) sendingJob?.cancel();
      if (identical(activeTransfer, sendingJob)) activeTransfer = null;
      if (delivered) {
        _updateDesktopStatus('transferCompleted', false);
      } else if (transferStarted) {
        _setTransferring(false);
      }
      if (declined) {
        await _releaseSendSession(session);
      } else if (retry == null && !sendCompleted) {
        await _discardPreparedSendFiles(session);
      }
      if (mounted) {
        final retryOffer = retry;
        if (transferStarted) {
          setState(() {
            contentOperationActive = false;
            if (retryOffer != null) {
              _failedSend = (
                peer: id,
                revision: revision,
                message: resultMessage!,
                uncertain: resultUnknown,
                content: content,
                retry: retryOffer,
              );
            }
          });
        }
        if (transferStarted || confirmedShare) {
          _finishSystemTransfer(resultMessage, completed: delivered);
        }
        if (resultMessage != null) {
          if (!sendCompleted) onFailure?.call(resultMessage);
          if (!sendCompleted && !declined && retryOffer == null) {
            _message(resultMessage, kind: resultKind);
          } else {
            lastMessage = resultMessage;
          }
        }
      } else if (retry != null) {
        await _releaseSendSession(session);
      }
    }
  }

  Future<void> _removeHistory(
    Iterable<TransferRecord> records, {
    bool deleteFiles = false,
  }) async {
    final failed = await historyStore.remove(
      records,
      deleteFiles: deleteFiles,
      deleteFile: receivedStorage.delete,
    );
    if (failed) throw StateError(t.deleteFilesFailed);
  }

  Future<void> _openLink(String url) async {
    try {
      await const MethodChannel('vela/files')
          .invokeMethod<void>('openUrl', {'url': url});
    } catch (_) {
      if (mounted) _message(t.openLinkFailed, kind: NoticeKind.error);
    }
  }

  void _openTroubleshootingGuide() {
    const repository = 'https://github.com/AbyssSkb/Vela/blob/main';
    final guide = t.localeName.startsWith('zh')
        ? '$repository/README.zh-CN.md#${Uri.encodeComponent('故障排查')}'
        : '$repository/docs/user-guide.md#troubleshooting';
    unawaited(_openLink(guide));
  }

  Future<void> _showTextContent(
    String text, {
    HistoryKind? kind,
    String? sender,
  }) async {
    final link = detectHttpLink(text);
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    kind == HistoryKind.text ? t.historyText : t.textContent,
                  ),
                  if (sender != null)
                    Text(
                      t.historyReceivedFrom(sender),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.bodyMedium,
                    ),
                ],
              ),
            ),
            IconButton(
              tooltip: t.close,
              onPressed: () => Navigator.pop(context),
              icon: const Icon(Icons.close_rounded),
            ),
          ],
        ),
        content: SizedBox(
          width: 400,
          child: SingleChildScrollView(child: SelectableText(text)),
        ),
        actions: [
          if (link != null)
            TextButton(
              onPressed: () => _openLink(link),
              child: Text(t.openLink),
            ),
          FilledButton(
            onPressed: () async {
              try {
                await Clipboard.setData(ClipboardData(text: text));
                if (context.mounted) {
                  Navigator.pop(context);
                  _message(t.historyCopied, kind: NoticeKind.success);
                }
              } catch (_) {
                if (context.mounted)
                  _message(t.historyCopyFailed, kind: NoticeKind.error);
              }
            },
            child: Text(t.historyCopy),
          ),
        ],
      ),
    );
  }

  Future<void> _openHistory(TransferRecord record) async {
    final reference = record.fileReference;
    if (reference == null || !await _receivedExists(reference)) {
      _message(t.historyMissing, kind: NoticeKind.error);
      return;
    }
    if (record.kind.canRestoreFolder) {
      await restoreReceivedFolder(reference);
      return;
    }
    if (!record.kind.isText) {
      await _openReceived(reference);
      return;
    }
    try {
      final text = await File(reference).readAsString();
      if (!mounted) return;
      await _showTextContent(text, kind: record.kind, sender: record.peer);
    } catch (_) {
      if (mounted) _message(t.openFailed, kind: NoticeKind.error);
    }
  }

  Future<void> _exportHistory(TransferRecord record) async {
    final reference = record.fileReference;
    if (reference == null || !await _receivedExists(reference)) {
      _message(t.historyMissing, kind: NoticeKind.error);
      return;
    }
    try {
      if (await receivedStorage.export(reference, record.name)) {
        _message(t.savedFile, kind: NoticeKind.success);
      }
    } catch (e) {
      debugPrint('Export failed: ${e.runtimeType}');
      if (mounted) _message(t.saveFileFailed, kind: NoticeKind.error);
    }
  }

  void _showOutbox() {
    ScaffoldMessenger.of(context).removeCurrentSnackBar();
    Navigator.push(
      context,
      MaterialPageRoute<void>(
        builder: (_) => OutboxPage(
          controller: _outbox,
          peerName: (id) =>
              peers.containsKey(id) ? _sendDeviceName(id) : t.device,
        ),
      ),
    );
  }

  HomeToolbarAction get _outboxAction => HomeToolbarAction(
    'outbox',
    _pendingCount == 0 ? t.outbox : t.queuedCount(_pendingCount),
    Icons.outbox_outlined,
    _showOutbox,
    key: const ValueKey('outbox'),
    buttonIcon: _pendingCount == 0
        ? null
        : Badge.count(
            count: _pendingCount,
            child: const Icon(Icons.outbox_outlined),
          ),
  );

  void _showHistory({String? batchId}) {
    ScaffoldMessenger.of(context).removeCurrentSnackBar();
    Navigator.push(
      context,
      MaterialPageRoute<void>(
        builder: (_) => TransferHistoryPage(
          records: historyStore.records,
          batchId: batchId,
          open: _openHistory,
          export: _exportHistory,
          remove: _removeHistory,
          copyFiles: (records) async {
            final references = <String>[];
            for (final record in records) {
              final reference = record.fileReference;
              if (reference == null || !await _receivedExists(reference)) {
                throw StateError(t.historyMissing);
              }
              references.add(reference);
            }
            try {
              await clipboard.writeFiles(references);
            } catch (_) {
              throw StateError(t.historyCopyFailed);
            }
          },
          openFolder: () => receivedStorage.openFolder(),
          reveal: (record) async {
            final reference = record.fileReference;
            if (reference == null || !await _receivedExists(reference)) {
              throw StateError(t.historyMissing);
            }
            await receivedStorage.openFolder(reference: reference);
          },
        ),
      ),
    );
  }

  void _message(
    String message, {
    NoticeKind kind = NoticeKind.info,
    String? detail,
    String? actionLabel,
    VoidCallback? onAction,
  }) {
    lastMessage = message;
    if (mounted) {
      final notice = showNotice(
        context,
        message,
        kind: kind,
        detail: detail,
        actionLabel: actionLabel,
        onAction: onAction,
      );
      setState(() => _messageNotice = notice);
      unawaited(
        notice.closed.then((_) {
          if (mounted && identical(_messageNotice, notice)) {
            setState(() => _messageNotice = null);
          }
        }),
      );
    }
  }

  Future<bool> _receivedExists(String reference) async {
    try {
      return await receivedStorage.exists(reference);
    } catch (_) {
      return false;
    }
  }

  Future<void> _openReceived(String reference) async {
    try {
      await receivedStorage.open(reference);
    } on PlatformException catch (e) {
      _message(
        e.code == 'no_app' ? t.openNoApp : t.openFailed,
        kind: NoticeKind.error,
      );
    } catch (e) {
      debugPrint('Open failed: ${e.runtimeType}');
      _message(t.openFailed, kind: NoticeKind.error);
    }
  }

  @override
  void dispose() {
    updates.removeListener(_updatesChanged);
    updates.dispose();
    _finishHomeSelection();
    _sendReceiptTimer?.cancel();
    if (folderJob != null) unawaited(folderJob!.cancel());
    if (Platform.isMacOS) {
      unawaited(
        backgroundChannel
            .invokeMethod<void>('setMacBackground', false)
            .catchError((Object e) {
              debugPrint(
                'Could not stop background receiving: ${e.runtimeType}',
              );
            }),
      );
    }
    for (final drop in _dropResources.values) {
      unawaited(_releaseDrop(drop.bookmarks, drop.files));
    }
    _dropResources.clear();
    for (final staged in _stagedShares.values) {
      unawaited(_cleanupPrepared(staged));
    }
    _stagedShares.clear();
    _queuedLocalShares.clear();
    WidgetsBinding.instance.removeObserver(this);
    if (Platform.isAndroid || Platform.isMacOS) {
      shareChannel.setMethodCallHandler(null);
    }
    if (Platform.isAndroid ||
        Platform.isMacOS ||
        DesktopPlatform.isWindowsOrLinux) {
      backgroundChannel.setMethodCallHandler(null);
    }
    progressTimer?.cancel();
    _receiveCanStart?.complete();
    _nodeActivity.detach();
    startupRetry?.cancel();
    presenceController.removeListener(_presenceChanged);
    presenceController.dispose();
    _outbox.dispose();
    disposed = true;
    if (_failedSend?.retry.take() case final session?) {
      unawaited(_releaseSendSession(session));
    }
    unawaited(runtime.dispose());
    super.dispose();
  }

  void _clearDeviceSelection() => setState(() {
    selectedPeers.clear();
    selectingPeers = false;
  });

  Widget _buildHomeToolbar(bool showingGraph, {required bool allowGraph}) =>
      HomeToolbar(
        selection: selectingPeers
            ? Row(
                children: [
                  IconButton(
                    tooltip: t.cancel,
                    onPressed: _clearDeviceSelection,
                    icon: const Icon(Icons.close_rounded),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      t.selectedCount(selectedPeers.length),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.titleLarge,
                    ),
                  ),
                  IconButton(
                    tooltip: t.selectAll,
                    onPressed: () =>
                        setState(() => selectedPeers.addAll(peers.keys)),
                    icon: const Icon(Icons.select_all_rounded),
                  ),
                  IconButton(
                    tooltip: t.removeDevice,
                    onPressed: _deviceActionsBlocked || selectedPeers.isEmpty
                        ? null
                        : _removeSelectedPeers,
                    icon: const Icon(Icons.delete_outline_rounded),
                  ),
                ],
              )
            : null,
        addDevice: peers.isEmpty
            ? null
            : HomeToolbarAction(
                'add',
                t.addDevice,
                Icons.add_rounded,
                node == null || _deviceActionsBlocked ? null : _addDevice,
                key: const ValueKey('add-device'),
              ),
        actions: [
          if (node != null && _pendingCount > 0) _outboxAction,
          if (peers.isNotEmpty) ...[
            HomeToolbarAction(
              'refresh',
              checkingPeers ? t.checking : t.refreshDevices,
              Icons.refresh_rounded,
              checkingPeers
                  ? null
                  : () => presenceController.requestPeerProbes(
                      userInitiated: true,
                    ),
              key: const ValueKey('refresh-devices'),
              buttonIcon: checkingPeers
                  ? const SizedBox(
                      key: ValueKey('manual-refresh-progress'),
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : null,
            ),
            if (allowGraph)
              HomeToolbarAction(
                'view',
                showingGraph ? t.showList : t.showGraph,
                showingGraph ? Icons.view_list_rounded : Icons.hub_outlined,
                () => _toggleDeviceView(showingGraph),
                key: const ValueKey('toggle-device-view'),
              ),
          ],
          if (peers.isNotEmpty)
            HomeToolbarAction(
              'select',
              t.selectDevices,
              Icons.checklist_rounded,
              _deviceActionsBlocked || _homeSend != null
                  ? null
                  : () => setState(() => selectingPeers = true),
              key: const ValueKey('select-devices'),
            ),
          if (node != null && peers.isNotEmpty)
            HomeToolbarAction(
              'device',
              t.deviceCode,
              Icons.qr_code_rounded,
              _showMyDeviceDialog,
              key: const ValueKey('show-device-code'),
            ),
          if (node != null)
            HomeToolbarAction(
              'history',
              t.transferHistory,
              Icons.history_rounded,
              _showHistory,
              key: const ValueKey('transfer-history'),
            ),
          if (node != null && _pendingCount == 0) _outboxAction,
        ],
        onSettings: node == null ? null : _showSettings,
      );

  bool get _deviceActionsBlocked =>
      contentOperationActive || outgoingPairingUiActive;

  List<HomeSendButton> _sendButtons() {
    final enabled =
        !_sendUnavailable &&
        activeSendOperations == 0 &&
        !selectingPeers &&
        pendingShare == null;
    return [
      HomeSendButton(
        key: const ValueKey('send-file'),
        label: t.files,
        icon: Icons.insert_drive_file_outlined,
        onPressed: enabled ? () => _chooseAndSend() : null,
      ),
      if (!Platform.isIOS)
        HomeSendButton(
          key: const ValueKey('send-folder'),
          label: t.folder,
          icon: Icons.folder_outlined,
          onPressed: enabled ? _chooseAndSendFolder : null,
        ),
      if (Platform.isAndroid || Platform.isIOS)
        HomeSendButton(
          key: const ValueKey('send-media'),
          label: t.media,
          icon: Icons.photo_library_outlined,
          onPressed: enabled ? () => _chooseAndSend(media: true) : null,
        ),
      HomeSendButton(
        key: const ValueKey('send-text'),
        label: t.textContent,
        icon: Icons.edit_outlined,
        onPressed: enabled ? _composeAndSendText : null,
      ),
      HomeSendButton(
        key: const ValueKey('send-clipboard'),
        label: t.clipboard,
        icon: Icons.content_paste_go_rounded,
        onPressed: enabled ? () => _chooseAndSend(clipboard: true) : null,
      ),
    ];
  }

  void _tapDevice(String id) {
    if (_homeSend != null) {
      if (!_sendUnavailable && peers.containsKey(id)) _finishHomeSelection(id);
    } else if (selectingPeers) {
      _togglePeerSelection(id);
    } else {
      _showDeviceDetails(id);
    }
  }

  GlobalKey? _dropTargetKey(String id) => DesktopPlatform.isDesktop
      ? _dropTargets.putIfAbsent(id, GlobalKey.new)
      : null;

  List<Widget> _deviceSlivers(bool showingGraph, {required bool largeText}) {
    final colors = Theme.of(context).colorScheme;
    return [
      if (showingGraph)
        SliverLayoutBuilder(
          builder: (context, constraints) {
            final height =
                (constraints.viewportMainAxisExtent -
                        constraints.precedingScrollExtent -
                        32)
                    .clamp(100.0, double.infinity);
            return SliverToBoxAdapter(
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  minHeight:
                      (constraints.viewportMainAxisExtent -
                              constraints.precedingScrollExtent)
                          .clamp(0.0, double.infinity),
                ),
                child: Center(
                  child: Padding(
                    padding: const EdgeInsets.only(bottom: 32),
                    child: Semantics(
                      label: t.graphPairedDevicesHint,
                      child: DeviceGraph(
                        availableHeight: height,
                        minimumScale: .5,
                        peers: peers.keys.toList(),
                        selfName: deviceName,
                        selfLabel: t.myDevice,
                        selfIcon: _iconForType(deviceType),
                        name: _homeSend == null
                            ? peerState.displayName
                            : _sendDeviceName,
                        icon: _deviceIcon,
                        presence: _presenceIcon,
                        selected: selectedPeers,
                        selecting: selectingPeers,
                        onSelfTap: _showMyDeviceDialog,
                        enabled: !_deviceActionsBlocked,
                        onTap: _tapDevice,
                        onLongPress: _togglePeerSelection,
                        dropTargetKey: _dropTargetKey,
                      ),
                    ),
                  ),
                ),
              ),
            );
          },
        )
      else
        SliverLayoutBuilder(
          builder: (context, constraints) {
            final cards = SliverChildBuilderDelegate((context, index) {
              final id = peers.keys.elementAt(index);
              final name = peerState.displayName(id);
              return Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Material(
                  key: _dropTargetKey(id),
                  color: selectedPeers.contains(id)
                      ? colors.secondaryContainer
                      : colors.surfaceContainerLow,
                  borderRadius: BorderRadius.circular(18),
                  child: ListTile(
                    key: ValueKey('peer-$id'),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(18),
                    ),
                    leading: largeText
                        ? null
                        : Icon(_deviceIcon(id), color: colors.primary),
                    title: Text(
                      name,
                      maxLines: largeText ? null : 1,
                      overflow: largeText ? null : TextOverflow.ellipsis,
                      style: const TextStyle(fontWeight: FontWeight.w600),
                    ),
                    subtitle: switch (peerState.distinguishingCode(id)) {
                      final code? when _homeSend != null => Text(
                        code,
                        maxLines: 2,
                      ),
                      _ => null,
                    },
                    trailing: selectingPeers
                        ? Semantics(
                            label: peerState.displayName(id),
                            child: Checkbox(
                              value: selectedPeers.contains(id),
                              onChanged: _deviceActionsBlocked
                                  ? null
                                  : (_) => _togglePeerSelection(id),
                            ),
                          )
                        : Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              _presenceIcon(id),
                              if (!largeText) ...[
                                const SizedBox(width: 14),
                                Icon(
                                  _homeSend == null
                                      ? Icons.chevron_right_rounded
                                      : Icons.send_rounded,
                                  color: colors.onSurfaceVariant,
                                ),
                              ],
                            ],
                          ),
                    onLongPress: _deviceActionsBlocked
                        ? null
                        : () => _togglePeerSelection(id),
                    onTap: _deviceActionsBlocked ? null : () => _tapDevice(id),
                  ),
                ),
              );
            }, childCount: peers.length);
            if (_homeSend == null &&
                DesktopPlatform.isDesktop &&
                !largeText &&
                constraints.crossAxisExtent >= 512) {
              return SliverGrid(
                delegate: cards,
                gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
                  maxCrossAxisExtent: 360,
                  crossAxisSpacing: 12,
                  mainAxisExtent: 64,
                ),
              );
            }
            return SliverList(delegate: cards);
          },
        ),
      if (!showingGraph) const SliverToBoxAdapter(child: SizedBox(height: 32)),
    ];
  }

  Widget _buildDeviceViewport(BuildContext context, BoxConstraints viewport) {
    final largeText = HomeSendButton.usesLargeLabels(context);
    if (_homeSend != null) return _buildHomeRecipientPicker(largeText);
    final wide = viewport.maxWidth >= 700;
    final desktop = DesktopPlatform.isDesktop;
    final sideBySide = wide && !desktop;
    final compactHeader = wide && viewport.maxHeight < 500 && !Platform.isMacOS;
    final headerTop = Platform.isMacOS
        ? 44.0
        : compactHeader
        ? 4.0
        : 24.0;
    final headerBottom = compactHeader ? 4.0 : 12.0;
    final deviceHeight = viewport.maxHeight - headerTop - 48 - headerBottom;
    if (node != null && automaticGraph == null) {
      automaticGraph = viewport.maxWidth >= 640 && deviceHeight >= 360;
    }
    final showingGraph =
        !largeText &&
        (deviceView == 'graph' ||
            (deviceView == null && automaticGraph == true));
    final actions = _sendButtons();
    final maximumActionWidth = desktop ? 456.0 : double.infinity;
    final minimumActionWidth = largeText
        ? HomeSendButton.minimumLargeLabelWidth(context, actions)
        : null;
    return CustomScrollView(
      physics: const ClampingScrollPhysics(),
      slivers: [
        SliverPadding(
          padding: EdgeInsets.fromLTRB(24, headerTop, 24, headerBottom),
          sliver: SliverToBoxAdapter(
            child: _buildHomeToolbar(showingGraph, allowGraph: !largeText),
          ),
        ),
        if (node == null && error == null)
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.all(32),
              child: Column(
                children: [
                  const CircularProgressIndicator(),
                  const SizedBox(height: 16),
                  Semantics(liveRegion: true, child: Text(t.startingVela)),
                ],
              ),
            ),
          )
        else if (node == null)
          const SliverToBoxAdapter()
        else if (peers.isEmpty)
          EmptyDevicesSliver(
            onAddDevice: _deviceActionsBlocked ? null : _addDevice,
            onShowCode: _showMyDeviceDialog,
          )
        else
          SliverLayoutBuilder(
            builder: (context, constraints) => SliverToBoxAdapter(
              child: SizedBox(
                height: math.max(
                  HomeResponsiveLayout.minimumHeight(
                    wide: sideBySide,
                    count: actions.length,
                    largeText: largeText,
                    width: math.min(viewport.maxWidth - 48, maximumActionWidth),
                    minimumActionWidth: minimumActionWidth,
                  ),
                  constraints.viewportMainAxisExtent -
                      constraints.precedingScrollExtent,
                ),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 24),
                  child: HomeResponsiveLayout(
                    wide: sideBySide,
                    largeText: largeText,
                    minimumActionWidth: minimumActionWidth,
                    maximumActionWidth: maximumActionWidth,
                    actions: actions,
                    devices: CustomScrollView(
                      key: const ValueKey('home-devices'),
                      physics: const ClampingScrollPhysics(),
                      slivers: _deviceSlivers(
                        showingGraph,
                        largeText: largeText,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }

  bool get _hasLiveActivity =>
      outgoingPairingUiActive || (contentOperationActive && activity != null);

  Widget? _buildActivityNotice() {
    final colors = Theme.of(context).colorScheme;
    return _hasLiveActivity
        ? ActivityNotice(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    SizedBox(
                      width: 20,
                      height: 20,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: colors.onSecondaryContainer,
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Semantics(
                            liveRegion: true,
                            child: Text(
                              cancelling
                                  ? t.cancelling
                                  : contentOperationActive && activity != null
                                  ? activity!
                                  : t.connectingPair,
                              key: const ValueKey('activity-status'),
                              maxLines: contentOperationActive ? 2 : null,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          if (activeTransfer != null &&
                              sendingTo != null &&
                              notificationContentName != null)
                            Text(
                              notificationContentName!,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: Theme.of(context).textTheme.bodySmall,
                            ),
                        ],
                      ),
                    ),
                    if (contentOperationActive && connectionRoute.isNotEmpty)
                      Tooltip(
                        message: connectionRoute == 'direct'
                            ? t.directConnection
                            : t.relayConnection,
                        child: Icon(
                          connectionRoute == 'direct'
                              ? Icons.link_rounded
                              : Icons.cloud_outlined,
                          key: const ValueKey('transfer-path'),
                          size: 20,
                        ),
                      ),
                    if (contentOperationActive)
                      IconButton(
                        key: const ValueKey('cancel-transfer'),
                        tooltip: t.cancel,
                        onPressed: cancelling ? null : _cancelTransfer,
                        icon: const Icon(Icons.close_rounded),
                      ),
                    if (outgoingPairingUiActive)
                      IconButton(
                        key: const ValueKey('cancel-pairing'),
                        tooltip: t.cancel,
                        onPressed: _cancelPairing,
                        icon: const Icon(Icons.close_rounded),
                      ),
                  ],
                ),
                if (contentOperationActive && transferProgress != null) ...[
                  const SizedBox(height: 14),
                  ClipRRect(
                    borderRadius: BorderRadius.circular(8),
                    child: LinearProgressIndicator(value: transferProgress),
                  ),
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          '${_size(transferredBytes)} / ${_size(totalBytes)} · ${(transferProgress! * 100).floor()}%',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: colors.onSecondaryContainer.withValues(
                              alpha: .75,
                            ),
                          ),
                        ),
                      ),
                      if (hasTransferred &&
                          transferRate?.bytesPerSecond != null) ...[
                        const SizedBox(width: 8),
                        Text(
                          '${_size(transferRate!.bytesPerSecond!.round())}/s',
                          key: const ValueKey('transfer-speed'),
                          style: TextStyle(
                            color: colors.onSecondaryContainer.withValues(
                              alpha: .75,
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                ],
              ],
            ),
          )
        : _homeSend != null
        ? null
        : _failedSend != null
        ? _buildSendRetryNotice()
        : pendingShare != null
        ? ActivityNotice(child: _buildPendingShareNotice(pendingShare!))
        : _buildSendReceipt() ?? _buildHomeStatusNotice();
  }

  Widget? _buildHomeStatusNotice() {
    if (_messageNotice != null) return null;
    final background = _backgroundSetting;
    if (error != null) {
      return ActivityNotice(
        error: true,
        child: NoticePrompt(
          title: t.startupFailed,
          actions: [
            TextButton(onPressed: _showDiagnostics, child: Text(t.diagnostics)),
            if (background != null)
              TextButton(
                onPressed: _showBackgroundSettings,
                child: Text(t.backgroundReceiving),
              ),
            FilledButton(onPressed: _retryFromUI, child: Text(t.retry)),
          ],
        ),
      );
    }
    final availability = _backgroundAvailability;
    if (background == null ||
        availability == null ||
        node == null ||
        peers.isEmpty) {
      return null;
    }
    final notificationIssue = background.alertIssue(
      availability.enabled,
      availability.status,
      manual: availability.manualAlerts,
    );
    if (notificationIssue == null &&
        !background.needsAttention(availability.enabled, availability.status)) {
      return null;
    }
    final message =
        notificationIssue?.message(t) ??
        background.statusText(
          t,
          availability.enabled,
          availability.status,
          manual: false,
        );
    if (message == _dismissedBackgroundNotice) return null;
    void dismiss() => setState(() => _dismissedBackgroundNotice = message);
    return ActivityNotice(
      child: Row(
        key: const ValueKey('local-background-availability'),
        children: [
          Expanded(child: Semantics(liveRegion: true, child: Text(message))),
          if (notificationIssue != null)
            Semantics(
              identifier: 'incoming-notification-action',
              child: TextButton(
                key: const ValueKey('incoming-notification-action'),
                onPressed: _openingIncomingAlerts
                    ? null
                    : () => _enableIncomingAlerts(availability.status),
                child: Text(notificationIssue.action(t)),
              ),
            )
          else
            TextButton(
              onPressed: _showBackgroundSettings,
              child: Text(t.settings),
            ),
          IconButton(
            tooltip: t.close,
            onPressed: dismiss,
            icon: const Icon(Icons.close_rounded),
          ),
        ],
      ),
    );
  }

  Widget _buildHomeRecipientPicker(bool largeText) {
    final send = _homeSend!;
    Widget summary(String label) => PageStatus(
      icon: send.backToText ? Icons.notes_rounded : Icons.outbox_outlined,
      title: send.backToText ? t.pendingContent(t.textContent) : label,
      detail: send.backToText ? label : null,
    );
    return PageLayout(
      header: PageHeader(t.chooseDevice),
      body: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 20),
        child: CustomScrollView(
          key: const ValueKey('home-send-recipient'),
          slivers: [
            SliverList.list(
              children: [
                if (send.resolvedName case final future?)
                  FutureBuilder<String>(
                    future: future,
                    builder: (_, snapshot) =>
                        summary(snapshot.data ?? send.name),
                  )
                else
                  summary(send.name),
                if (send.backToText)
                  Padding(
                    padding: const EdgeInsets.only(top: 12),
                    child: Text(
                      t.tapRecipientToSend,
                      style: Theme.of(context).textTheme.bodyMedium,
                    ),
                  ),
                const SizedBox(height: 12),
              ],
            ),
            ..._deviceSlivers(false, largeText: largeText),
          ],
        ),
      ),
    );
  }

  void _showSendReceipt(
    String message,
    PreparedTransfer content, {
    required bool sent,
  }) {
    _clearSendReceipt();
    _sendReceipt = (
      message: message,
      content: _sendReceiptContent(content),
      sent: sent,
    );
    if (!MediaQuery.accessibleNavigationOf(context)) {
      _sendReceiptTimer = Timer(
        receiptDuration,
        () => setState(_clearSendReceipt),
      );
    }
  }

  void _clearSendReceipt() {
    _sendReceiptTimer?.cancel();
    _sendReceipt = null;
  }

  Widget? _buildSendReceipt() {
    final receipt = _sendReceipt;
    if (receipt == null || _messageNotice != null) return null;
    return ActivityNotice(
      child: Row(
        key: const ValueKey('send-receipt'),
        children: [
          Icon(
            receipt.sent
                ? Icons.check_circle_outline_rounded
                : Icons.info_outline_rounded,
            size: 20,
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Semantics(
              liveRegion: true,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    receipt.message,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                  Text(
                    receipt.content,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ],
              ),
            ),
          ),
          IconButton(
            tooltip: MaterialLocalizations.of(context).closeButtonTooltip,
            onPressed: () => setState(_clearSendReceipt),
            icon: const Icon(Icons.close_rounded),
          ),
        ],
      ),
    );
  }

  Widget _buildPendingShareNotice(PendingShare share) {
    _scheduleSharePresentation(share);
    final recipient = share.quickSendRecipient(peers.keys);
    final targetChanged =
        share.preferredPeer != null && !peers.containsKey(share.preferredPeer);
    final preview = share.text?.trim();
    return Column(
      key: const ValueKey('pending-share'),
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Semantics(
          liveRegion: true,
          child: FutureBuilder<List<String>>(
            future: _itemNamesForShare(share),
            builder: (context, snapshot) => Text(
              t.pendingContent(_sharedContentName(share, snapshot.data ?? [])),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ),
        if (preview != null && preview.isNotEmpty)
          Text(
            _textPreview(preview.replaceAll(RegExp(r'\s+'), ' '), 80),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: Theme.of(context).textTheme.bodySmall,
          ),
        if (targetChanged && peers.isNotEmpty)
          Text(t.originalSendDeviceUnavailable),
        OverflowBar(
          alignment: MainAxisAlignment.end,
          spacing: 8,
          children: [
            TextButton(
              onPressed: activeSendOperations != 0
                  ? null
                  : () {
                      if (!identical(pendingShare, share) ||
                          activeSendOperations != 0) {
                        return;
                      }
                      setState(() => pendingShare = null);
                      unawaited(_releaseShare(share));
                    },
              child: Text(t.cancelShare),
            ),
            if (share.preferredPeer != null &&
                recipient != null &&
                peers.length > 1)
              TextButton(
                onPressed: _sendUnavailable || activeSendOperations != 0
                    ? null
                    : () => _chooseAndSendShare(share),
                child: Text(t.chooseDevice),
              ),
            FilledButton(
              key: const ValueKey('choose-share-device'),
              onPressed: _sendUnavailable || activeSendOperations != 0
                  ? null
                  : () {
                      if (!identical(pendingShare, share)) return;
                      unawaited(
                        peers.isEmpty
                            ? _addDevice()
                            : recipient != null
                            ? _sendShare(recipient, share)
                            : _chooseAndSendShare(share),
                      );
                    },
              child: Text(
                activeSendOperations != 0
                    ? t.preparingSendContent
                    : peers.isEmpty
                    ? t.addDeviceAndContinue
                    : recipient != null
                    ? targetChanged
                          ? t.sendInsteadToDevice(_sendDeviceName(recipient))
                          : t.sendToDevice(_sendDeviceName(recipient))
                    : t.chooseDevice,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ],
        ),
      ],
    );
  }

  Widget _buildSendRetryNotice() {
    final failed = _failedSend!;
    final allowed = _canSendTo(failed.peer, failed.revision);
    final alternatives = peers.keys.where(
      (id) => !allowed || id != failed.peer,
    );
    final replacement = alternatives.singleOrNull;
    return ActivityNotice(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Semantics(
            liveRegion: true,
            child: Text(
              failed.uncertain
                  ? failed.message
                  : allowed
                  ? '${t.sendFailedTo(_sendDeviceName(failed.peer))} ${failed.message}'
                  : t.originalSendDeviceUnavailable,
              maxLines: failed.uncertain ? null : 2,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          Text(
            _sendReceiptContent(failed.content),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: Theme.of(context).textTheme.bodySmall,
          ),
          OverflowBar(
            alignment: MainAxisAlignment.end,
            spacing: 8,
            children: [
              TextButton(
                onPressed: () => unawaited(_discardFailedSend(failed.retry)),
                child: Text(t.discardSend),
              ),
              if (peers.isEmpty)
                FilledButton(
                  onPressed: _canResumeSend ? _addDevice : null,
                  child: Text(t.addDeviceAndContinue),
                )
              else if (alternatives.isNotEmpty)
                TextButton(
                  key: const ValueKey('choose-retry-device'),
                  onPressed: _canResumeSend
                      ? () => _resumeFailedSend(
                          chooseDevice: replacement == null,
                          replacement: replacement,
                        )
                      : null,
                  child: Text(
                    replacement == null
                        ? t.changeSendDevice
                        : t.sendInsteadToDevice(_sendDeviceName(replacement)),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              if (allowed)
                FilledButton(
                  key: const ValueKey('retry-send'),
                  onPressed: _canResumeSend ? _resumeFailedSend : null,
                  child: Text(t.retry),
                ),
            ],
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final keyboardVisible = MediaQuery.viewInsetsOf(context).bottom > 0;
    if (_sendReceipt != null &&
        (keyboardVisible || ModalRoute.isCurrentOf(context) == false)) {
      final old = _sendReceipt;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && identical(old, _sendReceipt)) {
          setState(_clearSendReceipt);
        }
      });
    }
    final notice = _buildActivityNotice();
    final showLiveActivity = widget.showLiveActivity;
    final appShowsActivity = _hasLiveActivity && showLiveActivity != null;
    if (appShowsActivity || _publishedLiveActivity) {
      _publishedLiveActivity = appShowsActivity;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) showLiveActivity?.call(appShowsActivity ? notice : null);
      });
    }
    final page = Scaffold(
      body: Stack(
        fit: StackFit.expand,
        children: [
          SafeArea(child: LayoutBuilder(builder: _buildDeviceViewport)),
          if (!appShowsActivity && !keyboardVisible && notice != null)
            Positioned(left: 0, right: 0, bottom: 0, child: notice),
        ],
      ),
    );
    return PopScope(
      canPop: !selectingPeers && _homeSend == null,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && selectingPeers) _clearDeviceSelection();
        if (!didPop && _homeSend != null) _finishHomeSelection();
      },
      child: Platform.isMacOS || DesktopPlatform.isWindowsOrLinux
          ? DropTarget(
              enable: node != null && !shuttingDown && !updates.installing,
              onDragEntered: (_) => setState(() => dropHover = true),
              onDragExited: (_) => setState(() => dropHover = false),
              onDragDone: (details) => unawaited(_receiveDrop(details)),
              child: Stack(
                children: [
                  page,
                  if (dropHover)
                    Positioned.fill(
                      child: IgnorePointer(
                        child: Container(
                          margin: const EdgeInsets.all(14),
                          decoration: BoxDecoration(
                            border: Border.all(color: colors.primary, width: 2),
                            borderRadius: BorderRadius.circular(24),
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            )
          : page,
    );
  }
}

class _TextComposeDialog extends StatefulWidget {
  const _TextComposeDialog(this.draft);
  final String draft;

  @override
  State<_TextComposeDialog> createState() => _TextComposeDialogState();
}

class _TextComposeDialogState extends State<_TextComposeDialog> {
  late final controller = TextEditingController.fromValue(
    TextEditingValue(
      text: widget.draft,
      selection: TextSelection.collapsed(offset: widget.draft.length),
    ),
  );
  late bool hasText = widget.draft.isNotEmpty;
  String? error;

  @override
  void dispose() {
    controller.dispose();
    super.dispose();
  }

  void _submit() {
    final t = AppLocalizations.of(context)!;
    final text = controller.text;
    if (text.isEmpty) return;
    if (utf8.encode(text).length > 1024 * 1024) {
      setState(() => error = t.textTooLarge);
    } else {
      Navigator.pop(context, text);
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = AppLocalizations.of(context)!;
    return AlertDialog(
      scrollable: true,
      title: Text(t.sendText),
      content: SizedBox(
        width: 480,
        child: CallbackShortcuts(
          bindings: {
            const SingleActivator(LogicalKeyboardKey.enter, meta: true):
                _submit,
            const SingleActivator(LogicalKeyboardKey.enter, control: true):
                _submit,
          },
          child: TextField(
            controller: controller,
            autofocus: true,
            minLines: 4,
            maxLines: 12,
            decoration: InputDecoration(
              hintText: t.enterText,
              errorText: error,
              errorMaxLines: 3,
            ),
            onChanged: (value) {
              if (error == null && hasText == value.isNotEmpty) return;
              setState(() {
                hasText = value.isNotEmpty;
                error = null;
              });
            },
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(t.cancel),
        ),
        FilledButton(
          onPressed: hasText ? _submit : null,
          child: Text(t.chooseDevice),
        ),
      ],
    );
  }
}

TransferFailure _transferFailure(Object error) => classifyTransferFailure(
  error,
  platformCode: error is PlatformException ? error.code : null,
);

String transferErrorMessage(Object error, [AppLocalizations? translations]) {
  final t = translations ?? lookupAppLocalizations(const Locale('zh'));
  if (error is ReceiveRecoveryLimitExceeded) return t.transferRecoveryLimit;
  final failure = _transferFailure(error);
  if (failure == TransferFailure.unknown && error is StateError) {
    return error.message.toString();
  }
  return switch (failure) {
    TransferFailure.cancelled => t.transferCancelled,
    TransferFailure.declined => t.transferDeclined,
    TransferFailure.saveFailed => t.saveFailed,
    TransferFailure.permissionDenied => t.transferPermissionDenied,
    TransferFailure.storageFull => t.transferStorageFull,
    TransferFailure.sourceChanged => t.transferSourceChanged,
    TransferFailure.network => t.transferNetworkFailed,
    TransferFailure.timeout => t.transferTimedOut,
    TransferFailure.nodeClosed => t.transferNodeClosed,
    TransferFailure.resultUnknown => t.transferResultUnknown,
    _ => t.transferInterrupted,
  };
}

String sendErrorMessage(
  Object error, {
  required bool transferStarted,
  required bool clipboard,
  required bool shared,
  required AppLocalizations translations,
}) {
  if (transferStarted || _transferFailure(error) != TransferFailure.unknown) {
    return transferErrorMessage(error, translations);
  }
  if (error is StateError) return error.message.toString();
  if (clipboard) return translations.readClipboardFailed;
  if (shared) return translations.readSharedFailed;
  return translations.sendFailed;
}

String _size(int bytes) {
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
  if (bytes < 1024 * 1024 * 1024) {
    return '${(bytes / 1024 / 1024).toStringAsFixed(1)} MB';
  }
  return '${(bytes / 1024 / 1024 / 1024).toStringAsFixed(1)} GB';
}
