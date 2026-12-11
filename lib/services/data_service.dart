import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:hive/hive.dart';
import 'package:http/http.dart' as http;
import 'package:uuid/uuid.dart';
import '../models/journal_entry.dart';
import '../models/tomorrow_outlook.dart';
import '../models/audio_entry.dart';
import '../models/evaluation_feedback.dart';
import '../models/keyboard_session_entry.dart';
import '../models/navi_beacon_sample.dart';
import '../models/sync_status.dart';
import '../config/backend_config.dart';
import 'cloud_persistence_service.dart';
import 'cloud_sync_policy.dart';
import 'ml_export_services.dart';
import 'sentiment_service.dart';
import 'settings_service.dart';
import 'encryption_service.dart';
import 'local_research_repository.dart';
import 'beta_survey_repository.dart';
import 'beta_feedback_cloud.dart';
import 'legacy_migration.dart';
import '../utils/local_audio.dart';

class DataService {
  static const _sharedJournalBoxName = 'journal_shared';
  static const _sharedAudioBoxName = 'audio_shared';
  static const _sharedFeedbackBoxName = 'evaluation_feedback_shared';
  static const _sharedKeyboardBoxName = 'keyboard_sessions_shared';
  static const _sharedBeaconBoxName = 'navi_beacon_samples_shared';

  String? _currentUserId;
  final Set<Future<void>> _backgroundTasks = {};

  /// Drain work before closing account storage (for shutdown and isolated tests).
  Future<void> settleBackgroundWork() async {
    while (_backgroundTasks.isNotEmpty) {
      await Future.wait(_backgroundTasks.toList());
    }
  }

  final EncryptionService _encryptionService;
  final CloudPersistenceService? _cloudOverride;
  late final CloudPersistenceService _cloudPersistence =
      _cloudOverride ??
      CloudPersistenceService(encryptionService: _encryptionService);
  final http.Client? _backendClient;
  final Future<Map<String, String>> Function()? _authHeaders;

  DataService({
    EncryptionService? encryptionService,
    CloudPersistenceService? cloudPersistence,
    http.Client? backendClient,
    Future<Map<String, String>> Function()? authHeaders,
  }) : _encryptionService = encryptionService ?? EncryptionService(),
       _backendClient = backendClient,
       _authHeaders = authHeaders,
       _cloudOverride = cloudPersistence;

  final Map<String, Map<String, dynamic>> _reviewedConflicts = {};
  final ValueNotifier<String?> cloudSyncIssue = ValueNotifier(null);
  bool _journalCloudInitialized = false;
  bool _audioCloudInitialized = false;
  bool _feedbackCloudInitialized = false;
  bool _keyboardCloudInitialized = false;
  String? _accountCloudKeyInitializedForUid;
  String? _lastPredictionFeaturePayload;
  int _predictionInputRevision = 0;
  int _loadedPredictionInputRevision = -1;
  int get predictionInputRevision => _predictionInputRevision;
  bool get predictionInputsChanged =>
      _predictionInputRevision != _loadedPredictionInputRevision;
  void predictionInputsLoaded(int revision) {
    _loadedPredictionInputRevision = revision;
  }

  BetaSurveyRepository? _betaRepository;
  String? _betaUid;

  Future<BetaSurveyRepository?> betaSurveyRepository() async {
    final uid = _currentUserId;
    if (uid == null || uid.isEmpty) return null;
    if (_betaUid == uid && _betaRepository != null) return _betaRepository;
    final box = await Hive.openBox<dynamic>(
      'beta_survey_secure_$uid',
      encryptionCipher: HiveAesCipher(
        await _encryptionService.hiveKeyForUser(uid),
      ),
    );
    if (_currentUserId != uid) return null;
    _betaUid = uid;
    return _betaRepository = BetaSurveyRepository(
      box,
      upload: BetaFeedbackCloud(uid).upload,
    );
  }

  Future<LocalResearchRepository?> localResearchRepository() async {
    final uid = _currentUserId;
    if (uid == null || uid.isEmpty) return null;
    final box = await Hive.openBox<dynamic>(
      'local_research_secure_$uid',
      encryptionCipher: HiveAesCipher(
        await _encryptionService.hiveKeyForUser(uid),
      ),
    );
    return LocalResearchRepository(box);
  }

  /// Reads only existing account-scoped local boxes. No cloud getters/migration.
  Future<void> collectLocalResearch() async {
    final uid = _currentUserId;
    if (uid == null || uid.isEmpty) return;
    final repository = await localResearchRepository();
    if (repository == null || !repository.enabled || _currentUserId != uid)
      return;
    final key = await _encryptionService.hiveKeyForUser(uid);
    Future<Iterable<T>?> localValues<T>(String name) async {
      if (!await Hive.boxExists(name)) return null;
      final box = await Hive.openBox<T>(
        name,
        encryptionCipher: HiveAesCipher(key),
      );
      return box.values.toList();
    }

    final journals = await localValues<JournalEntry>('journal_secure_$uid');
    final audio = await localValues<AudioEntry>('audio_secure_$uid');
    final keyboard = await localValues<KeyboardSessionEntry>(
      'keyboard_sessions_secure_$uid',
    );
    final beacon = await localValues<NaviBeaconSample>(
      'navi_beacon_samples_secure_$uid',
    );
    if (_currentUserId != uid) return;
    await repository.collect(
      journals: journals,
      audio: audio,
      keyboard: keyboard,
      beacon: beacon,
    );
  }

  Future<void> _tryCollectLocalResearch() async {
    try {
      await collectLocalResearch();
    } catch (_) {
      // Never interrupt journaling or log sensitive research records.
      debugPrint(
        '[DataService] Local research collection failed; retry from Settings.',
      );
    }
  }

  void setUserId(String userId) {
    if (_currentUserId != userId) {
      _reviewedConflicts.clear();
      cloudSyncIssue.value = null;
      _currentUserId = userId;
      _journalCloudInitialized = false;
      _audioCloudInitialized = false;
      _feedbackCloudInitialized = false;
      _keyboardCloudInitialized = false;
      _accountCloudKeyInitializedForUid = null;
    }
  }

  void clearUserId() {
    _reviewedConflicts.clear();
    cloudSyncIssue.value = null;
    _currentUserId = null;
    _journalCloudInitialized = false;
    _audioCloudInitialized = false;
    _feedbackCloudInitialized = false;
    _keyboardCloudInitialized = false;
    _accountCloudKeyInitializedForUid = null;
  }

  // Journal entries - local with user scoping.
  // If the user-specific box is empty, migrate legacy shared entries.
  Future<Box<JournalEntry>> getJournalBox() async {
    final boxName = _currentUserId == null
        ? '${_sharedJournalBoxName}_secure'
        : 'journal_secure_$_currentUserId';
    debugPrint('[DataService] Opening encrypted journal storage');
    final journalBox = await Hive.openBox<JournalEntry>(
      boxName,
      encryptionCipher: HiveAesCipher(
        await _encryptionService.hiveKeyForUser(_currentUserId),
      ),
    );
    debugPrint(
      '[DataService] Journal box opened with ${journalBox.length} entries',
    );

    // Always attempt migration to recover lost data.
    // This includes both authenticated users and unauthenticated users
    // using the shared journal box.
    await _migrateJournalData(journalBox);
    debugPrint(
      '[DataService] After migration: ${journalBox.length} total entries',
    );

    if (!_journalCloudInitialized) {
      _journalCloudInitialized = true;
      final task = _initializeJournalDataInBackground(journalBox);
      _backgroundTasks.add(task);
      unawaited(task.whenComplete(() => _backgroundTasks.remove(task)));
    }
    return journalBox;
  }

  Future<void> refreshJournalEntriesFromCloud(
    Box<JournalEntry> journalBox,
  ) async {
    await _loadJournalEntriesFromCloud(journalBox);
    await _retryQueuedJournalSync(journalBox);
  }

