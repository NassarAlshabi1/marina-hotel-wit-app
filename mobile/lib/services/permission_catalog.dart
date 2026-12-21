/// كتالوج الصلاحيات الموحّد — المصدر الوحيد للوحدات والعمليات
/// وتسمياتها العربية، يستخدمه محرر الصلاحيات وشاشة المستخدمين
/// وأي عرض ملخّص. مفاتيح التخزين لم تتغير: `module` قديم أو
/// `module.action` دقيق — لذا الحسابات الحالية تبقى متوافقة.
///
/// العمليات الخاصة الست (مطابقة Kotlin 1.0.0.253): `payments.void`
/// و`payments.discount` و`debts.settle` و`employees.withdraw`
/// و`notes.complete` و`bookings.checkout` — بنفس صيغة
/// `module.action` فلا ينكسر JSON المتزامن في `app_users.permissions`.
/// قواعد منحها الضمني في `AuthLocalStore.canPerform`: مفتاح الوحدة
/// القديم وحده لا يمنح أياً منها لغير الإداري، و`payments.delete`
/// لا يمنح الإلغاء/الخصم.
library;

class PermissionModule {
  const PermissionModule(this.key, this.label);
  final String key;
  final String label;
}

class PermissionAction {
  const PermissionAction(this.key, this.label, this.shortLabel);
  final String key;
  final String label;

  /// تسمية حرف واحد لشبكة المصفوفة المضغوطة.
  final String shortLabel;
}

abstract final class PermissionCatalog {
  /// الترتيب منطقي لسير العمل اليومي: لوحة → غرف → حجوزات → مدفوعات →
  /// ديون → مصروفات → مالية → تقارير → مخزون → موظفون → ملاحظات →
  /// معلومية → إعدادات (الأخيرة حساسة). عرضي فقط — الفحوص contains-based.
  static const List<PermissionModule> modules = [
    PermissionModule('dashboard', 'لوحة التحكم'),
    PermissionModule('rooms', 'الغرف'),
    PermissionModule('bookings', 'الحجوزات'),
    PermissionModule('payments', 'المدفوعات'),
    PermissionModule('debts', 'الديون'),
    PermissionModule('expenses', 'المصروفات'),
    PermissionModule('finance', 'المالية'),
    PermissionModule('reports', 'التقارير'),
    PermissionModule('inventory', 'المخزون'),
    PermissionModule('employees', 'الموظفون'),
    PermissionModule('notes', 'الملاحظات'),
    PermissionModule('information', 'المعلومية'),
    PermissionModule('settings', 'الإعدادات'),
  ];

  static const List<PermissionAction> actions = [
    PermissionAction('view', 'عرض', 'ع'),
    PermissionAction('create', 'إضافة', 'إ'),
    PermissionAction('update', 'تعديل', 'ت'),
    PermissionAction('delete', 'حذف', 'ح'),
  ];

  /// مفتاح إلغاء دفعة (void) — منح صريح أو دور إداري أو مدير/`all`.
  static const String paymentsVoid = 'payments.void';

  /// مفتاح خصم مبلغ — مدير/`all` أو منح صريح فقط.
  static const String paymentsDiscount = 'payments.discount';

  /// مفتاح سداد دين (كامل/جزئي).
  static const String debtsSettle = 'debts.settle';

  /// مفتاح سلفة/سحب/خصم موظف — مدير/`all` أو منح صريح فقط.
  static const String employeesWithdraw = 'employees.withdraw';

  /// مفتاح إنجاز ملاحظة (تعليمها مقروءة).
  static const String notesComplete = 'notes.complete';

  /// مفتاح تسجيل مغادرة (عادية/مبكرة).
  static const String bookingsCheckout = 'bookings.checkout';

  /// كل المفاتيح الخاصة الستة بترتيب الكتالوج.
  static const List<String> specialKeys = [
    bookingsCheckout,
    paymentsVoid,
    paymentsDiscount,
    debtsSettle,
    employeesWithdraw,
    notesComplete,
  ];

  /// عمليات خاصة بوحدة بعينها فوق الأربع الأساسية — حساسة وتُمنح
  /// صراحةً برقائقها في المصفوفة، ولا تُورَث من مفتاح الوحدة القديم.
  static const Map<String, List<PermissionAction>> specialActions = {
    'payments': [
      PermissionAction('void', 'إلغاء دفعة', 'ل'),
      PermissionAction('discount', 'خصم', 'خ'),
    ],
    'debts': [PermissionAction('settle', 'سداد دين', 'سد')],
    'employees': [PermissionAction('withdraw', 'سلفة / سحب', 'سل')],
    'notes': [PermissionAction('complete', 'إنجاز ملاحظة', 'نج')],
    'bookings': [PermissionAction('checkout', 'تسجيل مغادرة', 'مغ')],
  };

  static List<String> get moduleKeys => [for (final m in modules) m.key];

  static List<String> get actionKeys => [for (final a in actions) a.key];

