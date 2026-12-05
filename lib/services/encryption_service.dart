import 'dart:convert';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

class EncryptionService {
  static const String algorithmName = 'aes-256-gcm';
  static const String recoveryAlgorithmName = 'pbkdf2-sha256+aes-256-gcm';
  static const int schemaVersion = 1;
  static const int _recoveryIterations = 310000;
  static const int _recoveryKeyBits = 256;

  final FlutterSecureStorage? _secureStorage;
  final Map<String, String>? _memoryStore;
  final AesGcm _algorithm = AesGcm.with256bits();

  EncryptionService({
    FlutterSecureStorage? secureStorage,
    Map<String, String>? memoryStore,
  }) : _secureStorage = secureStorage ?? const FlutterSecureStorage(),
       _memoryStore = memoryStore;

  Future<List<int>> hiveKeyForUser(String? uid) {
    return _keyBytes('hive_${_scope(uid)}');
  }

  Future<String> exportCloudKeyForUser(String? uid) async {
    return base64Encode(await _keyBytes('cloud_${_scope(uid)}'));
  }

  Future<void> importCloudKeyForUser(String? uid, String encodedKey) async {
    await importCloudKeyringForUser(uid, [encodedKey]);
  }

  Future<List<String>> exportCloudKeyringForUser(String? uid) async {
    final scopedUid = _scope(uid);
    return (await _cloudKeysForDecrypt(scopedUid)).map(base64Encode).toList();
  }

  Future<void> importCloudKeyringForUser(
    String? uid,
    List<String> encodedKeys,
  ) async {
    final scopedUid = _scope(uid);
    final cloudKeys = <String, List<int>>{};
    for (final encodedKey in encodedKeys) {
      final cloudKey = base64Decode(encodedKey);
      if (cloudKey.length != 32) {
        throw const FormatException('Account cloud key has invalid length');
      }
      cloudKeys[base64Encode(cloudKey)] = cloudKey;
    }
    if (cloudKeys.isEmpty) {
      throw const FormatException('Account cloud keyring is empty');
    }
    final importedKeys = cloudKeys.values.toList();
    await _rememberCurrentCloudKeyAsLegacy(scopedUid, except: importedKeys);
    await _write(
      'navi_e2ee_key_cloud_$scopedUid',
      base64Encode(importedKeys.first),
    );
    await _writeLegacyCloudKeys(scopedUid, [
      ...importedKeys.skip(1),
      ...await _legacyCloudKeys(scopedUid),
    ]);
  }

  Future<String> exportRecoveryKit(String? uid, String passphrase) async {
    final normalizedPassphrase = passphrase.trim();
    if (normalizedPassphrase.length < 12) {
      throw ArgumentError('Recovery passphrase must be at least 12 characters');
    }

    final scopedUid = _scope(uid);
    final cloudKeys = await _cloudKeysForDecrypt(scopedUid);
    final salt = _algorithm.newNonce();
    final wrappingKey = await _recoverySecretKey(
      normalizedPassphrase,
      salt: salt,
    );
    final encryptedKeys = <Map<String, dynamic>>[];
    for (final key in cloudKeys) {
      encryptedKeys.add(await _encryptRecoveryKey(key, wrappingKey));
    }

    return jsonEncode({
      'format': 'navi-e2ee-recovery-kit',
      'schemaVersion': schemaVersion,
      'scope': scopedUid,
      'kdf': {
        'algorithm': 'pbkdf2-sha256',
        'iterations': _recoveryIterations,
        'salt': base64Encode(salt),
        'bits': _recoveryKeyBits,
      },
      'encryption': encryptedKeys.first,
      'keyring': encryptedKeys,
    });
  }