  Future<CloudJournalInventory?> cloudJournalInventory({
    bool forceCloudRead = false,
  }) async {
    final uid = _currentUserId;
    if (uid == null || uid.isEmpty) {
      return null;
    }
    if (!forceCloudRead && !SettingsService.cloudSyncEnabled) {
      return null;
    }
    return _cloudPersistence.journalInventory(uid);
  }

  Future<void> _ensureAccountCloudKey() async {
    final uid = _currentUserId;
    if (uid == null || uid.isEmpty) {
      return;
    }
    if (_accountCloudKeyInitializedForUid == uid) {
      return;
    }
    final localKeys = await _encryptionService.exportCloudKeyringForUser(uid);
    final accountKeys = await _cloudPersistence.ensureAccountCloudKeyring(
      uid,
      localKeys,
    );
    await _encryptionService.importCloudKeyringForUser(uid, accountKeys);
    _accountCloudKeyInitializedForUid = uid;
  }

  Future<void> _initializeJournalDataInBackground(
    Box<JournalEntry> journalBox,
  ) async {
    try {
      await _loadJournalEntriesFromCloud(
        journalBox,
      ).timeout(const Duration(seconds: 10));
      await _scoreMissingSentiment(journalBox);
      await _retryQueuedJournalSync(
        journalBox,
      ).timeout(const Duration(seconds: 12));
      await _syncDailyFeaturesToBackend(
        journalBox,
      ).timeout(const Duration(seconds: 10));
    } catch (e) {
      debugPrint('[DataService] Journal background initialization skipped: $e');
    }
  }

  Future<void> _migrateJournalData(Box<JournalEntry> journalBox) async {
    final uid = _currentUserId;
    if (uid == null || uid.isEmpty) return;
    await migrateOwnedLegacyBox(
      journalBox,
      'journal_$uid',
      _convertToJournalEntry,
    );
  }

  Future<void> _scoreMissingSentiment(Box<JournalEntry> journalBox) async {
    if (_currentUserId == null ||
        journalBox.name != 'journal_secure_$_currentUserId')
      return;
    final entriesToScore = journalBox.values
        .where(
          (entry) =>
              entry.sentimentScore == null && entry.text.trim().isNotEmpty,
        )
        .toList();

    if (entriesToScore.isNotEmpty) {
      debugPrint(
        '[DataService] Scoring sentiment for ${entriesToScore.length} entries',
      );
    }

    final uid = _currentUserId;
    for (final entry in entriesToScore) {
      if (_currentUserId != uid || !journalBox.isOpen) return;
      try {
        final sentiment = await SentimentService.analyze(
          entry.text,
          expectedUserId: uid,
        );
        if (_currentUserId != uid || !journalBox.isOpen) return;
        entry.sentimentScore = (sentiment['compound'] as num).toDouble();
        entry.sentimentLabel = sentiment['label'] as String?;
        entry.sentimentSource = sentiment['source']?.toString();
        entry.sentimentFallbackReason = sentiment['fallbackReason']?.toString();
        entry.syncStatus = SyncStatus.pending;
        await journalBox.put(entry.id, entry);
      } catch (e) {
        debugPrint(
          '[DataService] Sentiment scoring failed for entry ${entry.id}: $e',
        );
      }
    }
  }

  JournalEntry? _convertToJournalEntry(dynamic value) {
    if (value is JournalEntry) {
      return JournalEntry.fromJson(value.toJson());
    }
    if (value is Map) {
      try {
        final map = <String, dynamic>{};
        value.forEach((key, val) {
          if (key != null) {
            map[key.toString()] = val;
          }
        });
        return JournalEntry.fromJson(_normalizeJournalMap(map));
      } catch (_) {
        return null;
      }
    }
    if (value is String) {
      try {
        final decoded = value.isNotEmpty ? jsonDecode(value) : null;
        if (decoded is Map) {
          final map = <String, dynamic>{};
          decoded.forEach((key, val) {
            if (key != null) {
              map[key.toString()] = val;
            }
          });
          return JournalEntry.fromJson(_normalizeJournalMap(map));
        }
      } catch (_) {
        try {
          final repaired = value.replaceAll("'", '"');
          final decoded = jsonDecode(repaired);
          if (decoded is Map) {
            final map = <String, dynamic>{};
            decoded.forEach((key, val) {
              if (key != null) {
                map[key.toString()] = val;
              }
            });
            return JournalEntry.fromJson(_normalizeJournalMap(map));
          }
        } catch (_) {
          return null;
        }
      }
    }
    return null;
  }

  Map<String, dynamic> _normalizeJournalMap(Map<String, dynamic> map) {
    final dateValue = map['date'] ?? map['createdAt'] ?? map['timestamp'];
    final dateString = dateValue is DateTime
        ? dateValue.toIso8601String()
        : dateValue is int
        ? DateTime.fromMillisecondsSinceEpoch(dateValue).toIso8601String()
        : dateValue?.toString() ?? DateTime.now().toIso8601String();

    final sentimentScoreValue = map['sentimentScore'] ?? map['sentiment_score'];
    final double? sentimentScore = sentimentScoreValue is num
        ? sentimentScoreValue.toDouble()
        : double.tryParse(sentimentScoreValue?.toString() ?? '');

    return {
      'id':
          map['id']?.toString() ??
          map['entryId']?.toString() ??
          DateTime.now().millisecondsSinceEpoch.toString(),
      'date': dateString,
      'text': map['text']?.toString() ?? '',
      'sentimentLabel': map['sentimentLabel'] ?? map['sentiment_label'],
      'sentimentScore': sentimentScore,
      'sentimentSource': map['sentimentSource'] ?? map['sentiment_source'],
      'sentimentFallbackReason':
          map['sentimentFallbackReason'] ?? map['sentiment_fallback_reason'],
    };
  }

  // Audio entries - local with user scoping.
  // If the user-specific box is empty, try to fall back to a legacy shared box.
  Future<Box<AudioEntry>> getAudioBox({bool syncCloud = true}) async {
    final owner = _currentUserId;
    final boxName = owner == null
        ? '${_sharedAudioBoxName}_secure'
        : 'audio_secure_$owner';
    final audioBox = await Hive.openBox<AudioEntry>(
      boxName,
      encryptionCipher: HiveAesCipher(
        await _encryptionService.hiveKeyForUser(owner),
      ),
    );

    if (audioBox.isEmpty) {
      await _migrateAudioData(audioBox);
    }
    if (_currentUserId != owner) {
      throw StateError('Account changed while opening audio storage');
    }
    for (final entry in audioBox.values.toList()) {
      if (_currentUserId != owner) {
        throw StateError('Account changed while protecting audio storage');
      }
      if (!entry.filePath.endsWith('.enc') &&
          await localAudioExists(entry.filePath)) {
        final sealed = await storeLocalAudio(
          entry.filePath,
          owner,
          _encryptionService,
        );
        if (_currentUserId != owner) {
          throw StateError('Account changed during local audio protection');
        }
        entry.filePath = sealed;
        await audioBox.put(entry.id, entry);
      }
    }
    await audioBox.flush();
    if (syncCloud && !_audioCloudInitialized) {
      await _loadAudioEntriesFromCloud(audioBox);
      await _retryQueuedAudioSync(audioBox);
      await _rewriteAudioEntriesToCloud(audioBox);
      _audioCloudInitialized = true;
    }

    return audioBox;
  }

  Future<Box<EvaluationFeedback>> getEvaluationFeedbackBox() async {
    final boxName = _currentUserId == null
        ? '${_sharedFeedbackBoxName}_secure'
        : 'evaluation_feedback_secure_$_currentUserId';
    final feedbackBox = await Hive.openBox<EvaluationFeedback>(
      boxName,
      encryptionCipher: HiveAesCipher(
        await _encryptionService.hiveKeyForUser(_currentUserId),
      ),
    );

    await _migrateEvaluationFeedbackData(feedbackBox);

    if (!_feedbackCloudInitialized) {
      await _loadEvaluationFeedbackFromCloud(feedbackBox);
      await _retryQueuedEvaluationFeedbackSync(feedbackBox);
      await _rewriteEvaluationFeedbackToCloud(feedbackBox);
      _feedbackCloudInitialized = true;
    }

    return feedbackBox;
  }

