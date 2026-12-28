// ══════════════════════════════════════════════════════════════════
// sync_closure_policy.dart — سياسات إغلاق المزامنة (تكافؤ Kotlin
// 1.0.0.253): base الدمج الثلاثي، بوابة السحب فوق تعديل معلّق،
// تصنيف فشل الرفع وbackoff، تجميع الأخطاء المتكررة وانتهاؤها،
// وتنظيف تعارضات dead-letter التي وصلت فعلاً.
//
// كلها دوال نقية بلا IO لتُختبر مباشرة؛ التطبيق الفعلي في
// OutboxDao وCloudflareSyncManager وErrorTrackerStore.
// ══════════════════════════════════════════════════════════════════

/// مفتاح محجوز داخل حمولة outbox يحمل لقطة ما قبل التعديل (base) —
/// نفس عقد Kotlin `PushWireContract.BASE_PAYLOAD_KEY`. لا يسافر داخل
/// `data` أبداً؛ يُستخرج عند الرفع إلى حقل `base` في العملية،
/// وللتحديث فقط، ويُحذف غائباً (لا يُرسل null — درس base:null).
const String basePayloadKey = '__base';

/// مفتاح محجوز داخل حمولة outbox: عملية `bookings`/`booking_nights`
/// هذه ناشئة عن إنشاء/تعديل/إلغاء تعديل سعر أو تفاوض (أو حذف حجز)
/// فيُسمح لليالي المعاد بناؤها وإجماليات الحجز المحسوبة بالسفر معها
/// — نفس عقد Kotlin `PushWireContract.UPLOAD_BOOKING_TOTALS_KEY`
/// حرفياً. يُستهلك عند الرفع ولا يصل السلك أبداً؛ بدونه تُشطب
/// المحسوبة وتُطهَّر صفوف الليالي الإرثية كالمعتاد (توليد تلقائي/
/// مزامنة عادية/تعديل حجز عادي بلا رفع ليالٍ).
const String uploadBookingTotalsKey = '__upload_booking_totals';

/// مفتاح محجوز داخل حمولة outbox يحمل منفّذ العملية (actor) وقت
/// إدراجها: `{appUserUuid, credentialsVersion}` من جلسة
/// `app_users` الحالية. لا يسافر داخل `data` أبداً؛ يُستخرج عند
/// الرفع إلى حقل `actor` في العملية نفسها، فيرفض الخادم العملية
/// بـ`permission_revoked` إن سُحبت صلاحية المنفّذ أو عُطّل حسابه
/// أو تغيّرت نسخة اعتماداته بعد الإدراج (العمل أوفلاين بالجلسة
/// والصلاحيات الأخيرة قرار مالك، والسحب يسري عند الاتصال).
/// غيابه = لا هوية بشرية متزامنة (admin ثابت بلا `cloud_user_id`
/// أو بلا جلسة) — لا تُخترع هوية ولا يُرسل `actor: null`.
const String actorPayloadKey = '__actor';

/// مفاتيح تحكم داخلية محجوزة في حمولة outbox — ليست بيانات
/// ولا أعمدة D1، وتُستهلك/تُجرَّد عند حد الرفع فلا تسافر داخل
/// `data`. إن عاد أيٌّ منها في `dropped_fields` من الخادم (علم
/// سافر من عميل آخر أو نسخة أقدم) فهو ضجيج عقد لا فقد بيانات:
/// لا يُسجَّل تعارضاً مرئياً ولا يُحسب العملية متجاوزة بسببه.
const Set<String> internalControlPayloadKeys = <String>{
  basePayloadKey,
  uploadBookingTotalsKey,
  actorPayloadKey,
};

/// resolution صفوف ضجيج العلم في Kotlin — تُخفى في Dart أيضاً
/// إن وُجدت (استعادة نسخة/بناء أقدم) دون حذف، migration 78.
const String droppedUploadTotalsResolution =
    'dropped_fields:$uploadBookingTotalsKey';

