import 'dart:convert';
import 'package:cryptography/cryptography.dart';

class CloudKeyRecoveryRequired implements Exception {
  @override
  String toString() =>
      'Restore your encryption recovery kit in Settings on this '
      'device before syncing. Create the kit on your original device if needed.';
}

/// Public identifiers only. A fingerprint cannot decrypt journal/audio content.
Future<List<String>> cloudKeyFingerprints(List<String> keys) async {
  if (keys.isEmpty) {
    throw const FormatException('Encryption keyring is empty');
  }
  final ids = <String>[];
  for (final key in keys) {
    final bytes = base64Decode(key);
    if (bytes.length != 32) {
      throw const FormatException('Invalid encryption key');
    }
    final hash = await Sha256().hash(bytes);
    ids.add(base64Encode(hash.bytes));
  }
  return ids;
}

List<String> requireMatchingCloudKey(
  List<String> localKeys,
  List<String> localIds,
  List<String> cloudIds,
) {
  if (cloudIds.isEmpty) return localKeys;
  final primaryIndex = localIds.indexOf(cloudIds.first);
  if (primaryIndex < 0) throw CloudKeyRecoveryRequired();
  return [
    localKeys[primaryIndex],
    ...localKeys.where((k) => k != localKeys[primaryIndex]),
  ];
}
