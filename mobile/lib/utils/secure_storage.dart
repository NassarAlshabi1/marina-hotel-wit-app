import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:encrypt/encrypt.dart';

/// فكّ ترحيل إرثي فقط لقيم `ENC:` القديمة.
///
/// تاريخياً كانت أسرار app_settings (توكن واتساب/تلجرام) تُشفَّر
/// AES-256-CBC بسر ثابت مدمج في الكود وبلا MAC وتُزامَن سحابياً —
/// أي نسخة APK تفكّها، والعبث بها غير قابل للكشف. أُوقف التشفير
/// والمزامنة نهائياً: الأسرار الآن في تخزين آمن بمفتاح جهاز
/// (DeviceSecrets) ولا تغادر الجهاز.
///
/// يبقى هذا الفكّ لغرض واحد: ترحيل قيمة إرثية قائمة (في
/// SharedPreferences أو وصلت بسحب أخير) إلى التخزين الآمن مرة واحدة
/// دون كسر بيانات قائمة. لا يُستخدم لتشفير أي قيمة جديدة، ولا
/// توجد دالة تشفير هنا عمداً حتى لا يعود المسار القديم.
class SecureStorage {
  /// السر الثابت الإرثي — لفكّ القيم القديمة عند الترحيل فقط.
  static const _legacyStaticSecret = 'marina_hotel_sync_secret_2024';

  static const _prefix = 'ENC:';

  static final Key _legacyAesKey = Key.fromUtf8(
    base64
        .encode(sha256.convert(utf8.encode(_legacyStaticSecret)).bytes)
        .substring(0, 32),
  );

  static final Encrypter _legacyEncrypter = Encrypter(
    AES(_legacyAesKey, mode: AESMode.cbc),
  );

  /// يفكّ قيمة إرثية `ENC:<base64(IV)>:<base64(ciphertext)>`، ويعيد
  /// القيمة غير المشفّرة كما هي. فشل الفكّ يعيد الأصل كما هو حتى لا
  /// يفقد الترحيل بيانات قائمة بصمت.
  static String decryptLegacyValue(String value) {
    if (!value.startsWith(_prefix)) return value;
    final payload = value.substring(_prefix.length);
    final parts = payload.split(':');
    if (parts.length == 2) {
      try {
        final iv = IV.fromBase64(parts[0]);
        final encrypted = Encrypted.fromBase64(parts[1]);
        return _legacyEncrypter.decrypt(encrypted, iv: iv);
      } catch (_) {
        return value;
      }
    }
    return value;
  }

  /// توافق رجعي لأي مستدعٍ قديم: فكّ إرثي فقط، بلا تشفير جديد.
  @Deprecated('استخدم DeviceSecrets؛ هذا فكّ ترحيل إرثي فقط')
  static String decryptValue(String value, String key) =>
      decryptLegacyValue(value);
}
