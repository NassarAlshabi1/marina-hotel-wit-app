part of 'appwrite_cache_manager.dart';

/// Responsibility extracted from AppwriteCacheManager (class-metrics).
/// No `on` constraint because `mixin M on C` with `class C with M` is invalid in Dart;
/// required members are declared abstract here and provided by the class.
mixin AppwriteCacheManagerCoreActions {
  // ── Dependencies (abstract, provided by AppwriteCacheManager) ───────────
  LinkedHashMap<String, CacheEntry<dynamic>> get _cache;
  Map<String, Future<dynamic>> get _inFlightRequests;
  Timer? get _cleanupTimer;
  set _cleanupTimer(Timer? v);

  int get _generation;
  set _generation(int v);

  int get _hits;
  set _hits(int v);

  int get _misses;
  set _misses(int v);

  int get _currentSizeBytes;
  set _currentSizeBytes(int v);

  int get _maxSizeBytes;
  set _maxSizeBytes(int v);

  int get _maxEntries;
  set _maxEntries(int v);

  bool get _enabled;
  set _enabled(bool v);

  Duration get _defaultTTL;
  set _defaultTTL(Duration v);

  // ── Helpers ──────────────────────────────────────────────────────────────
  void _touch(String key, CacheEntry<dynamic> entry);

  void _removeEntry(String key);

  void _evictIfNeeded();

  // ── Public operations ────────────────────────────────────────────────────
  Future<T> getOrLoad<T>(
    String key,
    Future<T> Function() loader, {
    Duration? ttl,
    Source src = Source.local,
  });

  void set<T>(String key, T data, {Duration? ttl});

  bool has(String key);

  void remove(String key);

  void clear();

  int clearExpired();

  int clearByPattern(String pattern);

  int trimForBackground();

  void handleMemoryPressure();

  void startCleanup({Duration interval = const Duration(minutes: 30)});

  void stopCleanup();

  void resetStatistics();

  void dispose();
}
