import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:navi_personal/models/journal_entry.dart';
import 'package:navi_personal/models/sync_status.dart';
import 'package:navi_personal/services/analytics_service.dart';
import 'package:navi_personal/services/cloud_persistence_service.dart';
import 'package:navi_personal/services/cloud_sync_policy.dart';
import 'package:navi_personal/services/data_service.dart';
import 'package:navi_personal/services/encryption_service.dart';
import 'package:navi_personal/services/settings_service.dart';

class SyntheticSyncCloud implements CloudPersistenceService {
  final records = <String, JournalEntry>{};
  final deleted = <String>{};
  var saves = 0;
  var unreadable = false;
  @override
  Future<List<String>> ensureAccountCloudKeyring(
    String uid,
    List<String> keys,
  ) async => keys;
  @override
  Future<Set<String>> loadDeletedEntryIds(String uid, String kind) async =>
      kind == 'journal_entries' ? {...deleted} : {};
  @override
  Future<List<JournalEntry>> loadJournalEntries(String uid) async {
    if (unreadable) throw StateError('Synthetic unreadable cloud');
    return records.values
        .map((entry) => JournalEntry.fromJson(entry.toJson()))
        .toList();
  }

  @override
  Future<String> saveJournalEntry(String uid, JournalEntry entry) async {
    final prior = records[entry.id];
    final version = nextCloudVersion(
      exists: prior != null,
      deleted: deleted.contains(entry.id),
      baseline: entry.lastSyncedAt,
      remote: prior?.lastSyncedAt,
    );
    final copy = JournalEntry.fromJson(entry.toJson())
      ..lastSyncedAt = version
      ..syncStatus = SyncStatus.synced;
    records[entry.id] = copy;
    entry.lastSyncedAt = version;
    saves++;
    return entry.id;
  }