/// `dropped_fields` كما يجب أن تظهر للمستخدم: مفاتيح التحكم
/// الداخلية المعروفة مصفّاة، والمجهول (اسم حقل حقيقي أو قيمة
/// غير نصية) يبقى مرئياً كما هو — إخفاء المجهول كان سيخفي
/// فقداً حقيقياً. فارغة = لا تعارض مرئياً من هذا الباب.
List<dynamic> visibleDroppedFields(List<dynamic>? droppedFields) {
  if (droppedFields == null) return const <dynamic>[];
  return droppedFields
      .where(
        (field) =>
            field is! String ||
            !internalControlPayloadKeys.contains(field.trim()),
      )
      .toList();
}

/// منفّذ عملية رفع كما يفهمه عقد Worker: هوية حساب `app_users`
/// المتزامن ونسخة اعتماداته لحظة نسبة العملية إليه.
class PushActor {
  const PushActor({
    required this.appUserUuid,
    required this.credentialsVersion,
  });

  final String appUserUuid;
  final int credentialsVersion;

  /// صيغة السلك في حقل `actor` بعملية الرفع — نفسها المخزنة تحت
  /// [actorPayloadKey] في حمولة outbox.
  Map<String, dynamic> toJson() => <String, dynamic>{
    'appUserUuid': appUserUuid,
    'credentialsVersion': credentialsVersion,
  };

  /// من JSON جلسة `app_users` المحفوظة (`current_user`):
  /// `cloud_user_id` + `credentials_version`. يعيد null عند غياب
  /// الهوية أو غياب النسخة/فسادها/سلبيتها — admin الثابت بلا
  /// `cloud_user_id` بلا actor. نسخة 0 الصريحة تُقبل كما هي
  /// (تكافؤ Kotlin `actorOf`: حساب إرثي نسخته الحية في D1 صفر
  /// والخادم يقارنها بالحية عنده؛ عقد Worker يقبل 0 شكلاً).
  /// غياب مفتاح النسخة وحده لا يُخترع صفراً.
  /// نسخة اعتمادات كما قد تُخزَّن: رقم، أو نص رقمي (affinity).
  /// غير ذلك (نص غير رقمي/bool/خريطة) فاسد ⇒ null — بلا رمي
  /// TypeError كان يُفشل دفعة الرفع كلها لصف سام واحد.
  static int? parseCredentialsVersion(Object? value) => switch (value) {
    final num v when v.isFinite => v.toInt(),
    final String v => int.tryParse(v.trim()),
    _ => null,
  };

  static PushActor? fromSessionJson(Map<String, dynamic>? session) {
    if (session == null) return null;
    final uuid = session['cloud_user_id']?.toString().trim() ?? '';
    final version = parseCredentialsVersion(session['credentials_version']);
    if (uuid.isEmpty || version == null || version < 0) return null;
    return PushActor(appUserUuid: uuid, credentialsVersion: version);
  }

  /// من قيمة [actorPayloadKey] المخزنة في حمولة outbox — نظير
  /// Kotlin `parseStoredActor`: شكل ناقص/تالف (ليس خريطة، هوية
  /// فارغة، نسخة غائبة/غير رقمية/سالبة) = غائب: لا هوية مخترعة،
  /// لا عزل dead-letter، ولا نسبة لجلسة الإرسال. نسخة 0 الصريحة
  /// تُقبل. لا ترمي أبداً (دمج محلي وبناء رفع معاً).
  static PushActor? fromPayloadValue(Object? value) {
    if (value is! Map) return null;
    final uuid = value['appUserUuid']?.toString().trim() ?? '';
    final version = parseCredentialsVersion(value['credentialsVersion']);
    if (uuid.isEmpty || version == null || version < 0) return null;
    return PushActor(appUserUuid: uuid, credentialsVersion: version);
  }

  @override
  bool operator ==(Object other) =>
      other is PushActor &&
      other.appUserUuid == appUserUuid &&
      other.credentialsVersion == credentialsVersion;

  @override
  int get hashCode => Object.hash(appUserUuid, credentialsVersion);

  @override
  String toString() => 'PushActor($appUserUuid, v$credentialsVersion)';
}

