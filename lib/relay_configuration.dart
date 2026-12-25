import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

bool useCustomRelays(bool enabled, List<String> relays) =>
    enabled && relays.isNotEmpty;

/// Preferences contain only origins. Credentials stay in the same profile's
/// secure store and must be in place before a replacement node can start.
class RelayConfiguration {
  RelayConfiguration(this._preferences, this._storage, this._profile);

  final SharedPreferences _preferences;
  final FlutterSecureStorage _storage;
  final String _profile;

  String get _origins => 'custom_relays_$_profile';
  String get _enabled => 'custom_relays_enabled_$_profile';
  String _key(String url) =>
      'relay_token_${_profile}_${base64Url.encode(utf8.encode(url))}';

  List<String> get relays => _preferences.getStringList(_origins) ?? [];
  bool get enabled => _preferences.getBool(_enabled) ?? true;
  Future<String?> readToken(String url) => _storage.read(key: _key(url));

  Future<void> _token(String url, String? value) => value == null
      ? _storage.delete(key: _key(url))
      : _storage.write(key: _key(url), value: value);

  Future<void> _save(Future<bool> write) async {
    if (!await write) throw StateError('Could not save relay settings');
  }

  Future<void> setEnabled(bool value, Future<void> Function() restart) async {
    final old = enabled;
    if (old == value) return;
    try {
      await _save(_preferences.setBool(_enabled, value));
      await restart();
    } catch (_) {
      await _save(_preferences.setBool(_enabled, old));
      rethrow;
    }
  }

  Future<String> put(
    String url,
    String? token,
    Future<void> Function() restart, {
    String? replaces,
  }) async {
    final canonical = Uri.parse(url).replace(path: '/').toString();
    final previous = relays;
    if (canonical != replaces && previous.contains(canonical)) {
      throw StateError('Duplicate relay');
    }
    final next = [...previous];
    if (replaces == null) {
      next.add(canonical);
    } else {
      next[next.indexOf(replaces)] = canonical;
    }
    final oldToken = replaces == canonical ? await readToken(canonical) : null;
    try {
      await _token(canonical, token);
      await _apply(previous, next, restart);
    } catch (_) {
      await _token(canonical, oldToken);
      rethrow;
    }
    if (replaces != null && replaces != canonical) await _forget(replaces);
    return canonical;
  }

  Future<void> remove(String url, Future<void> Function() restart) async {
    final previous = relays;
    await _apply(
      previous,
      previous.where((item) => item != url).toList(),
      restart,
    );
    await _forget(url);
  }

  Future<void> _apply(
    List<String> previous,
    List<String> next,
    Future<void> Function() restart,
  ) async {
    try {
      await _save(_preferences.setStringList(_origins, next));
      if (enabled) await restart();
    } catch (_) {
      await _save(_preferences.setStringList(_origins, previous));
      rethrow;
    }
  }

  Future<void> _forget(String url) async {
    try {
      await _token(url, null);
    } catch (_) {
      // The new node and stored list already agree. Don't roll the UI back.
      debugPrint('Could not delete an unused relay token');
    }
  }
}
