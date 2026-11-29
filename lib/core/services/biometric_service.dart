import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:local_auth/local_auth.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:cryptography/cryptography.dart';

import 'log_service.dart';

class BiometricService {
  final LocalAuthentication _auth = LocalAuthentication();

  /// Dedicated Android storage namespace for biometric credentials.
  ///
  /// The sync layer also uses flutter_secure_storage, and sharing the plugin's
  /// default store caused two problems after the 9.x -> 11.x upgrade:
  /// legacy entries written with the removed v9 ciphers are unreadable, and
  /// v11 had shared-key issues between instances on the same store. A separate
  /// namespace gets its own prefs file and Keystore alias, so biometrics are
  /// isolated from sync and start from a clean key.
  static const _androidOptions =
      AndroidOptions(storageNamespace: 'peadra_biometric');

  final FlutterSecureStorage _storage =
      const FlutterSecureStorage(aOptions: _androidOptions);

  /// The pre-namespace store. Only read once to migrate readable credentials.
  final FlutterSecureStorage _legacyStorage = const FlutterSecureStorage();

  static const String _keyUserId = 'biometric_user_id';
  static const String _keyUsername = 'biometric_username';
  static const String _keyEncryption = 'biometric_encryption_key';

  bool _legacyMigrationDone = false;

  /// Copies credentials written before the namespace split into the new store.
  /// Failures (e.g. entries left unreadable by the v9 -> v11 upgrade) are
  /// logged and ignored: the user simply re-enables biometric login.
  Future<void> _migrateLegacyOnce() async {
    if (_legacyMigrationDone) return;
    _legacyMigrationDone = true;
    if (!Platform.isAndroid) return;
    try {
      final userId = await _legacyStorage.read(key: _keyUserId);
      final username = await _legacyStorage.read(key: _keyUsername);
      if (userId == null || username == null) return;
      final encryptionKey = await _legacyStorage.read(key: _keyEncryption);
      await _storage.write(key: _keyUserId, value: userId);
      await _storage.write(key: _keyUsername, value: username);
      if (encryptionKey != null) {
        await _storage.write(key: _keyEncryption, value: encryptionKey);
      }
      await _legacyStorage.delete(key: _keyUserId);
      await _legacyStorage.delete(key: _keyUsername);
      await _legacyStorage.delete(key: _keyEncryption);
      LogService().log('Biometric credentials migrated to new storage namespace');
    } catch (e) {
      LogService().warn('Biometric legacy migration skipped: $e');
    }
  }

  Future<bool> isAvailable() async {
    if (Platform.isLinux) return false;
    try {
      return await _auth.isDeviceSupported();
    } on PlatformException {
      return false;
    } on LocalAuthException {
      return false;
    }
  }

  Future<bool> authenticate({String? reason}) async {
    try {
      final result = await _auth.authenticate(
        localizedReason: reason ?? 'Authenticate to continue',
      );
      LogService().log('Biometric authenticate result: $result');
      return result;
    } on PlatformException catch (e) {
      LogService().log('Biometric PlatformException: ${e.code} ${e.message}');
      return false;
    } on LocalAuthException catch (e) {
      LogService().log('Biometric LocalAuthException: ${e.code}');
      return false;
    } catch (e) {
      LogService().log('Biometric unexpected error: $e');
      return false;
    }
  }

  Future<void> saveCredentials(String userId, String username,
      {SecretKey? encryptionKey}) async {
    final keyB64 = encryptionKey == null
        ? null
        : base64Encode((await encryptionKey.extract()).bytes);
    // Sequential writes: concurrent writes on the same secure store were a
    // source of lost entries in flutter_secure_storage 11.x.
    await _storage.write(key: _keyUserId, value: userId);
    await _storage.write(key: _keyUsername, value: username);
    if (keyB64 != null) {
      await _storage.write(key: _keyEncryption, value: keyB64);
    }
  }

  Future<Map<String, dynamic>?> loadCredentials() async {
    try {
      await _migrateLegacyOnce();
      final userId = await _storage.read(key: _keyUserId);
      final username = await _storage.read(key: _keyUsername);
      if (userId != null && username != null) {
        return {
          'userId': userId,
          'username': username,
          'encryptionKey': await _storage.read(key: _keyEncryption),
        };
      }
      return null;
    } catch (e) {
      // A broken/unreadable keystore entry must not break login: treat it as
      // "no biometric credentials" so the password flow still works.
      LogService().warn('Biometric credentials unreadable: $e');
      return null;
    }
  }

  Future<void> clearCredentials() async {
    try {
      await _storage.delete(key: _keyUserId);
      await _storage.delete(key: _keyUsername);
      await _storage.delete(key: _keyEncryption);
    } catch (e) {
      LogService().warn('Could not clear biometric credentials: $e');
    }
    if (Platform.isAndroid) {
      try {
        await _legacyStorage.delete(key: _keyUserId);
        await _legacyStorage.delete(key: _keyUsername);
        await _legacyStorage.delete(key: _keyEncryption);
      } catch (_) {
        // Legacy store may be unreadable after the storage upgrade; the new
        // namespace is already cleared, which is what matters.
      }
    }
  }

  Future<bool> hasStoredCredentials() async {
    try {
      final userId = await _storage.read(key: _keyUserId);
      return userId != null;
    } catch (e) {
      LogService().warn('Biometric credential probe failed: $e');
      return false;
    }
  }
}