  @override
  Future<void> deleteJournalEntry(String uid, String id) async {
    deleted.add(id);
    records.remove(id);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('Unexpected synthetic cloud operation');
}

void main() {
  late Directory directory;
  late DataService data;
  late SyntheticSyncCloud cloud;
  late Box<JournalEntry> box;
  setUp(() async {
    directory = await Directory.systemTemp.createTemp('navi_sync_audit_');
    Hive.init(directory.path);
    if (!Hive.isAdapterRegistered(0))
      Hive.registerAdapter(JournalEntryAdapter());
    await SettingsService.init();
    await SettingsService.saveCloudSyncEnabled(true);
    cloud = SyntheticSyncCloud();
    data = DataService(
      cloudPersistence: cloud,
      encryptionService: EncryptionService(memoryStore: {}),
    )..setUserId('synthetic-sync');
    box = await data.getJournalBox();
    await data.settleBackgroundWork();
  });
  tearDown(() async {
    await data.settleBackgroundWork();
    await Hive.close();
    await directory.delete(recursive: true);
  });
  JournalEntry entry(String text, {String id = 'journal_fixture'}) =>
      JournalEntry(
        id: id,
        date: DateTime.utc(2026, 1, 1),
        text: text,
        sentimentScore: .2,
        syncStatus: SyncStatus.synced,
        lastSyncedAt: DateTime.utc(2026, 1, 1),
      );

  test(
    'cloud refresh preserves an unsent edit and detects a changed baseline',
    () async {
      cloud.records['journal_fixture'] = entry('Remote newer')
        ..lastSyncedAt = DateTime.utc(2026, 1, 2);
      final local = entry('Unsent local edit')..syncStatus = SyncStatus.pending;
      await box.put(local.id, local);
      await data.refreshJournalEntriesFromCloud(box);
      expect(box.get(local.id)!.text, 'Unsent local edit');
      expect(box.get(local.id)!.syncStatus, SyncStatus.conflict);
      expect(cloud.records[local.id]!.text, 'Remote newer');
      expect(cloud.saves, 0);
    },
  );

  test(
    'unchanged baseline permits queued edits without overwriting them on load',
    () async {
      cloud.records['journal_fixture'] = entry('Remote old');
      final local = entry('Queued edit')..syncStatus = SyncStatus.pending;
      await box.put(local.id, local);
      await data.refreshJournalEntriesFromCloud(box);
      expect(cloud.records[local.id]!.text, 'Queued edit');
      expect(box.get(local.id)!.syncStatus, SyncStatus.synced);
      expect(
        box.get(local.id)!.lastSyncedAt,
        cloud.records[local.id]!.lastSyncedAt,
      );
    },
  );

  test(
    'remote tombstones remove synced local copies without resurrection',
    () async {
      final local = entry('Old synchronized copy');
      await box.put(local.id, local);
      cloud.deleted.add(local.id);
      await data.refreshJournalEntriesFromCloud(box);
      expect(box.isEmpty, true);
      expect(cloud.saves, 0);
    },
  );

  test(
    'remote deletion preserves dirty edits and explicit restore uses a new ID',
    () async {
      final local = entry('Unsent copy')..syncStatus = SyncStatus.pending;
      await box.put(local.id, local);
      cloud.deleted.add(local.id);
      await data.refreshJournalEntriesFromCloud(box);
      expect(box.get(local.id)!.syncStatus, SyncStatus.conflict);
      final remote = await data.journalConflictCloudCopy(local.id);
      expect(remote, isNull);
      final restored = await data.resolveJournalConflict(
        local,
        remote,
        keepLocal: true,
      );
      expect(restored!.id, isNot(local.id));
      expect(restored.text, 'Unsent copy');
      expect(cloud.records.containsKey(local.id), false);
      expect(cloud.records[restored.id]!.text, 'Unsent copy');
      expect(cloud.deleted, contains(local.id));
    },
  );

  test(
    'offline deletion is queued and propagated before cloud reload',
    () async {
      final local = entry('Delete offline');
      cloud.records[local.id] = entry('Delete offline');
      await box.put(local.id, local);
      await SettingsService.saveCloudSyncEnabled(false);
      await data.deleteJournalEntry(local);
      await box.delete(local.id);
      expect(cloud.records.containsKey(local.id), true);
      await SettingsService.saveCloudSyncEnabled(true);
      await data.refreshJournalEntriesFromCloud(box);
      expect(cloud.deleted, contains(local.id));
      expect(cloud.records.isEmpty, true);
      expect(box.isEmpty, true);
    },
  );

  test(
    'historical-looking ordinary records are no longer automatically erased',
    () async {
      final local = entry(
        'Historical mood sample imported is my own note',
        id: 'historical-owned',
      );
      await box.put(local.id, local);
      await data.refreshJournalEntriesFromCloud(box);
      expect(box.get(local.id)!.text, local.text);
      expect(cloud.deleted.isEmpty, true);
    },
  );

  test(
    'unreadable cloud data is visible as an issue and never clears local entries',
    () async {
      await box.put('keep', entry('Keep locally', id: 'keep'));
      cloud.unreadable = true;
      await data.refreshJournalEntriesFromCloud(box);
      expect(box.get('keep'), isNotNull);
      expect(data.cloudSyncIssue.value, contains('preserved'));
    },
  );

  test(
    'account switching rejects a previous account conflict resolution',
    () async {
      final local = entry('Old account edit')..syncStatus = SyncStatus.conflict;
      await box.put(local.id, local);
      final remote = await data.journalConflictCloudCopy(local.id);
      data.setUserId('synthetic-other');
      await expectLater(
        data.resolveJournalConflict(local, remote, keepLocal: true),
        throwsStateError,
      );
      expect(cloud.saves, 0);
    },
  );

  test(
    'approved backend origins exclude other projects, credentials and release overrides',
    () {
      expect(
        SettingsService.isTrustedBackend(
          Uri.parse(SettingsService.productionBackendUrl),
          release: true,
        ),
        true,
      );
      for (final url in [
        'https://other-project.a.run.app',
        'https://example.invalid',
        'https://user:password@navi-backend-zcp5ib6peq-uc.a.run.app',
        '${SettingsService.productionBackendUrl}?secret=synthetic',
        'http://127.0.0.1:8000',
      ]) {
        expect(
          SettingsService.isTrustedBackend(Uri.parse(url), release: true),
          false,
        );
      }
    },
  );

  test(
    'optional analytics and global AI remain disabled without current consent',
    () async {
      expect(SettingsService.globalInferenceEnabled, false);
      expect(SettingsService.diagnosticsEnabled, false);
      await AnalyticsService.track(
        'synthetic',
        properties: {'journal': 'PRIVATE_SYNTHETIC'},
      );
      await SettingsService.saveGlobalInferenceEnabled(true);
      expect(SettingsService.globalInferenceEnabled, false);
    },
  );

  test(
    'write policy rejects stale baselines and tombstones despite future device clocks',
    () {
      final baseline = DateTime.utc(2026, 1, 1);
      expect(
        () => nextCloudVersion(
          exists: true,
          deleted: false,
          baseline: baseline,
          remote: baseline.add(const Duration(seconds: 1)),
          now: DateTime.utc(2100),
        ),
        throwsA(isA<CloudSyncConflict>()),
      );
      expect(
        () => nextCloudVersion(
          exists: false,
          deleted: true,
          baseline: null,
          remote: null,
        ),
        throwsA(isA<CloudSyncConflict>()),
      );
    },
  );
  test('cloud versions survive encrypted Hive restart exactly', () async {
    final version = nextCloudVersion(
      exists: false,
      deleted: false,
      baseline: null,
      remote: null,
      now: DateTime.utc(2026, 1, 1, 0, 0, 0, 123, 456),
    );
    final cipher = HiveAesCipher(List<int>.filled(32, 7));
    var versions = await Hive.openBox<DateTime>(
      'synthetic_versions',
      encryptionCipher: cipher,
    );
    await versions.put('baseline', version);
    await versions.close();
    versions = await Hive.openBox<DateTime>(
      'synthetic_versions',
      encryptionCipher: cipher,
    );
    final restored = versions.get('baseline');
    expect(restored, version);
    final updated = nextCloudVersion(
      exists: true,
      deleted: false,
      baseline: restored,
      remote: version,
      now: version,
    );
    expect(updated.isAfter(version), true);
    expect(updated.microsecondsSinceEpoch % 1000, 0);
  });
}
