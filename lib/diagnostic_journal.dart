import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'transfer_failure.dart';

typedef DiagnosticJournalSnapshot = ({
  List<String> lines,
  bool unavailable,
  int dropped,
});

class DiagnosticOperation {
  DiagnosticOperation._(this.id) : _clock = Stopwatch()..start();

  final int id;
  final Stopwatch _clock;
  int get elapsedMs => _clock.elapsedMilliseconds;
}

/// Private, best-effort local diagnostics. Only fixed event names and numbers
/// enter the journal; device names, identifiers, paths and error text never do.
class DiagnosticJournal {
  DiagnosticJournal({
    required Future<Directory> Function() directory,
    this.segmentBytes = 64 * 1024,
  }) : _directory = directory;

  final Future<Directory> Function() _directory;
  final int segmentBytes;
  static const _maxPending = 256;
  static const _phases = {
    'starting',
    'ready',
    'startupFailed',
    'startupCleanupFailed',
    'networkChanged',
    'systemWake',
    'manualRefresh',
    'online',
    'offline',
    'sendStarted',
    'sent',
    'queued',
    'sendFailed',
    'sendCancelled',
    'sendUnknown',
    'receiveStarted',
    'transportCommitted',
    'received',
    'receiveFailed',
    'receiveCancelled',
    'receiveHistoryFailed',
    'receiveClipboardFailed',
    'receivePrivateFallback',
    'receiveCleanupFailed',
    'recoveryStarted',
    'recoveryComplete',
    'recoveryFailed',
    'recoveryPrivate',
    'shutdownStarted',
    'shutdownComplete',
    'shutdownFailed',
    'cleanupFailed',
    'folderStarted',
    'folderComplete',
    'folderFailed',
  };
  static final _startupPhase = RegExp(
    r'^startup_(preferences|identity|storeOpen|storeLoad|deviceInfo|relayCredentials|node|delivery|trust|nodeInfo|complete)_(begin|done|failed)$',
  );
  static bool isPhaseAllowed(String phase) =>
      _phases.contains(phase) || _startupPhase.hasMatch(phase);

  final Queue<String> _pending = Queue();
  Future<void> _tail = Future.value();
  bool _flushScheduled = false, _clearing = false, _unavailable = false;
  int _dropped = 0;
  int _nextOperation = DateTime.now().microsecondsSinceEpoch;

  DiagnosticOperation beginOperation() =>
      DiagnosticOperation._(++_nextOperation);

  void record(
    String phase, {
    DiagnosticOperation? operation,
    TransferFailure? failure,
    int? count,
  }) {
    if (_clearing || !isPhaseAllowed(phase)) return;
    final line =
        '${jsonEncode({'time': DateTime.now().toUtc().toIso8601String(), 'platform': Platform.operatingSystem, 'phase': phase, if (operation != null) 'operation': operation.id, if (operation != null) 'elapsedMs': operation.elapsedMs, if (failure != null) 'code': failure.name, if (count != null && count >= 0) 'count': count})}\n';
    // All serialized strings above are ASCII, so character and byte sizes agree.
    if (line.length > segmentBytes) {
      _dropped++;
      return;
    }
    if (_pending.length == _maxPending) {
      _pending.removeFirst();
      _dropped++;
    }
    _pending.addLast(line);
    if (!_flushScheduled) {
      _flushScheduled = true;
      unawaited(
        _serialize(() async {
          _flushScheduled = false;
          await _flush();
        }),
      );
    }
  }

  Future<void> flush() => _serialize(_flush);

  Future<T> _serialize<T>(Future<T> Function() action) {
    final result = _tail.then((_) => action());
    _tail = result.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return result;
  }

  Future<void> _flush() async {
    if (_pending.isEmpty || _clearing) return;
    var writing = 0;
    try {
      final directory = await _directory();
      await directory.create(recursive: true);
      final current = File('${directory.path}/current.jsonl');
      final previous = File('${directory.path}/previous.jsonl');
      var length = await current.exists() ? await current.length() : 0;
      while (_pending.isNotEmpty && !_clearing) {
        if (length + _pending.first.length > segmentBytes) {
          if (await previous.exists()) await previous.delete();
          if (await current.exists()) {
            if (length > segmentBytes) {
              await current.delete();
            } else {
              await current.rename(previous.path);
            }
          }
          length = 0;
        }
        final batch = StringBuffer();
        while (_pending.isNotEmpty &&
            length + batch.length + _pending.first.length <= segmentBytes) {
          batch.write(_pending.removeFirst());
          writing++;
        }
        if (writing == 0) continue;
        await current.writeAsString(
          batch.toString(),
          mode: FileMode.append,
          flush: true,
        );
        length += batch.length;
        writing = 0;
      }
      _unavailable = false;
    } catch (_) {
      // Logging is never part of the transfer or startup commit path.
      _dropped += writing + _pending.length;
      _pending.clear();
      _unavailable = true;
    }
  }

  Future<DiagnosticJournalSnapshot> snapshot() => _serialize(() async {
    final lines = <String>[];
    var unavailable = _unavailable;
    try {
      final directory = await _directory();
      for (final name in ['previous.jsonl', 'current.jsonl']) {
        final file = File('${directory.path}/$name');
        if (!await file.exists()) continue;
        if (await file.length() > segmentBytes) {
          unavailable = true;
          continue;
        }
        for (final line in await file.readAsLines()) {
          final safe = _safeLine(line);
          if (safe != null) lines.add(safe);
        }
      }
    } catch (_) {
      unavailable = true;
    }
    return (lines: lines, unavailable: unavailable, dropped: _dropped);
  });

  // Only reconstruct the explicitly allowed fields, even after a corrupt or
  // manually altered local journal. Never export arbitrary JSON strings.
  static String? _safeLine(String line) {
    try {
      final value = jsonDecode(line);
      if (value is! Map ||
          value['phase'] is! String ||
          !isPhaseAllowed(value['phase'] as String) ||
          value['time'] is! String ||
          value['platform'] is! String)
        return null;
      final time = DateTime.tryParse(value['time'] as String);
      if (time == null ||
          !const {
            'android',
            'ios',
            'macos',
            'windows',
            'linux',
          }.contains(value['platform']))
        return null;
      final safe = <String, Object>{
        'time': time.toUtc().toIso8601String(),
        'platform': value['platform'] as String,
        'phase': value['phase'] as String,
      };
      for (final key in ['operation', 'elapsedMs', 'count']) {
        final number = value[key];
        if (number is int && number >= 0) safe[key] = number;
      }
      final code = value['code'];
      if (TransferFailure.values.any((failure) => failure.name == code)) {
        safe['code'] = code as String;
      }
      return jsonEncode(safe);
    } catch (_) {
      return null;
    }
  }

  Future<void> clear() {
    _clearing = true;
    _pending.clear();
    return _serialize(() async {
      try {
        final directory = await _directory();
        for (final name in ['previous.jsonl', 'current.jsonl']) {
          final file = File('${directory.path}/$name');
          if (await file.exists()) await file.delete();
        }
        _unavailable = false;
        _dropped = 0;
      } finally {
        _clearing = false;
      }
    });
  }
}
