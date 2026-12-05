import 'package:hive/hive.dart';

final _pendingMigrations = <String, Future<void>>{};

/// Only an explicitly account-owned source may be migrated automatically.
/// Ambiguous shared/test-user boxes require a separate, user-approved recovery.
Future<void> migrateOwnedLegacyBox<T>(
  Box<T> destination,
  String sourceName,
  T? Function(dynamic) convert,
) {
  if (!destination.name.contains('_secure_') ||
      destination.name.replaceFirst('_secure_', '_') != sourceName) {
    throw StateError('Legacy source does not belong to this account');
  }
  return _pendingMigrations.putIfAbsent(
    sourceName,
    () => _migrate(destination, sourceName, convert).whenComplete(() {
      _pendingMigrations.remove(sourceName);
    }),
  );
}

Future<void> _migrate<T>(
  Box<T> destination,
  String sourceName,
  T? Function(dynamic) convert,
) async {
  if (!await Hive.boxExists(sourceName)) return;
  final source = await Hive.openBox<dynamic>(sourceName);
  for (final key in source.keys.toList()) {
    final converted = convert(source.get(key));
    if (converted == null) {
      throw StateError('Legacy storage contains an unsupported record');
    }
    // Source keys need not be the record IDs; callers provide canonical IDs.
    final id = (converted as dynamic).id as String;
    if (!destination.containsKey(id)) await destination.put(id, converted);
  }
  await destination.flush();
  // Remove plaintext only after durable encrypted persistence. Future openings
  // cannot restore stale records or undo a later deletion.
  await source.deleteFromDisk();
}