  Future<Box<KeyboardSessionEntry>> getKeyboardSessionBox({
    bool syncCloud = true,
  }) async {
    final boxName = _currentUserId == null
        ? '${_sharedKeyboardBoxName}_secure'
        : 'keyboard_sessions_secure_$_currentUserId';
    final keyboardBox = await Hive.openBox<KeyboardSessionEntry>(
      boxName,
      encryptionCipher: HiveAesCipher(
        await _encryptionService.hiveKeyForUser(_currentUserId),
      ),
    );

    await _migrateKeyboardSessionData(keyboardBox);

    if (syncCloud && !_keyboardCloudInitialized) {
      await _loadKeyboardSessionsFromCloud(keyboardBox);
      await _retryQueuedKeyboardSessionSync(keyboardBox);
      await _rewriteKeyboardSessionsToCloud(keyboardBox);
      _keyboardCloudInitialized = true;
    }

    return keyboardBox;
  }

  Future<Box<NaviBeaconSample>> getNaviBeaconSampleBox() async {
    final boxName = _currentUserId == null
        ? '${_sharedBeaconBoxName}_secure'
        : 'navi_beacon_samples_secure_$_currentUserId';
    final beaconBox = await Hive.openBox<NaviBeaconSample>(
      boxName,
      encryptionCipher: HiveAesCipher(
        await _encryptionService.hiveKeyForUser(_currentUserId),
      ),
    );

    await _migrateNaviBeaconSamples(beaconBox);
    return beaconBox;
  }

  Future<void> _migrateNaviBeaconSamples(
    Box<NaviBeaconSample> beaconBox,
  ) async {
    final uid = _currentUserId;
    if (uid == null || uid.isEmpty) return;
    await migrateOwnedLegacyBox(
      beaconBox,
      'navi_beacon_samples_$uid',
      _convertToNaviBeaconSample,
    );
  }

  Future<void> _migrateKeyboardSessionData(
    Box<KeyboardSessionEntry> keyboardBox,
  ) async {
    final uid = _currentUserId;
    if (uid == null || uid.isEmpty) return;
    await migrateOwnedLegacyBox(
      keyboardBox,
      'keyboard_sessions_$uid',
      _convertToKeyboardSessionEntry,
    );
  }

  Future<void> _migrateEvaluationFeedbackData(
    Box<EvaluationFeedback> feedbackBox,
  ) async {
    final uid = _currentUserId;
    if (uid == null || uid.isEmpty) return;
    await migrateOwnedLegacyBox(
      feedbackBox,
      'evaluation_feedback_$uid',
      (value) => value is EvaluationFeedback
          ? EvaluationFeedback.fromJson(value.toJson())
          : null,
    );
  }

  Future<void> _migrateAudioData(Box<AudioEntry> audioBox) async {
    final uid = _currentUserId;
    if (uid == null || uid.isEmpty) return;
    await migrateOwnedLegacyBox(audioBox, 'audio_$uid', _convertToAudioEntry);
  }

  AudioEntry? _convertToAudioEntry(dynamic value) {
    if (value is AudioEntry) {
      return AudioEntry.fromJson(value.toJson());
    }
    if (value is Map) {
      try {
        final map = <String, dynamic>{};
        value.forEach((key, val) {
          if (key != null) {
            map[key.toString()] = val;
          }
        });
        return AudioEntry.fromJson(map);
      } catch (_) {
        return null;
      }
    }
    if (value is String) {
      try {
        final decoded = value.isNotEmpty ? jsonDecode(value) : null;
        if (decoded is Map) {
          final map = <String, dynamic>{};
          decoded.forEach((key, val) {
            if (key != null) {
              map[key.toString()] = val;
            }
          });
          return AudioEntry.fromJson(map);
        }
      } catch (_) {
        try {
          final repaired = value.replaceAll("'", '"');
          final decoded = jsonDecode(repaired);
          if (decoded is Map) {
            final map = <String, dynamic>{};
            decoded.forEach((key, val) {
              if (key != null) {
                map[key.toString()] = val;
              }
            });
            return AudioEntry.fromJson(map);
          }
        } catch (_) {
          return null;
        }
      }
    }
    return null;
  }

  KeyboardSessionEntry? _convertToKeyboardSessionEntry(dynamic value) {
    if (value is KeyboardSessionEntry) {
      return KeyboardSessionEntry.fromJson(value.toJson());
    }
    if (value is Map) {
      try {
        final map = <String, dynamic>{};
        value.forEach((key, val) {
          if (key != null) {
            map[key.toString()] = val;
          }
        });
        return KeyboardSessionEntry.fromJson(map);
      } catch (_) {
        return null;
      }
    }
    if (value is String) {
      try {
        final decoded = value.isNotEmpty ? jsonDecode(value) : null;
        if (decoded is Map) {
          final map = <String, dynamic>{};
          decoded.forEach((key, val) {
            if (key != null) {
              map[key.toString()] = val;
            }
          });
          return KeyboardSessionEntry.fromJson(map);
        }
      } catch (_) {
        return null;
      }
    }
    return null;
  }

  NaviBeaconSample? _convertToNaviBeaconSample(dynamic value) {
    if (value is NaviBeaconSample) {
      return NaviBeaconSample.fromJson(value.toJson());
    }
    if (value is Map) {
      try {
        final map = <String, dynamic>{};
        value.forEach((key, val) {
          if (key != null) {
            map[key.toString()] = val;
          }
        });
        return NaviBeaconSample.fromJson(map);
      } catch (_) {
        return null;
      }
    }
    if (value is String) {
      try {
        final decoded = value.isNotEmpty ? jsonDecode(value) : null;
        if (decoded is Map) {
          final map = <String, dynamic>{};
          decoded.forEach((key, val) {
            if (key != null) {
              map[key.toString()] = val;
            }
          });
          return NaviBeaconSample.fromJson(map);
        }
      } catch (_) {
        return null;
      }
    }
    return null;
  }

  Future<void> syncJournalEntryToCloud(JournalEntry entry) async {
    await _tryCollectLocalResearch();
    final uid = _currentUserId;
    if (uid == null || uid.isEmpty) {
      return;
    }
    if (!SettingsService.cloudSyncEnabled) {
      return;
    }
    if (entry.isInBox && entry.box?.name != 'journal_secure_$uid')
      throw StateError('Account changed');
    _markPending(entry);
    try {
      await _ensureAccountCloudKey();
      if (_currentUserId != uid) throw StateError('Account changed');
      final canonicalId = await _cloudPersistence.saveJournalEntry(uid, entry);
      entry.id = canonicalId;
      _markSynced(entry, preserveVersion: true);
    } catch (e) {
      _markFailed(entry, e);
      debugPrint('[DataService] Journal cloud sync failed: $e');
    } finally {
      await _saveHiveObject(entry);
    }
  }

  Future<bool> syncJournalFeaturesToBackend(
    Box<JournalEntry> journalBox,
  ) async {
    return _syncDailyFeaturesToBackend(journalBox);
  }

