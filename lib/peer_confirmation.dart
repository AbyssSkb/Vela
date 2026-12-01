import 'dart:async';

import 'package:flutter/material.dart';

import 'notice.dart';

enum PeerDecision { accepted, declined, connectionClosed }

Future<PeerDecision> showPeerConfirmation(
  BuildContext context, {
  required WidgetBuilder builder,
  required Future<void> peerClosed,
  Future<PeerDecision>? externalDecision,
  bool asDialog = false,
}) async {
  final navigator = Navigator.of(context, rootNavigator: true);
  final route = asDialog
      ? DialogRoute<bool>(context: context, builder: builder)
      : bottomNoticeRoute<bool>(context, builder: builder);
  final choice = navigator
      .push(route)
      .then(
        (value) =>
            value == true ? PeerDecision.accepted : PeerDecision.declined,
      );
  final closed = peerClosed.then(
    (_) => PeerDecision.connectionClosed,
    onError: (Object _, StackTrace _) => PeerDecision.connectionClosed,
  );
  final (result, external) = await Future.any([
    choice.then((value) => (value, false)),
    closed.then((value) => (value, true)),
    if (externalDecision != null)
      externalDecision.then((value) => (value, true)),
  ]);
  if (external && route.isActive && navigator.mounted) {
    navigator.removeRoute(route);
  }
  return result;
}
