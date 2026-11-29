import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../utils/debug_log.dart';
import 'adapters/id_resolver.dart';
import 'appwrite_cache_manager.dart';
import 'appwrite_logger.dart';
import 'appwrite_sync_utils.dart';
import 'cloudflare_app_config.dart';
import 'cloudflare_config_manager.dart';
import 'cloudflare_error_handler.dart';
import 'cloudflare_health_checker.dart';
import 'cloudflare_network_helper.dart';
import 'cloudflare_sdk_compat.dart';
import 'secondary_cloudflare_config.dart';
import 'sync/blacklist_timestamp_compat.dart';
import 'sync_core/sync_pull_service.dart' show SyncPullService;
import 'sync_core/unified_pull_engine.dart' show UnifiedPullEngine;

/// خدمة Appwrite الأساسية - CRUD Operations
class CloudflareService {
  factory CloudflareService() => _instance;
  CloudflareService._internal();
  static final CloudflareService _instance = CloudflareService._internal();

  // ✅ إصلاح شاشة إعدادات Appwrite Cloud: ليست final — يجب السماح
  // بإعادة بناء العميل عند تغيير إعدادات الاتصال وقت التشغيل
  // (reconfigure) بدلاً من إبقاء العميل القديم حتى إعادة تشغيل التطبيق.
  late CloudflareClient _client;
  late CloudflareDatabases _databases;

  /// آخر إعدادات استُخدمت في بناء [_client] — لمقارنة reconfigureIfNeeded.
  Map<String, String>? _lastInitConfig;

  /// Cached secondary client & databases – lazily initialised on first failover call.
  CloudflareClient? _secondaryClient;
  CloudflareDatabases? _secondaryDatabases;

  CloudflareDatabases get _secondaryDb {
    if (_secondaryClient == null) {
      _secondaryClient = CloudflareClient()
        ..setEndpoint(SecondaryCloudflareConfig.endpoint)
        ..setProject(SecondaryCloudflareConfig.projectId)
        ..setSelfSigned();
      final apiKey = SecondaryCloudflareConfig.apiKey;
      if (apiKey.isNotEmpty) {
        _secondaryClient!.addHeader('X-Cloudflare-Key', apiKey);
      }
      _secondaryDatabases = CloudflareDatabases(_secondaryClient!);
    }
    return _secondaryDatabases!;
  }

  /// Invalidate the cached secondary client so it is re-created on next access.
  /// Call this when the secondary configuration changes at runtime.
  void invalidateSecondaryClient() {
    _secondaryClient = null;
    _secondaryDatabases = null;
  }

  final _logger = AppwriteLogger();
  // ignore: unused_field
  final _errorHandler = CloudflareErrorHandler();
  final _cache = AppwriteCacheManager();

  /// ✅ (2026-08-31) تقليل السحب على مستوى السجل — مراقب نجاح الرفع.
  ///
  /// يُستدعى بعد نجاح أي upsert على الكولكشن الأساسي (كل مسارات الرفع
  /// تمر عبر [_upsertDocumentInternal]). الاستخدام: تسجيل `$updatedAt`
  /// المعاد من الخادم في sync_remote_meta (تحصين ضد echo السحب — السجل
  /// الذي دفعناه للتو يصبح "مُحكَماً عليه" محلياً فلا يُنزَّل في الدورة
  /// التالية). يجب ألا يرمي المراقب أبداً — خدمة الشبكة تلتقط أي استثناء
  /// منه ولن تؤثر على دلالات الرفع.
  void Function(String collectionId, CloudflareDocument document)?
  onDocumentUpserted;
  final _networkHelper = CloudflareNetworkHelper();

  /// ✅ جديد: getter لكشف حالة الـ circuit breaker من خارج الخدمة.
  /// يُستخدم من AppwriteSyncManager لإيقاف push phase فوراً عند تفعّل
  /// الـ circuit breaker بسبب تكرار أخطاء 429 (rate limit).
  CloudflareNetworkHelper get networkHelper => _networkHelper;

  bool _initialized = false;

  /// Getter للوصول إلى CloudflareClient من الخارج إذا لزم الأمر
  CloudflareClient get client => _client;
  CloudflareDatabases get databases => _databases;

  /// التهيئة الأولية
  Future<void> initialize() async {
    if (_initialized) {
      return;
    }

    final endpoint = CloudflareConfigManager.endpoint;
    final projectId = CloudflareConfigManager.projectId;
    final apiKey = CloudflareConfigManager.apiKey;

    _client = CloudflareClient().setEndpoint(endpoint).setProject(projectId);
    if (apiKey.isNotEmpty) {
      _client.addHeader('X-Cloudflare-Key', apiKey);
    }

    // إزالة selfSigned في الإنتاج، مفيدة للتطوير
    // _client.setSelfSigned(status: true);

    _databases = CloudflareDatabases(_client);
    _initialized = true;
    _lastInitConfig = Map<String, String>.from(
      CloudflareConfigManager.currentConfig,
    );
    _logger.info('CloudflareService initialized', tag: 'INIT');
  }

  /// ✅ إعادة بناء العميل بالإعدادات الفعّالة الحالية.
  ///
  /// يُستدعى بعد حفظ/إعادة تعيين إعدادات الاتصال من شاشة إعدادات
  /// Appwrite Cloud حتى تُطبَّق القيم الجديدة فوراً على كل عمليات
  /// القراءة/الكتابة/المزامنة — دون الحاجة لإغلاق التطبيق وإعادة فتحه.
  /// (قبل هذا الإصلاح كان العميل singleton بـ late final يُبنى مرة
  /// واحدة فقط، فكان زر «اختبار الاتصال» يفحص الإعدادات القديمة
  /// والشاشة تعرض «غير متصل» رغم صحة القيم الجديدة المحفوظة).
  Future<void> reconfigure() async {
    _initialized = false;
    invalidateSecondaryClient();
    await initialize();
    _logger.info(
      'CloudflareService reconfigured → ${CloudflareConfigManager.endpoint} / '
      '${CloudflareConfigManager.projectId}',
      tag: 'INIT',
    );
  }

  /// يعيد بناء العميل فقط إذا كانت الإعدادات الفعّالة مختلفة عن
  /// الإعدادات التي بُني بها العميل الحالي. آمن للاستدعاء المتكرر.
  Future<void> reconfigureIfNeeded() async {
    final current = CloudflareConfigManager.currentConfig;
    if (!_initialized ||
        _lastInitConfig == null ||
        !_sameConfig(_lastInitConfig!, current)) {
      await reconfigure();
    }
  }

  bool _sameConfig(Map<String, String> a, Map<String, String> b) {
    if (a.length != b.length) return false;
    for (final entry in a.entries) {
      if (b[entry.key] != entry.value) return false;
    }
    return true;
  }

  Future<void> _ensureInitialized() async {
    if (!_initialized) {
      await initialize();
      // أو رمي استثناء إذا كان يجب أن تكون مهيأة مسبقاً
      // throw Exception('CloudflareService not initialized');
    }
  }

  // ---------------------------------------------------------------------------
  // Generic Helpers
  // ---------------------------------------------------------------------------

  /// ✅ (2026-08-31) كشف أسلوب استعلام Appwrite بصيغتيه:
  /// - SDK الحديث (≥21) يُسلسل الاستعلام JSON:
  ///   `{"method":"greaterThan","attribute":"$updatedAt",...}`
  /// - الصيغة القديمة: `greaterThan("attr", ...)`.
  ///
  /// أي فحص نصي بصيغة واحدة فقط كان يفشل صامتاً على الصيغة الأخرى —
  /// (لاحقة تشخيص "Fetched total" كانت تُبلغ false/false/false دائماً).
  static bool queryHasMethod(String query, String method) {
    if (query.startsWith('{')) {
      try {
        final decoded = jsonDecode(query);
        return decoded is Map && decoded['method'] == method;
      } catch (_) {
        return false;
      }
    }
    return query.startsWith('$method(');
  }

  /// دالة مساعدة عامة لإضافة CloudflareQuery للصفحات
  List<String> _applyPagingQueries(
    List<String> baseQueries, {
    required int limit,
    required int offset,
  }) {
    final effectiveQueries = List<String>.from(baseQueries);

    // التحقق من وجود Limit/Offset مسبقاً لتجنب التكرار
    // ✅ (2026-08-31) عبر queryHasMethod — الصيغة JSON للـ SDK الحديث لم تكن
    // تُكتشف بـ startsWith فكان يُضاف limit() مكرر لمن مرّر حداً مسبقاً.
    final hasLimit = effectiveQueries.any((q) => queryHasMethod(q, 'limit'));
    final hasOffset = effectiveQueries.any((q) => queryHasMethod(q, 'offset'));

    if (!hasLimit) {
      effectiveQueries.add(CloudflareQuery.limit(limit));
    }
    if (offset > 0 && !hasOffset) {
      effectiveQueries.add(CloudflareQuery.offset(offset));
    }

    return effectiveQueries;
  }

