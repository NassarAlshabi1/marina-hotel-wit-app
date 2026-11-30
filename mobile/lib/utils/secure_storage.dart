import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:encrypt/encrypt.dart';

/// ✅ P0-3 FIX (2026-08-06 Audit): استبدال XOR بـ AES-256-CBC حقيقي.
///
/// سابقاً كان `SecureStorage` يستخدم XOR مع سر ثابت — وهو obfuscation
/// فقط وليس تشفيراً حقيقياً. أي مهاجم يفك الـ APK يحصل على السر ويفك
/// تشفير الـ tokens (Telegram Bot Token + WhatsApp API Token).
///
/// الإصلاح: استخدام AES-256-CBC من `encrypt` package مع:
/// - مفتاح 32 بايت مشتق من SHA-256 للسر
/// - IV عشوائي 16 بايت لكل عملية تشفير (يُخزّن مع ciphertext)
/// - هذا يضمن أن نفس النص يُنتج ciphertext مختلف في كل مرة
///
/// ## ✅ إصلاح أمني (2026-11-30) — إزالة السر المُدمج
///
/// كان السر `'marina_hotel_sync_secret_2024'` مُدمجاً في الكود المصدري،
/// فيحصل عليه أي مهاجم يفكّ الـ APK ويفك تشفير كل الـ tokens.
///
/// الآن يُمرَّر السر عبر `--dart-define`:
/// ```
/// flutter build apk --dart-define=SYNC_ENCRYPTION_SECRET=<سر قوي عشوائي>
/// ```
///
/// ### لماذا لم نُولّد سراً عشوائياً لكل تثبيت؟
///
/// لأن هذا التطبيق **يزامن** الإعدادات المشفّرة عبر Appwrite بين أجهزة
/// متعددة. لو كان لكل جهاز سر مختلف، لما استطاع الجهاز الثاني فك تشفير
/// `wa_api_token` / `telegram_bot_token` المرفوع من الجهاز الأول — فينكسر
/// الربط بصمت. لذلك يجب أن يكون السر **مشتركاً** بين أجهزة المنشأة نفسها.
///
/// ### التوافق الرجعي
///
/// إذا لم يُمرَّر `SYNC_ENCRYPTION_SECRET`، نرجع إلى السر القديم حتى لا
/// تتوقف المزامنة على الأجهزة الموجودة (التي شفّرت قيمها بالسر القديم).
/// يُسجَّل تحذير مرة واحدة. **يجب** تمرير الـ define في أي بناء إنتاجي.
class SecureStorage {
  /// السر القديم — يُستخدم للفك الرجعي فقط، وللرجوع المؤقت إذا لم
  /// يُمرَّر `SYNC_ENCRYPTION_SECRET`. لا يُستخدم في أي بناء إنتاجي.
  static const _legacySecret = 'marina_hotel_sync_secret_2024';

  /// السر المُمرَّر عبر `--dart-define` (المسار الموصى به للإنتاج).
  static const String _envSecret = String.fromEnvironment(
    'SYNC_ENCRYPTION_SECRET',
  );

  /// Prefix للقيم المشفّرة (للتمييز عن القيم غير المشفّرة).
  static const _prefix = 'ENC:';

  /// هل يُستخدم السر القديم؟ (لم يُمرَّر define)
  static bool get isUsingLegacySecret => _envSecret.isEmpty;

  /// المادة المفتاحية الفعّالة (32 حرف base64 مقتطعة = 32 بايت UTF-8).
  ///
  /// SHA-256 يُنتج 32 بايت دائماً، وهو الطول المطلوب لـ AES-256،
  /// فلا يمكن أن يحدث RangeError مهما كان طول السر المُدخل.
  static final String _keyMaterial = base64
      .encode(
        sha256
            .convert(
              utf8.encode(_envSecret.isEmpty ? _legacySecret : _envSecret),
            )
            .bytes,
      )
      .substring(0, 32);

  /// مفتاح AES-256 الفعّال.
  static final Key _aesKey = Key.fromUtf8(_keyMaterial);

  /// Encrypter بالقيمة الحالية (للتشفير وفك تشفير القيم الجديدة).
  static final Encrypter _encrypter = Encrypter(
    AES(_aesKey, mode: AESMode.cbc),
  );

