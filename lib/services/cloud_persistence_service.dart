import 'export_sections.dart';
import 'package:uuid/uuid.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_storage/firebase_storage.dart';
import 'package:flutter/foundation.dart';

import '../models/audio_entry.dart';
import '../models/evaluation_feedback.dart';
import '../models/journal_entry.dart';
import '../models/keyboard_session_entry.dart';
import '../models/sync_status.dart';
import 'encryption_service.dart';
import 'cloud_key_manifest.dart';
import 'cloud_sync_policy.dart';
import '../utils/local_audio.dart';
import '../utils/audio_bytes.dart';

class CloudPersistenceService {
  final FirebaseFirestore _firestore;
  final FirebaseStorage _storage;
  final EncryptionService _encryptionService;

  CloudPersistenceService({
    FirebaseFirestore? firestore,
    FirebaseStorage? storage,
    EncryptionService? encryptionService,
  }) : _firestore = firestore ?? FirebaseFirestore.instance,
       _storage = storage ?? FirebaseStorage.instance,
       _encryptionService = encryptionService ?? EncryptionService();

  CollectionReference<Map<String, dynamic>> _journalCollection(String uid) {
    return _firestore
        .collection('users')
        .doc(uid)
        .collection('journal_entries');
  }

  CollectionReference<Map<String, dynamic>> _audioCollection(String uid) {
    return _firestore.collection('users').doc(uid).collection('audio_entries');
  }

  CollectionReference<Map<String, dynamic>> _feedbackCollection(String uid) {
    return _firestore
        .collection('users')
        .doc(uid)
        .collection('evaluation_feedback');
  }

  CollectionReference<Map<String, dynamic>> _keyboardSessionCollection(
    String uid,
  ) {
    return _firestore
        .collection('users')
        .doc(uid)
        .collection('keyboard_sessions');
  }

  DocumentReference<Map<String, dynamic>> _privacyConsentDocument(String uid) {
    return _firestore
        .collection('users')
        .doc(uid)
        .collection('profile')
        .doc('privacy_consent');
  }

  DocumentReference<Map<String, dynamic>> _accountCloudKeyDocument(String uid) {
    return _firestore
        .collection('users')
        .doc(uid)
        .collection('profile')
        .doc('account_cloud_key');
  }

  CollectionReference<Map<String, dynamic>> _consentRecordsCollection(
    String uid,
  ) {
    return _firestore
        .collection('users')
        .doc(uid)
        .collection('consent_records');
  }

  CollectionReference<Map<String, dynamic>> _notificationDevicesCollection(
    String uid,
  ) {
    return _firestore
        .collection('users')
        .doc(uid)
        .collection('notification_devices');
  }

  DocumentReference<Map<String, dynamic>> _notificationPreferencesDocument(
    String uid,
  ) {
    return _firestore
        .collection('users')
        .doc(uid)
        .collection('profile')
        .doc('notification_preferences');
  }

  DocumentReference<Map<String, dynamic>> _tombstone(
    String uid,
    String kind,
    String id,
  ) => _firestore
      .collection('users')
      .doc(uid)
      .collection('sync_tombstones')
      .doc('${kind}__$id');

  Future<Set<String>> loadDeletedEntryIds(String uid, String kind) async {
    final snapshot = await _firestore
        .collection('users')
        .doc(uid)
        .collection('sync_tombstones')
        .where('kind', isEqualTo: kind)
        .get();
    return snapshot.docs
        .map((doc) => doc.data()['entryId'])
        .whereType<String>()
        .toSet();
  }

  Future<DateTime> _writeVersioned(
    String uid,
    String kind,
    String id,
    DateTime? baseline,
    Map<String, dynamic> payload,
  ) {
    final record = _firestore
        .collection('users')
        .doc(uid)
        .collection(kind)
        .doc(id);
    return _firestore.runTransaction((transaction) async {
      final tombstone = await transaction.get(_tombstone(uid, kind, id));
      final previous = await transaction.get(record);
      final raw = previous.data()?['updatedAt'];
      final remote = raw is Timestamp ? raw.toDate() : null;
      final version = nextCloudVersion(
        exists: previous.exists,
        deleted: tombstone.exists,
        baseline: baseline,
        remote: remote,
      );
      transaction.set(record, {
        ...payload,
        'baseUpdatedAt': raw,
        'updatedAt': Timestamp.fromDate(version),
      });
      return version;
    });
  }

