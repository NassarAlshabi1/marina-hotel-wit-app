import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../services/appwrite_cache_manager.dart';
import '../services/appwrite_error_handler.dart';
import '../services/appwrite_logger.dart';
import '../services/appwrite_service.dart';
import '../services/appwrite_sync_manager.dart';
import '../services/daos/outbox_dao.dart';
import '../services/providers.dart';
import '../services/smart_sync_manager.dart';
import '../services/sync/payload_mapper.dart';
import '../services/unified_sync_orchestrator.dart';
import 'repository_providers.dart';

// ============ Service Providers ============

/// مزود خدمة Appwrite
final appwriteServiceProvider = Provider<AppwriteService>((ref) {
  return AppwriteService();
});

/// مزود مدير المزامنة
final appwriteSyncManagerProvider = Provider<AppwriteSyncManager>((ref) {
  // ✅ إصلاح Gemini: استخدام ref.watch بدلاً من ref.read داخل provider
  final service = ref.watch(appwriteServiceProvider);
  final database = ref.watch(databaseProvider);
  final logger = ref.watch(appwriteLoggerProvider);
  final outboxDao = ref.watch(outboxDaoProvider);
  final ancestorCacheDao = ref.watch(ancestorCacheDaoProvider);
  final bookingsRepository = ref.watch(bookingsRepoProvider);
  final roomsRepository = ref.watch(roomsRepoProvider);
  final payloadMapper = ref.watch(payloadMapperProvider);
  final manager = AppwriteSyncManager(
    appwriteService: service,
    logger: logger,
    database: database,
    outboxDao: outboxDao,
    ancestorCacheDao: ancestorCacheDao,
    bookingsRepository: bookingsRepository,
    roomsRepository: roomsRepository,
    payloadMapper: payloadMapper,
  );

  ref.onDispose(manager.dispose);

  return manager;
});

final unifiedSyncOrchestratorProvider = Provider<UnifiedSyncOrchestrator>((
  ref,
) {
  // ✅ إصلاح Gemini: استخدام ref.watch بدلاً من ref.read داخل provider
  final appwriteSync = ref.watch(appwriteSyncManagerProvider);
  final db = ref.watch(databaseProvider);
  final smart = SmartSyncManager.instance;
  final orch = UnifiedSyncOrchestrator.instance;
  orch.initialize(appwrite: appwriteSync, smart: smart, database: db);
  return orch;
});

final unifiedSyncStateProvider = StreamProvider<UnifiedSyncState>((ref) {
  final orch = ref.watch(unifiedSyncOrchestratorProvider);
  ref.onDispose(orch.dispose);
  return orch.stateStream;
});

/// مزود مدير الذاكرة المؤقتة
final appwriteCacheManagerProvider = Provider<AppwriteCacheManager>((ref) {
  return AppwriteCacheManager();
});

/// مزود المسجل
final appwriteLoggerProvider = Provider<AppwriteLogger>((ref) {
  return AppwriteLogger();
});

/// مزود معالج الأخطاء
final appwriteErrorHandlerProvider = Provider<AppwriteErrorHandler>((ref) {
  return AppwriteErrorHandler();
});

// ============ State Providers ============

/// مزود حالة الاتصال
final connectionStatusProvider =
    StateNotifierProvider<ConnectionStatusNotifier, ConnectionState>((ref) {
      return ConnectionStatusNotifier(ref);
    });

class ConnectionState {
  ConnectionState({
    required this.isConnected,
    this.isChecking = false,
    this.errorMessage,
  });
  final bool isConnected;
  final bool isChecking;
  final String? errorMessage;

  ConnectionState copyWith({
    bool? isConnected,
    bool? isChecking,
    String? errorMessage,
  }) {
    return ConnectionState(
      isConnected: isConnected ?? this.isConnected,
      isChecking: isChecking ?? this.isChecking,
      errorMessage: errorMessage ?? this.errorMessage,
    );
  }
}

class ConnectionStatusNotifier extends StateNotifier<ConnectionState> {
  ConnectionStatusNotifier(this.ref)
    : super(ConnectionState(isConnected: false));
  final Ref ref;

