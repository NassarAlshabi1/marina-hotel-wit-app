import 'dart:async';
import 'dart:convert';

import 'package:appwrite/appwrite.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../utils/app_logger.dart';
import '../utils/id.dart';
import '../utils/json_isolate.dart';
import 'appwrite_service.dart';
import 'cloudflare_d1_app_users_source.dart';
import 'permission_catalog.dart';
import 'appwrite_sync_manager.dart';
import 'password_hasher.dart';

enum AuthType { local }

typedef CloudAccountsLoader =
    Future<Map<String, Map<String, dynamic>>> Function({bool includeInactive});

abstract interface class AuthAccountCache {
  Future<String?> read(String key);
  Future<void> write(String key, String value);
}

class _FlutterSecureAuthAccountCache implements AuthAccountCache {
  const _FlutterSecureAuthAccountCache(this._storage);

  final FlutterSecureStorage _storage;

  @override
  Future<String?> read(String key) => _storage.read(key: key);

  @override
  Future<void> write(String key, String value) =>
      _storage.write(key: key, value: value);
}

class AuthLocalStore {
  AuthLocalStore({
    FlutterSecureStorage? secureStorage,
    AuthAccountCache? accountCache,
    CloudAccountsLoader? cloudAccountsLoader,
  }) : _accountCache =
           accountCache ??
           _FlutterSecureAuthAccountCache(
             secureStorage ?? _defaultSecureStorage,
           ),
       _cloudAccountsLoader = cloudAccountsLoader;

  final AuthAccountCache _accountCache;
  final CloudAccountsLoader? _cloudAccountsLoader;

  static const FlutterSecureStorage _defaultSecureStorage =
      FlutterSecureStorage(
        aOptions: AndroidOptions(encryptedSharedPreferences: true),
        iOptions: IOSOptions(
          accessibility: KeychainAccessibility.first_unlock_this_device,
        ),
      );

  String _cloudDocumentId(String username) {
    final legacyId = 'user_$username';
    final validLegacy =
        legacyId.length <= 36 &&
        RegExp(r'^[A-Za-z0-9._-]+$').hasMatch(legacyId);
    if (validLegacy) return legacyId;

    final digest = sha256.convert(utf8.encode(username)).toString();
    return 'user_${digest.substring(0, 31)}';
  }

  static const _kCurrentUser = 'current_user';
  static const _kPermissionsMap = 'user_permissions';
  static const _kCustomAccounts = 'custom_accounts';
  static const _kCachedCloudAccounts = 'cached_cloud_accounts_v1';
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

  /// يتحقق من صلاحية عملية محددة — نظير AuthUser.canPerform في
  /// Kotlin وقواعد عملياته الخاصة، مع إصلاح منح module.delete
  /// الضمني: مفتاح الحذف وحده لا يمنح view ولا create، ومفتاح
  /// العرض وحده لا يمنح create. مفتاح الوحدة القديم يمنح view/create
  /// كما كان (توافق الحسابات القائمة)، وupdate/delete للدور الإداري
  /// أو المفتاح الدقيق، ولا يمنح العمليات الخاصة لغير الإداري.
  static bool canPerform({
    required String? userType,
    required List<String> permissions,
    required String module,
    required String action,
  }) {
    final isAdmin = userType == 'admin' || permissions.contains('all');
    bool has(String key) => permissions.contains(key);
    bool basic(String basicAction) {
      if (isAdmin || has('$module.$basicAction')) return true;
      if (basicAction == 'view' || basicAction == 'create') {
        return has(module);
      }
      // update/delete: دور إداري مع دخول الوحدة، لا المفتاح القديم وحده.
      return isManagerialRole(userType) &&
          (has(module) ||
              permissionKeysForModule(module).any(permissions.contains));
    }

    // العمليات الخاصة بقواعد Kotlin حرفياً.
    switch ((module, action)) {
      case ('payments', 'void'):
        return isAdmin || isManagerialRole(userType) || has('payments.void');
      case ('payments', 'discount'):
        return isAdmin || has('payments.discount');
      case ('debts', 'settle'):
        return isAdmin || has('debts.settle') || basic('update');
      case ('employees', 'withdraw'):
        return isAdmin || has('employees.withdraw');
      case ('notes', 'complete'):
        return isAdmin || has('notes.complete') || basic('update');
      case ('bookings', 'checkout'):
        return isAdmin || has('bookings.checkout') || basic('update');
    }
    if (isAdmin) return true;
    if (action == 'view' || action == 'create') {
      return has(module) || has('$module.$action');
    }
    return basic(action);
  }

