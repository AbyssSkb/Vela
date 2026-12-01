import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:pasteboard/pasteboard.dart';

class PlatformClipboard {
  const PlatformClipboard({this.platform});

  final TargetPlatform? platform;
  static const linuxImageLimit = 64 * 1024 * 1024;
  static const channel = MethodChannel('vela/clipboard');

  String get _os => platform?.name.toLowerCase() ?? Platform.operatingSystem;
  bool get _usesDocumentProvider => _os == 'android';

  Future<({List<String> files, Uint8List? image, String? text})> read() async {
    final androidImage = _usesDocumentProvider ? await readImage() : null;
    final files = androidImage == null ? await readFiles() : const <String>[];
    if (files.isNotEmpty) return (files: files, image: null, text: null);
    final image = _usesDocumentProvider ? androidImage : await readImage();
    final text = image == null
        ? (await Clipboard.getData(Clipboard.kTextPlain))?.text
        : null;
    return (files: files, image: image, text: text);
  }

  Future<List<String>> readFiles() async =>
      _usesDocumentProvider || _os == 'linux'
      ? await channel.invokeListMethod<String>('files') ?? const []
      : Pasteboard.files();

  Future<Uint8List?> readImage() => _os == 'linux'
      ? channel.invokeMethod<Uint8List>('image')
      : Pasteboard.image;

  Future<void> writeText(String text) => _usesDocumentProvider
      ? channel.invokeMethod<void>('writeText', {'text': text})
      : Clipboard.setData(ClipboardData(text: text));

  Future<void> writeImage(Uint8List image) async {
    if (_os == 'linux' && image.length > linuxImageLimit) {
      throw StateError('Clipboard image exceeds the size limit');
    }
    if (_os == 'linux' || _os == 'windows') {
      await channel.invokeMethod<void>('writeImage', {'bytes': image});
    } else {
      await Pasteboard.writeImage(image);
    }
  }

  Future<void> writeImageFile(File file) async {
    if (_os != 'linux') {
      await writeImage(await file.readAsBytes());
      return;
    }
    final handle = await file.open();
    final Uint8List image;
    try {
      final size = await handle.length();
      if (size > linuxImageLimit) {
        throw StateError('Clipboard image exceeds the size limit');
      }
      image = await handle.read(size);
      if (image.length != size || await handle.length() != size) {
        throw StateError('Clipboard image changed while reading');
      }
    } finally {
      await handle.close();
    }
    await writeImage(image);
  }

  Future<void> writeFiles(List<String> references) async {
    if (_usesDocumentProvider || _os == 'windows' || _os == 'linux') {
      await channel.invokeMethod<void>('writeFiles', {'paths': references});
    } else if (!await Pasteboard.writeFiles(references)) {
      throw StateError('Clipboard rejected received files');
    }
  }
}

String? detectHttpLink(String text) {
  final value = text.trim();
  if (value.contains(RegExp(r'\s'))) return null;
  final uri = Uri.tryParse(value);
  return uri != null &&
          (uri.scheme == 'http' || uri.scheme == 'https') &&
          uri.host.isNotEmpty
      ? uri.toString()
      : null;
}