/// ختم منفّذ العملية في حمولة outbox وقت الإدراج. بلا [actor]
/// (ثابت/بلا جلسة) تمر الحمولة كما هي ويُشطب أي ختم وارد من
/// المنتج — النسبة من الجلسة وحدها لا من حمولة البيانات.
Map<String, dynamic> stampPushActor(
  Map<String, dynamic> payload,
  PushActor? actor,
) {
  if (actor == null) {
    if (!payload.containsKey(actorPayloadKey)) return payload;
    return Map<String, dynamic>.from(payload)..remove(actorPayloadKey);
  }
  return <String, dynamic>{...payload, actorPayloadKey: actor.toJson()};
}

/// حماية نسبة العملية لمنشئها عند دمج تعديل لاحق فوق عملية
/// معلّقة (coalescing): ختم المنشئ الأصلي يبقى ولو عدّلها
/// مستخدم آخر أو admin ثابت بعدها — العملية المدمجة تُنسب
/// لمنشئها وقت الإدراج. عملية بلا ختم سابق تأخذ ختم اللاحقة.
Map<String, dynamic> preservePushActor(
  Map<String, dynamic> existingPayload,
  Map<String, dynamic> incomingPayload,
) {
  final existing = PushActor.fromPayloadValue(
    existingPayload[actorPayloadKey],
  );
  if (existing == null) return incomingPayload;
  return <String, dynamic>{
    ...incomingPayload,
    actorPayloadKey: existing.toJson(),
  };
}

/// رسالة الرفض الدائم لسحب الصلاحية — عربية واضحة تظهر في
/// dead-letter وسجل التعارضات ومركز أخطاء المزامنة.
const String permissionRevokedPushMessage =
    'رُفض الرفع: سُحبت صلاحية الحساب المنفِّذ أو عُطّل أو تغيّرت '
    'بيانات دخوله (permission_revoked) — العملية محفوظة في '
    'المراجعة اليدوية ويمكن إعادة محاولتها بعد إعادة المنح';

/// الحقول المحسوبة للحجز بأسماء السلك — نظير
/// `HotelTimeEngine.bookingComputedFields` في Kotlin بعد تحويلها
/// snake_case. لا تسافر إلا بعلامة [uploadBookingTotalsKey].
const Set<String> bookingComputedWireFields = <String>{
  'calculated_nights',
  'total_nights_cached',
  'stay_duration_iso',
  'last_night_epoch',
  'is_overdue',
  'needs_checkout_review',
  'total_due_cached',
  'total_paid_cached',
  'remaining_balance_cached',
  'is_fully_paid',
  'hotel_day_checkin',
  'hotel_day_checkout',
};

/// الحقول المحسوبة بصيغتي الاسم (camel المحلية وsnake السلك) —
/// لحفظها عند دمج عملية عادية فوق عملية إجماليات معلّقة.
const Set<String> bookingComputedPayloadFields = <String>{
  ...bookingComputedWireFields,
  'calculatedNights',
  'totalNightsCached',
  'stayDurationIso',
  'lastNightEpoch',
  'isOverdue',
  'needsCheckoutReview',
  'totalDueCached',
  'totalPaidCached',
  'remainingBalanceCached',
  'isFullyPaid',
  'hotelDayCheckin',
  'hotelDayCheckout',
};

/// حقول أساس/هوية لا تُمسح بـnull صريح أبداً عند التحديث —
/// نظير `SyncWireFields.neverClearGlobal` في Kotlin حرفياً:
/// مسحها يكسر عقد المزامنة، و`deleted_at` غيابه لا يعني إحياء
/// (الحذف/الإحياء عبر op الحذف/tombstone حصراً).
const Set<String> neverClearGlobalWireFields = <String>{
  'id',
  'local_uuid',
  'server_id',
  'created_at',
  'updated_at',
  'last_modified',
  'created_at_epoch',
  'last_modified_epoch',
  'version',
  'origin',
  'vector_clock',
  'device_id',
  'sync_timestamp',
  'sync_origin',
  'idempotency_key',
  'deleted_at',
  'deleted_at_iso',
  'created_at_iso',
  'updated_at_iso',
};

