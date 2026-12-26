import 'dart:async';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../services/appwrite_realtime_sync.dart';
import '../services/app_user_session_guard.dart';
import '../services/auth_local_store.dart' show AuthLocalStore, AuthType;
import '../services/payment_session_context.dart';
import '../services/permission_catalog.dart';
import '../utils/app_logger.dart';
import '../utils/debug_log.dart';
import '../utils/safe_prefs.dart';

class AuthUser {
  const AuthUser({
    required this.id,
    required this.username,
    required this.fullName,
    required this.userType,
    this.cloudUserId,
    this.permissions = const [],
    this.credentialsVersion = 0,
  });

  factory AuthUser.fromJson(Map<String, dynamic> json) {
    final rawPerms = json['permissions'];
    final idValue = json['id'] ?? json['user_id'];
    final int parsedId;
    if (idValue is int) {
      parsedId = idValue;
    } else if (idValue is String) {
      parsedId = int.tryParse(idValue) ?? 0;
    } else {
      parsedId = 0;
    }
    // لقطة جلسة فاسدة الحقول: نصوص غير نصية تُهمل، صلاحيات غير
    // قائمة = لا صلاحيات، ومفاتيح غريبة تُنقّى بالكتالوج — لا رمي
    // يعلّق الاستعادة ولا صلاحية افتراضية من قيمة فاسدة.
    String str(Object? v) => v is String ? v : '';
    final rawVersion = json['credentials_version'];
    return AuthUser(
      id: parsedId,
      username: str(json['username']).trim(),
      fullName: str(json['full_name']).isNotEmpty
          ? str(json['full_name'])
          : str(json['name']),
      userType: str(json['user_type']),
      cloudUserId: json['cloud_user_id'] is String
          ? json['cloud_user_id'] as String
          : null,
      permissions: rawPerms is List
          ? PermissionCatalog.sanitize(
              rawPerms.whereType<String>(),
            )
          : const <String>[],
      credentialsVersion: rawVersion is num
          ? rawVersion.toInt()
          : int.tryParse(rawVersion?.toString() ?? '') ?? 0,
    );
  }
  final int id;
  final String username;
  final String fullName;
  final String userType;
  final String? cloudUserId;
  final List<String> permissions;

  /// نسخة اعتمادات حساب `app_users` لحظة الدخول — حارس الجلسة
  /// يقارنها بالحالية فيقطع عند تغيير كلمة/صلاحيات/تفعيل.
  /// 0 = لقطة قبل هذا العقد أو حساب محلي صرف.
  final int credentialsVersion;

  String get name => fullName.isNotEmpty ? fullName : username;

  bool get isAdmin => userType == 'admin' || permissions.contains('all');

  /// بوابة إعداد Telegram الموحّدة: admin أو manager فقط — بطاقة
  /// الإعدادات والحوار والحذف والإعداد الأول، مطابقة Kotlin
  /// `canManageTelegramConfig` وبوابة Worker. المشرف والموظف
  /// يستفيدان من الإعداد المجلوب دون رؤية أو تعديل.
  bool get canManageTelegramConfig =>
      isAdmin || userType.trim().toLowerCase() == 'manager';

  /// تعديل/حذف سجلات موجودة (وإلغاء الدفعات) مقيّد بالدور —
  /// admin أو manager أو supervisor أو صلاحية 'all'.
  bool get canManageRecords =>
      AuthLocalStore.isManagerialRole(userType) || permissions.contains('all');

  /// إلغاء دفعة: `payments.void` الصريح أو الدور الإداري أو
  /// المدير/`all` — المفتاح القديم و`payments.delete` لا يمنحانه.
  bool get canVoidPayments => AuthLocalStore.canVoidPayments(
    userType: userType,
    permissions: permissions,
  );

