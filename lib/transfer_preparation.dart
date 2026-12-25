import 'dart:convert';
import 'dart:io';

import 'package:desktop_drop/desktop_drop.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart';
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import 'clipboard_content.dart';
import 'content_kind.dart';
import 'l10n/generated/app_localizations.dart';
import 'pending_share.dart';
import 'prepared_transfer.dart';

String contentPreview(String text, int limit) {
  final runes = text.trim().runes.take(limit + 1).toList();
  return runes.length <= limit
      ? String.fromCharCodes(runes)
      : '${String.fromCharCodes(runes.take(limit))}…';
}

/// Convert platform-backed inputs into a transfer owning only its own temporary files.
class TransferPreparation {
  TransferPreparation(this._clipboard, this._labels, this._onCleanupFailed);

  final PlatformClipboard _clipboard;
  final AppLocalizations Function() _labels;
  AppLocalizations get t => _labels();
  final void Function(Object) _onCleanupFailed;
  final _shareItemNames = Expando<Future<List<String>>>();

  Future<List<String>?> pickMedia() =>
      const MethodChannel('vela/files').invokeListMethod<String>('pickMedia');

  Future<PreparedTransfer?> pickFiles({bool media = false}) async {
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
        final path = await PlatformClipboard.channel.invokeMethod<String>(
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
        await cleanup(
          PreparedTransfer(paths: paths, ownedTemporaryPaths: paths),
        );
      }
      rethrow;
    }
  }

  Future<PreparedTransfer> share(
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

  Future<PreparedTransfer> clipboard() async {
    final (:files, :image, :text) = await _clipboard.read();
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
      textPreview: contentPreview(text, 240),
    );
  }

  Future<List<String>> itemNames(List<String> uris) async {
    try {
      final names = await const MethodChannel('vela/files')
          .invokeListMethod<String?>('itemNames', {'sources': uris});
      return names?.whereType<String>().toList() ?? [];
    } catch (e) {
      debugPrint('Could not read shared item names: ${e.runtimeType}');
      return [];
    }
  }

  Future<List<String>>? namesForShare(PendingShare share) {
    final uris = share.uris;
    return uris == null ? null : _shareItemNames[share] ??= itemNames(uris);
  }

  Future<void> cleanup(PreparedTransfer content) async {
    try {
      await content.deleteOwnedTemporaryFiles();
    } catch (e) {
      _onCleanupFailed(e);
      debugPrint('Could not remove temporary content: ${e.runtimeType}');
    }
  }
}

/// A drag can reference security-scoped files and files promised by another
/// app. Keep both alive until every retry has released the input.
class DropResources {
  DropResources(List<DropItem> items, this._onCleanupFailed)
    : _files = [
        for (final item in items)
          if (item.fromPromise) item.path,
      ];

  final _bookmarks = <Uint8List>[];
  final List<String> _files;
  final void Function(Object) _onCleanupFailed;
  bool _released = false;

  Future<void> acquire(List<DropItem> items) async {
    for (final item in items) {
      final bookmark = item.extraAppleBookmark;
      if (bookmark != null && bookmark.isNotEmpty) {
        if (await DesktopDrop.instance.startAccessingSecurityScopedResource(
          bookmark: bookmark,
        )) {
          _bookmarks.add(bookmark);
        }
      }
      if (!await File(item.path).exists()) {
        throw StateError('Dropped file unavailable');
      }
    }
  }

  Future<void> release() async {
    if (_released) return;
    _released = true;
    for (final bookmark in _bookmarks) {
      try {
        await DesktopDrop.instance.stopAccessingSecurityScopedResource(
          bookmark: bookmark,
        );
      } catch (e) {
        _onCleanupFailed(e);
        debugPrint('Could not release dropped file: ${e.runtimeType}');
      }
    }
    for (final path in _files) {
      try {
        await File(path).delete();
      } catch (e) {
        _onCleanupFailed(e);
        debugPrint('Could not remove temporary dropped file: ${e.runtimeType}');
      }
    }
  }
}