  /// يستخدم لحارس الصفحة والقائمة: يكفي امتلاك أي صلاحية تشغيلية.
  static bool canAccessModule({
    required String? userType,
    required List<String> permissions,
    required String module,
  }) {
    if (userType == 'admin' || permissions.contains('all')) return true;
    if (permissions.contains(module)) return true;
    return permissionKeysForModule(module).any(permissions.contains);
  }

  /// حسابات افتراضية للوصول المحلي (fallback عند عدم توفر Appwrite Cloud).
  /// كلمة مرور المدير المحلي محفوظة كتحقق PBKDF2 مملّح، لا كنص صريح.
  ///
  /// ⚠️ مهم: هذه الحسابات تعمل فقط على الأجهزة التي لم تُهاجر لـ Appwrite Cloud.
  /// الأجهزة المُهاجرة تستخدم `app_users` collection في Cloud.
  /// حساب قياس 1GB منفصل، لا يُضمَّن إلا عند بناء اختبار الأداء صراحةً.
  static const bool _lowRamPerfTestEnabled = bool.fromEnvironment(
    'MARINA_LOW_RAM_PERF_TEST',
  );
  static const String _lowRamPerfTestUsername = 'ci_perf';
  static const String _lowRamPerfTestPasswordHash =
      r'pbkdf2_sha256$100000$bWFyaW5hLWxvd3JhbS0wMQ==$yTjvc6gRjxyMaJgw9keyFubhawK+CCUkLmmn3sfMnzU=';
  static const List<String> _lowRamPerfTestPermissions = [
    'dashboard',
    'bookings',
    'payments',
    'expenses',
    'rooms',
    'reports',
  ];

