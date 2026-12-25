import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../utils/debug_log.dart';
import '../utils/safe_prefs.dart';
import 'cloudflare_app_config.dart';

class CloudflareConfigManager {
  static const String _endpointKey = 'cloudflare_endpoint';
  static const String _projectIdKey = 'cloudflare_project_id';
  static const String _databaseIdKey = 'cloudflare_database_id';
  static const String _apiKey = 'cloudflare_api_key';

  static String _endpoint = CloudflareAppConfig.endpoint;
  static String _projectId = CloudflareAppConfig.projectId;
  static String _databaseId = CloudflareAppConfig.databaseId;
  // ✅ استخدم مفتاح API الافتراضي المُدمج كقيمة ابتدائية.
  // عند أول تشغيل، _apiKeyValue = CloudflareAppConfig.defaultApiKey.
  // إذا أعاد المستخدم تعيينه لاحقاً، تُحفظ القيمة الجديدة في SharedPreferences
  // وتُحمَّل بدلاً من الافتراضي عند بدء التشغيل التالي.
  static String _apiKeyValue = CloudflareAppConfig.defaultApiKey;

  static String get endpoint => _endpoint;
  static String get projectId => _projectId;
  static String get databaseId => _databaseId;
  static String get apiKey => _apiKeyValue;

  static Future<void> init() async {
    final prefs = await SharedPreferences.getInstance();
    _endpoint = prefs.safeString(_endpointKey) ?? CloudflareAppConfig.endpoint;
    _projectId =
        prefs.safeString(_projectIdKey) ?? CloudflareAppConfig.projectId;
    _databaseId =
        prefs.safeString(_databaseIdKey) ?? CloudflareAppConfig.databaseId;
    // ✅ إذا لم يُخزَّن مفتاح API في prefs، نستخدم المفتاح الافتراضي المُدمج.
    // هذا يضمن أن التطبيق يعمل "out-of-the-box" دون الحاجة لإدخال مفتاح يدوياً.
    _apiKeyValue =
        prefs.safeString(_apiKey) ?? CloudflareAppConfig.defaultApiKey;

    if (kDebugMode) {
      dlog('📱 Appwrite Config Loaded:');
      dlog(() => '   Endpoint: $_endpoint');
      dlog(() => '   Project ID: $_projectId');
      dlog(() => '   Database ID: $_databaseId');
      // لا تسجل المفتاح أو جزءاً منه؛ قد تكون سجلات التصحيح قابلة للتصدير.
    }
  }

  static Future<void> saveConfig({
    required String endpoint,
    required String projectId,
    required String databaseId,
    required String apiKey,
  }) async {
    final prefs = await SharedPreferences.getInstance();

    await prefs.setString(_endpointKey, endpoint);
    await prefs.setString(_projectIdKey, projectId);
    await prefs.setString(_databaseIdKey, databaseId);
    await prefs.setString(_apiKey, apiKey);

    _endpoint = endpoint;
    _projectId = projectId;
    _databaseId = databaseId;
    _apiKeyValue = apiKey;

    if (kDebugMode) {
      dlog('💾 Appwrite Config Saved:');
      dlog(() => '   Endpoint: $_endpoint');
      dlog(() => '   Project ID: $_projectId');
      dlog(() => '   Database ID: $_databaseId');
    }
  }

  static Future<void> resetToDefaults() async {
    final prefs = await SharedPreferences.getInstance();

    await prefs.remove(_endpointKey);
    await prefs.remove(_projectIdKey);
    await prefs.remove(_databaseIdKey);
    await prefs.remove(_apiKey);

    _endpoint = CloudflareAppConfig.endpoint;
    _projectId = CloudflareAppConfig.projectId;
    _databaseId = CloudflareAppConfig.databaseId;
    // ✅ إعادة التعيين تُعيد المفتاح الافتراضي المُدمج، لا قيمة فارغة
    _apiKeyValue = CloudflareAppConfig.defaultApiKey;

    if (kDebugMode) {
      dlog('🔄 Appwrite Config Reset to Defaults');
    }
  }

  static bool get isUsingCustomConfig {
    return _endpoint != CloudflareAppConfig.endpoint ||
        _projectId != CloudflareAppConfig.projectId ||
        _databaseId != CloudflareAppConfig.databaseId ||
        _apiKeyValue != CloudflareAppConfig.defaultApiKey;
  }

  static Map<String, String> get currentConfig => {
    'endpoint': _endpoint,
    'projectId': _projectId,
    'databaseId': _databaseId,
    'apiKey': _apiKeyValue,
  };

  static Map<String, String> get defaultConfig => {
    'endpoint': CloudflareAppConfig.endpoint,
    'projectId': CloudflareAppConfig.projectId,
    'databaseId': CloudflareAppConfig.databaseId,
    'apiKey': CloudflareAppConfig.defaultApiKey,
  };
}
