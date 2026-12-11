// The tests fake the installed Firebase platform rather than using real accounts.
// ignore_for_file: depend_on_referenced_packages
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:firebase_auth_platform_interface/firebase_auth_platform_interface.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_core_platform_interface/test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:navi_personal/config/backend_config.dart';
import 'package:navi_personal/services/health_tracker_service.dart';
import 'package:navi_personal/services/insight_api.dart';
import 'package:navi_personal/services/ml_prediction_service.dart';
import 'package:navi_personal/services/sentiment_service.dart';
import 'package:navi_personal/services/settings_service.dart';
import 'package:navi_personal/services/whoop_service.dart';
import 'support/fake_firebase.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setupFirebaseCoreMocks();
  final auth = SyntheticAuth();
  late Directory temporary;
  setUpAll(() async {
    await Firebase.initializeApp(); // Provided entirely by setupFirebaseCoreMocks.
    FirebaseAuthPlatform.instance = auth;
    temporary = await Directory.systemTemp.createTemp('navi_client_synthetic_');
    Hive.init(temporary.path);
    await SettingsService.init();
  });
  setUp(() async {
    auth.user = SyntheticUser(auth, 'synthetic-client-a');
    final settings = Hive.box<dynamic>('settings');
    await settings.put(
      'backendUrl',
      'https://navi-backend-zcp5ib6peq-uc.a.run.app',
    );
    await settings.put(
      'cloudSyncEnabled',
      false,
    ); // No automatic native health import.
  });
  tearDownAll(() async {
    await Hive.close();
    await temporary.delete(recursive: true);
  });

  Future<T> transport<T>(
    Future<T> Function() action,
    Future<http.Response> Function(http.Request) handler,
  ) => http.runWithClient(
    action,
    () => MockClient((request) async {
      expect(request.url.host, 'navi-backend-zcp5ib6peq-uc.a.run.app');
      expect(request.url.scheme, 'https');
      expect(request.headers['Authorization'], 'Bearer synthetic-test-token');
      return handler(request);
    }),
  );

  test(
    'authentication headers use the active account and reject account changes',
    () async {
      expect(
        (await BackendConfig.getAuthHeaders(
          expectedUserId: 'synthetic-client-a',
        ))['Authorization'],
        'Bearer synthetic-test-token',
      );
      await expectLater(
        BackendConfig.getAuthHeaders(expectedUserId: 'synthetic-client-b'),
        throwsStateError,
      );
      (auth.user as SyntheticUser).duringToken = () async {
        auth.user = SyntheticUser(auth, 'synthetic-client-b');
      };
      await expectLater(BackendConfig.getAuthHeaders(), throwsStateError);
    },
  );

  test('authentication never sends a Firebase token over HTTP', () async {
    await Hive.box<dynamic>(
      'settings',
    ).put('backendUrl', 'http://example.invalid');
    await expectLater(BackendConfig.getAuthHeaders(), throwsStateError);
  });

  test('signed-out headers contain no fabricated bearer token', () async {
    auth.user = null;
    expect(
      (await BackendConfig.getAuthHeaders()).containsKey('Authorization'),
      false,
    );
  });

  test(
    'sentiment client posts JSON and preserves backend provenance',
    () async {
      final result = await transport(
        () => SentimentService.analyze('Synthetic calm'),
        (request) async {
          expect(request.method, 'POST');
          expect(request.url.path, '/sentiment');
          expect(jsonDecode(request.body)['text'], 'Synthetic calm');
          return http.Response(
            jsonEncode({
              'compound': 0.7,
              'label': 'positive',
              'source': 'backend',
            }),
            200,
          );
        },
      );
      expect(result['compound'], 0.7);
      expect(result['source'], 'backend');
    },
  );

  for (final status in [401, 429, 503]) {
    test('sentiment HTTP $status preserves a local fallback', () async {
      final result = await transport(
        () => SentimentService.analyze('happy calm'),
        (_) async => http.Response('{}', status),
      );
      expect(result['source'], 'local_fallback');
      expect(result['backendStatusCode'], status);
      expect(result['compound'], greaterThan(0));
    });
  }

  test('malformed sentiment response does not break journal scoring', () async {
    final result = await transport(
      () => SentimentService.analyze('sad'),
      (_) async => http.Response('{', 200),
    );
    expect(result['source'], 'local_fallback');
    expect(result['label'], 'negative');
  });

  for (final provider in [
    HealthTrackerProvider.whoop,
    HealthTrackerProvider.fitbit,
  ]) {
    test(
      '${provider.id} status and sync retain provider routes and day range',
      () async {
        final status = await transport(
          () => HealthTrackerService.getStatus(provider),
          (request) async {
            expect(request.url.path, provider.statusPath);
            return http.Response('{"connected":true,"configured":true}', 200);
          },
        );
        expect(status.connected, true);
        final synced = await transport(
          () => HealthTrackerService.syncDailyMetrics(provider, days: 7),
          (request) async {
            expect(request.method, 'POST');
            expect(request.url.path, provider.syncPath);
            expect(request.url.queryParameters['days'], '7');
            return http.Response(
              '{"saved":2,"fetched":2,"connected":true}',
              200,
            );
          },
        );
        expect(synced.saved, 2);
      },
    );
    test(
      '${provider.id} connect validates the returned authorization URL',
      () async {
        final result = await transport(
          () => HealthTrackerService.getConnectInfo(provider),
          (_) async => http.Response(
            '{"auth_url":"https://provider.example.invalid/auth","redirect_uri":"https://example.invalid/callback"}',
            200,
          ),
        );
        expect(result.authUrl, 'https://provider.example.invalid/auth');
        await expectLater(
          transport(
            () => HealthTrackerService.getConnectInfo(provider),
            (_) async => http.Response('{}', 200),
          ),
          throwsException,
        );
        await expectLater(
          transport(
            () => HealthTrackerService.getStatus(provider),
            (_) async => http.Response('{}', 503),
          ),
          throwsException,
        );
      },
    );
  }

  test(
    'legacy WHOOP status client still understands the backend contract',
    () async {
      final status = await transport(
        WhoopService.getStatus,
        (_) async =>
            http.Response('{"connected":true,"expires_at":"2026-01-01"}', 200),
      );
      expect(status.connected, true);
      expect(status.statusLabel, 'Connected');
    },
  );

  test(
    'prediction client sends version/date/reload and parses numeric zero',
    () async {
      final outlook = await transport(
        () => MLPredictionService.loadTomorrowOutlook(
          date: '2026-01-02',
          forceReload: true,
        ),
        (request) async {
          expect(request.url.path, '/predict/tomorrow');
          expect(jsonDecode(request.body), {
            'date': '2026-01-02',
            'model': 'v2',
            'force_reload': true,
          });
          return http.Response(
            '{"predicted_delta":0.0,"confidence":0.2,"model_version":"synthetic"}',
            200,
          );
        },
      );
      expect(outlook!.predictedDelta, 0.0);
      expect(outlook.modelVersion, 'synthetic');
    },
  );

  for (final status in [401, 429, 503]) {
    test(
      'failed prediction $status never becomes a neutral forecast',
      () async {
        final outlook = await transport(
          () => MLPredictionService.loadTomorrowOutlook(date: '2026-01-02'),
          (_) async => http.Response('{}', status),
        );
        expect(outlook, isNull);
      },
    );
  }

  test(
    'trend API preserves missing mood and reports server failures',
    () async {
      final trends = await transport(() => InsightsApi.fetchTrends(7), (
        request,
      ) async {
        expect(request.url.queryParameters['days'], '7');
        return http.Response(
          '{"data":[{"date":"2026-01-01","mood":null,"state":"unavailable"}]}',
          200,
        );
      });
      expect(trends.single.mood, isNull);
      await expectLater(
        transport(
          () => InsightsApi.fetchTrends(7),
          (_) async => http.Response('{}', 503),
        ),
        throwsException,
      );
    },
  );

  test('validation API tolerates absent optional report sections', () async {
    final report = await transport(InsightsApi.fetchValidationReport, (
      request,
    ) async {
      expect(request.url.path, '/model/validation-report');
      return http.Response('{"row_count":12}', 200);
    });
    expect(report.rowCount, 12);
    expect(report.horizonMetrics, isEmpty);
  });
}