  Future<List<CloudflareDocument>> _listAllDocumentsInternal({
    required String collectionId,
    required List<String> queries,
    bool useCache = true,
    bool useRetry = true,
    int? maxRecords,
  }) async {
    // ✅ Manual failover: if active, read from Secondary instead of Primary
    // This covers all entity reads (listRooms, listBookings, listPayments, etc.)
    if (SecondaryCloudflareConfig.isFailoverActive &&
        SecondaryCloudflareConfig.isPullEnabled &&
        SecondaryCloudflareConfig.isEnabled &&
        SecondaryCloudflareConfig.isConfigured) {
      dlog('🔄 [Failover] Manual failover active — reading from Secondary');
      return _listFromSecondary(collectionId, queries);
    }

    final cacheKey = '${collectionId}_${queries.join('_')}_all';
    if (useCache) {
      final cached = _cache.get<List<CloudflareDocument>>(cacheKey);
      if (cached != null) {
        _logger.debug('Cache hit for $cacheKey', tag: 'CACHE');
        return cached;
      }
    }

    final allDocuments = <CloudflareDocument>[];
    const pageSize = CloudflareAppConfig.maxPageSize;
    // ✅ P1-4 fix: cursor pagination بدل offset لمنع إسقاط/تكرار السجلات
    String? cursorAfterId;

    try {
      while (true) {
        final pagedQueries = List<String>.from(queries);
        // ✅ P1-4: ترتيب ثابت بـ $id لضمان ترقيم مؤشّري حتمي.
        // ⚠️ إصلاح (PR #451 r3521832510): يجب إضافة orderAsc على كل صفحة،
        // ليس فقط الأولى. cursor pagination يتطلب ترتيباً متطابقاً عبر
        // جميع الصفحات وإلا فاشل Appwrite بـ "cursor requires consistent
        // sort order" أو يُرجع نتائج خاطئة. pagedQueries يُعاد بناؤه
        // من queries (بدون الترتيب) في كل تكرار، لذا يجب إعادة إضافته.
        pagedQueries.add(CloudflareQuery.orderAsc(r'$id'));
        pagedQueries.add(CloudflareQuery.limit(pageSize));
        // ✅ P1-4: استخدام cursorAfter بدل offset
        if (cursorAfterId != null) {
          pagedQueries.add(CloudflareQuery.cursorAfter(cursorAfterId));
        }

        Future<List<CloudflareDocument>> performOperation() async {
          // ignore: deprecated_member_use
          final documentList = await _databases.listDocuments(
            databaseId: CloudflareConfigManager.databaseId,
            collectionId: collectionId,
            queries: pagedQueries,
          );
          return documentList.documents;
        }

        final pageDocs = useRetry
            ? await _networkHelper.withRetryAndTimeout(
                operation: performOperation,
                operationName: 'listDocuments($collectionId)',
                timeout: CloudflareAppConfig.longTimeout,
              )
            : await _networkHelper.withTimeout(
                operation: performOperation,
                operationName: 'listDocuments($collectionId)',
                timeout: CloudflareAppConfig.longTimeout,
              );

        if (pageDocs.isEmpty) {
          break;
        }

        allDocuments.addAll(pageDocs);

        // ✅ قطع عند بلوغ maxRecords (مثلاً السحب الأولي لـ booking_nights)
        if (maxRecords != null && allDocuments.length >= maxRecords) {
          if (allDocuments.length > maxRecords) {
            allDocuments.removeRange(maxRecords, allDocuments.length);
          }
          break;
        }

        if (pageDocs.length < pageSize) {
          break;
        }

        // ✅ P1-4: تحديث المؤشّر بآخر $id في الصفحة
        cursorAfterId = pageDocs.last.$id;
      }
    } catch (primaryError) {
      // ✅ Failover: إذا فشل Primary و Secondary مُفعّل للسحب (Pull)، نقرأ منه
      if (SecondaryCloudflareConfig.isEnabled &&
          SecondaryCloudflareConfig.isPullEnabled &&
          SecondaryCloudflareConfig.isConfigured) {
        dlog(
          () =>
              '🔄 [Failover] Primary listDocuments failed ($primaryError), '
              'falling back to Secondary for $collectionId',
        );
        try {
          final secondaryDocs = await _listFromSecondary(collectionId, queries);
          // نضع النتيجة في الكاش لتفادي إعادة Failover المتكرر
          if (useCache) {
            _cache.set(
              cacheKey,
              secondaryDocs,
              ttl: CloudflareAppConfig.cacheExpiry,
            );
          }
          return secondaryDocs;
        } catch (secondaryError) {
          dlog(
            () =>
                '❌ [Failover] Secondary also failed for $collectionId: $secondaryError',
          );
          // نرمي خطأ Primary الأصلي لأنه المصدر الرئيسي
          rethrow;
        }
      }
      rethrow;
    }

    if (useCache) {
      _cache.set(cacheKey, allDocuments, ttl: CloudflareAppConfig.cacheExpiry);
    }

    // ✅ (2026-08-31) سجل مُعرِّف ذاتياً — يفرّق بين ثلاثة أنماط قراءة كي
    // لا يُفهم "Fetched total N documents" على أنه سحب كامل خطأً:
    //  metadataOnly=true  → $id+$updatedAt فقط (~100 بايت/صف، مسار metadata-first)
    //  byIds=true         → جلب بالمعرّفات (المتغيّر فعلاً بعد المقارنة)
    //  deltaWindow=true   → فلتر $updatedAt > مؤشر (دلتا حقيقية)
    //  كلهما false        → قراءة كاملة بلا فلتر (تهيئة/استعادة فقط)
    // ✅ (2026-08-31) الكشف عبر queryHasMethod — SDK 21 يُسلسل الاستعلامات
    // JSON فكانت startsWith('greaterThan(') لا تطابق أبداً وكل الأنماط
    // تُبلغ false.
    final isMetadataOnly = queries.any((q) => queryHasMethod(q, 'select'));
    final isByIds =
        !isMetadataOnly &&
        queries.any((q) => queryHasMethod(q, 'equal') && q.contains(r'$id'));
    final isDeltaWindow = queries.any(
      (q) => queryHasMethod(q, 'greaterThan') && q.contains(r'$updatedAt'),
    );
    _logger.info(
      'Fetched total ${allDocuments.length} documents from $collectionId '
      '(metadataOnly=$isMetadataOnly, byIds=$isByIds, deltaWindow=$isDeltaWindow)',
      tag: 'CRUD',
    );
    return allDocuments;
  }

  // ════════════════════════════════════════════════════════════════════
  // ✅ Failover: قراءة من Secondary عند فشل Primary
  // ════════════════════════════════════════════════════════════════════
  //
  // عند تعطل Primary (شبكة/خادم)، نقرأ تلقائياً من Secondary (إذا كان
  // متاحاً). هذا يضمن استمرارية عمل التطبيق حتى أثناء انقطاع Primary.
  //
  // الكتابة (push) تظل تعمل عبر outbox — السجلات تُحفظ محلياً وتُرفع
  // للوجهتين عند توفّرهما. لا حاجة لـ failover في الكتابة.

  /// يقرأ مستندات من Primary، وإذا فشل يقرأ من Secondary (Failover)
  ///
  /// [collectionId] — معرف الـ collection
  /// [queries] — استعلامات Appwrite
  /// [useCache] — استخدام الكاش (يفضّل تعطيله عند الحاجة لبيانات حديثة)
  /// [healthState] — حالة الوجهتين (إن وُجدت) لتخطّي Primary إذا كان معطّلاً
  Future<List<CloudflareDocument>> listDocumentsWithFailover({
    required String collectionId,
    required List<String> queries,
    bool useCache = true,
    AppwriteHealthState? healthState,
  }) async {
    // ✅ الفحص يتم في _listAllDocumentsInternal مسبقاً
    try {
      return await _listAllDocumentsInternal(
        collectionId: collectionId,
        queries: queries,
        useCache: useCache,
      );
    } catch (e) {
      // إذا فشل Primary و Secondary متاح، نقرأ منه
      if (SecondaryCloudflareConfig.isEnabled &&
          SecondaryCloudflareConfig.isConfigured) {
        dlog(
          () => '⚠️ [Failover] Primary failed ($e), falling back to Secondary',
        );
        return _listFromSecondary(collectionId, queries);
      }
      rethrow;
    }
  }

  /// يقرأ مستند واحد من Primary، وإذا فشل يقرأ من Secondary
  Future<CloudflareDocument> getDocumentWithFailover({
    required String collectionId,
    required String documentId,
    AppwriteHealthState? healthState,
  }) async {
    await _ensureInitialized();

    // ✅ إذا كان المستخدم قد فعل Failover يدوياً، نقرأ مباشرة من Secondary
    if (SecondaryCloudflareConfig.isFailoverActive &&
        SecondaryCloudflareConfig.isPullEnabled &&
        SecondaryCloudflareConfig.isEnabled &&
        SecondaryCloudflareConfig.isConfigured) {
      dlog(
        '🔄 [Failover] Manual failover active — reading from Secondary for getDocument',
      );
      return _getFromSecondary(collectionId, documentId);
    }

    // إذا كانت حالة Primary معروفة بأنها معطّلة، نقرأ مباشتاً من Secondary
    if (healthState != null &&
        healthState.shouldFailover &&
        SecondaryCloudflareConfig.isEnabled &&
        SecondaryCloudflareConfig.isConfigured) {
      return _getFromSecondary(collectionId, documentId);
    }

    try {
      // ignore: deprecated_member_use
      return await _databases.getDocument(
        databaseId: CloudflareConfigManager.databaseId,
        collectionId: collectionId,
        documentId: documentId,
      );
    } catch (e) {
      if (SecondaryCloudflareConfig.isEnabled &&
          SecondaryCloudflareConfig.isConfigured) {
        dlog(
          () =>
              '⚠️ [Failover] getDocument Primary failed ($e), falling back to Secondary',
        );
        return _getFromSecondary(collectionId, documentId);
      }
      rethrow;
    }
  }