  static const Map<String, Map<String, dynamic>> _fixedAccounts = {
    'admin': {
      'password':
          r'pbkdf2_sha256$100000$b1M/nOTsNvDaYSDcqvXqbg==$ToNC4MMLGeMcuEbJZKgB/xib/U1eOOmJm/nrxLw1MJo=',
      'user_type': 'admin',
      'full_name': 'مدير النظام',
      'id': 1,
    },
    if (_lowRamPerfTestEnabled)
      _lowRamPerfTestUsername: {
        'password': _lowRamPerfTestPasswordHash,
        'user_type': 'employee',
        'full_name': 'Low-RAM CI test user',
        'id': 900001,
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
    final raw = prefs.getString(_kCustomAccounts);
    if (raw == null || raw.isEmpty) {
      return {};
    }
    try {
      final decoded = await JsonIsolate.decodeAsMap(raw);
      return decoded.map((key, value) {
        if (value is Map) {
          return MapEntry(
            key.toString(),
            value.map((k, v) => MapEntry(k.toString(), v)),
          );
        }
        return MapEntry(key.toString(), <String, dynamic>{});
      });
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

  /// سحب المستخدمين من Appwrite Cloud (app_users collection)
  /// يعيد Map<username, account_data> أو فارغ عند الفشل
  Future<Map<String, Map<String, dynamic>>> loadCloudAccounts({
    bool includeInactive = false,
  }) async {
    try {
      final injectedLoader = _cloudAccountsLoader;
      if (injectedLoader != null) {
        final accounts = await injectedLoader(includeInactive: includeInactive);
        await _saveCachedCloudAccounts(accounts);
        return accounts;
      }
      final appwrite = AppwriteService();
      await appwrite.initialize();
      final docs = await appwrite.listDocuments(
        collectionId: 'app_users',
        useCache: false,
      );
      final cloudAccounts = <String, Map<String, dynamic>>{};
      for (final doc in docs) {
        final d = doc.data;
        final username = (d['username'] ?? '').toString().trim();
        if (username.isEmpty) continue;
        final active = d['active'] ?? d['isActive'];
        if (active == false && !includeInactive) continue;
        cloudAccounts[username] = {
          'password': (d['password'] ?? '').toString(),
          'full_name': (d['full_name'] ?? username).toString(),
          'user_type': (d['user_type'] ?? d['role'] ?? 'employee').toString(),
          // id محلي للتوافق فقط؛ doc.$id هوية Cloud الثابتة بين الأجهزة.
          'id': doc.$id.hashCode,
          'cloud_user_id': doc.$id,
          'doc_id': doc.$id,
          'is_cloud': true,
          'permissions_json': (d['permissions'] ?? '[]').toString(),
          'active': active ?? true,
          'is_locked': d['isLocked'] == true || d['is_locked'] == true,
          'credentials_version': d['credentials_version'] ?? 1,
          'role': (d['role'] ?? d['user_type'] ?? 'employee').toString(),
          'version': d['version'] ?? 1,
          'lastModified': d['lastModified'],
        };
      }
      if (cloudAccounts.isNotEmpty) {
        AppLogger.debug(
          'Cloud users loaded: ${cloudAccounts.keys.join(', ')}',
          tag: 'AUTH',
        );
      }
      // نسخة مشفّرة على الجهاز تتيح للمستخدم الذي سبق مزامنته تسجيل الدخول
      // دون شبكة. لا نحتفظ بالحسابات المعطلة أو المقفلة في هذه النسخة.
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

  /// يجمع مصادر الحسابات المحلية والسحابية والصلاحيات لبناء مرآة `app_users`
  /// في مسار النسخ الاحتياطي إلى Cloudflare D1.
  ///
  /// تحميل الحسابات السحابية Best-effort؛ فـ [loadCloudAccounts] يستخدم
  /// النسخة الآمنة المحلية عند تعذر الشبكة، لذلك لا يمنع النسخ الاحتياطي
  /// المحلي عند العمل دون اتصال.
  Future<AppUsersBackupInputs> loadD1BackupInputs() async {
    final prefs = await SharedPreferences.getInstance();
    final permissions = <String, dynamic>{};
    final rawPermissions = prefs.getString(_kPermissionsMap);
    if (rawPermissions != null && rawPermissions.isNotEmpty) {
      try {
        final decoded = await JsonIsolate.decodeAsMap(rawPermissions);
        permissions.addAll(decoded);
      } catch (e, st) {
        AppLogger.warning(
          'تعذر قراءة خريطة الصلاحيات لنسخة Cloudflare D1',
          tag: 'AUTH',
          error: e,
          stackTrace: st,
        );
      }
    }

    return AppUsersBackupInputs(
      localAccounts: await _loadCustomAccounts(),
      cloudAccounts: await loadCloudAccounts(includeInactive: true),
      permissionsByUser: permissions,
      fixedAccounts: _fixedAccounts,
      exportedAtIso: DateTime.now().toUtc().toIso8601String(),
    );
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
    } catch (e, st) {
      // فشل التخزين الاحتياطي لا يمنع الدخول عند توفر Appwrite.
      AppLogger.warning(
        'تعذر تحديث نسخة الحسابات السحابية الآمنة',
        tag: 'AUTH',
        error: e,
        stackTrace: st,
      );
    }
  }

  Future<Map<String, Map<String, dynamic>>> _loadCachedCloudAccounts() async {
    try {
      final raw = await _accountCache.read(_kCachedCloudAccounts);
      if (raw == null || raw.isEmpty) return {};
      final decoded = await JsonIsolate.decodeAsMap(raw);
      return decoded.map((key, value) {
        if (value is Map) {
          return MapEntry(
            key.toString(),
            value.map((k, v) => MapEntry(k.toString(), v)),
          );
        }
        return MapEntry(key.toString(), <String, dynamic>{});
      });
    } catch (e, st) {
      AppLogger.warning(
        'تعذر قراءة نسخة الحسابات السحابية الآمنة',
        tag: 'AUTH',
        error: e,
        stackTrace: st,
      );
      return {};
    }
  }

  Future<Map<String, dynamic>?> validateCredentials(
    String username,
    String password,
  ) async {
    final normalized = username.trim();

    // الحساب الثابت (admin) محلي بقرار المالك ولا يُستبدل سحابياً.
    Map<String, dynamic>? account = _fixedAccounts[normalized];

    // غير الثابت: السحابة مرجعية عند وجود الحساب فيها (شاملاً المعطّل).
    // سابقاً كانت النسخة المحلية المخصصة تسبق السحابة، فحساب عطّله
    // المدير سحابياً أو غيّر كلمته يبقى يدخل بالنسخة المحلية القديمة.
    // عند تعذر الشبكة تعيد loadCloudAccounts النسخة الآمنة المحلية
    // (نشطة فقط) فيبقى الدخول الأوفلاين يعمل؛ وإن لم يوجد الحساب
    // سحابياً أصلاً يُستخدم المحلي المخصص.
    if (account == null) {
      final cloudAccounts = await loadCloudAccounts(includeInactive: true);
      account = cloudAccounts[normalized];
      account ??= await _getCustomAccount(normalized);
    }

    if (account == null) {
      return null;
    }
    if (account['is_cloud'] == true &&
        (account['active'] == false || account['is_locked'] == true)) {
      return null;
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

    // تحميل الصلاحيات: admin = all, cloud = من JSON, local = من SharedPreferences
    List<String> perms;
    if (normalized == 'admin') {
      perms = ['all'];
    } else if (account['is_cloud'] == true) {
      // مستخدم سحابي — الصلاحيات من الحقل JSON
      try {
        final permsJson = account['permissions_json'] as String? ?? '[]';
        final parsed = await JsonIsolate.decode(permsJson);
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
      // حفظ credentials_version لمراقبة الجلسة
      try {
        // يحتوي السجل الذي جرى تحميله للتو (أو من النسخة الآمنة) على
        // credentials_version؛ لا حاجة لطلب شبكة إضافي بعد فحص كلمة المرور.
        final version = (account['credentials_version'] as num?)?.toInt();
        if (version != null) await saveCredentialsVersion(version);
      } catch (e, st) {
        AppLogger.warning(
          'تعذر حفظ credentials_version المحلي للمستخدم $normalized',
          tag: 'AUTH',
          error: e,
          stackTrace: st,
        );
      }
    } else {
      perms = await getPermissions(normalized);
    }

    return {
      'id': account['id'] ?? 0,
      'cloud_user_id': account['cloud_user_id'],
      'username': normalized,
      'full_name': (account['full_name'] ?? normalized).toString(),
      'user_type': (account['user_type'] ?? 'employee').toString(),
      'permissions': perms,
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

  /// رفع مستخدم إلى Appwrite Cloud
  ///
  /// ✅ يُرسل الحقول الأساسية فقط (16 من 33) — كافية للمصادقة + المزامنة.
  /// الحقول المُستبعدة (serverId, deletedAt*, createdAtIso, epoch duplicates,
  /// idempotencyKey, syncTimestamp, sync_origin, camelCase duplicates) ليست
  /// ضرورية للمستخدمين — Appwrite يملأها بـ NULL تلقائياً.
  Future<void> _pushUserToCloud({
    required String username,
    required String password,
    required String fullName,
    required String userType,
    required List<String> permissions,
  }) async {
    try {
      final appwrite = AppwriteService();
      await appwrite.initialize();
      final docId = _cloudDocumentId(username);
      final localUuid = IdGen.uuid();
      final hashedPassword = PasswordHasher.hash(password);
      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      final deviceId = await _getDeviceId() ?? '';
      final vectorClock = deviceId.isEmpty
          ? '{}'
          : jsonEncode(<String, int>{deviceId: 1});

      await appwrite.upsertDocument(
        collectionId: 'app_users',
        documentId: docId,
        data: {
          // الحقول الأساسية (9)
          'username': username,
          'password': hashedPassword,
          'full_name': fullName,
          'user_type': userType,
          'userType': userType,
          'permissions': jsonEncode(permissions),
          'active': true,
          'last_login': 0,
          'credentials_version': 1,
          'role': userType,

          // حقول المزامنة الأساسية فقط (7)
          'localUuid': localUuid,
          'createdAt': now,
          'updatedAt': now,
          'lastModified': now,
          'lastModifiedEpoch': now,
          'syncTimestamp': now,
          'version': 1,
          'vectorClock': vectorClock,
          'deviceId': deviceId,
        },
      );
      AppLogger.debug(
        'User $username pushed to cloud (password hashed)',
        tag: 'AUTH',
      );
    } catch (e) {
      AppLogger.warning(
        'Failed to push user $username to cloud',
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

      // 2️⃣ تحديث السحابة (إذا كان حساباً سحابياً)
      if (account['is_cloud'] == true) {
        final docId = account['doc_id'] as String?;
        if (docId != null && docId.isNotEmpty) {
          final appwrite = AppwriteService();
          await appwrite.initialize();
          await appwrite.updateDocument(
            collectionId: 'app_users',
            documentId: docId,
            data: {'password': hashedPassword},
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
    final raw = prefs.getString(_kPermissionsMap);
    if (raw != null) {
      try {
        final decoded = await JsonIsolate.decodeAsMap(raw);
        final permissions = decoded.map(
          (key, value) => MapEntry(key.toString(), value),
        );
        permissions.remove(username);
        await prefs.setString(_kPermissionsMap, jsonEncode(permissions));
      } catch (e, st) {
        AppLogger.warning(
          'تعذر تنظيف صلاحيات المستخدم المحلي المحذوف $username',
          tag: 'AUTH',
          error: e,
          stackTrace: st,
        );
      }
    }
    return true;
  }

  /// تحديث بيانات مستخدم سحابي (اسم، كلمة مرور، صلاحيات) + زيادة credentials_version
  /// يعيد true إذا نجح → يجب قطع الجلسة على الأجهزة الأخرى
  Future<bool> updateCloudUser({
    required String username,
    required String docId,
    String? newPassword,
    String? newFullName,
    String? newUserType,
    List<String>? newPermissions,
    bool? active,
  }) async {
    Map<String, dynamic>? pendingData;
    try {
      final appwrite = AppwriteService();
      await appwrite.initialize();

      // سحب المستند الحالي لمعرفة credentials_version الحالي
      final currentDoc = await appwrite.getDocument(
        collectionId: 'app_users',
        documentId: docId,
      );
      final currentVersion =
          (currentDoc.data['credentials_version'] as num?)?.toInt() ?? 0;
      final nextVersion = currentVersion + 1;

      final data = <String, dynamic>{'credentials_version': nextVersion};

      // ✅ تشفير كلمة المرور الجديدة قبل رفعها للسحابة
      if (newPassword != null && newPassword.isNotEmpty) {
        data['password'] = PasswordHasher.hash(newPassword);
      }
      if (newFullName != null) data['full_name'] = newFullName;
      if (newUserType != null) {
        data['user_type'] = newUserType;
        data['role'] = newUserType;
      }
      if (newPermissions != null) {
        data['permissions'] = jsonEncode(newPermissions);
      }
      if (active != null) data['active'] = active;

      // ✅ تحديث حقول المزامنة الأساسية فقط
      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      data['updatedAt'] = now;
      data['lastModified'] = now;
      data['lastModifiedEpoch'] = now;
      data['syncTimestamp'] = now;
      data['version'] = (currentDoc.data['version'] as num?)?.toInt() ?? 1;
      data['version'] = (data['version'] as int) + 1;
      pendingData = Map<String, dynamic>.from(data);

      await appwrite.updateDocument(
        collectionId: 'app_users',
        documentId: docId,
        data: data,
      );

      AppLogger.info(
        'Cloud user $username updated (version $currentVersion → $nextVersion)',
        tag: 'AUTH',
      );

      return true;
    } catch (e) {
      if (_isRetryablePermissionSyncError(e)) {
        final queuedData =
            pendingData ??
            <String, dynamic>{
              'username': username,
              'updatedAt': DateTime.now().millisecondsSinceEpoch ~/ 1000,
              'lastModified': DateTime.now().millisecondsSinceEpoch ~/ 1000,
              'lastModifiedEpoch':
                  DateTime.now().millisecondsSinceEpoch ~/ 1000,
              'syncTimestamp': DateTime.now().millisecondsSinceEpoch ~/ 1000,
              'version': 0,
            };
        if (newPassword != null && newPassword.isNotEmpty) {
          queuedData['password'] = PasswordHasher.hash(newPassword);
        }
        if (newFullName != null) queuedData['full_name'] = newFullName;
        if (newUserType != null) {
          queuedData['user_type'] = newUserType;
          queuedData['role'] = newUserType;
        }
        if (newPermissions != null) {
          queuedData['permissions'] = jsonEncode(newPermissions);
        }
        if (active != null) queuedData['active'] = active;
        if (await _enqueuePermissionSync(docId, queuedData)) {
          AppLogger.info(
            'تم حفظ تحديث المستخدم $username في Outbox للمزامنة اللاحقة',
            tag: 'AUTH',
          );
          return true;
        }
      }
      AppLogger.error(
        'Failed to update cloud user $username',
        tag: 'AUTH',
        error: e,
      );
      return false;
    }
  }

  /// حذف مستخدم سحابي من Appwrite
  Future<bool> deleteCloudUser({required String docId}) async {
    try {
      final appwrite = AppwriteService();
      await appwrite.initialize();
      await appwrite.deleteDocument(
        collectionId: 'app_users',
        documentId: docId,
      );
      AppLogger.info('Cloud user deleted (doc: $docId)', tag: 'AUTH');

      return true;
    } catch (e) {
      AppLogger.warning('Failed to delete cloud user', tag: 'AUTH', error: e);
      return false;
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
    return prefs.getInt(_kCredVersion);
  }

  /// التحقق من صلاحية الجلسة — يقارن credentials_version المحلي مع السحابة
  /// يعيد true إذا الجلسة صالحة، false إذا تم تغيير البيانات من جهاز آخر
  Future<bool> checkSessionValidity() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final storedVersion = prefs.getInt(_kCredVersion);

      final currentUser = await loadCurrentUser();
      if (currentUser == null) return true;

      final username = currentUser['username']?.toString() ?? '';
      if (username.isEmpty) return true;
      if (_fixedAccounts.containsKey(username)) return true; // hardcoded

      final appwrite = AppwriteService();
      await appwrite.initialize();
      // نستخدم طلباً واحداً يعيد الحسابات النشطة وغير النشطة معاً؛ لأن
      // loadCloudAccounts() يستبعد active=false ولا يمكنه التمييز بين حساب
      // معطّل وحساب محذوف أو فشل شبكة.
      final docs = await appwrite.listDocuments(
        collectionId: 'app_users',
        useCache: false,
      );
      Map<String, dynamic>? cloudData;
      for (final doc in docs) {
        if ((doc.data['username']?.toString() ?? '') == username) {
          cloudData = doc.data;
          break;
        }
      }

      if (cloudData == null) {
        // حساب محلي مخصص بلا مستند سحابي: جلسة صالحة، ولا تُطرد
        // لمجرد غيابها عن السحابة. تُجدَّد صلاحياتها من المحلي.
        final custom = await _getCustomAccount(username);
        if (custom != null) {
          final refreshed = Map<String, dynamic>.of(currentUser);
          refreshed['permissions'] = await getPermissions(username);
          refreshed['user_type'] =
              custom['user_type']?.toString() ?? refreshed['user_type'];
          await saveCurrentUser(refreshed);
          return true;
        }
      }
      // غياب المستند لحساب سحابي يعني أنه حُذف. بما أن هذا الفحص داخل
      // try، فإن فشل الشبكة يبقى في catch ويُبقي الجلسة مؤقتاً.
      if (cloudData == null || cloudData['active'] == false) {
        AppLogger.warning(
          'Session invalid for $username: account deleted or inactive',
          tag: 'AUTH',
        );
        return false;
      }

      final cloudVersion =
          (cloudData['credentials_version'] as num?)?.toInt() ?? 0;
      if (storedVersion == null) {
        // جلسة قديمة من إصدار لا يحفظ النسخة: نثبت النسخة الحالية بعد
        // التحقق من أن الحساب موجود ونشط، بدلاً من تجاوز الإلغاء تماماً.
        await saveCredentialsVersion(cloudVersion);
        return true;
      }
      if (cloudVersion != storedVersion) {
        AppLogger.warning(
          'Session invalid for $username: local=$storedVersion, cloud=$cloudVersion',
          tag: 'AUTH',
        );
        return false;
      }
      // تجديد لقطة الصلاحيات/الدور/الاسم من السحابة: تعديل مصفوفة من
      // جهاز آخر (Kotlin) قد لا يزيد credentials_version، فلا تبقى
      // الجلسة تعمل بصلاحيات لحظة الدخول إلى الأبد.
      try {
        final refreshed = Map<String, dynamic>.of(currentUser);
        final permsJson = cloudData['permissions']?.toString();
        if (permsJson != null && permsJson.isNotEmpty) {
          final parsed = await JsonIsolate.decode(permsJson);
          if (parsed is List) {
            refreshed['permissions'] = parsed.map((e) => e.toString()).toList();
          }
        }
        final cloudType =
            cloudData['user_type']?.toString() ?? cloudData['role']?.toString();
        if (cloudType != null && cloudType.isNotEmpty) {
          refreshed['user_type'] = cloudType;
        }
        final cloudName = cloudData['full_name']?.toString();
        if (cloudName != null && cloudName.isNotEmpty) {
          refreshed['full_name'] = cloudName;
        }
        await saveCurrentUser(refreshed);
      } catch (e, st) {
        AppLogger.warning(
          'تعذر تجديد لقطة صلاحيات الجلسة لـ $username',
          tag: 'AUTH',
          error: e,
          stackTrace: st,
        );
      }
      return true;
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

  /// حفظ لقطة الجلسة مع طابعي إصدار/آخر تحقق. لا انتهاء مطلقاً
  /// بقرار المالك (الجلسة محفوظة عبر الفتحات وتُقطع فقط عند تعطيل
  /// الحساب أو تغيير الاعتمادات) — الطابعان للتدقيق وتجديد الصلاحيات.
  Future<void> saveCurrentUser(Map<String, dynamic> userJson) async {
    final prefs = await SharedPreferences.getInstance();
    final nowSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final stamped = Map<String, dynamic>.of(userJson);
    stamped['session_issued_at'] ??= nowSec;
    stamped['session_last_verified_at'] = nowSec;
    await prefs.setString(_kCurrentUser, jsonEncode(stamped));
  }

  Future<Map<String, dynamic>?> loadCurrentUser() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_kCurrentUser);
    if (raw == null || raw.isEmpty) return null;
    try {
      final json = await JsonIsolate.decodeAsMap(raw);
      return json;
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
    return prefs.getBool(_kRememberMe) ?? true;
  }

  Future<void> setAuthType(AuthType type) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kAuthType, type.name);
  }

  Future<AuthType> getAuthType() async {
    final prefs = await SharedPreferences.getInstance();
    final typeStr = prefs.getString(_kAuthType);
    if (typeStr == null) return AuthType.local;
    return AuthType.values.firstWhere(
      (e) => e.name == typeStr,
      orElse: () => AuthType.local,
    );
  }

  Future<List<String>> getPermissions(String username) async {
    if (_lowRamPerfTestEnabled && username == _lowRamPerfTestUsername) {
      return _lowRamPerfTestPermissions;
    }
    if (username == 'admin') return ['all'];

    // 1️⃣ محاولة سحب الصلاحيات من السحابة
    try {
      final cloudAccounts = await loadCloudAccounts();
      final cloudAccount = cloudAccounts[username];
      if (cloudAccount != null) {
        final permsJson = cloudAccount['permissions_json'] as String? ?? '[]';
        final parsed = await JsonIsolate.decode(permsJson);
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
    final raw = prefs.getString(_kPermissionsMap);
    if (raw == null) return _fixedPermissions[username] ?? <String>[];
    try {
      final map = await JsonIsolate.decodeAsMap(raw);
      final v = map[username];
      if (v is List) {
        return v.map((e) => e.toString()).toList();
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
    final raw = prefs.getString(_kPermissionsMap);
    Map<String, dynamic> map = {};
    if (raw != null) {
      try {
        final decoded = await JsonIsolate.decodeAsMap(raw);
        map = decoded.map((k, v) => MapEntry(k.toString(), v));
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
    final nextPermissions = username == 'admin' ? <String>['all'] : permissions;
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

  /// تحديث صلاحيات مستخدم سحابي في Appwrite.
  ///
  /// عند فشل الشبكة لا نلغي التغيير المحلي؛ نسجل payload في Outbox ليُرفع
  /// لاحقاً. أما أخطاء المصادقة أو مخطط Appwrite فلا تُحجز تلقائياً، حتى لا
  /// يبقى Outbox يعيد المحاولة بلا نهاية بسبب خطأ غير مؤقت.
  Future<bool> _updateCloudPermissions(
    String username,
    List<String> permissions,
  ) async {
    // معرف app_users حتمي، لذلك يمكن إنشاء Outbox حتى لو تعذر الوصول
    // إلى Appwrite قبل قراءة المستند الحالي.
    String docId = _cloudDocumentId(username);
    Map<String, dynamic>? pendingPayload;
    try {
      final appwrite = AppwriteService();
      await appwrite.initialize();
      final docs = await appwrite.listDocuments(
        collectionId: 'app_users',
        useCache: false,
      );
      Map<String, dynamic>? cloudData;
      for (final doc in docs) {
        if ((doc.data['username']?.toString() ?? '') == username) {
          cloudData = doc.data;
          docId = doc.$id;
          break;
        }
      }
      // لا يوجد مستند سحابي: الحساب محلي، لذلك يكفي الحفظ المحلي.
      if (cloudData == null) return true;
      if (docId.isEmpty) return false;

      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      final credentialsVersion =
          (cloudData['credentials_version'] as num?)?.toInt() ?? 0;
      final version = (cloudData['version'] as num?)?.toInt() ?? 0;
      pendingPayload = <String, dynamic>{
        'username': username,
        'permissions': jsonEncode(permissions),
        'credentials_version': credentialsVersion + 1,
        'updatedAt': now,
        'lastModified': now,
        'lastModifiedEpoch': now,
        'syncTimestamp': now,
        'version': version + 1,
      };
      await appwrite.updateDocument(
        collectionId: 'app_users',
        documentId: docId,
        data: pendingPayload,
      );
      AppLogger.debug(
        'Permissions updated for $username in cloud',
        tag: 'AUTH',
      );

      return true;
    } catch (e) {
      if (_isRetryablePermissionSyncError(e)) {
        pendingPayload ??= <String, dynamic>{
          'username': username,
          'permissions': jsonEncode(permissions),
          'updatedAt': DateTime.now().millisecondsSinceEpoch ~/ 1000,
          'lastModified': DateTime.now().millisecondsSinceEpoch ~/ 1000,
          'lastModifiedEpoch': DateTime.now().millisecondsSinceEpoch ~/ 1000,
          'syncTimestamp': DateTime.now().millisecondsSinceEpoch ~/ 1000,
          'version': 0,
        };
      }
      if (_isRetryablePermissionSyncError(e) &&
          pendingPayload != null &&
          await _enqueuePermissionSync(docId, pendingPayload)) {
        AppLogger.info(
          'تم حفظ صلاحيات $username في Outbox للمزامنة اللاحقة',
          tag: 'AUTH',
        );
        return true;
      }
      AppLogger.warning(
        'Failed to update cloud permissions for $username',
        tag: 'AUTH',
        error: e,
      );
      return false;
    }
  }

  bool _isRetryablePermissionSyncError(Object error) {
    if (error is TimeoutException) return true;
    if (error is AppwriteException) {
      final code = error.code;
      return code == null || code == 408 || code == 429 || code >= 500;
    }
    final message = error.toString();
    return message.contains('SocketException') ||
        message.contains('HandshakeException') ||
        message.contains('Connection refused') ||
        message.contains('Network is unreachable') ||
        message.contains('TimeoutException') ||
        message.contains('timed out');
  }

  Future<bool> _enqueuePermissionSync(
    String docId,
    Map<String, dynamic> payload,
  ) async {
    final manager = AppwriteSyncManager.instance;
    if (manager == null) return false;
    try {
      await manager.outboxDao.merge(
        entity: 'app_users',
        op: 'update',
        localUuid: docId,
        payload: payload,
        clientTs: DateTime.now().millisecondsSinceEpoch ~/ 1000,
        source: 'local',
      );
      return true;
    } catch (e, st) {
      AppLogger.warning(
        'تعذر إضافة تحديث صلاحيات المستخدم إلى Outbox',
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
    final raw = prefs.getString(_kPermissionsMap);
    if (raw != null) {
      try {
        final decoded = await JsonIsolate.decodeAsMap(raw);
        for (final k in decoded.keys) {
          names.add(k.toString());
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
      return prefs.getString('appwrite_device_id') ??
          prefs.getString('appwrite_realtime_device_id');
    } catch (_) {
      return null;
    }
  }
}