  Future<void> _deleteVersioned(String uid, String kind, String id) async {
    await _firestore.runTransaction((transaction) async {
      final marker = _tombstone(uid, kind, id);
      final existing = await transaction.get(marker);
      if (!existing.exists)
        transaction.set(marker, {
          'kind': kind,
          'entryId': id,
          'deletedAt': FieldValue.serverTimestamp(),
        });
      transaction.delete(
        _firestore.collection('users').doc(uid).collection(kind).doc(id),
      );
    });
  }

  Future<List<String>> ensureAccountCloudKeyring(
    String uid,
    List<String> proposedKeys,
  ) async {
    final localKeys = _uniqueKeys(proposedKeys);
    final localIds = await cloudKeyFingerprints(localKeys);
    final verifier = EncryptionService(memoryStore: {});
    await verifier.importCloudKeyringForUser(uid, localKeys);
    return _firestore.runTransaction((transaction) async {
      final doc = _accountCloudKeyDocument(uid);
      final snapshot = await transaction.get(doc);
      final data = snapshot.data();
      final List<String> cloudIds;
      var upgradeLegacy = false;
      if (data == null) {
        // Do not attach a fresh key to pre-existing encrypted records when the
        // manifest is missing (e.g. interrupted deletion or an old installation).
        final journals = await _journalCollection(uid).limit(1).get();
        final audio = await _audioCollection(uid).limit(1).get();
        final feedback = await _feedbackCollection(uid).limit(1).get();
        final keyboard = await _keyboardSessionCollection(uid).limit(1).get();
        try {
          for (final snapshot in [journals, audio, feedback, keyboard]) {
            for (final record in snapshot.docs) {
              if (record.data()['encryption'] is Map) {
                await verifier.decryptJson(uid, record.data());
              }
            }
          }
        } catch (_) {
          throw CloudKeyRecoveryRequired();
        }
        cloudIds = [];
      } else if (data['format'] == 'navi-account-key-fingerprints-v2') {
        cloudIds = List<String>.from(data['fingerprints'] as List);
        if (cloudIds.isEmpty) throw CloudKeyRecoveryRequired();
      } else {
        // Upgrade on a device that already has the key. Never import a raw key
        // from Firestore onto a new device. Replacement removes legacy raw keys.
        final legacyKeys = _cloudKeysFromData(data);
        if (legacyKeys.isEmpty) throw CloudKeyRecoveryRequired();
        cloudIds = await cloudKeyFingerprints(legacyKeys);
        upgradeLegacy = true;
      }
      var ordered = requireMatchingCloudKey(localKeys, localIds, cloudIds);
      if (upgradeLegacy) {
        // Historical raw keys may survive in backups. New writes use a fresh
        // device-held key; old keys remain local/recoverable for existing data.
        final rotated = await _encryptionService.prepareCloudRotationKey(uid);
        ordered = [rotated, ...ordered.where((key) => key != rotated)];
      }
      final orderedIds = await cloudKeyFingerprints(ordered);
      transaction.set(doc, {
        'format': 'navi-account-key-fingerprints-v2',
        'algorithm': EncryptionService.algorithmName,
        'fingerprints': [
          ...{...orderedIds, ...cloudIds},
        ],
        'updatedAt': FieldValue.serverTimestamp(),
      });
      return ordered;
    });
  }

  Future<List<String>> publishAccountCloudKeyring(
    String uid,
    List<String> recoveredKeys,
  ) => ensureAccountCloudKeyring(uid, recoveredKeys);

  Future<List<String>> loadAccountCloudKeyring(String uid) async {
    final snapshot = await _accountCloudKeyDocument(uid).get();
    return _cloudKeysFromData(snapshot.data());
  }

