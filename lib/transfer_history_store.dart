import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'transfer_history.dart';

class TransferHistoryStore {
  TransferHistoryStore(this.profile);

  final String profile;
  final records = ValueNotifier<List<TransferRecord>>([]);
  late SharedPreferences _prefs;
  bool _loaded = false;
  Future<void> _writes = Future.value();
  List<TransferRecord>? _pending;

  void load(SharedPreferences prefs) {
    _prefs = prefs;
    // A node restart must not replace records waiting in the write queue.
    if (!_loaded) {
      records.value = TransferRecord.decode(
        prefs.getString('history_$profile'),
      );
      _loaded = true;
    }
  }

  Future<T> _enqueue<T>(Future<T> Function() action) {
    final result = _writes.then((_) => action());
    _writes = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  Future<void> _write(List<TransferRecord> next) async {
    // Keep unsuccessful mutations for the next write without publishing them
    // as saved history. A node restart must not discard pending mutations.
    _pending = next;
    if (!await _prefs.setString(
      'history_$profile',
      jsonEncode(next.map((item) => item.toJson()).toList()),
    )) {
      throw StateError('history write failed');
    }
    _pending = null;
    records.value = next;
  }

  Future<void> add(TransferRecord record) => addAll([record]);

  Future<void> addAll(List<TransferRecord> additions) => _enqueue(() async {
    if (additions.isEmpty) return;
    final current = _pending ?? records.value;
    final existing = {
      for (final record in current)
        if (record.receiveId != null) record.receiveId,
    };
    final fresh = additions.where(
      (record) =>
          record.receiveId == null || !existing.contains(record.receiveId),
    );
    await _write([...fresh.toList().reversed, ...current]);
  });

  Future<bool> remove(
    Iterable<TransferRecord> items, {
    required bool deleteFiles,
    Future<void> Function(String)? deleteFile,
  }) => _enqueue(() async {
    final result = await deleteFilesAndSelectRemovableRecords(
      items.toList(),
      deleteFiles: deleteFiles,
      deleteFile: deleteFile,
    );
    await _write(
      (_pending ?? records.value)
          .where((item) => !result.removed.contains(item))
          .toList(),
    );
    return result.failed;
  });
}
