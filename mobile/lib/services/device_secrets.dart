import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../utils/debug_log.dart';
import '../utils/secure_storage.dart';

/// أسرار الجهاز المحلية (توكنات واتساب/تلجرام ومفتاح Appwrite) في
/// تخزين آمن بمفتاح جهاز (Android Keystore عبر EncryptedSharedPreferences،
/// iOS Keychain) — لا SharedPreferences صريحة ولا مزامنة سحابية.
///
/// سابقاً كانت التوكنات تُحفظ صريحة في SharedPreferences وتُرفع إلى
/// app_settings مشفّرة بسر ثابت مدمج في الكود (AES-CBC بلا MAC) أو
/// صريحة (wa_sendzen_api_key)، فأي نسخة من APK تفكّها. الآن السر لا
/// يغادر الجهاز: الرفع يرسل قيمة فارغة لمسح النسخة السحابية القديمة،
/// والسحب يرحّل قيمة إرثية واحدة إلى التخزين الآمن إن لم يوجد سر محلي
/// ثم يتجاهلها. حدّ التوافق: جهاز آخر (Dart أو Kotlin) لن يستلم السر
/// بالمزامنة بعد الآن — يُدخَل على كل جهاز مرة واحدة؛ Kotlin أصلاً لا
/// يقرأ أسرار app_settings هذه.
///
/// الترحيل آمن وفاشل-ناعم: قيمة prefs صريحة أو `ENC:` إرثية تُفك مرة
/// واحدة وتُكتب آمناً ثم تُحذف من prefs؛ إن فشل التخزين الآمن تبقى
/// القيمة الأصلية مكانها ولا تنكسر جلسة أو بيانات قائمة.
abstract final class DeviceSecrets {
  static const String waApiToken = 'wa_api_token';
  static const String waSendzenApiKey = 'wa_sendzen_api_key';
  static const String telegramBotToken = 'telegram_bot_token';
  static const String appwriteApiKey = 'appwrite_api_key';

  static const List<String> allKeys = [
    waApiToken,
    waSendzenApiKey,
    telegramBotToken,
    appwriteApiKey,
  ];

  /// مفاتيح تخزين آمن إرثية بديلة لنفس السر (تلجرام كان يكتب هنا).
  static const Map<String, List<String>> _legacySecureKeys = {
    telegramBotToken: ['telegram_bot_token_secure'],
  };

  static const FlutterSecureStorage _defaultStorage = FlutterSecureStorage(
    aOptions: AndroidOptions(encryptedSharedPreferences: true),
    iOptions: IOSOptions(
      accessibility: KeychainAccessibility.first_unlock_this_device,
    ),
  );

  static FlutterSecureStorage _storage = _defaultStorage;

  @visibleForTesting
  static set storageForTesting(FlutterSecureStorage storage) =>
      _storage = storage;

  @visibleForTesting
  static void resetStorageForTesting() => _storage = _defaultStorage;

  static String _secureKey(String key) => 'device_secret_$key';

  /// قراءة سر مع ترحيل إرثي عند الحاجة. فارغ = لا سر محلي.
  static Future<String> read(String key) async {
    try {
      final secure = await _storage.read(key: _secureKey(key));
      if (secure != null && secure.isNotEmpty) {
        await _clearPrefsCopy(key);
        return secure;
      }
      for (final legacyKey in _legacySecureKeys[key] ?? const <String>[]) {
        final legacy = await _storage.read(key: legacyKey);
        if (legacy != null && legacy.isNotEmpty) {
          final plain = SecureStorage.decryptLegacyValue(legacy);
          await _storage.write(key: _secureKey(key), value: plain);
          await _clearPrefsCopy(key);
          return plain;
        }
      }
    } catch (e) {
      dwarn(() => 'DeviceSecrets: secure read failed for $key: $e');
    }
    // ترحيل من SharedPreferences (صريح أو ENC: إرثي من سحب قديم).
    final prefs = await SharedPreferences.getInstance();
    final legacyPrefs = prefs.getString(key);
    if (legacyPrefs == null || legacyPrefs.isEmpty) return '';
    final plain = SecureStorage.decryptLegacyValue(legacyPrefs);
    try {
      await _storage.write(key: _secureKey(key), value: plain);
      await prefs.remove(key);
    } catch (e) {
      // فشل الترحيل لا يكسر القيمة القائمة: تبقى في prefs لهذه القراءة
      // وتُعاد المحاولة في القراءة التالية.
      dwarn(() => 'DeviceSecrets: migration deferred for $key: $e');
    }
    return plain;
  }

  /// كتابة سر في التخزين الآمن فقط وحذف أي نسخة prefs. الفارغ يمسح.
  /// فاشل-ناعم: تعذّر التخزين الآمن يُسجَّل ويعيد false ولا يسقط
  /// أبداً إلى prefs صريحة ولا يكسر حفظ إعدادات/جلسة قائمة.
  static Future<bool> write(String key, String value) async {
    final trimmed = value.trim();
    try {
      if (trimmed.isEmpty) {
        await _storage.delete(key: _secureKey(key));
      } else {
        await _storage.write(key: _secureKey(key), value: trimmed);
      }
    } catch (e) {
      dwarn(() => 'DeviceSecrets: secure write failed for $key: $e');
      return false;
    }
    await _clearPrefsCopy(key);
    return true;
  }

  /// استيراد سر إرثي وصل بالمزامنة (ENC: أو صريح) إن لم يوجد سر محلي —
  /// ترحيل مرة واحدة بلا كسر بيانات قائمة، ولا يطمس سراً محلياً أحدث.
  static Future<void> importLegacyIfAbsent(String key, String raw) async {
    if (raw.trim().isEmpty) return;
    final existing = await read(key);
    if (existing.isNotEmpty) return;
    await write(key, SecureStorage.decryptLegacyValue(raw.trim()));
  }

  /// ترحيل كل الأسرار المعروفة (يُستدعى عند بدء التطبيق).
  static Future<void> migrateAll() async {
    for (final key in allKeys) {
      try {
        await read(key);
      } catch (e) {
        dwarn(() => 'DeviceSecrets: migrate $key failed: $e');
      }
    }
  }

  static Future<void> _clearPrefsCopy(String key) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (prefs.containsKey(key)) await prefs.remove(key);
    } catch (_) {
      // تنظيف prefs أفضل-جهد؛ القيمة الآمنة هي المصدر.
    }
  }
}