  Future<void> syncAudioEntryToCloud(AudioEntry entry) async {
    await _tryCollectLocalResearch();
    final uid = _currentUserId;
    if (uid == null || uid.isEmpty) {
      return;
    }
    if (!SettingsService.cloudSyncEnabled) {
      return;
    }
    if (entry.isInBox && entry.box?.name != 'audio_secure_$uid')
      throw StateError('Account changed');
    _markPending(entry);
    try {
      await _ensureAccountCloudKey();
      if (_currentUserId != uid) throw StateError('Account changed');
      final canonicalId = await _cloudPersistence.saveAudioEntry(uid, entry);
      entry.id = canonicalId;
      _markSynced(entry, preserveVersion: true);
    } catch (e) {
      _markFailed(entry, e);
      debugPrint('[DataService] Audio cloud sync failed: $e');
    } finally {
      await _saveHiveObject(entry);
    }
  }

  Future<void> saveKeyboardSession(KeyboardSessionEntry entry) async {
    if (!SettingsService.keyboardTrackingEnabled) {
      return;
    }
    final keyboardBox = await getKeyboardSessionBox();
    _markPending(entry);
    await keyboardBox.put(entry.id, entry);
    await syncKeyboardSessionToCloud(entry);
    final journalBox = await getJournalBox();
    await _syncDailyFeaturesToBackend(journalBox, keyboardBox: keyboardBox);
  }

  Future<void> saveNaviBeaconSample(NaviBeaconSample sample) async {
    final beaconBox = await getNaviBeaconSampleBox();
    _markPending(sample);
    await beaconBox.put(sample.id, sample);
    final journalBox = await getJournalBox();
    await _syncDailyFeaturesToBackend(journalBox, beaconBox: beaconBox);
  }

  Future<void> syncKeyboardSessionToCloud(KeyboardSessionEntry entry) async {
    final uid = _currentUserId;
    if (uid == null || uid.isEmpty) {
      return;
    }
    if (!SettingsService.cloudSyncEnabled) {
      return;
    }
    _markPending(entry);
    try {
      await _ensureAccountCloudKey();
      final canonicalId = await _cloudPersistence.saveKeyboardSession(
        uid,
        entry,
      );
      entry.id = canonicalId;
      _markSynced(entry, preserveVersion: true);
    } catch (e) {
      _markFailed(entry, e);
      debugPrint('[DataService] Keyboard session cloud sync failed: $e');
    } finally {
      await _saveHiveObject(entry);
    }
  }

  Future<void> saveEvaluationFeedback(EvaluationFeedback feedback) async {
    final feedbackBox = await getEvaluationFeedbackBox();
    feedback.updatedAt = DateTime.now();
    _markPending(feedback);
    await feedbackBox.put(feedback.id, feedback);
    await syncEvaluationFeedbackToCloud(feedback);
  }

  Future<void> syncEvaluationFeedbackToCloud(
    EvaluationFeedback feedback,
  ) async {
    final uid = _currentUserId;
    if (uid == null || uid.isEmpty) {
      return;
    }
    if (!SettingsService.cloudSyncEnabled) {
      return;
    }
    _markPending(feedback);
    try {
      await _ensureAccountCloudKey();
      final canonicalId = await _cloudPersistence.saveEvaluationFeedback(
        uid,
        feedback,
      );
      feedback.id = canonicalId;
      _markSynced(feedback);
    } catch (e) {
      _markFailed(feedback, e);
      debugPrint('[DataService] Evaluation feedback cloud sync failed: $e');
    } finally {
      await _saveHiveObject(feedback);
    }
  }

  Future<CloudLoadResult> loadFromCloud({bool forceCloudRead = false}) async {
    final journalBox = await getJournalBox();
    final audioBox = await getAudioBox();
    final feedbackBox = await getEvaluationFeedbackBox();
    final keyboardBox = await getKeyboardSessionBox();
    final beforeJournalCount = journalBox.length;
    final journalLoaded = await _loadJournalEntriesFromCloud(
      journalBox,
      forceCloudRead: forceCloudRead,
    );
    final audioLoaded = await _loadAudioEntriesFromCloud(
      audioBox,
      forceCloudRead: forceCloudRead,
    );
    final feedbackLoaded = await _loadEvaluationFeedbackFromCloud(
      feedbackBox,
      forceCloudRead: forceCloudRead,
    );
    final keyboardLoaded = await _loadKeyboardSessionsFromCloud(
      keyboardBox,
      forceCloudRead: forceCloudRead,
    );
    return CloudLoadResult(
      beforeJournalCount: beforeJournalCount,
      afterJournalCount: journalBox.length,
      journalLoaded: journalLoaded,
      issue: cloudSyncIssue.value,
      audioLoaded: audioLoaded,
      feedbackLoaded: feedbackLoaded,
      keyboardLoaded: keyboardLoaded,
    );
  }

  Future<void> syncPrivacyConsentToCloud() async {
    final uid = _currentUserId;
    if (uid == null || uid.isEmpty || !SettingsService.cloudSyncEnabled) {
      return;
    }
    try {
      await _ensureAccountCloudKey();
      await _cloudPersistence.savePrivacyConsent(
        uid,
        SettingsService.privacyConsentSnapshot(),
      );
    } catch (e) {
      debugPrint('[DataService] Privacy consent cloud sync failed: $e');
    }
  }

  Future<Map<String, dynamic>> exportMyData() async {
    await SettingsService.init();
    final journalBox = await getJournalBox();
    final audioBox = await getAudioBox();
    final feedbackBox = await getEvaluationFeedbackBox();
    final keyboardBox = await getKeyboardSessionBox();
    final beaconBox = await getNaviBeaconSampleBox();
    final uid = _currentUserId;
    Map<String, dynamic>? cloudData;
    Map<String, dynamic>? backendData;

    if (uid != null && uid.isNotEmpty && SettingsService.cloudSyncEnabled) {
      try {
        await _ensureAccountCloudKey();
        cloudData = await _cloudPersistence.exportUserData(uid);
      } catch (e) {
        cloudData = {'error': 'Cloud export unavailable', 'complete': false};
      }
    }

    try {
      final response = await http
          .get(
            Uri.parse('${BackendConfig.baseUrl}/data/export'),
            headers: await BackendConfig.getAuthHeaders(),
          )
          .timeout(const Duration(seconds: 30));
      if (response.statusCode >= 200 && response.statusCode < 300) {
        backendData = jsonDecode(response.body) as Map<String, dynamic>;
      } else {
        backendData = {'error': 'Backend returned ${response.statusCode}'};
      }
    } catch (e) {
      backendData = {'error': 'Backend export unavailable', 'complete': false};
    }

    final forecastHistory = await localForecastHistory();
    if (_currentUserId != uid) {
      throw StateError('Account changed during export. Please try again.');
    }
    return {
      'format': 'navi-personal-data-export-v1',
      'exportedAt': DateTime.now().toUtc().toIso8601String(),
      'exportStatus': {
        'cloud': cloudData == null
            ? 'not_requested'
            : (cloudData['error'] != null || cloudData['complete'] == false
                  ? 'partial_or_failed'
                  : 'completed'),
        'backend': backendData['error'] != null
            ? 'partial_or_failed'
            : 'returned_unverified',
      },
      'userId': uid,
      'settings': SettingsService.privacyConsentSnapshot(),
      'local': {
        'journalEntries': journalBox.values
            .map((entry) => entry.toJson())
            .toList(),
        'audioEntries': audioBox.values.map((entry) => entry.toJson()).toList(),
        'evaluationFeedback': feedbackBox.values
            .map((feedback) => feedback.toJson())
            .toList(),
        'keyboardSessions': keyboardBox.values
            .map((session) => session.toJson())
            .toList(),
        'naviBeaconSamples': beaconBox.values
            .map((sample) => sample.toJson())
            .toList(),
      },
      'localDailyFeatures':
          MLExportService.buildDailyFeatureRecords(
                journalBox,
                audioEntries: audioBox.values,
                keyboardSessions: keyboardBox.values,
                beaconSamples: beaconBox.values,
              )
              .map(
                (record) => {
                  ...record,
                  'consent_scope': 'personal_data_export',
                  'research_use_allowed':
                      SettingsService.researchDataSharingEnabled,
                },
              )
              .toList(),
      'localDailyFeaturesCoverage': {
        'day_basis': 'journal_days_only',
        'wearable_health': 'not_available_in_local_feature_builder',
        'raw_modalities': 'see_local_for_records_on_non_journal_days',
      },
      'localForecastHistory': forecastHistory,
      'cloud': cloudData,
      'backend': backendData,
    };
  }

