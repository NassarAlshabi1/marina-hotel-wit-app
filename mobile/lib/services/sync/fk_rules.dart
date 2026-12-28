// ══════════════════════════════════════════════════════════════════
//  fk_rules.dart — FK translation rules: server identity to local identity
// ══════════════════════════════════════════════════════════════════

// ─── قواعد ترجمة علاقات FK بين هوية الخادم والهوية المحلية ─────

/// نوع قاعدة FK:
/// - [numericPointer]: العمود الرقمي على الابن يحمل id الأب في فضاء
///   الخادم (D1) — تُترجم القيمة إلى id الصف المحلي عند التطبيق.
/// - [naturalKey]: العمود نصّي يحمل مفتاحاً عالمياً ثابتاً بين الأجهزة
///   (room_number أو local_uuid للأب) — القيمة تمر كما هي، والمطلوب
///   فقط التأكد من وجود الأب (وإلا يؤجَّل الصف).
enum FkKind { numericPointer, naturalKey }

class FkRule {
  const FkRule({
    required this.entity,
    required this.column,
    required this.kind,
    required this.parentTable,
    required this.parentKeyColumn,
    this.nullable = false,
    this.uuidCacheColumn,
    this.legacyServerBookingId = false,
    this.nullWhenUnresolvable = false,
    this.healFromCache = false,
    this.uuidOnly = false,
    this.deferWhenCompanionUnresolved = false,
    this.typeColumn,
    this.companionOnly = false,
  });

  /// كيان الابن (اسم جدول D1).
  final String entity;

  /// عمود FK على الابن.
  final String column;

  final FkKind kind;

  /// جدول الأب المحلي.
  final String parentTable;

  /// عمود المفتاح على الأب: 'id' للمؤشرات الرقمية، أو المفتاح الطبيعي
  /// (room_number / local_uuid) لقواعد naturalKey.
  final String parentKeyColumn;

  /// هل يقبل العمود NULL محلياً؟ (غير القابل للـ null بلا حل = تأجيل).
  final bool nullable;

  /// عمود uuid-cache على الابن يحمل local_uuid الأب — المفتاح العالمي
  /// الأول (مثل booking_uuid_cache / item_local_uuid).
  final String? uuidCacheColumn;

  /// جرّب أيضاً فضاء Appwrite القديم: server_booking_id على الابن ضد
  /// server_booking_id على الأب (الصفوف المهاجرة من Appwrite تشترك
  /// في فضاء المعرفات هذا).
  final bool legacyServerBookingId;

  /// مؤشر ثانوي غير جوهري (cash_transaction_local_id): تعذّرت الترجمة
  /// → NULL بدل تعطيل دورة السحب كلها. لا يُستخدم إلا مع nullable.
  final bool nullWhenUnresolvable;

  /// ✅ (وثيقة §5.1 — 2026-11-05) شفاء المفتاح الطبيعي من العمود
  /// العالمي [uuidCacheColumn]: عندما تكون قيمة المفتاح الطبيعي على
  /// الابن (مثل booking_local_uuid) قديمة/مائلة ولا تطابق local_uuid
  /// لأي صف أب محلي، يُعاد اشتقاقها من العمود العالمي على نفس الصف
  /// (booking_uuid) مع المؤشرات الرقمية الشقيقة لنفس الأب — بلا
  /// تخمين من مبلغ/تاريخ، وفق عقد الربط الموحد (UUID أولاً).
  /// يُستخدم فقط مع kind = naturalKey.
  final bool healFromCache;

  /// ✅ (فجوة #14 — مطابقة Kotlin) المؤشر الرقمي على السلك فضاء
  /// معرّفات جهاز المرسل حصراً: لا يُوثق به ولا بظلّ server_id
  /// (قد يطابق رقماً محلياً/خادمياً مختلفاً صدفة). الحل بالرفيق
  /// [uuidCacheColumn] وحده؛ غيابه = إسقاط الرقمي (أو إبقاء رابط
  /// محلي مثبت سابقاً)، وحضوره بلا أب = إسقاط/تأجيل بحسب
  /// [nullWhenUnresolvable]/[deferWhenCompanionUnresolved].
  final bool uuidOnly;