  Future<List<JournalEntry>> loadJournalEntries(String uid) async {
    final snapshot = await _journalCollection(
      uid,
    ).orderBy('date', descending: false).get();
    final entries = <JournalEntry>[];
    for (final doc in snapshot.docs) {
      try {
        final data = doc.data();
        final payload = data['encryption'] is Map
            ? await _encryptionService.decryptJson(uid, data)
            : data;
        entries.add(
          JournalEntry.fromJson({
            'id': doc.id,
            'date': _dateToIsoString(data['date']),
            'text': payload['text'],
            'sentimentLabel': payload['sentimentLabel'],
            'sentimentScore': payload['sentimentScore'],
            'sentimentSource': payload['sentimentSource'],
            'sentimentFallbackReason': payload['sentimentFallbackReason'],
            'syncStatus': SyncStatus.synced,
            'syncAttempts': 0,
            'lastSyncedAt': _dateToIsoString(data['updatedAt']),
          }),
        );
      } catch (error) {
        throw CloudKeyRecoveryRequired();
      }
    }
    return entries;
  }

  Future<CloudJournalInventory> journalInventory(String uid) async {
    final snapshot = await _journalCollection(
      uid,
    ).orderBy('date', descending: true).get();
    var decryptableCount = 0;
    var encryptedCount = 0;
    DateTime? newestDate;
    DateTime? newestDecryptableDate;

    for (final doc in snapshot.docs) {
      final data = doc.data();
      final date = _dateTimeFromValue(data['date']);
      if (newestDate == null || date.isAfter(newestDate)) {
        newestDate = date;
      }
      if (data['encryption'] is Map) {
        encryptedCount++;
      }
      try {
        if (data['encryption'] is Map) {
          await _encryptionService.decryptJson(uid, data);
        }
        decryptableCount++;
        if (newestDecryptableDate == null ||
            date.isAfter(newestDecryptableDate)) {
          newestDecryptableDate = date;
        }
      } catch (_) {
        continue;
      }
    }

    return CloudJournalInventory(
      totalCount: snapshot.docs.length,
      encryptedCount: encryptedCount,
      decryptableCount: decryptableCount,
      newestDate: newestDate,
      newestDecryptableDate: newestDecryptableDate,
    );
  }

  Future<String> saveJournalEntry(String uid, JournalEntry entry) async {
    final canonicalId = entry.id;
    if (canonicalId.isEmpty || canonicalId.contains('/'))
      throw StateError('Invalid entry ID');
    final encrypted = await _encryptionService.encryptJson(uid, {
      'text': entry.text,
      'sentimentLabel': entry.sentimentLabel,
      'sentimentScore': entry.sentimentScore,
      'sentimentSource': entry.sentimentSource,
      'sentimentFallbackReason': entry.sentimentFallbackReason,
    });
    entry.lastSyncedAt = await _writeVersioned(
      uid,
      'journal_entries',
      canonicalId,
      entry.lastSyncedAt,
      {'date': Timestamp.fromDate(entry.date), ...encrypted},
    );
    return canonicalId;
  }

  Future<List<AudioEntry>> loadAudioEntries(String uid) async {
    final snapshot = await _audioCollection(
      uid,
    ).orderBy('date', descending: false).get();
    final entries = <AudioEntry>[];
    for (final doc in snapshot.docs) {
      final data = doc.data();
      final payload = data['encryption'] is Map
          ? await _encryptionService.decryptJson(uid, data)
          : data;
      final originalPath = payload['filePath']?.toString() ?? '';
      final localPath = await localAudioExists(originalPath)
          ? originalPath
          : null;
      entries.add(
        AudioEntry.fromJson({
          'id': doc.id,
          'date': _dateToIsoString(data['date']),
          'filePath':
              localPath ??
              payload['downloadUrl'] ??
              payload['filePath'] ??
              data['storagePath'] ??
              '',
          'fileName': payload['fileName'] ?? '',
          'duration': payload['duration'] ?? 0,
          'transcription': payload['transcription'],
          'mode': payload['mode'] ?? 'emotional_venting',
          'moodLabel': payload['moodLabel'],
          'isTraining': payload['isTraining'] ?? false,
          'storagePath': data['storagePath'],
          'downloadUrl': payload['downloadUrl'],
          'syncStatus': SyncStatus.synced,
          'syncAttempts': 0,
          'lastSyncedAt': _dateToIsoString(data['updatedAt']),
        }),
      );
    }
    return entries;
  }

