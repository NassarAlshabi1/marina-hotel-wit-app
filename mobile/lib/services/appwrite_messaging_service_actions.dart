part of 'appwrite_messaging_service.dart';

/// Responsibility extracted from AppwriteMessagingService (class-metrics).
/// No `on` constraint because `mixin M on C` with `class C with M` is invalid in Dart;
/// required members are declared abstract here and provided by the class.
mixin AppwriteMessagingServiceCoreActions {
  // ── Dependencies (abstract, provided by AppwriteMessagingService) ───────
  Account get _account;
  Client get _client;
  Databases get _databases;
  FlutterLocalNotificationsPlugin get _localNotifications;

  String? get _currentTargetId;
  set _currentTargetId(String? v);

  String? get _currentUserId;
  set _currentUserId(String? v);

  bool get _isInitialized;
  set _isInitialized(bool v);

  StreamSubscription<dynamic>? get _realtimeSubscription;
  set _realtimeSubscription(StreamSubscription<dynamic>? v);

  // ── Helpers ──────────────────────────────────────────────────────────────
  Future<String?> _getMyDeviceId();

  Future<void> _initLocalNotifications();

  void _subscribeToRealtime();

  void _handleIncomingMessage(Map<String, dynamic> payload);

  Future<void> _showLocalNotification(
    String title,
    String body,
    Map<String, dynamic> data,
  );

  Future<void> _triggerSync();

  // ── Public operations ────────────────────────────────────────────────────
  Future<void> initialize();

  Future<String?> registerDevice({String? userId});

  Future<void> subscribeToTopics(List<String> topicIds);

  Future<void> unsubscribeFromTopic(String topicId);

  void dispose();

  void reconfigure();
}
