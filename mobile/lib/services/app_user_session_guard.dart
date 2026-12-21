/// حارس جلسة حساب `app_users` المتزامن أثناء تشغيل التطبيق —
/// نظير `AppUserSessionGuard.kt` في Kotlin 1.0.0.253: الجلسة
/// محفوظة وتُستعاد عند الفتح، لكن تعطيل الحساب أو حذفه أو تغيير
/// كلمة مروره/صلاحياته/نوعه (يزيد `credentials_version`) — ولو
/// وصل بالمزامنة والتطبيق مفتوح — يقطع الجلسة فوراً لا عند
/// الإقلاع التالي فقط.
///
/// فرق مقصود عن Kotlin: لا إعفاء للحساب الثابت `admin` إن وُجد
/// له صف متزامن في `app_users` — تعطيل الصف أو رفع نسخته يقطع
/// جلسته أيضاً. غياب الصف المتزامن تماماً يبقي الدخول المحلي
/// الثابت/المخصص يعمل (أول تشغيل/أوفلاين قبل أي مزامنة)، فلا
/// ينكسر الدخول المحلي.
library;

/// لقطة حساب متزامن كما تُقرأ من مرآة `app_users` المحلية.
class SyncedAppUserAccount {
  const SyncedAppUserAccount({
    required this.localUuid,
    required this.username,
    required this.fullName,
    required this.userType,
    required this.permissions,
    required this.active,
    required this.credentialsVersion,
    this.deleted = false,
  });

  final String localUuid;
  final String username;
  final String fullName;
  final String userType;
  final List<String> permissions;
  final bool active;
  final int credentialsVersion;
  final bool deleted;

  String get displayName => fullName.isNotEmpty ? fullName : username;

  /// مدير بمعنى Dart/Kotlin: نوع admin أو صلاحية `all`.
  bool get isAdminAccount =>
      userType.trim().toLowerCase() == 'admin' || permissions.contains('all');
}

/// قرار الحارس: إبقاء الجلسة (بهوية/صلاحيات محدّثة من الحساب
/// الحي) أو قطعها فوراً.
sealed class AppUserSessionDecision {
  const AppUserSessionDecision();
}

class AppUserSessionKeep extends AppUserSessionDecision {
  const AppUserSessionKeep(this.userJson);

  /// JSON الجلسة بعد التحديث من الحساب الحي (أو كما هو لحساب
  /// محلي صرف بلا صف متزامن).
  final Map<String, dynamic> userJson;
}

class AppUserSessionCut extends AppUserSessionDecision {
  const AppUserSessionCut(this.reason);

  /// سبب القطع للسجل/الرسالة: deleted/disabled/credentials.
  final String reason;
}

abstract final class AppUserSessionGuard {
  /// [session] JSON الجلسة المحفوظة (`current_user`)، و[account]
  /// الصف المتزامن المطابق بالـUUID أو باسم المستخدم عند غياب
  /// UUID في جلسة قديمة/ثابتة — أو null عند غياب أي صف.
  static AppUserSessionDecision evaluate({
    required Map<String, dynamic> session,
    required SyncedAppUserAccount? account,
  }) {
    final cloudUserId = session['cloud_user_id']?.toString().trim() ?? '';
    if (account == null) {
      // جلسة بهوية متزامنة وصفها غاب = حذف الحساب: قطع. جلسة
      // محلية صرفة (ثابت/مخصص بلا صف متزامن بعد): تبقى.
      return cloudUserId.isNotEmpty
          ? const AppUserSessionCut('deleted')
          : AppUserSessionKeep(session);
    }
    if (cloudUserId.isNotEmpty && account.localUuid != cloudUserId) {
      return const AppUserSessionCut('deleted');
    }
    if (account.deleted) return const AppUserSessionCut('deleted');
    if (!account.active) return const AppUserSessionCut('disabled');

    final sessionVersion =
        (session['credentials_version'] as num?)?.toInt() ?? 0;
    if (sessionVersion > 0 && sessionVersion != account.credentialsVersion) {
      return const AppUserSessionCut('credentials');
    }

    // إبقاء بهوية الحساب الحي: تخفيض صلاحيات/نوع وصل بالمزامنة
    // دون رفع نسخة (كاتب قديم) يسري فوراً، ولقطة قبل عقد النسخة
    // (0) تُختم بالنسخة الحالية بعد فحص الوجود/النشاط.
    // استثناء هوية فقط: `admin` الثابت يبقى مديراً/`all` ولو كان
    // صفه المتزامن ناقص النوع/الصلاحيات (صف كتبه مسار صلاحيات
    // قديم) — الإلزام عليه في النشاط/النسخة لا في الهوية، حتى
    // لا يُقفل الدخول المحلي بصف ناقص.
    final isFixedAdmin =
        (session['username']?.toString().trim() ?? '') == 'admin' &&
        account.username == 'admin';
    return AppUserSessionKeep({
      ...session,
      'username': account.username,
      'full_name': account.displayName,
      'user_type': isFixedAdmin ? 'admin' : account.userType,
      'cloud_user_id': account.localUuid,
      'permissions': isFixedAdmin || account.isAdminAccount
          ? const <String>['all']
          : account.permissions,
      'credentials_version': account.credentialsVersion,
    });
  }
}