  Future<List<String>> importRecoveryKit(
    String? uid,
    String passphrase,
    String recoveryKit, {
    bool persist = true,
  }) async {
    final decoded = jsonDecode(recoveryKit);
    if (decoded is! Map) {
      throw const FormatException('Recovery kit is not a JSON object');
    }
    final kit = decoded.map((key, value) => MapEntry(key.toString(), value));
    if (kit['format'] != 'navi-e2ee-recovery-kit') {
      throw const FormatException('Unsupported recovery kit format');
    }

    final scopedUid = _scope(uid);
    if (kit['scope']?.toString() != scopedUid) {
      throw const FormatException('Recovery kit belongs to a different user');
    }

    final kdf = kit['kdf'];
    final encryption = kit['encryption'];
    if (kdf is! Map || encryption is! Map) {
      throw const FormatException('Recovery kit is missing key metadata');
    }
    if (kdf['algorithm'] != 'pbkdf2-sha256' ||
        encryption['algorithm'] != recoveryAlgorithmName) {
      throw const FormatException('Unsupported recovery kit algorithm');
    }

    final iterations = _intFromJson(kdf['iterations'], _recoveryIterations);
    final bits = _intFromJson(kdf['bits'], _recoveryKeyBits);
    final salt = base64Decode(kdf['salt']?.toString() ?? '');
    if (iterations < 100000 ||
        iterations > 1000000 ||
        bits != 256 ||
        (salt.length != 12 && salt.length != 16)) {
      throw const FormatException('Unsupported recovery key parameters');
    }
    final wrappingKey = await _recoverySecretKey(
      passphrase.trim(),
      salt: salt,
      iterations: iterations,
      bits: bits,
    );
    final cloudKeys = <String, List<int>>{};
    final keyring = kit['keyring'];
    if (keyring is List && keyring.isNotEmpty) {
      for (final item in keyring) {
        if (item is! Map) {
          throw const FormatException('Recovery kit keyring is invalid');
        }
        final key = await _decryptRecoveryKey(item, wrappingKey);
        if (key.length != 32) {
          throw const FormatException('Recovery kit key has invalid length');
        }
        cloudKeys[base64Encode(key)] = key;
      }
    } else {
      final cloudKey = await _decryptRecoveryKey(encryption, wrappingKey);
      if (cloudKey.length != 32) {
        throw const FormatException('Recovery kit key has invalid length');
      }
      cloudKeys[base64Encode(cloudKey)] = cloudKey;
    }
    final importedKeys = cloudKeys.values.toList();
    if (importedKeys.isEmpty) {
      throw const FormatException('Recovery kit has no keys');
    }
    if (!persist) return importedKeys.map(base64Encode).toList();

    await _rememberCurrentCloudKeyAsLegacy(scopedUid, except: importedKeys);
    await _write(
      'navi_e2ee_key_cloud_$scopedUid',
      base64Encode(importedKeys.first),
    );
    await _writeLegacyCloudKeys(scopedUid, [
      ...importedKeys.skip(1),
      ...await _legacyCloudKeys(scopedUid),
    ]);
    return importedKeys.map(base64Encode).toList();
  }

  Future<Map<String, dynamic>> encryptJson(
    String? uid,
    Map<String, dynamic> payload,
  ) async {
    final secretKey = SecretKey(await _keyBytes('cloud_${_scope(uid)}'));
    final nonce = _algorithm.newNonce();
    final clearText = utf8.encode(jsonEncode(payload));
    final secretBox = await _algorithm.encrypt(
      clearText,
      secretKey: secretKey,
      nonce: nonce,
    );
    return {
      'schemaVersion': schemaVersion,
      'encryption': {
        'algorithm': algorithmName,
        'nonce': base64Encode(secretBox.nonce),
        'ciphertext': base64Encode(secretBox.cipherText),
        'mac': base64Encode(secretBox.mac.bytes),
      },
    };
  }

  Future<Map<String, dynamic>> decryptJson(
    String? uid,
    Map<String, dynamic> encrypted,
  ) async {
    final encryption = encrypted['encryption'];
    if (encryption is! Map) {
      throw const FormatException('Missing encrypted payload');
    }
    if (encryption['algorithm'] != algorithmName) {
      throw const FormatException('Unsupported encryption algorithm');
    }
    final scopedUid = _scope(uid);
    final secretBox = SecretBox(
      base64Decode(encryption['ciphertext']?.toString() ?? ''),
      nonce: base64Decode(encryption['nonce']?.toString() ?? ''),
      mac: Mac(base64Decode(encryption['mac']?.toString() ?? '')),
    );

    List<int>? clearText;
    Object? lastError;
    for (final key in await _cloudKeysForDecrypt(scopedUid)) {
      try {
        clearText = await _algorithm.decrypt(
          secretBox,
          secretKey: SecretKey(key),
        );
        break;
      } catch (e) {
        lastError = e;
      }
    }
    if (clearText == null) {
      throw lastError ?? const FormatException('Unable to decrypt payload');
    }
    final decoded = jsonDecode(utf8.decode(clearText));
    if (decoded is Map) {
      return decoded.map((key, value) => MapEntry(key.toString(), value));
    }
    throw const FormatException('Encrypted payload is not a JSON object');
  }