  Future<String> saveAudioEntry(String uid, AudioEntry entry) async {
    final canonicalId = entry.id;
    if (canonicalId.isEmpty || canonicalId.contains('/'))
      throw StateError('Invalid entry ID');
    final previous = await _audioCollection(uid).doc(canonicalId).get();
    final deleted = await _tombstone(uid, 'audio_entries', canonicalId).get();
    final raw = previous.data()?['updatedAt'];
    nextCloudVersion(
      exists: previous.exists,
      deleted: deleted.exists,
      baseline: entry.lastSyncedAt,
      remote: raw is Timestamp ? raw.toDate() : null,
    );
    final bytes = await readAudioBytes(
      entry.filePath,
      userId: uid,
      encryptionService: _encryptionService,
    );
    final storagePath =
        'users/$uid/audio/$canonicalId/${const Uuid().v4()}.enc';
    final ref = _storage.ref(storagePath);
    await ref.putData(
      Uint8List.fromList(await _encryptionService.encryptBytes(uid, bytes)),
      SettableMetadata(
        contentType: 'application/octet-stream',
        customMetadata: {
          'encryption': EncryptionService.algorithmName,
          'schemaVersion': EncryptionService.schemaVersion.toString(),
        },
      ),
    );
    final downloadUrl = await ref.getDownloadURL();

    final encrypted = await _encryptionService.encryptJson(uid, {
      'fileName': entry.fileName,
      'filePath': entry.filePath,
      'duration': entry.duration,
      'transcription': entry.transcription,
      'mode': entry.mode,
      'moodLabel': entry.moodLabel,
      'isTraining': entry.isTraining,
      'downloadUrl': downloadUrl,
    });
    final data = {
      'date': Timestamp.fromDate(entry.date),
      ...encrypted,
      'updatedAt': FieldValue.serverTimestamp(),
    };
    data['storagePath'] = storagePath;
    try {
      entry.lastSyncedAt = await _writeVersioned(
        uid,
        'audio_entries',
        canonicalId,
        entry.lastSyncedAt,
        data,
      );
      entry.storagePath = storagePath;
      entry.downloadUrl = downloadUrl;
    } catch (_) {
      // The losing upload must not replace the winning recording. Cleanup is
      // best effort; recursive account deletion also reconciles orphan versions.
      try {
        await ref.delete();
      } catch (_) {}
      rethrow;
    }
    return canonicalId;
  }

  Future<List<EvaluationFeedback>> loadEvaluationFeedback(String uid) async {
    final snapshot = await _feedbackCollection(
      uid,
    ).orderBy('updatedAt', descending: false).get();
    final feedback = <EvaluationFeedback>[];
    for (final doc in snapshot.docs) {
      final data = doc.data();
      final payload = data['encryption'] is Map
          ? await _encryptionService.decryptJson(uid, data)
          : data;
      feedback.add(
        EvaluationFeedback.fromJson({
          'id': doc.id,
          ...payload,
          'createdAt': _dateToIsoString(data['createdAt']),
          'updatedAt': _dateToIsoString(data['updatedAt']),
          'lastSyncedAt': _dateToIsoString(data['updatedAt']),
          'syncStatus': SyncStatus.synced,
          'syncAttempts': 0,
        }),
      );
    }
    return feedback;
  }

  Future<String> saveEvaluationFeedback(
    String uid,
    EvaluationFeedback feedback,
  ) async {
    final canonicalId = feedback.id.startsWith('feedback_')
        ? feedback.id
        : EvaluationFeedback.canonicalId(
            feedback.targetType,
            feedback.targetDate,
          );
    final encrypted = await _encryptionService.encryptJson(uid, {
      'journalEntryId': feedback.journalEntryId,
      'predictedDelta': feedback.predictedDelta,
      'confidence': feedback.confidence,
      'modelVersion': feedback.modelVersion,
      'insight': feedback.insight,
      'accuracyRating': feedback.accuracyRating,
      'helpfulnessRating': feedback.helpfulnessRating,
      'actualMoodDirection': feedback.actualMoodDirection,
      'note': feedback.note,
    });
    await _feedbackCollection(uid).doc(canonicalId).set({
      'targetType': feedback.targetType,
      'targetDate': feedback.targetDate,
      'createdAt': Timestamp.fromDate(feedback.createdAt),
      'updatedAt': Timestamp.fromDate(feedback.updatedAt),
      ...encrypted,
      'serverUpdatedAt': FieldValue.serverTimestamp(),
    });
    return canonicalId;
  }

