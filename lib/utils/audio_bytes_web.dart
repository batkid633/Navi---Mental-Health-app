// ignore_for_file: avoid_web_libraries_in_flutter, deprecated_member_use

import 'dart:html' as html;
import '../services/encryption_service.dart';
import 'dart:typed_data';

Future<List<int>> platformReadAudioBytes(
  String path, {
  String? userId,
  EncryptionService? encryptionService,
}) async {
  final response = await html.HttpRequest.request(
    path,
    responseType: 'arraybuffer',
  );
  final buffer = response.response as ByteBuffer;
  return buffer.asUint8List();
}