  Future<String> exportMyDataJson() async {
    const encoder = JsonEncoder.withIndent('  ');
    return encoder.convert(await exportMyData());
  }

  Future<String> exportEncryptionRecoveryKit(String passphrase) async {
    await _ensureAccountCloudKey();
    return _encryptionService.exportRecoveryKit(_currentUserId, passphrase);
  }

  Future<void> importEncryptionRecoveryKit(
    String passphrase,
    String recoveryKit,
  ) async {
    final uid = _currentUserId;
    if (uid == null || uid.isEmpty) {
      throw StateError('Sign in before restoring a recovery kit');
    }
    final recovered = await _encryptionService.importRecoveryKit(
      uid,
      passphrase,
      recoveryKit,
      persist: false,
    );
    // Verify against the public cloud manifest before replacing a working local
    // key. A wrong kit must not poison a previously initialized sync session.
    final verified = await _cloudPersistence.publishAccountCloudKeyring(
      uid,
      recovered,
    );
    if (_currentUserId != uid) {
      throw StateError('Account changed during recovery');
    }
    await _encryptionService.importCloudKeyringForUser(uid, verified);
    _accountCloudKeyInitializedForUid = uid;
  }

  Future<Box<dynamic>?> _forecastBox() async {
    final uid = _currentUserId;
    if (uid == null || uid.isEmpty) return null;
    final box = await Hive.openBox<dynamic>(
      'forecast_history_secure_$uid',
      encryptionCipher: HiveAesCipher(
        await _encryptionService.hiveKeyForUser(uid),
      ),
    );
    return _currentUserId == uid ? box : null;
  }

  Future<void> recordForecast(TomorrowOutlook outlook) async {
    if (!SettingsService.personalizedInsightsEnabled ||
        outlook.primaryModel != 'v2') {
      return;
    }
    final box = await _forecastBox();
    if (box == null) return;
    final received = DateTime.now();
    final points = outlook.trajectory.isNotEmpty
        ? outlook.trajectory
        : [
            TrajectoryPoint(
              horizonDays: 1,
              predictedMood: outlook.predictedMood,
              predictedDelta: outlook.predictedDelta,
              uncertainty: null,
              confidence: null,
              targetDate: outlook.targetDate,
              available: outlook.predictedMood != null,
            ),
          ];
    for (final point in points) {
      final score = point.predictedMood;
      final date = DateTime.tryParse(point.targetDate ?? '');
      if (!point.available ||
          score == null ||
          !score.isFinite ||
          score < -1 ||
          score > 1 ||
          date == null ||
          !date.isAfter(received)) {
        continue;
      }
      final key =
          '${point.predictionId ?? outlook.predictionId ?? outlook.modelVersion}|${point.horizonDays}|${point.targetDate}|$score';
      if (!box.containsKey(key)) {
        await box.put(key, {
          'receivedAt': received.toIso8601String(),
          'targetDate': point.targetDate,
          'score': score,
          'horizon': point.horizonDays,
          'modelVersion': point.modelVersion ?? outlook.modelVersion,
          'predictionId': point.predictionId ?? outlook.predictionId,
          'usedFeatures': point.usedFeatures,
          'modalities':
              point.modalities ??
              (point.horizonDays == 1
                  ? outlook.modalityCoverage?.availableModalities
                  : null),
          'coverageVerified':
              point.modalities != null || point.horizonDays == 1,
        });
      }
    }
  }

  Future<List<Map<String, dynamic>>> localForecastHistory() async {
    final box = await _forecastBox();
    return box?.values
            .whereType<Map>()
            .map((v) => Map<String, dynamic>.from(v))
            .toList() ??
        [];
  }

  Future<void> deleteMyData() async {
    final uid = _currentUserId;
    if (uid != null && uid.isNotEmpty) {
      final headers =
          await (_authHeaders?.call() ??
              BackendConfig.getAuthHeaders(expectedUserId: uid));
      if (_currentUserId != uid) {
        throw StateError('Account changed during deletion');
      }
      final response = await (_backendClient?.delete ?? http.delete)(
        Uri.parse('${BackendConfig.baseUrl}/data/delete'),
        headers: headers,
      ).timeout(const Duration(seconds: 60));
      if (response.statusCode != 200) {
        throw StateError(
          'Backend deletion did not complete. Retry before deleting your account.',
        );
      }
      final deletionState = jsonDecode(response.body);
      if (deletionState is! Map || deletionState['status'] != 'deleted') {
        await _cloudPersistence.deleteUserData(uid);
      }
      if (_currentUserId != uid)
        throw StateError('Account changed during deletion');
      final complete = await (_backendClient?.post ?? http.post)(
        Uri.parse('${BackendConfig.baseUrl}/data/deletion/complete'),
        headers: headers,
      ).timeout(const Duration(seconds: 60));
      if (complete.statusCode != 200) {
        throw StateError(
          'Deletion verification is incomplete. Local data is preserved; retry.',
        );
      }
    }

    await (await betaSurveyRepository())?.deleteResponses();
    await (await localResearchRepository())?.deleteResearchCopy();
    if (_currentUserId != uid) {
      throw StateError('Account changed during deletion');
    }
    // Existing local storage only: getters can trigger migration/background sync.
    final key = await _encryptionService.hiveKeyForUser(uid);
    Future<void> clearLocal<T>(String name, {bool audio = false}) async {
      if (!await Hive.boxExists(name)) return;
      final box = await Hive.openBox<T>(
        name,
        encryptionCipher: HiveAesCipher(key),
      );
      if (audio) {
        for (final entry in box.values.cast<AudioEntry>().toList()) {
          await deleteLocalAudio(entry.filePath);
        }
      }
      await box.clear();
      await box.flush();
    }

    await clearLocal<JournalEntry>(
      uid == null ? '${_sharedJournalBoxName}_secure' : 'journal_secure_$uid',
    );
    await clearLocal<AudioEntry>(
      uid == null ? '${_sharedAudioBoxName}_secure' : 'audio_secure_$uid',
      audio: true,
    );
    await clearLocal<EvaluationFeedback>(
      uid == null
          ? '${_sharedFeedbackBoxName}_secure'
          : 'evaluation_feedback_secure_$uid',
    );
    await clearLocal<KeyboardSessionEntry>(
      uid == null
          ? '${_sharedKeyboardBoxName}_secure'
          : 'keyboard_sessions_secure_$uid',
    );
    await clearLocal<NaviBeaconSample>(
      uid == null
          ? '${_sharedBeaconBoxName}_secure'
          : 'navi_beacon_samples_secure_$uid',
    );
    if (uid != null) {
      await clearLocal<dynamic>('forecast_history_secure_$uid');
      await clearLocal<dynamic>('sync_deletions_secure_$uid');
    }
    await SettingsService.resetPrivacyControls();
    _journalCloudInitialized = false;
    _audioCloudInitialized = false;
    _feedbackCloudInitialized = false;
    _keyboardCloudInitialized = false;
  }

  Future<JournalEntry?> journalConflictCloudCopy(String id) async {
    final uid = _currentUserId;
    if (uid == null) throw StateError('Sign in before reviewing a conflict');
    if ((await _cloudPersistence.loadDeletedEntryIds(
      uid,
      'journal_entries',
    )).contains(id)) {
      if (_currentUserId != uid) throw StateError('Account changed');
      _reviewedConflicts['$uid|$id'] = {'uid': uid, 'remote': null};
      return null;
    }
    final entries = await _cloudPersistence.loadJournalEntries(uid);
    if (_currentUserId != uid)
      throw StateError('Account changed while reviewing a conflict');
    for (final entry in entries) {
      if (entry.id == id) {
        _reviewedConflicts['$uid|$id'] = {'uid': uid, 'remote': entry};
        return entry;
      }
    }
    _reviewedConflicts['$uid|$id'] = {'uid': uid, 'remote': null};
    return null;
  }

