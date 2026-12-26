// ══════════════════════════════════════════════════════════════════
//  payload_normalizer.dart — Cloudflare D1 wire contract normalizer
//
//  AUDIT 2026-09-05 (FIELD_TYPE_MATCH_AUDIT): the worker accepts ONLY
//  snake_case payload keys — it filters them against the actual D1
//  columns via PRAGMA table_info (worker/src/database.ts:346) with NO
//  camelCase→snake conversion, and resolves record identity through
//  data.local_uuid (worker/src/sync.ts:60 requireEntityId).
//
//  Outbox payloads, however, were historically built for Appwrite
//  documents (camelCase via toJsonForSource(Source.appwrite) or manual
//  camel maps) — those keys were silently dropped on push: creates
//  became empty rows with random uuids, updates matched nothing.
//
//  This normalizer enforces the contract at the single push boundary
//  (CloudflareSyncManager._pushBatch):
//    1. top-level keys camelCase → snake_case (idempotent),
//    2. Dart bool → INTEGER (0/1) — D1 rejects JS booleans on bind,
//    3. identity: outbox.local_uuid injected when the payload lacks it
//       (thin soft-delete payloads like {'id': 42} — requireEntityId
//       rejects numeric ids),
//    4. vector clock: carried from the entity row (the authoritative
//       clock lives there — OutboxDao._bumpVectorClockForLocalWrite
//       updates the TABLE, not the payload).
//
//  Values are passed through verbatim: JSON strings and nested lists
//  are DATA (e.g. applied_adjustments_json) whose inner camelCase keys
//  must be preserved — only column names are normalized.
// ══════════════════════════════════════════════════════════════════

import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../local_db.dart';
import 'sync_closure_policy.dart'
    show
        actorPayloadKey,
        basePayloadKey,
        bookingComputedWireFields,
        isClearableOnUpdate,
        isTruthySyncMarker,
        nonColumnWireFields,
        PushActor,
        uploadBookingTotalsKey,
        wireFieldAliases,
        wireFieldMirrors;
import 'wire_field_parity.dart' show applyLocalFieldMirrors;

class PayloadNormalizer {
  PayloadNormalizer._();

  static final RegExp _camelBoundary = RegExp('([a-z0-9])([A-Z])');
  static final RegExp _hasUpper = RegExp('[A-Z]');

  /// camelCase → snake_case, idempotent for keys already snake_case.
  ///
  /// localUuid → local_uuid, hotelDayKey → hotel_day_key,
  /// idempotencyKey → idempotency_key, local_uuid → local_uuid.
  ///
  /// الحد يوضع بين صغير/رقم وكبير فقط — `employeeId` يعطي `employee_id`
  /// (وليس `employee_i_d`) لأن I في Id يليها صغير، والقاعدة
  /// `([a-z0-9])([A-Z])` تلتقط المفصل الصحيح بين الكلمات.
  static String toSnakeCase(String key) {
    // Already normalized (no uppercase) — common case, return as-is.
    if (!_hasUpper.hasMatch(key)) return key;
    return key
        .replaceAllMapped(_camelBoundary, (m) => '${m.group(1)}_${m.group(2)}')
        .toLowerCase();
  }

  /// Normalizes an outbox payload map to the D1 wire contract.
  ///
  /// Returns a NEW map; the input is not mutated. Top-level only —
  /// nested values are data payloads, not column names (see header).
  static Map<String, dynamic> normalize(Map<String, dynamic> payload) {
    final out = <String, dynamic>{};
    payload.forEach((key, value) {
      out[toSnakeCase(key)] = _normalizeValue(value);
    });
    // ✅ تكافؤ `SyncEpochs.normalizeOutgoingEpochFields` (أندرويد): وحدة
    // الطوابع تُطبَّق عند نقطة الدفع نفسها، بعد توحيد الأسماء والأنواع.
    normalizeEpochFields(out);
    return out;
  }

  /// أعمدة الطابع الستة على السلك — نظير `SyncEpochs.WIRE_EPOCH_FIELDS`
  /// في أندرويد بنفس الأسماء.
  static const Set<String> wireEpochFields = {
    'created_at',
    'updated_at',
    'deleted_at',
    'last_modified',
    'created_at_epoch',
    'last_modified_epoch',
  };