  Future<void> checkConnection() async {
    state = state.copyWith(isChecking: true);

    try {
      final service = ref.read(appwriteServiceProvider);
      // ✅ إصلاح شاشة إعدادات Appwrite Cloud: إذا غيّر المستخدم إعدادات
      // الاتصال (Endpoint/Project/Database/API Key) وحفظها، يُعاد بناء
      // العميل قبل الفحص — وإلا فحصنا الإعدادات القديمة وعرضنا
      // «غير متصل» رغم صحة القيم الجديدة.
      await service.reconfigureIfNeeded();
      await service.initialize();
      final connectionResult = await service.testConnection();
      final isConnected = connectionResult['overall_success'] == true;
      final failureMessage = isConnected
          ? null
          : _extractFailureMessage(connectionResult);

      state = ConnectionState(
        isConnected: isConnected,
        errorMessage: failureMessage,
      );
    } catch (e) {
      state = ConnectionState(
        isConnected: false,
        errorMessage: 'خطأ في الاتصال: $e',
      );
    }
  }

  /// يستخرج رسالة الفشل الأكثر إفادة للمستخدم من نتيجة الفحص:
  /// يفضّل الخطأ الفادح ثم أول خطأ اختبار فرعي (rooms/bookings/devices)
  /// — قبل هذا الإصلاح كانت الأخطاء التفصيلية (401 مفتاح غير صالح،
  /// database_not_found، انقطاع شبكة…) محفوظة في tests/*_error ولا
  /// تُعرض أبداً، فكانت الشاشة تعرض رسالة عامة بلا أي تفاصيل.
  String _extractFailureMessage(Map<String, dynamic> result) {
    final fatal = result['error'] as String?;
    if (fatal != null && fatal.isNotEmpty) {
      return fatal;
    }
    final tests = result['tests'];
    if (tests is Map<String, dynamic>) {
      for (final key in const [
        'rooms_error',
        'bookings_error',
        'devices_error',
      ]) {
        final err = tests[key];
        if (err is String && err.isNotEmpty) {
          return err;
        }
      }
    }
    return 'فشل الاتصال بـ Appwrite';
  }
}

// ============ Data Providers ============

/// مزود إحصائيات المزامنة
final syncStatsProvider = FutureProvider.autoDispose<Map<String, dynamic>>((
  ref,
) async {
  // ✅ إصلاح Gemini: ref.watch بدلاً من ref.read داخل provider
  final syncManager = ref.watch(appwriteSyncManagerProvider);
  return syncManager.getSyncStatistics();
});

final outboxCountProvider = StreamProvider.autoDispose<int>((ref) {
  // ✅ إصلاح Gemini: ref.watch بدلاً من ref.read داخل provider
  final db = ref.watch(databaseProvider);
  final dao = OutboxDao(db);
  // ✅ فصل هندسي: نراقب فقط عناصر source='local' (تغييرات محلية)
  return dao.watchCount(sources: const ['local']);
});

/// مزود إحصائيات الذاكرة المؤقتة
final cacheStatsProvider = Provider<CacheStatistics>((ref) {
  // ✅ إصلاح Gemini: ref.watch بدلاً من ref.read داخل provider
  final cacheManager = ref.watch(appwriteCacheManagerProvider);
  return cacheManager.getStatistics();
});

/// مزود إحصائيات السجلات
final logStatsProvider = Provider<Map<String, int>>((ref) {
  // ✅ إصلاح Gemini: ref.watch بدلاً من ref.read داخل provider
  final logger = ref.watch(appwriteLoggerProvider);
  return logger.getStatistics();
});

/// مزود معلومات المشروع
final projectInfoProvider = Provider<Map<String, String>>((ref) {
  // ✅ إصلاح Gemini: ref.watch بدلاً من ref.read داخل provider
  final service = ref.watch(appwriteServiceProvider);
  return service.getProjectInfo();
});

/// مزود قائمة الأجهزة المسجلة (أحدث جهازين فقط)
final devicesListProvider = FutureProvider.autoDispose((ref) async {
  // ✅ إصلاح Gemini: ref.watch بدلاً من ref.read داخل provider
  final syncManager = ref.watch(appwriteSyncManagerProvider);
  return syncManager.getRegisteredDevices();
});

/// مزود السجلات
final logsProvider = Provider((ref) {
  // ✅ إصلاح Gemini: ref.watch بدلاً من ref.read داخل provider
  final logger = ref.watch(appwriteLoggerProvider);
  return logger.getLogs();
});