  /// قراءة مستندات من Secondary مباشرة
  Future<List<CloudflareDocument>> _listFromSecondary(
    String collectionId,
    List<String> queries,
  ) async {
    final db = _secondaryDb;

    final allDocuments = <CloudflareDocument>[];
    int pageOffset = 0;
    const pageSize = CloudflareAppConfig.maxPageSize;

    while (true) {
      final pagedQueries = _applyPagingQueries(
        queries,
        limit: pageSize,
        offset: pageOffset,
      );
      final result = await db
          // ignore: deprecated_member_use
          .listDocuments(
            databaseId: SecondaryCloudflareConfig.databaseId,
            collectionId: collectionId,
            queries: pagedQueries,
          )
          .timeout(const Duration(seconds: 30));
      if (result.documents.isEmpty) break;
      allDocuments.addAll(result.documents);
      if (result.documents.length < pageSize) break;
      pageOffset += pageSize;
    }
    return allDocuments;
  }

  /// قراءة مستند واحد من Secondary مباشرة
  Future<CloudflareDocument> _getFromSecondary(
    String collectionId,
    String documentId,
  ) async {
    final db = _secondaryDb;
    // ignore: deprecated_member_use
    return db.getDocument(
      databaseId: SecondaryCloudflareConfig.databaseId,
      collectionId: collectionId,
      documentId: documentId,
    );
  }

  Future<int> deleteAllDocuments({
    required String collectionId,
    List<String>? queries,
  }) async {
    await _ensureInitialized();

    try {
      final documents = await listAllDocuments(
        collectionId: collectionId,
        queries: queries,
        useCache: false,
      );

      var deleted = 0;
      for (final doc in documents) {
        try {
          await _networkHelper.withRetryAndTimeout(
            // ignore: deprecated_member_use
            operation: () => _databases.deleteDocument(
              databaseId: CloudflareConfigManager.databaseId,
              collectionId: collectionId,
              documentId: doc.$id,
            ),
            operationName: 'deleteDocument($collectionId)',
          );
          deleted++;
        } catch (e) {
          _logger.warning(
            'Failed to delete document ${doc.$id} from $collectionId',
            error: e,
            tag: 'CRUD',
          );
        }
      }
      return deleted;
    } catch (e) {
      _logger.error(
        'Failed to delete all documents from $collectionId',
        error: e,
        tag: 'CRUD',
      );
      rethrow;
    }
  }

  Future<List<CloudflareDocument>> listAllDocuments({
    required String collectionId,
    List<String>? queries,
    bool useCache = true,
  }) async {
    await _ensureInitialized();
    final effectiveQueries = queries ?? const <String>[];
    if (!useCache) {
      return _listAllDocumentsInternal(
        collectionId: collectionId,
        queries: effectiveQueries,
        useCache: false,
      );
    }

    final cacheKey = '${collectionId}_${effectiveQueries.join('_')}_all';
    return _cache.getOrLoad<List<CloudflareDocument>>(
      cacheKey,
      () => _listAllDocumentsInternal(
        collectionId: collectionId,
        queries: effectiveQueries,
        // getOrLoad هو المالك الوحيد لقراءة/كتابة Cache في هذا المسار،
        // لذلك لا نخزن الاستجابة مرتين ولا نكرر الطلب الجاري.
        useCache: false,
      ),
    );
  }

  /// استخراج اسم السمة غير المعروفة من خطأ Appwrite (إن وُجد).
  ///
  /// عند إرسال حقل غير موجود في مخطط Appwrite تُعيد الخدمة:
  ///   document_invalid_structure: Unknown attribute: "X" (400)
  /// نلتقط اسم الحقل "X" لإزالته ثم إعادة المحاولة، بدل فشل السجل كاملاً.
  /// يُعيد null إذا لم يكن الخطأ من هذا النوع.
  static final RegExp _unknownAttrPattern = RegExp(
    r'Unknown attribute:\s*"([^"]+)"',
  );

  String? _extractUnknownAttribute(CloudflareException e) {
    final type = e.type ?? '';
    final msg = e.message ?? e.toString();
    final isStructureError =
        e.code == 400 &&
        (type.contains('document_invalid_structure') ||
            msg.contains('Invalid document structure') ||
            msg.contains('Unknown attribute'));
    if (!isStructureError) return null;
    final match = _unknownAttrPattern.firstMatch(msg);
    return match?.group(1);
  }

  /// غلاف عام حول عملية الرفع الفعلية يجعل المزامنة صامدة أمام انحراف
  /// المخطط بين التطبيق و Appwrite Cloud: إذا رفض الخادم حقلاً غير معروف
  /// (Unknown attribute)، نُزيل ذلك الحقل فقط ونعيد المحاولة — فبدل أن
  /// يفشل السجل بالكامل، يُرفَع بباقي الحقول الصحيحة.
  Future<CloudflareDocument> _upsertDocumentInternal({
    required String collectionId,
    required String documentId,
    required Map<String, dynamic> data,
  }) async {
    // حماية نقل أخيرة: لا نسمح لساعة متجهة مركبة أو تالفة بأن تصل إلى SDK.
    var workingData = AppwriteSyncUtils.normalizeVectorClockInPayload(data);
    // ✅ سياسة "المستند بشرطات": نطبّع المعرّف إلى الصيغة القانونية (بشرطات)
    //    عبر IdResolver.normalizeUuid قبل أي عملية، فلا نكتب مستنداً بلا شرطات.
    final canonicalId = IdResolver.normalizeUuid(documentId);
    // حد أعلى للمحاولات = عدد الحقول (كل محاولة تُزيل حقلاً واحداً على الأكثر).
    final maxRetries = workingData.length + 1;
    for (var attempt = 0; ; attempt++) {
      try {
        final doc = await _upsertDocumentOnce(
          collectionId: collectionId,
          documentId: canonicalId,
          data: workingData,
        );
        // ✅ (2026-08-31) إشعار مراقب نجاح الرفع (echo immunization).
        // الالتقاط هنا عمداً: فشل المراقب (تشخيص/تحسين) لا يُفسد أبداً
        // دلالات رفع نجح فعلاً على الخادم.
        final observer = onDocumentUpserted;
        if (observer != null) {
          try {
            observer(collectionId, doc);
          } catch (_) {}
        }
        return doc;
      } on CloudflareException catch (e) {
        final unknownAttr = _extractUnknownAttribute(e);
        if (unknownAttr != null &&
            workingData.containsKey(unknownAttr) &&
            attempt < maxRetries) {
          workingData = Map<String, dynamic>.from(workingData)
            ..remove(unknownAttr);
          _logger.warning(
            '⚠️ حقل غير معروف في مخطط Appwrite — تمت إزالته وإعادة المحاولة: '
            '$collectionId.$unknownAttr (شغّل unified_appwrite_setup.js '
            'لإضافته إلى المخطط)',
            tag: 'SCHEMA_DRIFT',
          );
          continue;
        }
        rethrow;
      }
    }
  }