  /// خصم مبلغ: المدير الكامل (admin/`all`/manager) بلا مفتاح،
  /// أو `payments.discount` الصريح. المشرف وحده لا يرث.
  bool get canDiscountPayments => AuthLocalStore.canDiscountPayments(
    userType: userType,
    permissions: permissions,
  );

  /// عرض التخفيض/الزيادة بحسب الصلاحية، وللمدير عرض كامل.
  bool get canViewPriceAdjustments => AuthLocalStore.canViewPriceAdjustments(
    userType: userType,
    permissions: permissions,
  );

  /// تصحيح/إلغاء رجعي لتعديل سعر: المدير الكامل فقط ولو بلا مفتاح.
  bool get canRetroactivePriceCorrection =>
      AuthLocalStore.canRetroactivePriceCorrection(
        userType: userType,
        permissions: permissions,
      );

  /// سداد دين: `debts.settle` الصريح أو `debts.update` الفعلي أو المدير.
  bool get canSettleDebts => AuthLocalStore.canSettleDebts(
    userType: userType,
    permissions: permissions,
  );

  /// سلفة/سحب موظف: المدير/`all` أو `employees.withdraw` الصريح فقط.
  bool get canWithdrawEmployee => AuthLocalStore.canWithdrawEmployee(
    userType: userType,
    permissions: permissions,
  );

  /// إنجاز ملاحظة: `notes.complete` الصريح أو `notes.update` الفعلي أو المدير.
  bool get canCompleteNotes => AuthLocalStore.canCompleteNotes(
    userType: userType,
    permissions: permissions,
  );

  /// تسجيل مغادرة: `bookings.checkout` الصريح أو `bookings.update`
  /// الفعلي أو المدير.
  bool get canCheckoutBookings => AuthLocalStore.canCheckoutBookings(
    userType: userType,
    permissions: permissions,
  );

  bool canPerform(String module, String action) => AuthLocalStore.canPerform(
    userType: userType,
    permissions: permissions,
    module: module,
    action: action,
  );

  bool canAccessModule(String module) => AuthLocalStore.canAccessModule(
    userType: userType,
    permissions: permissions,
    module: module,
  );

  Map<String, dynamic> toJson() => {
    'id': id,
    'username': username,
    'full_name': fullName,
    'user_type': userType,
    'cloud_user_id': cloudUserId,
    'permissions': permissions,
    'credentials_version': credentialsVersion,
  };

  AuthUser copyWith({
    String? fullName,
    String? userType,
    List<String>? permissions,
    int? credentialsVersion,
    String? cloudUserId,
  }) {
    return AuthUser(
      id: id,
      username: username,
      fullName: fullName ?? this.fullName,
      userType: userType ?? this.userType,
      cloudUserId: cloudUserId ?? this.cloudUserId,
      permissions: permissions ?? this.permissions,
      credentialsVersion: credentialsVersion ?? this.credentialsVersion,
    );
  }
}

class AuthState {
  const AuthState({
    required this.isAuthenticated,
    this.isRestoring = false,
    this.error,
    this.currentUser,
    this.rememberMe = false,
    this.authType = AuthType.local,
    this.sessionInvalidated = false,
  });
  final bool isAuthenticated;
  final bool isRestoring;
  final String? error;
  final AuthUser? currentUser;
  final bool rememberMe;
  final AuthType authType;
  final bool sessionInvalidated;

  AuthState copyWith({
    bool? isAuthenticated,
    bool? isRestoring,
    String? error,
    AuthUser? currentUser,
    bool? rememberMe,
    AuthType? authType,
    bool? sessionInvalidated,
  }) => AuthState(
    isAuthenticated: isAuthenticated ?? this.isAuthenticated,
    isRestoring: isRestoring ?? this.isRestoring,
    error: error, // null يمسح الخطأ
    currentUser: currentUser ?? this.currentUser,
    rememberMe: rememberMe ?? this.rememberMe,
    authType: authType ?? this.authType,
    sessionInvalidated: sessionInvalidated ?? this.sessionInvalidated,
  );
}

