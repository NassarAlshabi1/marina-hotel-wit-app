import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart' show Variable;
import 'package:shared_preferences/shared_preferences.dart';

import '../utils/app_logger.dart';
import '../utils/safe_prefs.dart';
import 'app_user_session_guard.dart';
import 'daos/outbox_dao.dart';
import 'local_db.dart';
import 'password_hasher.dart';
import 'permission_catalog.dart';

enum AuthType { local }

/// قراءة/كتابة نسخة الحسابات السحابية الآمنة — قابلة للحقن في الاختبارات.
abstract interface class AuthAccountCache {
  Future<String?> read(String key);
  Future<void> write(String key, String value);
}

typedef CloudAccountsLoader =
    Future<Map<String, Map<String, dynamic>>> Function({bool includeInactive});

class AuthLocalStore {
  AuthLocalStore({
    AuthAccountCache? accountCache,
    CloudAccountsLoader? cloudAccountsLoader,
  }) : _accountCache = accountCache ?? _MemoryAuthAccountCache(),
       _cloudAccountsLoader = cloudAccountsLoader;

  final AuthAccountCache _accountCache;
  final CloudAccountsLoader? _cloudAccountsLoader;

  static const _kCachedCloudAccounts = 'cached_cloud_accounts_v1';

  String _cloudDocumentId(String username) {
    final legacyId = 'user_$username';
    final validLegacy =
        legacyId.length <= 36 &&
        RegExp(r'^[A-Za-z0-9._-]+$').hasMatch(legacyId);
    if (validLegacy) return legacyId;

    final digest = sha256.convert(utf8.encode(username)).toString();
    return 'user_${digest.substring(0, 31)}';
  }

  /// ✅ (2026-09-05) حمولة مزامنة app_users بصيغة snake_case مطابقة
  /// لأعمدة جدول app_users في D1 (worker/schema.sql و
  /// migrations/0003_app_users.sql — مرآة جدول Drift المحلي AppUsers).
  ///
  /// لماذا snake_case؟ طبقة Cloudflare تُرشّح مفاتيح الحمولة مقابل
  /// أعمدة الجدول فعلياً (worker database.ts getTableColumns في
  /// createRecord/updateRecord) — المفاتيح camelCase القديمة
  /// (updatedAt/lastModified/…) كانت تُسقط صمتاً، و requireEntityId
  /// (worker sync.ts:60) يطلب local_uuid صراحة وإلا فشلت العملية
  /// ورست في dead-letter. هذا يوحّد app_users مع بقية الكيانات التي
  /// تبني حمولاتها من صفوف Drift (أعمدة snake_case).
  ///
  /// الهوية: local_uuid = معرف المستند السحابي الحتمي [_cloudDocumentId]
  /// — نفسها التي تستخدمها عمليات Outbox القائمة.
  static Map<String, dynamic> appUsersSyncPayload({
    required String localUuid,
    required int now,
    String? username,
    String? password,
    String? fullName,
    String? userType,
    String? permissionsJson,
    bool? active,
    int? lastLogin,
    int? credentialsVersion,
    String? role,
    int version = 1,
    String? deviceId,
    bool tombstone = false,
  }) {
    return <String, dynamic>{
      'local_uuid': localUuid,
      'updated_at': now,
      'last_modified': now,
      'last_modified_epoch': now,
      'version': version,
      'vector_clock': jsonEncode(<String, int>{
        if (deviceId != null && deviceId.isNotEmpty) deviceId: 1,
      }),
      if (deviceId != null && deviceId.isNotEmpty) 'device_id': deviceId,
      'origin': 'local',
      if (tombstone) 'deleted_at': now,
      if (username != null) 'username': username,
      if (password != null) 'password': password,
      if (fullName != null) 'full_name': fullName,
      if (userType != null) 'user_type': userType,
      if (role != null) 'role': role,
      if (permissionsJson != null) 'permissions': permissionsJson,
      if (active != null) 'active': active ? 1 : 0,
      if (lastLogin != null) 'last_login': lastLogin,
      if (credentialsVersion != null) 'credentials_version': credentialsVersion,
    };
  }

  static const _kCurrentUser = 'current_user';
  static const _kPermissionsMap = 'user_permissions';
  static const _kCustomAccounts = 'custom_accounts';
  static const _kRememberMe = 'remember_me';
  static const _kAuthType = 'auth_type';

  /// مفاتيح الوحدات والعمليات — المصدر الوحيد `PermissionCatalog`؛
  /// هذه التفويضات تبقي الاستدعاءات القديمة تعمل دون تغيير.
  static List<String> get permissionKeys => PermissionCatalog.moduleKeys;

  /// صلاحيات العمليات الدقيقة. وجود المفتاح القديم للقسم يبقى متوافقاً
  /// ويمنح نفس صلاحيات الإصدار السابق، بينما المفاتيح الجديدة تسمح بالفصل
  /// بين القراءة والإضافة والتعديل والحذف.
  static List<String> get operationPermissionKeys =>
      PermissionCatalog.actionKeys;

  static List<String> permissionKeysForModule(String module) =>
      PermissionCatalog.keysForModule(module);

  /// مفاتيح محرر المستخدمين: المفاتيح القديمة للتوافق، ثم العمليات الدقيقة.
  static List<String> get permissionEditorKeys => PermissionCatalog.editorKeys;

  static String operationLabel(String action) =>
      PermissionCatalog.actionLabel(action);

  /// أدوار الإدارة: من يملك تعديل أو حذف سجلات موجودة.
  /// الإضافة والعرض متاحان لكل مستخدم قادر على دخول الوحدة.
  static bool isManagerialRole(String? userType) =>
      userType == 'admin' || userType == 'manager' || userType == 'supervisor';

  static bool _isAdmin(String? userType, List<String> permissions) =>
      userType == 'admin' || permissions.contains('all');

  static bool _canManage(String? userType, List<String> permissions) =>
      isManagerialRole(userType) || permissions.contains('all');

  /// إلغاء دفعة (void) — قواعد المنح (مطابقة Kotlin): المدير/`all`
  /// دائماً؛ المفتاح الصريح `payments.void` يمنح أي دور؛ الدور
  /// الإداري (manager/supervisor) يبقى مانحاً كما كان قبل المفتاح
  /// حتى لا تنكسر الحسابات القائمة. مفتاح `payments` القديم
  /// و`payments.delete` لا يمنحان الإلغاء ضمنياً.
  static bool canVoidPayments({
    required String? userType,
    required List<String> permissions,
  }) =>
      _isAdmin(userType, permissions) ||
      _canManage(userType, permissions) ||
      permissions.contains(PermissionCatalog.paymentsVoid);

  /// المدير الكامل في التسوية: admin/`all` أو دور manager، بلا
  /// مفتاح. المشرف وحده لا يرث.
  static bool isSettlementManager({
    required String? userType,
    required List<String> permissions,
  }) =>
      _isAdmin(userType, permissions) ||
      userType?.trim().toLowerCase() == 'manager';

  /// خصم/زيادة مبلغ: المدير الكامل ولو بلا مفتاح
  /// `payments.discount`، أو صاحب المفتاح الصريح. لا المشرف
  /// ولا مفتاح `payments` القديم ولا `payments.delete`.
  static bool canDiscountPayments({
    required String? userType,
    required List<String> permissions,
  }) =>
      isSettlementManager(userType: userType, permissions: permissions) ||
      permissions.contains(PermissionCatalog.paymentsDiscount);

  /// عرض التخفيض/الزيادة بحسب الصلاحية، وللمدير عرض كامل.
  static bool canViewPriceAdjustments({
    required String? userType,
    required List<String> permissions,
  }) => canDiscountPayments(userType: userType, permissions: permissions);

  /// تصحيح/إلغاء/سريان تعديل سعر بأثر رجعي: للمدير الكامل فقط
  /// (ولو بلا مفتاح الخصم)؛ صاحب المفتاح وحده يغيّر من اليوم/
  /// المستقبل ويوقف من اليوم، ولا يمسّ الماضي.
  static bool canRetroactivePriceCorrection({
    required String? userType,
    required List<String> permissions,
  }) => isSettlementManager(userType: userType, permissions: permissions);

  /// حارس جلسة للتصحيح الرجعي بنفس عقد [requireSessionPermission]:
  /// بلا جلسة محفوظة (مسار نظام/اختبار) لا حجب، وبجلسة يُشترط
  /// مدير كامل ولو بلا مفتاح.
  Future<void> requireRetroactivePriceCorrection(
    String deniedMessage,
  ) async {
    final user = await loadCurrentUser();
    if (user == null) return;
    final rawPerms = user['permissions'];
    final permissions = rawPerms is List
        ? [for (final e in rawPerms) e.toString()]
        : const <String>[];
    final allowed = canRetroactivePriceCorrection(
      userType: user['user_type']?.toString(),
      permissions: permissions,
    );
    if (!allowed) throw StateError(deniedMessage);
  }

  /// سداد دين كامل/جزئي: المدير/`all` أو `debts.settle` الصريح، أو
  /// من يملك `debts.update` فعلياً عبر [canPerform] (يملك السداد
  /// أصلاً من حوار تعديل الدين). المفتاح القديم وحده وview/create
  /// لغير الإداري لا يمنحانه ضمنياً.
  static bool canSettleDebts({
    required String? userType,
    required List<String> permissions,
  }) =>
      _isAdmin(userType, permissions) ||
      permissions.contains(PermissionCatalog.debtsSettle) ||
      canPerform(
        userType: userType,
        permissions: permissions,
        module: 'debts',
        action: 'update',
      );

