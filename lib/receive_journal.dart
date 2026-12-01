import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import 'content_kind.dart';
import 'received_storage.dart';

class ReceiveRecoveryLimitExceeded implements Exception {
  const ReceiveRecoveryLimitExceeded();

  @override
  String toString() =>
      '[vela:save_failed] pending receive recovery limit reached';
}

/// A private intent exists before transport; Rust commits the checksummed
/// completion marker before acknowledging the sender. External publication
/// references are recorded before removing the private source files.
class ReceiveJournal {
  ReceiveJournal._(this.directory, this._intent);

  // Stop admitting new operations rather than deleting records or files whose
  // publication state cannot be established. The app has one receiving job.
  static const maxPending = 128;
  static const _intentBytes = 64 * 1024;
  // A batch may hold 100 fully qualified paths, including long Windows paths.
  static const _markerBytes = 8 * 1024 * 1024;

  final Directory directory;
  final Map<String, dynamic> _intent;
  String get id => directory.uri.pathSegments.where((s) => s.isNotEmpty).last;
  TransferKind get kind => TransferKind.fromWire(_intent['kind'] as String);
  String get offeredName => _intent['offeredName'] as String;
  String get contentName => _intent['contentName'] as String;
  String get sender => _intent['sender'] as String;
  String? get batchId => _intent['batchId'] as String?;
  DateTime get time => DateTime.parse(_intent['time'] as String);
  String get destination =>
      ownsStaging ? _ownedStaging.path : _intent['destination'] as String;
  Directory get _ownedStaging =>
      Directory('${directory.parent.parent.path}/.vela-$id');
  bool get ownsStaging => _intent['ownsStaging'] == true;
  int get count => _intent['count'] as int;
  String get completionPath => '${directory.path}/complete.json';
  File get _published => File('${directory.path}/published.json');
  File get _cancelled => File('${directory.path}/cancelled');

  static Future<Directory> root(String profile) async => Directory(
    '${(await getApplicationSupportDirectory()).path}/Vela/$profile/receive-recovery',
  ).create(recursive: true);

  static bool _isRecoveryDirectory(FileSystemEntity entity) =>
      entity is Directory &&
      entity.uri.pathSegments
          .where((s) => s.isNotEmpty)
          .last
          .startsWith('receive-');

  static Future<Object?> _read(File file, int limit) async {
    if (await FileSystemEntity.type(file.path, followLinks: false) !=
            FileSystemEntityType.file ||
        await file.length() > limit) {
      throw const FormatException(
        'Invalid receive recovery metadata size or type',
      );
    }
    return jsonDecode(await file.readAsString());
  }

  static Future<ReceiveJournal> begin({
    required String profile,
    required String destination,
    required bool staging,
    required TransferKind kind,
    required String offeredName,
    required String contentName,
    required String sender,
    required String? batchId,
    required int count,
  }) async {
    final journalRoot = await root(profile);
    var pending = 0;
    await for (final entity in journalRoot.list(followLinks: false)) {
      if (_isRecoveryDirectory(entity) && ++pending >= maxPending) {
        throw const ReceiveRecoveryLimitExceeded();
      }
    }
    final directory = await journalRoot.createTemp('receive-');
    final data = staging
        ? '${directory.parent.parent.path}/.vela-${directory.uri.pathSegments.where((s) => s.isNotEmpty).last}'
        : destination;
    final journal = ReceiveJournal._(directory, {
      'kind': kind.wireName,
      'offeredName': offeredName,
      'contentName': contentName,
      'sender': sender,
      'batchId': batchId,
      'time': DateTime.now().toIso8601String(),
      'destination': data,
      'ownsStaging': staging,
      'count': count,
    });
    try {
      await journal._write('intent.json', journal._intent);
      if (staging) await Directory(data).create();
      return journal;
    } catch (_) {
      await directory.delete(recursive: true);
      rethrow;
    }
  }