  /// العتبة الفاصلة بين الثواني والميلي — `SyncEpochs.MILLIS_THRESHOLD`
  /// و`Database.MS_TIMESTAMP_THRESHOLD` في الطرفين: 1e11.
  static const int millisThreshold = 100000000000;

  /// يحوّل أي طابع ميلي في [wireEpochFields] إلى ثوانٍ (÷1000).
  ///
  /// لماذا: الـWorker ينسخ `last_modified` الوارد حرفياً (`createRecord`)
  /// ويقارنه عندنا وعند بقية الأجهزة بثوانيها — طابع ميلي يُخزَّن كما هو
  /// فيربح «الأحدث يفوز» على كل جهاز بلا سبب زمني حقيقي.
  ///
  /// ما لا يُلمس: القيم ≤ 1e11، والغائبة، والنصوص غير الرقمية —
  /// لا نُخمّن مكان غياب معلومة (سلوك `isMillisLike` نفسه).
  static void normalizeEpochFields(Map<String, dynamic> data) {
    for (final field in wireEpochFields) {
      final raw = data[field];
      final int? asInt = switch (raw) {
        final int v => v,
        final double v => v.truncate(),
        final String v => int.tryParse(v.trim()),
        _ => null,
      };
      if (asInt == null || asInt <= millisThreshold) continue;
      data[field] = asInt ~/ 1000;
    }
  }

  /// bool → int (D1/SQLite INTEGER affinity; Workers D1 rejects booleans).
  /// Every other value passes through untouched.
  static Object? _normalizeValue(Object? value) {
    if (value is bool) return value ? 1 : 0;
    return value;
  }
}

/// Signature of the entity-row vector-clock resolver — implemented by
/// CloudflareSyncManager against the local Drift database.
typedef RowVectorClockResolver =
    Future<String?> Function(String entity, String localUuid);

