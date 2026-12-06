import 'dart:async';
import 'package:flutter_test/flutter_test.dart';

Future<void> testExecutable(FutureOr<void> Function() testMain) async {
  // VM tests use Flutter's fake, non-networking HttpClient. App API contracts
  // use MockClient and synthetic Firebase; browser tests are memory-only.
  TestWidgetsFlutterBinding.ensureInitialized();
  await testMain();
}
