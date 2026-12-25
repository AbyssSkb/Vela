import 'dart:io';

import 'package:flutter/material.dart';

import 'content_kind.dart';
import 'desktop_platform.dart';
import 'device_graph.dart';
import 'home_device_widgets.dart';
import 'l10n/generated/app_localizations.dart';
import 'peer_state.dart';
import 'pending_share.dart';
import 'prepared_transfer.dart';
import 'presence_controller.dart';
import 'transfer_preparation.dart';

/// The list, device graph, send sheet and quick actions use the same labels,
/// including distinguishing codes for devices with identical names.
class DevicePresentation {
  DevicePresentation(this.context, this._devices, this.presenceController);

  final BuildContext context;
  final PeerState Function() _devices;
  final PresenceController presenceController;
  PeerState get peerState => _devices();
  Map<String, String> get peers => peerState.peers;
  AppLocalizations get t => AppLocalizations.of(context)!;

  ({PeerPresence? value, String label, bool checking}) status(String id) {
    final checking = presenceController.visibleChecks.contains(id);
    final value = checking ? null : presenceController.values[id];
    final label = switch (value) {
      PeerPresence.reachable => t.reachable,
      PeerPresence.unavailable => t.unreachable,
      null => checking ? t.checking : t.presenceIdle,
    };
    return (value: value, label: label, checking: checking);
  }

  Widget presenceIcon(String id) {
    final (:value, :label, :checking) = status(id);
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
  IconData icon(String id) => _iconForType(peerState.types[id]);

  String recipientName(String id) {
    final name = peerState.displayName(id);
    final code = peerState.distinguishingCode(id);
    return code == null ? name : '$name · $code';
  }

  Future<String?> choosePeer(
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
                        : sharedContent(share, snapshot.data!)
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
                          Text(contentPreview(textPreview, 240))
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
                      leading: largeText ? null : Icon(icon(peer)),
                      title: Text(t.sendToDevice(peerState.displayName(peer))),
                      subtitle: switch (peerState.distinguishingCode(peer)) {
                        final code? => Text(t.deviceCodeShort(code)),
                        null => null,
                      },
                      trailing: presenceIcon(peer),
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

  String _fileSummary(String? first, int count) {
    final total = t.filesCount(count);
    if (first == null) return total;
    return count == 1 ? first : '$total · $first';
  }

  String _fileContentName(List<String> paths) =>
      _fileSummary(File(paths.first).uri.pathSegments.last, paths.length);

  String sharedContent(PendingShare share, [List<String> names = const []]) =>
      switch ((share.paths, share.uris)) {
        (final paths?, _) => _fileContentName(paths),
        (_, final uris?) => _fileSummary(names.firstOrNull, uris.length),
        _ => t.textContent,
      };

  String preparedContent(PreparedTransfer content) =>
      content.displayName ??
      switch (content.kind) {
        TransferKind.text => t.clipboardText,
        TransferKind.typedText => t.textContent,
        TransferKind.image => t.clipboardImage,
        _ => _fileContentName(content.paths),
      };

  String receiptContent(PreparedTransfer content) {
    final preview = (content.share?.text ?? content.textPreview)?.trim();
    if (preview != null && preview.isNotEmpty) {
      return contentPreview(preview.replaceAll(RegExp(r'\s+'), ' '), 80);
    }
    return preparedContent(content);
  }

  List<Widget> slivers(
    bool showingGraph, {
    required bool largeText,
    required String deviceName,
    required String deviceType,
    required bool choosingRecipient,
    required Set<String> selectedPeers,
    required bool selectingPeers,
    required bool blocked,
    required VoidCallback onSelfTap,
    required ValueChanged<String> onTap,
    required ValueChanged<String> onLongPress,
    required GlobalKey? Function(String) dropTargetKey,
  }) {
    final ids = peers.keys.toList(growable: false);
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
                        peers: ids,
                        selfName: deviceName,
                        selfLabel: t.myDevice,
                        selfIcon: _iconForType(deviceType),
                        name: !choosingRecipient
                            ? peerState.displayName
                            : recipientName,
                        icon: icon,
                        presence: presenceIcon,
                        selected: selectedPeers,
                        selecting: selectingPeers,
                        onSelfTap: onSelfTap,
                        enabled: !blocked,
                        onTap: onTap,
                        onLongPress: onLongPress,
                        dropTargetKey: dropTargetKey,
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
              final id = ids[index];
              final name = peerState.displayName(id);
              return Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Material(
                  key: dropTargetKey(id),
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
                        : Icon(icon(id), color: colors.primary),
                    title: Text(
                      name,
                      maxLines: largeText ? null : 1,
                      overflow: largeText ? null : TextOverflow.ellipsis,
                      style: const TextStyle(fontWeight: FontWeight.w600),
                    ),
                    subtitle: switch (peerState.distinguishingCode(id)) {
                      final code? when choosingRecipient => Text(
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
                              onChanged: blocked
                                  ? null
                                  : (_) => onLongPress(id),
                            ),
                          )
                        : Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              presenceIcon(id),
                              if (!largeText) ...[
                                const SizedBox(width: 14),
                                Icon(
                                  !choosingRecipient
                                      ? Icons.chevron_right_rounded
                                      : Icons.send_rounded,
                                  color: colors.onSurfaceVariant,
                                ),
                              ],
                            ],
                          ),
                    onLongPress: blocked ? null : () => onLongPress(id),
                    onTap: blocked ? null : () => onTap(id),
                  ),
                ),
              );
            }, childCount: ids.length);
            if (!choosingRecipient &&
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
}
