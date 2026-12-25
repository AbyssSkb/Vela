import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:desktop_drop/desktop_drop.dart';
import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart' show HitTestResult;
// Debug-only integration driver for exercising two running desktop instances.
// ignore: depend_on_referenced_packages
import 'package:flutter_driver/driver_extension.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'clipboard_content.dart';
import 'src/rust/api/node.dart';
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
import 'send_session.dart';
import 'paired_devices.dart';
import 'pending_share.dart';
import 'prepared_transfer.dart';
import 'pairing_session.dart';
import 'peer_confirmation.dart';
import 'presence_probe.dart';
import 'notice.dart';
import 'transfer_rate.dart';
import 'transfer_history_store.dart';
import 'background_settings.dart';
import 'diagnostic_journal.dart';
import 'diagnostics_page.dart';
import 'relay_settings.dart';
import 'device_presentation.dart';
import 'home_responsive_layout.dart';
import 'home_device_widgets.dart';
import 'home_toolbar.dart';
import 'page_layout.dart';
import 'device_pair_dialog.dart';
import 'settings_page.dart';
import 'app_update.dart';
import 'app_update_tile.dart';
import 'desktop_platform.dart';

import 'app_diagnostics.dart';
import 'app_platform.dart';
import 'folder_transfer.dart';
import 'home_dialogs.dart';
import 'history_actions.dart';
import 'transfer_messages.dart';
import 'transfer_preparation.dart';

part 'debug_driver.dart';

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
    this.testIdentity = false,
  });
  final String profile;
  final bool testIdentity;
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