  Future<JournalEntry?> resolveJournalConflict(
    JournalEntry local,
    JournalEntry? reviewedCloud, {
    required bool keepLocal,
  }) async {
    final uid = _currentUserId;
    final review = _reviewedConflicts['$uid|${local.id}'];
    final box = local.box;
    if (uid == null ||
        box?.name != 'journal_secure_$uid' ||
        review?['uid'] != uid ||
        !identical(review?['remote'], reviewedCloud)) {
      throw StateError(
        'Review this account’s current cloud version before resolving',
      );
    }
    if (box == null) throw StateError('The local entry is no longer available');
    if (!keepLocal) {
      if (reviewedCloud == null) {
        await box.delete(local.key);
        return null;
      }
      await box.put(local.key, reviewedCloud);
      return reviewedCloud;
    }
    if (reviewedCloud == null) {
      // Restoring a remotely deleted entry is an explicit new record, never a
      // resurrection under the deleted ID. Keep the historical journal date.
      final restored = JournalEntry.fromJson({
        ...local.toJson(),
        'id': const Uuid().v4(),
        'lastSyncedAt': null,
        'syncStatus': SyncStatus.pending,
        'lastSyncError': null,
      });
      await box.put(restored.id, restored);
      await syncJournalEntryToCloud(restored);
      if (restored.syncStatus != SyncStatus.conflict)
        await box.delete(local.key);
      return restored;
    }
    local.lastSyncedAt = reviewedCloud.lastSyncedAt;
    await syncJournalEntryToCloud(local);
    return local;
  }

  Future<Box<dynamic>> _deletionQueue(String uid) async =>
      Hive.openBox<dynamic>(
        'sync_deletions_secure_$uid',
        encryptionCipher: HiveAesCipher(
          await _encryptionService.hiveKeyForUser(uid),
        ),
      );

  Future<void> _queueDeletion(String kind, String id) async {
    final uid = _currentUserId;
    if (uid == null || uid.isEmpty) return;
    final queue = await _deletionQueue(uid);
    if (_currentUserId != uid)
      throw StateError('Account changed during deletion');
    await queue.put('${kind}__$id', {
      'kind': kind,
      'entryId': id,
      'confirmed': false,
    });
    if (SettingsService.cloudSyncEnabled) await _flushDeletions(uid);
  }

  Future<void> _flushDeletions(String uid) async {
    if (!SettingsService.cloudSyncEnabled) return;
    final queue = await _deletionQueue(uid);
    for (final key in queue.keys.toList()) {
      final value = Map<String, dynamic>.from(queue.get(key) as Map);
      if (value['confirmed'] == true) continue;
      if (_currentUserId != uid)
        throw StateError('Account changed during deletion');
      if (value['kind'] == 'journal_entries') {
        await _cloudPersistence.deleteJournalEntry(
          uid,
          value['entryId'] as String,
        );
      } else {
        await _cloudPersistence.deleteAudioEntry(
          uid,
          value['entryId'] as String,
        );
      }
      await queue.put(key, {...value, 'confirmed': true});
    }
  }

  Future<Set<String>> _deletedIds(String uid, String kind) async {
    await _flushDeletions(uid);
    final remote = await _cloudPersistence.loadDeletedEntryIds(uid, kind);
    final queue = await _deletionQueue(uid);
    final local = queue.values
        .whereType<Map>()
        .where((row) => row['kind'] == kind)
        .map((row) => row['entryId'])
        .whereType<String>();
    return {...remote, ...local};
  }

  Future<void> deleteJournalEntry(JournalEntry entry) =>
      _queueDeletion('journal_entries', entry.id);

  Future<void> deleteAudioEntry(AudioEntry entry) =>
      _queueDeletion('audio_entries', entry.id);

  Future<void> deleteKeyboardSession(KeyboardSessionEntry entry) async {
    final uid = _currentUserId;
    if (uid == null || uid.isEmpty) {
      return;
    }
    if (!SettingsService.cloudSyncEnabled) {
      return;
    }
    try {
      await _ensureAccountCloudKey();
      await _cloudPersistence.deleteKeyboardSession(uid, entry.id);
    } catch (e) {
      cloudSyncIssue.value =
          'Keyboard session deletion failed. Retry when connected.';
      rethrow;
    }
  }

  Future<void> deleteEvaluationFeedback(EvaluationFeedback feedback) async {
    final uid = _currentUserId;
    if (uid == null || uid.isEmpty) {
      return;
    }
    if (!SettingsService.cloudSyncEnabled) {
      return;
    }
    try {
      await _ensureAccountCloudKey();
      await _cloudPersistence.deleteEvaluationFeedback(uid, feedback.id);
    } catch (e) {
      cloudSyncIssue.value = 'Feedback deletion failed. Retry when connected.';
      rethrow;
    }
  }

  Future<int> _loadJournalEntriesFromCloud(
    Box<JournalEntry> journalBox, {
    bool forceCloudRead = false,
  }) async {
    final uid = _currentUserId;
    if (journalBox.name != 'journal_secure_$uid') return 0;
    if (uid == null || uid.isEmpty) {
      return 0;
    }
    if (!forceCloudRead && !SettingsService.cloudSyncEnabled) {
      return 0;
    }
    try {
      await _ensureAccountCloudKey();
      final deleted = await _deletedIds(uid, 'journal_entries');
      final cloudEntries = await _cloudPersistence.loadJournalEntries(uid);
      if (_currentUserId != uid) return 0;
      for (final local in journalBox.values.toList()) {
        if (!deleted.contains(local.id)) continue;
        if (local.syncStatus == SyncStatus.synced) {
          await journalBox.delete(local.id);
        } else {
          _markFailed(
            local,
            const CloudSyncConflict(
              'Deleted on another device. Your unsent local edit is preserved.',
            ),
          );
          await _saveHiveObject(local);
        }
      }
      final dedupedEntries = _dedupeJournalEntries(
        cloudEntries.where((row) => !deleted.contains(row.id)).toList(),
      );
      for (final entry in dedupedEntries) {
        final local = journalBox.get(entry.id);
        if (local != null && local.syncStatus != SyncStatus.synced) {
          if (local.lastSyncedAt != entry.lastSyncedAt) {
            _markFailed(
              local,
              const CloudSyncConflict(
                'Cloud data changed. Your unsent local edit is preserved.',
              ),
            );
            await _saveHiveObject(local);
          }
          continue;
        }
        _markSynced(entry, preserveVersion: true);
        await journalBox.put(entry.id, entry);
      }
      cloudSyncIssue.value = null;
      if (dedupedEntries.isNotEmpty) {
        debugPrint(
          '[DataService] Loaded ${dedupedEntries.length} journal entries from cloud',
        );
      }
      return dedupedEntries.length;
    } catch (e) {
      cloudSyncIssue.value =
          'Cloud journals could not be read. Local entries are preserved. Restore your recovery kit if this device has no key.';
      return 0;
    }
  }

