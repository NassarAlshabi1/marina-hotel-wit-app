// ═══════════════════════════════════════════════════════════════
//  cloudflare_sync_manager.dart — Cloudflare Sync Manager
//  Drop-in replacement for AppwriteSyncManager
// ═══════════════════════════════════════════════════════════════

import 'dart:async';
import 'dart:convert';
import 'dart:io' show GZipCodec;

import 'package:drift/drift.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import '../screens/settings/error_tracker_screen.dart'
    show logHttpError, logError, ErrorCategory;
import '../utils/hotel_day_ticker.dart';
import '../utils/env.dart';
import '../utils/safe_prefs.dart';
import '../utils/weak_device_optimizer.dart';
import 'appwrite_models.dart' show AppwriteDevice;
import 'booking_derived_fields_service.dart';
import 'cloudflare_config.dart';
import 'cloudflare_dual_run_service.dart';
import 'cloudflare_legacy_document_sync.dart';
import 'cloudflare_realtime_sync.dart';
import 'daos/outbox_dao.dart';
import 'hotel_day_key_fix_service.dart';
import 'local_db.dart';
import 'logging/log_models.dart' show LogLevel;
import 'remote_change_notifier.dart';
import 'resilient_http_client.dart';
import 'sync/app_open_pull_gate.dart';
import 'sync/fk_rules.dart';
import 'sync/outbox_pull_policy.dart';
import 'sync/payload_normalizer.dart';
import 'sync/pull_apply_rules.dart';
import 'sync/pull_parity_policy.dart';
import 'sync/pull_quarantine.dart';
import 'sync/pull_transaction_retry.dart';
import 'sync/sync_closure_policy.dart';
import 'sync/wire_field_parity.dart' show applyWireFieldAliases;
import 'sync_enums.dart';
import 'sync_locks.dart';
import 'worker_endpoints.dart';

// ✅ المرحلة 3: التنفيذ الكامل للـ Realtime في cloudflare_realtime_sync.dart
// (WebSocket على SyncLockDO) — الاستيراد أعلاه + هذا الـ export يحفظان
// كل imports القائمة دون تغيير في بقية الملفات.
export 'cloudflare_realtime_sync.dart';

// ─── SyncPullProgress (2026-09-10 مؤشر تقدم السحب) ─────────────

/// لقطة تقدم السحب الحيّ — يبثّها المدير بعد كل صفحة تُطبَّق.
///
/// طلب المستخدم: «مؤشر السحب الكامل يجب أن أعرف مسار حجم السحب
/// والمتبقي ويجب أن لا يعيق الانتقال إلى الشاشات الأخرى»:
/// - [pulledRows]: ما طُبِّق فعلياً على قاعدة الجهاز (عدّاد تراكمي).
/// - [remainingRows]: ما بقي على الخادم (من COUNT خادمي في السحب
///   الكامل؛ null = غير متاح — worker قديم أو دلتا) فيظهر المؤشر
///   غير-محدد مع العدّاد.
/// - [isFullSync]: دلالة «سحب كامل» لتمييزه عن دلتا روتينية.
/// البثّ من broadcast stream — لا يحجب ولا ينتظر أي UI.
class SyncPullProgress {
  SyncPullProgress({
    required this.pulledRows,
    this.remainingRows,
    this.pages = 0,
    this.isFullSync = false,
    this.isDone = false,
    this.errorMessage,
  });

  final int pulledRows;
  final int? remainingRows;
  final int pages;
  final bool isFullSync;
  final bool isDone;
  final String? errorMessage;

  /// نسبة التقدم 0..1 — null عند غياب remaining (لا يُعرف الإجمالي).
  double? get fraction {
    final remaining = remainingRows;
    if (remaining == null) return null;
    final total = pulledRows + remaining;
    if (total <= 0) return isDone ? 1.0 : null;
    return (pulledRows / total).clamp(0.0, 1.0);
  }

  SyncPullProgress copyWith({
    int? pulledRows,
    int? Function()? remainingRows,
    int? pages,
    bool? isFullSync,
    bool? isDone,
    String? errorMessage,
  }) => SyncPullProgress(
    pulledRows: pulledRows ?? this.pulledRows,
    remainingRows: remainingRows != null ? remainingRows() : this.remainingRows,
    pages: pages ?? this.pages,
    isFullSync: isFullSync ?? this.isFullSync,
    isDone: isDone ?? this.isDone,
    errorMessage: errorMessage ?? this.errorMessage,
  );
}

// ─── SyncResult (same interface as AppwriteSyncManager) ────────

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
  final DateTime timestamp;
  final Duration duration;

  /// ✅ الكيانات التي فشل سحبها في هذه الدورة — فراغ يعني سحباً نظيفاً.
  final List<String> failedCollections;

  /// هل فشل سحب أي كيان؟ (يستخدمه حرس checkpoint لعدم تثبيت المؤشر)
  bool get hasPullFailures => failedCollections.isNotEmpty;

  bool get isSuccess => status == SyncStatus.success;
  bool get hasConflicts => conflicts > 0;
}

/// نتيجة تطبيق دفعة صفوف مسحوبة — عقد مسار السحب على طرف العميل.
///
/// ✅ (2026-09-09) الجذر (ب) — كان تطبيق الصف الفاشل يُكتَم استثناؤه
/// (try-catch لكل صف + تقدم المؤشر) فتضيع الصفوف بينما «ينجح» السحب:
/// الآن كل فشل تطبيق حقيقي أو علاقة غير قابلة للحل يظهر في التقرير
/// ويُفسد الدورة (لا checkpoint ولا علامة full sync).
@visibleForTesting
class PullApplyReport {
  PullApplyReport({
    required this.appliedCount,
    required this.deferredCount,
    required this.touchedEntities,
    required this.unresolvable,
    required this.errors,
    this.skippedCount = 0,
  });

  /// الصفوف التي طُبّقت فعلاً (إدراج/تحديث/تخطي بعذر).
  final int appliedCount;

  /// الصفوف المؤجلة التي لم تُحلّ علاقاتها بعد إعادة المحاولة.
  final int deferredCount;

  /// متخطاة بعذر (LWW محلي فائز/حذفية قديمة/معزولة) — لا
  /// تُحسب مطبّقة في عدّاد الدورة.
  final int skippedCount;

  /// الكيانات التي وصلت منها صفوف مُطبّقة (لبناء المشتقات).
  final Set<String> touchedEntities;

  /// 'entity/local_uuid' لكل صف بقي بلا أب (يُجمّد المؤشر عنده).
  final List<String> unresolvable;

  /// 'entity/uuid: message' لكل فشل تطبيق حقيقي (خطأ قاعدة بيانات).
  final List<String> errors;

  bool get isClean => unresolvable.isEmpty && errors.isEmpty;
}

// ─── Realtime sync state ───────────────────────────────────────
// ✅ المرحلة 3: كانت هنا stub فارغة — التنفيذ الكامل أصبح في
// cloudflare_realtime_sync.dart (مُستورد ومُعاد تصديره أعلاه).

// ─── CloudflareSyncManager ─────────────────────────────────────

class CloudflareSyncManager with CloudflareLegacyDocumentSync {
  factory CloudflareSyncManager({
    // ✅ توافق Drop-in مع مواقع استدعاء AppwriteSyncManager القديمة
    // (perf providers/backup services تمرّرها) — تُتجاهل: خدمة Appwrite
    // ليست جزءاً من مسار Cloudflare، والقاعدة تُحَدَّد في initialize().
    // (تعطيل القاعدة هنا متعمّد: المعاملات وهمية للحفاظ على توافق الاستدعاء)
    // ignore: avoid_unused_constructor_parameters
    dynamic appwriteService,
    // ignore: avoid_unused_constructor_parameters
    dynamic database,
  }) {
    // ✅ تهيئة محرك مزامنة المستندات القديم (المنقول من فرع الأداء)
    // عند حقن الاعتماديات — يغذي جسور *ForTesting التي تستخدمها
    // اختبارات test/neww. المسار الحي الجديد لا يتأثر.
    _instance.legacyInit(appwriteService, database);
    return _instance;
  }
  CloudflareSyncManager._internal();

  /// ✅ توافق: كود perf يستدعي `AppwriteSyncManager.instance`.
  static CloudflareSyncManager get instance => _instance;
  static final CloudflareSyncManager _instance =
      CloudflareSyncManager._internal();

  // ─── Static device ID (same interface as AppwriteSyncManager) ──
  static String? _staticDeviceId;
  static String? get currentDeviceIdStatic => _staticDeviceId;
  static void setStaticDeviceId(String? id) => _staticDeviceId = id;

  /// ✅ توافق مع فرع الأداء: الاسم القديم لضابط الهوية الثابتة.
  static void updateStaticDeviceId(String? id) => setStaticDeviceId(id);

  /// يوفر هوية جهاز مستقرة محلياً قبل إنشاء أي سجل يحتاج deviceId
  /// (مثل الدفعات المسجلة دون اتصال وقبل اكتمال initialize).
  /// إذا لم تكن هناك هوية محفوظة بعد، تُولَّد مرة واحدة وتُخزَّن ثم
  /// يعاد استخدامها لاحقاً عند initialize بدلاً من توليد هوية ثانية.
  static Future<String> ensureDeviceIdForLocalWrite() async {
    final prefs = await SharedPreferences.getInstance();
    final registeredId =
        _staticDeviceId ??
        _instance._deviceId ??
        prefs.safeString('cf_device_id');
    if (registeredId != null && registeredId.trim().isNotEmpty) {
      setStaticDeviceId(registeredId);
      _instance._deviceId ??= registeredId;
      return registeredId;
    }

    final deviceId = _instance._generateDeviceId();
    await prefs.setString('cf_device_id', deviceId);
    _instance._deviceId = deviceId;
    setStaticDeviceId(deviceId);
    return deviceId;
  }

  // ─── State ──────────────────────────────────────────────────
  AppDatabase? _db;
  String? _token;
  String? _deviceId;
  String? _initError;
  String? _lastError;
  SyncStatus _currentStatus = SyncStatus.idle;
  Timer? _autoSyncTimer;
  int _lastPullCursor = 0;

  /// ✅ P0-B (full sync bootstrap): علامة "اكتملت المزامنة الكاملة بنجاح".
  /// تُضبط على true فقط بعد اكتمال pagination حتى exhaustion لكل collections.
  /// قبل ذلك، أي مزامنة تُعتبر "full sync غير مكتملة" ولا يُسمح بالانتقال
  /// لـ delta-only sync.
  /// تُخزَّن في SharedPreferences لتعيش بين جلسات التطبيق.
  bool _fullSyncCompleted = false;
  static const String _kFullSyncCompletedKey = 'cf_full_sync_completed';

  /// ✅ (2026-09-29) جيل بيانات الخادم (epoch) كما رآه هذا الجهاز آخر مرة.
  /// المؤشر زمني (updated_at) فيبقى صالحاً عبر الكتابات العادية، لكنه
  /// يفقد معناه بعد جراحة بيانات خادمية تحفظ الطوابع القديمة (إعادة
  /// استيراد، استعادة Time Travel، إصلاح جماعي): صفوف أقدم من مؤشر الجهاز
  /// لن تصله أبداً. تدوير epoch على الخادم (POST /api/admin/sync/rotate-epoch)
  /// هو الرافعة الصريحة: كل جهاز يرى جيلاً مختلفاً يصفّر مؤشره ويعيد
  /// السحب الكامل من الصفر — بديل حتمي لحراس «المؤشر المسموم» الظنية.
  static const String kSyncEpochKey = 'cf_sync_epoch';

  /// حارس إعادة التشغيل: تغيّر الجيل يعيد السحب من الصفر مرة واحدة
  /// داخل الدورة نفسها — لا حلقة لو تدوّر الجيل مجدداً أثناءها.
  bool _epochRestartInProgress = false;
  bool _lastApplySkipped = false;
  static const String _kTimestampNormalizationDoneKey =
      'cf_timestamp_normalization_v1_done';

  /// ✅ (2026-09-08) السقف المعقول لمؤشر السحب: عتبة فصل وحدات الطوابع
  /// الزمنية (ثوانٍ مقابل ميلي ثانية). ثواني الـ epoch تبقى تحت 1e11 حتى
  /// سنة ~5138 — أي مؤشر أعلى من ذلك خُلِّف من طوابع ميلي قديمة (migration
  /// قديمة أو worker قديم يرجّع global-max) ويجب ألا يُخزَّن أبداً.
  static const int maxSanePullCursor = 100000000000; // 1e11

  /// ✅ (2026-09-17) عتبة صنف التسمم الثاني (المستقبلي/‎sentinel): حارس
  /// الميلي أعلاه (‎1e11) لا يلتقط الـ sentinel 9999999999 (‎1e10 — أثر
  /// سكربت appwrite_cloud_restore.py) لأنه تحتها! ثواني الـ epoch الحالية
  /// (~1.79e9) تبقى تحت 2e9 حتى سنة 2033، فأي مؤشر فوق ذلك مسموم بأحد
  /// الصنفين معاً (sentinel أو ميلي) ويُعمي الجهاز للأبد (كل كتابة لاحقة
  /// ~1.79e9 دونه في WHERE updated_at > cursor). مرآة عتبة الخادم
  /// FUTURE_TIMESTAMP_THRESHOLD (worker/src/database.ts) — تقرأها حركات
  /// التهيئة والتشغيل والتثبيت أدناه.
  static const int maxSanePullCursorFuture = 2000000000; // 2e9 — سنة 2033

  /// ✅ (2026-09-17) هامش تقديم المؤشر المقبول على وقت الخادم المُعلن في
  /// ردود السحب (server_time): سنة كاملة تسع انحرافات ساعة الأجهزة
  /// والتقديم المشروع للقيم السليمة — ومؤشر يتجاوز ذلك (sentinel/ميلي
  /// من worker غير مُصلح) يُرفض فوراً في مسار التشغيل قبل تثبيته.
  static const int maxCursorAheadOfServerSec = 31536000; // سنة

  /// ✅ P0-B: عدد صفحات full sync المتبقية (للتشخيص فقط).
  /// تُستخدم لعرض "full sync in progress (page 3/?)"
  int get fullSyncRemainingPages => _fullSyncRemainingPages;
  int _fullSyncRemainingPages = 0;

  /// ✅ P0-B: هل full sync قيد التنفيذ حالياً؟
  bool get isFullSyncInProgress => _isFullSyncInProgress;
  bool _isFullSyncInProgress = false;

  /// ✅ P0-C: Collections التي فشلت في آخر مزامنة (لمنع advance checkpoint).
  /// لا يُحرّك checkpoint لأي collection فشلت حتى تنجح في محاولة لاحقة.
  final Set<String> _failedCollectionsInLastSync = <String>{};

  /// الحجر الصحي وسجل الانتظار — الحالة والسياسة في [PullQuarantine].
  final PullQuarantine _quarantine = PullQuarantine();

  /// توسّع نطاق رؤية (مقيّد→مميّز) اكتُشف أثناء دورة سحب جارية
  /// (إعادة دخول 401): تصفير المؤشر فوراً كان سيُطمس بتثبيت نهاية
  /// الدورة، فيُؤجَّل لما بعد التثبيت ثم يُطلب replay كامل.
  bool _roleReplayAfterCycle = false;

  /// ✅ سقف صفحات السحب في الدورة الواحدة — حلقة `while (hasMore)` بلا سقف
  /// كانت قد تعلق إلى الأبد أمام كاتب ساخن ينتج صفوفاً بلا توقف، حاجبةً
  /// كل مزامنة لاحقة عبر قفل re-entrancy ومستنزفةً البطارية. 100 صفحة ×
  /// 500 صف = 50k صف — فوق أي حمل واقعي (~7,300 صف للكامل) بفارق مريح.
  /// عند بلوغه تتوقف الدورة بنجاح جزئي (المؤشر تقدم عبر صفحات سليمة
  /// فقط) وتُستأنف البقية الدورة القادمة — بلا تجميد وبلا فقد
  /// (التطبيق idempotent عبر local_uuid).
  static const int _maxPullPagesPerCycle = 100;

  /// ✅ (مراجعة #1) مسح تقارب الحذفيات لمرة واحدة — جهاز سحب أثناء
  /// نافذة العقد القديم (worker كان يفلتر tombstones من السحب) تكون
  /// مؤشره تجاوز حذفيات لم تُبَث أبداً. النافذة tombstones_only رخيصة
  /// (الحذفيات قليلة بنيوياً: تدقيق 2026-09-09 = 1 صف) ولا تمس
  /// المؤشر الرئيسي ولا تعيد سحب الصفوف الحية.
  static const String _kTombstoneSweepDoneKey = 'cf_tombstone_sweep_v1_done';

  /// ✅ إصلاح بطء السحب (تقرير مستخدم: «يتأخر كثيراً أثناء سحب التغييرات»):
  /// مؤشر تقدّم مسح الحذفيات التاريخي — يُحفظ بعد كل صفحة مطبَّقة بنجاح.
  /// قبل هذا الإصلاح كان `_sweepHistoricalTombstones` يبدأ دائماً من
  /// cursor=0 عند أي استئناف (أي فشل شبكي جزئي لا يُثبِّت العلم `_done`)،
  /// فيُعيد جلب وتطبيق كل الصفحات التي أُنجزت فعلاً من جديد في كل محاولة
  /// سحب لاحقة — على شبكات ضعيفة (النفق الاحتياطي قد يستغرق حتى 36 ثانية
  /// للطلب الواحد، انظر `_fetchPullPage`) هذا يعني أن كل ضغطة على زر
  /// «سحب التغييرات» قد تُعيد نفس العمل غير المكتمل من الصفر إلى الأبد.
  static const String _kTombstoneSweepCursorKey =
      'cf_tombstone_sweep_v1_cursor';

  // ✅ لا سقف محاولات يدفن العابر/التعارض (تكافؤ Kotlin): الدائم
  // الصريح وحده dead-letter، والباقي backoff أسّي من طابع آخر فشل
  // (sync_closure_policy) تتجاوزه الدورة اليدوية/عودة الاتصال.

  /// ✅ (fix R1) تهدئة 429: عند ردّ الخادم 429 مع Retry-After نوقف محاولات
  /// الدفع حتى انتهاء المدة بدل اختراق الحد في كل دورة.
  DateTime _pushCooldownUntil = DateTime.fromMillisecondsSinceEpoch(0);

  /// ✅ P0-I: قفل متزامن لمنع ت重叠 عمليات sync المتزامنة.
  /// قبل هذا القفل، كان ممكناً أن يبدأ autoSync + manualSync + onResumeSync
  /// في نفس الوقت وكلها تعدّل على نفس outbox.
  bool _syncInProgress = false;

  // ─── إصلاح الجذري الثالث (2026-09-09): هوية الخادم وعلاقات FK ──
  //
  // الجذران المؤكدان من تقرير جهاز حقيقي («لم يتم سحب كل البيانات»):
  //  (أ) الصفوف الخادمية تحمل أعمدة لا يعرفها مخطط Drift المحلي
  //      (sync_timestamp وغيرها من بقايا مخطط D1 القديم) — كان INSERT
  //      يفشل بـ «no such column» صمتاً (يلتقطه try-catch لكل صف) ويتقدم
  //      المؤشر: «نجاح» بلا بيانات.
  //  (ب) أعمدة FK الرقمية على الابن (booking_nights.booking_local_id …)
  //      تحمل id خادم D1 (autoincrement) — كتابتها كما هي داخل الصف
  //      المحلي تعني 31 انتهاك FK حقيقي (وكانت تفشل صمتاً قبل إطفاء
  //      FK): العلاقات بين الحجوزات ولياليها ومدفوعاتها كلها معطوبة.
  //
  // الحل الثلاثي هنا:
  //  1. فلترة أعمدة الصف الوارد ضد PRAGMA table_info للجدول المحلي —
  //     أي عمود غريب يُسقَط (بسجل) بدل أن يفشل الصف كله.
  //  2. ظلّ هوية الخادم: كل جدول SyncFields محلي فيه عمود server_id —
  //     عند تطبيق صف أب نخزن فيه id الخادم، فيصير سجلَّ ترجمة دائم
  //     «D1 id → صف محلي» داخل البيانات نفسها (بلا جدول جانبي).
  //  3. ترجمة FK عند التطبيق: uuid-cache أولًا (المفتاح العالمي بين
  //     الأجهزة)، ثم ظلّ server_id للأب، ثم فضاء Appwrite القديم
  //     (server_booking_id)، ثم الصف الموجود محلياً؛ ما لم يُحلّ يُؤجَّل
  //     لإعادة محاولة بعد اكتمال السحب (الآب قد يصل في صفحة لاحقة)،
  //     وما بقي غير محلول = دورة فاشلة: المؤشر يتراجع ولا full sync.

  /// كاش أعمدة الجداول المحلية (PRAGMA table_info) — يُمسح عند إعادة
  /// التهيئة لأن ترحيل المخطط قد يضيف أعمدة أثناء عمر العملية.
  final Map<String, Set<String>> _localColumnsCache = <String, Set<String>>{};

  /// معلومات أعمدة الجداول (نوع/إلزام/افتراضي) لافتراضيات الحقول
  /// الغائبة عند التطبيق — نفس دورة حياة [_localColumnsCache].
  final Map<String, List<Map<String, dynamic>>> _localColumnInfoCache =
      <String, List<Map<String, dynamic>>>{};

  /// مفاتيح FK التي سُقِطت/عُدِّلت في هذه العملية (لمنع إغراق السجل).
  final Set<String> _fkLogSeen = <String>{};

  /// ✅ (2026-09-22 تسريع full sync) كاش نتائج [_lookupLocalParentId]
  /// الموجبة فقط ضمن دورة سحب واحدة — مفتاحه record بنيوي
  /// `(parentTable, keyColumn, keyValue)` (مساواة/hashCode تلقائيان
  /// وصحيحان لكل مركِّب على حدة — بخلاف مفتاح نصي مُلحَّق بفاصل مثل
  /// `'$parentTable|$keyColumn|$keyValue'` الذي قد يتصادم إن احتوى
  /// `keyValue` نفسه على حرف الفاصل). صفوف كثيرة (booking_nights
  /// أهمها: ~11.5k صف يشترك معظمها في عدد صغير من آباء bookings) كانت
  /// تُعيد نفس استعلام SELECT لنفس الأب مئات المرات. تخزين "غير موجود"
  /// مرفوض عمداً: الأب قد يصل لاحقاً في نفس الدورة (صفحة تالية) وتُعاد
  /// محاولة الصفوف المؤجَّلة بعد اكتمال الصفحات (_retryDeferredRecords)
  /// — كاش سلبي كان سيُفشل تلك المحاولة الثانية زوراً. يُمسح في بداية
  /// كل [_pullChanges] (نفس دورة حياة [_localColumnsCache] تقريباً).
  final Map<(String, String, Object?), Object> _fkParentIdCache =
      <(String, String, Object?), Object>{};

  // ─── إحصائيات حقيقية لدورات المزامنة (2026-09-05) ──────────
  // ✅ كانت getSyncStatistics() تُرجع {} فارغة فتعرض شاشات الإحصائيات
  // أصفاراً دائمة (مضللة للإنتاج). الآن تُراكم المدير عدادات دورة
  // sync الفعلية وتُخزن في SharedPreferences لتبقى بين الجلسات.
  int _statTotalSyncs = 0;
  int _statSuccessfulSyncs = 0;
  int _statFailedSyncs = 0;
  int _statTotalPushed = 0;
  int _statTotalPulled = 0;
  DateTime? _statLastSyncTime;
  static const String _kSyncStatsKey = 'cf_sync_stats_v1';

  bool get isAvailable => _token != null;
  String? get token => _token;
  String? get initError => _initError;
  String? get lastError => _lastError;
  SyncStatus get currentStatus => _currentStatus;
  @override
  String? get currentDeviceId => _deviceId;

  /// ✅ P0-B: هل اكتملت المزامنة الكاملة؟ (للـ UI ولفظ السلوك)
  bool get isFullSyncCompleted => _fullSyncCompleted;