  /// رفيق حاضر لكن الأب لم يصل بعد والرابط جوهري (ديون/دفعات
  /// راتب/إلغاء دفعة): تأجيل الصف بدل إسقاط الرابط (نمط Kotlin
  /// Deferred) حتى يصل الأب في صفحة/دورة لاحقة.
  final bool deferWhenCompanionUnresolved;

  /// عمود نوع الأب للمؤشرات متعددة الأشكال (reference_type /
  /// entity_type): جدول الأب يُشتق من قيمته وقت الحل، و[parentTable]
  /// عندها فارغ. نوع غير معروف = لا جدول يُحلّ منه فيُسقط الرقمي
  /// ويبقى الرفيق رابطاً عابراً (نمط Kotlin).
  final String? typeColumn;

  /// لا جدول أب متزامناً أصلاً (register_id): الرفيق
  /// [uuidCacheColumn] هو الرابط العابر وحده، والرقمي الخام
  /// يُسقط دائماً عند حضور الرفيق، ويُبقى فقط رابط محلي مثبت
  /// سابقاً عند غياب الرفيق (نمط Kotlin register_uuid).
  final bool companionOnly;
}

/// خريطة علاقات FK المحلية التي تحمل هوية خادمية — مستخرجة آلياً من
/// local_db.dart (كل .references) وschema.sql الخادمي.
///
/// ملاحظات:
///  * price_adjustments أعمدتها كلها uuid عالمية بلا قيود FK
///    محلية — تمر بلا ترجمة، فلا قاعدة لها هنا. أما payment_voids
///    فعمودها الرقمي original_payment_id NOT NULL محلياً ويُحلّ
///    من original_payment_uuid حصراً (قاعدة uuidOnly أدناه).
///  * bookings.room_number → rooms.room_number مفتاح طبيعي ثابت بين
///    الأجهزة (نفس النص)، المطلوب وجود الغرفة فقط.
///  * قواعد uuidOnly (فجوة #14): الرقمي على السلك فضاء مرسل لا
///    يُكتب خاماً أبداً — يُحلّ بالرفيق أو يُسقط/يُؤجَّل.
const List<FkRule> fkRules = [
  // الحجوزات: room_number مفتاح طبيعي على الغرف.
  FkRule(
    entity: 'bookings',
    column: 'room_number',
    kind: FkKind.naturalKey,
    parentTable: 'rooms',
    parentKeyColumn: 'room_number',
  ),
  // ليالي الحجز → الحجز.
  FkRule(
    entity: 'booking_nights',
    column: 'booking_local_id',
    kind: FkKind.numericPointer,
    parentTable: 'bookings',
    parentKeyColumn: 'id',
    uuidCacheColumn: 'booking_uuid_cache',
    legacyServerBookingId: true,
    uuidOnly: true,
    deferWhenCompanionUnresolved: true,
  ),
  // ملاحظات الحجز → الحجز. يُرسل booking_uuid_cache في الحمولة (عمود
  // D1 أُضيف بهجرة 0016) فيُحلّ أولاً بالمفتاح العالمي؛ صفوف قديمة بلا
  // الحقل تبقى على ظلّ server_id للأب أو فضاء Appwrite.
  FkRule(
    entity: 'booking_notes',
    column: 'booking_id',
    kind: FkKind.numericPointer,
    parentTable: 'bookings',
    parentKeyColumn: 'id',
    uuidCacheColumn: 'booking_uuid_cache',
    legacyServerBookingId: true,
    uuidOnly: true,
    deferWhenCompanionUnresolved: true,
  ),
  // المدفوعات → الحجز (قابل للـ null — دفعة بلا حجز تمر بـ NULL).
  FkRule(
    entity: 'payments',
    column: 'booking_local_id',
    kind: FkKind.numericPointer,
    parentTable: 'bookings',
    parentKeyColumn: 'id',
    nullable: true,
    uuidCacheColumn: 'booking_uuid_cache',
    legacyServerBookingId: true,
    uuidOnly: true,
    deferWhenCompanionUnresolved: true,
  ),
  // المدفوعات → معاملة الصندوق: مؤشر ثانوي يُحلّ بالرفيق
  // cash_transaction_uuid حصراً (فجوة #14) — الرقمي الخام فضاء
  // الجهاز الدافع؛ تعذّر الحل → NULL مع بقاء الرفيق ولا يُعطَّل
  // السحب لمجرد مؤشر صندوق.
  FkRule(
    entity: 'payments',
    column: 'cash_transaction_local_id',
    kind: FkKind.numericPointer,
    parentTable: 'cash_transactions',
    parentKeyColumn: 'id',
    nullable: true,
    uuidCacheColumn: 'cash_transaction_uuid',
    nullWhenUnresolvable: true,
    uuidOnly: true,
  ),
  // المدفوعات → المستلِم (app_users): الرقمي فضاء مرسل ويُفلتر به
  // محلياً فلا يُكتب خاماً (قد يطابق مستخدماً محلياً مختلفاً) —
  // الحل بـ received_by_user_uuid أو NULL.
  FkRule(
    entity: 'payments',
    column: 'received_by_user_id',
    kind: FkKind.numericPointer,
    parentTable: 'app_users',
    parentKeyColumn: 'id',
    nullable: true,
    uuidCacheColumn: 'received_by_user_uuid',
    nullWhenUnresolvable: true,
    uuidOnly: true,
  ),
  // تسويات السعر → الحجز (بالمعرّفين معاً). الحسم الفعلي في
  // CloudflareSyncManager نظير Kotlin 85cbd466: رجل واردة بلا
  // حجز محلي تأجيل لا إسقاط رابط، وغياب الرجلين يبقي القائم.
  FkRule(
    entity: 'booking_price_adjustments',
    column: 'booking_local_id',
    kind: FkKind.numericPointer,
    parentTable: 'bookings',
    parentKeyColumn: 'id',
    nullable: true,
    uuidCacheColumn: 'booking_uuid',
    legacyServerBookingId: true,
    uuidOnly: true,
    deferWhenCompanionUnresolved: true,
  ),
  // ✅ (2026-11-05) المفتاح الطبيعي booking_local_uuid قد يصل قديماً
  // (نسخة أقدم من الحجز قبل استعادة نسخة احتياطية أعادت بناء local_uuid
  // الأب) بينما العمود العالمي booking_uuid على نفس الصف سليم —
  // الشفاء من العمود العالمي بدل تأجيل الصف للأبد (سجل مؤجل
  // booking_price_adjustments/5d874384 في تقرير 2026-11-05).
  FkRule(
    entity: 'booking_price_adjustments',
    column: 'booking_local_uuid',
    kind: FkKind.naturalKey,
    parentTable: 'bookings',
    parentKeyColumn: 'local_uuid',
    uuidCacheColumn: 'booking_uuid',
    healFromCache: true,
  ),
  // دورات الرواتب → الموظف.
  FkRule(
    entity: 'salary_cycles',
    column: 'employee_id',
    kind: FkKind.numericPointer,
    parentTable: 'employees',
    parentKeyColumn: 'id',
    uuidCacheColumn: 'employee_uuid',
    uuidOnly: true,
    deferWhenCompanionUnresolved: true,
  ),
  // دفعات الدورة → الدورة (سلّتان: موظف ثم دورة — ترتيب الأولويات
  // في إعادة المحاولة يضمن اكتمال السلسلة). الدورة بالرفيق
  // cycle_uuid حصراً (فجوة #14): cycle_id الرقمي فضاء مرسل،
  // ورفيق بلا دورة محلية = تأجيل لا رقم خاطئ.
  FkRule(
    entity: 'salary_payments',
    column: 'cycle_id',
    kind: FkKind.numericPointer,
    parentTable: 'salary_cycles',
    parentKeyColumn: 'id',
    uuidCacheColumn: 'cycle_uuid',
    uuidOnly: true,
    deferWhenCompanionUnresolved: true,
  ),
  // السحب من الراتب → الموظف.
  FkRule(
    entity: 'salary_withdrawals',
    column: 'employee_id',
    kind: FkKind.numericPointer,
    parentTable: 'employees',
    parentKeyColumn: 'id',
    uuidCacheColumn: 'employee_uuid',
    uuidOnly: true,
    deferWhenCompanionUnresolved: true,
  ),
  // سجلات ترحيل الراتب → الموظف.
  // ✅ (2026-11-05 — وثيقة §3.4/§5.1 بالصيغة snake_case) الموظف يُحل
  // أولاً من المفتاح العالمي employee_uuid (عمود D1 والمخطط المحلي
  // معاً — worker/schema.sql:713) قبل ظلّ server_id: موظف أُنشئ
  // محلياً ولم يُرفع بعد (server_id = NULL) أو اختلفت سايته كان يجعل
  // سجل الترحيل مؤجلاً للأبد رغم وجود الموظف محلياً (سجلا
  // salary_carry_over_logs مؤجلان في تقرير 2026-11-05). نفس نمط
  // salary_cycles وsalary_withdrawals أعلاه.
  FkRule(
    entity: 'salary_carry_over_logs',
    column: 'employee_id',
    kind: FkKind.numericPointer,
    parentTable: 'employees',
    parentKeyColumn: 'id',
    uuidCacheColumn: 'employee_uuid',
    uuidOnly: true,
    deferWhenCompanionUnresolved: true,
  ),
  // حركات المخزون → صنف المخزون (item_local_uuid مفتاح عالمي).
  FkRule(
    entity: 'inventory_transactions',
    column: 'item_id',
    kind: FkKind.numericPointer,
    parentTable: 'inventory_items',
    parentKeyColumn: 'id',
    uuidCacheColumn: 'item_local_uuid',
    uuidOnly: true,
    deferWhenCompanionUnresolved: true,
  ),
  // ─── فجوة #14: مؤشرات رقمية كانت تُكتب خاماً عند السحب ──────
  // المصروفات → الموظف: related_id يُحلّ من employee_uuid حصراً
  // (نمط Kotlin mapEmployeeReference): رفيق بلا موظف محلي =
  // تأجيل، وغياب الرفيق = إسقاط الرقمي مع إبقاء رابط مثبت،
  // وفك الربط الصريح (employee_link_cleared) يمسح في المحلّل.
  FkRule(
    entity: 'expenses',
    column: 'related_id',
    kind: FkKind.numericPointer,
    parentTable: 'employees',
    parentKeyColumn: 'id',
    nullable: true,
    uuidCacheColumn: 'employee_uuid',
    uuidOnly: true,
    deferWhenCompanionUnresolved: true,
  ),
  // الديون → الحجز: booking_local_id على السلك فضاء مرسل؛
  // booking_uuid_cache هو المفتاح. رفيق بلا حجز محلي = تأجيل،
  // وغياب الرفيق = إسقاط الرقمي (رابط محلي مثبت يبقى).
  FkRule(
    entity: 'debts',
    column: 'booking_local_id',
    kind: FkKind.numericPointer,
    parentTable: 'bookings',
    parentKeyColumn: 'id',
    nullable: true,
    uuidCacheColumn: 'booking_uuid_cache',
    uuidOnly: true,
    deferWhenCompanionUnresolved: true,
  ),
  // المصروفات → معاملة الصندوق بالرفيق cash_transaction_uuid.
  FkRule(
    entity: 'expenses',
    column: 'cash_transaction_id',
    kind: FkKind.numericPointer,
    parentTable: 'cash_transactions',
    parentKeyColumn: 'id',
    nullable: true,
    uuidCacheColumn: 'cash_transaction_uuid',
    nullWhenUnresolvable: true,
    uuidOnly: true,
  ),
  // السحب من الراتب → المصروف المرآة بالرفيق expense_uuid:
  // الرقمي الخام كان يُطابَق مصروفاً محلياً مختلفاً صدفةً فيُحذف
  // من العدّ النقدي. غير المحلول = NULL مع بقاء الرفيق.
  FkRule(
    entity: 'salary_withdrawals',
    column: 'expense_id',
    kind: FkKind.numericPointer,
    parentTable: 'expenses',
    parentKeyColumn: 'id',
    nullable: true,
    uuidCacheColumn: 'expense_uuid',
    nullWhenUnresolvable: true,
    uuidOnly: true,
  ),
  // حركات المخزون → المستخدم بالرفيق user_uuid.
  FkRule(
    entity: 'inventory_transactions',
    column: 'user_id',
    kind: FkKind.numericPointer,
    parentTable: 'app_users',
    parentKeyColumn: 'id',
    nullable: true,
    uuidCacheColumn: 'user_uuid',
    nullWhenUnresolvable: true,
    uuidOnly: true,
  ),
  // معاملات الصندوق → المرجع متعدد الأشكال (reference_type +
  // reference_uuid): جدول الأب من النوع وقت الحل.
  FkRule(
    entity: 'cash_transactions',
    column: 'reference_id',
    kind: FkKind.numericPointer,
    parentTable: '',
    parentKeyColumn: 'id',
    nullable: true,
    uuidCacheColumn: 'reference_uuid',
    nullWhenUnresolvable: true,
    uuidOnly: true,
    typeColumn: 'reference_type',
  ),
  // معاملات الصندوق → المنشئ بالرفيق created_by_uuid.
  FkRule(
    entity: 'cash_transactions',
    column: 'created_by',
    kind: FkKind.numericPointer,
    parentTable: 'app_users',
    parentKeyColumn: 'id',
    nullable: true,
    uuidCacheColumn: 'created_by_uuid',
    nullWhenUnresolvable: true,
    uuidOnly: true,
  ),
  // معاملات الصندوق → السجل: لا جدول سجلات متزامناً — الرفيق
  // register_uuid وحده الرابط العابر والرقمي يُسقط.
  FkRule(
    entity: 'cash_transactions',
    column: 'register_id',
    kind: FkKind.numericPointer,
    parentTable: '',
    parentKeyColumn: 'id',
    nullable: true,
    uuidCacheColumn: 'register_uuid',
    nullWhenUnresolvable: true,
    uuidOnly: true,
    companionOnly: true,
  ),
  // سجلات التدقيق → الكيان متعدد الأشكال (entity_type +
  // entity_uuid): نوع غير معروف = إسقاط الرقمي وبقاء الرفيق.
  FkRule(
    entity: 'audit_logs',
    column: 'entity_id',
    kind: FkKind.numericPointer,
    parentTable: '',
    parentKeyColumn: 'id',
    nullable: true,
    uuidCacheColumn: 'entity_uuid',
    nullWhenUnresolvable: true,
    uuidOnly: true,
    typeColumn: 'entity_type',
  ),
  // إلغاء الدفعة → الدفعة الأصلية: NOT NULL محلياً ويُحلّ من
  // original_payment_uuid حصراً؛ غير المحلول يُؤجَّل (لا صفر
  // ولا رقم جهاز آخر).
  FkRule(
    entity: 'payment_voids',
    column: 'original_payment_id',
    kind: FkKind.numericPointer,
    parentTable: 'payments',
    parentKeyColumn: 'id',
    uuidCacheColumn: 'original_payment_uuid',
    uuidOnly: true,
    deferWhenCompanionUnresolved: true,
  ),
];