  Future<CloudflareDocument> _upsertDocumentOnce({
    required String collectionId,
    required String documentId,
    required Map<String, dynamic> data,
  }) async {
    final dbId = CloudflareConfigManager.databaseId;

    bool isNotFound(CloudflareException e) =>
        e.code == 404 ||
        (e.type ?? '').contains('document_not_found') ||
        e.toString().contains('document_not_found');

    bool isAlreadyExists(CloudflareException e) =>
        e.code == 409 ||
        (e.type ?? '').contains('document_already_exists') ||
        (e.type ?? '').contains('conflict') ||
        e.toString().contains('document_already_exists');

    bool isRateLimit(CloudflareException e) =>
        e.code == 429 ||
        (e.type ?? '').contains('rate_limit') ||
        (e.type ?? '').contains('general_rate_limit_exceeded') ||
        e.toString().contains('429') ||
        e.toString().contains('rate limit');

    // ✅ إصلاح حرج (2026-06-28): معالجة مستندات بـ ID بدون شرطات
    //
    // بعض المستندات القديمة خُزّنت في Appwrite بـ ID بدون شرطات:
    //   0ac7942fd83e4081934815e60752b560  (32 حرف متصل)
    // بينما التطبيق يرسل:
    //   0ac7942f-d83e-4081-9348-15e60752b560  (UUID قياسي بشرطات)
    //
    // النتيجة:
    //   updateDocument(with-dashes) → 404
    //   createDocument(with-dashes) → 409 (ID محجوز!)
    //
    // الحل: نولّد الصيغة البديلة للـ ID ونجرّبها إذا فشلت الأولى.
    final altDocumentId = documentId.contains('-')
        ? documentId.replaceAll('-', '') // إزالة الشرطات
        : ''; // ID أصلاً بدون شرطات — لا بديل

    // مساعد لتنفيذ updateDocument بـ ID محدد
    // ✅ إصلاح إرهاق 429 (2026-07-22): probe=true → محاولة واحدة فقط (كشف وجود
    //    سريع). المستندات الجديدة تُرجع 404 حتماً، فلا داعي لاستهلاك 2×60s على
    //    إعادة محاولات 429 قبل الانتقال للإنشاء. الكتابة الفعلية تبقى بكامل المحاولات.
    Future<CloudflareDocument> doUpdate(
      String id, {
      bool suppressErrorLog = false,
      bool probe = false,
    }) async {
      return _networkHelper.withRetryAndTimeout(
        operation: () =>
            // ignore: deprecated_member_use
            _databases.updateDocument(
              databaseId: dbId,
              collectionId: collectionId,
              documentId: id,
              data: data,
            ),
        operationName: 'updateDocument',
        suppressErrorLog: suppressErrorLog,
        maxRetries: probe ? 1 : null,
      );
    }

    // مساعد لتنفيذ createDocument
    Future<CloudflareDocument> doCreate() async {
      return _networkHelper.withRetryAndTimeout(
        operation: () =>
            // ignore: deprecated_member_use
            _databases.createDocument(
              databaseId: dbId,
              collectionId: collectionId,
              documentId: documentId,
              data: data,
            ),
        operationName: 'createDocument',
        suppressErrorLog: true,
      );
    }

    // ─── الخطوة 1: updateDocument بالـ ID الأصلي (بالشرطات) — probe ───
    // ✅ معالجة 429: محاولة كشف واحدة؛ على المستندات الجديدة يُرجع 404 سريعاً
    //    فننتقل للإنشاء بدل استهلاك 2×60s على إعادة محاولات 429.
    try {
      return await doUpdate(documentId, suppressErrorLog: true, probe: true);
    } on CloudflareException catch (updateError) {
      if (isRateLimit(updateError)) {
        dlog(
          () =>
              '⚠️ primary_upsert: 429 on update $documentId — waiting 65s then create',
        );
        await Future<void>.delayed(const Duration(seconds: 65));
        // انتقل مباشرة للخطوة 2 (create)
      } else if (!isNotFound(updateError)) {
        if (isAlreadyExists(updateError)) {
          try {
            return await doCreate();
          } on CloudflareException catch (e2) {
            if (isAlreadyExists(e2)) {
              try {
                return await doUpdate(documentId);
              } catch (e3) {
                rethrow;
              }
            }
            rethrow;
          }
        }
        rethrow;
      }
      // 404 — متوقع للسجلات الجديدة أو المستندات بدون شرطات
    }

    // ─── الخطوة 1.5: قبل الإنشاء، جرّب تحديث الـ ID البديل (بدون شرطات) ───
    //
    // ✅ إصلاح جذري للتكرار: المستند قد يكون موجودًا بصيغة بدون شرطات فقط.
    // في هذه الحالة update(بشرطات) يعطي 404 ثم create(بشرطات) ينجح
    // فتُنشأ نسخة مكررة (نفس UUID بصيغتين). لذا نحدّث المستند البديل في مكانه
    // إن وُجد، ونتجنّب الإنشاء المكرر تمامًا.
    if (altDocumentId.isNotEmpty) {
      try {
        return await doUpdate(
          altDocumentId,
          suppressErrorLog: true,
          probe: true,
        );
      } on CloudflareException catch (altError) {
        if (!isNotFound(altError)) {
          rethrow; // خطأ آخر غير 404
        }
        // 404 على البديل أيضًا — المستند غير موجود بأي صيغة → ننتقل للإنشاء
      }
    }

    // ─── الخطوة 2: createDocument ───
    try {
      return await doCreate();
    } on CloudflareException catch (createError) {
      if (isAlreadyExists(createError)) {
        // ─── الخطوة 3: create فشل بـ 409 → المستند موجود بـ ID مختلف ───
        //
        // ✅ إصلاح (2026-06-28): تجربة ID البديل فقط — بلا حذف/ترحيل
        //
        // الدرس السابق: الترحيل الذاتي (delete + create) كان يخاطر بحذف
        // بيانات من Appwrite Cloud إذا فشل create بعد delete.
        // بدلاً من ذلك: نجرب updateDocument بالـ ID البديل (بدون شرطات).
        // إذا نجح → البيانات محدّثة في مكانها الصحيح.
        // إذا فشل → السجل يبقى في outbox لإعادة المحاولة. لا حذف.

        if (altDocumentId.isNotEmpty) {
          try {
            _logger.debug(
              'upsert: trying alt ID (no dashes): $altDocumentId',
              tag: 'UPSERT',
            );
            return await doUpdate(altDocumentId, suppressErrorLog: true);
          } on CloudflareException catch (altError) {
            if (!isNotFound(altError)) {
              rethrow; // خطأ آخر غير 404
            }
            // 404 على ID البديل — المستند موجود بصيغة أخرى أو مشكلة في DB
          }
        }

        // محاولة أخيرة: updateDocument بالـ ID الأصلي
        try {
          return await doUpdate(documentId, suppressErrorLog: true);
        } on CloudflareException catch (finalErr) {
          if (isNotFound(finalErr)) {
            _logger.warning(
              '⚠️ upsert: document exists (409) but unreachable by any ID format. '
              'collection=$collectionId, docId=$documentId',
              tag: 'UPSERT',
            );
          }
          rethrow;
        }
      }
      // create فشل بخطأ آخر (وليس 409)
      _logger.error(
        'upsert: createDocument failed. '
        'collection=$collectionId, docId=$documentId. Error: $createError',
        tag: 'UPSERT',
      );
      rethrow;
    }
  }

  Future<void> _deleteDocumentInternal({
    required String collectionId,
    required String documentId,
  }) async {
    try {
      await _networkHelper.withRetryAndTimeout(
        // ignore: deprecated_member_use
        operation: () => _databases.deleteDocument(
          databaseId: CloudflareConfigManager.databaseId,
          collectionId: collectionId,
          documentId: documentId,
        ),
        operationName: 'deleteDocument',
      );
    } on CloudflareException catch (e) {
      if (e.code == 404) {
        // Already deleted, ignore
        return;
      }
      rethrow;
    }
  }

  // ---------------------------------------------------------------------------
  // Specific Entity Operations
  // ---------------------------------------------------------------------------

  // Rooms
  Future<List<CloudflareDocument>> listRooms({
    List<String>? queries,
    bool useCache = true,
  }) async {
    await _ensureInitialized();
    return _listAllDocumentsInternal(
      collectionId: CloudflareAppConfig.roomsCollectionId,
      queries: queries ?? [],
      useCache: useCache,
    );
  }

  Future<CloudflareDocument> upsertRoom(
    String documentId,
    Map<String, dynamic> data,
  ) async {
    await _ensureInitialized();
    return _upsertDocumentInternal(
      collectionId: CloudflareAppConfig.roomsCollectionId,
      documentId: documentId,
      data: data,
    );
  }

  Future<void> deleteRoom(String documentId) async {
    await _ensureInitialized();
    return _deleteDocumentInternal(
      collectionId: CloudflareAppConfig.roomsCollectionId,
      documentId: documentId,
    );
  }

  // Bookings
  Future<List<CloudflareDocument>> listBookings({
    List<String>? queries,
    bool useCache = true,
  }) async {
    await _ensureInitialized();
    return _listAllDocumentsInternal(
      collectionId: CloudflareAppConfig.bookingsCollectionId,
      queries: queries ?? [],
      useCache: useCache,
    );
  }

  Future<CloudflareDocument> upsertBooking(
    String documentId,
    Map<String, dynamic> data,
  ) async {
    await _ensureInitialized();
    return _upsertDocumentInternal(
      collectionId: CloudflareAppConfig.bookingsCollectionId,
      documentId: documentId,
      data: data,
    );
  }

  Future<void> deleteBooking(String documentId) async {
    await _ensureInitialized();
    return _deleteDocumentInternal(
      collectionId: CloudflareAppConfig.bookingsCollectionId,
      documentId: documentId,
    );
  }

  // Employees
  Future<List<CloudflareDocument>> listEmployees({
    List<String>? queries,
    bool useCache = true,
  }) async {
    await _ensureInitialized();
    return _listAllDocumentsInternal(
      collectionId: CloudflareAppConfig.employeesCollectionId,
      queries: queries ?? [],
      useCache: useCache,
    );
  }

  Future<CloudflareDocument> upsertEmployee(
    String documentId,
    Map<String, dynamic> data,
  ) async {
    await _ensureInitialized();
    return _upsertDocumentInternal(
      collectionId: CloudflareAppConfig.employeesCollectionId,
      documentId: documentId,
      data: data,
    );
  }

  Future<void> deleteEmployee(String documentId) async {
    await _ensureInitialized();
    return _deleteDocumentInternal(
      collectionId: CloudflareAppConfig.employeesCollectionId,
      documentId: documentId,
    );
  }

  // Expenses
  Future<List<CloudflareDocument>> listExpenses({
    List<String>? queries,
    bool useCache = true,
  }) async {
    await _ensureInitialized();
    return _listAllDocumentsInternal(
      collectionId: CloudflareAppConfig.expensesCollectionId,
      queries: queries ?? [],
      useCache: useCache,
    );
  }

  Future<CloudflareDocument> upsertExpense(
    String documentId,
    Map<String, dynamic> data,
  ) async {
    await _ensureInitialized();
    return _upsertDocumentInternal(
      collectionId: CloudflareAppConfig.expensesCollectionId,
      documentId: documentId,
      data: data,
    );
  }

  Future<void> deleteExpense(String documentId) async {
    await _ensureInitialized();
    return _deleteDocumentInternal(
      collectionId: CloudflareAppConfig.expensesCollectionId,
      documentId: documentId,
    );
  }

