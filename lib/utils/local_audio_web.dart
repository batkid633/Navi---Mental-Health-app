// ignore_for_file: avoid_web_libraries_in_flutter, deprecated_member_use
import 'dart:html' as html;
import '../services/encryption_service.dart';

Future<String> storeLocalAudio(
  String path,
  String? uid,
  EncryptionService encryption,
) async => path;

Future<void> deleteLocalAudio(String path, {String? audioDirectory}) async {
  if (path.startsWith('blob:')) html.Url.revokeObjectUrl(path);
}

Future<bool> localAudioExists(String path) async => false;