  Future<List<KeyboardSessionEntry>> loadKeyboardSessions(String uid) async {
    final snapshot = await _keyboardSessionCollection(
      uid,
    ).orderBy('startedAt', descending: false).get();
    final entries = <KeyboardSessionEntry>[];
    for (final doc in snapshot.docs) {
      final data = doc.data();
      final payload = data['encryption'] is Map
          ? await _encryptionService.decryptJson(uid, data)
          : data;
      entries.add(
        KeyboardSessionEntry.fromJson({
          'id': doc.id,
          ...payload,
          'startedAt': _dateToIsoString(data['startedAt']),
          'endedAt': _dateToIsoString(data['endedAt']),
          'syncStatus': SyncStatus.synced,
          'syncAttempts': 0,
          'lastSyncedAt': _dateToIsoString(data['updatedAt']),
        }),
      );
    }
    return entries;
  }

  Future<String> saveKeyboardSession(
    String uid,
    KeyboardSessionEntry entry,
  ) async {
    final canonicalId = entry.id.startsWith('keyboard_')
        ? entry.id
        : KeyboardSessionEntry.canonicalId(entry.startedAt);
    final encrypted = await _encryptionService.encryptJson(uid, {
      'fieldContext': entry.fieldContext,
      'platform': entry.platform,
      'eventCount': entry.eventCount,
      'charsEstimated': entry.charsEstimated,
      'backspaceCount': entry.backspaceCount,
      'burstCount': entry.burstCount,
      'pauseMeanMs': entry.pauseMeanMs,
      'pauseStdMs': entry.pauseStdMs,
      'activeSeconds': entry.activeSeconds,
      'correctionRate': entry.correctionRate,
      'typingSpeedCpm': entry.typingSpeedCpm,
    });
    await _keyboardSessionCollection(uid).doc(canonicalId).set({
      'startedAt': Timestamp.fromDate(entry.startedAt),
      'endedAt': Timestamp.fromDate(entry.endedAt),
      ...encrypted,
      'updatedAt': FieldValue.serverTimestamp(),
    });
    return canonicalId;
  }

  Future<void> deleteJournalEntry(String uid, String entryId) {
    return _deleteVersioned(uid, 'journal_entries', entryId);
  }

  Future<void> deleteAudioEntry(String uid, String entryId) async {
    await _firestore.runTransaction((transaction) async {
      final marker = _tombstone(uid, 'audio_entries', entryId);
      final existing = await transaction.get(marker);
      if (!existing.exists)
        transaction.set(marker, {
          'kind': 'audio_entries',
          'entryId': entryId,
          'deletedAt': FieldValue.serverTimestamp(),
        });
    });
    await _deleteStoragePrefix('users/$uid/audio/$entryId');
    await _deleteVersioned(uid, 'audio_entries', entryId);
  }

  Future<void> deleteEvaluationFeedback(String uid, String feedbackId) {
    return _feedbackCollection(uid).doc(feedbackId).delete();
  }

  Future<void> deleteKeyboardSession(String uid, String entryId) {
    return _keyboardSessionCollection(uid).doc(entryId).delete();
  }

  Future<void> savePrivacyConsent(
    String uid,
    Map<String, dynamic> preferences,
  ) async {
    final recordedAt = FieldValue.serverTimestamp();
    final encrypted = await _encryptionService.encryptJson(uid, preferences);
    await _privacyConsentDocument(
      uid,
    ).set({...encrypted, 'serverUpdatedAt': recordedAt});
    await _consentRecordsCollection(uid).add({
      ...encrypted,
      'recordType': 'privacy_consent_snapshot',
      'serverRecordedAt': recordedAt,
    });
  }

