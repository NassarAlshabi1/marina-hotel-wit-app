import 'package:shared_preferences/shared_preferences.dart';

import 'safe_prefs.dart';

Future<T> migrateAutoSyncPreference<T>({
  required SharedPreferences prefs,
  required String newKey,
  required String legacyKey,
  required T defaultValue,
  required Future<void> Function(T value) apply,
}) async {
  if (T != int && T != bool) {
    throw ArgumentError('Unsupported preference type: $T');
  }

  T value;
  if (T == int) {
    final resolved =
        prefs.safeIntOrNull(newKey) ??
        prefs.safeIntOrNull(legacyKey) ??
        defaultValue as int;
    await prefs.setInt(newKey, resolved);
    value = resolved as T;
  } else {
    final resolved =
        prefs.safeBoolOrNull(newKey) ??
        prefs.safeBoolOrNull(legacyKey) ??
        defaultValue as bool;
    await prefs.setBool(newKey, resolved);
    value = resolved as T;
  }

  await apply(value);
  return value;
}
