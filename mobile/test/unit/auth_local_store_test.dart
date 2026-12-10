// اختبارات AuthLocalStore — المسارات المحلية الآمنة (بدون شبكة).
//
// الاستراتيجية: تُحقن SharedPreferences وهمية وذاكرة حساب سحابي وهمية
// (AuthAccountCache) ومحمّل حسابات سحابية وهمي (CloudAccountsLoader)،
// فتُغطى: حسابات مخصصة (PBKDF2 و legacy)، الترحيل التلقائي للنص الصريح،
// الحسابات السحابية وتعطيلها، ذاكرة عدم الاتصال (offline cache)، الصلاحيات،
// والجلسة (current_user / remember_me / auth_type / credentials_version).
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:marina_hotel_mobile/services/auth_local_store.dart';
import 'package:marina_hotel_mobile/services/password_hasher.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _MemoryAuthAccountCache implements AuthAccountCache {
  final Map<String, String> values = {};

  @override
  Future<String?> read(String key) async => values[key];

  @override
  Future<void> write(String key, String value) async {
    values[key] = value;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _MemoryAuthAccountCache cache;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    cache = _MemoryAuthAccountCache();
  });

  AuthLocalStore makeStore({
    Map<String, Map<String, dynamic>> cloudAccounts = const {},
    Object? loaderError,
    AppUsersPuller? appUsersPuller,
  }) {
    if (appUsersPuller != null) {
      return AuthLocalStore(
        accountCache: cache,
        appUsersPuller: appUsersPuller,
      );
    }
    return AuthLocalStore(
      accountCache: cache,
      cloudAccountsLoader: ({bool includeInactive = false}) async {
        if (loaderError != null) throw loaderError;
        if (includeInactive) return cloudAccounts;
        return Map.fromEntries(
          cloudAccounts.entries.where((e) => e.value['active'] != false),
        );
      },
    );
  }

  /// تزرع حساباً مخصصاً محلياً في SharedPreferences مباشرة.
  Future<void> seedCustomAccount(
    String username, {
    required String password, // نص صريح أو hash جاهز
    String fullName = 'مستخدم تجريبي',
    String userType = 'employee',
    int id = 7,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString('custom_accounts');
    final accounts = raw == null
        ? <String, dynamic>{}
        : jsonDecode(raw) as Map<String, dynamic>;
    accounts[username] = {
      'password': password,
      'full_name': fullName,
      'user_type': userType,
      'id': id,
    };
    await prefs.setString('custom_accounts', jsonEncode(accounts));
  }

  group('مساعدات الصلاحيات الثابتة', () {
    test('isManagerialRole يمنح الإدارة والمشرفين فقط', () {
      expect(AuthLocalStore.isManagerialRole('admin'), isTrue);
      expect(AuthLocalStore.isManagerialRole('manager'), isTrue);
      expect(AuthLocalStore.isManagerialRole('supervisor'), isTrue);
      expect(AuthLocalStore.isManagerialRole('employee'), isFalse);
      expect(AuthLocalStore.isManagerialRole(null), isFalse);
    });

    test('canPerform: admin وصلاحية all يفتحان كل شيء', () {
      expect(
        AuthLocalStore.canPerform(
          userType: 'admin',
          permissions: [],
          module: 'payments',
          action: 'delete',
        ),
        isTrue,
      );
      expect(
        AuthLocalStore.canPerform(
          userType: 'employee',
          permissions: ['all'],
          module: 'payments',
          action: 'delete',
        ),
        isTrue,
      );
    });

    test('canPerform: view/create متاحان لمن يدخل الوحدة', () {
      const perms = ['payments'];
      expect(
        AuthLocalStore.canPerform(
          userType: 'employee',
          permissions: perms,
          module: 'payments',
          action: 'view',
        ),
        isTrue,
      );
      expect(
        AuthLocalStore.canPerform(
          userType: 'employee',
          permissions: perms,
          module: 'payments',
          action: 'create',
        ),
        isTrue,
      );
    });

    test('canPerform: تعديل/حذف يتطلبان دوراً إدارياً أو مفتاحاً دقيقاً', () {
      expect(
        AuthLocalStore.canPerform(
          userType: 'employee',
          permissions: ['payments'],
          module: 'payments',
          action: 'update',
        ),
        isFalse,
      );
      expect(
        AuthLocalStore.canPerform(
          userType: 'employee',
          permissions: ['payments', 'payments.update'],
          module: 'payments',
          action: 'update',
        ),
        isTrue,
      );
      expect(
        AuthLocalStore.canPerform(
          userType: 'supervisor',
          permissions: ['payments'],
          module: 'payments',
          action: 'delete',
        ),
        isTrue,
      );
    });

    test('canPerform: من دون دخول الوحدة يُرفض', () {
      expect(
        AuthLocalStore.canPerform(
          userType: 'employee',
          permissions: ['reports'],
          module: 'payments',
          action: 'view',
        ),
        isFalse,
      );
    });

    test('canAccessModule: مفتاح القسم أو مفاتيح العمليات الدقيقة', () {
      expect(
        AuthLocalStore.canAccessModule(
          userType: 'employee',
          permissions: ['payments'],
          module: 'payments',
        ),
        isTrue,
      );
      expect(
        AuthLocalStore.canAccessModule(
          userType: 'employee',
          permissions: ['payments.view'],
          module: 'payments',
        ),
        isTrue,
      );
      expect(
        AuthLocalStore.canAccessModule(
          userType: 'employee',
          permissions: ['reports'],
          module: 'payments',
        ),
        isFalse,
      );
    });

    test('مفاتيح الصلاحيات من الكتالوج غير فارغة', () {
      expect(AuthLocalStore.permissionKeys, isNotEmpty);
      expect(AuthLocalStore.operationPermissionKeys, isNotEmpty);
      expect(AuthLocalStore.permissionEditorKeys, isNotEmpty);
      expect(AuthLocalStore.permissionKeysForModule('payments'), isNotEmpty);
      expect(AuthLocalStore.operationLabel('view'), isNotEmpty);
    });
  });

  group('الحسابات الثابتة والجلسة', () {
    test('isFixedAccount يتعرف على admin فقط', () {
      final store = makeStore();
      expect(store.isFixedAccount('admin'), isTrue);
      expect(store.isFixedAccount('سائد'), isFalse);
    });

    test('حفظ وتحميل ومسح المستخدم الحالي', () async {
      final store = makeStore();
      expect(await store.loadCurrentUser(), isNull);

      await store.saveCurrentUser({'username': 'admin', 'user_type': 'admin'});
      final user = await store.loadCurrentUser();
      expect(user, isNotNull);
      expect(user!['username'], 'admin');

      await store.clearSession();
      expect(await store.loadCurrentUser(), isNull);
    });

    test('clearSession يحفظ remember_me عند تفعيله', () async {
      final store = makeStore();
      await store.setRememberMe(true);
      expect(await store.getRememberMe(), isTrue);

      await store.saveCurrentUser({'username': 'admin'});
      await store.clearSession();
      // remember_me يبقى محفوظاً بعد المسح عند تفعيله
      expect(await store.getRememberMe(), isTrue);
    });

    test(
      'clearSession بدون remember-me يعيد العلم للقيمة الافتراضية',
      () async {
        final store = makeStore();
        await store.setRememberMe(false);
        expect(await store.getRememberMe(), isFalse);
        await store.saveCurrentUser({'username': 'admin'});
        await store.clearSession();
        // مفتاح remember_me أُزيل من التخزين → الـ getter يعيد الافتراضي true
        expect(
          await store.getRememberMe(),
          isTrue,
          reason: 'بعد إزالة المفتاح يعود الافتراضي (true)',
        );
      },
    );

    test('نوع المصادقة ونسخة بيانات الاعتماد', () async {
      final store = makeStore();
      expect(await store.getAuthType(), AuthType.local);
      await store.setAuthType(AuthType.local);
      expect(await store.getAuthType(), AuthType.local);

      expect(await store.getCredentialsVersion(), isNull);
      await store.saveCredentialsVersion(5);
      expect(await store.getCredentialsVersion(), 5);
    });
  });

  group('التحقق من بيانات الاعتماد المحلية', () {
    test('حساب مخصص بكلمة مرور مشفرة PBKDF2 ينجح', () async {
      final store = makeStore();
      await seedCustomAccount(
        'سائد',
        password: PasswordHasher.hash('سِر123'),
        userType: 'manager',
        id: 3,
      );
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        'user_permissions',
        jsonEncode({
          'سائد': ['payments', 'payments.update'],
        }),
      );

      final user = await store.validateCredentials('سائد', 'سِر123');
      expect(user, isNotNull);
      expect(user!['username'], 'سائد');
      expect(user['user_type'], 'manager');
      expect(user['full_name'], 'مستخدم تجريبي');
      expect(user['permissions'], contains('payments'));
      expect(user['permissions'], contains('payments.update'));
    });

    test('كلمة مرور خاطئة تُرفض', () async {
      final store = makeStore();
      await seedCustomAccount(
        'user1',
        password: PasswordHasher.hash('correct'),
      );
      final user = await store.validateCredentials('user1', 'wrong');
      expect(user, isNull);
    });

    test('مستخدم مجهول بلا حسابات سحابية يُرفض', () async {
      final store = makeStore();
      expect(await store.validateCredentials('ghost', 'x'), isNull);
    });

    test('كلمة مرور نص صريح (legacy) تُرحَّل تلقائياً إلى PBKDF2', () async {
      final store = makeStore();
      await seedCustomAccount('قديم', password: 'plainpass');

      final user = await store.validateCredentials('قديم', 'plainpass');
      expect(user, isNotNull);

      final prefs = await SharedPreferences.getInstance();
      final accounts =
          jsonDecode(prefs.getString('custom_accounts')!)
              as Map<String, dynamic>;
      final stored = accounts['قديم']['password'] as String;
      expect(stored, startsWith('pbkdf2_sha256'));
      // الدخول مرة أخرى بالكلمة الجديدة يعمل بعد الترحيل
      final again = await store.validateCredentials('قديم', 'plainpass');
      expect(again, isNotNull);
    });
  });

  group('الحسابات السحابية والذاكرة الاحتياطية', () {
    test('حساب سحابي نشط يدخل بصلاحيات JSON', () async {
      final store = makeStore(
        cloudAccounts: {
          'cloudy': {
            'password': PasswordHasher.hash('cloudpass'),
            'full_name': 'سحابي',
            'user_type': 'admin',
            'is_cloud': true,
            'active': true,
            'is_locked': false,
            'permissions_json': jsonEncode(['bookings', 'payments']),
            'credentials_version': 9,
          },
        },
      );
      final user = await store.validateCredentials('cloudy', 'cloudpass');
      expect(user, isNotNull);
      expect(user!['permissions'], contains('bookings'));
      expect(user['cloud_user_id'], isNull);
      // credentials_version محفوظة محلياً من الحساب السحابي
      expect(await store.getCredentialsVersion(), 9);
      // نسخة عدم الاتصال كُتبت في الذاكرة الآمنة
      expect(cache.values, contains('cached_cloud_accounts_v1'));
    });

    test('الحساب المخصص المرفوع يخضع لحالة التعطيل السحابية', () async {
      await seedCustomAccount(
        'managed-local',
        password: PasswordHasher.hash('local-pass'),
      );
      final store = makeStore(
        cloudAccounts: {
          'managed-local': {
            'password': PasswordHasher.hash('cloud-pass'),
            'is_cloud': true,
            'active': false,
            'is_locked': false,
          },
        },
      );

      expect(
        await store.validateCredentials('managed-local', 'local-pass'),
        isNull,
      );
      expect(
        await store.validateCredentials('managed-local', 'cloud-pass'),
        isNull,
      );
    });

    test('حساب سحابي معطل أو مقفل يُرفض', () async {
      final store = makeStore(
        cloudAccounts: {
          'inactive': {
            'password': PasswordHasher.hash('p1'),
            'is_cloud': true,
            'active': false,
            'is_locked': false,
          },
          'locked': {
            'password': PasswordHasher.hash('p2'),
            'is_cloud': true,
            'active': true,
            'is_locked': true,
          },
        },
      );
      expect(await store.validateCredentials('inactive', 'p1'), isNull);
      expect(await store.validateCredentials('locked', 'p2'), isNull);
    });

    test('فشل محمّل السحابة يرجع إلى الذاكرة الاحتياطية', () async {
      // الخطوة 1: محمّل يعمل → يكتب الذاكرة الاحتياطية
      final store1 = makeStore(
        cloudAccounts: {
          'offline': {
            'password': PasswordHasher.hash('offlinepass'),
            'full_name': 'بدون شبكة',
            'user_type': 'employee',
            'is_cloud': true,
            'active': true,
            'is_locked': false,
            'permissions_json': '[]',
          },
        },
      );
      await store1.loadCloudAccounts();
      expect(cache.values['cached_cloud_accounts_v1'], isNotNull);

      // الخطوة 2: محمّل يفشل → validateCredentials يعمل من الذاكرة
      final store2 = AuthLocalStore(
        accountCache: cache,
        cloudAccountsLoader: ({bool includeInactive = false}) async =>
            throw StateError('لا شبكة'),
      );
      final user = await store2.validateCredentials('offline', 'offlinepass');
      expect(user, isNotNull);
      expect(user!['username'], 'offline');
    });

    test('الحسابات السحابية المعطلة لا تُحفظ في ذاكرة عدم الاتصال', () async {
      final store = makeStore(
        cloudAccounts: {
          'active1': {'password': 'x', 'active': true, 'is_locked': false},
          'inactive1': {'password': 'x', 'active': false, 'is_locked': false},
        },
      );
      await store.loadCloudAccounts();
      final cachedRaw = cache.values['cached_cloud_accounts_v1']!;
      final cached = jsonDecode(cachedRaw) as Map<String, dynamic>;
      expect(cached.keys, contains('active1'));
      expect(cached.keys, isNot(contains('inactive1')));
    });

    test('سحب D1 الناجح الفارغ يمسح الحسابات القديمة من الكاش', () async {
      await makeStore(
        appUsersPuller: () async => [
          {
            'local_uuid': 'user_old',
            'username': 'old',
            'password': PasswordHasher.hash('old-pass'),
            'active': 1,
          },
        ],
      ).loadCloudAccounts();
      expect(cache.values['cached_cloud_accounts_v1'], contains('old'));

      final refreshed = await makeStore(
        appUsersPuller: () async => [],
      ).loadCloudAccounts();
      expect(refreshed, isEmpty);
      final cached =
          jsonDecode(cache.values['cached_cloud_accounts_v1']!)
              as Map<String, dynamic>;
      expect(cached, isEmpty);
    });

    test('tombstone البعيد يمنع عودة الحساب من الكاش ويُحفظ محلياً', () async {
      await makeStore(
        appUsersPuller: () async => [
          {
            'local_uuid': 'user_remote',
            'username': 'remote',
            'password': PasswordHasher.hash('remote-pass'),
            'active': 1,
          },
        ],
      ).loadCloudAccounts();

      final store = makeStore(
        appUsersPuller: () async => [
          {
            'local_uuid': 'user_remote',
            'username': 'remote',
            'deleted_at': 1760000000,
          },
        ],
      );
      expect(await store.loadCloudAccounts(), isEmpty);
      expect(await store.validateCredentials('remote', 'remote-pass'), isNull);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getStringList('deleted_cloud_users_v1'), contains('remote'));

      final offline = await makeStore(
        appUsersPuller: () async => throw StateError('offline'),
      ).loadCloudAccounts();
      expect(offline, isEmpty);
    });

    test('الحساب المحذوف محلياً يبقى محجوباً عند فشل الشبكة', () async {
      await makeStore(
        appUsersPuller: () async => [
          {
            'local_uuid': 'user_local_delete',
            'username': 'local-delete',
            'password': PasswordHasher.hash('delete-pass'),
            'active': 1,
          },
        ],
      ).loadCloudAccounts();
      final prefs = await SharedPreferences.getInstance();
      await prefs.setStringList('deleted_cloud_users_v1', ['local-delete']);

      final store = makeStore(
        appUsersPuller: () async => throw StateError('offline'),
      );
      expect(await store.loadCloudAccounts(), isEmpty);
      final inactive = await store.loadCloudAccounts(includeInactive: true);
      expect(inactive['local-delete']?['is_locked'], isTrue);
      expect(inactive['local-delete']?['deleted_pending'], isTrue);
      expect(
        await store.validateCredentials('local-delete', 'delete-pass'),
        isNull,
      );
    });

    test('قيم active النصية من D1 تُفسر بشكل صحيح', () async {
      final accounts = await makeStore(
        appUsersPuller: () async => [
          {
            'local_uuid': 'user_disabled',
            'username': 'disabled',
            'password': PasswordHasher.hash('disabled-pass'),
            'active': '0',
          },
          {
            'local_uuid': 'user_enabled',
            'username': 'enabled',
            'password': PasswordHasher.hash('enabled-pass'),
            'active': '1',
          },
        ],
      ).loadCloudAccounts();
      expect(accounts.keys, ['enabled']);
      expect(
        await makeStore(
          appUsersPuller: () async => [
            {
              'local_uuid': 'user_enabled',
              'username': 'enabled',
              'password': PasswordHasher.hash('enabled-pass'),
              'active': '1',
            },
          ],
        ).validateCredentials('enabled', 'enabled-pass'),
        isNotNull,
      );
    });
  });

  group('قوائم المستخدمين', () {
    test('getAllUsernames يجمع الثابت والمخصص والسحابي مرتباً', () async {
      final store = makeStore(
        cloudAccounts: {
          'zcloud': {'password': 'x', 'active': true},
        },
      );
      await seedCustomAccount('acustom', password: 'x');
      // صلاحيات مستخدم إضافي بلا حساب
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        'user_permissions',
        jsonEncode(<String, List<String>>{'mpermitted': <String>[]}),
      );

      final names = await store.getAllUsernames();
      expect(names, contains('admin'));
      expect(names, contains('acustom'));
      expect(names, contains('zcloud'));
      expect(names, contains('mpermitted'));
      final sorted = List<String>.from(names)..sort();
      expect(names, sorted);
      expect(await store.getUsersCount(), names.length);
    });

    test('getAllAccountsDetailed يميز الأنواع الثلاثة', () async {
      final store = makeStore(
        cloudAccounts: {
          'cloudy2': {
            'password': 'x',
            'full_name': 'سحابي2',
            'user_type': 'manager',
            'active': true,
          },
        },
      );
      await seedCustomAccount(
        'custom2',
        password: 'x',
        fullName: 'مخصص2',
        userType: 'employee',
        id: 42,
      );

      final all = await store.getAllAccountsDetailed();
      final adminRow = all.firstWhere((r) => r['username'] == 'admin');
      expect(adminRow['is_fixed'], isTrue);
      expect(adminRow['user_type'], 'admin');

      final customRow = all.firstWhere((r) => r['username'] == 'custom2');
      expect(customRow['is_fixed'], isFalse);
      expect(customRow['full_name'], 'مخصص2');
      expect(customRow['id'], 42);

      final cloudRow = all.firstWhere((r) => r['username'] == 'cloudy2');
      expect(cloudRow['is_cloud'], isTrue);
      expect(cloudRow['full_name'], 'سحابي2');
    });
  });

  group('قراءة الصلاحيات المحفوظة', () {
    test('getPermissions يقرأ من التخزين و admin يحصل على all', () async {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        'user_permissions',
        jsonEncode({
          'u1': ['dashboard', 'rooms'],
        }),
      );
      final store = makeStore();
      expect(await store.getPermissions('u1'), ['dashboard', 'rooms']);
      expect(await store.getPermissions('admin'), ['all']);
      // مستخدم بلا سجلات → قائمة فارغة
      expect(await store.getPermissions('nobody'), isEmpty);
    });
  });
}
