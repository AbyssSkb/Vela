import 'dart:async';
import 'dart:collection';

import 'package:flutter/foundation.dart';

import 'src/rust/api/node.dart';

enum OutboxAction { cancel, retry, dismiss }

extension OutboxItemState on OutboxItem {
  bool get pending => status == 'waiting' || status == 'sending';

  bool allows(OutboxAction action) => switch (action) {
    OutboxAction.cancel => pending,
    OutboxAction.retry => status == 'waiting',
    OutboxAction.dismiss => !pending,
  };
}

class OutboxController extends ChangeNotifier {
  VelaNode? _node;
  int _generation = 0;
  bool _disposed = false;
  Timer? _retryTimer;
  Future<void>? _watching;
  Future<void> get drained async => await _watching;
  int _retries = 0;
  BigInt _revision = BigInt.zero;
  bool _refreshFailed = false;
  bool _refreshing = false;
  List<OutboxItem> _entries = const [];
  int _pendingCount = 0;
  bool _sending = false;
  final _actions = <String, OutboxAction>{};
  final _errors = <String, OutboxAction>{};

  bool get attached => _node != null;
  bool get refreshFailed => _refreshFailed;
  bool get refreshing => _refreshing;
  List<OutboxItem> get entries => _entries;
  int get pendingCount => _pendingCount;
  bool get sending => _sending;
  OutboxAction? actionFor(String id) => _actions[id];
  OutboxAction? errorFor(String id) => _errors[id];

  void attach(VelaNode node) {
    if (_disposed || identical(_node, node)) return;
    _reset();
    _node = node;
    _startWatch();
  }

  void detach() {
    if (!attached) return;
    _reset();
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _reset();
    super.dispose();
  }

  void _reset() {
    _generation++;
    _retryTimer?.cancel();
    _node = null;
    _retries = 0;
    _revision = BigInt.zero;
    _refreshFailed = false;
    _refreshing = false;
    _entries = const [];
    _pendingCount = 0;
    _sending = false;
    _actions.clear();
    _errors.clear();
  }

  void refresh() {
    if (!_refreshFailed || _refreshing) return;
    _retries = 0;
    _startWatch();
  }

  void _startWatch() {
    _retryTimer?.cancel();
    _refreshing = true;
    final generation = _generation;
    final node = _node!;
    notifyListeners();
    _watching = _watch(node, generation);
  }

  Future<void> _watch(VelaNode node, int generation) async {
    // Reconnect from zero: the last revision may still be current, in which
    // case waiting for a change would leave the UI indefinitely stale.
    var after = BigInt.zero;
    while (generation == _generation) {
      final OutboxSnapshot snapshot;
      try {
        snapshot = await node.waitOutbox(afterRevision: after);
      } catch (_) {
        if (generation != _generation) return;
        _refreshing = false;
        _refreshFailed = true;
        if (_retries < 5) {
          _retryTimer = Timer(Duration(seconds: 1 << _retries), _startWatch);
          _retries++;
        }
        notifyListeners();
        return;
      }
      if (generation != _generation) return;
      after = snapshot.revision;
      _refreshing = false;
      _refreshFailed = false;
      // A successful replay followed by a broken wait must not restart the
      // retry budget forever. Only a new revision proves forward progress.
      if (after > _revision) {
        _retries = 0;
        _revision = after;
        final previous = _entries;
        _entries = UnmodifiableListView(snapshot.entries);
        _pendingCount = 0;
        _sending = false;
        for (final entry in _entries) {
          if (entry.pending) _pendingCount++;
          if (entry.status == 'sending') _sending = true;
        }
        // An old failure does not describe the next attempt. Keep the error
        // through progress-only updates to the same transfer state.
        _errors.removeWhere((id, action) {
          final current = _entries.where((item) => item.id == id).firstOrNull;
          if (current == null || !current.allows(action)) return true;
          return !previous.any(
            (item) => item.id == id && item.status == current.status,
          );
        });
      }
      notifyListeners();
    }
  }

  Future<void> cancel(String id) => _apply(id, OutboxAction.cancel);
  Future<void> retry(String id) => _apply(id, OutboxAction.retry);
  Future<void> dismiss(String id) => _apply(id, OutboxAction.dismiss);

  bool _allows(String id, OutboxAction action) =>
      _entries.any((entry) => entry.id == id && entry.allows(action));

  Future<void> _apply(String id, OutboxAction action) async {
    final node = _node;
    if (node == null || _actions.containsKey(id) || !_allows(id, action)) {
      return;
    }
    final generation = _generation;
    _actions[id] = action;
    _errors.remove(id);
    notifyListeners();
    if (generation != _generation) return;
    // Commands can race a receipt. Only the native snapshot changes entries.
    try {
      switch (action) {
        case OutboxAction.cancel:
          await node.cancelDelivery(id: id);
        case OutboxAction.retry:
          await node.retryDelivery(id: id);
        case OutboxAction.dismiss:
          await node.dismissDelivery(id: id);
      }
    } catch (_) {
      if (generation == _generation && _allows(id, action)) {
        _errors[id] = action;
      }
    } finally {
      if (generation == _generation) {
        _actions.remove(id);
        if (_refreshFailed && !_refreshing) {
          refresh();
        } else {
          notifyListeners();
        }
      }
    }
  }
}