/// Builds ONE worker push operation from an outbox item, enforcing the
/// D1 wire contract (see file header). Used by _pushBatch; exposed for
/// the contract guard tests that run real DAO/repository producers.
Future<Map<String, dynamic>> buildPushOperation(
  OutboxData item, {
  required RowVectorClockResolver resolveRowVectorClock,
  String? deviceId,
}) async {
  final decodedPayload = jsonDecode(item.payload);
  if (decodedPayload is! Map<String, dynamic>) {
    // حمولة ليست كائن JSON: صف فاسد يعزله المستدعي dead-letter
    // بدل أن يُفشل بناء دفعة الرفع كلها.
    throw const FormatException(
      'حمولة الرفع تالفة (ليست كائن JSON) — يُعزل الصف للمراجعة اليدوية',
    );
  }
  final rawPayload = decodedPayload;
  // ✅ عقد actor (تكافؤ Kotlin PushWireContract.buildOperation):
  // منفّذ العملية هو منشئها المختوم وقت الإدراج في outbox
  // (`__actor`) وحده، فيُنسب لمنشئه ولو أرسلها جهاز/جلسة أخرى
  // لاحقاً؛ يُستخرج إلى حقل `actor` في العملية ولا يسافر داخل
  // data أبداً. صف بلا ختم (إرثي/مستعاد/admin ثابت بلا
  // cloud_user_id) يُرسل بلا actor — لا تُخترع له نسبة من جلسة
  // الإرسال الحالية (ذلك غسل لنسبة عملية قد تكون لمن سُحبت
  // صلاحيته). وختم تالف الشكل = غائب كما في Kotlin
  // parseStoredActor، لا عزل dead-letter.
  final actor = PushActor.fromPayloadValue(
    rawPayload.remove(actorPayloadKey),
  );
  // ✅ الدمج الثلاثي (تكافؤ Kotlin PushWireContract): لقطة base
  // تُستخرج من الحمولة المخزنة ولا تسافر داخل data أبداً — حقلها
  // على السلك `base` في العملية، وللتحديث فقط. غيابها يحذف الحقل
  // كلياً (لا base:null — ذلك ما دفن دفعة غرفة 103 في Kotlin).
  final rawBase = rawPayload.remove(basePayloadKey);
  final entity = canonicalEntity(item.entity);
  // ✅ علامة إجماليات تعديل السعر (تكافؤ Kotlin PushWireContract
  // حرفياً): تُستهلك هنا ولا تصل السلك أبداً. الحقول المحسوبة
  // للحجز لا تُرفع إلى D1 عادةً — الاستثناء الوحيد بقرار المالك:
  // عملية تحمل العلامة (إنشاء/تعديل/إلغاء تعديل سعر أو تفاوض)
  // فتسافر إجمالياتها المعاد بناؤها مع الليالي في الحدث نفسه.
  final uploadBookingTotals =
      entity == 'bookings' &&
      isTruthySyncMarker(rawPayload.remove(uploadBookingTotalsKey));
  // علامة على كيان آخر (ليالي التعديل/الحذف) تُستهلك أيضاً ولا تسافر.
  rawPayload.remove(uploadBookingTotalsKey);
  final operation = mapOperation(item.op);
  final data = PayloadNormalizer.normalize(rawPayload);
  // ✅ (مطابقة حقول Kotlin) مرآة الأسماء المحلية إلى مقابلها على
  // السلك (employee_i_d→employee_id وأخواتها) — الخادم يفلتر
  // الغريب فلا ضرر من بقاء الاسمين.
  applyLocalFieldMirrors(entity, data);
  if (entity == 'bookings' && !uploadBookingTotals) {
    data.removeWhere((key, _) => bookingComputedWireFields.contains(key));
  }
  _applyWireFieldAliases(entity, data);
  if (entity == 'salary_withdrawals') _normalizeWithdrawDate(data);
  // هوية المزامنة UUID حصراً (مبدأ المالك، تكافؤ Kotlin): id
  // الرقمي المحلي وserver_id ظل تشخيصي لا يسافران على السلك
  // فيُفسَّرا هوية أو رابطاً على جهاز آخر. وحقول منتجات Dart
  // الإرثية التي ليست أعمدة D1 تُشطب هنا لا عند الخادم صامتاً.
  data.remove('id');
  data.remove('server_id');
  final nonColumn = nonColumnWireFields[entity];
  if (nonColumn != null) {
    data.removeWhere((key, _) => nonColumn.contains(key));
  }
  // ✅ مسح null الصريح (تكافؤ Kotlin فجوة #10): الحقول الممسوحة
  // حاضرة في الحمولة بقيمة null. تُبقى عند التحديث فقط وللحقول
  // القابلة للمسح — عند الإنشاء الغياب يعني الافتراضي الخادمي
  // (null صريح لعمود NOT NULL يفشل الإدراج)، وعند الحذف الحمولة
  // tombstone لا لقطة قيم. الـWorker يطبّق المفاتيح الحاضرة
  // شاملة null الصريح فيصل المسح D1 بدل عودة القيمة القديمة
  // عند السحب.
  if (operation == 'update') {
    // مرايا أسماء السلك (active→is_active): مسح المحلي/قيمته
    // يجب أن يصلا عمود السلك أيضاً وإلا بقيت القيمة الخادمية.
    wireFieldMirrors[entity]?.forEach((local, wire) {
      if (data.containsKey(local) && !data.containsKey(wire)) {
        data[wire] = data[local];
      }
    });
    data.removeWhere(
      (key, value) => value == null && !isClearableOnUpdate(entity, key),
    );
  } else {
    // مرآة قيمة غير null عند الإنشاء أيضاً (Kotlin يضيفها عند
    // الإدراج)؛ null عند الإنشاء/الحذف يُشطب كله أدناه.
    wireFieldMirrors[entity]?.forEach((local, wire) {
      if (data[local] != null && !data.containsKey(wire)) {
        data[wire] = data[local];
      }
    });
    data.removeWhere((_, value) => value == null);
  }
  Map<String, dynamic>? base;
  if (operation == 'update' && rawBase is Map) {
    final baseMap = <String, dynamic>{
      for (final e in rawBase.entries)
        if (e.key is String && e.value != null) e.key as String: e.value,
    };
    final normalized = PayloadNormalizer.normalize(baseMap)
      ..remove('id')
      ..remove('server_id')
      ..remove(basePayloadKey)
      ..remove(uploadBookingTotalsKey)
      ..remove(actorPayloadKey);
    // نظير normalizeBase في Kotlin: مرايا الأسماء وحقول غير
    // الأعمدة تُعامل في base كما في data حتى يقارن الخادم قيماً
    // بصيغة السلك نفسها على الطرفين.
    _applyWireFieldAliases(entity, normalized);
    if (entity == 'salary_withdrawals') _normalizeWithdrawDate(normalized);
    final baseNonColumn = nonColumnWireFields[entity];
    if (baseNonColumn != null) {
      normalized.removeWhere((key, _) => baseNonColumn.contains(key));
    }
    // نظير normalizeBase في Kotlin: محسوبة الحجز تُشطب من base دائماً.
    if (entity == 'bookings') {
      normalized.removeWhere(
        (key, _) => bookingComputedWireFields.contains(key),
      );
    }
    applyLocalFieldMirrors(entity, normalized);
    if (normalized.isNotEmpty) base = normalized;
  }

  // ✅ عقد الهوية: صف outbox يحمل local_uuid دائماً (OutboxDao.merge
  // required localUuid) — الحمولات الرقيقة (soft-deletes `{'id': n}`)
  // لا تحمله، و requireEntityId يرمي على id الرقمي → validation_error.
  // يُحقن أيضاً إن كان نصّاً فارغاً (سلوك Android: `isNullOrBlank`).
  final localUuid = data['local_uuid'];
  if (localUuid is! String || localUuid.trim().isEmpty) {
    data['local_uuid'] = item.localUuid;
  }

  // ✅ تكافؤ `PushWireContract.buildOperation`: مسار الفصل الصريح لربط
  // الموظف (مصروف راتب تحوّل إلى مصروف بغير موظف) يُبلَّغ بعلامة
  // `clear_employee_link=1` — والـWorker يترجمها إلى
  // `employee_uuid=NULL + employee_link_cleared=1`.
  // الفارغ الغائب (null) أو وجود الكيان/العملية غيرهما لا يمسح الربط أبداً.
  if (entity == 'expenses' && operation == 'update') {
    final employeeUuid = data['employee_uuid'];
    if (employeeUuid is String && employeeUuid.trim().isEmpty) {
      data.remove('employee_uuid');
      data['clear_employee_link'] = 1;
    }
  }

  // ✅ عقد ساعة المتجه: authoritative clock يعيش على صف الكيان
  // (OutboxDao._bumpVectorClockForLocalWrite يحدّث الجدول لا الحمولة).
  // إرسال '{}' كان يجبر الـ worker على تهيئة ساعة جديدة وفقدان التاريخ.
  // ترتيب المصادر: الحمولة (إن كانت نصّاً غير فارغ) ← صف الكيان ← '{}'
  // (Android لا يملك مصدراً ثالثاً: حمولة، وإلا '{}').
  final rawVectorClock = data['vector_clock'];
  final vectorClock =
      (rawVectorClock is String && rawVectorClock.trim().isNotEmpty)
      ? rawVectorClock
      : await resolveRowVectorClock(item.entity, item.localUuid) ?? '{}';
  data['vector_clock'] = vectorClock;

  return <String, dynamic>{
    // مفتاح إرثي فارغ: بصمة حتمية من هوية الصف ونسخته
    // وحمولته — إعادة الإرسال نفسها بنفس المفتاح، وتعديل
    // جديد ببصمة جديدة (لا تصادم entity_op_uuid الثابت).
    'idempotencyKey': switch (item.idempotencyKey) {
      final String k when k.trim().isNotEmpty => k,
      _ =>
        'legacy:${sha256.convert(utf8.encode('$entity|$operation|${item.localUuid}|${item.clientTs}|${item.payloadVersion}|${item.payload}'))}',
    },
    'entity': entity,
    'operation': operation,
    'data': data,
    'vectorClock': vectorClock,
    'updatedAt': toWireEpochSeconds(item.clientTs),
    'deviceId': switch (deviceId) {
      final String d when d.trim().isNotEmpty => d,
      _ => 'unknown-origin',
    },
    if (base != null) 'base': base,
    if (actor != null) 'actor': actor.toJson(),
  };
}