/// حقول كيان لا تُمسح بـnull صريح عند التحديث — نظير
/// `SyncWireFields.neverClearOnUpdate` في Kotlin حرفياً: أعمدة
/// NOT NULL خادمياً (null صريح = فشل قيد)، وروابط فكّها له
/// آليته الصريحة (`clear_employee_link`) فلا يمسحها null عادي.
const Map<String, Set<String>> neverClearOnUpdateWireFields =
    <String, Set<String>>{
      'price_adjustments': {'hotel_day_key'},
      'booking_price_adjustments': {
        'adjustment_type',
        'adjustment_mode',
        'booking_local_uuid',
      },
      'blacklist': {'nationality', 'name', 'active', 'is_active'},
      'expenses': {'employee_uuid', 'related_id', 'expense_kind'},
      'salary_withdrawals': {'withdraw_date'},
    };

/// هل يجوز إرسال [field] nullاً صريحاً لمسحه عند تحديث
/// [entity]؟ نظير `SyncWireFields.isClearableOnUpdate`.
bool isClearableOnUpdate(String entity, String field) =>
    !neverClearGlobalWireFields.contains(field) &&
    !(neverClearOnUpdateWireFields[entity]?.contains(field) ?? false);

/// حقول سلك تضيفها منتجات Dart الإرثية (PayloadMapper/محوّلات
/// Appwrite) وليست أعمدة D1 — تُشطب عند حد الرفع كما يشطب
/// Kotlin ما لا يعرفه، بدل أن يفلترها الخادم صامتاً وتبقى
/// الحمولة مختلفة بين العميلين. كل اسم هنا مثبت غيابه عن
/// `worker/schema.sql` لجدوله (amount عمود في payments/
/// expenses/debts فلا يُشطب هناك؛ booking_id عمود في
/// booking_notes فلا يُشطب هناك).
const Map<String, Set<String>> nonColumnWireFields = <String, Set<String>>{
  'bookings': {'amount', 'booking_id'},
  'employees': {'salary'},
  'salary_withdrawals': {
    'withdrawal_date',
    'date',
    'action',
    'note',
    'name',
    'employee_local_uuid',
  },
  'salary_cycles': {'employee_local_uuid'},
  'salary_payments': {'cycle_local_uuid'},
  'salary_carry_over_logs': {'employee_local_uuid'},
  'shift_notes': {'note', 'shift_date'},
  // محوّل Dart يضيفهما نسخة من effective_hotel_day (عمود D1
  // الحقيقي)؛ لا عمود لهما في D1 فشطبهما بلا فقدان.
  'booking_price_adjustments': {'hotel_day_key', 'applied_date'},
};

/// أسماء محلية إرثية تُعاد تسميتها لاسم السلك عند الرفع —
/// نظير `PushWireContract.normalizeEntityFieldAliases` في
/// Kotlin: إن غاب اسم السلك أخذ قيمة المحلي (شاملاً null قصد
/// المسح)، ويُشطب الاسم المحلي دائماً.
const Map<String, Map<String, String>> wireFieldAliases =
    <String, Map<String, String>>{
      'inventory_items': {'current_quantity': 'quantity'},
      'inventory_transactions': {'transaction_type': 'movement_type'},
    };

/// مرايا أسماء السلك: قيمة المحلي تُنسخ لاسم السلك إن غاب —
/// نظير `SyncWireFields.wireMirrors` في Kotlin (عنده تُضاف عند
/// الإدراج؛ هنا عند حد الرفع فتشمل الصفوف الإرثية أيضاً).
/// الاسم المحلي يبقى (عمود D1 قائم في blacklist) ولا يُشطب.
const Map<String, Map<String, String>> wireFieldMirrors =
    <String, Map<String, String>>{
      'blacklist': {'active': 'is_active'},
    };

/// قيمة علامة محجوزة كما قد تُخزَّن في JSON: 1 / true / "1" —
/// نظير `PushWireContract.isTruthyMarker` في Kotlin حرفياً.
bool isTruthySyncMarker(Object? value) => switch (value) {
  final bool v => v,
  final num v => v.toInt() != 0,
  final String v => v.trim() == '1' || v.trim() == 'true',
  _ => false,
};