  /// Encrypter بالسر القديم — لفك تشفير القيم المشفّرة قبل هذا الإصلاح
  /// حتى لا تفقد الأجهزة الحالية الـ tokens المخزّنة لديها.
  static final Encrypter _legacyEncrypter = Encrypter(
    AES(
      Key.fromUtf8(
        base64
            .encode(sha256.convert(utf8.encode(_legacySecret)).bytes)
            .substring(0, 32),
      ),
      mode: AESMode.cbc,
    ),
  );

  /// يُرجع مفتاح التشفير (base64) لتمريره إلى `encryptValue`/`decryptValue`.
  ///
  /// ملاحظة: الدالتان تتجاهلان هذا المعامل في مسار AES (تستخدمان
  /// `_encrypter` الداخلي)، ويُستعمل فقط في مسار XOR الرجعي.
  static String getEncryptionKey(String? deviceId) {
    // الـ deviceId غير مُستخدم: القيم تُزامَن عبر الأجهزة بنفس السر.
    // في Phase 2: اشتقاق المفتاح من user ID + device ID.
    return base64.encode(_aesKey.bytes);
  }

  /// يشفّر قيمة نصية باستخدام AES-256-CBC مع IV عشوائي.
  ///
  /// الصيغة الناتجة: `ENC:<base64(IV)>:<base64(ciphertext)>`
  /// - IV 16 بايت عشوائي لكل عملية (يمنع pattern analysis)
  /// - Ciphertext بتشفير AES-256-CBC + PKCS7 padding
  static String encryptValue(String plain, String key) {
    final iv = IV.fromSecureRandom(16);
    final encrypted = _encrypter.encrypt(plain, iv: iv);

    // الصيغة: ENC:<base64(IV)>:<base64(ciphertext)>
    // استخدام الفاصل ':' آمن لأن base64 لا يحتوي عليه.
    return '$_prefix${base64.encode(iv.bytes)}:${encrypted.base64}';
  }

  /// يفك تشفير قيمة نصية مشفّرة بـ AES-256-CBC.
  ///
  /// يقبل:
  /// - القيم المشفّرة بالمفتاح الحالي
  /// - القيم المشفّرة بالسر القديم المُدمج (توافق رجعي)
  /// - القيم المشفّرة بـ XOR القديم (محاولة أخيرة)
  /// - القيم غير المشفّرة (يُعيدها كما هي)
  static String decryptValue(String value, String key) {
    if (!value.startsWith(_prefix)) {
      // ليست مشفّرة — إعادة كما هي
      return value;
    }

    final payload = value.substring(_prefix.length);

    // محاولة فك التشفير بصيغة AES: <base64(IV)>:<base64(ciphertext)>
    final aesParts = payload.split(':');
    if (aesParts.length == 2) {
      // 1) المفتاح الحالي
      try {
        final iv = IV.fromBase64(aesParts[0]);
        final encrypted = Encrypted.fromBase64(aesParts[1]);
        return _encrypter.decrypt(encrypted, iv: iv);
      } catch (_) {
        // ليس بالمفتاح الحالي — نجرّب المفتاح القديم أدناه
      }
      // 2) السر القديم (قيم مشفّرة قبل 2026-11-30)
      if (!isUsingLegacySecret) {
        try {
          final iv = IV.fromBase64(aesParts[0]);
          final encrypted = Encrypted.fromBase64(aesParts[1]);
          return _legacyEncrypter.decrypt(encrypted, iv: iv);
        } catch (_) {
          // ليس AES صالح — قد يكون XOR قديم، نحاول fallback أدناه
        }
      }
    }

    // Fallback: محاولة فك التشفير بصيغة XOR القديمة (للتوافق الرجعي).
    // ملاحظة: الإصدار السابق لم ينجح في إنتاج مفتاح صالح، لذا من غير
    // المحتمل وجود قيم XOR فعلية. هذا fallback احتياطي فقط.
    try {
      final keyBytes = utf8.encode(key);
      if (keyBytes.isEmpty) {
        return value;
      }
      final cipherBytes = base64.decode(payload);
      final decrypted = <int>[];
      for (var i = 0; i < cipherBytes.length; i++) {
        decrypted.add(cipherBytes[i] ^ keyBytes[i % keyBytes.length]);
      }
      return utf8.decode(decrypted);
    } catch (e) {
      // فشل كل المحاولات — إعادة القيمة الأصلية
      return value;
    }
  }
}