  /// سلفة/سحب/خصم موظف (نقد يخرج): المدير/`all` أو المفتاح الصريح
  /// `employees.withdraw` فقط — لا الدور الإداري ولا
  /// `employees.update` ولا المفتاح القديم. الحارس نفسه يغطي مسار
  /// مصروف «رواتب» فلا التفاف.
  static bool canWithdrawEmployee({
    required String? userType,
    required List<String> permissions,
  }) =>
      _isAdmin(userType, permissions) ||
      permissions.contains(PermissionCatalog.employeesWithdraw);

  /// إنجاز ملاحظة: المدير/`all` أو `notes.complete` الصريح، أو من
  /// يملك `notes.update` فعلياً عبر [canPerform]. المفتاح القديم
  /// وview/create لغير الإداري لا يمنحانه ضمنياً.
  static bool canCompleteNotes({
    required String? userType,
    required List<String> permissions,
  }) =>
      _isAdmin(userType, permissions) ||
      permissions.contains(PermissionCatalog.notesComplete) ||
      canPerform(
        userType: userType,
        permissions: permissions,
        module: 'notes',
        action: 'update',
      );

  /// تسجيل مغادرة من المدفوعات (عادية/مبكرة): المدير/`all` أو
  /// `bookings.checkout` الصريح، أو من يملك `bookings.update`
  /// فعلياً عبر [canPerform]. المفتاح القديم وview/create لغير
  /// الإداري لا يمنحانه ضمنياً.
  static bool canCheckoutBookings({
    required String? userType,
    required List<String> permissions,
  }) =>
      _isAdmin(userType, permissions) ||
      permissions.contains(PermissionCatalog.bookingsCheckout) ||
      canPerform(
        userType: userType,
        permissions: permissions,
        module: 'bookings',
        action: 'update',
      );

  /// يتحقق من صلاحية عملية محددة مع إبقاء الحسابات الحالية متوافقة.
  /// القاعدة: view/create متاحان لكل مستخدم يملك دخول الوحدة؛
  /// update/delete مقيّدان بالدور الإداري أو المفتاح الدقيق الصريح.
  /// العمليات الخاصة الست لها قواعدها الصريحة أعلاه، لا قاعدة
  /// update/delete العامة (التي كانت ستمنح الخصم لكل إداري).
  static bool canPerform({
    required String? userType,
    required List<String> permissions,
    required String module,
    required String action,
  }) {
    if (module == 'payments' && action == 'void') {
      return canVoidPayments(userType: userType, permissions: permissions);
    }
    if (module == 'payments' && action == 'discount') {
      return canDiscountPayments(userType: userType, permissions: permissions);
    }
    if (module == 'debts' && action == 'settle') {
      return canSettleDebts(userType: userType, permissions: permissions);
    }
    if (module == 'employees' && action == 'withdraw') {
      return canWithdrawEmployee(userType: userType, permissions: permissions);
    }
    if (module == 'notes' && action == 'complete') {
      return canCompleteNotes(userType: userType, permissions: permissions);
    }
    if (module == 'bookings' && action == 'checkout') {
      return canCheckoutBookings(userType: userType, permissions: permissions);
    }
    if (_isAdmin(userType, permissions)) return true;
    final canEnter =
        permissions.contains(module) ||
        permissions.any((k) => k.startsWith('$module.'));
    if (!canEnter) return false;
    if (action == 'view' || action == 'create') return true;
    // الفعل الصريح «module.action» يمنح الفعل نفسه — صلاحية
    // expenses.update تمنح التعديل دون الحذف.
    return isManagerialRole(userType) ||
        permissions.contains('$module.$action');
  }

  /// يستخدم لحارس الصفحة والقائمة: يكفي امتلاك أي صلاحية تشغيلية
  /// (مفتاح خاص وحده — كـ`debts.settle` لمحصّل — يفتح وحدته).
  static bool canAccessModule({
    required String? userType,
    required List<String> permissions,
    required String module,
  }) {
    if (_isAdmin(userType, permissions)) return true;
    return permissions.any((k) => k == module || k.startsWith('$module.'));
  }

  /// حارس خدمة/مستودع: يقرأ مستخدم الجلسة المحفوظ ويرفض برسالة
  /// واضحة إن وُجدت جلسة ولا تملك العملية. غياب جلسة محفوظة =
  /// مسار نظامي/اختبار داخلي لا واجهة مستخدم (الواجهة لا تُفتح
  /// بلا دخول، والدخول يحفظ الجلسة دائماً) فلا يُكسر تتابع داخلي
  /// كحذف نزيل أو مرآة راتب. الإخفاء في الواجهة طبقة أولى فقط.
  Future<void> requireSessionPermission(
    String module,
    String action,
    String deniedMessage,
  ) async {
    final user = await loadCurrentUser();
    if (user == null) return;
    final rawPerms = user['permissions'];
    final permissions = rawPerms is List
        ? [for (final e in rawPerms) e.toString()]
        : const <String>[];
    final allowed = canPerform(
      userType: user['user_type']?.toString(),
      permissions: permissions,
      module: module,
      action: action,
    );
    if (!allowed) throw StateError(deniedMessage);
  }

  /// تبسيط محرر الصلاحيات — مجمّع حسب القسم: هل القسم ممنوح
  /// بالكامل؟ (المفتاح القديم وحده أو العمليات الأساسية الأربع
  /// معاً). العمليات الخاصة لا تدخل في «الكل» — تُمنح برقائقها
  /// الصريحة وحدها. قراءة فقط، لا تغيّر التخزين.
  static bool moduleFullyGranted(List<String> permissions, String module) =>
      permissions.contains(module) ||
      PermissionCatalog.baseKeysForModule(module).every(permissions.contains);

  /// نسخة جديدة من القائمة بعد منح/سحب قسم كامل — مطبّعة تخزينياً:
  /// المنح يخزّن المفتاح القديم وحده للعمليات الأساسية، والسحب
  /// يزيله وعملياته الأساسية. المفاتيح الخاصة للوحدة تبقى كما هي
  /// في الحالتين (منح القسم لا يمنحها وسحبه لا يسحبها صمتاً) —
  /// إلغاؤها من رقائقها الصريحة فقط. لا تمس بقية الأقسام.
  static List<String> withModuleGranted(
    List<String> permissions,
    String module,
    bool granted,
  ) {
    final baseKeys = PermissionCatalog.baseKeysForModule(module).toSet();
    final next = List<String>.from(permissions)
      ..removeWhere((k) => k == module || baseKeys.contains(k));
    if (granted) next.add(module);
    return next;
  }

  /// نسخة جديدة بعد تبديل عملية واحدة — مع تطبيع يحفظ الدلالة:
  /// إكمال العمليات الأساسية الأربع يطويها في المفتاح القديم وحده
  /// (المفاتيح الخاصة تبقى)، وإسقاط عملية أساسية من مفتاح قديم
  /// يفكّه إلى الثلاث الباقية، ومنح عملية أساسية مغطاة بالمفتاح
  /// القديم أصلاً = بلا تغيير. العملية الخاصة مستقلة تماماً:
  /// منحها يضيف مفتاحها الصريح ولو وُجد المفتاح القديم (الذي لا
  /// يمنحها)، وسحبها يزيل مفتاحها فقط دون فكّ المفتاح القديم.
  static List<String> withOperationToggled(
    List<String> permissions,
    String module,
    String action,
    bool granted,
  ) {
    final key = '$module.$action';
    final next = List<String>.from(permissions);
    if (PermissionCatalog.isSpecialAction(module, action)) {
      if (granted) {
        if (!next.contains(key)) next.add(key);
      } else {
        next.remove(key);
      }
      return next;
    }
    if (granted) {
      if (next.contains(module) || next.contains(key)) return next;
      next.add(key);
      final ops = PermissionCatalog.baseKeysForModule(module);
      if (ops.every(next.contains)) {
        next
          ..removeWhere(ops.contains)
          ..add(module);
      }
      return next;
    }
    if (next.contains(module)) {
      next.removeWhere((k) => k == module);
      for (final op in PermissionCatalog.baseKeysForModule(module)) {
        if (op != key && !next.contains(op)) next.add(op);
      }
      return next;
    }
    next.remove(key);
    return next;
  }

  /// حساب ثابت للوصول المحلي (مطابقة Kotlin): `admin` بكلمة مرور
  /// المالك المشفّرة PBKDF2 أدناه — كلمة `admin` القديمة مرفوضة.
  /// إن وُجد له صف متزامن في `app_users` خضع لحارس النشاط/النسخة.
  static const Map<String, Map<String, dynamic>> _fixedAccounts = {
    'admin': {
      // ✅ (v2 من فرع الأداء) كلمة مرور المدير الافتراضية المشفّرة PBKDF2 —
      // «admin» بالنص الصريح أُبطلت. كلمة المرور الحالية موثقة لدى المالك.
      'password':
          r'pbkdf2_sha256$100000$b1M/nOTsNvDaYSDcqvXqbg==$ToNC4MMLGeMcuEbJZKgB/xib/U1eOOmJm/nrxLw1MJo=',
      'user_type': 'admin',
      'full_name': 'مدير النظام',
      'id': 1,
    },
  };