/// حماية عملية إجماليات تعديل سعر معلّقة من الدمج مع تحديث لاحق
/// بلا علامتها — نظير `OutboxDao.mergePayloads` في Kotlin: الحمولة
/// اللاحقة قد تحمل محسوبة مصفّرة/مشطوبة فتطمس الإجماليات أو
/// ترفعها قديمة. نموذج Dart يدمج بالاستبدال في صف واحد، فتُحفظ
/// العلامة والمحسوبة الغائبة من اللاحقة داخل الحمولة المدمجة.
/// عملية لاحقة تحمل علامتها بنفسها تمر كما هي.
Map<String, dynamic> preserveUploadTotalsMarker(
  Map<String, dynamic> existingPayload,
  Map<String, dynamic> incomingPayload,
) {
  if (!isTruthySyncMarker(existingPayload[uploadBookingTotalsKey]) ||
      isTruthySyncMarker(incomingPayload[uploadBookingTotalsKey])) {
    return incomingPayload;
  }
  final merged = Map<String, dynamic>.from(incomingPayload);
  merged[uploadBookingTotalsKey] = 1;
  for (final field in bookingComputedPayloadFields) {
    if (!merged.containsKey(field) && existingPayload.containsKey(field)) {
      merged[field] = existingPayload[field];
    }
  }
  return merged;
}

/// حقول لا تُعدّ اختلافاً جوهرياً عند مقارنة المحلي بالوارد: هوية
/// رقمية محلية، ظل خادمي، طوابع/إصدار/ساعة متجه، وحقول مشتقة
/// تُحسب محلياً على كل جهاز (تكافؤ SyncConflictGate في Kotlin).
const Set<String> nonSubstantiveFields = <String>{
  'id',
  'server_id',
  'created_at',
  'updated_at',
  'last_modified',
  'created_at_epoch',
  'last_modified_epoch',
  'created_at_iso',
  'updated_at_iso',
  'deleted_at_iso',
  'version',
  'vector_clock',
  'origin',
  'device_id',
  'idempotency_key',
  basePayloadKey,
  uploadBookingTotalsKey,
  actorPayloadKey,
  // مشتقة الحجز — تُعاد حسابها محلياً ولا تُرفع.
  'total_due_cached',
  'total_paid_cached',
  'remaining_balance_cached',
  'total_nights_cached',
  'calculated_nights',
  'is_fully_paid',
  'hotel_day_checkin',
  'hotel_day_checkout',
};

bool _valuesEqual(Object? a, Object? b) {
  if (a == b) return true;
  // 1 و1.0 وtrue قيمة واحدة على السلك (INTEGER affinity).
  num? asNum(Object? v) => switch (v) {
    final num n => n,
    final bool x => x ? 1 : 0,
    final String s => num.tryParse(s.trim()),
    _ => null,
  };
  final na = asNum(a);
  final nb = asNum(b);
  if (na != null && nb != null) return na == nb;
  // غائب مقابل فارغ/صفر-نصي ليس اختلافاً جوهرياً.
  bool isBlank(Object? v) => v == null || (v is String && v.trim().isEmpty);
  return isBlank(a) && isBlank(b);
}

/// هل يختلف [remote] جوهرياً عن [local] في أي حقل غير مستثنى؟
/// الغائب في الوارد لا يُعدّ مسحاً (عقد الحقول الحاضرة فقط).
bool hasSubstantiveDifference(
  Map<String, dynamic> local,
  Map<String, dynamic> remote,
) {
  for (final entry in remote.entries) {
    if (nonSubstantiveFields.contains(entry.key)) continue;
    if (!_valuesEqual(local[entry.key], entry.value)) return true;
  }
  return false;
}

/// قرار بوابة السحب فوق تعديل محلي معلّق.
enum PullGateDecision {
  /// لا تعديل معلّق، أو الوارد مطابق جوهرياً — طبّق كالمعتاد.
  apply,

