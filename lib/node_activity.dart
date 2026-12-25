import 'dart:async';

import 'package:flutter/foundation.dart';

import 'background_settings.dart';
import 'src/rust/api/node.dart';

/// Native callbacks and lifecycle events can arrive while the previous relay
/// change is in flight. Apply the newest state last, without an idle timer.
class NodeActivity {
  ({VelaNode node, bool background, bool sleeping})? _requested;
  bool _applying = false;

  void update(
    VelaNode node, {
    required bool background,
    required bool sleeping,
  }) {
    final next = (
      node: node,
      background: background,
      sleeping: background && sleeping,
    );
    if (_requested == next) return;
    _requested = next;
    if (!_applying) unawaited(_apply());
  }

  Future<void> _apply() async {
    _applying = true;
    try {
      while (true) {
        final next = _requested;
        if (next == null) break;
        try {
          await next.node.setRuntimeActivity(
            background: next.background,
            sleeping: next.sleeping,
          );
        } catch (error) {
          debugPrint('Could not change receiver policy: ${error.runtimeType}');
          if (_requested == next) _requested = null;
        }
        if (_requested == next) break;
      }
    } finally {
      _applying = false;
    }
  }

  void detach() => _requested = null;
}

Future<Map<String, int>?> loadNodeActivity(
  VelaNode? node, {
  required bool android,
}) async {
  if (node == null) return null;
  final activity = node.activitySnapshot().map(
    (key, value) => MapEntry(key, value.toInt()),
  );
  if (android) {
    try {
      final status = await BackgroundReceiving.androidService.readStatus();
      for (final key in const ['wakeLockMs', 'networkCallbacks']) {
        if (status[key] case final int value) activity[key] = value;
      }
    } catch (error) {
      debugPrint('Native activity counters unavailable: ${error.runtimeType}');
    }
  }
  return activity;
}