  // Payments
  Future<List<CloudflareDocument>> listPayments({
    List<String>? queries,
    bool useCache = true,
  }) async {
    await _ensureInitialized();
    return _listAllDocumentsInternal(
      collectionId: CloudflareAppConfig.paymentsCollectionId,
      queries: queries ?? [],
      useCache: useCache,
    );
  }

  Future<CloudflareDocument> upsertPayment(
    String documentId,
    Map<String, dynamic> data,
  ) async {
    await _ensureInitialized();
    return _upsertDocumentInternal(
      collectionId: CloudflareAppConfig.paymentsCollectionId,
      documentId: documentId,
      data: data,
    );
  }

  Future<void> deletePayment(String documentId) async {
    await _ensureInitialized();
    return _deleteDocumentInternal(
      collectionId: CloudflareAppConfig.paymentsCollectionId,
      documentId: documentId,
    );
  }

  // Debts
  Future<List<CloudflareDocument>> listDebts({
    List<String>? queries,
    bool useCache = true,
  }) async {
    await _ensureInitialized();
    return _listAllDocumentsInternal(
      collectionId: CloudflareAppConfig.debtsCollectionId,
      queries: queries ?? [],
      useCache: useCache,
    );
  }

  Future<CloudflareDocument> upsertDebt(
    String documentId,
    Map<String, dynamic> data,
  ) async {
    await _ensureInitialized();
    return _upsertDocumentInternal(
      collectionId: CloudflareAppConfig.debtsCollectionId,
      documentId: documentId,
      data: data,
    );
  }

  Future<void> deleteDebt(String documentId) async {
    await _ensureInitialized();
    return _deleteDocumentInternal(
      collectionId: CloudflareAppConfig.debtsCollectionId,
      documentId: documentId,
    );
  }

  // Shift Notes
  Future<List<CloudflareDocument>> listShiftNotes({
    List<String>? queries,
    bool useCache = true,
  }) async {
    await _ensureInitialized();
    return _listAllDocumentsInternal(
      collectionId: CloudflareAppConfig.shiftNotesCollectionId,
      queries: queries ?? [],
      useCache: useCache,
    );
  }

  Future<CloudflareDocument> upsertShiftNote(
    String documentId,
    Map<String, dynamic> data,
  ) async {
    await _ensureInitialized();
    return _upsertDocumentInternal(
      collectionId: CloudflareAppConfig.shiftNotesCollectionId,
      documentId: documentId,
      data: data,
    );
  }

  Future<void> deleteShiftNote(String documentId) async {
    await _ensureInitialized();
    return _deleteDocumentInternal(
      collectionId: CloudflareAppConfig.shiftNotesCollectionId,
      documentId: documentId,
    );
  }

  // Booking Notes
  Future<List<CloudflareDocument>> listBookingNotes({
    List<String>? queries,
    bool useCache = true,
  }) async {
    await _ensureInitialized();
    return _listAllDocumentsInternal(
      collectionId: CloudflareAppConfig.bookingNotesCollectionId,
      queries: queries ?? [],
      useCache: useCache,
    );
  }

  Future<CloudflareDocument> upsertBookingNote(
    String documentId,
    Map<String, dynamic> data,
  ) async {
    await _ensureInitialized();
    return _upsertDocumentInternal(
      collectionId: CloudflareAppConfig.bookingNotesCollectionId,
      documentId: documentId,
      data: data,
    );
  }

  Future<void> deleteBookingNote(String documentId) async {
    await _ensureInitialized();
    return _deleteDocumentInternal(
      collectionId: CloudflareAppConfig.bookingNotesCollectionId,
      documentId: documentId,
    );
  }

  // Booking Nights
  Future<List<CloudflareDocument>> listBookingNights({
    List<String>? queries,
    bool useCache = true,
    int? maxRecords,
  }) async {
    await _ensureInitialized();
    return _listAllDocumentsInternal(
      collectionId: CloudflareAppConfig.bookingNightsCollectionId,
      queries: queries ?? [],
      useCache: useCache,
      maxRecords: maxRecords,
    );
  }

  /// ✅ Resumable Full Sync (2026-09-21): جلب **صفحة واحدة** بمستنداتها.
  ///
  /// على عكس [_listAllDocumentsInternal] (يُرقّم داخلياً ويجمع كل الصفحات
  /// في الذاكرة)، هذه الدالة تنفّذ طلب listDocuments واحداً بالاستعلامات
  /// كما هي — المتصل ([UnifiedPullEngine] عبر fetchPage) يمتلك حلقة
  /// الترقيم ويطبّق كل صفحة قبل طلب التالية.
  ///
  /// **الاستخدام**: السحب الكامل التدفقي القابل للاستئناف (بلا سقف
  /// وبذاكرة صفحة واحدة) — الاستعلامات يجب أن تتضمن
  /// `orderAsc($id)` + `limit(n)` + `cursorAfter(cursor)` من
  /// [SyncPullService.buildFullSyncPageQueries].
  ///
  /// **الشبكة الضعيفة**: كل طلب يمر عبر withRetryAndTimeout (longTimeout)
  /// مع الـ rate limiter ومُقاطع الدارة (circuit breaker) كأي طلب آخر —
  /// فشل الصفحة بعد إعادة المحاولات يرمي استثناءً يوقف دورة السحب،
  /// والمؤشر المحفوظ يستأنف من نفس الصفحة في الدورة التالية.
  ///
  /// **Failover**: عند فشل Primary و Secondary مُفعّل للسحب، تُجلب الصفحة
  /// من Secondary بنفس الاستعلامات (طلب واحد — لا ترقيم داخلي).
  Future<List<CloudflareDocument>> listDocumentsPage({
    required String collectionId,
    required List<String> queries,
    bool useRetry = true,
  }) async {
    await _ensureInitialized();

    // ✅ Manual failover: إن كان مفعّلاً نقرأ الصفحة من Secondary مباشرة.
    if (SecondaryCloudflareConfig.isFailoverActive &&
        SecondaryCloudflareConfig.isPullEnabled &&
        SecondaryCloudflareConfig.isEnabled &&
        SecondaryCloudflareConfig.isConfigured) {
      dlog(
        () =>
            '🔄 [Failover] Manual failover active — reading page from Secondary',
      );
      return _listPageFromSecondary(collectionId, queries);
    }

    Future<List<CloudflareDocument>> performOperation() async {
      // ignore: deprecated_member_use
      final documentList = await _databases.listDocuments(
        databaseId: CloudflareConfigManager.databaseId,
        collectionId: collectionId,
        queries: queries,
      );
      return documentList.documents;
    }

    try {
      return useRetry
          ? await _networkHelper.withRetryAndTimeout(
              operation: performOperation,
              operationName: 'listDocumentsPage($collectionId)',
              timeout: CloudflareAppConfig.longTimeout,
            )
          : await _networkHelper.withTimeout(
              operation: performOperation,
              operationName: 'listDocumentsPage($collectionId)',
              timeout: CloudflareAppConfig.longTimeout,
            );
    } catch (primaryError) {
      // ✅ Failover تلقائي: Primary فشل و Secondary مُفعّل للسحب → صفحة بديلة.
      if (SecondaryCloudflareConfig.isEnabled &&
          SecondaryCloudflareConfig.isPullEnabled &&
          SecondaryCloudflareConfig.isConfigured) {
        dlog(
          () =>
              '🔄 [Failover] Primary listDocumentsPage failed '
              '($primaryError), falling back to Secondary for $collectionId',
        );
        try {
          return await _listPageFromSecondary(collectionId, queries);
        } catch (secondaryError) {
          dlog(
            () =>
                '❌ [Failover] Secondary page fetch also failed for '
                '$collectionId: $secondaryError',
          );
          rethrow;
        }
      }
      rethrow;
    }
  }

  /// صفحة واحدة من Secondary بنفس استعلاماتها (طلب واحد بلا ترقيم داخلي —
  /// الترقيم مسؤولية المتصل التدفقي).
  Future<List<CloudflareDocument>> _listPageFromSecondary(
    String collectionId,
    List<String> queries,
  ) async {
    final db = _secondaryDb;
    final result = await db
        // ignore: deprecated_member_use
        .listDocuments(
          databaseId: SecondaryCloudflareConfig.databaseId,
          collectionId: collectionId,
          queries: queries,
        )
        .timeout(const Duration(seconds: 30));
    return result.documents;
  }

  Future<CloudflareDocument> upsertBookingNight(
    String documentId,
    Map<String, dynamic> data,
  ) async {
    await _ensureInitialized();
    return _upsertDocumentInternal(
      collectionId: CloudflareAppConfig.bookingNightsCollectionId,
      documentId: documentId,
      data: data,
    );
  }

  Future<void> deleteBookingNight(String documentId) async {
    await _ensureInitialized();
    return _deleteDocumentInternal(
      collectionId: CloudflareAppConfig.bookingNightsCollectionId,
      documentId: documentId,
    );
  }

  // Cash Transactions
  Future<List<CloudflareDocument>> listCashTransactions({
    List<String>? queries,
    bool useCache = true,
  }) async {
    await _ensureInitialized();
    return _listAllDocumentsInternal(
      collectionId: CloudflareAppConfig.cashTransactionsCollectionId,
      queries: queries ?? [],
      useCache: useCache,
    );
  }