class _HomePageState extends State<HomePage> with WidgetsBindingObserver {
  late final updates = AppUpdateController(
    prepareInstall: _prepareUpdateInstall,
  );
  static const receivedStorage = ReceivedStorage();
  static const clipboard = PlatformClipboard();
  late final _devices = DevicePresentation(
    context,
    () => peerState,
    presenceController,
  );
  final _notifications = TransferNotifications();
  String? get notificationTransferId => _notifications.id;
  final _folders = FolderTransfer();
  late final _prepare = TransferPreparation(clipboard, () => t, _cleanupFailed);
  void _cleanupFailed(Object error, [DiagnosticOperation? operation]) =>
      _diagnostics.record(
        'cleanupFailed',
        operation: operation,
        failure: transferFailure(error),
      );
  ({bool enabled, bool manualAlerts, Map<Object?, Object?> status})?
  _backgroundAvailability;
  String? _dismissedBackgroundNotice;
  bool _openingIncomingAlerts = false;
  int _backgroundStatusRequest = 0;
  late final runtime = AppRuntime(
    profile: widget.profile,
    testIdentity: kDebugMode && widget.testIdentity,
    recordDiagnostic: _recordDiagnostic,
    onStartupFailure: _showStartupFailure,
    onMembershipChanging: _invalidatePeerMembership,
    onStateChanged: _publishPeerState,
    onMembershipWriteFinished: presenceController.membershipWriteFinished,
  );
  VelaNode? get node => runtime.node;
  TransferJob? activeTransfer;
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
    if (!AppPlatform.hasReceiver || _parking) return;
    final idle = _canPark;
    if (idle == _reportedIdle) return;
    _reportedIdle = idle;
    unawaited(
      AppPlatform.idle(idle).catchError((Object error) {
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
      await _diagnostics.journal.flush().catchError((Object e) {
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
  late final _diagnostics = AppDiagnostics(
    widget.profile,
    enabled: () => mounted && widget.diagnosticsEnabled,
    devices: () => peerState,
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
  String? sendingTo;
  String? notificationContentName;
  PendingShare? pendingShare;
  PendingShare? _presentedShare;
  bool _sharePresentationScheduled = false;
  Future<void> _shareReads = Future.value();
  bool _confirmedShareAvailable = AppPlatform.hasReceiver;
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
  final _dropResources = <PendingShare, DropResources>{};
  final _dropTargets = <String, GlobalKey>{};
  Future<void> _dropReads = Future.value();
  int _dropsInProgress = 0;
  bool dropHover = false;
  late final historyStore = TransferHistoryStore(widget.profile);
  late final _history = HistoryActions(
    context,
    historyStore,
    receivedStorage,
    clipboard,
    restoreReceivedFolder,
    _message,
  );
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
      AppPlatform.setMenuLanguage(t.localeName);
      _publishMacMenuDevices();
    } else if (defaultTargetPlatform == TargetPlatform.windows ||
        defaultTargetPlatform == TargetPlatform.linux) {
      AppPlatform.setTrayLabels({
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
    if (AppPlatform.hasReceiver &&
        presenceLifecycle != AppLifecycleState.resumed) {
      foreground = false;
      presenceLifecycle ??= AppLifecycleState.detached;
    } else {
      unawaited(updates.start());
    }
    presenceController.addListener(_presenceChanged);
    _outbox.addListener(_outboxChanged);
    WidgetsBinding.instance.addObserver(this);
    AppPlatform.bind(
      signal: _onPlatformSignal,
      park: _parkReceiver,
      power: (sleeping) {
        _receivePolicyRevision++;
        _receiveSleeping = sleeping;
        _workChanged();
      },
      network: _onNetworkChanged,
      decide: (args) => incomingPrompt?.notificationDecision(args) ?? false,
      cancel: (id) {
        if (id == notificationTransferId &&
            contentOperationActive &&
            !cancelling) {
          _cancelTransfer();
        }
      },
      cancelShares: _cancelConfirmedShares,
      menuFiles: _sendMenuFiles,
      unavailable: () => t.fileUnavailable,
    );
    if (AppPlatform.hasShareSource) {
      if (AppPlatform.hasReceiver) unawaited(_showPendingReceipt());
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

  Future<void> _onPlatformSignal(AppSignal event) async {
    switch (event) {
      case AppSignal.settings:
        await _showSettings();
      case AppSignal.addDevice:
        await _addDevice();
      case AppSignal.resumeReceiver:
        if (node == null) await _startNode();
      case AppSignal.reloadPreferences:
        final preferences = await SharedPreferences.getInstance();
        await preferences.reload();
        await _backgroundPresenceChanged();
        await _refreshBackgroundAvailability();
      case AppSignal.shutdown:
        await _shutdown();
      case AppSignal.visible:
        {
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
      case AppSignal.hidden:
        {
          windowVisibilityRevision++;
          final wasVisible = presenceVisible;
          foreground = false;
          presenceWindowHidden = true;
          incomingPrompt?.becameHidden();
          _visibilityChanged(wasVisible);
        }
      case AppSignal.shared:
        if (AppPlatform.hasReceiver) await _showPendingReceipt();
        await _takePendingShare();
      case AppSignal.confirmedShare:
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
    }
  }

  void _cancelConfirmedShares(Iterable<String> ids) {
    if (!_confirmedShareActive) return;
    _cancelledConfirmedRequests.addAll(ids);
    if (_cancelledConfirmedRequests.contains(_confirmedServiceRequest) &&
        _confirmedServiceJob != null &&
        identical(activeTransfer, _confirmedServiceJob)) {
      if (mounted) setState(() => cancelling = true);
      _confirmedServiceJob!.cancel();
    }
  }

  Future<void> _onNetworkChanged(PresenceNetworkEvent event) async {
    final resumed = event == PresenceNetworkEvent.systemWake;
    try {
      _recordDiagnostic(resumed ? 'systemWake' : 'networkChanged');
    } catch (_) {
      debugPrint('Network event: diagnostics unavailable');
    }
    if (node == null && startupRetry?.isActive == true) {
      startupRetry?.cancel();
      unawaited(_retryStartup());
    }
    await presenceController.handleNetworkEvent(event);
  }

  Future<void> _shutdown() async {
    final shutdownDiagnostic = _diagnostics.begin('shutdownStarted');
    shuttingDown = true;
    try {
      startupRetry?.cancel();
      activeTransfer?.cancel();
      if (folderOperation) await _folders.cancel();
      if (_failedSend case final failed?
          when !Platform.isMacOS || failed.content.share?.stage == null) {
        if (failed.retry.take() case final session?) {
          await _releaseSendSession(session);
        }
      }
      await AppPlatform.stopMacBackground();
      _detachNode();
      await runtime.close();
      _diagnostics.record('shutdownComplete', operation: shutdownDiagnostic);
      if (shutdownDiagnostic != null) {
        await _diagnostics.journal.flush().timeout(
          const Duration(milliseconds: 500),
          onTimeout: () {},
        );
      }
      return;
    } catch (_) {
      _diagnostics.record('shutdownFailed', operation: shutdownDiagnostic);
      shuttingDown = false;
      if (mounted && node == null) unawaited(_startNode());
      rethrow;
    }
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
    if (!AppPlatform.hasReceiver) return;
    _notifications.progress(
      t,
      sending: sendingTo != null,
      deviceType: deviceType,
      cancelling: cancelling,
      transferring:
          hasTransferred ||
          contentProcessing == ContentProcessing.savingReceived,
      processing: contentProcessingLabel,
      value: !processingLocalContent && hasTransferred ? value : null,
    );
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
      if (AppPlatform.hasReceiver) unawaited(updates.start());
      if (pairedDevices != null) unawaited(_publishShareTargets());
      unawaited(_refreshBackgroundAvailability());
      unawaited(_showLegacyPairingNotice());
      incomingPrompt?.becameVisible();
      AppPlatform.clearOffer(pending: incomingPrompt != null);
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
    AppPlatform.transferring(true);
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
    _notifications.begin(peerType);
    transferProgress = null;
    transferredBytes = 0;
    totalBytes = 0;
    transferRate = null;
    transferClock = null;
  }

  void _cancelTransfer() {
    setState(() => cancelling = true);
    if (folderOperation) {
      unawaited(_folders.cancel());
      return;
    }
    activeTransfer?.cancel();
    if (AppPlatform.hasReceiver) {
      unawaited(receivedStorage.cancelSave().catchError((Object _) {}));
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

  Future<void> _sendMenuFiles(
    String? recipient,
    List<DropItemFile> items,
  ) async {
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
    final resources = DropResources(items, _cleanupFailed);
    try {
      if (!mounted || shuttingDown || updates.installing) {
        await resources.release();
        return null;
      }
      if (items.length > 100 || items.any((item) => item is! DropItemFile)) {
        final error = items.length > 100 ? t.tooManyFiles : t.dropFilesOnly;
        await resources.release();
        if (confirmed) return error;
        _message(error, kind: NoticeKind.error);
        return null;
      }
      await resources.acquire(items);
      if (!mounted || shuttingDown || updates.installing) {
        await resources.release();
        return null;
      }
      if (confirmed && !_canSendTo(recipient!, revision)) {
        await resources.release();
        return t.sendDeviceChanged;
      }
      final share = PendingShare(
        paths: items.map((item) => item.path).toList(),
        drop: true,
        preferredPeer: recipient,
      );
      _dropResources[share] = resources;
      if (confirmed) {
        final content = await _prepare.share(share);
        final session = _createSendSession(content);
        String? error;
        await _send(
          recipient!,
          _devices.recipientName(recipient),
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
      await resources.release();
      if (confirmed) return mounted ? t.fileUnavailable : null;
      if (mounted) _message(t.fileUnavailable, kind: NoticeKind.error);
    }
    return null;
  }

  Future<void> _showPendingReceipt() async {
    try {
      final (:batchId, :path) = await AppPlatform.takeReceipt();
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
          _history.showHistory(batchId: batchId);
        } else if (text != null) {
          unawaited(
            _history.showText(text, kind: record?.kind, sender: record?.peer),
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
      } else if (AppPlatform.hasShareSource) {
        payload = await AppPlatform.takeShare();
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
          final payload = await AppPlatform.takeShare(confirmed: true);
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
            _notifications.finish(mounted ? t : null, message);
            _message(
              message,
              kind: cancelled ? NoticeKind.info : NoticeKind.error,
            );
          }
        } finally {
          if (request != null) {
            try {
              await AppPlatform.completeShare(request);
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
    final prepared = await _prepare.share(
      share,
      isCancelled: () => _cancelledConfirmedRequests.contains(request),
    );
    if (!mounted || _cancelledConfirmedRequests.contains(request)) {
      await _prepare.cleanup(prepared);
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
        await _prepare.cleanup(prepared);
      }
      _queuedLocalShares.addLast(draft);
      await _takePendingShare();
      if (mounted) _notifications.finish(t, t.originalSendDeviceUnavailable);
      return;
    }
    await _send(
      recipient,
      _devices.recipientName(recipient),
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
      final windowShown = await AppPlatform.windowShown();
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
    AppPlatform.starting();
    _startupDiagnostic = _diagnostics.begin('starting');
    try {
      final ready = await runtime.start();
      if (ready == null ||
          !mounted ||
          shuttingDown ||
          !identical(node, ready.node)) {
        return;
      }
      final n = ready.node;
      final p = ready.preferences;
      historyStore.load(p);
      if (!_receiveRecoveryScanned) {
        _diagnostics.record('recoveryStarted', operation: _startupDiagnostic);
        try {
          final recovery = await recoverReceivedContent(
            profile: widget.profile,
            history: historyStore,
            storage: receivedStorage,
            onCleanupFailed: () => _diagnostics.record(
              'receiveCleanupFailed',
              operation: _startupDiagnostic,
            ),
          );
          _receiveRecoveryScanned = true;
          _diagnostics.record(
            recovery.failed ? 'recoveryFailed' : 'recoveryComplete',
            operation: _startupDiagnostic,
            count: recovery.recovered,
          );
          if (recovery.savedPrivately) {
            _diagnostics.record(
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
              onAction: () => _history.showHistory(),
            );
          }
        } catch (error) {
          _diagnostics.record(
            'recoveryFailed',
            operation: _startupDiagnostic,
            failure: transferFailure(error),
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
      unawaited(_publishShareTargets());
      unawaited(
        AppPlatform.ready(
          t.backgroundReady,
          resume: BackgroundReceiving.androidService.enabled(p, widget.profile),
        ).whenComplete(_refreshBackgroundAvailability),
      );
      if (ready.legacyStateDetected &&
          !(p.getBool('legacy_pairing_notice_${widget.profile}') ?? false)) {
        legacyNoticePending = true;
        WidgetsBinding.instance.addPostFrameCallback(
          (_) => unawaited(_showLegacyPairingNotice()),
        );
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
    _diagnostics.record(
      'startupFailed',
      operation: _startupDiagnostic,
      failure: transferFailure(error),
    );
    debugPrint('Device initialization failed: ${error.runtimeType}');
    AppPlatform.failed();
    if (mounted) setState(() => this.error = error.toString());
  }

  void _presenceChanged() {
    if (!mounted) return;
    setState(() {});
    _publishMacMenuDevices();
  }

  void _publishMacMenuDevices() {
    if (!Platform.isMacOS) return;
    AppPlatform.menuDevices([for (final id in peers.keys) _macMenuDevice(id)]);
  }

  Map<String, String> _macMenuDevice(String id) {
    final (:value, :label, checking: _) = _devices.status(id);
    return {
      'id': id,
      'name': _devices.recipientName(id),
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
    if (!AppPlatform.hasReceiver ||
        BackgroundReceiving.androidService.enabled(prefs, widget.profile)) {
      return true;
    }
    return await AppPlatform.visible() == true;
  }

  Future<void> _listenerFailed(Object error) async {
    debugPrint('Offer listener stopped: ${error.runtimeType}');
    if (!AppPlatform.hasReceiver ||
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
          AppPlatform.transferred(
            prefs?.getBool(
                  DesktopPlatform.openAfterReceiveKey(widget.profile),
                ) ??
                false,
          );
        }
      } else {
        AppPlatform.transferring(false);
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
        final windowVisible = await AppPlatform.windowShown();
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
      final observedVisibility = await AppPlatform.visible();
      // A native visibility event or lifecycle transition while the query is
      // in flight is newer than its result. Use that event for the prompt.
      final appForeground = visibilityRevision == windowVisibilityRevision
          ? observedVisibility ?? foreground
          : foreground;
      if (!mounted || !identical(node, source)) return;
      prompt = AppPlatform.prompt(
        automatic: autoAccept,
        foreground: appForeground,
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
      receiveDiagnostic = _diagnostics.begin('receiveStarted', peer: sender);
      setState(() {
        contentOperationActive = true;
        activity = t.receiving(contentName);
        receivedPath = null;
      });
      final received = await AppPlatform.receive(
        () => receiveAcceptedContent(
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
            _diagnostics.record(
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
          onCleanupFailed: () => _diagnostics.record(
            'receiveCleanupFailed',
            operation: receiveDiagnostic,
          ),
        ),
      );
      if (received == null) {
        _diagnostics.record(
          'receiveCancelled',
          operation: receiveDiagnostic,
          failure: TransferFailure.cancelled,
        );
        return;
      }
      releaseJob(completed: true);
      _diagnostics.record(
        'received',
        peer: sender,
        operation: receiveDiagnostic,
        count: received.files.length,
      );
      if (!received.content.historySaved) {
        _diagnostics.record(
          'receiveHistoryFailed',
          operation: receiveDiagnostic,
        );
      }
      if (received.content.clipboardFailed) {
        _diagnostics.record(
          'receiveClipboardFailed',
          operation: receiveDiagnostic,
        );
      }
      if (received.savedPrivately) {
        _diagnostics.record(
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
      final failure = transferFailure(error);
      final cancelled = cancelling || failure == TransferFailure.cancelled;
      final message = cancelled
          ? t.transferCancelled
          : transferErrorMessage(error, t);
      if (job != null) {
        releaseJob();
        _diagnostics.record(
          cancelled ? 'receiveCancelled' : 'receiveFailed',
          peer: info.sender,
          operation: receiveDiagnostic,
          failure: cancelled ? TransferFailure.cancelled : failure,
        );
        _notifications.finish(mounted ? t : null, message);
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
      AppPlatform.menuReceipt({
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
    _notifications.finish(
      mounted ? t : null,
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
          ? () => _history.showHistory(batchId: batchId)
          : content.link != null
          ? () => _history.openLink(content.link!)
          : content.text != null
          ? () => _history.showText(
              content.text!,
              kind: historyKind,
              sender: sender,
            )
          : () => _history.openReceived(first.reference),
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
    if (!AppPlatform.hasReceiver) return;
    try {
      await AppPlatform.shareTargets({
        for (final id in peers.keys)
          id: {'name': _devices.recipientName(id), 'type': peerTypes[id]},
      });
    } catch (e) {
      debugPrint('Could not update Android share shortcuts: ${e.runtimeType}');
    }
  }

  void _recordDiagnostic(String kind, [String? peer]) => _diagnostics.record(
    kind,
    peer: peer,
    operation:
        kind.startsWith('startup_') ||
            kind == 'ready' ||
            kind == 'startupCleanupFailed'
        ? _startupDiagnostic
        : null,
  );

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
        final declined = transferFailure(e) == TransferFailure.pairingDeclined;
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
        final uris = await _duringSendSelection(_prepare.pickMedia) ?? [];
        if (!mounted || uris.isEmpty) return;
        if (uris.length > 100) {
          _message(t.tooManyFiles, kind: NoticeKind.error);
          return;
        }
        final share = PendingShare(uris: uris);
        final id = await _duringSendSelection(
          () => _chooseHomePeer(
            _devices.sharedContent(share),
            resolvedName: _prepare
                .itemNames(uris)
                .then((names) => _devices.sharedContent(share, names)),
          ),
        );
        if (id != null && mounted) await _sendShare(id, share);
      } catch (e) {
        debugPrint('Media selection failed: ${e.runtimeType}');
        if (mounted) _message(t.mediaPickFailed, kind: NoticeKind.error);
      }
    } else {
      await _prepareAndSend(
        clipboard ? _prepare.clipboard : () => _prepare.pickFiles(media: media),
        clipboard: clipboard,
      );
    }
  }

  Future<void> _composeAndSendText() async {
    if (_sendUnavailable || activeSendOperations != 0) return;
    final selection = await _duringSendSelection(() async {
      var draft = '';
      while (!_sendUnavailable && peers.isNotEmpty) {
        if (!mounted) return null;
        final text = await showDialog<String>(
          context: context,
          builder: (_) => TextComposeDialog(draft),
        );
        if (text == null || !mounted) return null;
        draft = text;
        final peer = await _chooseHomePeer(
          contentPreview(text, 100).replaceAll(RegExp(r'\s+'), ' '),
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
      source = await _folders.pickSource();
    } catch (e) {
      debugPrint('Could not choose folder: ${e.runtimeType}');
      if (mounted) _message(t.folderPrepareFailed, kind: NoticeKind.error);
      return;
    }
    if (source == null || !mounted) return;
    final folderName = FolderTransfer.usesDocumentTree
        ? t.folder
        : Directory(source).uri.pathSegments
                  .where((part) => part.isNotEmpty)
                  .lastOrNull ??
              t.folder;
    final id = await _chooseHomePeer(
      folderName,
      resolvedName: FolderTransfer.usesDocumentTree
          ? _prepare
                .itemNames([source])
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
    var preparing = true;
    String? preparationResult;
    final translations = t;
    final folderDiagnostic = _diagnostics.begin('folderStarted');
    TransferFailure? folderFailure;
    try {
      setState(() {
        contentOperationActive = true;
        _resetTransferPresentation(
          _devices.recipientName(id),
          folderName,
          peerTypes[id],
        );
        contentProcessing = ContentProcessing.preparingFolder;
        activity = t.preparingFolder;
      });
      folderOperation = true;
      AppPlatform.transferring(true);
      archive = await _folders.pack(
        source,
        cancelled: () => !mounted || shuttingDown || cancelling,
        onCleanupFailed: (error) => _cleanupFailed(error, folderDiagnostic),
      );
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
      _diagnostics.record('folderComplete', operation: folderDiagnostic);
      _notifications.finish(mounted ? t : null, null);
      AppPlatform.transferring(false);
      final path = archive;
      archive = null;
      await _send(
        id,
        _devices.recipientName(id),
        _createSendSession(
          PreparedTransfer(
            paths: [path],
            ownedTemporaryPaths: [path],
            displayName: folderName,
          ),
        ),
      );
    } catch (e) {
      folderFailure = transferFailure(e);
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
        _diagnostics.record(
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
          _diagnostics.record(
            'cleanupFailed',
            operation: folderDiagnostic,
            failure: transferFailure(e),
          );
          debugPrint('Could not remove folder archive: ${e.runtimeType}');
        }
      }
      if (preparing) {
        folderOperation = false;
        _notifications.finish(mounted ? t : null, preparationResult);
        if (mounted) {
          setState(() {
            contentOperationActive = false;
            contentProcessing = null;
            activity = null;
          });
        }
        AppPlatform.transferring(false);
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
    if (chooseDestination != null || FolderTransfer.usesDocumentTree) {
      try {
        tree = await (chooseDestination ?? _folders.pickDestination)();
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
    String? restorationResult;
    var restoredSuccessfully = false;
    final translations = t;
    final folderDiagnostic = _diagnostics.begin('folderStarted');
    TransferFailure? folderFailure;
    try {
      setState(() {
        contentOperationActive = true;
        _resetTransferPresentation(null, null, null);
        contentProcessing = ContentProcessing.restoringFolder;
        activity = t.restoringFolder;
      });
      folderOperation = true;
      AppPlatform.transferring(true);
      final path = await _folders.restore(
        archive,
        tree: tree,
        cancelled: () => !mounted || shuttingDown || cancelling,
        onCleanupFailed: (error) => _cleanupFailed(error, folderDiagnostic),
      );
      restorationResult = translations.folderRestored;
      restoredSuccessfully = true;
      if (mounted) {
        _message(
          t.folderRestored,
          kind: NoticeKind.success,
          actionLabel: t.open,
          onAction: () => _history.openReceived(path),
        );
      }
    } catch (e) {
      folderFailure = transferFailure(e);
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
      _diagnostics.record(
        restoredSuccessfully ? 'folderComplete' : 'folderFailed',
        operation: folderDiagnostic,
        failure: restoredSuccessfully
            ? null
            : cancelling
            ? TransferFailure.cancelled
            : folderFailure ?? TransferFailure.unknown,
      );
      folderOperation = false;
      _notifications.finish(
        mounted ? t : null,
        restorationResult,
        completed: restoredSuccessfully,
      );
      if (mounted) {
        setState(() {
          contentOperationActive = false;
          contentProcessing = null;
          activity = null;
        });
      }
      AppPlatform.transferring(false);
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
                  leading: Icon(_devices.icon(id)),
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
                      Semantics(
                        liveRegion: true,
                        child: _devices.presenceIcon(id),
                      ),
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

  Future<void> _showDiagnostics() => Navigator.push(
    context,
    MaterialPageRoute<void>(
      builder: (_) => DiagnosticsPage(
        load: () => _diagnostics.snapshot(t, node, presence),
        retryStartup: _retryFromUI,
        refreshDevices: () =>
            presenceController.requestPeerProbes(userInitiated: true),
        openGuide: _openTroubleshootingGuide,
        loadJournal: _diagnostics.journal.snapshot,
        clear: () => _diagnostics.clear(node),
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
    if (AppPlatform.hasReceiver &&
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
    } catch (_) {
      if (mounted && node == null) {
        await runtime.close();
        await _startNode();
      }
      rethrow;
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
    AppPlatform.starting();
    _detachNode();
    final closing = runtime.close();
    setState(() {});
    await closing;
    if (mounted) await _startNode();
    if (mounted && node == null) throw StateError('Restart failed');
  }

  Future<void> _showRelaySettings() async {
    final config = runtime.relayConfiguration(prefs!);
    await Navigator.push(
      context,
      MaterialPageRoute<void>(
        builder: (_) => RelaySettingsPage(
          relays: config.relays,
          enabled: config.enabled,
          setEnabled: (value) => _withRelayChange(
            () => config.setEnabled(value, _restartForRelayChange),
          ),
          test: (url, token) => testRelay(url: url, token: token),
          readToken: config.readToken,
          add: (url, token) => _withRelayChange(
            () => config.put(url, token, _restartForRelayChange),
          ),
          update: (previous, url, token) => _withRelayChange(
            () => config.put(
              url,
              token,
              _restartForRelayChange,
              replaces: previous,
            ),
          ),
          remove: (url) => _withRelayChange(
            () => config.remove(url, _restartForRelayChange),
          ),
        ),
      ),
    );
  }

  void _showMyDeviceDialog() {
    if (_deviceCodeRoute?.isActive == true) return;
    if (runtime.lanDiscovery) unawaited(node!.discoverLan());
    final id = node!.id();
    final navigator = Navigator.of(context, rootNavigator: true);
    final route = deviceCodeDialog(context, id);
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
                ? _devices.receiptContent(content)
                : _devices.preparedContent(content),
          );
      if (target == null ||
          !mounted ||
          !peers.containsKey(target) ||
          (id != null && !_canSendTo(id, revision))) {
        await _prepare.cleanup(content);
        return;
      }
      await _send(
        target,
        _devices.recipientName(target),
        _createSendSession(content),
      );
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

  Future<void> _chooseAndSendShare(PendingShare share) async {
    if (_sendUnavailable || activeSendOperations != 0) return;
    final id = await _duringSendSelection(
      () => _devices.choosePeer(
        _devices.sharedContent(share),
        share: share,
        itemNames: _prepare.namesForShare(share),
      ),
    );
    if (id != null && mounted) await _sendShare(id, share);
  }

  Future<void> _sendShare(String id, PendingShare share) =>
      _prepareAndSend(() => _prepare.share(share), id: id, share: share);

  Future<void> _releaseShare(PendingShare share) async {
    if (_dropResources.remove(share) case final drop?) {
      await drop.release();
    }
    if (_stagedShares.remove(share) case final staged?) {
      await _prepare.cleanup(staged);
    }
    if (Platform.isMacOS && share.stage != null) {
      try {
        await AppPlatform.releaseShare(share.stage!);
      } catch (e) {
        _diagnostics.record('cleanupFailed', failure: transferFailure(e));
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
      _diagnostics.record('cleanupFailed', failure: transferFailure(e));
      debugPrint('Could not remove temporary content: ${e.runtimeType}');
    }
  }

  Future<void> _releaseSendSession(SendSession session) async {
    try {
      await session.release();
    } catch (error) {
      _diagnostics.record('cleanupFailed', failure: transferFailure(error));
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
            () => _devices.choosePeer(
              _devices.preparedContent(failed.content),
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
    await _send(target, _devices.recipientName(target), session);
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
      final contentName = _devices.preparedContent(content);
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
      sendDiagnostic = _diagnostics.begin('sendStarted', peer: id);
      delivered = await sendingJob.submit(
        peerId: id,
        paths: content.paths,
        kind: content.paths.length > 1
            ? TransferKind.batch.wireName
            : content.kind.wireName,
      );
      if (serviceRequest != null) _confirmedServiceJob = null;
      sendCompleted = true;
      _diagnostics.record(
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
        final failure = transferFailure(e);
        resultUnknown = failure == TransferFailure.resultUnknown;
        final cancelled =
            !resultUnknown &&
            (cancelling || failure == TransferFailure.cancelled);
        declined =
            !cancelled &&
            transferStarted &&
            failure == TransferFailure.declined;
        if (transferStarted) {
          _diagnostics.record(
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
        AppPlatform.transferred(false);
      } else if (transferStarted) {
        AppPlatform.transferring(false);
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
          _notifications.finish(
            mounted ? t : null,
            resultMessage,
            completed: delivered,
          );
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

  void _openTroubleshootingGuide() {
    const repository = 'https://github.com/AbyssSkb/Vela/blob/main';
    final guide = t.localeName.startsWith('zh')
        ? '$repository/README.zh-CN.md#${Uri.encodeComponent('故障排查')}'
        : '$repository/docs/user-guide.md#troubleshooting';
    unawaited(_history.openLink(guide));
  }

  void _showOutbox() {
    ScaffoldMessenger.of(context).removeCurrentSnackBar();
    Navigator.push(
      context,
      MaterialPageRoute<void>(
        builder: (_) => OutboxPage(
          controller: _outbox,
          peerName: (id) =>
              peers.containsKey(id) ? _devices.recipientName(id) : t.device,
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

  @override
  void dispose() {
    updates.removeListener(_updatesChanged);
    updates.dispose();
    _finishHomeSelection();
    _sendReceiptTimer?.cancel();
    if (folderOperation) unawaited(_folders.cancel());
    unawaited(AppPlatform.stopMacBackground());
    for (final drop in _dropResources.values) {
      unawaited(drop.release());
    }
    _dropResources.clear();
    for (final staged in _stagedShares.values) {
      unawaited(_prepare.cleanup(staged));
    }
    _stagedShares.clear();
    _queuedLocalShares.clear();
    WidgetsBinding.instance.removeObserver(this);
    AppPlatform.unbind();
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
              _history.showHistory,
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

  List<Widget> _deviceSlivers(bool showingGraph, {required bool largeText}) =>
      _devices.slivers(
        showingGraph,
        largeText: largeText,
        deviceName: deviceName,
        deviceType: deviceType,
        choosingRecipient: _homeSend != null,
        selectedPeers: selectedPeers,
        selectingPeers: selectingPeers,
        blocked: _deviceActionsBlocked,
        onSelfTap: _showMyDeviceDialog,
        onTap: _tapDevice,
        onLongPress: _togglePeerSelection,
        dropTargetKey: _dropTargetKey,
      );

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
      content: _devices.receiptContent(content),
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
            future: _prepare.namesForShare(share),
            builder: (context, snapshot) => Text(
              t.pendingContent(
                _devices.sharedContent(share, snapshot.data ?? []),
              ),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ),
        if (preview != null && preview.isNotEmpty)
          Text(
            contentPreview(preview.replaceAll(RegExp(r'\s+'), ' '), 80),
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
                          ? t.sendInsteadToDevice(
                              _devices.recipientName(recipient),
                            )
                          : t.sendToDevice(_devices.recipientName(recipient))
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
                  ? '${t.sendFailedTo(_devices.recipientName(failed.peer))} ${failed.message}'
                  : t.originalSendDeviceUnavailable,
              maxLines: failed.uncertain ? null : 2,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          Text(
            _devices.receiptContent(failed.content),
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
                        : t.sendInsteadToDevice(
                            _devices.recipientName(replacement),
                          ),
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
      child: DesktopPlatform.isDesktop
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

String _size(int bytes) {
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
  if (bytes < 1024 * 1024 * 1024) {
    return '${(bytes / 1024 / 1024).toStringAsFixed(1)} MB';
  }
  return '${(bytes / 1024 / 1024 / 1024).toStringAsFixed(1)} GB';
}
