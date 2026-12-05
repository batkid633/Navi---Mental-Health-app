import 'dart:io';
import 'package:path_provider/path_provider.dart';
import '../services/encryption_service.dart';

Future<File?> _ownedAudioFile(String path, {String? audioDirectory}) async {
  if (path.startsWith('https://') ||
      path.startsWith('http://') ||
      path.startsWith('blob:')) {
    return null;
  }
  var file = File(path);
  // Recover an interrupted seal whose encrypted file was written before the
  // metadata update. Never fall back to interpreting ciphertext as a WAV file.
  if (!await file.exists() && !path.endsWith('.enc')) file = File('$path.enc');
  if (!await file.exists()) return null;
  final resolved = await file.resolveSymbolicLinks();
  final roots = <Directory>[];
  if (audioDirectory != null) {
    roots.add(Directory(audioDirectory));
  } else {
    for (final getDirectory in [
      getApplicationDocumentsDirectory,
      getApplicationSupportDirectory,
      getTemporaryDirectory,
    ]) {
      try {
        roots.add(Directory('${(await getDirectory()).path}/audio'));
      } catch (_) {
        /* Another supported root may be available. */
      }
    }
  }
  for (final root in roots) {
    if (await FileSystemEntity.type(root.path, followLinks: false) !=
        FileSystemEntityType.directory) {
      continue;
    }
    if (resolved.startsWith(
      '${await root.resolveSymbolicLinks()}${Platform.pathSeparator}',
    )) {
      return file;
    }
  }
  throw StateError('Recording is outside application audio storage');
}

Future<String> storeLocalAudio(
  String path,
  String? uid,
  EncryptionService encryption, {
  String? audioDirectory,
}) async {
  final source = await _ownedAudioFile(path, audioDirectory: audioDirectory);
  if (source == null) throw StateError('Local recording is unavailable');
  if (source.path.endsWith('.enc')) return source.path;
  final encrypted = await encryption.encryptBytes(
    uid,
    await source.readAsBytes(),
    local: true,
  );
  final destination = File('${source.path}.enc');
  await destination.writeAsBytes(encrypted, flush: true);
  await source.delete();
  return destination.path;
}

Future<List<int>> readLocalAudio(
  String path, {
  String? userId,
  EncryptionService? encryptionService,
  String? audioDirectory,
}) async {
  final source = await _ownedAudioFile(path, audioDirectory: audioDirectory);
  if (source == null) throw StateError('Local recording is unavailable');
  final bytes = await source.readAsBytes();
  if (!source.path.endsWith('.enc')) {
    return bytes; // Read legacy recordings until sealed.
  }
  return (encryptionService ?? EncryptionService()).decryptBytes(
    userId,
    bytes,
    local: true,
  );
}

Future<void> deleteLocalAudio(String path, {String? audioDirectory}) async {
  final source = await _ownedAudioFile(path, audioDirectory: audioDirectory);
  if (source != null) await source.delete();
}

Future<bool> localAudioExists(String path) async {
  try {
    return await _ownedAudioFile(path) != null;
  } on StateError {
    return false;
  }
}