  /// تعديل معلّق والوارد مختلف جوهرياً — لا كتابة صامتة فوقه:
  /// يبقى المحلي، ويُسجَّل تعارض مرئي بالحمولتين، ويُرفع المعلّق
  /// مع base فيحسمه الدمج الثلاثي خادمياً (مرحلة Worker).
  holdForConflict,
}

PullGateDecision pullGateDecision({
  required bool hasPendingLocalEdit,
  required Map<String, dynamic> local,
  required Map<String, dynamic> remote,
}) {
  if (!hasPendingLocalEdit) return PullGateDecision.apply;
  return hasSubstantiveDifference(local, remote)
      ? PullGateDecision.holdForConflict
      : PullGateDecision.apply;
}

/// تصنيف فشل رفع عملية واحدة.
enum PushFailureKind {
  /// رفض دائم صريح (validation) — dead-letter من أول مرة.
  permanent,

  /// سحب صلاحية/تعطيل حساب المنفّذ (`permission_revoked`) —
  /// رفض دائم مرئي كـ[permanent]: dead-letter + تعارض من أول
  /// مرة، لا حذف صامت ولا إعادة لا نهائية، ويبقى قابلاً لإعادة
  /// يدوية بعد إعادة المنح. مميَّز عن [permanent] لرسالته
  /// العربية ولطلب delta pull يصل به `app_users` فيعمل حارس
  /// الجلسة فوراً.
  permissionRevoked,

  /// تعارض إصدار — يبقى قابلاً لإعادة المحاولة/التسوية، لا يُدفن.
  conflict,

  /// عابر (شبكة/5xx/429/نتيجة مفقودة/غير معروف) — backoff ولا دفن
  /// مهما تكرر؛ الدفن كان يحوّل انقطاعاً طويلاً إلى فقد صامت.
  transient,
}

/// تصنيف بالحالة الصريحة حصراً (تكافؤ Kotlin isPermanentStatus):
/// نص الخطأ لا يصنّف — «validation» في رسالة عابرة كانت تدفن
/// صفاً سليماً. conflict/validation_error/permission_revoked
/// دائمة، وduplicate تُسلَّم في مسار النجاح، وما عداها عابر.
PushFailureKind classifyPushFailure({String? status, String? error}) {
  final s = (status ?? '').trim().toLowerCase();
  if (s == 'permission_revoked') {
    return PushFailureKind.permissionRevoked;
  }
  if (s == 'validation_error') {
    // خطأ عقد base قابل للإصلاح بنشر — عابر لا دفن.
    if ((error ?? '').contains('base must be an object')) {
      return PushFailureKind.transient;
    }
    return PushFailureKind.permanent;
  }
  if (s == 'conflict') return PushFailureKind.conflict;
  return PushFailureKind.transient;
}

/// نجاح شكلي لم تُطبَّق فيه العملية كما هي (تكافؤ Kotlin
/// isSupersededOutcome): يُحسب متجاوزاً لا مرفوعاً، ويُسجَّل
/// تعارضاً مرئياً ويُعتمد الفائز، ولا يُحفظ ancestor.
/// `dropped_fields` لا تُتجاوز إلا بعد تصفية مفاتيح التحكم
/// الداخلية ([visibleDroppedFields]): سقوط العلم وحده ليس
/// تجاوزاً — العملية طُبّقت كاملة فيحفظ ancestor كنجاح تام.
bool isSupersededPushOutcome({
  String? status,
  bool? skipped,
  List<dynamic>? mergeConflicts,
  List<dynamic>? droppedFields,
}) {
  final s = (status ?? '').trim().toLowerCase();
  return s == 'lost_race' ||
      s == 'duplicate' ||
      s == 'superseded' ||
      s == 'deleted' ||
      skipped == true ||
      (mergeConflicts?.isNotEmpty ?? false) ||
      visibleDroppedFields(droppedFields).isNotEmpty;
}

