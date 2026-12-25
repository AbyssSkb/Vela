import 'dart:async';

import 'package:flutter/widgets.dart';

bool isPresenceVisible(
  AppLifecycleState? state, {
  required bool windowHidden,
}) =>
    !windowHidden &&
    (state == null ||
        state == AppLifecycleState.resumed ||
        state == AppLifecycleState.inactive);

bool shouldRefreshForVisibility({
  required bool visible,
  required bool becameVisible,
  required bool refreshing,
}) => visible && (!refreshing || becameVisible);

Future<bool> retryNetworkChangeAfterWake(
  Future<void> Function() invalidate, {
  required bool Function() shouldRetry,
  required void Function() onFailure,
  Future<void> Function()? delay,
}) async {
  for (var attempt = 0; attempt < 2 && shouldRetry(); attempt++) {
    try {
      await invalidate();
      return true;
    } catch (_) {
      if (!shouldRetry()) return false;
      onFailure();
      if (attempt == 0) {
        await (delay?.call() ??
            Future<void>.delayed(const Duration(seconds: 5)));
      }
    }
  }
  return false;
}