  /// كل عمليات وحدة: الأساسية ثم الخاصة بها إن وجدت.
  static List<PermissionAction> actionsForModule(String moduleKey) => [
    ...actions,
    ...?specialActions[moduleKey],
  ];

  /// هل العملية خاصة (حساسة) بهذه الوحدة؟
  static bool isSpecialAction(String moduleKey, String actionKey) =>
      specialActions[moduleKey]?.any((a) => a.key == actionKey) ?? false;

  static List<String> keysForModule(String moduleKey) => [
    for (final a in actionsForModule(moduleKey)) '$moduleKey.${a.key}',
  ];

  /// مفاتيح العمليات الأساسية الأربع فقط لوحدة — طيّها في المفتاح
  /// القديم لا يمس المفاتيح الخاصة.
  static List<String> baseKeysForModule(String moduleKey) => [
    for (final a in actions) '$moduleKey.${a.key}',
  ];

  /// كل المفاتيح التي يعرضها محرر الصلاحيات: مفاتيح الوحدات القديمة
  /// (للتوافق) ثم المفاتيح الدقيقة لكل وحدة.
  static List<String> get editorKeys => [
    ...moduleKeys,
    for (final m in modules) ...keysForModule(m.key),
  ];

  static String moduleLabel(String key) => switch (key) {
    'dashboard' => 'لوحة التحكم',
    'rooms' => 'الغرف',
    'bookings' => 'الحجوزات',
    'payments' => 'المدفوعات',
    'debts' => 'الديون',
    'employees' => 'الموظفون',
    'expenses' => 'المصروفات',
    'finance' => 'المالية',
    'reports' => 'التقارير',
    'notes' => 'الملاحظات',
    'information' => 'المعلومية',
    'settings' => 'الإعدادات',
    'inventory' => 'المخزون',
    _ => key,
  };

  static String actionLabel(String key) {
    for (final a in actions) {
      if (a.key == key) return a.label;
    }
    for (final list in specialActions.values) {
      for (final a in list) {
        if (a.key == key) return a.label;
      }
    }
    return key;
  }

  /// تسمية عربية لأي مفتاح: قديم (`payments`) أو دقيق (`payments.view`).
  static String labelFor(String key) {
    final dot = key.indexOf('.');
    if (dot < 0) {
      return key == 'all' ? 'كل الصلاحيات' : moduleLabel(key);
    }
    final module = key.substring(0, dot);
    final action = key.substring(dot + 1);
    // العملية الخاصة تسميتها كاملة بذاتها («إلغاء دفعة» لا
    // «إلغاء دفعة المدفوعات»).
    for (final a in specialActions[module] ?? const <PermissionAction>[]) {
      if (a.key == action) return a.label;
    }
    return '${actionLabel(action)} ${moduleLabel(module)}';
  }

  /// تنقية مجموعة صلاحيات قادمة من الواجهة/التخزين: مفاتيح معروفة
  /// فقط (وحدة، أو وحدة.عملية معروفة — خاصة ضمناً — أو `all`) بلا
  /// تكرار وبترتيب الكتالوج، فلا تتسلل مفاتيح غريبة إلى JSON
  /// المتزامن ولا تسقط المفاتيح الخاصة عند الحفظ.
  static List<String> sanitize(Iterable<String> permissions) {
    final known = editorKeys.toSet();
    final cleaned = <String>{
      for (final raw in permissions)
        if (raw.trim() == 'all' || known.contains(raw.trim())) raw.trim(),
    };
    return [
      if (cleaned.contains('all')) 'all',
      for (final key in editorKeys)
        if (cleaned.contains(key)) key,
    ];
  }

  /// ملخّص مختصر لوحدة واحدة داخل مجموعة صلاحيات: يعيد اسم العمليات
  /// المملوكة ('الكل' عند امتلاك مفتاح الوحدة القديم أو `all` أو كل
  /// عمليات الوحدة الأساسية والخاصة). ملاحظة: «الكل» بالمفتاح القديم
  /// لا تعني منح العمليات الخاصة الحساسة — تلك بقواعدها في
  /// `AuthLocalStore.canPerform`؛ الملخّص يعكس مفتاح الوحدة.
  static String? moduleSummary(String moduleKey, Set<String> perms) {
    if (perms.contains(moduleKey) || perms.contains('all')) return 'الكل';
    final moduleActions = actionsForModule(moduleKey);
    final owned = [
      for (final a in moduleActions)
        if (perms.contains('$moduleKey.${a.key}')) a.label,
    ];
    if (owned.isEmpty) return null;
    if (owned.length == moduleActions.length) return 'الكل';
    return owned.join('، ');
  }

  /// ملخّص كامل مختصر لقائمة الصلاحيات — سطر واحد لكل وحدة مملوكة.
  static List<String> summarize(Set<String> perms) => [
    for (final m in modules)
      if (moduleSummary(m.key, perms) case final s?) '${m.label}: $s',
  ];
}