class AuthNotifier extends StateNotifier<AuthState> {
  AuthNotifier({AuthLocalStore? store, bool restoreSessionOnCreate = true})
    : _store = store ?? AuthLocalStore(),
      super(const AuthState(isAuthenticated: false, isRestoring: true)) {
    if (restoreSessionOnCreate) {
      unawaited(restoreSession());
    }
  }

  final AuthLocalStore _store;
  static const _localAdminCredentialVersionKey =
      'local_admin_credential_version';
  static const _localAdminCredentialVersion = 2;
  Timer? _sessionCheckTimer;
  StreamSubscription<SyncedAppUserAccount?>? _sessionGuardSub;

  /// أثناء تحديث صلاحيات الحساب الحالي نفسه من هذا الجهاز:
  /// أحداث الحارس تُتجاهل لحظياً ثم يُعاد الفحص بعد ختم اللقطة
  /// بالنسخة الجديدة، فلا يقطع التعديل الذاتي جلسته.
  bool _selfCredentialUpdateInFlight = false;

  /// فحص دوري احتياطي لصلاحية الجلسة — كل 30 ثانية. المراقبة
  /// الحية لصف `app_users` هي الأساس الفوري، وهذا يغطي غياب
  /// قاعدة مهيأة عند بدء الجلسة أو أي كتابة لا تُطلق البث.
  void _startSessionCheck() {
    _sessionCheckTimer?.cancel();
    _sessionCheckTimer = Timer.periodic(
      const Duration(seconds: 30),
      (_) => unawaited(_checkSession()),
    );
  }

  void _stopSessionCheck() {
    _sessionCheckTimer?.cancel();
    _sessionCheckTimer = null;
    unawaited(_sessionGuardSub?.cancel());
    _sessionGuardSub = null;
  }

  /// حارس جلسة حي (مطابقة Kotlin 1.0.0.253): مراقبة صف الحساب
  /// المتزامن في مرآة `app_users` المحلية — تعطيل/حذف/تغيير
  /// كلمة أو صلاحيات واصل بالمزامنة والتطبيق مفتوح يقطع الجلسة
  /// فوراً، والصلاحيات تتجدد من الحساب الحي دون دخول جديد.
  /// لا إعفاء للحساب الثابت إن وُجد له صف متزامن؛ غياب الصف
  /// يبقي الدخول المحلي الصرف يعمل. بلا شبكة إطلاقاً.
  void _watchAppUserSession(AuthUser user) {
    unawaited(_sessionGuardSub?.cancel());
    _sessionGuardSub = null;
    if (!_store.canWatchSyncedAccount) {
      // قاعدة غير مهيأة بعد: الفحص الدوري يعيد تشغيل المراقبة
      // فور جاهزيتها.
      _startSessionCheck();
      return;
    }
    _sessionGuardSub = _store
        .watchSyncedAccount(
          cloudUserId: user.cloudUserId,
          username: user.username,
        )
        .listen(
          (account) => unawaited(_applySessionGuard(account)),
          onError: (Object e) => dlog(() => 'Session guard watch error: $e'),
        );
    _startSessionCheck();
  }

  Future<void> _applySessionGuard(SyncedAppUserAccount? account) async {
    final current = state.currentUser;
    if (!state.isAuthenticated || current == null || !mounted) return;
    if (_selfCredentialUpdateInFlight) return;
    final decision = AppUserSessionGuard.evaluate(
      session: current.toJson(),
      account: account,
    );
    switch (decision) {
      case AppUserSessionCut(:final reason):
        AppLogger.warning(
          'Session invalidated ($reason) — account changed',
          tag: 'AUTH',
        );
        await _cutSession();
      case AppUserSessionKeep(:final userJson):
        final refreshed = AuthUser.fromJson(userJson);
        if (refreshed.toJson().toString() != current.toJson().toString()) {
          await _store.saveCurrentUser(refreshed.toJson());
          if (!mounted) return;
          state = state.copyWith(currentUser: refreshed);
        }
    }
  }