/// هل تحتاج النتيجة اعتماد نسخة الخادم محلياً؟
bool needsServerWinnerAdoption({
  String? status,
  bool? skipped,
  List<dynamic>? mergeConflicts,
  List<dynamic>? droppedFields,
  bool hasWinnerRecord = false,
}) {
  final s = (status ?? '').trim().toLowerCase();
  return s == 'merged' ||
      hasWinnerRecord ||
      isSupersededPushOutcome(
        status: status,
        skipped: skipped,
        mergeConflicts: mergeConflicts,
        droppedFields: droppedFields,
      );
}

/// تأخير backoff الأسّي قبل إعادة محاولة صف فشل [attempts] مرة:
/// 30ث، دقيقة، دقيقتان… بسقف 30 دقيقة (تكافؤ روح WorkManager في
/// Kotlin). صفر محاولات = لا تأخير.
Duration pushBackoffDelay(int attempts) {
  if (attempts <= 0) return Duration.zero;
  final shift = attempts - 1 > 6 ? 6 : attempts - 1;
  final seconds = 30 << shift;
  return Duration(seconds: seconds > 1800 ? 1800 : seconds);
}

/// هل انقضى backoff صف فشل آخر مرة عند [lastFailureEpochSec]؟
/// غياب طابع الفشل (صفوف إرثية) = مؤهل فوراً، فلا تُحبس للأبد.
bool pushRetryEligible({
  required int attempts,
  required int? lastFailureEpochSec,
  required int nowEpochSec,
}) {
  if (attempts <= 0) return true;
  if (lastFailureEpochSec == null || lastFailureEpochSec <= 0) return true;
  return nowEpochSec - lastFailureEpochSec >=
      pushBackoffDelay(attempts).inSeconds;
}

/// مفتاح تجميع خطأ متكرر — الأعطال العابرة المعروفة تُجمَّع بفئتها
/// عبر العمليات (DNS في الرفع والسحب عطل واحد)، وغيرها بمصدره
/// ونصه المطبَّع (الأرقام متغيرة فلا تمنع التجميع).
/// تكافؤ `SyncErrorHistoryPolicy.categoryKey` في Kotlin.
String syncErrorGroupKey({
  required String title,
  required String message,
  String? source,
}) {
  final text = '$title $message'.toLowerCase();
  if (text.contains('unable to resolve host') ||
      text.contains('no address associated') ||
      text.contains('failed host lookup') ||
      text.contains('تعذر حل اسم') ||
      text.contains('(dns)') ||
      text.contains('socketexception')) {
    return 'dns';
  }
  if (text.contains('expense_kind') || text.contains('0015')) {
    return 'expense_kind_contract';
  }
  if (text.contains('timeout') ||
      text.contains('timed out') ||
      text.contains('انتهت مهلة')) {
    return 'timeout';
  }
  if (text.contains('ssl') ||
      text.contains('tls') ||
      text.contains('certificate')) {
    return 'tls';
  }
  final normalized = text.replaceAll(RegExp(r'\d+'), '#');
  final clipped = normalized.length > 160
      ? normalized.substring(0, 160)
      : normalized;
  return '${source ?? ''}:$clipped';
}

/// سقف السجلات المميزة بعد التجميع وانتهاؤها إن لم تتكرر —
/// نفس قيم Kotlin (40 سجلاً، 14 يوماً).
const int syncErrorMaxRecords = 40;
const Duration syncErrorRetention = Duration(days: 14);

/// هل سجل تعارض dead-letter يتيماً يُنظَّف تلقائياً؟ نعم فقط إن كان
/// سجل dead-letter صراحةً ولم يعد مقابله صف outbox معلّق/مدفون —
/// أي أن الصف وصل الخادم ونُظّف من الطابور أو تُجاهل صراحة.
/// التعارضات الحقيقية (دمج ثلاثي/lost_race/superseded/بوابة سحب)
/// لا تُمس أبداً بهذا التنظيف.
bool isOrphanedDeadLetterConflict({
  required String resolution,
  required bool hasOutboxRow,
}) {
  if (hasOutboxRow) return false;
  final r = resolution.toLowerCase();
  return r.contains('dead_letter') || r.contains('dead-letter');
}
