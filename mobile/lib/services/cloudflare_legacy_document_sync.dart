// ═══════════════════════════════════════════════════════════════
//  cloudflare_legacy_document_sync.dart
//  محرك مزامنة المستندات القديم (لكل كيان على حدة) — منقول من فرع
//  refactor/performance-fixes-v2 ومُهاجر من Appwrite إلى Cloudflare.
//
//  يوفّر هذا الـ mixin جسور الاختبارات (*ForTesting) ومسارات التطبيق
//  لكل كيان (documents → adapters → local DB) التي تكتبها اختبارات
//  test/neww. لا يستخدمه مسار التشغيل الحي للـ CloudflareSyncManager
//  (المعمارية الجديدة) — إنما يُهيَّأ فقط عند حقن الاعتماديات عبر
//  legacyInit من الـ factory.
// ═══════════════════════════════════════════════════════════════

import 'dart:async';
import 'dart:convert';
import 'dart:developer' as developer;
import 'dart:io';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:device_info_plus/device_info_plus.dart';
import 'package:drift/drift.dart' as drift;
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/sqlite3.dart' show SqliteException;

import 'cloudflare_app_config.dart';
import 'cloudflare_sdk_compat.dart';
import 'cloudflare_service.dart';
import 'cloudflare_sync_manager.dart';
import 'cloudflare_error_handler.dart';
import 'secondary_cloudflare_service.dart';
import 'adapters/adapter_registry.dart';
import 'adapters/id_resolver.dart';
import 'adapters/salary_withdrawals_adapter.dart';
import 'adapters/source.dart';
import 'appwrite_logger.dart';
import 'appwrite_models.dart';
import 'appwrite_sync_utils.dart';
import 'booking_derived_fields_service.dart';
import 'crashlytics_service.dart';
import 'hotel_day_key_fix_service.dart';
import 'remote_change_notification_service.dart';
import 'daos/ancestor_cache_dao.dart';
import 'daos/outbox_dao.dart';
import 'local_db.dart';
import 'repositories/bookings_repository.dart';
import 'repositories/rooms_repository.dart';
import 'salary_fix_helper.dart';
import 'salary_expense_classifier.dart';
import 'sync_constants.dart';
import 'sync_core/pending_links_service.dart';
import 'sync_core/sync_checkpoint_store.dart';
import 'sync_core/sync_pull_service.dart';
import 'sync_core/unified_pull_engine.dart';
import 'sync/payload_mapper.dart';
import 'sync_guard.dart';
import 'sync_pull_scope.dart';
import 'sync_enums.dart';
import '../utils/app_logger.dart';
import '../utils/debug_log.dart';
import '../utils/id.dart';
import '../utils/secure_storage.dart';
import '../utils/status_utils.dart';
import '../utils/time.dart';
import '../utils/weak_device_optimizer.dart';