  Future<void> _cutSession() async {
    _stopSessionCheck();
    PaymentSessionContext.clear();
    await _store.clearSession();
    if (!mounted) return;
    state = const AuthState(
      isAuthenticated: false,
      error:
          'تم تغيير بيانات الدخول أو تعطيل الحساب. يرجى تسجيل الدخول مجدداً.',
      sessionInvalidated: true,
    );
  }

  Future<void> _checkSession() async {
    if (!state.isAuthenticated || state.currentUser == null) return;
    if (_selfCredentialUpdateInFlight) return;
    final valid = await _store.checkSessionValidity();
    if (!valid && mounted) {
      AppLogger.warning(
        'Session invalidated — credentials changed from another device',
        tag: 'AUTH',
      );
      await _cutSession();
      return;
    }
    if (_sessionGuardSub == null &&
        _store.canWatchSyncedAccount &&
        state.currentUser != null) {
      _watchAppUserSession(state.currentUser!);
    }
    // تجديد الهوية/الصلاحيات من اللقطة التي حدّثها الفحص.
    final json = await _store.loadCurrentUser();
    if (json == null || !mounted) return;
    final refreshed = AuthUser.fromJson(json);
    final current = state.currentUser;
    if (current != null &&
        refreshed.username == current.username &&
        refreshed.toJson().toString() != current.toJson().toString()) {
      state = state.copyWith(currentUser: refreshed);
    }
  }

  @override
  void dispose() {
    _stopSessionCheck();
    super.dispose();
  }

  void _requireAdmin() {
    if (!state.isAuthenticated || !(state.currentUser?.isAdmin ?? false)) {
      throw StateError('هذه العملية مخصصة للمسؤول فقط');
    }
  }

  Future<void> restoreSession() async {
    // أي فساد تخزين/تحليل أثناء الاستعادة ينتهي بشاشة دخول، لا
    // بتعليق isRestoring ولا بجلسة افتراضية — وقاعدة البيانات
    // والـoutbox لا يُمسان.
    try {
      await _restoreSessionInner();
    } catch (e, st) {
      AppLogger.warning(
        'تعذرت استعادة الجلسة (تخزين محلي فاسد؟) — دخول جديد',
        tag: 'AUTH',
        error: e,
        stackTrace: st,
      );
      PaymentSessionContext.clear();
      if (mounted) {
        state = const AuthState(isAuthenticated: false);
      }
    }
  }