  Future<CloudflareDocument> upsertCashTransaction(
    String documentId,
    Map<String, dynamic> data,
  ) async {
    await _ensureInitialized();
    return _upsertDocumentInternal(
      collectionId: CloudflareAppConfig.cashTransactionsCollectionId,
      documentId: documentId,
      data: data,
    );
  }

  Future<void> deleteCashTransaction(String documentId) async {
    await _ensureInitialized();
    return _deleteDocumentInternal(
      collectionId: CloudflareAppConfig.cashTransactionsCollectionId,
      documentId: documentId,
    );
  }

  // Salary Cycles
  Future<List<CloudflareDocument>> listSalaryCycles({
    List<String>? queries,
    bool useCache = true,
  }) async {
    await _ensureInitialized();
    return _listAllDocumentsInternal(
      collectionId: CloudflareAppConfig.salaryCyclesCollectionId,
      queries: queries ?? [],
      useCache: useCache,
    );
  }

  Future<CloudflareDocument> upsertSalaryCycle(
    String documentId,
    Map<String, dynamic> data,
  ) async {
    await _ensureInitialized();
    return _upsertDocumentInternal(
      collectionId: CloudflareAppConfig.salaryCyclesCollectionId,
      documentId: documentId,
      data: data,
    );
  }

  Future<void> deleteSalaryCycle(String documentId) async {
    await _ensureInitialized();
    return _deleteDocumentInternal(
      collectionId: CloudflareAppConfig.salaryCyclesCollectionId,
      documentId: documentId,
    );
  }

  // Salary Payments
  Future<List<CloudflareDocument>> listSalaryPayments({
    List<String>? queries,
    bool useCache = true,
  }) async {
    await _ensureInitialized();
    return _listAllDocumentsInternal(
      collectionId: CloudflareAppConfig.salaryPaymentsCollectionId,
      queries: queries ?? [],
      useCache: useCache,
    );
  }

  Future<CloudflareDocument> upsertSalaryPayment(
    String documentId,
    Map<String, dynamic> data,
  ) async {
    await _ensureInitialized();
    return _upsertDocumentInternal(
      collectionId: CloudflareAppConfig.salaryPaymentsCollectionId,
      documentId: documentId,
      data: data,
    );
  }

  Future<void> deleteSalaryPayment(String documentId) async {
    await _ensureInitialized();
    return _deleteDocumentInternal(
      collectionId: CloudflareAppConfig.salaryPaymentsCollectionId,
      documentId: documentId,
    );
  }

  // GuestInfos
  Future<List<CloudflareDocument>> listGuestInfos({
    List<String>? queries,
    bool useCache = true,
  }) async {
    await _ensureInitialized();
    return _listAllDocumentsInternal(
      collectionId: CloudflareAppConfig.guestInfosCollectionId,
      queries: queries ?? [],
      useCache: useCache,
    );
  }

  Future<CloudflareDocument> upsertGuestInfo(
    String documentId,
    Map<String, dynamic> data,
  ) async {
    await _ensureInitialized();
    return _upsertDocumentInternal(
      collectionId: CloudflareAppConfig.guestInfosCollectionId,
      documentId: documentId,
      data: data,
    );
  }

  Future<void> deleteGuestInfo(String documentId) async {
    await _ensureInitialized();
    return _deleteDocumentInternal(
      collectionId: CloudflareAppConfig.guestInfosCollectionId,
      documentId: documentId,
    );
  }

  // SalaryWithdrawals
  Future<List<CloudflareDocument>> listSalaryWithdrawals({
    List<String>? queries,
    bool useCache = true,
  }) async {
    await _ensureInitialized();
    return _listAllDocumentsInternal(
      collectionId: CloudflareAppConfig.salaryWithdrawalsCollectionId,
      queries: queries ?? [],
      useCache: useCache,
    );
  }

  Future<CloudflareDocument> upsertSalaryWithdrawal(
    String documentId,
    Map<String, dynamic> data,
  ) async {
    await _ensureInitialized();
    return _upsertDocumentInternal(
      collectionId: CloudflareAppConfig.salaryWithdrawalsCollectionId,
      documentId: documentId,
      data: data,
    );
  }

  Future<void> deleteSalaryWithdrawal(String documentId) async {
    await _ensureInitialized();
    return _deleteDocumentInternal(
      collectionId: CloudflareAppConfig.salaryWithdrawalsCollectionId,
      documentId: documentId,
    );
  }

  // Blacklist
  Future<List<CloudflareDocument>> listBlacklist({
    List<String>? queries,
    bool useCache = true,
  }) async {
    await _ensureInitialized();
    final docs = await _listAllDocumentsInternal(
      collectionId: CloudflareAppConfig.blacklistCollectionId,
      queries: queries ?? [],
      useCache: useCache,
    );
    // ✅ (2026-11-26) توصيل طبقة التطبيع التي أنشأها c37431a — كانت
    // مُعرَّفة وغير مُستدعاة أبداً (تحذير Kilo على PR #694) فكانت الطوابع
    // الرقمية من السحابة ترمي TypeError داخل _syncBlacklist
    // (`data['createdAt'] as String?`) ويُبتلع الاستثناء بدرع الفقدان
    // فتفشل دفعة blacklist كاملة عند كل سحب. التطبيع هنا (خط الجلب) يغطي
    // كل مستهلكي listBlacklist — سحب الإنتاج والتحقق — قبل وصول العقد
    // القديم للمدير.
    return BlacklistTimestampCompat.normalizeDocs(docs);
  }

  Future<CloudflareDocument> upsertBlacklist(
    String documentId,
    Map<String, dynamic> data,
  ) async {
    await _ensureInitialized();
    return _upsertDocumentInternal(
      collectionId: CloudflareAppConfig.blacklistCollectionId,
      documentId: documentId,
      data: data,
    );
  }

  Future<void> deleteBlacklist(String documentId) async {
    await _ensureInitialized();
    return _deleteDocumentInternal(
      collectionId: CloudflareAppConfig.blacklistCollectionId,
      documentId: documentId,
    );
  }

  // Generic methods for delta sync
  Future<List<CloudflareDocument>> listRows({
    required String collectionId,
    List<String>? queries,
    bool useCache = true,
  }) async {
    await _ensureInitialized();
    return _listAllDocumentsInternal(
      collectionId: collectionId,
      queries: queries ?? [],
      useCache: useCache,
    );
  }

  /// ✅ (2026-08-30) الفجوتان 3+4 — سحب metadata فقط ($id + $updatedAt)
  /// لكل مستندات الكولكشن بترقيم مؤشري.
  ///
  /// تُستخدم في السحب الكامل (metadata-first): الحمولة لكل صف ~100 بايت
  /// بدل المستند الكامل (كيلوبايتات)، فيتكلف فحص "ماذا تغيّر؟" كسوراً
  /// ضئيلة من تكلفة السحب الكامل التقليدي.
  /// بلا كاش عمداً — يجب أن تعكس صورة الخادم اللحظية.
  /// ✅ (2026-08-31) تقليل السحب على مستوى السجل — دعم extraQueries:
  /// تُبنى queries بـ (select [$id, $updatedAt, deletedAt]) + استعلامات
  /// إضافية تُمرَّر كما هي (مثل فلتر delta `greaterThan($updatedAt, cutoff)`)
  /// — كي تخدم مرحلة metadata الأولى في delta أيضاً لا في السحب الكامل فقط.
  ///
  /// ✅ (2026-08-31) `deletedAt` أُضيفت للحمولة الخفيفة: تُمكّن استبعاد
  /// tombstones من التنزيل في مرحلة المقارنة (سجل محذوف على الخادم وغير
  /// معروف محلياً = صفر تنزيل) بدل تنزيل محتواه كاملاً. السمة موجودة في
  /// `_syncFields` لكل كولكشنات المزامنة (وهي نفسها التي يفلتر عليها
  /// `buildFullSyncQueries` أصلاً) فلا خطر رفض استعلام.
  Future<List<CloudflareDocument>> listDocumentsMetadata(
    String collectionId, {
    List<String> extraQueries = const [],
  }) async {
    await _ensureInitialized();
    return _listAllDocumentsInternal(
      collectionId: collectionId,
      queries: [
        CloudflareQuery.select([r'$id', r'$updatedAt', 'deletedAt']),
        ...extraQueries,
      ],
      useCache: false,
    );
  }

  /// ✅ (2026-08-30) جلب مستندات كاملة بمعرّفاتها على دفعات
  /// (CloudflareQuery.equal على $id، 100 معرّفاً للدفعة) — مرافق metadata-first:
  /// بعد حصر المتغيّر من مقارنة الـ metadata لا نُنزّل إلا هو.
  Future<List<CloudflareDocument>> listDocumentsByIds(
    String collectionId,
    List<String> ids,
  ) async {
    await _ensureInitialized();
    final out = <CloudflareDocument>[];
    const chunkSize = 100;
    for (var i = 0; i < ids.length; i += chunkSize) {
      final end = (i + chunkSize < ids.length) ? i + chunkSize : ids.length;
      final chunk = ids.sublist(i, end);
      final page = await _listAllDocumentsInternal(
        collectionId: collectionId,
        queries: [CloudflareQuery.equal(r'$id', chunk)],
        useCache: false,
      );
      out.addAll(page);
    }
    return out;
  }