  Future<void> saveNotificationPreferences(
    String uid,
    Map<String, dynamic> preferences,
  ) async {
    await _notificationPreferencesDocument(
      uid,
    ).set({...preferences, 'serverUpdatedAt': FieldValue.serverTimestamp()});
  }

  Future<void> saveNotificationDevice(
    String uid,
    String deviceId,
    Map<String, dynamic> device,
  ) async {
    await _notificationDevicesCollection(uid).doc(deviceId).set({
      ...device,
      'serverUpdatedAt': FieldValue.serverTimestamp(),
    }, SetOptions(merge: true));
  }

  Future<void> deleteNotificationDevice(String uid, String deviceId) {
    return _notificationDevicesCollection(uid).doc(deviceId).delete();
  }

  Future<Map<String, dynamic>> exportUserData(String uid) async {
    final sections = await collectExportSections({
      'journalEntries': () async =>
          (await loadJournalEntries(uid)).map((e) => e.toJson()).toList(),
      'audioEntries': () async =>
          (await loadAudioEntries(uid)).map((e) => e.toJson()).toList(),
      'evaluationFeedback': () async =>
          (await loadEvaluationFeedback(uid)).map((e) => e.toJson()).toList(),
      'keyboardSessions': () async =>
          (await loadKeyboardSessions(uid)).map((e) => e.toJson()).toList(),
      'profile': () async {
        final snapshot = await _firestore
            .collection('users')
            .doc(uid)
            .collection('profile')
            .get();
        return {
          for (final doc in snapshot.docs)
            doc.id: doc.id == 'account_cloud_key'
                ? _redactedAccountCloudKey(doc.data())
                : _jsonSafe(doc.data()),
        };
      },
      'notificationDevices': () =>
          _exportCollection(_notificationDevicesCollection(uid)),
      'consentRecords': () => _exportCollection(_consentRecordsCollection(uid)),
      'backendMlFeatures': () => _exportCollection(
        _firestore
            .collection('users')
            .doc(uid)
            .collection('backend_ml_features'),
      ),
      'dailyAnalytics': () => _exportCollection(
        _firestore.collection('users').doc(uid).collection('daily_analytics'),
      ),
      'audioFiles': () => _listStorageItems('users/$uid/audio'),
    });
    final data = Map<String, dynamic>.from(sections['data'] as Map);
    final audioFiles = data.remove('audioFiles');
    return {
      'firestore': data,
      'storage': {'audioFiles': ?audioFiles},
      'errors': sections['errors'],
      'complete': sections['complete'],
    };
  }

  Future<void> deleteUserData(String uid) async {
    await _deleteStoragePrefix('users/$uid/audio');
    await _deleteCollection(
      _firestore.collection('users').doc(uid).collection('mood_predictions'),
    );
    await _deleteCollection(_journalCollection(uid));
    await _deleteCollection(_audioCollection(uid));
    await _deleteCollection(_feedbackCollection(uid));
    await _deleteCollection(_keyboardSessionCollection(uid));
    await _deleteCollection(_notificationDevicesCollection(uid));
    await _deleteCollection(_consentRecordsCollection(uid));
    await _deleteCollection(
      _firestore.collection('users').doc(uid).collection('backend_ml_features'),
    );
    await _deleteCollection(
      _firestore.collection('users').doc(uid).collection('analytics_events'),
    );
    await _deleteCollection(
      _firestore.collection('users').doc(uid).collection('daily_analytics'),
    );
    await _deleteCollection(
      _firestore.collection('users').doc(uid).collection('profile'),
    );
    await _firestore.collection('users').doc(uid).delete();
  }

  Future<void> _deleteCollection(
    CollectionReference<Map<String, dynamic>> collection,
  ) async {
    while (true) {
      final snapshot = await collection.limit(100).get();
      if (snapshot.docs.isEmpty) {
        return;
      }
      final batch = _firestore.batch();
      for (final doc in snapshot.docs) {
        batch.delete(doc.reference);
      }
      await batch.commit();
    }
  }

