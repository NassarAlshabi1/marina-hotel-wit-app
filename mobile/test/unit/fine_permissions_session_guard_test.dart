import 'package:flutter_test/flutter_test.dart';
import 'package:marina_hotel_mobile/services/app_user_session_guard.dart';
import 'package:marina_hotel_mobile/services/auth_local_store.dart';
import 'package:marina_hotel_mobile/services/permission_catalog.dart';

/// الصلاحيات الدقيقة الست وحارس الجلسة الحي — مطابقة Kotlin
/// 1.0.0.253 فوق مزامنة Cloudflare عبر Worker (لا D1 مباشر).
void main() {
  bool can(String type, List<String> perms, String module, String action) =>
      AuthLocalStore.canPerform(
        userType: type,
        permissions: perms,
        module: module,
        action: action,
      );

  group('الصلاحيات الدقيقة الست', () {
    test('payments.void: صريح أو إداري، لا قديم ولا delete', () {
      expect(can('employee', ['payments.void'], 'payments', 'void'), isTrue);
      expect(can('manager', [], 'payments', 'void'), isTrue);
      expect(can('supervisor', [], 'payments', 'void'), isTrue);
      expect(can('employee', ['payments'], 'payments', 'void'), isFalse);
      expect(
        can('employee', ['payments.delete'], 'payments', 'void'),
        isFalse,
      );
      expect(can('admin', [], 'payments', 'void'), isTrue);
    });

    test('payments.discount: صريح أو مدير كامل ولو بلا مفتاح', () {
      expect(
        can('employee', ['payments.discount'], 'payments', 'discount'),
        isTrue,
      );
      expect(can('manager', ['payments'], 'payments', 'discount'), isTrue);
      expect(
        can('employee', ['payments.delete'], 'payments', 'discount'),
        isFalse,
      );
      expect(can('employee', ['all'], 'payments', 'discount'), isTrue);
    });

    test('debts.settle: صريح أو update فعلي', () {
      expect(can('employee', ['debts.settle'], 'debts', 'settle'), isTrue);
      expect(can('employee', ['debts.update'], 'debts', 'settle'), isTrue);
      expect(can('manager', ['debts'], 'debts', 'settle'), isTrue);
      expect(can('employee', ['debts'], 'debts', 'settle'), isFalse);
      expect(can('employee', ['debts.view'], 'debts', 'settle'), isFalse);
    });

    test('employees.withdraw: صريح أو مدير فقط', () {
      expect(
        can('employee', ['employees.withdraw'], 'employees', 'withdraw'),
        isTrue,
      );
      expect(
        can('manager', ['employees'], 'employees', 'withdraw'),
        isFalse,
      );
      expect(
        can('employee', ['employees.update'], 'employees', 'withdraw'),
        isFalse,
      );
    });

    test('notes.complete وbookings.checkout: صريح أو update فعلي', () {
      expect(can('employee', ['notes.complete'], 'notes', 'complete'), isTrue);
      expect(can('employee', ['notes.update'], 'notes', 'complete'), isTrue);
      expect(can('employee', ['notes'], 'notes', 'complete'), isFalse);
      expect(
        can('employee', ['bookings.checkout'], 'bookings', 'checkout'),
        isTrue,
      );
      expect(
        can('employee', ['bookings.update'], 'bookings', 'checkout'),
        isTrue,
      );
      expect(can('employee', ['bookings'], 'bookings', 'checkout'), isFalse);
    });

    test('مفتاح خاص وحده يفتح وحدته', () {
      expect(
        AuthLocalStore.canAccessModule(
          userType: 'employee',
          permissions: ['debts.settle'],
          module: 'debts',
        ),
        isTrue,
      );
    });

    test('sanitize يحفظ الستة ويسقط المجهول', () {
      final cleaned = PermissionCatalog.sanitize([
        ...PermissionCatalog.specialKeys,
        'payments.bogus',
        'payments.void',
      ]);
      expect(cleaned, containsAll(PermissionCatalog.specialKeys));
      expect(cleaned, isNot(contains('payments.bogus')));
      expect(cleaned.where((k) => k == 'payments.void'), hasLength(1));
    });

    test('محرر الصلاحيات: منح القسم لا يمنح الخاص وسحبه لا يسحبه', () {
      final granted = AuthLocalStore.withModuleGranted(
        ['payments.discount'],
        'payments',
        true,
      );
      expect(granted, containsAll(['payments', 'payments.discount']));
      final revoked = AuthLocalStore.withModuleGranted(
        granted,
        'payments',
        false,
      );
      expect(revoked, ['payments.discount']);
      final toggled = AuthLocalStore.withOperationToggled(
        ['payments'],
        'payments',
        'discount',
        true,
      );
      expect(toggled, containsAll(['payments', 'payments.discount']));
      final untoggled = AuthLocalStore.withOperationToggled(
        toggled,
        'payments',
        'discount',
        false,
      );
      expect(untoggled, ['payments']);
    });
  });

  group('حارس الجلسة الحي', () {
    SyncedAppUserAccount account({
      String uuid = 'uuid-1',
      String username = 'clerk',
      String userType = 'employee',
      List<String> permissions = const ['bookings.view'],
      bool active = true,
      int version = 3,
      bool deleted = false,
    }) => SyncedAppUserAccount(
      localUuid: uuid,
      username: username,
      fullName: 'موظف',
      userType: userType,
      permissions: permissions,
      active: active,
      credentialsVersion: version,
      deleted: deleted,
    );

    Map<String, dynamic> session({
      String username = 'clerk',
      String? cloudId = 'uuid-1',
      int version = 3,
    }) => {
      'username': username,
      'user_type': 'employee',
      'permissions': ['bookings.view'],
      'cloud_user_id': cloudId,
      'credentials_version': version,
    };

    test('جلسة سليمة تبقى وتُحدَّث صلاحياتها من الحساب الحي', () {
      final d = AppUserSessionGuard.evaluate(
        session: session(),
        account: account(permissions: ['debts.settle']),
      );
      expect(d, isA<AppUserSessionKeep>());
      final keep = d as AppUserSessionKeep;
      expect(keep.userJson['permissions'], ['debts.settle']);
      expect(keep.userJson['credentials_version'], 3);
    });

    test('تعطيل/حذف/تغيير نسخة يقطع فورًا', () {
      for (final a in [
        account(active: false),
        account(deleted: true),
        account(version: 4),
        account(uuid: 'uuid-other'),
      ]) {
        expect(
          AppUserSessionGuard.evaluate(session: session(), account: a),
          isA<AppUserSessionCut>(),
        );
      }
      expect(
        AppUserSessionGuard.evaluate(session: session(), account: null),
        isA<AppUserSessionCut>(),
      );
    });

    test('لقطة قديمة بلا نسخة تُختم بعد فحص النشاط', () {
      final d = AppUserSessionGuard.evaluate(
        session: session(version: 0),
        account: account(),
      );
      expect((d as AppUserSessionKeep).userJson['credentials_version'], 3);
    });

    test('admin ثابت بلا صف متزامن يبقى — الدخول المحلي لا ينكسر', () {
      final d = AppUserSessionGuard.evaluate(
        session: session(username: 'admin', cloudId: null, version: 0),
        account: null,
      );
      expect(d, isA<AppUserSessionKeep>());
    });

    test('admin ثابت بصفه المتزامن: لا إعفاء من التعطيل/النسخة', () {
      final s = session(username: 'admin', cloudId: null, version: 3);
      expect(
        AppUserSessionGuard.evaluate(
          session: s,
          account: account(username: 'admin', active: false),
        ),
        isA<AppUserSessionCut>(),
      );
      expect(
        AppUserSessionGuard.evaluate(
          session: s,
          account: account(username: 'admin', version: 9),
        ),
        isA<AppUserSessionCut>(),
      );
      // صف ناقص الصلاحيات لا يقفل هوية المدير المحلي.
      final keep =
          AppUserSessionGuard.evaluate(
                session: s,
                account: account(username: 'admin', permissions: []),
              )
              as AppUserSessionKeep;
      expect(keep.userJson['user_type'], 'admin');
      expect(keep.userJson['permissions'], ['all']);
    });
  });
}