  Future<void> deleteRow({
    required String collectionId,
    required String documentId,
  }) async {
    await _ensureInitialized();
    return _deleteDocumentInternal(
      collectionId: collectionId,
      documentId: documentId,
    );
  }

  Future<CloudflareDocument> upsertDocument({
    required String collectionId,
    required String documentId,
    required Map<String, dynamic> data,
  }) async {
    await _ensureInitialized();
    return _upsertDocumentInternal(
      collectionId: collectionId,
      documentId: documentId,
      data: data,
    );
  }

  /// اختبار اتصال سريع (قراءة فقط)
  Future<bool> quickConnectionTest() async {
    try {
      await _ensureInitialized();

      await _networkHelper.withTimeout(
        // ignore: deprecated_member_use
        operation: () => _databases.listDocuments(
          databaseId: CloudflareConfigManager.databaseId,
          collectionId: CloudflareAppConfig.roomsCollectionId,
        ),
        operationName: 'quickConnectionTest',
        timeout: const Duration(seconds: 5),
      );

      _logger.info('Quick connection test successful', tag: 'CONNECTION');
      return true;
    } catch (e) {
      _logger.warning(
        'Quick connection test failed',
        error: e,
        tag: 'CONNECTION',
      );
      return false;
    }
  }

  /// اختبار شامل للاتصال (قراءة فقط - لا يعتمد على كتابة المستندات)
  Future<Map<String, dynamic>> fullConnectionTest() async {
    final results = <String, dynamic>{
      'tests': <String, dynamic>{},
      'overall_success': false,
    };

    await _ensureInitialized();

    try {
      // 1. اختبار الاتصال الأساسي (Ping) - listDocuments على rooms
      try {
        await _networkHelper.withTimeout(
          // ignore: deprecated_member_use
          operation: () => _databases.listDocuments(
            databaseId: CloudflareConfigManager.databaseId,
            collectionId: CloudflareAppConfig.roomsCollectionId,
            queries: [CloudflareQuery.limit(1)],
          ),
          operationName: 'listDocuments(rooms)',
          timeout: const Duration(seconds: 10),
        );
        results['tests']['rooms'] = true;
      } catch (e) {
        results['tests']['rooms'] = false;
        results['tests']['rooms_error'] = e.toString();
      }

      // 2. اختبار القراءة من bookings
      try {
        await _networkHelper.withTimeout(
          // ignore: deprecated_member_use
          operation: () => _databases.listDocuments(
            databaseId: CloudflareConfigManager.databaseId,
            collectionId: CloudflareAppConfig.bookingsCollectionId,
            queries: [CloudflareQuery.limit(1)],
          ),
          operationName: 'listDocuments(bookings)',
          timeout: const Duration(seconds: 5),
        );
        results['tests']['bookings'] = true;
      } catch (e) {
        results['tests']['bookings'] = false;
        results['tests']['bookings_error'] = e.toString();
      }

      // 3. اختبار القراءة من devices
      try {
        await _networkHelper.withTimeout(
          // ignore: deprecated_member_use
          operation: () => _databases.listDocuments(
            databaseId: CloudflareConfigManager.databaseId,
            collectionId: CloudflareAppConfig.devicesCollectionId,
            queries: [CloudflareQuery.limit(1)],
          ),
          operationName: 'listDocuments(devices)',
          timeout: const Duration(seconds: 5),
        );
        results['tests']['devices'] = true;
      } catch (e) {
        results['tests']['devices'] = false;
        results['tests']['devices_error'] = e.toString();
      }

      // حساب الحالة النهائية - ping يعتمد على rooms فقط
      final tests = results['tests'] as Map<String, dynamic>;
      results['overall_success'] = tests['rooms'] == true;
      results['tests']['ping'] = tests['rooms'];

      if (results['overall_success'] == true) {
        _logger.info('Full connection test passed', tag: 'CONNECTION_TEST');
      } else {
        _logger.warning(
          'Full connection test failed: $results',
          tag: 'CONNECTION_TEST',
        );
      }

      return results;
    } catch (e) {
      _logger.error(
        'Full connection test fatal error',
        error: e,
        tag: 'CONNECTION_TEST',
      );
      results['overall_success'] = false;
      results['error'] = e.toString();
      return results;
    }
  }

  /// اختبار الاتصال (alias لـ fullConnectionTest)
  Future<Map<String, dynamic>> testConnection() => fullConnectionTest();

  /// اختبار اتصال قراءة فقط باستخدام إعدادات مؤقتة، دون تعديل الإعدادات المحفوظة.
  /// يُستخدم من شاشة إعداد الاتصال لاختبار القيم التي أدخلها المستخدم قبل الحفظ.
  Future<Map<String, dynamic>> testConnectionWithConfig({
    required String endpoint,
    required String projectId,
    required String databaseId,
    required String apiKey,
  }) async {
    final results = <String, dynamic>{
      'tests': <String, dynamic>{},
      'overall_success': false,
    };

    try {
      final client = CloudflareClient()
          .setEndpoint(endpoint.trim())
          .setProject(projectId.trim());
      final trimmedApiKey = apiKey.trim();
      if (trimmedApiKey.isNotEmpty) {
        client.addHeader('X-Cloudflare-Key', trimmedApiKey);
      }

      final databases = CloudflareDatabases(client);
      await databases
          // ignore: deprecated_member_use
          .listDocuments(
            databaseId: databaseId.trim(),
            collectionId: CloudflareAppConfig.roomsCollectionId,
            queries: [CloudflareQuery.limit(1)],
          )
          .timeout(const Duration(seconds: 10));

      results['tests']['rooms'] = true;
      results['tests']['ping'] = true;
      results['overall_success'] = true;
      return results;
    } catch (e) {
      results['tests']['rooms'] = false;
      results['tests']['ping'] = false;
      results['error'] = e.toString();
      return results;
    }
  }

  /// Getter للتحقق من حالة التهيئة
  bool get isInitialized => _initialized;

  /// قراءة مستند واحد
  Future<CloudflareDocument> getRow({
    required String collectionId,
    required String documentId,
    // ✅ إصلاح #2-D: كتم 404 المتوقع في فحص OCC. عند استدعاء getRow من
    // _occCheckAndMerge، 404 يعني ببساطة أن المستند جديد (لم يُرفع بعد)
    // — وهو سلوك متوقع وليس خطأ. تمرير suppressErrorLog: true يخفضه من
    // ERROR إلى debug في السجل.
    bool suppressErrorLog = false,
  }) async {
    await _ensureInitialized();
    // ✅ Manual failover: if active, read from Secondary instead
    if (SecondaryCloudflareConfig.isFailoverActive &&
        SecondaryCloudflareConfig.isPullEnabled &&
        SecondaryCloudflareConfig.isEnabled &&
        SecondaryCloudflareConfig.isConfigured) {
      dlog(
        '🔄 [Failover] Manual failover active — reading document from Secondary',
      );
      return _getFromSecondary(collectionId, documentId);
    }
    return _networkHelper.withTimeout(
      // ignore: deprecated_member_use
      operation: () => _databases.getDocument(
        databaseId: CloudflareConfigManager.databaseId,
        collectionId: collectionId,
        documentId: documentId,
      ),
      operationName: 'getRow($collectionId/$documentId)',
      suppressErrorLog: suppressErrorLog,
    );
  }

  /// إنشاء مستند جديد
  ///
  /// ✅ إصلاح (2026-07-15): استخدام withRetryAndTimeout بدلاً من withTimeout
  /// فقط. هذا يحمي من الأخطاء الشبكية العابرة مثل:
  ///   - SocketException: Connection reset by peer (errno = 104)
  ///   - TimeoutException
  ///   - 5xx server errors
  ///
  /// قبل الإصلاح: أي خطأ شبكي عابر في createDocument (مثل كتابة sync_logs)
  /// كان يصعد مباشرة كـ Exception إلى Crashlytics ويُسجّل كـ Fatal.
  /// بعد الإصلاح: يُعاد المحاولة 3 مرات (default) مع exponential backoff
  /// قبل رمي الاستثناء.
  ///
  /// ✅ إصلاح (2026-11-25) — «نجاح كاذب معكوس» بعد Timeout:
  /// المسار الذي ظهر في سجلات الإنتاج:
  ///   1) المحاولة الأولى تصل للسيرفر ويُنشأ المستند فعليًا، لكن العميل
  ///      ينتظر أكثر من 30s فيحكم withTimeout بالـ TimeoutException.
  ///   2) withRetry يعيد المحاولة بنفس documentId (معرّف حتمي = localUuid).
  ///   3) السيرفر يرد بـ 409 document_already_exists لأن المستند وُجد من
  ///      المحاولة الأولى نفسها!
  ///   4) 409 غير قابل لإعادة المحاولة → كان يُرمى كخطأ ERROR كاذب، وفي
  ///      مسار sync() يجعل hasSyncLog=false فيظل سجل sync_logs السحابي
  ///      عالقًا على in_progress للأبد.
  ///
  /// الحل: 409 على create بمعرّف حتمي = نجاح متكرر آمن (idempotent) —
  /// المستند موجود، فنرجعه بـ getDocument (أو مستندًا تركيبيًا إن فشلت
  /// الجلسة) بدل رمي خطأ يعامَل كفشل.
  Future<CloudflareDocument> createRow({
    required String collectionId,
    required String documentId,
    required Map<String, dynamic> data,
  }) async {
    await _ensureInitialized();
    var workingData = Map<String, dynamic>.from(data);
    final maxRetries = workingData.length + 1;
    for (var attempt = 0; ; attempt++) {
      try {
        return await _networkHelper.withRetryAndTimeout(
          // ignore: deprecated_member_use
          operation: () => _databases.createDocument(
            databaseId: CloudflareConfigManager.databaseId,
            collectionId: collectionId,
            documentId: documentId,
            data: workingData,
          ),
          operationName: 'createRow($collectionId/$documentId)',
        );
      } on CloudflareException catch (e) {
        final unknownAttr = _extractUnknownAttribute(e);
        if (unknownAttr != null &&
            workingData.containsKey(unknownAttr) &&
            attempt < maxRetries) {
          workingData = Map<String, dynamic>.from(workingData)
            ..remove(unknownAttr);
          _logger.warning(
            '⚠️ حقل غير معروف في مخطط Appwrite — أُزيل وأُعيدت المحاولة: '
            '$collectionId.$unknownAttr',
            tag: 'SCHEMA_DRIFT',
          );
          continue;
        }
        // ✅ (2026-11-25): 409 document_already_exists على create بمعرّف
        // حتمي يعني غالبًا أن المحاولة السابقة (بعد timeout العميل) وصلت
        // للسيرفر وأنشأت المستند بنجاح — لا فشل حقيقي. نرجع المستند
        // الموجود بدل رمي الخطأ (السجل يظهر في سجلات الإنتاج كـ
        // [TIMEOUT] createRow(...) - Failed: 409 وهو نجاح فعلي).
        if (_isDocumentAlreadyExists(e)) {
          return _resolveExistingDocumentAsSuccess(
            collectionId: collectionId,
            documentId: documentId,
            createError: e,
            data: workingData,
          );
        }
        rethrow;
      }
    }
  }