  /// ✅ عزل أدوار السحب (تكافؤ Kotlin `notePullRoleScope`): صفوف
  /// حساسة لا يراها غير المدير، فمؤشر تقدم في جلسة موظف يخفيها عن
  /// جلسة مدير لاحقة على الجهاز نفسه إلى الأبد. توسّع مقيّد→مميّز
  /// يصفّر المؤشر ويطلب replay كاملاً؛ التضييق لا يصفّر، والدور
  /// المجهول لا يغيّر شيئاً. أثناء دورة سحب جارية يُؤجَّل التصفير
  /// لما بعد تثبيت مؤشرها ([_roleReplayAfterCycle]).
  Future<void> _notePullRoleScope(String? role) async {
    final privileged = privilegedPullRole(role);
    if (privileged == null) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      final previous = prefs.safeString(pullRoleScopePrefsKey);
      final action = pullRoleScopeAction(
        previousScope: previous,
        privileged: privileged,
      );
      if (action == PullRoleScopeAction.none) return;
      await prefs.setString(
        pullRoleScopePrefsKey,
        pullRoleScopeName(privileged),
      );
      if (action != PullRoleScopeAction.resetCursorForReplay) return;
      if (_syncInProgress) {
        _roleReplayAfterCycle = true;
        await prefs.setBool(pullRoleReplayPendingPrefsKey, true);
        return;
      }
      await _resetCursorForRoleReplay(prefs);
    } catch (e) {
      debugPrint('⚠️ pull role scope note failed: $e');
    }
  }

  Future<void> _resetCursorForRoleReplay(SharedPreferences prefs) async {
    _lastPullCursor = 0;
    _fullSyncCompleted = false;
    await prefs.setInt('cf_last_pull_cursor', 0);
    await prefs.remove(_kFullSyncCompletedKey);
    await prefs.remove(pullRoleReplayPendingPrefsKey);
    logError(
      title: 'توسّع نطاق رؤية السحب — إعادة لعب كاملة',
      message:
          'انتقلت الجلسة من دور مقيّد إلى دور مميّز: صفوف حساسة '
          '(app_users/رواتب/تدقيق) حجبها الخادم عن الجلسة السابقة '
          'وتقدم المؤشر فوقها، فصُفّر المؤشر وعلامة full sync '
          'ليُعاد السحب كاملاً ولا تختفي تلك الصفوف للأبد.',
      category: ErrorCategory.sync,
      source: 'sync:pull-role-scope',
      severity: LogLevel.warning,
    );
  }

  /// ✅ بوابة السحب الموحدة (تكافؤ Kotlin `pullGateBlockCount`):
  /// عمليات محلية غير مؤكدة من الخادم (source=local ولم تُسلَّم)
  /// تحجب أي سحب — المحلي وoutbox مصدر الحقيقة حتى يكتمل الرفع.
  /// صفوف dead-letter المسلَّمة لا تحجب. قبل العدّ يُسترد
  /// `processing` العالق كي لا يحبس صف ميت البوابة للأبد.
  Future<int> _pullGateBlockCount() async {
    final db = _db;
    if (db == null) return 0;
    try {
      final cutoff = DateTime.now().millisecondsSinceEpoch ~/ 1000 - 300;
      await db.customStatement(
        "UPDATE outbox SET processing_status = 'pending', "
        'processing_started_at = NULL, processing_worker = NULL, '
        'processing_payload_version = NULL '
        "WHERE processing_status = 'processing' AND "
        '(processing_started_at IS NULL OR processing_started_at <= ?)',
        [cutoff],
      );
    } catch (_) {
      // فشل الاسترداد لا يمنع العدّ نفسه.
    }
    final row = await db
        .customSelect(
          'SELECT COUNT(*) AS c FROM outbox '
          "WHERE source = 'local' AND delivered_to_primary = 0 "
          // المدفون محسوم ومرئي (setDead يضبط delivered=1 الآن
          // كـKotlin)؛ الاستثناء لصفوف إرثية دُفنت قبل العلم —
          // حجبها كان يوقف كل سحب للأبد بما فيه دلتا
          // permission_revoked. حماية صفها في _pendingOutboxEdit.
          // وhidden (devices/ليالي إرثية مخفية عمداً) لا تحجب
          // السحب للأبد: ليست تغييراً محلياً ينتظر تأكيداً.
          "AND processing_status NOT IN ('dead', 'hidden')",
        )
        .getSingleOrNull();
    return (row?.data['c'] as num?)?.toInt() ?? 0;
  }

  // ─── Realtime status stream (used by UnifiedSyncOrchestrator) ──
  final _statusController = StreamController<SyncStatus>.broadcast();
  Stream<SyncStatus> get syncStatusStream => _statusController.stream;

  // ─── Pull progress stream (2026-09-10 مؤشر تقدم السحب) ────────
  /// يبثّ [SyncPullProgress] بعد كل صفحة تُطبَّق — مستمعو UI فقط،
  /// لا أحد ينتظر البثّ (لاحجاب صفر للتنقل بين الشاشات).
  final _pullProgressController =
      StreamController<SyncPullProgress>.broadcast();
  Stream<SyncPullProgress> get syncPullProgressStream =>
      _pullProgressController.stream;

  /// آخر لقطة تقدم (للواجهات التي تفتح متأخراً — لا تنتظر البثّ القادم).
  SyncPullProgress _lastPullProgress = SyncPullProgress(pulledRows: 0);
  SyncPullProgress get lastPullProgress => _lastPullProgress;

  /// ✅ مزامنة صامتة (تكافؤ Kotlin 1.0.0.253): دورات الخلفية لا
  /// تبثّ حالة syncing/success ولا تقدم سحب يهزّ الواجهة — الفشل
  /// وحده يظهر. اليدوية تبثّ كالمعتاد.
  bool _silentCycle = false;

  /// تجميع إشعارات الجداول أثناء دورة سحب: إشعار واحد في النهاية
  /// بدل إعادة بناء القوائم مع كل صف/صفحة (اهتزاز الواجهة).
  Set<String>? _pendingTableNotifications;

  void _emitPullProgress(SyncPullProgress progress) {
    _lastPullProgress = progress;
    if (_silentCycle && !progress.isFullSync) return;
    if (!_pullProgressController.isClosed) {
      _pullProgressController.add(progress);
    }
  }

  void _emitStatus(SyncStatus status) {
    if (_silentCycle && status != SyncStatus.failed) return;
    _statusController.add(status);
  }

  // ─── HTTP client with DoH + tunnel fallback (bypasses broken ISP DNS/connect) ──
  // ✅ (2026-09-09) إعادة تصميم: أي فشل في المسار السريع (DNS، حجب، تعليق،
  // socket ميت) — وليس أخطاء DNS فقط — يُفعّل المسار البديل خلال 6 ثوانٍ:
  // DoH متوازي (Cloudflare+Google) + نفق CONNECT محلي يربط بالـIP مباشرة
  // مع SNI صحيح (نهج IP-in-URL القديم كان مكسوراً: Cloudflare يرفض الـTLS).
  //breaker لكل دومين 10 دقائق حتى لا يتكرر التعليق عند كل طلب.
  http.Client _httpClient = createResilientHttpClient(
    timeout: const Duration(seconds: 30),
  );

  /// ✅ (2026-09-10) طابع آخر محاولة إعادة تهيئة كسولة — تبريد 60
  /// ثانية يمنع طرق شبكة محجوبة عند كل سحب، مع السماح بالشفاء
  /// التلقائي خلال دقيقة دون إعادة فتح التطبيق.
  DateTime? _lastLazyInitAttempt;

  /// سقف التبريد بين محاولات إعادة تسجيل الدخول الكسولة
  /// (visibleForTesting ليضبطه الاختبار على صفر).
  @visibleForTesting
  Duration lazyInitCooldown = const Duration(seconds: 60);

  /// ميزانية آخر مرشح في دورة الدخول (المهلة التاريخية 15ث) — تُضاف
  /// إليها ميزانية كل مرشح سابق عبر [ResilientHttpClient.rotationDeadline].
  static const Duration _loginLastCandidateBudget = Duration(seconds: 15);

  /// عملية تهيئة واحدة مشتركة؛ تمنع عدة شاشات من إرسال login متزامن.
  Future<void>? _initializeInFlight;

  /// ✅ (2026-09-08) حقن اختباري مباشر: قاعدة بيانات + عميل HTTP وهمي
  /// + توكن — بلا login شبكي. يُتيح اختبارات عقدية لحلقة السحب كاملة
  /// (ترحيل المؤشر، أعطال الجداول الخادمية، فصل الدفع عن السحب).
  /// يعيد ضبط كل الحالة الداخلية أيضاً — المدير singleton وبدون هذا
  /// كانت حالة اختبار سابق (_fullSyncCompleted/_lastPullCursor) تتسرب
  /// للاختبار التالي وتفصل الاختبارات عن بعضها زوراً.
  @visibleForTesting
  void configureForTesting({
    required AppDatabase database,
    required http.Client httpClient,
    String? token,
    String? deviceId,
    bool fullSyncCompleted = false,
    int lastPullCursor = 0,
  }) {
    _db = database;
    _httpClient = httpClient;
    _token = token;
    _deviceId = deviceId ?? 'test-device';
    setStaticDeviceId(_deviceId);
    _fullSyncCompleted = fullSyncCompleted;
    _lastPullCursor = lastPullCursor;
    _isFullSyncInProgress = false;
    _fullSyncRemainingPages = 0;
    _failedCollectionsInLastSync.clear();
    _lastError = null;
    _currentStatus = SyncStatus.idle;
    _localColumnsCache.clear();
    _localColumnInfoCache.clear();
    _fkLogSeen.clear();
    // ✅ (مراجعة #2+#16) عزل حالة الحجر بين الاختبارات (singleton).
    // ✅ (2026-09-15) عزل سجل الانتظار بين الاختبارات (singleton).
    _quarantine.clearAll();
    // ✅ (2026-09-10) عزل حالة إعادة التهيئة الكسولة بين الاختبارات.
    _lastLazyInitAttempt = null;
    lazyInitCooldown = const Duration(seconds: 60);
    // ✅ (2026-09-10) عزل لقطة تقدم السحب بين الاختبارات (singleton).
    _lastPullProgress = SyncPullProgress(pulledRows: 0);
  }

  /// ✅ (2026-09-08) عقد القراءة: الجداول التي تخطاها الخادم في آخر
  /// دورة مزامنة. فارغة = الدورة سليمة؛ غير فارغة = فشل جزئي ويجب
  /// ألا يُعتبر full sync مكتملاً ولا المؤشر متقدماً بأمان.
  @visibleForTesting
  Set<String> get failedCollectionsInLastSync =>
      Set<String>.unmodifiable(_failedCollectionsInLastSync);

  // ─── Initialize ─────────────────────────────────────────────
  Future<void> initialize({
    AppDatabase? database,
    bool forceRetry = false,
    int loginAttempts = 3,
  }) {
    final inFlight = _initializeInFlight;
    if (inFlight != null) return inFlight;
    if (_token != null && !forceRetry && !_isTokenExpired(_token!)) {
      // توسّع دور على رمز قائم يصفّر مؤشر السحب قبل أي سحب به.
      return _notePullRoleScope(jwtRoleClaim(_token));
    }
    final operation = _initializeInternal(
      database: database,
      forceRetry: forceRetry,
      loginAttempts: loginAttempts,
    );
    _initializeInFlight = operation;
    return operation.whenComplete(() {
      if (identical(_initializeInFlight, operation)) {
        _initializeInFlight = null;
      }
    });
  }

  Future<void> _initializeInternal({
    AppDatabase? database,
    bool forceRetry = false,
    int loginAttempts = 3,
  }) async {
    if (forceRetry) {
      // ✅ كاش أعمدة الجداول (PRAGMA) قد يَعْتَق بعد ترحيل مخطط أثناء عمر
      // العملية — إعادة التهيئة الصريحة تُبطلُه فيُعاد قراءته طازجاً
      // (يطابق العقد الموثق على [_localColumnsCache]).
      _localColumnsCache.clear();
      _localColumnInfoCache.clear();
    }
    if (_token != null && !forceRetry && !_isTokenExpired(_token!)) {
      // توسّع دور على رمز قائم يصفّر مؤشر السحب قبل أي سحب به.
      await _notePullRoleScope(jwtRoleClaim(_token));
      return;
    }
    if (_token != null && _isTokenExpired(_token!)) {
      debugPrint('🔄 Cloudflare token expired/near expiry — refreshing');
      _token = null;
      Env.cloudflareAuthToken = null;
    }

    _db = database ?? _db ?? DatabaseManager.instance;

    final prefs = await SharedPreferences.getInstance();
    _deviceId = prefs.safeString('cf_device_id');
    if (_deviceId == null || _deviceId!.isEmpty) {
      _deviceId = _generateDeviceId();
      await prefs.setString('cf_device_id', _deviceId!);
    }
    setStaticDeviceId(_deviceId);

    // ✅ (مطابقة بيانات المزامنة 2026-11-29) اربط هوية الجهاز بمحرك
    // السحب القديم — كسر تعادل LWW ونسبة سجلات التعارض كانتا تعملان
    // على null (كان المصدر مفتاحاً لا يكتبه أحد).
    legacyBindDeviceIdentity(_deviceId);

    // ✅ RemoteChangeNotifier: اضبط معرّف جهازنا الحالي لتمييز تغييراتنا
    // عن تغييرات الأجهزة الأخرى.
    RemoteChangeNotifier.instance.setMyDeviceId(_deviceId!);

    // ✅ P0-B: استعادة علامة "full sync مكتملة" من الجلسة السابقة
    _fullSyncCompleted = prefs.safeBool(
      _kFullSyncCompletedKey,
      fallback: false,
    );
    _lastPullCursor = prefs.safeInt('cf_last_pull_cursor', fallback: 0, min: 0);

    // ✅ (مراجعة #2+#16) استعادة حالة الحجر الصحي للصفوف اليتيمة —
    // يجب أن تعيش عبر الجلسات حتى يُقارب bootstrap خلال دورات متتالية.
    _quarantine.restore(prefs);

    // ✅ (2026-09-08) صيانة ذاتية للمؤشر المسموم بوحدات مختلطة:
    // نسخ migration قديمة خلّفت طوابع updated_at بالميلي ثانية (‎>1e11)
    // في D1 بينما كاتب الخادم الحالي يختم بالثواني. مؤشر يقف في نطاق
    // الميلي يجعل كل الصفوف الثواني-الجديدة غير مرئية إلى الأبد
    // (‎WHERE updated_at > cursor). الطوابع الثواني تبقى تحت 1e11 حتى
    // سنة ~5138 — أي مؤشر محفوظ أكبر من ذلك = تسمم مؤكد → تصفير كامل
    // (cursor + علامة full sync + علم bootstrap) ليعيد الجهاز سحباً
    // كاملاً نظيفاً بعد نشر worker الإصلاح.
    if (_lastPullCursor > maxSanePullCursorFuture) {
      debugPrint(
        '🚨 poisoned pull cursor detected ($_lastPullCursor — ms/sentinel '
        'class, bound $maxSanePullCursorFuture) — '
        'resetting to 0 and forcing a fresh full sync',
      );
      // ✅ (2026-09-09) حدث نادر لكنه جوهري — يظهر في مركز أخطاء
      // المزامنة حتى يعرف المستخدم لماذا بدأ الجهاز سحباً كاملاً من
      // جديد.
      logError(
        title: 'مؤشر سحب مسموم (طوابع ميلي-ثانية) — تصفير وإعادة سحب كامل',
        message:
            'المؤشر المحفوظ $_lastPullCursor تجاوز الحد الآمن '
            '$maxSanePullCursor. صُفّر المؤشر وعلامة full sync '
            'ليبدأ الجهاز سحباً كاملاً نظيفاً من الـ Worker.',
        category: ErrorCategory.sync,
        source: 'sync:init',
      );
      _lastPullCursor = 0;
      _fullSyncCompleted = false;
      await prefs.setInt('cf_last_pull_cursor', 0);
      await prefs.remove(_kFullSyncCompletedKey);
      // علم «تم السحب الكامل بعد التخطي» — نفس مفتاح BootstrapFullPull
      // (تفادي استيراد دائري؛ المفتاح موثق في الطرفين).
      await prefs.remove('appwrite_pull_after_drive_skip_done');
    }

    // ✅ (2026-09-05) استعادة عدادات الإحصائيات الحقيقية بين الجلسات.
    await _loadSyncStats();

    // ✅ P0-H: استعادة أي سجلات عالقة في 'processing' من جلسة سابقة
    // (crash recovery). أي سجل 'processing' قبل restart هو بالتأكيد عالق
    // لأن الـ worker الذي حجزه مات مع إنهاء التطبيق.
    try {
      final outboxDao = OutboxDao(_db!);
      final reclaimed = await outboxDao.reclaimAllStuckProcessingOnStartup();
      if (reclaimed > 0) {
        debugPrint(
          '🔧 [P0-H] Reclaimed $reclaimed stuck outbox entries on init',
        );
      }
    } catch (e) {
      debugPrint('⚠️ Failed to reclaim stuck outbox entries: $e');
    }

    // Retry login up to N times for transient network failures (DNS,
    // socket). المسار الكسول من sync() يمرر 1 حتى لا يحجب زر السحب
    // 45 ثانية كاملة على شبكة محجوبة.
    final maxAttempts = loginAttempts.clamp(1, 10);
    for (var attempt = 1; attempt <= maxAttempts; attempt++) {
      // ✅ (2026-09-29) C3: المهلة الخارجية تُبنى على ميزانية التدوير
      // الفعلية — كانت 15ث ثابتة تلف التدوير كاملاً، فمرشح أول معلّق
      // (إسقاط SNI صامت) يستهلكها قبل الوصول إلى الجسر العامل. الآن:
      // 12ث لكل مرشح غير أخير + 15ث كاملة للأخير.
      final loginUri = Uri.parse(
        '${CloudflareConfig.workerUrl}/api/auth/login',
      );
      final loginTimeout = ResilientHttpClient.rotationDeadline(
        WorkerEndpoints.candidatesFor(loginUri).length,
        lastCandidateBudget: _loginLastCandidateBudget,
      );
      try {
        final response = await _httpClient
            .post(
              loginUri,
              headers: {'Content-Type': 'application/json'},
              body: jsonEncode({
                'username': CloudflareConfig.username,
                'password': CloudflareConfig.password,
                'device_id': _deviceId,
              }),
            )
            .timeout(loginTimeout);

        if (response.statusCode == 200) {
          final data = jsonDecode(response.body) as Map<String, dynamic>;
          _token = data['token'] as String?;
          Env.cloudflareAuthToken = _token;
          _initError = null;
          // نطاق رؤية السحب من دور الدخول (أو ادعاء JWT عند غيابه).
          final loginUser = data['user'];
          await _notePullRoleScope(
            (loginUser is Map ? loginUser['role']?.toString() : null) ??
                jwtRoleClaim(_token),
          );
          // ✅ نجاح تسجيل الدخول يصفّر تبريد المحاولة الكسولة.
          _lastLazyInitAttempt = null;
          debugPrint(
            '✅ CloudflareSyncManager initialized — device: $_deviceId '
            '(attempt $attempt/$maxAttempts)',
          );
          return;
        } else {
          _initError = 'Login failed: ${response.statusCode}';
          debugPrint('⚠️ Cloudflare login failed: ${response.body}');
          // ✅ سجل في شاشة تتبع الأخطاء
          logHttpError(
            title: 'فشل تسجيل الدخول (Cloudflare)',
            statusCode: response.statusCode,
            responseBody: response.body,
            source: 'sync:login',
          );
          // ✅ (2026-09-29) C5: 429/502/503/504 عابرة — إعادة داخل الدورة
          // باحترام Retry-After (بسقف)، بدل ترك الجلسة فارغة 60ث كاملة.
          if (_isTransientLoginStatus(response.statusCode) &&
              attempt < maxAttempts) {
            final delay = _loginRetryDelay(response, attempt);
            if (delay != null) {
              debugPrint(
                '⏳ Cloudflare login HTTP ${response.statusCode} (transient) '
                '— retrying in ${delay.inSeconds}s '
                '(attempt $attempt/$maxAttempts)',
              );
              await Future<void>.delayed(delay);
              continue;
            }
          }
          return;
        }
      } catch (e) {
        // ✅ سجل في شاشة تتبع الأخطاء
        logError(
          title: 'استثناء أثناء تسجيل الدخول',
          message: e.toString(),
          category: ErrorCategory.auth,
          source: 'sync:login',
        );
        final errStr = e.toString();
        final isTransient =
            errStr.contains('Failed host lookup') ||
            errStr.contains('No address associated with hostname') ||
            errStr.contains('SocketException') ||
            errStr.contains('HandshakeException') ||
            errStr.contains('TimeoutException');

        if (isTransient && attempt < maxAttempts) {
          debugPrint(
            '⚠️ Cloudflare init attempt $attempt failed (transient), retrying in 2s: $e',
          );
          await Future<void>.delayed(const Duration(seconds: 2));
          continue;
        }

        // Final attempt failed — set actionable error message
        if (errStr.contains('Failed host lookup') ||
            errStr.contains('No address associated with hostname')) {
          _initError =
              'لا يمكن الوصول إلى خادم Cloudflare (${CloudflareConfig.workerUrl}). '
              'تأكد من اتصالك بالإنترنت وأن الشبكة لا تحظر الدومين workers.dev. '
              'الخطأ الأصلي: $e';
        } else if (errStr.contains('SocketException') ||
            errStr.contains('HandshakeException')) {
          _initError =
              'فشل الاتصال بخادم Cloudflare. تحقق من الشبكة وأعد المحاولة. '
              'الخطأ الأصلي: $e';
        } else if (errStr.contains('TimeoutException')) {
          _initError =
              'تعذّر الوصول إلى خادم المزامنة خلال المهلة '
              '(${loginTimeout.inSeconds} ثانية). '
              'حاول التطبيق تلقائياً المسار البديل (DoH + اتصال مباشر) — إن '
              'استمر الفشل فالشبكة نفسها لا تصل إلى workers.dev: جرّب '
              'تغيير الشبكة (Wi-Fi/بيانات) أو VPN. الخطأ الأصلي: $e';
        } else {
          _initError = 'Init error: $e';
        }
        debugPrint('⚠️ CloudflareSyncManager init error: $e');
        return;
      }
    }
  }

  /// ✅ (2026-09-29) C7: إبطال توكن رفضه الخادم (401/403) من خارج
  /// المدير (فحص صحة D1) — نفس أثر مسار الدفع: تصفير `_token` يشعل
  /// إعادة الدخول الكسولة في المزامنة القادمة فوراً (بلا تبريد).
  /// مشروط بالتطابق: إن صدرت جلسة أحدث أثناء طلب الفحص فلا تُمس.
  /// يعيد true إن أُبطل شيء فعلاً.
  bool invalidateRejectedToken(String rejectedToken) {
    if (rejectedToken.isEmpty) return false;
    var changed = false;
    if (_token == rejectedToken) {
      _token = null;
      _lastLazyInitAttempt = null;
      changed = true;
    }
    if (Env.cloudflareAuthToken == rejectedToken) {
      Env.cloudflareAuthToken = null;
      changed = true;
    }
    if (changed) {
      debugPrint('🔑 Cloudflare token rejected by server — invalidated');
    }
    return changed;
  }

  /// ✅ (2026-09-29) C5: رموز دخول عابرة تستحق إعادة المحاولة داخل
  /// نفس الدورة — 429 (بعد Retry-After) و502/503/504 (خلل مؤقت في
  /// الجسر/الحافة). 401/400/500 نهائية: إعادتها لا تغيّر النتيجة.
  static bool _isTransientLoginStatus(int code) =>
      code == 429 || code == 502 || code == 503 || code == 504;

  /// أقصى انتظار مقبول لـ Retry-After داخل دورة الدخول — ما زاد يُترك
  /// لدورة الدخول الكسولة التالية بدل حجب المُنادي.
  static const int _maxLoginRetryAfterSeconds = 20;

  /// زمن الانتظار قبل إعادة دخول عابر؛ null = لا تنتظر (أوقف الحلقة).
  static Duration? _loginRetryDelay(http.Response response, int attempt) {
    if (response.statusCode == 429) {
      final raw =
          response.headers['retry-after'] ?? response.headers['Retry-After'];
      final seconds = int.tryParse(raw?.trim() ?? '') ?? 5;
      if (seconds > _maxLoginRetryAfterSeconds) return null;
      return Duration(seconds: seconds < 1 ? 1 : seconds);
    }
    return Duration(seconds: 2 * attempt);
  }

  /// ✅ (2026-09-29) مقارنة جيل الخادم في رد السحب بالمحفوظ محلياً.
  /// يعيد true فقط حين تغيّر الجيل **ويجب** التخلي عن الصفحة الحالية
  /// (بُنيت على مؤشر من جيل سابق). الحالات:
  ///  - worker قديم بلا epoch → لا شيء (توافق خلفي).
  ///  - أول مشاهدة (لا محفوظ) → تبنٍّ صامت: الأجهزة القائمة لا تعيد سحباً
  ///    كاملاً مكلفاً لمجرد ترقية التطبيق.
  ///  - جيل مختلف وهذه أول صفحة من سحب يبدأ من الصفر أصلاً → تبنٍّ
  ///    والمتابعة (الصفحة صحيحة للجيل الجديد).
  ///  - جيل مختلف غير ذلك → حفظ الجيل الجديد + تصفير المؤشر وعلامة
  ///    full sync (في الذاكرة وprefs) → true.
  Future<bool> _handleServerEpoch(
    Object? rawEpoch, {
    required bool pageBuiltFromZero,
  }) async {
    final epoch = rawEpoch is String ? rawEpoch.trim() : '';
    if (epoch.isEmpty) return false;
    final prefs = await SharedPreferences.getInstance();
    final stored = prefs.safeString(kSyncEpochKey);
    if (stored == epoch) return false;
    await prefs.setString(kSyncEpochKey, epoch);
    if (stored == null || stored.isEmpty || pageBuiltFromZero) return false;

    _lastPullCursor = 0;
    _fullSyncCompleted = false;
    await prefs.setInt('cf_last_pull_cursor', 0);
    await prefs.remove(_kFullSyncCompletedKey);
    logError(
      title: 'تغيّر جيل بيانات الخادم — إعادة مزامنة كاملة',
      message:
          'epoch الخادم تغيّر ($stored → $epoch): جراحة بيانات خادمية '
          '(استعادة/إعادة استيراد). صُفّر المؤشر وعلامة full sync، '
          'ويُعاد السحب من الصفر تلقائياً.',
      category: ErrorCategory.sync,
      source: 'sync:pull',
      severity: LogLevel.warning,
    );
    debugPrint('🔁 Server epoch changed $stored → $epoch — full re-pull');
    return true;
  }

  bool _isTokenExpired(String token) {
    try {
      final parts = token.split('.');
      // التوكنات المحقونة في اختبارات العقد ليست JWT؛ يتركها هذا الحارس
      // كما هي، بينما كل توكن Worker الحقيقي يمر عبر فحص exp أدناه.
      if (parts.length != 3) return false;
      final payload = jsonDecode(
        utf8.decode(base64Url.decode(base64Url.normalize(parts[1]))),
      );
      final exp = (payload as Map<String, dynamic>)['exp'];
      // ✅ (2026-09-15) مواءمة عقد التوكن طويل الأجل: غياب exp مقصود —
      // JWT_EXPIRY_HOURS="0" يصدر توكنات بلا exp والقبول بالتوقيع وحده
      // (مطابق لـ verifyToken في worker). اعتبارها منتهية هنا كان سيصنع
      // حلقة دخول لانهائية: null → login → توكن بلا exp → «منتهي» → null.
      // الإبطال المقصود يدوي فقط (تدوير JWT_SECRET) فيُكشف عبر 401.
      if (exp == null) return false;
      // قيمة exp مشوهة (ليست رقمًا) → نعاملها كمنتهية لعدم الثقة فيها،
      // فتشعل إعادة الدخول بدل الاعتماد على توكن غير مفهوم.
      if (exp is! num) return true;
      // هامش دقيقة يمنع بدء دورة طويلة بتوكن سينتهي أثناءها — للتوكنات
      // القديمة المحمّلة exp فقط (توافق خلفي قبل نشر العقد الجديد).
      return exp.toInt() <= DateTime.now().millisecondsSinceEpoch ~/ 1000 + 60;
    } catch (_) {
      return true;
    }
  }

  // ─── Register Device ────────────────────────────────────────
  Future<String> registerDevice() async {
    if (_token == null || _deviceId == null) {
      throw StateError('Not initialized');
    }

    final response = await _httpClient
        .post(
          Uri.parse('${CloudflareConfig.workerUrl}/api/devices/register'),
          headers: {
            'Authorization': 'Bearer $_token',
            'Content-Type': 'application/json',
          },
          body: jsonEncode({
            'deviceId': _deviceId,
            'platform': 'android',
            // ✅ (2026-09-05) هوية الصف المتزامن — تتقارب مسارات REST
            // وoutbox على صف واحد في D1 (نفس local_uuid).
            'localUuid': _deviceId,
          }),
        )
        // 20s (كانت 10s): المسار السريع قد يستهلك حتى 6s قبل تشغيل
        // المسار البديل (DoH + نفق) — 10s كانت تقطع البديل قبل اكتماله.
        .timeout(const Duration(seconds: 20));

    if (response.statusCode == 200) {
      debugPrint('✅ Device registered: $_deviceId');
      // ✅ devices لا يُدفع كبيانات مزامنة عادية (قرار المالك
      // 2026-12-17، تكافؤ Kotlin): التسجيل/الحضور/FCM عبر REST
      // أعلاه فقط، والصف المحلي يبقى كما هو. لا outbox هنا.
      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      final payload = _deviceSyncPayload(platform: 'android', now: now);
      await _writeLocalDeviceRow(payload);
      return _deviceId!;
    }
    // ✅ سجل في شاشة تتبع الأخطاء
    logHttpError(
      title: 'فشل تسجيل الجهاز',
      statusCode: response.statusCode,
      responseBody: response.body,
      source: 'sync:device_register',
    );
    throw Exception('Device registration failed: ${response.statusCode}');
  }

  // ─── Set FCM Token ──────────────────────────────────────────
  Future<void> setFcmToken(String token) async {
    if (_token == null || _deviceId == null) return;

    try {
      await _httpClient
          .post(
            Uri.parse('${CloudflareConfig.workerUrl}/api/devices/register'),
            headers: {
              'Authorization': 'Bearer $_token',
              'Content-Type': 'application/json',
            },
            body: jsonEncode({
              'deviceId': _deviceId,
              'fcmToken': token,
              'platform': 'android',
            }),
          )
          // 20s (كانت 10s) — نفس سبب registerDevice أعلاه.
          .timeout(const Duration(seconds: 20));
      debugPrint('✅ FCM token set for device: $_deviceId');
      // devices عبر REST فقط — لا outbox (انظر registerDevice).
      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      final payload = _deviceSyncPayload(
        fcmToken: token,
        platform: 'android',
        now: now,
      );
      await _writeLocalDeviceRow(payload);
    } catch (e) {
      debugPrint('⚠️ Set FCM token error: $e');
    }
  }

  // ─── Device sync row (local landing zone + outbox) ────────
  // ✅ (2026-09-05) حمولة مزامنة devices بصيغة snake_case مطابقة لأعمدة
  // جدول D1 (schema.sql + migrations/0004). الهوية: local_uuid =
  // deviceId (مستقر وفريد لكل تثبيت) — عمود device_id الموحّد هو
  // هوية الجهاز وعمود SyncFields.device_id (جهاز الكاتب) معاً.
  Map<String, dynamic> _deviceSyncPayload({
    required int now,
    String? fcmToken,
    String? platform,
    String? deviceName,
  }) {
    final deviceId = _deviceId ?? '';
    return <String, dynamic>{
      'local_uuid': deviceId,
      'device_id': deviceId,
      if (deviceName != null) 'device_name': deviceName,
      if (platform != null) 'platform': platform,
      if (fcmToken != null) 'fcm_token': fcmToken,
      'status': 'active',
      'is_active': 1,
      'last_active': now,
      'updated_at': now,
      'last_modified': now,
      'last_modified_epoch': now,
      'version': 1,
      'origin': 'local',
      'vector_clock': jsonEncode(<String, int>{
        if (deviceId.isNotEmpty) deviceId: 1,
      }),
    };
  }

  /// كتابة/تحديث صف الجهاز محلياً (landing zone السحب ومصدر رفع D1).
  /// فشل الكتابة المحلية مساعد فقط — لا يُفشل التسجيل.
  Future<void> _writeLocalDeviceRow(Map<String, dynamic> syncPayload) async {
    try {
      final db = _db;
      if (db == null) return;
      final localUuid = syncPayload['local_uuid'] as String?;
      if (localUuid == null || localUuid.isEmpty) return;

      final existingRows = await db
          .customSelect(
            'SELECT id, version FROM devices WHERE local_uuid = ? LIMIT 1',
            variables: [Variable.withString(localUuid)],
          )
          .get();
      if (existingRows.isNotEmpty) {
        final existingVersion =
            (existingRows.first.data['version'] as int?) ?? 0;
        final fields = Map<String, dynamic>.from(syncPayload)
          ..remove('local_uuid')
          ..remove('created_at')
          ..['version'] = existingVersion + 1;
        final setClauses = fields.keys.map((c) => '$c = ?').join(', ');
        await db.customStatement(
          'UPDATE devices SET $setClauses WHERE local_uuid = ?',
          [...fields.values, localUuid],
        );
      } else {
        final row = <String, dynamic>{
          ...syncPayload,
          'device_name': syncPayload['device_name'] ?? '',
          'status': syncPayload['status'] ?? 'active',
          'is_active': syncPayload['is_active'] ?? 1,
          'created_at':
              (syncPayload['created_at'] ?? syncPayload['updated_at']) as int,
          'created_at_epoch': 0,
        }..remove('id');
        final localUuid = row['local_uuid'];
        if (localUuid is! String || localUuid.trim().isEmpty) {
          throw StateError('Cloudflare device snapshot is missing local_uuid');
        }
        final columns = row.keys.map((column) => '"$column"').join(', ');
        final placeholders = row.keys.map((_) => '?').join(', ');
        final updates = row.keys
            .where((column) => column != 'local_uuid')
            .map((column) => '"$column" = excluded."$column"')
            .join(', ');
        await db.customStatement(
          'INSERT INTO devices ($columns) VALUES ($placeholders) '
          'ON CONFLICT(local_uuid) DO UPDATE SET $updates',
          row.values.toList(),
        );
      }
    } catch (e) {
      debugPrint('⚠️ devices local row write failed: $e');
    }
  }

  // ─── Sync (push + pull) ─────────────────────────────────────
  ///
  /// ✅ P0-I: قفل re-entrancy — يمنع تشغيل عمليتي sync متداخلتين.
  /// قبل هذا الإصلاح، كان autoSync timer + onResume + manualSync
  /// يمكن أن يتداخلوا وكلهم يقرأون/يكتبون نفس outbox.
  /// نُعيد SyncResult خاص للإشارة للتخطّي (وليس خطأ).
  ///
  /// ✅ P0-B: إذا لم تكن full sync مكتملة بعد، فإن sync() ينفّذ full pull
  /// (cursor=0 implicit since not completed) ولا يضع checkpoint نهائي
  /// إلا بعد اكتمال pagination حتى exhaustion.
  Future<SyncResult> sync({
    bool push = true,
    bool pull = true,
    bool deltaOnly = false,
    bool forcePull = false,
    bool silent = false,
    bool forceRetry = false,
    bool fullReset = false,
  }) => SyncLocks.runMain(
    () => _syncUnlocked(
      push: push,
      pull: pull,
      deltaOnly: deltaOnly,
      forcePull: forcePull,
      silent: silent,
      forceRetry: forceRetry,
      fullReset: fullReset,
    ),
  );

  Future<SyncResult> _syncUnlocked({
    bool push = true,
    bool pull = true,
    bool silent = false,
    bool forceRetry = false,
    // ✅ توافق Drop-in (perf call-sites: dashboard_screen deltaOnly،
    // dashboard_sync_button/enhanced_sync_button forcePull):
    // deltaOnly = سحب دلتا فقط بلا رفع ولا full-sync bootstrap —
    // نفس عقد realtimeTriggeredPull؛ forcePull = طلب صريح من المستخدم
    // — المدير الحالي لا يملك حارس فاصل زمني على sync() (الأداء مُدار
    // بالـ auto-sync timer وP0-I)، فيُقبل ويُنفّذ السحب كالمعتاد.
    bool deltaOnly = false,
    bool forcePull = false,
    bool fullReset = false,
  }) async {
    _silentCycle = silent;
    // ✅ المرحلة 6 (Dual-Run): مفتاح الإيقاف عن بُعد — disabled يعني
    // عودة آمنة للمحلي بلا مزامنة سحابية (خطة الرجوع: دقائق).
    if (!await CloudflareDualRunService().isCloudflareSyncEnabled()) {
      debugPrint('⏸️ Cloudflare sync disabled remotely (kill switch)');
      return SyncResult(
        status: SyncStatus.idle,
        timestamp: DateTime.now(),
        duration: Duration.zero,
        errorMessage: 'Cloudflare sync disabled remotely (kill switch)',
      );
    }
    // ✅ (2026-09-05) مفتاح الإيقاف المحلي — «تفعيل مزامنة Appwrite»
    // في شاشة إعدادات المزامنة (sync_enabled، افتراضه مفعّل).
    // سابقاً كان يوقف الحلقات الخلفية فقط بينما المزامنة اليدوية
    // تتجاهله — سلوك إنتاج غير متوقع. OFF يعني OFF لكل المسارات.
    try {
      final prefs = await SharedPreferences.getInstance();
      final locallyEnabled = prefs.safeBool('sync_enabled', fallback: true);
      if (!locallyEnabled) {
        debugPrint('⏸️ Sync disabled locally (sync_enabled=false)');
        return SyncResult(
          status: SyncStatus.idle,
          timestamp: DateTime.now(),
          duration: Duration.zero,
          errorMessage: 'Sync disabled locally (sync_enabled=false)',
        );
      }
    } catch (_) {
      // فشل قراءة التفضيل لا يجوز أن يمنع المزامنة (fail-open مثل المفتاح البعيد).
    }
    if ((_token == null || _isTokenExpired(_token!)) &&
        (forcePull || _db != null)) {
      // ✅ (2026-09-10) إعادة تهيئة كسولة: كان فشل تسجيل الدخول عند
      // الإقلاع (شبكة محجوبة/DoH معطّل) يتطلب إعادة فتح التطبيق حرفياً —
      // أي سحب لاحق ينتهي بـ«Not initialized» حتى لو شفيت الشبكة
      // والتطبيق مفتوح. الآن sync() يجرّب تسجيل الدخول مرة واحدة
      // (محاولة واحدة + تبريد 60 ثانية) قبل إعلان الفشل.
      //
      // ✅ (2026-09-13) إصلاح «لا يسجل دخول تلقائياً» — تقرير مستخدم
      // بلقطة شاشة (v1.2.0.4541): السحب اليدوي كان يُصطدم بحارسين
      // يمنعان أي محاولة دخول رغم أن الشبكة والاعتمادات المدمجة سليمتان:
      //  1) حارس _db != null: مدير لم يكتمل تهيئته بعد (ضغط المستخدم
      //     سحباً خلال ثوانٍ الإقلاع الأولى) يفشل فوراً بلا أي محاولة.
      //  2) تبريد 60 ثانية: محاولة إقلاع فاشلة واحدة تُصمّد كل السحب
      //     اليدوي لدقيقة كاملة حتى مع شفاء الشبكة (وهذا ما ظهر في
      //     اللقطة: فحص الاتصال نجح والسحب رُفض).
      // الآن: forcePull (طلب المستخدم الصريح) يتجاوز التبريد ويسمح
      // بتهيئة مدير عذراء كاملة — بينما حلقات الخلفية/الدلتا تبقى
      // خاضعة للحارسين كما هي (عقود الاختبارات Hermetic سليمة:
      // كل اختبارات التبريد تنادي sync() بلا forcePull).
      //
      // ⚠️ حارس _db != null يبقى للمسار العادي (بلا forcePull): مدير
      // عذراء بلا تهيئة يبقى «Not initialized» فوراً — لا قاعدة بيانات
      // ولا IO ثقيل من مسار مزامنة لم يُهيأ (عقد اختبارات الويدجت).
      final now = DateTime.now();
      final last = _lastLazyInitAttempt;
      final cooldownPassed =
          last == null || now.difference(last) >= lazyInitCooldown;
      if (forcePull || cooldownPassed) {
        _lastLazyInitAttempt = now;
        debugPrint(
          '🔄 [Sync] token missing/expired — lazy re-login attempt '
          '(cooldown ${lazyInitCooldown.inSeconds}s'
          '${forcePull ? ', bypassed: manual forcePull' : ''})',
        );
        try {
          await initialize(loginAttempts: 1);
        } catch (e) {
          debugPrint('⚠️ [Sync] lazy re-login failed: $e');
        }
      }
    }
    if (_token == null) {
      return SyncResult(
        status: SyncStatus.failed,
        timestamp: DateTime.now(),
        duration: Duration.zero,
        errorMessage: 'Not initialized',
      );
    }
    // يجب أن يسبق Delta-only تهيئة الدخول الكسولة. قبل هذا الترتيب كان
    // التطبيق العائد من الخلفية يملك full-sync مكتملة لكن توكنه غير محمّل،
    // فيعود المسار مبكراً ولا يحاول تسجيل الدخول حتى مع forcePull اليدوي.
    if (deltaOnly) {
      if (_syncInProgress) {
        return SyncResult(
          status: SyncStatus.idle,
          timestamp: DateTime.now(),
          duration: Duration.zero,
          errorMessage: 'Sync already in progress',
        );
      }
      _syncInProgress = true;
      bool ok = false;
      // ✅ (2026-09-15) عدّاد السحب يجب أن يصل للنتيجة — كان الإصلاح
      // السابق يهمل القيمة المرجعة من _pullChanges فيُبلّغ الواجهة
      // «0 سجلات» بعد كل سحب دلتا ناجح (عقد sync_pull_contract_test).
      int pulled = 0;
      String? deltaError;
      try {
        pulled = await _pullChanges(deltaOnly: true);
        ok = true;
      } catch (e) {
        deltaError = e.toString();
      } finally {
        _syncInProgress = false;
      }
      return SyncResult(
        status: ok ? SyncStatus.success : SyncStatus.idle,
        timestamp: DateTime.now(),
        duration: Duration.zero,
        recordsPulled: pulled,
        errorMessage: ok ? null : deltaError,
      );
    }

    // ✅ P0-I: قفل re-entrancy
    if (_syncInProgress) {
      debugPrint('⚠️ Sync already in progress — skipping this call');
      return SyncResult(
        status: SyncStatus.idle,
        timestamp: DateTime.now(),
        duration: Duration.zero,
        errorMessage: 'Sync already in progress',
      );
    }
    _syncInProgress = true;

    final startTime = DateTime.now();
    _currentStatus = SyncStatus.syncing;
    _emitStatus(SyncStatus.syncing);
    // ✅ (2026-09-08) عقد «فشل الدورة السابقة لا يلوّث هذه الدورة»:
    // تُفرَّغ المجموعة عند بداية كل دورة، فتصف «فشل آخر مزامنة» حرفياً.
    // قبل هذا: خطأ جدول عابر واحد كان يجعل كل الدورات اللاحقة
    // «فاشلة جزئياً» إلى الأبد حتى بعد شفاء الجدول.
    _failedCollectionsInLastSync.clear();
    int recordsPushed = 0;
    int recordsPulled = 0;
    String? errorMessage;

    // ✅ تكافؤ Kotlin (performSyncNow): فشل الرفع يقطع الدورة فلا
    // سحب فوق تعديلات محلية غير مؤكدة — الاستثناء الوحيد سحب دلتا
    // فوري بعد رفض سحب صلاحية (ليصل app_users المحدّث فيعمل حارس
    // الجلسة)، وهو نفسه محجوب ببوابة outbox داخل _pullChanges.
    // التقارير تبقى مستقلة: خطأ الرفع لا يُبتلع في خطأ السحب.
    String? pushError;
    String? pullError;
    var permissionRevokedOnPush = false;
    try {
      if (push) {
        try {
          final pushOutcome = await _pushOutbox(forceRetry: forceRetry);
          recordsPushed = pushOutcome.pushed;
          permissionRevokedOnPush = pushOutcome.permissionRevoked;
        } catch (e) {
          pushError = e.toString();
          logError(
            title: 'فشل دورة الدفع (السحب مستمر)',
            message: pushError,
            category: ErrorCategory.sync,
            source: 'sync:push',
          );
        }
      }
      // ✅ سحب صلاحية وصل برفض الرفع: delta pull فوري ولو كانت
      // الدورة رفعاً فقط، ليصل app_users المحدّث فيعمل حارس
      // الجلسة ويقطعها الآن لا عند الدورة التالية. دلتا حصراً
      // عند فرضه (لا full bootstrap من رفض رفع).
      // فشل رفع بلا سحب صلاحية يقطع الدورة: لا سحب هذه الدورة.
      if ((pull && pushError == null) || permissionRevokedOnPush) {
        try {
          // H4: تصفير fullSync داخل القفل وبعد الرفع وبوابة
          // outbox — لا تصفير قبل push ناجح وبوابة مفتوحة، ففشل
          // الرفع/البوابة يترك نقطة التفتيش الحالية كما هي.
          if (fullReset && pull && pushError == null) {
            final unacknowledged = await _pullGateBlockCount();
            if (!OutboxPullPolicy.canPull(
              undeliveredOutboxCount: unacknowledged,
            )) {
              throw Exception(
                OutboxPullPolicy.blockedMessage(
                  undeliveredOutboxCount: unacknowledged,
                ),
              );
            }
            clearHistory();
            final prefs = await SharedPreferences.getInstance();
            await prefs.remove('cf_last_pull_cursor');
            await prefs.remove(_kFullSyncCompletedKey);
            debugPrint(
              '🔄 Full sync: cursor reset inside lock after push+gate',
            );
          }
          recordsPulled = await _pullChanges(deltaOnly: deltaOnly || !pull);
        } catch (e) {
          pullError = e.toString();
          // _pullChanges يسجّل أخطاءه بنفسه (شبكة/HTTP/JSON) —
          // هنا نلتقط فقط لفصل الدورات ومنع القفز للـ catch الخارجي.
        }
      }

      // ✅ P0-B/P0-C: لا نعتبر المزامنة "نجحت" إلا إذا لم تكن هناك
      // collections فاشلة ولا خطأ دفع ولا خطأ سحب في هذه الدورة.
      if (pushError == null &&
          pullError == null &&
          _failedCollectionsInLastSync.isEmpty) {
        _currentStatus = SyncStatus.success;
        _emitStatus(SyncStatus.success);
        _lastError = null;
      } else {
        // ✅ P0-C: فشل جزئي أو كلي — الـ checkpoint عولج داخل _pullChanges
        // (تراجع إلى ما قبل أول صفحة معطوبة)، والحالة failed لإعلام
        // المستخدم وإعادة المحاولة.
        _currentStatus = SyncStatus.failed;
        _emitStatus(SyncStatus.failed);
        final parts = <String>[
          if (pushError != null) 'push: $pushError',
          if (pullError != null) 'pull: $pullError',
          if (_failedCollectionsInLastSync.isNotEmpty)
            'failed collections: ${_failedCollectionsInLastSync.join(', ')}',
        ];
        errorMessage = 'Partial sync failure — ${parts.join(' | ')}';
        _lastError = errorMessage;
        logError(
          title: 'فشل مزامنة جزئي',
          message: errorMessage,
          category: ErrorCategory.sync,
          source: 'sync:sync()',
        );
      }
    } catch (e) {
      _currentStatus = SyncStatus.failed;
      _emitStatus(SyncStatus.failed);
      errorMessage = e.toString();
      _lastError = errorMessage;
      // ✅ سجل في شاشة تتبع الأخطاء (إذا لم يكن مسجلاً بالفعل)
      // الدفع/السحب يسجلون بمفردهم — هذا لالتقاط أي استثناء آخر
      if (!errorMessage.contains('Push failed') &&
          !errorMessage.contains('Pull failed') &&
          !errorMessage.contains('Login failed') &&
          !errorMessage.contains('Device registration')) {
        logError(
          title: 'فشل المزامنة',
          message: errorMessage,
          category: ErrorCategory.sync,
          source: 'sync:sync()',
        );
      }
    } finally {
      _syncInProgress = false;
    }

    // ✅ (2026-09-05) تسجيل نتائج الدورة الفعلية في الإحصائيات —
    // نقطة اكتمال وحيدة بعد try/catch؛ الحروب المبكرة (kill switch،
    // deltaOnly، قفل re-entrancy) تعود قبلها فلا تُحتسب دورات.
    await _recordSyncOutcome(
      success: _currentStatus == SyncStatus.success,
      pushed: recordsPushed,
      pulled: recordsPulled,
      startedAt: startTime,
    );

    return SyncResult(
      status: _currentStatus,
      timestamp: startTime,
      duration: DateTime.now().difference(startTime),
      recordsPushed: recordsPushed,
      recordsPulled: recordsPulled,
      errorMessage: errorMessage,
    );
  }

  // ─── Push outbox to D1 ──────────────────────────────────────
  /// يعيد عدد المرفوع وهل رفض الخادم عملية بسحب صلاحية
  /// (`permission_revoked`) — المستدعي يطلب عندها delta pull
  /// فورياً ليصل `app_users` ويعمل حارس الجلسة.
  Future<({int pushed, bool permissionRevoked})> _pushOutbox({
    bool forceRetry = false,
  }) async {
    if (_db == null) return (pushed: 0, permissionRevoked: false);

    // ✅ (fix R1) احترام تهدئة 429 — نفحص قبل أي reclaim حتى لا تبقى
    // السجلات عالقة في حالة processing طوال فترة التهدئة.
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    if (nowMs < _pushCooldownUntil.millisecondsSinceEpoch) {
      final remaining = _pushCooldownUntil.difference(DateTime.now()).inSeconds;
      debugPrint(
        '⏳ Push: rate-limit cooldown نشط — تخطي الدفعة ($remaining(s) متبقية)',
      );
      return (pushed: 0, permissionRevoked: false);
    }

    int totalPushed = 0;
    var permissionRevoked = false;

    final outboxDao = OutboxDao(_db!);

    // ✅ (2026-09-06) استرجاع السجلات العالقة قبل التفريغ — reclaimForPush
    // وُجدت لهذا الغرض تحديداً (وثيقتها في outbox_dao.dart: «يُستدعى في
    // بداية طور الرفع») لكن الاستدعاء ضاع عند إعادة كتابة المدير السحابي.
    // بدونه: سجلات 'processing' عالقة (جلسة رفع انقطعت) تُحصى في عدّاد زر
    // الرفع (countUndeliveredToPrimary تشمل processing) بينما حلقة الرفع
    // أدناه تختار pending/failed فقط → زر «رفع التغييرات» يبقى مفعّلاً
    // للأبد ولا يفرّغ العداد. failed ≤ 5 محاولات تُعاد أيضاً إلى pending
    // — الضغط على الزر طلب صريح من المستخدم بإعادة المحاولة.
    try {
      // الرفع مُسلسَل بقفل _syncInProgress ومسار الرفع الحالي لا
      // يحجز processing أصلاً، فأي صف processing عند بداية الدورة
      // يتيم من دورة انقطعت/أُلغيت — يُسترد فوراً بلا انتظار عتبة
      // 30 ثانية كانت تتخطاه فيُختتم الرفع ناجحاً بصفر ويبقى
      // عالقاً حتى محفّز لاحق قد لا يأتي. إعادة الإرسال بنفس
      // مفتاح idempotency آمنة ولو وصل الطلب السابق الخادم.
      await outboxDao.reclaimForPush(retryProcessingImmediately: true);
    } catch (e) {
      // فشل الاسترجاع لا يجوز أن يمنع رفع السجلات السليمة
      debugPrint('⚠️ reclaimForPush failed (push continues): $e');
    }

    // ✅ devices لا يُدفع كبيانات مزامنة عادية: صفوف outbox إرثية
    // له (تسجيل/FCM صارا عبر REST فقط) تُخفى بدل دفعها أو بقائها
    // في عدّاد المعلّق للأبد — إخفاء لا حذف فعلي (قاعدة المالك:
    // «لا حذف إخفاء فقط») فتبقى قابلة للفحص. الصف المحلي
    // والتسجيل لا يُمسان. الليالي الإرثية بلا علامة تعديل سعر
    // تُخفى كذلك؛ ليالي إنشاء/تعديل/إلغاء تعديل سعر أو تفاوض أو
    // حذف حجز تحمل `__upload_booking_totals` فتسافر (نظير Kotlin).
    try {
      await outboxDao.hideLegacyDevicesAndNights();
    } catch (e) {
      debugPrint('⚠️ devices/nights outbox hide failed (push continues): $e');
    }

    // ✅ تنظيف تعارضات dead-letter الواصلة: سجل dead-letter بلا
    // صف outbox مقابله يعني أن الصف وصل الخادم ونُظّف من الطابور
    // أو تُجاهل صراحة — يُحذف تلقائياً. التعارضات الحقيقية لا تُمس.
    await _cleanupOrphanedDeadLetterConflicts();

    // ✅ حلقة الرفع: تكرر حتى يفرغ outbox من كل السجلات العالقة
    // هذا يضمن أن زر "رفع التغييرات" يرفع كل التغييرات دفعة واحدة
    // وليس فقط أول 25 سجل.
    //
    // ✅ (مراجعة 2026-09-09 #14) احترام سقف المحاولات: reclaimForPush
    // يعيد failed بـ attempts ≤ 5 إلى pending عمداً ويترك الأعلى من ذلك
    // للمؤقت الدوري retryFailedWithBackoff (backoff كل 30 دقيقة) — لكن
    // هذا الاختيار كان يلتقط failed بأي عدد محاولات فبطل الـ backoff
    // كلياً: سجل سام (رفض خادمي مزمن) يُدفع في كل دورة بلا تهدئة.
    // الآن: الاختيار يحترم backoff الأسّي من طابع آخر فشل، ولا
    // يُدفن العابر/التعارض مهما تكرر (في _pushBatch).
    //
    // ✅ (مراجعة #14 — الجزء الدقيق) ما فشل في هذا الاستدعاء لا يُعاد
    // اختياره في نفس الاستدعاء: كان الحلقة تعيد دفع الفاشل بعد كل
    // تكرار ناجح واحد (تقدم صفّ واحد يكفي لاستمرار الحلقة) — نفس
    // بطلان الـ backoff على المستوى الدقيق.
    final failedThisCall = <int>{};
    // ✅ (2026-11-05) حاجز دفاعي حتمي: سقف الخادم MAX_BATCH_SIZE=100
    // (worker/src/sync.ts:23 — أي دفعة أكبر تُرفض 400 فيتوقف الدفع
    // كله). المُحسِّن يعيد 10..100 حسب الجهاز، والسقف هنا يمنع أي
    // قيمة مستقبلية من كسر عقد الخادم (درس دفعة 150).
    const serverPushBatchCap = 100;
    final optimizerBatch = WeakDeviceOptimizer.instance.syncBatchSize;
    final pushBatchLimit = optimizerBatch > serverPushBatchCap
        ? serverPushBatchCap
        : optimizerBatch;
    while (true) {
      // ✅ أهلية backoff تُفلتر في SQL قبل LIMIT (selectPushCandidates):
      // صف فشل حديثاً لا يُرسل في الدورات التلقائية حتى ينقضي
      // تأخيره الأسّي، واليدوي/عودة الاتصال (forceRetry) يتجاوزه
      // صراحةً — وأكثر من 500 failed أقدم داخل تهدئته لا يحجب
      // pending مؤهلاً أحدث كما كان يفعل أخذ أقدم 500 ثم الفلترة.
      final pending = await outboxDao.selectPushCandidates(
        limit: pushBatchLimit,
        nowEpochSec: DateTime.now().millisecondsSinceEpoch ~/ 1000,
        forceRetry: forceRetry,
        excludeIds: failedThisCall,
      );

      if (pending.isEmpty) break;

      final outcome = await _pushBatch(pending);
      totalPushed += outcome.pushed;
      permissionRevoked = permissionRevoked || outcome.permissionRevoked;
      failedThisCall.addAll(outcome.failedIds);

      // إذا فشل الرفع (0 سجل مرفوع) بلا تقدم، توقف — ستبقى
      // العالقة. دفن صفوف فاسدة/مرفوضة دائماً تقدم فعلي (خرجت
      // من الطابور مرئياً)، فتابع للدفعة التالية بدل حجبها.
      if (outcome.pushed == 0 &&
          outcome.deadLettered == 0 &&
          outcome.superseded == 0) {
        break;
      }

      debugPrint(
        '📤 Pushed ${outcome.pushed} operations (total: $totalPushed)',
      );
    }

    return (pushed: totalPushed, permissionRevoked: permissionRevoked);
  }

  /// رفع دفعة واحدة من outbox
  ///
  /// ✅ P0-G (push-side OCC): نفرّق بوضوح بين:
  ///   - 404 / "not found" → السجل غير موجود على remote، يمكن إدراجه
  ///   - 409 / "conflict" → stale version، نطبّق resolveConflict
  ///   - 400 / validation → خطأ بيانات، نضع السجل في dead-letter
  ///   - 401/403 → خطأ auth، لا نلمس السجل (سينجح بعد re-auth)
  ///   - 5xx / network → فشل مؤقت، إعادة المحاولة لاحقاً
  ///
  /// يعيد (pushed, failedIds, permissionRevoked, deadLettered):
  /// failedIds هي السجلات التي فُصل حالها في هذه الدفعة
  /// (failed/dead) — تحجرها الحلقة المستدعية من إعادة اختيارها
  /// في نفس الاستدعاء (مراجعة #14)؛ وpermissionRevoked يعني
  /// رفضاً بسحب صلاحية يستدعي delta pull فورياً عند المستدعي؛
  /// وdeadLettered عدد ما دُفن مرئياً (فاسد عند البناء أو رفض
  /// دائم) وهو تقدم يبرر متابعة الحلقة ولو لم يُرفع شيء.
  Future<
    ({
      int pushed,
      Set<int> failedIds,
      bool permissionRevoked,
      int deadLettered,
      int superseded,
    })
  >
  _pushBatch(List<OutboxData> pending) async {
    if (pending.isEmpty) {
      return (
        pushed: 0,
        failedIds: const <int>{},
        permissionRevoked: false,
        deadLettered: 0,
        superseded: 0,
      );
    }

    final outboxDao = OutboxDao(_db!);
    // مطالبة ذرية + إعادة قراءة (تكافؤ Kotlin): الحمولة المرسلة
    // هي الأحدث عند المطالبة، وattempts يُختم قبل الإرسال فلا
    // تجميع تحت مفتاح قد يكون وصل الخادم. نتائج الدفعة تُطبَّق
    // بحارس payloadVersion فلا يحذف ack تعديلاً اندمج أثناء
    // الطيران ولا يدفن رفضٌ دائم نسخةً أحدث.
    pending = await outboxDao.claimForPush(pending);
    if (pending.isEmpty) {
      return (
        pushed: 0,
        failedIds: const <int>{},
        permissionRevoked: false,
        deadLettered: 0,
        superseded: 0,
      );
    }
    final operations = <Map<String, dynamic>>[];
    // ✅ عزل لكل صف عند البناء: حمولة تالفة (ليست كائن JSON)
    // كانت ترمي فيُفشل دفعة الرفع
    // كلها ويحجب السليمة في كل دورة. الآن يُدفن الصف وحده
    // dead-letter مرئياً (قابلاً للإحياء من شاشة التعارضات،
    // والإحياء يعيد ختم actor) وتسافر بقية الدفعة.
    final buildFailedIds = <int>{};
    final buildRejections = <String>[];
    for (final item in pending) {
      try {
        // ✅ عقد الدفع (2026-09-05): snake_case + local_uuid + vector_clock —
        // البناء الكامل في buildPushOperation (sync/payload_normalizer.dart)
        // ليُحارس العقد باختبارات تشغّل المنتجين الحقيقيين للكيانات.
        // deviceId يُبنى داخل العقد نفسه (fallback `unknown-origin`) —
        // تكافؤ `PushWireContract.buildOperation` حتى لا تعتمد الصياغة على
        // ترتيب الحقن بعد البناء.
        operations.add(
          await buildPushOperation(
            item,
            resolveRowVectorClock: _rowVectorClock,
            deviceId: _deviceId,
          ),
        );
      } catch (e) {
        final message = 'حمولة رفع تالفة لا يمكن بناؤها: $e';
        buildFailedIds.add(item.id);
        buildRejections.add(
          'corrupt_payload | ${item.entity}/${item.localUuid} | $message',
        );
        try {
          await outboxDao.setDeadIfUnchanged(item, message);
          await _recordDeadLetterConflict(item, message);
        } catch (deadError) {
          debugPrint(
            '⚠️ Push: تعذّر دفن الصف الفاسد #${item.id} '
            '(${item.entity}/${item.localUuid}): $deadError',
          );
        }
      }
    }
    if (buildRejections.isNotEmpty) {
      logError(
        title:
            'عُزلت ${buildRejections.length} عملية رفع تالفة في المراجعة اليدوية',
        message: buildRejections.take(5).join('\n'),
        category: ErrorCategory.worker,
        source: 'worker:push',
      );
    }
    if (operations.isEmpty) {
      // كل الدفعة فاسدة ودُفنت مرئياً — لا طلب فارغ للخادم،
      // والحلقة تتابع لما بعدها بفضل deadLettered.
      return (
        pushed: 0,
        failedIds: buildFailedIds,
        permissionRevoked: false,
        deadLettered: buildFailedIds.length,
        superseded: 0,
      );
    }
    // الصفوف السليمة وحدها تسافر؛ ما بعد البناء (شبكة/نتائج)
    // يطابقها بمفاتيحها، والفاسدة محسوبة فاشلة/مدفونة سلفاً.
    pending = pending
        .where((item) => !buildFailedIds.contains(item.id))
        .toList();
    // مفاتيح مكررة في الدفعة تُرفض قبل الإرسال: الأول يسافر،
    // والبقية تُحرَّر مطالبتها وتُحجر عن إعادة اختيار هذا
    // الاستدعاء — نتيجة واحدة لا تحسم صفين.
    {
      final seenKeys = <String>{};
      final keptOps = <Map<String, dynamic>>[];
      final keptPending = <OutboxData>[];
      for (var i = 0; i < pending.length; i++) {
        final sentKey = operations[i]['idempotencyKey']?.toString() ?? '';
        if (sentKey.isNotEmpty && !seenKeys.add(sentKey)) {
          await outboxDao.releaseClaimIfUnchanged(pending[i]);
          buildFailedIds.add(pending[i].id);
          continue;
        }
        keptOps.add(operations[i]);
        keptPending.add(pending[i]);
      }
      operations
        ..clear()
        ..addAll(keptOps);
      pending = keptPending;
    }

    // ─── gzip compress the push payload for faster upload ───
    final jsonPayload = jsonEncode({'operations': operations});
    final jsonBytes = utf8.encode(jsonPayload);
    final gzipCodec = GZipCodec(); // default level 6 = good balance
    final compressedBytes = gzipCodec.encode(jsonBytes);

    final http.Response response;
    try {
      response = await _httpClient
          .post(
            Uri.parse('${CloudflareConfig.workerUrl}/api/sync/push'),
            headers: {
              'Authorization': 'Bearer $_token',
              'Content-Type': 'application/json',
              'Content-Encoding': 'gzip',
              // ✅ (fix R-min5) أزلنا Content-Length اليدوي — حزمة http تحسبه
              // من الجسم فعلياً، والتكرار مع gzip يربك بعض البروكسيات.
            },
            body: compressedBytes,
          )
          .timeout(const Duration(seconds: 30));
    } catch (e) {
      // ✅ P0-G: خطأ شبكة (DNS, timeout, socket) — ليس 404!
      // نُعيد السجلات لحالة pending لإعادة المحاولة لاحقاً.
      // لا نضعها كـ failed لأنها قد تنجح في الدورة التالية.
      logError(
        title: 'فشل شبكة أثناء الرفع',
        message: e.toString(),
        category: ErrorCategory.network,
        source: 'sync:push',
      );
      // ✅ فشل عابر: failed بمحاولة وطابع فشل لbackoff أسّي —
      // لا دفن dead مهما تكرر انقطاع الشبكة/DNS.
      for (final item in pending) {
        try {
          await outboxDao.setErrorIfUnchanged(item, 'Push network error: $e');
        } catch (_) {
          // تجاهل — ستُلتقط لاحقاً
        }
      }
      // أعد الخطأ للمتصل، _pushOutbox ستتوقف عند pushed==0
      throw Exception('Push network error: $e');
    }

    if (response.statusCode == 400 && pending.length > 1) {
      // عزل مسمم 400: دفعة مرفوضة كلياً تُقسَّم نصفين حتى
      // ينعزل الصف المسمم وحده وتسافر السليمة.
      for (final item in pending) {
        await outboxDao.releaseClaimIfUnchanged(item);
      }
      final mid = pending.length ~/ 2;
      final first = await _pushBatch(pending.sublist(0, mid));
      final second = await _pushBatch(pending.sublist(mid));
      return (
        pushed: first.pushed + second.pushed,
        failedIds: {...first.failedIds, ...second.failedIds},
        permissionRevoked: first.permissionRevoked || second.permissionRevoked,
        deadLettered: first.deadLettered + second.deadLettered,
        superseded: first.superseded + second.superseded,
      );
    }
    if (response.statusCode != 200) {
      // ✅ سجل في شاشة تتبع الأخطاء
      logHttpError(
        title: 'فشل رفع التغييرات (Push)',
        statusCode: response.statusCode,
        responseBody: response.body,
        source: 'sync:push',
      );

      // ✅ (fix R1) 429 — نقرأ Retry-After (هيدر بالثواني، أو epoch في الجسم)
      // ونبرمج تهدئة قبل إعادة المحاولة بدل العضّ على الحد في كل دورة.
      if (response.statusCode == 429) {
        int? cooldownSec;
        final raHeader =
            response.headers['retry-after'] ?? response.headers['Retry-After'];
        if (raHeader != null) cooldownSec = int.tryParse(raHeader.trim());
        if (cooldownSec == null) {
          try {
            final errBody = jsonDecode(response.body);
            if (errBody is Map && errBody['retry_after'] is num) {
              final ra = (errBody['retry_after'] as num).toInt();
              final nowSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;
              // الخادم يرسل epoch (ثوانٍ) في الجسم — نحوّله لمدة نسبية
              cooldownSec = ra > nowSec ? (ra - nowSec) : ra;
            }
          } catch (_) {}
        }
        if (cooldownSec == null || cooldownSec <= 0) cooldownSec = 60;
        if (cooldownSec > 600) cooldownSec = 600;
        _pushCooldownUntil = DateTime.now().add(Duration(seconds: cooldownSec));
        debugPrint('⏳ Push: 429 — تهدئة $cooldownSecث قبل المحاولة القادمة');
      }

      // ✅ P0-G: 401/403 → لا نلمس السجلات (ستُعاد المحاولة بعد re-auth)
      // 5xx → نعيد السجلات لـ pending
      if (response.statusCode == 401 || response.statusCode == 403) {
        // ✅ (2026-09-15) عقد التوكن طويل الأجل: 401 هنا يعني التوكن
        // أُبطل يدوياً (تدوير JWT_SECRET) — أَبطلُه محلياً فوراً ليشعل
        // البوابة `if (_token == null)` إعادة الدخول الكسولة في المزامنة
        // القادمة، بدل حلقة 401 دائمة حتى إعادة تشغيل التطبيق.
        _token = null;
        Env.cloudflareAuthToken = null;
        _lastLazyInitAttempt = null;
        // auth issue — أعِد السجلات لـ pending بدل failed
        for (final item in pending) {
          try {
            await outboxDao.releaseClaimIfUnchanged(item);
          } catch (_) {}
        }
      } else {
        // ✅ 5xx/429/غيرها على مستوى الدفعة: فشل عابر بمحاولة
        // وطابع لbackoff — لا دفن dead ولا إعادة فورية بلا تهدئة.
        for (final item in pending) {
          try {
            await outboxDao.setErrorIfUnchanged(
              item,
              'Push failed: ${response.statusCode}',
            );
          } catch (_) {}
        }
      }
      throw Exception('Push failed: ${response.statusCode}');
    }

    final Map<String, dynamic> result;
    try {
      final decoded = jsonDecode(response.body);
      if (decoded is! Map<String, dynamic> || decoded['results'] is! List) {
        throw const FormatException('push results malformed');
      }
      result = decoded;
    } catch (e) {
      // 200 مشوهة: تحرير المطالبات فوراً وفشل عابر — لا صفوف
      // عالقة processing حتى الاسترداد.
      for (final item in pending) {
        await outboxDao.releaseClaimIfUnchanged(item);
      }
      throw Exception('Push malformed 200 response: $e');
    }
    final results = result['results'] as List;
    int successCount = 0;
    // ✅ (2026-09-09) تجميع عمليات الرفض الفردية من Worker لعرضها
    // في مركز أخطاء المزامنة (validation_error/conflict/مؤقت).
    final workerRejections = <String>[];
    // ✅ (مراجعة #14) السجلات التي فُصل حالها في هذه الدفعة.
    final failedIds = <int>{...buildFailedIds};
    var deadLettered = buildFailedIds.length;
    var permissionRevoked = false;

    // ✅ (مراجعة 2026-09-09 #3) فهرسة الدفعة بمفتاح idempotencyKey:
    // كانت firstFirst بـ orElse: () => pending.first — ناتج خادمي لمفتاح
    // لا يعود لأي سجل في الدفعة (تكرار/تشوه) كان يحذف أول سجل في
    // الدفعة من الـ outbox فقُدّ بياناته (نجاح خادمي لغيره!). الآن:
    // مفتاح مجهول يُتجاهل بسجل، ولا يُحذف إلا السجل المطابق فعلاً.
    // الفهرسة بالمفتاح المرسل فعلياً (يشمل بصمة الإرثي الفارغ).
    final pendingByKey = <String, OutboxData>{
      for (var i = 0; i < pending.length; i++)
        if ((operations[i]['idempotencyKey']?.toString() ?? '').isNotEmpty)
          operations[i]['idempotencyKey'].toString(): pending[i],
    };
    var supersededCount = 0;
    final returnedKeys = <String>{};

    for (final r in results) {
      final item = r as Map<String, dynamic>;
      final key = item['idempotencyKey'] as String?;
      final success = item['success'] as bool? ?? false;
      final opStatus =
          item['status']
              as String?; // ✅ P0-G: 'ok','not_found','conflict','validation_error'
      final errorMsg = item['error'] as String?;

      if (key == null) continue;
      returnedKeys.add(key);

      final outboxItem = pendingByKey[key];
      if (outboxItem == null) {
        // ✅ (مراجعة #3) مفتاح لا يعود لأي سجل في الدفعة — يُتجاهل
        // بلا مساس بأي صف (كان orElse يحذف pending.first)، ويُسجل
        // في مركز الأخطاء لملاحظة أي خلل في عقد النتائج.
        debugPrint(
          '⚠️ Push: worker result key not in this batch — ignored (no '
          'outbox row touched): $key',
        );
        workerRejections.add(
          'unknown_key | $key | ناتج لمفتاح لا يعود لأي عملية في الدفعة',
        );
        continue;
      }

      if (success) {
        // ✅ (F1 2026-09-22) عقد delete-vs-update: opStatus='deleted' يعني
        // أن الخادم رفض التعديل لأن الصف محذوف ناعماً — الحذف يفوز حتماً.
        // ليست إخفاقاً شبكياً (لا إعادة محاولة): السجل يُحذف من outbox
        // مع ختم محلي مطابق وقيَم الخسارة في مركز الأخطاء لوعي المستخدم.
        if (opStatus == 'deleted') {
          workerRejections.add(
            'deleted | $key | تعديل ${outboxItem.entity}/'
            '${outboxItem.localUuid} خسر عمداً لصالح حذف متزامن — '
            'الحذف يفوز (عقد delete-vs-update) وسجل edit_on_deleted '
            'مكتوب خادمياً',
          );
          await _tombstoneLocalRowAfterLostEdit(
            entity: outboxItem.entity,
            localUuid: outboxItem.localUuid,
          );
        }
        final mergeConflicts = item['merge_conflicts'] is List
            ? item['merge_conflicts'] as List
            : item['mergeConflicts'] is List
            ? item['mergeConflicts'] as List
            : null;
        // مفاتيح التحكم الداخلية (__upload_booking_totals/__base/
        // __actor) ليست بيانات: سقوطها خادمياً لا يُسجَّل تعارضاً
        // مرئياً لكل ليلة ولا يُحسب تجاوزاً — المجهول وحده يبقى.
        final droppedFields = visibleDroppedFields(
          item['dropped_fields'] is List
              ? item['dropped_fields'] as List
              : item['droppedFields'] is List
              ? item['droppedFields'] as List
              : null,
        );
        final skipped = item['skipped'] == true;
        final supersededOutcome = isSupersededPushOutcome(
          status: opStatus,
          skipped: skipped,
          mergeConflicts: mergeConflicts,
          droppedFields: droppedFields,
        );
        final removed = await outboxDao.deleteIfUnchanged(outboxItem);
        if (!removed) {
          debugPrint(
            '⏭️ Push ack for ${outboxItem.entity}/${outboxItem.localUuid} '
            'kept newer coalesced edit pending',
          );
        }
        if (supersededOutcome) {
          // نجاح شكلي لم يُطبَّق كما هو: متجاوز لا مرفوع،
          // تعارض مرئي، اعتماد فائز إن أُرفق، ولا ancestor.
          supersededCount++;
          workerRejections.add(
            '${opStatus ?? 'superseded'} | $key | عملية '
            '${outboxItem.entity}/${outboxItem.localUuid} تجاوزها '
            'الخادم (merge=${mergeConflicts ?? []} '
            'dropped=$droppedFields skipped=$skipped)',
          );
          await _upsertConflictRecord(
            entity: outboxItem.entity,
            localUuid: outboxItem.localUuid,
            localPayload: outboxItem.payload,
            remotePayload: jsonEncode(item),
            resolution: '${opStatus ?? 'superseded'}:push_outcome',
          );
          final winner =
              item['record'] ?? item['server_record'] ?? item['winner'];
          if (winner is Map) {
            try {
              await _applyChange(
                outboxItem.entity,
                Map<String, dynamic>.from(winner),
              );
            } catch (e) {
              debugPrint('⚠️ server winner adoption failed: $e');
            }
          }
        } else {
          successCount++;
          // تطبيق فعلي كامل وحده يحفظ ancestor.
          await _saveAncestorFromPayload(outboxItem);
        }
        await _deleteDeadLetterConflictsFor(
          outboxItem.entity,
          outboxItem.localUuid,
        );
      } else {
        // ✅ تصنيف الفشل (تكافؤ Kotlin): الدائم الصريح وسحب
        // الصلاحية وحدهما يُدفنان dead-letter مرئياً. التعارض
        // والعابر (5xx/شبكة/غير معروف) يبقيان failed بمحاولة
        // وطابع فشل لbackoff — لا دفن مهما تكررا، فانقطاع طويل
        // لا يحوّل تعديلاً سليماً إلى فقد صامت.
        final kind = classifyPushFailure(status: opStatus, error: errorMsg);
        workerRejections.add(
          kind == PushFailureKind.permissionRevoked
              ? 'permission_revoked | $key | $permissionRevokedPushMessage'
              : '${opStatus ?? "unknown"} | $key | '
                    '${errorMsg ?? "بدون تفاصيل"}',
        );
        // attempts خُتم عند المطالبة قبل الإرسال.
        switch (kind) {
          case PushFailureKind.permanent:
            deadLettered++;
            await outboxDao.setDeadIfUnchanged(
              outboxItem,
              errorMsg ?? 'Permanent validation error',
            );
            await _recordDeadLetterConflict(
              outboxItem,
              errorMsg ?? 'Permanent validation error',
            );
          case PushFailureKind.permissionRevoked:
            // رفض دائم مرئي كvalidation_error: dead-letter +
            // تعارض بالرسالة العربية، لا حذف صامت ولا إعادة
            // تلقائية — الإحياء اليدوي بعد إعادة المنح يعيد
            // ختم actor بجلسة المُحيي (reviveFromDead).
            permissionRevoked = true;
            deadLettered++;
            final message = errorMsg == null || errorMsg.trim().isEmpty
                ? permissionRevokedPushMessage
                : '$permissionRevokedPushMessage — $errorMsg';
            await outboxDao.setDeadIfUnchanged(outboxItem, message);
            await _recordDeadLetterConflict(outboxItem, message);
          case PushFailureKind.conflict:
            // conflict صريح رفض دائم (Kotlin isPermanentStatus).
            deadLettered++;
            await outboxDao.setDeadIfUnchanged(
              outboxItem,
              'CONFLICT: ${errorMsg ?? "version mismatch"}',
            );
            await _recordDeadLetterConflict(
              outboxItem,
              'CONFLICT: ${errorMsg ?? "version mismatch"}',
            );
          case PushFailureKind.transient:
            await outboxDao.setErrorIfUnchanged(
              outboxItem,
              errorMsg ?? 'Unknown push failure',
            );
        }
        failedIds.add(outboxItem.id);
      }
    }

    // ✅ (مراجعة 2026-09-09 #15) مطابقة النتائج مع المُرسَل: كل مفتاح
    // أُرسل يجب أن يعود ناتجاً — العملية التي سقطت من مصفوفة results
    // (تشوه استجابة/سقوط خادمي) كانت تبقى في outbox بحالتها بلا أثر
    // بينما الدورة تُحسب «ناجحة». الآن تُعامَل كفشل مؤقت (أو dead عند
    // تجاوز السقف) فتُرى في الإحصائيات ومركز الأخطاء ولا تُفقد.
    final missingResults = pendingByKey.keys
        .where((k) => !returnedKeys.contains(k))
        .toList(growable: false);
    if (missingResults.isNotEmpty) {
      for (final key in missingResults) {
        final item = pendingByKey[key]!;
        workerRejections.add(
          'missing_result | $key | لم يُعَد ناتج لهذه العملية من الخادم',
        );
        // نتيجة مفقودة = فشل عابر دائماً — لا دفن.
        await outboxDao.setErrorIfUnchanged(
          item,
          'لم يُعَد ناتج من الخادم (results ناقصة)',
        );
        failedIds.add(item.id);
      }
      debugPrint(
        '⚠️ Push: ${missingResults.length} op(s) missing from worker '
        'results — marked for retry',
      );
    }

    // ✅ (2026-09-09) تسجيل عمليات الرفض في مركز أخطاء المزامنة —
    // أول 5 عمليات مع الحالة والمفتاح ورسالة الخادم. (بعد مطابقة
    // missing-results حتى تُشمل عمليات السقوط من results.)
    if (workerRejections.isNotEmpty) {
      logError(
        title:
            'Worker رفض ${workerRejections.length} من ${pending.length} '
            'عملية رفع',
        message: workerRejections.take(5).join('\n'),
        category: ErrorCategory.worker,
        source: 'worker:push',
      );
    }
    debugPrint('📤 Pushed $successCount/${pending.length} operations');
    return (
      pushed: successCount,
      failedIds: failedIds,
      permissionRevoked: permissionRevoked,
      deadLettered: deadLettered,
      superseded: supersededCount,
    );
  }

  // ─── أساس الدمج الثلاثي + دورة حياة تعارضات dead-letter ───

  /// يحفظ آخر نسخة مشتركة معروفة (ancestor) لصف — أساس base
  /// الاحتياطي عند تعديل لاحق بلا لقطة صريحة من المنتج.
  Future<void> _saveAncestor(
    String entity,
    String localUuid,
    Map<String, dynamic> data,
  ) async {
    if (_db == null || localUuid.isEmpty) return;
    try {
      final clean = Map<String, dynamic>.from(data)
        ..remove(basePayloadKey)
        ..remove(uploadBookingTotalsKey)
        ..remove(actorPayloadKey);
      await _db!.customStatement(
        'INSERT INTO ancestor_cache (entity, local_uuid, data_json, captured_at) '
        'VALUES (?, ?, ?, ?) '
        'ON CONFLICT(entity, local_uuid) DO UPDATE SET '
        'data_json = excluded.data_json, captured_at = excluded.captured_at',
        [
          entity,
          localUuid,
          jsonEncode(clean),
          DateTime.now().millisecondsSinceEpoch,
        ],
      );
    } catch (e) {
      debugPrint('⚠️ ancestor save failed for $entity/$localUuid: $e');
    }
  }

  Future<void> _saveAncestorFromPayload(OutboxData item) async {
    try {
      final payload = jsonDecode(item.payload) as Map<String, dynamic>;
      await _saveAncestor(item.entity, item.localUuid, payload);
    } catch (_) {
      // حمولة تالفة — الأساس اختياري، لا نُفشل دورة ناجحة.
    }
  }

  /// يسجّل تعارض dead-letter مرئياً لرفض دائم — resolution موسومة
  /// dead_letter ليمسحها التنظيف التلقائي عند وصول الصف لاحقاً،
  /// دون مساس بالتعارضات الحقيقية.
  Future<void> _recordDeadLetterConflict(OutboxData item, String error) async {
    await _upsertConflictRecord(
      entity: item.entity,
      localUuid: item.localUuid,
      localPayload: item.payload,
      remotePayload: jsonEncode({'error': error}),
      resolution: 'dead_letter: $error',
    );
  }

  Future<void> _upsertConflictRecord({
    required String entity,
    required String localUuid,
    required String localPayload,
    required String remotePayload,
    required String resolution,
  }) async {
    if (_db == null) return;
    try {
      final existing = await _db!
          .customSelect(
            'SELECT id FROM sync_conflicts '
            'WHERE table_name = ? AND uuid = ? AND resolution = ? LIMIT 1',
            variables: [
              Variable<String>(entity),
              Variable<String>(localUuid),
              Variable<String>(resolution),
            ],
          )
          .getSingleOrNull();
      if (existing != null) {
        await _db!.customStatement(
          'UPDATE sync_conflicts SET local_payload = ?, remote_payload = ?, '
          'created_at = ? WHERE id = ?',
          [
            localPayload,
            remotePayload,
            DateTime.now().toIso8601String(),
            existing.data['id'],
          ],
        );
        return;
      }
      final latestLog = await _db!
          .customSelect('SELECT id FROM sync_log ORDER BY id DESC LIMIT 1')
          .getSingleOrNull();
      // ✅ FK log_id إلزامي: قاعدة بلا أي sync_log بعد (أول رفض
      // رفع قبل أول دورة مسجلة) كان إدراج التعارض يفشل FK فيضيع
      // سجل dead-letter المرئي بصمت. يُنشأ سجل مزامنة لهذا
      // التعارض نفسه كما في مسار تعارضات السحب.
      var logId = latestLog?.data['id'] as int?;
      if (logId == null) {
        final createdAt = DateTime.now().toUtc().toIso8601String();
        logId = await _db!
            .into(_db!.syncLog)
            .insert(
              SyncLogCompanion.insert(
                syncId:
                    'push_conflict_${entity}_$localUuid'
                    '_${DateTime.now().millisecondsSinceEpoch}',
                direction: 'push',
                deviceId: _deviceId ?? 'unknown-origin',
                metadata: jsonEncode({'resolution': resolution}),
                operations: const Value('[]'),
                checksumMatched: const Value(0),
                status: const Value('failed'),
                createdAt: createdAt,
                completedAt: Value(createdAt),
              ),
            );
      }
      await _db!.customStatement(
        'INSERT INTO sync_conflicts '
        '(log_id, table_name, uuid, resolution, local_payload, remote_payload, created_at) '
        'VALUES (?, ?, ?, ?, ?, ?, ?)',
        [
          logId,
          entity,
          localUuid,
          resolution,
          localPayload,
          remotePayload,
          DateTime.now().toIso8601String(),
        ],
      );
    } catch (e) {
      debugPrint('⚠️ conflict record failed for $entity/$localUuid: $e');
    }
  }

  /// يمسح سجلات تعارض dead-letter لصف وصل الخادم — فقط الموسومة
  /// dead_letter، فالتعارضات الحقيقية تبقى للمراجعة.
  Future<void> _deleteDeadLetterConflictsFor(
    String entity,
    String localUuid,
  ) async {
    if (_db == null) return;
    try {
      await _db!.customStatement(
        'DELETE FROM sync_conflicts WHERE table_name = ? AND uuid = ? '
        "AND (resolution LIKE 'dead_letter%' OR resolution LIKE 'dead-letter%')",
        [entity, localUuid],
      );
    } catch (e) {
      debugPrint('⚠️ dead-letter conflict cleanup failed: $e');
    }
  }

  /// مسح يتامى dead-letter كل دورة رفع: سجل بلا صف outbox مقابله
  /// (وصل ونُظّف أو تُجاهل صراحة) يُحذف تلقائياً بدل بقائه في كل
  /// تقرير. ما له صف معلّق/مدفون يبقى، والحقيقي لا يُمس.
  Future<void> _cleanupOrphanedDeadLetterConflicts() async {
    if (_db == null) return;
    try {
      await _db!.customStatement(
        'DELETE FROM sync_conflicts '
        "WHERE (resolution LIKE 'dead_letter%' OR resolution LIKE 'dead-letter%') "
        'AND NOT EXISTS (SELECT 1 FROM outbox '
        'WHERE outbox.entity = sync_conflicts.table_name '
        'AND outbox.local_uuid = sync_conflicts.uuid)',
      );
    } catch (e) {
      debugPrint('⚠️ orphaned dead-letter conflict sweep failed: $e');
    }
  }

  /// يقرأ ساعة المتجه الحالية لصف الكيان المحلي — العقد المرجعي الذي
  /// يفهمه الـ worker في OCC (database.ts detectConflict). تُعاد null
  /// للصفوف المفقودة — عندها يهيّئ الـ worker ساعة جديدة {deviceId: 1}
  /// (سلوك create الأصلي).
  Future<String?> _rowVectorClock(String entity, String localUuid) async {
    final table = CloudflareConfig.tableNameFor(entity);
    if (table == null || _db == null) return null;
    try {
      final row = await _db!
          .customSelect(
            'SELECT vector_clock FROM $table WHERE local_uuid = ? LIMIT 1',
            variables: [Variable<String>(localUuid)],
          )
          .getSingleOrNull();
      final vc = row?.data['vector_clock'] as String?;
      if (vc == null || vc.isEmpty || vc == '{}') return null;
      return vc;
    } catch (_) {
      // صف محذوف أو جدول غير متوفر — {} يهيّئها الـ worker
      return null;
    }
  }

  // ─── Pull changes from D1 ───────────────────────────────────
  /// يُظهر سبب الخادم الفعلي (حقل detail/detail error في جسم 500 —
  /// عادة اسم الجدول/العمود الناقص في D1) بدل رمز الحالة وحده، حتى
  /// تُشخَّص أعطال السحب من رسالة الزر نفسها.
  String _pullHttpError(int statusCode, String body) {
    try {
      final map = jsonDecode(body) as Map<String, dynamic>;
      final detail = (map['detail'] ?? map['error'])?.toString() ?? '';
      final short = detail.length > 220
          ? '${detail.substring(0, 220)}…'
          : detail;
      return 'Pull HTTP $statusCode${short.isEmpty ? '' : ' — $short'}';
    } catch (_) {
      return 'Pull HTTP $statusCode';
    }
  }

  Future<int> _pullChanges({bool deltaOnly = false}) async {
    if (_db == null) return 0;

    // ✅ بوابة outbox (تكافؤ Kotlin): لا سحب — يدوياً أو تلقائياً أو
    // كاملاً أو بعد رفض صلاحية — ما دامت عمليات محلية غير مؤكدة من
    // الخادم. السحب فوقها كان يكتب فوق تعديلات لم تُرفع بعد.
    final unacknowledged = await _pullGateBlockCount();
    if (!OutboxPullPolicy.canPull(undeliveredOutboxCount: unacknowledged)) {
      final message = OutboxPullPolicy.blockedMessage(
        undeliveredOutboxCount: unacknowledged,
      );
      debugPrint('⏸️ $message');
      throw Exception(message);
    }

    // replay دور معلّق من دورة ماتت قبل تثبيتها: صفّر قبل أي قراءة
    // مؤشر حتى تبدأ هذه الدورة كاملة بنطاق الرؤية الجديد.
    try {
      final replayPrefs = await SharedPreferences.getInstance();
      if (replayPrefs.safeBool(
        pullRoleReplayPendingPrefsKey,
        fallback: false,
      )) {
        _roleReplayAfterCycle = false;
        await _resetCursorForRoleReplay(replayPrefs);
      }
    } catch (e) {
      debugPrint('⚠️ pending role replay check failed: $e');
    }

    // ✅ (2026-09-22 تسريع full sync) كاش دورة جديدة — لا يُرَث من دورة
    // سابقة (احتياط: صف أب قد يُحذف يدوياً/يُستعاد نسخة احتياطية بين
    // الدورتين، فلا نبني على افتراض بقائه صحيحاً للأبد).
    _fkParentIdCache.clear();

    // ✅ (مراجعة 2026-09-09 #1) مسح تقارب الحذفيات لمرة واحدة —
    // حذفيات تاريخية فاتتها الأجهزة التي سحبت أثناء نافذة العقد
    // القديم (worker كان يفلتر tombstones). نافذة tombstones_only
    // رخيصة ولا تمس المؤشر الرئيسي؛ فشل شبكي يؤجلها للدورة التالية
    // (العلم لا يُضبط إلا على نجاح كامل).
    //
    // ✅ بوابة الأجهزة القائمة فقط: التثبيت الجديد (cursor=0 ولم
    // يكمل full sync) سيجلب كل الحذفيات ضمن سحبه الكامل نفسه بعد
    // نشر worker العقد الجديد — طلب مسح إضافي هنا هدر صرف.
    try {
      final sweepPrefs = await SharedPreferences.getInstance();
      final needsTombstoneSweep =
          !sweepPrefs.safeBool(_kTombstoneSweepDoneKey, fallback: false) &&
          (_lastPullCursor > 0 || _fullSyncCompleted);
      if (needsTombstoneSweep) {
        final swept = await _sweepHistoricalTombstones();
        if (swept != null) {
          await sweepPrefs.setBool(_kTombstoneSweepDoneKey, true);
          // ✅ إصلاح البطء: تنظيف مؤشر الاستئناف بعد الاكتمال الكامل —
          // العلم أعلاه كافٍ لمنع أي تشغيل لاحق، والمؤشر القديم لا فائدة
          // من إبقائه في التخزين.
          await sweepPrefs.remove(_kTombstoneSweepCursorKey);
          debugPrint('🧹 Tombstone sweep done: $swept handled');
          if (swept > 0) {
            logError(
              title: 'مسح حذفيات تاريخية: $swept سجلاً',
              message:
                  'اكتمل مسح التقارب لمرة واحدة: حذفيات جهاز آخر لم تصل '
                  'هذا الجهاز أثناء نافذة العقد القديم طُبّقت الآن كحذف '
                  'محلي (العدد يشمل ما لم يكن موجوداً محلياً أصلاً).',
              category: ErrorCategory.sync,
              source: 'sync:pull',
              severity: LogLevel.info,
            );
          }
        }
      }
    } catch (e) {
      debugPrint('⚠️ tombstone sweep gate failed (pull continues): $e');
    }

    int totalPulled = 0;
    // ✅ (2026-09-10) عدّاد صفحات السحب المنجزة — يغذّي مؤشر التقدم.
    int pagesDone = 0;
    // إعادة قراءات repair_pending المتتالية بلا تقدم مؤشر (سقف Kotlin: 3).
    int repairRetries = 0;
    // ✅ سقف الصفحات (H2): يُكسر حلقة pagination عند بلوغه — تُضبط أدناه.
    var hitPageCap = false;
    // ✅ (2026-09-29) تغيّر جيل الخادم أثناء الدورة → إعادة من الصفر.
    var epochReset = false;
    // كيانات مؤثرة على الحقول المشتقة للحجوزات — يُعاد بناء الليالي
    // والإجماليات المخزنة بعد اكتمال السحب (refreshAllActiveBookings
    // مع enqueueOutbox:false — البيانات المشتقة تُحسب محلياً ولا تُرفع،
    // وإلا حلقة سحب/رفع لا نهائية بين الأجهزة).
    final pulledDerivedEntities = <String>{};
    final affectedBookingUuids = <String>{};
    bool hasMore = true;

    // ✅ (2026-09-09) المؤجّل عبر الصفحات: صفوف أبناء علاقاتها لم تُحلّ
    // بعد (أبهم في صفحة لاحقة أو في نهاية هذا الترتيب الزمني) — تُعاد
    // بعد اكتمال pagination بترتيب الآباء قبل أي إعلان نجاح.
    final deferredRecords = <({String entity, Map<String, dynamic> record})>[];
    // ✅ (2026-09-09) المتعارضة قيداً فريداً حتمياً (UNIQUE) — تُجمَع من
    // التطبيق الأولي وإعادة محاولة المؤجّل معاً وتذهب لسلّم الحجر الصحي
    // (فرصة عادلة ثم عزل) بدل تجميد المؤشر إلى الأبد.
    final conflictedRecords =
        <({String entity, Map<String, dynamic> record})>[];
    // ✅ فشل تطبيق صف بعينه (أو كيان مجهول/بلا UUID) يُعزل حجراً
    // بحمولته والمؤشر يتقدم — تكافؤ Kotlin؛ تجميد المؤشر لصف واحد
    // كان يعني جهازاً متوقفاً نهائياً لأن إعادة السحب لا تشفيه.
    final failedRecords = <({String entity, Map<String, dynamic> record})>[];
    // P0-C: save initial cursor to restore on failure
    final initialCursor = _lastPullCursor;
    int pendingCursor = _lastPullCursor;
    bool hadError = false;
    String? errorMessage;

    // Full Sync is explicit (fullSync()) or a zero cursor / incomplete
    // bootstrap (Kotlin: fullReplay عند cursor=0). Delta-only pulls
    // never start a silent bootstrap even at cursor zero.
    final wasFullSync = isFullPullCycle(
      deltaOnly: deltaOnly,
      fullSyncCompleted: _fullSyncCompleted,
      cursor: _lastPullCursor,
    );
    if (wasFullSync) {
      _isFullSyncInProgress = true;
      _fullSyncRemainingPages = -1;
      debugPrint('🔄 Full sync in progress (cursor=$pendingCursor)');
    }

    // ✅ (2026-09-10) بثّ لقطة البداية فوراً — المؤشر يظهر الصفر قبل
    // أول صفحة، والمستخدم يعرف أن السحب بدأ فعلاً.
    _emitPullProgress(SyncPullProgress(pulledRows: 0, isFullSync: wasFullSync));

    // ✅ (2026-09-09) تسريع السحب الكامل (طلب المستخدم): صفحة أكبر
    // للسحب الكامل — ~7,300 صف على السقف الخادمي للسحب
    // MAX_PULL_BATCH_SIZE=500.
    // ✅ (2026-09-15) الدلتا تصعد إلى [deltaPullBatchSize] (طلب
    // المستخدم: تسريع الدلتا أيضاً) — مستقلة عن [batchSize] الذي يبقى
    // سقف دفع outbox.
    // ✅ تكافؤ Kotlin: صفحات ثابتة — كامل 500 ودلتا 250
    // (FULL_PULL_BATCH_SIZE / DELTA_PULL_BATCH_SIZE).
    final pageLimit = pullPageSizeFor(fullPull: wasFullSync);
    // ✅ (2026-09-10) السحب الكامل يطلب remaining الخادمي للمؤشر الدقيق
    // (COUNT batch واحد) — الدلتا بلا كلفة إضافية.
    // ✅ (2026-09-22 تسريع full sync) طلبه في كل صفحة كان يعني 24 استعلام
    // COUNT خادمي (مُجمَّعة برحلة واحدة عبر db.batch، لكنها لا تزال 24
    // تنفيذاً على D1) × ~32 صفحة = ~768 تنفيذاً لمجرد مؤشر تقدم تقريبي.
    // كل 5 صفحات يكفي لمؤشر تقدم سلس بصرياً (المستخدم لا يلاحظ فرقاً
    // بين تحديث كل صفحة أو كل خمس) ويخفّض الحمل الخادمي ~80%.
    const remainingSampleEveryPages = 5;
    final wantRemaining = wasFullSync;
    bool wantRemainingForPage(int pageIndex) =>
        wantRemaining && pageIndex % remainingSampleEveryPages == 0;
    // ✅ تسريع — تداخل الشبكة مع التطبيق: الصفحة التالية تُجلَب أثناء
    // تطبيق الحالية (prefetch) فيختفي زمن الرحلة خلف كتابة SQLite.
    Future<http.Response>? prefetchFuture;

    // ⚠️ FK OFF أثناء السحب (الجذر الحقيقي لتعطل full sync):
    // أعمدة FK المحلية (مثل booking_nights.booking_local_id →
    // Bookings.id) تحمل قيم id من D1 (auto-increment)، بينما الأرقام
    // المحلية مختلفة تماماً (Drift يخصّص 1,2,3...) — والترتيب بسحب
    // updated_at لا يضمن وصول الأب قبل الابن. مع PRAGMA foreign_keys=ON
    // كانت كل إدراجات booking_nights/payments/notes تفشل صمتاً
    // (تلتقطها try-catch فتضيع السجلات بينما يتحرك الـ cursor) —
    // النتيجة: full sync "ينجح" بدون بيانات. نفس نمط الـ backup
    // services (google_drive_backup_service.dart:1267).
    _pendingTableNotifications = <String>{};
    try {
      await _db!.customStatement('PRAGMA foreign_keys = OFF');
    } catch (e) {
      debugPrint('⚠️ Failed to disable FKs during pull: $e');
    }

    try {
      // ✅ شفاء الحجر قبل الصفحات (تكافؤ Kotlin healQuarantinedBatch
      // بسقف 500): سبب العزل قد زال (وصول أب/إصلاح خادم/ترقية) فيُطبَّق
      // الصف من حمولته بلا إعادة سحب، ويدخل عدّاد الدورة ومتأثريها.
      if (_quarantine.hasQuarantined) {
        var healDirty = false;
        for (final item in _quarantine.collectHealCandidates()) {
          try {
            final ok = await _applyChange(
              item.entity,
              item.record,
              allowQuarantineSkip: false,
            );
            if (ok) {
              final id = PullQuarantine.identity(
                item.entity,
                item.record['local_uuid']?.toString(),
              );
              if (_quarantine.noteQuarantineHealed(id)) {
                healDirty = true;
                totalPulled++;
                pulledDerivedEntities.add(item.entity);
                _collectAffectedBooking(
                  affectedBookingUuids,
                  item.entity,
                  item.record,
                );
                HotelDayKeyFixService.markTableDirtyFromSync(item.entity);
              }
            }
          } catch (_) {
            // ما زال محجوباً — يبقى معزولاً (محاولة محلية صفرية الكلفة).
          }
        }
        if (healDirty) {
          await _quarantine.persist(await SharedPreferences.getInstance());
        }
      }
      while (hasMore) {
        // ✅ سقف الصفحات (H2): كاتب ساخن بلا توقف يجب ألا يحبس الدورة —
        // نخرج بنجاح جزئي والمؤشر تقدم عبر ما طُبِّق بسلامة.
        if (pagesDone >= _maxPullPagesPerCycle) {
          hitPageCap = true;
          hasMore = false;
          debugPrint(
            '⚠️ Pull: page cap $_maxPullPagesPerCycle reached — '
            'stopping cycle cleanly, remainder resumes next cycle '
            '(cursor=$pendingCursor)',
          );
          logError(
            title:
                'السحب بلغ سقف الصفحات ($_maxPullPagesPerCycle) — يُستأنف تلقائياً',
            message:
                'طُبِّق $totalPulled سجلاً عبر $pagesDone صفحة سليمة وتقدم '
                'المؤشر إلى $pendingCursor. البقية تُستأنف في الدورة القادمة '
                'تلقائياً (استمرار إنتاج الخادم لصفحات جديدة).',
            category: ErrorCategory.sync,
            source: 'sync:pull',
            severity: LogLevel.warning,
          );
          break;
        }
        final http.Response response;
        try {
          if (prefetchFuture != null) {
            // الصفحة التالية انطلقت أثناء تطبيق السابقة — نقطفها الآن.
            response = await prefetchFuture;
            prefetchFuture = null;
          } else {
            response = await _fetchPullPage(
              pendingCursor,
              pageLimit,
              // ✅ (2026-09-09) السحب الكامل يشمل صفوف الجهاز نفسه
              // لتعلّم ظلّ server_id (إصلاح 107 علاقة غير محلولة).
              excludeOwnDevice: !wasFullSync,
              includeRemaining: wantRemainingForPage(pagesDone),
              // ✅ التطبيع الخادمي (مسح الجداول) يُطلب في أول صفحة
              // من كل سحب كامل (تكافؤ Kotlin pullDelta) — علم «تم
              // مرة» كان يخفي طوابع مسمومة ظهرت لاحقاً عن المؤشر
              // إلى الأبد؛ والدلتا لا تطلبه. طلبُه في كل صفحة كان
              // يضاعف زمن السحب ويتجاوز المهلة.
              includeNormalization: pagesDone == 0 && wasFullSync,
            );
          }
        } catch (e) {
          // P0-G: network error (DNS, timeout) - not "sync complete"
          hadError = true;
          errorMessage = 'Pull network error: $e';
          logError(
            title: 'Network failure during pull',
            message: e.toString(),
            category: ErrorCategory.network,
            source: 'sync:pull',
          );
          break;
        }

        if (response.statusCode != 200) {
          hadError = true;
          errorMessage = _pullHttpError(response.statusCode, response.body);
          logHttpError(
            title: 'Pull failed',
            statusCode: response.statusCode,
            responseBody: response.body,
            source: 'sync:pull',
          );
          break;
        }

        Map<String, dynamic> data;
        try {
          data = jsonDecode(response.body) as Map<String, dynamic>;
        } catch (e) {
          hadError = true;
          errorMessage = 'Pull JSON parse error: $e';
          logError(
            title: 'Pull JSON parse error',
            message: e.toString(),
            category: ErrorCategory.sync,
            source: 'sync:pull',
          );
          break;
        }

        // ✅ (2026-09-29) جيل الخادم: صفحة من جيل مختلف بُنيت على مؤشر
        // جيل سابق — تُهمل كاملة ويُعاد السحب من الصفر (بعد الحلقة).
        if (await _handleServerEpoch(
          data['epoch'],
          pageBuiltFromZero: pendingCursor == 0 && pagesDone == 0,
        )) {
          epochReset = true;
          hasMore = false;
          break;
        }

        // ✅ عقد صفحة صارم (تكافؤ Kotlin pullDelta): مؤشر غائب/فاسد
        // أو has_more غائب أو تراجع أو صفوف بلا تقدم أو توقف ترقيم
        // أو أخطاء جداول خادمية = دورة فاشلة قبل تطبيق أي صف من
        // الصفحة ولا تقدم مؤشر. الاستثناء الوحيد repair_pending
        // فارغ بلا تقدم: إعادة قراءة المؤشر نفسه بسقف 3 محاولات.
        final decision = validatePullPage(
          data: data,
          cursor: pendingCursor,
          repairRetriesUsed: repairRetries,
          pagesDone: pagesDone,
          maxPagesPerCycle: _maxPullPagesPerCycle,
        );
        if (decision.verdict == PullPageVerdict.retryRepairPending) {
          repairRetries++;
          pagesDone++;
          debugPrint(
            '🔧 Pull: repair_pending at cursor $pendingCursor — '
            're-reading (attempt $repairRetries/$repairPendingMaxRetries)',
          );
          continue;
        }
        if (decision.verdict == PullPageVerdict.reject) {
          hadError = true;
          errorMessage = decision.error;
          final tableErrors = data['errors'];
          if (tableErrors is List) {
            for (final e in tableErrors) {
              _failedCollectionsInLastSync.add(
                e is Map && e['entity'] != null
                    ? e['entity'].toString()
                    : 'pull',
              );
            }
          } else {
            _failedCollectionsInLastSync.add('pull');
          }
          logError(
            title: 'Worker: صفحة سحب مرفوضة قبل التطبيق',
            message:
                '$errorMessage — لم تُطبَّق صفوف الصفحة ولم يتقدم '
                'المؤشر؛ الدورة القادمة تعيد المحاولة من المؤشر نفسه.',
            category: ErrorCategory.worker,
            source: 'worker:pull',
          );
          break;
        }
        repairRetries = 0;
        final changes = (data['changes'] as List?) ?? const [];
        hasMore = data['has_more'] as bool;
        final serverCursor = decision.nextCursor!;

        // ✅ (2026-09-09) تسجيل حالة تطبيع الطوابع الزمنية الخادمية:
        // remaining > 0 يعني أن الخادم ما زال يعالج صفوفاً مسمومة
        // (ميلي-ثانية) — تحذير مفيد لتشخيص بطء اكتمال السحب بعد
        // نشر worker الإصلاح، وليس فشلاً للدورة.
        final normalization = data['normalization'];
        if (normalization is Map) {
          final remaining = normalization['remaining'];
          if (remaining is num && remaining <= 0) {
            final prefs = await SharedPreferences.getInstance();
            await prefs.setBool(_kTimestampNormalizationDoneKey, true);
          }
          if (remaining is int && remaining > 0) {
            logError(
              title: 'Worker: تطبيع الطوابع الزمنية غير مكتمل بعد',
              message:
                  'normalized=${normalization['normalized']}, '
                  'remaining=$remaining — سيُستكمل تلقائياً في الدورات '
                  'التالية.',
              category: ErrorCategory.worker,
              source: 'worker:pull',
              severity: LogLevel.warning,
            );
          }
        }

        // ✅ (2026-09-17) حارس التسمم أثناء التشغيل: مؤشر خادم يتجاوز
        // server_time المُعلن في الرد نفسه بأكثر من هامش سنة = صفوف مسمومة
        // (sentinel 9999999999 أو ميلي) ما زالت تُقدَّم من worker غير مُصلح —
        // لا تُثبَّت أبداً: نُفسد الدورة فوراً (المؤشر يبقى كما كان والدورة
        // القادمة تعيد المحاولة) بدل تعمية الجهاز للأبد. صفوف هذه الصفحة لا
        // تُطبَّق أيضاً — طوابعها المسمومة كانت ستفوز بكل قرارات LWW المحلية
        // (سنة 2286!) إلى الأبد. (مرآة العتبة الخادمية FUTURE_TIMESTAMP_THRESHOLD.)
        final int? serverTime = (data['server_time'] as num?)?.toInt();
        // تنبيه انحراف ساعة الجهاز عن الخادم (لا تعديل حساب):
        // فرق مؤثر قد يزيح اليوم الفندقي على هذا الجهاز وحده.
        HotelDayTicker.instance.noteServerTimeEpoch(serverTime);
        if (serverCursor > pendingCursor) {
          final bool cursorSane =
              serverTime == null ||
              serverCursor <= serverTime + maxCursorAheadOfServerSec;
          if (!cursorSane) {
            hadError = true;
            errorMessage =
                'Pull: poisoned server cursor rejected ($serverCursor vs '
                'server_time=$serverTime)';
            logError(
              title: 'مؤشر خادم مسموم رُفض أثناء السحب ($serverCursor)',
              message:
                  'رد السحب يحمل مؤشراً يتجاوز وقت الخادم المُعلن بسنوات — '
                  'صفوف بطوابع sentinel/ميلي ما زالت تُقدَّم (worker غير مُصلح '
                  'أو بيانات مستعادة قديمة). أُفشلت الدورة ولم يتقدم المؤشر، '
                  'ولم تُطبَّق صفوف الصفحة؛ الدورة القادمة تعيد المحاولة '
                  'تلقائياً بعد شفاء الخادم.',
              category: ErrorCategory.sync,
              source: 'sync:pull',
            );
            break;
          }
          pendingCursor = serverCursor;
        }

        // P0-C: apply changes بترتيب الخادم كما وصلت (تكافؤ Kotlin:
        // ingestPage بترتيب الصفحة؛ المؤجل علاقياً يذهب لسجل
        // الانتظار الدائم ويُعاد بعد الصفحات). كيان مجهول أو ظرف
        // مشوه لا يُسقط صامتاً: يدخل الحجر بحمولته مرئياً والمؤشر
        // يتقدم (تكافؤ missing_entity في Kotlin).
        final batchRecords = <({String entity, Map<String, dynamic> record})>[];
        for (final change in changes) {
          if (change is! Map) {
            failedRecords.add((
              entity: 'unknown',
              record: <String, dynamic>{'_malformed_change': '$change'},
            ));
            continue;
          }
          final record = Map<String, dynamic>.from(change);
          final entity = record['_entity'] as String? ?? _detectEntity(record);
          record.remove('_entity'); // don't store this field in SQLite
          if (entity == null || entity.isEmpty) {
            failedRecords.add((entity: 'unknown', record: record));
          } else {
            batchRecords.add((entity: entity, record: record));
          }
        }
        // ✅ تسريع — إطلاق جلب الصفحة التالية قبل تطبيق الحالية:
        // المؤشر معروف من استجابة الصفحة الحالية قبل أي تطبيق، والتطبيق
        // لا يمس الشبكة — التداخل آمن ويخفي زمن الرحلة كاملاً.
        if (hasMore && !hadError) {
          // ✅ الجلب المسبق بلا تطبيع: الصفحة الأولى وحدها تطلب الإصلاح
          // الخادمي — بقية الصفحات سحب صافٍ (includeNormalization الافتراضي
          // false — أُزيل الوسيط الصريح المطابق للقيمة الافتراضية).
          prefetchFuture = _fetchPullPage(
            pendingCursor,
            pageLimit,
            excludeOwnDevice: !wasFullSync,
            // pagesDone لم يتقدم بعد لهذه الصفحة — الصفحة المطلوبة هنا
            // هي pagesDone+1 (التالية)، فيُحسَب التردد على أساسها.
            includeRemaining: wantRemainingForPage(pagesDone + 1),
          );
        }

        // ✅ تسريع — الصفحة كلها في معاملة واحدة: commit واحد لكل صفحة
        // بدل commit لكل صف — أكبر مكسب زمني على تخزين الجهاز
        // (7,300 commit → ~18 commit في السحب الكامل).
        final report = await _applyPullPageInTransaction(
          batchRecords,
          deferredSink: deferredRecords,
          conflictedSink: conflictedRecords,
          failedSink: failedRecords,
        );
        totalPulled += report.appliedCount;

        // ✅ (2026-09-10) بثّ التقدم بعد كل صفحة — «حجم السحب والمتبقي»:
        // pulled = المطبّق تراكمياً، remaining = خادمي (null إن لم يتوفر).
        // بثّ لا ينتظره أحد (broadcast) — صفر تأثير على زمن الدورة.
        pagesDone++;
        _emitPullProgress(
          SyncPullProgress(
            pulledRows: totalPulled,
            remainingRows: data['remaining'] is int
                ? data['remaining'] as int
                : null,
            pages: pagesDone,
            isFullSync: wasFullSync,
          ),
        );

        if (report.errors.isNotEmpty) {
          // فشل تطبيق صفوف بعينها لا يفشل الدورة ولا يجمّد المؤشر:
          // الصفوف في failedRecords وتُعزل حجراً أدناه بحمولتها.
          debugPrint(
            '⚠️ Pull: ${report.errors.length} apply-failure(s) '
            'quarantined, cursor advances: '
            '${report.errors.take(2).join(' | ')}',
          );
        }
        pulledDerivedEntities.addAll(
          report.touchedEntities.intersection(_derivedRefreshEntities),
        );
        for (final item in batchRecords) {
          _collectAffectedBooking(
            affectedBookingUuids,
            item.entity,
            item.record,
          );
        }
      }

      // ✅ (2026-09-09) الجذر (ب) — إعادة محاولة المؤجّل بعد اكتمال
      // الصفحات: الآباء وصلوا الآن (صفحات لاحقة)، فتُحلّ السلاسل
      // (غرفة → حجز → ليلة / موظف → دورة → دفعة).
      // ✅ (2026-09-15) من بقي بعد هذه المحاولة لا يُفشل الدورة بعد
      // اليوم — يذهب إلى سجل الانتظار أدناه (الحمولة محفوظة والمؤشر
      // يتقدم) بدل تراجع المؤشر وإعادة سحب كل الصفحات كل دورة.
      var unresolvedAfterRetry =
          const <({String entity, Map<String, dynamic> record})>[];
      if (deferredRecords.isNotEmpty || conflictedRecords.isNotEmpty) {
        final retryErrors = <String>[];
        unresolvedAfterRetry = await _retryDeferredRecords(
          deferredRecords,
          onApplied: (entity) {
            totalPulled++;
            pulledDerivedEntities.add(entity);
            HotelDayKeyFixService.markTableDirtyFromSync(entity);
          },
          errors: retryErrors,
          conflictedSink: conflictedRecords,
          erroredSink: failedRecords,
        );
        if (retryErrors.isNotEmpty) {
          // فشل تطبيق مؤجل يُعزل حجراً بحمولته والمؤشر يتقدم
          // (تكافؤ Kotlin) — مرئي في مركز الأخطاء لا مجمّد للدورة.
          final errorSummary = retryErrors.take(2).join(' | ');
          debugPrint(
            '⚠️ Pull: ${retryErrors.length} deferred apply-failure(s) '
            'quarantined: $errorSummary',
          );
          logError(
            title: 'فشل تطبيق ${retryErrors.length} سجلاً مؤجلاً — عُزل حجراً',
            message: errorSummary,
            category: ErrorCategory.sync,
            source: 'sync:pull-apply',
          );
        }
      }

      // ✅ (2026-09-15) سجل الانتظار — تسريع السحب وإصلاح تجميد المؤشر
      // (تقرير 2026-09-14: «55 سجل محجوب — تجميد مؤشر السحب»):
      // • محجوبو دورات سابقة (حمولاتهم في سجل الانتظار) يُعاد
      //   حلّهم من حمولتهم هنا — محلي صفر شبكة.
      // • المعزولون سابقاً يُجَرَّب شفاؤهم من حمولاتهم — تحقيق وعد
      //   رسالة الحجر («وصل الأب أو تفريغ المفتاح → يُطبَّق تلقائياً»)
      //   بلا انتظار إعادة بث الصف من الخادم.
      // فشل الدورة يبقى حصراً للأخطاء الحقيقية (شبكة/HTTP/JSON/جداول
      // متخطاة/فشل تطبيق فعلي) — المحجوبون العلاقيون لا يعيدون سحب
      // الصفحات ولا يجمّدون المؤشر بعد اليوم.
      var ledgerDirty = false;
      final quarantinePrefs = await SharedPreferences.getInstance();
      if (_quarantine.hasWork) {
        if (_quarantine.hasBlocked) {
          final ledgerItems = _quarantine.pendingForRetry();
          final ledgerErrors = <String>[];
          final ledgerErrored =
              <({String entity, Map<String, dynamic> record})>[];
          final ledgerRemaining = await _retryDeferredRecords(
            ledgerItems,
            onApplied: (entity) {
              totalPulled++;
              pulledDerivedEntities.add(entity);
              HotelDayKeyFixService.markTableDirtyFromSync(entity);
            },
            errors: ledgerErrors,
            conflictedSink: conflictedRecords,
            erroredSink: ledgerErrored,
          );
          // ✅ (M1) أخطاء التطبيق الحقيقية هنا كانت تُبتلع بصمت (القائمة
          // تُملأ ولا تُقرأ): الآن تظهر في مركز الأخطاء — لكنها لا تُفشل
          // الدورة عمداً: سجلات السجل معروفة-الإشكال وحمولتها محفوظة،
          // وإفشال الدورة عليها يعيد تجميد المؤشر الذي بُني الحجر لمنعه.
          // التوجيه للحجر/الانتظار مقصود، والرؤية للخطأ مقصودة أيضاً.
          if (ledgerErrors.isNotEmpty) {
            final ledgerSummary = ledgerErrors.take(2).join(' | ');
            debugPrint(
              '⚠️ Pull ledger retry: ${ledgerErrors.length} apply-failure(s): '
              '$ledgerSummary',
            );
            logError(
              title:
                  'فشل تطبيق ${ledgerErrors.length} سجلاً من سجل الانتظار '
                  '— بقيت في الحجر/الانتظار',
              message: ledgerSummary,
              category: ErrorCategory.sync,
              source: 'sync:pull-apply',
            );
          }
          // الأخطاء الفعلية (لا تعارض ولا تأجيل) تدخل المحاسبة أيضاً،
          // وما بقي مؤجلاً من السجل كذلك — ليزداد عدّاد حجبه نحو
          // العتبة بدل البقاء في الانتظار إلى الأبد.
          // فشل تطبيق من سجل الانتظار يعزل فوراً كفشل الصفحة؛
          // المؤجل علاقياً وحده يبقى على سلّم الانتظار.
          failedRecords.addAll(ledgerErrored);
          unresolvedAfterRetry = [...unresolvedAfterRetry, ...ledgerRemaining];
          final failedIds = <String>{
            for (final item in [...ledgerRemaining, ...ledgerErrored])
              PullQuarantine.identity(
                item.entity,
                item.record['local_uuid']?.toString(),
              ),
          };
          for (final item in ledgerItems) {
            final id = PullQuarantine.identity(
              item.entity,
              item.record['local_uuid']?.toString(),
            );
            if (!failedIds.contains(id)) {
              // شُفي (أب وصل/مفتاح تحرر) — أو أصبح متعارضاً وسيُحاسب
              // أدناه على نفس الهوية (عدّاده يبقى معلقاً حتى العتبة).
              final stillConflicted = conflictedRecords.any(
                (c) =>
                    PullQuarantine.identity(
                      c.entity,
                      c.record['local_uuid']?.toString(),
                    ) ==
                    id,
              );
              if (_quarantine.noteLedgerHealed(
                id,
                keepCounter: stillConflicted,
              )) {
                ledgerDirty = true;
              }
            }
          }
        }
      }

      // ✅ (2026-09-15) المحاسبة — سلّم الانتظار ثم الحجر بلا تجميد
      // مؤشر: كل المحجوبين (بقية المؤجّل + المتعارضون من التطبيق
      // الأولي وإعادة المحاولات) يُحاسبون مرة واحدة لكل هوية في
      // الدورة، وتُحفظ حمولتهم في سجل الانتظار؛ وبعد العتبة ينتقلون
      // لسجل الحجر. لا hadError هنا: الصفحات سليمة والمؤشر يتقدم —
      // الفئتان لا تُشفيان بإعادة سحب الصفحات أصلاً، وإعادة المحاولة
      // من الحمولة أوفر وأصح.
      // ✅ فشل التطبيق/الكيان المجهول/غياب UUID: عزل فوري في الحجر
      // بلا سلّم انتظار (تكافؤ Kotlin persistQuarantine) والمؤشر
      // يتقدم؛ الشفاء من الحمولة قبل صفحات الدورة القادمة.
      if (failedRecords.isNotEmpty) {
        final uniqueFailed =
            <String, ({String entity, Map<String, dynamic> record})>{
              for (final item in failedRecords)
                PullQuarantine.identityFor(item): item,
            };
        final nowSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;
        final promotion = _quarantine.promote(
          uniqueFailed.values.toList(),
          nowSec,
        );
        ledgerDirty = true;
        if (promotion.fresh.isNotEmpty) {
          final names = [
            for (final item in promotion.fresh.take(3))
              PullQuarantine.identityFor(item),
          ];
          logError(
            title:
                'سجلات مسحوبة غير قابلة للتطبيق (${promotion.fresh.length}) '
                '— عُزلت حجراً والمؤشر تقدم',
            message:
                'السجلات: ${names.join(', ')} — فشل تطبيقها أو كيانها '
                'مجهول أو بلا local_uuid. حُفظت حمولتها في الحجر '
                'ويُعاد حلّها تلقائياً قبل صفحات كل دورة سحب.',
            category: ErrorCategory.sync,
            source: 'sync:pull-apply',
            severity: LogLevel.warning,
          );
        }
      }
      final quarantinePoolByIdentity =
          <String, ({String entity, Map<String, dynamic> record})>{
            for (final item in [...unresolvedAfterRetry, ...conflictedRecords])
              PullQuarantine.identityFor(item): item,
          };
      if (quarantinePoolByIdentity.isNotEmpty) {
        final accounted = _quarantine.accountBlocked(quarantinePoolByIdentity);

        if (accounted.toQuarantine.isNotEmpty) {
          final nowSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;
          final promotion = _quarantine.promote(accounted.toQuarantine, nowSec);
          if (promotion.ledgerTouched) {
            ledgerDirty = true;
          }
          final newlyQuarantined = promotion.fresh;
          if (newlyQuarantined.isNotEmpty) {
            final quarantinedNames = [
              for (final item in newlyQuarantined.take(3))
                '${item.entity}/${item.record['local_uuid']}',
            ];
            debugPrint(
              '🏥 Pull: quarantined ${newlyQuarantined.length} unresolvable '
              'record(s): ${quarantinedNames.join(', ')}',
            );
            logError(
              title:
                  'سجلات يتيماً أو متعارضة المفتاح الفريد '
                  '(${newlyQuarantined.length}) — عُزلت واكملت المزامنة '
                  'بقية البيانات',
              message:
                  'السجلات: ${quarantinedNames.join(', ')} — أبُها مفقود '
                  'خادمياً أو مفتاحها الفريد مشغول بصف محلي حتى بعد '
                  '${_quarantine.blockThreshold} دورات من سجل الانتظار '
                  '(يتيم بنيوي: أب محذوف يدوياً من D1، أو نسخة مكررة من '
                  'استعادة نسخة احتياطية). عُزلت في سجل الحجر مع حمولتها '
                  'ويتقدم المؤشر — وصول الأب أو تفريغ المفتاح أو وصول '
                  'tombstone يُطبّقها تلقائياً من الحمولة في دورة لاحقة.',
              category: ErrorCategory.sync,
              source: 'sync:pull-apply',
              severity: LogLevel.warning,
            );
          }
        }

        if (accounted.toWait.isNotEmpty) {
          // ✅ (2026-09-15) تحت العتبة = حمولة محفوظة في سجل الانتظار،
          // تُعاد محاولتها من الحمولة في بداية كل دورة سحب — لا تراجع
          // مؤشر ولا إعادة سحب صفحات (التصميم القديم كان يجمّد المؤشر
          // هنا ويعيد سحب كل شيء حتى تكتمل العتبة).
          final newEntries = _quarantine.stageWaiting(accounted.toWait);
          ledgerDirty = true;
          // صمام الأمان: سقف السجل — الفائض الأقرب للعتبة يُعزل فوراً
          // (حمولته تبقى في الحجر للشفاء الدوري).
          final nowSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;
          final overflowCount = _quarantine.evictWaitingOverflow(nowSec);
          if (overflowCount > 0) {
            debugPrint(
              '🏥 Pull: waiting-ledger cap ${_quarantine.blockedPendingCap} exceeded — '
              'force-quarantined $overflowCount record(s)',
            );
          }
          if (newEntries.isNotEmpty) {
            final names = newEntries.take(3).toList();
            logError(
              title:
                  '${newEntries.length} سجل مؤجل (أب غير محلول أو تعارض '
                  'مفتاح فريد) — في سجل الانتظار والمؤشر يتقدم',
              message:
                  'السجلات: ${names.join(', ')} — حُفظت حمولتها كاملة في '
                  'سجل الانتظار وسيُعاد حلّها من الحمولة في بداية كل دورة '
                  'سحب دون إعادة سحب أي صفحة (التصميم قبل 2026-09-15 كان '
                  'يراجع المؤشر ويعيد سحب كل البيانات كل دورة حتى اكتمال '
                  'عتبة الحجر). بعد ${_quarantine.blockThreshold} دورات تُنقل '
                  'لسجل الحجر تلقائياً.',
              category: ErrorCategory.sync,
              source: 'sync:pull-apply',
              severity: LogLevel.warning,
            );
          }
        }

        ledgerDirty = true;
      }

      // ✅ (M2) فرض سقف الحجر بعد كل محاسبة — الإخلاء بالأقدم first_seen.
      final evictedCount = _quarantine.evictQuarantineOverflow();
      if (evictedCount > 0) {
        ledgerDirty = true;
        debugPrint(
          '🏥 Pull: quarantine cap ${_quarantine.quarantineCap} exceeded — '
          'evicted $evictedCount oldest record(s)',
        );
      }
      if (ledgerDirty) {
        // H5: فشل حفظ الحجر = فشل دورة بلا تقدم مؤشر — الحمولات
        // المحجوبة غير المحفوظة كانت تُفقد والمؤشر يتجاوزها.
        final saved = await _quarantine.persist(quarantinePrefs);
        if (!saved) {
          hadError = true;
          errorMessage = 'quarantine persist failed — cursor not advanced';
          logError(
            title: 'فشل حفظ حجر السحب — لم يتقدم المؤشر',
            message:
                'تعذّر حفظ حمولات الصفوف المحجوبة؛ الدورة فاشلة '
                'والمؤشر باقٍ لتعاد الصفحات بدل فقد الصفوف صمتاً.',
            category: ErrorCategory.sync,
            source: 'sync:pull-quarantine',
          );
        }
      }
    } finally {
      // ✅ استهلاك أي استجابة صفحة معلّقة انطلقت ولم تُقطف (خطأ منتصف
      // الدورة) — إغلاق نظيف دون تعطيل مسار الخطأ الحالي.
      if (prefetchFuture != null) {
        try {
          await prefetchFuture.timeout(const Duration(seconds: 10));
        } catch (_) {
          // الجلب المعلق فاشل — لا يهم: الدورة فشلت لسبب سابق أصلأً.
        }
        prefetchFuture = null;
      }
      try {
        await _db!.customStatement('PRAGMA foreign_keys = ON');
      } catch (e) {
        debugPrint('⚠️ Failed to re-enable FKs after pull: $e');
      }
      _flushTableNotifications();
      if (wasFullSync) {
        _isFullSyncInProgress = false;
        _fullSyncRemainingPages = 0;
      }
      // ✅ (2026-09-10) لقطة النهاية في finally — تُبثّ في النجاح والفشل
      // معاً (throw المسار الفاشل يحدث بعد هذا الكتلة): remaining صفر
      // عند النجاح، ورسالة الخطأ عند الفشل. نفس التدفق غير الحاجب.
      _emitPullProgress(
        SyncPullProgress(
          pulledRows: totalPulled,
          // ✅ سقف الصفحات (H2) = نهاية دورة لا نهاية بيانات: remaining
          // مجهول لا صفر — المؤشر يبقى غير-محدد بصدق.
          remainingRows: (hadError || hitPageCap || epochReset) ? null : 0,
          pages: pagesDone,
          isFullSync: wasFullSync,
          isDone: true,
          errorMessage: hadError ? errorMessage : null,
        ),
      );
    }

    // ✅ (2026-09-29) تغيّر جيل الخادم: المؤشر وعلامة full sync صُفّرا في
    // _handleServerEpoch — لا يُثبَّت pendingCursor القديم. إعادة السحب
    // من الصفر مرة واحدة داخل الدورة (الحارس يمنع الحلقة).
    if (epochReset) {
      if (_epochRestartInProgress) return totalPulled;
      _epochRestartInProgress = true;
      try {
        return totalPulled + await _pullChanges(deltaOnly: deltaOnly);
      } finally {
        _epochRestartInProgress = false;
      }
    }

    // P0-C: only advance checkpoint in prefs on full success
    final prefs = await SharedPreferences.getInstance();
    if (!hadError) {
      // ✅ (2026-09-17) حارس التثبيت النهائي (طبقة دفاع ثالثة): حارس
      // التشغيل أعلاه يحتاج server_time للحكم الديناميكي — worker قديم
      // بلا الحقل كان سيمرر السم. هنا حد ثابت صرف (مرآة عتبة الخادم
      // 2e9): pendingCursor فوقه لا يُخزَّن أبداً بل يُصفَّر مع علامة
      // full sync ليبدأ الجهاز سحباً كاملاً نظيفاً في الدورة القادمة.
      if (pendingCursor > maxSanePullCursorFuture) {
        logError(
          title: 'منع تثبيت مؤشر مسموم في نهاية الدورة ($pendingCursor)',
          message:
              'المؤشر المرشح للتثبيت تجاوز الحد الثابت الآمن '
              '$maxSanePullCursorFuture (سنة 2033) رغم نجاح الدورة الظاهري — '
              'طوابع sentinel/ميلي من worker غير مُصلح. صُفّر المؤشر وعلامة '
              'full sync لتعاد المزامنة الكاملة نظيفة بعد شفاء الخادم.',
          category: ErrorCategory.sync,
          source: 'sync:pull',
        );
        _lastPullCursor = 0;
        _fullSyncCompleted = false;
        await prefs.setInt('cf_last_pull_cursor', 0);
        await prefs.remove(_kFullSyncCompletedKey);
        debugPrint(
          '🚨 install guard: poisoned pendingCursor $pendingCursor rejected '
          '— cursor reset to 0, full sync flag cleared',
        );
      } else {
        _lastPullCursor = pendingCursor;
        await prefs.setInt('cf_last_pull_cursor', _lastPullCursor);

        // P0-B: mark full sync as completed only on full success
        // ✅ سقف الصفحات (H2) ليس نفاداً — علامة full-sync تبقى false
        // والدورة القادمة تُكمل من المؤشر المتقدم.
        if (wasFullSync && !hitPageCap) {
          _fullSyncCompleted = true;
          await prefs.setBool(_kFullSyncCompletedKey, true);
          debugPrint('✅ Full sync completed - device is now delta-ready');
        }

        debugPrint(
          '📥 Pulled $totalPulled changes (cursor: $initialCursor -> $_lastPullCursor)',
        );
      }
    } else {
      // ✅ (2026-09-08) محور 2 — سياسة «لا نجاح مع جداول ناقصة»:
      // لا يتحرك checkpoint إطلاقاً عند أي خطأ (شبكة/HTTP/JSON أو
      // جداول خادمية متخطّاة): صفوف الجدول المتخطى بين المؤشرين لم
      // تُرسَل أصلاً، والتراجع الكامل يضمن أن الدورة التالية تعيد سحب
      // كل ما بين الحدين (idempotent عبر local_uuid) ولا شيء يُفقد.
      _lastPullCursor = initialCursor;
      _failedCollectionsInLastSync.add('pull');
      debugPrint(
        '⚠️ Pull failed - checkpoint NOT advanced (stayed at $initialCursor). Error: $errorMessage',
      );
      throw Exception('Pull failed: $errorMessage');
    }

    // ✅ بناء مشتق بعد كل سحب ناجح (تكافؤ Kotlin
    // refreshDerivedAfterCycle): كل الحجوزات النشطة تُعاد حسابها
    // ولو كان السحب فارغاً أو متخطّى LWW، فلا تبقى إجماليات قديمة.
    // enqueueOutbox:false — مشتق لا يُرفع، وإلا حلقة لا نهائية.
    await _refreshDerivedAfterPull(affectedBookingUuids);

    // توسّع دور اكتُشف أثناء الدورة: التصفير بعد تثبيت المؤشر حتى
    // لا يُطمس، والدورة القادمة replay كامل بنطاق الرؤية الجديد.
    if (_roleReplayAfterCycle) {
      _roleReplayAfterCycle = false;
      await _resetCursorForRoleReplay(prefs);
    }

    // Record wall-clock time only after a successful pull and checkpoint
    // commit. This is shared by manual, realtime, foreground, and WorkManager
    // pulls so the one-hour interval survives process death.
    if (!hadError && pendingCursor <= maxSanePullCursorFuture) {
      await AppOpenPullGate.markPulled(prefs);
    }

    return totalPulled;
  }

  // ─── أدوات الفلترة وترجمة الهوية (2026-09-09) ──────────────

  /// جلب صفحة واحدة من السحب — مستخرجة لتسمح بالتداخل (prefetch):
  /// الصفحة التالية تنطلق قبل تطبيق الحالية (تسريع السحب الكامل).
  ///
  /// ✅ (2026-09-09) إصلاح «107 سجلاً بعلاقات أب غير محلولة»:
  /// استبعاد صفوف الجهاز نفسه (echo filter خطة 2.5) كان يمنع الجهاز
  /// أبداً من تعلّم ظلّ server_id لصفوفه هو (مثلاً: موظف أنشأه محلياً
  /// ورفعه — الـ D1 عيّن له id لا يعرفه الجهاز لأن السحب يستبقه).
  /// سحبات رواتب/دورات هذا الجهاز المسحوبة لاحقاً تحمل employee_id
  /// بفضاء D1 — تبحث عن employees.server_id ولا تجده → تأجيل →
  /// تجميد المؤشر. الآن: السحب الكامل يشمل صفوف الجهاز (تُطبَّق
  /// idempotent عبر local_uuid مع LWW) فيُبنى الظلّ لكل الأباء —
  /// والدلتا تستمر باستبعاد الصدى حفاظاً على خفة النافذة.
  Future<http.Response> _fetchPullPage(
    int cursor,
    int limit, {
    required bool excludeOwnDevice,
    bool includeRemaining = false,
    bool includeNormalization = false,
  }) {
    final uri = Uri.parse('${CloudflareConfig.workerUrl}/api/sync/pull')
        .replace(
          queryParameters: {
            'cursor': cursor.toString(),
            'limit': limit.toString(),
            // ✅ خطة 2.5: لا تُعد إلينا سجلات دفعناها نحن (echo) —
            // الخادم يستثني device_id الخاص بنا من نتيجة السحب.
            // السحب الكامل وحده يستثني هذا الفلتر (تعليق الدالة).
            if (excludeOwnDevice)
              if (_deviceId case final ownDevice? when ownDevice.isNotEmpty)
                'exclude_device': ownDevice,
            // ✅ (2026-09-10) السحب الكامل فقط: COUNT خادمي للمتبقي
            // (مؤشر التقدم الدقيق) — الدلتا بلا كلفة إضافية.
            if (includeRemaining) 'include_remaining': '1',
            if (includeNormalization) 'normalize_timestamps': '1',
          },
        );
    return _getPullWithRelogin(uri);
  }

  /// GET سحب مع إعادة دخول واحدة عند 401 ثم إعادة الطلب نفسه —
  /// تكافؤ Kotlin `pull()` (P0-18): التوكن يبقى حتى ينجح دخول
  /// جديد، وفشل إعادة الدخول يعيد رد 401 الأصلي لفشل الدورة.
  Future<http.Response> _getPullWithRelogin(Uri uri) async {
    Future<http.Response> get() => _httpClient
        .get(uri, headers: {'Authorization': 'Bearer $_token'})
        // ✅ (2026-09-17) 60 ثانية بدل 30: العميل المرِن قد ينفق 6 ثوانٍ
        // في المسار السريع ثم حتى 30 ثانية في نفق CONNECT الاحتياطي
        // (36 ثانية إجمالاً) — المهلة الخارجية 30 كانت تُجهض مسار
        // الاحتياط قبل اكتماله بـ TimeoutException «Future not completed»
        // على الشبكات المتدهورة (تقرير الإنتاج 2026-09-16 05:43).
        .timeout(const Duration(seconds: 60));
    final response = await get();
    if (response.statusCode != 401) return response;
    if (!await _reloginOnce()) return response;
    return get();
  }

  /// إعادة دخول واحدة باعتمادات المزامنة المهيأة — تحدّث التوكن
  /// ونطاق رؤية السحب دون لمس المؤشر أو حالة الحجر أثناء الدورة.
  Future<bool> _reloginOnce() async {
    try {
      final response = await _httpClient
          .post(
            Uri.parse('${CloudflareConfig.workerUrl}/api/auth/login'),
            headers: {'Content-Type': 'application/json'},
            body: jsonEncode({
              'username': CloudflareConfig.username,
              'password': CloudflareConfig.password,
              'device_id': _deviceId,
            }),
          )
          .timeout(const Duration(seconds: 60));
      if (response.statusCode != 200) return false;
      final data = jsonDecode(response.body) as Map<String, dynamic>;
      final token = data['token']?.toString();
      if (token == null || token.isEmpty) return false;
      _token = token;
      Env.cloudflareAuthToken = token;
      final loginUser = data['user'];
      await _notePullRoleScope(
        (loginUser is Map ? loginUser['role']?.toString() : null) ??
            jwtRoleClaim(token),
      );
      return true;
    } catch (e) {
      debugPrint('⚠️ pull re-login failed: $e');
      return false;
    }
  }

  /// أعمدة الجدول المحلي (PRAGMA table_info) مع كاش — أساس الفلترة
  /// ضد انحراف المخطط بين الخادم والعميل.
  Future<Set<String>> _localColumns(String tableName) async {
    final cached = _localColumnsCache[tableName];
    if (cached != null) return cached;
    final rows = await _db!.customSelect('PRAGMA table_info($tableName)').get();
    final cols = <String>{
      for (final row in rows)
        if (row.data['name'] != null) row.data['name'].toString(),
    };
    _localColumnsCache[tableName] = cols;
    return cols;
  }

  /// حقول غائبة تصبح افتراضية (تكافؤ Kotlin: applyWireDefaults +
  /// applyBaseDefaults + كتابة صف كامل) عدا الأساسيات: هوية الصف
  /// (id/local_uuid/server_id/created_at*) وأعمدة الربط (*_uuid/*_id
  /// — ترجمتها مسار FK مستقل وحفظها المحلي أولى من تصفيرها).
  /// الإدراج: أعمدة NOT NULL بلا افتراضي قاعدة تُعبأ بقيمة نوعها
  /// بدل فشل الصف كاملاً لقيد NOT NULL. التحديث: العمود الغائب
  /// يعود لافتراضيه (صف كامل كما في Kotlin) لا يبقى قديماً صامتاً.
  Future<Map<String, dynamic>> _withAbsentDefaults(
    String tableName,
    Map<String, dynamic> record, {
    required bool forUpdate,
  }) async {
    var info = _localColumnInfoCache[tableName];
    if (info == null) {
      final rows = await _db!
          .customSelect('PRAGMA table_info($tableName)')
          .get();
      info = [for (final row in rows) Map<String, dynamic>.from(row.data)];
      _localColumnInfoCache[tableName] = info;
    }
    const basics = <String>{
      'id',
      'local_uuid',
      'server_id',
      'created_at',
      'created_at_epoch',
      'created_at_iso',
    };
    const baseDefaults = <String, dynamic>{
      'created_at': 0,
      'updated_at': 0,
      'last_modified': 0,
      'created_at_epoch': 0,
      'last_modified_epoch': 0,
      'version': 1,
      'origin': 'local',
      'vector_clock': '{}',
      'device_id': '',
      'sync_timestamp': 0,
    };
    final out = Map<String, dynamic>.from(record);
    for (final col in info) {
      final name = col['name']?.toString();
      if (name == null || out.containsKey(name)) continue;
      if (forUpdate &&
          (basics.contains(name) ||
              name.endsWith('_uuid') ||
              name.endsWith('_id'))) {
        continue;
      }
      final notNull = (col['notnull'] as num?)?.toInt() == 1;
      if (!forUpdate && !notNull && !baseDefaults.containsKey(name)) {
        continue;
      }
      if (forUpdate && !notNull && !baseDefaults.containsKey(name)) {
        // غائب قابل للnull عند التحديث = مسح صريح null (صف كامل)
        // لا قيمة نوع صفرية: تعبئة deleted_at الغائب بـ0 كانت
        // تُخفي الصف الحي من كل شرط deleted_at IS NULL فيبدو
        // محذوفاً بعد أول تحديث مسحوب بلا deleted_at على السلك.
        out[name] = null;
        continue;
      }
      if (baseDefaults.containsKey(name)) {
        out[name] = baseDefaults[name];
        continue;
      }
      final type = (col['type']?.toString() ?? '').toUpperCase();
      out[name] = type.contains('INT') || type.contains('BOOL')
          ? 0
          : (type.contains('REAL') ||
                type.contains('FLOA') ||
                type.contains('DOUB'))
          ? 0.0
          : notNull
          ? ''
          : null;
    }
    return out;
  }

  /// يسقط من الصف الوارد كل عمود لا يوجد في الجدول المحلي.
  ///
  /// الجذر (أ) لـ «لم يتم سحب كل البيانات»: بقايا مخطط D1 القديم
  /// (sync_timestamp وأشباهها) كانت تُفشل INSERT بكامل الصف بـ
  /// «no such column» صمتاً بينما المؤشر يتقدم. الآن: العمود الغريب
  /// يُسقَط بسجل (مرة لكل تركيبة جدول/أعمدة) والصف يُطبَّق.
  Future<Map<String, dynamic>> _filterToLocalColumns(
    String tableName,
    Map<String, dynamic> record,
  ) async {
    // ✅ (مطابقة حقول Kotlin) ترجمة الأسماء المختلفة إلى الأعمدة
    // المحلية قبل الفلترة — وإلا أُسقطت القيمة كعمود غريب
    // (employee_id/current_quantity/transaction_type).
    applyWireFieldAliases(tableName, record);
    final cols = await _localColumns(tableName);
    if (cols.isEmpty) return Map<String, dynamic>.of(record);
    final out = <String, dynamic>{};
    final dropped = <String>[];
    record.forEach((key, value) {
      if (cols.contains(key)) {
        out[key] = value;
      } else {
        dropped.add(key);
      }
    });
    if (dropped.isNotEmpty) {
      _logFkOnce(
        'dropped unknown column(s) for $tableName: ${dropped.join(', ')}',
      );
    }
    return out;
  }

  /// يبحث عن id الأب المحلي بعمود ومفتاح — null إن لم يوجد.
  Future<Object?> _lookupLocalParentId(
    String parentTable,
    String keyColumn,
    Object? keyValue,
  ) async {
    final cacheKey = (parentTable, keyColumn, keyValue);
    final cached = _fkParentIdCache[cacheKey];
    if (cached != null) return cached;
    try {
      final rows = await _db!
          .customSelect(
            'SELECT id FROM $parentTable WHERE $keyColumn = ? LIMIT 2',
            variables: [Variable(keyValue)],
          )
          .get();
      // H6: غموض UUID (صفان بنفس الهوية) يُرفض لا يُختار
      // أولهما اعتباطياً — تأجيل/حجر مرئي بدل ربط خاطئ.
      if (rows.length > 1) {
        _logFkOnce(
          'ambiguous parent $parentTable.$keyColumn=$keyValue '
          '(${rows.length} rows) — rejected',
        );
        return null;
      }
      var row = rows.isEmpty ? null : rows.first;
      // ✅ (وثيقة §5.1 — 2026-11-05) شفاء اختلاف صيغة UUID (أحرف
      // كبيرة/صغيرة أو صيغة بلا شرطات) بين الأجهزة: SQLite `=` حساسة
      // للحالة، ففشل التطابق التام لا يعني غياب الأب. المحاولة
      // الثانية lower() تُجرى فقط على القيم الشبيهة بـ UUID.
      if (row == null && keyValue is String && _looksLikeUuid(keyValue)) {
        final lowerRows = await _db!
            .customSelect(
              'SELECT id FROM $parentTable '
              'WHERE lower($keyColumn) = lower(?) LIMIT 2',
              variables: [Variable(keyValue)],
            )
            .get();
        if (lowerRows.length > 1) {
          _logFkOnce(
            'ambiguous parent $parentTable.$keyColumn=$keyValue '
            '(case-insensitive ${lowerRows.length} rows) — rejected',
          );
          return null;
        }
        row = lowerRows.isEmpty ? null : lowerRows.first;
      }
      // صيغة مضغوطة/مشرّطة مختلطة بين الطرفين (نظير Kotlin
      // getByLocalUuidComparable): مقارنة مُطبَّعة في SQL مستهدفة،
      // لا مسح جدول في الذاكرة. الغموض يُرفض كسابقه.
      if (row == null && keyColumn == 'local_uuid' && keyValue is String) {
        final comparable = _uuidComparable(keyValue);
        if (comparable != null) {
          final normRows = await _db!
              .customSelect(
                'SELECT id FROM $parentTable '
                "WHERE lower(replace(local_uuid, '-', '')) = ? LIMIT 2",
                variables: [Variable(comparable)],
              )
              .get();
          if (normRows.length > 1) {
            _logFkOnce(
              'ambiguous parent $parentTable.$keyColumn=$keyValue '
              '(normalized ${normRows.length} rows) — rejected',
            );
            return null;
          }
          row = normRows.isEmpty ? null : normRows.first;
        }
      }
      final id = row?.data['id'] as Object?;
      // نتيجة موجبة فقط تُحفظ — راجع تعليق [_fkParentIdCache] أعلاه.
      if (id != null) {
        _fkParentIdCache[cacheKey] = id;
      }
      return id;
    } catch (e) {
      _logFkOnce('parent lookup failed $parentTable.$keyColumn: $e');
      return null;
    }
  }

  /// هل النص شبيه بـ UUID (٨-٤-٤-٤-١٢)؟ يُستخدم لتقييد الاستعلامات
  /// الحساسة للحالة (lower) بقيم UUID فقط دون لمس مفاتيح طبيعية نصية
  /// أخرى (room_number وأشباهها).
  /// ملاحظة: الطول يُفحص في الكود بدل `$` في النمط — تجنّباً لتضارب
  /// قاعدتي use_raw_strings/unnecessary_raw_strings في dart analyze.
  static final RegExp _uuidShape = RegExp(
    '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-'
    '[0-9a-fA-F]{4}-[0-9a-fA-F]{12}',
  );
  static bool _looksLikeUuid(String value) =>
      value.length == 36 && _uuidShape.hasMatch(value);

  static final RegExp _compactUuidShape = RegExp('^[0-9a-fA-F]{32}');

  /// صيغة مقارنة UUID (نظير Kotlin 1aa92215): بلا شرطات وبحروف
  /// صغيرة، للصيغتين المشروطة والمضغوطة فقط — غير UUID يعيد null
  /// فلا تُطبَّع مفاتيح طبيعية نصية أخرى.
  static String? _uuidComparable(String? value) {
    final t = value?.trim() ?? '';
    if (_looksLikeUuid(t) ||
        (t.length == 32 && _compactUuidShape.hasMatch(t))) {
      return t.toLowerCase().replaceAll('-', '');
    }
    return null;
  }

  /// ✅ (وثيقة §5.1 — 2026-11-05) يجلب local_uuid الأب الفعلي من قيمة
  /// مفتاح عالمي وارد (تطابق تام ثم lower لقيم UUID) — تُستخدم في شفاء
  /// المفتاح الطبيعي القديم على الابن ([FkRule.healFromCache]) بدل
  /// تأجيل الصف للأبد.
  Future<String?> _lookupParentLocalUuid(
    String parentTable,
    String uuidValue,
  ) async {
    try {
      var row = await _db!
          .customSelect(
            'SELECT local_uuid FROM $parentTable '
            'WHERE local_uuid = ? LIMIT 1',
            variables: [Variable(uuidValue)],
          )
          .getSingleOrNull();
      if (row == null && _looksLikeUuid(uuidValue)) {
        row = await _db!
            .customSelect(
              'SELECT local_uuid FROM $parentTable '
              'WHERE lower(local_uuid) = lower(?) LIMIT 1',
              variables: [Variable(uuidValue)],
            )
            .getSingleOrNull();
      }
      if (row == null) {
        final comparable = _uuidComparable(uuidValue);
        if (comparable != null) {
          final normRows = await _db!
              .customSelect(
                'SELECT local_uuid FROM $parentTable '
                "WHERE lower(replace(local_uuid, '-', '')) = ? LIMIT 2",
                variables: [Variable(comparable)],
              )
              .get();
          if (normRows.length == 1) row = normRows.first;
        }
      }
      return row?.data['local_uuid']?.toString();
    } catch (_) {
      return null;
    }
  }

  /// local_uuid أب محلي من id المحلي — تعبئة رفيق رابط مثبت
  /// سابقاً عند غياب الرفيق الوارد (تحميل داخلي فقط).
  Future<String?> _lookupParentLocalUuidById(
    String parentTable,
    Object? localId,
  ) async {
    if (localId == null) return null;
    try {
      final row = await _db!
          .customSelect(
            'SELECT local_uuid FROM $parentTable WHERE id = ? LIMIT 1',
            variables: [Variable(localId)],
          )
          .getSingleOrNull();
      final uuid = row?.data['local_uuid']?.toString().trim();
      return (uuid == null || uuid.isEmpty) ? null : uuid;
    } catch (_) {
      return null;
    }
  }

  /// ✅ (وثيقة §5.1 — 2026-11-05) شفاء استباقي قبل الحل: لكل قاعدة
  /// naturalKey مفعّل فيها [FkRule.healFromCache]، إن كان المفتاح
  /// الطبيعي على الابن لا يطابق أي أب محلي بينما العمود العالمي على
  /// نفس الصف ([FkRule.uuidCacheColumn]) يحلّ إلى أب موجود، يُعاد
  /// اشتقاق المفتاح الطبيعي + المؤشرات الرقمية الشقيقة لنفس الأب
  /// من UUID الأب فعلياً (بلا أي تخمين من مبلغ/تاريخ/أرقام بعيدة).
  /// يمنع تأجيل الصف إلى سجل الانتظار بسبب مفتاح طبيعي متقادم.
  Future<void> _healNaturalKeysFromUuidCache(
    String entity,
    List<FkRule> rules,
    Map<String, dynamic> record,
  ) async {
    for (final rule in rules) {
      if (rule.kind != FkKind.naturalKey ||
          !rule.healFromCache ||
          rule.uuidCacheColumn == null) {
        continue;
      }
      final naturalValue = record[rule.column]?.toString();
      if (naturalValue == null || naturalValue.isEmpty) continue;
      if (await _parentKeyExists(
        rule.parentTable,
        rule.parentKeyColumn,
        naturalValue,
      )) {
        continue; // المفتاح الطبيعي سليم — لا شيء يُشفى
      }
      final cacheValue = record[rule.uuidCacheColumn]?.toString();
      if (cacheValue == null || cacheValue.isEmpty) continue;
      final parentUuid = await _lookupParentLocalUuid(
        rule.parentTable,
        cacheValue,
      );
      if (parentUuid == null) continue; // الأب غائب فعلاً — تأجيل عادي
      _logFkOnce(
        'healed $entity.${rule.column} from ${rule.uuidCacheColumn}: '
        '$naturalValue → $parentUuid',
      );
      record[rule.column] = parentUuid;
      final parentId = await _lookupLocalParentId(
        rule.parentTable,
        'local_uuid',
        parentUuid,
      );
      if (parentId != null) {
        for (final numeric in rules) {
          if (numeric.kind == FkKind.numericPointer &&
              numeric.parentTable == rule.parentTable &&
              record.containsKey(numeric.column)) {
            record[numeric.column] = parentId;
          }
        }
      }
    }
  }

  /// هل يوجد صف في [parentTable] بمفتاح طبيعي معطى؟
  Future<bool> _parentKeyExists(
    String parentTable,
    String keyColumn,
    Object? keyValue,
  ) async {
    try {
      var row = await _db!
          .customSelect(
            'SELECT 1 AS hit FROM $parentTable WHERE $keyColumn = ? LIMIT 1',
            variables: [Variable(keyValue)],
          )
          .getSingleOrNull();
      // ✅ (وثيقة §5.1) محاولة lower() الإضافية لقيم UUID — اختلاف
      // الصيغة بين الأجهزة لا يعني اختلاف الهوية (انظر [_lookupLocalParentId]).
      if (row == null &&
          keyValue is String &&
          _looksLikeUuid(keyValue) &&
          keyColumn != 'room_number') {
        row = await _db!
            .customSelect(
              'SELECT 1 AS hit FROM $parentTable '
              'WHERE lower($keyColumn) = lower(?) LIMIT 1',
              variables: [Variable(keyValue)],
            )
            .getSingleOrNull();
      }
      if (row == null && keyColumn == 'local_uuid' && keyValue is String) {
        final comparable = _uuidComparable(keyValue);
        if (comparable != null) {
          row = await _db!
              .customSelect(
                'SELECT 1 AS hit FROM $parentTable '
                "WHERE lower(replace(local_uuid, '-', '')) = ? LIMIT 1",
                variables: [Variable(comparable)],
              )
              .getSingleOrNull();
        }
      }
      return row != null;
    } catch (_) {
      return false;
    }
  }

  void _logFkOnce(String message) {
    if (_fkLogSeen.add(message)) {
      debugPrint('🔗 Pull/FK: $message');
    }
  }

  /// يترجم مؤشرات FK الخادمية في [record] (المُفلتر) إلى الهوية المحلية
  /// — قبل أي مسار كتابة (إدراج/تحديث/دمج تعارض).
  ///
  /// ترتيب الحل لكل قاعدة:
  ///  1. uuid-cache على الابن (المفتاح العالمي بين الأجهزة).
  ///  2. ظلّ server_id على الأب = id الخادم D1 (سُجِّل عند تطبيق الأب).
  ///  3. فضاء Appwrite القديم: server_booking_id على الابن ضد الأب.
  ///  4. صف موجود محلياً — تحديث لاحق: احتفظ بقيمته المحلية الحالية.
  ///  5. مؤشر ثانوي (nullWhenUnresolvable) → NULL بدل تعطيل السحب.
  ///  غير ذلك → false: الصف يُؤجَّل لإعادة المحاولة بعد اكتمال السحب
  ///  (الأب قد يصل في صفحة لاحقة)، وما بقي بعد المحاولات = دورة فاشلة.
  Future<bool> _resolveForeignKeysForRecord({
    required String entity,
    required Map<String, dynamic> record,
    required Map<String, dynamic>? existing,
  }) async {
    if (entity == 'expenses') {
      // H6 (تكافؤ Kotlin): expense_kind صالح أو مشتق من الإرث،
      // وفك الربط: العابر clear_employee_link يغلب دائماً،
      // والدائم employee_link_cleared يفك فقط عند غياب ربط
      // وارد — بقاؤه 1 بعد إعادة ربط لا يمحو الربط الجديد.
      const kinds = {
        'normal',
        'salary_advance',
        'salary_installment',
        'salary_withdrawal',
        'salary_deduction',
        'unclassified',
      };
      final suppliedKind = record['expense_kind'];
      if (suppliedKind != null) {
        if (suppliedKind is! String || !kinds.contains(suppliedKind)) {
          throw StateError('invalid expense_kind: $suppliedKind');
        }
      } else if (existing?['expense_kind'] != null) {
        record['expense_kind'] = existing!['expense_kind'];
      } else {
        record['expense_kind'] = switch ((existing?['expense_type'] ??
                record['expense_type'])
            ?.toString()
            .trim()) {
          'رواتب' || 'سحب راتب' || 'سحب من الراتب' => 'salary_withdrawal',
          'سلفة' => 'salary_advance',
          'خصم راتب' || 'خصم' || 'غياب' => 'salary_deduction',
          _ => 'normal',
        };
      }
      final empUuid = record['employee_uuid']?.toString().trim();
      bool flag(Object? v) => v == 1 || v == true || v?.toString() == '1';
      final explicitUnlink =
          flag(record['clear_employee_link']) ||
          (flag(record['employee_link_cleared']) &&
              (empUuid == null || empUuid.isEmpty));
      record.remove('clear_employee_link');
      record['employee_link_cleared'] =
          (explicitUnlink ||
              ((empUuid == null || empUuid.isEmpty) &&
                  flag(existing?['employee_link_cleared'])))
          ? 1
          : 0;
      if (explicitUnlink) {
        record['employee_uuid'] = null;
        record['related_id'] = null;
      }
    }
    if (entity == 'salary_payments') {
      // H6: employee_uuid الوارد يجب أن يطابق موظف الدورة —
      // اختلافهما صف متناقض يُؤجَّل/يُحجر لا يُكتب بنسب خاطئ.
      final empUuid = record['employee_uuid']?.toString().trim();
      final cycleUuid = record['cycle_uuid']?.toString().trim();
      if (empUuid != null &&
          empUuid.isNotEmpty &&
          cycleUuid != null &&
          cycleUuid.isNotEmpty) {
        final cycle = await _db!
            .customSelect(
              'SELECT employee_uuid FROM salary_cycles '
              'WHERE local_uuid = ? LIMIT 1',
              variables: [Variable(cycleUuid)],
            )
            .getSingleOrNull();
        final cycleEmp = cycle?.data['employee_uuid']?.toString().trim();
        if (cycleEmp != null &&
            cycleEmp.isNotEmpty &&
            cycleEmp.toLowerCase() != empUuid.toLowerCase()) {
          _logFkOnce(
            'salary_payments employee mismatch: payment=$empUuid '
            'cycle=$cycleEmp — deferred',
          );
          return false;
        }
      }
    }

    if (entity == 'booking_price_adjustments') {
      // نظير Kotlin 85cbd466: رابط التسوية بالحجز يُحسم من
      // الرجلين معاً (booking_local_uuid ثم booking_uuid)،
      // وغيابهما يبقي رابط الصف القائم، وحضور أحدهما بلا حجز
      // محلي تأجيل لا كتابة يتيمة برقم/رابط مقطوع. الحل الناجح
      // يُقنّن الرجلين إلى local_uuid الحجز الفعلي.
      String? clean(Object? v) {
        final t = v?.toString().trim();
        return (t == null || t.isEmpty) ? null : t;
      }

      final incomingLocalUuid = clean(record['booking_local_uuid']);
      final incomingUuid = clean(record['booking_uuid']);
      Future<({Object? id, String uuid})?> lookupBooking(
        String? uuid,
      ) async {
        if (uuid == null) return null;
        final comparable = _uuidComparable(uuid);
        final rows = comparable != null
            ? await _db!
                  .customSelect(
                    'SELECT id, local_uuid FROM bookings '
                    "WHERE lower(replace(local_uuid, '-', '')) = ? LIMIT 2",
                    variables: [Variable(comparable)],
                  )
                  .get()
            : await _db!
                  .customSelect(
                    'SELECT id, local_uuid FROM bookings '
                    'WHERE local_uuid = ? LIMIT 2',
                    variables: [Variable(uuid)],
                  )
                  .get();
        if (rows.length != 1) return null;
        final canonical = clean(rows.first.data['local_uuid']);
        if (canonical == null) return null;
        return (id: rows.first.data['id'], uuid: canonical);
      }

      final resolved =
          await lookupBooking(incomingLocalUuid) ??
          await lookupBooking(incomingUuid);
      if (resolved != null) {
        record['booking_local_id'] = resolved.id;
        record['booking_local_uuid'] = resolved.uuid;
        record['booking_uuid'] = resolved.uuid;
        return true;
      }
      if (incomingLocalUuid != null || incomingUuid != null) {
        // الرقمي الخام لا يُكتب حتى في مسار حارس الحذفية الذي
        // يتجاهل قيمة الإرجاع.
        record['booking_local_id'] = null;
        return false;
      }
      if (existing != null && existing['booking_local_id'] != null) {
        record['booking_local_id'] = existing['booking_local_id'];
        final existingLocalUuid = clean(existing['booking_local_uuid']);
        if (existingLocalUuid != null) {
          record['booking_local_uuid'] = existingLocalUuid;
        }
        final existingUuid = clean(existing['booking_uuid']);
        if (existingUuid != null) {
          record['booking_uuid'] = existingUuid;
        }
        return true;
      }
      record['booking_local_id'] = null;
      return true;
    }

    final rules = fkRulesByEntity[entity];
    if (rules == null || rules.isEmpty) return true;

    // ✅ (وثيقة §5.1 — 2026-11-05) شفاء المفاتيح الطبيعية المتقادمة من
    // الأعمدة العالمية قبل الحل — يمنع تأجيل صفوف سليمة العالمية
    // (booking_price_adjustments) إلى سجل الانتظار بسبب مفتاح محلي قديم.
    await _healNaturalKeysFromUuidCache(entity, rules, record);

    for (final rule in rules) {
      final wireValue = record[rule.column];

      if (rule.kind == FkKind.numericPointer) {
        // ✅ (فجوة #14 — مطابقة Kotlin) الرفيق UUID أولاً دائماً،
        // ولو كان الرقمي غائباً/null على السلك (حمولة رفيق فقط).
        final companionColumn = rule.uuidCacheColumn;
        final companionRaw = companionColumn == null
            ? null
            : record[companionColumn]?.toString().trim();
        final companion = (companionRaw == null || companionRaw.isEmpty)
            ? null
            : companionRaw;
        final parentTable = rule.typeColumn != null
            ? fkParentTableForType(record[rule.typeColumn]?.toString())
            : (rule.parentTable.isEmpty ? null : rule.parentTable);

        if (rule.companionOnly) {
          // register_id: لا جدول أب — الرفيق وحده الرابط العابر.
          if (companion != null) {
            record[rule.column] = null; // الرقمي الخام يُسقط
          } else if (existing != null && existing[rule.column] != null) {
            record[rule.column] = existing[rule.column];
            final existingCompanion = existing[companionColumn]
                ?.toString()
                .trim();
            if (existingCompanion != null && existingCompanion.isNotEmpty) {
              record[companionColumn!] = existingCompanion;
            }
          } else if (record.containsKey(rule.column)) {
            record[rule.column] = null;
          }
          continue;
        }

        if (companion != null) {
          final resolved = parentTable == null
              ? null
              : await _lookupLocalParentId(
                  parentTable,
                  'local_uuid',
                  companion,
                );
          if (resolved != null) {
            record[rule.column] = resolved;
            continue;
          }
          if (rule.uuidOnly) {
            // رفيق حاضر وأب غائب: رابط جوهري يُؤجَّل، وثانوي
            // يُسقط رقميه ويبقى الرفيق لإعادة ربط لاحقة — لا
            // يُكتب رقم جهاز آخر ولا يُبقى رابط محلي قديم مكانه.
            if (rule.deferWhenCompanionUnresolved || !rule.nullable) {
              return false;
            }
            record[rule.column] = null;
            _logFkOnce(
              'null-substituted $entity.${rule.column} '
              '(companion=$companion, parent not pulled yet)',
            );
            continue;
          }
          // قواعد إرثية: رفيق غير محلول يسقط لظلّ server_id أدناه.
        }

        if (rule.uuidOnly) {
          // بلا رفيق: الرقمي الوارد فضاء مرسل لا يُوثق به أبداً.
          final explicitClear =
              companionColumn != null &&
              record.containsKey(companionColumn) &&
              record[companionColumn] == null &&
              wireValue == null;
          if (explicitClear) {
            // مسح صريح خادمياً (رفيق ورقمي null معاً) — لا إحياء
            // لرابط محلي قديم.
            record[rule.column] = null;
            continue;
          }
          if (existing != null) {
            // رابط مثبت محلياً سابقاً يبقى، ويُعبَّأ رفيقه منه.
            record[rule.column] = existing[rule.column];
            if (companionColumn != null &&
                existing[rule.column] != null &&
                parentTable != null) {
              final existingCompanion = existing[companionColumn]
                  ?.toString()
                  .trim();
              if (existingCompanion != null && existingCompanion.isNotEmpty) {
                record[companionColumn] = existingCompanion;
              } else {
                final parentUuid = await _lookupParentLocalUuidById(
                  parentTable,
                  existing[rule.column],
                );
                if (parentUuid != null) {
                  record[companionColumn] = parentUuid;
                }
              }
            }
            continue;
          }
          if (rule.nullable) {
            if (record.containsKey(rule.column)) {
              record[rule.column] = null;
              _logFkOnce(
                'dropped raw $entity.${rule.column} '
                '(wire=$wireValue, no uuid companion)',
              );
            }
            continue;
          }
          return false; // NOT NULL بلا رفيق ولا صف قائم — تأجيل
        }

        if (wireValue == null) {
          if (record.containsKey(rule.column) && !rule.nullable) {
            // null صريح على عمود NOT NULL — علاقة مفقودة خادمياً.
            if (existing != null) {
              record[rule.column] = existing[rule.column];
              continue;
            }
            return false;
          }
          continue; // غائب عن السلك أو قابل للـ null — لا مؤشر
        }

        final serverValue = wireValue is int
            ? wireValue
            : int.tryParse(wireValue.toString());
        Object? resolved;
        if (serverValue != null && parentTable != null) {
          // 1) ظلّ server_id للأب (الرفيق جُرّب أعلاه).
          resolved = await _lookupLocalParentId(
            parentTable,
            'server_id',
            serverValue,
          );
          // 2) فضاء Appwrite القديم.
          if (resolved == null && rule.legacyServerBookingId) {
            final legacy = record['server_booking_id'];
            final legacyInt = legacy is int
                ? legacy
                : int.tryParse(legacy?.toString() ?? '');
            if (legacyInt != null) {
              resolved = await _lookupLocalParentId(
                parentTable,
                'server_booking_id',
                legacyInt,
              );
            }
          }
        }

        if (resolved != null) {
          record[rule.column] = resolved;
          continue;
        }
        // 3) صف موجود محلياً — لا تفسد علاقة مثبتة سابقاً.
        if (existing != null) {
          record[rule.column] = existing[rule.column];
          continue;
        }
        // 4) مؤشر ثانوي غير جوهري — NULL ولا يُعطَّل السحب.
        if (rule.nullWhenUnresolvable && rule.nullable) {
          record[rule.column] = null;
          _logFkOnce(
            'null-substituted $entity.${rule.column} '
            '(wire=$wireValue, no resolvable parent)',
          );
          continue;
        }
        return false; // صف جديد بلا أب — يُؤجَّل
      } else {
        // naturalKey: القيمة نفسها عالمية — المطلوب وجود الأب فقط.
        if (wireValue == null || wireValue.toString().isEmpty) continue;
        final exists = await _parentKeyExists(
          rule.parentTable,
          rule.parentKeyColumn,
          wireValue,
        );
        if (exists) continue;
        // H6: نقلة غرفة لحجز قائم لغرفة لم تصل بعد لا تُرتد
        // للغرفة القديمة صمتاً (نقلة ضائعة) — تأجيل/حجر حتى
        // تصل الغرفة فيُشفى الصف بحمولته.
        return false; // الأب غير موجود بعد — يُؤجَّل
      }
    }
    return true;
  }

  // ─── Apply change to local Drift DB ─────────────────────────
  ///
  /// ✅ P0-F: إذا كان السجل البعيد أحدث ويسبب تعارضاً مع تعديل محلي معلّق
  /// (لم يُرفع بعد في outbox)، نُطبّق SmartConflictResolver ونكتب النتيجة
  /// المدمجة محلياً + نُعيدها لـ outbox ليتم رفعها للخادم (end-to-end).
  /// قبل هذا الإصلاح، كان السجل المحلي الأحدث يُحتفظ به فقط دون إعادة رفع،
  /// مما يسبب "stale divergence" — الخادم لا يعرف بالقيمة المحلية النهائية.
  ///
  /// ✅ (2026-09-09) العقد الجديد: true = طُبّق (أو سُكت عنه بعذر)،
  /// false = مؤجَّل (علاقة FK بلا أب بعد — يعاد بعد اكتمال السحب)،
  /// ويرمي استثناءً على أخطاء قاعدة البيانات الحقيقية — لا تُبتلع صمتاً.
  /// ✅ (2026-09-25) إصلاح «بطاقات Dashboard لا تتحدث بعد السحب»:
  /// كتابات السحب كلها تمر عبر customStatement (SQL خام) — وdrift لا
  /// يُشعر مراقِبات streams تلقائياً إلا عن كتابات عبر واجهته المولّدة
  /// (insert/update/batch). بدون الإشعار الصريح هنا تبقى التيارات
  /// (watchTotalByHotelDayKey وغيرها) على القيمة القديمة حتى يُعاد
  /// بناء المزوّدات autoDispose عند تنقّل الشاشات — وهو العَرَض المُبلَّغ.
  void _notifyTableTouched(String tableName, UpdateKind kind) {
    final pending = _pendingTableNotifications;
    if (pending != null) {
      // أثناء دورة سحب: تُجمَع وتُبثّ مرة واحدة في النهاية فلا
      // تهتز القوائم مع كل صف مطبَّق.
      pending.add(tableName);
      return;
    }
    _db?.notifyUpdates({TableUpdate(tableName, kind: kind)});
  }

  void _flushTableNotifications() {
    final pending = _pendingTableNotifications;
    _pendingTableNotifications = null;
    if (pending == null || pending.isEmpty || _db == null) return;
    _db!.notifyUpdates({
      for (final table in pending) TableUpdate(table, kind: UpdateKind.update),
    });
  }

  /// تعديل محلي معلّق/فاشل/مدفون لنفس الصف — بوابة السحب تحميه
  /// من الكتابة الصامتة فوقه. blacklist له اسمان على السلك/محلياً.
  Future<OutboxData?> _pendingOutboxEdit(
    String entity,
    String localUuid,
  ) async {
    if (_db == null) return null;
    try {
      final entities = entity == 'blacklist' || entity == 'blacklist_entries'
          ? const ['blacklist', 'blacklist_entries']
          : [entity];
      final dao = OutboxDao(_db!);
      final rows =
          await (dao.select(dao.outbox)
                ..where(
                  (t) =>
                      t.entity.isIn(entities) &
                      t.localUuid.equals(localUuid) &
                      t.processingStatus.isIn(const [
                        'pending',
                        'processing',
                        'failed',
                        'dead',
                      ]),
                )
                ..limit(1))
              .get();
      return rows.isEmpty ? null : rows.first;
    } catch (_) {
      return null;
    }
  }

  Future<bool> _applyChange(
    String entity,
    Map<String, dynamic> record, {
    bool allowQuarantineSkip = true,
  }) async {
    if (_db == null) return true;

    // ✅ devices لا يُسحب أبداً (قرار المالك، تكافؤ Kotlin) —
    // دفاعي ضد Worker أقدم يبثّه؛ التسجيل/FCM عبر REST فقط
    // والصف المحلي القائم لا يُمس.
    if (entity == 'devices') return true;

    // كيان/حمولة فارغة فشل مرئي يُعزل حجراً (تكافؤ Kotlin
    // missing_entity) لا تخطٍّ صامت يبتلع الصف.
    if (record.isEmpty) {
      throw StateError('missing_entity: empty pull record');
    }

    // ✅ deleted_at=0 غياب لا حذفية (صفوف قديمة، تكافؤ Kotlin) —
    // تركه كان يخفي الصف بشرط deleted_at IS NULL فيبدو غير مسحوب.
    record = withoutZeroDeletedAt(record);
    // M: تطبيع version — نص/سالب/ضخم (طابع ms تسرب) لا يكسب
    // LWW للأبد؛ الصالح عدد صحيح صغير موجب.
    if (record.containsKey('version')) {
      final rawVersion = record['version'];
      final parsed = rawVersion is num
          ? rawVersion.toInt()
          : int.tryParse(rawVersion?.toString() ?? '');
      record = Map<String, dynamic>.from(record)
        ..['version'] = (parsed == null || parsed < 0 || parsed > 1000000)
            ? 1
            : parsed;
    }

    // ✅ إصلاح «الحذف لا يصل إلى الأجهزة الأخرى» (مراجعة 2026-09-09 #1):
    // العقد المصحح — tombstone يصل في الدلتا من Worker المصلح ويُطبَّق
    // كحذف ناعم محلي. الحارس القديم كان يتجاهله فلا يتعلم الجهاز حذف
    // جهاز آخر أبداً (تناقض مع عقد deleteRecord الخادمي).
    if (record['deleted_at'] != null) {
      return _applyTombstone(entity, record);
    }

    // ✅ (مواءمة 2026-10-11 مع فرع Android): القائمة السوداء لها جدول
    // محلي مستقل blacklist_entries (entityToTable) فلا تحويل خاص —
    // كان يُحوَّل إلى shift_notes الموسومة created_by='blacklist' قبل
    // أن يُنشأ الجدول المستقل، فلا تصل القائمة السوداء المسحبة لواجهتها.

    final tableName = CloudflareConfig.tableNameFor(entity);
    if (tableName == null) {
      // كيان غير مدعوم مرئي في الحجر (تكافؤ Kotlin
      // unsupported_entity) لا تخطٍّ صامت.
      throw StateError('unsupported_entity: $entity');
    }

    final localUuid = record['local_uuid']?.toString();
    if (localUuid == null || localUuid.isEmpty) {
      throw StateError('missing_local_uuid: $entity');
    }

    final remoteUpdatedAt = epochSecondsOf(record['updated_at']) ?? 0;

    // ✅ (2026-09-09) الجذر (أ): فلترة الأعمدة ضد المخطط المحلي — أي
    // عمود خادمي غريب (sync_timestamp من مخطط D1 القديم وأشباهه)
    // يُسقَط بسجل بدل أن يُسقط الصف كله بـ «no such column» صمتاً.
    final filtered = await _filterToLocalColumns(tableName, record);

    // ✅ (2026-09-09) الجذر (ب) خطوة 1 — ظلّ هوية الخادم: id الصف على
    // D1 يُخزَّن في عمود server_id المحلي (موجود في كل جداول SyncFields)
    // فيصير سجلَّ ترجمة دائماً «D1 id → صف محلي» تعتمده الأبناء.
    final wireId = filtered['id'];
    if (wireId is int &&
        (await _localColumns(tableName)).contains('server_id')) {
      filtered['server_id'] = wireId;
    }

    // اقرأ السجل المحلي كاملاً (للـ conflict resolution)
    final existing = await _db!
        .customSelect(
          'SELECT * FROM $tableName WHERE local_uuid = ?',
          variables: [Variable<String>(localUuid)],
        )
        .getSingleOrNull();
    final existingData = existing == null
        ? null
        : Map<String, dynamic>.from(existing.data);

    // ✅ (2026-09-09) الجذر (ب) خطوة 2 — ترجمة مؤشرات FK الخادمية إلى
    // الهوية المحلية قبل أي مسار كتابة. false = صف جديد بلا أب بعد.
    final relationsResolved = await _resolveForeignKeysForRecord(
      entity: entity,
      record: filtered,
      existing: existingData,
    );
    if (!relationsResolved) {
      // ✅ (مراجعة #2+#16) سجل معزول سابقاً وما زال أبُه مفقوداً —
      // يُتخطى عند وروده في صفحات السحب (لا يُؤجَّل ولا يُفشل الدورة):
      // الحجر سبق أن منحه فرصته العادلة. أما في حلقة شفاء الحجر
      // (allowQuarantineSkip: false) فيجب أن يعيد false ليبقى في الحجر.
      final alreadyQuarantined = _quarantine.isQuarantined(entity, localUuid);
      if (allowQuarantineSkip && alreadyQuarantined) {
        debugPrint(
          '⏭️ Pull: quarantined $entity/$localUuid still unresolvable — '
          'skipped (parent still missing server-side)',
        );
        return true;
      }
      debugPrint(
        '⏸️ Pull: deferred $entity/$localUuid — parent not pulled yet',
      );
      return false;
    }

    if (existing != null) {
      final localData = Map<String, dynamic>.from(existing.data);
      final localId = localData['id'];

      // ✅ LWW تكافؤ Kotlin: last_modified أولاً، التعادل لهيمنة
      // ساعة المتجه ثم version والتعادل الكامل للمحلي، والوارد
      // الأقدم طابعاً يفوز فقط بـversion أعلى (انزياح ساعة).
      final localLastModified = epochSecondsOf(localData['last_modified']) ?? 0;
      final remoteLastModified = epochSecondsOf(record['last_modified']) ?? 0;
      final localVersion = (localData['version'] as num?)?.toInt() ?? 0;
      final remoteVersion = (record['version'] as num?)?.toInt() ?? 0;
      final localVc = localData['vector_clock'];
      final remoteVc = record['vector_clock'];
      final zeroedClock = isZeroedLocalClock(localVc, remoteVc);
      final concurrent =
          !zeroedClock && vectorClocksConcurrent(localVc, remoteVc);

      // تعارض متزامن جوهري يُسجَّل مرئياً ثم يُحسم LWW صفاً كاملاً
      // (تكافؤ Kotlin last_write_wins) — لا دمج حقول ولا enqueue.
      if (concurrent && hasSubstantiveDifference(localData, filtered)) {
        await _upsertConflictRecord(
          entity: entity,
          localUuid: localUuid,
          localPayload: jsonEncode(localData),
          remotePayload: jsonEncode(record),
          resolution: 'last_write_wins',
        );
      }

      final remoteWins =
          zeroedClock ||
          remoteWinsLww(
            localLastModified: localLastModified,
            remoteLastModified: remoteLastModified,
            localVectorClock: localVc,
            remoteVectorClock: remoteVc,
            localVersion: localVersion,
            remoteVersion: remoteVersion,
          );
      if (!remoteWins) {
        _lastApplySkipped = true;
        debugPrint(
          '  ⏭️ $entity/$localUuid: محلي يفوز LWW '
          '(lm $localLastModified >= $remoteLastModified, '
          'v$localVersion >= v$remoteVersion) — تخطي',
        );
        return true;
      }

      // استبدال فوق تعديل محلي غير مسلّم يُسجَّل مرئياً قبل الكتابة
      // (تكافؤ Kotlin pull_overwrite_local_pending) ثم يمضي LWW.
      final pendingEdit = await _pendingOutboxEdit(entity, localUuid);
      if (pendingEdit != null &&
          hasSubstantiveDifference(localData, filtered)) {
        await _upsertConflictRecord(
          entity: entity,
          localUuid: localUuid,
          localPayload: jsonEncode(localData),
          remotePayload: jsonEncode(filtered),
          resolution: 'pull_overwrite_local_pending',
        );
        logError(
          title: 'تعارض سحب فوق تعديل معلّق: $entity',
          message:
              'وصل تعديل خادمي فائز LWW فوق تعديل محلي لم يُرفع بعد '
              '($localUuid) — سُجّل تعارض مرئي بالحمولتين وطُبّق '
              'الوارد صفاً كاملاً.',
          category: ErrorCategory.sync,
          source: 'sync:pull-gate',
          severity: LogLevel.warning,
        );
      }

      // صف كامل: الحقول الغائبة افتراضية عدا الأساسيات/الروابط،
      // وساعة المتجه تُدمج عند التزامن/الساعة المصفّرة.
      final cleanRecord = await _withAbsentDefaults(
        tableName,
        filtered,
        forUpdate: true,
      );
      cleanRecord.remove('id');
      if ((concurrent || zeroedClock) &&
          cleanRecord.containsKey('vector_clock')) {
        cleanRecord['vector_clock'] = mergedVectorClock(localVc, remoteVc);
      }
      final setClauses = cleanRecord.keys.map((c) => '$c = ?').join(', ');
      final values = cleanRecord.values.map(_toDriftValue).toList();
      await _db!.customStatement(
        'UPDATE $tableName SET $setClauses WHERE id = ?',
        [...values, localId],
      );
      _notifyTableTouched(tableName, UpdateKind.update);
      unawaited(
        RemoteChangeNotifier.instance.onRemoteChangeApplied(
          entity: entity,
          record: record,
          op: 'update',
        ),
      );
    } else {
      // ✅ سجل جديد — أدخله
      // ✅ (2026-09-09) إصلاح تجميد السحب (398 ليلة): نسخة خادمية مكررة
      // منطقياً (local_uuid جديد على مفتاح طبيعي موجود محلياً) لا تُدرج —
      // تُدمج بـ LWW في الصف المحلي الموجود. كان INSERT يرمي
      // SqliteException(2067) فيُفشل كل دورة سحب بلا شفاء (المراجعة
      // كانت تُثبّت «لا OR IGNORE» — وهذا مختلف: تعارض هوية محتوى
      // مكرر وليس فقدان بيانات، والصف المحلي واحد يبقى ضماناً).
      final dedupHandled = await _dedupNaturalKeyOnInsert(
        entity: entity,
        tableName: tableName,
        filtered: filtered,
        remoteLastModified: epochSecondsOf(record['last_modified']) ?? 0,
        remoteVersion: (record['version'] as num?)?.toInt() ?? 0,
        remoteVectorClock: record['vector_clock'],
      );
      if (dedupHandled) return true;

      // ✅ (2026-09-09) INSERT صريح بلا OR IGNORE: تجاهل القيود صمتاً
      // كان يعني صفوفاً تضيع بلا أثر. الحقول الغائبة افتراضية
      // (تكافؤ Kotlin) فلا يُعزل صف سليم لعمود NOT NULL غاب وحده.
      final cleanRecord = await _withAbsentDefaults(
        tableName,
        filtered,
        forUpdate: false,
      );
      cleanRecord.remove('id');

      final columns = cleanRecord.keys.join(', ');
      final placeholders = cleanRecord.keys.map((_) => '?').join(', ');
      final values = cleanRecord.values.map(_toDriftValue).toList();
      await _db!.customStatement(
        'INSERT INTO $tableName ($columns) VALUES ($placeholders)',
        values,
      );
      _notifyTableTouched(tableName, UpdateKind.insert);

      // ✅ RemoteChangeNotifier: إشعار بعد apply ناجح
      // (نتحقق من التأثير الفعلي عبر SELECT — INSERT OR IGNORE قد تجاهله)
      final inserted = await _db!
          .customSelect(
            'SELECT 1 FROM $tableName WHERE local_uuid = ? AND updated_at = ?',
            variables: [
              Variable<String>(localUuid),
              Variable<int>(remoteUpdatedAt),
            ],
          )
          .getSingleOrNull();
      if (inserted != null) {
        unawaited(
          RemoteChangeNotifier.instance.onRemoteChangeApplied(
            entity: entity,
            record: record,
            op: 'create',
          ),
        );
      }
    }

    // ✅ النسخة الواردة صارت الأساس المشترك، وسجل dead-letter
    // لهذا الصف (إن وُجد) وصلت نسخته فتُنظَّف تلقائياً.
    await _saveAncestor(entity, localUuid, filtered);
    await _deleteDeadLetterConflictsFor(entity, localUuid);

    // ✅ (مراجعة #2+#16) تطبيق ناجح لسجل كان معزولاً — يُمسح من الحجر
    // (بلا كتابة prefs إلا فعلاً كان في الحجر). عند استدعائه من حلقة
    // شفاء الحجر (allowQuarantineSkip: false) تتولى noteQuarantineHealed
    // إخراجه وحفظ السجل الموحّد.
    if (allowQuarantineSkip) {
      await _quarantine.clear(entity, localUuid);
    }

    // فترات سعر متداخلة وصلت بالمزامنة: تبقى كلها محسوبة
    // (لا فقدان ولا تكرار ولا إسقاط) ويُسجَّل تعارض مرئي
    // واحد لكل زوج متداخل للمراجعة — إعادة السحب لا تكرره.
    if (entity == 'booking_price_adjustments') {
      await _recordOverlappingPricePeriods(localUuid);
    }

    return true;
  }

  /// كشف تداخل فترات تعديل السعر بعد تطبيق صف مسحوب:
  /// نفس الحجز (باتحاد روابط UUID) ونفس النوع والنمط
  /// وفترتان متقاطعتان وكلاهما نشط غير محذوف. التعارض
  /// مرئي فقط — الصفان يبقيان ويُحسبان كما هما.
  Future<void> _recordOverlappingPricePeriods(String appliedUuid) async {
    final db = _db;
    if (db == null) return;
    try {
      final applied = await db
          .customSelect(
            'SELECT * FROM booking_price_adjustments '
            'WHERE local_uuid = ? AND deleted_at IS NULL',
            variables: [Variable<String>(appliedUuid)],
          )
          .getSingleOrNull();
      if (applied == null) return;
      final row = applied.data;
      if (row['is_active'] == 0 || row['is_active'] == false) return;
      final links = <String>{
        if (row['booking_local_uuid'] != null)
          row['booking_local_uuid'].toString(),
        if (row['booking_uuid'] != null) row['booking_uuid'].toString(),
      }..removeWhere((value) => value.isEmpty);
      if (links.isEmpty) return;
      final placeholders = List.filled(links.length, '?').join(', ');
      final others = await db
          .customSelect(
            'SELECT * FROM booking_price_adjustments '
            'WHERE deleted_at IS NULL AND is_active != 0 '
            'AND local_uuid != ? '
            'AND (booking_local_uuid IN ($placeholders) '
            'OR booking_uuid IN ($placeholders))',
            variables: [
              Variable<String>(appliedUuid),
              ...links.map(Variable<String>.new),
              ...links.map(Variable<String>.new),
            ],
          )
          .get();
      String dayOf(Object? value, String fallback) =>
          value?.toString().split('T').first ?? fallback;
      final start = dayOf(row['effective_hotel_day'], '0000-01-01');
      final end = dayOf(row['end_hotel_day'], '9999-12-31');
      String normMode(Object? v) => (v?.toString().trim().isNotEmpty ?? false)
          ? v.toString().trim()
          : 'per_night';
      int normType(Object? v) =>
          v is num ? v.toInt() : int.tryParse(v?.toString() ?? '') ?? -1;
      bool stackAcked(Map<String, Object?> r) =>
          (r['reason']?.toString().contains('[جمع-مقر]') ?? false);
      for (final other in others) {
        final data = other.data;
        if (normType(data['adjustment_type']) !=
                normType(row['adjustment_type']) ||
            normMode(data['adjustment_mode']) !=
                normMode(row['adjustment_mode'])) {
          continue;
        }
        // جمع مُقرّ صراحة من المستخدم ليس تعارضاً يحتاج مراجعة.
        if (stackAcked(row) || stackAcked(data)) continue;
        final otherStart = dayOf(data['effective_hotel_day'], '0000-01-01');
        final otherEnd = dayOf(data['end_hotel_day'], '9999-12-31');
        if (start.compareTo(otherEnd) > 0 || otherStart.compareTo(end) > 0) {
          continue;
        }
        final otherUuid = data['local_uuid']?.toString() ?? '';
        if (otherUuid.isEmpty) continue;
        final pair = [appliedUuid, otherUuid]..sort();
        await _upsertConflictRecord(
          entity: 'booking_price_adjustments',
          localUuid: 'overlap:${pair[0]}:${pair[1]}',
          localPayload: jsonEncode(row),
          remotePayload: jsonEncode(data),
          resolution: 'overlapping_price_periods',
        );
      }
    } catch (e) {
      // كشف التداخل تشخيصي مرئي؛ فشله لا يُفشل تطبيق الصف
      // ولا يجمّد مؤشر السحب، لكنه لا يمر صامتاً.
      debugPrint('⚠️ overlapping price period check failed: $e');
    }
  }

  /// ✅ (2026-09-09) مسبار المفتاح الطبيعي قبل INSERT — إصلاح تجميد
  /// السحب (398 ليلة + 381 مجموعة مكررة مؤكدة على D1).
  ///
  /// صف وارد بـ local_uuid جديد لكن مفتاحه الطبيعي ([naturalUniqueKeys])
  /// موجود محلياً = نسخة مكررة منطقياً لنفس الصف (سطر restore نسخة
  /// احتياطية، أو نسخة خادمية مقابل إعادة بناء محلية origin='auto_fix').
  /// العقد:
  ///  • الوارد أحدث (updated_at) → بياناته تُدمج في الصف المحلي الموجود
  ///    (هويته id/local_uuid/server_id تبقى — الظل يخص نسخته الأصلية).
  ///  • الوارد أقدم أو يساوي → يُتخطى (المحلي الأحدث يفوز).
  ///  • لا صف محلي بالمفتاح → false: يُكمل إلى INSERT الطبيعي.
  ///
  /// يعيد true إذا عولج الصف كنسخة مكررة (تطبيق/تخطٍّ بعذر) — لا INSERT.
  Future<bool> _dedupNaturalKeyOnInsert({
    required String entity,
    required String tableName,
    required Map<String, dynamic> filtered,
    required int remoteLastModified,
    required int remoteVersion,
    required Object? remoteVectorClock,
  }) async {
    final keys = naturalUniqueKeys[entity];
    if (keys == null || keys.isEmpty) return false;

    final keyValues = <Object?>[];
    for (final key in keys) {
      final value = filtered[key];
      if (value == null || value.toString().isEmpty) {
        // مفتاح طبيعي ناقص على السلك — لا مسبار (سيكمل INSERT العادي
        // وسيُحارَب فشله بالمسار الاعتيادي).
        return false;
      }
      keyValues.add(value);
    }

    final whereClause = keys.map((k) => '$k = ?').join(' AND ');
    final existingRow = await _db!
        .customSelect(
          'SELECT id, local_uuid, last_modified, version, vector_clock FROM $tableName WHERE $whereClause LIMIT 1',
          variables: [for (final v in keyValues) Variable(v)],
        )
        .getSingleOrNull();
    if (existingRow == null) return false;

    final localId = existingRow.data['id'];
    final localLastModified =
        epochSecondsOf(existingRow.data['last_modified']) ?? 0;

    if (remoteWinsLww(
      localLastModified: localLastModified,
      remoteLastModified: remoteLastModified,
      localVectorClock: existingRow.data['vector_clock'],
      remoteVectorClock: remoteVectorClock,
      localVersion: (existingRow.data['version'] as num?)?.toInt() ?? 0,
      remoteVersion: remoteVersion,
    )) {
      // LWW: الوارد أحدث — بياناته تُدمج في الصف المحلي. أعمدة الهوية
      // (id/local_uuid/server_id) لا تُمسّ: الهوية المحلية هي المرجع،
      // والظلّ يخص نسخة الصف الأصلية على الخادم.
      final data = Map<String, dynamic>.of(filtered)
        ..remove('id')
        ..remove('local_uuid')
        ..remove('server_id');
      if (data.isNotEmpty) {
        final setClauses = data.keys.map((c) => '$c = ?').join(', ');
        await _db!.customStatement(
          'UPDATE $tableName SET $setClauses WHERE id = ?',
          [...data.values.map(_toDriftValue), localId],
        );
        _notifyTableTouched(tableName, UpdateKind.update);
      }
      debugPrint(
        '  ♻️ $entity: نسخة مكررة منطقياً دُمجت LWW في الصف المحلي '
        '#$localId (wire last_modified=$remoteLastModified > local=$localLastModified)',
      );
    } else {
      debugPrint(
        '  ⏭️ $entity: نسخة مكررة منطقياً أقدم من المحلي — تخطٍّ '
        '(wire last_modified=$remoteLastModified <= local=$localLastModified)',
      );
    }
    // H6: ancestor بعد الدمج الطبيعي — الأساس المشترك للهوية
    // المحلية الباقية وللهوية الواردة معاً، فلا يفقد الدمج
    // الثلاثي القادم قاعدته.
    final existingUuid = existingRow.data['local_uuid']?.toString();
    if (existingUuid != null && existingUuid.isNotEmpty) {
      await _saveAncestor(entity, existingUuid, {
        ...filtered,
        'local_uuid': existingUuid,
      });
    }
    final incomingUuid = filtered['local_uuid']?.toString();
    if (incomingUuid != null && incomingUuid.isNotEmpty) {
      await _saveAncestor(entity, incomingUuid, filtered);
    }
    // ✅ إشعار المستمعين — بيانات الليلة قد تغيّرت بالدمج.
    unawaited(
      RemoteChangeNotifier.instance.onRemoteChangeApplied(
        entity: entity,
        record: filtered,
        op: 'update',
      ),
    );
    return true;
  }

  /// يطبّق دفعة صفوف مسحوبة مع إعادة محاولة المؤجّل بترتيب الآباء.
  ///
  /// تُمرّ الصفوف بثلاث محاولات كحد أقصى: الأولى بترتيب الوصول، وما دُوّن
  /// تأجيله يعاد بترتيب أولوية الآباء (غرفة → حجز → ليلة…) حتى تكتمل
  /// السلسلة (موظف → دورة → دفعة). من لم تُحلّ علاقته بعد المحاولات
  /// يعود في التقرير (unresolvable) وتُفسد الدورة — سياسة «لا نجاح
  /// مع جداول ناقصة» على طرف العميل أيضاً.
  ///
  /// فشل تطبيق أي صف — بما فيه تعارض UNIQUE — يُعزل حجراً فوراً
  /// بحمولته (failedSink، تكافؤ Kotlin) بدل تجميد المؤشر؛ المؤجل
  /// علاقياً وحده يمر بسجل الانتظار. conflictedSink باقٍ لتوافق
  /// الاستدعاءات ولم يعد يُملأ.
  @visibleForTesting
  Future<PullApplyReport> applyPulledRecords(
    List<({String entity, Map<String, dynamic> record})> records,
  ) => _applyPulledRecords(records);

  /// معاملة صفحة سحب واحدة محصّنة ضد قفل SQLite العابر
  /// (تقرير جهاز 2026-12-26: COMMIT فشل بـ«database is locked /
  /// SQL statements in progress» ففشلت الدورة جزئياً):
  /// لمسة كتابة بلا صفوف أول ما داخل المعاملة تحجز قفل الكتابة
  /// قبل أي قراءة، فلا تثبت لقطة قراءة تتقادم بكتابة متزامنة
  /// (حفظ واجهة/ليالٍ تلقائية) ويعجز الـCOMMIT عن ترقيتها —
  /// busy_timeout لا يعالج لقطة قديمة. وإن وقع قفل رغم ذلك
  /// تُعاد الصفحة كاملة بسقف محاولات: التطبيق idempotent
  /// (LWW/dedup/upsert) والمصارف تُرجَع لأطوالها قبل كل إعادة
  /// حتى لا تتكرر صفوف التأجيل/الفشل.
  Future<PullApplyReport> _applyPullPageInTransaction(
    List<({String entity, Map<String, dynamic> record})> records, {
    List<({String entity, Map<String, dynamic> record})>? deferredSink,
    List<({String entity, Map<String, dynamic> record})>? conflictedSink,
    List<({String entity, Map<String, dynamic> record})>? failedSink,
  }) {
    final sinkLengths = <int>[
      deferredSink?.length ?? 0,
      conflictedSink?.length ?? 0,
      failedSink?.length ?? 0,
    ];
    void truncate(
      List<({String entity, Map<String, dynamic> record})>? sink,
      int length,
    ) {
      if (sink != null && sink.length > length) {
        sink.length = length;
      }
    }

    return retryPullPageOnLock(
      () => _db!.transaction(() async {
        await _db!.customStatement(
          'UPDATE sync_remote_meta '
          'SET remote_updated_at_sec = remote_updated_at_sec WHERE 0',
        );
        return _applyPulledRecords(
          records,
          deferredSink: deferredSink,
          conflictedSink: conflictedSink,
          failedSink: failedSink,
        );
      }),
      rollbackSinks: () {
        truncate(deferredSink, sinkLengths[0]);
        truncate(conflictedSink, sinkLengths[1]);
        truncate(failedSink, sinkLengths[2]);
      },
    );
  }

  Future<PullApplyReport> _applyPulledRecords(
    List<({String entity, Map<String, dynamic> record})> records, {
    List<({String entity, Map<String, dynamic> record})>? deferredSink,
    List<({String entity, Map<String, dynamic> record})>? conflictedSink,
    List<({String entity, Map<String, dynamic> record})>? failedSink,
  }) async {
    var applied = 0;
    var skipped = 0;
    final touched = <String>{};
    final errors = <String>[];
    var pending = List.of(records);

    for (var pass = 0; pass < 3 && pending.isNotEmpty; pass++) {
      // ترتيب الخادم كما وصل (تكافؤ Kotlin ingestPage): لا إعادة
      // ترتيب بالأولوية — المؤجل علاقياً يُعاد في المرورات التالية
      // ثم سجل الانتظار الدائم بعد الصفحات (pendingSyncLinks).
      final stillPending = <({String entity, Map<String, dynamic> record})>[];
      for (final item in pending) {
        try {
          _lastApplySkipped = false;
          final ok = await _applyChange(item.entity, item.record);
          if (ok) {
            if (_lastApplySkipped) {
              skipped++;
            } else {
              applied++;
            }
            touched.add(item.entity);
            HotelDayKeyFixService.markTableDirtyFromSync(item.entity);
          } else {
            stillPending.add(item);
          }
        } catch (e) {
          // فشل تطبيق صف بعينه — بما فيه تعارض UNIQUE — يُعزل حجراً
          // فوراً بحمولته (failedSink، تكافؤ Kotlin persistQuarantine)
          // ويظهر في التقرير، ولا يجمّد مؤشر الدورة. المؤجل علاقياً
          // وحده يمر بسجل الانتظار.
          errors.add('${item.entity}/${item.record['local_uuid']}: $e');
          failedSink?.add(item);
        }
      }
      final progressed = stillPending.length < pending.length;
      pending = stillPending;
      if (!progressed) break;
    }

    // ✅ المؤجّل عبر الصفحات: داخل حلقة السحب يُجمَع في sink واحد
    // ويُعاد حلّه بعد اكتمال كل الصفحات (الأب قد يكون في صفحة لاحقة)،
    // فلا يُفشل الصفُّ النظيف دورتَه لمجرد أن أباه لم يصل بعد.
    var unresolvableCount = 0;
    if (deferredSink != null) {
      deferredSink.addAll(pending);
      unresolvableCount = 0;
    } else {
      unresolvableCount = pending.length;
      if (pending.isNotEmpty) {
        final names = [
          for (final item in pending.take(5))
            '${item.entity}/${item.record['local_uuid']}',
        ];
        debugPrint(
          '⏸️ Pull: ${pending.length} record(s) deferred-unresolved: '
          '${names.join(', ')}',
        );
      }
    }

    return PullApplyReport(
      appliedCount: applied,
      skippedCount: skipped,
      deferredCount: unresolvableCount,
      touchedEntities: touched,
      unresolvable: [
        for (final item in pending.take(
          deferredSink == null ? pending.length : 0,
        ))
          '${item.entity}/${item.record['local_uuid']}',
      ],
      errors: errors,
    );
  }

  /// إعادة محاولة الصفوف المؤجلة عبر الصفحات — بعد اكتمال pagination.
  /// يُعاد بترتيب أولوية الآباء حتى محاولتين إضافيتين، ويعيد ما بقي
  /// غير محلول (يُفسد الدورة عند النهاية: تجميد المؤشر بلا full sync).
  ///
  /// فشل التطبيق هنا — بما فيه UNIQUE — يذهب [erroredSink] ليعزل
  /// حجراً فوراً عند المستدعي؛ [conflictedSink] لتوافق الاستدعاءات.
  Future<List<({String entity, Map<String, dynamic> record})>>
  _retryDeferredRecords(
    List<({String entity, Map<String, dynamic> record})> deferred, {
    required void Function(String entity) onApplied,
    required List<String> errors,
    List<({String entity, Map<String, dynamic> record})>? conflictedSink,
    List<({String entity, Map<String, dynamic> record})>? erroredSink,
  }) async {
    var remaining = List.of(deferred);
    for (var pass = 0; pass < 2 && remaining.isNotEmpty; pass++) {
      // بترتيب الوصول الأصلي (ترتيب الخادم) كما في Kotlin
      // retryPendingLinks — لا فرز أولوية.
      final stillPending = <({String entity, Map<String, dynamic> record})>[];
      for (final item in remaining) {
        try {
          final ok = await _applyChange(item.entity, item.record);
          if (ok) {
            onApplied(item.entity);
          } else {
            stillPending.add(item);
          }
        } catch (e) {
          errors.add('${item.entity}/${item.record['local_uuid']}: $e');
          // الصف الفاشل فعلياً — بما فيه UNIQUE — يصل للمستدعي عبر
          // [erroredSink] ليعزل حجراً فوراً (تكافؤ Kotlin)، لا سلّم
          // انتظار؛ المؤجل علاقياً وحده ينتظر.
          erroredSink?.add(item);
        }
      }
      final progressed = stillPending.length < remaining.length;
      remaining = stillPending;
      if (!progressed) break;
    }
    return remaining;
  }

  // ─── تطبيق tombstone + الحجر الصحي + مسح التقارب (مراجعة 2026-09-09) ──

  /// ✅ تطبيق tombstone واردة (تكافؤ Kotlin): حذف ناعم للصف المحلي
  /// المطابق بـlocal_uuid — لكن الحذفية الأقدم من المحلي تُرفض
  /// ويُسجَّل تعارض مرئي، ولا يُمس outbox إطلاقاً (التعديل المعلّق
  /// يحسمه عقد delete-vs-update عند الرفع). تعديل حيّ يخسر أمام
  /// حذفية مطبَّقة يُسجَّل edit_vs_tombstone قبل التطبيق.
  Future<bool> _applyTombstone(
    String entity,
    Map<String, dynamic> record,
  ) async {
    if (_db == null) return true;
    if (entity == 'devices') return true;

    final tableName = CloudflareConfig.tableNameFor(entity);
    if (tableName == null) {
      throw StateError('unsupported_entity: $entity');
    }
    final localUuid = record['local_uuid']?.toString();
    if (localUuid == null || localUuid.isEmpty) {
      throw StateError('missing_local_uuid: $entity');
    }

    final deletedAt = epochSecondsOf(record['deleted_at']) ?? 0;
    final updatedAt = epochSecondsOf(record['updated_at']) ?? deletedAt;
    final remoteVersion = (record['version'] as num?)?.toInt() ?? 0;
    final existing = await _db!
        .customSelect(
          'SELECT * FROM $tableName WHERE local_uuid = ?',
          variables: [Variable<String>(localUuid)],
        )
        .getSingleOrNull();
    if (existing == null) {
      // H2: حذفيّة لصف غائب تُدرج كصف حذفيّة حارس — بلا إدراج
      // كان إحياء/صف حي أقدم يصل لاحقاً (صفحة متأخرة/شفاء حجر)
      // فيُبعث صف حذفه الخادم. الإدراج من حمولة الحذفية نفسها
      // بأعمدة محلية وافتراضيات الغائب؛ FK غير محلول لا يمنع
      // الحارس (الرقمي يُسقط/يُصفَّر افتراضياً).
      final cols = await _localColumns(tableName);
      if (cols.contains('deleted_at')) {
        final filtered = await _filterToLocalColumns(tableName, record);
        final wireId = filtered['id'];
        if (wireId is int && cols.contains('server_id')) {
          filtered['server_id'] = wireId;
        }
        await _resolveForeignKeysForRecord(
          entity: entity,
          record: filtered,
          existing: null,
        );
        final clean = await _withAbsentDefaults(
          tableName,
          filtered,
          forUpdate: false,
        );
        clean.remove('id');
        clean['deleted_at'] = deletedAt;
        final stamp = updatedAt > deletedAt ? updatedAt : deletedAt;
        if (cols.contains('updated_at')) clean['updated_at'] = stamp;
        if (cols.contains('last_modified')) clean['last_modified'] = stamp;
        final columns = clean.keys.join(', ');
        final placeholders = List.filled(clean.length, '?').join(', ');
        await _db!.customStatement(
          'INSERT INTO $tableName ($columns) VALUES ($placeholders)',
          clean.values.map(_toDriftValue).toList(),
        );
        _notifyTableTouched(tableName, UpdateKind.delete);
        debugPrint(
          '🪦 Tombstone guard inserted: $entity/$localUuid '
          'deleted_at=$deletedAt',
        );
      }
      await _quarantine.clear(entity, localUuid);
      return true;
    }
    final localData = Map<String, dynamic>.from(existing.data);
    final localId = localData['id'];
    final zeroedClock = isZeroedLocalClock(
      localData['vector_clock'],
      record['vector_clock'],
    );
    final stale =
        !zeroedClock &&
        isStaleRemoteTombstone(
          localDeletedAt: epochSecondsOf(localData['deleted_at']),
          localLastModified: epochSecondsOf(localData['last_modified']) ?? 0,
          localVersion: (localData['version'] as num?)?.toInt() ?? 0,
          remoteDeletedAt: deletedAt,
          remoteVersion: remoteVersion,
        );
    if (stale) {
      _lastApplySkipped = true;
      // حذفية أقدم تُرفض وتُسجَّل تعارضاً مرئياً — المحلي الأحدث
      // يبقى، وoutbox لا يُمس.
      await _upsertConflictRecord(
        entity: entity,
        localUuid: localUuid,
        localPayload: jsonEncode(localData),
        remotePayload: jsonEncode(record),
        resolution: 'stale_tombstone_rejected',
      );
      debugPrint(
        '  ⏭️ $entity/$localUuid: stale tombstone rejected '
        '(deleted_at=$deletedAt) — conflict recorded',
      );
      return true;
    }

    // تعديل حيّ يخسر أمام الحذف: تزامن ساعتين أو تعديل غير مسلّم
    // يُسجَّل مرئياً قبل التطبيق بدل اختفائه صامتاً.
    if (localData['deleted_at'] == null) {
      final concurrent =
          !zeroedClock &&
          vectorClocksConcurrent(
            localData['vector_clock'],
            record['vector_clock'],
          );
      final pendingEdit = await _pendingOutboxEdit(entity, localUuid);
      if ((concurrent || pendingEdit != null) &&
          hasSubstantiveDifference(localData, record)) {
        await _upsertConflictRecord(
          entity: entity,
          localUuid: localUuid,
          localPayload: jsonEncode(localData),
          remotePayload: jsonEncode(record),
          resolution: 'edit_vs_tombstone',
        );
      }
    }

    final cols = await _localColumns(tableName);
    if (cols.contains('deleted_at')) {
      final hasLastModified = cols.contains('last_modified');
      final stamp = updatedAt > deletedAt ? updatedAt : deletedAt;
      await _db!.customStatement(
        'UPDATE $tableName SET deleted_at = ?, updated_at = ?'
        '${hasLastModified ? ', last_modified = ?' : ''} WHERE id = ?',
        [deletedAt, stamp, if (hasLastModified) stamp, localId],
      );
      _notifyTableTouched(tableName, UpdateKind.delete);
    } else {
      // جدول بلا حذف ناعم — الحذف الوحيد الممكن هو الصلب.
      await _db!.customStatement('DELETE FROM $tableName WHERE id = ?', [
        localId,
      ]);
      _notifyTableTouched(tableName, UpdateKind.delete);
    }
    debugPrint('  🗑️ $entity/$localUuid: remote tombstone applied');
    unawaited(
      RemoteChangeNotifier.instance.onRemoteChangeApplied(
        entity: entity,
        record: record,
        op: 'delete',
      ),
    );
    await _quarantine.clear(entity, localUuid);
    return true;
  }

  // ─── الحجر الصحي للصفوف اليتيمة (مراجعة #2+#16) ──────────────

  /// ✅ (F1 2026-09-22) ختم محلي بعد خسارة تعديل لصالح حذف — عقد
  /// delete-vs-update: الخادم رفض التعديل المعلّق (opStatus:'deleted')
  /// لأن الصف محذوف ناعماً عنده. نُطابق النسخة المحلية بوعي (idempotent:
  /// السيناريو الشائع تكون النسخة المحلية مطموعة سلفاً من السحب) —
  /// بلا supersede لا confirmatory-delete: العملية الخاسرة تُحذف من
  /// outbox فوراً وهي نفسها، وإعادة ختم الخادم تصل عبر الدلتا كالمعتاد.
  Future<void> _tombstoneLocalRowAfterLostEdit({
    required String entity,
    required String localUuid,
  }) async {
    final db = _db;
    if (db == null) return;
    try {
      final tableName = CloudflareConfig.tableNameFor(entity);
      if (tableName == null) return;
      final existing = await db
          .customSelect(
            'SELECT id, deleted_at FROM $tableName WHERE local_uuid = ?',
            variables: [Variable.withString(localUuid)],
          )
          .getSingleOrNull();
      if (existing == null) return; // الصف لم يصل هذا الجهاز قط — لا شيء
      if (existing.data['deleted_at'] != null) {
        debugPrint(
          '  🗑️ $entity/$localUuid: already tombstoned locally — '
          'edit loss acknowledged (delete-vs-update contract)',
        );
        return;
      }
      final nowSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      await db.customStatement(
        'UPDATE $tableName SET deleted_at = ?, updated_at = ? WHERE id = ?',
        [nowSec, nowSec, existing.data['id']],
      );
      _notifyTableTouched(tableName, UpdateKind.delete);
      debugPrint(
        '  🗑️ $entity/$localUuid: local edit lost to deletion — '
        'row tombstoned to match server (delete-vs-update contract)',
      );
    } catch (e) {
      // التطابق النهائي سيأتي من tombstone الدلتا على أي حال —
      // هذا الختم المحلي تسريعٌ للوعي لا شرط للصحة.
      debugPrint('⚠️ post-rejection local tombstone skipped: $e');
    }
  }

  /// ✅ (مراجعة #1) مسح تقارب الحذفيات لمرة واحدة: يجلب كل tombstones
  /// الخادمية عبر نافذة tombstones_only الرخيصة (بترتيب updated_at،
  /// بلا مساس بالمؤشر الرئيسي) ويطبّقها كحذف محلي.
  /// يعيد null عند أي فشل شبكي/خادمي (تُعاد المحاولة في الدورة التالية).
  ///
  /// ✅ إصلاح بطء (تقرير مستخدم: «يتأخر كثيراً أثناء سحب التغييرات»)
  /// — ثلاثة تغييرات مقابل النسخة السابقة:
  /// 1. حجم الصفحة كان [CloudflareConfig.batchSize] (100) — وهو سقف
  ///    دفع outbox وليس حجم صفحة سحب — الآن [CloudflareConfig.deltaPullBatchSize]
  ///    (250): رحلات شبكية أقل، وكل رحلة على الشبكات الضعيفة (النفق
  ///    الاحتياطي في resilient_http_client.dart قد يستغرق حتى 36 ثانية)
  ///    مكلفة جداً لتُهدَر على صفحات صغيرة.
  /// 2. التطبيق كان صفاً بصف عبر `_applyChange` بلا معاملة (commit
  ///    منفصل لكل صف) — الآن دفعة الصفحة كاملة عبر `_applyPulledRecords`
  ///    داخل معاملة واحدة، بنفس نمط الحلقة الرئيسية في `_pullChanges`.
  /// 3. الأهم: كان يبدأ من cursor=0 دائماً عند كل استدعاء (العلم `_done`
  ///    لا يُثبَّت إلا عند اكتمال كامل بلا أي خطأ) — أي فشل شبكي جزئي
  ///    كان يُعيد المسح بالكامل من الصفر في الدورة التالية، فتتكرر نفس
  ///    التكلفة الشبكية الثقيلة عند كل ضغطة «سحب التغييرات» على شبكة غير
  ///    مستقرة إلى الأبد. الآن يُحفَظ المؤشر بعد كل صفحة ناجحة
  ///    ([_kTombstoneSweepCursorKey]) ويُستأنف منه، لا من الصفر.
  Future<int?> _sweepHistoricalTombstones() async {
    if (_db == null || _token == null) return null;
    int handled = 0;
    final prefs = await SharedPreferences.getInstance();
    int cursor = prefs.safeInt(_kTombstoneSweepCursorKey, fallback: 0, min: 0);
    var sweepPages = 0;
    try {
      while (true) {
        // M: سقف صفحات المسح في الدورة — البقية تستأنف من
        // المؤشر المحفوظ دورة قادمة (null = لم يكتمل).
        if (++sweepPages > _maxPullPagesPerCycle) {
          debugPrint('⚠️ tombstone sweep page cap — resumes next cycle');
          return null;
        }
        final http.Response response;
        try {
          response = await _getPullWithRelogin(
            Uri.parse('${CloudflareConfig.workerUrl}/api/sync/pull').replace(
              queryParameters: <String, String>{
                'cursor': cursor.toString(),
                'limit': deltaPullPageSize.toString(),
                'tombstones_only': '1',
                if (_deviceId case final ownDevice? when ownDevice.isNotEmpty)
                  'exclude_device': ownDevice,
              },
            ),
          );
        } catch (e) {
          debugPrint(
            '⚠️ tombstone sweep network failure (resumable from '
            'cursor=$cursor next cycle): $e',
          );
          return null;
        }
        if (response.statusCode != 200) {
          debugPrint(
            '⚠️ tombstone sweep HTTP ${response.statusCode} '
            '(resumable from cursor=$cursor next cycle)',
          );
          return null;
        }
        final data = jsonDecode(response.body) as Map<String, dynamic>;
        final changes = data['changes'] as List? ?? [];

        final batchRecords = <({String entity, Map<String, dynamic> record})>[];
        for (final change in changes) {
          try {
            final record = Map<String, dynamic>.from(change as Map);
            final entity =
                record['_entity'] as String? ?? _detectEntity(record);
            record.remove('_entity');
            if (entity == null) continue;
            batchRecords.add((entity: entity, record: record));
          } catch (e) {
            debugPrint('⚠️ tombstone sweep malformed record: $e');
          }
        }
        if (batchRecords.isNotEmpty) {
          final report = await _applyPullPageInTransaction(
            batchRecords,
            deferredSink: <({String entity, Map<String, dynamic> record})>[],
            conflictedSink: <({String entity, Map<String, dynamic> record})>[],
          );
          handled += report.appliedCount;
          if (report.errors.isNotEmpty) {
            debugPrint(
              '⚠️ tombstone sweep: ${report.errors.length} apply-failure(s) '
              '(best-effort — continuing): ${report.errors.take(2).join(' | ')}',
            );
          }
        }

        // عقد صارم كالمسار الرئيسي: غياب المؤشر/has_more = مسح
        // غير مكتمل يُستأنف لاحقاً، لا اكتمال وهمي.
        final serverCursor = epochSecondsOf(data['cursor']);
        final hasMore = data['has_more'];
        if (serverCursor == null || hasMore is! bool) {
          debugPrint('⚠️ tombstone sweep: malformed page — aborting');
          return null;
        }
        if (serverCursor > cursor) {
          cursor = serverCursor;
          // ✅ إصلاح البطء: احفظ التقدم فوراً — فشل شبكي لاحق يستأنف من
          // هنا بدل إعادة المسح بالكامل من الصفر.
          await prefs.setInt(_kTombstoneSweepCursorKey, cursor);
        } else if (hasMore && changes.isNotEmpty) {
          // حارس تقدم: مؤشر غير متحرك مع صفوف = حلقة لا نهائية محتملة.
          debugPrint('⚠️ tombstone sweep: cursor stalled — aborting');
          return null;
        }
        if (!hasMore || changes.isEmpty) break;
      }
      return handled;
    } catch (e) {
      debugPrint(
        '⚠️ tombstone sweep failed (resumable from cursor=$cursor): $e',
      );
      return null;
    }
  }

  // ─── Detect entity from record fields ───────────────────────

  /// الكيانات التي تؤثر صفوفها المسحوبة على الحقول المشتقة للحجوزات
  /// (الليالي + الإجماليات المخزنة) — تستدعي إعادة بناء بعد السحب.
  static const Set<String> _derivedRefreshEntities = {
    'bookings',
    'booking_nights',
    'payments',
    'debts',
    'booking_notes',
    'price_adjustments',
    'booking_price_adjustments',
    'payment_voids',
  };

  bool _derivedRefreshRunning = false;

  /// إعادة بناء الحقول المشتقة للحجوزات النشطة بعد سحب تغييرات مؤثرة.
  /// enqueueOutbox:false إجبارياً — البيانات المشتقة تُحسب محلياً على كل
  /// جهاز ولا تُرفع للخادم، وإلا سجّرت الأجهزة في حلقة سحب/رفع لا نهائية.
  /// يجمع UUID الحجز المتأثر من صف مسحوب (تكافؤ جمع Kotlin في
  /// SyncIngestorRegistry): الحجز نفسه بـlocal_uuid، وأبناؤه بحقل
  /// ربط UUID أياً كانت صيغته على السلك.
  static void _collectAffectedBooking(
    Set<String> into,
    String entity,
    Map<String, dynamic> record,
  ) {
    if (!_derivedRefreshEntities.contains(entity)) return;
    final uuid = entity == 'bookings'
        ? record['local_uuid']
        : record['booking_uuid'] ??
              record['bookingUuidCache'] ??
              record['booking_uuid_cache'] ??
              record['target_uuid'];
    final value = uuid?.toString().trim() ?? '';
    if (value.isNotEmpty) into.add(value);
  }

  Future<void> _refreshDerivedAfterPull([
    Set<String> affectedBookingUuids = const {},
  ]) async {
    if (_db == null || _derivedRefreshRunning) return;
    _derivedRefreshRunning = true;
    try {
      final service = BookingDerivedFieldsService(_db!);
      // H7: السحب لا يرقّي «مؤقت» (promoteProvisional=false
      // كKotlin) — الترقية قرار مسار محلي/زمني لا أثر سحب.
      var refreshed = await service.refreshAllActiveBookings(
        enqueueOutbox: false,
        promoteProvisional: false,
      );
      if (affectedBookingUuids.isNotEmpty) {
        refreshed += await service.refreshAffectedBookings(
          affectedBookingUuids,
        );
      }
      debugPrint('🔄 Derived refresh after pull: $refreshed bookings rebuilt');
    } catch (e) {
      debugPrint('⚠️ Derived refresh after pull failed: $e');
    } finally {
      _derivedRefreshRunning = false;
    }
  }

  // ─── Detect entity from record fields ───────────────────────
  // يحاول تحديد نوع الجدول من حقول السجل المستلم من D1
  String? _detectEntity(Map<String, dynamic> record) {
    // Core entities
    if (record.containsKey('room_number') && record.containsKey('price')) {
      return 'rooms';
    }
    if (record.containsKey('guest_name') &&
        record.containsKey('checkin_date')) {
      return 'bookings';
    }
    if (record.containsKey('amount') && record.containsKey('payment_method')) {
      return 'payments';
    }
    if (record.containsKey('expense_type') &&
        record.containsKey('description')) {
      return 'expenses';
    }
    if (record.containsKey('basic_salary') && record.containsKey('position')) {
      return 'employees';
    }
    if (record.containsKey('debt_reason') &&
        record.containsKey('remaining_amount')) {
      return 'debts';
    }

    // Booking-related
    if (record.containsKey('final_rate') &&
        record.containsKey('hotel_day_key')) {
      return 'booking_nights';
    }
    if (record.containsKey('adjustment_type') &&
        record.containsKey('effective_hotel_day')) {
      return 'booking_price_adjustments';
    }
    if (record.containsKey('note_text') && record.containsKey('alert_type')) {
      return 'booking_notes';
    }
    if (record.containsKey('guest_name') && record.containsKey('id_number')) {
      return 'guest_infos';
    }

    // Shift & cash
    if (record.containsKey('shift_date') && record.containsKey('is_read')) {
      return 'shift_notes';
    }
    if (record.containsKey('transaction_type') &&
        record.containsKey('transaction_time')) {
      return 'cash_transactions';
    }

    // Salary
    if (record.containsKey('cycle_key') &&
        record.containsKey('expected_amount')) {
      return 'salary_cycles';
    }
    if (record.containsKey('payment_date_iso') &&
        record.containsKey('cycle_id')) {
      return 'salary_payments';
    }
    if (record.containsKey('withdrawal_type') && record.containsKey('amount')) {
      return 'salary_withdrawals';
    }
    if (record.containsKey('previous_cycle_start') &&
        record.containsKey('new_cycle_start')) {
      return 'salary_carry_over_logs';
    }

    // Adjustments & audit
    if (record.containsKey('target_type') &&
        record.containsKey('target_uuid')) {
      return 'price_adjustments';
    }
    if (record.containsKey('operation_type') &&
        record.containsKey('entity_type')) {
      return 'audit_logs';
    }
    if (record.containsKey('void_reason') && record.containsKey('voided_by')) {
      return 'payment_voids';
    }

    // inventory_items — minimum_quantity لا يوجد في أي جدول متزامن آخر
    // (local_db.dart:1032 — InventoryItems فقط).
    if (record.containsKey('minimum_quantity')) {
      return 'inventory_items';
    }

    // inventory_transactions — movement_type + balance_after فريدان معاً
    // (local_db.dart:1046-1048 — لا يملكهما payments ولا salary_withdrawals
    // اللذان يستخدمان amount/withdrawal_type).
    if (record.containsKey('movement_type') &&
        record.containsKey('balance_after')) {
      return 'inventory_transactions';
    }

    // devices — device_name لا يوجد إلا في جدول devices
    // (local_db.dart:1135 — الكيانات الأخرى تستخدم name/guest_name/username).
    if (record.containsKey('device_name')) {
      return 'devices';
    }

    // blacklist — reported_by لا يوجد إلا في صفوف القائمة السوداء
    // (جدول blacklist في D1 — يهبط في blacklist_entries محلياً).
    if (record.containsKey('reported_by')) {
      return 'blacklist';
    }

    // app_users — حسابات مستخدمي التطبيق (كيان النطاق الافتراضي
    // 2026-09-05). الثنائي username + credentials_version فريد؛ لا
    // جدول آخر متزامن يملك عمود username.
    if (record.containsKey('username') &&
        record.containsKey('credentials_version')) {
      return 'app_users';
    }

    // hotel_day_ledger: total_income+bookings_processed فريدان.
    if (record.containsKey('total_income') &&
        record.containsKey('bookings_processed')) {
      return 'hotel_day_ledger';
    }
    // custom_list_items: list_key+sort_order.
    if (record.containsKey('list_key') && record.containsKey('sort_order')) {
      return 'custom_list_items';
    }
    // blacklist_entries: name+active+added_date بلا reported_by
    // (reported_by أعلاه يلتقط blacklist الخادمية أولاً).
    if (record.containsKey('added_date') &&
        record.containsKey('national_id') &&
        record.containsKey('active')) {
      return 'blacklist';
    }

    return null;
  }

  // ─── Convert value for Drift ────────────────────────────────
  dynamic _toDriftValue(dynamic value) {
    if (value == null) return null;
    if (value is bool) {
      return value ? 1 : 0;
    }
    if (value is List || value is Map) {
      return jsonEncode(value);
    }
    return value;
  }

  // ─── Auto Sync ──────────────────────────────────────────────
  Timer? _autoSyncRetryTimer;

  void startAutoSync({Duration interval = const Duration(minutes: 15)}) {
    _autoSyncTimer?.cancel();
    _autoSyncTimer = Timer.periodic(interval, (_) {
      // دوري صامت دائماً؛ فشله يعيد الجدولة بعد دقيقة بدل
      // انتظار الفترة الكاملة (رفع دوري لا يتعطل ربع ساعة).
      unawaited(
        sync(deltaOnly: true, silent: true)
            .then((result) {
              if (!result.isSuccess) {
                _autoSyncRetryTimer?.cancel();
                _autoSyncRetryTimer = Timer(const Duration(minutes: 1), () {
                  unawaited(sync(deltaOnly: true, silent: true));
                });
              }
              return result;
            })
            .catchError((Object e) {
              debugPrint('⚠️ Auto-sync error: $e');
              _autoSyncRetryTimer?.cancel();
              _autoSyncRetryTimer = Timer(const Duration(minutes: 1), () {
                unawaited(sync(deltaOnly: true, silent: true));
              });
              return SyncResult(
                status: SyncStatus.failed,
                timestamp: DateTime.now(),
                duration: Duration.zero,
                errorMessage: e.toString(),
              );
            }),
      );
    });
    debugPrint('⏰ Auto-sync started: every ${interval.inMinutes} minutes');
  }

  void stopAutoSync() {
    _autoSyncTimer?.cancel();
    _autoSyncTimer = null;
    _autoSyncRetryTimer?.cancel();
    _autoSyncRetryTimer = null;
  }

  /// ✅ (2026-09-06) هل مؤقّت المزامنة التلقائية نشط الآن؟
  /// يُستخدم في بطاقة «بيانات الاتصال التلقائي مع Cloudflare» لعرض
  /// حالة المحرك الفعلية (لا نية الإعداد المخزّنة فقط).
  bool get isAutoSyncRunning => _autoSyncTimer != null;

  // ─── Reset / Clear ──────────────────────────────────────────
  void reset() {
    _token = null;
    _deviceId = null;
    _lastError = null;
    _currentStatus = SyncStatus.idle;
    _lastLazyInitAttempt = null;
  }

  Future<void> resetSyncState() async {
    // ✅ (2026-09-05) كانت تكتفي بضبط الحالة الظاهرة بينما الرسالة
    // تعرض «تم إعادة تعيين مؤشر المزامنة المحلي فقط» — كذب. الآن
    // تُصفّر cursor السحب وعلامة full-sync فعلياً (نفس clearHistory +
    // مسح التخزين) فيبدأ السحب التالي من الصفر — «البدء من جديد».
    _currentStatus = SyncStatus.idle;
    _lastError = null;
    _statusController.add(SyncStatus.idle);
    clearHistory();
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove('cf_last_pull_cursor');
      await prefs.remove(_kFullSyncCompletedKey);
      debugPrint('🔄 resetSyncState: cursor + fullSync flag cleared');
    } catch (e) {
      debugPrint('⚠️ resetSyncState prefs clear failed: $e');
    }
  }

  /// يعيد ربط المدير بنسخة جديدة بعد إغلاق/حذف/إعادة فتح قاعدة محلية.
  /// لا يمسح بيانات Cloudflare؛ يجبر المزامنة التالية على بدء دلتا جديدة.
  void reattachDatabase(AppDatabase database) {
    _db = database;
    _localColumnsCache.clear();
    _localColumnInfoCache.clear();
    _failedCollectionsInLastSync.clear();
    _isFullSyncInProgress = false;
    _fullSyncRemainingPages = 0;
    _lastLazyInitAttempt = null;
  }

  /// إعادة تعيين cursor — يُجبر الـ pull التالي على جلب كل البيانات (full sync).
  /// يستخدم عند: تبديل الجهاز، استعادة backup، إصلاح تعارضات.
  ///
  /// ✅ P0-B: يُعيد أيضاً تعيين علامة "full sync مكتملة" لتجبر الجهاز على
  /// إعادة full sync كامل قبل العودة لـ delta mode.
  void clearHistory() {
    _lastPullCursor = 0;
    _fullSyncCompleted = false;
    _failedCollectionsInLastSync.clear();
    debugPrint('🔄 Sync cursor reset — next pull will be full sync');
  }

  /// مزامنة كاملة (full sync) — يعيد تعيين cursor ثم ينفذ pull حتى exhaustion.
  /// يستخدم عند: تبديل الجهاز، استعادة backup، مشاكل في البيانات.
  ///
  /// ✅ P0-B: بعد اكتمال full sync بنجاح، تُضبط علامة _fullSyncCompleted=true
  /// تلقائياً داخل _pullChanges() عند الوصول لـ exhaustion بدون أخطاء.
  /// إذا فشلت full sync جزئياً، تبقى العلامة false ويُعاد المحاولة في
  /// الـ sync التالي تلقائياً (لأن _pullChanges سيرى wasFullSync=true).
  Future<SyncResult> fullSync({bool push = false}) async {
    // H4: كل شيء داخل قفل sync — البوابة ثم التصفير بعد الرفع
    // (إن طُلب) داخل _syncUnlocked؛ لا تصفير خارج القفل أبداً.
    return sync(push: push, fullReset: true);
  }

  // ─── Push all local data ────────────────────────────────────
  // ✅ توافق Drop-in (perf google_drive_backup_service يستدعيها
  // بـ skipDeleted ويتوقع Map<String,int> فيه 'errors'): الرفع
  // الفعلي للبيانات يجري عبر outbox/push العادي — هذه الدالة
  // للتوافق وتُرجع صفراً لكل جدول.
  Future<Map<String, int>> pushAllLocalDataToAppwrite({
    bool skipDeleted = false,
  }) async {
    debugPrint(
      '⚠️ pushAllLocalDataToAppwrite: cloudflare path uses outbox push — '
      'returning zeroed stats (skipDeleted: $skipDeleted)',
    );
    return const <String, int>{'errors': 0};
  }

  /// ✅ توافق Drop-in (perf google_drive_login_screen / appwrite_settings
  /// يستدعيها ويتوقع Future<bool>): سحب كامل — نفس sync(pull: true)
  /// بلا رفع؛ نجاحها = لا فشل جزئي.
  Future<bool> pullAllDataWithDisabledFK() async {
    final result = await fullSync();
    return result.isSuccess;
  }

  /// ✅ توافق Drop-in (perf providers تسجّل ref.onDispose(manager.dispose)).
  /// singleton مشترك — لا يُغلق _statusController (broadcast stream
  /// مستهلك من شاشات أخرى)؛ تنظيف محدود فقط.
  void dispose() {
    _autoSyncTimer?.cancel();
    _autoSyncTimer = null;
  }

  /// ✅ (2026-09-05) الأجهزة المسجلة — تُقرأ الآن من جدول devices المحلي
  /// (landing zone السحب — تُغذّى من D1 عبر pull) بدل القائمة الفارغة؛
  /// الشاشة مبنية على D1 عبر المزامنة كما تنص الخطة المعلقة سابقاً.
  Future<List<AppwriteDevice>> getRegisteredDevices() async {
    final db = _db;
    if (db == null) return const <AppwriteDevice>[];
    try {
      final rows = await db
          .customSelect(
            'SELECT * FROM devices WHERE deleted_at IS NULL '
            'ORDER BY COALESCE(last_active, updated_at) DESC',
          )
          .get();
      DateTime? epochToDateTime(dynamic v) {
        if (v is int && v > 0) {
          return DateTime.fromMillisecondsSinceEpoch(v * 1000);
        }
        return null;
      }

      DateTime? isoToDateTime(dynamic v) {
        if (v is String && v.isNotEmpty) return DateTime.tryParse(v);
        return null;
      }

      return rows.map((r) {
        final d = r.data;
        return AppwriteDevice(
          id: (d['device_id'] as String?) ?? '',
          deviceName: (d['device_name'] as String?) ?? '',
          deviceModel: (d['device_model'] as String?) ?? '',
          osVersion: (d['os_version'] as String?) ?? '',
          lastSeen: isoToDateTime(d['last_seen']) ?? DateTime.now(),
          lastActive: epochToDateTime(d['last_active']),
          status: (d['status'] as String?) ?? 'active',
          createdAt: epochToDateTime(d['created_at']) ?? DateTime.now(),
          updatedAt: epochToDateTime(d['updated_at']) ?? DateTime.now(),
          version: (d['version'] as int?) ?? 1,
          origin: d['origin'] as String?,
          localUuid: d['local_uuid'] as String?,
        );
      }).toList();
    } catch (e) {
      debugPrint('⚠️ getRegisteredDevices failed: $e');
      return const <AppwriteDevice>[];
    }
  }

  // ─── Device ID generation ───────────────────────────────────
  String _generateDeviceId() {
    final now = DateTime.now().millisecondsSinceEpoch;
    return 'cf_dev_${now.toRadixString(36)}';
  }

  // ─── Audit log (stub — same interface as AppwriteSyncManager) ─
  final List<Map<String, dynamic>> _auditLog = [];
  List<Map<String, dynamic>> get auditLog => List.unmodifiable(_auditLog);

  void logToAudit({
    required String userMessage,
    required String aiResponse,
    required String executionResult,
    required bool wasConfirmed,
    String? commandType,
    String? commandDescription,
  }) {
    _auditLog.add({
      'id': DateTime.now().millisecondsSinceEpoch.toString(),
      'userMessage': userMessage,
      'aiResponse': aiResponse,
      'executionResult': executionResult,
      'wasConfirmed': wasConfirmed,
      'commandType': commandType,
      'commandDescription': commandDescription,
      'timestamp': DateTime.now().toIso8601String(),
    });
    if (_auditLog.length > 100) _auditLog.removeAt(0);
  }

  void clearAuditLog() => _auditLog.clear();

  // ─── Stubs for methods called by existing screens ──────────

  /// ✅ (2026-09-06) عقد صادق لزر «رفع التغييرات» في dashboard.
  ///
  /// سابقاً: `sync(pull: false).then((r) => r.recordsPushed)` — كانت تُسقط
  /// `SyncResult.status` بالكامل، فأي فشل (شبكة :723-751، non-200 :753-779،
  /// kill switch :502-510، تعطيل محلي :515-526، غير مهيأ :541-548، دورة
  /// جارية :551-559) كان يُترجم عند المستدعي إلى نجاح مع 0 سجل، لأن
  /// `pushedCount >= 0` صادق دائماً (dashboard_sync_button.dart:536).
  /// النتيجة الإنتاجية: snackbar أخضر «✅ تم رفع التغييرات بنجاح!» بينما
  /// الـ outbox ما زال ممتلئاً — تضليل بنفس نمط pushAllLocalData المُصلح
  /// أعلاه (2026-09-05).
  ///
  /// الآن: ترمي [StateError] عند أي حالة غير `success`، وتُرجع العدد
  /// عند نجاح فعلي فقط. المستدعي dashboard_sync_button يلتقط الاستثناء
  /// في try/catch لكل هدف (:539-546) فيُظهر snackbar أحمر مع «إعادة».
  Future<int> pushLocalChanges({bool forceRetry = true}) async {
    // ✅ (2026-09-13) forcePull: الرفع اليدوي طلب مستخدم صريح — يتجاوز
    // تبريد الدخول الكسول في sync() فيجرّب admin/admin المدمجة فوراً
    // بدل StateError('Not initialized') رغم أن الشبكة سليمة (نفس عقد
    // زر السحب اليدوي forcePull: true).
    final r = await sync(pull: false, forcePull: true, forceRetry: forceRetry);
    if (r.status != SyncStatus.success) {
      throw StateError(r.errorMessage ?? 'Push failed (${r.status.name})');
    }
    return r.recordsPushed;
  }

  /// ✅ (2026-09-05) كانت تُرجع 0 دائماً (stub) بينما زر «بدء الرفع»
  /// في الإعدادات يعرض «تم رفع البيانات بنجاح» دون رفع أي شيء —
  /// تضليل إنتاجي. الآن تنفّذ الرفع الفعلي عبر outbox push (نفس
  /// مسار pushLocalChanges) وتعيد عدد السجلات المرفوعة، وترمي
  /// استثناء عند فشل الدورة ليُظهره try/catch الشاشة بدل نجاح زائف.
  Future<int> pushAllLocalData() async {
    final r = await sync(pull: false);
    if (r.status == SyncStatus.failed) {
      throw StateError(r.errorMessage ?? 'Push failed');
    }
    return r.recordsPushed;
  }

  Future<void> pushAllEntities() async {}

  /// ✅ (2026-09-05) إحصائيات حقيقية بدل {} — عدادات دورات المدير
  /// (تعيش في SharedPreferences) + عدّ Outbox الفعلي (المعلّق
  /// غير المسلَّم + الفاشل). المفاتيح هي نفسها التي تقرأها
  /// شاشات الإحصائيات (appwrite_settings_screen، appwrite_sync_stats_screen).
  Future<Map<String, dynamic>> getSyncStatistics() async {
    final stats = <String, dynamic>{
      'totalSyncs': _statTotalSyncs,
      'successfulSyncs': _statSuccessfulSyncs,
      'failedSyncs': _statFailedSyncs,
      'totalRecordsPushed': _statTotalPushed,
      'totalRecordsPulled': _statTotalPulled,
      'totalConflicts': 0,
      'successRate': _statTotalSyncs == 0
          ? 0.0
          : _statSuccessfulSyncs / _statTotalSyncs,
      'lastSyncTime': _statLastSyncTime?.toIso8601String(),
      'outboxCount': 0,
      'fullSyncCompleted': _fullSyncCompleted,
      'lastError': _lastError,
    };
    final db = _db;
    if (db != null) {
      try {
        final pending = await OutboxDao(
          db,
        ).countUndeliveredToPrimary(sources: const ['local']);
        stats['outboxCount'] = pending;
      } catch (e) {
        debugPrint('⚠️ getSyncStatistics outbox count failed: $e');
      }
    }
    return stats;
  }

  /// تحميل عدادات الإحصائيات المحفوظة — يُستدعى من initialize().
  Future<void> _loadSyncStats() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.safeString(_kSyncStatsKey);
      if (raw == null) return;
      final map = jsonDecode(raw) as Map<String, dynamic>;
      _statTotalSyncs = (map['totalSyncs'] as num?)?.toInt() ?? 0;
      _statSuccessfulSyncs = (map['successfulSyncs'] as num?)?.toInt() ?? 0;
      _statFailedSyncs = (map['failedSyncs'] as num?)?.toInt() ?? 0;
      _statTotalPushed = (map['totalPushed'] as num?)?.toInt() ?? 0;
      _statTotalPulled = (map['totalPulled'] as num?)?.toInt() ?? 0;
      final lastMs = (map['lastSyncMs'] as num?)?.toInt();
      _statLastSyncTime = lastMs == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch(lastMs);
    } catch (e) {
      debugPrint('⚠️ _loadSyncStats failed: $e');
    }
  }

  /// تسجيل نتيجة دورة مزامنة مكتملة وحفظها.
  Future<void> _recordSyncOutcome({
    required bool success,
    required int pushed,
    required int pulled,
    required DateTime startedAt,
  }) async {
    _statTotalSyncs++;
    if (success) {
      _statSuccessfulSyncs++;
    } else {
      _statFailedSyncs++;
    }
    _statTotalPushed += pushed;
    _statTotalPulled += pulled;
    _statLastSyncTime = startedAt;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        _kSyncStatsKey,
        jsonEncode(<String, dynamic>{
          'totalSyncs': _statTotalSyncs,
          'successfulSyncs': _statSuccessfulSyncs,
          'failedSyncs': _statFailedSyncs,
          'totalPushed': _statTotalPushed,
          'totalPulled': _statTotalPulled,
          'lastSyncMs': startedAt.millisecondsSinceEpoch,
        }),
      );
    } catch (e) {
      debugPrint('⚠️ _recordSyncOutcome persist failed: $e');
    }
  }

  Future<void> reinitializeAfterConfigChange() async {
    await initialize(forceRetry: true);
  }

  // ─── Pull remote changes (delta) — used by UnifiedSyncOrchestrator ──
  Future<bool> pullRemoteChanges() async {
    final result = await sync();
    return result.isSuccess;
  }

  // ─── Pull ALL remote data — used by appwrite_settings_screen ──
  // ✅ توافق Drop-in: perf screen يتوقع Future<bool>.
  Future<bool> pullAllRemoteData() async {
    final result = await fullSync();
    return result.isSuccess;
  }

  /// ✅ توافق Drop-in (perf auth_local_store يستخدم manager.outboxDao
  /// لدمج app_users من النسخ الاحتياطية): الوصول لـ OutboxDao على نفس
  /// قاعدة drift الخاصة بالمدير.
  OutboxDao get outboxDao => OutboxDao(_db!);

  // AppwriteService compatibility (some files pass this)
  dynamic get appwriteService => null;

  /// ✅ المرحلة 3: مدخل السحب المُشغَّل من Realtime (عقد RemoteChangePull).
  ///
  /// - delta-only حصراً: لا يبدأ Full Sync أبداً من حدث realtime.
  /// - حارس re-entrancy (P0-I): sync() نفسه محمي، لكن نتجنب هنا
  ///   إهدار دورة على "already in progress".
  /// - push أولاً ثم pull داخل sync() — الترتيب يضمن أن التغييرات
  ///   المحلية المعلّقة تُرفع قبل الاستماع للبعيدة (نفس عقد Outbox).
  Future<bool> realtimeTriggeredPull({bool forcePull = false}) async {
    if (_syncInProgress) {
      debugPrint('⏭️ Realtime pull skipped — sync already in progress');
      return false;
    }
    // Delta pull فقط: الرفع الفوري مسؤولية AutoOutboxSyncWatcher،
    // ولا يجوز لمسار السحب التفاضلي أن يبدأ Full Sync أو يرفع بيانات.
    final result = await sync(
      push: false,
      forcePull: forcePull,
      deltaOnly: true,
    );
    return result.isSuccess;
  }
}

// ═══ Backward compatibility aliases ═══════════════════════════
// All files that imported AppwriteSyncManager will get these aliases
// No need to change any imports or references in existing code.

typedef AppwriteSyncManager = CloudflareSyncManager;
typedef AppwriteRealtimeSync = CloudflareRealtimeSync;
