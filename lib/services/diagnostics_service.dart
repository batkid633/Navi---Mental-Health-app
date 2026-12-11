import 'package:firebase_crashlytics/firebase_crashlytics.dart';
import 'package:flutter/foundation.dart';

/// Crash reporting is opt-in; raw exceptions and stacks can contain health data.
class DiagnosticsService {
  static bool get supported =>
      !kIsWeb &&
      const {
        TargetPlatform.android,
        TargetPlatform.iOS,
        TargetPlatform.macOS,
      }.contains(defaultTargetPlatform);

  static Future<void> configure(bool enabled) async {
    if (!supported) return;
    try {
      await FirebaseCrashlytics.instance.setCrashlyticsCollectionEnabled(
        enabled,
      );
    } catch (_) {
      // SDK absence/offline initialization must not interrupt local journaling.
    }
  }

  static Future<void> recordCategory(
    Object error, {
    required bool enabled,
  }) async {
    if (!supported || !enabled) return;
    try {
      await FirebaseCrashlytics.instance.recordError(
        StateError('Application error category: ${error.runtimeType}'),
        StackTrace.empty,
        fatal: false,
      );
    } catch (_) {}
  }
}