  /// يكتشف خطأ «المستند موجود مسبقًا» (409) بصيغه المختلفة.
  /// static — منطق نقي قابل للاختبار دون اتصال.
  static bool _isDocumentAlreadyExists(CloudflareException e) =>
      e.code == 409 ||
      (e.type ?? '').contains('document_already_exists') ||
      (e.type ?? '').contains('conflict') ||
      e.toString().contains('document_already_exists');

  /// نسخة للاختبار من كاشف 409 (نفس المنطق النقي).
  @visibleForTesting
  static bool isDocumentAlreadyExistsForTest(CloudflareException e) =>
      _isDocumentAlreadyExists(e);

  /// إرجاع المستند الموجود كنجاح متكرر آمن (idempotent) بعد 409 على create.
  ///
  /// نحاول getDocument أولًا (نتيجة حقيقية وموثوقة). إن فشل (شبكة عابرة)،
  /// نُرجع مستندًا تركيبيًا بنفس المعرّف والبيانات المطلوبة كي يُكمل المتصل
  /// مساره (مثال: sync() يميّز hasSyncLog=true فيحدّث سجل sync_logs إلى
  /// completed بدل بقائه in_progress للأبد).
  Future<CloudflareDocument> _resolveExistingDocumentAsSuccess({
    required String collectionId,
    required String documentId,
    required CloudflareException createError,
    required Map<String, dynamic> data,
  }) async {
    try {
      final existing = await _networkHelper.withTimeout(
        operation: () =>
            // ignore: deprecated_member_use
            _databases.getDocument(
              databaseId: CloudflareConfigManager.databaseId,
              collectionId: collectionId,
              documentId: documentId,
            ),
        operationName: 'getRow($collectionId/$documentId)',
      );
      _logger.info(
        '✅ createRow: 409 بعد timeout — المستند موجود أصلًا؛ اعتُبر نجاحًا '
        'متكررًا آمنًا وأُعيد المستند الحقيقي ($collectionId/$documentId)',
        tag: 'CREATE',
      );
      return existing;
    } catch (getError) {
      _logger.warning(
        '⚠️ createRow: 409 بعد timeout ($collectionId/$documentId) — '
        'تعذر جلب المستند الموجود ($getError). أُعيد مستند تركيبي حتى لا '
        'يُعامَل الإنشاء الناجح كفشل. الأصل: $createError',
        tag: 'CREATE',
      );
      return CloudflareDocument(
        $id: documentId,
        $collectionId: collectionId,
        $databaseId: CloudflareConfigManager.databaseId,
        $createdAt: '',
        $updatedAt: '',
        data: data,
      );
    }
  }

  /// تحديث مستند موجود
  ///
  /// ✅ إصلاح (2026-07-15): استخدام withRetryAndTimeout بدلاً من withTimeout
  /// فقط — نفس إصلاح createRow. يحمي من الأخطاء الشبكية العابرة
  /// (Connection reset by peer, TimeoutException) التي كانت تُسبّب
  /// Fatal exceptions في Crashlytics.
  Future<CloudflareDocument> updateRow({
    required String collectionId,
    required String documentId,
    required Map<String, dynamic> data,
  }) async {
    await _ensureInitialized();
    var workingData = Map<String, dynamic>.from(data);
    final maxRetries = workingData.length + 1;
    for (var attempt = 0; ; attempt++) {
      try {
        return await _networkHelper.withRetryAndTimeout(
          // ignore: deprecated_member_use
          operation: () => _databases.updateDocument(
            databaseId: CloudflareConfigManager.databaseId,
            collectionId: collectionId,
            documentId: documentId,
            data: workingData,
          ),
          operationName: 'updateRow($collectionId/$documentId)',
        );
      } on CloudflareException catch (e) {
        final unknownAttr = _extractUnknownAttribute(e);
        if (unknownAttr != null &&
            workingData.containsKey(unknownAttr) &&
            attempt < maxRetries) {
          workingData = Map<String, dynamic>.from(workingData)
            ..remove(unknownAttr);
          _logger.warning(
            '⚠️ حقل غير معروف في مخطط Appwrite — أُزيل وأُعيدت المحاولة: '
            '$collectionId.$unknownAttr',
            tag: 'SCHEMA_DRIFT',
          );
          continue;
        }
        rethrow;
      }
    }
  }

  /// إنشاء سجل مزامنة
  Future<CloudflareDocument> createSyncLog(Map<String, dynamic> data) async {
    return createRow(
      collectionId: CloudflareAppConfig.syncLogsCollectionId,
      documentId: (data['localUuid'] ?? 'ID.unique()') as String,
      data: data,
    );
  }

  /// جلب سجلات المزامنة
  Future<List<CloudflareDocument>> listSyncLogs({
    List<String>? queries,
    bool useCache = true,
  }) async {
    return listRows(
      collectionId: CloudflareAppConfig.syncLogsCollectionId,
      queries: queries,
      useCache: useCache,
    );
  }

  /// إنشاء جهاز
  Future<CloudflareDocument> createDevice(Map<String, dynamic> data) async {
    return createRow(
      collectionId: CloudflareAppConfig.devicesCollectionId,
      documentId: (data['localUuid'] ?? 'ID.unique()') as String,
      data: data,
    );
  }

  /// جلب الأجهزة
  Future<List<CloudflareDocument>> listDevices({
    List<String>? queries,
    bool useCache = true,
  }) async {
    return listRows(
      collectionId: CloudflareAppConfig.devicesCollectionId,
      queries: queries,
      useCache: useCache,
    );
  }

  // ---------------------------------------------------------------------------
  // Convenience Aliases (used by sync managers, delta sync, auth_local_store)
  // These delegate to the existing generic methods above.
  // ---------------------------------------------------------------------------

  /// Alias for [listRows] — used by callers expecting `listDocuments` name.
  Future<List<CloudflareDocument>> listDocuments({
    required String collectionId,
    List<String>? queries,
    bool useCache = true,
  }) {
    return listRows(
      collectionId: collectionId,
      queries: queries,
      useCache: useCache,
    );
  }

  /// Alias for [getRow] — used by callers expecting `getDocument` name.
  Future<CloudflareDocument> getDocument({
    required String collectionId,
    required String documentId,
    bool suppressErrorLog = false,
  }) {
    return getRow(
      collectionId: collectionId,
      documentId: documentId,
      suppressErrorLog: suppressErrorLog,
    );
  }

  /// Alias for [updateRow] — used by callers expecting `updateDocument` name.
  Future<CloudflareDocument> updateDocument({
    required String collectionId,
    required String documentId,
    required Map<String, dynamic> data,
  }) {
    return updateRow(
      collectionId: collectionId,
      documentId: documentId,
      data: data,
    );
  }

  /// Alias for [createRow] — used by callers expecting `createDocument` name.
  Future<CloudflareDocument> createDocument({
    required String collectionId,
    required String documentId,
    required Map<String, dynamic> data,
  }) {
    return createRow(
      collectionId: collectionId,
      documentId: documentId,
      data: data,
    );
  }

  /// Alias for [deleteRow] — used by callers expecting `deleteDocument` name.
  Future<void> deleteDocument({
    required String collectionId,
    required String documentId,
  }) {
    return deleteRow(collectionId: collectionId, documentId: documentId);
  }

  /// الحصول على معلومات المشروع
  Map<String, String> getProjectInfo() {
    return {
      'endpoint': CloudflareConfigManager.endpoint,
      'projectId': CloudflareConfigManager.projectId,
      'databaseId': CloudflareConfigManager.databaseId,
      'initialized': _initialized.toString(),
    };
  }
}