  Future<List<int>> encryptBytes(
    String? uid,
    List<int> bytes, {
    bool local = false,
  }) async {
    final secretKey = SecretKey(
      await _keyBytes('${local ? 'audio' : 'cloud'}_${_scope(uid)}'),
    );
    final nonce = _algorithm.newNonce();
    final secretBox = await _algorithm.encrypt(
      bytes,
      secretKey: secretKey,
      nonce: nonce,
    );
    return utf8.encode(
      jsonEncode({
        'schemaVersion': schemaVersion,
        'encryption': {
          'algorithm': algorithmName,
          'nonce': base64Encode(secretBox.nonce),
          'ciphertext': base64Encode(secretBox.cipherText),
          'mac': base64Encode(secretBox.mac.bytes),
        },
      }),
    );
  }

  Future<List<int>> decryptBytes(
    String? uid,
    List<int> encryptedBytes, {
    bool local = false,
  }) async {
    final decoded = jsonDecode(utf8.decode(encryptedBytes));
    if (decoded is! Map) {
      throw const FormatException('Encrypted bytes payload is not an object');
    }
    final payload = decoded.map(
      (key, value) => MapEntry(key.toString(), value),
    );
    final encryption = payload['encryption'];
    if (encryption is! Map) {
      throw const FormatException('Missing encrypted bytes payload');
    }
    if (encryption['algorithm'] != algorithmName) {
      throw const FormatException('Unsupported encryption algorithm');
    }
    final keys = local
        ? [await _keyBytes('audio_${_scope(uid)}')]
        : await _cloudKeysForDecrypt(_scope(uid));
    Object? failure;
    for (final key in keys) {
      try {
        return await _algorithm.decrypt(
          SecretBox(
            base64Decode(encryption['ciphertext']?.toString() ?? ''),
            nonce: base64Decode(encryption['nonce']?.toString() ?? ''),
            mac: Mac(base64Decode(encryption['mac']?.toString() ?? '')),
          ),
          secretKey: SecretKey(key),
        );
      } catch (error) {
        failure = error;
      }
    }
    throw failure ?? const FormatException('Unable to decrypt recording');
  }

  static final _deviceKeyWrites = <String, Future<List<int>>>{};
  final _memoryKeyWrites = <String, Future<List<int>>>{};

  Future<List<int>> _keyBytes(String purpose) {
    final pending = _memoryStore == null ? _deviceKeyWrites : _memoryKeyWrites;
    return pending.putIfAbsent(
      purpose,
      () => _loadOrCreateKey(purpose).whenComplete(() {
        pending.remove(purpose);
      }),
    );
  }

  Future<List<int>> _loadOrCreateKey(String purpose) async {
    final storageKey = 'navi_e2ee_key_$purpose';
    final existing = await _read(storageKey);
    if (existing != null && existing.isNotEmpty) return base64Decode(existing);
    final secretKey = await _algorithm.newSecretKey();
    final bytes = await secretKey.extractBytes();
    await _write(storageKey, base64Encode(bytes));
    return bytes;
  }

  /// Persist before committing a manifest so an interrupted upgrade can resume.
  Future<String> prepareCloudRotationKey(String? uid) async =>
      base64Encode(await _keyBytes('staged_cloud_${_scope(uid)}'));

  Future<List<List<int>>> _cloudKeysForDecrypt(String scopedUid) async {
    final primary = await _keyBytes('cloud_$scopedUid');
    final keys = <String, List<int>>{base64Encode(primary): primary};
    for (final key in await _legacyCloudKeys(scopedUid)) {
      if (key.length == 32) {
        keys[base64Encode(key)] = key;
      }
    }
    final staged = await _read('navi_e2ee_key_staged_cloud_$scopedUid');
    if (staged != null && staged.isNotEmpty) {
      final key = base64Decode(staged);
      if (key.length == 32) keys[base64Encode(key)] = key;
    }
    return keys.values.toList();
  }

