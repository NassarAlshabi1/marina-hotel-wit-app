part of 'appwrite_network_helper.dart';

/// Responsibility extracted from AppwriteNetworkHelper (class-metrics).
/// No `on` constraint because `mixin M on C` with `class C with M` is invalid in Dart;
/// required members are declared abstract here and provided by the class.
mixin AppwriteNetworkHelperCoreActions {
  // ── Dependencies (abstract, provided by AppwriteNetworkHelper) ──────────
  AppwriteLogger get _logger;
  DateTime get _lastRequestTime;
  set _lastRequestTime(DateTime v);

  int get _consecutiveRateLimitHits;
  set _consecutiveRateLimitHits(int v);

  DateTime? get _circuitBreakerUntil;
  set _circuitBreakerUntil(DateTime? v);

  int get _circuitBreakerActivationCount;
  set _circuitBreakerActivationCount(int v);

  // ── Helpers ──────────────────────────────────────────────────────────────
  Future<void> _acquireRequestSlot();

  void _onRequestSuccess();

  void _onRateLimitHit();

  bool _isRetriableError(dynamic error);

  bool _isRateLimitError(dynamic error);

  bool _isCircuitBreakerActive(dynamic error);

  Duration _calculateBackoff(int attempt, {bool addJitter = true});

  Duration _getCircuitBreakerCooldown();

  // ── Public operations ────────────────────────────────────────────────────
  Future<T> withRetry<T>({
    required Future<T> Function() action,
    int? maxRetries,
    String? operationName,
    bool suppressErrorLog = false,
  });

  Future<T> withTimeout<T>({
    required Future<T> Function() action,
    Duration? timeout,
    String? operationName,
    bool suppressErrorLog = false,
  });

  Future<T> withRetryAndTimeout<T>({
    required Future<T> Function() action,
    int? maxRetries,
    Duration? timeout,
    String? operationName,
    bool suppressErrorLog = false,
  });

  // ── Test helpers ────────────────────────────────────────────────────────
  bool isRateLimitErrorForTest(dynamic error);

  bool isRetriableErrorForTest(dynamic error);

  bool isCircuitBreakerErrorForTest(dynamic error);

  int get consecutiveRateLimitHitsForTest;

  void simulateRateLimitHitForTest();

  void simulateSuccessForTest();

  void resetForTest();

  // ── Semaphore ───────────────────────────────────────────────────────────
  Future<void> acquire();

  void release();

  Future<T> synchronize<T>(Future<T> Function() action);
}
