/// Minimal contract exposed by the sync manager to extracted sync engines.
///
/// Keeping this contract in the sync package prevents the engines from
/// depending on the concrete (and very large) AppwriteSyncManager class.
abstract interface class SyncManagerPort {
  Future<int> pushLocalChanges({
    bool retryProcessingImmediately = false,
  });

  Future<Map<String, int>> pushAllLocalData();

  Future<bool> pullRemoteChanges();

  Future<void> enqueueMergedForCloudPush({
    required String entity,
    required String localUuid,
    required Map<String, dynamic> mergedData,
    int? serverId,
  });

  Future<void> supersedeConflictingOutboxOps(
    String? entityName,
    String? localUuid,
  );
}