  Future<int> _loadAudioEntriesFromCloud(
    Box<AudioEntry> audioBox, {
    bool forceCloudRead = false,
  }) async {
    final uid = _currentUserId;
    if (audioBox.name != 'audio_secure_$uid') return 0;
    if (uid == null || uid.isEmpty) {
      return 0;
    }
    if (!forceCloudRead && !SettingsService.cloudSyncEnabled) {
      return 0;
    }
    try {
      await _ensureAccountCloudKey();
      final deleted = await _deletedIds(uid, 'audio_entries');
      final cloudEntries = await _cloudPersistence.loadAudioEntries(uid);
      if (_currentUserId != uid) return 0;
      for (final local in audioBox.values.toList()) {
        if (!deleted.contains(local.id)) continue;
        if (local.syncStatus == SyncStatus.synced) {
          await deleteLocalAudio(local.filePath);
          await audioBox.delete(local.id);
        } else {
          _markFailed(
            local,
            const CloudSyncConflict(
              'Deleted on another device. Your local recording is preserved.',
            ),
          );
          await _saveHiveObject(local);
        }
      }
      final dedupedEntries = _dedupeAudioEntries(
        cloudEntries.where((row) => !deleted.contains(row.id)).toList(),
      );
      for (final entry in dedupedEntries) {
        final local = audioBox.get(entry.id);
        if (local != null && local.syncStatus != SyncStatus.synced) continue;
        _markSynced(entry, preserveVersion: true);
        await audioBox.put(entry.id, entry);
      }
      if (dedupedEntries.isNotEmpty) {
        debugPrint(
          '[DataService] Loaded ${dedupedEntries.length} audio entries from cloud',
        );
      }
      return dedupedEntries.length;
    } catch (e) {
      cloudSyncIssue.value =
          'Cloud recordings could not be read. Local recordings are preserved; check recovery and connectivity.';
      return 0;
    }
  }

  Future<int> _loadEvaluationFeedbackFromCloud(
    Box<EvaluationFeedback> feedbackBox, {
    bool forceCloudRead = false,
  }) async {
    final uid = _currentUserId;
    if (feedbackBox.name != 'evaluation_feedback_secure_$uid') return 0;
    if (uid == null || uid.isEmpty) {
      return 0;
    }
    if (!forceCloudRead && !SettingsService.cloudSyncEnabled) {
      return 0;
    }
    try {
      await _ensureAccountCloudKey();
      final cloudFeedback = await _cloudPersistence.loadEvaluationFeedback(uid);
      if (_currentUserId != uid || !feedbackBox.isOpen) return 0;
      for (final feedback in cloudFeedback) {
        if (feedbackBox.get(feedback.id)?.syncStatus != null &&
            feedbackBox.get(feedback.id)!.syncStatus != SyncStatus.synced)
          continue;
        _markSynced(feedback);
        await feedbackBox.put(feedback.id, feedback);
      }
      if (cloudFeedback.isNotEmpty) {
        debugPrint(
          '[DataService] Loaded ${cloudFeedback.length} evaluation feedback records from cloud',
        );
      }
      return cloudFeedback.length;
    } catch (e) {
      debugPrint('[DataService] Evaluation feedback cloud load skipped: $e');
      return 0;
    }
  }

  Future<int> _loadKeyboardSessionsFromCloud(
    Box<KeyboardSessionEntry> keyboardBox, {
    bool forceCloudRead = false,
  }) async {
    final uid = _currentUserId;
    if (keyboardBox.name != 'keyboard_sessions_secure_$uid') return 0;
    if (uid == null || uid.isEmpty) {
      return 0;
    }
    if (!forceCloudRead && !SettingsService.cloudSyncEnabled) {
      return 0;
    }
    try {
      await _ensureAccountCloudKey();
      final cloudEntries = await _cloudPersistence.loadKeyboardSessions(uid);
      final dedupedEntries = _dedupeKeyboardSessions(cloudEntries);
      if (_currentUserId != uid || !keyboardBox.isOpen) return 0;
      for (final entry in dedupedEntries) {
        if (keyboardBox.get(entry.id)?.syncStatus != null &&
            keyboardBox.get(entry.id)!.syncStatus != SyncStatus.synced)
          continue;
        _markSynced(entry);
        await keyboardBox.put(entry.id, entry);
      }
      if (dedupedEntries.isNotEmpty) {
        debugPrint(
          '[DataService] Loaded ${dedupedEntries.length} keyboard sessions from cloud',
        );
      }
      return dedupedEntries.length;
    } catch (e) {
      debugPrint('[DataService] Keyboard session cloud load skipped: $e');
      return 0;
    }
  }

  Future<void> _retryQueuedJournalSync(Box<JournalEntry> journalBox) async {
    if (_currentUserId == null ||
        journalBox.name != 'journal_secure_$_currentUserId')
      return;
    final uid = _currentUserId;
    if (uid == null || uid.isEmpty) {
      return;
    }
    if (!SettingsService.cloudSyncEnabled) {
      return;
    }
    for (final entry in journalBox.values) {
      if (_shouldRetry(entry.syncStatus, entry.nextRetryAt)) {
        final originalKey = entry.key;
        final originalId = entry.id;
        await syncJournalEntryToCloud(entry);
        if (entry.id != originalId && originalKey != null) {
          await journalBox.put(entry.id, entry);
          await journalBox.delete(originalKey);
        }
      }
    }
  }

  Future<bool> _syncDailyFeaturesToBackend(
    Box<JournalEntry> journalBox, {
    Box<AudioEntry>? audioBox,
    Box<KeyboardSessionEntry>? keyboardBox,
    Box<NaviBeaconSample>? beaconBox,
  }) async {
    final uid = _currentUserId;
    if (journalBox.name != 'journal_secure_$uid' || !journalBox.isOpen)
      return false;
    await _tryCollectLocalResearch();
    if (_currentUserId != uid || !journalBox.isOpen) return false;
    if (uid == null || uid.isEmpty) {
      return false;
    }
    if (!SettingsService.researchDataSharingEnabled) {
      return false;
    }

    // Never upload a partial snapshot merely because a caller omitted a box.
    // Local-only reads avoid initiating unrelated cloud synchronization here.
    try {
      audioBox ??= await getAudioBox(syncCloud: false);
      keyboardBox ??= await getKeyboardSessionBox(syncCloud: false);
      beaconBox ??= await getNaviBeaconSampleBox();
    } catch (_) {
      return false; // Preserve the previous backend snapshot on local read failure.
    }
    if (_currentUserId != uid || !SettingsService.researchDataSharingEnabled) {
      return false;
    }

    final records = MLExportService.buildDailyFeatureRecords(
      journalBox,
      audioEntries: audioBox.values,
      keyboardSessions: keyboardBox.values,
      beaconSamples: beaconBox.values,
    );
    if (records.isEmpty) {
      return true;
    }

    final payload = jsonEncode({'records': records});
    try {
      final response = await http
          .post(
            Uri.parse('${BackendConfig.baseUrl}/ml/daily-features'),
            headers: await BackendConfig.getAuthHeaders(expectedUserId: uid),
            body: payload,
          )
          .timeout(const Duration(seconds: 8));
      if (response.statusCode < 200 || response.statusCode >= 300) {
        debugPrint(
          '[DataService] Daily feature sync failed: ${response.statusCode}',
        );
        return false;
      }
      final acknowledgement = jsonDecode(response.body);
      if (acknowledgement is! Map ||
          acknowledgement['durable_saved'] != records.length)
        return false;
      if (_currentUserId != uid) return false;
      final scopedPayload = '$uid|${BackendConfig.baseUrl}|$payload';
      if (_lastPredictionFeaturePayload != scopedPayload) {
        _lastPredictionFeaturePayload = scopedPayload;
        _predictionInputRevision++;
      }
      return true;
    } catch (e) {
      debugPrint('[DataService] Daily feature sync skipped: $e');
      return false;
    }
  }