  static const Map<String, List<String>> _fixedPermissions = {
    '1': [
      'dashboard',
      'bookings',
      'payments',
      'debts',
      'employees',
      'expenses',
      'finance',
      'reports',
      'notes',
      'information',
    ],
  };

  Future<Map<String, dynamic>> _loadCustomAccounts() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.safeString(_kCustomAccounts);
    if (raw == null || raw.isEmpty) {
      return {};
    }
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map) {
        return decoded.map((key, value) {
          if (value is Map) {
            return MapEntry(
              key.toString(),
              value.map((k, v) => MapEntry(k.toString(), v)),
            );
          }
          return MapEntry(key.toString(), <String, dynamic>{});
        });
      }
    } catch (e, st) {
      AppLogger.warning(
        'فشل قراءة الحسابات المخصصة المحفوظة',
        tag: 'AUTH',
        error: e,
        stackTrace: st,
      );
    }
    return {};
  }

  Future<void> _saveCustomAccounts(Map<String, dynamic> accounts) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kCustomAccounts, jsonEncode(accounts));
  }

  Future<Map<String, dynamic>?> _getCustomAccount(String username) async {
    final accounts = await _loadCustomAccounts();
    final data = accounts[username];
    if (data is Map<String, dynamic>) {
      return data;
    }
    if (data is Map) {
      return data.map((k, v) => MapEntry(k.toString(), v));
    }
    return null;
  }

  int _nextUserId(Map<String, dynamic> customAccounts) {
    int maxId = 0;
    for (final entry in _fixedAccounts.values) {
      final id = entry['id'];
      if (id is int && id > maxId) {
        maxId = id;
      }
    }
    customAccounts.forEach((_, value) {
      if (value is Map) {
        final rawId = value['id'];
        if (rawId is int) {
          if (rawId > maxId) {
            maxId = rawId;
          }
        } else if (rawId is String) {
          final parsed = int.tryParse(rawId);
          if (parsed != null && parsed > maxId) {
            maxId = parsed;
          }
        }
      }
    });
    return maxId + 1;
  }

  /// سحب المستخدمين السحابيين — ✅ (2026-09-05) Cloudflare-only:
  /// المصدر هو جدول app_users المحلي (Drift) — landing zone للسحب من D1
  /// عبر مسار app_users المتزامن (pull/push + outbox delta sync).
  /// كان يقرأ مجموعة app_users من Appwrite Cloud مباشرة.
  /// يعيد Map<username, account_data> أو فارغ عند الفشل
  Future<Map<String, Map<String, dynamic>>> loadCloudAccounts({
    bool includeInactive = false,
  }) async {
    try {
      // ✅ مُحمِّل محقون (اختبارات/مسارات بديلة) — يُخزَّن في الكاش الآمن.
      final injectedLoader = _cloudAccountsLoader;
      if (injectedLoader != null) {
        final accounts = await injectedLoader(includeInactive: includeInactive);
        await _saveCachedCloudAccounts(accounts);
        return accounts;
      }
      if (!DatabaseManager.isInitialized) return {};
      final db = DatabaseManager.instance;
      final rows = await db
          .customSelect('SELECT * FROM app_users WHERE deleted_at IS NULL')
          .get();
      final cloudAccounts = <String, Map<String, dynamic>>{};
      for (final row in rows) {
        final d = row.data;
        final username = (d['username'] ?? '').toString().trim();
        if (username.isEmpty) continue;
        final active = d['active'];
        final isActive = active is bool ? active : (active as num? ?? 1) != 0;
        if (!isActive && !includeInactive) continue;
        final docId = (d['local_uuid'] ?? '').toString();
        cloudAccounts[username] = {
          'password': (d['password'] ?? '').toString(),
          'full_name': (d['full_name'] ?? username).toString(),
          'user_type': (d['user_type'] ?? d['role'] ?? 'employee').toString(),
          'id': (d['id'] as num?)?.toInt() ?? docId.hashCode,
          'cloud_user_id': docId,
          'doc_id': docId,
          'is_cloud': true,
          'permissions_json': (d['permissions'] ?? '[]').toString(),
          'active': isActive,
          'is_locked': false,
          'credentials_version': (d['credentials_version'] as num?) ?? 1,
          'role': (d['role'] ?? d['user_type'] ?? 'employee').toString(),
          'version': (d['version'] as num?) ?? 1,
          'lastModified': d['last_modified'],
        };
      }
      if (cloudAccounts.isNotEmpty) {
        AppLogger.debug(
          'Cloud users loaded (D1 local mirror): ${cloudAccounts.keys.join(', ')}',
          tag: 'AUTH',
        );
      }
      // نسخة آمنة على الجهاز تتيح الدخول دون شبكة بعد أول مزامنة.
      await _saveCachedCloudAccounts(cloudAccounts);
      return cloudAccounts;
    } catch (e) {
      AppLogger.warning(
        'Failed to load cloud users (trying secure offline cache)',
        tag: 'AUTH',
        error: e,
      );
      return _loadCachedCloudAccounts();
    }
  }

  Future<void> _saveCachedCloudAccounts(
    Map<String, Map<String, dynamic>> accounts,
  ) async {
    try {
      final activeAccounts = <String, Map<String, dynamic>>{};
      for (final entry in accounts.entries) {
        final account = entry.value;
        if (account['active'] == false || account['is_locked'] == true) {
          continue;
        }
        activeAccounts[entry.key] = account;
      }
      await _accountCache.write(
        _kCachedCloudAccounts,
        jsonEncode(activeAccounts),
      );
    } catch (e) {
      // فشل التخزين الاحتياطي لا يمنع الدخول عند توفر المصدر الأساسي.
      AppLogger.warning(
        'تعذر تحديث نسخة الحسابات السحابية الآمنة',
        tag: 'AUTH',
        error: e,
      );
    }
  }

  Future<Map<String, Map<String, dynamic>>> _loadCachedCloudAccounts() async {
    try {
      final raw = await _accountCache.read(_kCachedCloudAccounts);
      if (raw == null || raw.isEmpty) return {};
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) return {};
      final accounts = <String, Map<String, dynamic>>{};
      for (final entry in decoded.entries) {
        if (entry.value is Map<String, dynamic>) {
          accounts[entry.key] = entry.value as Map<String, dynamic>;
        }
      }
      return accounts;
    } catch (e) {
      AppLogger.warning(
        'تعذرت قراءة نسخة الحسابات السحابية الآمنة',
        tag: 'AUTH',
        error: e,
      );
      return {};
    }
  }

  Future<Map<String, dynamic>?> validateCredentials(
    String username,
    String password,
  ) async {
    final normalized = username.trim();

    // الصف المتزامن في app_users (إن وُجد) هو مرجع النشاط/النسخة
    // حتى للحساب الثابت/المخصص — لا إعفاء admin من التعطيل
    // المتزامن. غياب الصف يبقي الدخول المحلي الصرف يعمل.
    final synced = await loadSyncedAccount(username: normalized);
    final syncedPassword = synced == null
        ? ''
        : await _syncedAccountPassword(synced.localUuid);
    if (synced != null && (synced.deleted || !synced.active)) {
      return null;
    }

    // 1️⃣ البحث في الحسابات المحلية (hardcoded + custom)
    Map<String, dynamic>? account = _fixedAccounts[normalized];
    final isFixed = account != null;
    account ??= await _getCustomAccount(normalized);

    // 2️⃣ البحث في الحسابات المتزامنة (مرآة app_users)
    if (account == null) {
      final cloudAccounts = await loadCloudAccounts();
      account = cloudAccounts[normalized];
    }

    if (account == null) {
      return null;
    }
    // حساب مخصص له صف متزامن: كلمة الصف هي المرجع، فتغييرها من
    // جهاز آخر لا تُبقي القديمة مقبولة محلياً. الثابت وحده يبقى
    // مخرج طوارئ محلياً (هويته لا تُصادر)، لكن جلسته تخضع
    // لحارس النشاط/النسخة كغيره.
    if (!isFixed &&
        account['is_cloud'] != true &&
        synced != null &&
        syncedPassword.isNotEmpty) {
      account = {...account, 'password': syncedPassword};
    }
    final storedPassword = account['password']?.toString() ?? '';

    // ✅ تشفير كلمات المرور (2026-06-28 P2):
    // نستخدم PasswordHasher.verify للتحقق من كلمات المرور المشفّرة بـ PBKDF2.
    // للتوافق مع الإصدارات السابقة، يدعم verify أيضاً كلمات المرور بالنص الصريح.
    if (!PasswordHasher.verify(password, storedPassword)) {
      return null;
    }

    // ✅ ترحيل تلقائي: إذا كانت كلمة المرور المخزّنة نصاً صريحاً (legacy)،
    // نُعيد تشفيرها بـ PBKDF2 ونُحدّث التخزين والسحابة.
    if (!PasswordHasher.isHashed(storedPassword) && storedPassword.isNotEmpty) {
      AppLogger.info(
        '🔄 Migrating plaintext password to PBKDF2 for user: $normalized',
        tag: 'AUTH',
      );
      final hashedPassword = PasswordHasher.hash(password);
      await _migratePasswordToHashed(normalized, account, hashedPassword);
    }

    // نسخة الاعتماد الفعّالة: صف app_users المتزامن هو المرجع إن
    // وُجد، وإلا نسخة الحساب السحابي نفسه (من الكاش الآمن أوفلاين
    // قبل أي سحب) — إسقاطها إلى 0 كان يفقد لقطة الجلسة نسختها.
    final rawCredVersion = account['credentials_version'];
    final effectiveCredentialsVersion =
        synced?.credentialsVersion ??
        (rawCredVersion is num
            ? rawCredVersion.toInt()
            : int.tryParse(rawCredVersion?.toString() ?? '') ?? 0);

    // تحميل الصلاحيات: admin = all, cloud = من JSON, local = من SharedPreferences
    List<String> perms;
    if (normalized == 'admin') {
      perms = ['all'];
    } else if (account['is_cloud'] == true) {
      // مستخدم سحابي — الصلاحيات من الحقل JSON
      try {
        final rawPermsJson = account['permissions_json'];
        final permsJson = rawPermsJson is String ? rawPermsJson : '[]';
        final parsed = jsonDecode(permsJson);
        perms = (parsed as List).map((e) => e.toString()).toList();
      } catch (e, st) {
        AppLogger.warning(
          'فشل تحليل صلاحيات المستخدم السحابي، سيتم استخدام صلاحيات احتياطية',
          tag: 'AUTH',
          error: e,
          stackTrace: st,
        );
        perms = await getPermissions(normalized);
      }
      // حفظ credentials_version لمراقبة الجلسة (توافق قديم؛
      // اللقطة الأساسية الآن داخل JSON الجلسة نفسه).
      await saveCredentialsVersion(effectiveCredentialsVersion);
    } else {
      perms = await getPermissions(normalized);
    }

    return {
      'id': account['id'] ?? 0,
      'cloud_user_id': account['cloud_user_id'] ?? synced?.localUuid,
      'username': normalized,
      'full_name': (account['full_name'] ?? normalized).toString(),
      'user_type': (account['user_type'] ?? 'employee').toString(),
      'permissions': perms,
      'credentials_version': effectiveCredentialsVersion,
    };
  }

  Future<void> addUser({
    required String username,
    required String password,
    required String fullName,
    required String userType,
    required List<String> permissions,
  }) async {
    final normalized = username.trim();
    if (normalized.isEmpty) {
      throw Exception('اسم المستخدم مطلوب');
    }
    if (password.isEmpty) {
      throw Exception('كلمة المرور مطلوبة');
    }
    if (_fixedAccounts.containsKey(normalized)) {
      throw Exception('اسم المستخدم محجوز');
    }
    final accounts = await _loadCustomAccounts();
    if (accounts.containsKey(normalized)) {
      throw Exception('اسم المستخدم موجود مسبقاً');
    }
    // ✅ (2026-09-07) منع شرخ الهوية: مستخدم مُزامن من أجهزة أخرى موجود في
    // مرآة app_users المحلية لكن ليس في custom_accounts — إن سمحنا بإضافته
    // مجدداً فستكتب نسخة دخول محلية بكلمة مرور جديدة بينما تحتفظ D1 بالصف
    // القديم (نفس local_uuid) فتختلف كلمات المرور بين الأجهزة.
    final syncedUsers = await loadCloudAccounts();
    if (syncedUsers.containsKey(normalized)) {
      throw Exception('اسم المستخدم موجود مسبقاً');
    }
    final id = _nextUserId(accounts);
    // ✅ تشفير كلمة المرور قبل التخزين المحلي
    final hashedPassword = PasswordHasher.hash(password);
    accounts[normalized] = {
      'password': hashedPassword,
      'full_name': fullName,
      'user_type': userType,
      'id': id,
    };
    await _saveCustomAccounts(accounts);
    await setPermissions(normalized, permissions);

    // رفع المستخدم إلى Appwrite Cloud (كلمة المرور تُشفّر داخل _pushUserToCloud)
    await _pushUserToCloud(
      username: normalized,
      password: password, // يُمرّر كنص صريح، يُشفّر داخل _pushUserToCloud
      fullName: fullName,
      userType: userType,
      permissions: permissions,
    );
  }

  /// رفع مستخدم إلى "السحابة" — ✅ (2026-09-05) Cloudflare-only:
  /// الكتابة المحلية + Outbox فقط — جدول app_users المحلي مصدر رفع D1
  /// وlanding zone للسحب (pull/push + outbox delta sync). الإرسال الفعلي
  /// إلى D1 يتم عبر CloudflareSyncManager._pushOutbox. كان يكتب مستنداً
  /// موازياً في Appwrite Cloud — أُزيل ضمن إزالة Appwrite.
  Future<void> _pushUserToCloud({
    required String username,
    required String password,
    required String fullName,
    required String userType,
    required List<String> permissions,
  }) async {
    try {
      final docId = _cloudDocumentId(username);
      final hashedPassword = PasswordHasher.hash(password);
      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      final deviceId = await _getDeviceId() ?? '';
      final syncPayload = AuthLocalStore.appUsersSyncPayload(
        localUuid: docId,
        username: username,
        password: hashedPassword,
        fullName: fullName,
        userType: userType,
        permissionsJson: jsonEncode(permissions),
        active: true,
        lastLogin: 0,
        credentialsVersion: 1,
        role: userType,
        now: now,
        deviceId: deviceId,
      );
      await _writeAndEnqueueAppUsers(
        op: 'create',
        docId: docId,
        payload: syncPayload,
      );
      AppLogger.debug(
        'User $username queued to D1 via outbox (password hashed)',
        tag: 'AUTH',
      );
    } catch (e) {
      AppLogger.warning(
        'Failed to queue user $username to D1 outbox',
        tag: 'AUTH',
        error: e,
      );
    }
  }

  /// ✅ ترحيل كلمة مرور من نص صريح إلى PBKDF2 hash
  /// يُحدّث التخزين المحلي (custom accounts) والسحابة (إذا كان حساباً سحابياً)
  Future<void> _migratePasswordToHashed(
    String username,
    Map<String, dynamic> account,
    String hashedPassword,
  ) async {
    try {
      // 1️⃣ تحديث الحسابات المحلية المخصصة (custom)
      final accounts = await _loadCustomAccounts();
      if (accounts.containsKey(username)) {
        final custom = accounts[username] as Map<String, dynamic>;
        custom['password'] = hashedPassword;
        await _saveCustomAccounts(accounts);
        AppLogger.debug('Local password migrated for $username', tag: 'AUTH');
      }

      // 2️⃣ تحديث السحابة (إذا كان حساباً سحابياً) — ✅ (2026-09-05)
      // Cloudflare-only: كتابة محلية + Outbox فقط، كان يحدّث Appwrite أولاً.
      if (account['is_cloud'] == true) {
        final docId = account['doc_id'] as String?;
        if (docId != null && docId.isNotEmpty) {
          final syncPayload = AuthLocalStore.appUsersSyncPayload(
            localUuid: docId,
            username: username,
            password: hashedPassword,
            now: DateTime.now().millisecondsSinceEpoch ~/ 1000,
            deviceId: await _getDeviceId(),
          );
          await _writeAndEnqueueAppUsers(
            op: 'update',
            docId: docId,
            payload: syncPayload,
          );
          AppLogger.debug('Cloud password migrated for $username', tag: 'AUTH');
        }
      }
    } catch (e, st) {
      // فشل الترحيل ليس خطأ قاتلاً — المستخدم يسجّل الدخول بنجاح
      // سنحاول الترحيل مرة أخرى في تسجيل الدخول التالي
      AppLogger.warning(
        'Password migration failed for $username (will retry next login)',
        tag: 'AUTH',
        error: e,
        stackTrace: st,
      );
    }
  }

  /// تحديث حساب محلي مخصص.
  Future<bool> updateLocalUser({
    required String username,
    String? newPassword,
    String? newFullName,
    String? newUserType,
    List<String>? newPermissions,
  }) async {
    final accounts = await _loadCustomAccounts();
    final raw = accounts[username];
    if (raw is! Map) return false;

    final account = Map<String, dynamic>.from(raw);
    if (newPassword != null && newPassword.isNotEmpty) {
      account['password'] = PasswordHasher.hash(newPassword);
    }
    if (newFullName != null) account['full_name'] = newFullName;
    if (newUserType != null) account['user_type'] = newUserType;
    accounts[username] = account;
    await _saveCustomAccounts(accounts);
    if (newPermissions != null) {
      await setPermissions(username, newPermissions);
    }
    return true;
  }

  /// حذف حساب محلي مخصص.
  Future<bool> deleteLocalUser(String username) async {
    if (_fixedAccounts.containsKey(username)) return false;
    final accounts = await _loadCustomAccounts();
    if (!accounts.containsKey(username)) return false;
    accounts.remove(username);
    await _saveCustomAccounts(accounts);

    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.safeString(_kPermissionsMap);
    if (raw != null) {
      try {
        final decoded = jsonDecode(raw);
        if (decoded is Map) {
          final permissions = decoded.map(
            (key, value) => MapEntry(key.toString(), value),
          );
          permissions.remove(username);
          await prefs.setString(_kPermissionsMap, jsonEncode(permissions));
        }
      } catch (e, st) {
        AppLogger.warning(
          'تعذر تنظيف صلاحيات المستخدم المحلي المحذوف $username',
          tag: 'AUTH',
          error: e,
          stackTrace: st,
        );
      }
    }

    // ✅ (2026-09-07) منع «المستخدم الزومبي»: إن كان هذا الحساب المخصص قد
    // رُفع سابقاً إلى app_users/D1 (صف حي محلياً — أُنشئ بمسار addUser الذي
    // يرفع كل حساب مخصص)، الحذف من custom_accounts وحده يترك صف D1 حياً
    // فيعود المستخدم مع السحب التالي على هذا الجهاز وبقية الأجهزة. نكتب
    // tombstone محلياً ونحجز عملية delete في Outbox لإزالته نهائياً.
    try {
      if (DatabaseManager.isInitialized) {
        final db = DatabaseManager.instance;
        final rows = await db
            .customSelect(
              'SELECT local_uuid FROM app_users '
              'WHERE username = ? AND deleted_at IS NULL LIMIT 1',
              variables: [Variable.withString(username)],
            )
            .get();
        if (rows.isNotEmpty) {
          final docId = (rows.first.data['local_uuid'] ?? '').toString();
          if (docId.isNotEmpty) {
            final tombstone = AuthLocalStore.appUsersSyncPayload(
              localUuid: docId,
              username: username,
              now: DateTime.now().millisecondsSinceEpoch ~/ 1000,
              deviceId: await _getDeviceId(),
              tombstone: true,
            );
            await _writeAndEnqueueAppUsers(
              op: 'delete',
              docId: docId,
              payload: tombstone,
            );
            AppLogger.info(
              'Local user $username had a synced app_users row — '
              'tombstone queued (doc: $docId)',
              tag: 'AUTH',
            );
          }
        }
      }
    } catch (e, st) {
      AppLogger.warning(
        'تعذر تحزين حذف صف app_users للمستخدم المحلي $username',
        tag: 'AUTH',
        error: e,
        stackTrace: st,
      );
    }
    return true;
  }

  /// تحديث بيانات مستخدم سحابي (اسم، كلمة مرور، صلاحيات).
  /// credentials_version (عدّاد إبطال الجلسات) يُرفع عند تغيير
  /// فعلي في كلمة المرور/النوع/الصلاحيات/التفعيل — مطابقة Kotlin.
  /// يعيد true إذا نجح.
  Future<bool> updateCloudUser({
    required String username,
    required String docId,
    String? newPassword,
    String? newFullName,
    String? newUserType,
    List<String>? newPermissions,
    bool? active,
  }) async {
    try {
      // ✅ (2026-09-05) Cloudflare-only: الإصدار الحالي يُقرأ من صف
      // app_users المحلي (مرآة D1) — كان يُسحب من Appwrite قبل التعديل.
      int currentVersion = 0;
      if (DatabaseManager.isInitialized) {
        final db = DatabaseManager.instance;
        final rows = await db
            .customSelect(
              'SELECT credentials_version FROM app_users '
              'WHERE local_uuid = ? LIMIT 1',
              variables: [Variable.withString(docId)],
            )
            .get();
        if (rows.isNotEmpty) {
          currentVersion =
              (rows.first.data['credentials_version'] as num?)?.toInt() ?? 0;
        }
      }
      final nextVersion = currentVersion + 1;

      // credentials_version عدّاد إبطال الجلسات (مطابقة Kotlin):
      // يُرفع عند تغيير فعلي في كلمة المرور/النوع/الصلاحيات/
      // التفعيل، فتُقطع جلسات الأجهزة الأخرى فور وصوله
      // بالمزامنة. تعديل الاسم وحده أو حفظ بلا تغيير لا يرفعه.
      final hasPasswordChange = newPassword != null && newPassword.isNotEmpty;
      var credentialsChanged = hasPasswordChange;
      if (!credentialsChanged && DatabaseManager.isInitialized) {
        try {
          final rows = await DatabaseManager.instance
              .customSelect(
                'SELECT user_type, role, permissions, active FROM app_users '
                'WHERE local_uuid = ? LIMIT 1',
                variables: [Variable.withString(docId)],
              )
              .get();
          if (rows.isNotEmpty) {
            final d = rows.first.data;
            final currentType = (d['user_type'] ?? d['role'] ?? '')
                .toString()
                .trim()
                .toLowerCase();
            if (newUserType != null &&
                newUserType.trim().toLowerCase() != currentType) {
              credentialsChanged = true;
            }
            if (newPermissions != null) {
              List<String> currentPerms = const [];
              try {
                final parsed = jsonDecode(
                  (d['permissions'] ?? '[]').toString(),
                );
                if (parsed is List) {
                  currentPerms = [for (final e in parsed) e.toString()];
                }
              } catch (_) {}
              if (PermissionCatalog.sanitize(currentPerms).join(',') !=
                  PermissionCatalog.sanitize(newPermissions).join(',')) {
                credentialsChanged = true;
              }
            }
            if (active != null) {
              final rawActive = d['active'];
              final currentActive = rawActive is bool
                  ? rawActive
                  : (rawActive as num? ?? 1) != 0;
              if (active != currentActive) credentialsChanged = true;
            }
          } else if (newUserType != null ||
              newPermissions != null ||
              active != null) {
            credentialsChanged = true;
          }
        } catch (_) {
          credentialsChanged =
              newUserType != null || newPermissions != null || active != null;
        }
      }

      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      final syncPayload = AuthLocalStore.appUsersSyncPayload(
        localUuid: docId,
        username: username,
        password: hasPasswordChange ? PasswordHasher.hash(newPassword) : null,
        fullName: newFullName,
        userType: newUserType,
        permissionsJson: newPermissions != null
            ? jsonEncode(PermissionCatalog.sanitize(newPermissions))
            : null,
        active: active,
        credentialsVersion: credentialsChanged ? nextVersion : null,
        role: newUserType,
        now: now,
        version: nextVersion,
        deviceId: await _getDeviceId(),
      );
      final queued = await _writeAndEnqueueAppUsers(
        op: 'update',
        docId: docId,
        payload: syncPayload,
      );

      // ✅ (2026-09-07) اتساق بيانات الدخول محلياً: إن وُجد الحساب في
      // custom_accounts (أُنشئ على هذا الجهاز) يجب تحديث نسخة الدخول
      // المحلية أيضاً — validateCredentials يفحص الحسابات المخصصة أولاً،
      // وترك الهاش القديم كان يجعل كلمة المرور الجديدة مرفوضة والقديمة
      // مقبولة على جهاز الإنشاء رغم نجاح التعديل سحابياً.
      try {
        final accounts = await _loadCustomAccounts();
        final raw = accounts[username];
        if (raw is Map) {
          final custom = Map<String, dynamic>.from(raw);
          if (hasPasswordChange) {
            custom['password'] = PasswordHasher.hash(newPassword);
          }
          if (newFullName != null) custom['full_name'] = newFullName;
          if (newUserType != null) custom['user_type'] = newUserType;
          accounts[username] = custom;
          await _saveCustomAccounts(accounts);
        }
      } catch (e, st) {
        AppLogger.warning(
          'تعذر تحديث نسخة الحساب المخصص المحلي للمستخدم $username',
          tag: 'AUTH',
          error: e,
          stackTrace: st,
        );
      }

      AppLogger.info(
        'Cloud user $username updated locally, outbox=$queued '
        '(version $currentVersion → $nextVersion, '
        'credentialsBumped=$credentialsChanged)',
        tag: 'AUTH',
      );
      return true;
    } catch (e) {
      AppLogger.error(
        'Failed to update cloud user $username',
        tag: 'AUTH',
        error: e,
      );
      return false;
    }
  }

  /// حذف مستخدم سحابي — ✅ (2026-09-05) Cloudflare-only: tombstone محلي +
  /// outbox delete — يصل الحذف إلى D1 عبر المسار المتزامن ولا يعود الصف
  /// مع السحب اللاحق. كان يحذف المستند من Appwrite أولاً.
  Future<bool> deleteCloudUser({required String docId}) async {
    try {
      final syncPayload = AuthLocalStore.appUsersSyncPayload(
        localUuid: docId,
        now: DateTime.now().millisecondsSinceEpoch ~/ 1000,
        deviceId: await _getDeviceId(),
        tombstone: true,
      );
      await _writeAndEnqueueAppUsers(
        op: 'delete',
        docId: docId,
        payload: syncPayload,
      );
      AppLogger.info('Cloud user deleted (doc: $docId)', tag: 'AUTH');
      return true;
    } catch (e) {
      AppLogger.warning('Failed to delete cloud user', tag: 'AUTH', error: e);
      return false;
    }
  }

  /// ✅ (2026-09-16) ردّم الحسابات المحلية المخصصة إلى السحابة (D1).
  ///
  /// الفجوة: حسابات أُنشئت محلياً (custom_accounts) قبل اكتمال مسار
  /// Cloudflare أو فشل رفعها حينها — لا صف لها في مرآة app_users
  /// المحلية ولا هوية سحابية، فتبقى دخولها محلياً على جهاز الإنشاء
  /// فقط ولا تصل لبقية الأجهزة، ولا يمكن نسب مدفوعاتها إلى هوية
  /// سحابية ثابتة (received_by_cloud_id).
  ///
  /// العقد:
  /// • لكل حساب مخصص بلا صف حي في app_users (باسم المستخدم أو
  ///   local_uuid الحتمي [_cloudDocumentId]) → حمولة create كاملة
  ///   (كلمة المرور المخزنة كما هي — PBKDF2 مسبقاً، لا تشفير مزدوج
  ///   وإلا انكسر الدخول من بقية الأجهزة) + كتابة الصف المحلي +
  ///   حجز العملية في Outbox.
  /// • صف حي موجود → تخطٍ صامت: نسخة D1 هي المرجع، ولا إعادة كتابة
  ///   كلمة مرور/صلاحيات من هذا الجهاز فوق ما عدّله جهاز آخر.
  /// • الحسابات الثابتة (admin) مستثناة دائماً — صفها السحابي
  ///   يُدار بمساره الخاص ولا يُصادر عن هذا الجهاز.
  /// • الأثر جانبي فقط (كتابة محلية + Outbox) — لا شبكة، ولا يرمي
  ///   استثناءً أبداً. يعيد عدد الحسابات المردّمة فعلاً.
  /// • idempotent: الاستدعاء المتكرر آمن (المتزامن مسبقاً يُتخطى).
  Future<int> backfillLocalAccountsToCloud() async {
    try {
      if (!DatabaseManager.isInitialized) return 0;
      final accounts = await _loadCustomAccounts();
      if (accounts.isEmpty) return 0;

      final db = DatabaseManager.instance;
      final deviceId = await _getDeviceId();
      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      var backfilled = 0;

      for (final entry in accounts.entries) {
        final username = entry.key.trim();
        if (username.isEmpty || _fixedAccounts.containsKey(username)) {
          continue;
        }
        final data = entry.value;
        if (data is! Map) continue;

        try {
          final docId = _cloudDocumentId(username);
          final existing = await db
              .customSelect(
                'SELECT local_uuid FROM app_users '
                'WHERE (username = ? OR local_uuid = ?) '
                'AND deleted_at IS NULL LIMIT 1',
                variables: [
                  Variable.withString(username),
                  Variable.withString(docId),
                ],
              )
              .get();
          // متزامن مسبقاً (رفع هذا الجهاز أو سحب جهاز آخر) — لا إعادة كتابة
          if (existing.isNotEmpty) continue;

          final fullName = (data['full_name'] ?? username).toString();
          final userType = (data['user_type'] ?? 'employee').toString();
          final storedPassword = (data['password'] ?? '').toString();
          final permissions = await getPermissions(username);

          final syncPayload = AuthLocalStore.appUsersSyncPayload(
            localUuid: docId,
            username: username,
            password: storedPassword,
            fullName: fullName,
            userType: userType,
            permissionsJson: jsonEncode(permissions),
            active: true,
            lastLogin: 0,
            credentialsVersion: 1,
            role: userType,
            now: now,
            deviceId: deviceId,
          );
          await _writeAndEnqueueAppUsers(
            op: 'create',
            docId: docId,
            payload: syncPayload,
          );
          backfilled++;
          AppLogger.info(
            'Backfilled local account "$username" to cloud outbox '
            '(doc: $docId)',
            tag: 'AUTH',
          );
        } catch (e, st) {
          // فشل حساب واحد لا يوقف ردّم البقية — يُعاد في الدخول القادم
          AppLogger.warning(
            'تعذر ردّم الحساب المحلي "$username" — سيُعاد في الدخول القادم',
            tag: 'AUTH',
            error: e,
            stackTrace: st,
          );
        }
      }
      if (backfilled > 0) {
        AppLogger.info(
          'Local accounts backfill complete: $backfilled queued',
          tag: 'AUTH',
        );
      }
      return backfilled;
    } catch (e, st) {
      AppLogger.warning(
        'تعذر ردّم الحسابات المحلية إلى السحابة',
        tag: 'AUTH',
        error: e,
        stackTrace: st,
      );
      return 0;
    }
  }

  /// حفظ credentials_version عند تسجيل الدخول
  static const _kCredVersion = 'credentials_version';

  Future<void> saveCredentialsVersion(int version) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(_kCredVersion, version);
  }

  Future<int?> getCredentialsVersion() async {
    final prefs = await SharedPreferences.getInstance();
    final v = prefs.safeInt(_kCredVersion, fallback: -1, min: 0);
    return v < 0 ? null : v;
  }

  SyncedAppUserAccount? _syncedFromRow(Map<String, dynamic> d) {
    final localUuid = (d['local_uuid'] ?? '').toString().trim();
    final username = (d['username'] ?? '').toString().trim();
    if (localUuid.isEmpty || username.isEmpty) return null;
    List<String> permissions = const [];
    try {
      final parsed = jsonDecode((d['permissions'] ?? '[]').toString());
      if (parsed is List) {
        permissions = [for (final e in parsed) e.toString()];
      }
    } catch (_) {}
    final rawActive = d['active'];
    return SyncedAppUserAccount(
      localUuid: localUuid,
      username: username,
      fullName: (d['full_name'] ?? username).toString(),
      userType: (d['user_type'] ?? d['role'] ?? 'employee').toString(),
      permissions: permissions,
      active: rawActive is bool ? rawActive : (rawActive as num? ?? 1) != 0,
      credentialsVersion: (d['credentials_version'] as num?)?.toInt() ?? 0,
      deleted: d['deleted_at'] != null,
    );
  }

  /// قراءة صف الحساب المتزامن من مرآة `app_users` المحلية —
  /// بالـUUID إن وُجد وإلا باسم المستخدم (جلسات ثابتة/قديمة).
  /// يشمل المعطّل والمحذوف ناعماً لأن الحارس يحتاج رؤيتهما.
  /// null = لا صف متزامن (أو قاعدة غير مهيأة بعد).
  Future<SyncedAppUserAccount?> loadSyncedAccount({
    String? cloudUserId,
    String? username,
  }) async {
    try {
      if (!DatabaseManager.isInitialized) return null;
      final db = DatabaseManager.instance;
      final uuid = cloudUserId?.trim() ?? '';
      final rows = uuid.isNotEmpty
          ? await db
                .customSelect(
                  'SELECT * FROM app_users WHERE local_uuid = ? LIMIT 1',
                  variables: [Variable.withString(uuid)],
                )
                .get()
          : await db
                .customSelect(
                  'SELECT * FROM app_users WHERE username = ? '
                  'ORDER BY deleted_at IS NOT NULL, updated_at DESC LIMIT 1',
                  variables: [Variable.withString(username?.trim() ?? '')],
                )
                .get();
      if (rows.isEmpty) return null;
      return _syncedFromRow(rows.first.data);
    } catch (e) {
      AppLogger.warning(
        'تعذر قراءة صف الحساب المتزامن للجلسة',
        tag: 'AUTH',
        error: e,
      );
      return null;
    }
  }

  /// مراقبة حية لصف الحساب المتزامن: أي كتابة مزامنة على
  /// `app_users` (تعطيل/حذف/رفع نسخة) تصل فوراً والتطبيق مفتوح.
  /// غياب قاعدة مهيأة = بث فارغ، ويبقى الفحص الدوري احتياطاً.
  /// هل قاعدة البيانات مهيأة لمراقبة صف الحساب المتزامن حياً؟
  bool get canWatchSyncedAccount => DatabaseManager.isInitialized;

  Stream<SyncedAppUserAccount?> watchSyncedAccount({
    String? cloudUserId,
    String? username,
  }) {
    if (!DatabaseManager.isInitialized) {
      return const Stream<SyncedAppUserAccount?>.empty();
    }
    final db = DatabaseManager.instance;
    final uuid = cloudUserId?.trim() ?? '';
    final query = uuid.isNotEmpty
        ? db.customSelect(
            'SELECT * FROM app_users WHERE local_uuid = ? LIMIT 1',
            variables: [Variable.withString(uuid)],
            readsFrom: {db.appUsers},
          )
        : db.customSelect(
            'SELECT * FROM app_users WHERE username = ? '
            'ORDER BY deleted_at IS NOT NULL, updated_at DESC LIMIT 1',
            variables: [Variable.withString(username?.trim() ?? '')],
            readsFrom: {db.appUsers},
          );
    return query.watch().map(
      (rows) => rows.isEmpty ? null : _syncedFromRow(rows.first.data),
    );
  }

  Future<String> _syncedAccountPassword(String localUuid) async {
    try {
      if (!DatabaseManager.isInitialized) return '';
      final rows = await DatabaseManager.instance
          .customSelect(
            'SELECT password FROM app_users WHERE local_uuid = ? LIMIT 1',
            variables: [Variable.withString(localUuid)],
          )
          .get();
      if (rows.isEmpty) return '';
      return (rows.first.data['password'] ?? '').toString();
    } catch (_) {
      return '';
    }
  }

  /// التحقق من صلاحية الجلسة المحفوظة مقابل الصف المتزامن الحي
  /// عبر [AppUserSessionGuard] — بلا إعفاء للحساب الثابت إن وُجد
  /// له صف متزامن. عند الإبقاء تُحدَّث اللقطة المحفوظة بهوية/
  /// صلاحيات الحساب الحي. عطل قراءة عابر لا يقطع الجلسة.
  Future<bool> checkSessionValidity() async {
    try {
      final currentUser = await loadCurrentUser();
      if (currentUser == null) return true;
      final username = currentUser['username']?.toString() ?? '';
      // جلسة محفوظة بلا اسم مستخدم = لقطة فاسدة، لا جلسة صالحة.
      if (username.trim().isEmpty) return false;
      if (!DatabaseManager.isInitialized) return true;

      // لقطة قديمة بلا نسخة داخل JSON: النسخة المحفوظة منفصلة
      // عند الدخول السحابي القديم تُعتمد لقطةً للمقارنة.
      final session = {...currentUser};
      if (session['credentials_version'] == null) {
        final storedVersion = await getCredentialsVersion();
        if (storedVersion != null) {
          session['credentials_version'] = storedVersion;
        }
      }
      final account = await loadSyncedAccount(
        cloudUserId: session['cloud_user_id']?.toString(),
        username: username,
      );
      final decision = AppUserSessionGuard.evaluate(
        session: session,
        account: account,
      );
      switch (decision) {
        case AppUserSessionCut(:final reason):
          AppLogger.warning(
            'Session invalid for $username: $reason',
            tag: 'AUTH',
          );
          return false;
        case AppUserSessionKeep(:final userJson):
          if (userJson.toString() != currentUser.toString()) {
            await saveCurrentUser(userJson);
          }
          final rawVersion = userJson['credentials_version'];
          final version = rawVersion is num
              ? rawVersion.toInt()
              : int.tryParse(rawVersion?.toString() ?? '');
          if (version != null) await saveCredentialsVersion(version);
          return true;
      }
    } catch (e) {
      AppLogger.warning(
        'Session check failed (ignoring)',
        tag: 'AUTH',
        error: e,
      );
      return true;
    }
  }

  Future<List<Map<String, dynamic>>> getAllAccountsDetailed() async {
    final result = <Map<String, dynamic>>[];

    // حسابات محلية ثابتة (hardcoded)
    _fixedAccounts.forEach((username, data) {
      result.add({
        'username': username,
        'full_name': data['full_name'] ?? username,
        'user_type': data['user_type'] ?? 'employee',
        'id': data['id'],
        'is_fixed': true,
        'is_cloud': false,
        'is_active': true,
        'is_locked': false,
      });
    });

    // حسابات محلية مخصصة (custom)
    final customAccounts = await _loadCustomAccounts();
    customAccounts.forEach((username, rawData) {
      if (rawData is Map) {
        result.add({
          'username': username,
          'full_name': rawData['full_name'] ?? username,
          'user_type': rawData['user_type'] ?? 'employee',
          'id': rawData['id'],
          'is_fixed': false,
          'is_cloud': false,
          'is_active': true,
          'is_locked': false,
        });
      }
    });

    // حسابات سحابية من Appwrite (app_users)، بما فيها المعطلة لعرض حالتها.
    try {
      final cloudAccounts = await loadCloudAccounts(includeInactive: true);
      for (final entry in cloudAccounts.entries) {
        final username = entry.key;
        final data = entry.value;
        final existingIndex = result.indexWhere(
          (account) => account['username'].toString() == username,
        );
        if (existingIndex == -1) {
          result.add({
            'username': username,
            'full_name': data['full_name'] ?? username,
            'user_type': data['user_type'] ?? 'employee',
            'id': data['id'],
            'is_fixed': false,
            'is_cloud': true,
            'doc_id': data['doc_id'],
            'is_active': data['active'] != false,
            'is_locked': data['is_locked'] == true,
          });
        } else if (result[existingIndex]['is_fixed'] != true) {
          // الحساب أُنشئ محلياً ثم رُفع إلى Appwrite؛ نحتفظ ببطاقة واحدة
          // ونضيف doc_id حتى تستخدم الشاشة مسار التعديل السحابي الصحيح.
          result[existingIndex] = {
            ...result[existingIndex],
            'full_name':
                data['full_name'] ?? result[existingIndex]['full_name'],
            'user_type':
                data['user_type'] ?? result[existingIndex]['user_type'],
            'is_cloud': true,
            'doc_id': data['doc_id'],
            'is_active': data['active'] != false,
            'is_locked': data['is_locked'] == true,
          };
        }
      }
    } catch (e, st) {
      // فشل سحب السحابي — لا مشكلة، نعرض المحلي فقط
      AppLogger.warning(
        'فشل سحب الحسابات السحابية أثناء التجميع التفصيلي',
        tag: 'AUTH',
        error: e,
        stackTrace: st,
      );
    }

    result.sort((a, b) {
      final aName = a['username'].toString();
      final bName = b['username'].toString();
      return aName.compareTo(bName);
    });
    return result;
  }

  Future<void> saveCurrentUser(Map<String, dynamic> userJson) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kCurrentUser, jsonEncode(userJson));
  }

  /// اسم منفّذ الجلسة الحالية (full_name ثم username) — مصدر
  /// appliedBy/performed_by الموثوق، لا ادعاء المستدعي. null
  /// بلا جلسة محفوظة (مسار نظام/اختبار).
  Future<String?> sessionActorName() async {
    final user = await loadCurrentUser();
    if (user == null) return null;
    for (final key in ['full_name', 'name', 'username']) {
      final value = user[key]?.toString().trim() ?? '';
      if (value.isNotEmpty) return value;
    }
    return null;
  }

  Future<Map<String, dynamic>?> loadCurrentUser() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.safeString(_kCurrentUser);
    if (raw == null || raw.isEmpty) return null;
    try {
      final json = jsonDecode(raw);
      if (json is Map<String, dynamic>) return json;
      if (json is Map) {
        return json.map((key, value) => MapEntry(key.toString(), value));
      }
      return null;
    } catch (e, st) {
      AppLogger.warning(
        'بيانات المستخدم الحالي غير صالحة في التخزين المحلي',
        tag: 'AUTH',
        error: e,
        stackTrace: st,
      );
      return null;
    }
  }

  Future<void> clearSession() async {
    final prefs = await SharedPreferences.getInstance();
    final rememberMe = await getRememberMe();
    await prefs.remove(_kCurrentUser);
    if (!rememberMe) {
      await prefs.remove(_kRememberMe);
      await prefs.remove(_kAuthType);
    }
  }

  Future<void> setRememberMe(bool value) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kRememberMe, value);
  }

  Future<bool> getRememberMe() async {
    final prefs = await SharedPreferences.getInstance();
    // الغائب تاريخياً = جلسة محفوظة (true)، لكن قيمة فاسدة النوع
    // يجب ألا تمنح جلسة: الفاسد = false فيُطلب دخول جديد.
    return prefs.safeBool(
      _kRememberMe,
      fallback: true,
      corruptFallback: false,
    );
  }

  Future<void> setAuthType(AuthType type) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kAuthType, type.name);
  }

  Future<AuthType> getAuthType() async {
    final prefs = await SharedPreferences.getInstance();
    final typeStr = prefs.safeString(_kAuthType);
    if (typeStr == null) return AuthType.local;
    return AuthType.values.firstWhere(
      (e) => e.name == typeStr,
      orElse: () => AuthType.local,
    );
  }

  Future<List<String>> getPermissions(String username) async {
    if (username == 'admin') return ['all'];

    // 1️⃣ محاولة سحب الصلاحيات من السحابة
    try {
      final cloudAccounts = await loadCloudAccounts();
      final cloudAccount = cloudAccounts[username];
      if (cloudAccount != null) {
        final rawPermsJson = cloudAccount['permissions_json'];
        final permsJson = rawPermsJson is String ? rawPermsJson : '[]';
        final parsed = jsonDecode(permsJson);
        if (parsed is List && parsed.isNotEmpty) {
          return parsed.map((e) => e.toString()).toList();
        }
      }
    } catch (e, st) {
      AppLogger.warning(
        'تعذر تحميل الصلاحيات من السحابة للمستخدم $username',
        tag: 'AUTH',
        error: e,
        stackTrace: st,
      );
    }

    // 2️⃣ fallback: الصلاحيات المحلية
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.safeString(_kPermissionsMap);
    if (raw == null) return _fixedPermissions[username] ?? <String>[];
    try {
      final map = jsonDecode(raw);
      if (map is Map) {
        final v = map[username];
        if (v is List) {
          return v.map((e) => e.toString()).toList();
        }
      }
      return _fixedPermissions[username] ?? <String>[];
    } catch (e, st) {
      AppLogger.warning(
        'تعذر تحليل خريطة الأذونات المحلية للمستخدم $username',
        tag: 'AUTH',
        error: e,
        stackTrace: st,
      );
      return _fixedPermissions[username] ?? <String>[];
    }
  }

  Future<bool> setPermissions(String username, List<String> permissions) async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.safeString(_kPermissionsMap);
    Map<String, dynamic> map = {};
    if (raw != null) {
      try {
        final decoded = jsonDecode(raw);
        if (decoded is Map) {
          map = decoded.map((k, v) => MapEntry(k.toString(), v));
        }
      } catch (e, st) {
        AppLogger.warning(
          'فشل قراءة بيانات الأذونات المحفوظة',
          tag: 'AUTH',
          error: e,
          stackTrace: st,
        );
      }
    }
    final previous = map.containsKey(username) ? map[username] : null;
    final nextPermissions = username == 'admin'
        ? <String>['all']
        : PermissionCatalog.sanitize(permissions);
    map[username] = nextPermissions;
    await prefs.setString(_kPermissionsMap, jsonEncode(map));

    // تحديث الصلاحيات في السحابة أيضاً. إذا فشل، نعيد القيمة المحلية السابقة
    // حتى لا تعرض الواجهة صلاحيات لم تصل فعلياً إلى Appwrite.
    final cloudUpdated = await _updateCloudPermissions(
      username,
      nextPermissions,
    );
    if (cloudUpdated) return true;

    if (previous == null) {
      map.remove(username);
    } else {
      map[username] = previous;
    }
    await prefs.setString(_kPermissionsMap, jsonEncode(map));
    return false;
  }

  /// تحديث صلاحيات مستخدم سحابي — ✅ (2026-09-05) Cloudflare-only:
  /// الكتابة المحلية + Outbox فقط (identifiers حتمية عبر
  /// _cloudDocumentId). كان يحدّث مستند Appwrite مباشرة.
  Future<bool> _updateCloudPermissions(
    String username,
    List<String> permissions,
  ) async {
    try {
      final docId = _cloudDocumentId(username);
      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      // الإصدار الحالي من الصف المحلي (مرآة D1) إن وجد
      int version = 0;
      if (DatabaseManager.isInitialized) {
        final db = DatabaseManager.instance;
        final rows = await db
            .customSelect(
              'SELECT version FROM app_users '
              'WHERE local_uuid = ? LIMIT 1',
              variables: [Variable.withString(docId)],
            )
            .get();
        if (rows.isNotEmpty) {
          version = (rows.first.data['version'] as num?)?.toInt() ?? 0;
        }
      }
      // تغيير الصلاحيات الفعلي يرفع credentials_version (مطابقة
      // Kotlin updatePermissions) فتُقطع جلسة الحساب على الأجهزة
      // الأخرى فور وصوله؛ حفظ بلا تغيير لا يرفعه ولا يكتب أصلاً
      // فوق صف قائم بنفس الصلاحيات.
      final cleaned = PermissionCatalog.sanitize(permissions);
      int? credentialsVersion;
      if (DatabaseManager.isInitialized) {
        final rows = await DatabaseManager.instance
            .customSelect(
              'SELECT permissions, credentials_version FROM app_users '
              'WHERE local_uuid = ? LIMIT 1',
              variables: [Variable.withString(docId)],
            )
            .get();
        if (rows.isNotEmpty) {
          List<String> currentPerms = const [];
          try {
            final parsed = jsonDecode(
              (rows.first.data['permissions'] ?? '[]').toString(),
            );
            if (parsed is List) {
              currentPerms = [for (final e in parsed) e.toString()];
            }
          } catch (_) {}
          if (PermissionCatalog.sanitize(currentPerms).join(',') ==
              cleaned.join(',')) {
            return true;
          }
          credentialsVersion =
              ((rows.first.data['credentials_version'] as num?)?.toInt() ?? 0) +
              1;
        }
      }
      final syncPayload = AuthLocalStore.appUsersSyncPayload(
        localUuid: docId,
        username: username,
        permissionsJson: jsonEncode(cleaned),
        credentialsVersion: credentialsVersion,
        now: now,
        version: version + 1,
        deviceId: await _getDeviceId(),
      );
      final queued = await _writeAndEnqueueAppUsers(
        op: 'update',
        docId: docId,
        payload: syncPayload,
      );
      AppLogger.debug(
        'Permissions updated for $username (outbox=$queued)',
        tag: 'AUTH',
      );
      return true;
    } catch (e) {
      AppLogger.warning(
        'Failed to update cloud permissions for $username',
        tag: 'AUTH',
        error: e,
      );
      return false;
    }
  }

  /// ✅ (2026-09-05) كتابة/تحديث الصف المحلي في جدول app_users المتزامن
  /// (Drift) — يجعل الجدول المحلي مصدر رفع D1 وlanding zone مكتملة
  /// للسحب، أثناء بقاء Appwrite مساراً مباشراً موازياً (تشغيل مزدوج).
  ///
  /// - الصف موجود: UPDATE بالحقول المرسلة + version = الموجود + 1
  ///   (رقم أحادي التزايد يغذي فصل التعارضات LWW في worker).
  /// - الصف جديد: INSERT كامل مع ملء الأعمدة NOT NULL بلا default
  ///   بما يطابق سلوك worker (database.ts createRecord).
  ///
  /// فشل الكتابة المحلية مساعِد فقط — لا يُفشل العملية الأصلية.
  /// ذرية auth: صف app_users المحلي وعملية outbox في معاملة
  /// واحدة — لا صف بلا رفع ولا رفع بلا صف.
  Future<bool> _writeAndEnqueueAppUsers({
    required String op,
    required String docId,
    required Map<String, dynamic> payload,
  }) async {
    if (!DatabaseManager.isInitialized) return false;
    return DatabaseManager.instance.transaction(() async {
      await _writeLocalAppUsersRow(payload);
      return _enqueueAppUsersOp(op: op, docId: docId, payload: payload);
    });
  }

  Future<void> _writeLocalAppUsersRow(Map<String, dynamic> syncPayload) async {
    try {
      if (!DatabaseManager.isInitialized) return;
      final db = DatabaseManager.instance;
      final localUuid = syncPayload['local_uuid'] as String?;
      if (localUuid == null || localUuid.isEmpty) return;

      final existingRows = await db
          .customSelect(
            'SELECT id, version FROM app_users WHERE local_uuid = ? LIMIT 1',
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
        if (fields.isEmpty) return;
        final setClauses = fields.keys.map((c) => '$c = ?').join(', ');
        await db.customStatement(
          'UPDATE app_users SET $setClauses WHERE local_uuid = ?',
          [...fields.values, localUuid],
        );
      } else {
        final row = <String, dynamic>{
          ...syncPayload,
          'username': syncPayload['username'] ?? '',
          'full_name': syncPayload['full_name'] ?? '',
          'user_type': syncPayload['user_type'] ?? '',
          'active': syncPayload['active'] ?? 1,
          'credentials_version': syncPayload['credentials_version'] ?? 0,
          'created_at':
              (syncPayload['created_at'] ?? syncPayload['updated_at']) as int,
          'created_at_epoch': 0,
          'sync_timestamp': 0,
        }..remove('id');
        final columns = row.keys.map((column) => '"$column"').join(', ');
        final placeholders = row.keys.map((_) => '?').join(', ');
        final updates = row.keys
            .where((column) => column != 'local_uuid' && column != 'id')
            .map((column) => '"$column" = excluded."$column"')
            .join(', ');
        await db.customStatement(
          'INSERT INTO app_users ($columns) VALUES ($placeholders) '
          'ON CONFLICT(local_uuid) DO UPDATE SET '
          '${updates.isEmpty ? '"local_uuid" = excluded."local_uuid"' : updates}',
          row.values.toList(),
        );
      }
    } catch (e, st) {
      AppLogger.warning(
        'تعذر تحديث صف app_users المحلي',
        tag: 'AUTH',
        error: e,
        stackTrace: st,
      );
    }
  }

  /// ✅ (2026-09-05) حجز عملية app_users في Outbox (create/update/delete)
  /// بحمولة snake_case — انظر [appUsersSyncPayload].
  Future<bool> _enqueueAppUsersOp({
    required String op,
    required String docId,
    required Map<String, dynamic> payload,
  }) async {
    // ✅ (2026-09-07) الحجز عبر قاعدة DatabaseManager مباشرة بدل
    // AppwriteSyncManager.instance.outboxDao — نفس القاعدة في الإنتاج
    // (المدير يهيّئ نفسه عليها)، لكن: (1) لا يُسقط العملية صمتاً عندما
    // لم يُهيأ المدير بعد (أوفلاين/إقلاع بطيء) — العملية تبقى في Outbox
    // وتُرفع فور التهيئة، (2) قابل للاختبار بقاعدة في الذاكرة.
    try {
      if (!DatabaseManager.isInitialized) return false;
      final outboxDao = OutboxDao(DatabaseManager.instance);
      await outboxDao.merge(
        entity: 'app_users',
        op: op,
        localUuid: docId,
        payload: payload,
        clientTs: DateTime.now().millisecondsSinceEpoch ~/ 1000,
      );
      return true;
    } catch (e, st) {
      AppLogger.warning(
        'تعذر إضافة عملية app_users إلى Outbox',
        tag: 'AUTH',
        error: e,
        stackTrace: st,
      );
      return false;
    }
  }

  Future<List<String>> getAllUsernames() async {
    final names = <String>{..._fixedAccounts.keys};
    final custom = await _loadCustomAccounts();
    names.addAll(custom.keys.map((e) => e));
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.safeString(_kPermissionsMap);
    if (raw != null) {
      try {
        final decoded = jsonDecode(raw);
        if (decoded is Map) {
          for (final k in decoded.keys) {
            names.add(k.toString());
          }
        }
      } catch (e, st) {
        AppLogger.warning(
          'فشل قراءة أسماء المستخدمين من الأذونات',
          tag: 'AUTH',
          error: e,
          stackTrace: st,
        );
      }
    }
    // إضافة أسماء المستخدمين السحابيين
    try {
      final cloudAccounts = await loadCloudAccounts();
      names.addAll(cloudAccounts.keys);
    } catch (e, st) {
      AppLogger.warning(
        'تعذر إضافة المستخدمين السحابيين إلى قائمة الأسماء',
        tag: 'AUTH',
        error: e,
        stackTrace: st,
      );
    }
    final list = names.toList();
    list.sort();
    return list;
  }

  Future<int> getUsersCount() async {
    final list = await getAllUsernames();
    return list.length;
  }

  /// التحقق مما إذا كان المستخدم من الحسابات الثابتة (hardcoded)
  bool isFixedAccount(String username) {
    return _fixedAccounts.containsKey(username);
  }

  /// الحصول على معرّف الجهاز الحالي (لحقل deviceId في المزامنة)
  Future<String?> _getDeviceId() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return prefs.safeString('appwrite_device_id') ??
          prefs.safeString('appwrite_realtime_device_id');
    } catch (_) {
      return null;
    }
  }
}

/// كاش حسابات في الذاكرة — الافتراضي القابل للحقن في الاختبارات.
class _MemoryAuthAccountCache implements AuthAccountCache {
  final Map<String, String> _values = {};

  @override
  Future<String?> read(String key) async => _values[key];

  @override
  Future<void> write(String key, String value) async {
    _values[key] = value;
  }
}
