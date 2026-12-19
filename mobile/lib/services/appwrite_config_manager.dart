import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'appwrite_config.dart';
import 'device_secrets.dart';
import 'package:marina_hotel_mobile/utils/debug_log.dart';

class AppwriteConfigManager {
  static const String _endpointKey = 'appwrite_endpoint';
  static const String _projectIdKey = 'appwrite_project_id';
  static const String _databaseIdKey = 'appwrite_database_id';
  static const String _apiKey = 'appwrite_api_key';
  static const String _previousDefaultProjectId = '6a4408f300217885fd7b';
  static const String _previousDefaultDatabaseId = '6a4409b50019dd39dde5';

  static String _endpoint = AppwriteConfig.endpoint;
  static String _projectId = AppwriteConfig.projectId;
  static String _databaseId = AppwriteConfig.databaseId;
  // ✅ القيمة الافتراضية لمفتاح API فارغة؛ لا تضمّن مفتاحاً سرياً في التطبيق.
  // عند أول تشغيل، _apiKeyValue = AppwriteConfig.defaultApiKey.
  // إذا أعاد المستخدم تعيينه لاحقاً، تُحفظ القيمة الجديدة في التخزين الآمن
  // وتُحمَّل بدلاً من الافتراضي عند بدء التشغيل التالي.
  static String _apiKeyValue = AppwriteConfig.defaultApiKey;

  static String get endpoint => _endpoint;
  static String get projectId => _projectId;
  static String get databaseId => _databaseId;
  static String get apiKey => _apiKeyValue;

  static Future<void> init() async {
    final prefs = await SharedPreferences.getInstance();
    _endpoint = prefs.getString(_endpointKey) ?? AppwriteConfig.endpoint;
    final savedProjectId = prefs.getString(_projectIdKey);
    _projectId = savedProjectId == _previousDefaultProjectId
        ? AppwriteConfig.projectId
        : savedProjectId ?? AppwriteConfig.projectId;
    if (savedProjectId == _previousDefaultProjectId) {
      await prefs.setString(_projectIdKey, _projectId);
    }
    final savedDatabaseId = prefs.getString(_databaseIdKey);
    _databaseId = savedDatabaseId == _previousDefaultDatabaseId
        ? AppwriteConfig.databaseId
        : savedDatabaseId ?? AppwriteConfig.databaseId;
    if (savedDatabaseId == _previousDefaultDatabaseId) {
      await prefs.setString(_databaseIdKey, _databaseId);
    }
    // مفتاح البناء هو المصدر المعتمد عند ضبط APPWRITE_API_KEY؛ يسبق أي
    // قيمة محفوظة سابقاً، مع حذف النسخة المحلية القديمة من SharedPreferences.
    if (AppwriteConfig.defaultApiKey.isNotEmpty) {
      _apiKeyValue = AppwriteConfig.defaultApiKey;
      await prefs.remove(_apiKey);
    } else {
      // مفتاح API سر جهازي: تخزين آمن بمفتاح جهاز، مع ترحيل أي نسخة
      // SharedPreferences صريحة قائمة وحذفها.
      _apiKeyValue = await DeviceSecrets.read(DeviceSecrets.appwriteApiKey);
    }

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
    const buildApiKey = AppwriteConfig.defaultApiKey;
    if (buildApiKey.isNotEmpty) {
      await prefs.remove(_apiKey);
    } else {
      await DeviceSecrets.write(DeviceSecrets.appwriteApiKey, apiKey);
    }

    _endpoint = endpoint;
    _projectId = projectId;
    _databaseId = databaseId;
    _apiKeyValue = buildApiKey.isNotEmpty ? buildApiKey : apiKey;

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
    await DeviceSecrets.write(DeviceSecrets.appwriteApiKey, '');

    _endpoint = AppwriteConfig.endpoint;
    _projectId = AppwriteConfig.projectId;
    _databaseId = AppwriteConfig.databaseId;
    // ✅ إعادة التعيين تعيد القيمة الافتراضية الفارغة، لا مفتاحاً خادمياً.
    _apiKeyValue = AppwriteConfig.defaultApiKey;

    if (kDebugMode) {
      dlog('🔄 Appwrite Config Reset to Defaults');
    }
  }

  static bool get isUsingCustomConfig {
    return _endpoint != AppwriteConfig.endpoint ||
        _projectId != AppwriteConfig.projectId ||
        _databaseId != AppwriteConfig.databaseId ||
        _apiKeyValue != AppwriteConfig.defaultApiKey;
  }

  static Map<String, String> get currentConfig => {
    'endpoint': _endpoint,
    'projectId': _projectId,
    'databaseId': _databaseId,
    'apiKey': _apiKeyValue,
  };

  static Map<String, String> get defaultConfig => {
    'endpoint': AppwriteConfig.endpoint,
    'projectId': AppwriteConfig.projectId,
    'databaseId': AppwriteConfig.databaseId,
    'apiKey': AppwriteConfig.defaultApiKey,
  };
}
