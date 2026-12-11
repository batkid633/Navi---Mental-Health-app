import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:navi_personal/models/journal_entry.dart';
import 'package:navi_personal/services/cloud_key_manifest.dart';
import 'package:navi_personal/services/encryption_service.dart';
import 'package:navi_personal/services/legacy_migration.dart';
import 'package:navi_personal/services/data_service.dart';
import 'package:navi_personal/services/cloud_persistence_service.dart';
import 'package:navi_personal/services/local_research_repository.dart';
import 'package:navi_personal/services/beta_survey_repository.dart';
import 'package:navi_personal/services/settings_service.dart';
import 'package:navi_personal/utils/local_audio_io.dart';

class _SyntheticCloud implements CloudPersistenceService {
  bool fail = false;
  @override
  Future<void> deleteUserData(String uid) async {
    if (fail) throw StateError('Synthetic cloud failure');
  }

  @override
  Future<void> deleteJournalEntry(String uid, String id) async {
    if (fail) throw StateError('Synthetic cloud failure');
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('Unexpected cloud operation');
}

class _SyntheticData extends DataService {
  _SyntheticData(
    _SyntheticCloud cloud,
    http.Client client,
    EncryptionService encryption,
  ) : super(
        cloudPersistence: cloud,
        backendClient: client,
        encryptionService: encryption,
        authHeaders: () async => {'Authorization': 'Bearer synthetic'},
      );
  @override
  Future<BetaSurveyRepository?> betaSurveyRepository() async => null;
  @override
  Future<LocalResearchRepository?> localResearchRepository() async => null;
}

void main() {
  late Directory temporary;
  setUp(() async {
    temporary = await Directory.systemTemp.createTemp(
      'navi_security_synthetic_',
    );
    Hive.init(temporary.path);
    if (!Hive.isAdapterRegistered(0)) {
      Hive.registerAdapter(JournalEntryAdapter());
    }
  });
  tearDown(() async {
    await Hive.close();
    await temporary.delete(recursive: true);
  });

  test(
    'deletion failures keep local journals and do not become success',
    () async {
      await SettingsService.init();
      await Hive.box<dynamic>(
        'settings',
      ).put('backendUrl', 'https://navi-backend-zcp5ib6peq-uc.a.run.app');
      final cloud = _SyntheticCloud();
      var status = 200;
      var requests = 0;
      final client = MockClient((request) async {
        requests++;
        expect(['DELETE', 'POST'], contains(request.method));
        expect(request.headers['Authorization'], 'Bearer synthetic');
        return http.Response(
          request.method == 'DELETE'
              ? '{"status":"deleting"}'
              : '{"complete":true}',
          status,
        );
      });
      addTearDown(client.close);
      final encryption = EncryptionService(memoryStore: {});
      final data = _SyntheticData(cloud, client, encryption)
        ..setUserId('synthetic-a');
      final box = await Hive.openBox<JournalEntry>(
        'journal_secure_synthetic-a',
        encryptionCipher: HiveAesCipher(
          await encryption.hiveKeyForUser('synthetic-a'),
        ),
      );
      await box.put(
        'keep',
        JournalEntry(id: 'keep', date: DateTime(2026), text: 'synthetic keep'),
      );
      cloud.fail = true;
      await expectLater(
        data.deleteJournalEntry(box.get('keep')!),
        throwsStateError,
      );
      expect(box.length, 1);
      await expectLater(data.deleteMyData(), throwsStateError);
      expect(requests, 1);
      expect(box.length, 1);
      cloud.fail = false;
      status = 503;
      await expectLater(data.deleteMyData(), throwsStateError);
      expect(requests, 2);
      expect(box.length, 1);
      // A successful retry can complete without invoking migrations or cloud loads.
      status = 200;
      await data.deleteMyData();
      expect(box.isEmpty, true);
    },
  );

  test(
    'interrupted key rotation is recoverable and concurrent key creation is stable',
    () async {
      final storage = <String, String>{};
      final device = EncryptionService(memoryStore: storage);
      final keys = await Future.wait(
        List.generate(8, (_) => device.exportCloudKeyForUser('synthetic-a')),
      );
      expect(keys.toSet().length, 1);
      final oldData = await device.encryptBytes('synthetic-a', [5, 6, 7]);
      final staged = await device.prepareCloudRotationKey('synthetic-a');
      expect(staged, isNot(keys.first));
      // Simulate process interruption after manifest commit, before primary import.
      final restarted = EncryptionService(memoryStore: storage);
      final available = await restarted.exportCloudKeyringForUser(
        'synthetic-a',
      );
      final ids = await cloudKeyFingerprints([staged, keys.first]);
      final ordered = requireMatchingCloudKey(
        available,
        await cloudKeyFingerprints(available),
        ids,
      );
      expect(ordered.first, staged);
      await restarted.importCloudKeyringForUser('synthetic-a', ordered);
      expect(await restarted.decryptBytes('synthetic-a', oldData), [5, 6, 7]);
      final kit = await restarted.exportRecoveryKit(
        'synthetic-a',
        'synthetic recovery phrase',
      );
      final recovered = EncryptionService(memoryStore: {});
      await recovered.importRecoveryKit(
        'synthetic-a',
        'synthetic recovery phrase',
        kit,
      );
      expect(await recovered.exportCloudKeyForUser('synthetic-a'), staged);
      expect(await recovered.decryptBytes('synthetic-a', oldData), [5, 6, 7]);
    },
  );

  test(
    'recovery preview validates a kit without replacing the working local key',
    () async {
      final original = EncryptionService(memoryStore: {});
      final target = EncryptionService(memoryStore: {});
      final before = await target.exportCloudKeyForUser('synthetic-a');
      final kit = await original.exportRecoveryKit(
        'synthetic-a',
        'synthetic recovery phrase',
      );
      final decoded = await target.importRecoveryKit(
        'synthetic-a',
        'synthetic recovery phrase',
        kit,
        persist: false,
      );
      expect(
        decoded.first,
        await original.exportCloudKeyForUser('synthetic-a'),
      );
      expect(await target.exportCloudKeyForUser('synthetic-a'), before);
    },
  );

  test(
    'new device cannot replace a cloud key; recovery restores journal and audio',
    () async {
      final original = EncryptionService(memoryStore: {});
      final second = EncryptionService(memoryStore: {});
      final keys = await original.exportCloudKeyringForUser('synthetic-a');
      final fingerprints = await cloudKeyFingerprints(keys);
      expect(fingerprints, isNot(contains(keys.first)));
      final payload = await original.encryptJson('synthetic-a', {
        'text': 'synthetic journal',
      });
      final recording = await original.encryptBytes('synthetic-a', [
        1,
        2,
        3,
        4,
      ]);
      final otherKeys = await second.exportCloudKeyringForUser('synthetic-a');
      expect(
        () => requireMatchingCloudKey(otherKeys, [
          base64Encode(List.filled(32, 0)),
        ], fingerprints),
        throwsA(isA<CloudKeyRecoveryRequired>()),
      );
      final kit = await original.exportRecoveryKit(
        'synthetic-a',
        'synthetic recovery phrase',
      );
      await second.importRecoveryKit(
        'synthetic-a',
        'synthetic recovery phrase',
        kit,
      );
      final recovered = await second.exportCloudKeyringForUser('synthetic-a');
      final matched = requireMatchingCloudKey(
        recovered,
        await cloudKeyFingerprints(recovered),
        fingerprints,
      );
      expect(matched.first, keys.first);
      expect(
        (await second.decryptJson('synthetic-a', payload))['text'],
        'synthetic journal',
      );
      expect(await second.decryptBytes('synthetic-a', recording), [1, 2, 3, 4]);
      expect(
        () => second.importRecoveryKit(
          'synthetic-b',
          'synthetic recovery phrase',
          kit,
        ),
        throwsA(isA<FormatException>()),
      );
    },
  );

  test(
    'owned migration removes plaintext, preserves newer edits and cannot resurrect deletion',
    () async {
      final source = await Hive.openBox<dynamic>('journal_synthetic-a');
      await source.put('old-key', {
        'id': 'entry-1',
        'date': '2026-01-01',
        'text': 'synthetic old',
      });
      final secure = await Hive.openBox<JournalEntry>(
        'journal_secure_synthetic-a',
        encryptionCipher: HiveAesCipher(List.filled(32, 7)),
      );
      await secure.put(
        'entry-1',
        JournalEntry(
          id: 'entry-1',
          date: DateTime(2026),
          text: 'synthetic newer',
        ),
      );
      JournalEntry? convert(dynamic value) =>
          JournalEntry.fromJson(Map<String, dynamic>.from(value as Map));
      await migrateOwnedLegacyBox(secure, 'journal_synthetic-a', convert);
      expect(secure.get('entry-1')!.text, 'synthetic newer');
      expect(await Hive.boxExists('journal_synthetic-a'), false);
      await secure.delete('entry-1');
      await migrateOwnedLegacyBox(secure, 'journal_synthetic-a', convert);
      expect(secure.isEmpty, true);
    },
  );

  test('failed conversion keeps legacy source for explicit recovery', () async {
    final source = await Hive.openBox<dynamic>('journal_synthetic-a');
    await source.put('bad', {'unknown': 'synthetic'});
    final secure = await Hive.openBox<JournalEntry>(
      'journal_secure_synthetic-a',
      encryptionCipher: HiveAesCipher(List.filled(32, 7)),
    );
    await expectLater(
      migrateOwnedLegacyBox(secure, 'journal_synthetic-a', (_) => null),
      throwsStateError,
    );
    expect(source.length, 1);
  });

  test(
    'recordings are encrypted locally, account isolated and safely deleted',
    () async {
      final root = await Directory('${temporary.path}/audio').create();
      final source = File('${root.path}/synthetic.wav');
      final bytes = utf8.encode('synthetic recording bytes');
      await source.writeAsBytes(bytes);
      final encryption = EncryptionService(memoryStore: {});
      final path = await storeLocalAudio(
        source.path,
        'synthetic-a',
        encryption,
        audioDirectory: root.path,
      );
      expect(await source.exists(), false);
      expect(
        await File(path).readAsString(),
        isNot(contains('synthetic recording bytes')),
      );
      expect(
        await readLocalAudio(
          path,
          userId: 'synthetic-a',
          encryptionService: encryption,
          audioDirectory: root.path,
        ),
        bytes,
      );
      await expectLater(
        readLocalAudio(
          path,
          userId: 'synthetic-b',
          encryptionService: encryption,
          audioDirectory: root.path,
        ),
        throwsA(anything),
      );
      final outside = await File(
        '${temporary.path}/keep.txt',
      ).writeAsString('synthetic');
      await expectLater(
        deleteLocalAudio(outside.path, audioDirectory: root.path),
        throwsStateError,
      );
      expect(await outside.exists(), true);
      await deleteLocalAudio(path, audioDirectory: root.path);
      expect(await File(path).exists(), false);
    },
  );
}
