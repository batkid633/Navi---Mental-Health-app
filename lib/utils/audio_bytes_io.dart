import '../services/encryption_service.dart';
import 'local_audio_io.dart';

Future<List<int>> platformReadAudioBytes(
  String path, {
  String? userId,
  EncryptionService? encryptionService,
}) =>
    readLocalAudio(path, userId: userId, encryptionService: encryptionService);