  Future<Map<String, dynamic>> uploadResearchPacketToGcs() async {
    final uid = _currentUserId;
    if (uid == null || uid.isEmpty) {
      return {'uploaded': false, 'reason': 'not_signed_in'};
    }
    if (!SettingsService.researchDataSharingEnabled) {
      return {'uploaded': false, 'reason': 'research_sharing_disabled'};
    }

    final journalBox = await getJournalBox();
    final audioBox = await getAudioBox();
    final keyboardBox = await getKeyboardSessionBox();
    final beaconBox = await getNaviBeaconSampleBox();
    final records = MLExportService.buildDailyFeatureRecords(
      journalBox,
      audioEntries: audioBox.values,
      keyboardSessions: keyboardBox.values,
      beaconSamples: beaconBox.values,
    );
    if (records.isEmpty) {
      return {'uploaded': false, 'reason': 'no_research_records'};
    }

    final response = await http
        .post(
          Uri.parse('${BackendConfig.baseUrl}/research/packets'),
          headers: await BackendConfig.getAuthHeaders(expectedUserId: uid),
          body: jsonEncode({
            'records': records,
            'app_version': 'navi_flutter_1.0.0+1',
            'client_generated_at': DateTime.now().toUtc().toIso8601String(),
          }),
        )
        .timeout(const Duration(seconds: 15));
    final body = jsonDecode(response.body);
    if (response.statusCode >= 400) {
      throw Exception(
        body is Map && body['detail'] != null
            ? body['detail'].toString()
            : 'HTTP ${response.statusCode}',
      );
    }
    return body is Map<String, dynamic>
        ? body
        : {'uploaded': false, 'reason': 'unexpected_response'};
  }

  Future<void> _retryQueuedAudioSync(Box<AudioEntry> audioBox) async {
    final uid = _currentUserId;
    if (uid == null || uid.isEmpty) {
      return;
    }
    if (!SettingsService.cloudSyncEnabled) {
      return;
    }
    for (final entry in audioBox.values) {
      if (_shouldRetry(entry.syncStatus, entry.nextRetryAt)) {
        final originalKey = entry.key;
        final originalId = entry.id;
        await syncAudioEntryToCloud(entry);
        if (entry.id != originalId && originalKey != null) {
          await audioBox.put(entry.id, entry);
          await audioBox.delete(originalKey);
        }
      }
    }
  }

  Future<void> _rewriteAudioEntriesToCloud(Box<AudioEntry> audioBox) async {
    final uid = _currentUserId;
    if (uid == null || uid.isEmpty || !SettingsService.cloudSyncEnabled) {
      return;
    }
    for (final entry in audioBox.values) {
      await syncAudioEntryToCloud(entry);
    }
  }

  Future<void> _retryQueuedKeyboardSessionSync(
    Box<KeyboardSessionEntry> keyboardBox,
  ) async {
    final uid = _currentUserId;
    if (uid == null || uid.isEmpty) {
      return;
    }
    if (!SettingsService.cloudSyncEnabled) {
      return;
    }
    for (final entry in keyboardBox.values) {
      if (_shouldRetry(entry.syncStatus, entry.nextRetryAt)) {
        final originalKey = entry.key;
        final originalId = entry.id;
        await syncKeyboardSessionToCloud(entry);
        if (entry.id != originalId && originalKey != null) {
          await keyboardBox.put(entry.id, entry);
          await keyboardBox.delete(originalKey);
        }
      }
    }
  }

  Future<void> _rewriteKeyboardSessionsToCloud(
    Box<KeyboardSessionEntry> keyboardBox,
  ) async {
    final uid = _currentUserId;
    if (uid == null || uid.isEmpty || !SettingsService.cloudSyncEnabled) {
      return;
    }
    for (final entry in keyboardBox.values) {
      await syncKeyboardSessionToCloud(entry);
    }
  }

  Future<void> _retryQueuedEvaluationFeedbackSync(
    Box<EvaluationFeedback> feedbackBox,
  ) async {
    final uid = _currentUserId;
    if (uid == null || uid.isEmpty) {
      return;
    }
    if (!SettingsService.cloudSyncEnabled) {
      return;
    }
    for (final feedback in feedbackBox.values) {
      if (_shouldRetry(feedback.syncStatus, feedback.nextRetryAt)) {
        final originalKey = feedback.key;
        final originalId = feedback.id;
        await syncEvaluationFeedbackToCloud(feedback);
        if (feedback.id != originalId && originalKey != null) {
          await feedbackBox.put(feedback.id, feedback);
          await feedbackBox.delete(originalKey);
        }
      }
    }
  }

  Future<void> _rewriteEvaluationFeedbackToCloud(
    Box<EvaluationFeedback> feedbackBox,
  ) async {
    final uid = _currentUserId;
    if (uid == null || uid.isEmpty || !SettingsService.cloudSyncEnabled) {
      return;
    }
    for (final feedback in feedbackBox.values) {
      await syncEvaluationFeedbackToCloud(feedback);
    }
  }

  List<JournalEntry> _dedupeJournalEntries(List<JournalEntry> entries) {
    final byKey = <String, JournalEntry>{};
    for (final entry in entries) {
      final existing = byKey[entry.dedupeKey];
      if (existing == null || entry.date.isAfter(existing.date)) {
        byKey[entry.dedupeKey] = entry;
      }
    }
    return byKey.values.toList();
  }

  List<AudioEntry> _dedupeAudioEntries(List<AudioEntry> entries) {
    final byKey = <String, AudioEntry>{};
    for (final entry in entries) {
      final existing = byKey[entry.dedupeKey];
      if (existing == null || entry.date.isAfter(existing.date)) {
        byKey[entry.dedupeKey] = entry;
      }
    }
    return byKey.values.toList();
  }

  List<KeyboardSessionEntry> _dedupeKeyboardSessions(
    List<KeyboardSessionEntry> entries,
  ) {
    final byKey = <String, KeyboardSessionEntry>{};
    for (final entry in entries) {
      final existing = byKey[entry.dedupeKey];
      if (existing == null || entry.endedAt.isAfter(existing.endedAt)) {
        byKey[entry.dedupeKey] = entry;
      }
    }
    return byKey.values.toList();
  }

  bool _shouldRetry(String status, DateTime? nextRetryAt) {
    if (!SyncStatus.canRetry(status)) {
      return false;
    }
    return nextRetryAt == null || !nextRetryAt.isAfter(DateTime.now());
  }

  void _markPending(dynamic entry) {
    entry.syncStatus = SyncStatus.pending;
    entry.lastSyncError = null;
  }

  void _markSynced(dynamic entry, {bool preserveVersion = false}) {
    entry.syncStatus = SyncStatus.synced;
    entry.syncAttempts = 0;
    entry.lastSyncError = null;
    if (!preserveVersion) entry.lastSyncedAt = DateTime.now();
    entry.nextRetryAt = null;
  }

  void _markFailed(dynamic entry, Object error) {
    final attempts = (entry.syncAttempts as int) + 1;
    final delaySeconds = _retryDelaySeconds(attempts);
    entry.syncStatus = error is CloudSyncConflict
        ? SyncStatus.conflict
        : SyncStatus.failed;
    entry.syncAttempts = attempts;
    entry.lastSyncError = error is CloudSyncConflict
        ? error.message
        : 'Cloud sync unavailable. Your local data is preserved.';
    entry.nextRetryAt = error is CloudSyncConflict
        ? null
        : DateTime.now().add(Duration(seconds: delaySeconds));
  }

  int _retryDelaySeconds(int attempts) {
    final delay = 30 * (1 << (attempts - 1).clamp(0, 6));
    return delay.clamp(30, 1800);
  }

  Future<void> _saveHiveObject(dynamic entry) async {
    if (entry is HiveObject && entry.isInBox) {
      await entry.save();
    }
  }
}

class CloudLoadResult {
  final String? issue;
  final int beforeJournalCount;
  final int afterJournalCount;
  final int journalLoaded;
  final int audioLoaded;
  final int feedbackLoaded;
  final int keyboardLoaded;

  const CloudLoadResult({
    this.issue,
    required this.beforeJournalCount,
    required this.afterJournalCount,
    required this.journalLoaded,
    required this.audioLoaded,
    required this.feedbackLoaded,
    required this.keyboardLoaded,
  });

  int get journalAdded => afterJournalCount - beforeJournalCount;
}
