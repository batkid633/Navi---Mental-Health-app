import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:navi_personal/models/insight_trend.dart';
import 'package:navi_personal/models/sync_status.dart';
import 'package:navi_personal/services/cloud_key_manifest.dart';
import 'package:navi_personal/services/encryption_service.dart';
import 'package:navi_personal/services/ml_export_services.dart';
import 'package:navi_personal/services/export_sections.dart';
import 'package:navi_personal/services/apple_health_service.dart';
import 'package:navi_personal/services/navi_beacon_ble_service.dart';

void main() {
  test(
    'host and browser capabilities do not pretend to be native iPhone/BLE',
    () async {
      expect(AppleHealthService.isSupported, false);
      if (kIsWeb) {
        final beacon = NaviBeaconBleService();
        expect(beacon.isSupported, false);
        await expectLater(
          () => AppleHealthService.readDailyMetrics(),
          throwsUnsupportedError,
        );
        expect(await beacon.scan().toList(), isEmpty);
        await expectLater(
          beacon.connectAndListen('synthetic', onSample: (_) async {}),
          throwsUnsupportedError,
        );
      }
    },
  );
  test(
    'cloud envelope and recovery are portable across device instances',
    () async {
      final phone = EncryptionService(memoryStore: {});
      final desktop = EncryptionService(memoryStore: {});
      final payload = await phone.encryptJson('synthetic-portable', {
        'text': 'synthetic private text',
      });
      final kit = await phone.exportRecoveryKit(
        'synthetic-portable',
        'synthetic private passphrase',
      );
      await desktop.importRecoveryKit(
        'synthetic-portable',
        'synthetic private passphrase',
        kit,
      );
      expect(
        (await desktop.decryptJson('synthetic-portable', payload))['text'],
        'synthetic private text',
      );
      final ids = await cloudKeyFingerprints(
        await desktop.exportCloudKeyringForUser('synthetic-portable'),
      );
      expect(ids.single.length, greaterThan(20));
      expect(jsonEncode(payload), isNot(contains('synthetic private text')));
    },
  );

  test('ciphertext tampering is detected on this platform', () async {
    final encryption = EncryptionService(memoryStore: {});
    final data = await encryption.encryptJson('synthetic', {'x': 1});
    final envelope = Map<String, dynamic>.from(data['encryption'] as Map);
    envelope['mac'] = base64Encode(List.filled(16, 0));
    await expectLater(
      encryption.decryptJson('synthetic', {...data, 'encryption': envelope}),
      throwsA(anything),
    );
  });

  test('calendar gaps never become next-day training labels', () {
    final result = MLExportService.computeNextDayDelta({
      DateTime(2026, 1, 1): .2,
      DateTime(2026, 1, 3): .8,
      DateTime(2026, 1, 4): .6,
    });
    expect(result.containsKey(DateTime(2026, 1, 1)), false);
    expect(result[DateTime(2026, 1, 3)], closeTo(-.2, .0001));
  });

  for (final invalid in [
    null,
    double.nan,
    double.infinity,
    2.0,
    'not-a-number',
  ]) {
    test('invalid mood $invalid remains unavailable rather than zero', () {
      expect(
        InsightTrend.fromJson({'date': '2026-01-01', 'mood': invalid}).mood,
        isNull,
      );
    });
  }

  test('zero is a valid mood and successful sync is not retried', () {
    expect(InsightTrend.fromJson({'date': '2026-01-01', 'mood': 0}).mood, 0);
    expect(SyncStatus.canRetry(SyncStatus.synced), false);
    expect(SyncStatus.canRetry(SyncStatus.pending), true);
    expect(SyncStatus.canRetry(SyncStatus.failed), true);
  });

  test(
    'one unreadable export section does not hide readable sections',
    () async {
      final result = await collectExportSections({
        'synthetic-good': () async => [1],
        'synthetic-bad': () async =>
            throw StateError('sensitive fixture detail'),
      });
      expect(result['complete'], false);
      expect(result['data'], {
        'synthetic-good': [1],
      });
      expect(result.toString(), isNot(contains('sensitive fixture detail')));
    },
  );
}
