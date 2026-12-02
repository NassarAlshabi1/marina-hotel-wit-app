import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

/// Resolves one stable actor ID for sync metadata and vector-clock counters.
///
/// The Appwrite device document ID is preferred once registered. The local
/// device UUID is the offline fallback and is shared by writers until cloud
/// registration succeeds. Legacy delta/realtime IDs are intentionally excluded
/// because they can differ from the ID used by the main sync writer.
class AppwriteDeviceIdentity {
  AppwriteDeviceIdentity._();

  static String? normalize(String? value) {
    final normalized = value?.trim();
    if (normalized == null || normalized.isEmpty) return null;

    try {
      final decoded = jsonDecode(normalized);
      if (decoded is Map || decoded is List) return null;
    } on FormatException {
      // Ordinary identifiers are not JSON; keep them unchanged apart from trim.
    }

    return normalized;
  }

  static String? fromIds({
    required String? appwriteDeviceId,
    required String? localDeviceId,
  }) {
    return normalize(appwriteDeviceId) ?? normalize(localDeviceId);
  }

  static Future<String?> resolve() async {
    final prefs = await SharedPreferences.getInstance();
    return fromIds(
      appwriteDeviceId: prefs.getString('appwrite_device_id'),
      localDeviceId: prefs.getString('appwrite_device_local_uuid'),
    );
  }
}
