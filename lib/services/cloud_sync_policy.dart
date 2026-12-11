class CloudSyncConflict implements Exception {
  final String message;
  const CloudSyncConflict(this.message);
  @override
  String toString() => message;
}

/// Transaction precondition shared by journal and audio writes. No clock-based
/// last-writer-wins: the observed cloud version must match the edit's baseline.
DateTime nextCloudVersion({
  required bool exists,
  required bool deleted,
  required DateTime? baseline,
  required DateTime? remote,
  DateTime? now,
}) {
  if (deleted) {
    throw const CloudSyncConflict(
      'Deleted on another device. Your local copy is preserved.',
    );
  }
  if ((exists && (baseline == null || remote == null || baseline != remote)) ||
      (!exists && baseline != null)) {
    throw const CloudSyncConflict(
      'Cloud data changed. Your local edit is preserved; review the conflict.',
    );
  }
  // Hive's DateTime adapter persists milliseconds, not microseconds. Versions
  // must survive a process restart exactly or the next edit falsely conflicts.
  final current = DateTime.fromMillisecondsSinceEpoch(
    (now ?? DateTime.now()).millisecondsSinceEpoch,
    isUtc: true,
  );
  return remote != null && !current.isAfter(remote)
      ? DateTime.fromMillisecondsSinceEpoch(
          remote.millisecondsSinceEpoch + 1,
          isUtc: true,
        )
      : current;
}