  Future<void> _restoreSessionInner() async {
    state = state.copyWith(isRestoring: true);

    final rememberMe = await _store.getRememberMe();
    if (!rememberMe) {
      PaymentSessionContext.clear();
      state = const AuthState(isAuthenticated: false);
      return;
    }

    final json = await _store.loadCurrentUser();
    if (json == null) {
      PaymentSessionContext.clear();
      state = const AuthState(isAuthenticated: false);
      return;
    }

    final user = AuthUser.fromJson(json);
    if (user.username.isEmpty) {
      // لقطة بلا هوية = فاسدة؛ لا تُستعاد كمصادَقة بأي صلاحية.
      AppLogger.warning(
        'لقطة جلسة بلا اسم مستخدم — رُفضت الاستعادة',
        tag: 'AUTH',
      );
      await _store.clearSession();
      PaymentSessionContext.clear();
      state = const AuthState(isAuthenticated: false);
      return;
    }
    final authType = await _store.getAuthType();

    // ✅ (v2 من فرع الأداء) حارس إبطال الجلسات القديمة للمدير الافتراضي:
    // تحديث بيانات دخول المدير يرفع نسخة الاعتماد — أي جلسة محفوظة قبل
    // التحديث تُبطل ويُطلب تسجيل دخول جديد.
    if (user.username == 'admin' && _store.isFixedAccount(user.username)) {
      final prefs = await SharedPreferences.getInstance();
      final savedCredentialVersion = prefs.safeInt(
        _localAdminCredentialVersionKey,
        fallback: 0,
        min: 0,
      );
      if (savedCredentialVersion != _localAdminCredentialVersion) {
        await _store.clearSession();
        await prefs.setInt(
          _localAdminCredentialVersionKey,
          _localAdminCredentialVersion,
        );
        PaymentSessionContext.clear();
        state = const AuthState(
          isAuthenticated: false,
          error: 'تم تحديث بيانات دخول المدير. يرجى تسجيل الدخول مجدداً.',
        );
        return;
      }
    }

    // التحقق من صلاحية الجلسة عند الاستعادة — للجميع بلا إعفاء
    // ثابت إن وُجد صف متزامن (غيابه يبقي الدخول المحلي يعمل).
    final valid = await _store.checkSessionValidity();
    if (!valid) {
      await _store.clearSession();
      PaymentSessionContext.clear();
      state = const AuthState(
        isAuthenticated: false,
        error:
            'تم تغيير بيانات الدخول أو تعطيل الحساب. يرجى تسجيل الدخول مجدداً.',
        sessionInvalidated: true,
      );
      return;
    }
    // الهوية/الصلاحيات من الحساب الحي بعد الفحص، لا اللقطة القديمة.
    final refreshedJson = await _store.loadCurrentUser();
    final restoredUser = refreshedJson == null
        ? user
        : AuthUser.fromJson(refreshedJson);

    state = AuthState(
      isAuthenticated: true,
      currentUser: restoredUser,
      rememberMe: rememberMe,
      authType: authType,
    );
    PaymentSessionContext.start(
      userId: restoredUser.id,
      userName: restoredUser.name,
      cloudUserId: restoredUser.cloudUserId,
    );

    _watchAppUserSession(restoredUser);

    // ✅ V-4 (perf 014cc156): استئناف مستمع Realtime بعد الدخول/الاستعادة
    // (أُوقف في logout). Idempotent: start() تعود مبكراً إن كان الاستماع
    // جارياً.
    unawaited(_resumeCloudSyncAfterLogin());
  }

  Future<void> login(
    String username,
    String password, {
    bool rememberMe = true,
  }) async {
    PaymentSessionContext.clear();
    state = state.copyWith();

    final data = await _store.validateCredentials(username, password);
    if (data == null) {
      state = const AuthState(
        isAuthenticated: false,
        error: 'اسم المستخدم أو كلمة المرور غير صحيحة',
      );
      return;
    }

    final user = AuthUser.fromJson(data);
    await _store.saveCurrentUser(user.toJson());
    await _store.setRememberMe(rememberMe);
    await _store.setAuthType(AuthType.local);
    // ✅ (v2) ختم نسخة اعتماد المدير عند الدخول — الجلسة المحفوظة بعدها
    // تعتبر حديثة ولا تُبطل عند الاستعادة.
    if (user.username == 'admin' && _store.isFixedAccount(user.username)) {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setInt(
        _localAdminCredentialVersionKey,
        _localAdminCredentialVersion,
      );
    }

    state = AuthState(
      isAuthenticated: true,
      currentUser: user,
      rememberMe: rememberMe,
    );
    PaymentSessionContext.start(
      userId: user.id,
      userName: user.name,
      cloudUserId: user.cloudUserId,
    );

    _watchAppUserSession(user);

    // ✅ V-4 (perf 014cc156): استئناف مستمع Realtime بعد الدخول/الاستعادة
    // (أُوقف في logout). Idempotent: start() تعود مبكراً إن كان الاستماع
    // جارياً.
    unawaited(_resumeCloudSyncAfterLogin());
  }

