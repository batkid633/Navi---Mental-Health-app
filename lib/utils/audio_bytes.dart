import 'package:firebase_storage/firebase_storage.dart';
import '../services/encryption_service.dart';
import 'audio_bytes_io.dart' if (dart.library.html) 'audio_bytes_web.dart';

Future<List<int>> readAudioBytes(
  String path, {
  String? userId,
  EncryptionService? encryptionService,
}) async {
  final uri = Uri.tryParse(path);
  if (uri?.scheme == 'https') {
    final storage = FirebaseStorage.instance;
    final ref = storage.refFromURL(path);
    if (ref.bucket != storage.bucket) {
      throw StateError('Recording belongs to a different storage bucket');
    }
    final bytes = await ref.getData(25 * 1024 * 1024);
    if (bytes == null) throw StateError('Cloud recording is unavailable');
    if (ref.fullPath.endsWith('/blob.enc')) {
      return (encryptionService ?? EncryptionService()).decryptBytes(
        userId,
        bytes,
      );
    }
    return bytes; // Legacy, owner-authorized audio objects.
  }
  return platformReadAudioBytes(
    path,
    userId: userId,
    encryptionService: encryptionService,
  );
}
