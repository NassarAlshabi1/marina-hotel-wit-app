// ══════════════════════════════════════════════════════════════════
//  wire_field_parity.dart — مطابقة أسماء الحقول بين Dart وKotlin
// ══════════════════════════════════════════════════════════════════
//
// تدقيق الجداول/الحقول (Dart مقابل Kotlin cb4e82534): ثلاثة أسماء
// تختلف بين الطرفين، وبقية الفروق أعمدة غائبة محلياً أُضيفت في
// migration 77 (رفقاء UUID وغيرها) فتُحفظ كما هي بلا ترجمة:
//
// | الكيان | Kotlin/D1 (السلك) | Dart المحلي (Drift) |
// | --- | --- | --- |
// | employees | employee_id | employee_i_d |
// | inventory_items | current_quantity (محلي Kotlin) / quantity (D1) | quantity |
// | inventory_transactions | transaction_type (محلي Kotlin) / movement_type (D1) | movement_type |
//
// الاتجاهان هنا معاً، بنفس عقد SyncWireFields في Kotlin:
//  • السحب: القيمة الواردة بالاسم الغريب تُنسخ إلى العمود المحلي
//    فقط إن كان المحلي غائباً/فارغاً — لا نطمس قيمة محلية أدق،
//    والاسم الغريب يبقى في الخريطة (فلترة الأعمدة المحلية تسقطه).
//  • الرفع: تُرآى القيمة المحلية إلى الاسم المقابل بجانبها —
//    الخادم يفلتر غير المعروف، وإبقاء الاسمين يجعل الحمولة
//    مقروءة للطرفين. مفتاح حاضر بقيمة null قصدُ مسح صريح فيُرآى
//    أيضاً، وإلا بقيت القيمة الخادمية القديمة.

/// اسم السلك/Kotlin → العمود المحلي في Dart (اتجاه السحب).
const Map<String, Map<String, String>> wireToLocalAliases = {
  'employees': {'employee_id': 'employee_i_d'},
  'inventory_items': {'current_quantity': 'quantity'},
  'inventory_transactions': {'transaction_type': 'movement_type'},
  // أعمدة D1 الإرثية للقائمة السوداء (نظير localAliases في
  // SyncWireFields عند Kotlin): المحلي name/national_id/phone/
  // active — بلا الترجمة تُسقط قيم guest_*/is_active عند
  // الفلترة إن غاب الاسم المحلي أو فرغ. المفتاحان معاً لأن
  // الاستدعاء يمر باسم الجدول المحلي (blacklist_entries)
  // واسم الكيان على السلك blacklist.
  'blacklist': {
    'guest_name': 'name',
    'guest_id_number': 'national_id',
    'guest_phone': 'phone',
    'is_active': 'active',
  },
  'blacklist_entries': {
    'guest_name': 'name',
    'guest_id_number': 'national_id',
    'guest_phone': 'phone',
    'is_active': 'active',
  },
};

/// العمود المحلي في Dart → الاسم المقابل على السلك (اتجاه الرفع).
const Map<String, Map<String, String>> localToWireMirrors = {
  'employees': {'employee_i_d': 'employee_id'},
  'inventory_items': {'quantity': 'current_quantity'},
  'inventory_transactions': {'movement_type': 'transaction_type'},
};

/// يطبّق ترجمة السحب على [record] في مكانه. [entityOrTable] اسم
/// الكيان أو الجدول المحلي — متطابقان للكيانات الثلاثة المعنية.
void applyWireFieldAliases(
  String entityOrTable,
  Map<String, dynamic> record,
) {
  final aliases = wireToLocalAliases[entityOrTable];
  if (aliases == null) return;
  for (final entry in aliases.entries) {
    if (!record.containsKey(entry.key)) continue;
    final incoming = record[entry.key];
    final current = record[entry.value];
    final currentIsBlank =
        current == null || (current is String && current.trim().isEmpty);
    if (!currentIsBlank) continue;
    record[entry.value] = incoming;
  }
}

/// يرآى الحقول المحلية إلى أسمائها المقابلة في حمولة الرفع [data]
/// في مكانها. لا يُخترع مفتاح غائب: الغياب يبقى غياباً.
void applyLocalFieldMirrors(String entity, Map<String, dynamic> data) {
  final mirrors = localToWireMirrors[entity];
  if (mirrors == null) return;
  for (final entry in mirrors.entries) {
    if (!data.containsKey(entry.key)) continue;
    data[entry.value] = data[entry.key];
  }
}