  static Future<List<ReceiveJournal>> pending(
    String profile, {
    VoidCallback? onUnreadable,
  }) async {
    final result = <ReceiveJournal>[];
    await for (final entity in (await root(profile)).list(followLinks: false)) {
      if (!_isRecoveryDirectory(entity)) {
        continue;
      }
      if (result.length >= maxPending) {
        onUnreadable?.call();
        break;
      }
      try {
        final data = await _read(
          File('${entity.path}/intent.json'),
          _intentBytes,
        );
        final intent = Map<String, dynamic>.from(data as Map);
        final journal = ReceiveJournal._(entity as Directory, intent);
        if (intent['ownsStaging'] is! bool ||
            intent['destination'] is! String ||
            !Directory(intent['destination'] as String).isAbsolute ||
            intent['offeredName'] is! String ||
            intent['contentName'] is! String ||
            intent['sender'] is! String ||
            (intent['batchId'] != null && intent['batchId'] is! String) ||
            intent['time'] is! String ||
            DateTime.tryParse(intent['time'] as String) == null ||
            journal.count < 1 ||
            journal.count > 100 ||
            (journal.kind == TransferKind.batch
                ? journal.count < 2
                : journal.count != 1)) {
          throw const FormatException('Invalid receive recovery intent');
        }
        result.add(journal);
      } catch (error) {
        // An unreadable intent is not permission to delete potentially saved data.
        onUnreadable?.call();
        debugPrint(
          'Could not read receive recovery intent: ${error.runtimeType}',
        );
      }
    }
    return result;
  }

  Future<void> _write(String name, Object value) async {
    final bytes = utf8.encode(jsonEncode(value));
    final limit = name == 'intent.json' ? _intentBytes : _markerBytes;
    if (bytes.length > limit) {
      throw const FormatException('Receive recovery metadata exceeds limit');
    }
    final temporary = File('${directory.path}/$name.tmp');
    await temporary.writeAsBytes(bytes, flush: true);
    await temporary.rename('${directory.path}/$name');
  }

  Future<void> recordPublished(List<SavedReceivedFile> files) =>
      _write('published.json', [
        for (final file in files)
          {'path': file.reference, 'name': file.name, 'size': file.size},
      ]);

  Future<void> recordCancelled() => _write('cancelled', true);

  Future<bool> get hasCompletion => File(completionPath).exists();

  /// Verifies the exact paths and contents Rust committed, not merely file existence.
  Future<List<SavedReceivedFile>> verifiedFiles() async {
    final values = await _read(File(completionPath), _markerBytes) as List;
    if (values.length != count || count < 1 || count > 100) {
      throw const FormatException('Incomplete receive marker');
    }
    final files = <SavedReceivedFile>[];
    final seen = <String>{};
    for (final value in values) {
      final map = value as Map;
      final path = map['path'] as String;
      final size = map['size'] as int;
      final file = File(path);
      if (!file.isAbsolute ||
          file.parent.absolute.uri.normalizePath() !=
              Directory(destination).absolute.uri.normalizePath() ||
          !seen.add(path) ||
          size < 0 ||
          await FileSystemEntity.type(path, followLinks: false) !=
              FileSystemEntityType.file ||
          await file.length() != size ||
          (await crypto.sha256.bind(file.openRead()).first).toString() !=
              map['sha256']) {
        throw const FormatException(
          'Received data no longer matches completion marker',
        );
      }
      files.add(
        SavedReceivedFile(
          reference: path,
          name: file.uri.pathSegments.last,
          size: size,
        ),
      );
    }
    return files;
  }

  Future<List<SavedReceivedFile>?> publishedFiles(
    ReceivedStorage storage,
  ) async {
    if (!await _published.exists()) return null;
    final values = await _read(_published, _markerBytes) as List;
    if (values.length != count)
      throw const FormatException('Incomplete receive publication');
    final files = <SavedReceivedFile>[];
    for (final value in values) {
      final map = value as Map;
      final file = SavedReceivedFile(
        reference: map['path'] as String,
        name: map['name'] as String,
        size: map['size'] as int,
      );
      if (!await storage.exists(file.reference)) return null;
      files.add(file);
    }
    return files;
  }

  Future<bool> discardIfUncommitted() async {
    if (!await _cancelled.exists() &&
        (await hasCompletion || await _published.exists()))
      return false;
    await finish(removeStaging: true);
    return true;
  }

  Future<void> finish({bool removeStaging = false}) async {
    if (removeStaging && ownsStaging) {
      final staging = _ownedStaging;
      if (await staging.exists()) await staging.delete(recursive: true);
    }
    if (await directory.exists()) await directory.delete(recursive: true);
  }
}