  Future<void> _rememberCurrentCloudKeyAsLegacy(
    String scopedUid, {
    required List<List<int>> except,
  }) async {
    final storageKey = 'navi_e2ee_key_cloud_$scopedUid';
    final existing = await _read(storageKey);
    final exceptKeys = except.map(base64Encode).toSet();
    if (existing == null || existing.isEmpty || exceptKeys.contains(existing)) {
      return;
    }
    await _writeLegacyCloudKeys(scopedUid, [
      base64Decode(existing),
      ...await _legacyCloudKeys(scopedUid),
    ]);
  }

  Future<List<List<int>>> _legacyCloudKeys(String scopedUid) async {
    final encoded = await _read('navi_e2ee_legacy_cloud_keys_$scopedUid');
    if (encoded == null || encoded.isEmpty) {
      return const [];
    }
    try {
      final decoded = jsonDecode(encoded);
      if (decoded is! List) {
        return const [];
      }
      return decoded
          .map((value) => base64Decode(value.toString()))
          .where((key) => key.length == 32)
          .toList();
    } catch (_) {
      return const [];
    }
  }

  Future<void> _writeLegacyCloudKeys(
    String scopedUid,
    List<List<int>> keys,
  ) async {
    final unique = <String>{};
    for (final key in keys) {
      if (key.length == 32) {
        unique.add(base64Encode(key));
      }
    }
    await _write(
      'navi_e2ee_legacy_cloud_keys_$scopedUid',
      jsonEncode(unique.toList()),
    );
  }

  Future<Map<String, dynamic>> _encryptRecoveryKey(
    List<int> cloudKey,
    SecretKey wrappingKey,
  ) async {
    final nonce = _algorithm.newNonce();
    final secretBox = await _algorithm.encrypt(
      cloudKey,
      secretKey: wrappingKey,
      nonce: nonce,
    );
    return {
      'algorithm': recoveryAlgorithmName,
      'nonce': base64Encode(secretBox.nonce),
      'ciphertext': base64Encode(secretBox.cipherText),
      'mac': base64Encode(secretBox.mac.bytes),
    };
  }

  Future<List<int>> _decryptRecoveryKey(
    Map<dynamic, dynamic> encryption,
    SecretKey wrappingKey,
  ) {
    if (encryption['algorithm'] != recoveryAlgorithmName) {
      throw const FormatException('Unsupported recovery kit algorithm');
    }
    return _algorithm.decrypt(
      SecretBox(
        base64Decode(encryption['ciphertext']?.toString() ?? ''),
        nonce: base64Decode(encryption['nonce']?.toString() ?? ''),
        mac: Mac(base64Decode(encryption['mac']?.toString() ?? '')),
      ),
      secretKey: wrappingKey,
    );
  }

  Future<SecretKey> _recoverySecretKey(
    String passphrase, {
    required List<int> salt,
    int iterations = _recoveryIterations,
    int bits = _recoveryKeyBits,
  }) {
    if (passphrase.length < 12) {
      throw ArgumentError('Recovery passphrase must be at least 12 characters');
    }
    final pbkdf2 = Pbkdf2(
      macAlgorithm: Hmac.sha256(),
      iterations: iterations,
      bits: bits,
    );
    return pbkdf2.deriveKey(
      secretKey: SecretKey(utf8.encode(passphrase)),
      nonce: salt,
    );
  }

  Future<String?> _read(String key) async {
    if (_memoryStore != null) {
      return _memoryStore[key];
    }
    return _secureStorage?.read(key: key);
  }

  Future<void> _write(String key, String value) async {
    if (_memoryStore != null) {
      _memoryStore[key] = value;
      return;
    }
    await _secureStorage?.write(key: key, value: value);
  }

  String _scope(String? uid) {
    final trimmed = uid?.trim();
    if (trimmed == null || trimmed.isEmpty) {
      return 'shared';
    }
    return trimmed.replaceAll(RegExp(r'[^A-Za-z0-9_.-]'), '_');
  }

  int _intFromJson(dynamic value, int fallback) {
    if (value is int) return value;
    if (value is num) return value.toInt();
    return int.tryParse(value?.toString() ?? '') ?? fallback;
  }
}
