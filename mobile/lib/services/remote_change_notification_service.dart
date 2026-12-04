// lib/services/remote_change_notification_service.dart
// Service for handling remote change notifications.

/// Service for handling remote change notifications.
class RemoteChangeNotificationService {
  RemoteChangeNotificationService._();
  static final RemoteChangeNotificationService instance =
      RemoteChangeNotificationService._();

  /// Called when a remote record is applied locally.
  Future<void> onRemoteRecordApplied({
    required String entity,
    required String localUuid,
    required String operation,
    Map<String, dynamic>? data,
  }) async {
    // In the original implementation, this would notify listeners
    // For now, do nothing
  }
}
