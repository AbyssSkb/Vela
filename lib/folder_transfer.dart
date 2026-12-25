import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import 'src/rust/api/folder.dart';

/// One archive operation at a time. Android's SAF trees cannot be passed to
/// Rust as filesystem paths. Own their staged copies until pack/restore ends.
class FolderTransfer {
  static const _files = MethodChannel('vela/files');
  static bool get usesDocumentTree => Platform.isAndroid;
  FolderArchiveJob? _job;

  Future<String?> pickSource() => usesDocumentTree
      ? _files.invokeMethod<String>('pickFolder')
      : FilePicker.getDirectoryPath();

  Future<String?> pickDestination() =>
      _files.invokeMethod<String>('pickFolder', {'write': true});

  Future<void> cancel() async {
    final stopping = _job?.cancel();
    if (usesDocumentTree) {
      await _files.invokeMethod<void>('cancelFolder').catchError((Object _) {});
    }
    await stopping;
  }

  Future<FolderArchiveJob> _start(bool Function() cancelled) async {
    final job = await newFolderArchiveJob();
    if (cancelled()) {
      await job.cancel();
      throw StateError('[vela:cancelled] folder operation cancelled');
    }
    return _job = job;
  }

  Future<void> _cleanup(
    Directory? directory,
    void Function(Object) onError,
  ) async {
    if (directory == null) return;
    try {
      await directory.delete(recursive: true);
    } catch (error) {
      onError(error);
    }
  }

  Future<String> pack(
    String source, {
    required bool Function() cancelled,
    required void Function(Object) onCleanupFailed,
  }) async {
    Directory? stage;
    try {
      if (usesDocumentTree) {
        final result = await _files.invokeMapMethod<String, String>(
          'stageFolder',
          {'tree': source},
        );
        if (result?['temporary'] case final path?) stage = Directory(path);
        source =
            result?['path'] ??
            (throw StateError('Could not read selected folder'));
      }
      final job = await _start(cancelled);
      final temporary = await getTemporaryDirectory();
      return await job.pack(source: source, outputDir: temporary.path);
    } finally {
      _job = null;
      await _cleanup(stage, onCleanupFailed);
    }
  }

  Future<String> restore(
    String archive, {
    required String? tree,
    required bool Function() cancelled,
    required void Function(Object) onCleanupFailed,
  }) async {
    Directory? stage, destination;
    try {
      if (usesDocumentTree) {
        final result = await _files.invokeMapMethod<String, String>(
          'stageFolderArchive',
          {'path': archive},
        );
        if (result?['temporary'] case final path?) stage = Directory(path);
        if (stage == null || result?['path'] == null) {
          throw StateError('Could not read archive');
        }
        archive = result!['path']!;
        destination = await (await getTemporaryDirectory()).createTemp(
          'vela-restore-',
        );
      }
      final job = await _start(cancelled);
      final restored = await job.restore(
        archive: archive,
        outputDir: destination?.path ?? File(archive).parent.path,
      );
      _job = null;
      if (!usesDocumentTree) return restored;
      if (cancelled()) {
        throw StateError('[vela:cancelled] folder operation cancelled');
      }
      return await _files.invokeMethod<String>('saveFolder', {
            'tree': tree,
            'path': restored,
          }) ??
          (throw StateError('Could not save folder'));
    } finally {
      _job = null;
      await _cleanup(stage, onCleanupFailed);
      await _cleanup(destination, onCleanupFailed);
    }
  }
}
