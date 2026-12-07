part of 'auth_local_store.dart';

/// Responsibility extracted from AuthLocalStore (class-metrics).
/// No `on` constraint because `mixin M on C` with `class C with M` is invalid in Dart;
/// required members are declared abstract here and provided by the class.
mixin AuthLocalStoreCloudActions {
  // ── Dependencies (abstract, provided by AuthLocalStore) ─────────────────
  AuthAccountCache get _accountCache;
  CloudAccountsLoader? get _cloudAccountsLoader;

  // ── Cloud operations ────────────────────────────────────────────────────
  Future<Map<String, dynamic>> _loadCustomAccounts();

  Future<void> _saveCustomAccounts(Map<String, dynamic> accounts);

  Future<Map<String, dynamic>?> _getCustomAccount(String username);

  int _nextUserId(Map<String, dynamic> customAccounts);

  Future<Map<String, Map<String, dynamic>>> loadCloudAccounts({
    bool includeInactive = false,
  });

  Future<void> _saveCachedCloudAccounts(
    Map<String, Map<String, dynamic>> accounts,
  );

  Future<Map<String, Map<String, dynamic>>> _loadCachedCloudAccounts();

  Future<void> addUser({
    required String username,
    required String password,
    required String fullName,
    required String userType,
    required List<String> permissions,
  });

  Future<void> _pushUserToCloud({
    required String username,
    required String password,
    required String fullName,
    required String userType,
    required List<String> permissions,
  });

  Future<void> _migratePasswordToHashed(
    String username,
    Map<String, dynamic> account,
    String hashedPassword,
  );

  Future<bool> updateLocalUser({
    required String username,
    String? newPassword,
    String? newFullName,
    String? newUserType,
    List<String>? newPermissions,
  });

  Future<bool> deleteLocalUser(String username);

  Future<bool> updateCloudUser({
    required String username,
    String? newPassword,
    String? newFullName,
    String? newUserType,
    List<String>? newPermissions,
    bool? active,
    Map<String, dynamic>? pendingData,
  });

  Future<bool> deleteCloudUser({required String docId});

  Future<bool> setPermissions(String username, List<String> permissions);

  Future<bool> _updateCloudPermissions(
    String username,
    List<String> permissions,
  );
}
