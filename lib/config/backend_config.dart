import 'package:firebase_auth/firebase_auth.dart';

import '../services/settings_service.dart';

class BackendConfig {
  /// Backend port (usually 8000)
  static const int port = SettingsService.defaultPort;

  /// Get the appropriate backend base URL.
  /// Uses a saved custom URL if present; hosted web falls back to Cloud Run.
  static String get baseUrl => SettingsService.effectiveBaseUrl;

  /// Get auth headers for API requests
  static Future<Map<String, String>> getAuthHeaders({
    String? expectedUserId,
  }) async {
    if (!SettingsService.isTrustedBackend(Uri.parse(baseUrl))) {
      throw StateError(
        'Authentication is restricted to the approved Navi backend.',
      );
    }
    final user = FirebaseAuth.instance.currentUser;
    if (expectedUserId != null && user?.uid != expectedUserId) {
      throw StateError('Account changed before authenticating the request');
    }
    final token = await user?.getIdToken();
    if (user?.uid != FirebaseAuth.instance.currentUser?.uid) {
      throw StateError('Account changed while authenticating the request');
    }
    if (token != null && Uri.parse(baseUrl).scheme != 'https') {
      throw StateError('Authenticated requests require an HTTPS backend');
    }
    return {
      'Content-Type': 'application/json',
      if (SettingsService.globalInferenceEnabled)
        'X-Navi-Inference-Consent': 'global-v2',
      if (SettingsService.hasCurrentConsent &&
          SettingsService.researchDataSharingEnabled)
        'X-Navi-Analytics-Consent': 'analytics-v1',
      if (token != null) 'Authorization': 'Bearer $token',
    };
  }
}