/// محرك مزامنة المستندات القديم — يُطبَّق على CloudflareSyncManager.
mixin CloudflareLegacyDocumentSync {


  // ─── حالة المحرك (تُهيأ عبر legacyInit) ───
  CloudflareService legacyCloudService = CloudflareService();
  AppDatabase? _legacyDb;
  AppDatabase get database => _legacyDb!;
  set database(AppDatabase db) => _legacyDb = db;
  late OutboxDao legacyOutboxDao;
  late AncestorCacheDao _ancestorCacheDao;
  late BookingsRepository _bookingsRepository;
  late RoomsRepository _roomsRepository;
  late AdapterRegistry _adapterRegistry;

  final _logger = AppwriteLogger();
  final _errorHandler = CloudflareErrorHandler();
  SyncPullService? _pullService;
  late SyncCheckpointStore _checkpointStore;
  late UnifiedPullEngine _unifiedPull;
  late PendingLinksService _legacyPendingLinks;
  bool _retryingPendingLinks = false;
  final PayloadMapper _payloadMapper = const PayloadMapper();

  double _adaptiveBatchSize = 20;
  SyncStatus _legacyCurrentStatus = SyncStatus.idle;
  DateTime? _lastSyncTime;
  int _lastPullRecords = 0;
  DateTime? _lastPullAt;
  String? _currentDeviceId;
  String? _deviceLocalUuid;
  int? _deviceVersion;
  int? _deviceCreatedAtEpoch;
  String? _fcmToken;
  int? _maxUpdatedAtInPull;

  final _syncController = StreamController<SyncStatus>.broadcast();

  /// طابور محلي لسحوبات رواتب يتيمة الموظف — يحفظ payloads تعذّر
  /// تطبيقها لغياب الموظف ليُعاد تطبيقها فور توفّره.
  static const String _pendingSalaryWithdrawalOrphansKey =
      'salary_withdrawal_pending_orphans_v1';

  /// سقف أمان ضد نمو غير محدود.
  static const int _maxPendingSalaryWithdrawalOrphans = 500;

  /// تهيئة المحرك القديم بحقن الاعتماديات — تستدعيه factory
  /// CloudflareSyncManager قبل إرجاع المثيل.
  void legacyInit(dynamic service, dynamic db) {
    if (db is AppDatabase) {
      _legacyDb = db;
      legacyOutboxDao = OutboxDao(db);
      _ancestorCacheDao = AncestorCacheDao(db);
      _bookingsRepository = BookingsRepository(db);
      _roomsRepository = RoomsRepository(db);
      _adapterRegistry = AdapterRegistry.instance;
      if (service is CloudflareService) {
        legacyCloudService = service;
      }
      _pullService = SyncPullService(
        appwriteService: legacyCloudService,
        database: db,
        outboxDao: legacyOutboxDao,
      );
      _pullService!.setAncestorCacheDao(
        _ancestorCacheDao,
        deviceId: _currentDeviceId,
      );
      _checkpointStore = SyncCheckpointStore(db);
      _unifiedPull = UnifiedPullEngine(
        checkpoints: _checkpointStore,
        pullService: _pullService!,
      );
      _legacyPendingLinks = PendingLinksService(db);
    }
  }

  /// حمولة السحابة لسجل قائمة سوداء — يبني الشكل الكامل (ISO timestamps).
  Map<String, dynamic> _blacklistToRemote(BlacklistEntryRow item) {
    final now = Time.nowEpoch();
    return <String, dynamic>{
      ...item.toJson(),
      'createdAtIso': DateTime.fromMillisecondsSinceEpoch(
        (item.createdAt ?? now) * 1000,
      ).toIso8601String(),
      'updatedAtIso': DateTime.fromMillisecondsSinceEpoch(
        (item.updatedAt ?? now) * 1000,
      ).toIso8601String(),
      if (item.deletedAt != null)
        'deletedAtIso': DateTime.fromMillisecondsSinceEpoch(
          item.deletedAt! * 1000,
        ).toIso8601String(),
    };
  }

  Future<List<Map<String, dynamic>>>
  _loadPendingSalaryWithdrawalOrphans() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_pendingSalaryWithdrawalOrphansKey);
      if (raw == null || raw.isEmpty) return <Map<String, dynamic>>[];
      final decoded = jsonDecode(raw);
      if (decoded is! List) return <Map<String, dynamic>>[];
      return decoded
          .whereType<Map<String, dynamic>>()
          .map((e) => Map<String, dynamic>.from(e))
          .toList();
    } catch (e) {
      _logger.warning(
        '⚠️ فشل قراءة طابور يتامى مسحوبات الرواتب المعلّق: $e',
        tag: 'SYNC',
      );
      return <Map<String, dynamic>>[];
    }
  }


  /// تحميل الإعدادات
  Future<void> _loadSettings() async {
    final prefs = await SharedPreferences.getInstance();
    // قراءة الإعدادات المحفوظة (بدون تغييرها)
    _currentDeviceId = prefs.getString('cloudflare_device_id');

    final lastSyncEpoch = prefs.getInt('cloudflare_last_sync_time');
    _lastSyncTime = lastSyncEpoch != null
        ? DateTime.fromMillisecondsSinceEpoch(lastSyncEpoch)
        : null;

    _deviceLocalUuid = prefs.getString('appwrite_device_local_uuid');
    if (_deviceLocalUuid == null || _deviceLocalUuid!.trim().isEmpty) {
      _deviceLocalUuid = IdGen.uuid();
      await prefs.setString('appwrite_device_local_uuid', _deviceLocalUuid!);
    }
    CloudflareSyncManager.updateStaticDeviceId(
      _currentDeviceId ?? _deviceLocalUuid,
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
  int _docRecency(CloudflareDocument doc) {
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
  List<CloudflareDocument> _collapseDuplicateRemoteDocuments(
    List<CloudflareDocument> documents, {
    required String entity,
  }) {
    final byUuid = <String, CloudflareDocument>{};
    final unkeyedDocuments = <CloudflareDocument>[];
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
    return <CloudflareDocument>[...byUuid.values, ...unkeyedDocuments];
  }

  /// $updatedAt هو حقل نظام في Appwrite يتوفر دائماً في كل مستند ويُحدَّث
  /// تلقائياً عند أي تعديل. نستخدمه كمرجع زمني موثوق لفحص التعارضات عندما
  /// يكون lastModified البعيد مفقوداً (وهو ما يحدث في بعض المجموعات مثل
  /// bookings حيث لا يُخزن lastModified في مخطط Appwrite).
  ///
  /// ✅ إصلاح جوهري: كما يُحدِّث `_maxUpdatedAtInPull` لتتبّع أقصى زمن خادم
  /// في كل دورة سحب — يُستخدم لاحقاً في `_updateLastPullTs` بدل `Time.nowEpoch()`.
  int? _extractUpdatedAtSec(CloudflareDocument doc) {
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
  /// 4. إذا كانا متزامنين (concurrent) → ⚠️ تعارض حقيقي!
  ///    → ✅ (وثيقة §7.5 — 2026-11-04) **Cloud Wins**: تُطبَّق نسخة Appwrite
  ///      كاملة — لا دمج حقول (أُزيل SmartConflictResolver من هذا المسار)
  ///      ولا LWW بالساعة؛ عمليات Outbox المحلية المتعارضة تُعلَّم
  ///      `superseded_by_cloud` ولا يُعاد رفعها، ويُسجّل التعارض في
  ///      sync_conflicts كأثر تشخيصي فقط.
  ///
  /// Vector Clock يكتشف التعارضات المتزامنة حتى لو كانت ساعات الأجهزة
  /// متطابقة أو متزامنة، لأنه يعتمد على العلاقة السببية وليس الزمن الفيزيائي.
  ///
  /// ✅ (2026-11-04) أثر الدمج القديم: كانت نتيجة الدمج تُطبَّق محلياً وتُرفع
  /// للسحابة (mergedData + pushedToRemote) — أُزيلت من هذا المسار؛ Cloud Wins
  /// يعني اعتماد السجل السحابي كاملاً دون كتابة مشتقة من نسخة الجهاز.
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
    // عندما يُنتج SmartConflictResolver بيانات مدمجة (3-way merge) ويضع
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
  /// **سلوك coalescing**: legacyOutboxDao.merge() يبحث عن سجل موجود لنفس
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
    await legacyOutboxDao.merge(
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
      final appliers = <String, Future<int> Function(List<CloudflareDocument>)>{
        'payments': _syncPayments,
        'salary_cycles': _syncSalaryCycles,
        'salary_payments': _syncSalaryPayments,
        'salary_carry_over_logs': _syncSalaryCarryOverLogs,
      };
      for (final entry in appliers.entries) {
        final List<PendingLinkRow> rows;
        try {
          rows = await _legacyPendingLinks.unresolved(entity: entry.key);
        } catch (e) {
          _logger.warning(
            '⚠️ قراءة pending_links لـ ${entry.key} فشلت: $e',
            tag: 'SYNC_PENDING',
          );
          continue;
        }
        if (rows.isEmpty) continue;

        final docs = <CloudflareDocument>[];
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
              await _legacyPendingLinks.markResolved(entry.key, row.localUuid);
            }
          } catch (_) {}
        }
      }
      return applied;
    } finally {
      _retryingPendingLinks = false;
    }
  }

  /// يعيد بناء CloudflareDocument من صف pending_links المحفوظ دائماً.
  ///
  /// $id = localUuid (هوية Appwrite المنطقية)، وdata = الـ payload الأصلي
  /// كما ورد من السحابة — تُعاد عبر نفس مسارات التطبيق (Cloud Wins
  /// داخلها يبقى ساريًا عبر _isRemoteDataNewer).
  CloudflareDocument _documentFromPendingRow(PendingLinkRow row) {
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
    return CloudflareDocument(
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
        'type': 'concurrent',
        'localVectorClock': localVc,
        'remoteVectorClock': remoteVc,
        'localLastModified': localLastModified,
        'remoteLastModified': remoteLastModified,
        'resolution':
            'LWW (remote=${remoteLastModified > localLastModified ? "wins" : "loses"})',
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
            ),
          );

      await database
          .into(database.syncConflicts)
          .insert(
            SyncConflictsCompanion.insert(
              logId: logId,
              targetTable: entity,
              uuid: uuid,
              resolution:
                  'LWW (remote=${remoteLastModified > localLastModified ? "wins" : "loses"})',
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

  Future<int> _syncBookings(List<CloudflareDocument> documents) async {
    if (documents.isEmpty) return 0;
    var processed = 0;
    final affectedRoomNumbers = <String>{};

    // ✅ (2026-11-02) مواءمة مع نمط باقي الكيانات (payments/debts/nights/
    // price_adjustments): تأجيل الحجوزات التي فشل تطبيقها بقيود FK/NOT NULL
    // (غرفة/أب مفقود) وإعادة محاولتها بعد اكتمال الدفعة — كان الكيان الوحيد
    // بلا هذا النمط، وفشلُ حجزٍ كان يُسجَّل تحذيراً فقط ثم يتقدّم مؤشر
    // المجموعة فوقه فلا يُسحب مرة أخرى أبداً (فقدان صامت دائم).
    final deferred = <CloudflareDocument>[];
    final failed = <String>[];

    // جسم تطبيق مستند حجز واحد — مشترك بين المرحلتين الأولى والثانية.
    Future<void> applyBookingDoc(CloudflareDocument doc) async {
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
        final isFrozenStay = BookingDerivedFieldsService.isFrozenCompletedStay(
          booking,
        );
        final isActive =
            StatusUtils.isActiveBooking(booking.status) &&
            (booking.actualCheckout == null || booking.actualCheckout!.isEmpty);

        if (isFrozenStay || isActive) {
          await _bookingsRepository.derivedFields.refreshForBookingId(
            booking.id,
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
  Future<int> syncBookingsForTesting(List<CloudflareDocument> documents) =>
      _syncBookings(documents);

  /// يختبر غلاف السحب الإنتاجي الذي يعزل السجلات القديمة بلا localUuid قبل
  /// تمريرها إلى محول الكيان. لا يستخدم `$id` كهوية ولا يغيّر payload.
  @visibleForTesting
  Future<int> applyPullDocumentsWithIdentityGuardForTesting({
    required String entity,
    required List<CloudflareDocument> documents,
    required Future<int> Function(List<CloudflareDocument>) apply,
  }) => _applyPullDocumentsWithIdentityGuard(entity, apply, documents);

  /// ✅ (2026-11-03) جسور اختبارية — نفس نمط [syncBookingsForTesting]:
  /// الكود الإنتاجي نفسه بلا محاكاة، لاختبار عقد «فشل تطبيق المستند لا
  /// يتخطاه المؤشر» المعمَّم على بقية الكيانات (انظر
  /// silent_loss_checkpoint_regression_test.dart).
  @visibleForTesting
  Future<int> syncBookingNotesForTesting(List<CloudflareDocument> documents) =>
      _syncBookingNotes(documents);

  @visibleForTesting
  Future<int> syncSalaryCyclesForTesting(List<CloudflareDocument> documents) =>
      _syncSalaryCycles(documents);

  /// ✅ (2026-11-03) جسور اختبارية — نفس نمط [syncBookingsForTesting]:
  /// الكود الإنتاجي نفسه بلا محاكاة، لتعميم عقد «فشل تطبيق المستند لا
  /// يتخطاه المؤشر» على الكيانات التسعة المتبقية (انظر
  /// silent_loss_remaining_entities_regression_test.dart).
  @visibleForTesting
  Future<int> syncExpensesForTesting(List<CloudflareDocument> documents) =>
      _syncExpenses(documents);

  @visibleForTesting
  Future<int> syncGuestInfosForTesting(List<CloudflareDocument> documents) =>
      _syncGuestInfos(documents);

  /// جسر بلا شبكة لاختبار رفع guest_infos من عنصر outbox عبر المعالج الفعلي.
  @visibleForTesting
  Future<bool> processGuestInfoEntryForTesting(OutboxData entry) =>
      _processGuestInfoEntry(entry);

  @visibleForTesting
  Future<int> syncBlacklistForTesting(List<CloudflareDocument> documents) =>
      _syncBlacklist(documents);

  @visibleForTesting
  Future<int> syncInventoryItemsForTesting(List<CloudflareDocument> documents) =>
      _syncInventoryItems(documents);

  @visibleForTesting
  Future<int> syncShiftNotesForTesting(List<CloudflareDocument> documents) =>
      _syncShiftNotes(documents);

  @visibleForTesting
  Future<int> syncCashTransactionsForTesting(List<CloudflareDocument> documents) =>
      _syncCashTransactions(documents);

  @visibleForTesting
  Future<int> syncPriceAdjustmentsForTesting(List<CloudflareDocument> documents) =>
      _syncPriceAdjustments(documents);

  @visibleForTesting
  Future<int> syncAuditLogsForTesting(List<CloudflareDocument> documents) =>
      _syncAuditLogs(documents);

  @visibleForTesting
  Future<int> syncPaymentVoidsForTesting(List<CloudflareDocument> documents) =>
      _syncPaymentVoids(documents);

  @visibleForTesting
  Future<int> syncPaymentsForTesting(List<CloudflareDocument> documents) =>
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

  Future<int> _syncExpenses(List<CloudflareDocument> documents) async {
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

  Future<int> _syncPayments(List<CloudflareDocument> documents) async {
    if (documents.isEmpty) return 0;
    documents = _collapseDuplicateRemoteDocuments(
      documents,
      entity: 'payments',
    );
    if (documents.isEmpty) return 0;
    var processed = 0;
    final deferred = <CloudflareDocument>[];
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
          await _legacyPendingLinks.recordUnresolved(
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
            await _legacyPendingLinks.recordUnresolved(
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

    for (final bookingId in affectedBookingIds) {
      try {
        await _bookingsRepository.derivedFields.refreshForBookingId(
          bookingId,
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

  Map<String, dynamic> _filterPayload(
    String collectionId,
    Map<String, dynamic> payload,
  ) {
    return AppwriteSyncUtils.filterPayloadForCollection(collectionId, payload);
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
      'rooms': CloudflareAppConfig.roomsCollectionId,
      'bookings': CloudflareAppConfig.bookingsCollectionId,
      'payments': CloudflareAppConfig.paymentsCollectionId,
      'expenses': CloudflareAppConfig.expensesCollectionId,
      'debts': CloudflareAppConfig.debtsCollectionId,
      'employees': CloudflareAppConfig.employeesCollectionId,
      'booking_notes': CloudflareAppConfig.bookingNotesCollectionId,
      'booking_nights': CloudflareAppConfig.bookingNightsCollectionId,
      'cash_transactions': CloudflareAppConfig.cashTransactionsCollectionId,
      'shift_notes': CloudflareAppConfig.shiftNotesCollectionId,
      'salary_cycles': CloudflareAppConfig.salaryCyclesCollectionId,
      'salary_payments': CloudflareAppConfig.salaryPaymentsCollectionId,
      'salary_withdrawals': CloudflareAppConfig.salaryWithdrawalsCollectionId,
      'guest_infos': CloudflareAppConfig.guestInfosCollectionId,
      'blacklist': CloudflareAppConfig.blacklistCollectionId,
      'booking_price_adjustments':
          CloudflareAppConfig.bookingPriceAdjustmentsCollectionId,
      'price_adjustments': CloudflareAppConfig.priceAdjustmentsCollectionId,
      'payment_voids': CloudflareAppConfig.paymentVoidsCollectionId,
      'salary_carry_over_logs': 'salary_carry_over_logs',
      'audit_logs': CloudflareAppConfig.auditLogsCollectionId,
      'app_users': CloudflareAppConfig.appUsersCollectionId,
      'inventory_items': CloudflareAppConfig.inventoryItemsCollectionId,
      'inventory_transactions':
          CloudflareAppConfig.inventoryTransactionsCollectionId,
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
  /// يُرجع: الحمولة النهائية للدفع، أو `null` = تعارض Cloud Wins —
  /// **تخطَّ الدفع** (العملية حُسمت لصالح السحابة).
  Future<Map<String, dynamic>?> _occCheckAndMerge({
    required String collectionId,
    required String documentId,
    required Map<String, dynamic> localPayload,
    required String entity,
  }) async {
    try {
      // 1) قراءة المستند البعيد
      final remoteDoc = await legacyCloudService.getDocument(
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
    } on CloudflareException catch (e) {
      // ✅ Sync Safety Fix (2026-08-10): تفريق صريح بين 404 وفشل شبكة.
      // 404 يعني أن المستند غير موجود → جديد → لا تعارض ممكن → متابعة الدفع.
      // أي خطأ آخر (شبكة، timeout، 500) → لا نعرف حالة الخادم →
      // نُعيد localPayload لكن نُسجل تحذيراً لأن قد يكون هناك تعارض غير مكتشف.
      if (e.code == 404) {
        // مستند جديد — سلوك متوقع
        return localPayload;
      }
      // فشل شبكة/قراءة — لا نعرف حالة الخادم الحقيقية
      _logger.warning(
        '⚠️ OCC check failed (network/error): entity=$entity, uuid=$documentId, '
        'code=${e.code}, message=${e.message} — proceeding with local payload '
        '(potential undetected conflict)',
        tag: 'OCC',
      );
      return localPayload;
    } catch (e) {
      // أخطاء غير CloudflareException (Dart exceptions)
      _logger.warning(
        '⚠️ OCC check failed (unexpected): entity=$entity, uuid=$documentId, '
        'error=$e — proceeding with local payload',
        tag: 'OCC',
      );
      return localPayload;
    }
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
        final payloadMap = jsonDecode(entry.payload) as Map<String, dynamic>;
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
      await legacyCloudService.upsertDocument(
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

  Future<int> _syncGuestInfos(List<CloudflareDocument> documents) async {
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
            legacyCloudService.deleteGuestInfo(entry.localUuid),
      );
    }
    final info = await _getGuestInfoByLocalUuid(entry.localUuid);
    if (info == null) {
      return _handleDeleteOp(
        entity: 'guest_infos',
        entry: entry,
        hardDeleteFallback: () =>
            legacyCloudService.deleteGuestInfo(entry.localUuid),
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
    await legacyCloudService.upsertDocument(
      collectionId: CloudflareAppConfig.guestInfosCollectionId,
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

  /// ✅ (المرحلة 0 — P0.2) جسر اختبار بلا شبكة لمسار سحب مسحوبات الرواتب.
  ///
  /// يُستخدم من test/services/phase0_data_integrity_test.dart لإثبات حذف
  /// "الطريقة 2" (مطابقة employeeId البعيد مع id محلي) — الكود الإنتاجي
  /// نفسه بلا محاكاة، تماماً كجسر applyBookingNightsForTesting.
  @visibleForTesting
  Future<int> syncSalaryWithdrawalsForTesting(
    List<CloudflareDocument> documents,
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

  Future<int> _syncSalaryWithdrawals(List<CloudflareDocument> documents) async {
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
    final docsByUuid = <String, CloudflareDocument>{};
    var dupCollapsed = 0;
    for (final doc in documents) {
      // Duplicate copies are filtered before the apply loop, but still count
      // toward the server watermark so the checkpoint never falls behind.
      _extractUpdatedAtSec(doc);
      final rawKey = (doc.data['localUuid']?.toString() ?? doc.$id);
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
            legacyCloudService.deleteSalaryWithdrawal(entry.localUuid),
      );
    }
    final withdrawal = await _getSalaryWithdrawalByLocalUuid(entry.localUuid);
    if (withdrawal == null) {
      return _handleDeleteOp(
        entity: 'salary_withdrawals',
        entry: entry,
        hardDeleteFallback: () =>
            legacyCloudService.deleteSalaryWithdrawal(entry.localUuid),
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
        await legacyCloudService.upsertEmployee(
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
    await legacyCloudService.upsertDocument(
      collectionId: CloudflareAppConfig.salaryWithdrawalsCollectionId,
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
            await legacyOutboxDao.merge(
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
    Expense expense,
  ) async {
    final payload = _expenseToRemote(expense);
    if (expense.relatedId != null &&
        _isSalaryExpenseType(expense.expenseType)) {
      final employee =
          await (database.select(database.employees)
                ..where((e) => e.id.equals(expense.relatedId!))
                ..limit(1))
              .getSingleOrNull();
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

  /// هل نوع المصروف مرتبط بالرواتب
  static bool _isSalaryExpenseType(String type) =>
      PayloadMapper.isSalaryExpenseType(type);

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
    Future<int> Function(List<CloudflareDocument>) apply,
    List<CloudflareDocument> documents,
  ) async {
    if (documents.isEmpty) return 0;

    final eligible = <CloudflareDocument>[];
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

  Future<BlacklistEntryRow?> _getBlacklistEntryByLocalUuid(String uuid) {
    return (database.select(database.blacklistEntries)
          ..where((t) => t.localUuid.equals(uuid))
          ..limit(1))
        .getSingleOrNull();
  }

  Future<bool> _processBlacklistEntry(OutboxData entry) async {
    if (entry.op == 'delete') {
      // ✅ Wave 5: durable tombstone
      return _handleDeleteOp(
        entity: 'blacklist',
        entry: entry,
        hardDeleteFallback: () =>
            legacyCloudService.deleteBlacklist(entry.localUuid),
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
            legacyCloudService.deleteBlacklist(entry.localUuid),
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
    await legacyCloudService.upsertBlacklist(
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
  Future<BlacklistEntryRow?> blacklistEntryByLocalUuidForTesting(String uuid) =>
      _getBlacklistEntryByLocalUuid(uuid);

  Future<int> _syncBlacklist(List<CloudflareDocument> documents) async {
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
            database.blacklistEntries,
          )..where((t) => t.localUuid.equals(localUuid))).getSingleOrNull();
          if (existing != null) {
            await (database.delete(
              database.blacklistEntries,
            )..where((t) => t.localUuid.equals(localUuid))).go();
          }
          processed++;
          continue;
        }

        // ✅ إصلاح حرج (audit agent-2): فحص _isRemoteDataNewer قبل الكتابة
        // المنطق السابق كان يستبدل السجل المحلي بغض النظر عن lastModified.
        // الآن نفحص أولاً: إذا كان المحلي أحدث، نتخطى (نحمي تعديلات المستخدم).
        final existingForCheck = await (database.select(
          database.blacklistEntries,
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

        final companion = BlacklistEntriesCompanion(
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
            database.blacklistEntries,
          )..where((t) => t.localUuid.equals(localUuid))).write(companion);
        } else {
          await database.into(database.blacklistEntries).insert(companion);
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

  String? get currentDeviceId => _currentDeviceId;

  Future<int> _syncInventoryItems(List<CloudflareDocument> documents) async {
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

  Future<int> _syncShiftNotes(List<CloudflareDocument> documents) async {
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

  Future<int> _syncBookingNotes(List<CloudflareDocument> documents) async {
    if (documents.isEmpty) return 0;
    var processed = 0;
    // ✅ (2026-11-03) درع فقدان صامت (تعميم عقد bookings — 724610cf):
    // مساران كانا يفقدان الملاحظة نهائياً:
    //   A) استثناء تطبيق يُبتلع بتحذير → المؤشر يتقدم فوق الملاحظة.
    //   B) BaseRepository.shouldSkip يُرجع -1 (حجز أب غير محلول) وكان
    //      يُتجاهل تماماً → المؤشر يتقدم فوق الملاحظة أيضاً.
    // الآن: كلا المسارين تأجيل، وبعد إعادة المحاولة أي فشل متبقٍ يرمي
    // StateError كي لا يتقدم مؤشر booking_notes فوقه (يُشفى عند وصول الحجز).
    final deferred = <CloudflareDocument>[];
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
  /// لا يُنشئ اتصالاً بالشبكة: المستندات تُولَّد محلياً (CloudflareDocument)
  /// وكل مسارات المُنشئ تعيينات حقول فقط (تم التحقق: CloudflareService
  /// المُنشئ فارغ، وcheckAndResolveConflict منطق CPU/DB بلا شبكة).
  @visibleForTesting
  Future<int> applyBookingNightsForTesting(List<CloudflareDocument> documents) =>
      _syncBookingNights(documents);

  Future<int> _syncBookingNights(List<CloudflareDocument> documents) async {
    if (documents.isEmpty) return 0;

    // ── المرحلة 1: الحالة المحلية لكل uuid (استعلام واحد) ──────────────────
    final uuids = documents
        .map((doc) => (doc.data['localUuid'] as String?) ?? doc.$id)
        .where((u) => u.isNotEmpty)
        .toList();
    if (uuids.isEmpty) return 0;

    final localState = await _bulkLoadNightsState(uuids);

    // ── المرحلة 2: فهرس الحجوزات (استعلام واحد → O(1) لكل ليلة) ──────────
    final resolver = _adapterRegistry.resolver;
    await resolver.buildBookingIndex();

    final appliedNotifications = <_LegacyRemoteRecordApplied>[];
    final deferred = <CloudflareDocument>[];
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
            _LegacyRemoteRecordApplied(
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
        for (final n in appliedNotifications) {
          await RemoteChangeNotificationService.instance
              .onRemoteRecordApplied(
                entity: n.entity,
                localUuid: n.localUuid,
                remoteDeviceId: n.remoteDeviceId,
                currentDeviceId: n.currentDeviceId,
                lastModified: n.lastModified,
              );
        }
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

    for (final bookingId in bookingIds) {
      try {
        await _bookingsRepository.derivedFields.refreshForBookingId(
          bookingId,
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

  Future<int> _syncCashTransactions(List<CloudflareDocument> documents) async {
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

  Future<int> _syncSalaryCycles(List<CloudflareDocument> documents) async {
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
          await _legacyPendingLinks.recordUnresolved(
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
            await _legacyPendingLinks.recordUnresolved(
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

  Future<int> _syncSalaryPayments(List<CloudflareDocument> documents) async {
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
          await _legacyPendingLinks.recordUnresolved(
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
            await _legacyPendingLinks.recordUnresolved(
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

  Future<int> _syncPriceAdjustments(List<CloudflareDocument> documents) async {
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
              final activeBookings =
                  await (database.select(database.bookings)
                        ..where((b) => b.roomNumber.equals(room.roomNumber))
                        ..where((b) => b.deletedAt.isNull())
                        ..where((b) => b.actualCheckout.isNull()))
                      .get();
              for (final booking in activeBookings) {
                await derivedFieldsService.refreshForBookingId(
                  booking.id,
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

  Future<int> _syncAuditLogs(List<CloudflareDocument> documents) async {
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

  Future<int> _syncPaymentVoids(List<CloudflareDocument> documents) async {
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

    for (final bookingId in affectedBookingIds) {
      try {
        await _bookingsRepository.derivedFields.refreshForBookingId(
          bookingId,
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
  Future<int> _syncSalaryCarryOverLogs(List<CloudflareDocument> documents) async {
    if (documents.isEmpty) return 0;
    var processed = 0;
    // ✅ (2026-11-03) درع فقدان صامت (تعميم عقد bookings — 724610cf):
    // المساران A (استثناء مبتلع) و B (‎-1 من shouldSkip يُتجاهل) يُزالان —
    // employeeId أب NOT NULL FK بلا طابور يتامى هنا.
    final deferred = <CloudflareDocument>[];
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
          await _legacyPendingLinks.recordUnresolved(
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
            await _legacyPendingLinks.recordUnresolved(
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

}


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

/// سجل إشعار تغيير بعيد مجمّع (نمط فرع الأداء) — يُفرَّغ عبر
/// onRemoteRecordApplied فردياً على واجهة هذا الفرع.
class _LegacyRemoteRecordApplied {
  final String entity;
  final String localUuid;
  final String remoteDeviceId;
  final String? currentDeviceId;
  final int? lastModified;

  const _LegacyRemoteRecordApplied({
    required this.entity,
    required this.localUuid,
    required this.remoteDeviceId,
    required this.currentDeviceId,
    required this.lastModified,
  });
}
