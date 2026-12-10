import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import '../utils/env.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../utils/app_logger.dart';
import '../utils/json_isolate.dart';
import 'cloudflare_config.dart';
import 'permission_catalog.dart';
import 'cloudflare_sync_manager.dart';
import 'daos/outbox_dao.dart';
import 'password_hasher.dart';
import 'resilient_http_client.dart';

enum AuthType { local }

typedef CloudAccountsLoader =
    Future<Map<String, Map<String, dynamic>>> Function({bool includeInactive});

typedef AppUsersPuller = Future<List<Map<String, dynamic>>> Function();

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
    AppUsersPuller? appUsersPuller,
  }) : _accountCache =
           accountCache ??
           _FlutterSecureAuthAccountCache(
             secureStorage ?? _defaultSecureStorage,
           ),
       _cloudAccountsLoader = cloudAccountsLoader {
    _appUsersPuller = appUsersPuller ?? _pullAppUsersFromWorker;
  }

  final AuthAccountCache _accountCache;
  final CloudAccountsLoader? _cloudAccountsLoader;
  late final AppUsersPuller _appUsersPuller;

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

  /// حمولة كيان app_users بصيغة أعمدة D1 (snake_case).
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
      'created_at': now,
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

  Future<List<Map<String, dynamic>>> _pullAppUsersFromWorker() async {
    final manager = CloudflareSyncManager.instance;
    try {
      await manager.initialize();
    } catch (_) {
      // Existing token/cache remains usable offline.
    }
    final token = manager.token ?? Env.cloudflareAuthToken;
    final headers = <String, String>{
      if (token != null && token.isNotEmpty) 'Authorization': 'Bearer $token',
    };
    final rows = <Map<String, dynamic>>[];
    final client = createResilientHttpClient(
      timeout: const Duration(seconds: 15),
    );
    try {
      var cursor = 0;
      for (var page = 0; page < 100; page++) {
        final response = await client
            .get(
              Uri.parse(
                '${CloudflareConfig.workerUrl}/api/sync/pull'
                '?entity=app_users&cursor=$cursor&limit=500',
              ),
              headers: headers,
            )
            .timeout(const Duration(seconds: 15));
        if (response.statusCode != 200) {
          throw Exception('app_users pull HTTP ${response.statusCode}');
        }
        final body = jsonDecode(response.body) as Map<String, dynamic>;
        final errors = body['errors'];
        if (errors is List && errors.isNotEmpty) {
          throw StateError('app_users pull failed: ${jsonEncode(errors)}');
        }
        final changes = body['changes'];
        if (changes is! List) {
          throw const FormatException('app_users pull response has no changes');
        }
        for (final raw in changes) {
          if (raw is! Map) {
            throw const FormatException(
              'app_users pull returned an invalid row',
            );
          }
          rows.add(raw.map((key, value) => MapEntry(key.toString(), value)));
        }
        final nextCursor =
            int.tryParse(body['cursor']?.toString() ?? '') ?? cursor;
        final hasMore = body['has_more'] == true;
        if (!hasMore) return rows;
        if (nextCursor <= cursor) {
          throw const StateError('app_users pull cursor did not advance');
        }
        cursor = nextCursor;
      }
      throw const StateError('app_users pull exceeded safety page cap');
    } finally {
      client.close();
    }
  }

  Map<String, dynamic> _cloudAccountFromRow(Map<String, dynamic> row) {
    final username = (row['username'] ?? '').toString().trim();
    final docId = (row['local_uuid'] ?? row['localUuid'] ?? row['\$id'] ?? '')
        .toString();
    final activeRaw = row['active'] ?? row['isActive'] ?? 1;
    final active = switch (activeRaw) {
      bool value => value,
      num value => value != 0,
      String value => !const {
        '0',
        'false',
        'inactive',
        'disabled',
      }.contains(value.trim().toLowerCase()),
      _ => true,
    };
    final lockedRaw = row['is_locked'] ?? row['isLocked'] ?? false;
    final locked = switch (lockedRaw) {
      bool value => value,
      num value => value != 0,
      String value => const {
        '1',
        'true',
        'locked',
      }.contains(value.trim().toLowerCase()),
      _ => false,
    };
    return <String, dynamic>{
      'password': (row['password'] ?? '').toString(),
      'full_name': (row['full_name'] ?? row['fullName'] ?? username).toString(),
      'user_type':
          (row['user_type'] ?? row['userType'] ?? row['role'] ?? 'employee')
              .toString(),
      'id': (row['id'] as num?)?.toInt() ?? docId.hashCode,
      'cloud_user_id': docId,
      'doc_id': docId,
      'is_cloud': true,
      'permissions_json': (row['permissions'] ?? '[]').toString(),
      'active': active,
      'is_locked': locked,
      'credentials_version': (row['credentials_version'] as num?)?.toInt() ?? 1,
      'role': (row['role'] ?? row['user_type'] ?? 'employee').toString(),
      'version': (row['version'] as num?)?.toInt() ?? 1,
      'lastModified': row['last_modified'] ?? row['lastModified'],
    };
  }

  Future<bool> _enqueueAppUsersOp({
    required String op,
    required String docId,
    required Map<String, dynamic> payload,
  }) async {
    try {
      final manager = CloudflareSyncManager.instance;
      await manager.outboxDao.merge(
        entity: 'app_users',
        op: op,
        localUuid: docId,
        payload: payload,
        clientTs: DateTime.now().millisecondsSinceEpoch ~/ 1000,
        source: 'local',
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

  static const _kCurrentUser = 'current_user';
  static const _kPermissionsMap = 'user_permissions';
  static const _kCustomAccounts = 'custom_accounts';
  static const _kCachedCloudAccounts = 'cached_cloud_accounts_v1';
  static const _kRememberMe = 'remember_me';
  static const _kAuthType = 'auth_type';
  static const _kDeletedCloudUsers = 'deleted_cloud_users_v1';
  static const _kInactiveCloudUsers = 'inactive_cloud_users_v1';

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

  /// يتحقق من صلاحية عملية محددة مع إبقاء مفاتيح الوحدة القديمة متوافقة.
  /// view/create متاحان لمن يملك دخول الوحدة؛ update/delete متاحان للأدوار
  /// الإدارية أو عند منح المفتاح الدقيق `module.action` صراحةً.
  static bool canPerform({
    required String? userType,
    required List<String> permissions,
    required String module,
    required String action,
  }) {
    if (userType == 'admin' || permissions.contains('all')) return true;
    final canEnter =
        permissions.contains(module) ||
        permissionKeysForModule(module).any(permissions.contains);
    if (!canEnter) return false;
    if (action == 'view' || action == 'create') return true;
    return isManagerialRole(userType) ||
        permissions.contains('$module.$action');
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

  /// هل كل عمليات القسم ممنوحة؟ قراءة فقط لمحرر الصلاحيات.
  static bool moduleFullyGranted(List<String> permissions, String module) =>
      permissions.contains(module) ||
      permissionKeysForModule(module).every(permissions.contains);

  /// منح/سحب قسم كامل مع تطبيع المفاتيح القديمة والجديدة.
  static List<String> withModuleGranted(
    List<String> permissions,
    String module,
    bool granted,
  ) {
    final next = List<String>.from(permissions)
      ..removeWhere((k) => k == module || k.startsWith('$module.'));
    if (granted) next.add(module);
    return next;
  }

  /// تبديل عملية واحدة مع حفظ دلالة مفاتيح القسم الكامل.
  static List<String> withOperationToggled(
    List<String> permissions,
    String module,
    String action,
    bool granted,
  ) {
    final key = '$module.$action';
    final next = List<String>.from(permissions);
    if (granted) {
      if (next.contains(module) || next.contains(key)) return next;
      next.add(key);
      final ops = permissionKeysForModule(module);
      if (ops.every(next.contains)) {
        next
          ..removeWhere((k) => k.startsWith('$module.'))
          ..add(module);
      }
      return next;
    }
    if (next.contains(module)) {
      next.removeWhere((k) => k == module);
      for (final op in permissionKeysForModule(module)) {
        if (op != key && !next.contains(op)) next.add(op);
      }
      return next;
    }
    next.remove(key);
    return next;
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

  Future<Set<String>> _loadUserTombstoneSet(String key) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return (prefs.getStringList(key) ?? const <String>[]).toSet();
    } catch (_) {
      return <String>{};
    }
  }

  Future<void> _saveUserTombstoneSet(String key, Set<String> values) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setStringList(key, values.toList());
    } catch (e, st) {
      AppLogger.warning(
        'تعذر حفظ حالة حسابات app_users المحلية',
        tag: 'AUTH',
        error: e,
        stackTrace: st,
      );
    }
  }

  /// يطبّق الحالة المحلية الأحدث على حساب سحابي قبل حفظه أو استخدامه.
  /// تبقى الحذوفات/المعطّلة محلياً محجوبة حتى يصل تحديث صريح يعيد تفعيلها.
  Map<String, dynamic> _withLocalAccountState(
    String username,
    Map<String, dynamic> account,
    Set<String> deleted,
    Set<String> inactive,
  ) {
    final result = Map<String, dynamic>.from(account);
    result['is_cloud'] = true;
    if (deleted.contains(username)) {
      result['active'] = false;
      result['is_locked'] = true;
      result['deleted_pending'] = true;
    } else if (inactive.contains(username)) {
      result['active'] = false;
    }
    return result;
  }

  /// يوحّد ترشيح الحسابات وإضافة placeholders للحسابات المحجوبة محلياً.
  Map<String, Map<String, dynamic>> _finalizeCloudAccounts(
    Map<String, Map<String, dynamic>> accounts, {
    required Set<String> deleted,
    required Set<String> inactive,
    required bool includeInactive,
  }) {
    final result = <String, Map<String, dynamic>>{};
    for (final entry in accounts.entries) {
      final username = entry.key.trim();
      if (username.isEmpty) continue;
      final account = _withLocalAccountState(
        username,
        entry.value,
        deleted,
        inactive,
      );
      if (!includeInactive &&
          (account['active'] == false || account['is_locked'] == true)) {
        continue;
      }
      result[username] = account;
    }
    if (includeInactive) {
      for (final username in {...deleted, ...inactive}) {
        result.putIfAbsent(
          username,
          () => <String, dynamic>{
            'password': '',
            'full_name': username,
            'user_type': 'employee',
            'id': username.hashCode,
            'cloud_user_id': _cloudDocumentId(username),
            'doc_id': _cloudDocumentId(username),
            'is_cloud': true,
            'permissions_json': '[]',
            'active': false,
            'is_locked': deleted.contains(username),
            'deleted_pending': deleted.contains(username),
            'credentials_version': 0,
            'version': 0,
          },
        );
      }
    }
    return result;
  }

  /// سحب المستخدمين من كيان app_users على Cloudflare D1.
  /// يعيد Map<username, account_data> أو النسخة الآمنة عند تعذر الشبكة.
  Future<Map<String, Map<String, dynamic>>> loadCloudAccounts({
    bool includeInactive = false,
  }) async {
    try {
      final deleted = await _loadUserTombstoneSet(_kDeletedCloudUsers);
      final inactive = await _loadUserTombstoneSet(_kInactiveCloudUsers);
      final loaded = <String, Map<String, dynamic>>{};
      final injectedLoader = _cloudAccountsLoader;
      if (injectedLoader != null) {
        final accounts = await injectedLoader(includeInactive: includeInactive);
        for (final entry in accounts.entries) {
          loaded[entry.key.trim()] = Map<String, dynamic>.from(entry.value);
        }
      } else {
        final rows = await _appUsersPuller();
        final remoteDeleted = <String>{};
        for (final row in rows) {
          final username = (row['username'] ?? '').toString().trim();
          if (username.isEmpty) continue;
          if (row['deleted_at'] != null || row['deletedAt'] != null) {
            loaded.remove(username);
            remoteDeleted.add(username);
            continue;
          }
          loaded[username] = _cloudAccountFromRow(row);
        }
        // تذكّر حذف الجهاز الآخر أيضاً: يمنع تسجيل الدخول من الكاش القديم
        // ويمنع backfill الحسابات المحلية من إعادة إنشاء المستخدم محلياً.
        if (remoteDeleted.any((username) => !deleted.contains(username))) {
          deleted.addAll(remoteDeleted);
          await _saveUserTombstoneSet(_kDeletedCloudUsers, deleted);
        }
      }
      final cloudAccounts = _finalizeCloudAccounts(
        loaded,
        deleted: deleted,
        inactive: inactive,
        includeInactive: includeInactive,
      );
      if (cloudAccounts.isNotEmpty) {
        AppLogger.debug(
          'Cloud users loaded from D1: ${cloudAccounts.keys.join(', ')}',
          tag: 'AUTH',
        );
      }
      // السحب الناجح — حتى لو كانت قائمته فارغة — هو المرجع الحالي.
      // الكاش ليس مصدراً للدمج هنا، وإلا أعاد حساب محذوف أو قديم إلى القائمة.
      await _saveCachedCloudAccounts(cloudAccounts);
      return cloudAccounts;
    } catch (e) {
      AppLogger.warning(
        'Failed to load cloud users (trying secure offline cache)',
        tag: 'AUTH',
        error: e,
      );
      final cached = await _loadCachedCloudAccounts();
      final deleted = await _loadUserTombstoneSet(_kDeletedCloudUsers);
      final inactive = await _loadUserTombstoneSet(_kInactiveCloudUsers);
      return _finalizeCloudAccounts(
        cached,
        deleted: deleted,
        inactive: inactive,
        includeInactive: includeInactive,
      );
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

    // 1️⃣ البحث في الحسابات المحلية (hardcoded + custom)
    Map<String, dynamic>? account = _fixedAccounts[normalized];

    // 2️⃣ الحساب المخصص قد يكون رُفّع إلى D1. في هذه الحالة تكون نسخة
    // السحابة هي المرجع (بما فيها active/is_locked)، وإلا سيسمح دخول من
    // الجهاز المنشئ بتجاوز تعطيل أو حذف تم من جهاز آخر.
    if (account == null) {
      final cloudAccounts = await loadCloudAccounts(includeInactive: true);
      account =
          cloudAccounts[normalized] ?? await _getCustomAccount(normalized);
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

  /// إنشاء/تحديث مستخدم سحابي عبر Outbox إلى D1.
  Future<void> _pushUserToCloud({
    required String username,
    required String password,
    required String fullName,
    required String userType,
    required List<String> permissions,
  }) async {
    try {
      final docId = _cloudDocumentId(username);
      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      final payload = AuthLocalStore.appUsersSyncPayload(
        localUuid: docId,
        username: username,
        password: PasswordHasher.hash(password),
        fullName: fullName,
        userType: userType,
        permissionsJson: jsonEncode(permissions),
        active: true,
        lastLogin: 0,
        credentialsVersion: 1,
        role: userType,
        now: now,
        deviceId: await _getDeviceId(),
      );
      final queued = await _enqueueAppUsersOp(
        op: 'create',
        docId: docId,
        payload: payload,
      );
      if (queued) {
        AppLogger.debug('User $username queued to D1', tag: 'AUTH');
      }
    } catch (e) {
      AppLogger.warning(
        'Failed to queue user $username to D1',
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
      // 1️⃣ تحديث النسخة المحلية إن كان حساباً مخصصاً (بما فيها الحسابات
      // المرفوعة إلى D1): مزامنة Outbox وحدها لا تعدّل SharedPreferences.
      final localAccounts = await _loadCustomAccounts();
      final localRaw = localAccounts[username];
      if (localRaw is Map) {
        final local = Map<String, dynamic>.from(localRaw);
        local['password'] = hashedPassword;
        localAccounts[username] = local;
        await _saveCustomAccounts(localAccounts);
        AppLogger.debug('Local password migrated for $username', tag: 'AUTH');
      }

      // 3️⃣ تحديث السحابة (إذا كان حساباً سحابياً) عبر Outbox.
      if (account['is_cloud'] == true) {
        final docId = account['doc_id'] as String?;
        if (docId != null && docId.isNotEmpty) {
          final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
          final payload = AuthLocalStore.appUsersSyncPayload(
            localUuid: docId,
            username: username,
            password: hashedPassword,
            now: now,
            version: ((account['version'] as num?)?.toInt() ?? 0) + 1,
            deviceId: await _getDeviceId(),
          );
          await _enqueueAppUsersOp(
            op: 'update',
            docId: docId,
            payload: payload,
          );
          AppLogger.debug(
            'Cloud password migration queued for $username',
            tag: 'AUTH',
          );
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

    // كل حساب مخصص مؤهل للـ backfill، لذلك نرسل tombstone دائماً حتى لو
    // تعذّر سحب السحابي الآن. إذا فشل إدراج Outbox نُبقي النسخة المحلية
    // بدلاً من إظهار حذف لم يُسجَّل بعد.
    final cloudAccounts = await loadCloudAccounts(includeInactive: true);
    final knownDocId = (cloudAccounts[username]?['doc_id'] ?? '').toString();
    return deleteCloudUser(
      docId: knownDocId.isEmpty ? _cloudDocumentId(username) : knownDocId,
      username: username,
    );
  }

  /// تحديث بيانات مستخدم سحابي عبر Outbox.
  /// يُرفع credentials_version فقط عند تغيير كلمة المرور.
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
      final accounts = await loadCloudAccounts(includeInactive: true);
      final current = accounts[username];
      final currentVersion =
          (current?['credentials_version'] as num?)?.toInt() ?? 0;
      final currentRowVersion = (current?['version'] as num?)?.toInt() ?? 0;
      final hasPasswordChange = newPassword != null && newPassword.isNotEmpty;
      final payload = AuthLocalStore.appUsersSyncPayload(
        localUuid: docId,
        username: username,
        password: hasPasswordChange ? PasswordHasher.hash(newPassword) : null,
        fullName: newFullName,
        userType: newUserType,
        permissionsJson: newPermissions == null
            ? null
            : jsonEncode(newPermissions),
        active: active,
        credentialsVersion: hasPasswordChange ? currentVersion + 1 : null,
        role: newUserType,
        now: DateTime.now().millisecondsSinceEpoch ~/ 1000,
        version: currentRowVersion + 1,
        deviceId: await _getDeviceId(),
      );
      final queued = await _enqueueAppUsersOp(
        op: 'update',
        docId: docId,
        payload: payload,
      );
      if (!queued) return false;

      // Keep the creator device's local login copy consistent with D1.
      try {
        final customAccounts = await _loadCustomAccounts();
        final raw = customAccounts[username];
        if (raw is Map) {
          final custom = Map<String, dynamic>.from(raw);
          if (hasPasswordChange) {
            custom['password'] = PasswordHasher.hash(newPassword);
          }
          if (newFullName != null) custom['full_name'] = newFullName;
          if (newUserType != null) custom['user_type'] = newUserType;
          customAccounts[username] = custom;
          await _saveCustomAccounts(customAccounts);
        }
      } catch (e, st) {
        AppLogger.warning(
          'تعذر تحديث نسخة الحساب المخصص المحلي للمستخدم $username',
          tag: 'AUTH',
          error: e,
          stackTrace: st,
        );
      }
      if (active != null) {
        final inactive = await _loadUserTombstoneSet(_kInactiveCloudUsers);
        if (active) {
          inactive.remove(username);
        } else {
          inactive.add(username);
        }
        await _saveUserTombstoneSet(_kInactiveCloudUsers, inactive);
      }
      if (newPermissions != null) {
        final prefs = await SharedPreferences.getInstance();
        final raw = prefs.getString(_kPermissionsMap);
        final map = raw == null
            ? <String, dynamic>{}
            : await JsonIsolate.decodeAsMap(raw);
        map[username] = newPermissions;
        await prefs.setString(_kPermissionsMap, jsonEncode(map));
      }
      AppLogger.info('Cloud user $username queued to D1', tag: 'AUTH');
      return true;
    } catch (e) {
      AppLogger.error(
        'Failed to queue cloud user $username',
        tag: 'AUTH',
        error: e,
      );
      return false;
    }
  }

  /// حذف مستخدم سحابي عبر tombstone في Outbox.
  Future<bool> deleteCloudUser({
    required String docId,
    String? username,
  }) async {
    try {
      final payload = AuthLocalStore.appUsersSyncPayload(
        localUuid: docId,
        now: DateTime.now().millisecondsSinceEpoch ~/ 1000,
        deviceId: await _getDeviceId(),
        tombstone: true,
      );
      final queued = await _enqueueAppUsersOp(
        op: 'delete',
        docId: docId,
        payload: payload,
      );
      if (queued) {
        if (username != null && username.trim().isNotEmpty) {
          final normalized = username.trim();
          final deleted = await _loadUserTombstoneSet(_kDeletedCloudUsers);
          deleted.add(normalized);
          await _saveUserTombstoneSet(_kDeletedCloudUsers, deleted);
          final custom = await _loadCustomAccounts();
          if (custom.remove(normalized) != null) {
            await _saveCustomAccounts(custom);
          }
          final prefs = await SharedPreferences.getInstance();
          final raw = prefs.getString(_kPermissionsMap);
          if (raw != null) {
            try {
              final permissions = await JsonIsolate.decodeAsMap(raw);
              permissions.remove(normalized);
              await prefs.setString(_kPermissionsMap, jsonEncode(permissions));
            } catch (_) {}
          }
        }
        AppLogger.info('Cloud user delete queued (doc: $docId)', tag: 'AUTH');
      }
      return queued;
    } catch (e) {
      AppLogger.warning(
        'Failed to queue cloud user delete',
        tag: 'AUTH',
        error: e,
      );
      return false;
    }
  }

  /// ردّم الحسابات المحلية المخصصة إلى D1 عبر Outbox.
  Future<int> backfillLocalAccountsToCloud() async {
    try {
      final accounts = await _loadCustomAccounts();
      if (accounts.isEmpty) return 0;
      // Avoid a network round-trip on every login; duplicate creates are
      // coalesced by the outbox identity contract.
      final cloudAccounts = await _loadCachedCloudAccounts();
      final deleted = await _loadUserTombstoneSet(_kDeletedCloudUsers);
      final inactive = await _loadUserTombstoneSet(_kInactiveCloudUsers);
      final deviceId = await _getDeviceId();
      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      var backfilled = 0;
      for (final entry in accounts.entries) {
        final username = entry.key.trim();
        if (username.isEmpty ||
            _fixedAccounts.containsKey(username) ||
            deleted.contains(username) ||
            inactive.contains(username) ||
            cloudAccounts.containsKey(username)) {
          continue;
        }
        final data = entry.value;
        if (data is! Map) continue;
        try {
          final docId = _cloudDocumentId(username);
          final userType = (data['user_type'] ?? 'employee').toString();
          final payload = AuthLocalStore.appUsersSyncPayload(
            localUuid: docId,
            username: username,
            password: (data['password'] ?? '').toString(),
            fullName: (data['full_name'] ?? username).toString(),
            userType: userType,
            permissionsJson: jsonEncode(await getPermissions(username)),
            active: true,
            lastLogin: 0,
            credentialsVersion: 1,
            role: userType,
            now: now,
            deviceId: deviceId,
          );
          if (await _enqueueAppUsersOp(
            op: 'create',
            docId: docId,
            payload: payload,
          )) {
            backfilled++;
          }
        } catch (e, st) {
          AppLogger.warning(
            'تعذر ردّم الحساب المحلي "$username"',
            tag: 'AUTH',
            error: e,
            stackTrace: st,
          );
        }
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
      if (username.isEmpty || _fixedAccounts.containsKey(username)) return true;

      final accounts = await loadCloudAccounts(includeInactive: true);
      final cloudAccount = accounts[username];
      if (cloudAccount == null || cloudAccount['active'] == false) {
        AppLogger.warning(
          'Session invalid for $username: account deleted or inactive',
          tag: 'AUTH',
        );
        return false;
      }
      final cloudVersion =
          (cloudAccount['credentials_version'] as num?)?.toInt() ?? 0;
      if (storedVersion == null) {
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

  Future<void> saveCurrentUser(Map<String, dynamic> userJson) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kCurrentUser, jsonEncode(userJson));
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

  /// تحديث صلاحيات مستخدم سحابي عبر Outbox.
  Future<bool> _updateCloudPermissions(
    String username,
    List<String> permissions,
  ) async {
    try {
      final accounts = await loadCloudAccounts(includeInactive: true);
      final account = accounts[username];
      if (account == null) return true;
      final docId = (account['doc_id'] ?? '').toString();
      if (docId.isEmpty) return false;
      final payload = AuthLocalStore.appUsersSyncPayload(
        localUuid: docId,
        username: username,
        permissionsJson: jsonEncode(permissions),
        now: DateTime.now().millisecondsSinceEpoch ~/ 1000,
        version: ((account['version'] as num?)?.toInt() ?? 0) + 1,
        deviceId: await _getDeviceId(),
      );
      final queued = await _enqueueAppUsersOp(
        op: 'update',
        docId: docId,
        payload: payload,
      );
      if (queued) {
        AppLogger.debug('Permissions queued for $username', tag: 'AUTH');
      }
      return queued;
    } catch (e) {
      AppLogger.warning(
        'Failed to queue cloud permissions for $username',
        tag: 'AUTH',
        error: e,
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
      return CloudflareSyncManager.currentDeviceIdStatic ??
          CloudflareSyncManager.instance.currentDeviceId ??
          prefs.getString('cf_device_id') ??
          prefs.getString('appwrite_device_id') ??
          prefs.getString('appwrite_realtime_device_id');
    } catch (_) {
      return null;
    }
  }
}