/// إعادة تسمية الأسماء المحلية الإرثية لأسماء السلك — نظير
/// `PushWireContract.normalizeEntityFieldAliases` في Kotlin:
/// إن غاب اسم السلك أخذ قيمة المحلي (شاملاً null قصد المسح
/// الصريح فينتقل لاسم السلك أيضاً)، ويُشطب الاسم المحلي دائماً.
void _applyWireFieldAliases(String entity, Map<String, dynamic> data) {
  wireFieldAliases[entity]?.forEach((legacyName, canonicalName) {
    if (!data.containsKey(canonicalName) && data.containsKey(legacyName)) {
      data[canonicalName] = data[legacyName];
    }
    data.remove(legacyName);
  });
}

/// عقد `withdraw_date` على السلك `yyyy-MM-dd` — نظير
/// `PushWireContract.normalizeWithdrawDate` في Kotlin: المحلي
/// قد يكون Long بالميلي/الثواني في حمولات إرثية فيُحوَّل هنا
/// عند حد الدفع، والنص `yyyy-MM-dd` يمر كما هو، وISO بلا منطقة
/// تاريخه الحرفي، وبمنطقة يُحوَّل لتاريخ عدن (Asia/Aden ثابت
/// +03:00 بلا توقيت صيفي). ما لا يُفهم يبقى كما هو (لا تخمين) —
/// الخادم يقبل الإرثي دفاعياً.
void _normalizeWithdrawDate(Map<String, dynamic> data) {
  final raw = data['withdraw_date'];
  if (raw == null) return;
  int? millis;
  if (raw is num) {
    final v = raw.toInt();
    if (v > 0) {
      millis = v >= PayloadNormalizer.millisThreshold ? v : v * 1000;
    }
  } else if (raw is String) {
    final value = raw.trim();
    if (RegExp(r'^\d{4}-\d{2}-\d{2}$').hasMatch(value)) return;
    final asInt = int.tryParse(value);
    if (asInt != null) {
      if (asInt > 0) {
        millis = asInt >= PayloadNormalizer.millisThreshold
            ? asInt
            : asInt * 1000;
      }
    } else if (RegExp(r'^\d{4}-\d{2}-\d{2}[T ].*').hasMatch(value) &&
        !value.toLowerCase().endsWith('z') &&
        !RegExp(r'[+-]\d{2}:?\d{2}$').hasMatch(value)) {
      data['withdraw_date'] = value.substring(0, 10);
      return;
    } else {
      final parsed = DateTime.tryParse(value);
      if (parsed != null) millis = parsed.millisecondsSinceEpoch;
    }
  }
  if (millis == null) return;
  // تاريخ عدن التقويمي: UTC+3 ثابتاً.
  final aden = DateTime.fromMillisecondsSinceEpoch(
    millis,
    isUtc: true,
  ).add(const Duration(hours: 3));
  data['withdraw_date'] =
      '${aden.year.toString().padLeft(4, '0')}-'
      '${aden.month.toString().padLeft(2, '0')}-'
      '${aden.day.toString().padLeft(2, '0')}';
}

