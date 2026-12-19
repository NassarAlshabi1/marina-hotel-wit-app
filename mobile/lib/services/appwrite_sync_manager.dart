// ignore_for_file: unused_field, avoid_redundant_argument_values, no_leading_underscores_for_local_identifiers, unused_local_variable, directives_ordering

import 'dart:async';
import 'dart:convert';
import 'dart:developer' as developer;
import 'dart:io';

import 'package:appwrite/appwrite.dart';
import 'package:appwrite/models.dart' as models;
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:device_info_plus/device_info_plus.dart';
import 'package:drift/drift.dart' as drift;
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/sqlite3.dart' show SqliteException;

import '../utils/app_logger.dart';
import '../utils/debug_log.dart';
import '../utils/hotel_time_engine.dart';
import '../utils/id.dart';
import '../utils/json_isolate.dart';
import '../utils/status_utils.dart';
import '../utils/time.dart';
import '../utils/weak_device_optimizer.dart';
import 'adapters/adapter_registry.dart';
import 'adapters/id_resolver.dart';
import 'adapters/salary_withdrawals_adapter.dart';
import 'adapters/source.dart';
import 'appwrite_config.dart';
import 'appwrite_error_handler.dart';
import 'appwrite_logger.dart';
import 'appwrite_models.dart';
import 'appwrite_service.dart';
import 'appwrite_sync_utils.dart';
import 'booking_derived_fields_service.dart';
import 'hotel_day_key_fix_service.dart';
import 'crashlytics_service.dart';
import 'device_identity.dart';
import 'device_registration_guard.dart';
import 'device_secrets.dart';
import 'daos/ancestor_cache_dao.dart';
import 'daos/outbox_dao.dart';
import 'local_db.dart';
import '../repositories/bookings_repository.dart';
import '../repositories/rooms_repository.dart';
import 'salary_fix_helper.dart';
import 'secondary_appwrite_config.dart';
import 'sync_constants.dart';
import 'sync_guard.dart';
import 'sync_pull_scope.dart';
import 'sync_performance_optimizer.dart';
import 'remote_change_notification_service.dart'; // ✅ Wave 7
import 'sync/payload_mapper.dart';
import 'sync/outbox_pull_policy.dart';
import 'sync_core/outbox_tombstone_guard.dart';
import 'sync_core/pending_links_service.dart';
import 'sync_core/sync_checkpoint_store.dart';
import 'sync_core/sync_error_service.dart';
import 'sync_core/sync_metrics.dart';
import 'sync_core/sync_pull_service.dart';
import 'sync_core/tombstone_parents_repull.dart';
import 'sync_core/unified_pull_engine.dart';
import 'sync_enums.dart';
import 'sync_locks.dart';
import 'telegram/whatsapp_notification_service.dart';
import 'telegram/telegram_notification_service.dart';
import 'vector_clock_service.dart';

// SyncStatus is now defined in sync_enums.dart
export 'sync_enums.dart' show SyncStatus;

/// نتيجة المزامنة
class SyncResult {
  SyncResult({
    required this.status,
    required this.timestamp,
    required this.duration,
    this.recordsPushed = 0,
    this.recordsPulled = 0,
    this.conflicts = 0,
    this.errorMessage,
    this.failedCollections = const [],
  });
  final SyncStatus status;
  final int recordsPushed;
  final int recordsPulled;
  final int conflicts;
  final String? errorMessage;

  /// ✅ (2026-11-02) المجموعات التي فشل سحبها في آخر دورة (سحب جزئي).
  /// مؤشر كل مجموعة منها لم يتقدّم وستُعاد محاولتها في الدورة التالية —
  /// كان المستهلكون (زر السحب في لوحة التحكم مثلاً) يعرضون «نجاح» دون
  /// الالتفات لها، فيظن المستخدم أن bookings وصلت وهي لم تُسحب أصلاً.
  final List<String> failedCollections;
  final DateTime timestamp;
  final Duration duration;

  bool get isSuccess => status == SyncStatus.success;
  bool get hasConflicts => conflicts > 0;
  bool get hasPullFailures => failedCollections.isNotEmpty;
}

/// أخطاء الشبكة المتوقعة التي لا تمثل عطلاً في التطبيق.
///
/// تشمل انقطاع الإنترنت، فشل DNS، انتهاء المهلة، وإعادة ضبط الاتصال.
/// هذه الأخطاء يجب أن تبقي Outbox في حالته المعلقة وتُعاد محاولتها لاحقاً،
/// ولا ينبغي تسجيلها كـ Fatal في Crashlytics أو إرسال تنبيه إداري لكل جهاز.
Future<bool> _hasNetworkConnection() async {
  try {
    final results = await Connectivity().checkConnectivity();
    return results.any((result) => result != ConnectivityResult.none);
  } catch (_) {
    return false;
  }
}

bool _isTransientNetworkSyncError(Object error) {
  if (error is SocketException || error is TimeoutException) {
    return true;
  }

  final message = error.toString().toLowerCase();
  const networkMarkers = <String>[
    'no internet connection',
    'failed host lookup',
    'socketexception',
    'connection reset',
    'connection refused',
    'connection aborted',
    'network is unreachable',
    'network unreachable',
    'timed out',
    'timeout',
    'unable to resolve host',
    'dns',
  ];
  return networkMarkers.any(message.contains);
}

/// ✅ نتيجة فحص _isRemoteDataNewer (2026-06-28 P0-3)
/// قد تحتوي على بيانات مدمجة إذا تم حل التعارض المتزامن تلقائياً.
class _RemoteNewerResult {
  const _RemoteNewerResult({
    this.shouldApplyRemote = false,
    this.mergedData,
    this.pushedToRemote = false,
  });

  /// هل يجب تطبيق البيانات البعيدة؟
  final bool shouldApplyRemote;

  /// بيانات مدمجة (إذا تم حل التعارض عبر 3-way merge)
  /// إذا كانت غير null، يجب تطبيقها بدلاً من البيانات البعيدة
  final Map<String, dynamic>? mergedData;

  /// هل يجب رفع النتيجة المدمجة للسحابة؟
  final bool pushedToRemote;

  /// هل يوجد دمج تلقائي؟
  bool get hasMerge => mergedData != null;
}

/// نتيجة داخلية لمسار السحب تميّز بين اكتمال الدورة وبين وجود تغييرات.
/// `pullRemoteChanges()` يبقي معناه الحالي (هل سُحبت سجلات؟)، بينما يحتاج
/// مسار التثبيت الأول إلى معرفة أن كل المجموعات المطلوبة اكتملت حتى لو كانت
/// قاعدة Appwrite فارغة.
class _PullExecutionOutcome {
  const _PullExecutionOutcome({
    required this.completed,
    this.recordsPulled = 0,
    this.failedCollections = const [],
  });

  const _PullExecutionOutcome.skipped() : this(completed: false);

  final bool completed;
  final int recordsPulled;
  final List<String> failedCollections;

  bool get succeeded => completed && failedCollections.isEmpty;
}

/// ✅ Resumable Full Sync (2026-09-21): مدخل كتابة مجمّعة لليلة واحدة في
/// [_syncBookingNights] — يحمل الـ companion الجاهز + المعرف المحلي الموجود
/// (إن وُجد) + البيانات الخام للـ fallback الفردي عند فشل الدفعة.
class _NightUpsertEntry {
  const _NightUpsertEntry({
    required this.localUuid,
    required this.companion,
    required this.existingId,
    required this.remoteData,
  });

  final String localUuid;
  final BookingNightsCompanion companion;
  final int? existingId;
  final Map<String, dynamic> remoteData;
}

/// مدير المزامنة الثنائية
class AppwriteSyncManager {
  static const String lastSuccessfulPullPreferenceKey =
      'appwrite_last_successful_pull_time';
  static const Duration foregroundPullInterval = Duration(hours: 1);

  /// Reads the persisted completion time as epoch milliseconds.
  static int? readLastSuccessfulPullEpoch(SharedPreferences preferences) =>
      preferences.getInt(lastSuccessfulPullPreferenceKey);

  /// Persists a completed pull time as epoch milliseconds (not an attempt time).
  static Future<void> saveLastSuccessfulPullTime(
    SharedPreferences preferences,
    DateTime completedAt,
  ) async {
    await preferences.setInt(
      lastSuccessfulPullPreferenceKey,
      completedAt.millisecondsSinceEpoch,
    );
  }

  /// True when no fully successful pull is recorded, or the interval elapsed.
  /// A future timestamp (for example, after a device clock correction) is
  /// treated as due rather than suppressing pulls indefinitely.
  static bool isForegroundPullDue({
    required int? lastSuccessfulPullEpoch,
    required DateTime now,
  }) {
    if (lastSuccessfulPullEpoch == null) return true;
    final lastSuccessfulPull = DateTime.fromMillisecondsSinceEpoch(
      lastSuccessfulPullEpoch,
    );
    return lastSuccessfulPull.isAfter(now) ||
        now.difference(lastSuccessfulPull) >= foregroundPullInterval;
  }

  /// ✅ بوابة «السحب عند فتح التطبيق» (2026-12): عند فتح التطبيق بعد بقائه
  /// مغلقاً أكثر من ساعة يجب سحب تغييرات Appwrite تلقائياً، حتى لو كانت مهام
  /// الخلفية قد سجّلت سحباً ناجحاً حديثاً — الطلب صريح من صاحب التطبيق.
  /// مفتاح تخزين آخر وقت فتح للتطبيق (epoch milliseconds).
  static const String lastAppOpenPreferenceKey = 'appwrite_last_app_open_time';

  /// Reads the persisted last app-open time as epoch milliseconds.
  static int? readLastAppOpenEpoch(SharedPreferences preferences) =>
      preferences.getInt(lastAppOpenPreferenceKey);

  /// Persists an app-open time as epoch milliseconds.
  static Future<void> saveLastAppOpenTime(
    SharedPreferences preferences,
    DateTime openedAt,
  ) async {
    await preferences.setInt(
      lastAppOpenPreferenceKey,
      openedAt.millisecondsSinceEpoch,
    );
  }

  /// True when the previous app open is unknown, lies in the future (device
  /// clock moved behind), or is at least [foregroundPullInterval] old — i.e.
  /// the app has been closed for over an hour since the previous open.
  static bool isAppOpenPullDue({
    required int? lastAppOpenEpoch,
    required DateTime now,
  }) {
    if (lastAppOpenEpoch == null) return true;
    final lastAppOpen = DateTime.fromMillisecondsSinceEpoch(lastAppOpenEpoch);
    return lastAppOpen.isAfter(now) ||
        now.difference(lastAppOpen) >= foregroundPullInterval;
  }

  /// Combined foreground-pull decision: pull is due when the app itself was
  /// closed for over an hour since the previous open (fresh-open trigger),
  /// or when no fully successful pull happened within the last hour.
  static bool isForegroundPullRequired({
    required int? lastAppOpenEpoch,
    required int? lastSuccessfulPullEpoch,
    required DateTime now,
  }) {
    if (isAppOpenPullDue(lastAppOpenEpoch: lastAppOpenEpoch, now: now)) {
      return true;
    }
    return isForegroundPullDue(
      lastSuccessfulPullEpoch: lastSuccessfulPullEpoch,
      now: now,
    );
  }

  /// Additional local safeguards before a foreground pull; the pull engine
  /// repeats the Outbox and lock checks as the final source of truth.
  static bool canAttemptForegroundPull({
    required bool isOnline,
    required bool syncInProgress,
    required int undeliveredOutboxCount,
  }) =>
      isOnline &&
      !syncInProgress &&
      OutboxPullPolicy.canPull(undeliveredOutboxCount: undeliveredOutboxCount);

  factory AppwriteSyncManager({
    required AppwriteService appwriteService,
    required AppDatabase database,
  }) {
    _instance ??= AppwriteSyncManager._internal(
      appwriteService: appwriteService,
      database: database,
    );
    return _instance!;
  }

  AppwriteSyncManager._internal({
    required this.appwriteService,
    required this.database,
  }) : outboxDao = OutboxDao(database) {
    _adapterRegistry = AdapterRegistry.instance;
    _bookingsRepository = BookingsRepository(database);
    _roomsRepository = RoomsRepository(database);
    _ancestorCacheDao = AncestorCacheDao(database);
    _pullService = SyncPullService(
      appwriteService: appwriteService,
      database: database,
      outboxDao: outboxDao,
    );
    // ✅ Audit Fix (2026-08-06): حقن AncestorCacheDao + deviceId
    // إلى SyncPullService لتمكين conflict detection.
    _pullService!.setAncestorCacheDao(
      _ancestorCacheDao,
      deviceId: _currentDeviceId,
    );
    // ✅ Unified Pull (2026-08-31): تهيئة مخزن الـ checkpoints والمحرك الموحد.
    // ملاحظة: أُزيل حقن setCheckpointStore في SyncPullService — الحقل
    // هناك كان يُكتب ولا يُقرأ أبداً (unused_field)؛ المحرك الموحد
    // يحتفظ بالمخزن مباشرة عبر المعامل `checkpoints`.
    _checkpointStore = SyncCheckpointStore(database);
    _unifiedPull = UnifiedPullEngine(
      checkpoints: _checkpointStore,
      pullService: _pullService!,
    );
    // ✅ (وثيقة §4.1/§8.1 — PR-5) تهيئة خدمة الروابط المعلّقة.
    _pendingLinks = PendingLinksService(database);
  }
  static AppwriteSyncManager? _instance;

  /// الوصول المباشر للـ instance (يُستخدم من شاشات الإعدادات)
  static AppwriteSyncManager? get instance => _instance;

  /// عدد السجلات التي طبّقتها آخر دورة سحب مكتملة (0 = لا تغييرات).
  int get lastPullRecordsCount => _lastPullRecords;

  /// وقت اكتمال آخر دورة سحب (null = لم تكتمل دورة بعد في هذه الجلسة).
  DateTime? get lastPullAt => _lastPullAt;

  /// إعادة تهيئة المزامنة بعد تغيير إعدادات Secondary
  Future<void> reinitializeAfterConfigChange() async {
    try {
      // إعادة تحميل الإعدادات
      await _loadSettings();
      // إعادة تهيئة Secondary Appwrite
      await SecondaryAppwriteConfig.ensureInitialized();
      _logger.info('🔄 Reinitialized after config change', tag: 'SYNC');
    } catch (e) {
      _logger.warning(
        'Failed to reinitialize after config change: $e',
        tag: 'SYNC',
      );
    }
  }

  final AppwriteService appwriteService;
  final AppDatabase database;
  final OutboxDao outboxDao;
  // ✅ P0-4 (2026-06-28): DAO لتخزين الـ ancestor المُشترك لحل التعارضات ثلاثي الأطراف
  late final AncestorCacheDao _ancestorCacheDao;
  late final BookingsRepository _bookingsRepository;
  late final RoomsRepository _roomsRepository;
  late final AdapterRegistry _adapterRegistry;

  final _logger = AppwriteLogger();
  final _errorHandler = AppwriteErrorHandler();
  final _err = SyncErrorService(tag: 'SYNC');
  SyncPullService? _pullService;

  /// ✅ Unified Pull (2026-08-31): مخزن checkpoints لكل مجموعة
  /// (جدول SQLite مخصص `sync_checkpoints` عبر SQL خام) + المحرك الموحد
  /// الذي يجعل `sync()` و`pullRemoteChanges()` على مسار سحب واحد.
  late final SyncCheckpointStore _checkpointStore;
  late final UnifiedPullEngine _unifiedPull;

  /// ✅ (وثيقة §4.1/§5.2/§8.1 — PR-5) الروابط المعلّقة الدائمة: الـ payloads
  /// التي وصلت قبل أبيها (موظف/دورة) تُحفظ هنا وتُعاد محاولتها بعد وصوله
  /// — بلا حذف وبلا تقدم للمؤشر قبل الحفظ الدائم.
  late final PendingLinksService _pendingLinks;

  /// حارس ضد التداخل: إعادة محاولة pending links لا تُشغَّل داخل نفسها.
  bool _retryingPendingLinks = false;

  /// PayloadMapper — تم استخراجه من دوال _xxxToRemote لهذا الصنف
  final PayloadMapper _payloadMapper = const PayloadMapper();

  Timer? _syncTimer;
  Timer? _debouncePushTimer;
  Timer? _failedRetryTimer;
  Timer? _cleanupTimer;
  Timer? _stuckRecoveryTimer;
  Future<bool>? _foregroundPullInFlight;
  Future<void>? _initializationFuture;
  Future<void>? _initialSeedFuture;
  bool _isInitialized = false;
  double get _initialBatchSize =>
      (SyncPerformanceOptimizer.instance
                  .getCurrentPerformanceSettings()['batchSize']
              as num?)
          ?.toDouble() ??
      20;
  double _adaptiveBatchSize =
      20; // يُضبط في _pushAllEntities عبر _initialBatchSize
  StreamSubscription<void>? _outboxSubscription;
  Duration _debounceWindow = SyncConstants.outboxDebounceWindow;
  SyncStatus _currentStatus = SyncStatus.idle;
  DateTime? _lastSyncTime;

  // ✅ نتيجة آخر دورة سحب مكتملة — للعرض في شاشة الإعدادات (زر سحب الآن).
  int _lastPullRecords = 0;
  DateTime? _lastPullAt;
  String? _currentDeviceId;
  String? _deviceLocalUuid;
  int? _deviceVersion;
  int? _deviceCreatedAtEpoch;
  String? _fcmToken; // توكن FCM للإشعارات بين الأجهزة

  // ✅ إصلاح جوهري: تتبّع أقصى زمن خادم ($updatedAt) في كل دورة سحب.
  // يُحدَّث في _extractUpdatedAtSec لكل مستند يُعالَج، ثم يُستخدم في
  // _updateLastPullTs بدل Time.nowEpoch() — لضمان أن المؤشر يعتمد
  // على سلطة الخادم لا وقت الجهاز الساحب (الذي قد يكون منحرفاً).
  // يُعاد ضبطه عند بداية كل دورة سحب.
  int? _maxUpdatedAtInPull;

  final _syncController = StreamController<SyncStatus>.broadcast();
  Stream<SyncStatus> get syncStatusStream => _syncController.stream;

  /// تهيئة المزامنة
  Future<void> initialize() {
    if (_isInitialized) return Future<void>.value();
    return _initializationFuture ??= _initializeOnce();
  }

  Future<void> _initializeOnce() async {
    try {
      await appwriteService.initialize();
      await _loadSettings();

      // ✅ نطاق السحب: تحميل الجداول المعطّلة من الإعدادات قبل أي دورة سحب
      // (الفلترة نفسها داخل _buildPullTasks — يغطي كل مسارات السحب).
      await SyncPullScope.load();

      // ✅ إصلاح تسليم الآباء المحذوفين (2026-09-13): إعادة ضبط checkpoint
      // الموظفين مرة واحدة بعد الترقية — الدورة التالية تسحبهم شاملين
      // tombstones (الموظفون أصل FK للسحوبات القديمة بلا employeeUuid).
      // قبل بدء أي مزامنة تلقائية ليضمن الدورة القادمة جلبهم قبل السحوبات
      // (ترتيب المهام: employees أولاً).
      try {
        final repullPrefs = await SharedPreferences.getInstance();
        final repulled = await TombstoneParentsRepull.runIfNeeded(
          checkpoints: _checkpointStore,
          prefs: repullPrefs,
        );
        if (repulled) {
          _logger.info(
            '🔄 employees checkpoint reset once — next pull re-downloads '
            'employees including soft-deleted parents (FK parents of legacy '
            'salary withdrawals without employeeUuid)',
            tag: 'SYNC',
          );
        }
      } catch (e) {
        // لا يُفشل التهيئة — يُعاد المحاولة في التشغيل التالي (العلم لم يُكتب).
        _logger.warning(
          '⚠️ tombstone parents repull reset failed — will retry next init: $e',
          tag: 'SYNC',
        );
      }

      // Fix potential stuck states
      // ✅ إصلاح: عند بدء التطبيق لا يوجد أي رفع جارٍ، لذا نستعيد كل السجلات
      // العالقة في 'processing' فوراً (Duration.zero) بدل انتظار 5 دقائق.
      // هذا يعالج حالة إغلاق التطبيق أثناء رفع لم يكتمل: عند إعادة التشغيل
      // تعود السجلات إلى 'pending' مباشرةً وتظهر في عدّاد التغييرات المعلّقة.
      try {
        await outboxDao.cleanupStuckEntries(timeout: Duration.zero);
        await outboxDao.retryFailed();
      } catch (e) {
        _logger.warning(
          'Failed to cleanup outbox on init',
          error: e,
          tag: 'SYNC',
        );
      }

      _enableDebouncedPush();

      // ─── مؤقت إعادة محاولة العناصر الفاشلة كل 5 دقائق ───
      _startFailedRetryTimer();

      final prefs = await SharedPreferences.getInstance();
      final syncEnabled = prefs.getBool('appwrite_sync_enabled') ?? true;
      final autoSyncEnabled =
          prefs.getBool('appwrite_auto_sync_enabled') ?? true;
      if (syncEnabled && autoSyncEnabled) {
        startAutoSync(
          interval: Duration(
            minutes: prefs.getInt('appwrite_sync_interval_minutes') ?? 15,
          ),
        );
      }

      // رفع البيانات الحالية مرة واحدة (للبيانات التي أُنشئت قبل تفعيل Outbox).
      // نخزن الـFuture حتى ينتظرها السحب الأولي، ولا يتكرر إطلاقها مع initialize.
      _initialSeedFuture ??= _runInitialSeedIfNeeded();
      _isInitialized = true;

      _logger.info('Sync manager initialized', tag: 'SYNC');
    } catch (e, stackTrace) {
      _logger.error(
        'Failed to initialize sync manager',
        error: e,
        stackTrace: stackTrace,
        tag: 'SYNC',
      );
      await CrashlyticsService.instance.recordFatalSyncError(
        operation: 'sync_initialize',
        error: e,
        stackTrace: stackTrace,
      );
    } finally {
      _initializationFuture = null;
    }
  }

  /// رفع جميع البيانات المحلية مرة واحدة عند أول تشغيل بعد التفعيل
  Future<void> _runInitialSeedIfNeeded() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (!(prefs.getBool('appwrite_sync_enabled') ?? true)) {
        _logger.info(
          'Initial seed skipped — Appwrite sync is disabled',
          tag: 'SYNC',
        );
        return;
      }

      final done = prefs.getBool('appwrite_initial_seed_done') ?? false;
      if (done) return;

      // التحقق من وجود بيانات محلية تحتاج رفع
      final rooms = await database.select(database.rooms).get();
      if (rooms.isEmpty) {
        await prefs.setBool('appwrite_initial_seed_done', true);
        return;
      }

      // ✅ إصلاح حرج: انتظر حتى يتم تفريغ outbox أولاً
      // إذا كان outbox يحتوي على تغييرات (مثل تسجيل خروج نزيل)،
      // يجب رفعها أولاً عبر _pushAllEntities قبل الرفع الأولي
      // لأن pushAllLocalDataToAppwrite يقرأ البيانات من DB مباشرة
      // وقد يرفع بيانات قديمة (قبل تسجيل الخروج) فوق البيانات المحدثة
      final outboxCount = await outboxDao.count();
      if (outboxCount > 0) {
        _logger.info(
          '⏳ outbox يحتوي على $outboxCount عنصر — رفعها أولاً قبل الرفع الأولي',
          tag: 'SYNC',
        );
        await _pushAllEntities();
      }

      _logger.info('بدء الرفع الأولي للبيانات المحلية...', tag: 'SYNC');
      final stats = await pushAllLocalDataToAppwrite();
      _logger.info('اكتمل الرفع الأولي: $stats', tag: 'SYNC');

      await prefs.setBool('appwrite_initial_seed_done', true);
    } catch (e, stackTrace) {
      _logger.warning(
        'فشل الرفع الأولي (سيُعاد في المرة القادمة)',
        error: e,
        stackTrace: stackTrace,
        tag: 'SYNC',
      );
      await CrashlyticsService.instance.recordSyncError(
        operation: 'initial_seed',
        error: e.toString(),
        stackTrace: stackTrace,
      );
    }
  }

  /// تحميل الإعدادات
  Future<void> _loadSettings() async {
    final prefs = await SharedPreferences.getInstance();
    // قراءة الإعدادات المحفوظة (بدون تغييرها)
    _currentDeviceId = prefs.getString('appwrite_device_id');

    final lastSyncEpoch = prefs.getInt('appwrite_last_sync_time');
    _lastSyncTime = lastSyncEpoch != null
        ? DateTime.fromMillisecondsSinceEpoch(lastSyncEpoch)
        : null;

    _deviceLocalUuid = prefs.getString('appwrite_device_local_uuid');
    if (_deviceLocalUuid == null || _deviceLocalUuid!.trim().isEmpty) {
      _deviceLocalUuid = IdGen.uuid();
      await prefs.setString('appwrite_device_local_uuid', _deviceLocalUuid!);
    }
    AppwriteSyncManager.updateStaticDeviceId(
      AppwriteDeviceIdentity.fromIds(
        appwriteDeviceId: _currentDeviceId,
        localDeviceId: _deviceLocalUuid,
      ),
    );
    // ✅ propagate the real deviceId now that it is known
    _pullService?.setAncestorCacheDao(
      _ancestorCacheDao,
      deviceId: _currentDeviceId,
    );
    _deviceVersion = prefs.getInt('appwrite_device_version');
    _deviceCreatedAtEpoch = prefs.getInt('appwrite_device_created_at');
    _fcmToken = prefs.getString('fcm_token');
  }

  /// تعيين توكن FCM (يُستدعى من FcmService بعد الحصول على التوكن)
  Future<void> setFcmToken(String token) async {
    _fcmToken = token;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('fcm_token', token);

    // إذا كان الجهاز مسجلاً، نحدث التوكن على السيرفر
    if (_currentDeviceId != null) {
      try {
        await appwriteService.updateDocument(
          collectionId: AppwriteConfig.devicesCollectionId,
          documentId: _currentDeviceId!,
          data: {
            'fcmToken': token,
            'fcmTokenUpdatedAt': DateTime.now().millisecondsSinceEpoch ~/ 1000,
          },
        );
      } catch (e) {
        dwarn(() => 'Failed to update FCM token: $e');
      }
    }
  }

  /// حفظ الإعدادات
  Future<void> _saveSettings() async {
    final prefs = await SharedPreferences.getInstance();
    if (_currentDeviceId != null) {
      await prefs.setString('appwrite_device_id', _currentDeviceId!);
    }
    if (_lastSyncTime != null) {
      await prefs.setInt(
        'appwrite_last_sync_time',
        _lastSyncTime!.millisecondsSinceEpoch,
      );
    }
    if (_deviceLocalUuid != null) {
      await prefs.setString('appwrite_device_local_uuid', _deviceLocalUuid!);
    }
    if (_deviceVersion != null) {
      await prefs.setInt('appwrite_device_version', _deviceVersion!);
    }
    if (_deviceCreatedAtEpoch != null) {
      await prefs.setInt('appwrite_device_created_at', _deviceCreatedAtEpoch!);
    }
  }

  /// تسجيل الجهاز تلقائياً
  Future<String> registerDevice({
    String? deviceName,
    String? deviceModel,
    String? osVersion,
  }) async {
    if (DeviceRegistrationGuard.isDisabled) {
      // CI/اختبارات: لا كتابة في devices الإنتاجية.
      return _currentDeviceId ?? 'ci-device-registration-disabled';
    }
    try {
      String finalDeviceName = deviceName ?? 'Unknown Device';
      String finalDeviceModel = deviceModel ?? 'Unknown Model';
      String finalOsVersion = osVersion ?? 'Unknown OS';

      if (deviceName == null || deviceModel == null || osVersion == null) {
        final deviceInfo = DeviceInfoPlugin();

        if (Platform.isAndroid) {
          final androidInfo = await deviceInfo.androidInfo;
          finalDeviceName = androidInfo.model;
          finalDeviceModel = androidInfo.device;
          finalOsVersion = 'Android ${androidInfo.version.release}';
        } else if (Platform.isIOS) {
          final iosInfo = await deviceInfo.iosInfo;
          finalDeviceName = iosInfo.name;
          finalDeviceModel = iosInfo.model;
          finalOsVersion = '${iosInfo.systemName} ${iosInfo.systemVersion}';
        }
      }

      _logger.info('Registering device: $finalDeviceName', tag: 'SYNC');
      final deviceType = _resolveDeviceType();
      final nowIso = Time.nowIso();
      final nowEpoch = Time.nowEpoch();

      _deviceLocalUuid ??=
          'marina_${finalDeviceModel.replaceAll(RegExp('[^a-zA-Z0-9_-]'), '_')}_${IdGen.shortId()}';
      _deviceCreatedAtEpoch ??= nowEpoch;

      if (_currentDeviceId != null) {
        await SyncLocks.appwriteSyncLock.synchronized(() async {
          final existingDoc = await appwriteService.getDocument(
            collectionId: AppwriteConfig.devicesCollectionId,
            documentId: _currentDeviceId!,
          );
          final currentRemoteVersion = _asInt(existingDoc.data['version']);
          if (_deviceVersion == null ||
              _deviceVersion! <= currentRemoteVersion) {
            _deviceVersion = currentRemoteVersion + 1;
          }

          await appwriteService.updateDocument(
            collectionId: AppwriteConfig.devicesCollectionId,
            documentId: _currentDeviceId!,
            data: {
              'deviceName': finalDeviceName,
              'deviceModel': finalDeviceModel,
              'osVersion': finalOsVersion,
              'deviceType': deviceType,
              'status': DeviceStatus.active.value,
              'localUuid': _deviceLocalUuid,
              'lastSeen': nowIso,
              'lastActive': nowEpoch,
              'createdAt': _deviceCreatedAtEpoch,
              'createdAtEpoch': _deviceCreatedAtEpoch ?? nowEpoch,
              'updatedAt': nowEpoch,
              'lastModified': nowEpoch,
              'lastModifiedEpoch': nowEpoch,
              'syncTimestamp': nowEpoch,
              'version': _deviceVersion,
              'origin': 'mobile',
              'sync_origin': 'mobile',
              'vectorClock': '{}',
              // ✅ الحقول المطلوبة في Appwrite Cloud
              'deviceId': _deviceLocalUuid,
              'isActive': true,
              // إحياء قبر جهاز: تسجيل جهاز حيّ يمسح tombstone وإلا
              // بقي محذوفاً عند قارئي deletedAt رغم نشاطه.
              'deletedAt': null,
              'deletedAtIso': null,
              'deleted_at': null,
              // FCM token
              if (_fcmToken != null) 'fcmToken': _fcmToken,
            },
          );
        });

        await _saveSettings();
        _logger.info('Device updated: $_currentDeviceId', tag: 'SYNC');
        return _currentDeviceId!;
      } else {
        _deviceVersion = 1;
        _deviceCreatedAtEpoch = nowEpoch;

        final device = await appwriteService.createDevice({
          'deviceName': finalDeviceName,
          'deviceModel': finalDeviceModel,
          'osVersion': finalOsVersion,
          'deviceType': deviceType,
          'status': DeviceStatus.active.value,
          'localUuid': _deviceLocalUuid,
          'lastSeen': nowIso,
          'lastActive': nowEpoch,
          'createdAt': _deviceCreatedAtEpoch,
          'createdAtEpoch': _deviceCreatedAtEpoch ?? nowEpoch,
          'updatedAt': nowEpoch,
          'lastModified': nowEpoch,
          'lastModifiedEpoch': nowEpoch,
          'syncTimestamp': nowEpoch,
          'version': _deviceVersion,
          'origin': 'mobile',
          'sync_origin': 'mobile',
          'vectorClock': '{}',
          // ✅ الحقول المطلوبة في Appwrite Cloud
          'deviceId': _deviceLocalUuid,
          'isActive': true,
          // FCM token
          if (_fcmToken != null) 'fcmToken': _fcmToken,
        });

        _currentDeviceId = device.$id;
        AppwriteSyncManager.updateStaticDeviceId(_currentDeviceId);
        await _saveSettings();

        _logger.info('Device registered: $_currentDeviceId', tag: 'SYNC');
        return _currentDeviceId!;
      }
    } catch (e, stackTrace) {
      _logger.error(
        'Failed to register device',
        error: e,
        stackTrace: stackTrace,
        tag: 'SYNC',
      );
      rethrow;
    }
  }

  /// بدء المزامنة التلقائية
  void startAutoSync({
    Duration interval = SyncConstants.defaultAutoSyncInterval,
  }) {
    _syncTimer?.cancel();
    _syncTimer = Timer.periodic(interval, (timer) async {
      final token = SyncGuard.tryAcquire(label: 'appwrite_sync');
      if (token == null) {
        _logger.info(
          'Auto sync skipped — another sync active (${SyncGuard.activeLabel})',
          tag: 'SYNC',
        );
        return;
      }
      try {
        // فحص محلي سريع فقط؛ لا نبدأ دورة Appwrite عند offline.
        if (!await _hasNetworkConnection()) {
          _logger.debug(
            'Auto sync skipped — no network connection',
            tag: 'SYNC',
          );
          return;
        }

        final prefs = await SharedPreferences.getInstance();
        final syncEnabled = prefs.getBool('appwrite_sync_enabled') ?? true;
        final autoSyncEnabled =
            prefs.getBool('appwrite_auto_sync_enabled') ?? true;
        if (!syncEnabled || !autoSyncEnabled) {
          stopAutoSync();
          return;
        }

        final wifiOnly = prefs.getBool('appwrite_wifi_only_sync') ?? false;
        if (wifiOnly) {
          final connectivity = await Connectivity().checkConnectivity();
          if (!connectivity.contains(ConnectivityResult.wifi)) {
            _logger.info(
              'Auto sync skipped — WiFi-only mode is active',
              tag: 'SYNC',
            );
            return;
          }
        }

        final pendingCount = await outboxDao.countUndeliveredToPrimary();
        if (pendingCount > 0) {
          _logger.info(
            'Auto sync: skipping pull — $pendingCount undelivered outbox entries',
            tag: 'SYNC',
          );
          await sync(push: true, pull: false);
        } else {
          await sync();
        }
      } catch (e, st) {
        _logger.error(
          '❌ Auto sync Timer: استثناء غير متوقع',
          error: e,
          stackTrace: st,
          tag: 'SYNC',
        );
      } finally {
        SyncGuard.release(token);
      }
    });
    _logger.info(
      'Auto sync started (interval: ${interval.inMinutes} min)',
      tag: 'SYNC',
    );
  }

  /// إيقاف المزامنة التلقائية
  void stopAutoSync() {
    _syncTimer?.cancel();
    _syncTimer = null;
    _logger.info('Auto sync stopped', tag: 'SYNC');
  }

  /// مؤقت إعادة محاولة العناصر الفاشلة — كل 5 دقائق يفحص ويعيد المحاولة
  void _startFailedRetryTimer() {
    _failedRetryTimer?.cancel();
    _failedRetryTimer = Timer.periodic(const Duration(minutes: 5), (_) async {
      try {
        if (!await _hasNetworkConnection()) {
          _logger.debug(
            'Failed outbox retry skipped — no network connection',
            tag: 'SYNC',
          );
          return;
        }

        final failedCount = await outboxDao.count();
        if (failedCount == 0) return;

        // إعادة تعيين العناصر الفاشلة إلى pending مع backoff
        final resetCount = await outboxDao.retryFailedWithBackoff();
        if (resetCount == 0) return;

        dlog(
          () => '🔄 إعادة محاولة العناصر الفاشلة في outbox (عدد: $resetCount)',
        );

        // محاولة رفعها فوراً
        final result = await sync(pull: false);
        if (result.status == SyncStatus.success) {
          dlog('✅ نجحت إعادة محاولة رفع العناصر الفاشلة');
        }
      } catch (e) {
        dwarn(() => 'فشلت إعادة محاولة العناصر الفاشلة: $e');
      }
    });
    dlog('🔄 تم تشغيل مؤقت إعادة محاولة العناصر الفاشلة (كل 5 دقائق)');

    // ✅ إصلاح حرج (audit agent-6): استعادة stuck 'processing' entries بشكل دوري
    // المشكلة: cleanupStuckEntries كان يُستدعى فقط عند initialize() (مرة واحدة عند بدء التطبيق)
    // بعدها، أي entry يعلق في 'processing' (بسبب crash أو timeout) يبقى غير مرئي
    // لـ takeBatch (الذي يجلب فقط 'pending') → فقدان صامت للبيانات حتى إعادة
    // تشغيل التطبيق بعد >5 دقائق.
    // الحل: تشغيل cleanupStuckEntries كل دقيقة بعتبة 60 ثانية (أقصر من الـ 5 دقائق
    // السابقة) لاستعادة العناصر العالقة بسرعة.
    _stuckRecoveryTimer?.cancel();
    _stuckRecoveryTimer = Timer.periodic(const Duration(minutes: 1), (_) async {
      try {
        final recovered = await outboxDao.cleanupStuckEntries(
          timeout: const Duration(seconds: 60),
        );
        if (recovered > 0) {
          _logger.info(
            '🔧 تم استعادة $recovered عنصر عالق في outbox من "processing" إلى "pending"',
            tag: 'SYNC',
          );
        }
      } catch (e) {
        _logger.warning('⚠️ فشل استعادة العناصر العالقة: $e', tag: 'SYNC');
      }
    });
    dlog('🔧 تم تشغيل مؤقت استعادة العناصر العالقة (كل دقيقة)');

    // ✅ تنظيف outbox تلقائي كل 24 ساعة
    _cleanupTimer?.cancel();
    _cleanupTimer = Timer.periodic(const Duration(hours: 24), (_) async {
      try {
        await outboxDao.cleanupCompleted();
        await outboxDao.cleanupOrphanedEntries();
      } catch (e) {
        _logger.warning('⚠️ فشل تنظيف outbox الدوري: $e', tag: 'SYNC');
      }
    });
  }

  /// تمكين الدفع المؤجل بعد تغييرات outbox
  void _enableDebouncedPush({Duration? window}) {
    if (window != null) {
      _debounceWindow = window;
    }
    _outboxSubscription?.cancel();
    _outboxSubscription = database
        .select(database.outbox)
        .watch()
        .listen(
          (_) {
            _debouncePushTimer?.cancel();
            _debouncePushTimer = Timer(_debounceWindow, () async {
              if (!await _hasNetworkConnection()) {
                _logger.debug(
                  'Debounced push skipped — no network connection',
                  tag: 'SYNC',
                );
                return;
              }

              _logger.debug('Debounced push triggered', tag: 'SYNC');
              try {
                final result = await sync(pull: false);
                if (result.status != SyncStatus.success) {
                  _logger.warning(
                    'Debounced push sync failed: ${result.errorMessage ?? ''}',
                    tag: 'SYNC',
                  );
                }
              } catch (e, stackTrace) {
                _logger.error(
                  'Debounced push failed',
                  error: e,
                  stackTrace: stackTrace,
                  tag: 'SYNC',
                );
              }
            });
          },
          onError: (Object e, StackTrace stackTrace) {
            _logger.error(
              'Outbox watch stream failed',
              error: e,
              stackTrace: stackTrace,
              tag: 'SYNC',
            );
          },
        );
    _logger.info(
      'Debounced push enabled (window: ${_debounceWindow.inSeconds}s)',
      tag: 'SYNC',
    );
  }

  /// تنظيف الموارد
  void dispose() {
    _syncTimer?.cancel();
    _syncTimer = null;
    _debouncePushTimer?.cancel();
    _debouncePushTimer = null;
    _failedRetryTimer?.cancel();
    _failedRetryTimer = null;
    _cleanupTimer?.cancel();
    _cleanupTimer = null;
    _stuckRecoveryTimer?.cancel();
    _stuckRecoveryTimer = null;
    _outboxSubscription?.cancel();
    _outboxSubscription = null;
    stopAutoSync();
    unawaited(_syncController.close());
  }

  /// دورة المزامنة الكاملة مع Appwrite:
  /// - تتحقق من الاتصال بالشبكة
  /// - تنشئ سجل في sync_logs (start)
  /// - Push: تفرّغ outbox إلى Appwrite
  /// - Pull: تسحب collections (rooms → bookings → employees → expenses → payments → debts)
  /// - تحدّث sync_logs (completed/failed) وتخزّن آخر وقت مزامنة محلياً
  ///
  /// الدالة لا ترمي عادةً استثناءات، وتعيد SyncResult مع status/errorMessage.
  Future<SyncResult> sync({
    bool push = true,
    bool pull = true,
    bool retryProcessingImmediately = false,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    if (!(prefs.getBool('appwrite_sync_enabled') ?? true)) {
      _logger.info(
        'Sync skipped — Appwrite sync is disabled in settings',
        tag: 'SYNC',
      );
      return SyncResult(
        status: SyncStatus.idle,
        timestamp: DateTime.now(),
        duration: Duration.zero,
      );
    }

    // سياسة Offline-first: لا نسمح بالسحب فوق تغييرات محلية لم تصل
    // بعد إلى Appwrite. عند sync كامل نتابع بالرفع فقط؛ وعند طلب pull
    // صريح نرفضه ونبقي Outbox هو مصدر الحقيقة إلى أن يفرغ.
    if (pull) {
      final pendingLocalChanges = await outboxDao.countUndeliveredToPrimary();
      if (!OutboxPullPolicy.canPull(
        undeliveredOutboxCount: pendingLocalChanges,
      )) {
        final message = OutboxPullPolicy.blockedMessage(
          undeliveredOutboxCount: pendingLocalChanges,
        );
        _logger.info(
          'Pull blocked — $pendingLocalChanges undelivered local Outbox entries',
          tag: 'SYNC',
        );
        if (push) {
          pull = false;
        } else {
          return SyncResult(
            status: SyncStatus.idle,
            errorMessage: message,
            timestamp: DateTime.now(),
            duration: Duration.zero,
          );
        }
      }
    }

    if (_currentStatus == SyncStatus.syncing) {
      _logger.warning('Sync already in progress', tag: 'SYNC');
      return SyncResult(
        status: SyncStatus.failed,
        errorMessage: 'Sync already in progress',
        timestamp: DateTime.now(),
        duration: Duration.zero,
      );
    }

    try {
      return await SyncLocks.appwriteSyncLock.synchronized(() async {
        _currentStatus = SyncStatus.syncing;
        _syncController.add(_currentStatus);

        final startTime = DateTime.now();

        final metrics = SyncMetrics.instance;
        metrics.startSync();

        final phaseMs = <String, int>{};
        int recordsPushed = 0;
        int recordsPulled = 0;
        // ✅ (2026-11-02): مرفوعة للنطاق الخارجي كي تصل إلى SyncResult النهائي
        // (كانت تُعلن داخل كتلة pull فلا يراها المستهلكون — زر السحب يعرض
        // «نجاح» رغم فشل مجموعات مثل bookings).
        final failedCollections = <String>[];
        // ✅ FIX (2026-12-03): كان const 0 — يُخفي any تعارضات فعلياً.
        // الآن mutable؛ يُحدَّث عند اكتشاف تعارض في pull/push (see below).
        int conflicts = 0;
        String? errorMessage;
        SyncStatus finalStatus = SyncStatus.success;
        late String syncLogId;
        late String syncLogLocalUuid;

        // ✅ إصلاح جوهري: إعادة ضبط متتبّع أقصى $updatedAt في بداية دورة السحب.
        // سيُحدَّث في _extractUpdatedAtSec لكل مستند يُعالَج، ثم يُستخدم في
        // _updateLastPullTs بدل Time.nowEpoch().
        _maxUpdatedAtInPull = null;
        int syncLogVersion = 1;
        bool hasSyncLog = false;
        int? syncLogCreatedEpoch;

        try {
          _logger.info('Starting sync...', tag: 'SYNC');

          // التحقق من الاتصال
          final connectivity = await Connectivity().checkConnectivity();
          if (connectivity.contains(ConnectivityResult.none)) {
            throw Exception('No internet connection');
          }

          // ✅ تسجيل الجهاز تلقائياً إذا لم يكن مسجلاً بعد
          if (_currentDeviceId == null) {
            try {
              await registerDevice();
            } catch (e) {
              _logger.warning(
                'تسجيل الجهاز فشل، سنستخدم معرف محلي: $e',
                tag: 'SYNC',
              );
            }
          }

          // ✅ استخدام معرف محلي كـ fallback إذا فشل تسجيل الجهاز
          String effectiveDeviceId;
          if (_currentDeviceId != null) {
            effectiveDeviceId = _currentDeviceId!;
          } else {
            final localId = await _getLocalDeviceId();
            effectiveDeviceId = localId ?? 'unknown';
          }

          // إنشاء سجل مزامنة
          syncLogLocalUuid = IdGen.uuid();
          syncLogCreatedEpoch = Time.nowEpoch();

          // ✅ FIX (Crashlytics fatal "Connection reset by peer"):
          // createSyncLog كان يرمي AppwriteException عند فشل الشبكة (مثل
          // SocketException: Connection reset by peer) ويُسجّل كـ Fatal في
          // Crashlytics. هذا غير مبرّر — سجل sync_logs ليس حرجاً لاستمرار
          // المزامنة. الآن نلتقط الخطأ ونستمر بدون سجل سحابي (سيُكتب في
          // المزامنة التالية).
          String? localSyncLogId;
          try {
            final syncLog = await appwriteService.createSyncLog({
              'deviceId': effectiveDeviceId,
              'operation': push && pull
                  ? 'full'
                  : push
                  ? 'push'
                  : pull
                  ? 'pull'
                  : 'noop',
              'collection': push && pull
                  ? 'all'
                  : push
                  ? 'bookings'
                  : pull
                  ? 'all'
                  : 'none',
              'syncType': push && pull
                  ? 'full'
                  : push
                  ? 'push'
                  : pull
                  ? 'pull'
                  : 'noop',
              'startTime': syncLogCreatedEpoch,
              'status': SyncLogStatus.inProgress.value,
              'action': 'sync_start',
              'details': '{"recordsPushed":0,"recordsPulled":0,"conflicts":0}',
              'timestamp': syncLogCreatedEpoch,
              'timestampIso': startTime.toIso8601String(),
              'localUuid': syncLogLocalUuid,
              'createdAt': syncLogCreatedEpoch,
              'createdAtEpoch': syncLogCreatedEpoch,
              'updatedAt': syncLogCreatedEpoch,
              'lastModified': syncLogCreatedEpoch,
              'lastModifiedEpoch': syncLogCreatedEpoch,
              'syncTimestamp': syncLogCreatedEpoch,
              'version': syncLogVersion,
              'origin': 'mobile',
              'sync_origin': 'mobile',
              'vectorClock': '{}',
            });
            localSyncLogId = syncLog.$id;
          } catch (logCreateError, logCreateStack) {
            // ✅ سجل sync_logs فشل — لا نوقف المزامنة
            _logger.warning(
              '⚠️ فشل كتابة سجل sync_logs في البداية — استمرار المزامنة بدون سجل سحابي',
              error: logCreateError,
              stackTrace: logCreateStack,
              tag: 'SYNC',
            );
          }
          syncLogId = localSyncLogId ?? 'local_$syncLogLocalUuid';
          hasSyncLog = localSyncLogId != null;

          if (push) {
            recordsPushed += await _timePhase(
              'pushAllEntities',
              () => _pushAllEntities(
                retryProcessingImmediately: retryProcessingImmediately,
              ),
              phaseMs,
            );

            // إعدادات التطبيق محلية حالياً؛ لا نسمح لها بحجب أو تلويث دورة Outbox.
            if (SyncConstants.appSettingsSyncEnabled) {
              try {
                recordsPushed += await _timePhase('pushAppSettings', () async {
                  final pushed = await _pushAppSettingsToCloud();
                  if (pushed) {
                    _logger.debug('App settings pushed to cloud', tag: 'SYNC');
                    return 1;
                  }
                  return 0;
                }, phaseMs);
              } catch (e, st) {
                _logger.error(
                  '❌ فشل رفع app_settings',
                  error: e,
                  stackTrace: st,
                  tag: 'SYNC',
                );
              }
            } else {
              _logger.debug(
                'تخطي رفع app_settings — المزامنة معطلة',
                tag: 'SYNC',
              );
            }
          }

          if (pull) {
            // ✅ إصلاح حرج: لا نعطل PRAGMA foreign_keys أثناء السحب
            // تعطيلها كان يسمح بإدخال سجلات أبناء بدون آباء (مدفوعات بدون حجوزات)
            // مما يسبب انتهاكات FK بعد إعادة التفعيل ويجعل نمط التأجيل/إعادة المحاولة بلا فائدة
            // ترتيب السحب (غرف → حجوزات → مدفوعات) يضمن وجود الآباء قبل الأبناء
            // ونمط التأجيل في _syncPayments/_syncDebts يعالج الحالات الاستثنائية
            try {
              _logger.info('📥 سحب التغييرات من Appwrite...', tag: 'SYNC');

              // ✅ إصلاح جوهري: إعادة ضبط متتبّع أقصى $updatedAt في بداية دورة السحب.
              _maxUpdatedAtInPull = null;

              // ✅ Unified Pull Engine (2026-08-31): مسار سحب واحد — أول تثبيت =
              // Full pull لكل مجموعة، وبعدها Delta فقط على مستوى كل مجموعة مستقلة
              // (checkpoint خاص في جدول sync_checkpoints). لا نعطل PRAGMA
              // foreign_keys — ترتيب السحب يضمن وجود الآباء قبل الأبناء.
              final pullResult = await _unifiedPull.run(
                _buildPullTasks(),
                onTaskDone: (name, elapsedMs, success) {
                  phaseMs[name] = elapsedMs;
                },
                onTaskError: (name, error, stackTrace) async {
                  _logger.error(
                    '❌ فشل سحب $name',
                    error: error,
                    stackTrace: stackTrace,
                    tag: 'SYNC',
                  );
                  if (name == 'rooms' || name == 'employees') {
                    await CrashlyticsService.instance.recordSyncError(
                      operation: 'pull_$name',
                      error: error.toString(),
                      stackTrace: stackTrace,
                      context: {'phase': 'sync'},
                    );
                  } else if (name == 'bookings') {
                    await CrashlyticsService.instance.recordSyncError(
                      operation: 'pull_bookings',
                      error: error.toString(),
                      stackTrace: stackTrace,
                      severity: CrashlyticsSeverity.fatal,
                      context: {'phase': 'sync'},
                    );
                  }
                },
              );
              recordsPulled += pullResult.recordsPulled;
              failedCollections.addAll(pullResult.failedCollections);

              // Remote upserts may introduce legacy/missing computed keys. Repair
              // only after the complete pull succeeds, so OCC/pull has finished;
              // corrected keys then enter Outbox and win the next push.
              if (pullResult.failedCollections.isEmpty) {
                try {
                  await HotelDayKeyFixService.instance.runIfNeeded(database);
                } catch (e) {
                  _logger.warning(
                    'hotelDayKey repair after pull failed: $e',
                    tag: 'SYNC',
                  );
                }
              }
              // تحديث lastPullTs فقط إذا نجحت كل الكولكشنات (توافق خلفي —
              // المؤشرات الفعلية أصبحت لكل مجموعة في sync_checkpoints).
              if (failedCollections.isEmpty) {
                final newPullTs = _maxUpdatedAtInPull ?? Time.nowEpoch();
                await _updateLastPullTs(newPullTs);
                await _pullService?.markFullSyncComplete();
              } else {
                _logger.warning(
                  '⚠️ ${failedCollections.length} collections فشل سحبها: ${failedCollections.join(", ")} — لن يتم تحديث lastPullTs ولا full_sync_complete',
                  tag: 'SYNC',
                );
              }

              // ✅ تنظيف احتياطي بعد السحب للسجلات المكتملة فقط.
              // لا نحذف pending/failed لمجرد وجود UUID مطابق في السحابة؛
              // إقرار رفع الحمولة المحلية هو شرط حذفها من Outbox.
              try {
                final removed = await _cleanupOutboxAfterPull();
                if (removed > 0) {
                  _logger.info(
                    '🧹 تم حذف $removed عنصر outbox مطابق للبيانات المسحوبة',
                    tag: 'SYNC',
                  );
                }
              } catch (e) {
                _logger.warning(
                  '⚠️ فشل تنظيف outbox بعد السحب: $e',
                  tag: 'SYNC',
                );
              }

              // ✅ تنظيف outbox للكيانات المحذوفة (soft/hard delete)
              try {
                final deletedRemoved = await _cleanupOutboxForDeletedEntities();
                if (deletedRemoved > 0) {
                  _logger.info(
                    '🧹 تم حذف $deletedRemoved عنصر outbox لكيانات محذوفة',
                    tag: 'SYNC',
                  );
                }
              } catch (e) {
                _logger.warning(
                  '⚠️ فشل تنظيف outbox للكيانات المحذوفة: $e',
                  tag: 'SYNC',
                );
              }

              // إعادة حساب كاش الحجوزات النشطة (مدفوع/متبقٍ/ليالٍ) بعد
              // السحب: دفعات/ليالٍ وصلت من جهاز آخر لا تحدّث
              // total_paid_cached المحلي وحدها، فكانت الشاشات تعرض
              // أرقاماً قديمة حتى تعديل محلي. بلا outbox — اشتقاق محلي
              // يتقارب على كل جهاز من نفس الصفوف.
              try {
                await BookingDerivedFieldsService(
                  database,
                ).refreshAllActiveBookings(
                  enqueueOutbox: false,
                  promoteProvisional: false,
                );
              } catch (e) {
                _logger.warning(
                  '⚠️ فشل إعادة حساب كاش الحجوزات النشطة: $e',
                  tag: 'SYNC',
                );
              }

              // ✅ إعادة حساب حالة إشغال الغرف بناءً على الحجوزات النشطة
              // هذا يضمن أن الغرف التي تم تسجيل خروج نزلائها تظهر كـ "شاغرة"
              // والغرف التي بها حجوزات نشطة تظهر كـ "محجوزة" - بغض النظر عن
              // حالة الغرفة المخزنة على Appwrite (التي قد تكون قديمة/غير محدثة)
              try {
                await _roomsRepository.refreshAllRoomOccupancy(
                  originIsServer: true,
                );
                _logger.info(
                  '🔄 تم إعادة حساب حالة إشغال الغرف بعد المزامنة',
                  tag: 'SYNC',
                );
              } catch (e, st) {
                _logger.warning(
                  '⚠️ فشل إعادة حساب حالة إشغال الغرف: $e',
                  tag: 'SYNC',
                );
                await CrashlyticsService.instance.recordSyncError(
                  operation: 'refresh_room_occupancy',
                  error: e.toString(),
                  stackTrace: st,
                  context: {'phase': 'post_sync'},
                );
              }
            } finally {
              // ✅ تحقق معزز من سلامة البيانات والمفاتيح الأجنبية بعد المزامنة
              await _performPostSyncIntegrityCheck();

              // ✅ إصلاح لمرة واحدة: استعادة روابط مصروفات الرواتب اليتيمة.
              // يعمل تلقائياً بعد اكتمال السحب الأول (عندما تكون الموظفون
              // والسحبيات متاحة محلياً). يستخدم SharedPreferences flag لضمان
              // عدم التكرار. غير محجوب — أخطاؤه لا توقف المزامنة.
              // راجع SalaryFixHelper للتفاصيل.
              try {
                final helper = SalaryFixHelper(database);
                await helper.runOnceAfterFirstPull();
              } catch (e, st) {
                _logger.warning(
                  '⚠️ Salary fix helper failed — will retry on next sync.',
                  error: e,
                  stackTrace: st,
                  tag: 'SALARY_FIX',
                );
              }
            }
          }

          // تحديث سجل المزامنة
          final endTime = DateTime.now();
          final endEpoch = Time.nowEpoch();
          syncLogVersion += 1;

          if (hasSyncLog) {
            // سجل التشخيص السحابي غير حرج؛ فشل تحديثه لا يعني فشل المزامنة
            // التي انتهت فعلياً، ولا يجب أن يحوّل انقطاع DNS إلى Fatal.
            try {
              await appwriteService.updateDocument(
                collectionId: AppwriteConfig.syncLogsCollectionId,
                documentId: syncLogId,
                data: {
                  'endTime': endEpoch,
                  'status': SyncLogStatus.completed.value,
                  'action': 'sync_complete',
                  'details':
                      '{"recordsPushed":$recordsPushed,"recordsPulled":$recordsPulled,"conflicts":$conflicts}',
                  'updatedAt': endEpoch,
                  'lastModified': endEpoch,
                  'timestamp': endEpoch,
                  'version': syncLogVersion,
                  'localUuid': syncLogLocalUuid,
                  'origin': 'mobile',
                },
              );
            } catch (logError, logStackTrace) {
              _logger.warning(
                'تعذر تحديث sync_logs بعد نجاح المزامنة؛ تم تجاهل الخطأ غير الحرج',
                error: logError,
                stackTrace: logStackTrace,
                tag: 'SYNC',
              );
            }
          }

          _lastSyncTime = endTime;
          await _saveSettings();

          // ✅ Wave 7 (2026-08-12): Flush pending remote change notifications.
          // After all sync phases complete, show a single local notification
          // if any records from other devices were applied.
          //
          // ✅ Wave 7 tighten: This is called EVEN when failedCollections.isNotEmpty.
          // Reason: failedCollections means some collections threw exceptions
          // (e.g., network error on listBookings). But the collections that
          // DID succeed had their records applied and hooks called.
          // We should still notify about the records that were successfully
          // applied — the user deserves to know that data changed, even if
          // some collections failed.
          //
          // The only case where we DON'T flush is when sync() throws an
          // exception (caught by the outer catch block at line 1625), which
          // calls clearPending() to prevent misleading notifications from a
          // partially-failed sync cycle.
          if (pull && recordsPulled > 0) {
            try {
              await RemoteChangeNotificationService.instance
                  .flushPendingNotifications();
            } catch (e) {
              _logger.warning(
                '⚠️ Failed to flush remote change notifications: $e',
                tag: 'SYNC',
              );
            }
          }

          // ✅ إصلاح لمرة واحدة بعد اكتمال السحب: استعادة روابط مصروفات الرواتب
          // اليتيمة عبر salary_withdrawals. يعمل مرة واحدة فقط (SharedPreferences
          // flag) ويُنتظر حتى يكتمل سحب الموظفين. التحديثات تُضاف للـ outbox
          // وتُرفع تلقائياً في المزامنة التالية. راجع SalaryFixHelper.
          if (pull) {
            try {
              final helper = SalaryFixHelper(database);
              await helper.runOnceAfterFirstPull();
            } catch (e, st) {
              _logger.warning(
                '⚠️ SalaryFixHelper failed — will retry next sync.',
                error: e,
                stackTrace: st,
                tag: 'SYNC',
              );
              // لا نوقف المزامنة بسبب خطأ في الإصلاح.
            }
          }

          _logger.info(
            'Sync completed successfully (pushed: $recordsPushed, pulled: $recordsPulled)',
            tag: 'SYNC',
          );
        } catch (e, stackTrace) {
          errorMessage = e.toString();
          finalStatus = SyncStatus.failed;

          // ✅ Wave 7 tighten: clear pending notifications on sync failure.
          // If sync fails mid-way, some records may have been applied (and
          // hooks called), but we don't want to show a misleading notification
          // for a partially-failed sync cycle. Clear and move on.
          RemoteChangeNotificationService.instance.clearPending();

          // ✅ جديد: تحديد ما إذا كان الفشل بسبب rate limit (429) — في هذه الحالة
          // لا نحاول كتابة سجل "sync_failed" على Appwrite لأن ذلك قد يُسبب 429
          // إضافي. نكتفي بالتسجيل المحلي.
          final isRateLimitFailure =
              e is AppwriteException &&
              (e.code == 429 ||
                  (e.type ?? '').toLowerCase().contains('rate_limit') ||
                  (e.message ?? '').toLowerCase().contains('rate_limit'));
          final isTransientNetworkFailure = _isTransientNetworkSyncError(e);

          if (isRateLimitFailure || isTransientNetworkFailure) {
            _logger.warning(
              isRateLimitFailure
                  ? '🔌 Sync failed due to rate limit (429) — '
                        'deferring sync log write. Will retry on next sync.'
                  : '📴 Sync paused بسبب انقطاع الشبكة — '
                        'سيُعاد رفع Outbox تلقائياً عند عودة الاتصال.',
              tag: 'SYNC',
            );
          } else if (hasSyncLog) {
            final failEpoch = Time.nowEpoch();
            syncLogVersion += 1;
            try {
              await appwriteService.updateDocument(
                collectionId: AppwriteConfig.syncLogsCollectionId,
                documentId: syncLogId,
                data: {
                  'status': SyncLogStatus.failed.value,
                  'action': 'sync_failed',
                  'errorMessage': (() {
                    final msg = errorMessage ?? '';
                    if (msg.length > SyncConstants.maxErrorMessageLength) {
                      return msg.substring(
                        0,
                        SyncConstants.maxErrorMessageLength,
                      );
                    }
                    return msg;
                  })(),
                  'details':
                      '{"recordsPushed":$recordsPushed,"recordsPulled":$recordsPulled,"conflicts":$conflicts}',
                  'updatedAt': failEpoch,
                  'lastModified': failEpoch,
                  'timestamp': failEpoch,
                  'localUuid': syncLogLocalUuid,
                  'origin': 'mobile',
                },
              );
            } catch (logError, logStackTrace) {
              _logger.warning(
                'Failed to update sync log after failure',
                tag: 'SYNC',
                error: logError,
                stackTrace: logStackTrace,
              );
            }
          }

          _errorHandler.handleError(
            e,
            context: 'sync()',
            stackTrace: stackTrace,
          );

          _logger.error(
            'Sync failed',
            error: e,
            stackTrace: stackTrace,
            tag: 'SYNC',
          );

          // ✅ تخطي Crashlytics/WhatsApp/Telegram لأخطاء 429 والشبكة العابرة.
          // هذه حالات تشغيل متوقعة وسيعيد AutoOutboxSyncWatcher المحاولة لاحقاً؛
          // تسجيلها كـ Fatal يخلق Crashlytics مضللاً ويزعج الإدارة.
          if (!isRateLimitFailure && !isTransientNetworkFailure) {
            // Crashlytics + WhatsApp alert على فشل المزامنة الرئيسي
            await CrashlyticsService.instance.recordFatalSyncError(
              operation: 'sync',
              error: e,
              stackTrace: stackTrace,
              context: {
                'recordsPushed': '$recordsPushed',
                'recordsPulled': '$recordsPulled',
                // ignore: dead_null_aware_expression
                'errorMessage': errorMessage ?? '',
              },
            );
            await WhatsAppNotificationService.instance.notifySyncError(
              operation: 'sync',
              // ignore: dead_null_aware_expression
              error: errorMessage ?? e.toString(),
              recordsPushed: recordsPushed,
              recordsPulled: recordsPulled,
            );
            // ✅ إضافة إشعار Telegram لخطأ المزامنة
            await TelegramNotificationService.instance.notifySyncError(
              operation: 'sync',
              error: errorMessage,
              recordsPushed: recordsPushed,
              recordsPulled: recordsPulled,
            );
          } // end if (!isRateLimitFailure && !isTransientNetworkFailure)
        } finally {
          // ✅ إصلاح حرج (audit agent-6): ضمان إعادة ضبط _currentStatus دائماً
          // حتى لو فشل معالج الأخطاء نفسه (مثل CrashlyticsService أو
          // WhatsAppNotificationService). بدون finally، كان _currentStatus
          // يبقى stuck عند 'syncing' → المزامنة التالية ترجع "Sync already in
          // progress" → توقف دائم للمزامنة حتى إعادة تشغيل التطبيق.
          _currentStatus = finalStatus;
          _syncController.add(_currentStatus);
        }

        final endTime = DateTime.now();
        final duration = endTime.difference(startTime);

        // ✅ (2026-11-02): سحب جزئي — الدورة لم تنهار لكن بعض المجموعات
        // (مثل bookings عند فشل تطبيق مستند) لم تُسحب. الحالة success كانت
        // تخدع المستهلكين: زر السحب في لوحة التحكم يعرض «نجاح» بينما
        // بيانات ناقصة لم تصل. partial + failedCollections يجعلان الفشل
        // الجزئي مرئياً وقابلاً للتشخيص — ومؤشرات المجموعات الفاشلة لم
        // تتقدم فتُعاد محاولتها تلقائياً في الدورة التالية.
        if (finalStatus == SyncStatus.success && failedCollections.isNotEmpty) {
          finalStatus = SyncStatus.partial;
        }

        if (finalStatus == SyncStatus.success) {
          metrics.recordSuccess(recordsSynced: recordsPushed + recordsPulled);
        } else {
          metrics.recordFailure(errorMessage ?? 'Appwrite sync failed');
        }

        try {
          final payload = <String, Object?>{
            'durationMs': duration.inMilliseconds,
            'recordsPushed': recordsPushed,
            'recordsPulled': recordsPulled,
            'conflicts': conflicts,
            'status': finalStatus.name,
            'phasesMs': phaseMs,
          };

          var encoded = jsonEncode(payload, toEncodable: (v) => v.toString());
          if (encoded.length > SyncConstants.maxMetricsPayloadLength) {
            const ellipsis = '…';
            const maxLen =
                SyncConstants.maxMetricsPayloadLength - ellipsis.length;
            if (maxLen > 0) {
              encoded =
                  String.fromCharCodes(encoded.runes.take(maxLen)) + ellipsis;
            } else {
              encoded = encoded.substring(
                0,
                SyncConstants.maxMetricsPayloadLength,
              );
            }
          }

          _logger.debug('Sync metrics: $encoded', tag: 'METRICS');
        } catch (e, stackTrace) {
          _logger.warning(
            'Failed to log sync metrics',
            error: e,
            stackTrace: stackTrace,
            tag: 'METRICS',
          );
        }

        return SyncResult(
          status: finalStatus,
          recordsPushed: recordsPushed,
          recordsPulled: recordsPulled,
          errorMessage: errorMessage,
          failedCollections: failedCollections,
          timestamp: endTime,
          duration: duration,
        );
      });
    } on TimeoutException {
      _logger.warning('Failed to acquire sync lock', tag: 'SYNC');
      return SyncResult(
        status: SyncStatus.failed,
        errorMessage: 'Sync lock timeout',
        timestamp: DateTime.now(),
        duration: Duration.zero,
      );
    }
  }

  /// الحصول على إحصائيات المزامنة
  Future<Map<String, dynamic>> getSyncStatistics() async {
    try {
      final outboxCount = await outboxDao.count();
      // جلب سجلات المزامنة الخاصة بهذا الجهاز فقط لتقليل حجم البيانات المسحوبة
      final syncLogs = await appwriteService.listSyncLogs(
        queries: [
          if (_currentDeviceId != null)
            Query.equal('deviceId', _currentDeviceId),
          Query.orderDesc('timestamp'),
          Query.limit(1),
        ],
        useCache: false,
      );

      int extractCount(Map<String, dynamic> data, String key) {
        final value = data[key];
        if (value is num) {
          return value.toInt();
        }

        final details = data['details'];
        if (details is String && details.isNotEmpty) {
          try {
            final decoded = jsonDecode(details);
            if (decoded is Map<String, dynamic>) {
              final detailValue = decoded[key];
              if (detailValue is num) {
                return detailValue.toInt();
              }
            }
          } catch (e, st) {
            AppLogger.warning(
              'سياق مزامنة غير معروف',
              tag: 'SYNC',
              error: e,
              stackTrace: st,
            );
          }
        }

        return 0;
      }

      final totalSyncs = syncLogs.length;
      final successfulSyncs = syncLogs
          .where((log) => log.data['status'] == SyncLogStatus.completed.value)
          .length;
      final failedSyncs = syncLogs
          .where((log) => log.data['status'] == SyncLogStatus.failed.value)
          .length;

      final totalRecordsPushed = syncLogs.fold<int>(
        0,
        (sum, log) =>
            sum +
            extractCount(Map<String, dynamic>.from(log.data), 'recordsPushed'),
      );
      final totalRecordsPulled = syncLogs.fold<int>(
        0,
        (sum, log) =>
            sum +
            extractCount(Map<String, dynamic>.from(log.data), 'recordsPulled'),
      );
      final totalConflicts = syncLogs.fold<int>(
        0,
        (sum, log) =>
            sum +
            extractCount(Map<String, dynamic>.from(log.data), 'conflicts'),
      );

      Map<String, dynamic>? lastFailed;
      for (final log in syncLogs) {
        final data = Map<String, dynamic>.from(log.data);
        if ((data['status'] ?? '') == SyncLogStatus.failed.value) {
          lastFailed = data;
          break;
        }
      }

      final timeline = <Map<String, dynamic>>[];
      for (final log in syncLogs.take(20)) {
        final data = Map<String, dynamic>.from(log.data);
        timeline.add({
          'status': data['status'],
          'timestamp':
              data['timestamp'] ?? data['endTime'] ?? data['startTime'],
          'syncType': data['syncType'] ?? data['action'],
          'recordsPushed': extractCount(data, 'recordsPushed'),
          'recordsPulled': extractCount(data, 'recordsPulled'),
          'conflicts': extractCount(data, 'conflicts'),
          'durationMs': data['durationMs'] ?? 0,
        });
      }

      return {
        'totalSyncs': totalSyncs,
        'successfulSyncs': successfulSyncs,
        'failedSyncs': failedSyncs,
        'successRate': totalSyncs > 0
            ? (successfulSyncs / totalSyncs * 100)
            : 0.0,
        'totalRecordsPushed': totalRecordsPushed,
        'totalRecordsPulled': totalRecordsPulled,
        'totalConflicts': totalConflicts,
        'lastSyncTime': _lastSyncTime?.toIso8601String(),
        'outboxCount': outboxCount,
        'lastErrorMessage': lastFailed != null
            ? (lastFailed['errorMessage'] ?? '')
            : null,
        'lastErrorTime': lastFailed != null
            ? (lastFailed['timestamp'] ??
                  lastFailed['endTime'] ??
                  lastFailed['startTime'])
            : null,
        'timeline': timeline,
      };
    } catch (e) {
      _logger.error('Failed to get sync statistics', error: e, tag: 'SYNC');
      return {
        'totalSyncs': 0,
        'successfulSyncs': 0,
        'failedSyncs': 0,
        'successRate': 0.0,
        'totalRecordsPushed': 0,
        'totalRecordsPulled': 0,
        'totalConflicts': 0,
        'lastSyncTime': _lastSyncTime?.toIso8601String(),
        'outboxCount': 0,
        'lastErrorMessage': null,
        'lastErrorTime': null,
        'timeline': <Map<String, dynamic>>[],
      };
    }
  }

  Future<T> _timePhase<T>(
    String name,
    Future<T> Function() operation,
    Map<String, int> phaseMs,
  ) async {
    final stopwatch = Stopwatch()..start();
    try {
      return await operation();
    } finally {
      stopwatch.stop();
      phaseMs[name] = stopwatch.elapsedMilliseconds;
    }
  }

  /// ✅ فحص: هل البيانات البعيدة أحدث من المحلية؟
  /// يُستخدم لتخطي التحديث غير الضروري عند سحب بيانات مطابقة من Appwrite.
  /// إذا كان lastModified البعيد <= المحلي، فالبيانات مطابقة أو المحلية أحدث.
  ///
  /// هذا يمنع:
  /// - كتابة غير ضرورية لبيانات مطابقة
  /// - تغيير lastModified المحلي بدون سبب حقيقي
  /// - حلقة المزامنة الدائرية (pull → update → push → pull → ...)
  /// ✅ استخراج $updatedAt من مستند Appwrite وتحويله إلى ثوانٍ epoch.
  ///
  /// مفتاح قانوني لمطابقة المستندات المكررة (نفس localUuid بعدة $ids).
  /// يطابق تطبيع base_repository (شرطات + حالة أحرف) حتى لا تنشأ مجموعتان
  /// لصيغتين نصيتين لنفس الهوية.
  String _canonicalDedupKey(String value) {
    final trimmed = value.trim();
    if (trimmed.isEmpty) return trimmed;
    final compact = trimmed.replaceAll('-', '');
    if (compact.length == 32 && !compact.contains(RegExp(r'[^0-9a-fA-F]'))) {
      return '${compact.substring(0, 8)}-${compact.substring(8, 12)}-'
              '${compact.substring(12, 16)}-${compact.substring(16, 20)}-'
              '${compact.substring(20)}'
          .toLowerCase();
    }
    return trimmed.toLowerCase();
  }

  /// حداثة المستند للمفاضلة بين النسخ المكررة — بلا آثار جانبية
  /// (لا يلمس `_maxUpdatedAtInPull` الذي يُدار في مسار السحب نفسه).
  int _docRecency(models.Document doc) {
    final data = doc.data;
    final lm = data['lastModified'];
    if (lm is int) return lm;
    if (lm is num) return lm.toInt();
    if (lm is String) {
      final n = int.tryParse(lm);
      if (n != null) return n;
    }
    try {
      final s = doc.$updatedAt;
      if (s.isEmpty) return 0;
      return DateTime.parse(s).millisecondsSinceEpoch ~/ 1000;
    } catch (_) {
      return 0;
    }
  }

  /// Collapses duplicate cloud documents that claim the same stable UUID.
  /// Financial entities intentionally use UUID only: amount/date/booking are
  /// not safe natural keys because separate legitimate transactions can match.
  List<models.Document> _collapseDuplicateRemoteDocuments(
    List<models.Document> documents, {
    required String entity,
  }) {
    final byUuid = <String, models.Document>{};
    final unkeyedDocuments = <models.Document>[];
    var duplicates = 0;
    for (final doc in documents) {
      // Keep the pull checkpoint inclusive of every fetched copy, including
      // aliases that are collapsed below.
      _extractUpdatedAtSec(doc);
      final candidateUuid = doc.data['localUuid']?.toString().trim();
      final rawUuid = candidateUuid == null || candidateUuid.isEmpty
          ? doc.$id
          : candidateUuid;
      final key = _canonicalDedupKey(rawUuid);
      if (key.isEmpty) {
        // Do not silently discard records that lack identity; let the entity
        // adapter fail visibly so its checkpoint remains unadvanced.
        unkeyedDocuments.add(doc);
        continue;
      }
      final previous = byUuid[key];
      if (previous == null) {
        byUuid[key] = doc;
        continue;
      }

      duplicates++;
      final previousIsCanonical =
          previous.$id == key || _canonicalDedupKey(previous.$id) == key;
      final currentIsCanonical =
          doc.$id == key || _canonicalDedupKey(doc.$id) == key;
      if ((currentIsCanonical && !previousIsCanonical) ||
          (currentIsCanonical == previousIsCanonical &&
              _docRecency(doc) > _docRecency(previous))) {
        byUuid[key] = doc;
      }
    }
    if (duplicates > 0) {
      _logger.warning(
        'Collapsed $duplicates duplicate $entity cloud document(s) by localUuid; '
        'canonical UUID document or newest copy retained',
        tag: 'SYNC',
      );
    }
    return <models.Document>[...byUuid.values, ...unkeyedDocuments];
  }

  /// $updatedAt هو حقل نظام في Appwrite يتوفر دائماً في كل مستند ويُحدَّث
  /// تلقائياً عند أي تعديل. نستخدمه كمرجع زمني موثوق لفحص التعارضات عندما
  /// يكون lastModified البعيد مفقوداً (وهو ما يحدث في بعض المجموعات مثل
  /// bookings حيث لا يُخزن lastModified في مخطط Appwrite).
  ///
  /// ✅ إصلاح جوهري: كما يُحدِّث `_maxUpdatedAtInPull` لتتبّع أقصى زمن خادم
  /// في كل دورة سحب — يُستخدم لاحقاً في `_updateLastPullTs` بدل `Time.nowEpoch()`.
  int? _extractUpdatedAtSec(models.Document doc) {
    try {
      final updatedAtStr = doc.$updatedAt;
      if (updatedAtStr.isEmpty) return null;
      final dt = DateTime.parse(updatedAtStr);
      final sec = (dt.millisecondsSinceEpoch / 1000).round();
      // ✅ تتبّع أقصى $updatedAt في هذه الدورة (سلطة الخادم للمؤشر).
      final current = _maxUpdatedAtInPull;
      if (current == null || sec > current) {
        _maxUpdatedAtInPull = sec;
      }
      return sec;
    } catch (_) {
      return null;
    }
  }

  /// ✅ إصلاح جذري (2026-06-27): دمج Vector Clock في حل التعارضات
  ///
  /// المنطق القديم كان يعتمد فقط على `lastModified` (LWW — Last Write Wins).
  /// هذا يُسبب مشكلة حرجة: إذا عدّل جهازان نفس السجل "بشكل متزامن"
  /// (concurrent)، فإن آخر من يصل يكتب فوق السابق دون أن يعرف أن هناك
  /// تعديلاً متزامناً — مما يُفقد البيانات.
  ///
  /// المنطق الجديد يستخدم Vector Clock كطبقة أولى لكشف العلاقة السببية
  /// (causal relationship) بين النسختين المحلية والبعيدة:
  ///
  /// 1. إذا كان البعيد يحدث قبل المحلي (happensBefore) → المحلي أحدث → تجاهل البعيد
  /// 2. إذا كان المحلي يحدث قبل البعيد → البعيد أحدث → طبّق البعيد
  /// 3. إذا كانا متساويين → لا حاجة للتحديث
  /// 4. إذا كانا متزامنين (concurrent)، يفوض الحسم إلى SyncPullService:
  ///    دمج ثلاثي فقط إذا وُجد ancestor وكانت التغييرات مستقلة وغير مالية؛
  ///    وإلا تُحفظ النسختان ويُعلّق Outbox للمراجعة. Cloud Wins يخص فقط
  ///    فحص OCC عند الرفع عندما تكون نسخة Appwrite أحدث من payload المحلي.
  ///
  /// Vector Clock يكتشف التعارضات المتزامنة حتى لو كانت ساعات الأجهزة
  /// متطابقة أو متزامنة، لأنه يعتمد على العلاقة السببية وليس الزمن الفيزيائي.
  ///
  /// عند نجاح الدمج الثلاثي، تُطبّق الحمولة المدمجة وتُدرج في Outbox لإعادة
  /// رفعها؛ لا يُستخدم LWW لحسم تعارضات السحب المتزامنة.
  Future<_RemoteNewerResult> _isRemoteDataNewer(
    Map<String, dynamic> remoteData,
    int? localLastModified, {
    int? localDeletedAt,
    int? remoteUpdatedAtSec,
    String? localVectorClock,
    String? entityName,
    String? localUuid,
    Map<String, dynamic>? localData,
  }) async {
    // ✅ Audit Fix (2026-08-06): تفويض conflict detection إلى SyncPullService.
    // سابقاً، كان المنطق مُلصقاً هنا (191 سطر) ومُكرراً عبر 17 موقعاً.
    // الآن SyncPullService.checkAndResolveConflict() هو المسؤول الوحيد.
    // نُحافظ على _isRemoteDataNewer كـ thin wrapper للتوافق مع الـ 17 call site.
    final result = await _pullService!.checkAndResolveConflict(
      remoteData,
      localLastModified,
      localDeletedAt: localDeletedAt,
      remoteUpdatedAtSec: remoteUpdatedAtSec,
      localVectorClock: localVectorClock,
      entityName: entityName,
      localUuid: localUuid,
      localData: localData,
    );

    // ✅ Sync Safety Fix (2026-08-10): End-to-end conflict resolution.
    // عندما يُنتج SyncPullService دمجاً ثلاثياً آمناً ويضع
    // علامة pushedToRemote=true، يجب رفع النتيجة للسحابة. سابقاً، كانت
    // البيانات المدمجة تُكتب محلياً فقط عبر adapter.upsertFromJson، بينما
    // تظل السحابة تحمل النسخة القديمة المتعارضة. الحل: إضافة outbox entry
    // ليتم رفعه في دورة push التالية.
    //
    // هذا إصلاح حرج لمنع silent data divergence: بدون هذا، كل جهاز يرى
    // نسخة محلية مدموجة لكن السحابة تحتفظ بالنسخة القديمة، فتبقى الأجهزة
    // الأخرى ترى التعارض إلى ما لا نهاية.
    if (result.pushedToRemote &&
        result.mergedData != null &&
        entityName != null &&
        localUuid != null) {
      try {
        await _enqueueMergedForCloudPush(
          entity: entityName,
          localUuid: localUuid,
          mergedData: result.mergedData!,
          serverId: _asIntSafe(result.mergedData!, 'id'),
        );
      } catch (e, st) {
        _logger.warning(
          '⚠️ Failed to enqueue merged data for cloud push: '
          'entity=$entityName, uuid=$localUuid, error=$e',
          tag: 'CONFLICT',
          error: e,
          stackTrace: st,
        );
        // Fail closed: لا نسمح للمستدعي بتطبيق merge محلياً إذا لم يُسجّل
        // Outbox payload، وإلا ستتباعد الأجهزة دون مسار إعادة رفع موثوق.
        rethrow;
      }
    }

    return _RemoteNewerResult(
      shouldApplyRemote: result.shouldApplyRemote,
      mergedData: result.mergedData,
      pushedToRemote: result.pushedToRemote,
    );
  }

  /// ✅ Sync Safety Fix (2026-08-10): End-to-end conflict resolution helper.
  ///
  /// يضع البيانات المدمجة (3-way merge result) في outbox ليتم رفعها للسحابة
  /// في دورة push التالية. يستخدم source='local' ليتم التقاطها بواسطة
  /// takeBatch(sources: ['local']) التي يستدعيها _pushAllEntities.
  ///
  /// **سلوك coalescing**: outboxDao.merge() يبحث عن سجل موجود لنفس
  /// (entity, localUuid) ويحدّث payload. هذا سلوك صحيح لأن:
  /// 1. إذا كان هناك تعديل محلي معلّق للمستخدم، البيانات المدمجة تشمل تعديله
  ///    (لأن localData ضُمَّنت في 3-way merge) → استبدال payload آمن.
  /// 2. إذا كان هناك إدخال outbox سابق للكيان نفسه، استبداله بالإصدار المدمج
  ///    يمنع إرسال نسخة قديمة بعدها.
  /// 3. دمج إدخال 'delete' موجود لا يُبدّل إلى 'update' (حماية P0-3).
  Future<void> _enqueueMergedForCloudPush({
    required String entity,
    required String localUuid,
    required Map<String, dynamic> mergedData,
    int? serverId,
  }) async {
    final clientTs = Time.nowEpoch();
    await outboxDao.merge(
      entity: entity,
      op: 'update',
      localUuid: localUuid,
      payload: mergedData,
      clientTs: clientTs,
      serverId: serverId,
      source: 'local',
    );
    _logger.info(
      '📤 Enqueued 3-way merge result for cloud push: '
      'entity=$entity, uuid=$localUuid',
      tag: 'CONFLICT',
    );
  }

  // ═══════════════════════════════════════════════════════════════════════
  // ⚠️ الكود أدناه محفوظ للمرجعية لكن غير مستخدم — المنطق انتقل إلى
  // SyncPullService.checkAndResolveConflict().
  // ✅ Audit Fix (2026-08-06): تفويض كامل إلى SyncPullService.
  // ═══════════════════════════════════════════════════════════════════════
  // ignore: unused_element
  Future<_RemoteNewerResult> _isRemoteDataNewerLegacy(
    Map<String, dynamic> remoteData,
    int? localLastModified, {
    int? localDeletedAt,
    int? remoteUpdatedAtSec,
    String? localVectorClock,
    String? entityName,
    String? localUuid,
    Map<String, dynamic>? localData,
  }) async {
    // ✅ حماية الحذف المحلي (soft delete) — له أولوية أعلى
    if (localDeletedAt != null) {
      final remoteDeletedAt =
          _asIntNullable(remoteData['deletedAt']) ??
          _asIntNullable(remoteData['deleted_at']);
      if (remoteDeletedAt != null) {
        return const _RemoteNewerResult(
          shouldApplyRemote: true,
        ); // كلاهما محذوف
      }
      return const _RemoteNewerResult(shouldApplyRemote: false); // نحمي الحذف
    }

    if (localLastModified == null) {
      // ✅ إصلاح (2026-06-28): السجل غير موجود محلياً → يجب إضافته دائماً
      // حتى لو لم يكن لدى المستند البعيد lastModified ولا $updatedAt.
      // المنطق القديم كان يتجاوز السجل إذا لم يكن لديه timestamp → فقدان غرف.
      return const _RemoteNewerResult(shouldApplyRemote: true); // جديد
    }

    final remoteLastModified =
        _asIntNullable(remoteData['lastModified']) ??
        _asIntNullable(remoteData['last_modified']) ??
        _asIntNullable(remoteData['lastModifiedEpoch']);

    final effectiveRemoteTs = remoteLastModified ?? remoteUpdatedAtSec;

    if (effectiveRemoteTs == null) {
      // ✅ إصلاح (2026-06-28): السجل المحلي موجود لكن البعيد ليس لديه timestamp.
      // المنطق القديم كان يتجاوز التحديث (shouldApplyRemote: false) → الغرف لا تُحدّث.
      // الآن: نقارن بـ $updatedAt من Appwrite (متوفر دائماً).
      // إذا لم يتوفر أي timestamp، نُطبّق البيانات البعيدة كحل آمن
      // (السحابة هي مصدر الحقيقة عند عدم وجود معلومات كافية).
      _logger.debug(
        '_isRemoteDataNewer: no remote timestamp — applying remote data '
        'as safe default. localUuid=$localUuid',
        tag: 'SYNC',
      );
      return const _RemoteNewerResult(shouldApplyRemote: true);
    }

    // ════════════════════════════════════════════════════════════
    // ✅ فحص Vector Clock لكشف التعارضات المتزامنة (concurrent)
    // ════════════════════════════════════════════════════════════
    final remoteVcStr =
        (remoteData['vectorClock'] as String?) ??
        (remoteData['vector_clock'] as String?) ??
        '{}';

    // إذا كانت كلتا الساعتين فارغتين (جديد أو قديم بدون VC) → نستخدم LWW
    if ((localVectorClock == null ||
            localVectorClock.isEmpty ||
            localVectorClock == '{}') &&
        (remoteVcStr.isEmpty || remoteVcStr == '{}')) {
      // ✅ P0-2 fix: تطبيع وحدة الزمن قبل المقارنة
      // localLastModified بالثواني (Time.nowEpoch ~/ 1000)
      // effectiveRemoteTs قد يكون بالملّي ثانية (إذا جاء من حقل آخر)
      final normalizedRemoteTs = effectiveRemoteTs > 10000000000
          ? effectiveRemoteTs ~/ 1000
          : effectiveRemoteTs;
      final normalizedLocalTs = localLastModified > 10000000000
          ? localLastModified ~/ 1000
          : localLastModified;
      return _RemoteNewerResult(
        shouldApplyRemote: normalizedRemoteTs > normalizedLocalTs,
      );
    }

    // مقارنة Vector Clock
    final localVc = VectorClock.fromString(localVectorClock ?? '{}');
    final remoteVc = VectorClock.fromString(remoteVcStr);

    // ✅ Observability: تسجيل حالات الـ VC الفارغ لمراقبة صحة النظام.
    // هذه ليست أخطاء (المنطق يتعامل معها بشكل صحيح)، لكنها تُشير إلى سجلات
    // قديمة أو منشأة خارج التطبيق (Appwrite Console / PHP API).
    // نُسجّل في debug mode فقط لتجنب noise في الإنتاج.
    if (kDebugMode && (localVc.isEmpty || remoteVc.isEmpty)) {
      _logger.info(
        'VC empty state: entity=$entityName, uuid=$localUuid, '
        'localVc=${localVc.isEmpty ? "empty" : "non-empty"}, '
        'remoteVc=${remoteVc.isEmpty ? "empty" : "non-empty"}',
        tag: 'VC_HEALTH',
      );
    }

    final comparison = VectorClockComparator.compare(localVc, remoteVc);

    switch (comparison) {
      case VectorClockComparison.equal:
        return const _RemoteNewerResult(shouldApplyRemote: false);

      case VectorClockComparison.remoteNewer:
        return const _RemoteNewerResult(shouldApplyRemote: true);

      case VectorClockComparison.localNewer:
        return const _RemoteNewerResult(shouldApplyRemote: false);

      case VectorClockComparison.concurrent:
        // ⚠️ تعارض متزامن! كلا الجهازين عدّلا نفس السجل بشكل مستقل.
        //
        // ✅ (2026-11-04 — وثيقة الربط والمزامنة الموحدة §7.5) **Cloud Wins**:
        // نسخة Appwrite هي المرجع والفائزة دائماً عند تعارض الأجهزة:
        // - تُطبَّق النسخة السحابية **كاملة** — لا دمج حقول (3-way merge)
        //   ولا ترجيح بساعة الجهاز (LWW): «Cloud Wins يعني اعتماد السجل
        //   السحابي كاملاً» و«لا تدمج حقول السجل المالية تلقائياً بين
        //   نسختين متزامنتين».
        // - عمليات Outbox المحلية المتعارضة للسجل نفسه تُعلَّم
        //   `superseded_by_cloud` ولا يُعاد رفعها فوق السحابة — نفس سلوك
        //   SyncPullService.checkAndResolveConflict (مسار السحب الفردي)
        //   حتى يتطابق المساران (§7.5).
        // - `VectorClock` أداة كشف/تشخيص فقط — لا يختار الفائز.
        _logger.warning(
          '⚠️ CONCURRENT CONFLICT (Cloud Wins): entity=$entityName, '
          'uuid=$localUuid, localVectorClock=$localVectorClock, '
          'cloudVectorClock=$remoteVcStr, '
          'localLastModified=$localLastModified, '
          'cloudLastModified=$effectiveRemoteTs — '
          'تُطبَّق نسخة Appwrite كاملة وتُعلَّم عمليات Outbox المحلية '
          'superseded_by_cloud (وثيقة §7.5).',
          tag: 'CONFLICT',
        );

        // أثر تشخيصي في sync_conflicts — لا يُستخدم لإعادة الإرسال (§7.5).
        await _logConcurrentConflict(
          entity: entityName ?? 'unknown',
          uuid: localUuid ?? remoteData['localUuid']?.toString() ?? '',
          conflictType: 'vector_clock_concurrent_legacy',
          resolution: 'cloud_wins_legacy_path',
          localVc: localVectorClock ?? '{}',
          remoteVc: remoteVcStr,
          localLastModified: localLastModified,
          remoteLastModified: effectiveRemoteTs,
          localData: localData,
          remoteData: remoteData,
        );

        await _supersedeConflictingOutboxOps(entityName, localUuid);

        return const _RemoteNewerResult(shouldApplyRemote: true);
    }
  }

  /// ✅ (وثيقة §7.5) تعليم عمليات Outbox المحلية المعلّقة للسجل المتعارض
  /// بحالة `superseded_by_cloud` — لا يُعاد رفعها فوق نسخة السحابة الفائزة.
  ///
  /// نفس قواعد SyncPullService._supersedeLocalOutboxOps: تُعلَّم عمليات
  /// هذا السجل فقط (entity + localUuid) — لا تُمس عمليات سجلات أخرى أو
  /// عمليات غير متعارضة؛ الحالة تبقى أثراً تشخيصياً غير قابل لإعادة
  /// الإرسال (takeBatch يلتقط pending/failed فقط).
  Future<void> _supersedeConflictingOutboxOps(
    String? entityName,
    String? localUuid,
  ) async {
    if (entityName == null || entityName.isEmpty) return;
    if (localUuid == null || localUuid.isEmpty) return;
    try {
      final marked =
          await (database.update(database.outbox)..where(
                (t) =>
                    t.entity.equals(entityName) &
                    t.localUuid.equals(localUuid) &
                    t.processingStatus.isIn(const [
                      'pending',
                      'processing',
                      'failed',
                    ]),
              ))
              .write(
                const OutboxCompanion(
                  processingStatus: drift.Value('superseded_by_cloud'),
                  lastError: drift.Value(
                    'superseded_by_cloud: Appwrite Cloud Wins — تعارض '
                    'متزامن حُسم لصالح نسخة السحابة (وثيقة §7.5)؛ '
                    'لا يُعاد الرفع',
                  ),
                ),
              );
      if (marked > 0) {
        _logger.info(
          '🏷️ تم تعليم $marked عملية Outbox المحلية للمتعارض '
          '$entityName/$localUuid بحالة superseded_by_cloud',
          tag: 'CONFLICT',
        );
      }
    } catch (e) {
      // فشل التعليم لا يمنع تطبيق نسخة السحابة (الأهم)، ويُسجل للتشخيص.
      _logger.warning(
        '⚠️ فشل تعليم عمليات Outbox بحالة superseded_by_cloud '
        '$entityName/$localUuid: $e',
        tag: 'CONFLICT',
      );
    }
  }

  // ═══════════════════════════════════════════════════════════════════
  // ✅ (وثيقة §8.1 — PR-5) إعادة محاولة pending links بعد وصول الآباء.
  //
  // «بعد سحب employees/expenses، إعادة محاولة pending links» — الـ payloads
  // المحفوظة دائماً في pending_links (سجلات cycles/payments/carry-over
  // التي وصلت قبل أبيها) تُعاد عبر مسارات التطبيق المعتمدة نفسها
  // (_syncSalaryCycles إلخ)، ثم يُعلَّم ما ظهر فعلاً في الجداول كمحلول.
  // ما لم يُحل بعد يبقى في الطابور — لا حذف أبداً (§1.3-1) وعدّاد
  // محاولاته يُحدَّث تلقائياً عبر recordUnresolved لعرضه في تقرير §11.
  // ═══════════════════════════════════════════════════════════════════

  /// يعيد تطبيق السجلات المعلّقة بعد وصول آبائها. يعيد عدد ما طُبّق.
  ///
  /// تُستدعى من: apply callback لمهمة employees (وصول الموظفين يحلّ
  /// cycles/payments/carry-over)، وapply callback لمهمة salary_carry_over_logs
  /// (آخر مهمة مالية في الترتيب — الدورات وصلت في الدورة نفسها).
  @visibleForTesting
  Future<int> retryPendingFinancialLinksForTesting() =>
      _retryPendingFinancialLinks();

  Future<int> _retryPendingFinancialLinks() async {
    if (_retryingPendingLinks) return 0;
    _retryingPendingLinks = true;
    try {
      var applied = 0;
      final appliers = <String, Future<int> Function(List<models.Document>)>{
        'payments': _syncPayments,
        'salary_cycles': _syncSalaryCycles,
        'salary_payments': _syncSalaryPayments,
        'salary_carry_over_logs': _syncSalaryCarryOverLogs,
      };
      for (final entry in appliers.entries) {
        final List<PendingLinkRow> rows;
        try {
          rows = await _pendingLinks.unresolved(entity: entry.key);
        } catch (e) {
          _logger.warning(
            '⚠️ قراءة pending_links لـ ${entry.key} فشلت: $e',
            tag: 'SYNC_PENDING',
          );
          continue;
        }
        if (rows.isEmpty) continue;

        final docs = <models.Document>[];
        for (final row in rows) {
          try {
            docs.add(_documentFromPendingRow(row));
          } catch (e) {
            // payload تالف — يبقى محفوظاً (لا حذف — §1.3-1) ويظهر في تقرير §11.
            _logger.warning(
              '⚠️ payload تالف في pending_links '
              '(${row.entity}/${row.localUuid}): $e — يبقى محفوظاً',
              tag: 'SYNC_PENDING',
            );
          }
        }
        if (docs.isEmpty) continue;

        _logger.info(
          '🔁 إعادة محاولة ${docs.length} سجل ${entry.key} معلّق '
          '(وصل الأب — وثيقة §8.1)',
          tag: 'SYNC_PENDING',
        );
        try {
          applied += await entry.value(docs);
        } catch (e) {
          // ما زال بعضها غير محلول — يبقى في pending_links (لا حذف) ويُعاد
          // في الدورة التالية. عدّاد المحاولات تحدّث عبر recordUnresolved.
          _logger.debug(
            '🔁 ما زالت هناك سجلات ${entry.key} معلّقة بعد المحاولة: $e',
            tag: 'SYNC_PENDING',
          );
        }

        // علّم ما ظهر فعلاً في الجداول كمحلول — الأثر يبقى (resolvedAt).
        for (final row in rows) {
          try {
            if (await _financialRowExistsLocally(entry.key, row.localUuid)) {
              await _pendingLinks.markResolved(entry.key, row.localUuid);
            }
          } catch (_) {}
        }
      }
      return applied;
    } finally {
      _retryingPendingLinks = false;
    }
  }

  /// يعيد بناء models.Document من صف pending_links المحفوظ دائماً.
  ///
  /// $id = localUuid (هوية Appwrite المنطقية)، وdata = الـ payload الأصلي
  /// كما ورد من السحابة — تُعاد عبر نفس مسارات التطبيق (Cloud Wins
  /// داخلها يبقى ساريًا عبر _isRemoteDataNewer).
  models.Document _documentFromPendingRow(PendingLinkRow row) {
    final decoded = jsonDecode(row.payloadJson);
    if (decoded is! Map) {
      throw FormatException('payload ليس Map: ${row.entity}/${row.localUuid}');
    }
    final data = Map<String, dynamic>.from(decoded);
    data['localUuid'] ??= row.localUuid;
    final tsSec = row.lastAttemptAt ?? row.createdAt;
    final ts = DateTime.fromMillisecondsSinceEpoch(
      tsSec * 1000,
    ).toIso8601String();
    return models.Document(
      $id: row.localUuid,
      $sequence: 0,
      $collectionId: row.entity,
      $databaseId: 'pending_links',
      $createdAt: ts,
      $updatedAt: ts,
      $permissions: const [],
      data: data,
    );
  }

  /// هل السجل وُجد فعلاً في جدوله المحلي؟ (لتحديد الصفوف التي حُلّت فعلاً).
  Future<bool> _financialRowExistsLocally(
    String entity,
    String localUuid,
  ) async {
    const tableByEntity = <String, String>{
      'salary_cycles': 'salary_cycles',
      'salary_payments': 'salary_payments',
      'salary_carry_over_logs': 'salary_carry_over_logs',
      'expenses': 'expenses',
      'salary_withdrawals': 'salary_withdrawals',
      'payments': 'payments',
    };
    final table = tableByEntity[entity];
    if (table == null) return false;
    try {
      final row = await database
          .customSelect(
            'SELECT 1 FROM $table WHERE local_uuid = ? LIMIT 1',
            variables: [drift.Variable.withString(localUuid)],
            readsFrom: Set.unmodifiable({}),
          )
          .getSingleOrNull();
      return row != null;
    } catch (_) {
      return false;
    }
  }

  /// تسجيل تعارض متزامن (concurrent conflict) في جدول sync_conflicts
  /// للمراجعة والتدقيق اللاحق.
  ///
  /// ✅ إصلاح (2026-06-28 P1-9): التسجيل الفعلي في جدول sync_conflicts
  /// بدلاً من developer.log فقط. نُنشئ سجل SyncLog أولاً (للحصول على logId)
  /// ثم نُدرج سجل SyncConflict مرتبط به.
  Future<void> _logConcurrentConflict({
    required String entity,
    required String uuid,
    required String conflictType,
    required String resolution,
    required String localVc,
    required String remoteVc,
    required int localLastModified,
    required int remoteLastModified,
    Map<String, dynamic>? localData,
    Map<String, dynamic>? remoteData,
  }) async {
    try {
      final conflictData = {
        'entity': entity,
        'uuid': uuid,
        'type': conflictType,
        'localVectorClock': localVc,
        'remoteVectorClock': remoteVc,
        'localLastModified': localLastModified,
        'remoteLastModified': remoteLastModified,
        'resolution': resolution,
        'timestamp': DateTime.now().toIso8601String(),
      };
      // تسجيل في السجلات للتشخيص الفوري
      developer.log(
        '⚠️ Concurrent conflict logged: ${jsonEncode(conflictData)}',
        name: 'SYNC.CONFLICT',
      );
      _logger.warning(
        '⚠️ Concurrent conflict: entity=$entity, uuid=$uuid, '
        'localVc=$localVc, remoteVc=$remoteVc, '
        'localTs=$localLastModified, remoteTs=$remoteLastModified',
        tag: 'CONFLICT',
      );

      // ✅ التسجيل في جدول sync_conflicts للمراجعة اللاحقة
      // نُنشئ سجل SyncLog أولاً (FK مطلوب)، ثم سجل SyncConflict
      final createdAt = DateTime.now().toUtc().toIso8601String();
      final logId = await database
          .into(database.syncLog)
          .insert(
            SyncLogCompanion.insert(
              syncId:
                  'conflict_${uuid}_${DateTime.now().millisecondsSinceEpoch}',
              direction: 'pull',
              deviceId: _currentDeviceId ?? 'unknown',
              metadata: jsonEncode(conflictData),
              operations: const drift.Value('[]'),
              checksumMatched: const drift.Value(0),
              createdAt: createdAt,
              completedAt: drift.Value(createdAt),
              status: const drift.Value('conflict_cloud_wins'),
            ),
          );

      await database
          .into(database.syncConflicts)
          .insert(
            SyncConflictsCompanion.insert(
              logId: logId,
              targetTable: entity,
              uuid: uuid,
              resolution: resolution,
              localPayload: jsonEncode(localData ?? conflictData),
              remotePayload: jsonEncode(remoteData ?? conflictData),
              createdAt: createdAt,
            ),
          );
    } catch (e) {
      // تجاهل أخطاء التسجيل — لا نريد أن نُعطل المزامنة بسببها
      developer.log(
        'Failed to log concurrent conflict: $e',
        name: 'SYNC.CONFLICT',
      );
    }
  }

  Future<int> _syncRooms(List<models.Document> documents) async {
    if (documents.isEmpty) return 0;
    var processed = 0;

    // ✅ تحسين أداء: batch lookup — جلب كل الغرف المحلية مرة واحدة بدل N استعلام
    final uuids = documents
        .map((doc) {
          final data = Map<String, dynamic>.from(doc.data);
          data['localUuid'] ??= doc.$id;
          return (data['localUuid'] as String?) ?? '';
        })
        .where((u) => u.isNotEmpty)
        .toList();

    final existingRooms = uuids.isNotEmpty
        ? {
            for (final r in await (database.select(
              database.rooms,
            )..where((r) => r.localUuid.isIn(uuids))).get())
              r.localUuid: r,
          }
        : <String, Room>{};

    // ✅ (2026-11-03) درع فقدان صامت — انظر الرمي قبل return أدناه.
    final failed = <String>[];

    for (final doc in documents) {
      try {
        final data = Map<String, dynamic>.from(doc.data);
        data['localUuid'] ??= doc.$id;

        // ✅ تخطي التحديث إذا كانت البيانات البعيدة مطابقة للمحلية
        final localUuid = (data['localUuid'] as String?) ?? '';
        final existingRoom = existingRooms[localUuid];

        if (!(await _isRemoteDataNewer(
          data,
          existingRoom?.lastModified,
          localDeletedAt: existingRoom?.deletedAt,
          remoteUpdatedAtSec: _extractUpdatedAtSec(doc),
          localVectorClock: existingRoom?.vectorClock,
          entityName: 'rooms',
          localUuid: localUuid,
          // ✅ FIX: تمرير localData لتمكين SmartConflictResolver (3-way merge).
          localData: existingRoom?.toJson(),
        )).shouldApplyRemote) {
          continue; // البيانات مطابقة أو السجل محذوف محلياً
        }

        await _adapterRegistry.rooms.upsertFromJson(data, src: Source.appwrite);
        // ✅ Wave 7 tighten: notify remote change from another device
        await RemoteChangeNotificationService.instance.onRemoteRecordApplied(
          entity: 'rooms',
          localUuid: (data['localUuid'] as String?) ?? '',
          remoteDeviceId: (data['deviceId'] as String?) ?? '',
          currentDeviceId: _currentDeviceId,
          lastModified: _asIntNullable(data['lastModified']),
        );
        processed++;
      } catch (e) {
        _logger.warning('Failed to sync room ${doc.$id}: $e', tag: 'SYNC');
        failed.add('${doc.$id}: $e');
      }
    }

    // ✅ (2026-11-03) عقد «لا يتقدّم المؤشر فوق الفشل» (تعميم 724610cf):
    // rooms أب FK للحجوزات — غرفة فشل تطبيقها وتقدّم مؤشرها يعني أن
    // حجوزاتها سترمي StateError كل دورة إلى الأبد بلا شفاء (الغرفة لن
    // تُعاد أبداً). الفشل المرئي أفضل من الفقدان الصامت.
    if (failed.isNotEmpty) {
      throw StateError(
        'rooms: ${failed.length} document(s) failed to apply — '
        'checkpoint must not advance past them; will retry next cycle. '
        'First: ${failed.take(3).join(' | ')}',
      );
    }
    return processed;
  }

  Future<int> _syncBookings(List<models.Document> documents) async {
    if (documents.isEmpty) return 0;
    var processed = 0;
    final affectedRoomNumbers = <String>{};

    // ✅ (2026-11-02) مواءمة مع نمط باقي الكيانات (payments/debts/nights/
    // price_adjustments): تأجيل الحجوزات التي فشل تطبيقها بقيود FK/NOT NULL
    // (غرفة/أب مفقود) وإعادة محاولتها بعد اكتمال الدفعة — كان الكيان الوحيد
    // بلا هذا النمط، وفشلُ حجزٍ كان يُسجَّل تحذيراً فقط ثم يتقدّم مؤشر
    // المجموعة فوقه فلا يُسحب مرة أخرى أبداً (فقدان صامت دائم).
    final deferred = <models.Document>[];
    final failed = <String>[];

    // جسم تطبيق مستند حجز واحد — مشترك بين المرحلتين الأولى والثانية.
    Future<void> applyBookingDoc(models.Document doc) async {
      final data = Map<String, dynamic>.from(doc.data);
      data['localUuid'] ??= doc.$id;

      // ✅ حفظ حالة الحجز القديمة قبل التحديث لمقارنتها
      final localUuid = (data['localUuid'] as String?) ?? '';
      final existingBooking = await (database.select(
        database.bookings,
      )..where((b) => b.localUuid.equals(localUuid))).getSingleOrNull();
      final oldStatus = existingBooking?.status;
      final oldRoomNumber = existingBooking?.roomNumber;

      // ✅ تخطي التحديث إذا كانت البيانات البعيدة مطابقة للمحلية
      if (!(await _isRemoteDataNewer(
        data,
        existingBooking?.lastModified,
        localDeletedAt: existingBooking?.deletedAt,
        remoteUpdatedAtSec: _extractUpdatedAtSec(doc),
        localVectorClock: existingBooking?.vectorClock,
        entityName: 'bookings',
        localUuid: localUuid,
        // ✅ FIX: تمرير localData لتمكين SmartConflictResolver (3-way merge).
        localData: existingBooking?.toJson(),
      )).shouldApplyRemote) {
        return; // البيانات مطابقة أو السجل محذوف محلياً — تخطٍّ (ليس فشلاً)
      }

      // ✅ تسجيل تشخيصي: تسجيل الحقول الحرجة عند السحب من Appwrite
      final remoteStatus = data['status']?.toString();
      final remoteActualCheckout = data['actualCheckout']?.toString();
      final remoteLastModified = data['lastModified'];
      _logger.info(
        '📥 Pull booking ${localUuid.substring(0, 8)}... '
        'status=$remoteStatus '
        'actualCheckout=$remoteActualCheckout '
        'lastModified=$remoteLastModified '
        'existing=${existingBooking != null ? 'yes(status=${existingBooking.status})' : 'no'}',
        tag: 'SYNC',
      );

      await _adapterRegistry.bookings.upsertFromJson(
        data,
        src: Source.appwrite,
      );

      // TRIGGER POST-SYNC PROCESSING
      // 1. Resolve local ID from UUID
      final booking = await (database.select(
        database.bookings,
      )..where((b) => b.localUuid.equals(localUuid))).getSingleOrNull();

      if (booking != null) {
        // ✅ تسجيل تشخيصي بعد السحب: التحقق من حفظ الحقول الحرجة محلياً
        if (remoteStatus != null && booking.status != remoteStatus) {
          _logger.error(
            '❌ بعد upsert: status محلي=${booking.status} ≠ بعيد=$remoteStatus '
            'booking=${localUuid.substring(0, 8)}... — فقدان بيانات!',
            tag: 'SYNC',
          );
        }
        if (remoteActualCheckout != null &&
            booking.actualCheckout != remoteActualCheckout) {
          _logger.error(
            '❌ بعد upsert: actualCheckout محلي=${booking.actualCheckout} ≠ بعيد=$remoteActualCheckout '
            'booking=${localUuid.substring(0, 8)}... — فقدان بيانات!',
            tag: 'SYNC',
          );
        }

        // 2. صيانة التخفيضات القديمة الناتجة من السحب؛ لا تتحول إلى Outbox.
        await _bookingsRepository.syncLegacyDiscountToAdjustments(
          booking.id,
          enqueueOutbox: false,
        );

        // ✅ 3. Recalculate derived fields.
        //
        // الحجز المنتهي (actualCheckout مضى) يُعاد تجميع مستحقه من لياليه
        // المحفوظة دون إعادة بنائها أو تسعيرها بسعر الغرفة الحالي — ضروري
        // لأن الحقول المحسوبة لا تُسحب من Appwrite وتبدأ صفراً هنا، وإلا
        // تظهر الإقامة "مدفوعة بالكامل". الحجوزات غير النشطة الأخرى (بلا
        // actualCheckout) تبقى دون إعادة حساب حتى لا تُعاد بناء لياليها.
        //
        // لحظة حساب موحدة (توقيت الفندق) تُلتقط مرة واحدة هنا وتُمرر
        // صراحة إلى محرك الحساب — فحص التجميد والحساب على نفس اللحظة.
        final calcMoment = HotelTimeEngine.calculationMoment();
        final isFrozenStay = BookingDerivedFieldsService.isFrozenCompletedStay(
          booking,
          now: calcMoment,
        );
        final isActive =
            StatusUtils.isActiveBooking(booking.status) &&
            (booking.actualCheckout == null || booking.actualCheckout!.isEmpty);

        if (isFrozenStay || isActive) {
          await _bookingsRepository.derivedFields.refreshForBookingId(
            booking.id,
            now: calcMoment,
            enqueueOutbox: false,
          );
        } else {
          _logger.debug(
            '⏭️ تخطي refreshForBookingId للحجز ${localUuid.substring(0, 8)}... '
            '(status=${booking.status}, actualCheckout=${booking.actualCheckout})',
            tag: 'SYNC',
          );
        }

        // ✅ 4. تتبع الغرف المتأثرة بتغيير حالة الحجز
        // إذا تغيرت الحالة من نشطة إلى غير نشطة (مثل تسجيل الخروج)
        // نحتاج لإعادة حساب حالة الإشغال للغرفة
        final newStatus = booking.status;
        final newRoomNumber = booking.roomNumber;

        final statusChanged = oldStatus != null && oldStatus != newStatus;
        final wasActive =
            oldStatus != null && StatusUtils.isActiveBooking(oldStatus);
        final isNowActive = StatusUtils.isActiveBooking(newStatus);

        if (statusChanged && wasActive != isNowActive) {
          // الحالة تغيرت بين نشطة وغير نشطة - أضف الغرفة للقائمة
          if (oldRoomNumber != null && oldRoomNumber.isNotEmpty) {
            affectedRoomNumbers.add(oldRoomNumber);
          }
          if (newRoomNumber.isNotEmpty) {
            affectedRoomNumbers.add(newRoomNumber);
          }
        } else if (existingBooking == null) {
          // حجز جديد من المزامنة - أضف الغرفة للقائمة
          if (newRoomNumber.isNotEmpty) {
            affectedRoomNumbers.add(newRoomNumber);
          }
        }
      }

      // ✅ Wave 7 tighten: notify remote change from another device
      await RemoteChangeNotificationService.instance.onRemoteRecordApplied(
        entity: 'bookings',
        localUuid: (data['localUuid'] as String?) ?? '',
        remoteDeviceId: (data['deviceId'] as String?) ?? '',
        currentDeviceId: _currentDeviceId,
        lastModified: _asIntNullable(data['lastModified']),
      );
    }

    // المرحلة الأولى: معالجة الحجوزات مع تأجيل فشل FK/NOT NULL فقط.
    for (final doc in documents) {
      try {
        await applyBookingDoc(doc);
        processed++;
      } catch (e) {
        final errStr = e.toString();
        if (errStr.contains('FOREIGN KEY constraint failed') ||
            errStr.contains('NOT NULL constraint failed')) {
          _logger.debug(
            'Deferring booking ${doc.$id}: FK/NOT NULL constraint (missing parent e.g. room)',
            tag: 'SYNC',
          );
          deferred.add(doc);
        } else {
          _logger.warning('Failed to sync booking ${doc.$id}: $e', tag: 'SYNC');
          failed.add('${doc.$id}: $e');
        }
      }
    }

    // المرحلة الثانية: إعادة محاولة المؤجلة بعد اكتمال الدفعة — قد يكون
    // الأب وصل ضمن نفس الدفعة أو أُنشئ أثناء المرحلة الأولى.
    if (deferred.isNotEmpty) {
      _logger.info(
        'Retrying ${deferred.length} deferred bookings',
        tag: 'SYNC',
      );
      for (final doc in deferred) {
        try {
          await applyBookingDoc(doc);
          processed++;
        } catch (e) {
          _logger.warning(
            'Failed to sync deferred booking ${doc.$id}: $e',
            tag: 'SYNC',
          );
          failed.add('${doc.$id}: $e');
        }
      }
    }

    // ✅ (2026-11-02) إصلاح فقدان صامت (السبب الجذري لتقرير «زر سحب
    // التغييرات لم يسحب الحجوزات»): المحرك يثبّت مؤشر مجموعة bookings
    // على أقصى $updatedAt للمستندات المُحضّرة — لا المطبّقة بنجاح. أي
    // حجز فشل تطبيقه هنا كان يفلت من كل دلتا لاحقة ($updatedAt < المؤشر)
    // إلى الأبد. الرمي أدناه يضع bookings في failedCollections → لا يتقدّم
    // مؤشرها → تُعاد محاولة سحبها في الدورة التالية (عند وصول الأب
    // المفقود — الغرفة غالباً لأن rooms تُسحب قبل bookings).
    if (failed.isNotEmpty) {
      throw StateError(
        'bookings: ${failed.length} document(s) failed to apply — '
        'checkpoint must not advance past them; will retry next cycle. '
        'First: ${failed.take(3).join(' | ')}',
      );
    }

    // ✅ إعادة حساب حالة الإشغال للغرف المتأثرة فقط (تحسين الأداء)
    if (affectedRoomNumbers.isNotEmpty) {
      try {
        for (final roomNumber in affectedRoomNumbers) {
          await _refreshSingleRoomOccupancy(roomNumber);
        }
        _logger.debug(
          '🔄 تم تحديث حالة ${affectedRoomNumbers.length} غرفة متأثرة بتغييرات الحجوزات',
          tag: 'SYNC',
        );
      } catch (e) {
        _logger.warning('⚠️ فشل تحديث حالة الغرف المتأثرة: $e', tag: 'SYNC');
      }
    }

    return processed;
  }

  /// ✅ (2026-11-02) جسر اختباري — نفس نمط [applyBookingNightsForTesting]:
  /// الكود الإنتاجي نفسه بلا محاكاة، لاختبار عقد «فشل تطبيق حجز لا يتخطاه
  /// المؤشر» (درع انحدار فقدان bookings الصامت — انظر
  /// bookings_pull_checkpoint_regression_test.dart).
  @visibleForTesting
  Future<int> syncBookingsForTesting(List<models.Document> documents) =>
      _syncBookings(documents);

  /// يختبر غلاف السحب الإنتاجي الذي يعزل السجلات القديمة بلا localUuid قبل
  /// تمريرها إلى محول الكيان. لا يستخدم `$id` كهوية ولا يغيّر payload.
  @visibleForTesting
  Future<int> applyPullDocumentsWithIdentityGuardForTesting({
    required String entity,
    required List<models.Document> documents,
    required Future<int> Function(List<models.Document>) apply,
  }) => _applyPullDocumentsWithIdentityGuard(entity, apply, documents);

  /// ✅ (2026-11-03) جسور اختبارية — نفس نمط [syncBookingsForTesting]:
  /// الكود الإنتاجي نفسه بلا محاكاة، لاختبار عقد «فشل تطبيق المستند لا
  /// يتخطاه المؤشر» المعمَّم على بقية الكيانات (انظر
  /// silent_loss_checkpoint_regression_test.dart).
  @visibleForTesting
  Future<int> syncBookingNotesForTesting(List<models.Document> documents) =>
      _syncBookingNotes(documents);

  @visibleForTesting
  Future<int> syncSalaryCyclesForTesting(List<models.Document> documents) =>
      _syncSalaryCycles(documents);

  /// ✅ (2026-11-03) جسور اختبارية — نفس نمط [syncBookingsForTesting]:
  /// الكود الإنتاجي نفسه بلا محاكاة، لتعميم عقد «فشل تطبيق المستند لا
  /// يتخطاه المؤشر» على الكيانات التسعة المتبقية (انظر
  /// silent_loss_remaining_entities_regression_test.dart).
  @visibleForTesting
  Future<int> syncExpensesForTesting(List<models.Document> documents) =>
      _syncExpenses(documents);

  @visibleForTesting
  Future<int> syncGuestInfosForTesting(List<models.Document> documents) =>
      _syncGuestInfos(documents);

  /// جسر بلا شبكة لاختبار رفع guest_infos من عنصر outbox عبر المعالج الفعلي.
  @visibleForTesting
  Future<bool> processGuestInfoEntryForTesting(OutboxData entry) =>
      _processGuestInfoEntry(entry);

  @visibleForTesting
  Future<int> syncBlacklistForTesting(List<models.Document> documents) =>
      _syncBlacklist(documents);

  @visibleForTesting
  Future<int> syncInventoryItemsForTesting(List<models.Document> documents) =>
      _syncInventoryItems(documents);

  @visibleForTesting
  Future<int> syncShiftNotesForTesting(List<models.Document> documents) =>
      _syncShiftNotes(documents);

  @visibleForTesting
  Future<int> syncCashTransactionsForTesting(List<models.Document> documents) =>
      _syncCashTransactions(documents);

  @visibleForTesting
  Future<int> syncPriceAdjustmentsForTesting(List<models.Document> documents) =>
      _syncPriceAdjustments(documents);

  @visibleForTesting
  Future<int> syncAuditLogsForTesting(List<models.Document> documents) =>
      _syncAuditLogs(documents);

  @visibleForTesting
  Future<int> syncPaymentVoidsForTesting(List<models.Document> documents) =>
      _syncPaymentVoids(documents);

  @visibleForTesting
  Future<int> syncPaymentsForTesting(List<models.Document> documents) =>
      _syncPayments(documents);

  /// ✅ إعادة حساب حالة إشغال غرفة واحدة بناءً على الحجوزات النشطة
  /// يستخدم RoomsRepository لضمان تحديث version و lastModified
  Future<void> _refreshSingleRoomOccupancy(String roomNumber) async {
    try {
      // التحقق من وجود حجز نشط للغرفة
      final activeBooking = await _bookingsRepository.getActiveBookingForRoom(
        roomNumber,
      );

      final room =
          await (database.select(database.rooms)
                ..where((r) => r.roomNumber.equals(roomNumber))
                ..limit(1))
              .getSingleOrNull();

      if (room == null || room.deletedAt != null) return;

      final shouldBeOccupied = activeBooking != null;
      final isCurrentlyOccupied = StatusUtils.isRoomOccupied(room.status);
      final isCurrentlyAvailable = StatusUtils.isRoomAvailable(room.status);

      if (shouldBeOccupied && !isCurrentlyOccupied) {
        await _roomsRepository.updateByRoomNumber(
          roomNumber,
          status: StatusUtils.roomStatusForOccupancy(true),
          originIsServer: true,
        );
      } else if (!shouldBeOccupied && !isCurrentlyAvailable) {
        await _roomsRepository.updateByRoomNumber(
          roomNumber,
          status: StatusUtils.roomStatusForOccupancy(false),
          originIsServer: true,
        );
      }
    } catch (e) {
      _logger.warning('⚠️ فشل تحديث حالة الغرفة $roomNumber: $e', tag: 'SYNC');
    }
  }

  Future<int> _syncEmployees(List<models.Document> documents) async {
    if (documents.isEmpty) return 0;
    var processed = 0;
    // ✅ (2026-11-03) درع فقدان صامت — انظر الرمي قبل return أدناه.
    final failed = <String>[];

    // ✅ تحسين أداء: batch lookup — جلب كل الموظفين المحليين مرة واحدة
    final uuids = documents
        .map((doc) {
          final data = Map<String, dynamic>.from(doc.data);
          data['localUuid'] ??= doc.$id;
          return (data['localUuid'] as String?) ?? '';
        })
        .where((u) => u.isNotEmpty)
        .toList();

    final existingEmployees = uuids.isNotEmpty
        ? {
            for (final e in await (database.select(
              database.employees,
            )..where((e) => e.localUuid.isIn(uuids))).get())
              e.localUuid: e,
          }
        : <String, Employee>{};

    for (final doc in documents) {
      try {
        final data = Map<String, dynamic>.from(doc.data);
        data['localUuid'] ??= doc.$id;

        // ✅ تخطي التحديث إذا كانت البيانات البعيدة مطابقة للمحلية
        final localUuid = (data['localUuid'] as String?) ?? '';
        final existing = existingEmployees[localUuid];
        if (!(await _isRemoteDataNewer(
          data,
          existing?.lastModified,
          localDeletedAt: existing?.deletedAt,
          remoteUpdatedAtSec: _extractUpdatedAtSec(doc),
          localVectorClock: existing?.vectorClock,
          entityName: 'employees',
          localUuid: localUuid,
          // ✅ FIX: تمرير localData لتمكين SmartConflictResolver (3-way merge).
          localData: existing?.toJson(),
        )).shouldApplyRemote) {
          continue;
        }

        // ✅ تخزين remote id كـ serverId — يسمح بحل FK عبر الأجهزة
        // salary_withdrawals و salary_cycles يستخدمان employeeId البعيد
        // الذي يساوي id الموظف على جهاز المصدر. بتخزينه في serverId
        // يمكن حل FK بالبحث عن serverId = remoteEmployeeId
        final remoteId = _asIntSafe(data, 'id');
        if (remoteId != null && data['serverId'] == null) {
          data['serverId'] = remoteId;
        }

        await _adapterRegistry.employees.upsertFromJson(
          data,
          src: Source.appwrite,
        );
        // ✅ Wave 7: notify remote change from another device
        await RemoteChangeNotificationService.instance.onRemoteRecordApplied(
          entity: 'employees',
          localUuid: (data['localUuid'] as String?) ?? '',
          remoteDeviceId: (data['deviceId'] as String?) ?? '',
          currentDeviceId: _currentDeviceId,
          lastModified: _asIntNullable(data['lastModified']),
        );
        processed++;
      } catch (e) {
        _logger.warning('Failed to sync employee ${doc.$id}: $e', tag: 'SYNC');
        failed.add('${doc.$id}: $e');
      }
    }

    // ✅ (2026-11-03) موظف فشل تطبيقه لا يُتخطى: employees أب FK لكل
    // كيانات الرواتب (cycles/payments/withdrawals) — ابتلاعه كان يتركها
    // يتيمة نهائياً. الرمي يجعل failedCollections يظهر والمؤشر ينتظر.
    if (failed.isNotEmpty) {
      throw StateError(
        'employees: ${failed.length} document(s) failed to apply — '
        'checkpoint must not advance past them; will retry next cycle. '
        'First: ${failed.take(3).join(' | ')}',
      );
    }
    return processed;
  }

  Future<int> _syncExpenses(List<models.Document> documents) async {
    if (documents.isEmpty) return 0;
    documents = _collapseDuplicateRemoteDocuments(
      documents,
      entity: 'expenses',
    );
    if (documents.isEmpty) return 0;
    var processed = 0;

    // ✅ تحسين أداء: batch lookup
    final uuids = documents
        .map((doc) {
          final data = Map<String, dynamic>.from(doc.data);
          data['localUuid'] ??= doc.$id;
          return (data['localUuid'] as String?) ?? '';
        })
        .where((u) => u.isNotEmpty)
        .toList();

    final existingExpenses = uuids.isNotEmpty
        ? {
            for (final e in await (database.select(
              database.expenses,
            )..where((e) => e.localUuid.isIn(uuids))).get())
              e.localUuid: e,
          }
        : <String, Expense>{};

    // ✅ (2026-11-03) درع فقدان صامت — انظر الرمي قبل return أدناه.
    final failed = <String>[];

    for (final doc in documents) {
      try {
        final data = Map<String, dynamic>.from(doc.data);
        data['localUuid'] ??= doc.$id;

        // ✅ تخطي التحديث إذا كانت البيانات البعيدة مطابقة للمحلية
        final localUuid = (data['localUuid'] as String?) ?? '';
        final existing = existingExpenses[localUuid];
        if (!(await _isRemoteDataNewer(
          data,
          existing?.lastModified,
          localDeletedAt: existing?.deletedAt,
          remoteUpdatedAtSec: _extractUpdatedAtSec(doc),
          localVectorClock: existing?.vectorClock,
          entityName: 'expenses',
          localUuid: localUuid,
          // ✅ FIX: تمرير localData لتمكين SmartConflictResolver (3-way merge).
          localData: existing?.toJson(),
        )).shouldApplyRemote) {
          continue;
        }

        // ✅ (2026-09-19) إصلاح فجوة employee_uuid لمصروفات الرواتب:
        // سابقاً كان relatedId البعيد (معرف الموظف على جهاز الإنشاء) يُخزّن
        // كما هو — فيشير إلى موظف مختلف أو سجل يتيم على هذا الجهاز.
        // الآن: إن وُجد employeeUuid نعيد تعيين relatedId للمعرف المحلي
        // الصحيح للموظف (نفس نمط salary_withdrawals ثلاثي المستويات،
        // لكن هنا UUID هو المستوى الأول والوحيد الموثوق عبر الأجهزة).
        final expenseEmployeeUuid =
            (data['employeeUuid'] as String?) ??
            (data['employee_uuid'] as String?);
        final remoteRelatedId = _asIntSafe(data, 'relatedId');
        if (expenseEmployeeUuid != null &&
            expenseEmployeeUuid.isNotEmpty &&
            _isSalaryExpenseType(
              (data['expenseType'] as String?) ??
                  (data['expense_type'] as String?) ??
                  '',
            )) {
          final linkedEmployee =
              await (database.select(database.employees)
                    ..where((e) => e.localUuid.equals(expenseEmployeeUuid))
                    ..limit(1))
                  .getSingleOrNull();
          if (linkedEmployee != null) {
            data['relatedId'] = linkedEmployee.id;
          }
          // إن لم يوجد الموظف محلياً بعد: نترك relatedId كما ورد —
          // _relinkOrphanSalaryExpenses سيعالجه بعد وصول الموظفين
          // (الموظفون يُزامَنون قبل المصروفات في ترتيب السحب).
          // مرجع تشخيصي فقط:
          if (linkedEmployee == null && remoteRelatedId != null) {
            _logger.debug(
              '⏳ مصروف راتب $localUuid بانتظار وصول الموظف '
              'uuid=$expenseEmployeeUuid — سيُعاد ربطه لاحقاً',
              tag: 'SYNC',
            );
          }
        }

        await _adapterRegistry.expenses.upsertFromJson(
          data,
          src: Source.appwrite,
        );
        // ✅ Wave 7: notify remote change from another device
        await RemoteChangeNotificationService.instance.onRemoteRecordApplied(
          entity: 'expenses',
          localUuid: (data['localUuid'] as String?) ?? '',
          remoteDeviceId: (data['deviceId'] as String?) ?? '',
          currentDeviceId: _currentDeviceId,
          lastModified: _asIntNullable(data['lastModified']),
        );
        processed++;
      } catch (e) {
        _logger.warning('Failed to sync expense ${doc.$id}: $e', tag: 'SYNC');
        failed.add('${doc.$id}: $e');
      }
    }

    // ✅ (2026-11-03) عقد «لا يتقدّم المؤشر فوق الفشل» (تعميم 724610cf):
    // المصروف سجل مالي — فشل تطبيقه مع تقدّم مؤشر expenses يعني فقدانه
    // من كل دلتا لاحقة بلا أثر (نجاح زائف في الواجهة). الفشل المرئي
    // أفضل من الفقدان الصامت؛ يُعاد سحبه في الدورة التالية.
    if (failed.isNotEmpty) {
      throw StateError(
        'expenses: ${failed.length} document(s) failed to apply — '
        'checkpoint must not advance past them; will retry next cycle. '
        'First: ${failed.take(3).join(' | ')}',
      );
    }
    return processed;
  }

  Future<int> _syncPayments(List<models.Document> documents) async {
    if (documents.isEmpty) return 0;
    documents = _collapseDuplicateRemoteDocuments(
      documents,
      entity: 'payments',
    );
    if (documents.isEmpty) return 0;
    var processed = 0;
    final deferred = <models.Document>[];
    // ✅ (2026-11-03) درع فقدان صامت — انظر الرمي قبل return أدناه.
    final failed = <String>[];
    final affectedBookingIds = <int>{};

    // المرحلة الأولى: معالجة الدفعات
    for (final doc in documents) {
      try {
        final data = Map<String, dynamic>.from(doc.data);
        data['localUuid'] ??= doc.$id;
        // ✅ إصلاح #2-B: تخزين $id الحقيقي كـ serverId عند السحب.
        // في الحالات النادرة التي يُنشأ فيها مستند على Appwrite بـ $id مختلف
        // عن localUuid (مثلاً من خدمة النسخ الاحتياطي الشامل التي تستخدم
        // ID.unique() عند غياب localUuid)، يضيع $id الحقيقي بعد السحب لأن
        // `??=` لا يتجاوز السمة الموجودة. حفظه كـ serverId يتيح للدفع اللاحق
        // مخاطبة المستند الصحيح. هذا إجراء وقائي — راجع payload_mapper.dart
        // الذي يرسل localUuid كسمة لكن يستخدم serverId للمعرّف الفعلي عند
        // توفره. (نفس نمط الموظفين في _syncEmployees.)
        data['serverId'] ??=
            _asIntSafe(data, 'id') ?? _asIntSafe(data, 'serverId');
        // ملاحظة: $id نصي (UUID)، لكن serverId في المخطط Int. لذا نُسجّله
        // فقط إذا كان رقمياً (نادر). للمعرّفات النصية، يبقى localUuid هو
        // المرجع. هذا لا يضر — الـ adapter يتعامل مع serverId الغائب.

        // ✅ P0: resolveRefs هو الحارس الوحيد قبل إدخال دفعة بعيدة.
        // لا نسمح بإدخال دفعة بحجز null؛ نحفظ payload كاملاً في pending_links.
        final refs = await _adapterRegistry.payments.adapter.resolveRefs(
          database,
          data,
          src: Source.appwrite,
        );
        final localUuid = (data['localUuid'] as String?) ?? '';
        if (refs.shouldSkip) {
          await _pendingLinks.recordUnresolved(
            entity: 'payments',
            localUuid: localUuid,
            parentEntity: 'bookings',
            parentUuid:
                refs.bookingUuidCache ??
                data['bookingUuidCache']?.toString() ??
                data['booking_uuid_cache']?.toString(),
            payload: data,
            reason: refs.skipReason ?? 'payment booking unresolved',
          );
          _logger.debug(
            'Deferring payment ${doc.$id}: ${refs.skipReason}',
            tag: 'SYNC_PENDING',
          );
          continue;
        }

        // ✅ إصلاح: التحقق من الحذف الناعم + عدم تجاوز البيانات المحلية الأحدث
        final existingPayment = await _getPaymentByLocalUuid(localUuid);

        // منع إعادة إحياء السجلات المحذوفة softly
        if (existingPayment != null && existingPayment.deletedAt != null) {
          final remoteDeletedAt =
              _asIntNullable(data['deletedAt']) ??
              _asIntNullable(data['deleted_at']);
          if (remoteDeletedAt == null) {
            // السجل محذوف محلياً لكن البعيد غير محذوف — نرفض الإحياء
            _logger.debug(
              'Skipping payment ${doc.$id}: locally soft-deleted, refusing revival',
              tag: 'SYNC',
            );
            processed++;
            continue;
          }
          // كلاهما محذوف — نسمح بالتحديث إذا كان البعيد أحدث
        }

        // Financial immutability: if local payment exists and is newer, keep local
        // ✅ إصلاح حرج: نستخدم $updatedAt كـ fallback عند غياب lastModified البعيد
        // (المستندات القديمة قبل تثبيت التحديث). بدون هذا، incomingLastModified=0
        // ويتخطى كل التحديثات حتى لو كانت بعيدة وأحدث.
        final incomingLastModified =
            _asIntNullable(data['lastModified']) ??
            _extractUpdatedAtSec(doc) ??
            0;
        if (existingPayment != null &&
            existingPayment.lastModified >= incomingLastModified) {
          // A stale/equal cloud snapshot must not replace the immutable local
          // payment, but it can confirm the stable booking UUID. Repair only
          // the device-local numeric FK when both UUID caches agree; never
          // overwrite any UUID or financial value from this path.
          final localBookingUuid = existingPayment.bookingUuidCache;
          if (refs.bookingLocalId != null &&
              localBookingUuid != null &&
              localBookingUuid.isNotEmpty &&
              localBookingUuid == refs.bookingUuidCache &&
              existingPayment.bookingLocalId != refs.bookingLocalId) {
            final previousBookingId = existingPayment.bookingLocalId;
            if (previousBookingId != null) {
              affectedBookingIds.add(previousBookingId);
            }
            affectedBookingIds.add(refs.bookingLocalId!);
            await (database.update(
              database.payments,
            )..where((payment) => payment.id.equals(existingPayment.id))).write(
              PaymentsCompanion(
                bookingLocalId: drift.Value(refs.bookingLocalId),
              ),
            );
            _logger.info(
              'Repaired local payment booking FK from stable UUID '
              '(payment=$localUuid, old=$previousBookingId, '
              'new=${refs.bookingLocalId}); preserved payment payload',
              tag: 'SYNC',
            );
          }
          _logger.debug(
            'Skipping payment ${doc.$id}: local is newer or equal '
            '(financial immutability, local=${existingPayment.lastModified} '
            '>= remote=$incomingLastModified)',
            tag: 'SYNC',
          );
          processed++;
          continue;
        }

        if (existingPayment?.bookingLocalId != null) {
          affectedBookingIds.add(existingPayment!.bookingLocalId!);
        }
        if (refs.bookingLocalId != null) {
          affectedBookingIds.add(refs.bookingLocalId!);
        }

        await _adapterRegistry.payments.upsertFromJson(
          data,
          src: Source.appwrite,
        );
        await _reconcilePaymentWithLocalVoids(localUuid);
        // ✅ Wave 7: notify remote change from another device
        await RemoteChangeNotificationService.instance.onRemoteRecordApplied(
          entity: 'payments',
          localUuid: (data['localUuid'] as String?) ?? '',
          remoteDeviceId: (data['deviceId'] as String?) ?? '',
          currentDeviceId: _currentDeviceId,
          lastModified: _asIntNullable(data['lastModified']),
        );
        processed++;
      } catch (e) {
        // ✅ تأجيل الدفعة فقط إذا كان الخطأ FOREIGN KEY أو NOT NULL constraint
        // (بيانات مفقودة مثل bookingLocalId) — لا نشمل 'constraint failed' عام
        // لأنه يطابق UNIQUE و CHECK أيضاً ويؤدي لتأجيل خاطئ لسجلات مكررة
        final errStr = e.toString();
        if (errStr.contains('FOREIGN KEY constraint failed') ||
            errStr.contains('NOT NULL constraint failed')) {
          _logger.debug(
            'Deferring payment ${doc.$id}: FK/NOT NULL constraint (missing booking)',
            tag: 'SYNC',
          );
          deferred.add(doc);
        } else {
          _logger.warning('Failed to sync payment ${doc.$id}: $e', tag: 'SYNC');
          failed.add('${doc.$id}: $e');
        }
      }
    }

    // المرحلة الثانية: إعادة محاولة الدفعات المؤجلة
    if (deferred.isNotEmpty) {
      _logger.info(
        'Retrying ${deferred.length} deferred payments after all bookings synced',
        tag: 'SYNC',
      );

      for (final doc in deferred) {
        try {
          final data = Map<String, dynamic>.from(doc.data);
          data['localUuid'] ??= doc.$id;
          final refs = await _adapterRegistry.payments.adapter.resolveRefs(
            database,
            data,
            src: Source.appwrite,
          );
          if (refs.shouldSkip) {
            await _pendingLinks.recordUnresolved(
              entity: 'payments',
              localUuid: (data['localUuid'] as String?) ?? doc.$id,
              parentEntity: 'bookings',
              parentUuid:
                  refs.bookingUuidCache ??
                  data['bookingUuidCache']?.toString() ??
                  data['booking_uuid_cache']?.toString(),
              payload: data,
              reason: refs.skipReason ?? 'payment booking unresolved on retry',
            );
            continue;
          }
          if (refs.bookingLocalId != null) {
            affectedBookingIds.add(refs.bookingLocalId!);
          }
          final localUuid = (data['localUuid'] as String?) ?? '';
          await _adapterRegistry.payments.upsertFromJson(
            data,
            src: Source.appwrite,
          );
          await _reconcilePaymentWithLocalVoids(localUuid);
          // ✅ Wave 7: notify remote change from another device
          await RemoteChangeNotificationService.instance.onRemoteRecordApplied(
            entity: 'payments',
            localUuid: localUuid,
            remoteDeviceId: (data['deviceId'] as String?) ?? '',
            currentDeviceId: _currentDeviceId,
            lastModified: _asIntNullable(data['lastModified']),
          );
          processed++;
        } catch (e) {
          _logger.warning(
            'Failed to sync deferred payment ${doc.$id} after retry: $e',
            tag: 'SYNC',
          );
          failed.add('${doc.$id}: $e');
        }
      }
    }

    // ✅ لحظة حساب موحدة (توقيت الفندق) لكل عمليات إعادة الاشتقاق بعد
    // سحب الدفعات — كل الحجوزات المتأثرة تُحسب على نفس اللحظة.
    final calcMoment = HotelTimeEngine.calculationMoment();
    for (final bookingId in affectedBookingIds) {
      try {
        await _bookingsRepository.derivedFields.refreshForBookingId(
          bookingId,
          now: calcMoment,
          enqueueOutbox: false,
        );
      } catch (e) {
        _logger.warning(
          'Failed to refresh derived fields for booking $bookingId after payment sync: $e',
          tag: 'SYNC',
        );
      }
    }

    // ✅ (2026-11-03) عقد «لا يتقدّم المؤشر فوق الفشل» (تعميم 724610cf):
    // دفعة فشلت تطبيقاً (غير FK) لا يجوز تخطيها بالمؤشر — إهمال مالي صامت.
    if (failed.isNotEmpty) {
      throw StateError(
        'payments: ${failed.length} document(s) failed to apply — '
        'checkpoint must not advance past them; will retry next cycle. '
        'First: ${failed.take(3).join(' | ')}',
      );
    }

    return processed;
  }

  Future<int> _syncDebts(List<models.Document> documents) async {
    if (documents.isEmpty) return 0;
    documents = _collapseDuplicateRemoteDocuments(documents, entity: 'debts');
    if (documents.isEmpty) return 0;
    var processed = 0;
    final deferred = <models.Document>[];
    // ✅ (2026-11-03) درع فقدان صامت — انظر الرمي قبل return أدناه.
    final failed = <String>[];

    // المرحلة الأولى: معالجة الديون
    for (final doc in documents) {
      try {
        final data = Map<String, dynamic>.from(doc.data);
        data['localUuid'] ??= doc.$id;

        // ✅ إصلاح: التحقق من الحذف الناعم + عدم تجاوز البيانات المحلية الأحدث
        final localUuid = (data['localUuid'] as String?) ?? '';
        final existingDebt = await _getDebtByLocalUuid(localUuid);

        // منع إعادة إحياء السجلات المحذوفة softly
        if (existingDebt != null && existingDebt.deletedAt != null) {
          final remoteDeletedAt =
              _asIntNullable(data['deletedAt']) ??
              _asIntNullable(data['deleted_at']);
          if (remoteDeletedAt == null) {
            // السجل محذوف محلياً لكن البعيد غير محذوف — نرفض الإحياء
            _logger.debug(
              'Skipping debt ${doc.$id}: locally soft-deleted, refusing revival',
              tag: 'SYNC',
            );
            processed++;
            continue;
          }
          // كلاهما محذوف — نسمح بالتحديث إذا كان البعيد أحدث
        }

        // Financial immutability: if local debt exists and is newer, keep local
        // ✅ إصلاح حرج: نستخدم $updatedAt كـ fallback عند غياب lastModified البعيد
        // (المستندات القديمة قبل تثبيت التحديث).
        final incomingLastModified =
            _asIntNullable(data['lastModified']) ??
            _extractUpdatedAtSec(doc) ??
            0;
        if (existingDebt != null &&
            existingDebt.lastModified >= incomingLastModified) {
          _logger.debug(
            'Skipping debt ${doc.$id}: local is newer or equal '
            '(financial immutability, local=${existingDebt.lastModified} '
            '>= remote=$incomingLastModified)',
            tag: 'SYNC',
          );
          processed++;
          continue;
        }

        await _adapterRegistry.debts.upsertFromJson(data, src: Source.appwrite);
        processed++;
      } catch (e) {
        // ✅ تأجيل الدين فقط إذا كان الخطأ FOREIGN KEY أو NOT NULL constraint
        final errStr = e.toString();
        if (errStr.contains('FOREIGN KEY constraint failed') ||
            errStr.contains('NOT NULL constraint failed')) {
          _logger.debug(
            'Deferring debt ${doc.$id}: FK/NOT NULL constraint (missing booking)',
            tag: 'SYNC',
          );
          deferred.add(doc);
        } else {
          _logger.warning('Failed to sync debt ${doc.$id}: $e', tag: 'SYNC');
          failed.add('${doc.$id}: $e');
        }
      }
    }

    // المرحلة الثانية: إعادة محاولة الديون المؤجلة
    if (deferred.isNotEmpty) {
      _logger.info(
        'Retrying ${deferred.length} deferred debts after all bookings synced',
        tag: 'SYNC',
      );

      for (final doc in deferred) {
        try {
          final data = Map<String, dynamic>.from(doc.data);
          data['localUuid'] ??= doc.$id;
          await _adapterRegistry.debts.upsertFromJson(
            data,
            src: Source.appwrite,
          );
          // ✅ Wave 7: notify remote change from another device
          await RemoteChangeNotificationService.instance.onRemoteRecordApplied(
            entity: 'debts',
            localUuid: (data['localUuid'] as String?) ?? '',
            remoteDeviceId: (data['deviceId'] as String?) ?? '',
            currentDeviceId: _currentDeviceId,
            lastModified: _asIntNullable(data['lastModified']),
          );
          processed++;
        } catch (e) {
          _logger.warning(
            'Failed to sync deferred debt ${doc.$id} after retry: $e',
            tag: 'SYNC',
          );
          failed.add('${doc.$id}: $e');
        }
      }
    }

    // ✅ (2026-11-03) عقد «لا يتقدّم المؤشر فوق الفشل» (تعميم 724610cf):
    // دين فشل تطبيقاً لا يجوز تخطيه بالمؤشر — إهمال مالي صامت.
    if (failed.isNotEmpty) {
      throw StateError(
        'debts: ${failed.length} document(s) failed to apply — '
        'checkpoint must not advance past them; will retry next cycle. '
        'First: ${failed.take(3).join(' | ')}',
      );
    }

    return processed;
  }

  int _asInt(dynamic value, {int fallback = 0}) {
    final result = _asIntNullable(value);
    return result ?? fallback;
  }

  /// يحوّل timestamp القادم من Appwrite إلى ISO دون افتراض نوع واحد.
  /// يدعم عقد integer الحالي والوثائق القديمة التي استخدمت ISO strings.
  String? _timestampToIso(dynamic value) {
    if (value is String && value.isNotEmpty) {
      return value;
    }
    final epochSeconds = _asIntNullable(value);
    if (epochSeconds == null) return null;
    return DateTime.fromMillisecondsSinceEpoch(
      epochSeconds * 1000,
      isUtc: true,
    ).toIso8601String();
  }

  /// يحوّل timestamp رقميًا أو ISO إلى epoch seconds.
  int? _timestampToEpochSeconds(dynamic value) {
    final numeric = _asIntNullable(value);
    if (numeric != null) return numeric;
    if (value is String && value.isNotEmpty) {
      final parsed = DateTime.tryParse(value);
      if (parsed != null) {
        return parsed.millisecondsSinceEpoch ~/ 1000;
      }
    }
    return null;
  }

  int? _asIntNullable(dynamic value) {
    if (value == null) {
      return null;
    }
    if (value is int) {
      return value;
    }
    if (value is num) {
      return value.toInt();
    }
    if (value is String && value.isNotEmpty) {
      final parsedInt = int.tryParse(value);
      if (parsedInt != null) {
        return parsedInt;
      }
      final parsedDouble = double.tryParse(value);
      if (parsedDouble != null) {
        return parsedDouble.toInt();
      }
    }
    return null;
  }

  /// ✅ تحويل آمن للقيمة الرقمية من Map — يتعامل مع int/double/num/String
  /// يُستخدم بدل `data['key'] as int?` الذي قد يرمي TypeError مع double
  int? _asIntSafe(Map<String, dynamic> data, String key) {
    final value = data[key];
    return _asIntNullable(value);
  }

  Future<int> _pushAllEntities({
    bool retryProcessingImmediately = false,
  }) async {
    // ✅ فحص الاتصال أولاً
    List<ConnectivityResult> connectivity = const <ConnectivityResult>[];
    try {
      connectivity = await Connectivity().checkConnectivity();
      if (connectivity.contains(ConnectivityResult.none)) {
        _logger.warning(
          '⚠️ لا يوجد اتصال بالإنترنت - تم تأجيل الرفع',
          tag: 'SYNC',
        );
        return 0;
      }
    } catch (_) {}

    // ✅ جديد: فحص circuit breaker قبل بدء الـ push. إذا كان مُفعّلاً بسبب
    // تكرار أخطاء 429، نُوقف push phase فوراً لتفادي إغراق الخادم بطلبات
    // إضافية. السجلات تبقى في outbox وتُعالج في المزامنة التالية.
    if (appwriteService.networkHelper.isCircuitBreakerActive) {
      final remaining = appwriteService.networkHelper.circuitBreakerRemaining;
      _logger.warning(
        '🔌 Circuit breaker مُفعّل — إيقاف push phase. '
        'المتبقي ${remaining?.inSeconds ?? 0}s',
        tag: 'SYNC',
      );
      return 0;
    }

    // ✅ إصلاح فقدان التغييرات العالقة: قبل بدء الرفع نُعيد أي سجلات عالقة
    // في 'processing' (من جلسة رفع سابقة انقطعت بسبب إنترنت بطيء أو إغلاق
    // التطبيق) وكذلك السجلات 'failed' إلى 'pending'، بحيث يلتقطها takeBatch
    // فعلياً. بدون هذا كان takeBatch (الذي يجلب 'pending' فقط) يتجاهلها،
    // فلا تُرفع أبداً رغم أن المستخدم يضغط "رفع التغييرات" مراراً.
    // الرفع مُسلسَل عبر قفل المزامنة، لذا لا توجد دفعة أخرى قيد المعالجة الآن.
    try {
      final reclaimed = await outboxDao.reclaimForPush(
        retryProcessingImmediately: retryProcessingImmediately,
      );
      if (reclaimed > 0) {
        _logger.info(
          '♻️ أُعيد $reclaimed سجل عالق/فاشل إلى pending قبل الرفع',
          tag: 'SYNC',
        );
      }
    } catch (e) {
      _logger.warning(
        '⚠️ فشلت استعادة السجلات العالقة قبل الرفع: $e',
        tag: 'SYNC',
      );
    }

    int totalProcessed = 0;
    int consecutiveFailures = 0;
    const int maxIterations = 500;
    int iterations = 0;
    final constrainedNetwork = _isConstrainedNetwork(connectivity);
    final networkMinBatchSize = constrainedNetwork ? 5 : 10;
    final networkMaxBatchSize = constrainedNetwork ? 25 : 100;
    final lowRamBatchCap = WeakDeviceOptimizer.instance.isWeakDevice
        ? WeakDeviceOptimizer.instance.syncBatchSize
        : networkMaxBatchSize;
    final maxBatchSize = lowRamBatchCap
        .clamp(networkMinBatchSize, networkMaxBatchSize)
        .toInt();
    final minBatchSize = networkMinBatchSize.clamp(1, maxBatchSize).toInt();
    final entryTimeout = Duration(seconds: constrainedNetwork ? 12 : 25);

    // ✅ تطبيق batchSize من SyncPerformanceOptimizer كنقطة بدء
    final optimizerBatchSize = _initialBatchSize.round();
    _adaptiveBatchSize = _adaptiveBatchSize
        .clamp(minBatchSize, maxBatchSize)
        .toDouble();
    // إذا اختلف optimizer عن القيمة الحالية بأكثر من 20%، حدّثها
    if ((optimizerBatchSize - _adaptiveBatchSize).abs() /
            (_adaptiveBatchSize.clamp(1, double.infinity)) >
        0.2) {
      _adaptiveBatchSize = optimizerBatchSize
          .clamp(minBatchSize, maxBatchSize)
          .toDouble();
    }

    while (true) {
      iterations++;
      if (iterations > maxIterations) {
        _logger.error(
          'Max iterations exceeded in _pushAllEntities',
          tag: 'SYNC',
        );
        break;
      }
      final batchSize = _adaptiveBatchSize.round();
      final entries = await outboxDao.takeBatch(
        batchSize,
        sources: const ['local'],
      );
      if (entries.isEmpty) {
        break;
      }

      int processedInBatch = 0;
      bool abortPush = false; // ✅ يُضبط عند تفعّل circuit breaker أو 429
      for (final entry in entries) {
        // ✅ جديد: فحص circuit breaker داخل الحلقة — إذا تفعّل في منتصف الدفعة
        // (مثلاً بعد عدة 429 متتالية)، نُوقف المعالجة فوراً ونترك بقية السجلات
        // في outbox للمزامنة التالية.
        if (appwriteService.networkHelper.isCircuitBreakerActive) {
          final remaining =
              appwriteService.networkHelper.circuitBreakerRemaining;
          _logger.warning(
            '🔌 Circuit breaker مُفعّل أثناء معالجة الدفعة — إيقاف فوري. '
            'المتبقي ${remaining?.inSeconds ?? 0}s. '
            'تُترك بقية السجلات في outbox.',
            tag: 'SYNC',
          );
          abortPush = true;
          break;
        }
        try {
          final success = await _processOutboxEntry(
            entry,
          ).timeout(entryTimeout);
          if (success) {
            // ✅ Dual-delivery: نضع علامة "مُسلّم للرئيسي" بدلاً من الحذف.
            // السجل يُحذف تلقائياً فقط إذا كان مُسلّماً للثانوي أيضاً.
            await outboxDao.markDeliveredToPrimary(
              entry.id,
              workerId: entry.processingWorker,
              processingPayloadVersion: entry.processingPayloadVersion,
            );
            processedInBatch++;
          }
        } catch (e) {
          // ✅ جديد: إذا كان الخطأ 429 rate limit، لا نضع علامة error على
          // السجل (سيعاد إرساله في المزامنة التالية). فقط نُسجّل تحذيراً.
          final isRateLimit =
              e is AppwriteException &&
              (e.code == 429 ||
                  (e.type ?? '').toLowerCase().contains('rate_limit'));
          if (isRateLimit) {
            _logger.warning(
              '🔌 429 rate limit على السجل ${entry.id} — '
              'سيُعاد إرساله في المزامنة التالية',
              tag: 'SYNC',
            );
            // لا نضع setError — السجل يبقى eligible للإعادة
            abortPush = true;
            break; // اخرج من حلقة الدفعة لتقليل الضغط على الخادم
          }
          if (e is TimeoutException) {
            final message =
                'Timeout processing entry ${entry.id} after ${entryTimeout.inSeconds}s';
            _logger.warning('⏱️ $message', tag: 'SYNC');
            await outboxDao.setError(
              entry.id,
              message,
              entry.attempts + 1,
              workerId: entry.processingWorker,
              processingPayloadVersion: entry.processingPayloadVersion,
            );
          } else {
            final message = 'Unexpected push error for entry ${entry.id}: $e';
            _logger.warning('⚠️ $message', tag: 'SYNC');
            await outboxDao.setError(
              entry.id,
              message,
              entry.attempts + 1,
              workerId: entry.processingWorker,
              processingPayloadVersion: entry.processingPayloadVersion,
            );
          }
        }
      }

      // ✅ إذا تفعّل circuit breaker أو حدث 429، أوقف الـ push بالكامل —
      // لا نريد جلب دفعة جديدة و Hammering الخادم.
      if (abortPush) {
        _logger.warning(
          '⛔ إيقاف _pushAllEntities بسبب rate limit — '
          'السجلات المتبقية تُعالج في المزامنة التالية',
          tag: 'SYNC',
        );
        break;
      }

      // Adaptive batch size
      if (processedInBatch == entries.length) {
        _adaptiveBatchSize = (_adaptiveBatchSize * 1.3)
            .clamp(minBatchSize, maxBatchSize)
            .toDouble();
        consecutiveFailures = 0;
      } else {
        _adaptiveBatchSize = (_adaptiveBatchSize * 0.6)
            .clamp(minBatchSize, maxBatchSize)
            .toDouble();
        consecutiveFailures++;
      }

      totalProcessed += processedInBatch;

      if (consecutiveFailures >= 3) {
        _logger.warning(
          '⛔ 3 دفعات فاشلة متتالية - إيقاف المزامنة',
          tag: 'SYNC',
        );
        break;
      }

      if (entries.length < batchSize) {
        break;
      }
    }
    return totalProcessed;
  }

  bool _isConstrainedNetwork(List<ConnectivityResult> connectivity) {
    if (connectivity.isEmpty) {
      return true;
    }
    if (connectivity.contains(ConnectivityResult.wifi) ||
        connectivity.contains(ConnectivityResult.ethernet)) {
      return false;
    }
    return true;
  }

  Future<bool> _processOutboxEntry(OutboxData entry) async {
    // ✅ (2026-11-04 — وثيقة §7.5/§8.2) حارس Tombstone: منع Outbox القديم
    // من إحياء سجل حذفته السحابة — التنفيذ في OutboxTombstoneGuard
    // (قابل للاختبار مستقلاً).
    if (entry.op != 'delete') {
      final superseded = await const OutboxTombstoneGuard()
          .supersedeIfStaleOverCloudTombstone(
            db: database,
            entity: entry.entity,
            localUuid: entry.localUuid,
            outboxRowId: entry.id,
            clientTs: entry.clientTs,
            op: entry.op,
          );
      if (superseded) {
        _logger.info(
          '🏷️ Outbox stale vs cloud tombstone: ${entry.entity}/${entry.localUuid} '
          '(clientTs=${entry.clientTs}) — superseded_by_cloud، '
          'لن يُرفع ولا يُحيي المحذوف',
          tag: 'SYNC',
        );
        return true; // عولج (لا يُعاد) — الحالة لا تُلتقط من takeBatch مجدداً
      }
    }

    // ✅ إصلاح حرج (2026-06-28): زيادة Vector Clock قبل الرفع
    // بدون هذا، يبقى vectorClock دائماً '{}' على Appwrite Cloud
    // مما يُعطل كشف التعارضات المتزامنة تماماً (يصبح النظام LWW فقط).
    String? _oldVcStr;
    final vectorClockDeviceId = AppwriteDeviceIdentity.fromIds(
      appwriteDeviceId: _currentDeviceId,
      localDeviceId: _deviceLocalUuid,
    );
    if (entry.op != 'delete' && vectorClockDeviceId != null) {
      _oldVcStr = await _readVectorClock(entry.entity, entry.localUuid);
      await _bumpVectorClockBeforePush(
        entry.entity,
        entry.localUuid,
        vectorClockDeviceId,
      );
    }

    try {
      switch (entry.entity) {
        case 'rooms':
          return await _processRoomEntry(entry);
        case 'bookings':
          return await _processBookingEntry(entry);
        case 'expenses':
          return await _processExpenseEntry(entry);
        case 'payments':
          return await _processPaymentEntry(entry);
        case 'salary_payments':
          return await _processSalaryPaymentEntry(entry);
        case 'cash_transactions':
          return await _processCashTransactionEntry(entry);
        case 'shift_notes':
          return await _processShiftNoteEntry(entry);
        case 'debts':
          return await _processDebtEntry(entry);
        case 'employees':
          return await _processEmployeeEntry(entry);
        case 'booking_notes':
          return await _processBookingNoteEntry(entry);
        case 'booking_nights':
          return await _processBookingNightEntry(entry);
        case 'salary_cycles':
          return await _processSalaryCycleEntry(entry);
        case 'booking_price_adjustments':
          return await _processBookingPriceAdjustmentEntry(entry);
        case 'guest_infos':
          return await _processGuestInfoEntry(entry);
        case 'salary_withdrawals':
          return await _processSalaryWithdrawalEntry(entry);
        case 'salary_carry_over_logs':
          return await _processSalaryCarryOverLogEntry(entry);
        case 'blacklist':
          return await _processBlacklistEntry(entry);
        case 'price_adjustments':
          return await _processPriceAdjustmentEntry(entry);
        case 'payment_voids':
          return await _processPaymentVoidEntry(entry);
        case 'audit_logs':
          return await _processAuditLogEntry(entry);
        case 'app_users':
          return await _processAppUserEntry(entry);
        case 'inventory_items':
          return await _processInventoryItemEntry(entry);
        case 'inventory_transactions':
          return await _processInventoryTransactionEntry(entry);
        default:
          _logger.warning(
            'Unknown outbox entity: ${entry.entity}',
            tag: 'SYNC',
          );
          return false;
      }
    } catch (error, stackTrace) {
      // ✅ استعادة VC القديم إذا فشل الرفع
      if (_oldVcStr != null && entry.op != 'delete') {
        try {
          await _writeVectorClock(entry.entity, entry.localUuid, _oldVcStr);
        } catch (_) {
          // فشل استعادة VC ليس خطأ قاتلاً
        }
      }

      final parsed = _errorHandler.handleError(
        error,
        context: 'push:${entry.entity}:${entry.op}',
        stackTrace: stackTrace,
      );
      final attempts = entry.attempts + 1;
      // Appwrite لا يستطيع قبول هذه الحمولة حتى مع اتصال سليم. لا نقص
      // النص ولا نعتبر الفشل نجاحاً؛ نعزل السجل مع إبقاء payload الخام
      // للمراجعة/الإصلاح اليدوي بدلاً من إعادة المحاولة بلا نهاية.
      if (_isPermanentValidationError(parsed.message)) {
        await outboxDao.setDead(
          entry.id,
          parsed.message,
          attempts,
          workerId: entry.processingWorker,
          processingPayloadVersion: entry.processingPayloadVersion,
        );
      } else {
        await outboxDao.setError(
          entry.id,
          parsed.message,
          attempts,
          workerId: entry.processingWorker,
          processingPayloadVersion: entry.processingPayloadVersion,
        );
        await outboxDao.markFailed([entry.id]);
      }
      return false;
    }
  }

  bool _isPermanentValidationError(String message) {
    final normalized = message.toLowerCase();
    return normalized.contains('string length') &&
        normalized.contains('configured limit');
  }

  Map<String, dynamic> _addIdempotencyKey(
    Map<String, dynamic> payload,
    OutboxData entry,
  ) {
    return {
      ...payload,
      'idempotencyKey':
          '${entry.entity}:${entry.op}:${entry.localUuid}:${entry.id}',
    };
  }

  /// تصفية الحمولة قبل الإرسال — إبقاء فقط الحقول الموجودة في مخطط Appwrite الفعلي
  /// ⚠️ هذا يمنع خطأ "Unknown attribute" نهائياً
  /// يضمن وجود UUID الحجز في حمولة السجل التابع (الأجهزة الأخرى تحل به فقط).
  /// [bookingUuidIndex] avoids one query per row during full pushes.
  Future<Map<String, dynamic>> _withBookingUuid(
    Map<String, dynamic> payload,
    int? bookingLocalId, {
    Map<int, String>? bookingUuidIndex,
  }) async {
    final existing = payload['bookingUuidCache'];
    if ((existing is String && existing.isNotEmpty) || bookingLocalId == null) {
      return payload;
    }
    if (bookingUuidIndex != null) {
      final uuid = bookingUuidIndex[bookingLocalId];
      if (uuid == null || uuid.isEmpty) return payload;
      return {...payload, 'bookingUuidCache': uuid};
    }
    final booking =
        await (database.select(database.bookings)
              ..where((b) => b.id.equals(bookingLocalId))
              ..limit(1))
            .getSingleOrNull();
    if (booking == null || booking.localUuid.isEmpty) return payload;
    return {...payload, 'bookingUuidCache': booking.localUuid};
  }

  Future<Map<int, String>> _loadBookingUuidIndex() async {
    final rows = await database.select(database.bookings).get();
    return {
      for (final b in rows)
        if (b.localUuid.isNotEmpty) b.id: b.localUuid,
    };
  }

  Map<String, dynamic> _filterPayload(
    String collectionId,
    Map<String, dynamic> payload,
  ) {
    final deviceId = AppwriteDeviceIdentity.fromIds(
      appwriteDeviceId: _currentDeviceId,
      localDeviceId: _deviceLocalUuid,
    );
    final normalized = AppwriteSyncUtils.normalizeDeviceIdInPayload(
      payload,
      fallbackDeviceId: deviceId,
    );
    return AppwriteSyncUtils.filterPayloadForCollection(
      collectionId,
      normalized,
    );
  }

  /// ✅ P0-5: القفل التفاؤلي (OCC) لكل الكيانات — واجهة مختصرة تستخدم
  /// اسم الكيان فقط وتحدد collectionId تلقائياً.
  /// يُرجع الحمولة النهائية، أو `null` = Cloud Wins — تخطَّ الدفع (§7.5).
  Future<Map<String, dynamic>?> _occPushCheck({
    required String entity,
    required String documentId,
    required Map<String, dynamic> localPayload,
  }) async {
    final collectionId = _entityToCollectionId(entity);
    if (collectionId == null) return localPayload;
    return _occCheckAndMerge(
      collectionId: collectionId,
      documentId: documentId,
      localPayload: localPayload,
      entity: entity,
    );
  }

  /// تحويل اسم الكيان إلى معرف مجموعة Appwrite
  String? _entityToCollectionId(String entity) {
    final map = <String, String>{
      'rooms': AppwriteConfig.roomsCollectionId,
      'bookings': AppwriteConfig.bookingsCollectionId,
      'payments': AppwriteConfig.paymentsCollectionId,
      'expenses': AppwriteConfig.expensesCollectionId,
      'debts': AppwriteConfig.debtsCollectionId,
      'employees': AppwriteConfig.employeesCollectionId,
      'booking_notes': AppwriteConfig.bookingNotesCollectionId,
      'booking_nights': AppwriteConfig.bookingNightsCollectionId,
      'cash_transactions': AppwriteConfig.cashTransactionsCollectionId,
      'shift_notes': AppwriteConfig.shiftNotesCollectionId,
      'salary_cycles': AppwriteConfig.salaryCyclesCollectionId,
      'salary_payments': AppwriteConfig.salaryPaymentsCollectionId,
      'salary_withdrawals': AppwriteConfig.salaryWithdrawalsCollectionId,
      'guest_infos': AppwriteConfig.guestInfosCollectionId,
      'blacklist': AppwriteConfig.blacklistCollectionId,
      'booking_price_adjustments':
          AppwriteConfig.bookingPriceAdjustmentsCollectionId,
      'price_adjustments': AppwriteConfig.priceAdjustmentsCollectionId,
      'payment_voids': AppwriteConfig.paymentVoidsCollectionId,
      'salary_carry_over_logs': 'salary_carry_over_logs',
      'audit_logs': AppwriteConfig.auditLogsCollectionId,
      'app_users': AppwriteConfig.appUsersCollectionId,
      'inventory_items': AppwriteConfig.inventoryItemsCollectionId,
      'inventory_transactions':
          AppwriteConfig.inventoryTransactionsCollectionId,
    };
    return map[entity];
  }

  /// ✅ P0-5: القفل التفاؤلي (OCC) — فحص النسخة البعيدة قبل الدفع
  ///
  /// قبل كل عملية update، نقرأ المستند البعيد ونتحقق:
  /// 1. إذا لم يكن موجوداً → نتابع الدفع العادي (create)
  /// 2. إذا كان موجوداً بنفس النسخة → نتابع الدفع العادي (لا تعارض)
  /// 3. إذا كان موجوداً بنسخة أحدث → تعارض! ✅ (وثيقة §7.5) **Cloud Wins**:
  ///    يُرفض الدفع المحلي المتقادم — لا يُكتب فوق السحابة (لا دمج حقول
  ///    ولا LWW)، تُعلَّم عمليات Outbox لهذا السجل `superseded_by_cloud`
  ///    ولا يُعاد رفعها، ونسخة السحابة تصل محلياً عبر السحب (هي المصدر).
  ///
  /// [collectionId] — معرف مجموعة Appwrite
  /// [documentId] — localUuid للمستند
  /// [localPayload] — الحمولة المحلية المراد دفعها
  /// [entity] — اسم الكيان (للتشخيص والتسجيل)
  ///
  /// يُرجع الحمولة النهائية للدفع، أو `null` إذا حُسم التعارض لصالح السحابة.
  /// أخطاء القراءة غير 404 تُرمى عمداً ليبقى Outbox قابلاً لإعادة المحاولة؛
  /// لا نرفع حمولة محلية إذا تعذر التحقق من النسخة الحالية في Appwrite.
  Future<Map<String, dynamic>?> _occCheckAndMerge({
    required String collectionId,
    required String documentId,
    required Map<String, dynamic> localPayload,
    required String entity,
  }) async {
    try {
      // 1) قراءة المستند البعيد
      final remoteDoc = await appwriteService.getDocument(
        collectionId: collectionId,
        documentId: documentId,
        suppressErrorLog: true,
      );
      final remoteData = Map<String, dynamic>.from(remoteDoc.data);

      // 2) استخراج النسخ المحلية والبعيدة
      final localVersion = (localPayload['version'] as int?) ?? 0;
      final remoteVersion = (remoteData['version'] as int?) ?? 0;

      // 3) إذا النسخة البعيدة <= المحلية → لا تعارض
      if (remoteVersion <= localVersion) {
        return localPayload;
      }

      // 4) تعارض! النسخة البعيدة أحدث → ✅ (وثيقة §7.5) **Cloud Wins**:
      //    نسخة Appwrite أحدث من التعديل المحلي المُرفوع — يُرفض الدفع
      //    المتقادم: لا يُكتب فوق السحابة (لا دمج 3-way ولا LWW)، وتُعلَّم
      //    عمليات Outbox لهذا السجل superseded_by_cloud ولا يُعاد رفعها.
      //    نسخة السحابة ستُطبَّق محلياً عبر السحب (هي المصدر النهائي).
      _logger.warning(
        '⚠️ OCC conflict (Cloud Wins): entity=$entity, uuid=$documentId, '
        'localVersion=$localVersion, cloudVersion=$remoteVersion → '
        'يُرفض الدفع المتقادم وتُعلَّم عمليات Outbox superseded_by_cloud',
        tag: 'OCC',
      );

      // أثر تشخيصي موحّد في sync_conflicts — لا يُستخدم لإعادة الإرسال.
      try {
        await _logConcurrentConflict(
          entity: entity,
          uuid: documentId,
          conflictType: 'remote_version_newer',
          resolution: 'cloud_wins_remote_version',
          localVc:
              (localPayload['vectorClock'] as String?) ??
              (localPayload['vector_clock'] as String?) ??
              '{}',
          remoteVc:
              (remoteData['vectorClock'] as String?) ??
              (remoteData['vector_clock'] as String?) ??
              '{}',
          localLastModified: (localPayload['lastModified'] as int?) ?? 0,
          remoteLastModified: (remoteData['lastModified'] as int?) ?? 0,
          localData: localPayload,
          remoteData: remoteData,
        );
      } catch (_) {}

      await _supersedeConflictingOutboxOps(entity, documentId);

      try {
        await _ancestorCacheDao.saveAncestor(
          entity: entity,
          localUuid: documentId,
          data: remoteData,
        );
      } catch (_) {}

      // `null` = تخطَّ الدفع — العملية حُسمت لصالح نسخة السحابة.
      return null;
    } on AppwriteException catch (e) {
      // نسمح بالإنشاء فقط عند document_not_found الصريح؛ 404 لمجموعة/قاعدة
      // أو صلاحية/مسار غير صحيح ليس دليلاً على أن المستند جديد.
      // أي خطأ آخر يجعل حالة الخادم مجهولة، لذا نفشل مغلقاً ونبقي Outbox للمحاولة.
      if (e.code == 404 && e.type == 'document_not_found') {
        // مستند جديد — سلوك متوقع
        return localPayload;
      }
      // فشل شبكة/قراءة — لا نعرف حالة الخادم الحقيقية
      _logger.warning(
        '⚠️ OCC check failed (network/error): entity=$entity, uuid=$documentId, '
        'code=${e.code}, message=${e.message} — failing closed; '
        'Outbox must retry after the remote state can be checked',
        tag: 'OCC',
      );
      rethrow;
    } catch (e) {
      // أخطاء غير AppwriteException: حالة السحابة غير معروفة، لذا fail closed.
      _logger.warning(
        '⚠️ OCC check failed (unexpected): entity=$entity, uuid=$documentId, '
        'error=$e — failing closed; Outbox must retry',
        tag: 'OCC',
      );
      rethrow;
    }
  }

  Future<bool> _processRoomEntry(OutboxData entry) async {
    if (entry.op == 'delete') {
      // ✅ Sync Safety Wave 4 (2026-08-12): Durable tombstone بدلاً من hard delete.
      // قبل هذا، كان الكود يدعو `deleteRoom` التي تُنفذ hard delete على Appwrite.
      // هذا يعني أن الأجهزة الأخرى لن تكتشف الحذف عبر pull (المستند اختفى) →
      // resurrection على الأجهزة offline.
      //
      // الآن: نُنفّذ upsert مع `deletedAt = now` كـ durable tombstone. الأجهزة
      // الأخرى تسحب هذا الـ tombstone عبر delta sync وتطبّق الحذف محلياً.
      //
      // لا يوجد hard-delete fallback: إذا تعذر رفع tombstone يجب أن تفشل
      // العملية وتبقى قابلة لإعادة المحاولة، وإلا قد تعيد الأجهزة offline السجل.
      await _pushTombstone(
        entity: 'rooms',
        localUuid: entry.localUuid,
        entry: entry,
      );
      return true;
    }
    final room = await _getRoomByLocalUuid(entry.localUuid);
    if (room == null) {
      // ✅ الكيان محذوف محلياً فعلياً — لكن نُنفّذ tombstone على الخادم
      // بدلاً من hard delete (لتمكين الأجهزة الأخرى من اكتشاف الحذف). إذا
      // فشل الرفع، نترك الاستثناء يصل إلى معالج Outbox لتسجيل الفشل وإعادة
      // المحاولة؛ hard delete هنا قد يسبب إحياء السجل على جهاز غير متصل.
      await _pushTombstone(
        entity: 'rooms',
        localUuid: entry.localUuid,
        entry: entry,
      );
      return true;
    }
    final payload = _roomToRemote(room);
    final occPayload = await _occPushCheck(
      entity: 'rooms',
      documentId: room.localUuid,
      localPayload: payload,
    );
    // ✅ (وثيقة §7.5) Cloud Wins: نسخة السحابة أحدث — لا يُرفع المتقادم؛
    // العملية عُلّمت superseded_by_cloud والنسخة السحابية ستصل عبر السحب.
    if (occPayload == null) return true;

    try {
      await appwriteService.upsertRoom(
        room.localUuid,
        _filterPayload('rooms', _addIdempotencyKey(occPayload, entry)),
      );
    } catch (e) {
      // ✅ إذا فشل الرفع بسبب حقل idempotencyKey غير موجود، نُعيد المحاولة بدونه
      if (e.toString().contains('attribute_not_found') ||
          e.toString().contains('Property not found') ||
          e.toString().contains('invalid_attribute') ||
          e.toString().contains('idempotencyKey')) {
        _logger.warning(
          '⚠️ إعادة محاولة رفع الغرفة بدون idempotencyKey: $e',
          tag: 'SYNC',
        );
        await appwriteService.upsertRoom(
          room.localUuid,
          _filterPayload('rooms', occPayload), // بدون idempotencyKey
        );
      } else {
        rethrow;
      }
    }
    return true;
  }

  Future<bool> _processBookingEntry(OutboxData entry) async {
    if (entry.op == 'delete') {
      // ✅ Wave 5 (2026-08-12): durable tombstone بدلاً من hard delete.
      return _handleDeleteOp(
        entity: 'bookings',
        entry: entry,
        hardDeleteFallback: () =>
            appwriteService.deleteBooking(entry.localUuid),
      );
    }
    final booking = await _getBookingByLocalUuid(entry.localUuid);
    if (booking == null) {
      // ✅ الكيان محذوف محلياً — ارفع tombstone بدلاً من hard delete.
      return _handleDeleteOp(
        entity: 'bookings',
        entry: entry,
        hardDeleteFallback: () =>
            appwriteService.deleteBooking(entry.localUuid),
      );
    }
    final payload = _bookingToRemote(booking);

    // ✅ P0-5: OCC check — فحص النسخة البعيدة قبل الدفع
    final occPayload = await _occCheckAndMerge(
      collectionId: AppwriteConfig.bookingsCollectionId,
      documentId: booking.localUuid,
      localPayload: payload,
      entity: 'bookings',
    );
    // ✅ (وثيقة §7.5) Cloud Wins على مسار الرفع: نسخة السحابة أحدث —
    // لا يُرفع المتقادم؛ العملية معلَّمة superseded_by_cloud والنسخة
    // السحابية ستصل محلياً عبر السحب.
    if (occPayload == null) return true;

    // ✅ تسجيل تشخيصي: تسجيل الحقول الحرجة قبل الرفع
    // (الدمج أُزيل — occPayload هنا إما الحمولة الأصلية أو null سبق رجوعه)
    _logger.info(
      '📤 Push booking ${booking.localUuid.substring(0, 8)}... '
      'status=${booking.status} '
      'actualCheckout=${booking.actualCheckout} '
      'calculatedNights=${booking.calculatedNights} '
      'lastModified=${booking.lastModified}',
      tag: 'SYNC',
    );

    // ✅ إزالة idempotencyKey إذا لم يكن في مخطط Appwrite
    final cleanPayload = Map<String, dynamic>.from(occPayload);
    // idempotencyKey يُضاف لاحقاً عبر _addIdempotencyKey

    final finalPayload = _addIdempotencyKey(cleanPayload, entry);

    try {
      final upsertedDoc = await appwriteService.upsertBooking(
        booking.localUuid,
        _filterPayload('bookings', finalPayload),
      );

      // ✅ Forensic audit fix (2026-07-22):
      // كان الكود السابق يستدعي _verifyPushedBooking الذي ينفذ getDocument
      // منفصل — لكن upsertBooking يُرجع Document الذي يحوي البيانات المكتوبة
      // فعلاً. نستخدم return value بدل استدعاء getDocument إضافي.
      // للتراجع: أعد استدعاء _verifyPushedBooking(booking.localUuid, booking)
      _verifyPushedBookingFromReturn(upsertedDoc, booking.localUuid, booking);
    } catch (e) {
      // ✅ إذا فشل الرفع بسبب حقل idempotencyKey غير موجود، نُعيد المحاولة بدونه
      if (e.toString().contains('attribute_not_found') ||
          e.toString().contains('Property not found') ||
          e.toString().contains('invalid_attribute')) {
        _logger.warning(
          '⚠️ إعادة محاولة رفع الحجز بدون idempotencyKey: $e',
          tag: 'SYNC',
        );
        final retryDoc = await appwriteService.upsertBooking(
          booking.localUuid,
          _filterPayload('bookings', occPayload), // بدون idempotencyKey
        );
        _verifyPushedBookingFromReturn(retryDoc, booking.localUuid, booking);
      } else {
        rethrow;
      }
    }
    return true;
  }

  /// ✅ Forensic audit fix (2026-07-22):
  /// تحقق من حفظ الحقول الحرجة باستخدام return value من upsertBooking
  /// بدل استدعاء getDocument منفصل. نفس منطق التحقق، لكن بدون API call إضافي.
  void _verifyPushedBookingFromReturn(
    models.Document upsertedDoc,
    String localUuid,
    Booking expected,
  ) {
    final remoteStatus = upsertedDoc.data['status']?.toString();
    final remoteActualCheckout = upsertedDoc.data['actualCheckout']?.toString();

    if (remoteStatus != expected.status ||
        remoteActualCheckout != expected.actualCheckout) {
      _logger.error(
        '❌ تحقق بعد الرفع فشل! booking=${localUuid.substring(0, 8)}... '
        'expected: status=${expected.status}, actualCheckout=${expected.actualCheckout} '
        'remote: status=$remoteStatus, actualCheckout=$remoteActualCheckout',
        tag: 'SYNC',
      );
    } else {
      _logger.debug(
        '✅ تحقق بعد الرفع ناجح: booking=${localUuid.substring(0, 8)}... '
        'status=$remoteStatus, actualCheckout=$remoteActualCheckout',
        tag: 'SYNC',
      );
    }
  }

  /// ✅ تحقق من حفظ الحقول الحرجة بعد الرفع إلى Appwrite
  /// يقرأ المستند من Appwrite ويقارن status و actualCheckout
  /// ⚠️ محفوظة للتوافق — لم تُستدعى بعد Forensic audit fix
  // ignore: unused_element
  Future<void> _verifyPushedBooking(String localUuid, Booking expected) async {
    try {
      // ignore: deprecated_member_use
      final doc = await appwriteService.databases.getDocument(
        databaseId: AppwriteConfig.databaseId,
        collectionId: AppwriteConfig.bookingsCollectionId,
        documentId: localUuid,
      );
      final remoteStatus = doc.data['status']?.toString();
      final remoteActualCheckout = doc.data['actualCheckout']?.toString();

      if (remoteStatus != expected.status ||
          remoteActualCheckout != expected.actualCheckout) {
        _logger.error(
          '❌ تحقق بعد الرفع فشل! booking=${localUuid.substring(0, 8)}... '
          'expected: status=${expected.status}, actualCheckout=${expected.actualCheckout} '
          'remote: status=$remoteStatus, actualCheckout=$remoteActualCheckout',
          tag: 'SYNC',
        );
      } else {
        _logger.debug(
          '✅ تحقق بعد الرفع ناجح: booking=${localUuid.substring(0, 8)}... '
          'status=$remoteStatus, actualCheckout=$remoteActualCheckout',
          tag: 'SYNC',
        );
      }
    } catch (e) {
      // فشل التحقق ليس حرجاً — لا نوقف المزامنة
      _logger.warning(
        '⚠️ فشل التحقق بعد رفع الحجز $localUuid: $e',
        tag: 'SYNC',
      );
    }
  }

  Future<bool> _processExpenseEntry(OutboxData entry) async {
    if (entry.op == 'delete') {
      // ✅ Wave 5: durable tombstone
      return _handleDeleteOp(
        entity: 'expenses',
        entry: entry,
        hardDeleteFallback: () =>
            appwriteService.deleteExpense(entry.localUuid),
      );
    }
    final expense = await _getExpenseByLocalUuid(entry.localUuid);
    if (expense == null) {
      return _handleDeleteOp(
        entity: 'expenses',
        entry: entry,
        hardDeleteFallback: () =>
            appwriteService.deleteExpense(entry.localUuid),
      );
    }
    final payload = await _expenseToRemoteWithEmployeeLink(expense);
    // ✅ P0-5: OCC check — فحص النسخة البعيدة قبل الدفع
    final occPayload = await _occCheckAndMerge(
      collectionId: AppwriteConfig.expensesCollectionId,
      documentId: expense.localUuid,
      localPayload: payload,
      entity: 'expenses',
    );
    // ✅ (وثيقة §7.5) Cloud Wins: لا يُرفع المتقادم فوق نسخة أحدث سحابياً.
    if (occPayload == null) return true;
    try {
      await appwriteService.upsertExpense(
        expense.localUuid,
        _filterPayload('expenses', _addIdempotencyKey(occPayload, entry)),
      );
    } catch (e) {
      // ✅ إذا فشل الرفع بسبب حقل idempotencyKey غير موجود، نُعيد المحاولة بدونه
      if (e.toString().contains('attribute_not_found') ||
          e.toString().contains('Property not found') ||
          e.toString().contains('invalid_attribute') ||
          e.toString().contains('idempotencyKey') ||
          e.toString().contains('document_invalid_structure')) {
        _logger.warning(
          '⚠️ إعادة محاولة رفع المصروف بدون idempotencyKey: $e',
          tag: 'SYNC',
        );
        await appwriteService.upsertExpense(
          expense.localUuid,
          _filterPayload('expenses', payload), // بدون idempotencyKey
        );
      } else {
        rethrow;
      }
    }
    return true;
  }

  Future<bool> _processPaymentEntry(OutboxData entry) async {
    if (entry.op == 'delete') {
      // ✅ Wave 5: durable tombstone
      return _handleDeleteOp(
        entity: 'payments',
        entry: entry,
        hardDeleteFallback: () =>
            appwriteService.deletePayment(entry.localUuid),
      );
    }
    final payment = await _getPaymentByLocalUuid(entry.localUuid);
    if (payment == null) {
      return _handleDeleteOp(
        entity: 'payments',
        entry: entry,
        hardDeleteFallback: () =>
            appwriteService.deletePayment(entry.localUuid),
      );
    }
    final payload = _paymentToRemote(payment);
    final paymentDocumentId = payload['localUuid']! as String;
    // ✅ P0-5: OCC check — فحص النسخة البعيدة قبل الدفع
    final occPayload = await _occCheckAndMerge(
      collectionId: AppwriteConfig.paymentsCollectionId,
      documentId: paymentDocumentId,
      localPayload: payload,
      entity: 'payments',
    );
    // ✅ (وثيقة §7.5) Cloud Wins: لا يُرفع المتقادم فوق نسخة أحدث سحابياً.
    if (occPayload == null) return true;
    try {
      await appwriteService.upsertPayment(
        paymentDocumentId,
        _filterPayload('payments', _addIdempotencyKey(occPayload, entry)),
      );
    } catch (e) {
      // ✅ إذا فشل الرفع بسبب حقل idempotencyKey غير موجود، نُعيد المحاولة بدونه
      if (e.toString().contains('attribute_not_found') ||
          e.toString().contains('Property not found') ||
          e.toString().contains('invalid_attribute') ||
          e.toString().contains('idempotencyKey') ||
          e.toString().contains('document_invalid_structure')) {
        _logger.warning(
          '⚠️ إعادة محاولة رفع الدفع بدون idempotencyKey: $e',
          tag: 'SYNC',
        );
        await appwriteService.upsertPayment(
          paymentDocumentId,
          _filterPayload('payments', payload), // بدون idempotencyKey
        );
      } else {
        rethrow;
      }
    }
    return true;
  }

  Future<bool> _processDebtEntry(OutboxData entry) async {
    if (entry.op == 'delete') {
      // ✅ Wave 5: durable tombstone
      return _handleDeleteOp(
        entity: 'debts',
        entry: entry,
        hardDeleteFallback: () => appwriteService.deleteDebt(entry.localUuid),
      );
    }
    final debt = await _getDebtByLocalUuid(entry.localUuid);
    if (debt == null) {
      return _handleDeleteOp(
        entity: 'debts',
        entry: entry,
        hardDeleteFallback: () => appwriteService.deleteDebt(entry.localUuid),
      );
    }
    final payload = _debtToRemote(debt);
    // ✅ P0-5: OCC check — فحص النسخة البعيدة قبل الدفع
    final occPayload = await _occCheckAndMerge(
      collectionId: AppwriteConfig.debtsCollectionId,
      documentId: debt.localUuid,
      localPayload: payload,
      entity: 'debts',
    );
    // ✅ (وثيقة §7.5) Cloud Wins: لا يُرفع المتقادم فوق نسخة أحدث سحابياً.
    if (occPayload == null) return true;
    try {
      await appwriteService.upsertDebt(
        debt.localUuid,
        _filterPayload('debts', _addIdempotencyKey(occPayload, entry)),
      );
    } catch (e) {
      // ✅ إذا فشل الرفع بسبب حقل idempotencyKey غير موجود، نُعيد المحاولة بدونه
      if (e.toString().contains('attribute_not_found') ||
          e.toString().contains('Property not found') ||
          e.toString().contains('invalid_attribute') ||
          e.toString().contains('idempotencyKey') ||
          e.toString().contains('document_invalid_structure')) {
        _logger.warning(
          '⚠️ إعادة محاولة رفع الدين بدون idempotencyKey: $e',
          tag: 'SYNC',
        );
        await appwriteService.upsertDebt(
          debt.localUuid,
          _filterPayload('debts', payload), // بدون idempotencyKey
        );
      } else {
        rethrow;
      }
    }
    return true;
  }

  /// ✅ Sync Safety Wave 4 (2026-08-12) / Wave 5 (2026-08-12): Upsert tombstone
  /// بدلاً من hard delete — مُعمّم على جميع الكيانات المتزامنة.
  ///
  /// **المشكلة**: `op='delete'` يدعو `deleteRoom/deleteBooking/...` التي تُنفذ
  /// hard delete على Appwrite. هذا يعني أن الأجهزة الأخرى لن تكتشف الحذف عبر
  /// pull (المستند اختفى من السحابة) → resurrection على الأجهزة offline.
  ///
  /// **الحل**: بدلاً من hard delete، نُنفّذ upsert مع `deletedAt = now` كـ
  /// durable tombstone. الأجهزة الأخرى تسحب هذا الـ tombstone عبر delta sync
  /// وتطبّق الحذف محلياً عبر `localDeletedAt` → soft delete محلي.
  ///
  /// **الـ payload الأساسي**: نُرسل فقط الحقول الضرورية:
  /// - `localUuid` (المعرّف)
  /// - `deletedAt = now` (إشارة الحذف)
  /// - `deletedAtIso = iso` (نسخة ISO)
  /// - `lastModified = now` (لتفعيل update detection)
  /// - `vectorClock` (إذا متوفر من الـ entry payload)
  ///
  /// لا ننفذ hard delete عند فشل upsert: نعيد الخطأ إلى معالج Outbox ليحتفظ
  /// بعملية الحذف ويعيد محاولتها. الحذف النهائي يمنع الأجهزة offline من رؤية
  /// tombstone وقد يؤدي إلى عودة السجل عند مزامنته لاحقاً.
  ///
  /// **Wave 5 تعميم**: تُستدعى من جميع `_process*Entry` methods لكل الكيانات
  /// المتزامنة (bookings, payments, employees, booking_nights, etc.) بدلاً من
  /// hard delete المباشر.
  Future<void> _pushTombstone({
    required String entity,
    required String localUuid,
    required OutboxData entry,
    Future<void> Function()? hardDeleteFallback,
  }) async {
    final collectionId = _entityToCollectionId(entity);
    if (collectionId == null) {
      if (hardDeleteFallback != null) {
        _logger.warning(
          'Unsafe hard-delete fallback suppressed for unknown entity=$entity; '
          'the Outbox entry must remain retryable.',
          tag: 'SYNC',
        );
      }
      throw StateError(
        'Cannot push tombstone for unregistered sync entity: $entity',
      );
    }

    final nowSec = Time.nowEpoch();
    final nowIso = DateTime.fromMillisecondsSinceEpoch(
      nowSec * 1000,
      isUtc: true,
    ).toIso8601String();

    // بناء tombstone payload
    final tombstone = <String, dynamic>{
      'localUuid': localUuid,
      'deletedAt': nowSec,
      'deletedAtIso': nowIso,
      'lastModified': nowSec,
      'lastModifiedEpoch': nowSec,
    };

    // نُحاول الحفاظ على vectorClock من الـ entry الأصلي إذا وُجد
    if (entry.payload.isNotEmpty) {
      try {
        final payloadMap = await JsonIsolate.decodeAsMap(entry.payload);
        final vc = payloadMap['vectorClock'];
        if (vc != null) {
          tombstone['vectorClock'] = vc;
        }
      } catch (_) {
        // تجاهل أخطاء decode — الـ payload قد لا يكون JSON صالح
      }
    }

    // ✅ محاولة upsert tombstone أولاً
    try {
      await appwriteService.upsertDocument(
        collectionId: collectionId,
        documentId: localUuid,
        data: tombstone,
      );
      _logger.info(
        '🪦 Pushed tombstone for $entity/$localUuid (durable delete)',
        tag: 'SYNC',
      );
    } catch (e) {
      // فشل الشبكة/الخادم ليس نجاحاً: لا نحذف المستند نهائياً ولا نُسقط
      // عملية الحذف من Outbox؛ أعد الخطأ كي يعيدها المدير لاحقاً.
      _logger.warning(
        'Tombstone upsert failed for $entity/$localUuid; retaining the delete '
        'operation for retry. Unsafe hard-delete fallback was not executed: $e',
        tag: 'SYNC',
      );
      if (hardDeleteFallback != null) {
        _logger.warning(
          'Configured hard-delete fallback was suppressed for '
          '$entity/$localUuid to preserve multi-device tombstone delivery.',
          tag: 'SYNC',
        );
      }
      rethrow;
    }
  }

  /// ✅ Wave 5 (2026-08-12): Helper مركزي لمعالجة `op='delete'` لكل الكيانات.
  ///
  /// يُستدعى من كل `_process*Entry` methods. يُغلف منطق:
  /// 1. محاولة `_pushTombstone` أولاً (durable delete)
  /// 2. إبقاء العملية قابلة لإعادة المحاولة عند فشل upsert (بلا hard delete)
  ///
  /// هذا يضمن أن جميع الكيانات تستخدم نفس مسار الـ tombstone بدلاً من تكرار
  /// المنطق في كل `_process*Entry`.
  Future<bool> _handleDeleteOp({
    required String entity,
    required OutboxData entry,
    required Future<void> Function() hardDeleteFallback,
  }) async {
    await _pushTombstone(
      entity: entity,
      localUuid: entry.localUuid,
      entry: entry,
      hardDeleteFallback: hardDeleteFallback,
    );
    return true;
  }

  Future<Room?> _getRoomByLocalUuid(String localUuid) {
    return (database.select(
      database.rooms,
    )..where((t) => t.localUuid.equals(localUuid))).getSingleOrNull();
  }

  Future<Booking?> _getBookingByLocalUuid(String localUuid) {
    return (database.select(
      database.bookings,
    )..where((t) => t.localUuid.equals(localUuid))).getSingleOrNull();
  }

  Future<Expense?> _getExpenseByLocalUuid(String localUuid) async {
    final exact = await (database.select(
      database.expenses,
    )..where((t) => t.localUuid.equals(localUuid))).getSingleOrNull();
    if (exact != null) return exact;

    // بعض المزودين/النسخ القديمة حفظت UUID بشرطات أو بدونها. لا ننشئ
    // صفًا جديدًا عند اختلاف التنسيق؛ نبحث بالمفتاح المعياري نفسه.
    final wanted = _compactUuidToken(localUuid);
    if (wanted.isEmpty) return null;
    final rows = await database.select(database.expenses).get();
    for (final row in rows) {
      if (_compactUuidToken(row.localUuid) == wanted) return row;
    }
    return null;
  }

  Future<Payment?> _getPaymentByLocalUuid(String localUuid) {
    return (database.select(
      database.payments,
    )..where((t) => t.localUuid.equals(localUuid))).getSingleOrNull();
  }

  Future<Debt?> _getDebtByLocalUuid(String localUuid) {
    return (database.select(
      database.debts,
    )..where((t) => t.localUuid.equals(localUuid))).getSingleOrNull();
  }

  // ─── GuestInfos ──────────────────────────────────────────────────────────

  Future<int> _syncGuestInfos(List<models.Document> documents) async {
    if (documents.isEmpty) return 0;
    var processed = 0;

    // ✅ تحسين أداء: batch lookup
    final uuids = documents
        .map((doc) {
          final data = Map<String, dynamic>.from(doc.data);
          data['localUuid'] ??= doc.$id;
          return (data['localUuid'] as String?) ?? '';
        })
        .where((u) => u.isNotEmpty)
        .toList();

    final existingGuestInfos = uuids.isNotEmpty
        ? {
            for (final g in await (database.select(
              database.guestInfos,
            )..where((t) => t.localUuid.isIn(uuids))).get())
              g.localUuid: g,
          }
        : <String, GuestInfo>{};

    // ✅ (2026-11-03) درع فقدان صامت — انظر الرمي قبل return أدناه.
    final failed = <String>[];

    for (final doc in documents) {
      try {
        final data = Map<String, dynamic>.from(doc.data);
        data['localUuid'] ??= doc.$id;

        // ✅ تخطي التحديث إذا كانت البيانات البعيدة مطابقة للمحلية
        final localUuid = (data['localUuid'] as String?) ?? '';
        final existing = existingGuestInfos[localUuid];
        if (!(await _isRemoteDataNewer(
          data,
          existing?.lastModified,
          localDeletedAt: existing?.deletedAt,
          remoteUpdatedAtSec: _extractUpdatedAtSec(doc),
          localVectorClock: existing?.vectorClock,
          entityName: 'guest_infos',
          localUuid: localUuid,
          // ✅ FIX: تمرير localData لتمكين SmartConflictResolver (3-way merge).
          localData: existing?.toJson(),
        )).shouldApplyRemote) {
          continue;
        }

        await _adapterRegistry.guestInfos.upsertFromJson(
          data,
          src: Source.appwrite,
        );
        // ✅ Wave 7: notify remote change from another device
        await RemoteChangeNotificationService.instance.onRemoteRecordApplied(
          entity: 'guest_infos',
          localUuid: (data['localUuid'] as String?) ?? '',
          remoteDeviceId: (data['deviceId'] as String?) ?? '',
          currentDeviceId: _currentDeviceId,
          lastModified: _asIntNullable(data['lastModified']),
        );
        processed++;
      } catch (e) {
        _logger.warning(
          'Failed to sync guest_info ${doc.$id}: $e',
          tag: 'SYNC',
        );
        failed.add('${doc.$id}: $e');
      }
    }

    // ✅ (2026-11-03) عقد «لا يتقدّم المؤشر فوق الفشل» (تعميم 724610cf):
    // guest_infos هوية النزيل — سجل مفقود صامتاً يعني بيانات هوية
    // كاملة تختفي من هذا الجهاز للأبد مع نجاح زائف في الواجهة.
    if (failed.isNotEmpty) {
      throw StateError(
        'guest_infos: ${failed.length} document(s) failed to apply — '
        'checkpoint must not advance past them; will retry next cycle. '
        'First: ${failed.take(3).join(' | ')}',
      );
    }
    return processed;
  }

  Future<bool> _processGuestInfoEntry(OutboxData entry) async {
    if (entry.op == 'delete') {
      // ✅ Wave 5: durable tombstone
      return _handleDeleteOp(
        entity: 'guest_infos',
        entry: entry,
        hardDeleteFallback: () =>
            appwriteService.deleteGuestInfo(entry.localUuid),
      );
    }
    final info = await _getGuestInfoByLocalUuid(entry.localUuid);
    if (info == null) {
      return _handleDeleteOp(
        entity: 'guest_infos',
        entry: entry,
        hardDeleteFallback: () =>
            appwriteService.deleteGuestInfo(entry.localUuid),
      );
    }
    final payload = _payloadMapper.guestInfoToRemote(info);
    final occPayload = await _occPushCheck(
      entity: 'guest_infos',
      documentId: info.localUuid,
      localPayload: payload,
    );
    // ✅ (وثيقة §7.5) Cloud Wins: نسخة السحابة أحدث — لا يُرفع المتقادم؛
    // العملية عُلّمت superseded_by_cloud والنسخة السحابية ستصل عبر السحب.
    if (occPayload == null) return true;
    await appwriteService.upsertDocument(
      collectionId: AppwriteConfig.guestInfosCollectionId,
      documentId: info.localUuid,
      data: _filterPayload(
        'guest_infos',
        _addIdempotencyKey(occPayload, entry),
      ),
    );
    return true;
  }

  Future<GuestInfo?> _getGuestInfoByLocalUuid(String localUuid) {
    return (database.select(
      database.guestInfos,
    )..where((t) => t.localUuid.equals(localUuid))).getSingleOrNull();
  }

  // ─── SalaryWithdrawals ──────────────────────────────────────────────────

  /// ✅ (المرحلة 0 — P0.2) جسر اختبار بلا شبكة لمسار سحب مسحوبات الرواتب.
  ///
  /// يُستخدم من test/services/phase0_data_integrity_test.dart لإثبات حذف
  /// "الطريقة 2" (مطابقة employeeId البعيد مع id محلي) — الكود الإنتاجي
  /// نفسه بلا محاكاة، تماماً كجسر applyBookingNightsForTesting.
  @visibleForTesting
  Future<int> syncSalaryWithdrawalsForTesting(
    List<models.Document> documents,
  ) => _syncSalaryWithdrawals(documents);

  /// ✅ جسر اختبار بلا شبكة لمسار دفع سحب راتب (المرحلة 0 — P0.5 / R6).
  ///
  /// يُثبت أن سحبة بموظف غائب محلياً تُعيد false → العنصر يبقى في الطابور
  /// (processing) بلا علامة تسليم، وreclaimForPush يُعيده إلى pending.
  /// (السلوك القديم return true كان يُسقط العنصر فيختفي من السحابة للأبد.)
  /// يستخدمه test/services/p05_orphan_deferral_and_blacklist_push_test.dart
  @visibleForTesting
  Future<bool> processSalaryWithdrawalEntryForTesting(OutboxData entry) =>
      _processSalaryWithdrawalEntry(entry);

  Future<int> _syncSalaryWithdrawals(List<models.Document> documents) async {
    var processed = 0;
    final deferred = <Map<String, dynamic>>[];
    // ✅ (2026-11-03) درع فقدان صامت — يغطي ما عدا مسار طابور اليتامى
    // الدائم (المسار المقصود للشفاء عبر الدورات ويبقى كما هو).
    final failed = <String>[];
    // ✅ تقليل السبام: جمع السجلات اليتيمة لتسجيلها بتحذير واحد بعد الحلقة
    // (بيانات قديمة بلا employeeUuid — تُشفى عبر
    // scripts/appwrite/backfill_salary_withdrawals_employee_uuid.js)
    final orphans = <String>[];
    // ✅ (2026-11-03) مستندات مكررة (توأم) يمتلك رابط المرآة محلياً سجلٌّ
    // قائم — تُتخطى ولا تُحتسب فشلاً (انظر _prepareSalaryWithdrawalMirrorClaim).
    var mirrorDuplicates = 0;
    // ✅ (2026-11-03) سحبات وصلت بلا expenseUuid أصلاً (سجلات أقدم من ميزة
    // رابط المرآة) — تُجمَّع بملخص واحد بدل تحذير لكل سجل (طوفان تحذيرات
    // في سجلات الإنتاج). المطالبات التي نزعها حارس التحكيم مستثناة لأن
    // سبب نزعها يُسجَّل هناك بسياقه الكامل.
    var legacyNoClaimCount = 0;
    // ✅ (2026-11-04) مطالبات رابط مرآة تشير لمصروف محذوف ناعماً (مرايا
    // دُمجت/أزواج فاسدة من الحقبة الرقمية) — تُطبَّق السحبة بلا رابط
    // مرآة وتُجمَّع بملخص واحد بدل خطأ «رفض ربط» لكل مستند مكرر في كل
    // سحب كامل (~90 سطراً بدفعة إنتاج واحدة 2026-11-03 22:17).
    var deadMirrorClaimCount = 0;
    // ✅ (المرحلة 0 — P0.2) محلّل FK واحد لكل دفعة سحب.
    final employeeFkResolver = IdResolver(database);

    // ✅ إصلاح (طابور يتامى دائم): نحاول أولاً استعادة سحوبات رواتب يتيمة
    // من دورات سابقة — حتى لو وصلت هذه الدورة بلا مستندات جديدة إطلاقاً
    // (`documents.isEmpty`)، فالموظف الناقص قد يكون وصل عبر مجموعة أخرى في
    // هذه الدورة أو دورة سابقة. لذلك هذا الاستدعاء قبل أي عودة مبكرة.
    processed += await _flushPendingSalaryWithdrawalOrphans(employeeFkResolver);

    if (documents.isEmpty) return processed;

    // ✅ إزالة تكرار مستندات السحابة اليتيمة: نفس localUuid بعدة $ids
    // (بقايا حقبة ما قبل idempotency والنسخ الشامل بـ ID.unique()).
    // بدونها يُعاد upsert نفس الصف N مرات في الدورة (آخر كاتب يفوز حسب
    // ترتيب الصفحات عشوائياً) ويتكرر تحذير SYNC_RELINK لكل نسخة.
    // القاعدة: المرجع ($id == localUuid) أولاً — الدفع يستهدف documentId
    // = localUuid دائماً فهو الأحدث بالبناء؛ ثم الأحدث lastModified.
    final docsByUuid = <String, models.Document>{};
    var dupCollapsed = 0;
    for (final doc in documents) {
      // Duplicate copies are filtered before the apply loop, but still count
      // toward the server watermark so the checkpoint never falls behind.
      _extractUpdatedAtSec(doc);
      final rawKey = doc.data['localUuid']?.toString() ?? doc.$id;
      final key = _canonicalDedupKey(rawKey);
      final prev = docsByUuid[key];
      if (prev == null) {
        docsByUuid[key] = doc;
      } else {
        dupCollapsed++;
        final prevCanon =
            prev.$id == key || _canonicalDedupKey(prev.$id) == key;
        final curCanon = doc.$id == key || _canonicalDedupKey(doc.$id) == key;
        if ((curCanon && !prevCanon) ||
            (curCanon == prevCanon && _docRecency(doc) > _docRecency(prev))) {
          docsByUuid[key] = doc;
        }
      }
    }
    if (dupCollapsed > 0) {
      _logger.debug(
        '🧹 دُمج $dupCollapsed مستند withdrawals مكرر (نفس localUuid بعدة '
        r'$ids) — عولج المرجع/الأحدث فقط، والباقي يتيم يُشفى سحابياً',
        tag: 'SYNC',
      );
    }

    for (final doc in docsByUuid.values) {
      try {
        final data = Map<String, dynamic>.from(doc.data);
        data['localUuid'] ??= doc.$id;

        // ✅ تخطي التحديث إذا كانت البيانات البعيدة مطابقة للمحلية
        final localUuid = (data['localUuid'] as String?) ?? '';
        final existing =
            await (database.select(database.salaryWithdrawals)
                  ..where((t) => t.localUuid.equals(localUuid))
                  ..limit(1))
                .getSingleOrNull();
        if (!(await _isRemoteDataNewer(
          data,
          existing?.lastModified,
          localDeletedAt: existing?.deletedAt,
          remoteUpdatedAtSec: _extractUpdatedAtSec(doc),
          localVectorClock: existing?.vectorClock,
          entityName: 'salary_withdrawals',
          localUuid: localUuid,
          // ✅ FIX: تمرير localData لتمكين SmartConflictResolver (3-way merge).
          localData: existing?.toJson(),
        )).shouldApplyRemote) {
          continue;
        }

        // ✅ حل FK الموظف: UUID → serverId (id جهاز المصدر).
        // ⚠️ (المرحلة 0 — P0.2 / R2) أُزيلت "الطريقة 2" (مطابقة employeeId
        // البعيد مع e.id المحلي): Employee.id autoIncrement يختلف بين
        // الأجهزة (base_repository يزيل id للسجلات الجديدة)، والمطابقة
        // تربط السحوبة بموظف خاطئ بصمت عند التصادم الرقمي — 378 سحوبة
        // في بيانات الإنتاج على جهاز جديد. إصلاح 1c83e916 أُلغي صامتاً في
        // دمج 07c26a65 (حلّ الـ merge أخذ جانب الأب الثاني) وأُعيد هنا:
        // IdResolver يجرّب UUID بكل صيغه ثم serverId، ولا يجرّب id المحلي
        // للمصدر البعيد (fromRemote: true).
        final remoteEmployeeId =
            _asIntSafe(data, 'employeeId') ?? _asIntSafe(data, 'employee_id');
        final employeeUuid =
            (data['employeeUuid'] as String?) ??
            (data['employee_uuid'] as String?) ??
            (data['employeeLocalUuid'] as String?) ??
            (data['employee_local_uuid'] as String?);

        final resolvedEmployeeId =
            employeeUuid != null || remoteEmployeeId != null
            ? await employeeFkResolver.resolveEmployee(
                uuid: employeeUuid,
                serverId: remoteEmployeeId,
                fromRemote: true,
              )
            : null;

        Employee? employee;
        if (resolvedEmployeeId != null) {
          employee =
              await (database.select(database.employees)
                    ..where((e) => e.id.equals(resolvedEmployeeId))
                    ..limit(1))
                  .getSingleOrNull();
        }

        if (employee == null) {
          // ✅ تقليل السبام: تجميع بدل تحذير لكل سجل (قد تصل 70+ سجل/دورة)
          orphans.add(
            '${doc.$id} (employeeId=$remoteEmployeeId, uuid=${employeeUuid ?? "null"})',
          );
          // ✅ إصلاح: حفظ المستند في طابور يتامى دائم (SharedPreferences)
          // بدل تخطيه نهائياً. employeeId عمود NOT NULL على salary_withdrawals
          // (local_db.dart) فلا يمكن حفظ الصف محلياً بلا موظف محلول كما
          // تفعل payments/debts (bookingLocalId nullable هناك) — الطابور
          // المعلّق هو البديل الدائم بدل الاعتماد على إعادة إرسال Appwrite
          // لنفس المستند (قد يكون الـ checkpoint تجاوزه فعلاً فلا يُعاد
          // سحبه أبداً في دورة Delta لاحقة). يُستأنف من [_flushPendingSalaryWithdrawalOrphans].
          await _queueSalaryWithdrawalOrphan(data);
          continue;
        }

        // ✅ استبدال employeeId البعيد بالمعرف المحلي للموظف
        // هذا يضمن أن FK يشير للمعرف المحلي الصحيح
        data['employeeId'] = employee.id;
        // ✅ (استعادة 1c83e916) ختم employeeUuid القياسي: المحلّل داخل
        // الـ adapter (أثناء upsertFromJson) يحل المرجع عبر UUID حتماً بدل
        // قيم خام قد تفشل عبر الأجهزة.
        data['employeeUuid'] = employee.localUuid;

        // ✅ (2026-11-03) حسم تصادم مطالبة رابط المرآة قبل الـ upsert —
        // يمنع SqliteException(2067) على ux_salary_withdrawals_expense_
        // uuid_active (فهرس جزئي لا يقبل ON CONFLICT) الذي كان يقيّد مؤشر
        // salary_withdrawals إلى الأبد: مستندات سحابة مكررة/قديمة تطالب
        // بنفس expenseUuid بمعرفات مختلفة.
        // (يُلتقط وجود المطالبة قبل الحارس لأنه ينزعها من data عند الحسم —
        // المطالبة المنزوعة ليست «سجلاً قديماً بلا رابط».)
        final arrivedWithMirrorClaim =
            _asNullableString(data['expenseUuid'] ?? data['expense_uuid']) !=
            null;
        if (!await _prepareSalaryWithdrawalMirrorClaim(data)) {
          mirrorDuplicates++;
          continue;
        }

        final upsertResult = await _adapterRegistry.salaryWithdrawals
            .upsertFromJson(data, src: Source.appwrite);
        if (upsertResult == -1) {
          failed.add('${data['localUuid']}: salary withdrawal upsert skipped');
          continue;
        }

        // ✅ (migration 68) كتابة expense_id في العمود الخام (Migration 40+)
        // العمود ليس في الـ data class المُولّد لذلك نكتبه يدوياً.
        // ✅ الآن بحل uuid المرآة أولاً: expense_id الخام من جهاز المصدر
        // لا يصلح عبر الأجهزة (autoincrement معاد الترقيم) — إصلاح جذر
        // انكسار رابط سحبة↔مصروف (643/688 زوجاً خاطئاً على السحابة).
        // (الحارس أعلاه أزال الرقمي الخام من data فلا يُكتب أبداً.)
        final mirrorOutcome = await _resolveAndWriteMirrorExpenseId(
          salaryWithdrawalLocalUuid: localUuid,
          expenseUuid: _asNullableString(
            data['expenseUuid'] ?? data['expense_uuid'],
          ),
        );
        if (mirrorOutcome == _MirrorLinkOutcome.expenseDeleted) {
          deadMirrorClaimCount++;
        }
        if (!arrivedWithMirrorClaim) {
          legacyNoClaimCount++;
        }

        // ✅ Wave 7 tighten: notify remote change from another device
        await RemoteChangeNotificationService.instance.onRemoteRecordApplied(
          entity: 'salary_withdrawals',
          localUuid: (data['localUuid'] as String?) ?? '',
          remoteDeviceId: (data['deviceId'] as String?) ?? '',
          currentDeviceId: _currentDeviceId,
          lastModified: _asIntNullable(data['lastModified']),
        );
        processed++;
      } on SqliteException catch (e) {
        if (e.resultCode == 787) {
          // FK constraint failed - تأجيل السجل لإعادة المحاولة لاحقاً
          final data = Map<String, dynamic>.from(doc.data);
          data['localUuid'] ??= doc.$id;
          deferred.add(data);
          _logger.warning(
            '⏳ تأجيل salary_withdrawal ${doc.$id}: FK constraint failed - سيتم إعادة المحاولة',
            tag: 'SYNC',
          );
        } else {
          _logger.warning(
            'Failed to sync salary_withdrawal ${doc.$id}: $e',
            tag: 'SYNC',
          );
          failed.add('${doc.$id}: $e');
        }
      } catch (e) {
        _logger.warning(
          'Failed to sync salary_withdrawal ${doc.$id}: $e',
          tag: 'SYNC',
        );
        failed.add('${doc.$id}: $e');
      }
    }

    // ✅ تقليل السبام: تحذير واحد ملخص لكل السجلات اليتيمة في هذه الدورة
    if (orphans.isNotEmpty) {
      final preview = orphans.take(5).join(', ');
      _logger.warning(
        '⏭️ تم تخطي ${orphans.length} سجل salary_withdrawals يتيم — الموظف غير موجود محلياً '
        '(uuid/id/serverId): $preview${orphans.length > 5 ? " ..." : ""}',
        tag: 'SYNC',
      );
    }

    // ✅ إعادة محاولة السجلات المؤجلة بعد اكتمال باقي السجلات
    if (deferred.isNotEmpty) {
      _logger.info(
        '🔄 إعادة محاولة ${deferred.length} سجل salary_withdrawals مؤجل...',
        tag: 'SYNC',
      );
      for (final data in deferred) {
        try {
          // ✅ (2026-11-03) نفس حارس تصادم مطالبة رابط المرآة قبل الكتابة —
          // مشهد المطالبة قد يتغير داخل الدفعة الواحدة (سحبة أخرى من نفس
          // الدفعة احتلت الرابط أثناء التأجيل).
          final arrivedWithMirrorClaim =
              _asNullableString(data['expenseUuid'] ?? data['expense_uuid']) !=
              null;
          if (!await _prepareSalaryWithdrawalMirrorClaim(data)) {
            mirrorDuplicates++;
            continue;
          }
          final deferredUpsertResult = await _adapterRegistry.salaryWithdrawals
              .upsertFromJson(data, src: Source.appwrite);
          if (deferredUpsertResult == -1) {
            // لا نعتبر السجل المستبعد نجاحًا ولا نمرره إلى مسار الربط.
            failed.add(
              '${data['localUuid']}: unresolved employee parent (adapter skip)',
            );
            continue;
          }
          final deferredLocalUuid = _asNullableString(data['localUuid']);
          if (deferredLocalUuid == null) {
            // ✅ (2026-11-03) المسار B: بيانات مؤجلة بلا ختم موظف — حل
            // الـ adapter فشل؛ لا نجاحاً صامتاً (كان -1 يُمرَّر للأختام
            // كمعرف صف ويُحسب processed++).
            failed.add(
              '${data['localUuid']}: unresolved employee parent (adapter skip)',
            );
            continue;
          }
          // ✅ (migration 68) كتابة expense_id عبر حل uuid المرآة أولاً
          // (نفس منطق الموقع الرئيسي أعلاه — راجع التوثيق هناك).
          final deferredOutcome = await _resolveAndWriteMirrorExpenseId(
            salaryWithdrawalLocalUuid: deferredLocalUuid,
            expenseUuid: _asNullableString(
              data['expenseUuid'] ?? data['expense_uuid'],
            ),
          );
          if (deferredOutcome == _MirrorLinkOutcome.expenseDeleted) {
            deadMirrorClaimCount++;
          }
          if (!arrivedWithMirrorClaim) {
            legacyNoClaimCount++;
          }
          // ✅ Wave 7 tighten: notify remote change from another device
          await RemoteChangeNotificationService.instance.onRemoteRecordApplied(
            entity: 'salary_withdrawals',
            localUuid: (data['localUuid'] as String?) ?? '',
            remoteDeviceId: (data['deviceId'] as String?) ?? '',
            currentDeviceId: _currentDeviceId,
            lastModified: _asIntNullable(data['lastModified']),
          );
          processed++;
        } catch (e) {
          _logger.warning(
            '⏭️ فشل نهائي لـ salary_withdrawal (يتيم): الموظف ${data['employeeId'] ?? data['employee_id']} غير موجود - $e',
            tag: 'SYNC',
          );
          failed.add('${data['localUuid']}: $e');
        }
      }
    }

    // ✅ (2026-11-04) الملخصات المجمعّة تُسجَّل بعد حلقة إعادة المحاولة
    // المؤجلة كي تشمل الدفعة كاملة (كانت قبلها تفلت منها السجلات التي
    // نجحت بعد التأجيل — نفس نمط 4fbc328a على عدادات الدفعة كلها).

    // ✅ (2026-11-03) ملخص المستندات المكررة (توأم) — ليست فشلاً: السجل
    // ممثَّل محلياً بسحبة قائمة تمتلك رابط المرآة، والمؤشر يتقدم فوقها.
    if (mirrorDuplicates > 0) {
      _logger.info(
        '🧹 تخطي $mirrorDuplicates مستند سحبة مكرر (توأم يمتلك رابط المرآة '
        'محلياً) — ممثَّل محلياً بالفعل ولا يُحتسب فشلاً',
        tag: 'SYNC_RELINK',
      );
    }

    // ✅ (2026-11-03) ملخص السحبات القديمة بلا expenseUuid — سطر واحد
    // لكل دفعة بدل تحذير لكل سجل (كانت تُغرق سجلات الإنتاج، خصوصاً السحب
    // الأولي الكامل لجهاز جديد بمئات السحبات التاريخية). ليست فشلاً:
    // الرقمي البعيد يُتجاهل عمداً (autoincrement جهاز المصدر غير موثوق
    // عبر الأجهزة) والمؤشر يتقدم فوقها.
    if (legacyNoClaimCount > 0) {
      _logger.info(
        'ℹ️ $legacyNoClaimCount سحبة وصلت بلا expenseUuid (سجلات أقدم من '
        'ميزة رابط المرآة) — الرقمي البعيد يُتجاهل عمداً وليست فشلاً',
        tag: 'SYNC_RELINK',
      );
    }

    // ✅ (2026-11-04) ملخص مطالبات المصروف المحذوف ناعماً — سطر واحد لكل
    // دفعة بدل خطأ «رفض ربط» لكل مستند مكرر (طوفان سجلات الإنتاج). ليست
    // فشلاً: الزوج ميت (المصروف محذوف) فلا رابط يُكتب، والمؤشر يتقدم.
    if (deadMirrorClaimCount > 0) {
      _logger.info(
        'ℹ️ $deadMirrorClaimCount مطالبة رابط مرآة تشير لمصروف محذوف '
        'ناعماً (أزواج ميتة من الحقبة الرقمية/مرايا دُمجت) — تُطبَّق السحبة '
        'بلا رابط مرآة ولا يُحتسب فشلاً',
        tag: 'SYNC_RELINK',
      );
    }

    // ✅ (2026-11-03) عقد «لا يتقدّم المؤشر فوق الفشل» (تعميم 724610cf):
    // مسار طابور اليتامى الدائم (أعلاه) هو آلية الشفاء المقصودة ويبقى كما
    // هو؛ هذا الرمي يغطي ما عداه فقط — فشل upsert/الأختام بعد التأجيل.
    if (failed.isNotEmpty) {
      throw StateError(
        'salary_withdrawals: ${failed.length} document(s) failed to apply — '
        'checkpoint must not advance past them; will retry next cycle. '
        'First: ${failed.take(3).join(' | ')}',
      );
    }

    return processed;
  }

  /// مفتاح SharedPreferences لطابور مسحوبات الرواتب اليتيمة المعلّقة
  /// (مستند وصل من Appwrite أثناء السحب لكن موظفه غير موجود محلياً بعد).
  ///
  /// سبب الحاجة لطابور دائم بدل الاعتماد على دورة سحب لاحقة فقط: مؤشر
  /// Delta لهذه المجموعة يتقدّم من `max($updatedAt)` لكل مستندات الصفحة
  /// (unified_pull_engine.dart) بصرف النظر عن نجاح تطبيقها محلياً — فإن لم
  /// يُحفظ المستند اليتيم هنا، لن يُعاد سحبه أبداً في دورة Delta قادمة (قد
  /// يكون أقدم من المؤشر الجديد)، ويبقى ضائعاً صامتاً حتى يُشغَّل سكربت
  /// backfill يدوي. تخزينه محلياً يجعل الاستعادة تلقائية فوراً عند توفّر
  /// الموظف، بصرف النظر عن حالة مؤشر Delta.
  static const String _pendingSalaryWithdrawalOrphansKey =
      'salary_withdrawal_pending_orphans_v1';

  /// سقف أمان ضد نمو غير محدود — مؤشر خلل جوهري (لا سيناريو تشغيلي طبيعي
  /// يُنتج آلاف سحوبات رواتب يتيمة الموظف في فندق واحد).
  static const int _maxPendingSalaryWithdrawalOrphans = 500;

  Future<List<Map<String, dynamic>>>
  _loadPendingSalaryWithdrawalOrphans() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_pendingSalaryWithdrawalOrphansKey);
      if (raw == null || raw.isEmpty) return <Map<String, dynamic>>[];
      final decoded = await JsonIsolate.decodeAsList(raw);
      return decoded
          .whereType<Map<String, dynamic>>()
          .map(Map<String, dynamic>.from)
          .toList();
    } catch (e) {
      _logger.warning(
        '⚠️ فشل قراءة طابور يتامى مسحوبات الرواتب المعلّق: $e',
        tag: 'SYNC',
      );
      return <Map<String, dynamic>>[];
    }
  }

  Future<void> _savePendingSalaryWithdrawalOrphans(
    List<Map<String, dynamic>> docs,
  ) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (docs.isEmpty) {
        await prefs.remove(_pendingSalaryWithdrawalOrphansKey);
        return;
      }
      await prefs.setString(
        _pendingSalaryWithdrawalOrphansKey,
        jsonEncode(docs),
      );
    } catch (e) {
      _logger.warning(
        '⚠️ فشل حفظ طابور يتامى مسحوبات الرواتب المعلّق: $e',
        tag: 'SYNC',
      );
    }
  }

  /// ✅ يضيف مستند سحب راتب يتيم (موظف غير موجود محلياً) إلى الطابور
  /// المعلّق الدائم — انظر توثيق [_pendingSalaryWithdrawalOrphansKey].
  Future<void> _queueSalaryWithdrawalOrphan(Map<String, dynamic> data) async {
    final localUuid = data['localUuid']?.toString();
    if (localUuid == null || localUuid.isEmpty) return;

    final pending = await _loadPendingSalaryWithdrawalOrphans();
    final byUuid = <String, Map<String, dynamic>>{
      for (final d in pending)
        if (d['localUuid']?.toString() != null) d['localUuid'].toString(): d,
    };

    if (!byUuid.containsKey(localUuid) &&
        byUuid.length >= _maxPendingSalaryWithdrawalOrphans) {
      _logger.error(
        '🚨 طابور يتامى مسحوبات الرواتب تجاوز '
        '$_maxPendingSalaryWithdrawalOrphans — تخطي $localUuid (مؤشر خلل '
        'جوهري يحتاج تدخلاً، راجع '
        'scripts/appwrite/backfill_salary_withdrawals_employee_uuid.js)',
        tag: 'SYNC',
      );
      return;
    }

    byUuid[localUuid] = data; // آخر نسخة مستلمة لنفس السجل تفوز.
    await _savePendingSalaryWithdrawalOrphans(byUuid.values.toList());
  }

  /// ✅ يعيد محاولة ربط سحوبات الرواتب اليتيمة المعلّقة من دورات سابقة.
  ///
  /// يُستدعى في بداية كل دورة سحب لـ salary_withdrawals (حتى لو وصلت هذه
  /// الدورة بلا مستندات جديدة إطلاقاً) لأن الموظف الناقص قد يكون وصل عبر
  /// مجموعة `employees` ضمن الدورة الحالية أو دورة سابقة. يُعيد عدد
  /// السجلات التي استُعيدت بنجاح (تُضاف إلى `processed`).
  Future<int> _flushPendingSalaryWithdrawalOrphans(
    IdResolver employeeFkResolver,
  ) async {
    final pending = await _loadPendingSalaryWithdrawalOrphans();
    if (pending.isEmpty) return 0;

    var recovered = 0;
    // ✅ (2026-11-03) سحبات قديمة بلا expenseUuid استُعيدت من الطابور —
    // ملخص واحد بدل تحذير لكل سجل (نمط تقليل السبام المعتمد أعلاه).
    var legacyNoClaimCount = 0;
    // ✅ (2026-11-04) مطالبات تشير لمصروف محذوف ناعماً — ملخص واحد
    // (نمط تقليل السبام المعتمد في _syncSalaryWithdrawals).
    var deadMirrorClaimCount = 0;
    final stillPending = <Map<String, dynamic>>[];

    for (final data in pending) {
      try {
        final remoteEmployeeId =
            _asIntSafe(data, 'employeeId') ?? _asIntSafe(data, 'employee_id');
        final employeeUuid =
            (data['employeeUuid'] as String?) ??
            (data['employee_uuid'] as String?) ??
            (data['employeeLocalUuid'] as String?) ??
            (data['employee_local_uuid'] as String?);

        final resolvedEmployeeId =
            employeeUuid != null || remoteEmployeeId != null
            ? await employeeFkResolver.resolveEmployee(
                uuid: employeeUuid,
                serverId: remoteEmployeeId,
                fromRemote: true,
              )
            : null;

        Employee? employee;
        if (resolvedEmployeeId != null) {
          employee =
              await (database.select(database.employees)
                    ..where((e) => e.id.equals(resolvedEmployeeId))
                    ..limit(1))
                  .getSingleOrNull();
        }

        if (employee == null) {
          // لا يزال الموظف غائباً محلياً — يبقى في الطابور لدورة لاحقة.
          stillPending.add(data);
          continue;
        }

        data['employeeId'] = employee.id;
        data['employeeUuid'] = employee.localUuid;

        // ✅ (2026-11-03) نفس حارس تصادم مطالبة رابط المرآة قبل الكتابة —
        // حتى مستندات طابور اليتامى الدائم لا تنكسر على الفهرس الفريد.
        final arrivedWithMirrorClaim =
            _asNullableString(data['expenseUuid'] ?? data['expense_uuid']) !=
            null;
        if (!await _prepareSalaryWithdrawalMirrorClaim(data)) {
          recovered++;
          _logger.info(
            '🧹 سحبة يتيمة معلّقة ${data['localUuid']} توأم مكرر يمثّله '
            'محلياً — أُسقطت من الطابور بلا إدراج',
            tag: 'SYNC_RELINK',
          );
          continue;
        }

        final orphanUpsertResult = await _adapterRegistry.salaryWithdrawals
            .upsertFromJson(data, src: Source.appwrite);
        if (orphanUpsertResult == -1) {
          // يبقى في الطابور ولا يُعتبر مستعادًا قبل تطبيقه فعليًا.
          stillPending.add(data);
          continue;
        }

        final orphanOutcome = await _resolveAndWriteMirrorExpenseId(
          salaryWithdrawalLocalUuid: data['localUuid']?.toString() ?? '',
          expenseUuid: _asNullableString(
            data['expenseUuid'] ?? data['expense_uuid'],
          ),
        );
        if (orphanOutcome == _MirrorLinkOutcome.expenseDeleted) {
          deadMirrorClaimCount++;
        }
        if (!arrivedWithMirrorClaim) {
          legacyNoClaimCount++;
        }

        await RemoteChangeNotificationService.instance.onRemoteRecordApplied(
          entity: 'salary_withdrawals',
          localUuid: (data['localUuid'] as String?) ?? '',
          remoteDeviceId: (data['deviceId'] as String?) ?? '',
          currentDeviceId: _currentDeviceId,
          lastModified: _asIntNullable(data['lastModified']),
        );

        recovered++;
        _logger.info(
          '✅ استُعيد سحب راتب يتيم معلّق ${data['localUuid']} '
          '→ employee #${employee.id}',
          tag: 'SYNC_RELINK',
        );
      } catch (e) {
        // فشل مؤقت (مثل FK constraint) — يبقى في الطابور ليُعاد لاحقاً.
        stillPending.add(data);
        _logger.warning(
          '⚠️ فشلت محاولة استعادة سحب راتب يتيم معلّق '
          '${data['localUuid']}: $e',
          tag: 'SYNC_RELINK',
        );
      }
    }

    if (recovered > 0) {
      _logger.info(
        '🔗 تم استرجاع $recovered/${pending.length} سحب راتب يتيم من الطابور المعلّق',
        tag: 'SYNC_RELINK',
      );
    }

    // ✅ (2026-11-03) ملخص السحبات المستعادة القديمة بلا expenseUuid —
    // سطر واحد لكل دورة استعادة.
    if (legacyNoClaimCount > 0) {
      _logger.info(
        'ℹ️ $legacyNoClaimCount من السحوبات المستعادة وصلت بلا expenseUuid '
        '(سجلات أقدم من ميزة رابط المرآة) — الرقمي البعيد يُتجاهل عمداً',
        tag: 'SYNC_RELINK',
      );
    }

    // ✅ (2026-11-04) ملخص مطالبات المصروف المحذوف بين المستعادات.
    if (deadMirrorClaimCount > 0) {
      _logger.info(
        'ℹ️ $deadMirrorClaimCount من المطالبات المستعادة تشير لمصروف '
        'محذوف ناعماً (أزواج ميتة من الحقبة الرقمية) — تُطبَّق السحبة بلا '
        'رابط مرآة',
        tag: 'SYNC_RELINK',
      );
    }

    await _savePendingSalaryWithdrawalOrphans(stillPending);
    return recovered;
  }

  Future<bool> _processSalaryWithdrawalEntry(OutboxData entry) async {
    if (entry.op == 'delete') {
      // ✅ Wave 5: durable tombstone
      return _handleDeleteOp(
        entity: 'salary_withdrawals',
        entry: entry,
        hardDeleteFallback: () =>
            appwriteService.deleteSalaryWithdrawal(entry.localUuid),
      );
    }
    final withdrawal = await _getSalaryWithdrawalByLocalUuid(entry.localUuid);
    if (withdrawal == null) {
      return _handleDeleteOp(
        entity: 'salary_withdrawals',
        entry: entry,
        hardDeleteFallback: () =>
            appwriteService.deleteSalaryWithdrawal(entry.localUuid),
      );
    }

    // ✅ إصلاح FK constraint: التأكد أن الموظف موجود على Appwrite قبل الدفع
    // إذا لم يكن الموظف قد رُفع بعد، نرفعه أولاً لمنع فشل FK constraint
    final employee =
        await (database.select(database.employees)
              ..where((e) => e.id.equals(withdrawal.employeeId))
              ..limit(1))
            .getSingleOrNull();
    if (employee != null && employee.serverId == null) {
      // الموظف لم يُرفع بعد — نرفعه أولاً
      _logger.info(
        '🔄 رفع الموظف ${employee.id} أولاً لضمان FK constraint',
        tag: 'SYNC',
      );
      try {
        final empPayload = _payloadMapper.employeeToRemote(employee);
        await appwriteService.upsertEmployee(
          employee.localUuid,
          _filterPayload('employees', _addIdempotencyKey(empPayload, entry)),
        );
        // ✅ Forensic audit fix (2026-07-22):
        // كان الكود السابق يستدعي getDocument منفصل للتحقق من وجود المستند
        // — لكن النتيجة (remoteDoc) لم تكن تُستخدم إطلاقاً! serverId يُضبط
        // إلى employee.id (محلي) وليس أي قيمة من remoteDoc. وبما أن
        // upsertEmployee نجح (لم يرمِ استثناء)، المستند موجود بالتأكيد.
        // إزالة getDocument تُوفر API call واحد لكل push موظف.
        // للتراجع: أعد استدعاء getDocument قبل database.update.
        await (database.update(database.employees)
              ..where((e) => e.id.equals(employee.id)))
            .write(EmployeesCompanion(serverId: drift.Value(employee.id)));
      } catch (e) {
        _logger.warning(
          '⚠️ فشل رفع الموظف ${employee.id} — سيتم تأجيل سحب الراتب: $e',
          tag: 'SYNC',
        );
        // فشل رفع الموظف — لا نستطيع رفع السحب بدون FK
        // نُعيد false ليبقى في الطابور للمحاولة لاحقاً
        return false;
      }
    } else if (employee == null) {
      // الموظف غير موجود محلياً — سجل يتيم
      _logger.warning(
        '⏳ تأجيل salary_withdrawal: الموظف ${withdrawal.employeeId} غير موجود محلياً (سجل يتيم) — يبقى في الطابور',
        tag: 'SYNC',
      );
      // ✅ (المرحلة 0 — P0.5 / R6) لا نستطيع رفع سحب راتب بلا موظف، لكن
      // الإرجاع true كان يُسقط العنصر من الطابور فيختفي من السحابة إلى
      // الأبد. false = لم يُسلَّم → يبقى processing، وتُعيده reclaimForPush
      // إلى pending في الدورة التالية، فينجح تلقائياً بعد وصول الموظف.
      return false;
    }

    final payload = _payloadMapper.salaryWithdrawalToRemote(
      withdrawal,
      employeeUuid: employee.localUuid,
    );
    final occPayload = await _occPushCheck(
      entity: 'salary_withdrawals',
      documentId: withdrawal.localUuid,
      localPayload: payload,
    );
    // ✅ (وثيقة §7.5) Cloud Wins: نسخة السحابة أحدث — لا يُرفع المتقادم؛
    // العملية عُلّمت superseded_by_cloud والنسخة السحابية ستصل عبر السحب.
    if (occPayload == null) return true;
    await appwriteService.upsertDocument(
      collectionId: AppwriteConfig.salaryWithdrawalsCollectionId,
      documentId: withdrawal.localUuid,
      data: _filterPayload(
        'salary_withdrawals',
        _addIdempotencyKey(occPayload, entry),
      ),
    );
    return true;
  }

  Future<SalaryWithdrawal?> _getSalaryWithdrawalByLocalUuid(
    String localUuid,
  ) async {
    final exact = await (database.select(
      database.salaryWithdrawals,
    )..where((t) => t.localUuid.equals(localUuid))).getSingleOrNull();
    if (exact != null) return exact;

    // localUuid هو الهوية العابرة للأجهزة؛ الشرطات اختلاف تمثيل لا هوية.
    final wanted = _compactUuidToken(localUuid);
    if (wanted.isEmpty) return null;
    final rows = await database.select(database.salaryWithdrawals).get();
    for (final row in rows) {
      if (_compactUuidToken(row.localUuid) == wanted) return row;
    }
    return null;
  }

  /// ✅ (migration 68) تحويل قيمة JSON إلى نص nullable بشكل آمن.
  static String? _asNullableString(Object? value) {
    if (value == null) return null;
    final s = value.toString().trim();
    return s.isEmpty ? null : s;
  }

  /// ✅ (migration 68) حل رابط المرآة سحبة→مصروف وكتابة expense_id الخام.
  ///
  /// المستوى 1: expense_uuid → expenses.local_uuid، مع التحقق من تطابق
  /// الموظف المحلي والمبلغ والتاريخ، ومن عدم تعارض withdrawal_uuid العكسي.
  ///
  /// المستوى 2 (أُلغي 2026-11-03): expense_id الخام من جهاز المصدر لم
  /// يعد يُكتب أبداً — autoincrement جهاز المصدر غير موثوق عبر الأجهزة.
  /// السحبات القديمة بلا expenseUuid تبقى بلا رابط مرآة، وتُجمَّع بملخص
  /// واحد عند المتصلين (انظر _syncSalaryWithdrawals) بدل تحذير لكل سجل.
  ///
  /// ✅ (2026-11-04) المصروف المحذوف ناعماً لا يُحلّ إليه الرابط — نفس
  /// استثناء حارس التحكيم (_prepareSalaryWithdrawalMirrorClaim) و
  /// _relinkMirrorExpenseIds (deleted_at IS NULL). المطالبات التي تشير
  /// لمصروف محذوف (مرايا دُمجت/أزواج فاسدة من الحقبة الرقمية) يمرّرها
  /// الحارس صامتةً لأنه لا يرى المحذوف أصلاً، فكان هذا الفحص يصطدم بها
  /// ويُغرق السجل بخطأ «رفض ربط» لكل مستند مكرر في كل سحب كامل (~90
  /// سطراً بدفعة الإنتاج 2026-11-03 22:17). الآن: لا رابط ولا خطأ —
  /// والمطالبة تبقى مخزّنة كما وصلت (لا حذف بيانات)، ويجمعها المتصلون
  /// في ملخص واحد لكل دفعة.
  ///
  /// ✅ (2026-11-04) مقارنة هوية الموظف بالتوحيد القياسي (trim + بلا
  /// شرطات + lowercase — نفس معيار الحارس قبل الكتابة): uuid الموظف قد
  /// يُخزَّن بصيغتين مختلفتين عبر الأجهزة/الحقب، والمقارنة الخام كانت
  /// ترفض الربط لنفس الموظف خطأً (mismatch شكلي لا حقيقي).
  ///
  /// ⚠️ إذا وُجد expense_uuid لكن المصروف لم يصل محلياً بعد، لا نكتب
  /// الرابط الخام (معروف بأنه غير موثوق عبر الأجهزة) — العمود يبقى null
  /// وexpense_uuid محفوظ في عمود السحبة نفسه، و_relinkMirrorExpenseIds
  /// يُصلح الرابط في دورة لاحقة بعد وصول المصروف.
  ///
  /// تعيد نتيجة الحل (_MirrorLinkOutcome) كي تجمعّها مواقع الاستدعاء
  /// الثلاثة في ملخصات الدفعة (نمط 4fbc328a).
  Future<_MirrorLinkOutcome> _resolveAndWriteMirrorExpenseId({
    required String salaryWithdrawalLocalUuid,
    String? expenseUuid,
  }) async {
    if (expenseUuid == null || expenseUuid.trim().isEmpty) {
      // Remote numeric expense_id is a source-device autoincrement value.
      // It is never safe to copy it into this device because the same number
      // may belong to a completely different expense/employee here. Preserve
      // the existing local value and wait for a UUID-bearing record/relink.
      //
      // ✅ (2026-11-03) لا تحذير لكل سجل هنا: السجلات الأقدم من ميزة رابط
      // المرآة تصل بلا expenseUuid بشكل مشروع (طوفان تحذيرات في سجلات
      // الإنتاج — مئات الأسطر في السحب الأولي لجهاز جديد)، والمطالبات
      // التي نزعها حارس التحكيم سُجِّل سبب نزعها هناك بسياقه الكامل.
      // المتصلون يجمعون الحالة الأولى في سطر ملخص واحد لكل دفعة.
      return _MirrorLinkOutcome.noClaim;
    }
    try {
      // استخدم نفس المطابقة المعيارية في المسار الفوري ومسار الشفاء؛
      // اختلاف الشرطات/حالة الأحرف بين Appwrite وDrive لا ينشئ هوية جديدة.
      final linkedExpense = await _getExpenseByLocalUuid(expenseUuid);
      if (linkedExpense == null) {
        // UUID is authoritative but the expense may not have arrived yet. Do
        // not fall back to the remote numeric id. _relinkMirrorExpenseIds()
        // will resolve it after the expense is pulled.
        return _MirrorLinkOutcome.expenseNotLocal;
      }
      if (linkedExpense.deletedAt != null) {
        // ✅ (2026-11-04) زوج ميت: المصروف محذوف ناعماً (مرآة دُمجت أو
        // بقايا الحقبة الرقمية) — الحارس لم يرَه أصلاً (يستثني المحذوف)
        // فلا معنى لخطأ «رفض ربط» هنا ولا لربط يُكتب: يبقى expense_id
        // فارغاً والمطالبة كما وصلت، ويجمعها المتصل بملخص الدفعة.
        return _MirrorLinkOutcome.expenseDeleted;
      }
      // لا تستخدم أبدًا id رقميًا ناتجًا عن upsert أو مصدر بعيد هنا؛
      // id محلي لكل جهاز وقد يشير إلى سجل مختلف بعد نقل/استعادة البيانات.
      // localUuid هو مفتاح الهوية الوحيد الثابت بين Appwrite وDrive وأي مزود لاحق.
      final withdrawal = await _getSalaryWithdrawalByLocalUuid(
        salaryWithdrawalLocalUuid,
      );
      if (withdrawal == null) {
        _logger.warning(
          '⏳ تعذر ربط المصروف $expenseUuid: السحبة المحلية غير موجودة '
          'بعد upsert (localUuid=$salaryWithdrawalLocalUuid) — ستعاد المحاولة',
          tag: 'SYNC_RELINK',
        );
        return _MirrorLinkOutcome.error;
      }
      final expenseEmployeeLocalUuid = await _employeeLocalUuidForId(
        linkedExpense.relatedId,
      );
      final withdrawalEmployeeLocalUuid = await _employeeLocalUuidForId(
        withdrawal.employeeId,
      );
      final reverseWithdrawalUuid = _compactUuidToken(
        linkedExpense.withdrawalUuid,
      );
      if (reverseWithdrawalUuid.isNotEmpty &&
          reverseWithdrawalUuid != _compactUuidToken(withdrawal.localUuid)) {
        final existingOwner = await database
            .customSelect(
              'SELECT 1 FROM salary_withdrawals '
              "WHERE REPLACE(LOWER(TRIM(local_uuid)), '-', '') = ? "
              'AND deleted_at IS NULL LIMIT 1',
              variables: [drift.Variable.withString(reverseWithdrawalUuid)],
            )
            .get();
        if (existingOwner.isNotEmpty) {
          _logger.warning(
            '⚠️ أُوقف ربط expenseUuid=$expenseUuid بالسحبة '
            '$salaryWithdrawalLocalUuid: withdrawalUuid يشير إلى سحبة نشطة أخرى',
            tag: 'SYNC_RELINK',
          );
          return _MirrorLinkOutcome.employeeMismatch;
        }
      }
      if (!_mirrorMetadataMatches(
        expenseEmployeeUuid: linkedExpense.employeeUuid,
        expenseEmployeeLocalUuid: expenseEmployeeLocalUuid,
        withdrawalEmployeeUuid: withdrawal.employeeUuid,
        withdrawalEmployeeLocalUuid: withdrawalEmployeeLocalUuid,
        expenseAmount: linkedExpense.amount,
        withdrawalAmount: withdrawal.amount,
        expenseDate: linkedExpense.date,
        withdrawalDate: withdrawal.withdrawDate,
      )) {
        _logger.warning(
          '⚠️ أُوقف ربط المرآة للسحبة $salaryWithdrawalLocalUuid '
          'والمصروف $expenseUuid: employeeLocalUuid/amount/date mismatch؛ '
          'لم يُعدّل employeeUuid ولم يُحذف أي مصروف',
          tag: 'SYNC_RELINK',
        );
        // إذا كان العمود الرقمي يشير لهذا المصروف تحديداً فهو رابط غير
        // موثوق؛ إزالته تمنع إبقاء الإسناد الخاطئ مع الإبقاء على السجلين.
        if (withdrawal.expenseId == linkedExpense.id) {
          await database.customStatement(
            'UPDATE salary_withdrawals SET expense_id = NULL WHERE id = ?',
            [withdrawal.id],
          );
        }
        return _MirrorLinkOutcome.employeeMismatch;
      }
      final swAdapter = _adapterRegistry.salaryWithdrawals.adapter;
      if (swAdapter is SalaryWithdrawalsAdapter) {
        await swAdapter.writeExpenseIdRaw(
          database,
          withdrawal.id,
          linkedExpense.id,
        );
      }
      return _MirrorLinkOutcome.linked;
    } catch (e) {
      _logger.warning(
        '⚠️ فشل حل expense_uuid=$expenseUuid للسحبة '
        '$salaryWithdrawalLocalUuid: $e',
        tag: 'SYNC',
      );
      return _MirrorLinkOutcome.error;
    }
  }

  /// ✅ (2026-11-03) حسم تصادم مطالبة رابط المرآة (expense_uuid) قبل
  /// الكتابة — يمنع انكسار الـ upsert على الفهرس الفريد الجزئي
  /// ux_salary_withdrawals_expense_uuid_active.
  ///
  /// المشكلة: الفهرس يفرض «سحبة نشطة واحدة لكل expense_uuid»، لكن
  /// السحابة تحمل مستندات مكررة/قديمة يختلف localUuid فيها وتطالب بنفس
  /// expenseUuid (بقايا استيراد النسخ الاحتياطي وحقبة ما قبل
  /// idempotency — نفس السحبة المنطقية بمعرفين، وأزواج فاسدة من حقبة
  /// expenseId الرقمي). الـ upsert الثاني كان يفشل بـ SqliteException(2067)
  /// — ولا يمكن حمله على ON CONFLICT لأن SQLite لا يقبل الفهارس الجزئية
  /// كأهداف conflict — فيتراكم في قائمة الفشل ويقيّد مؤشر
  /// salary_withdrawals إلى الأبد (نفس الدفعة تُعاد كل دورة بلا تقدم).
  ///
  /// الحسم قبل الكتابة (بالترتيب):
  ///  1) الرقمي الخام expenseId البعيد لا يُخزَّن أبداً (autoincrement جهاز
  ///     المصدر — نفس قرار _resolveAndWriteMirrorExpenseId: الكاتب الشرعي
  ///     الوحيد لعمود expense_id هو حلّ المرآة بالـ UUID؛ كان الـ adapter
  ///     ينسخه خاماً فيبقى خطأً في الصف إن لم يُحلّ الـ UUID لاحقاً).
  ///  2) المصروف صاحب الـ uuid موجود محلياً لموظف مختلف → زوج فاسد:
  ///     تُنزع المطالبة كي لا تحتكر خانة الفهرس الفريد وتحجب السحبة
  ///     الصحيحة (حارس mismatch نفسه لكن قبل الكتابة).
  ///  3) الرابط مطلوب من سحبة نشطة أخرى: ختم المصروف العكسي
  ///     expenses.withdrawal_uuid هو الحَكَم — صاحبه الموثوق يفوز (ويُنزع
  ///     الرابط من المتنازع القائم)، والخاسر يُكتب بلا رابط مرآة.
  ///  4) لا حُكم من المصروف (لم يصل بعد/بلا ختم): تطابق توأم
  ///     (موظف+مبلغ+تاريخ) → مستند مكرر لسجل موجود — يُتخطى كلياً؛
  ///     وإلا فأول مطالِب قائم يفوز والقادم يُكتب بلا رابط.
  ///
  /// تعيد false إذا وجب تخطي المستند (توأم مكرر ممثَّل محلياً)، وإلا true
  /// — وقد تكون data قد عُدّلت (نزع المطالبة/الرقمي الخام) قبل الكتابة.
  Future<bool> _prepareSalaryWithdrawalMirrorClaim(
    Map<String, dynamic> data,
  ) async {
    // (1) الرقمي الخام لا يُخزَّن أبداً من مصدر بعيد.
    data.remove('expenseId');
    data.remove('expense_id');

    final claimRaw = _asNullableString(
      data['expenseUuid'] ?? data['expense_uuid'],
    );
    final claim = _compactUuidToken(claimRaw);
    if (claim.isEmpty) return true;

    final incomingUuid = _compactUuidToken(data['localUuid']);
    final incomingEmployee =
        _employeeIdentityForMirror(
          data['employeeUuid'] ?? data['employee_uuid'],
          data['employeeLocalUuid'] ?? data['employee_local_uuid'],
        ) ??
        '';

    // (2) اتساق الموظف مع المصروف صاحب الـ uuid قبل احتلال خانة الرابط.
    final expenseRows = await database
        .customSelect(
          'SELECT e.id AS eid, e.local_uuid AS elocaluuid, '
          'e.withdrawal_uuid AS wuuid, e.employee_uuid AS empuuid, '
          'e.related_id AS erelatedid, e.amount AS eamount, e.date AS edate, '
          '(SELECT emp.local_uuid FROM employees emp '
          ' WHERE emp.id = e.related_id LIMIT 1) AS eemployee_local_uuid '
          'FROM expenses e '
          "WHERE REPLACE(LOWER(TRIM(e.local_uuid)), '-', '') = ? "
          'AND e.deleted_at IS NULL',
          variables: [drift.Variable.withString(claim)],
        )
        .get();
    if (expenseRows.length > 1) {
      data.remove('expenseUuid');
      data.remove('expense_uuid');
      _logger.warning(
        '⚠️ أُوقفت مطالبة $claimRaw: توجد مصروفات متعددة بالهوية نفسها؛ '
        'لم يُغيّر employeeUuid ولم يُحذف أي مصروف',
        tag: 'SYNC_RELINK',
      );
      return true;
    }
    if (expenseRows.isNotEmpty) {
      final expense = expenseRows.first;
      final incomingLocalEmployee =
          data['employeeLocalUuid'] ?? data['employee_local_uuid'];
      final incomingAmount = data['amount'];
      final incomingDate =
          data['withdrawDate'] ?? data['withdraw_date'] ?? data['date'];
      final incomingEmployeeUuid =
          data['employeeUuid'] ?? data['employee_uuid'];
      if (!_mirrorMetadataMatches(
        expenseEmployeeUuid: expense.read<String?>('empuuid'),
        expenseEmployeeLocalUuid: expense.read<String?>('eemployee_local_uuid'),
        withdrawalEmployeeUuid: incomingEmployeeUuid,
        withdrawalEmployeeLocalUuid: incomingLocalEmployee,
        expenseAmount: expense.read<double>('eamount'),
        withdrawalAmount: incomingAmount,
        expenseDate: expense.read<String>('edate'),
        withdrawalDate: incomingDate,
      )) {
        data.remove('expenseUuid');
        data.remove('expense_uuid');
        _logger.warning(
          '⚠️ نُزعت مطالبة رابط المرآة قبل الكتابة: السحبة '
          '${data['localUuid']} لا تطابق المصروف $claimRaw في '
          'employeeLocalUuid/amount/date — بقي employeeUuid والمصروف كما هما',
          tag: 'SYNC_RELINK',
        );
        return true;
      }
      // withdrawalUuid في المصروف مرجع عكسي صريح؛ لا نسمح لمطالبة أخرى
      // بأخذ مصروف يعلن ملكيته لسحبة نشطة مختلفة، حتى إن لم يكن لديها
      // expenseUuid بعد.
      final reverseOwner = _compactUuidToken(expense.read<String?>('wuuid'));
      if (reverseOwner.isNotEmpty && reverseOwner != incomingUuid) {
        final ownerRows = await database
            .customSelect(
              'SELECT local_uuid FROM salary_withdrawals '
              "WHERE REPLACE(LOWER(TRIM(local_uuid)), '-', '') = ? "
              'AND deleted_at IS NULL LIMIT 1',
              variables: [drift.Variable.withString(reverseOwner)],
            )
            .get();
        if (ownerRows.isNotEmpty) {
          data.remove('expenseUuid');
          data.remove('expense_uuid');
          _logger.warning(
            '⚠️ نُزعت مطالبة السحبة ${data['localUuid']} بالمصروف '
            '$claimRaw: withdrawalUuid يعلن ملكية سحبة نشطة أخرى؛ '
            'لم يُغيّر employeeUuid ولم يُحذف المصروف',
            tag: 'SYNC_RELINK',
          );
          return true;
        }
      }
    }

    // (3) هل تطالب سحبة نشطة أخرى بنفس الرابط؟
    final claimantRows = await database
        .customSelect(
          'SELECT w.id AS wid, w.local_uuid AS wuuid, w.employee_uuid AS '
          'empuuid, w.employee_id AS employee_id, w.amount AS amount, '
          'w.withdraw_date AS wdate, '
          '(SELECT emp.local_uuid FROM employees emp '
          ' WHERE emp.id = w.employee_id LIMIT 1) AS employee_local_uuid '
          'FROM salary_withdrawals w '
          "WHERE REPLACE(LOWER(TRIM(w.expense_uuid)), '-', '') = ? "
          "AND REPLACE(LOWER(TRIM(w.local_uuid)), '-', '') != ? "
          'AND w.deleted_at IS NULL',
          variables: [
            drift.Variable.withString(claim),
            drift.Variable.withString(incomingUuid),
          ],
        )
        .get();
    if (claimantRows.isEmpty) return true;
    if (expenseRows.isNotEmpty) {
      final ownerUuid = _compactUuidToken(
        expenseRows.first.read<String?>('wuuid'),
      );
      if (ownerUuid.isNotEmpty && ownerUuid == incomingUuid) {
        // ختم المصروف يثبت مالك الرابط؛ أزل جميع المطالبات المنافسة
        // (قد توجد صيغ UUID قديمة لا يكشفها الفهرس الخام).
        for (final claimant in claimantRows) {
          await database.customStatement(
            'UPDATE salary_withdrawals SET expense_uuid = NULL, '
            'expense_id = NULL WHERE id = ?',
            [claimant.read<int>('wid')],
          );
        }
        _logger.info(
          '🔗 نُقل رابط المرآة ($claimRaw) من ${claimantRows.length} '
          'مطالِب متعارض إلى صاحبه الموثوق ${data['localUuid']} '
          'وفق expenses.withdrawal_uuid',
          tag: 'SYNC_RELINK',
        );
        return true;
      }
    }

    if (claimantRows.length > 1) {
      data.remove('expenseUuid');
      data.remove('expense_uuid');
      _logger.warning(
        '⚠️ أُوقفت مطالبة السحبة ${data['localUuid']} بالمصروف $claimRaw: '
        'توجد عدة سحبات نشطة بالهوية المعيارية نفسها؛ لم يُختر مرشح بالترتيب',
        tag: 'SYNC_RELINK',
      );
      return true;
    }
    final claimant = claimantRows.single;

    // (4-أ) توأم مطابق (موظف+مبلغ+تاريخ) → مستند مكرر لسجل موجود.
    final claimantEmployee =
        _employeeIdentityForMirror(
          claimant.read<String?>('empuuid'),
          claimant.read<String?>('employee_local_uuid'),
        ) ??
        '';
    final incomingAmount = (data['amount'] as num?)?.toDouble();
    final claimantAmount = claimant.read<double>('amount');
    final incomingDate = (data['withdrawDate'] ?? data['withdraw_date'])
        ?.toString();
    final claimantDate = claimant.read<String>('wdate');
    final sameEmployee =
        claimantEmployee.isNotEmpty && claimantEmployee == incomingEmployee;
    final sameAmount =
        incomingAmount != null &&
        (incomingAmount - claimantAmount).abs() < 0.001;
    final incomingDateToken = _mirrorDateToken(incomingDate);
    final sameDate =
        incomingDateToken != null &&
        incomingDateToken == _mirrorDateToken(claimantDate);
    if (sameEmployee && sameAmount && sameDate) {
      _logger.debug(
        '🧹 تخطي مستند سحبة مكرر ${data['localUuid']} — السحبة '
        '${claimant.read<String?>('wuuid')} توأمه وتمتلك الرابط $claimRaw '
        'محلياً',
        tag: 'SYNC_RELINK',
      );
      return false;
    }

    // (4-ب) أول مطالِب قائم يفوز.
    data.remove('expenseUuid');
    data.remove('expense_uuid');
    _logger.warning(
      '⚠️ نُزعت مطالبة السحبة ${data['localUuid']} بالرابط $claimRaw — '
      'مملوك مسبقاً للسحبة ${claimant.read<String?>('wuuid')} وليس توأماً '
      'ولا حكماً من المصروف (أول مطالِب يفوز)',
      tag: 'SYNC_RELINK',
    );
    return true;
  }

  /// هوية الموظف الموثوقة للمطابقة: employeeUuid وemployeeLocalUuid يجب أن
  /// يتفقا إن توفرا معاً. يُستخدم UUID المستخرج من FK المحلي فقط عند غياب
  /// الحقل الصريح؛ لا نعيد كتابة employeeUuid ولا نستخدم أرقاماً عابرة للأجهزة.
  String? _employeeIdentityForMirror(
    Object? employeeUuid,
    Object? employeeLocalUuid,
  ) {
    final uuid = _compactUuidToken(employeeUuid);
    final localUuid = _compactUuidToken(employeeLocalUuid);
    if (uuid.isNotEmpty && localUuid.isNotEmpty && uuid != localUuid) {
      return null;
    }
    final identity = uuid.isNotEmpty ? uuid : localUuid;
    return identity.isEmpty ? null : identity;
  }

  String? _mirrorDateToken(Object? value) {
    final raw = (value?.toString() ?? '').trim();
    if (raw.isEmpty) return null;
    final parsed = DateTime.tryParse(raw);
    if (parsed != null) {
      final y = parsed.year.toString().padLeft(4, '0');
      final m = parsed.month.toString().padLeft(2, '0');
      final d = parsed.day.toString().padLeft(2, '0');
      return '$y-$m-$d';
    }
    // احتياط للقيم التاريخية التي تحتوي وقتاً بعد تاريخ ISO.
    if (RegExp(r'^\d{4}-\d{2}-\d{2}').hasMatch(raw)) {
      return raw.substring(0, 10);
    }
    return null;
  }

  bool _mirrorMetadataMatches({
    required Object? expenseEmployeeUuid,
    required Object? expenseEmployeeLocalUuid,
    required Object? withdrawalEmployeeUuid,
    required Object? withdrawalEmployeeLocalUuid,
    required Object? expenseAmount,
    required Object? withdrawalAmount,
    required Object? expenseDate,
    required Object? withdrawalDate,
  }) {
    final expenseEmployee = _employeeIdentityForMirror(
      expenseEmployeeUuid,
      expenseEmployeeLocalUuid,
    );
    final withdrawalEmployee = _employeeIdentityForMirror(
      withdrawalEmployeeUuid,
      withdrawalEmployeeLocalUuid,
    );
    if (expenseEmployee == null ||
        withdrawalEmployee == null ||
        expenseEmployee != withdrawalEmployee) {
      return false;
    }
    final eAmount = expenseAmount is num
        ? expenseAmount.toDouble()
        : double.tryParse(expenseAmount?.toString() ?? '');
    final wAmount = withdrawalAmount is num
        ? withdrawalAmount.toDouble()
        : double.tryParse(withdrawalAmount?.toString() ?? '');
    if (eAmount == null ||
        wAmount == null ||
        !eAmount.isFinite ||
        !wAmount.isFinite ||
        (eAmount - wAmount).abs() >= 0.001) {
      return false;
    }
    final eDate = _mirrorDateToken(expenseDate);
    final wDate = _mirrorDateToken(withdrawalDate);
    return eDate != null && wDate != null && eDate == wDate;
  }

  Future<String?> _employeeLocalUuidForId(int? employeeId) async {
    if (employeeId == null) return null;
    final employee =
        await (database.select(database.employees)
              ..where((e) => e.id.equals(employeeId))
              ..limit(1))
            .getSingleOrNull();
    return employee?.localUuid;
  }

  /// ✅ (2026-11-03) تطبيع UUID للمقارنة: trim + بدون الشرطات + lowercase
  /// — يطابق REPLACE(LOWER(TRIM(col)), '-', '') في استعلامات الحارس أعلاه.
  String _compactUuidToken(Object? value) =>
      (value?.toString() ?? '').trim().replaceAll('-', '').toLowerCase();

  /// ✅ (migration 68) إصلاح روابط المرآة salary_withdrawals.expense_id
  /// عبر expense_uuid المخزّن على السحبة نفسه — يُشغَّل في كل دورة مزامنة
  /// بعد سحب المصروفات، فيصلح الروابط التي وصل مصروفها متأخراً، وكذلك
  /// يصحح الروابط الخاطئة المكتوبة تاريخياً (expense_id يشير إلى مصروف
  /// محلي لا يطابق expense_uuid).
  /// يعيد عدد الروابط المُصلحة.
  Future<int> _relinkMirrorExpenseIds() async {
    var relinked = 0;
    try {
      // لا يكفي expenseUuid وحده لإسناد سجل مالي. نطلب تطابق UUID في
      // الاتجاه الصحيح، وهوية الموظف المحلية (employeeLocalUuid/employeeUuid)،
      // والمبلغ والتاريخ. القيم غير الحاسمة لا تُربط ولا تُحذف.
      final rows = await database
          .customSelect(
            'SELECT w.id AS wid, w.local_uuid AS wlocaluuid, '
            'w.expense_id AS current_expense_id, w.expense_uuid AS wexpenseuuid, '
            'w.employee_uuid AS wemployeeuuid, w.employee_id AS wemployeeid, '
            'w.amount AS wamount, w.withdraw_date AS wdate, '
            'e.id AS eid, e.local_uuid AS elocaluuid, '
            'e.employee_uuid AS eemployeeuuid, e.related_id AS erelatedid, '
            'e.amount AS eamount, e.date AS edate, '
            '(SELECT emp.local_uuid FROM employees emp '
            ' WHERE emp.id = w.employee_id LIMIT 1) AS wemployee_local_uuid, '
            '(SELECT emp.local_uuid FROM employees emp '
            ' WHERE emp.id = e.related_id LIMIT 1) AS eemployee_local_uuid '
            'FROM salary_withdrawals w JOIN expenses e ON '
            "REPLACE(LOWER(TRIM(e.local_uuid)), '-', '') = "
            "REPLACE(LOWER(TRIM(w.expense_uuid)), '-', '') "
            'WHERE w.expense_uuid IS NOT NULL AND TRIM(w.expense_uuid) != \'\' '
            'AND w.deleted_at IS NULL AND e.deleted_at IS NULL '
            'AND (e.withdrawal_uuid IS NULL OR TRIM(e.withdrawal_uuid) = \'\' '
            'OR REPLACE(LOWER(TRIM(e.withdrawal_uuid)), \'-\', \'\') = '
            "REPLACE(LOWER(TRIM(w.local_uuid)), '-', '') "
            'OR NOT EXISTS (SELECT 1 FROM salary_withdrawals owner '
            'WHERE REPLACE(LOWER(TRIM(owner.local_uuid)), \'-\', \'\') = '
            'REPLACE(LOWER(TRIM(e.withdrawal_uuid)), \'-\', \'\') '
            'AND owner.deleted_at IS NULL)) '
            'AND (w.expense_id IS NULL OR w.expense_id != e.id)',
          )
          .get();

      final rowsByWithdrawal = <int, List<dynamic>>{};
      for (final row in rows) {
        rowsByWithdrawal.putIfAbsent(row.read<int>('wid'), () => []).add(row);
      }
      for (final entry in rowsByWithdrawal.entries) {
        // localUuid المصروف يجب أن يكون فريداً قبل أن نستخدم metadata
        // لتأكيد الرابط؛ تكرار UUID لا يتحول إلى تخمين بالمرشح الأقرب.
        if (entry.value.length != 1) continue;
        final candidates = entry.value.where((row) {
          return _mirrorMetadataMatches(
            expenseEmployeeUuid: row.read<String?>('eemployeeuuid'),
            expenseEmployeeLocalUuid: row.read<String?>('eemployee_local_uuid'),
            withdrawalEmployeeUuid: row.read<String?>('wemployeeuuid'),
            withdrawalEmployeeLocalUuid: row.read<String?>(
              'wemployee_local_uuid',
            ),
            expenseAmount: row.read<double>('eamount'),
            withdrawalAmount: row.read<double>('wamount'),
            expenseDate: row.read<String>('edate'),
            withdrawalDate: row.read<String>('wdate'),
          );
        }).toList();
        // UUID مكرر بصيغ مختلفة أو أكثر من مرشح صالح = غموض؛ لا نختار
        // صفاً بالترتيب ولا نستعمل updated_at كبديل عن دليل الملكية.
        if (candidates.length != 1) continue;
        final row = candidates.single;
        final wid = row.read<int>('wid');
        final resolved = row.read<int>('eid');
        final current = row.read<int?>('current_expense_id');
        if (current == resolved) continue;
        await database.customStatement(
          'UPDATE salary_withdrawals SET expense_id = ? WHERE id = ?',
          [resolved, wid],
        );
        relinked++;
        _logger.debug(
          '🩹 إصلاح رابط المرآة للسحبة ${row.read<String?>('wlocaluuid')} '
          '→ المصروف ${row.read<String?>('elocaluuid')} وفق UUID الموظف '
          'والمبلغ والتاريخ',
          tag: 'SYNC_RELINK',
        );
      }
      if (relinked > 0) {
        _logger.info(
          '✅ إصلاح $relinked رابط مرآة سحبة→مصروف بعد التحقق من '
          'expenseUuid وemployeeLocalUuid والمبلغ والتاريخ',
          tag: 'SYNC_RELINK',
        );
      }
    } catch (e, st) {
      _logger.error(
        '❌ فشل إصلاح روابط المرآة عبر expense_uuid',
        error: e,
        stackTrace: st,
        tag: 'SYNC_RELINK',
      );
    }
    return relinked;
  }

  /// ✅ (هجرة 68) الاتجاه العكسي: إصلاح/تعبئة ختم المصروف
  /// `expenses.withdrawal_uuid` من `salary_withdrawals.expense_uuid`.
  ///
  /// يعالج ثلاث حالات:
  /// 1. **الختم الذاتي الفاسد**: خطأ تاريخي في مسارات الإنشاء/التعديل كان
  ///    يختم المصروف بهويته هو (`withdrawal_uuid == local_uuid`) بدل هوية
  ///    المرآة — فيكسر حلّ الهوية ويُوقع النظام على المطابقات البيانية.
  /// 2. **ختم يشير لسحبة لم تعد موجودة** (حُذفت أو رُحّلت).
  /// 3. **ختم مفقود** لمصروف تعلن مرآة قائمة ارتباطها به عبر
  ///    `expense_uuid`.
  ///
  /// لا يكفي أي رابط منفرد: يجب أن تتوافق expenseUuid/withdrawalUuid إن
  /// وُجدتا، مع تطابق employeeLocalUuid والموظف والمبلغ والتاريخ. لا يُستبدل
  /// ختم نشط يشير إلى سحبة أخرى. يعيد عدد الصفوف المُصلحة.
  Future<int> _relinkExpenseWithdrawalUuids() async {
    var relinked = 0;
    try {
      // المطابقة لا تعتمد على expenseUuid وحده: يجب أن يطابق expenseUuid
      // سحبةً واحدةً مع localUuid للمصروف، ويجب توافق employeeLocalUuid
      // (المخزّن محلياً في employeeUuid/موظف FK) والمبلغ والتاريخ. إذا كان
      // withdrawalUuid الحالي يشير إلى سحبة نشطة أخرى نحترمه ولا نستبدله.
      final rows = await database
          .customSelect(
            'SELECT e.id AS eid, e.local_uuid AS e_uuid, '
            'e.withdrawal_uuid AS current_w_uuid, '
            'e.employee_uuid AS eemployeeuuid, e.related_id AS erelatedid, '
            'e.amount AS eamount, e.date AS edate, '
            'w.local_uuid AS candidate_w_uuid, w.expense_uuid AS wexpense_uuid, '
            'w.employee_uuid AS wemployeeuuid, w.employee_id AS wemployeeid, '
            'w.amount AS wamount, w.withdraw_date AS wdate, '
            '(SELECT emp.local_uuid FROM employees emp '
            ' WHERE emp.id = e.related_id LIMIT 1) AS eemployee_local_uuid, '
            '(SELECT emp.local_uuid FROM employees emp '
            ' WHERE emp.id = w.employee_id LIMIT 1) AS wemployee_local_uuid '
            'FROM expenses e JOIN salary_withdrawals w ON '
            "REPLACE(LOWER(TRIM(w.expense_uuid)), '-', '') = "
            "REPLACE(LOWER(TRIM(e.local_uuid)), '-', '') OR "
            "REPLACE(LOWER(TRIM(e.withdrawal_uuid)), '-', '') = "
            "REPLACE(LOWER(TRIM(w.local_uuid)), '-', '') "
            'WHERE e.local_uuid IS NOT NULL AND TRIM(e.local_uuid) != \'\' '
            'AND e.deleted_at IS NULL AND w.deleted_at IS NULL',
          )
          .get();

      final rowsByExpense = <int, List<dynamic>>{};
      for (final row in rows) {
        rowsByExpense.putIfAbsent(row.read<int>('eid'), () => []).add(row);
      }
      for (final entry in rowsByExpense.entries) {
        final expenseRows = entry.value;
        final expense = expenseRows.first;
        final current = (expense.read<String?>('current_w_uuid') ?? '').trim();
        final currentCompact = _compactUuidToken(current);
        final expenseUuid = _compactUuidToken(expense.read<String?>('e_uuid'));
        if (currentCompact.isNotEmpty && currentCompact != expenseUuid) {
          final currentIsActive = await database
              .customSelect(
                'SELECT 1 FROM salary_withdrawals '
                "WHERE REPLACE(LOWER(TRIM(local_uuid)), '-', '') = ? "
                'AND deleted_at IS NULL LIMIT 1',
                variables: [drift.Variable.withString(currentCompact)],
              )
              .get();
          if (currentIsActive.isNotEmpty) continue;
        }
        final validCandidates = expenseRows.where((row) {
          final candidateUuid = _compactUuidToken(
            row.read<String?>('candidate_w_uuid'),
          );
          final expenseLink = currentCompact;
          final withdrawalLink = _compactUuidToken(
            row.read<String?>('wexpense_uuid'),
          );
          final reversePointsHere =
              expenseLink.isNotEmpty && expenseLink == candidateUuid;
          final forwardPointsHere =
              withdrawalLink.isNotEmpty && withdrawalLink == expenseUuid;
          // كلا الرابطين موجودان؟ يجب أن يؤكدا الزوج نفسه، لا أن يتعارضا.
          final linksAgree =
              withdrawalLink.isEmpty || withdrawalLink == expenseUuid;
          if ((!reversePointsHere && !forwardPointsHere) || !linksAgree) {
            return false;
          }
          return _mirrorMetadataMatches(
            expenseEmployeeUuid: row.read<String?>('eemployeeuuid'),
            expenseEmployeeLocalUuid: row.read<String?>('eemployee_local_uuid'),
            withdrawalEmployeeUuid: row.read<String?>('wemployeeuuid'),
            withdrawalEmployeeLocalUuid: row.read<String?>(
              'wemployee_local_uuid',
            ),
            expenseAmount: row.read<double>('eamount'),
            withdrawalAmount: row.read<double>('wamount'),
            expenseDate: row.read<String>('edate'),
            withdrawalDate: row.read<String>('wdate'),
          );
        }).toList();
        // لا نختار أحدث سحبة عند وجود أكثر من مرشح؛ العلاقة الملتبسة
        // تبقى كما هي حتى تصل أدلة هوية فريدة.
        if (validCandidates.length != 1) continue;
        final row = validCandidates.single;
        final resolved =
            (row.read<String?>('candidate_w_uuid') as String? ?? '').trim();
        if (resolved.isEmpty || _compactUuidToken(resolved) == currentCompact) {
          continue;
        }
        final eid = row.read<int>('eid');
        await database.customStatement(
          'UPDATE expenses SET withdrawal_uuid = ? WHERE id = ?',
          [resolved, eid],
        );
        relinked++;
        _logger.debug(
          '🩹 إصلاح الختم العكسي للمصروف ${row.read<String?>('e_uuid')} '
          '→ السحبة $resolved بعد التحقق من employeeLocalUuid والمبلغ والتاريخ',
          tag: 'SYNC_RELINK',
        );
        // دفع الإصلاح كتحديث للعملية نفسها دون تعديل employeeUuid.
        final eUuid = row.read<String?>('e_uuid') as String?;
        if (eUuid != null && eUuid.isNotEmpty) {
          try {
            final nowEpoch = DateTime.now().millisecondsSinceEpoch ~/ 1000;
            await outboxDao.merge(
              entity: 'expenses',
              op: 'update',
              localUuid: eUuid,
              payload: {'lastModified': nowEpoch},
              clientTs: nowEpoch,
            );
          } catch (e) {
            _logger.warning(
              '⚠️ تعذّر جدولة دفع الختم العكسي للمصروف $eUuid: $e',
              tag: 'SYNC_RELINK',
            );
          }
        }
      }
      if (relinked > 0) {
        _logger.info(
          '✅ إصلاح $relinked ختم عكسي مصروف→سحبة عبر UUIDs والتحقق '
          'من الموظف والمبلغ والتاريخ',
          tag: 'SYNC_RELINK',
        );
      }
    } catch (e, st) {
      _logger.error(
        '❌ فشل إصلاح الأختام العكسية مصروف→سحبة',
        error: e,
        stackTrace: st,
        tag: 'SYNC_RELINK',
      );
    }
    return relinked;
  }

  /// جسر اختباري لإصلاح الأختام العكسية (مصروف → سحبة) بالهوية —
  /// بنفس نمط [syncSalaryWithdrawalsForTesting]: الكود الإنتاجي نفسه
  /// بلا محاكاة ولا شبكة.
  @visibleForTesting
  Future<int> relinkExpenseWithdrawalUuidsForTesting() =>
      _relinkExpenseWithdrawalUuids();

  /// ✅ (2026-11-04) جسر اختباري لإعادة الربط المؤجلة (سحبة → مصروف)
  /// عبر expense_uuid — بنفس نمط الجسر العكسي أعلاه: يُثبت أن مطابقة
  /// UUID الموحدة (شرطات/حالة) تحل الروابط التي وصل مصروفها متأخراً.
  @visibleForTesting
  Future<int> relinkMirrorExpenseIdsForTesting() => _relinkMirrorExpenseIds();

  Map<String, dynamic> _roomToRemote(Room room) =>
      _payloadMapper.roomToRemote(room);

  Map<String, dynamic> _bookingToRemote(Booking booking) =>
      _payloadMapper.bookingToRemote(booking);

  Map<String, dynamic> _expenseToRemote(Expense expense) =>
      _payloadMapper.expenseToRemote(expense);

  /// ✅ (2026-11-02) إثراء employeeUuid موحّد لمساري رفع المصروفات
  /// (outbox + الشامل) — إصلاح جوهري لـ «تعارضات مصروفات الرواتب»:
  ///
  /// عمود employeeUuid قد يكون:
  ///   1. فارغاً (صفوف قديمة قبل PR #601 / صفوف مسحوبة قبل إصلاح
  ///      employee_uuid) — المسار الشامل كان يرفعها بلا أي رابط موظف
  ///      → يتيمة على الأجهزة الأخرى لا يُعيد الـ relink ربطها (لا uuid).
  ///   2. متقادماً (مسار عدّل relatedId دون تحديث العمود) — الرفع
  ///      بقيمته القديمة يربط المصروف بموظف سابق على بقية الأجهزة.
  ///
  /// القاعدة هنا: الاشتقاق الطازج من relatedId الحالي هو المرجع عند
  /// توفره؛ وعند تعذّر الحل (صف الموظف غائب محلياً) نُبقي قيمة العمود
  /// إن وُجدت — لا نُسقط رابطاً صالحاً لأن جهازنا فقد صف الموظف.
  Future<Map<String, dynamic>> _expenseToRemoteWithEmployeeLink(
    Expense expense, {
    Map<int, Employee>? employeeById,
  }) async {
    final payload = _expenseToRemote(expense);
    if (expense.relatedId != null &&
        _isSalaryExpenseType(expense.expenseType)) {
      Employee? employee;
      final preloaded = employeeById;
      if (preloaded != null) {
        // ✅ تسريع (2026-12): مسار الرفع الشامل يمرر الفهرس الجاهز بدل
        // استعلام SQL لكل صف (كان N+1 حقيقياً).
        employee = preloaded[expense.relatedId];
      } else {
        employee =
            await (database.select(database.employees)
                  ..where((e) => e.id.equals(expense.relatedId!))
                  ..limit(1))
                .getSingleOrNull();
      }
      if (employee != null && employee.localUuid.isNotEmpty) {
        payload['employeeUuid'] = employee.localUuid;
      }
    }
    return payload;
  }

  /// ✅ (2026-11-02) جسر اختباري لعقد إثراء employeeUuid — نفس نمط
  /// syncBookingsForTesting (انظر expenses_device_local_ids_conflict_test.dart).
  @visibleForTesting
  Future<Map<String, dynamic>> expenseToRemoteWithEmployeeLinkForTesting(
    Expense expense,
  ) => _expenseToRemoteWithEmployeeLink(expense);

  Map<String, dynamic> _paymentToRemote(Payment payment) =>
      _payloadMapper.paymentToRemote(payment);

  Map<String, dynamic> _debtToRemote(Debt debt) =>
      _payloadMapper.debtToRemote(debt);

  /// هل نوع المصروف مرتبط بالرواتب
  static bool _isSalaryExpenseType(String type) =>
      PayloadMapper.isSalaryExpenseType(type);

  // ─── Delta Sync ────────────────────────────────────────────────────────

  // ملاحظة (2026-08-31): أُزيلت الأغلفة الخاصة غير المستخدمة
  // (_getBookingNightsPullTs، _updateBookingNightsPullTs،
  // _bookingNightsDeltaQueries) — كانت بقايا مسار Delta القديم
  // قبل مسار السحب الموحد (UnifiedPullEngine) الذي يقرأ المؤشرات
  // من SyncCheckpointStore مباشرة. الدوال العامة في SyncPullService
  // بقيت لأن اختبارات الوحدات تستخدمها.

  /// تنظيف احتياطي لسجلات Outbox المكتملة القديمة بعد سحب ناجح.
  /// لا تُحذف سجلات pending/processing/failed/dead بناءً على pull أو timestamp؛
  /// سجل Outbox غير المكتمل يُحذف فقط عند إقرار رفع الحمولة المحلية.
  /// يقتصر التنظيف على source='local' ولا يمس عناصر 'restore'.
  Future<int> _cleanupOutboxAfterPull() async {
    int totalRemoved = 0;

    // الكيانات الرئيسية التي يتم مزامنتها مع جدول UUID المقابل
    const entityUuidMap = {
      'rooms': 'rooms',
      'bookings': 'bookings',
      'employees': 'employees',
      'expenses': 'expenses',
      'payments': 'payments',
      'debts': 'debts',
      'guest_infos': 'guest_infos',
      'salary_withdrawals': 'salary_withdrawals',
      'salary_carry_over_logs': 'salary_carry_over_logs',
      'booking_price_adjustments': 'booking_price_adjustments',
      'shift_notes': 'shift_notes',
      'blacklist': 'blacklist',
      'booking_notes': 'booking_notes',
      'booking_nights': 'booking_nights',
      'cash_transactions': 'cash_transactions',
      'salary_cycles': 'salary_cycles',
      'salary_payments': 'salary_payments',
      'price_adjustments': 'price_adjustments',
      'audit_logs': 'audit_logs',
      'payment_voids': 'payment_voids',
      'inventory_items': 'inventory_items',
      'inventory_transactions': 'inventory_transactions',
    };

    for (final entity in entityUuidMap.keys) {
      try {
        // جلب السجلات المكتملة فقط. السجلات غير المسلّمة (pending/processing/
        // failed/dead) لا يجوز حذفها اعتماداً على بيانات pull أو مقارنة الوقت.
        final outboxEntries =
            await (database.select(database.outbox)..where(
                  (t) =>
                      t.entity.equals(entity) &
                      t.source.equals('local') &
                      t.processingStatus.equals('completed'),
                ))
                .get();

        if (outboxEntries.isEmpty) continue;

        // هذه سجلات completed فقط (تحقق ذلك أعلاه). حتى هنا لا نحذف إلا
        // بعد تأكيد وجود السجل/الإصدار على الخادم؛ أي حالة ملتبسة تبقى محفوظة.
        final uuidsToRemove = <String>[];
        for (final entry in outboxEntries) {
          // فقط عناصر source='local' تفحص (الاستعلام أعلاه يضمن ذلك)
          final localData = await _getLocalLastModified(
            entity,
            entry.localUuid,
          );
          if (localData == null) {
            // السجل المحلي غير موجود. لا نحذف السجل المكتمل إلا بعد تأكيد
            // وصول UUID نفسه إلى الخادم؛ أخطاء الشبكة أو غياب المستند تبقيه.
            if (await _isEntryDeliveredToServer(entity, entry)) {
              uuidsToRemove.add(entry.localUuid);
            }
            continue;
          }

          if (localData > entry.clientTs) {
            // قد تكون المقارنة متأثرة بانحراف الساعة؛ نحتاج تأكيداً مباشراً
            // بأن UUID نفسه موجود على الخادم وبطابع زمني كافٍ قبل الحذف.
            if (await _isEntryDeliveredToServer(entity, entry)) {
              uuidsToRemove.add(entry.localUuid);
            }
          }
          // في جميع الحالات الملتبسة نحتفظ بالسجل ولا نخمن أنه سُلّم.
        }

        if (uuidsToRemove.isEmpty) continue;

        final removed = await outboxDao.removePulledEntities(
          uuidsToRemove,
          entity: entity,
        );
        totalRemoved += removed;
      } catch (e) {
        _logger.warning('فشل تنظيف outbox للكيان $entity: $e', tag: 'SYNC');
      }
    }

    return totalRemoved;
  }

  /// ✅ Fix C: يتحقق من أن تغيير outbox المعلّق قد وصل فعلاً إلى الخادم
  /// قبل السماح بحذفه من outbox في `_cleanupOutboxAfterPull`.
  ///
  /// المشكلة: الاعتماد على `localData > entry.clientTs` وحده لحذف العنصر
  /// خطير عند انحراف الساعة (clock skew) أو أثناء تعارضات المزامنة اللحظية،
  /// إذ قد يتحقق الشرط زوراً فيُحذف تغيير محلي لم يصل الخادم بعد → فقدان صامت.
  ///
  /// معرّف المستند على الخادم يساوي `localUuid` (upsert idempotent)، لذا نقرأ
  /// المستند مباشرة ونقارن طابعه الزمني بـ `clientTs`.
  ///
  /// يُرجع `true` فقط عند التأكد من الوصول:
  ///   - يوجد مستند بنفس `localUuid` على الخادم، و
  ///   - طابعه الزمني >= `clientTs` (الخادم لديه هذا التغيير أو أحدث منه).
  /// يُرجع `false` بشكل آمن في كل ما عدا ذلك (غير موجود / أقدم / بلا طابع زمني /
  /// كيان غير معروف / خطأ شبكة) → نُبقي العنصر ليُعاد رفعه.
  Future<bool> _isEntryDeliveredToServer(
    String entity,
    OutboxData entry,
  ) async {
    final collectionId = _entityToCollectionId(entity);
    if (collectionId == null) return false; // كيان غير معروف → لا نحذف

    try {
      final remoteDoc = await appwriteService.getDocument(
        collectionId: collectionId,
        documentId: entry.localUuid,
        suppressErrorLog: true, // 404 متوقع للعناصر التي لم تصل الخادم بعد
      );
      final remoteData = Map<String, dynamic>.from(remoteDoc.data);

      // استخراج الطابع الزمني البعيد (يطابق منطق _isRemoteDataNewer)
      final remoteLastModified =
          _asIntNullable(remoteData['lastModified']) ??
          _asIntNullable(remoteData['last_modified']) ??
          _asIntNullable(remoteData['lastModifiedEpoch']);

      // مصدر احتياطي: $updatedAt من Appwrite (ISO-8601) متوفر دائماً
      int? remoteUpdatedAtSec;
      final updatedAtStr = remoteDoc.$updatedAt;
      if (updatedAtStr.isNotEmpty) {
        final dt = DateTime.tryParse(updatedAtStr);
        if (dt != null) remoteUpdatedAtSec = dt.millisecondsSinceEpoch ~/ 1000;
      }

      final effectiveRemoteTs = remoteLastModified ?? remoteUpdatedAtSec;
      if (effectiveRemoteTs == null) {
        // لا يمكن تحديد طابع زمني بعيد → لا نجزم بالوصول → نُبقي العنصر
        return false;
      }

      // تطبيع وحدة الزمن إلى الثواني قبل المقارنة (clientTs بالثواني)
      final normalizedRemoteTs = effectiveRemoteTs > 10000000000
          ? effectiveRemoteTs ~/ 1000
          : effectiveRemoteTs;
      final normalizedClientTs = entry.clientTs > 10000000000
          ? entry.clientTs ~/ 1000
          : entry.clientTs;

      // الخادم لديه هذا التغيير (أو أحدث) → الحذف آمن
      return normalizedRemoteTs >= normalizedClientTs;
    } catch (e) {
      // 404 (غير موجود) أو خطأ شبكة → لا نجزم بالوصول → نُبقي العنصر بأمان
      _logger.debug(
        'Fix C: تعذّر تأكيد وصول ${entry.localUuid} إلى الخادم ($e) — نُبقي العنصر',
        tag: 'SYNC',
      );
      return false;
    }
  }

  /// ✅ Sync Safety Wave 4 (2026-08-12): تنظيف سجلات Outbox للكيانات
  /// المحذوفة (soft-delete أو hard-delete) — مع تمييز صريح بين ثلاث حالات.
  ///
  /// **الحالات الثلاث**:
  /// 1. **موجود ونشط** (`deletedAt == null` من استعلام الكيان يُرجع `0`):
  ///    لا نحذف anything — العنصر قد يكون تغييراً معلقاً صالحاً.
  /// 2. **موجود ومحذوف tombstone** (`deletedAt != null && deletedAt > 0`):
  ///    - إذا كان `op='delete'` و`processingStatus='completed'`: حذف آمن
  ///      (الحذف رُفع للسحابة بنجاح).
  ///    - إذا كان `op='delete'` و`processingStatus` في ['pending','failed']:
  ///      **لا نحذف** — يجب رفع الحذف أولاً (durable tombstone). الأجهزة
  ///      offline الأخرى قد لا تعرف عن الحذف، وإذا حذفنا العنصر قبل الرفع
  ///      → resurrection على الأجهزة الأخرى.
  ///    - إذا كان `op='update'` و`processingStatus='completed'`: حذف آمن
  ///      (التغيير رُفع، ثم حُذف الكيان لاحقاً، الحذف سيُرفع في دورة قادمة).
  /// 3. **غير موجود فعلاً** (`_getLocalEntityDeletedAt` يُرجع `null`):
  ///    الكيان محذوف hard-delete من قاعدة البيانات المحلية. هذا قد يعني:
  ///    - حذف منتبه (وليس tombstone) — لكن في هذه الحالة، يجب أن يكون هناك
  ///      outbox entry بـ `op='delete'` لنفس الكيان تم إنشاؤه قبل الحذف.
  ///    - إذا كان العنصر `op='delete'` و`'completed'` → حذف آمن.
  ///    - **في أي حالة أخرى**: لا نحذف. قد يكون العنصر يمثل آخر دليل على
  ///      وجود الكيان، وحذفه يفقد الأجهزة الأخرى فرصة معرفة الحذف.
  ///      الأمان يقتضي الإبقاء (سيُعاد رفعه في دورة push لاحقة).
  ///
  /// ⚠️ **الإصلاح الرئيسي**: قبل هذا، كان الكود يحذف أي عنصر `pending`/`failed`
  /// للكيان "المفقود" — هذا فقدان صامت للتغييرات المحلية المعلقة.
  Future<int> _cleanupOutboxForDeletedEntities() async {
    int totalRemoved = 0;

    try {
      // جلب جميع عناصر outbox غير المُعالجة حالياً
      final entries =
          await (database.select(database.outbox)..where(
                (t) =>
                    t.processingStatus.isIn(['pending', 'failed', 'completed']),
              ))
              .get();

      if (entries.isEmpty) return 0;

      final softDeletedUuids = <String, int?>{};
      final safeToDeleteHardMissing = <String>[];

      for (final entry in entries) {
        final deletedAt = await _getLocalEntityDeletedAt(
          entry.entity,
          entry.localUuid,
        );
        if (deletedAt == null) {
          // الحالة 3: غير موجود فعلاً (hard-delete).
          // ✅ Sync Safety Wave 4: فقط نحذف إذا كان العنصر op='delete'
          // و'completed' — أي أن الحذف رُفع للسحابة بنجاح.
          // في أي حالة أخرى، نُبقي العنصر لأنه قد يكون آخر دليل على الحذف.
          if (entry.op == 'delete' && entry.processingStatus == 'completed') {
            safeToDeleteHardMissing.add(entry.localUuid);
          } else if (entry.op != 'delete' &&
              entry.processingStatus == 'completed') {
            // op='update'/'create' مكتمل → التغيير رُفع، ثم حُذف الكيان
            // لاحقاً. حذف آمن (لكن قد يكون هناك entry delete أيضاً يجب أن
            // يُعالج — هذا الكيان سيتم حذفه في دورة push لاحقة).
            safeToDeleteHardMissing.add(entry.localUuid);
          }
          // ⚠️ عناصر pending/failed للكيان المفقود: لا نحذف. قد تكون آخر
          // دليل على وجود الكيان (Hard delete resurrection prevention).
        } else if (deletedAt > 0) {
          // الحالة 2: موجود ومحذوف tombstone.
          // فقط نُنظّف إذا كان op='delete' أو إذا كان 'completed' (التغيير رُفع).
          if (entry.op == 'delete' || entry.processingStatus == 'completed') {
            softDeletedUuids[entry.localUuid] = deletedAt;
          }
          // عناصر pending/failed بـ op='update'/'create' للكيان المحذوف softly:
          // لا نحذف — يجب أن يُعاد تقييمها (قد تتحول لـ op='delete' يدوياً
          // أو يُعاد إحياء الكيان).
        }
        // الحالة 1: موجود ونشط (deletedAt == 0): لا نفعل anything.
      }

      // تنظيف سجلات outbox المُكتملة للكيانات المحذوفة softly
      if (softDeletedUuids.isNotEmpty) {
        totalRemoved += await outboxDao.cleanupForSoftDeletedEntities(
          softDeletedUuids,
        );
      }

      // تنظيف سجلات outbox المُكتملة للكيانات غير الموجودة (آمنة فقط)
      if (safeToDeleteHardMissing.isNotEmpty) {
        totalRemoved += await outboxDao.cleanupForMissingEntities(
          safeToDeleteHardMissing,
        );
      }
    } catch (e) {
      _logger.warning('فشل تنظيف outbox للكيانات المحذوفة: $e', tag: 'SYNC');
    }

    return totalRemoved;
  }

  /// جلب deletedAt لكيان محلي بناءً على entity و localUuid
  /// يُعيد null إذا الكيان غير موجود، أو 0 إذا موجود وغير محذوف
  Future<int?> _getLocalEntityDeletedAt(String entity, String localUuid) async {
    try {
      switch (entity) {
        case 'bookings':
          final b = await _getBookingByLocalUuid(localUuid);
          return b?.deletedAt;
        case 'rooms':
          final r = await _getRoomByLocalUuid(localUuid);
          return r?.deletedAt;
        case 'employees':
          final e = await _getEmployeeByLocalUuid(localUuid);
          return e?.deletedAt;
        case 'expenses':
          final e = await _getExpenseByLocalUuid(localUuid);
          return e?.deletedAt;
        case 'payments':
          final p = await _getPaymentByLocalUuid(localUuid);
          return p?.deletedAt;
        case 'debts':
          final d = await _getDebtByLocalUuid(localUuid);
          return d?.deletedAt;
        case 'inventory_items':
        case 'inventory_transactions':
          return _getLocalInventoryDeletedAt(entity, localUuid);
        default:
          return null;
      }
    } catch (_) {
      return null;
    }
  }

  /// جلب lastModified لسجل محلي بناءً على entity و localUuid
  Future<int?> _getLocalLastModified(String entity, String localUuid) async {
    switch (entity) {
      case 'rooms':
        return _getLocalRoomLastModified(localUuid);
      case 'bookings':
        return _getLocalBookingLastModified(localUuid);
      case 'employees':
        return _getLocalEmployeeLastModified(localUuid);
      case 'expenses':
        return _getLocalExpenseLastModified(localUuid);
      case 'payments':
        return _getLocalPaymentLastModified(localUuid);
      case 'debts':
        return _getLocalDebtLastModified(localUuid);
      case 'guest_infos':
        return _getLocalGuestInfoLastModified(localUuid);
      case 'salary_withdrawals':
        return _getLocalSalaryWithdrawalLastModified(localUuid);
      case 'salary_carry_over_logs':
        return _getLocalSalaryCarryOverLogLastModified(localUuid);
      case 'booking_price_adjustments':
        return _getLocalBookingPriceAdjustmentLastModified(localUuid);
      // ✅ ملاحظة تصميمية: القائمة السوداء (blacklist) مُخزّنة فعلياً داخل
      // جدول shift_notes (انظر BlacklistRepository._fromRow(ShiftNote row)).
      // لذلك نُرجع نفس lastModified لـ shift_notes للكيانَين معاً.
      case 'shift_notes':
      case 'blacklist':
        return _getLocalShiftNoteLastModified(localUuid);
      case 'booking_notes':
        return _getLocalBookingNoteLastModified(localUuid);
      case 'booking_nights':
        return _getLocalBookingNightLastModified(localUuid);
      case 'cash_transactions':
        return _getLocalCashTransactionLastModified(localUuid);
      case 'salary_cycles':
        return _getLocalSalaryCycleLastModified(localUuid);
      case 'salary_payments':
        return _getLocalSalaryPaymentLastModified(localUuid);
      case 'price_adjustments':
        return _getLocalPriceAdjustmentLastModified(localUuid);
      case 'audit_logs':
        return _getLocalAuditLogLastModified(localUuid);
      case 'payment_voids':
        return _getLocalPaymentVoidLastModified(localUuid);
      case 'inventory_items':
      case 'inventory_transactions':
        return _getLocalInventoryLastModified(entity, localUuid);
      default:
        // للكيانات غير المعروفة، نعيد null — الحذف الآمن
        return null;
    }
  }

  /// جلب حقل origin لسجل محلي بناءً على entity و localUuid
  /// يُستخدم لتحديد ما إذا كانت البيانات قادمة من السيرفر ('server')
  /// أو تم إنشاؤها محلياً ('local')
  // ignore: unused_element
  Future<String?> _getLocalOrigin(String entity, String localUuid) async {
    try {
      // استخدام استعلام SQL مباشر لتجنب مشاكل الأنواع العامة في Drift
      final tableName = _entityToTableName(entity);
      if (tableName == null) return null;

      final rows = await database
          .customSelect(
            'SELECT origin FROM $tableName WHERE local_uuid = ? LIMIT 1',
            variables: [drift.Variable.withString(localUuid)],
            readsFrom: Set.unmodifiable({}),
          )
          .get();

      if (rows.isEmpty) return null;
      return rows.first.data['origin']?.toString();
    } catch (e) {
      _logger.debug(
        'Failed to get origin for $entity/$localUuid: $e',
        tag: 'SYNC',
      );
      return null;
    }
  }

  /// تحويل اسم الكيان إلى اسم الجدول في قاعدة البيانات
  String? _entityToTableName(String entity) {
    switch (entity) {
      case 'rooms':
        return 'rooms';
      case 'bookings':
        return 'bookings';
      case 'employees':
        return 'employees';
      case 'expenses':
        return 'expenses';
      case 'payments':
        return 'payments';
      case 'debts':
        return 'debts';
      case 'guest_infos':
        return 'guest_infos';
      case 'salary_withdrawals':
        return 'salary_withdrawals';
      case 'salary_carry_over_logs':
        return 'salary_carry_over_logs';
      case 'booking_price_adjustments':
        return 'booking_price_adjustments';
      case 'shift_notes':
      case 'blacklist':
        return 'shift_notes';
      case 'booking_notes':
        return 'booking_notes';
      case 'booking_nights':
        return 'booking_nights';
      case 'cash_transactions':
        return 'cash_transactions';
      case 'salary_cycles':
        return 'salary_cycles';
      case 'salary_payments':
        return 'salary_payments';
      case 'price_adjustments':
        return 'price_adjustments';
      case 'audit_logs':
        return null; // AuditLogs لا تحتوي على حقل origin
      case 'payment_voids':
        return 'payment_voids';
      case 'inventory_items':
        return 'inventory_items';
      case 'inventory_transactions':
        return 'inventory_transactions';
      default:
        return null;
    }
  }

  // ════════════════════════════════════════════════════════════════════
  // ✅ Vector Clock Bumping (2026-06-28) — يضمن أن VC يُرسل للـ Cloud
  // ════════════════════════════════════════════════════════════════════

  /// قراءة Vector Clock الحالي من قاعدة البيانات
  Future<String?> _readVectorClock(String entity, String localUuid) async {
    final tableName = _entityToTableName(entity);
    if (tableName == null) return null;
    try {
      final rows = await database
          .customSelect(
            'SELECT vector_clock AS vc FROM $tableName WHERE local_uuid = ? LIMIT 1',
            variables: [drift.Variable<String>(localUuid)],
          )
          .get();
      if (rows.isEmpty) return '{}';
      return (rows.first.data['vc'] as String?) ?? '{}';
    } catch (_) {
      return null;
    }
  }

  /// كتابة Vector Clock إلى قاعدة البيانات (للاستعادة بعد فشل الرفع)
  Future<void> _writeVectorClock(
    String entity,
    String localUuid,
    String vc,
  ) async {
    final tableName = _entityToTableName(entity);
    if (tableName == null) return;
    await database.customStatement(
      'UPDATE $tableName SET vector_clock = ? WHERE local_uuid = ?',
      [vc, localUuid],
    );
  }

  /// زيادة Vector Clock للجهاز الحالي قبل رفعه للسحابة
  Future<void> _bumpVectorClockBeforePush(
    String entity,
    String localUuid,
    String deviceId,
  ) async {
    final tableName = _entityToTableName(entity);
    if (tableName == null) return;

    try {
      final rows = await database
          .customSelect(
            'SELECT vector_clock AS vc FROM $tableName WHERE local_uuid = ? LIMIT 1',
            variables: [drift.Variable<String>(localUuid)],
          )
          .get();

      if (rows.isEmpty) return;

      final currentVcStr = (rows.first.data['vc'] as String?) ?? '{}';
      final vc = VectorClock.fromString(currentVcStr);
      vc.increment(deviceId);
      final newVcStr = vc.toString();

      await database.customStatement(
        'UPDATE $tableName SET vector_clock = ? WHERE local_uuid = ?',
        [newVcStr, localUuid],
      );

      _logger.debug(
        '⏫ VC bumped: entity=$entity, uuid=${localUuid.substring(0, 8)}..., '
        'old=$currentVcStr, new=$newVcStr',
        tag: 'VC',
      );
    } catch (e) {
      _logger.warning(
        '⚠️ فشل زيادة Vector Clock لـ $entity/$localUuid: $e — '
        'المتابعة بـ VC الحالي',
        tag: 'VC',
      );
    }
  }

  Future<int?> _getLocalRoomLastModified(String localUuid) async {
    final row =
        await (database.select(database.rooms)
              ..where((t) => t.localUuid.equals(localUuid))
              ..limit(1))
            .getSingleOrNull();
    return row?.lastModified;
  }

  Future<int?> _getLocalBookingLastModified(String localUuid) async {
    final row =
        await (database.select(database.bookings)
              ..where((t) => t.localUuid.equals(localUuid))
              ..limit(1))
            .getSingleOrNull();
    return row?.lastModified;
  }

  Future<int?> _getLocalEmployeeLastModified(String localUuid) async {
    final row =
        await (database.select(database.employees)
              ..where((t) => t.localUuid.equals(localUuid))
              ..limit(1))
            .getSingleOrNull();
    return row?.lastModified;
  }

  Future<int?> _getLocalExpenseLastModified(String localUuid) async {
    final row =
        await (database.select(database.expenses)
              ..where((t) => t.localUuid.equals(localUuid))
              ..limit(1))
            .getSingleOrNull();
    return row?.lastModified;
  }

  Future<int?> _getLocalPaymentLastModified(String localUuid) async {
    final row = await _getPaymentByLocalUuid(localUuid);
    return row?.lastModified;
  }

  Future<int?> _getLocalDebtLastModified(String localUuid) async {
    final row = await _getDebtByLocalUuid(localUuid);
    return row?.lastModified;
  }

  Future<int?> _getLocalGuestInfoLastModified(String localUuid) async {
    final row =
        await (database.select(database.guestInfos)
              ..where((t) => t.localUuid.equals(localUuid))
              ..limit(1))
            .getSingleOrNull();
    return row?.lastModified;
  }

  Future<int?> _getLocalSalaryWithdrawalLastModified(String localUuid) async {
    final row =
        await (database.select(database.salaryWithdrawals)
              ..where((t) => t.localUuid.equals(localUuid))
              ..limit(1))
            .getSingleOrNull();
    return row?.lastModified;
  }

  Future<int?> _getLocalSalaryCarryOverLogLastModified(String localUuid) async {
    final row =
        await (database.select(database.salaryCarryOverLogs)
              ..where((t) => t.localUuid.equals(localUuid))
              ..limit(1))
            .getSingleOrNull();
    return row?.lastModified;
  }

  Future<int?> _getLocalBookingPriceAdjustmentLastModified(
    String localUuid,
  ) async {
    final row =
        await (database.select(database.bookingPriceAdjustments)
              ..where((t) => t.localUuid.equals(localUuid))
              ..limit(1))
            .getSingleOrNull();
    return row?.lastModified;
  }

  Future<int?> _getLocalShiftNoteLastModified(String localUuid) async {
    final row =
        await (database.select(database.shiftNotes)
              ..where((t) => t.localUuid.equals(localUuid))
              ..limit(1))
            .getSingleOrNull();
    return row?.lastModified;
  }

  Future<int?> _getLocalBookingNoteLastModified(String localUuid) async {
    final row =
        await (database.select(database.bookingNotes)
              ..where((t) => t.localUuid.equals(localUuid))
              ..limit(1))
            .getSingleOrNull();
    return row?.lastModified;
  }

  Future<int?> _getLocalBookingNightLastModified(String localUuid) async {
    final row =
        await (database.select(database.bookingNights)
              ..where((t) => t.localUuid.equals(localUuid))
              ..limit(1))
            .getSingleOrNull();
    return row?.lastModified;
  }

  Future<int?> _getLocalCashTransactionLastModified(String localUuid) async {
    final row =
        await (database.select(database.cashTransactions)
              ..where((t) => t.localUuid.equals(localUuid))
              ..limit(1))
            .getSingleOrNull();
    return row?.lastModified;
  }

  Future<int?> _getLocalSalaryCycleLastModified(String localUuid) async {
    final row =
        await (database.select(database.salaryCycles)
              ..where((t) => t.localUuid.equals(localUuid))
              ..limit(1))
            .getSingleOrNull();
    return row?.lastModified;
  }

  Future<int?> _getLocalSalaryPaymentLastModified(String localUuid) async {
    final row =
        await (database.select(database.salaryPayments)
              ..where((t) => t.localUuid.equals(localUuid))
              ..limit(1))
            .getSingleOrNull();
    return row?.lastModified;
  }

  Future<int?> _getLocalPriceAdjustmentLastModified(String localUuid) async {
    final row =
        await (database.select(database.priceAdjustments)
              ..where((t) => t.localUuid.equals(localUuid))
              ..limit(1))
            .getSingleOrNull();
    return row?.lastModified;
  }

  Future<int?> _getLocalAuditLogLastModified(String localUuid) async {
    final row =
        await (database.select(database.auditLogs)
              ..where((t) => t.localUuid.equals(localUuid))
              ..limit(1))
            .getSingleOrNull();
    // AuditLogs لا تحتوي على lastModified — نستخدم timestamp
    return row?.timestamp;
  }

  Future<int?> _getLocalInventoryDeletedAt(
    String entity,
    String localUuid,
  ) async {
    final table = entity == 'inventory_items'
        ? 'inventory_items'
        : 'inventory_transactions';
    final row = await database
        .customSelect(
          'SELECT deleted_at FROM $table WHERE local_uuid = ? LIMIT 1',
          variables: [drift.Variable.withString(localUuid)],
          readsFrom: entity == 'inventory_items'
              ? {database.inventoryItems}
              : {database.inventoryTransactions},
        )
        .getSingleOrNull();
    final value = row?.data['deleted_at'];
    return value is num ? value.toInt() : int.tryParse(value?.toString() ?? '');
  }

  Future<int?> _getLocalInventoryLastModified(
    String entity,
    String localUuid,
  ) async {
    final table = entity == 'inventory_items'
        ? 'inventory_items'
        : 'inventory_transactions';
    final row = await database
        .customSelect(
          'SELECT last_modified FROM $table WHERE local_uuid = ? LIMIT 1',
          variables: [drift.Variable.withString(localUuid)],
          readsFrom: entity == 'inventory_items'
              ? {database.inventoryItems}
              : {database.inventoryTransactions},
        )
        .getSingleOrNull();
    final value = row?.data['last_modified'];
    return value is num ? value.toInt() : int.tryParse(value?.toString() ?? '');
  }

  Future<int?> _getLocalPaymentVoidLastModified(String localUuid) async {
    final row =
        await (database.select(database.paymentVoids)
              ..where((t) => t.localUuid.equals(localUuid))
              ..limit(1))
            .getSingleOrNull();
    return row?.lastModified;
  }

  /// تحديث آخر timestamp لسحب البيانات في جدول SyncState
  /// ✅ نستخدم insertOnConflictUpdate بدلاً من update فقط
  /// لأن صف SyncState (id=1) قد لا يكون موجوداً بعد، مما يجعل UPDATE
  /// لا يؤثر على أي صف — وبالتالي lastPullTs يبقى 0 للأبد،
  /// وكل مزامنة تسحب كل البيانات بدلاً من التغييرات فقط (delta).
  Future<void> _updateLastPullTs(int ts) async {
    await _pullService?.updateLastPullTs(ts);
  }

  /// الحصول على قائمة الأجهزة المسجلة
  /// [limit] عدد الأجهزة المطلوبة (افتراضياً 2)
  /// يحاول الترتيب من الخادم أولاً، وإذا فشل (لا يوجد فهرس) يرجع للترتيب المحلي
  Future<List<AppwriteDevice>> getRegisteredDevices({int limit = 2}) async {
    try {
      // محاولة جلب آخر الأجهزة مرتبة من الخادم (يتطلب فهرس على lastSeen)
      final devices = await appwriteService.listDevices(
        queries: [Query.orderDesc('lastSeen'), Query.limit(limit)],
        useCache: false,
      );
      return devices.map((doc) => AppwriteDevice.fromJson(doc.data)).toList();
    } catch (e) {
      // إذا فشل الترتيب (مثلاً لا يوجد فهرس على lastSeen)، نستخدم الطريقة البديلة
      _logger.warning(
        'orderDesc(lastSeen) failed, falling back to local sort: $e',
        tag: 'SYNC',
      );
      try {
        final devices = await appwriteService.listDevices(useCache: false);
        final mapped = devices
            .map((doc) => AppwriteDevice.fromJson(doc.data))
            .toList();
        mapped.sort((a, b) => b.lastSeen.compareTo(a.lastSeen));
        return mapped.take(limit).toList();
      } catch (e2) {
        _logger.error(
          'Failed to get registered devices',
          error: e2,
          tag: 'SYNC',
        );
        return [];
      }
    }
  }

  /// رفع التغييرات المحلية إلى Appwrite فوراً
  /// ✅ P1-3 fix: يُرجع عدد السجلات المدفوعة فعلياً بدل bool
  /// ✅ P1-3 موسّع: يُرجع `-1` عند الفشل الحقيقي (فشل `sync()` أو استثناء)
  /// حتى لا يعرض النداء «نجاح» كاذماً عند بقاء Outbox ممتلئاً.
  Future<int> pushLocalChanges({
    bool retryProcessingImmediately = false,
  }) async {
    try {
      final result = await sync(
        pull: false,
        retryProcessingImmediately: retryProcessingImmediately,
      );
      if (result.status == SyncStatus.failed) {
        _logger.warning(
          'pushLocalChanges: sync() returned failed — '
          '${result.errorMessage ?? 'unknown'}',
          tag: 'SYNC',
        );
        return -1;
      }
      return result.recordsPushed;
    } catch (e, stackTrace) {
      _logger.error(
        'pushLocalChanges failed via sync()',
        error: e,
        stackTrace: stackTrace,
        tag: 'SYNC',
      );
      await CrashlyticsService.instance.recordSyncError(
        operation: 'pushLocalChanges',
        error: e.toString(),
        stackTrace: stackTrace,
      );
      return -1;
    }
  }

  /// ✅ Unified Pull (2026-08-31): قائمة مهام السحب الموحدة — المسار الوحيد
  /// الذي تستخدمه `sync()` و`pullRemoteChanges()` معاً (لا مسارين منفصلين).
  ///
  /// الترتيب محافظ على قيود FK:
  /// rooms ← bookings.roomNumber
  /// employees ← salary_cycles.employeeId, salary_withdrawals.employeeId
  /// bookings ← booking_nights.bookingLocalId, booking_notes.bookingId,
  ///            payments.bookingLocalId, debts.bookingLocalId
  /// cash_transactions ← payments.cashTransactionLocalId
  /// salary_cycles ← salary_payments.cycleId
  ///
  /// السجلات التاريخية التي لا تحمل localUuid لا يمكن إدخالها بأمان: لا يجوز
  /// تحويل `$id` البعيد إلى هوية محلية. تُحجر هذه السجلات في
  /// `orphan_quarantine` قبل استدعاء الـ adapter، حتى لا توقف السحب الأولي
  /// ولا تختفي بصمت، بينما تبقى قابلة للمراجعة وإعادة المعالجة اليدوية.
  Future<int> _applyPullDocumentsWithIdentityGuard(
    String entity,
    Future<int> Function(List<models.Document>) apply,
    List<models.Document> documents,
  ) async {
    if (documents.isEmpty) return 0;

    final eligible = <models.Document>[];
    var quarantined = 0;
    for (final doc in documents) {
      final rawUuid = doc.data['localUuid'];
      final localUuid = rawUuid?.toString().trim();
      if (localUuid != null && localUuid.isNotEmpty) {
        eligible.add(doc);
        continue;
      }

      // $id محفوظ داخل الغلاف كمرجع تشخيصي فقط، وليس localUuid ولا مفتاحاً
      // لإدخال السجل. payload الأصلي يبقى دون أي تعديل أو UUID مخترع.
      final quarantinePayload = jsonEncode(<String, dynamic>{
        'remoteDocumentId': doc.$id,
        'collectionId': doc.$collectionId,
        'payload': doc.data,
      });
      final alreadyQuarantined =
          await (database.select(database.orphanQuarantine)..where(
                (row) =>
                    row.entity.equals(entity) &
                    row.payloadJson.equals(quarantinePayload),
              ))
              .getSingleOrNull();
      if (alreadyQuarantined == null) {
        await database
            .into(database.orphanQuarantine)
            .insert(
              OrphanQuarantineCompanion.insert(
                entity: entity,
                localUuid: const drift.Value(null),
                payloadJson: quarantinePayload,
                reason: 'missing localUuid; remote document was not applied',
                quarantinedAt: Time.nowEpoch(),
              ),
            );
        quarantined++;
      }
    }

    if (quarantined > 0) {
      _logger.warning(
        '⚠️ تم حجر $quarantined سجل(سجلات) بلا localUuid في $entity؛ '
        'استمر تطبيق بقية السجلات دون اختراع هوية',
        tag: 'SYNC_QUARANTINE',
      );
    }
    return eligible.isEmpty ? 0 : apply(eligible);
  }

  List<CollectionPullTask> _buildPullTasks() {
    final tasks = <CollectionPullTask>[
      CollectionPullTask(
        name: 'rooms',
        fetch: (plan) =>
            appwriteService.listRooms(queries: plan.queries, useCache: false),
        apply: _syncRooms,
      ),
      CollectionPullTask(
        name: 'employees',
        fetch: (plan) => appwriteService.listEmployees(
          queries: plan.queries,
          useCache: false,
        ),
        apply: (docs) async {
          // ✅ التوصية 5: تحصين أسبقية الموظفين عبر إعادة المحاولة.
          final synced = await _syncEmployeesWithRetry(docs);
          // ✅ التوصية 3: إعادة ربط مؤجّلة لمصروفات الرواتب اليتيمة بعد سحب
          // الموظفين (يعالج خطر #4 — مصروفات وصلت قبل موظفيها).
          try {
            await _relinkOrphanSalaryExpenses();
          } catch (e, st) {
            _logger.warning(
              '⚠️ _relinkOrphanSalaryExpenses فشل بعد سحب الموظفين — '
              'سيُعاد المحاولة في الدورة التالية.',
              error: e,
              stackTrace: st,
              tag: 'SYNC_RELINK',
            );
          }
          // ✅ (وثيقة §8.1) بعد سحب employees: إعادة محاولة pending links
          // — السجلات المعلّقة المنتظرة موظفاً تُعاد عبر مسارات التطبيق
          // المعتمدة نفسها.
          try {
            await _retryPendingFinancialLinks();
          } catch (e, st) {
            _logger.warning(
              '⚠️ _retryPendingFinancialLinks فشلت بعد سحب الموظفين — '
              'تعاد في الدورة التالية.',
              error: e,
              stackTrace: st,
              tag: 'SYNC_PENDING',
            );
          }
          return synced;
        },
      ),
      CollectionPullTask(
        name: 'inventory_items',
        fetch: (plan) => appwriteService.listDocuments(
          collectionId: AppwriteConfig.inventoryItemsCollectionId,
          queries: plan.queries,
          useCache: false,
        ),
        apply: _syncInventoryItems,
      ),
      CollectionPullTask(
        name: 'inventory_transactions',
        fetch: (plan) => appwriteService.listDocuments(
          collectionId: AppwriteConfig.inventoryTransactionsCollectionId,
          queries: plan.queries,
          useCache: false,
        ),
        apply: _syncInventoryTransactions,
      ),
      CollectionPullTask(
        name: 'bookings',
        fetch: (plan) => appwriteService.listBookings(
          queries: plan.queries,
          useCache: false,
        ),
        apply: (docs) async {
          final synced = await _syncBookings(docs);
          try {
            await _relinkOrphanedPayments();
            await _relinkOrphanedDebts();
          } catch (e, st) {
            _logger.warning(
              '⚠️ _relinkOrphanedPayments/_relinkOrphanedDebts فشل بعد سحب الحجوزات — '
              'سيُعاد المحاولة في الدورة التالية.',
              error: e,
              stackTrace: st,
              tag: 'SYNC_RELINK',
            );
          }
          try {
            await _retryPendingFinancialLinks();
          } catch (e, st) {
            _logger.warning(
              '⚠️ _retryPendingFinancialLinks فشلت بعد سحب الحجوزات — '
              'تعاد في الدورة التالية.',
              error: e,
              stackTrace: st,
              tag: 'SYNC_PENDING',
            );
          }
          return synced;
        },
      ),
      CollectionPullTask(
        name: 'cash_transactions',
        fetch: (plan) => appwriteService.listCashTransactions(
          queries: plan.queries,
          useCache: false,
        ),
        apply: _syncCashTransactions,
      ),
      CollectionPullTask(
        name: 'expenses',
        fetch: (plan) => appwriteService.listExpenses(
          queries: plan.queries,
          useCache: false,
        ),
        apply: (docs) async {
          final synced = await _syncExpenses(docs);
          // ✅ (migration 68) بعد وصول المصروفات: أصلح روابط المرآة
          // salary_withdrawals.expense_id عبر expense_uuid — يغطي السحبات
          // التي سبق مصروفها (أو كُتب رابطها الخام الخاطئ تاريخياً).
          try {
            await _relinkMirrorExpenseIds();
          } catch (e, st) {
            _logger.warning(
              '⚠️ _relinkMirrorExpenseIds فشل بعد سحب المصروفات — '
              'سيُعاد المحاولة في الدورة التالية.',
              error: e,
              stackTrace: st,
              tag: 'SYNC_RELINK',
            );
          }
          // ✅ (هجرة 68) الاتجاه العكسي: أصلح/عبّئ ختم المصروف
          // (مصروف → سحبة) بالهوية — يشمل إصلاح الختم الذاتي الفاسد.
          try {
            await _relinkExpenseWithdrawalUuids();
          } catch (e, st) {
            _logger.warning(
              '⚠️ _relinkExpenseWithdrawalUuids فشل بعد سحب المصروفات — '
              'سيُعاد المحاولة في الدورة التالية.',
              error: e,
              stackTrace: st,
              tag: 'SYNC_RELINK',
            );
          }
          return synced;
        },
      ),
      CollectionPullTask(
        name: 'booking_nights',
        // ✅ Resumable Full Sync (2026-09-21) — إصلاح P0 فقدان البيانات:
        // Full pull أصبح تدفقياً قابلاً للاستئناف وبلا سقف — السقف القديم
        // (1000) كان يُثبّت checkpoint من أول 1000 سجل بأقدم $id ثم يعلن
        // الاكتمال → الليالي الباقية (قد تتجاوز 85% من بيانات سنة كاملة)
        // لا تُسحب أبداً → تقارير مالية ناقصة على أي تثبيت جديد.
        //
        // الآن: صفحة (100) → تطبيق مجمع → تقدّم cursor → الصفحة التالية،
        // حتى النفاد الفعلي. الذاكرة محدودة بصفحة واحدة (أجهزة 1GB)،
        // والانقطاع (شبكة ضعيفة/قتل التطبيق) يُستأنف من آخر صفحة نجحت
        // في الدورة التالية (المزامنة التلقائية أو فتح التطبيق).
        //
        // مسار Delta (غير الأولي) يبقى كما هو عبر fetch — بلا سقف أصلاً.
        streamFullSync: true,
        fetchPage: (queries) => appwriteService.listDocumentsPage(
          collectionId: AppwriteConfig.bookingNightsCollectionId,
          queries: queries,
        ),
        fetch: (plan) => appwriteService.listBookingNights(
          queries: plan.queries,
          useCache: false,
        ),
        apply: _syncBookingNights,
      ),
      CollectionPullTask(
        name: 'booking_notes',
        fetch: (plan) => appwriteService.listBookingNotes(
          queries: plan.queries,
          useCache: false,
        ),
        apply: _syncBookingNotes,
      ),
      CollectionPullTask(
        name: 'payments',
        fetch: (plan) => appwriteService.listPayments(
          queries: plan.queries,
          useCache: false,
        ),
        apply: _syncPayments,
      ),
      CollectionPullTask(
        name: 'debts',
        fetch: (plan) =>
            appwriteService.listDebts(queries: plan.queries, useCache: false),
        apply: _syncDebts,
      ),
      CollectionPullTask(
        name: 'salary_cycles',
        fetch: (plan) => appwriteService.listSalaryCycles(
          queries: plan.queries,
          useCache: false,
        ),
        apply: _syncSalaryCycles,
      ),
      CollectionPullTask(
        name: 'salary_payments',
        fetch: (plan) => appwriteService.listSalaryPayments(
          queries: plan.queries,
          useCache: false,
        ),
        apply: _syncSalaryPayments,
      ),
      CollectionPullTask(
        name: 'salary_withdrawals',
        fetch: (plan) => appwriteService.listSalaryWithdrawals(
          queries: plan.queries,
          useCache: false,
        ),
        apply: (docs) async {
          final synced = await _syncSalaryWithdrawals(docs);
          // ✅ (هجرة 68) بعد وصول السحبات: أصلح روابط المرآة في الاتجاهين
          // بالهوية — سحبة→مصروف (expense_id) ومصروف→سحبة (الختم العكسي).
          try {
            await _relinkMirrorExpenseIds();
            await _relinkExpenseWithdrawalUuids();
          } catch (e, st) {
            _logger.warning(
              '⚠️ إصلاح روابط المرآة فشل بعد سحب السحبات — '
              'سيُعاد المحاولة في الدورة التالية.',
              error: e,
              stackTrace: st,
              tag: 'SYNC_RELINK',
            );
          }
          return synced;
        },
      ),
      CollectionPullTask(
        name: 'guest_infos',
        fetch: (plan) => appwriteService.listGuestInfos(
          queries: plan.queries,
          useCache: false,
        ),
        apply: _syncGuestInfos,
      ),
      CollectionPullTask(
        name: 'booking_price_adjustments',
        fetch: (plan) => appwriteService.listDocuments(
          collectionId: AppwriteConfig.bookingPriceAdjustmentsCollectionId,
          queries: plan.queries,
        ),
        apply: _syncBookingPriceAdjustments,
      ),
      CollectionPullTask(
        name: 'shift_notes',
        fetch: (plan) => appwriteService.listShiftNotes(
          queries: plan.queries,
          useCache: false,
        ),
        apply: _syncShiftNotes,
      ),
      CollectionPullTask(
        name: 'blacklist',
        fetch: (plan) => appwriteService.listBlacklist(
          queries: plan.queries,
          useCache: false,
        ),
        apply: _syncBlacklist,
      ),
      CollectionPullTask(
        name: 'price_adjustments',
        fetch: (plan) => appwriteService.listDocuments(
          collectionId: AppwriteConfig.priceAdjustmentsCollectionId,
          queries: plan.queries,
        ),
        apply: _syncPriceAdjustments,
      ),
      CollectionPullTask(
        name: 'audit_logs',
        fetch: (plan) => appwriteService.listDocuments(
          collectionId: AppwriteConfig.auditLogsCollectionId,
          queries: plan.queries,
        ),
        apply: _syncAuditLogs,
      ),
      CollectionPullTask(
        name: 'payment_voids',
        fetch: (plan) => appwriteService.listDocuments(
          collectionId: AppwriteConfig.paymentVoidsCollectionId,
          queries: plan.queries,
        ),
        apply: _syncPaymentVoids,
      ),
      CollectionPullTask(
        name: 'salary_carry_over_logs',
        fetch: (plan) => appwriteService.listDocuments(
          collectionId: 'salary_carry_over_logs',
          queries: plan.queries,
        ),
        apply: (docs) async {
          final synced = await _syncSalaryCarryOverLogs(docs);
          // ✅ (وثيقة §8.1) آخر مهمة مالية في ترتيب السحب: الموظفون
          // والدورات وصلوا في هذه الدورة — أعِد تطبيق المعلّق المنتظرهم
          // (payments المنتظرة دورة/موظف، cycles المنتظرة موظفاً...).
          try {
            await _retryPendingFinancialLinks();
          } catch (e, st) {
            _logger.warning(
              '⚠️ _retryPendingFinancialLinks فشلت بعد carry-over — '
              'تعاد في الدورة التالية.',
              error: e,
              stackTrace: st,
              tag: 'SYNC_PENDING',
            );
          }
          return synced;
        },
      ),
    ];

    // إعدادات التطبيق محلية حالياً؛ لا تُضم إلى Delta Sync إلا إذا مُكّنت،
    // وفشلها غير حرج (لا يُسجَّل في failedCollections).
    if (SyncConstants.appSettingsSyncEnabled) {
      tasks.add(
        CollectionPullTask(
          name: 'app_settings',
          critical: false,
          fetch: (plan) => appwriteService.listDocuments(
            collectionId: 'app_settings',
            queries: plan.queries,
          ),
          apply: _syncAppSettings,
        ),
      );
    }

    // ✅ نطاق السحب (2026-09-12): استبعاد الجداول التي عطّلها المستخدم من
    // إعدادات المزامنة. التعطيل لا يلمس checkpoint الجدول — عند إعادة
    // التفعيل يُسحب ما فاته من نقطة توقفه القديمة فلا تُفقد بيانات.
    final scoped = tasks
        .where((t) => !SyncPullScope.isDisabled(t.name))
        .toList(growable: false);
    final skippedCount = tasks.length - scoped.length;
    if (skippedCount > 0) {
      final skippedNames = tasks
          .map((t) => t.name)
          .where(SyncPullScope.isDisabled)
          .join(', ');
      _logger.info(
        'Pull scope: skipped $skippedCount disabled collection(s) '
        '($skippedNames) — enabled: ${scoped.length}',
        tag: 'SYNC',
      );
    }
    // طبّق حارس الهوية على كل مهام السحب، بما فيها السحب الكامل التدفقي.
    // هذا الغلاف يخص السحب فقط؛ مسارات الاختبار/الرفع المباشرة تبقى حازمة
    // تجاه أخطاء التطبيق الأخرى ولا تُخفى أي فشل غير متعلق بغياب UUID.
    return scoped
        .map(
          (task) => CollectionPullTask(
            name: task.name,
            fetch: task.fetch,
            fetchPage: task.fetchPage,
            streamFullSync: task.streamFullSync,
            critical: task.critical,
            apply: (docs) => _applyPullDocumentsWithIdentityGuard(
              task.name,
              task.apply,
              docs,
            ),
          ),
        )
        .toList(growable: false);
  }

  /// سحب التغييرات من Appwrite. يبقى معنى الإرجاع متوافقاً: true عند تطبيق
  /// سجل واحد أو أكثر، وfalse عند عدم وجود تغييرات أو عند عدم بدء السحب.
  Future<bool> pullRemoteChanges() async {
    final outcome = await _pullRemoteChangesDetailed();
    return outcome.recordsPulled > 0;
  }

  /// Pull on app foreground when either trigger fires:
  ///  1. the previous app open is more than an hour old — the app was closed
  ///     for over an hour, so opening it must pull Appwrite delta changes
  ///     automatically, or
  ///  2. no fully successful pull was recorded within the last hour.
  /// Failed, partial, Outbox-blocked, or concurrent pulls are not recorded
  /// as successful and can therefore be retried promptly.
  Future<bool> pullOnForegroundIfDue() async {
    final inFlight = _foregroundPullInFlight;
    if (inFlight != null) return inFlight;

    final operation = _pullOnForegroundIfDue();
    _foregroundPullInFlight = operation;
    try {
      return await operation;
    } finally {
      if (identical(_foregroundPullInFlight, operation)) {
        _foregroundPullInFlight = null;
      }
    }
  }

  Future<bool> _pullOnForegroundIfDue() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (!(prefs.getBool('appwrite_sync_enabled') ?? true)) {
        _logger.info(
          'Foreground Appwrite pull skipped because sync is disabled in settings',
          tag: 'SYNC',
        );
        return true;
      }
      final now = DateTime.now();

      // ✅ بوابة «السحب عند فتح التطبيق» (2026-12): كل استدعاء لهذه الدالة
      // يمثل حدث فتح/عودة للتطبيق، لذا نقرأ وقت الفتح السابق أولاً ثم نسجّل
      // وقت هذا الفتح. إذا بقي التطبيق مغلقاً أكثر من ساعة يصبح السحب
      // التفاضلي (Delta) مستحقاً فوراً بغضّ النظر عن آخر سحب ناجح سجّلته
      // مهام الخلفية أو مؤقّت المزامنة التلقائي.
      final lastAppOpenEpoch = readLastAppOpenEpoch(prefs);
      final appOpenPullDue = isAppOpenPullDue(
        lastAppOpenEpoch: lastAppOpenEpoch,
        now: now,
      );
      await saveLastAppOpenTime(prefs, now);

      if (appOpenPullDue) {
        _logger.info(
          'Foreground Appwrite pull due: the app was closed for at least one '
          'hour since the previous open — pulling delta changes automatically',
          tag: 'SYNC',
        );
      } else {
        final lastSuccessfulPullEpoch = readLastSuccessfulPullEpoch(prefs);
        if (!isForegroundPullDue(
          lastSuccessfulPullEpoch: lastSuccessfulPullEpoch,
          now: now,
        )) {
          _logger.info(
            'Foreground Appwrite pull skipped; the app was opened within the '
            'last hour and the last successful pull is less than one hour old',
            tag: 'SYNC',
          );
          return true;
        }
      }

      final isOnline = await _hasNetworkConnection();
      final pendingLocalChanges = await outboxDao.countUndeliveredToPrimary();
      if (!canAttemptForegroundPull(
        isOnline: isOnline,
        syncInProgress: _currentStatus == SyncStatus.syncing,
        undeliveredOutboxCount: pendingLocalChanges,
      )) {
        _logger.info(
          'Foreground Appwrite pull was not attempted '
          '(online=$isOnline, syncInProgress=${_currentStatus == SyncStatus.syncing}, '
          'undeliveredOutbox=$pendingLocalChanges)',
          tag: 'SYNC',
        );
        return false;
      }

      final outcome = await _pullRemoteChangesDetailed();
      if (!outcome.succeeded) {
        _logger.warning(
          'Foreground Appwrite pull did not complete successfully; it will '
          'be retried on a later foreground event',
          tag: 'SYNC',
        );
      }
      return outcome.succeeded;
    } catch (e, stackTrace) {
      _logger.error(
        'Foreground Appwrite pull failed',
        error: e,
        stackTrace: stackTrace,
        tag: 'SYNC',
      );
      return false;
    }
  }

  /// ينفذ دورة السحب ويعيد نجاحها مستقلاً عن عدد السجلات المسحوبة.
  /// Guarded by [SyncLocks.appwriteSyncLock] to prevent concurrent pulls.
  ///
  /// ⚠️ INVARIANT — لا تلف دورة السحب في `database.transaction` واحدة:
  /// كانت هذه هي بنية الإنتاج القديم (pre-21ab42cb) وتسببت في انهيار
  /// Crashlytics القاتل `CouldNotRollBackException` (COMMIT/ROLLBACK
  /// «no transaction is active»): أي خطأ كشف صف (SQLITE_FULL/IOERR...)
  /// يُنهي معاملة SQLite تلقائياً، والمحرك يواصل السحب (onTaskError لا
  /// يُوقف الدورة) فتنفّذ الكتابات اللاحقة في auto-commit، ثم يفشل COMMIT
  /// النهائي بعد دقائق. كل صفحة/مهمة تُطبَّق الآن بذرّيتها الخاصة
  /// (db.batch داخل `_syncBookingNights`) والمؤشرات تُثبَّت تدريجياً —
  /// محروس باختبار pull_commit_visibility_test.dart.
  Future<_PullExecutionOutcome> _pullRemoteChangesDetailed() async {
    final pendingLocalChanges = await outboxDao.countUndeliveredToPrimary();
    if (!OutboxPullPolicy.canPull(
      undeliveredOutboxCount: pendingLocalChanges,
    )) {
      _logger.info(
        'Direct pull blocked — $pendingLocalChanges undelivered local Outbox entries',
        tag: 'SYNC',
      );
      return const _PullExecutionOutcome.skipped();
    }

    return SyncLocks.appwriteSyncLock.synchronized(() async {
      if (_currentStatus == SyncStatus.syncing) {
        _logger.warning('⏸️ تخطي السحب - المزامنة جارية', tag: 'SYNC');
        return const _PullExecutionOutcome.skipped();
      }

      try {
        _logger.info('📥 سحب التغييرات من Appwrite...', tag: 'SYNC');

        int recordsPulled = 0;
        // ✅ P1-5 fix + Unified Pull: تتبّع Collections الفاشلة لمنع تقديم مؤشّر السحب
        // (الخلل القديم: القائمة كانت تُعلن ولا تُملأ → المؤشر يتقدّم رغم الفشل)
        final failedCollections = <String>[];

        // ✅ إصلاح جوهري: إعادة ضبط متتبّع أقصى $updatedAt في بداية دورة السحب.
        _maxUpdatedAtInPull = null;

        // ✅ Unified Pull Engine (2026-08-31): مسار سحب واحد — أول تثبيت =
        // Full pull لكل مجموعة، وبعدها Delta فقط على مستوى كل مجموعة مستقلة
        // (checkpoint خاص في جدول sync_checkpoints). المؤشر مشتق من
        // max($updatedAt) — سلطة الخادم — لا Time.nowEpoch() زمن الجهاز.
        //
        // ✅ Resumable Full Sync (2026-09-21): أُزيل غلاف database.transaction
        // عن الدورة كاملة — السحب الكامل التدفقي لـ booking_nights (بلا سقف)
        // قد يستغرق دقائق على شبكة ضعيفة، وكان الغلاف سيحتجز write-transaction
        // واحدة طوال المدة → حجب كل الكتابات المحلية (حجز/دفعة/مصروف من
        // الواجهة) وتجميد التطبيق على الأجهزة الضعيفة. الآن كل صفحة تُطبَّق
        // بذرّيتها الخاصة (db.batch داخل _syncBookingNights / كتابات فردية
        // للمسارات الكلاسيكية) والمؤشرات تُثبَّت تدريجياً — انقطاع الدورة
        // لا يُلغي التقدم المحفوظ (cursor) بل يُستأنف في الدورة التالية.
        final result = await _unifiedPull.run(
          _buildPullTasks(),
          onTaskError: (name, error, stackTrace) async {
            _logger.error(
              '❌ فشل سحب $name (pullRemoteChanges)',
              error: error,
              stackTrace: stackTrace,
              tag: 'SYNC',
            );
          },
        );
        recordsPulled = result.recordsPulled;
        failedCollections.addAll(result.failedCollections);

        // ✅ تسجيل نتيجة الدورة للعرض في شاشة الإعدادات (زر «سحب الآن»).
        // يُسجَّل حتى مع فشل جزئي (failedCollections) لأن السجلات المطبَّقة
        // حقيقية — الفشل الكامل (استثناء) لا يصل هنا أصلاً.
        _lastPullRecords = recordsPulled;
        _lastPullAt = DateTime.now();

        // ✅ P1-5 fix: تحديث المؤشر العام فقط إذا نجحت كل الكولكشنات
        // (توافق خلفي مع قراءة SyncState في أماكن أخرى — المؤشرات الفعلية
        // أصبحت لكل مجموعة في sync_checkpoints).
        if (failedCollections.isEmpty) {
          final newPullTs = _maxUpdatedAtInPull ?? Time.nowEpoch();
          await _updateLastPullTs(newPullTs);
          await _pullService?.markFullSyncComplete();
        } else {
          _logger.warning(
            '⚠️ P1-5: ${failedCollections.length} collections فشلت في pullRemoteChanges: '
            '${failedCollections.join(", ")} — لن يتم تحديث lastPullTs',
            tag: 'SYNC',
          );
        }

        _lastSyncTime = DateTime.now();
        await _saveSettings();

        // ✅ إصلاح الحجوزات يتم فقط عبر Google Drive Backup — لا عبر Appwrite.
        // تمت إزالة _runPostPullAutoFix كلياً لأنه كان يستخدم RestoreFixService
        // الذي لا يجب أن يُستدعى من مسار Appwrite (حسب قرار المستخدم).

        if (recordsPulled > 0) {
          _logger.info('✅ تم سحب $recordsPulled سجل من Appwrite', tag: 'SYNC');
        } else {
          _logger.info('ℹ️ لا توجد تغييرات جديدة من Appwrite', tag: 'SYNC');
        }
        final outcome = _PullExecutionOutcome(
          completed: true,
          recordsPulled: recordsPulled,
          failedCollections: List.unmodifiable(failedCollections),
        );
        if (outcome.succeeded) {
          final prefs = await SharedPreferences.getInstance();
          await saveLastSuccessfulPullTime(prefs, DateTime.now());
        }
        return outcome;
      } catch (e, stackTrace) {
        _logger.error(
          '❌ خطأ في سحب التغييرات من Appwrite',
          error: e,
          stackTrace: stackTrace,
          tag: 'SYNC',
        );
        await CrashlyticsService.instance.recordFatalSyncError(
          operation: 'pullRemoteChanges',
          error: e,
          stackTrace: stackTrace,
        );
        return const _PullExecutionOutcome(completed: false);
      }
    }, timeout: const Duration(minutes: 5));
  }

  /// ✅ تدقيق اكتمال الكولكشنز (2026-12): القائمة الرسمية لكل كولكشن أعمال
  /// يدخل الرفع الشامل «رفع جميع البيانات» — 22 كولكشن بنفس ترتيب التنفيذ
  /// (الأب قبل الابن حسب قيود المفاتيح الأجنبية). خريطة الإحصاءات والمجموع
  /// النهائي يُبنَيان من هذه القائمة مباشرة، وأي كولكشن جديد يُضاف هنا
  /// يصبح مغطى في الإحصاءات والمجموع تلقائياً. مغطّى باختبار
  /// full_push_collection_coverage_test.dart ضد كتالوج السحب.
  static const List<String> fullPushCollections = [
    'rooms',
    'employees',
    'blacklist',
    'bookings',
    'expenses',
    'payments',
    'payment_voids',
    'debts',
    'price_adjustments',
    'booking_notes',
    'booking_nights',
    'cash_transactions',
    'salary_cycles',
    'salary_payments',
    'shift_notes',
    'booking_price_adjustments',
    'guest_infos',
    'salary_withdrawals',
    'salary_carry_over_logs',
    'inventory_items',
    'inventory_transactions',
    'audit_logs',
  ];

  /// يرفع جميع سجلات الأعمال المحلية مباشرةً إلى Appwrite، لا Outbox فقط.
  Future<Map<String, int>> pushAllLocalData() =>
      pushAllLocalDataToAppwrite(skipDeleted: false);

  /// سحب جميع البيانات من Appwrite مع الحفاظ على Foreign Keys مفعّلة
  /// يُستخدم عند التثبيت الأول (المتابعة بدون مزامنة)
  /// ✅ إصلاح: لم نعد نعطل FK — ترتيب السحب يضمن وجود الآباء قبل الأبناء
  /// ونمط التأجيل/إعادة المحاولة يعالج الحالات الاستثنائية
  Future<bool> pullAllDataWithDisabledFK() async {
    await initialize();
    final seedFuture = _initialSeedFuture;
    if (seedFuture != null) await seedFuture;

    // انتظر الدورة الجارية بدلاً من رفض أول سحب للتثبيت فوراً.
    final waitDeadline = DateTime.now().add(const Duration(minutes: 10));
    while (_currentStatus == SyncStatus.syncing &&
        DateTime.now().isBefore(waitDeadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 500));
    }
    if (_currentStatus == SyncStatus.syncing) {
      _logger.warning(
        '⏸️ تخطي السحب الأولي - المزامنة الأخرى ما زالت جارية بعد 10 دقائق',
        tag: 'SYNC',
      );
      return false;
    }

    _logger.info(
      '📥 سحب شامل مع الحفاظ على Foreign Keys مفعّلة...',
      tag: 'SYNC',
    );

    // ✅ لم نعد نعطل FOREIGN KEY — ترتيب السحب + نمط التأجيل يكفيان
    try {
      final outcome = await _pullRemoteChangesDetailed();
      if (!outcome.succeeded) {
        _logger.warning(
          '⚠️ لم يكتمل السحب الأولي بالكامل. '
          'Failed collections: ${outcome.failedCollections.join(', ')}',
          tag: 'SYNC',
        );
        return false;
      }
      _logger.info(
        '✅ اكتمل السحب الأولي من Appwrite (${outcome.recordsPulled} سجل)',
        tag: 'SYNC',
      );
      return true;
    } finally {
      // ✅ تحقق من سلامة المفاتيح الأجنبية بعد السحب
      try {
        final violations = await database
            .customSelect(
              'PRAGMA foreign_key_check',
              readsFrom: Set.unmodifiable({}),
            )
            .get();
        if (violations.isNotEmpty) {
          developer.log(
            '⚠️ FK violations after sync: ${violations.length} rows',
            name: 'SyncSafety',
          );
        }
        // تشغيل فحص السلامة الشامل مع الإصلاح التلقائي
        await _performPostSyncIntegrityCheck();
      } catch (_) {}
    }
  }

  /// ✅ تسريع الرفع الشامل (2026-12): ينفّذ مهام الصفوف بمستوى تزامن محدود
  /// بدل طلب شبكي متسلسل لكل صف — حتى [SyncConstants.fullPushConcurrency]
  /// طلبات متوازية داخل الكولكشن الواحد. الدلالات بدون تغيير: الكولكشنز
  /// نفسها تبقى متسلسلة (الأب قبل الابن حسب قيود FK)، وعدّاد الأخطاء
  /// لكل صف ورسائل التحذير نفسها، و429 يُعاد تلقائياً بانتظار داخل
  /// مساعد الشبكة فلا خطر من التزامن المحدود. يعيد عدد الصفوف الناجحة.
  Future<int> _forEachRowPooled<T>(
    List<T> rows,
    Future<bool> Function(T row) task,
  ) async {
    if (rows.isEmpty) return 0;
    var succeeded = 0;
    var cursor = 0;
    final concurrency = SyncConstants.fullPushConcurrency.clamp(1, rows.length);
    Future<void> worker() async {
      while (cursor < rows.length) {
        final row = rows[cursor++];
        if (await task(row)) {
          succeeded++;
        }
      }
    }

    await Future.wait(
      List.generate(concurrency, (_) => worker(), growable: false),
    );
    return succeeded;
  }

  /// رفع جميع البيانات المحلية مباشرة إلى Appwrite (بعد الاستعادة من Google Drive)
  Future<Map<String, int>> pushAllLocalDataToAppwrite({
    bool skipDeleted = false, // تغيير إلى false لرفع كل شيء
  }) async {
    final startedAt = DateTime.now();
    _logger.info(
      '🚀 بدء رفع جميع البيانات المحلية إلى Appwrite...',
      tag: 'SYNC',
    );

    // ✅ تدقيق اكتمال (2026-12): خريطة الإحصاءات تُبنى من قائمة الكولكشنز
    // الرسمية نفسها — إضافة كولكشن مستقبلاً لا يمكن أن ينسى عدّاده.
    final stats = <String, int>{
      for (final collection in fullPushCollections) collection: 0,
      'errors': 0,
    };

    try {
      // التأكد من تهيئة الخدمة أولاً
      _logger.info('🔄 تهيئة خدمة Appwrite...', tag: 'SYNC');
      await appwriteService.initialize();

      // التحقق من الاتصال بـ Appwrite
      if (!appwriteService.isInitialized) {
        _logger.error('❌ فشل تهيئة Appwrite', tag: 'SYNC');
        throw Exception('Appwrite service not initialized');
      }

      _logger.info('✅ تم تهيئة Appwrite بنجاح', tag: 'SYNC');
      // رفع الغرف — متوازٍ بمستوى تزامن محدود (تسريع الرفع الشامل 2026-12)
      final rooms = await database.select(database.rooms).get();
      _logger.info(
        '📦 وُجد ${rooms.length} غرفة في قاعدة البيانات المحلية',
        tag: 'SYNC',
      );
      stats['rooms'] =
          stats['rooms']! +
          await _forEachRowPooled(
            skipDeleted
                ? rooms
                      .where((room) => room.deletedAt == null)
                      .toList(growable: false)
                : rooms,
            (room) async {
              try {
                final payload = _roomToRemote(room);
                await appwriteService.upsertRoom(
                  room.localUuid,
                  _filterPayload('rooms', payload),
                );
                return true;
              } catch (e) {
                _logger.warning(
                  'خطأ في رفع غرفة ${room.roomNumber}: $e',
                  tag: 'SYNC',
                );
                stats['errors'] = (stats['errors'] ?? 0) + 1;
                return false;
              }
            },
          );
      _logger.info(
        '✅ تم رفع ${stats['rooms']} غرفة من ${rooms.length}',
        tag: 'SYNC',
      );

      // رفع الموظفين — متوازٍ بمستوى تزامن محدود (تسريع الرفع الشامل 2026-12)
      final employees = await database.select(database.employees).get();
      _logger.info(
        '📦 وُجد ${employees.length} موظف في قاعدة البيانات المحلية',
        tag: 'SYNC',
      );
      // ✅ تسريع (2026-12): فهرس الموظفين يُبنى مرة واحدة بدل استعلام SQL
      // لكل صف لاحق (المصروفات المرتبطة بموظف، دورات الرواتب، الدفعات،
      // السحوبات، سجلات الترحيل) — كان N+1 حقيقياً يبطئ الرفع الشامل.
      final employeesById = {for (final e in employees) e.id: e};
      stats['employees'] =
          stats['employees']! +
          await _forEachRowPooled(
            skipDeleted
                ? employees
                      .where((employee) => employee.deletedAt == null)
                      .toList(growable: false)
                : employees,
            (employee) async {
              try {
                final payload = _employeeToRemote(employee);
                await appwriteService.upsertEmployee(
                  employee.localUuid,
                  _filterPayload('employees', payload),
                );
                return true;
              } catch (e) {
                _logger.warning(
                  'خطأ في رفع موظف ${employee.name}: $e',
                  tag: 'SYNC',
                );
                stats['errors'] = (stats['errors'] ?? 0) + 1;
                return false;
              }
            },
          );
      _logger.info(
        '✅ تم رفع ${stats['employees']} موظف من ${employees.length}',
        tag: 'SYNC',
      );

      // رفع القائمة السوداء (مستقلة عن ترتيب الحجوزات) — متوازٍ (تسريع 2026-12)
      final blacklistEntries = await database.select(database.blacklist).get();
      stats['blacklist'] =
          stats['blacklist']! +
          await _forEachRowPooled(
            skipDeleted
                ? blacklistEntries
                      .where((item) => item.deletedAt == null)
                      .toList(growable: false)
                : blacklistEntries,
            (item) async {
              try {
                final payload = _payloadMapper.blacklistToRemote(item);
                await appwriteService.upsertBlacklist(
                  item.localUuid,
                  _filterPayload('blacklist', payload),
                );
                return true;
              } catch (e) {
                _logger.warning(
                  'خطأ في رفع سجل القائمة السوداء: $e',
                  tag: 'SYNC',
                );
                stats['errors'] = (stats['errors'] ?? 0) + 1;
                return false;
              }
            },
          );

      // رفع الحجوزات — متوازٍ بمستوى تزامن محدود (تسريع الرفع الشامل 2026-12)
      final bookings = await database.select(database.bookings).get();
      _logger.info(
        '📦 وُجد ${bookings.length} حجز في قاعدة البيانات المحلية',
        tag: 'SYNC',
      );
      stats['bookings'] =
          stats['bookings']! +
          await _forEachRowPooled(
            skipDeleted
                ? bookings
                      .where((booking) => booking.deletedAt == null)
                      .toList(growable: false)
                : bookings,
            (booking) async {
              try {
                final payload = _bookingToRemote(booking);
                await appwriteService.upsertBooking(
                  booking.localUuid,
                  _filterPayload('bookings', payload),
                );
                return true;
              } catch (e) {
                _logger.warning(
                  'خطأ في رفع حجز ${booking.guestName}: $e',
                  tag: 'SYNC',
                );
                stats['errors'] = (stats['errors'] ?? 0) + 1;
                return false;
              }
            },
          );
      _logger.info(
        '✅ تم رفع ${stats['bookings']} حجز من ${bookings.length}',
        tag: 'SYNC',
      );

      // رفع المصروفات — متوازٍ بمستوى تزامن محدود (تسريع الرفع الشامل 2026-12)
      final expenses = await database.select(database.expenses).get();
      stats['expenses'] =
          stats['expenses']! +
          await _forEachRowPooled(
            skipDeleted
                ? expenses
                      .where((expense) => expense.deletedAt == null)
                      .toList(growable: false)
                : expenses,
            (expense) async {
              try {
                // ✅ (2026-11-02) نفس إثراء employeeUuid الخاص بمسار outbox —
                // كان هذا المسار الشامل يرفع مصروفات الرواتب بقيمة العمود فقط:
                // الصفوف القديمة (عمود فارغ) تُرفع بلا رابط → يتيمة على بقية
                // الأجهزة؛ والمتقادمة تُرفع برابط خاطئ. الاشتقاق الطازج من
                // relatedId الحالي يوحّد سلوك المسارين.
                // ✅ تسريع (2026-12): الفهرس الجاهز بدل استعلام SQL لكل صف.
                final payload = await _expenseToRemoteWithEmployeeLink(
                  expense,
                  employeeById: employeesById,
                );
                await appwriteService.upsertExpense(
                  expense.localUuid,
                  _filterPayload('expenses', payload),
                );
                return true;
              } catch (e) {
                _logger.warning('خطأ في رفع مصروف: $e', tag: 'SYNC');
                stats['errors'] = (stats['errors'] ?? 0) + 1;
                return false;
              }
            },
          );
      _logger.info('✅ تم رفع ${stats['expenses']} مصروف', tag: 'SYNC');

      // رفع المدفوعات — متوازٍ بمستوى تزامن محدود (تسريع الرفع الشامل 2026-12)
      final payments = await database.select(database.payments).get();
      _logger.info(
        '📦 وُجد ${payments.length} دفعة في قاعدة البيانات المحلية',
        tag: 'SYNC',
      );
      stats['payments'] =
          stats['payments']! +
          await _forEachRowPooled(
            skipDeleted
                ? payments
                      .where((payment) => payment.deletedAt == null)
                      .toList(growable: false)
                : payments,
            (payment) async {
              try {
                final payload = _paymentToRemote(payment);
                final paymentDocumentId = payload['localUuid']! as String;
                await appwriteService.upsertPayment(
                  paymentDocumentId,
                  _filterPayload('payments', payload),
                );
                return true;
              } catch (e) {
                _logger.warning('خطأ في رفع دفعة: $e', tag: 'SYNC');
                stats['errors'] = (stats['errors'] ?? 0) + 1;
                return false;
              }
            },
          );
      _logger.info(
        '✅ تم رفع ${stats['payments']} دفعة من ${payments.length}',
        tag: 'SYNC',
      );

      // رفع إلغاءات الدفع بعد السجلات الأصلية التي تشير إليها — متوازٍ (تسريع 2026-12)
      final paymentVoids = await database.select(database.paymentVoids).get();
      stats['payment_voids'] =
          stats['payment_voids']! +
          await _forEachRowPooled(
            skipDeleted
                ? paymentVoids
                      .where((voidRecord) => voidRecord.deletedAt == null)
                      .toList(growable: false)
                : paymentVoids,
            (voidRecord) async {
              try {
                final payload = _payloadMapper.paymentVoidToRemote(voidRecord);
                await appwriteService.upsertDocument(
                  collectionId: AppwriteConfig.paymentVoidsCollectionId,
                  documentId: voidRecord.localUuid,
                  data: _filterPayload('payment_voids', payload),
                );
                return true;
              } catch (e) {
                _logger.warning('خطأ في رفع إلغاء دفع: $e', tag: 'SYNC');
                stats['errors'] = (stats['errors'] ?? 0) + 1;
                return false;
              }
            },
          );

      // رفع الديون — متوازٍ بمستوى تزامن محدود (تسريع الرفع الشامل 2026-12)
      final debts = await database.select(database.debts).get();
      stats['debts'] =
          stats['debts']! +
          await _forEachRowPooled(
            skipDeleted
                ? debts
                      .where((debt) => debt.deletedAt == null)
                      .toList(growable: false)
                : debts,
            (debt) async {
              try {
                final payload = _debtToRemote(debt);
                await appwriteService.upsertDebt(
                  debt.localUuid,
                  _filterPayload('debts', payload),
                );
                return true;
              } catch (e) {
                _logger.warning('خطأ في رفع دين: $e', tag: 'SYNC');
                stats['errors'] = (stats['errors'] ?? 0) + 1;
                return false;
              }
            },
          );
      _logger.info('✅ تم رفع ${stats['debts']} دين', tag: 'SYNC');

      // رفع تعديلات الأسعار المستقلة عن تعديلات أسعار الحجوزات — متوازٍ (تسريع 2026-12)
      final priceAdjustments = await database
          .select(database.priceAdjustments)
          .get();
      stats['price_adjustments'] =
          stats['price_adjustments']! +
          await _forEachRowPooled(
            skipDeleted
                ? priceAdjustments
                      .where((adjustment) => adjustment.deletedAt == null)
                      .toList(growable: false)
                : priceAdjustments,
            (adjustment) async {
              try {
                final payload = _payloadMapper.priceAdjustmentToRemote(
                  adjustment,
                );
                await appwriteService.upsertDocument(
                  collectionId: AppwriteConfig.priceAdjustmentsCollectionId,
                  documentId: adjustment.localUuid,
                  data: _filterPayload('price_adjustments', payload),
                );
                return true;
              } catch (e) {
                _logger.warning('خطأ في رفع تعديل سعر: $e', tag: 'SYNC');
                stats['errors'] = (stats['errors'] ?? 0) + 1;
                return false;
              }
            },
          );

      // رفع ملاحظات الحجوزات — متوازٍ بمستوى تزامن محدود (تسريع الرفع الشامل 2026-12)
      final bookingUuidIndex = await _loadBookingUuidIndex();
      final bookingNotes = await database.select(database.bookingNotes).get();
      stats['booking_notes'] =
          stats['booking_notes']! +
          await _forEachRowPooled(
            skipDeleted
                ? bookingNotes
                      .where((note) => note.deletedAt == null)
                      .toList(growable: false)
                : bookingNotes,
            (note) async {
              try {
                final payload = await _withBookingUuid(
                  _bookingNoteToRemote(note),
                  note.bookingId,
                  bookingUuidIndex: bookingUuidIndex,
                );
                await appwriteService.upsertBookingNote(
                  note.localUuid,
                  _filterPayload('booking_notes', payload),
                );
                return true;
              } catch (e) {
                _logger.warning('خطأ في رفع ملاحظة حجز: $e', tag: 'SYNC');
                stats['errors'] = (stats['errors'] ?? 0) + 1;
                return false;
              }
            },
          );
      _logger.info(
        '✅ تم رفع ${stats['booking_notes']} ملاحظة حجز',
        tag: 'SYNC',
      );

      // رفع ليالي الحجوزات — متوازٍ بمستوى تزامن محدود (تسريع الرفع الشامل 2026-12)
      final bookingNights = await database.select(database.bookingNights).get();
      final nightPairCounts = <String, int>{};
      for (final night in bookingNights) {
        final key = '${night.bookingLocalId}|${night.hotelDayKey}';
        nightPairCounts.update(key, (count) => count + 1, ifAbsent: () => 1);
      }
      final duplicateNightPairs = nightPairCounts.entries
          .where((entry) => entry.value > 1)
          .map((entry) => entry.key)
          .toSet();
      stats['booking_nights'] =
          stats['booking_nights']! +
          await _forEachRowPooled(
            skipDeleted
                ? bookingNights
                      .where((night) => night.deletedAt == null)
                      .toList(growable: false)
                : bookingNights,
            (night) async {
              final pair = '${night.bookingLocalId}|${night.hotelDayKey}';
              if (duplicateNightPairs.contains(pair)) {
                _logger.warning(
                  'رفع ليلة الحجوزات متوقف لهذا الزوج لوجود سجلات محلية مكررة: '
                  'booking/day=$pair uuid=${night.localUuid}',
                  tag: 'SYNC',
                );
                stats['errors'] = (stats['errors'] ?? 0) + 1;
                return false;
              }
              try {
                final payload = await _withBookingUuid(
                  _bookingNightToRemote(night),
                  night.bookingLocalId,
                  bookingUuidIndex: bookingUuidIndex,
                );
                await appwriteService.upsertBookingNight(
                  night.localUuid,
                  _filterPayload('booking_nights', payload),
                );
                return true;
              } catch (e) {
                _logger.warning('خطأ في رفع ليلة حجز: $e', tag: 'SYNC');
                stats['errors'] = (stats['errors'] ?? 0) + 1;
                return false;
              }
            },
          );
      _logger.info('✅ تم رفع ${stats['booking_nights']} ليلة حجز', tag: 'SYNC');

      // رفع المعاملات النقدية — متوازٍ بمستوى تزامن محدود (تسريع الرفع الشامل 2026-12)
      final cashTransactions = await database
          .select(database.cashTransactions)
          .get();
      stats['cash_transactions'] =
          stats['cash_transactions']! +
          await _forEachRowPooled(
            skipDeleted
                ? cashTransactions
                      .where((transaction) => transaction.deletedAt == null)
                      .toList(growable: false)
                : cashTransactions,
            (transaction) async {
              try {
                final payload = _cashTransactionToRemote(transaction);
                await appwriteService.upsertCashTransaction(
                  transaction.localUuid,
                  _filterPayload('cash_transactions', payload),
                );
                return true;
              } catch (e) {
                _logger.warning('خطأ في رفع معاملة نقدية: $e', tag: 'SYNC');
                stats['errors'] = (stats['errors'] ?? 0) + 1;
                return false;
              }
            },
          );
      _logger.info(
        '✅ تم رفع ${stats['cash_transactions']} معاملة نقدية',
        tag: 'SYNC',
      );

      // رفع دورات الرواتب — متوازٍ بمستوى تزامن محدود (تسريع الرفع الشامل 2026-12)
      final salaryCycles = await database.select(database.salaryCycles).get();
      // ✅ تسريع (2026-12): فهرس الدورات يُبنى مرة واحدة بدل استعلام SQL
      // لكل دفعة راتب في القسم التالي.
      final cyclesById = {for (final c in salaryCycles) c.id: c};
      stats['salary_cycles'] =
          stats['salary_cycles']! +
          await _forEachRowPooled(
            skipDeleted
                ? salaryCycles
                      .where((cycle) => cycle.deletedAt == null)
                      .toList(growable: false)
                : salaryCycles,
            (cycle) async {
              try {
                final payload = _salaryCycleToRemote(cycle);
                // ✅ (2026-09-19) إغلاق فجوة employee_uuid في الرفع الكامل أيضاً
                // (نفس منطق _processSalaryCycleEntry التزايدي).
                final fullPushEmployee = employeesById[cycle.employeeId];
                if (fullPushEmployee != null) {
                  payload['employeeUuid'] = fullPushEmployee.localUuid;
                  payload['employeeLocalUuid'] = fullPushEmployee.localUuid;
                } else if (cycle.employeeUuid != null &&
                    cycle.employeeUuid!.isNotEmpty) {
                  payload['employeeUuid'] = cycle.employeeUuid;
                  payload['employeeLocalUuid'] = cycle.employeeUuid;
                }
                await appwriteService.upsertSalaryCycle(
                  cycle.localUuid,
                  _filterPayload('salary_cycles', payload),
                );
                return true;
              } catch (e) {
                _logger.warning('خطأ في رفع دورة راتب: $e', tag: 'SYNC');
                stats['errors'] = (stats['errors'] ?? 0) + 1;
                return false;
              }
            },
          );
      _logger.info('✅ تم رفع ${stats['salary_cycles']} دورة راتب', tag: 'SYNC');

      // رفع دفعات الرواتب — متوازٍ بمستوى تزامن محدود (تسريع الرفع الشامل 2026-12)
      final salaryPayments = await database
          .select(database.salaryPayments)
          .get();
      stats['salary_payments'] =
          stats['salary_payments']! +
          await _forEachRowPooled(
            skipDeleted
                ? salaryPayments
                      .where((payment) => payment.deletedAt == null)
                      .toList(growable: false)
                : salaryPayments,
            (payment) async {
              try {
                final payload = _salaryPaymentToRemote(payment);
                // ✅ (2026-09-19) إغلاق فجوة employee_uuid في الرفع الكامل
                // أيضاً: cycleLocalUuid + employeeUuid (نفس منطق
                // _processSalaryPaymentEntry) — بالفهارس الجاهزة بدل
                // استعلام SQL لكل صف (تسريع 2026-12).
                final fullPushCycle = cyclesById[payment.cycleId];
                if (fullPushCycle != null) {
                  payload['cycleLocalUuid'] = fullPushCycle.localUuid;
                  if (fullPushCycle.employeeUuid != null &&
                      fullPushCycle.employeeUuid!.isNotEmpty) {
                    payload['employeeUuid'] = fullPushCycle.employeeUuid;
                    payload['employeeLocalUuid'] = fullPushCycle.employeeUuid;
                  } else {
                    final fullPushPayEmployee =
                        employeesById[fullPushCycle.employeeId];
                    if (fullPushPayEmployee != null) {
                      payload['employeeUuid'] = fullPushPayEmployee.localUuid;
                      payload['employeeLocalUuid'] =
                          fullPushPayEmployee.localUuid;
                    }
                  }
                }
                await appwriteService.upsertSalaryPayment(
                  payment.localUuid,
                  _filterPayload('salary_payments', payload),
                );
                return true;
              } catch (e) {
                _logger.warning('خطأ في رفع دفعة راتب: $e', tag: 'SYNC');
                stats['errors'] = (stats['errors'] ?? 0) + 1;
                return false;
              }
            },
          );
      _logger.info(
        '✅ تم رفع ${stats['salary_payments']} دفعة راتب',
        tag: 'SYNC',
      );

      // رفع ملاحظات الشيفت — متوازٍ بمستوى تزامن محدود (تسريع الرفع الشامل 2026-12)
      final shiftNotes = await database.select(database.shiftNotes).get();
      stats['shift_notes'] =
          stats['shift_notes']! +
          await _forEachRowPooled(
            skipDeleted
                ? shiftNotes
                      .where((item) => item.deletedAt == null)
                      .toList(growable: false)
                : shiftNotes,
            (item) async {
              try {
                final payload = _shiftNoteToRemote(item);
                await appwriteService.upsertShiftNote(
                  item.localUuid,
                  _filterPayload('shift_notes', payload),
                );
                return true;
              } catch (e) {
                _logger.warning('خطأ في رفع ملاحظة شيفت: $e', tag: 'SYNC');
                stats['errors'] = (stats['errors'] ?? 0) + 1;
                return false;
              }
            },
          );
      _logger.info('✅ تم رفع ${stats['shift_notes']} ملاحظة شيفت', tag: 'SYNC');

      // رفع تعديلات أسعار الحجوزات — متوازٍ (تسريع الرفع الشامل 2026-12)
      final adjustments = await database
          .select(database.bookingPriceAdjustments)
          .get();
      stats['booking_price_adjustments'] =
          stats['booking_price_adjustments']! +
          await _forEachRowPooled(
            skipDeleted
                ? adjustments
                      .where((adj) => adj.deletedAt == null)
                      .toList(growable: false)
                : adjustments,
            (adj) async {
              try {
                final payload = _payloadMapper.bookingPriceAdjustmentToRemote(
                  adj,
                );
                await appwriteService.upsertDocument(
                  collectionId:
                      AppwriteConfig.bookingPriceAdjustmentsCollectionId,
                  documentId: adj.localUuid,
                  data: _filterPayload('booking_price_adjustments', payload),
                );
                return true;
              } catch (e) {
                _logger.warning('خطأ في رفع تعديل سعر حجز: $e', tag: 'SYNC');
                stats['errors'] = (stats['errors'] ?? 0) + 1;
                return false;
              }
            },
          );
      _logger.info(
        '✅ تم رفع ${stats['booking_price_adjustments']} تعديل سعر حجز',
        tag: 'SYNC',
      );

      // رفع معلومات النزلاء — متوازٍ بمستوى تزامن محدود (تسريع الرفع الشامل 2026-12)
      final guestInfos = await database.select(database.guestInfos).get();
      stats['guest_infos'] =
          stats['guest_infos']! +
          await _forEachRowPooled(
            skipDeleted
                ? guestInfos
                      .where((info) => info.deletedAt == null)
                      .toList(growable: false)
                : guestInfos,
            (info) async {
              try {
                final payload = _payloadMapper.guestInfoToRemote(info);
                await appwriteService.upsertDocument(
                  collectionId: AppwriteConfig.guestInfosCollectionId,
                  documentId: info.localUuid,
                  data: _filterPayload('guest_infos', payload),
                );
                return true;
              } catch (e) {
                _logger.warning('خطأ في رفع معلومة نزيل: $e', tag: 'SYNC');
                stats['errors'] = (stats['errors'] ?? 0) + 1;
                return false;
              }
            },
          );
      _logger.info('✅ تم رفع ${stats['guest_infos']} معلومة نزيل', tag: 'SYNC');

      // رفع سحوبات الرواتب — متوازٍ بمستوى تزامن محدود (تسريع الرفع الشامل 2026-12)
      final salaryWithdrawals = await database
          .select(database.salaryWithdrawals)
          .get();
      stats['salary_withdrawals'] =
          stats['salary_withdrawals']! +
          await _forEachRowPooled(
            skipDeleted
                ? salaryWithdrawals
                      .where((withdrawal) => withdrawal.deletedAt == null)
                      .toList(growable: false)
                : salaryWithdrawals,
            (withdrawal) async {
              try {
                // ✅ (2026-11-02) حل employeeUuid هنا أيضاً: بعد إزالة رفع
                // employeeId الرقمي (معرّف محلي لا معنى له عبر الأجهزة)، هذا
                // المسار الشامل كان سيرفع السحوبة بلا أي رابط موظف — الآن يحل
                // الـ UUID من صف الموظف المحلي (نفس مسار outbox).
                // ✅ تسريع (2026-12): الفهرس الجاهز بدل استعلام SQL لكل صف.
                final bulkEmployeeUuid =
                    employeesById[withdrawal.employeeId]?.localUuid;
                final payload = _payloadMapper.salaryWithdrawalToRemote(
                  withdrawal,
                  employeeUuid: bulkEmployeeUuid,
                );
                await appwriteService.upsertDocument(
                  collectionId: AppwriteConfig.salaryWithdrawalsCollectionId,
                  documentId: withdrawal.localUuid,
                  data: _filterPayload('salary_withdrawals', payload),
                );
                return true;
              } catch (e) {
                _logger.warning('خطأ في رفع سحب راتب: $e', tag: 'SYNC');
                stats['errors'] = (stats['errors'] ?? 0) + 1;
                return false;
              }
            },
          );
      _logger.info(
        '✅ تم رفع ${stats['salary_withdrawals']} سحب راتب',
        tag: 'SYNC',
      );

      // ✅ رفع سجلات ترحيل الراتب — متوازٍ (تسريع الرفع الشامل 2026-12)
      final carryOverLogs = await database
          .select(database.salaryCarryOverLogs)
          .get();
      _logger.info(
        '📦 وُجد ${carryOverLogs.length} سجل ترحيل راتب',
        tag: 'SYNC',
      );
      stats['salary_carry_over_logs'] =
          stats['salary_carry_over_logs']! +
          await _forEachRowPooled(
            skipDeleted
                ? carryOverLogs
                      .where((log) => log.deletedAt == null)
                      .toList(growable: false)
                : carryOverLogs,
            (log) async {
              try {
                final payload = _payloadMapper.salaryCarryOverLogToRemote(log);
                // ✅ (2026-11-03) إغلاق فجوة employee_uuid في الرفع الكامل —
                // كان مسار outbox فقط (_processSalaryCarryOverLogEntry) يُثري
                // الموظف بالـ UUID، بينما الرفع الكامل كان يرسل payload بدون
                // أي رابط هوية للموظف (employeeId الرقمي أُزيل من الـ mapper).
                // نفس منطق المسار التزايدي: الموظف الحي أولاً ثم عمود السجل.
                // ✅ تسريع (2026-12): الفهرس الجاهز بدل استعلام SQL لكل صف.
                final carryEmployee = employeesById[log.employeeId];
                if (carryEmployee != null) {
                  payload['employeeUuid'] = carryEmployee.localUuid;
                  payload['employeeLocalUuid'] = carryEmployee.localUuid;
                } else if (log.employeeUuid != null &&
                    log.employeeUuid!.isNotEmpty) {
                  payload['employeeUuid'] = log.employeeUuid;
                  payload['employeeLocalUuid'] = log.employeeUuid;
                }
                await appwriteService.upsertDocument(
                  collectionId: 'salary_carry_over_logs',
                  documentId: log.localUuid,
                  data: _filterPayload('salary_carry_over_logs', payload),
                );
                return true;
              } catch (e) {
                _logger.warning('خطأ في رفع سجل ترحيل: $e', tag: 'SYNC');
                stats['errors'] = (stats['errors'] ?? 0) + 1;
                return false;
              }
            },
          );
      _logger.info(
        '✅ تم رفع ${stats['salary_carry_over_logs']} سجل ترحيل راتب',
        tag: 'SYNC',
      );

      // رفع أصناف المخزون قبل حركاته لضمان وجود السجل الأب أولاً — متوازٍ (تسريع 2026-12)
      final inventoryItems = await database
          .select(database.inventoryItems)
          .get();
      stats['inventory_items'] =
          stats['inventory_items']! +
          await _forEachRowPooled(
            skipDeleted
                ? inventoryItems
                      .where((item) => item.deletedAt == null)
                      .toList(growable: false)
                : inventoryItems,
            (item) async {
              try {
                final payload = _adapterRegistry.inventoryItems.toJsonForSource(
                  item,
                  src: Source.appwrite,
                );
                await appwriteService.upsertDocument(
                  collectionId: AppwriteConfig.inventoryItemsCollectionId,
                  documentId: item.localUuid,
                  data: _filterPayload('inventory_items', payload),
                );
                return true;
              } catch (e) {
                _logger.warning('خطأ في رفع صنف مخزون: $e', tag: 'SYNC');
                stats['errors'] = (stats['errors'] ?? 0) + 1;
                return false;
              }
            },
          );

      final inventoryTransactions = await database
          .select(database.inventoryTransactions)
          .get();
      stats['inventory_transactions'] =
          stats['inventory_transactions']! +
          await _forEachRowPooled(
            skipDeleted
                ? inventoryTransactions
                      .where((transaction) => transaction.deletedAt == null)
                      .toList(growable: false)
                : inventoryTransactions,
            (transaction) async {
              try {
                final payload = _adapterRegistry.inventoryTransactions
                    .toJsonForSource(transaction, src: Source.appwrite);
                await appwriteService.upsertDocument(
                  collectionId:
                      AppwriteConfig.inventoryTransactionsCollectionId,
                  documentId: transaction.localUuid,
                  data: _filterPayload('inventory_transactions', payload),
                );
                return true;
              } catch (e) {
                _logger.warning('خطأ في رفع حركة مخزون: $e', tag: 'SYNC');
                stats['errors'] = (stats['errors'] ?? 0) + 1;
                return false;
              }
            },
          );

      // سجلات التدقيق أخيراً كي تكون الكيانات التي تشير إليها قد رُفعت أولاً — متوازٍ (تسريع 2026-12)
      final auditLogs = await database.select(database.auditLogs).get();
      stats['audit_logs'] =
          stats['audit_logs']! +
          await _forEachRowPooled(
            skipDeleted
                ? auditLogs
                      .where((log) => log.deletedAt == null)
                      .toList(growable: false)
                : auditLogs,
            (log) async {
              try {
                final payload = _adapterRegistry.auditLogs.toJsonForSource(
                  log,
                  src: Source.appwrite,
                );
                await appwriteService.upsertDocument(
                  collectionId: AppwriteConfig.auditLogsCollectionId,
                  documentId: log.localUuid,
                  data: _filterPayload('audit_logs', payload),
                );
                return true;
              } catch (e) {
                _logger.warning('خطأ في رفع سجل تدقيق: $e', tag: 'SYNC');
                stats['errors'] = (stats['errors'] ?? 0) + 1;
                return false;
              }
            },
          );

      // ✅ تدقيق اكتمال (2026-12): المجموع يُحسب من القائمة الرسمية نفسها
      // فيغطي كل الكولكشنز تلقائياً (عدّاد الأخطاء مستثنى).
      final totalRecords = fullPushCollections.fold(
        0,
        (sum, collection) => sum + (stats[collection] ?? 0),
      );

      _logger.info(
        '✅ اكتمل رفع البيانات: $totalRecords سجل، ${stats['errors']} خطأ، '
        'استغرق ${DateTime.now().difference(startedAt).inSeconds} ثانية',
        tag: 'SYNC',
      );

      return stats;
    } catch (e, stackTrace) {
      _logger.error(
        '❌ خطأ في رفع البيانات إلى Appwrite',
        error: e,
        stackTrace: stackTrace,
        tag: 'SYNC',
      );
      await CrashlyticsService.instance.recordFatalSyncError(
        operation: 'pushAllLocalDataToAppwrite',
        error: e,
        stackTrace: stackTrace,
      );
      await WhatsAppNotificationService.instance.notifySyncError(
        operation: 'bulk_push',
        error: e.toString(),
      );
      // ✅ إضافة إشعار Telegram لخطأ المزامنة
      await TelegramNotificationService.instance.notifySyncError(
        operation: 'bulk_push',
        error: e.toString(),
      );
      rethrow;
    }
  }

  Map<String, dynamic> _employeeToRemote(Employee employee) =>
      _payloadMapper.employeeToRemote(employee);

  Map<String, dynamic> _bookingNoteToRemote(BookingNote note) =>
      _payloadMapper.bookingNoteToRemote(note);

  Map<String, dynamic> _bookingNightToRemote(BookingNight night) =>
      _payloadMapper.bookingNightToRemote(night);

  Map<String, dynamic> _cashTransactionToRemote(CashTransaction transaction) =>
      _payloadMapper.cashTransactionToRemote(transaction);

  Map<String, dynamic> _salaryCycleToRemote(SalaryCycle cycle) =>
      _payloadMapper.salaryCycleToRemote(cycle);

  Map<String, dynamic> _salaryPaymentToRemote(SalaryPayment payment) =>
      _payloadMapper.salaryPaymentToRemote(payment);

  Map<String, dynamic> _shiftNoteToRemote(ShiftNote note) =>
      _payloadMapper.shiftNoteToRemote(note);

  Future<bool> _processSalaryPaymentEntry(OutboxData entry) async {
    if (entry.op == 'delete') {
      // ✅ Wave 5: durable tombstone
      return _handleDeleteOp(
        entity: 'salary_payments',
        entry: entry,
        hardDeleteFallback: () =>
            appwriteService.deleteSalaryPayment(entry.localUuid),
      );
    }
    final item = await _getSalaryPaymentByLocalUuid(entry.localUuid);
    if (item == null) {
      return _handleDeleteOp(
        entity: 'salary_payments',
        entry: entry,
        hardDeleteFallback: () =>
            appwriteService.deleteSalaryPayment(entry.localUuid),
      );
    }
    final payload = _payloadMapper.salaryPaymentToRemote(item);
    // ✅ (2026-09-19) إغلاق فجوة employee_uuid لدفعات الرواتب:
    // الربط عبر دورة الراتب (cycleLocalUuid) ثم الموظف (employeeUuid) —
    // المعرفات الرقمية (cycleId/employeeId) تختلف بين الأجهزة.
    final paymentCycle =
        await (database.select(database.salaryCycles)
              ..where((c) => c.id.equals(item.cycleId))
              ..limit(1))
            .getSingleOrNull();
    if (paymentCycle != null) {
      payload['cycleLocalUuid'] = paymentCycle.localUuid;
      if (paymentCycle.employeeUuid != null &&
          paymentCycle.employeeUuid!.isNotEmpty) {
        payload['employeeUuid'] = paymentCycle.employeeUuid;
        payload['employeeLocalUuid'] = paymentCycle.employeeUuid;
      } else {
        final paymentEmployee =
            await (database.select(database.employees)
                  ..where((e) => e.id.equals(paymentCycle.employeeId))
                  ..limit(1))
                .getSingleOrNull();
        if (paymentEmployee != null) {
          payload['employeeUuid'] = paymentEmployee.localUuid;
          payload['employeeLocalUuid'] = paymentEmployee.localUuid;
        }
      }
    }
    final occPayload = await _occPushCheck(
      entity: 'salary_payments',
      documentId: item.localUuid,
      localPayload: payload,
    );
    // ✅ (وثيقة §7.5) Cloud Wins: نسخة السحابة أحدث — لا يُرفع المتقادم؛
    // العملية عُلّمت superseded_by_cloud والنسخة السحابية ستصل عبر السحب.
    if (occPayload == null) return true;
    await appwriteService.upsertSalaryPayment(
      item.localUuid,
      _filterPayload('salary_payments', _addIdempotencyKey(occPayload, entry)),
    );
    return true;
  }

  Future<SalaryPayment?> _getSalaryPaymentByLocalUuid(String uuid) {
    return (database.select(database.salaryPayments)
          ..where((t) => t.localUuid.equals(uuid))
          ..limit(1))
        .getSingleOrNull();
  }

  Future<bool> _processCashTransactionEntry(OutboxData entry) async {
    if (entry.op == 'delete') {
      // ✅ Wave 5: durable tombstone
      return _handleDeleteOp(
        entity: 'cash_transactions',
        entry: entry,
        hardDeleteFallback: () =>
            appwriteService.deleteCashTransaction(entry.localUuid),
      );
    }
    final item = await _getCashTransactionByLocalUuid(entry.localUuid);
    if (item == null) {
      return _handleDeleteOp(
        entity: 'cash_transactions',
        entry: entry,
        hardDeleteFallback: () =>
            appwriteService.deleteCashTransaction(entry.localUuid),
      );
    }

    final payload = _payloadMapper.cashTransactionToRemote(item);

    final occPayload = await _occPushCheck(
      entity: 'cash_transactions',
      documentId: item.localUuid,
      localPayload: payload,
    );
    // ✅ (وثيقة §7.5) Cloud Wins: نسخة السحابة أحدث — لا يُرفع المتقادم؛
    // العملية عُلّمت superseded_by_cloud والنسخة السحابية ستصل عبر السحب.
    if (occPayload == null) return true;

    await appwriteService.upsertCashTransaction(
      item.localUuid,
      _filterPayload(
        'cash_transactions',
        _addIdempotencyKey(occPayload, entry),
      ),
    );
    return true;
  }

  Future<CashTransaction?> _getCashTransactionByLocalUuid(String uuid) {
    return (database.select(database.cashTransactions)
          ..where((t) => t.localUuid.equals(uuid))
          ..limit(1))
        .getSingleOrNull();
  }

  Future<bool> _processShiftNoteEntry(OutboxData entry) async {
    if (entry.op == 'delete') {
      // ✅ Wave 5: durable tombstone
      return _handleDeleteOp(
        entity: 'shift_notes',
        entry: entry,
        hardDeleteFallback: () =>
            appwriteService.deleteShiftNote(entry.localUuid),
      );
    }
    final item = await _getShiftNoteByLocalUuid(entry.localUuid);
    if (item == null) {
      return _handleDeleteOp(
        entity: 'shift_notes',
        entry: entry,
        hardDeleteFallback: () =>
            appwriteService.deleteShiftNote(entry.localUuid),
      );
    }

    final payload = _payloadMapper.shiftNoteToRemote(item);
    final occPayload = await _occPushCheck(
      entity: 'shift_notes',
      documentId: item.localUuid,
      localPayload: payload,
    );
    // ✅ (وثيقة §7.5) Cloud Wins: نسخة السحابة أحدث — لا يُرفع المتقادم؛
    // العملية عُلّمت superseded_by_cloud والنسخة السحابية ستصل عبر السحب.
    if (occPayload == null) return true;

    await appwriteService.upsertShiftNote(
      item.localUuid,
      _filterPayload('shift_notes', _addIdempotencyKey(occPayload, entry)),
    );
    return true;
  }

  Future<ShiftNote?> _getShiftNoteByLocalUuid(String uuid) {
    // ✅ Audit Fix (2026-08-06): فلترة createdBy != 'blacklist'
    // سابقاً، لم يكن هناك فلتر على createdBy. لو كان هناك سجل blacklist
    // بنفس localUuid (نادر لكن ممكن)، كانت `_processShiftNoteEntry` تلتقطه
    // وتدفعه لـ shift_notes collection بدلاً من blacklist collection.
    // الآن نستبعد سجلات blacklist صراحةً.
    return (database.select(database.shiftNotes)
          ..where((t) => t.localUuid.equals(uuid) & t.createdBy.equals('user'))
          ..limit(1))
        .getSingleOrNull();
  }

  // ✅ D1-path audit fix (2026-10-04): مُلقٍ مخصص لصفوف القائمة السوداء.
  //
  // الإصلاح السابق (2026-08-06) أضاف فلتر createdBy='user' إلى
  // `_getShiftNoteByLocalUuid` — فصحّح مسار shift_notes لكنه كسر مسار
  // blacklist الذي كان يعيد استخدام نفس المُلقٍ: صفوف blacklist تُخزَّن
  // محلياً في shift_notes بـ createdBy='blacklist' (انظر `_syncBlacklist`
  // و `BlacklistRepository._createdByTag`)، لذا كان المُلقٍ يعيد NULL
  // دائماً لمدخلات blacklist في الـ outbox → `_handleDeleteOp` يدفع
  // tombstone ويحذف مستند blacklist من السحابة عند كل رفع!
  // الفصل الصريح أدناه يعيد المسارين إلى المسار الصحيح لكل منهما.
  Future<BlacklistData?> _getBlacklistEntryByLocalUuid(String uuid) {
    return (database.select(database.blacklist)
          ..where((t) => t.localUuid.equals(uuid))
          ..limit(1))
        .getSingleOrNull();
  }

  // ─── Blacklist ──────────────────────────────────────────────────────────

  /// ✅ رفع سجل ترحيل الراتب إلى Appwrite
  Future<bool> _processSalaryCarryOverLogEntry(OutboxData entry) async {
    if (entry.op == 'delete') {
      // ✅ Wave 5: durable tombstone
      return _handleDeleteOp(
        entity: 'salary_carry_over_logs',
        entry: entry,
        hardDeleteFallback: () => appwriteService.deleteDocument(
          collectionId: 'salary_carry_over_logs',
          documentId: entry.localUuid,
        ),
      );
    }
    final log =
        await (database.select(database.salaryCarryOverLogs)
              ..where((t) => t.localUuid.equals(entry.localUuid))
              ..limit(1))
            .getSingleOrNull();
    if (log == null) {
      return _handleDeleteOp(
        entity: 'salary_carry_over_logs',
        entry: entry,
        hardDeleteFallback: () => appwriteService.deleteDocument(
          collectionId: 'salary_carry_over_logs',
          documentId: entry.localUuid,
        ),
      );
    }
    final payload = _payloadMapper.salaryCarryOverLogToRemote(log);
    // ✅ (2026-09-19) إغلاق فجوة employee_uuid: سجلات الترحيل تحتاج ربط
    // الموظف عبر UUID لأن employeeId الرقمي يختلف بين الأجهزة.
    final carryEmployee =
        await (database.select(database.employees)
              ..where((e) => e.id.equals(log.employeeId))
              ..limit(1))
            .getSingleOrNull();
    if (carryEmployee != null) {
      payload['employeeUuid'] = carryEmployee.localUuid;
      payload['employeeLocalUuid'] = carryEmployee.localUuid;
    }
    final occPayload = await _occPushCheck(
      entity: 'salary_carry_over_logs',
      documentId: entry.localUuid,
      localPayload: payload,
    );
    // ✅ (وثيقة §7.5) Cloud Wins: نسخة السحابة أحدث — لا يُرفع المتقادم؛
    // العملية عُلّمت superseded_by_cloud والنسخة السحابية ستصل عبر السحب.
    if (occPayload == null) return true;
    await appwriteService.upsertDocument(
      collectionId: 'salary_carry_over_logs',
      documentId: entry.localUuid,
      data: _filterPayload(
        'salary_carry_over_logs',
        _addIdempotencyKey(occPayload, entry),
      ),
    );
    return true;
  }

  Future<bool> _processBlacklistEntry(OutboxData entry) async {
    if (entry.op == 'delete') {
      // ✅ Wave 5: durable tombstone
      return _handleDeleteOp(
        entity: 'blacklist',
        entry: entry,
        hardDeleteFallback: () =>
            appwriteService.deleteBlacklist(entry.localUuid),
      );
    }
    // ✅ D1-path audit fix (2026-10-04): مُلقٍ مخصص بفلتر
    // createdBy='blacklist' — سابقاً كان هنا `_getShiftNoteByLocalUuid`
    // بفلتر 'user' فيعيد NULL لكل صفوف blacklist ويدفع حذف المستند السحابي.
    final item = await _getBlacklistEntryByLocalUuid(entry.localUuid);
    if (item == null) {
      return _handleDeleteOp(
        entity: 'blacklist',
        entry: entry,
        hardDeleteFallback: () =>
            appwriteService.deleteBlacklist(entry.localUuid),
      );
    }

    final payload = _blacklistToRemote(item);
    final occPayload = await _occPushCheck(
      entity: 'blacklist',
      documentId: item.localUuid,
      localPayload: payload,
    );
    // ✅ (وثيقة §7.5) Cloud Wins: نسخة السحابة أحدث — لا يُرفع المتقادم؛
    // العملية عُلّمت superseded_by_cloud والنسخة السحابية ستصل عبر السحب.
    if (occPayload == null) return true;
    await appwriteService.upsertBlacklist(
      item.localUuid,
      _filterPayload('blacklist', _addIdempotencyKey(occPayload, entry)),
    );
    return true;
  }

  /// ✅ جسر اختبار لمسار دفع القائمة السوداء — يُثبت أن رفع إنشاء/تحديث
  /// لصف blacklist يرفع (upsert) فقط ولا يحذف المستند السحابي أبداً
  /// (عطل تدقيق D1-path المُصلَح 2026-10-04: الجلب عبر مُلقٍ بفلتر
  /// 'user' كان يعيد NULL → _handleDeleteOp → تومستون/حذف عند كل رفع).
  /// يستخدمه test/services/p05_orphan_deferral_and_blacklist_push_test.dart
  @visibleForTesting
  Future<bool> processBlacklistEntryForTesting(OutboxData entry) =>
      _processBlacklistEntry(entry);

  /// ✅ جسر يثبت فلتر المُلقٍ القديم (createdBy='user') — لا يرى صفوف
  /// blacklist، وهو ما جعله مصدر علة الحذف قبل إصلاح 2026-10-04.
  @visibleForTesting
  Future<ShiftNote?> shiftNoteByLocalUuidForTesting(String uuid) =>
      _getShiftNoteByLocalUuid(uuid);

  /// ✅ جسر يثبت فلتر المُلقٍ المخصص — يرى صفوف
  /// القائمة السوداء فقط، ويمنع سقوط الرفع في مسار الحذف.
  @visibleForTesting
  Future<BlacklistData?> blacklistEntryByLocalUuidForTesting(String uuid) =>
      _getBlacklistEntryByLocalUuid(uuid);

  // ─── PriceAdjustments ─────────────────────────────────────────────────

  Future<bool> _processPriceAdjustmentEntry(OutboxData entry) async {
    if (entry.op == 'delete') {
      // ✅ Wave 5: durable tombstone
      return _handleDeleteOp(
        entity: 'price_adjustments',
        entry: entry,
        hardDeleteFallback: () => appwriteService.deleteDocument(
          collectionId: AppwriteConfig.priceAdjustmentsCollectionId,
          documentId: entry.localUuid,
        ),
      );
    }

    // جلب السجل المحلي للحصول على البيانات الكاملة
    final localRow =
        await (database.select(database.priceAdjustments)
              ..where((t) => t.localUuid.equals(entry.localUuid))
              ..limit(1))
            .getSingleOrNull();

    if (localRow == null) {
      // السجل غير موجود محلياً — ارفع tombstone
      return _handleDeleteOp(
        entity: 'price_adjustments',
        entry: entry,
        hardDeleteFallback: () => appwriteService.deleteDocument(
          collectionId: AppwriteConfig.priceAdjustmentsCollectionId,
          documentId: entry.localUuid,
        ),
      );
    }

    final payload = _priceAdjustmentToRemote(localRow);
    final occPayload = await _occPushCheck(
      entity: 'price_adjustments',
      documentId: localRow.localUuid,
      localPayload: payload,
    );
    // ✅ (وثيقة §7.5) Cloud Wins: نسخة السحابة أحدث — لا يُرفع المتقادم؛
    // العملية عُلّمت superseded_by_cloud والنسخة السحابية ستصل عبر السحب.
    if (occPayload == null) return true;
    await appwriteService.upsertDocument(
      collectionId: AppwriteConfig.priceAdjustmentsCollectionId,
      documentId: localRow.localUuid,
      data: _filterPayload(
        'price_adjustments',
        _addIdempotencyKey(occPayload, entry),
      ),
    );
    return true;
  }

  Map<String, dynamic> _priceAdjustmentToRemote(PriceAdjustment row) =>
      _payloadMapper.priceAdjustmentToRemote(row);

  Map<String, dynamic> _blacklistToRemote(BlacklistData item) =>
      _payloadMapper.blacklistToRemote(item);

  Future<int> _syncBlacklist(List<models.Document> documents) async {
    if (documents.isEmpty) return 0;
    var processed = 0;
    // ✅ (2026-11-03) درع فقدان صامت — انظر الرمي قبل return أدناه.
    final failed = <String>[];
    for (final doc in documents) {
      try {
        final data = Map<String, dynamic>.from(doc.data);
        final localUuid = (data['localUuid'] as String?) ?? doc.$id;
        final name = (data['name'] as String?) ?? '';

        // Appwrite blacklist: الحقول الأساسية integer (epoch seconds)، مع
        // قبول ISO strings للتوافق مع الوثائق القديمة.
        final createdAtIso =
            _timestampToIso(data['createdAt']) ??
            _timestampToIso(data['createdAtIso']) ??
            DateTime.now().toIso8601String();
        final updatedAtIso =
            _timestampToIso(data['updatedAt']) ??
            _timestampToIso(data['updatedAtIso']) ??
            createdAtIso;

        // تحويل ISO إلى epoch seconds لقاعدة البيانات المحلية
        int? createdAtEpoch;
        try {
          createdAtEpoch =
              DateTime.parse(createdAtIso).millisecondsSinceEpoch ~/ 1000;
        } catch (_) {
          createdAtEpoch = Time.nowEpoch();
        }
        int? updatedAtEpoch;
        try {
          updatedAtEpoch =
              DateTime.parse(updatedAtIso).millisecondsSinceEpoch ~/ 1000;
        } catch (_) {
          updatedAtEpoch = Time.nowEpoch();
        }

        // ✅ إصلاح حرج (audit agent-2): استخدام _asIntNullable بدلاً من _asInt
        // _asInt يرجع 0 عند غياب lastModified → يلوّث قاعدة البيانات المحلية
        // بقيمة 0 → كل سحب لاحق يرى المحلي "قديم جداً" ويستبدله → حلقة فقدان بيانات.
        final lastModified =
            _asIntNullable(data['lastModified']) ??
            _extractUpdatedAtSec(doc) ??
            Time.nowEpoch();
        final serverId = _asIntNullable(data['serverId']);

        // معالجة الحذف الناعم
        final deletedAtVal = data['deletedAt'];
        final deletedAtEpoch = _timestampToEpochSeconds(deletedAtVal);
        final deletedAtStr = _timestampToIso(deletedAtVal);

        // إذا كان السجل محذوفاً، نحذفه محلياً
        if (deletedAtEpoch != null && deletedAtEpoch > 0) {
          final existing = await (database.select(
            database.blacklist,
          )..where((t) => t.localUuid.equals(localUuid))).getSingleOrNull();
          if (existing != null) {
            await (database.delete(
              database.blacklist,
            )..where((t) => t.localUuid.equals(localUuid))).go();
          }
          processed++;
          continue;
        }

        // ✅ إصلاح حرج (audit agent-2): فحص _isRemoteDataNewer قبل الكتابة
        // المنطق السابق كان يستبدل السجل المحلي بغض النظر عن lastModified.
        // الآن نفحص أولاً: إذا كان المحلي أحدث، نتخطى (نحمي تعديلات المستخدم).
        final existingForCheck = await (database.select(
          database.blacklist,
        )..where((t) => t.localUuid.equals(localUuid))).getSingleOrNull();
        if (!(await _isRemoteDataNewer(
          data,
          existingForCheck?.lastModified,
          localDeletedAt: existingForCheck?.deletedAt,
          remoteUpdatedAtSec: _extractUpdatedAtSec(doc),
          localVectorClock: existingForCheck?.vectorClock,
          entityName: 'blacklist',
          localUuid: localUuid,
          // ✅ FIX: تمرير localData لتمكين SmartConflictResolver (3-way merge).
          localData: existingForCheck?.toJson(),
        )).shouldApplyRemote) {
          _logger.debug(
            'Skipping blacklist ${doc.$id}: local is newer or equal '
            '(local=${existingForCheck?.lastModified}, remote=$lastModified)',
            tag: 'SYNC',
          );
          processed++;
          continue;
        }

        final companion = BlacklistCompanion(
          name: drift.Value(name),
          nationality: drift.Value((data['nationality'] as String?) ?? ''),
          nationalId: drift.Value((data['nationalId'] as String?) ?? ''),
          phone: drift.Value((data['phone'] as String?) ?? ''),
          reason: drift.Value((data['reason'] as String?) ?? ''),
          notes: drift.Value((data['notes'] as String?) ?? ''),
          reportedBy: drift.Value((data['reportedBy'] as String?) ?? 'police'),
          active: drift.Value((data['active'] as bool?) ?? true),
          createdAt: drift.Value(createdAtEpoch),
          createdAtIso: drift.Value(createdAtIso),
          updatedAt: drift.Value(updatedAtEpoch),
          lastModified: drift.Value(lastModified),
          createdAtEpoch: drift.Value(createdAtEpoch),
          lastModifiedEpoch: drift.Value(lastModified),
          version: drift.Value((existingForCheck?.version ?? 0) + 1),
          origin: const drift.Value('server'),
          vectorClock: drift.Value(
            (data['vectorClock'] as String?) ??
                (data['vector_clock'] as String?) ??
                '{}',
          ),
          deviceId: drift.Value((data['deviceId'] as String?) ?? ''),
          idempotencyKey: drift.Value(
            (data['idempotencyKey'] as String?) ??
                (data['idempotency_key'] as String?),
          ),
          localUuid: drift.Value(localUuid),
          serverId: serverId != null
              ? drift.Value(serverId)
              : const drift.Value(null),
          deletedAt: deletedAtEpoch != null && deletedAtEpoch > 0
              ? drift.Value(deletedAtEpoch)
              : const drift.Value(null),
          deletedAtIso: deletedAtEpoch != null && deletedAtEpoch > 0
              ? drift.Value(deletedAtStr ?? '')
              : const drift.Value(null),
        );

        // upsert: البحث عن سجل موجود بنفس localUuid
        if (existingForCheck != null) {
          await (database.update(
            database.blacklist,
          )..where((t) => t.localUuid.equals(localUuid))).write(companion);
        } else {
          await database.into(database.blacklist).insert(companion);
        }

        processed++;
      } catch (e) {
        _logger.warning('Failed to sync blacklist ${doc.$id}: $e', tag: 'SYNC');
        failed.add('${doc.$id}: $e');
      }
    }

    // ✅ (2026-11-03) عقد «لا يتقدّم المؤشر فوق الفشل» (تعميم 724610cf):
    // blacklist قائمة أمنية — سجل مفقود صامتاً يعني نزيلاً ممنوعاً
    // يُسجَّل مجدداً في الفندق دون أي إنذار.
    if (failed.isNotEmpty) {
      throw StateError(
        'blacklist: ${failed.length} document(s) failed to apply — '
        'checkpoint must not advance past them; will retry next cycle. '
        'First: ${failed.take(3).join(' | ')}',
      );
    }
    return processed;
  }

  Future<bool> _processPaymentVoidEntry(OutboxData entry) async {
    if (entry.op == 'delete') {
      // ✅ Wave 5: durable tombstone
      return _handleDeleteOp(
        entity: 'payment_voids',
        entry: entry,
        hardDeleteFallback: () => appwriteService.deleteDocument(
          collectionId: AppwriteConfig.paymentVoidsCollectionId,
          documentId: entry.localUuid,
        ),
      );
    }
    final voidRecord = await _getPaymentVoidByLocalUuid(entry.localUuid);
    if (voidRecord == null) {
      return _handleDeleteOp(
        entity: 'payment_voids',
        entry: entry,
        hardDeleteFallback: () => appwriteService.deleteDocument(
          collectionId: AppwriteConfig.paymentVoidsCollectionId,
          documentId: entry.localUuid,
        ),
      );
    }
    final payload = _payloadMapper.paymentVoidToRemote(voidRecord);
    final occPayload = await _occPushCheck(
      entity: 'payment_voids',
      documentId: voidRecord.localUuid,
      localPayload: payload,
    );
    // ✅ (وثيقة §7.5) Cloud Wins: نسخة السحابة أحدث — لا يُرفع المتقادم؛
    // العملية عُلّمت superseded_by_cloud والنسخة السحابية ستصل عبر السحب.
    if (occPayload == null) return true;
    await appwriteService.upsertDocument(
      collectionId: AppwriteConfig.paymentVoidsCollectionId,
      documentId: voidRecord.localUuid,
      data: _filterPayload(
        'payment_voids',
        _addIdempotencyKey(occPayload, entry),
      ),
    );
    return true;
  }

  Future<PaymentVoid?> _getPaymentVoidByLocalUuid(String uuid) {
    return (database.select(database.paymentVoids)
          ..where((t) => t.localUuid.equals(uuid))
          ..limit(1))
        .getSingleOrNull();
  }

  /// ✅ إصلاح (2026-08-07): معالج دفع سجلات التدقيق عبر الـ outbox.
  /// كان audit_logs يُدرج في الـ outbox (مثلاً من hotel_day_key_fix_service)
  /// لكن لا يوجد له case في switch → "Unknown outbox entity" → يبقى عالقاً
  /// في الـ outbox ولا يُرفع أبداً. الآن يُرفع كبقية الكيانات.
  Future<bool> _processAuditLogEntry(OutboxData entry) async {
    if (entry.op == 'delete') {
      // ✅ Wave 5: durable tombstone
      return _handleDeleteOp(
        entity: 'audit_logs',
        entry: entry,
        hardDeleteFallback: () => appwriteService.deleteDocument(
          collectionId: AppwriteConfig.auditLogsCollectionId,
          documentId: entry.localUuid,
        ),
      );
    }
    final log =
        await (database.select(database.auditLogs)
              ..where((t) => t.localUuid.equals(entry.localUuid))
              ..limit(1))
            .getSingleOrNull();
    if (log == null) {
      return _handleDeleteOp(
        entity: 'audit_logs',
        entry: entry,
        hardDeleteFallback: () => appwriteService.deleteDocument(
          collectionId: AppwriteConfig.auditLogsCollectionId,
          documentId: entry.localUuid,
        ),
      );
    }
    final payload = _adapterRegistry.auditLogs.toJsonForSource(
      log,
      src: Source.appwrite,
    );
    final occPayload = await _occPushCheck(
      entity: 'audit_logs',
      documentId: entry.localUuid,
      localPayload: payload,
    );
    // ✅ (وثيقة §7.5) Cloud Wins: نسخة السحابة أحدث — لا يُرفع المتقادم؛
    // العملية عُلّمت superseded_by_cloud والنسخة السحابية ستصل عبر السحب.
    if (occPayload == null) return true;
    await appwriteService.upsertDocument(
      collectionId: AppwriteConfig.auditLogsCollectionId,
      documentId: entry.localUuid,
      data: _filterPayload('audit_logs', _addIdempotencyKey(occPayload, entry)),
    );
    return true;
  }

  /// رفع تغييرات مستخدم سحابي من Outbox.
  ///
  /// لا يوجد جدول app_users محلي في Drift؛ لذلك يحفظ AuthLocalStore الحمولة
  /// الكاملة اللازمة للتحديث. عند وصولها لاحقاً، نقرأ النسخة الحالية من Cloud
  /// ونزيد credentials_version/version وقت الرفع حتى لا نكتب نسخة قديمة.
  Future<bool> _processAppUserEntry(OutboxData entry) async {
    if (entry.op == 'delete') {
      return _handleDeleteOp(
        entity: 'app_users',
        entry: entry,
        hardDeleteFallback: () => appwriteService.deleteDocument(
          collectionId: AppwriteConfig.appUsersCollectionId,
          documentId: entry.localUuid,
        ),
      );
    }

    final rawPayload = await JsonIsolate.decodeAsMap(entry.payload);
    final payload = Map<String, dynamic>.from(rawPayload);

    try {
      final remote = await appwriteService.getDocument(
        collectionId: AppwriteConfig.appUsersCollectionId,
        documentId: entry.localUuid,
        suppressErrorLog: true,
      );
      final remoteData = Map<String, dynamic>.from(remote.data);
      final now = Time.nowEpoch();
      final remoteVersion = _asIntSafe(remoteData, 'version') ?? 0;
      final remoteCredentialsVersion =
          _asIntSafe(remoteData, 'credentials_version') ?? 0;
      payload['credentials_version'] = remoteCredentialsVersion + 1;
      payload['version'] = remoteVersion + 1;
      payload['updatedAt'] = now;
      payload['lastModified'] = now;
      payload['lastModifiedEpoch'] = now;
      payload['syncTimestamp'] = now;
      payload['localUuid'] ??= remoteData['localUuid'];
      payload['createdAt'] ??= remoteData['createdAt'];
      payload['createdAtEpoch'] ??= remoteData['createdAtEpoch'];
      payload['role'] ??= remoteData['role'] ?? remoteData['user_type'];
      payload['userType'] ??= remoteData['userType'] ?? remoteData['user_type'];
      payload['user_type'] ??=
          remoteData['user_type'] ?? remoteData['userType'];
      await appwriteService.updateDocument(
        collectionId: AppwriteConfig.appUsersCollectionId,
        documentId: entry.localUuid,
        data: _filterPayload('app_users', _addIdempotencyKey(payload, entry)),
      );
      return true;
    } on AppwriteException catch (error) {
      if (error.code == 404) {
        _logger.warning(
          'تجاوز تحديث app_users لأن الحساب غير موجود في Cloud: ${entry.localUuid}',
          tag: 'SYNC',
        );
        return true;
      }
      rethrow;
    }
  }

  Future<bool> _processInventoryItemEntry(OutboxData entry) async {
    if (entry.op == 'delete') {
      return _handleDeleteOp(
        entity: 'inventory_items',
        entry: entry,
        hardDeleteFallback: () => appwriteService.deleteDocument(
          collectionId: AppwriteConfig.inventoryItemsCollectionId,
          documentId: entry.localUuid,
        ),
      );
    }
    final item =
        await (database.select(database.inventoryItems)
              ..where((row) => row.localUuid.equals(entry.localUuid))
              ..limit(1))
            .getSingleOrNull();
    if (item == null) {
      return _handleDeleteOp(
        entity: 'inventory_items',
        entry: entry,
        hardDeleteFallback: () => appwriteService.deleteDocument(
          collectionId: AppwriteConfig.inventoryItemsCollectionId,
          documentId: entry.localUuid,
        ),
      );
    }
    final payload = _adapterRegistry.inventoryItems.toJsonForSource(
      item,
      src: Source.appwrite,
    );
    final occPayload = await _occPushCheck(
      entity: 'inventory_items',
      documentId: item.localUuid,
      localPayload: payload,
    );
    // ✅ (وثيقة §7.5) Cloud Wins: نسخة السحابة أحدث — لا يُرفع المتقادم؛
    // العملية عُلّمت superseded_by_cloud والنسخة السحابية ستصل عبر السحب.
    if (occPayload == null) return true;
    await appwriteService.upsertDocument(
      collectionId: AppwriteConfig.inventoryItemsCollectionId,
      documentId: item.localUuid,
      data: _filterPayload(
        'inventory_items',
        _addIdempotencyKey(occPayload, entry),
      ),
    );
    return true;
  }

  Future<bool> _processInventoryTransactionEntry(OutboxData entry) async {
    if (entry.op == 'delete') {
      return _handleDeleteOp(
        entity: 'inventory_transactions',
        entry: entry,
        hardDeleteFallback: () => appwriteService.deleteDocument(
          collectionId: AppwriteConfig.inventoryTransactionsCollectionId,
          documentId: entry.localUuid,
        ),
      );
    }
    final movement =
        await (database.select(database.inventoryTransactions)
              ..where((row) => row.localUuid.equals(entry.localUuid))
              ..limit(1))
            .getSingleOrNull();
    if (movement == null) {
      return _handleDeleteOp(
        entity: 'inventory_transactions',
        entry: entry,
        hardDeleteFallback: () => appwriteService.deleteDocument(
          collectionId: AppwriteConfig.inventoryTransactionsCollectionId,
          documentId: entry.localUuid,
        ),
      );
    }
    final payload = _adapterRegistry.inventoryTransactions.toJsonForSource(
      movement,
      src: Source.appwrite,
    );
    final occPayload = await _occPushCheck(
      entity: 'inventory_transactions',
      documentId: movement.localUuid,
      localPayload: payload,
    );
    // ✅ (وثيقة §7.5) Cloud Wins: نسخة السحابة أحدث — لا يُرفع المتقادم؛
    // العملية عُلّمت superseded_by_cloud والنسخة السحابية ستصل عبر السحب.
    if (occPayload == null) return true;
    await appwriteService.upsertDocument(
      collectionId: AppwriteConfig.inventoryTransactionsCollectionId,
      documentId: movement.localUuid,
      data: _filterPayload(
        'inventory_transactions',
        _addIdempotencyKey(occPayload, entry),
      ),
    );
    return true;
  }

  Future<bool> _processEmployeeEntry(OutboxData entry) async {
    if (entry.op == 'delete') {
      // ✅ حذف ناعم: نبحث عن الموظف محلياً (بما فيه المحذوف ناعماً)
      // إذا وُجد (deletedAt != null)، نُحدّث Appwrite بحقل deletedAt بدل الحذف الفعلي
      // هذا يمنع فقدان الموظف على الأجهزة الأخرى وحل FK بشكل صحيح
      final item = await _getEmployeeByLocalUuid(entry.localUuid);
      if (item != null && item.deletedAt != null) {
        // ✅ حذف ناعم — إرسال deletedAt إلى Appwrite
        final payload = _payloadMapper.employeeToRemote(item);
        try {
          await appwriteService.upsertEmployee(
            item.localUuid,
            _filterPayload('employees', _addIdempotencyKey(payload, entry)),
          );
        } catch (e) {
          if (e.toString().contains('attribute_not_found') ||
              e.toString().contains('Property not found') ||
              e.toString().contains('invalid_attribute') ||
              e.toString().contains('idempotencyKey') ||
              e.toString().contains('document_invalid_structure')) {
            _logger.warning(
              '⚠️ إعادة محاولة رفع الموظف بدون idempotencyKey: $e',
              tag: 'SYNC',
            );
            await appwriteService.upsertEmployee(
              item.localUuid,
              _filterPayload('employees', payload),
            );
          } else {
            rethrow;
          }
        }
        return true;
      }
      // الموظف غير موجود محلياً إطلاقاً — ارفع tombstone بدلاً من hard delete
      // ✅ Wave 5: durable tombstone (بدلاً من deleteEmployee المباشر)
      return _handleDeleteOp(
        entity: 'employees',
        entry: entry,
        hardDeleteFallback: () =>
            appwriteService.deleteEmployee(entry.localUuid),
      );
    }
    final item = await _getEmployeeByLocalUuid(entry.localUuid);
    if (item == null) {
      // ✅ Wave 5: durable tombstone
      return _handleDeleteOp(
        entity: 'employees',
        entry: entry,
        hardDeleteFallback: () =>
            appwriteService.deleteEmployee(entry.localUuid),
      );
    }
    final payload = _payloadMapper.employeeToRemote(item);
    final occPayload = await _occPushCheck(
      entity: 'employees',
      documentId: item.localUuid,
      localPayload: payload,
    );
    // ✅ (وثيقة §7.5) Cloud Wins: نسخة السحابة أحدث — لا يُرفع المتقادم؛
    // العملية عُلّمت superseded_by_cloud والنسخة السحابية ستصل عبر السحب.
    if (occPayload == null) return true;
    try {
      await appwriteService.upsertEmployee(
        item.localUuid,
        _filterPayload('employees', _addIdempotencyKey(occPayload, entry)),
      );
    } catch (e) {
      if (e.toString().contains('attribute_not_found') ||
          e.toString().contains('Property not found') ||
          e.toString().contains('invalid_attribute') ||
          e.toString().contains('idempotencyKey') ||
          e.toString().contains('document_invalid_structure')) {
        _logger.warning(
          '⚠️ إعادة محاولة رفع الموظف بدون idempotencyKey: $e',
          tag: 'SYNC',
        );
        await appwriteService.upsertEmployee(
          item.localUuid,
          _filterPayload('employees', payload),
        );
      } else {
        rethrow;
      }
    }
    return true;
  }

  Future<Employee?> _getEmployeeByLocalUuid(String uuid) {
    return (database.select(database.employees)
          ..where((t) => t.localUuid.equals(uuid))
          ..limit(1))
        .getSingleOrNull();
  }

  Future<bool> _processBookingNoteEntry(OutboxData entry) async {
    if (entry.op == 'delete') {
      // ✅ Wave 5: durable tombstone
      return _handleDeleteOp(
        entity: 'booking_notes',
        entry: entry,
        hardDeleteFallback: () =>
            appwriteService.deleteBookingNote(entry.localUuid),
      );
    }
    final item = await _getBookingNoteByLocalUuid(entry.localUuid);
    if (item == null) {
      return _handleDeleteOp(
        entity: 'booking_notes',
        entry: entry,
        hardDeleteFallback: () =>
            appwriteService.deleteBookingNote(entry.localUuid),
      );
    }
    final payload = await _withBookingUuid(
      _payloadMapper.bookingNoteToRemote(item),
      item.bookingId,
    );
    final occPayload = await _occPushCheck(
      entity: 'booking_notes',
      documentId: item.localUuid,
      localPayload: payload,
    );
    // ✅ (وثيقة §7.5) Cloud Wins: نسخة السحابة أحدث — لا يُرفع المتقادم؛
    // العملية عُلّمت superseded_by_cloud والنسخة السحابية ستصل عبر السحب.
    if (occPayload == null) return true;
    await appwriteService.upsertBookingNote(
      item.localUuid,
      _filterPayload('booking_notes', _addIdempotencyKey(occPayload, entry)),
    );
    return true;
  }

  Future<BookingNote?> _getBookingNoteByLocalUuid(String uuid) {
    return (database.select(database.bookingNotes)
          ..where((t) => t.localUuid.equals(uuid))
          ..limit(1))
        .getSingleOrNull();
  }

  Future<bool> _processBookingNightEntry(OutboxData entry) async {
    if (entry.op == 'delete') {
      // ✅ Wave 5: durable tombstone
      return _handleDeleteOp(
        entity: 'booking_nights',
        entry: entry,
        hardDeleteFallback: () =>
            appwriteService.deleteBookingNight(entry.localUuid),
      );
    }
    final item = await _getBookingNightByLocalUuid(entry.localUuid);
    if (item == null) {
      return _handleDeleteOp(
        entity: 'booking_nights',
        entry: entry,
        hardDeleteFallback: () =>
            appwriteService.deleteBookingNight(entry.localUuid),
      );
    }
    final competingNights =
        await (database.select(database.bookingNights)..where(
              (n) =>
                  n.bookingLocalId.equals(item.bookingLocalId) &
                  n.hotelDayKey.equals(item.hotelDayKey) &
                  n.localUuid.isNotValue(item.localUuid),
            ))
            .get();
    if (competingNights.isNotEmpty) {
      throw StateError(
        'booking_nights upload paused: duplicate booking/day pair '
        '${item.bookingLocalId}/${item.hotelDayKey}; preserve both UUIDs '
        'and resolve locally before retrying',
      );
    }
    final payload = await _withBookingUuid(
      _payloadMapper.bookingNightToRemote(item),
      item.bookingLocalId,
    );
    final occPayload = await _occPushCheck(
      entity: 'booking_nights',
      documentId: item.localUuid,
      localPayload: payload,
    );
    // ✅ (وثيقة §7.5) Cloud Wins: نسخة السحابة أحدث — لا يُرفع المتقادم؛
    // العملية عُلّمت superseded_by_cloud والنسخة السحابية ستصل عبر السحب.
    if (occPayload == null) return true;
    await appwriteService.upsertBookingNight(
      item.localUuid,
      _filterPayload('booking_nights', _addIdempotencyKey(occPayload, entry)),
    );
    return true;
  }

  Future<BookingNight?> _getBookingNightByLocalUuid(String uuid) {
    return (database.select(database.bookingNights)
          ..where((t) => t.localUuid.equals(uuid))
          ..limit(1))
        .getSingleOrNull();
  }

  Future<bool> _processSalaryCycleEntry(OutboxData entry) async {
    if (entry.op == 'delete') {
      // ✅ Wave 5: durable tombstone
      return _handleDeleteOp(
        entity: 'salary_cycles',
        entry: entry,
        hardDeleteFallback: () =>
            appwriteService.deleteSalaryCycle(entry.localUuid),
      );
    }
    final item = await _getSalaryCycleByLocalUuid(entry.localUuid);
    if (item == null) {
      return _handleDeleteOp(
        entity: 'salary_cycles',
        entry: entry,
        hardDeleteFallback: () =>
            appwriteService.deleteSalaryCycle(entry.localUuid),
      );
    }
    final payload = _payloadMapper.salaryCycleToRemote(item);
    final employee =
        await (database.select(database.employees)
              ..where((e) => e.id.equals(item.employeeId))
              ..limit(1))
            .getSingleOrNull();
    if (employee != null) {
      payload['employeeUuid'] = employee.localUuid;
      payload['employeeLocalUuid'] = employee.localUuid;
    }
    final occPayload = await _occPushCheck(
      entity: 'salary_cycles',
      documentId: item.localUuid,
      localPayload: payload,
    );
    // ✅ (وثيقة §7.5) Cloud Wins: نسخة السحابة أحدث — لا يُرفع المتقادم؛
    // العملية عُلّمت superseded_by_cloud والنسخة السحابية ستصل عبر السحب.
    if (occPayload == null) return true;
    await appwriteService.upsertSalaryCycle(
      item.localUuid,
      _filterPayload('salary_cycles', _addIdempotencyKey(occPayload, entry)),
    );
    return true;
  }

  Future<SalaryCycle?> _getSalaryCycleByLocalUuid(String uuid) {
    return (database.select(database.salaryCycles)
          ..where((t) => t.localUuid.equals(uuid))
          ..limit(1))
        .getSingleOrNull();
  }

  Future<bool> _processBookingPriceAdjustmentEntry(OutboxData entry) async {
    if (entry.op == 'delete') {
      // ✅ Wave 5: durable tombstone
      return _handleDeleteOp(
        entity: 'booking_price_adjustments',
        entry: entry,
        hardDeleteFallback: () => appwriteService.deleteDocument(
          collectionId: AppwriteConfig.bookingPriceAdjustmentsCollectionId,
          documentId: entry.localUuid,
        ),
      );
    }
    final item = await _getBookingPriceAdjustmentByLocalUuid(entry.localUuid);
    if (item == null) {
      return _handleDeleteOp(
        entity: 'booking_price_adjustments',
        entry: entry,
        hardDeleteFallback: () => appwriteService.deleteDocument(
          collectionId: AppwriteConfig.bookingPriceAdjustmentsCollectionId,
          documentId: entry.localUuid,
        ),
      );
    }
    final payload = _payloadMapper.bookingPriceAdjustmentToRemote(item);
    final occPayload = await _occPushCheck(
      entity: 'booking_price_adjustments',
      documentId: item.localUuid,
      localPayload: payload,
    );
    // ✅ (وثيقة §7.5) Cloud Wins: نسخة السحابة أحدث — لا يُرفع المتقادم؛
    // العملية عُلّمت superseded_by_cloud والنسخة السحابية ستصل عبر السحب.
    if (occPayload == null) return true;
    await appwriteService.upsertDocument(
      collectionId: AppwriteConfig.bookingPriceAdjustmentsCollectionId,
      documentId: item.localUuid,
      data: _filterPayload(
        'booking_price_adjustments',
        _addIdempotencyKey(occPayload, entry),
      ),
    );
    return true;
  }

  Future<BookingPriceAdjustment?> _getBookingPriceAdjustmentByLocalUuid(
    String uuid,
  ) {
    return (database.select(database.bookingPriceAdjustments)
          ..where((t) => t.localUuid.equals(uuid))
          ..limit(1))
        .getSingleOrNull();
  }

  /// تحميل جميع البيانات من الخادم
  Future<bool> pullAllRemoteData() async {
    _logger.info('Pulling all remote data...', tag: 'SYNC');
    return pullRemoteChanges();
  }

  /// إعادة تعيين حالة المزامنة
  Future<void> resetSyncState() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove('appwrite_last_sync_time');
    _lastSyncTime = null;
    _logger.info('Sync state reset', tag: 'SYNC');
  }

  // Getters
  SyncStatus get currentStatus => _currentStatus;
  DateTime? get lastSyncTime => _lastSyncTime;
  String? get currentDeviceId => _currentDeviceId;
  bool get isSyncing => _currentStatus == SyncStatus.syncing;

  /// ✅ static getter لمعرف الجهاز — يُستخدم من DAOs و Repositories
  /// لتعيين deviceId عند إنشاء سجلات جديدة محلياً
  static String? _staticDeviceId;
  static String? get currentDeviceIdStatic => _staticDeviceId;

  /// تحديث الـ static deviceId — يُستدعى عند تسجيل الجهاز أو تهيئة المزامنة
  static void updateStaticDeviceId(String? id) {
    _staticDeviceId = AppwriteDeviceIdentity.normalize(id);
  }

  /// ✅ معرف الجهاز المحلي من SharedPreferences (fallback إذا لم يُسجَّل في Appwrite)
  Future<String?> _getLocalDeviceId() async {
    return AppwriteDeviceIdentity.resolve();
  }

  // ---------------------------------------------------------------------------
  // Sync Helpers for Additional Entities
  // ---------------------------------------------------------------------------

  Future<int> _syncInventoryItems(List<models.Document> documents) async {
    if (documents.isEmpty) return 0;
    var processed = 0;
    // ✅ (2026-11-03) درع فقدان صامت — انظر الرمي قبل return أدناه.
    final failed = <String>[];
    for (final doc in documents) {
      try {
        final data = Map<String, dynamic>.from(doc.data);
        data['localUuid'] ??= doc.$id;
        final localUuid = data['localUuid']?.toString() ?? '';
        final existing =
            await (database.select(database.inventoryItems)
                  ..where((row) => row.localUuid.equals(localUuid))
                  ..limit(1))
                .getSingleOrNull();
        if (!(await _isRemoteDataNewer(
          data,
          existing?.lastModified,
          localDeletedAt: existing?.deletedAt,
          remoteUpdatedAtSec: _extractUpdatedAtSec(doc),
          localVectorClock: existing?.vectorClock,
          entityName: 'inventory_items',
          localUuid: localUuid,
          localData: existing?.toJson(),
        )).shouldApplyRemote) {
          continue;
        }
        await _adapterRegistry.inventoryItems.upsertFromJson(
          data,
          src: Source.appwrite,
        );
        await RemoteChangeNotificationService.instance.onRemoteRecordApplied(
          entity: 'inventory_items',
          localUuid: localUuid,
          remoteDeviceId: data['deviceId']?.toString() ?? '',
          currentDeviceId: _currentDeviceId,
          lastModified: _asIntNullable(data['lastModified']),
        );
        processed++;
      } catch (e) {
        _logger.warning(
          'Failed to sync inventory item ${doc.$id}: $e',
          tag: 'SYNC',
        );
        failed.add('${doc.$id}: $e');
      }
    }

    // ✅ (2026-11-03) عقد «لا يتقدّم المؤشر فوق الفشل» (تعميم 724610cf):
    // inventory_items أب FK لـ inventory_transactions (itemId NOT NULL) —
    // فشل عنصر وتقدّم مؤشره يعني فشل حركاته إلى الأبد (نفس منطق rooms
    // مقابل bookings). الفشل المرئي أفضل من الفقدان الصامت.
    if (failed.isNotEmpty) {
      throw StateError(
        'inventory_items: ${failed.length} document(s) failed to apply — '
        'checkpoint must not advance past them; will retry next cycle. '
        'First: ${failed.take(3).join(' | ')}',
      );
    }
    return processed;
  }

  Future<int> _syncInventoryTransactions(
    List<models.Document> documents,
  ) async {
    if (documents.isEmpty) return 0;
    var processed = 0;
    // ✅ (2026-11-03) درع فقدان صامت (تعميم عقد bookings — 724610cf):
    // المساران A (استثناء مبتلع) و B (‎-1 من shouldSkip يُتجاهل) يُزالان —
    // تأجيل ثم رمي StateError عند بقاء أي فشل (itemId أب NOT NULL FK).
    final deferred = <models.Document>[];
    final failed = <String>[];
    for (final doc in documents) {
      try {
        final data = Map<String, dynamic>.from(doc.data);
        data['localUuid'] ??= doc.$id;
        final localUuid = data['localUuid']?.toString() ?? '';
        final existing =
            await (database.select(database.inventoryTransactions)
                  ..where((row) => row.localUuid.equals(localUuid))
                  ..limit(1))
                .getSingleOrNull();
        if (!(await _isRemoteDataNewer(
          data,
          existing?.lastModified,
          localDeletedAt: existing?.deletedAt,
          remoteUpdatedAtSec: _extractUpdatedAtSec(doc),
          localVectorClock: existing?.vectorClock,
          entityName: 'inventory_transactions',
          localUuid: localUuid,
          localData: existing?.toJson(),
        )).shouldApplyRemote) {
          continue;
        }
        final result = await _adapterRegistry.inventoryTransactions
            .upsertFromJson(data, src: Source.appwrite);
        if (result == -1) {
          // ✅ المسار B: صنف المخزون الأب غير محلول — تأجيل لا نجاح.
          _logger.debug(
            'Deferring inventory transaction ${doc.$id}: unresolved item parent (adapter skip)',
            tag: 'SYNC',
          );
          deferred.add(doc);
          continue;
        }
        await RemoteChangeNotificationService.instance.onRemoteRecordApplied(
          entity: 'inventory_transactions',
          localUuid: localUuid,
          remoteDeviceId: data['deviceId']?.toString() ?? '',
          currentDeviceId: _currentDeviceId,
          lastModified: _asIntNullable(data['lastModified']),
        );
        processed++;
      } catch (e) {
        final errStr = e.toString();
        if (errStr.contains('FOREIGN KEY constraint failed') ||
            errStr.contains('NOT NULL constraint failed')) {
          _logger.debug(
            'Deferring inventory transaction ${doc.$id}: FK/NOT NULL constraint (missing item)',
            tag: 'SYNC',
          );
          deferred.add(doc);
        } else {
          _logger.warning(
            'Failed to sync inventory transaction ${doc.$id}: $e',
            tag: 'SYNC',
          );
          failed.add('${doc.$id}: $e');
        }
      }
    }

    // ✅ المرحلة الثانية: إعادة محاولة المؤجلة بعد اكتمال الدفعة.
    if (deferred.isNotEmpty) {
      _logger.info(
        'Retrying ${deferred.length} deferred inventory transactions',
        tag: 'SYNC',
      );
      for (final doc in deferred) {
        try {
          final data = Map<String, dynamic>.from(doc.data);
          data['localUuid'] ??= doc.$id;
          final localUuid = data['localUuid']?.toString() ?? '';
          final result = await _adapterRegistry.inventoryTransactions
              .upsertFromJson(data, src: Source.appwrite);
          if (result == -1) {
            failed.add('${doc.$id}: unresolved item parent (adapter skip)');
            continue;
          }
          await RemoteChangeNotificationService.instance.onRemoteRecordApplied(
            entity: 'inventory_transactions',
            localUuid: localUuid,
            remoteDeviceId: data['deviceId']?.toString() ?? '',
            currentDeviceId: _currentDeviceId,
            lastModified: _asIntNullable(data['lastModified']),
          );
          processed++;
        } catch (e) {
          _logger.warning(
            'Failed to sync deferred inventory transaction ${doc.$id}: $e',
            tag: 'SYNC',
          );
          failed.add('${doc.$id}: $e');
        }
      }
    }

    // ✅ (2026-11-03) عقد «لا يتقدّم المؤشر فوق الفشل».
    if (failed.isNotEmpty) {
      throw StateError(
        'inventory_transactions: ${failed.length} document(s) failed to apply — '
        'checkpoint must not advance past them; will retry next cycle. '
        'First: ${failed.take(3).join(' | ')}',
      );
    }
    return processed;
  }

  Future<int> _syncShiftNotes(List<models.Document> documents) async {
    if (documents.isEmpty) return 0;
    var processed = 0;
    // ✅ (2026-11-03) درع فقدان صامت — انظر الرمي قبل return أدناه.
    final failed = <String>[];
    for (final doc in documents) {
      try {
        final data = Map<String, dynamic>.from(doc.data);
        data['localUuid'] ??= doc.$id;

        // ✅ تخطي التحديث إذا كانت البيانات البعيدة مطابقة للمحلية
        final localUuid = (data['localUuid'] as String?) ?? '';
        // ✅ Audit Fix (2026-08-06): فلترة createdBy='user' لاستبعاد سجلات blacklist.
        // سابقاً، البحث كان بـ localUuid فقط. لو كان هناك سجل blacklist
        // بنفس localUuid، كان يتم التقاء سجل خاطئ.
        final existing =
            await (database.select(database.shiftNotes)
                  ..where(
                    (t) =>
                        t.localUuid.equals(localUuid) &
                        t.createdBy.equals('user'),
                  )
                  ..limit(1))
                .getSingleOrNull();
        if (!(await _isRemoteDataNewer(
          data,
          existing?.lastModified,
          localDeletedAt: existing?.deletedAt,
          remoteUpdatedAtSec: _extractUpdatedAtSec(doc),
          localVectorClock: existing?.vectorClock,
          entityName: 'shift_notes',
          localUuid: localUuid,
          // ✅ FIX: تمرير localData لتمكين SmartConflictResolver (3-way merge).
          localData: existing?.toJson(),
        )).shouldApplyRemote) {
          continue;
        }

        await _adapterRegistry.shiftNotes.upsertFromJson(
          data,
          src: Source.appwrite,
        );
        // ✅ Wave 7: notify remote change from another device
        await RemoteChangeNotificationService.instance.onRemoteRecordApplied(
          entity: 'shift_notes',
          localUuid: (data['localUuid'] as String?) ?? '',
          remoteDeviceId: (data['deviceId'] as String?) ?? '',
          currentDeviceId: _currentDeviceId,
          lastModified: _asIntNullable(data['lastModified']),
        );
        processed++;
      } catch (e) {
        _logger.warning(
          'Failed to sync shift note ${doc.$id}: $e',
          tag: 'SYNC',
        );
        failed.add('${doc.$id}: $e');
      }
    }

    // ✅ (2026-11-03) عقد «لا يتقدّم المؤشر فوق الفشل» (تعميم 724610cf):
    // ملاحظة الوردية تُفقد صامتاً مع تقدّم المؤشر — الفشل المرئي أفضل.
    if (failed.isNotEmpty) {
      throw StateError(
        'shift_notes: ${failed.length} document(s) failed to apply — '
        'checkpoint must not advance past them; will retry next cycle. '
        'First: ${failed.take(3).join(' | ')}',
      );
    }
    return processed;
  }

  Future<int> _syncBookingNotes(List<models.Document> documents) async {
    if (documents.isEmpty) return 0;
    var processed = 0;
    // ✅ (2026-11-03) درع فقدان صامت (تعميم عقد bookings — 724610cf):
    // مساران كانا يفقدان الملاحظة نهائياً:
    //   A) استثناء تطبيق يُبتلع بتحذير → المؤشر يتقدم فوق الملاحظة.
    //   B) BaseRepository.shouldSkip يُرجع -1 (حجز أب غير محلول) وكان
    //      يُتجاهل تماماً → المؤشر يتقدم فوق الملاحظة أيضاً.
    // الآن: كلا المسارين تأجيل، وبعد إعادة المحاولة أي فشل متبقٍ يرمي
    // StateError كي لا يتقدم مؤشر booking_notes فوقه (يُشفى عند وصول الحجز).
    final deferred = <models.Document>[];
    final failed = <String>[];
    for (final doc in documents) {
      try {
        final data = Map<String, dynamic>.from(doc.data);
        data['localUuid'] ??= doc.$id;

        // ✅ تخطي التحديث إذا كانت البيانات البعيدة مطابقة للمحلية
        final localUuid = (data['localUuid'] as String?) ?? '';
        final existing =
            await (database.select(database.bookingNotes)
                  ..where((t) => t.localUuid.equals(localUuid))
                  ..limit(1))
                .getSingleOrNull();
        if (!(await _isRemoteDataNewer(
          data,
          existing?.lastModified,
          localDeletedAt: existing?.deletedAt,
          remoteUpdatedAtSec: _extractUpdatedAtSec(doc),
          localVectorClock: existing?.vectorClock,
          entityName: 'booking_notes',
          localUuid: localUuid,
          // ✅ FIX: تمرير localData لتمكين SmartConflictResolver (3-way merge).
          localData: existing?.toJson(),
        )).shouldApplyRemote) {
          continue;
        }

        final result = await _adapterRegistry.bookingNotes.upsertFromJson(
          data,
          src: Source.appwrite,
        );
        if (result == -1) {
          // ✅ (2026-11-03) المسار B: الحجز الأب غير محلول — تأجيل لا نجاح.
          _logger.debug(
            'Deferring booking note ${doc.$id}: unresolved booking parent (adapter skip)',
            tag: 'SYNC',
          );
          deferred.add(doc);
          continue;
        }
        // ✅ Wave 7: notify remote change from another device
        await RemoteChangeNotificationService.instance.onRemoteRecordApplied(
          entity: 'booking_notes',
          localUuid: (data['localUuid'] as String?) ?? '',
          remoteDeviceId: (data['deviceId'] as String?) ?? '',
          currentDeviceId: _currentDeviceId,
          lastModified: _asIntNullable(data['lastModified']),
        );
        processed++;
      } catch (e) {
        final errStr = e.toString();
        if (errStr.contains('FOREIGN KEY constraint failed') ||
            errStr.contains('NOT NULL constraint failed')) {
          _logger.debug(
            'Deferring booking note ${doc.$id}: FK/NOT NULL constraint (missing booking)',
            tag: 'SYNC',
          );
          deferred.add(doc);
        } else {
          _logger.warning(
            'Failed to sync booking note ${doc.$id}: $e',
            tag: 'SYNC',
          );
          failed.add('${doc.$id}: $e');
        }
      }
    }

    // ✅ المرحلة الثانية: إعادة محاولة المؤجلة بعد اكتمال الدفعة — قد يكون
    // الحجز الأب وصل ضمن نفس الدفعة أو عبر دورة سابقة.
    if (deferred.isNotEmpty) {
      _logger.info(
        'Retrying ${deferred.length} deferred booking notes',
        tag: 'SYNC',
      );
      for (final doc in deferred) {
        try {
          final data = Map<String, dynamic>.from(doc.data);
          data['localUuid'] ??= doc.$id;
          final result = await _adapterRegistry.bookingNotes.upsertFromJson(
            data,
            src: Source.appwrite,
          );
          if (result == -1) {
            failed.add('${doc.$id}: unresolved booking parent (adapter skip)');
            continue;
          }
          await RemoteChangeNotificationService.instance.onRemoteRecordApplied(
            entity: 'booking_notes',
            localUuid: (data['localUuid'] as String?) ?? '',
            remoteDeviceId: (data['deviceId'] as String?) ?? '',
            currentDeviceId: _currentDeviceId,
            lastModified: _asIntNullable(data['lastModified']),
          );
          processed++;
        } catch (e) {
          _logger.warning(
            'Failed to sync deferred booking note ${doc.$id}: $e',
            tag: 'SYNC',
          );
          failed.add('${doc.$id}: $e');
        }
      }
    }

    // ✅ (2026-11-03) عقد «لا يتقدّم المؤشر فوق الفشل».
    if (failed.isNotEmpty) {
      throw StateError(
        'booking_notes: ${failed.length} document(s) failed to apply — '
        'checkpoint must not advance past them; will retry next cycle. '
        'First: ${failed.take(3).join(' | ')}',
      );
    }
    return processed;
  }

  /// ✅ Resumable Full Sync (2026-09-21) — إعادة كتابة كاملة (إصلاح P0 #2).
  ///
  /// **المسار القديم (N+1)**: لكل ليلة — SELECT موجودة + `existing.toJson()`
  /// كامل + SELECT آخر بنفس localUuid داخل upsertFromJson + حتى 4 SELECTs
  /// في resolveBooking + INSERT منفصل بـ transaction/fsync خاص + كتابة
  /// SharedPreferences dedup. لـ 1000 ليلة ≈ 5,000–7,000 عملية DB متسلسلة
  /// وكتابة disk لكل سجل — دقائق من الـ churn على أجهزة 1GB.
  ///
  /// **المسار الجديد (مجمّع، مطابق دلالياً للقديم)**:
  ///   1. حالة محلية لكل uuid بدفعة **استعلام واحد** (`IN`).
  ///   2. فهرس حجوزات في الذاكرة (**استعلام واحد**) → resolveBooking O(1).
  ///   3. تصنيف في الذاكرة: skip (ليس أحدث) / apply / defer (FK مفقود)
  ///      — بنفس [checkAndResolveConflict] (الـ localData يُبناء فقط عند
  ///      احتمال تعارض VC فعلي، لا لكل سجل).
  ///   4. كتابة `db.batch` ذرّية بدفعات 250 (fallback صف-بصف عند فشل دفعة
  ///      — نفس نمط batchUpsertFromJson في BaseRepository).
  ///   5. إشعارات مجمّعة — كتابة disk واحدة للدفعة بدل كتابة لكل سجل.
  ///   6. الليالي المؤجلة (FK/NOT NULL) تُعاد محاولتها بالمسار الفردي
  ///      بعد انتهاء الدفعة — نفس سلوك المرحلة الثانية القديم.
  /// ✅ P1 (2026-09-21): جسر اختبار بلا شبكة لمسار تطبيق الليالي المجمّع.
  ///
  /// يُستخدم من harness الأداء في CI
  /// (test/performance/booking_nights_pull_scale_test.dart — خطوة
  /// booking-nights-pull-scale في android-low-ram-performance.yml) لقياس
  /// مدة التطبيق والذاكرة وإثبات عدم فقدان سجلات على جدول حقيقي، بنفس
  /// الكود الإنتاجي تماماً (`_syncBookingNights`) بلا محاكاة أو نسخ.
  ///
  /// لا يُنشئ اتصالاً بالشبكة: المستندات تُولَّد محلياً (models.Document)
  /// وكل مسارات المُنشئ تعيينات حقول فقط (تم التحقق: AppwriteService
  /// المُنشئ فارغ، وcheckAndResolveConflict منطق CPU/DB بلا شبكة).
  @visibleForTesting
  Future<int> applyBookingNightsForTesting(List<models.Document> documents) =>
      _syncBookingNights(documents);

  Future<int> _syncBookingNights(List<models.Document> documents) async {
    if (documents.isEmpty) return 0;

    // ── المرحلة 1: الحالة المحلية لكل uuid (استعلام واحد) ──────────────────
    final uuids = documents
        .map((doc) => (doc.data['localUuid'] as String?) ?? doc.$id)
        .where((u) => u.isNotEmpty)
        .toList();
    if (uuids.isEmpty) return 0;

    final localState = await _bulkLoadNightsState(uuids);

    // ── المرحلة 2: فهرس الحجوزات (استعلام واحد → O(1) لكل ليلة) ──────────
    final resolver = _adapterRegistry.nightsResolver;
    await resolver.buildBookingIndex();

    final appliedNotifications = <RemoteRecordApplied>[];
    final deferred = <models.Document>[];
    // ✅ (2026-11-03) درع فقدان صامت — انظر الرمي بعد المرحلة 6.
    final failed = <String>[];
    var processed = 0;
    try {
      // إذا كانت بعض المستندات لا تطابق local_uuid موجوداً محلياً، نحمّل فهرس
      // (bookingLocalId, hotelDayKey) باستعلام مجمّع واحد للحجوزات المعنية،
      // لمنع طغيان مستند بعيد قديم بمعرّف مختلف على ليلة محلية أحدث لنفس اليوم الفندقي.
      final localByComposite = <String, BookingNight>{};
      if (localState.length < documents.length) {
        final unmatchedBookingIds = <int>{};
        for (final doc in documents) {
          final u = (doc.data['localUuid'] as String?) ?? doc.$id;
          if (u.isEmpty || localState.containsKey(u)) continue;
          final bUuid =
              (doc.data['bookingUuidCache'] ??
                      doc.data['booking_uuid_cache'] ??
                      doc.data['booking_uuid'])
                  ?.toString();
          final bServerId =
              _asIntNullable(doc.data['serverBookingId']) ??
              _asIntNullable(doc.data['booking_id']);
          final bLocalId =
              _asIntNullable(doc.data['bookingLocalId']) ??
              _asIntNullable(doc.data['booking_local_id']);
          final resolvedBId = await resolver.resolveBooking(
            localId: bLocalId,
            serverId: bServerId,
            uuid: bUuid,
            fromRemote: true,
          );
          if (resolvedBId != null) {
            unmatchedBookingIds.add(resolvedBId);
          }
        }
        if (unmatchedBookingIds.isNotEmpty) {
          final existingForBookings = await (database.select(
            database.bookingNights,
          )..where((t) => t.bookingLocalId.isIn(unmatchedBookingIds))).get();
          for (final row in existingForBookings) {
            localByComposite['${row.bookingLocalId}|${row.hotelDayKey}'] = row;
          }
        }
      }

      // ── المرحلة 3: تصنيف + بناء companions في الذاكرة (مع منع تكرار نفس الليلة في الدفعة) ──
      final batchEntries = <_NightUpsertEntry>[];
      final batchIndexByComposite = <String, int>{};
      for (final doc in documents) {
        final data = Map<String, dynamic>.from(doc.data);
        data['localUuid'] ??= doc.$id;
        var localUuid = (data['localUuid'] as String?) ?? '';
        if (localUuid.isEmpty) continue;
        var existing = localState[localUuid];
        var matchedByComposite = false;
        if (existing == null && localByComposite.isNotEmpty) {
          final bUuid =
              (data['bookingUuidCache'] ??
                      data['booking_uuid_cache'] ??
                      data['booking_uuid'])
                  ?.toString();
          final bServerId =
              _asIntNullable(data['serverBookingId']) ??
              _asIntNullable(data['booking_id']);
          final bLocalId =
              _asIntNullable(data['bookingLocalId']) ??
              _asIntNullable(data['booking_local_id']);
          final resolvedBId = await resolver.resolveBooking(
            localId: bLocalId,
            serverId: bServerId,
            uuid: bUuid,
            fromRemote: true,
          );
          final hDay =
              (data['hotelDayKey'] ?? data['hotel_day_key'])?.toString() ?? '';
          if (resolvedBId != null && hDay.isNotEmpty) {
            existing = localByComposite['$resolvedBId|$hDay'];
            matchedByComposite = existing != null;
          }
        }

        // إذا وصل مستند قديم بمعرّف مختلف لكنه يمثل الحجز/اليوم نفسيهما،
        // لا تستبدل UUID المحلي المستقر بالمُعرّف المستعار القادم من السحابة.
        if (matchedByComposite && existing != null) {
          localUuid = existing.localUuid;
          data['localUuid'] = localUuid;
        }

        // ✅ نفس منطق BaseRepository.upsertFromJson لإزالة/تعيين id:
        // id هو autoIncrement محلي — تمرير id البعيد يسبب تصادم UNIQUE
        // (id=505 على جهاز A ≠ id=505 على جهاز B). للسجل الموجود نستخدم
        // id المحلي؛ للجديد نُزيده ليُعيّنه SQLite تلقائياً.
        if (existing != null) {
          data['id'] = existing.id;
        } else {
          data.remove('id');
        }

        // ✅ تخطي التحديث إذا كانت البيانات البعيدة مطابقة/أقدم (نفس فحص
        // المسار القديم — localData يُبناء فقط عند احتمال تعارض VC فعلي).
        Map<String, dynamic>? localData;
        if (existing != null) {
          // سياسة التعارض الجديدة تحتاج snapshot محلياً كاملاً أيضاً عندما
          // تكون ساعات أحد الطرفين غائبة؛ لا نسمح بتطبيق/تعليق بلا هوية وبيانات.
          localData = existing.toJson();
        }
        if (!(await _isRemoteDataNewer(
          data,
          existing?.lastModified,
          localDeletedAt: existing?.deletedAt,
          remoteUpdatedAtSec: _extractUpdatedAtSec(doc),
          localVectorClock: existing?.vectorClock,
          entityName: 'booking_nights',
          localUuid: localUuid,
          localData: localData,
        )).shouldApplyRemote) {
          continue;
        }

        // ── resolveRefs + fromJson (بلا I/O مع الفهرس) ──
        try {
          final refs = await _adapterRegistry.nights.adapter.resolveRefs(
            database,
            data,
            src: Source.appwrite,
          );
          if (refs.shouldSkip) {
            // الفهرس في الذاكرة يحوي كل الحجوزات الحالية بالفعل؛ المستندات
            // التراثية التي بلا bookingUuidCache/serverBookingId أو التي لا
            // يوجد حجزها محلياً لن تُحل في المرحلة 6 ضمن نفس الدفعة، فتُتخطّى
            // هنا مباشرة دون استعلامات إضافية أو إشعارات كاذبة.
            continue;
          }
          final comp = _adapterRegistry.nights.adapter.fromJson(
            data,
            src: Source.appwrite,
            refs: refs,
          );
          final entry = _NightUpsertEntry(
            localUuid: localUuid,
            companion: comp,
            existingId: existing?.id,
            remoteData: data,
          );
          final hotelDayKey =
              (data['hotelDayKey'] ?? data['hotel_day_key'])?.toString() ?? '';
          final compositeKey =
              (refs.bookingLocalId != null && hotelDayKey.isNotEmpty)
              ? '${refs.bookingLocalId}|$hotelDayKey'
              : '';
          if (compositeKey.isNotEmpty &&
              batchIndexByComposite.containsKey(compositeKey)) {
            final prevIdx = batchIndexByComposite[compositeKey]!;
            final prevEntry = batchEntries[prevIdx];
            if (prevEntry.localUuid != entry.localUuid) {
              // لا نختار نسخة بصمت عند وصول هويتين مختلفتين لنفس
              // (الحجز، اليوم الفندقي). اختيار الأحدث هنا قد يخفي سجلاً
              // صحيحاً ويجعل أجهزة أخرى تختلف عن السحابة. نوقف هذه الدورة
              // ونبقي المؤشر دون تجاوز التعارض حتى يُحل صراحةً.
              throw StateError(
                'conflicting booking_nights UUIDs for $compositeKey: '
                '${prevEntry.localUuid} vs ${entry.localUuid}; '
                'pull paused without applying either copy',
              );
            }
            final prevLastMod =
                _asIntNullable(prevEntry.remoteData['lastModified']) ??
                _asIntNullable(prevEntry.remoteData['last_modified']) ??
                0;
            final newLastMod =
                _asIntNullable(data['lastModified']) ??
                _asIntNullable(data['last_modified']) ??
                _extractUpdatedAtSec(doc) ??
                0;
            if (newLastMod >= prevLastMod) {
              batchEntries[prevIdx] = entry;
            }
          } else {
            if (compositeKey.isNotEmpty) {
              batchIndexByComposite[compositeKey] = batchEntries.length;
            }
            batchEntries.add(entry);
          }
          appliedNotifications.add(
            RemoteRecordApplied(
              entity: 'booking_nights',
              localUuid: localUuid,
              remoteDeviceId: (data['deviceId'] as String?) ?? '',
              currentDeviceId: _currentDeviceId,
              lastModified: _asIntNullable(data['lastModified']),
            ),
          );
        } catch (e) {
          // تعارض هويتين لنفس (الحجز، اليوم) ليس حالة يمكن تأجيلها أو
          // تسجيلها ثم متابعة batch: وجود أي entry سابق في الذاكرة يعني أن
          // تطبيق الدفعة سيؤدي إلى كتابة جزئية قبل رمي StateError لاحقاً.
          // أعد رمي التعارض فوراً كي لا تُستدعى _applyNightBatchEntries.
          if (e is StateError &&
              e.message.toString().startsWith(
                'conflicting booking_nights UUIDs for ',
              )) {
            rethrow;
          }
          // تأجيل فقط لأخطاء القيود (نفس منطق المسار القديم).
          final errStr = e.toString();
          if (errStr.contains('FOREIGN KEY constraint failed') ||
              errStr.contains('NOT NULL constraint failed')) {
            _logger.debug(
              'Deferring booking night ${doc.$id}: FK/NOT NULL constraint (missing booking)',
              tag: 'SYNC',
            );
            deferred.add(doc);
          } else {
            _logger.warning(
              'Failed to sync booking night ${doc.$id}: $e',
              tag: 'SYNC',
            );
            failed.add('${doc.$id}: $e');
          }
        }
      }

      // ── المرحلة 4: كتابة مجمّعة db.batch (ذرة واحدة لكل دفعة) ─────────
      processed = await _applyNightBatchEntries(batchEntries, failed);
    } finally {
      resolver.clearBookingIndex();
    }

    // ── المرحلة 5: إشعارات مجمّعة (كتابة disk واحدة) ──────────────────────
    if (appliedNotifications.isNotEmpty) {
      try {
        await RemoteChangeNotificationService.instance
            .onRemoteRecordsAppliedBatch(appliedNotifications);
      } catch (e) {
        _logger.warning(
          '⚠️ batched remote change notification failed (non-critical): $e',
          tag: 'SYNC',
        );
      }
    }

    // ── المرحلة 6: إعادة محاولة الليالي المؤجلة (نفس المرحلة الثانية
    // القديمة — مسار فردي لأنها حالات قليلة ومتبعثرة) ─────────────────────
    if (deferred.isNotEmpty) {
      _logger.info(
        'Retrying ${deferred.length} deferred booking nights after all bookings synced',
        tag: 'SYNC',
      );

      for (final doc in deferred) {
        try {
          final data = Map<String, dynamic>.from(doc.data);
          data['localUuid'] ??= doc.$id;
          final upsertedId = await _adapterRegistry.nights.upsertFromJson(
            data,
            src: Source.appwrite,
          );
          if (upsertedId != -1) {
            // ✅ Wave 7 tighten: notify remote change from another device
            await RemoteChangeNotificationService.instance
                .onRemoteRecordApplied(
                  entity: 'booking_nights',
                  localUuid: (data['localUuid'] as String?) ?? '',
                  remoteDeviceId: (data['deviceId'] as String?) ?? '',
                  currentDeviceId: _currentDeviceId,
                  lastModified: _asIntNullable(data['lastModified']),
                );
            processed++;
          }
        } catch (e) {
          _logger.warning(
            'Failed to sync deferred booking night ${doc.$id} after retry: $e',
            tag: 'SYNC',
          );
          failed.add('${doc.$id}: $e');
        }
      }
    }

    // ✅ (2026-11-03) عقد «لا يتقدّم المؤشر فوق الفشل» (تعميم 724610cf)
    // لأعلى الكيانات حجماً: ليلة (أو صف fallback فاشل ضمن دفعة batch) يجب
    // ألا يتخطاها مؤشر booking_nights — ثغرة P0 سابقة هنا بالضبط.
    if (failed.isNotEmpty) {
      throw StateError(
        'booking_nights: ${failed.length} document(s) failed to apply — '
        'checkpoint must not advance past them; will retry next cycle. '
        'First: ${failed.take(3).join(' | ')}',
      );
    }

    await _refreshCompletedStaysForNights(uuids);

    return processed;
  }

  /// Pulled nights can arrive after their checked-out booking, so the booking
  /// is re-totalled from the nights now stored locally.
  Future<void> _refreshCompletedStaysForNights(List<String> nightUuids) async {
    final bookingIds = <int>{};
    const chunkSize = 500;
    try {
      for (var i = 0; i < nightUuids.length; i += chunkSize) {
        final chunk = nightUuids.sublist(
          i,
          (i + chunkSize).clamp(0, nightUuids.length),
        );
        final placeholders = List.filled(chunk.length, '?').join(',');
        final rows = await database
            .customSelect(
              'SELECT DISTINCT b.id AS id FROM booking_nights n '
              'JOIN bookings b ON b.id = n.booking_local_id '
              'WHERE n.local_uuid IN ($placeholders) '
              "AND b.actual_checkout IS NOT NULL AND b.actual_checkout <> '' "
              'AND b.deleted_at IS NULL',
              variables: [for (final u in chunk) drift.Variable<String>(u)],
              readsFrom: {database.bookingNights, database.bookings},
            )
            .get();
        bookingIds.addAll(rows.map((r) => r.read<int>('id')));
      }
    } catch (e) {
      _logger.warning(
        'تعذر تحديد الحجوزات المنتهية بعد سحب الليالي: $e',
        tag: 'SYNC',
      );
      return;
    }

    // ✅ لحظة حساب موحدة (توقيت الفندق) لكل الليالي المسحوبة.
    final calcMoment = HotelTimeEngine.calculationMoment();
    for (final bookingId in bookingIds) {
      try {
        await _bookingsRepository.derivedFields.refreshForBookingId(
          bookingId,
          now: calcMoment,
          enqueueOutbox: false,
        );
      } catch (e) {
        dwarn(() => 'refreshForBookingId($bookingId) after nights pull: $e');
      }
    }
  }

  /// حالة ليلة محلية موجودة — الأعمدة المطلوبة فقط لفحص الأحدثية والتعارض.
  Future<Map<String, BookingNight>> _bulkLoadNightsState(
    List<String> uuids,
  ) async {
    final result = <String, BookingNight>{};
    if (uuids.isEmpty) return result;
    const chunkSize = 500; // حد SQLITE_MAX_VARIABLE_NUMBER (~999).
    for (var i = 0; i < uuids.length; i += chunkSize) {
      final end = (i + chunkSize < uuids.length) ? i + chunkSize : uuids.length;
      final chunk = uuids.sublist(i, end);
      final rows = await (database.select(
        database.bookingNights,
      )..where((t) => t.localUuid.isIn(chunk))).get();
      for (final row in rows) {
        result[row.localUuid] = row;
      }
    }
    return result;
  }

  /// كتابة دفعات الليالي مجمّعة: `db.batch` ذرّي لكل 250 سجل، مع fallback
  /// فردي عند فشل دفعة (عزل الأخطاء — نفس نمط BaseRepository.batchUpsertFromJson).
  Future<int> _applyNightBatchEntries(
    List<_NightUpsertEntry> entries,
    List<String> failed,
  ) async {
    if (entries.isEmpty) return 0;
    var inserted = 0;
    const chunkSize = SyncConstants.bookingNightsApplyChunkSize;

    for (var i = 0; i < entries.length; i += chunkSize) {
      final end = (i + chunkSize < entries.length)
          ? i + chunkSize
          : entries.length;
      final chunk = entries.sublist(i, end);

      try {
        // ✅ insertOrReplace (نفس نمط BaseRepository.batchUpsertFromJson):
        // للسجل الموجود حوّلنا id للمعرف المحلي فوق → REPLACE يحدّث الصف
        // الصحيح؛ للجديد يُدرج — وتعارض unique(local_uuid) أو
        // unique(booking_local_id, hotel_day_key) يُحل بالاستبدال (نفس
        // دلالة "طبّق البعيد كاملاً" — الحذف الناعم القديم يُزال أيضاً).
        await database.batch((b) {
          for (final e in chunk) {
            b.insert(
              database.bookingNights,
              e.companion,
              mode: drift.InsertMode.insertOrReplace,
            );
          }
        });
        inserted += chunk.length;
      } catch (e, st) {
        _logger.debug(
          'Batch insert failed for booking_nights chunk $i-$end, '
          'falling back to per-row insert: $e',
          tag: 'SYNC',
        );
        developer.log(
          'Batch insert failed for booking_nights chunk $i-$end',
          error: e,
          stackTrace: st,
          name: 'AppwriteSyncManager._syncBookingNights',
        );
        // ✅ fallback: صف-بصف عبر upsertFromJson (أهداف conflict متعددة
        // لكل صف — نفس ضمانات المسار القديم).
        for (final e in chunk) {
          try {
            final data = Map<String, dynamic>.from(e.remoteData);
            await _adapterRegistry.nights.upsertFromJson(
              data,
              src: Source.appwrite,
            );
            inserted++;
          } catch (e2) {
            _logger.warning(
              'Per-row fallback failed for a booking night (uuid=${e.localUuid}): $e2',
              tag: 'SYNC',
            );
            // ✅ (2026-11-03) لا ابتلاع: صف الـ fallback الفاشل يُسجَّل كي
            // لا يتقدّم مؤشر المجموعة فوقه (نفس عقد bookings).
            failed.add('${e.localUuid}: $e2');
          }
        }
      }
    }
    return inserted;
  }

  Future<int> _syncCashTransactions(List<models.Document> documents) async {
    if (documents.isEmpty) return 0;
    var processed = 0;
    // ✅ (2026-11-03) درع فقدان صامت — انظر الرمي قبل return أدناه.
    final failed = <String>[];
    for (final doc in documents) {
      try {
        final data = Map<String, dynamic>.from(doc.data);
        data['localUuid'] ??= doc.$id;

        // ✅ تخطي التحديث إذا كانت البيانات البعيدة مطابقة للمحلية
        final localUuid = (data['localUuid'] as String?) ?? '';
        final existing =
            await (database.select(database.cashTransactions)
                  ..where((t) => t.localUuid.equals(localUuid))
                  ..limit(1))
                .getSingleOrNull();
        if (!(await _isRemoteDataNewer(
          data,
          existing?.lastModified,
          localDeletedAt: existing?.deletedAt,
          remoteUpdatedAtSec: _extractUpdatedAtSec(doc),
          localVectorClock: existing?.vectorClock,
          entityName: 'cash_transactions',
          localUuid: localUuid,
          // ✅ FIX: تمرير localData لتمكين SmartConflictResolver (3-way merge).
          localData: existing?.toJson(),
        )).shouldApplyRemote) {
          continue;
        }

        await _adapterRegistry.cashTransactions.upsertFromJson(
          data,
          src: Source.appwrite,
        );
        // ✅ Wave 7: notify remote change from another device
        await RemoteChangeNotificationService.instance.onRemoteRecordApplied(
          entity: 'cash_transactions',
          localUuid: (data['localUuid'] as String?) ?? '',
          remoteDeviceId: (data['deviceId'] as String?) ?? '',
          currentDeviceId: _currentDeviceId,
          lastModified: _asIntNullable(data['lastModified']),
        );
        processed++;
      } catch (e) {
        _logger.warning(
          'Failed to sync cash transaction ${doc.$id}: $e',
          tag: 'SYNC',
        );
        failed.add('${doc.$id}: $e');
      }
    }

    // ✅ (2026-11-03) عقد «لا يتقدّم المؤشر فوق الفشل» (تعميم 724610cf):
    // cash_transactions أب FK لـ payments (cashTransactionLocalId) — فشل
    // حركة نقد وتقدّم مؤشرها يفشل مدفوعاتها المرتبطة كل دورة (نفس منطق
    // inventory_items). حركة نقد مفقودة = كشف مالي غير متوازن.
    if (failed.isNotEmpty) {
      throw StateError(
        'cash_transactions: ${failed.length} document(s) failed to apply — '
        'checkpoint must not advance past them; will retry next cycle. '
        'First: ${failed.take(3).join(' | ')}',
      );
    }
    return processed;
  }

  Future<int> _syncSalaryCycles(List<models.Document> documents) async {
    if (documents.isEmpty) return 0;
    documents = _collapseDuplicateRemoteDocuments(
      documents,
      entity: 'salary_cycles',
    );
    if (documents.isEmpty) return 0;
    var processed = 0;
    final deferred = <Map<String, dynamic>>[];
    // ✅ (2026-11-03) درع فقدان صامت — اليتيم هنا بلا طابور دائم (بعكس
    // salary_withdrawals): يجب أن يُسجَّل فشلاً كي لا يتقدّم المؤشر فوقه.
    final failed = <String>[];
    // ✅ تقليل السبام: جمع السجلات اليتيمة لتسجيلها بتحذير واحد بعد الحلقة
    final orphans = <String>[];
    // ✅ (المرحلة 0 — P0.2) محلّل FK واحد لكل دفعة سحب.
    final employeeFkResolver = IdResolver(database);

    for (final doc in documents) {
      try {
        final data = Map<String, dynamic>.from(doc.data);
        data['localUuid'] ??= doc.$id;

        // ✅ تخطي التحديث إذا كانت البيانات البعيدة مطابقة للمحلية
        final localUuid = (data['localUuid'] as String?) ?? '';
        final existing =
            await (database.select(database.salaryCycles)
                  ..where((t) => t.localUuid.equals(localUuid))
                  ..limit(1))
                .getSingleOrNull();
        if (!(await _isRemoteDataNewer(
          data,
          existing?.lastModified,
          localDeletedAt: existing?.deletedAt,
          remoteUpdatedAtSec: _extractUpdatedAtSec(doc),
          localVectorClock: existing?.vectorClock,
          entityName: 'salary_cycles',
          localUuid: localUuid,
          // ✅ FIX: تمرير localData لتمكين SmartConflictResolver (3-way merge).
          localData: existing?.toJson(),
        )).shouldApplyRemote) {
          continue;
        }

        // ✅ حل FK الموظف: UUID → serverId (id جهاز المصدر).
        // ⚠️ (المرحلة 0 — P0.2 / R2) أُزيلت "الطريقة 2" (مطابقة employeeId
        // البعيد مع e.id المحلي) — نفس قرار salary_withdrawals أعلاه:
        // ربط خاطئ صامت عبر الأجهزة عند تصادم id محليين. إصلاح 1c83e916
        // أُلغي في دمج 07c26a65 وأُعيد عبر IdResolver (UUID → serverId).
        final remoteEmployeeId =
            _asIntSafe(data, 'employeeId') ?? _asIntSafe(data, 'employee_id');
        final employeeUuid =
            (data['employeeUuid'] as String?) ??
            (data['employee_uuid'] as String?) ??
            (data['employeeLocalUuid'] as String?) ??
            (data['employee_local_uuid'] as String?);

        final resolvedEmployeeId =
            employeeUuid != null || remoteEmployeeId != null
            ? await employeeFkResolver.resolveEmployee(
                uuid: employeeUuid,
                serverId: remoteEmployeeId,
                fromRemote: true,
              )
            : null;

        Employee? employee;
        if (resolvedEmployeeId != null) {
          employee =
              await (database.select(database.employees)
                    ..where((e) => e.id.equals(resolvedEmployeeId))
                    ..limit(1))
                  .getSingleOrNull();
        }

        if (employee == null) {
          // ✅ تقليل السبام: تجميع بدل تحذير لكل سجل
          orphans.add(
            '${doc.$id} (employeeId=$remoteEmployeeId, uuid=${employeeUuid ?? "null"})',
          );
          // ✅ (2026-11-04 — وثيقة §4.1/§5.2/§8.1) اليتيم يُحفظ دائماً في
          // pending_links (payload كامل قابل لإعادة التطبيق) — ثم يمكن
          // للمؤشر التقدم لأن الـ payload محفوظ محلياً بشكل دائم: «يُحفظ
          // في pending_links، ثم يمكن التقدم لأن payload محفوظ محلياً
          // بشكل دائم؛ لا يجوز التقدم إذا لم يتم حفظه». إعادة المحاولة
          // بعد وصول employees عبر _retryPendingFinancialLinks (§8.1).
          // كان الفشل الدائم (StateError) يجمّد checkpoint المجموعة كلها
          // في كل دورة — الآن البيانات محفوظة والمسار غير مسدود.
          await _pendingLinks.recordUnresolved(
            entity: 'salary_cycles',
            localUuid: localUuid,
            parentEntity: 'employees',
            parentUuid: employeeUuid,
            payload: data,
            reason: 'employee unresolved (employeeId=$remoteEmployeeId)',
          );
          continue;
        }

        // ✅ استبدال employeeId البعيد بالمعرف المحلي الصحيح
        data['employeeId'] = employee.id;
        // ✅ (استعادة 1c83e916) ختم employeeUuid القياسي للمحلّل داخل الـ adapter.
        data['employeeUuid'] = employee.localUuid;

        await _adapterRegistry.salaryCycles.upsertFromJson(
          data,
          src: Source.appwrite,
        );
        // ✅ Wave 7: notify remote change from another device
        await RemoteChangeNotificationService.instance.onRemoteRecordApplied(
          entity: 'salary_cycles',
          localUuid: (data['localUuid'] as String?) ?? '',
          remoteDeviceId: (data['deviceId'] as String?) ?? '',
          currentDeviceId: _currentDeviceId,
          lastModified: _asIntNullable(data['lastModified']),
        );
        processed++;
      } on SqliteException catch (e) {
        if (e.resultCode == 787) {
          final data = Map<String, dynamic>.from(doc.data);
          data['localUuid'] ??= doc.$id;
          deferred.add(data);
          _logger.warning(
            '⏳ تأجيل salary_cycle ${doc.$id}: FK constraint failed',
            tag: 'SYNC',
          );
        } else {
          _logger.warning(
            'Failed to sync salary cycle ${doc.$id}: $e',
            tag: 'SYNC',
          );
          failed.add('${doc.$id}: $e');
        }
      } catch (e) {
        _logger.warning(
          'Failed to sync salary cycle ${doc.$id}: $e',
          tag: 'SYNC',
        );
        failed.add('${doc.$id}: $e');
      }
    }

    // ✅ تقليل السبام: تحذير واحد ملخص لكل السجلات اليتيمة في هذه الدورة
    if (orphans.isNotEmpty) {
      final preview = orphans.take(5).join(', ');
      _logger.warning(
        '⏭️ تم تخطي ${orphans.length} سجل salary_cycles يتيم — الموظف غير موجود محلياً '
        '(uuid/id/serverId): $preview${orphans.length > 5 ? " ..." : ""}',
        tag: 'SYNC',
      );
    }

    // ✅ إعادة محاولة السجلات المؤجلة
    if (deferred.isNotEmpty) {
      _logger.info(
        '🔄 إعادة محاولة ${deferred.length} سجل salary_cycles مؤجل...',
        tag: 'SYNC',
      );
      for (final data in deferred) {
        try {
          final result = await _adapterRegistry.salaryCycles.upsertFromJson(
            data,
            src: Source.appwrite,
          );
          if (result == -1) {
            // ✅ (2026-11-04 — وثيقة §8.1) المسار B: الموظف الأب غير محلول
            // — يُحفظ في pending_links بدل فشل يجمّد المؤشر؛ يُعاد تطبيقه
            // عند وصول الموظف. لا حذف ولا إسقاط من أي طابور (§1.3-1).
            await _pendingLinks.recordUnresolved(
              entity: 'salary_cycles',
              localUuid: (data['localUuid'] as String?) ?? '',
              parentEntity: 'employees',
              parentUuid:
                  (data['employeeUuid'] as String?) ??
                  (data['employee_uuid'] as String?),
              payload: data,
              reason: 'employee unresolved (adapter skip)',
            );
            continue;
          }
          // ✅ Wave 7: notify remote change from another device
          await RemoteChangeNotificationService.instance.onRemoteRecordApplied(
            entity: 'salary_cycles',
            localUuid: (data['localUuid'] as String?) ?? '',
            remoteDeviceId: (data['deviceId'] as String?) ?? '',
            currentDeviceId: _currentDeviceId,
            lastModified: _asIntNullable(data['lastModified']),
          );
          processed++;
        } catch (e) {
          _logger.warning(
            '⏭️ فشل نهائي لـ salary_cycle (يتيم): $e',
            tag: 'SYNC',
          );
          failed.add('${data['localUuid']}: $e');
        }
      }
    }

    // ✅ (2026-11-03) عقد «لا يتقدّم المؤشر فوق الفشل» (تعميم 724610cf):
    // دورة راتب يتيمة/فاشلة تُعاد محاولتها عند وصول الموظف في دورة تالية.
    if (failed.isNotEmpty) {
      throw StateError(
        'salary_cycles: ${failed.length} document(s) failed to apply — '
        'checkpoint must not advance past them; will retry next cycle. '
        'First: ${failed.take(3).join(' | ')}',
      );
    }

    return processed;
  }

  Future<int> _syncSalaryPayments(List<models.Document> documents) async {
    if (documents.isEmpty) return 0;
    documents = _collapseDuplicateRemoteDocuments(
      documents,
      entity: 'salary_payments',
    );
    if (documents.isEmpty) return 0;
    var processed = 0;
    final deferred = <Map<String, dynamic>>[];
    // ✅ (2026-11-03) درع فقدان صامت — انظر الرمي قبل return أدناه.
    final failed = <String>[];

    for (final doc in documents) {
      try {
        final data = Map<String, dynamic>.from(doc.data);
        data['localUuid'] ??= doc.$id;

        // ✅ تخطي التحديث إذا كانت البيانات البعيدة مطابقة للمحلية
        final localUuid = (data['localUuid'] as String?) ?? '';
        final existing =
            await (database.select(database.salaryPayments)
                  ..where((t) => t.localUuid.equals(localUuid))
                  ..limit(1))
                .getSingleOrNull();
        if (!(await _isRemoteDataNewer(
          data,
          existing?.lastModified,
          localDeletedAt: existing?.deletedAt,
          remoteUpdatedAtSec: _extractUpdatedAtSec(doc),
          localVectorClock: existing?.vectorClock,
          entityName: 'salary_payments',
          localUuid: localUuid,
          // ✅ FIX: تمرير localData لتمكين SmartConflictResolver (3-way merge).
          localData: existing?.toJson(),
        )).shouldApplyRemote) {
          continue;
        }

        // ✅ إصلاح: ترك المحول يحل FK لدورة الراتب عبر UUID → localId → serverId
        // الفحص المسبق السابق كان يبحث فقط بـ c.id.equals(remoteCycleId) ويتخطى
        // السجلات الصالحة التي يمكن للمحول حلها عبر UUID أو serverId
        // المحول (SalaryPaymentsAdapter.resolveRefs) يعالج 3 مستويات من البحث
        // وإذا فشل يستخدم d.Value.absent() مما يسبب NOT NULL constraint
        // الذي يتم التقاطه في on SqliteException أدناه ويُؤجل السجل

        final result = await _adapterRegistry.salaryPayments.upsertFromJson(
          data,
          src: Source.appwrite,
        );
        if (result == -1) {
          // ✅ (2026-11-04 — وثيقة §8.1) المسار B: دورة الأب غير محلولة —
          // تُحفظ الدفعة في pending_links (دائماً وإعادة المحاولة عند وصول
          // الدورة) بدل تأجيل يُعاد ثم يفشل نهائياً في نهاية الدفعة.
          _logger.debug(
            'Deferring salary payment ${doc.$id}: unresolved cycle parent (adapter skip)',
            tag: 'SYNC',
          );
          await _pendingLinks.recordUnresolved(
            entity: 'salary_payments',
            localUuid: localUuid,
            parentEntity: 'salary_cycles',
            parentUuid:
                (data['cycleUuid'] as String?) ??
                (data['cycle_uuid'] as String?),
            payload: data,
            reason: 'cycle parent unresolved (adapter skip)',
          );
          continue;
        }
        // ✅ Wave 7: notify remote change from another device
        await RemoteChangeNotificationService.instance.onRemoteRecordApplied(
          entity: 'salary_payments',
          localUuid: (data['localUuid'] as String?) ?? '',
          remoteDeviceId: (data['deviceId'] as String?) ?? '',
          currentDeviceId: _currentDeviceId,
          lastModified: _asIntNullable(data['lastModified']),
        );
        processed++;
      } on SqliteException catch (e) {
        if (e.resultCode == 787) {
          final data = Map<String, dynamic>.from(doc.data);
          data['localUuid'] ??= doc.$id;
          deferred.add(data);
          _logger.warning(
            '⏳ تأجيل salary_payment ${doc.$id}: FK constraint failed',
            tag: 'SYNC',
          );
        } else {
          _logger.warning(
            'Failed to sync salary payment ${doc.$id}: $e',
            tag: 'SYNC',
          );
          failed.add('${doc.$id}: $e');
        }
      } catch (e) {
        _logger.warning(
          'Failed to sync salary payment ${doc.$id}: $e',
          tag: 'SYNC',
        );
        failed.add('${doc.$id}: $e');
      }
    }

    // ✅ إعادة محاولة السجلات المؤجلة
    if (deferred.isNotEmpty) {
      _logger.info(
        '🔄 إعادة محاولة ${deferred.length} سجل salary_payments مؤجل...',
        tag: 'SYNC',
      );
      for (final data in deferred) {
        try {
          final result = await _adapterRegistry.salaryPayments.upsertFromJson(
            data,
            src: Source.appwrite,
          );
          if (result == -1) {
            // ✅ (وثيقة §8.1) الموظف/الدورة الأب غير محلولين — يُحفظ في
            // pending_links ويُعاد عند وصولهما؛ لا فشل يجمّد المؤشر.
            await _pendingLinks.recordUnresolved(
              entity: 'salary_payments',
              localUuid: (data['localUuid'] as String?) ?? '',
              parentEntity: 'salary_cycles',
              parentUuid:
                  (data['cycleUuid'] as String?) ??
                  (data['cycle_uuid'] as String?),
              payload: data,
              reason: 'cycle parent unresolved (deferred retry)',
            );
            continue;
          }
          // ✅ Wave 7: notify remote change from another device
          await RemoteChangeNotificationService.instance.onRemoteRecordApplied(
            entity: 'salary_payments',
            localUuid: (data['localUuid'] as String?) ?? '',
            remoteDeviceId: (data['deviceId'] as String?) ?? '',
            currentDeviceId: _currentDeviceId,
            lastModified: _asIntNullable(data['lastModified']),
          );
          processed++;
        } catch (e) {
          _logger.warning(
            '⏭️ فشل نهائي لـ salary_payment (يتيم): $e',
            tag: 'SYNC',
          );
          failed.add('${data['localUuid']}: $e');
        }
      }
    }

    // ✅ (2026-11-03) عقد «لا يتقدّم المؤشر فوق الفشل» (تعميم 724610cf).
    if (failed.isNotEmpty) {
      throw StateError(
        'salary_payments: ${failed.length} document(s) failed to apply — '
        'checkpoint must not advance past them; will retry next cycle. '
        'First: ${failed.take(3).join(' | ')}',
      );
    }

    return processed;
  }

  Future<int> _syncBookingPriceAdjustments(
    List<models.Document> documents,
  ) async {
    if (documents.isEmpty) return 0;
    var processed = 0;
    final deferred = <models.Document>[];
    // ✅ (2026-11-03) درع فقدان صامت — انظر الرمي قبل return أدناه.
    final failed = <String>[];

    // ✅ لحظة حساب موحدة (توقيت الفندق) لكل عمليات إعادة الحساب بعد
    // سحب التعديلات — المرحلتان الأولى والثانية على نفس اللحظة.
    final calcMoment = HotelTimeEngine.calculationMoment();

    // المرحلة الأولى: معالجة تعديلات الأسعار
    for (final doc in documents) {
      try {
        final data = Map<String, dynamic>.from(doc.data);
        data['localUuid'] ??= doc.$id;
        // إزالة id عند السحب من Appwrite لتجنب تعارض autoIncrement
        data.remove('id');

        // ✅ تخطي التحديث إذا كانت البيانات البعيدة مطابقة للمحلية
        final localUuid = (data['localUuid'] as String?) ?? '';
        final existing =
            await (database.select(database.bookingPriceAdjustments)
                  ..where((t) => t.localUuid.equals(localUuid))
                  ..limit(1))
                .getSingleOrNull();
        if (!(await _isRemoteDataNewer(
          data,
          existing?.lastModified,
          localDeletedAt: existing?.deletedAt,
          remoteUpdatedAtSec: _extractUpdatedAtSec(doc),
          localVectorClock: existing?.vectorClock,
          entityName: 'booking_price_adjustments',
          localUuid: localUuid,
          // ✅ FIX: تمرير localData لتمكين SmartConflictResolver (3-way merge).
          localData: existing?.toJson(),
        )).shouldApplyRemote) {
          continue;
        }

        final result = await _adapterRegistry.bookingPriceAdjustments
            .upsertFromJson(data, src: Source.appwrite);
        if (result == -1) {
          // ✅ (2026-11-03) BaseRepository.shouldSkip: الحجز الأب غير محلول —
          // تأجيل لا نجاحاً؛ كان -1 يُبتلع فيتقدّم المؤشر فوق التعديل نهائياً.
          _logger.debug(
            'Deferring booking price adjustment ${doc.$id}: unresolved booking parent (adapter skip)',
            tag: 'SYNC',
          );
          deferred.add(doc);
          continue;
        }

        // Refresh calculations for the affected booking
        if (result > 0) {
          final adj = await (database.select(
            database.bookingPriceAdjustments,
          )..where((t) => t.id.equals(result))).getSingleOrNull();

          if (adj != null && adj.bookingLocalId != null) {
            await _bookingsRepository.derivedFields.refreshForBookingId(
              adj.bookingLocalId!,
              now: calcMoment,
              enqueueOutbox: false,
            );
          }
        }

        // ✅ Wave 7 tighten: notify remote change from another device
        await RemoteChangeNotificationService.instance.onRemoteRecordApplied(
          entity: 'booking_price_adjustments',
          localUuid: (data['localUuid'] as String?) ?? '',
          remoteDeviceId: (data['deviceId'] as String?) ?? '',
          currentDeviceId: _currentDeviceId,
          lastModified: _asIntNullable(data['lastModified']),
        );
        processed++;
      } catch (e) {
        // ✅ تأجيل تعديل السعر فقط إذا كان الخطأ FOREIGN KEY أو NOT NULL constraint
        // لا نشمل 'constraint failed' عام لأنه يطابق UNIQUE أيضاً
        final errStr = e.toString();
        if (errStr.contains('FOREIGN KEY constraint failed') ||
            errStr.contains('NOT NULL constraint failed')) {
          _logger.debug(
            'Deferring booking price adjustment ${doc.$id}: FK/NOT NULL constraint (missing booking)',
            tag: 'SYNC',
          );
          deferred.add(doc);
        } else {
          _logger.warning(
            'Failed to sync booking price adjustment ${doc.$id}: $e',
            tag: 'SYNC',
          );
          failed.add('${doc.$id}: $e');
        }
      }
    }

    // المرحلة الثانية: إعادة محاولة التعديلات المؤجلة
    if (deferred.isNotEmpty) {
      _logger.info(
        'Retrying ${deferred.length} deferred booking price adjustments after all bookings synced',
        tag: 'SYNC',
      );

      for (final doc in deferred) {
        try {
          final data = Map<String, dynamic>.from(doc.data);
          data['localUuid'] ??= doc.$id;
          data.remove('id');

          final result = await _adapterRegistry.bookingPriceAdjustments
              .upsertFromJson(data, src: Source.appwrite);
          if (result == -1) {
            failed.add('${doc.$id}: unresolved booking parent (adapter skip)');
            continue;
          }

          if (result > 0) {
            final adj = await (database.select(
              database.bookingPriceAdjustments,
            )..where((t) => t.id.equals(result))).getSingleOrNull();

            if (adj != null && adj.bookingLocalId != null) {
              await _bookingsRepository.derivedFields.refreshForBookingId(
                adj.bookingLocalId!,
                now: calcMoment,
                enqueueOutbox: false,
              );
            }
          }

          // ✅ Wave 7 tighten: notify remote change from another device
          await RemoteChangeNotificationService.instance.onRemoteRecordApplied(
            entity: 'booking_price_adjustments',
            localUuid: (data['localUuid'] as String?) ?? '',
            remoteDeviceId: (data['deviceId'] as String?) ?? '',
            currentDeviceId: _currentDeviceId,
            lastModified: _asIntNullable(data['lastModified']),
          );
          processed++;
        } catch (e) {
          _logger.warning(
            'Failed to sync deferred booking price adjustment ${doc.$id} after retry: $e',
            tag: 'SYNC',
          );
          failed.add('${doc.$id}: $e');
        }
      }
    }

    // ✅ (2026-11-03) عقد «لا يتقدّم المؤشر فوق الفشل» (تعميم 724610cf).
    if (failed.isNotEmpty) {
      throw StateError(
        'booking_price_adjustments: ${failed.length} document(s) failed to apply — '
        'checkpoint must not advance past them; will retry next cycle. '
        'First: ${failed.take(3).join(' | ')}',
      );
    }

    return processed;
  }

  // ─── PriceAdjustments ──────────────────────────────────────────────────

  Future<int> _syncPriceAdjustments(List<models.Document> documents) async {
    if (documents.isEmpty) return 0;
    var processed = 0;
    // ✅ (2026-11-03) درع فقدان صامت — انظر الرمي قبل return أدناه.
    final failed = <String>[];
    // ✅ P1-13 إصلاح: تم نقل إنشاء الخدمة خارج الحلقة
    final derivedFieldsService = BookingDerivedFieldsService(database);
    for (final doc in documents) {
      try {
        final data = Map<String, dynamic>.from(doc.data);
        data['localUuid'] ??= doc.$id;

        // ✅ تخطي التحديث إذا كانت البيانات البعيدة مطابقة للمحلية
        final localUuid = (data['localUuid'] as String?) ?? '';
        final existing =
            await (database.select(database.priceAdjustments)
                  ..where((t) => t.localUuid.equals(localUuid))
                  ..limit(1))
                .getSingleOrNull();
        if (!(await _isRemoteDataNewer(
          data,
          existing?.lastModified,
          localDeletedAt: existing?.deletedAt,
          remoteUpdatedAtSec: _extractUpdatedAtSec(doc),
          localVectorClock: existing?.vectorClock,
          entityName: 'price_adjustments',
          localUuid: localUuid,
          // ✅ FIX: تمرير localData لتمكين SmartConflictResolver (3-way merge).
          localData: existing?.toJson(),
        )).shouldApplyRemote) {
          continue;
        }

        await _adapterRegistry.priceAdjustments.upsertFromJson(
          data,
          src: Source.appwrite,
        );

        // ✅ إعادة حساب الحجوزات المتأثرة بعد سحب تغيير سعر الغرفة
        final targetType = data['targetType'] as String? ?? '';
        final targetUuid = data['targetUuid'] as String? ?? '';
        if (targetType == 'room' && targetUuid.isNotEmpty) {
          try {
            // تحديث سعر الغرفة المحلي
            final room =
                await (database.select(database.rooms)
                      ..where((r) => r.localUuid.equals(targetUuid))
                      ..limit(1))
                    .getSingleOrNull();
            if (room != null) {
              final newValue = data['newValue'];
              if (newValue != null) {
                await (database.update(
                  database.rooms,
                )..where((r) => r.localUuid.equals(targetUuid))).write(
                  RoomsCompanion(
                    price: drift.Value((newValue as num).toDouble()),
                    updatedAt: drift.Value(Time.nowEpoch()),
                    lastModified: drift.Value(Time.nowEpoch()),
                  ),
                );
              }
              // إعادة حساب الحجوزات النشطة للغرفة
              // ✅ لحظة حساب موحدة (توقيت الفندق) لكل الحجوزات المتأثرة.
              final calcMoment = HotelTimeEngine.calculationMoment();
              final activeBookings =
                  await (database.select(database.bookings)
                        ..where((b) => b.roomNumber.equals(room.roomNumber))
                        ..where((b) => b.deletedAt.isNull())
                        ..where((b) => b.actualCheckout.isNull()))
                      .get();
              for (final booking in activeBookings) {
                await derivedFieldsService.refreshForBookingId(
                  booking.id,
                  now: calcMoment,
                  forceRebuild: true,
                  enqueueOutbox: false,
                );
              }
            }
          } catch (e) {
            _logger.warning(
              'فشل إعادة حساب الحجوزات بعد سحب price_adjustment $localUuid: $e',
              tag: 'SYNC',
            );
          }
        }

        // ✅ Wave 7 tighten: notify remote change from another device
        await RemoteChangeNotificationService.instance.onRemoteRecordApplied(
          entity: 'price_adjustments',
          localUuid: (data['localUuid'] as String?) ?? '',
          remoteDeviceId: (data['deviceId'] as String?) ?? '',
          currentDeviceId: _currentDeviceId,
          lastModified: _asIntNullable(data['lastModified']),
        );
        processed++;
      } catch (e) {
        _logger.warning(
          'Failed to sync price adjustment ${doc.$id}: $e',
          tag: 'SYNC',
        );
        failed.add('${doc.$id}: $e');
      }
    }

    // ✅ (2026-11-03) عقد «لا يتقدّم المؤشر فوق الفشل» (تعميم 724610cf):
    // تعديل سعر مفقود صامتاً يعني بقاء تسعير قديم على هذا الجهاز —
    // اختلال تسعير بين الأجهزة بلا أي إنذار.
    if (failed.isNotEmpty) {
      throw StateError(
        'price_adjustments: ${failed.length} document(s) failed to apply — '
        'checkpoint must not advance past them; will retry next cycle. '
        'First: ${failed.take(3).join(' | ')}',
      );
    }
    return processed;
  }

  // ─── AuditLogs ────────────────────────────────────────────────────────

  Future<int> _syncAuditLogs(List<models.Document> documents) async {
    if (documents.isEmpty) return 0;
    var processed = 0;
    // ✅ (2026-11-03) درع فقدان صامت — انظر الرمي قبل return أدناه.
    final failed = <String>[];
    for (final doc in documents) {
      try {
        final data = Map<String, dynamic>.from(doc.data);
        data['localUuid'] ??= doc.$id;

        // ✅ تخطي التحديث إذا كانت البيانات البعيدة مطابقة للمحلية
        // AuditLog لا يحتوي على lastModified — نستخدم timestamp للمقارنة
        final localUuid = (data['localUuid'] as String?) ?? '';
        final existing =
            await (database.select(database.auditLogs)
                  ..where((t) => t.localUuid.equals(localUuid))
                  ..limit(1))
                .getSingleOrNull();
        if (!(await _isRemoteDataNewer(
          data,
          existing?.timestamp,
          remoteUpdatedAtSec: _extractUpdatedAtSec(doc),
          localVectorClock: null,
          entityName: 'audit_logs',
          localUuid: localUuid,
          // ✅ FIX: تمرير localData لتمكين SmartConflictResolver (3-way merge).
          localData: existing?.toJson(),
        )).shouldApplyRemote) {
          continue;
        }

        await _adapterRegistry.auditLogs.upsertFromJson(
          data,
          src: Source.appwrite,
        );
        // ✅ Wave 7: notify remote change from another device
        await RemoteChangeNotificationService.instance.onRemoteRecordApplied(
          entity: 'audit_logs',
          localUuid: (data['localUuid'] as String?) ?? '',
          remoteDeviceId: (data['deviceId'] as String?) ?? '',
          currentDeviceId: _currentDeviceId,
          lastModified: _asIntNullable(data['lastModified']),
        );
        processed++;
      } catch (e) {
        _logger.warning('Failed to sync audit log ${doc.$id}: $e', tag: 'SYNC');
        failed.add('${doc.$id}: $e');
      }
    }

    // ✅ (2026-11-03) عقد «لا يتقدّم المؤشر فوق الفشل» (تعميم 724610cf):
    // سجل التدقيق المالي — فقدانه الصامت يُفسد سلسلة المساءلة على هذا
    // الجهاز (تقرير التدقيق يظهر ناقصاً بلا أي إنذار).
    if (failed.isNotEmpty) {
      throw StateError(
        'audit_logs: ${failed.length} document(s) failed to apply — '
        'checkpoint must not advance past them; will retry next cycle. '
        'First: ${failed.take(3).join(' | ')}',
      );
    }
    return processed;
  }

  // ─── PaymentVoids ─────────────────────────────────────────────────────

  /// رفع كل الإعدادات المحلية من SharedPreferences → Appwrite
  /// ✅ الخيار 2: مفاتيح app_settings النصّية (WhatsApp/Telegram) مُجمَّعة في
  /// `config_json` — الثابت المشترك معرّف في `AppwriteSyncUtils.appSettingsConfigKeys`
  /// (DRY: مصدر وحيد يستخدمه Primary و Secondary معاً).
  /// 🔒 لا يُضاف 'api_key' (ثغرة أمنية) ولا 'appwrite_log_level' (إعداد محلي).

  Future<bool> _pushAppSettingsToCloud() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final deviceId = await _getDeviceIdForPrefs();
      final now = Time.nowEpoch();

      // ⚠️ حقول app_settings الفعلية في Appwrite Cloud (25 حقل فقط — الحد الأقصى)
      // تم تدقيق كل حقل مقابل المخطط الفعلي في 2026-06-14
      // ❌ لا ترسل حقولاً غير موجودة — يسبب "Unknown attribute" خطأ 400
      // ✅ P0-7 إصلاح: تشفير الحقول الحساسة قبل الإرسال للسحابة
      final data = <String, dynamic>{
        'value': '',
        // ── فندق ──
        'hotel_name': prefs.getString('hotel_name') ?? 'فندق مارينا بلازا',
        'hotel_cutoff_hour': prefs.getInt('hotel_cutoff_hour') ?? 14,
        // ── مظهر ──
        'dark_mode': prefs.getBool('dark_mode') ?? false,
        // ── WhatsApp ──
        'wa_api_type': prefs.getString('wa_api_type') ?? 'greenapi',
        'wa_api_base_url': prefs.getString('wa_api_base_url') ?? '',
        'wa_api_instance_id': prefs.getString('wa_api_instance_id') ?? '',
        // الأسرار لا تُزامَن: قيمة فارغة تمسح النسخة السحابية الإرثية
        // (كانت مشفّرة بسر ثابت مدمج أو صريحة). السر في DeviceSecrets.
        'wa_api_token': '',
        'wa_custom_url_template':
            prefs.getString('wa_custom_url_template') ?? '',
        'wa_sendzen_api_key': '',
        'wa_sendzen_from_number':
            prefs.getString('wa_sendzen_from_number') ?? '',
        // ── Telegram ──
        'telegram_enabled': prefs.getBool('telegram_enabled') ?? false,
        'telegram_bot_token': '',
        'telegram_chat_id': prefs.getString('telegram_chat_id') ?? '',
        'telegram_notifications_enabled':
            prefs.getBool('telegram_notifications_enabled') ?? false,
        'telegram_daily_report_enabled':
            prefs.getBool('telegram_daily_report_enabled') ?? false,
        'telegram_daily_report_time':
            prefs.getString('telegram_daily_report_time') ?? '',
        // ── مزامنة ──
        'appwrite_sync_interval': prefs.getInt('appwrite_sync_interval') ?? 15,
        // ✅ إصلاح (2026-07-04): الحقول المطلوبة إجبارياً في مخطط app_settings
        // على Appwrite Cloud. بدونها، createDocument يفشل بـ:
        //   document_invalid_structure: Missing required attribute "createdAt" (400)
        // والـ updateDocument يفشل بـ 404 (المستند لم يُنشأ بعد).
        // هذه الحقول الخمسة مطلوبة (required=true، default=None) حسب المخطط
        // الفعلي المُتحقَّق منه عبر GET /collections/app_settings/attributes.
        'createdAt': now,
        'updatedAt': now,
        'lastModified': now,
        'lastModifiedEpoch': now,
        'syncTimestamp': now,
      };

      // ✅ الخيار 2: تجميع مفاتيح WhatsApp/Telegram النصّية الحسّاسة في حقل
      // JSON واحد (config_json) بدل أعمدة منفصلة — لتفادي تجاوز حدّ حجم الصف
      // في Appwrite (app_settings كان يفشل بـ "Missing/Unknown attribute").
      // نُزيل المفاتيح الفردية من الحمولة ونضعها داخل config_json.
      final configMap = <String, dynamic>{};
      for (final k in AppwriteSyncUtils.appSettingsConfigKeys) {
        if (data.containsKey(k)) {
          configMap[k] = data.remove(k);
        }
      }
      data['config_json'] = jsonEncode(configMap);

      const docId = 'whatsapp_settings';
      const collectionId = 'app_settings';

      // ✅ إصلاح (PR #451 r3521832521): إزالة اقتطاع النصوص المشفّرة.
      //
      // كان الكود السابق يقتطع كل string إلى 28 حرفاً لتجنّب RangeError
      // من Appwrite. هذا يُفسد القيم المشفّرة (telegram_bot_token,
      // wa_api_token) — ciphertext لا يمكن فكّ تشفيره
      // بعد الاقتطاع، فتفقد الإعدادات قيمتها على الأجهزة الأخرى.
      //
      // السبب الجذري للمشكلة كان مختلفاً: مخطط app_settings الفعلي على
      // Appwrite Cloud uses generic key-value fields (settingKey,
      // settingValue, settingType, category, ...) وليس الحقول المُسماة
      // (telegram_bot_token, ...). لذا فالـ code يُرسل
      // حقولاً غير موجودة، وAppwrite يرفضها بـ "Unknown attribute".
      //
      // الحل الصحيح هو إعادة تصميم الـ push ليستخدم الـ schema الجديد
      // (settingKey/settingValue) أو إضافة الحقول المطلوبة على Appwrite
      // Cloud بحجم كافٍ (255+ حرفاً للقيم المشفّرة). حتى يحدث ذلك،
      // نُزيل الاقتطاع ونعتمد على الـ try-catch الموجود لاحقاً لإخفاق
      // صامت (app_settings غير حرجة — لا تمنع المزامنة).
      //
      // نُطبّق sanitizePayload فقط (يزيل الحقول غير المعروفة صامتاً).
      final filteredData = _filterPayload('app_settings', data);

      // محاولة تحديث، إذا لم يكن موجوداً ننشئه
      // ✅ إصلاح: كتم 404 المتوقع في updateDocument. المستند 'whatsapp_settings'
      // قد لا يكون موجوداً بعد (أول رفع) — 404 متوقع تماماً ويُلتقط في
      // catch لينتقل إلى createDocument. تسجيله كـ ERROR يُسبب ضجيجاً.
      try {
        await appwriteService.updateRow(
          collectionId: collectionId,
          documentId: docId,
          data: filteredData,
        );
      } catch (e) {
        // 404 متوقع للمستند الجديد — ننتقل إلى create.
        // أي خطأ آخر نُسجّله تحذيرًا (app_settings غير حرجة).
        if (e is AppwriteException &&
            (e.code == 404 || (e.type ?? '').contains('document_not_found'))) {
          // متوقع — لا نسجّله.
        } else {
          _logger.warning(
            'app_settings update failed (non-critical): $e',
            tag: 'SYNC',
          );
        }
        try {
          await appwriteService.createRow(
            collectionId: collectionId,
            documentId: docId,
            data: filteredData,
          );
        } catch (e2) {
          // ✅ app_settings غير حرجة — لا تمنع المزامنة
          _logger.warning(
            'app_settings push failed (non-critical): $e2',
            tag: 'SYNC',
          );
        }
      }

      return true;
    } catch (e) {
      _logger.warning('Failed to push app_settings: $e', tag: 'SYNC');
      return false;
    }
  }

  Future<String> _getDeviceIdForPrefs() async {
    return await AppwriteDeviceIdentity.resolve() ?? 'default';
  }

  /// مزامنة إعدادات المراسلة (واتساب + تلجرام) من Appwrite → SharedPreferences
  Future<int> _syncAppSettings(List<models.Document> documents) async {
    if (documents.isEmpty) return 0;
    var processed = 0;
    final prefs = await SharedPreferences.getInstance();

    for (final doc in documents) {
      try {
        final data = Map<String, dynamic>.from(doc.data);

        // ✅ الخيار 2: فكّ config_json المُجمّع ودمج مفاتيحه في data قبل
        // منطق الحقول أدناه. config_json هو المصدر الجديد للحقيقة، لذا قيمه
        // تُسبق (overwrite) أي أعمدة قديمة منفصلة قد تكون موجودة في المستند.
        // التوافق الخلفي: إن لم يوجد config_json (مستند من عميل قديم)، يبقى
        // data بأعمدته الأصلية دون تعديل — لأن الـ if block لا يُنفَّذ.
        final rawConfig = data['config_json'];
        if (rawConfig is String && rawConfig.isNotEmpty) {
          try {
            final decoded = await JsonIsolate.decodeAsMap(rawConfig);
            decoded.forEach((k, v) {
              data[k.toString()] = v;
            });
          } catch (e) {
            _logger.warning(
              'app_settings: تعذّر فكّ config_json: $e',
              tag: 'SYNC',
            );
          }
        }

        // ── WhatsApp fields ──
        const waStringFields = {
          'wa_api_type': 'wa_api_type',
          'wa_api_base_url': 'wa_api_base_url',
          'wa_api_instance_id': 'wa_api_instance_id',
          'wa_custom_url_template': 'wa_custom_url_template',
        };
        // سر إرثي في المستند: يُرحَّل مرة واحدة للتخزين الآمن إن لم
        // يوجد سر محلي، ولا يُكتب في SharedPreferences أبداً.
        await DeviceSecrets.importLegacyIfAbsent(
          DeviceSecrets.waApiToken,
          data['wa_api_token']?.toString() ?? '',
        );
        await DeviceSecrets.importLegacyIfAbsent(
          DeviceSecrets.waSendzenApiKey,
          data['wa_sendzen_api_key']?.toString() ?? '',
        );

        for (final entry in waStringFields.entries) {
          final value = data[entry.key];
          if (value != null && value.toString().isNotEmpty) {
            await prefs.setString(entry.value, value.toString());
          }
        }

        // ── Telegram fields ──
        const tgStringFields = {
          'telegram_chat_id': 'telegram_chat_id',
          'telegram_daily_report_time': 'telegram_daily_report_time',
        };
        await DeviceSecrets.importLegacyIfAbsent(
          DeviceSecrets.telegramBotToken,
          data['telegram_bot_token']?.toString() ?? '',
        );

        for (final entry in tgStringFields.entries) {
          final value = data[entry.key];
          if (value != null && value.toString().isNotEmpty) {
            await prefs.setString(entry.value, value.toString());
          }
        }

        const tgBoolFields = {
          'telegram_enabled': 'telegram_enabled',
          'telegram_notifications_enabled': 'telegram_notifications_enabled',
          'telegram_daily_report_enabled': 'telegram_daily_report_enabled',
        };

        for (final entry in tgBoolFields.entries) {
          final value = data[entry.key];
          if (value != null) {
            await prefs.setBool(entry.value, value as bool);
          }
        }

        processed++;
        _logger.debug('AppSettings synced: ${doc.$id}', tag: 'SYNC');
      } catch (e) {
        _logger.warning(
          'Failed to sync app_settings ${doc.$id}: $e',
          tag: 'SYNC',
        );
      }
    }
    return processed;
  }

  Future<Set<int>> _applyVoidToLocalPayment(
    Map<String, dynamic> voidData,
  ) async {
    final affectedBookings = <int>{};
    final rawOrig =
        (voidData['originalPaymentUuid'] as String?) ??
        (voidData['original_payment_uuid'] as String?) ??
        '';
    final trimmed = rawOrig.trim();
    if (trimmed.isEmpty) return affectedBookings;

    final normalized = IdResolver.normalizeUuid(trimmed);
    final compact = IdResolver.stripDashes(trimmed);
    final variants = <String>{
      trimmed,
      if (normalized.isNotEmpty) normalized,
      if (compact.isNotEmpty) compact,
    }.toList(growable: false);

    final matchingPayments = await (database.select(
      database.payments,
    )..where((p) => p.localUuid.isIn(variants))).get();
    if (matchingPayments.isEmpty) return affectedBookings;

    final voidedAtVal =
        _asIntNullable(voidData['voidedAt']) ??
        _asIntNullable(voidData['voided_at']) ??
        Time.nowEpoch();
    final voidedByVal =
        (voidData['voidedBy'] as String?) ?? (voidData['voided_by'] as String?);
    final voidReasonVal =
        (voidData['voidReason'] as String?) ??
        (voidData['void_reason'] as String?);

    for (final p in matchingPayments) {
      if (!p.isVoided || !p.isImmutable) {
        await (database.update(
          database.payments,
        )..where((t) => t.id.equals(p.id))).write(
          PaymentsCompanion(
            isVoided: const drift.Value(true),
            voidedAt: drift.Value(voidedAtVal),
            voidedBy: voidedByVal != null
                ? drift.Value(voidedByVal)
                : const drift.Value.absent(),
            voidReason: voidReasonVal != null
                ? drift.Value(voidReasonVal)
                : const drift.Value.absent(),
            isImmutable: const drift.Value(true),
          ),
        );
      }
      if (p.bookingLocalId != null) {
        affectedBookings.add(p.bookingLocalId!);
      }
    }
    return affectedBookings;
  }

  Future<void> _reconcilePaymentWithLocalVoids(String paymentUuid) async {
    final trimmed = paymentUuid.trim();
    if (trimmed.isEmpty) return;
    final normalized = IdResolver.normalizeUuid(trimmed);
    final compact = IdResolver.stripDashes(trimmed);
    final variants = <String>{
      trimmed,
      if (normalized.isNotEmpty) normalized,
      if (compact.isNotEmpty) compact,
    }.toList(growable: false);

    final voidRecord =
        await (database.select(database.paymentVoids)
              ..where((v) => v.deletedAt.isNull())
              ..where((v) => v.originalPaymentUuid.isIn(variants))
              ..limit(1))
            .getSingleOrNull();
    if (voidRecord == null) return;

    await (database.update(
      database.payments,
    )..where((p) => p.localUuid.isIn(variants))).write(
      PaymentsCompanion(
        isVoided: const drift.Value(true),
        voidedAt: drift.Value(voidRecord.voidedAt),
        voidedBy: drift.Value(voidRecord.voidedBy),
        voidReason: drift.Value(voidRecord.voidReason),
        isImmutable: const drift.Value(true),
      ),
    );
  }

  Future<int> _syncPaymentVoids(List<models.Document> documents) async {
    if (documents.isEmpty) return 0;
    var processed = 0;
    // ✅ (2026-11-03) درع فقدان صامت — انظر الرمي قبل return أدناه.
    final failed = <String>[];
    final affectedBookingIds = <int>{};
    for (final doc in documents) {
      try {
        final data = Map<String, dynamic>.from(doc.data);
        data['localUuid'] ??= doc.$id;

        // ✅ تخطي التحديث إذا كانت البيانات البعيدة مطابقة للمحلية
        final localUuid = (data['localUuid'] as String?) ?? '';
        final existing =
            await (database.select(database.paymentVoids)
                  ..where((t) => t.localUuid.equals(localUuid))
                  ..limit(1))
                .getSingleOrNull();
        if (!(await _isRemoteDataNewer(
          data,
          existing?.lastModified,
          localDeletedAt: existing?.deletedAt,
          remoteUpdatedAtSec: _extractUpdatedAtSec(doc),
          localVectorClock: existing?.vectorClock,
          entityName: 'payment_voids',
          localUuid: localUuid,
          // ✅ FIX: تمرير localData لتمكين SmartConflictResolver (3-way merge).
          localData: existing?.toJson(),
        )).shouldApplyRemote) {
          final reconciledIds = await _applyVoidToLocalPayment(data);
          affectedBookingIds.addAll(reconciledIds);
          continue;
        }

        await _adapterRegistry.paymentVoids.upsertFromJson(
          data,
          src: Source.appwrite,
        );
        final reconciledIds = await _applyVoidToLocalPayment(data);
        affectedBookingIds.addAll(reconciledIds);
        // ✅ Wave 7: notify remote change from another device
        await RemoteChangeNotificationService.instance.onRemoteRecordApplied(
          entity: 'payment_voids',
          localUuid: (data['localUuid'] as String?) ?? '',
          remoteDeviceId: (data['deviceId'] as String?) ?? '',
          currentDeviceId: _currentDeviceId,
          lastModified: _asIntNullable(data['lastModified']),
        );
        processed++;
      } catch (e) {
        _logger.warning(
          'Failed to sync payment void ${doc.$id}: $e',
          tag: 'SYNC',
        );
        failed.add('${doc.$id}: $e');
      }
    }

    // ✅ لحظة حساب موحدة (توقيت الفندق) لإعادة اشتقاق الحجوزات المتأثرة
    // بإلغاء الدفعات — كلها على نفس اللحظة.
    final calcMoment = HotelTimeEngine.calculationMoment();
    for (final bookingId in affectedBookingIds) {
      try {
        await _bookingsRepository.derivedFields.refreshForBookingId(
          bookingId,
          now: calcMoment,
          enqueueOutbox: false,
        );
      } catch (e) {
        _logger.warning(
          'Failed to refresh derived fields for booking $bookingId after payment void sync: $e',
          tag: 'SYNC',
        );
      }
    }

    // ✅ (2026-11-03) عقد «لا يتقدّم المؤشر فوق الفشل» (تعميم 724610cf):
    // إلغاء دفع مفقود صامتاً = اختلال مالي مباشر (المبلغ يظهر مستحقاً
    // وهو مُلغى على جهاز الإنشاء) — من أخطر حالات الفقدان الصامت.
    if (failed.isNotEmpty) {
      throw StateError(
        'payment_voids: ${failed.length} document(s) failed to apply — '
        'checkpoint must not advance past them; will retry next cycle. '
        'First: ${failed.take(3).join(' | ')}',
      );
    }
    return processed;
  }

  /// ✅ Wave 6b (2026-08-12): سحب سجلات ترحيل الراتب من Appwrite.
  /// سابقاً كان هذا الكيان موجوداً في مسار الدفع فقط (push) لكنه لم يكن
  /// يُسحب من Appwrite أبداً — فجوة معمارية مؤكدة. الآن يُسحب ضمن
  /// الدورة العادية عبر deltaQ (نفس نمط payment_voids و audit_logs).
  Future<int> _syncSalaryCarryOverLogs(List<models.Document> documents) async {
    if (documents.isEmpty) return 0;
    var processed = 0;
    // ✅ (2026-11-03) درع فقدان صامت (تعميم عقد bookings — 724610cf):
    // المساران A (استثناء مبتلع) و B (‎-1 من shouldSkip يُتجاهل) يُزالان —
    // employeeId أب NOT NULL FK بلا طابور يتامى هنا.
    final deferred = <models.Document>[];
    final failed = <String>[];
    for (final doc in documents) {
      try {
        final data = Map<String, dynamic>.from(doc.data);
        data['localUuid'] ??= doc.$id;

        final localUuid = (data['localUuid'] as String?) ?? '';
        final existing =
            await (database.select(database.salaryCarryOverLogs)
                  ..where((t) => t.localUuid.equals(localUuid))
                  ..limit(1))
                .getSingleOrNull();
        if (!(await _isRemoteDataNewer(
          data,
          existing?.lastModified,
          localDeletedAt: existing?.deletedAt,
          remoteUpdatedAtSec: _extractUpdatedAtSec(doc),
          localVectorClock: existing?.vectorClock,
          entityName: 'salary_carry_over_logs',
          localUuid: localUuid,
          localData: existing?.toJson(),
        )).shouldApplyRemote) {
          continue;
        }

        final result = await _adapterRegistry.salaryCarryOverLogs
            .upsertFromJson(data, src: Source.appwrite);
        if (result == -1) {
          // ✅ (2026-11-04 — وثيقة §8.1) الموظف الأب غير محلول — يُحفظ في
          // pending_links (دائم + إعادة محاولة عند وصول الموظف) بدل تأجيل
          // يفشل نهائياً في نهاية الدفعة.
          _logger.debug(
            'Deferring salary carry over log ${doc.$id}: unresolved employee parent (adapter skip)',
            tag: 'SYNC',
          );
          await _pendingLinks.recordUnresolved(
            entity: 'salary_carry_over_logs',
            localUuid: localUuid,
            parentEntity: 'employees',
            parentUuid:
                (data['employeeUuid'] as String?) ??
                (data['employee_uuid'] as String?),
            payload: data,
            reason: 'employee unresolved (adapter skip)',
          );
          continue;
        }
        // ✅ Wave 7: notify remote change from another device
        await RemoteChangeNotificationService.instance.onRemoteRecordApplied(
          entity: 'salary_carry_over_logs',
          localUuid: (data['localUuid'] as String?) ?? '',
          remoteDeviceId: (data['deviceId'] as String?) ?? '',
          currentDeviceId: _currentDeviceId,
          lastModified: _asIntNullable(data['lastModified']),
        );
        processed++;
      } catch (e) {
        final errStr = e.toString();
        if (errStr.contains('FOREIGN KEY constraint failed') ||
            errStr.contains('NOT NULL constraint failed')) {
          _logger.debug(
            'Deferring salary carry over log ${doc.$id}: FK/NOT NULL constraint (missing employee)',
            tag: 'SYNC',
          );
          deferred.add(doc);
        } else {
          _logger.warning(
            'Failed to sync salary carry over log ${doc.$id}: $e',
            tag: 'SYNC',
          );
          failed.add('${doc.$id}: $e');
        }
      }
    }

    // ✅ المرحلة الثانية: إعادة محاولة المؤجلة بعد اكتمال الدفعة.
    if (deferred.isNotEmpty) {
      _logger.info(
        'Retrying ${deferred.length} deferred salary carry over logs',
        tag: 'SYNC',
      );
      for (final doc in deferred) {
        try {
          final data = Map<String, dynamic>.from(doc.data);
          data['localUuid'] ??= doc.$id;
          final result = await _adapterRegistry.salaryCarryOverLogs
              .upsertFromJson(data, src: Source.appwrite);
          if (result == -1) {
            // ✅ (وثيقة §8.1) الموظف الأب غير محلول — يُحفظ في
            // pending_links ويُعاد عند وصوله؛ لا فشل يجمّد المؤشر.
            await _pendingLinks.recordUnresolved(
              entity: 'salary_carry_over_logs',
              localUuid: (data['localUuid'] as String?) ?? '',
              parentEntity: 'employees',
              parentUuid:
                  (data['employeeUuid'] as String?) ??
                  (data['employee_uuid'] as String?),
              payload: data,
              reason: 'employee unresolved (deferred retry)',
            );
            continue;
          }
          await RemoteChangeNotificationService.instance.onRemoteRecordApplied(
            entity: 'salary_carry_over_logs',
            localUuid: (data['localUuid'] as String?) ?? '',
            remoteDeviceId: (data['deviceId'] as String?) ?? '',
            currentDeviceId: _currentDeviceId,
            lastModified: _asIntNullable(data['lastModified']),
          );
          processed++;
        } catch (e) {
          _logger.warning(
            'Failed to sync deferred salary carry over log ${doc.$id}: $e',
            tag: 'SYNC',
          );
          failed.add('${doc.$id}: $e');
        }
      }
    }

    // ✅ (2026-11-03) عقد «لا يتقدّم المؤشر فوق الفشل».
    if (failed.isNotEmpty) {
      throw StateError(
        'salary_carry_over_logs: ${failed.length} document(s) failed to apply — '
        'checkpoint must not advance past them; will retry next cycle. '
        'First: ${failed.take(3).join(' | ')}',
      );
    }
    return processed;
  }

  String _resolveDeviceType() {
    if (kIsWeb) {
      return 'web';
    }

    switch (defaultTargetPlatform) {
      case TargetPlatform.android:
        return 'android';
      case TargetPlatform.iOS:
        return 'ios';
      case TargetPlatform.macOS:
        return 'macos';
      case TargetPlatform.windows:
        return 'windows';
      case TargetPlatform.linux:
        return 'linux';
      case TargetPlatform.fuchsia:
        return 'fuchsia';
    }
  }

  /// إجراء فحص شامل لسلامة البيانات بعد انتهاء المزامنة
  /// ✅ (المرحلة 0 — P0.1 / R1) السجلات المالية اليتيمة تُحفَظ وتُسجَّل
  /// فقط — لا حذف نهائي أبداً (كان DELETE بعد كل مزامنة = فقدان دائم).
  /// جدول الحجوزات (payments/debts) يبقى بإزالة ربط الحجز القابلة للتصفير.
  @visibleForTesting
  Future<void> performPostSyncIntegrityCheckForTesting() =>
      _performPostSyncIntegrityCheck();

  Future<void> _performPostSyncIntegrityCheck() async {
    try {
      // 1. فحص انتهاكات المفاتيح الأجنبية (Foreign Key Violations)
      final violations = await database
          .customSelect(
            'PRAGMA foreign_key_check',
            readsFrom: Set.unmodifiable({}),
          )
          .get();

      if (violations.isNotEmpty) {
        _logger.warning(
          '⚠️ تم اكتشاف ${violations.length} انتهاك للمفاتيح الأجنبية بعد المزامنة',
          tag: 'SYNC_INTEGRITY',
        );

        for (final row in violations) {
          final table = row.data['table']?.toString() ?? '';
          final rowId = row.data['rowid']?.toString() ?? '';
          final parent = row.data['parent']?.toString() ?? '';
          _logger.debug(
            'FK Violation: Table=$table, RowId=$rowId, Parent=$parent',
            tag: 'SYNC_INTEGRITY',
          );

          // ✅ (المرحلة 0 — P0.1 / R1) لا حذف نهائي لبيانات مالية أبداً.
          // السجلات اليتيمة في جداول الرواتب كانت تُحذف نهائياً بعد كل
          // مزامنة (DELETE ... WHERE rowid) — فقدان دائم لسجلات قد لم تُرفع
          // بعد ولا tombstone ولا أثر. الآن: عزل منطقي — نُبقي الصف كما هو
          // ونسجّل صفّه كاملاً للمراجعة اليدوية (شاشة الصيانة — المرحلة 6).
          // جداول الحجوزات غير المالية (payments/debts) تبقى كما هي لأن
          // ربطها بحجز قابل للتصفير بسلامة دون فقدان بيانات.
          try {
            if (table == 'salary_withdrawals' ||
                table == 'salary_cycles' ||
                table == 'salary_payments') {
              final orphanRowId = int.tryParse(rowId);
              final orphanRow = orphanRowId == null
                  ? null
                  : await database
                        .customSelect(
                          'SELECT * FROM $table WHERE rowid = ?',
                          variables: [drift.Variable.withInt(orphanRowId)],
                        )
                        .getSingleOrNull();
              _logger.warning(
                '⛔ سجل يتيم محفوظ (لا حذف) في $table rowid=$rowId '
                'parent=$parent — يتطلب مراجعة. الصف: ${orphanRow?.data}',
                tag: 'SYNC_INTEGRITY',
              );
            } else if (table == 'payments' && parent == 'bookings') {
              // دفعة تشير لحجز غير موجود - إزالة FK الرقمي فقط مع الحفاظ على booking_uuid_cache لإعادة الربط
              await database.customStatement(
                'UPDATE payments SET booking_local_id = NULL WHERE rowid = ?',
                [int.tryParse(rowId)],
              );
              _logger.info(
                '🧹 تم إزالة ربط الدفعة اليتيمة بالحجز مع الاحتفاظ بـ booking_uuid_cache (rowid=$rowId)',
                tag: 'SYNC_INTEGRITY',
              );
            } else if (table == 'debts' && parent == 'bookings') {
              // دين يشير لحجز غير موجود - إزالة FK فقط (لأن bookingLocalId nullable)
              await database.customStatement(
                'UPDATE debts SET booking_local_id = NULL WHERE rowid = ?',
                [int.tryParse(rowId)],
              );
              _logger.info(
                '🧹 تم إزالة ربط الدين اليتيم بالحجز (rowid=$rowId)',
                tag: 'SYNC_INTEGRITY',
              );
            }
          } catch (fixError) {
            _logger.warning(
              '⚠️ فشل إصلاح سجل يتيم في $table: $fixError',
              tag: 'SYNC_INTEGRITY',
            );
          }
        }

        // تسجيل الأخطاء في Crashlytics للمراقبة
        await CrashlyticsService.instance.recordSyncError(
          operation: 'post_sync_integrity_check',
          error:
              'Foreign key violations detected: ${violations.length} rows '
              '(financial orphans preserved for review — no hard delete)',
          context: {'violations_count': violations.length.toString()},
        );

        // ✅ إصلاح تلقائي: حذف السجلات غير المالية التي تشير إلى آباء غير موجودين
        // الدفعات والديون المالية لا تُحذف (تُحفظ مع booking_uuid_cache لإعادة الربط)
        try {
          for (final row in violations) {
            final table = row.data['table']?.toString();
            final rowId = row.data['rowid'];

            if (table == null || rowId == null) continue;

            // الجداول المالية (salary_*, payments, debts) لا تُحذف هنا إطلاقاً —
            // تُحفظ مع مفاتيح UUID الخاصة بها لإعادة الربط اللاحق.
            if (table != 'booking_nights' &&
                table != 'booking_price_adjustments') {
              continue;
            }

            _logger.info(
              '🔧 إصلاح تلقائي: حذف سجل يتيم من $table (rowId=$rowId)',
              tag: 'SYNC_INTEGRITY',
            );

            try {
              final nowEpoch = DateTime.now().millisecondsSinceEpoch ~/ 1000;
              if (table == 'booking_nights') {
                await (database.update(
                  database.bookingNights,
                )..where((t) => t.id.equals(rowId as int))).write(
                  BookingNightsCompanion(deletedAt: drift.Value(nowEpoch)),
                );
              } else if (table == 'booking_price_adjustments') {
                await (database.update(
                  database.bookingPriceAdjustments,
                )..where((t) => t.id.equals(rowId as int))).write(
                  BookingPriceAdjustmentsCompanion(
                    deletedAt: drift.Value(nowEpoch),
                  ),
                );
              }
            } catch (fixError) {
              _logger.warning(
                '⚠️ فشل إصلاح سجل يتيم في $table (rowId=$rowId): $fixError',
                tag: 'SYNC_INTEGRITY',
              );
            }
          }
        } catch (e) {
          _logger.warning(
            '⚠️ فشل إصلاح انتهاكات FK: $e',
            tag: 'SYNC_INTEGRITY',
          );
        }
      }

      // 2. التحقق من السجلات اليتيمة - يشمل booking_local_id غير الصالح أو NULL مع وجود booking_uuid_cache
      final orphanPayments = await database.customSelect('''
        SELECT COUNT(*) as count FROM payments p
        LEFT JOIN bookings b ON p.booking_local_id = b.id
        WHERE p.deleted_at IS NULL
          AND (
            (p.booking_local_id IS NOT NULL AND b.id IS NULL)
            OR (p.booking_local_id IS NULL AND p.booking_uuid_cache IS NOT NULL AND p.booking_uuid_cache != '')
          )
      ''').getSingle();

      final orphanPayCount = orphanPayments.read<int>('count');
      if (orphanPayCount > 0) {
        _logger.warning(
          '⚠️ يوجد $orphanPayCount دفعة يتيمة (بدون ربط بحجز موجود)',
          tag: 'SYNC_INTEGRITY',
        );

        // ✅ إصلاح: إعادة ربط المدفوعات اليتيمة بـ bookingUuidCache
        await _relinkOrphanedPayments();
      }

      // 2ب. ✅ إصلاح (مطابق للدفعات): الديون اليتيمة — يشمل booking_local_id غير الصالح أو NULL مع booking_uuid_cache
      final orphanDebts = await database.customSelect('''
        SELECT COUNT(*) as count FROM debts d
        LEFT JOIN bookings b ON d.booking_local_id = b.id
        WHERE d.deleted_at IS NULL
          AND (
            (d.booking_local_id IS NOT NULL AND b.id IS NULL)
            OR (d.booking_local_id IS NULL AND d.booking_uuid_cache IS NOT NULL AND d.booking_uuid_cache != '')
          )
      ''').getSingle();

      final orphanDebtCount = orphanDebts.read<int>('count');
      if (orphanDebtCount > 0) {
        _logger.warning(
          '⚠️ يوجد $orphanDebtCount دين يتيم (بدون ربط بحجز موجود)',
          tag: 'SYNC_INTEGRITY',
        );

        // ✅ إصلاح: إعادة ربط الديون اليتيمة بـ bookingUuidCache
        await _relinkOrphanedDebts();
      }

      // 3. التحقق من سحوبات الرواتب اليتيمة
      final orphanWithdrawals = await database.customSelect('''
        SELECT COUNT(*) as count FROM salary_withdrawals sw
        LEFT JOIN employees e ON sw.employee_id = e.id
        WHERE e.id IS NULL AND sw.deleted_at IS NULL
      ''').getSingle();

      final orphanWdCount = orphanWithdrawals.read<int>('count');
      if (orphanWdCount > 0) {
        _logger.warning(
          '⚠️ يوجد $orphanWdCount سحب راتب يتيم (بدون موظف موجود)',
          tag: 'SYNC_INTEGRITY',
        );
      }

      // 4. التحقق من دورات الرواتب اليتيمة
      final orphanCycles = await database.customSelect('''
        SELECT COUNT(*) as count FROM salary_cycles sc
        LEFT JOIN employees e ON sc.employee_id = e.id
        WHERE e.id IS NULL AND sc.deleted_at IS NULL
      ''').getSingle();

      final orphanCycleCount = orphanCycles.read<int>('count');
      if (orphanCycleCount > 0) {
        _logger.warning(
          '⚠️ يوجد $orphanCycleCount دورة راتب يتيمة (بدون موظف موجود)',
          tag: 'SYNC_INTEGRITY',
        );
      }

      _logger.info(
        '✅ اكتمل فحص سلامة البيانات بعد المزامنة',
        tag: 'SYNC_INTEGRITY',
      );
    } catch (e, st) {
      _logger.error(
        '❌ فشل إجراء فحص سلامة البيانات',
        error: e,
        stackTrace: st,
        tag: 'SYNC_INTEGRITY',
      );
    }
  }

  /// ✅ إعادة ربط المدفوعات اليتيمة بحجوزاتها عبر bookingUuidCache.
  ///
  /// المشكلة: عند المزامنة، قد تصل المدفوعات قبل الحجوزات (أو الحجز
  /// مخزّن بصيغة UUID مختلفة — بالشرطات vs بدون). النتيجة: الدفعة
  /// تُخزّن بـ bookingLocalId=null أو خاطئ → تصبح يتيمة.
  ///
  /// الحل: بعد انتهاء المزامنة، نبحث عن المدفوعات التي لها
  /// bookingUuidCache لكن bookingLocalId غير مربوط بحجز موجود،
  /// ونُعيد ربطها عبر IdResolver (الذي يجرّب كلا صيغتي UUID).
  Future<void> _relinkOrphanedPayments() async {
    try {
      // ابحث عن المدفوعات التي لها bookingUuidCache لكن bookingLocalId
      // غير مربوط (NULL أو يشير لحجز غير موجود)
      // ✅ إصلاح SQL: استخدم علامات اقتباس مفردة '' للـ string literal الفارغ
      // بدل "" — علامات الاقتباس المزدوجة في SQLite تُفسَّر كمعرّف عمود وليس
      // كسلسلة نصية، فتُنتج "no such column". (نفس إصلاح _relinkOrphanSalaryExpenses.)
      final orphans = await database
          .customSelect(
            'SELECT p.id, p.booking_uuid_cache, p.booking_local_id '
            'FROM payments p '
            'LEFT JOIN bookings b ON p.booking_local_id = b.id '
            'WHERE p.booking_uuid_cache IS NOT NULL '
            "AND p.booking_uuid_cache != '' "
            'AND p.deleted_at IS NULL '
            'AND (p.booking_local_id IS NULL OR b.id IS NULL)',
            readsFrom: {database.payments, database.bookings},
          )
          .get();

      if (orphans.isEmpty) {
        return;
      }

      _logger.info(
        '🔗 إعادة ربط ${orphans.length} دفعة يتيمة عبر bookingUuidCache',
        tag: 'SYNC_RELINK',
      );

      final resolver = IdResolver(database);
      int relinked = 0;

      for (final row in orphans) {
        final paymentId = row.read<int>('id');
        final bookingUuid = row.read<String>('booking_uuid_cache');

        // استخدم IdResolver لـ resolveBooking (يجرّب كلا صيغتي UUID)
        final resolvedBookingId = await resolver.resolveBooking(
          uuid: bookingUuid,
        );

        if (resolvedBookingId != null) {
          // ✅ وجدنا الحجز — أعد الربط
          await (database.update(
            database.payments,
          )..where((t) => t.id.equals(paymentId))).write(
            PaymentsCompanion(bookingLocalId: drift.Value(resolvedBookingId)),
          );
          relinked++;
          _logger.debug(
            '  ✅ Payment #$paymentId → booking #$resolvedBookingId '
            '(uuid: ${bookingUuid.substring(0, 8)}...)',
            tag: 'SYNC_RELINK',
          );
        } else {
          _logger.warning(
            '  ❌ Payment #$paymentId: could not resolve booking '
            'uuid: $bookingUuid',
            tag: 'SYNC_RELINK',
          );
        }
      }

      if (relinked > 0) {
        _logger.info(
          // ✅ إصلاح طفيف: كانت $orphans.length (بلا أقواس) تُفسَّر كـ
          // toString() للقائمة + النص الحرفي ".length" بدل طول القائمة.
          '✅ تم إعادة ربط $relinked/${orphans.length} دفعة يتيمة',
          tag: 'SYNC_RELINK',
        );

        // أعد حساب الحجوزات المتأثرة
        // ✅ لحظة حساب موحدة (توقيت الفندق) لكل عمليات إعادة الربط.
        final calcMoment = HotelTimeEngine.calculationMoment();
        final relinkedBookingIds = <int>{};
        for (final row in orphans) {
          final paymentId = row.read<int>('id');
          final updated = await (database.select(
            database.payments,
          )..where((t) => t.id.equals(paymentId))).getSingleOrNull();
          if (updated?.bookingLocalId != null) {
            relinkedBookingIds.add(updated!.bookingLocalId!);
          }
        }
        for (final bookingId in relinkedBookingIds) {
          try {
            await _bookingsRepository.derivedFields.refreshForBookingId(
              bookingId,
              now: calcMoment,
              enqueueOutbox: false,
            );
          } catch (e) {
            dwarn(() => 'refreshForBookingId($bookingId) failed: $e');
          }
        }
      }
    } catch (e, st) {
      _logger.error(
        '❌ فشل إعادة ربط المدفوعات اليتيمة',
        error: e,
        stackTrace: st,
        tag: 'SYNC_RELINK',
      );
    }
  }

  /// ✅ إعادة ربط الديون اليتيمة بحجوزاتها عبر bookingUuidCache.
  ///
  /// نفس مشكلة [_relinkOrphanedPayments] بالضبط وبنفس الحل — جدول `debts`
  /// يحمل `bookingUuidCache` (Wave 6، local_db.dart:379) و[DebtsAdapter]
  /// يترك `bookingLocalId` فارغاً عمداً عند فشل resolveBooking أثناء السحب
  /// (debts_adapter.dart) بدل رفض السجل، تماماً كما تفعل المدفوعات. قبل
  /// هذا الإصلاح لم يكن لهذه الحالة أي مسار إعادة ربط لاحق — الدين يبقى
  /// يتيماً إلى الأبد إن فشلت محاولة الربط داخل دورة السحب (مثلاً الحجز لم
  /// يصل بعد من جهاز آخر). الآن تُعاد المحاولة بعد كل مزامنة كاملة.
  ///
  /// ملاحظة: بعكس المدفوعات، لا توجد حقول مشتقة على `Bookings` تعتمد على
  /// الديون (لا مجموع ديون مخزَّن على الحجز) — لذا لا حاجة لاستدعاء
  /// `refreshForBookingId` بعد إعادة الربط هنا.
  Future<void> _relinkOrphanedDebts() async {
    try {
      // ابحث عن الديون التي لها bookingUuidCache لكن bookingLocalId
      // غير مربوط (NULL أو يشير لحجز غير موجود).
      final orphans = await database
          .customSelect(
            'SELECT d.id, d.booking_uuid_cache, d.booking_local_id '
            'FROM debts d '
            'LEFT JOIN bookings b ON d.booking_local_id = b.id '
            'WHERE d.booking_uuid_cache IS NOT NULL '
            "AND d.booking_uuid_cache != '' "
            'AND d.deleted_at IS NULL '
            'AND (d.booking_local_id IS NULL OR b.id IS NULL)',
            readsFrom: {database.debts, database.bookings},
          )
          .get();

      if (orphans.isEmpty) {
        return;
      }

      _logger.info(
        '🔗 إعادة ربط ${orphans.length} دين يتيم عبر bookingUuidCache',
        tag: 'SYNC_RELINK',
      );

      final resolver = IdResolver(database);
      int relinked = 0;

      for (final row in orphans) {
        final debtId = row.read<int>('id');
        final bookingUuid = row.read<String>('booking_uuid_cache');

        // استخدم IdResolver لـ resolveBooking (يجرّب كلا صيغتي UUID).
        final resolvedBookingId = await resolver.resolveBooking(
          uuid: bookingUuid,
        );

        if (resolvedBookingId != null) {
          // ✅ وجدنا الحجز — أعد الربط.
          await (database.update(
            database.debts,
          )..where((t) => t.id.equals(debtId))).write(
            DebtsCompanion(bookingLocalId: drift.Value(resolvedBookingId)),
          );
          relinked++;
          _logger.debug(
            '  ✅ Debt #$debtId → booking #$resolvedBookingId '
            '(uuid: ${bookingUuid.substring(0, 8)}...)',
            tag: 'SYNC_RELINK',
          );
        } else {
          _logger.warning(
            '  ❌ Debt #$debtId: could not resolve booking '
            'uuid: $bookingUuid',
            tag: 'SYNC_RELINK',
          );
        }
      }

      if (relinked > 0) {
        _logger.info(
          '✅ تم إعادة ربط $relinked/${orphans.length} دين يتيم',
          tag: 'SYNC_RELINK',
        );
      }
    } catch (e, st) {
      _logger.error(
        '❌ فشل إعادة ربط الديون اليتيمة',
        error: e,
        stackTrace: st,
        tag: 'SYNC_RELINK',
      );
    }
  }

  /// ✅ التوصية 3: إعادة ربط مؤجّلة لمصروفات الرواتب اليتيمة عبر employeeUuid.
  ///
  /// المشكلة (خطر #4): قد يصل مصروف راتب من Appwrite/Drive قبل وصول سجل
  /// الموظف (مثلاً فشل سحب الموظفين في دورة ما ونجح سحب المصروفات). مع
  /// التوصية 2 (قصر fallback relatedId على المصدر المحلي)، يبقى المصروف
  /// غير مربوط (relatedId = null) رغم وجود employeeUuid صالح.
  ///
  /// الحل: بعد انتهاء المزامنة (وبعد `_syncEmployees` تحديدًا)، نبحث عن
  /// مصروفات الرواتب ذات employeeUuid غير فارغ و relatedId فارغ، ونُعيد
  /// ربطها بالموظف المحلي المطابق للـ UUID. تغيير additive بحت (استعلام +
  /// تحديث) — لا يكسر المزامنة ولا يفقد بيانات.
  ///
  /// يُستدعى من تدفق المزامنة (push و pull) بعد اكتمال `_syncEmployees`.
  Future<int> _relinkOrphanSalaryExpenses() async {
    var relinked = 0;
    try {
      // ابحث عن مصروفات الرواتب اليتيمة: employeeUuid موجود، relatedId فارغ
      // أو يشير إلى موظف مختلف (فجوة تاريخية: المعرف الرقمي البعيد كان
      // يُخزّن كما هو قبل إصلاح إعادة التعيين في _syncExpenses —
      // ✅ 2026-09-19: نعالج اليتيم والمربوط خطأ معاً).
      // نُجري فحص نوع الراتب في Dart عبر PayloadMapper.isSalaryExpenseType
      // لأن الكلمات المفتاحية عربية ومتعددة (رواتب / سحب راتب / خصم راتب…)
      // ولا تُترجم بسهولة إلى LIKE في SQL.
      // ✅ إصلاح SQL: استخدم علامات اقتباس مفردة '' للـ string literal الفارغ
      // بدل "" — علامات الاقتباس المزدوجة في SQLite تُفسَّر كمعرّف عمود وليس
      // كسلسلة نصية، فتُنتج "no such column". (تلميح رسالة الخطأ كان صريحًا.)
      final candidates = await database
          .customSelect(
            'SELECT id, employee_uuid, related_id, expense_type FROM expenses '
            'WHERE employee_uuid IS NOT NULL '
            "AND employee_uuid != '' "
            'AND (related_id IS NULL OR related_id NOT IN '
            '  (SELECT id FROM employees WHERE local_uuid = expenses.employee_uuid)) '
            'AND deleted_at IS NULL',
            readsFrom: {database.expenses},
          )
          .get();

      // فلترة لأنواع الرواتب فقط (توحيد المنطق مع بقية النظام).
      final orphans = candidates
          .where(
            (row) => PayloadMapper.isSalaryExpenseType(
              row.read<String>('expense_type'),
            ),
          )
          .toList();

      if (orphans.isEmpty) {
        return 0;
      }

      _logger.info(
        '🔗 إعادة ربط ${orphans.length} مصروف راتب (يتيم أو معرّف خاطئ) عبر employeeUuid',
        tag: 'SYNC_RELINK',
      );

      for (final row in orphans) {
        final expenseId = row.read<int>('id');
        final employeeUuid = row.read<String>('employee_uuid');
        final currentRelatedId = row.read<int?>('related_id');

        // حل الموظف عبر localUuid (نفس آلية expenses_adapter).
        final employee =
            await (database.select(database.employees)
                  ..where((e) => e.localUuid.equals(employeeUuid))
                  ..limit(1))
                .getSingleOrNull();

        if (employee != null) {
          // ✅ وجدنا الموظف — أعد الربط (تصحيح اليتيم أو المعرّف الخاطئ).
          if (currentRelatedId != null && currentRelatedId != employee.id) {
            _logger.info(
              '🩹 تصحيح ربط خاطئ: Expense #$expenseId كان مرتبطاً '
              'بالموظف #$currentRelatedId — يُعاد إلى #${employee.id} '
              'وفقاً لـ employeeUuid',
              tag: 'SYNC_RELINK',
            );
          }
          await (database.update(database.expenses)
                ..where((t) => t.id.equals(expenseId)))
              .write(ExpensesCompanion(relatedId: drift.Value(employee.id)));
          relinked++;
          _logger.debug(
            '  ✅ Expense #$expenseId → employee #${employee.id} '
            '(uuid: ${employeeUuid.substring(0, employeeUuid.length.clamp(0, 8))}...)',
            tag: 'SYNC_RELINK',
          );
        } else {
          // الموظف لم يصل بعد — نترك المصروف غير مربوط بانتظار دورة لاحقة.
          _logger.warning(
            '  ⏳ Expense #$expenseId: employee not yet synced for '
            'uuid: $employeeUuid — will retry next cycle.',
            tag: 'SYNC_RELINK',
          );
        }
      }

      if (relinked > 0) {
        _logger.info(
          '✅ تم إعادة ربط $relinked/${orphans.length} مصروف راتب يتيم',
          tag: 'SYNC_RELINK',
        );
      }
    } catch (e, st) {
      _logger.error(
        '❌ فشل إعادة ربط مصروفات الرواتب اليتيمة',
        error: e,
        stackTrace: st,
        tag: 'SYNC_RELINK',
      );
    }
    return relinked;
  }

  /// ✅ التوصية 5: تحصين أسبقية مزامنة الموظفين قبل المصروفات.
  ///
  /// يلف `_syncEmployees` بطبقة إعادة محاولة بسيطة. إذا فشل سحب/معالجة
  /// الموظفين في دورة ما، يُعاد المحاولة حتى `maxRetries` مرات قبل
  /// المتابعة إلى `_syncExpenses`. هذا يقلّل السيناريو الوحيد المتبقي
  /// لخطر #4 (وصول مصروفات الرواتب قبل موظفيها).
  ///
  /// ملاحظة: الترتيب نفسه مطبَّق بالفعل (`_syncEmployees` قبل `_syncExpenses`
  /// في الدفع والسحب) — هذه الطبقة تضيف فقط "تحصينًا" عبر إعادة المحاولة
  /// دون تغيير الترتيب.
  Future<int> _syncEmployeesWithRetry(
    List<models.Document> documents, {
    int maxRetries = 2,
  }) async {
    if (documents.isEmpty) return 0;
    var attempts = 0;
    int? lastCount;
    Object? lastError;
    while (attempts <= maxRetries) {
      try {
        lastCount = await _syncEmployees(documents);
        if (attempts > 0) {
          _logger.info(
            '✅ _syncEmployees نجح بعد $attempts إعادة محاولة '
            '($lastCount موظف)',
            tag: 'SYNC',
          );
        }
        return lastCount;
      } catch (e, st) {
        lastError = e;
        attempts++;
        if (attempts <= maxRetries) {
          _logger.warning(
            '⚠️ _syncEmployees فشل (محاولة $attempts/$maxRetries) — '
            'إعادة المحاولة: $e',
            tag: 'SYNC',
            error: e,
            stackTrace: st,
          );
          // فترة انتظار قصيرة متصاعدة قبل إعادة المحاولة.
          await Future<void>.delayed(Duration(milliseconds: 300 * attempts));
        }
      }
    }
    _logger.error(
      '❌ _syncEmployees فشل بعد $maxRetries إعادة محاولة — '
      'مطبَّق جزئياً: $lastCount. آخر خطأ: $lastError',
      tag: 'SYNC',
    );
    // ✅ (2026-11-03) عقد «لا يتقدّم المؤشر فوق الفشل»: نرمي آخر خطأ كي
    // يسجّل المحرك employees في failedCollections ولا يتقدّم مؤشرها — كان
    // الابتلاع يترك الموظف مفقوداً نهائياً بينما تحاول كيانات الرواتب
    // الاعتماد عليه كل دورة بلا شفاء. إعادة الرمي بعد استنفاد المحاولات
    // = إعادة سحب الموظف في الدورة التالية (upsert idempotent).
    throw lastError!;
  }
}

/// ✅ (2026-11-04) نتيجة حل رابط المرآة سحبة→مصروف في
/// AppwriteSyncManager._resolveAndWriteMirrorExpenseId — تستخدمها مواقع
/// الاستدعاء الثلاثة لتجميع ملخص واحد لكل دفعة (نمط 4fbc328a) بدل
/// سجل لكل مستند.
enum _MirrorLinkOutcome {
  /// لا مطالبة أصلاً (سجل أقدم من الميزة أو نزعها حارس التحكيم —
  /// التمييز يحسبه المتصل من data قبل الحارس).
  noClaim,

  /// المصروف لم يصل محلياً بعد — يعاد الفحص في دورة لاحقة عبر
  /// _relinkMirrorExpenseIds بعد سحب المصروفات.
  expenseNotLocal,

  /// المصروف محذوف ناعماً — زوج ميت من الحقبة الرقمية: لا رابط يُكتب
  /// ولا خطأ؛ يجمعه المتصل في ملخص الدفعة.
  expenseDeleted,

  /// مصروف حيّ لموظف مختلف — رُفض الربط وسُجِّل بخطأ (شبكة أمان ما بعد
  /// حارس التحكيم؛ عملياً غير متوقع لأن الحارس ينزعها قبل الكتابة).
  employeeMismatch,

  /// فشل استعلام مؤقت — سُجِّل تحذيراً ولا رابط يُكتب.
  error,

  /// الرابط حُلَّ وكُتب expense_id بنجاح.
  linked,
}
