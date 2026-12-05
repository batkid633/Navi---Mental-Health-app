import 'dart:io';
import 'package:path_provider/path_provider.dart';

Future<String> saveDailyFeatures(String csv) async {
  final directory = await getApplicationDocumentsDirectory();
  final file = File(
    '${directory.path}/navi-daily-features-${DateTime.now().microsecondsSinceEpoch}.csv',
  );
  await file.writeAsString(csv, flush: true);
  return file.path;
}