  Future<Map<String, dynamic>> _exportCollection(
    CollectionReference<Map<String, dynamic>> collection,
  ) async {
    final snapshot = await collection.get();
    return {for (final doc in snapshot.docs) doc.id: _jsonSafe(doc.data())};
  }

  Future<List<Map<String, dynamic>>> _listStorageItems(String prefix) async {
    final result = await _storage.ref(prefix).listAll();
    final items = result.items
        .map(
          (item) => <String, dynamic>{
            'name': item.name,
            'fullPath': item.fullPath,
          },
        )
        .toList();
    for (final child in result.prefixes) {
      items.addAll(await _listStorageItems(child.fullPath));
    }
    return items;
  }

  Future<void> _deleteStoragePrefix(String prefix) async {
    try {
      final result = await _storage.ref(prefix).listAll();
      for (final item in result.items) {
        await item.delete();
      }
      for (final child in result.prefixes) {
        await _deleteStoragePrefix(child.fullPath);
      }
    } on FirebaseException catch (error) {
      if (error.code != 'object-not-found') rethrow;
    }
  }

  String _dateToIsoString(dynamic value) {
    if (value is Timestamp) {
      return value.toDate().toIso8601String();
    }
    if (value is DateTime) {
      return value.toIso8601String();
    }
    if (value is int) {
      return DateTime.fromMillisecondsSinceEpoch(value).toIso8601String();
    }
    return value?.toString() ?? DateTime.now().toIso8601String();
  }

  DateTime _dateTimeFromValue(dynamic value) {
    if (value is Timestamp) {
      return value.toDate();
    }
    if (value is DateTime) {
      return value;
    }
    if (value is int) {
      return DateTime.fromMillisecondsSinceEpoch(value);
    }
    return DateTime.tryParse(value?.toString() ?? '') ?? DateTime.now();
  }

  List<String> _cloudKeysFromData(Map<String, dynamic>? data) {
    if (data == null) {
      return const [];
    }
    if (data['format'] != 'navi-account-cloud-key-v1' ||
        data['algorithm'] != EncryptionService.algorithmName) {
      return const [];
    }
    final keys = <String>[
      if (data['key']?.toString().isNotEmpty == true) data['key'].toString(),
      if (data['keyring'] is Iterable)
        for (final key in data['keyring'] as Iterable)
          if (key.toString().isNotEmpty) key.toString(),
    ];
    if (keys.isEmpty) {
      return const [];
    }
    return _uniqueKeys(keys);
  }

  List<String> _uniqueKeys(Iterable<String> keys) {
    final unique = <String>[];
    final seen = <String>{};
    for (final key in keys) {
      if (key.isEmpty || seen.contains(key)) {
        continue;
      }
      unique.add(key);
      seen.add(key);
    }
    if (unique.isEmpty) {
      throw const FormatException('Account cloud keyring is empty');
    }
    return unique;
  }

  Map<String, dynamic> _redactedAccountCloudKey(Map<String, dynamic> data) {
    final safe = _jsonSafe(data) as Map<String, dynamic>;
    return {
      ...safe,
      if (data.containsKey('key')) 'key': '[redacted]',
      if (data.containsKey('keyring')) 'keyring': '[redacted]',
    };
  }

  dynamic _jsonSafe(dynamic value) {
    if (value is Timestamp) {
      return value.toDate().toIso8601String();
    }
    if (value is DateTime) {
      return value.toIso8601String();
    }
    if (value is Map) {
      return {
        for (final entry in value.entries)
          entry.key.toString(): _jsonSafe(entry.value),
      };
    }
    if (value is Iterable) {
      return value.map(_jsonSafe).toList();
    }
    return value;
  }
}

class CloudJournalInventory {
  final int totalCount;
  final int encryptedCount;
  final int decryptableCount;
  final DateTime? newestDate;
  final DateTime? newestDecryptableDate;

  const CloudJournalInventory({
    required this.totalCount,
    required this.encryptedCount,
    required this.decryptableCount,
    required this.newestDate,
    required this.newestDecryptableDate,
  });

  int get lockedCount => totalCount - decryptableCount;
}