/// جدول الأب المحلي لقيم النوع متعددة الأشكال (reference_type /
/// entity_type) — مطابقة خريطة Kotlin في SyncIngestorRegistry/
/// OutboxRepository. قيمة غير معروفة = null (لا جدول يُحلّ منه).
String? fkParentTableForType(String? rawType) {
  switch (rawType?.trim().toLowerCase()) {
    case 'payment':
    case 'payments':
      return 'payments';
    case 'expense':
    case 'expenses':
      return 'expenses';
    case 'booking':
    case 'bookings':
      return 'bookings';
    case 'debt':
    case 'debts':
      return 'debts';
    case 'salary_withdrawal':
    case 'salary_withdrawals':
      return 'salary_withdrawals';
    case 'cash_transaction':
    case 'cash_transactions':
      return 'cash_transactions';
    case 'room':
    case 'rooms':
      return 'rooms';
    case 'employee':
    case 'employees':
      return 'employees';
    case 'booking_night':
    case 'booking_nights':
      return 'booking_nights';
    case 'inventory_item':
    case 'inventory_items':
      return 'inventory_items';
    case 'blacklist':
    case 'blacklist_entries':
      return 'blacklist_entries';
    // أنواع entity_type في audit_logs قد تحمل اسم الجدول نفسه.
    case 'booking_notes':
    case 'booking_price_adjustments':
    case 'guest_infos':
    case 'shift_notes':
    case 'salary_cycles':
    case 'salary_payments':
    case 'salary_carry_over_logs':
    case 'audit_logs':
    case 'payment_voids':
    case 'price_adjustments':
    case 'inventory_transactions':
    case 'app_users':
    case 'hotel_day_ledger':
    case 'custom_list_items':
      return rawType!.trim().toLowerCase();
    default:
      return null;
  }
}

final Map<String, List<FkRule>> fkRulesByEntity = (() {
  final map = <String, List<FkRule>>{};
  for (final rule in fkRules) {
    map.putIfAbsent(rule.entity, () => <FkRule>[]).add(rule);
  }
  return map;
})();