  Future<void> logout() async {
    _stopSessionCheck();
    PaymentSessionContext.clear();

    // ✅ V-4 (تدقيق معماري — perf 014cc156): إيقاف مستمع Realtime عند
    // الخروج — stop() تغلق الاشتراك وتفرّغ طابور الأحداث وتمنع إعادة
    // الاتصال الإرادية. الاستئناف عند تسجيل الدخول التالي
    // (_resumeCloudSyncAfterLogin).
    await AppwriteRealtimeSync().stop();

    await _store.clearSession();
    state = const AuthState(isAuthenticated: false);
  }

  /// استئناف مستمع Realtime بعد الدخول/الاستعادة (V-4 — perf 014cc156).
  ///
  /// قاعدة البيانات لا تُعاد إنشاؤها عند تسجيل الدخول
  /// (DatabaseManager.instance ثابت) لذا لا توجد نقطة إعادة تشغيل
  /// أخرى في دورة الحياة. العملية idempotent بالكامل:
  /// - initialize() تضمن جاهزية قناة Realtime.
  /// - start() تعود مبكراً إذا كان الاستماع جارياً (_isListening)، وتحترم
  ///   مفتاح Dual-Run البعيد (بوابة kill-switch).
  /// - بلا deviceId محفوظ (تثبيت أول) نتخطى — مسار main.dart يسجّل
  ///   الجهاز لاحقاً ويشغّل الاستماع من مساره الأساسي.
  Future<void> _resumeCloudSyncAfterLogin() async {
    try {
      // ✅ (2026-09-16) ردّم الحسابات المحلية المخصصة إلى السحابة قبل
      // استئناف المزامنة — أي حساب أُنشئ محلياً ولم يصل إلى app_users/D1
      // يُحجز في Outbox ليُرفع مع أول دفعة مزامنة (idempotent: المتزامن
      // مسبقاً يُتخطى، وفشله لا يُعطّل استئناف المزامنة). يغطي مساري
      // login وrestoreSession — كلاهما يستدعي هذه الدالة.
      final backfilled = await _store.backfillLocalAccountsToCloud();
      if (backfilled > 0) {
        AppLogger.info(
          'Backfilled $backfilled local account(s) to cloud after login',
          tag: 'AUTH',
        );
      }

      final prefs = await SharedPreferences.getInstance();
      final deviceId =
          prefs.safeString('appwrite_device_id') ??
          prefs.safeString('appwrite_realtime_device_id');
      if (deviceId == null) {
        return;
      }
      final realtime = AppwriteRealtimeSync();
      await realtime.initialize(deviceId: deviceId);
      await realtime.start();
    } catch (e) {
      dwarn(() => 'Resume realtime after login error: $e');
    }
  }

  Future<bool> updateUserPermissions(
    String username,
    List<String> permissions,
  ) async {
    _requireAdmin();
    final isSelf = state.currentUser?.username == username;
    if (isSelf) _selfCredentialUpdateInFlight = true;
    try {
      final updatedCloud = await _store.setPermissions(username, permissions);
      if (isSelf && state.currentUser != null) {
        // ختم اللقطة بالنسخة الجديدة بعد رفعها بتغيير الصلاحيات،
        // فلا يقطع الحارس الحي جلسة المعدِّل نفسه.
        final account = await _store.loadSyncedAccount(username: username);
        final updated = state.currentUser!.copyWith(
          permissions: username == 'admin' ? ['all'] : permissions,
          credentialsVersion:
              account?.credentialsVersion ??
              state.currentUser!.credentialsVersion,
          cloudUserId: account?.localUuid,
        );
        await _store.saveCurrentUser(updated.toJson());
        state = state.copyWith(currentUser: updated);
      }
      return updatedCloud;
    } finally {
      if (isSelf) {
        _selfCredentialUpdateInFlight = false;
        unawaited(_checkSession());
      }
    }
  }