/// `create|update|delete` حصراً — نظير `PushWireContract.mapOperation`.
///
/// الـWorker يرفض أي قيمة أخرى بـ`Invalid operation` (`sync.ts:77`) وهي
/// `validation_error` ⇒ رفض دائم وdead-letter بلا إعادة. صندوق Dart يكتب
/// القيم الثلاث نفسها اليوم، فالترجمة حارس لا إصلاح — وقفل بالاختبار.
String mapOperation(String op) => switch (op.trim().toLowerCase()) {
  'insert' || 'create' || 'upsert' => 'create',
  'update' || 'edit' => 'update',
  'delete' || 'soft_delete' || 'softdelete' => 'delete',
  final other => other,
};

/// توحيد اسم الكيان إلى اسم السلك — نظير `PushWireContract.canonicalEntity`.
///
/// القيم غير المعروفة تمر كما هي: رفض الخادم الصريح أوضح من التخمين.
String canonicalEntity(String entity) =>
    entity.trim() == 'blacklist_entries' ? 'blacklist' : entity.trim();

/// `updatedAt` بوحدة ثوانٍ — نظير `PushWireContract.clientTimestampSeconds`
/// (عتبة 1e11 ⇒ ÷1000). صندوق Dart يخزّن `client_ts` بالثوانٍ أصلاً
/// (`Time.nowEpoch()`)، فالشرط دفاع لوراثة صفوف قديمة أو مُعادلتها من
/// أندرويد — والـWorker يقارن هذا الحقل بثواني الأجهزة الأخرى.
int toWireEpochSeconds(int value) =>
    value >= PayloadNormalizer.millisThreshold ? value ~/ 1000 : value;