  Future<void> addUser({
    required String username,
    required String password,
    required String fullName,
    required String userType,
    required List<String> permissions,
  }) async {
    _requireAdmin();
    await _store.addUser(
      username: username,
      password: password,
      fullName: fullName,
      userType: userType,
      permissions: permissions,
    );
  }

  /// تحديث بيانات مستخدم سحابي (من شاشة إدارة المستخدمين)
  Future<bool> updateCloudUser({
    required String username,
    required String docId,
    String? newPassword,
    String? newFullName,
    String? newUserType,
    List<String>? newPermissions,
    bool? active,
  }) async {
    _requireAdmin();
    final isSelf = state.currentUser?.username == username;
    if (isSelf) _selfCredentialUpdateInFlight = true;
    try {
      final ok = await _store.updateCloudUser(
        username: username,
        docId: docId,
        newPassword: newPassword,
        newFullName: newFullName,
        newUserType: newUserType,
        newPermissions: newPermissions,
        active: active,
      );
      // تعديل الذات (كلمة مرور/صلاحيات/نوع) يختم اللقطة بالنسخة
      // الجديدة فلا يقطع الحارس جلسة المعدِّل؛ تعطيل الذات يقطعها.
      if (ok && isSelf && active != false && state.currentUser != null) {
        final account = await _store.loadSyncedAccount(username: username);
        if (account != null) {
          final updated = state.currentUser!.copyWith(
            fullName: account.fullName,
            userType: account.userType,
            permissions: username == 'admin' ? ['all'] : account.permissions,
            credentialsVersion: account.credentialsVersion,
            cloudUserId: account.localUuid,
          );
          await _store.saveCurrentUser(updated.toJson());
          state = state.copyWith(currentUser: updated);
        }
      }
      return ok;
    } finally {
      if (isSelf) {
        _selfCredentialUpdateInFlight = false;
        unawaited(_checkSession());
      }
    }
  }

  /// تحديث حساب محلي مخصص
  Future<bool> updateLocalUser({
    required String username,
    String? newPassword,
    String? newFullName,
    String? newUserType,
    List<String>? newPermissions,
  }) async {
    _requireAdmin();
    final isSelf = state.currentUser?.username == username;
    if (isSelf) _selfCredentialUpdateInFlight = true;
    try {
      final ok = await _store.updateLocalUser(
        username: username,
        newPassword: newPassword,
        newFullName: newFullName,
        newUserType: newUserType,
        newPermissions: newPermissions,
      );
      if (ok && isSelf && state.currentUser != null) {
        final account = await _store.loadSyncedAccount(username: username);
        final updated = state.currentUser!.copyWith(
          fullName: newFullName ?? state.currentUser!.fullName,
          userType: newUserType ?? state.currentUser!.userType,
          permissions: username == 'admin'
              ? ['all']
              : (newPermissions ?? state.currentUser!.permissions),
          credentialsVersion:
              account?.credentialsVersion ??
              state.currentUser!.credentialsVersion,
          cloudUserId: account?.localUuid,
        );
        await _store.saveCurrentUser(updated.toJson());
        state = state.copyWith(currentUser: updated);
      }
      return ok;
    } finally {
      if (isSelf) {
        _selfCredentialUpdateInFlight = false;
        unawaited(_checkSession());
      }
    }
  }

  /// حذف مستخدم محلي مخصص
  Future<bool> deleteLocalUser({required String username}) async {
    _requireAdmin();
    return _store.deleteLocalUser(username);
  }

  /// حذف مستخدم سحابي
  Future<bool> deleteCloudUser({
    required String docId,
    String? username,
  }) async {
    _requireAdmin();
    if (username != null && username == state.currentUser?.username) {
      throw StateError('لا يمكن حذف الحساب المستخدم حالياً');
    }
    return _store.deleteCloudUser(docId: docId);
  }
}

final authProvider = StateNotifierProvider<AuthNotifier, AuthState>(
  (ref) => AuthNotifier(),
);
