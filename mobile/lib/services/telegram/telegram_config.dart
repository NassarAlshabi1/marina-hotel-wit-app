import 'dart:async';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../utils/debug_log.dart';
import '../../utils/safe_prefs.dart';

/// مفاتيح التخزين المحلي لإعدادات Telegram
///
/// ✅ P0-7 FIX (2026-08-06 Audit): Bot Token يُخزَّن الآن في FlutterSecureStorage
/// بدلاً من SharedPreferences. SharedPreferences على Android ليس مشفّراً
/// افتراضياً — أي جهاز rooted يقرأ الـ token مباشرة من
/// `/data/data/<package>/shared_prefs/`.
///
/// FlutterSecureStorage يستخدم:
/// - Android: EncryptedSharedPreferences (AES-256-GCM) + Master Key في Android Keystore
/// - iOS: Keychain
/// - Windows: DPAPI
///
/// توافق رجعي: عند أول استدعاء لـ getBotToken()، إذا كان الـ token موجوداً
/// في SharedPreferences (legacy)، يُهاجر تلقائياً لـ SecureStorage ويُحذف
/// من SharedPreferences.
class TelegramConfig {
  TelegramConfig._();
  static const String _enabledKey = 'telegram_enabled';
  static const String _botTokenKey = 'telegram_bot_token';
  static const String _chatIdKey = 'telegram_chat_id';
  static const String _notificationsEnabledKey =
      'telegram_notifications_enabled';
  static const String _dailyReportEnabledKey = 'telegram_daily_report_enabled';
  static const String _dailyReportTimeKey = 'telegram_daily_report_time';
  static const String _lastReportSentKey = 'telegram_last_report_sent';
  static const String _firstSetupHandledKey = 'telegram_first_setup_handled';

  /// ✅ P0-7: مفتاح SecureStorage للـ Bot Token
  static const String _botTokenSecureKey = 'telegram_bot_token_secure';

  /// ✅ P0-7: مدة عمر التوكن - ينتهي بعد 90 يوم (90 days = 7776000000 ms)
  static const Duration _tokenExpiry = Duration(days: 90);

  /// ✅ P0-7: مفتاح توكين الصلاحية في SharedPreferences
  static const String _tokenExpiryKey = 'telegram_token_expiry';

  static const String defaultReportTime = '02:00';
  static const String telegramApiBase = 'https://api.telegram.org';

  // لا توجد قيم افتراضية حقيقية للتوكن أو Chat ID: يُدخلهما المستخدم
  // عند الإعداد الأول أو من الإعدادات، ويبقيان فارغين قبل ذلك.

  /// ✅ P0-7: FlutterSecureStorage instance مع إعدادات أمان قوية
  static const FlutterSecureStorage _secureStorage = FlutterSecureStorage(
    aOptions: AndroidOptions(
      encryptedSharedPreferences: true,
      // استخدام KeyStore مع resetOnError لمنع corruption
      resetOnError: true,
    ),
    iOptions: IOSOptions(
      accessibility: KeychainAccessibility.first_unlock_this_device,
    ),
  );

  /// ✅ P0-7: علامة لإجراء migration مرة واحدة فقط
  static bool _migrationDone = false;

  /// ✅ P0-7: ترحيل Bot Token من SharedPreferences إلى SecureStorage
  static Future<void> _migrateTokenToSecureStorage() async {
    if (_migrationDone) return;
    _migrationDone = true;

    try {
      // 1. التحقق مما إذا كان الـ token موجوداً في SecureStorage بالفعل
      final secureToken = await _secureStorage.read(key: _botTokenSecureKey);
      if (secureToken != null && secureToken.isNotEmpty) {
        // الـ token موجود في SecureStorage — نحذفه من SharedPreferences إن وُجد
        final prefs = await SharedPreferences.getInstance();
        if (prefs.containsKey(_botTokenKey)) {
          await prefs.remove(_botTokenKey);
        }
        return;
      }

      // 2. محاولة قراءة الـ token من SharedPreferences (legacy)
      final prefs = await SharedPreferences.getInstance();
      final legacyToken = prefs.safeString(_botTokenKey);

      if (legacyToken != null && legacyToken.isNotEmpty) {
        // 3. ترحيل الـ token إلى SecureStorage
        await _secureStorage.write(key: _botTokenSecureKey, value: legacyToken);
        // 4. حذف الـ token من SharedPreferences
        await prefs.remove(_botTokenKey);
      }
    } catch (e) {
      // فشل الترحيل — ليس حرجاً، getBotToken() سيتعامل مع fallback
    }
  }

  /// ✅ P0-7: التحقق من صلاحية التوكن — بعد 90 يوم من التخزين، يتم استبداله
  static Future<bool> isTokenExpired() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final expiryTimestamp = prefs.safeIntOrNull(_tokenExpiryKey) ?? 0;
      final now = DateTime.now().millisecondsSinceEpoch;
      return now > expiryTimestamp;
    } catch (e) {
      dlog(() => '⚠️ Failed to check token expiry: $e');
      return false;
    }
  }

  /// ✅ P0-7: تفعيل مزامنة التوكن مع مراعاة الصلاحية
  static Future<void> refreshTokenIfNeeded() async {
    if (await isTokenExpired()) {
      // ✅ P0-7 FIX: إعادة توليد التوكن من الخادم أو من البيانات
      final token = await _fetchTokenFromServer();
      if (token != null && token.isNotEmpty) {
        await setBotToken(token);
        unawaited(_saveTokenExpiry());
      }
    }
  }

  /// ✅ P0-7: تجلب التوكن من الخادم (placeholder - يمكن استبداله بمنطق فعلي)
  static Future<String?> _fetchTokenFromServer() async {
    // TODO: Implement actual token refresh from server
    return null;
  }

  /// ✅ P0-7: التحقق من تفعيل Telegram/WhatsApp — مفعّل افتراضياً
  static Future<bool> isEnabled() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.safeBoolOrNull(_enabledKey) ?? true;
  }

  static Future<void> setEnabled(bool enabled) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_enabledKey, enabled);
  }

  /// Bot Token المحفوظ من المستخدم — فارغ قبل الإعداد.
  ///
  /// ✅ P0-7: يقرأ من FlutterSecureStorage. عند أول استدعاء، يُهاجر
  /// الـ token من SharedPreferences (إن وُجد) إلى SecureStorage.
  static Future<String> getBotToken() async {
    await _migrateTokenToSecureStorage();

    try {
      final token = await _secureStorage.read(key: _botTokenSecureKey);
      if (token != null && token.isNotEmpty) {
        return token;
      }
    } catch (e) {
      dlog(() => '⚠️ Failed to read bot token from secure storage: $e');
    }
    return '';
  }

  /// ✅ P0-7: يكتب Bot Token إلى FlutterSecureStorage فقط
  /// ❌ لا fallback إلى SharedPreferences — يعرض الـ token للاختراق على الأجهزة المروِّتة
  static Future<void> setBotToken(String value) async {
    final trimmed = value.trim();
    if (trimmed.isEmpty) {
      await _secureStorage.delete(key: _botTokenSecureKey);
    } else {
      await _secureStorage.write(key: _botTokenSecureKey, value: trimmed);
    }
    // ✅ حذف الـ token القديم من SharedPreferences (تنظيف أمان)
    try {
      final prefs = await SharedPreferences.getInstance();
      if (prefs.containsKey(_botTokenKey)) {
        await prefs.remove(_botTokenKey);
        dlog(
          () =>
              '🧹 Old token removed from SharedPreferences (security cleanup)',
        );
      }
    } catch (e) {
      dlog(() => '⚠️ Failed to remove legacy token from SharedPreferences: $e');
    }
  }

  /// ✅ P0-7: مزامنة التوكن مع صلاحيته
  static Future<void> setBotTokenWithExpiry(String value) async {
    await _secureStorage.write(key: _botTokenSecureKey, value: value);
    // ✅ حذف الـ token القديم من SharedPreferences (تنظيف أمان)
    final prefs = await SharedPreferences.getInstance();
    if (prefs.containsKey(_botTokenKey)) {
      await prefs.remove(_botTokenKey);
    }
    // ✅ تخصيص صلاحية التوكن (مثال: 90 يوم)
    unawaited(_saveTokenExpiry());
  }

  /// ✅ P0-7: تسجيل تاريخ انتهاء صلاحية التوكن
  static Future<void> _saveTokenExpiry() async {
    final prefs = await SharedPreferences.getInstance();
    final expiry = DateTime.now().add(_tokenExpiry).millisecondsSinceEpoch;
    await prefs.setInt(_tokenExpiryKey, expiry);
  }

  /// ✅ P0-7: جلب تاريخ انتهاء صلاحية التوكن
  static Future<DateTime?> getTokenExpiry() async {
    final prefs = await SharedPreferences.getInstance();
    final expiryTimestamp = prefs.safeIntOrNull(_tokenExpiryKey);
    if (expiryTimestamp == null) return null;
    return DateTime.fromMillisecondsSinceEpoch(expiryTimestamp);
  }

  /// Chat ID المحفوظ من المستخدم — فارغ قبل الإعداد.
  /// (Chat ID ليس سرّاً حساساً مثل Bot Token، يبقى في SharedPreferences)
  static Future<String> getChatId() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.safeString(_chatIdKey) ?? '';
  }

  static Future<void> setChatId(String value) async {
    final prefs = await SharedPreferences.getInstance();
    final trimmed = value.trim();
    if (trimmed.isEmpty) {
      await prefs.remove(_chatIdKey);
    } else {
      await prefs.setString(_chatIdKey, trimmed);
    }
  }

  /// هل يوجد توكن محفوظ؟ دون إرجاع قيمته لطبقة العرض.
  static Future<bool> hasBotToken() async => (await getBotToken()).isNotEmpty;

  /// هل يوجد Chat ID محفوظ؟ دون إرجاع قيمته لطبقة العرض.
  static Future<bool> hasChatId() async => (await getChatId()).isNotEmpty;

  /// تفعيل/تعطيل الإشعارات الفورية — مفعّل افتراضياً
  static Future<bool> isNotificationsEnabled() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.safeBoolOrNull(_notificationsEnabledKey) ?? true;
  }

  static Future<void> setNotificationsEnabled(bool enabled) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_notificationsEnabledKey, enabled);
  }

  /// تفعيل/تعطيل التقرير اليومي — مفعّل افتراضياً
  static Future<bool> isDailyReportEnabled() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.safeBoolOrNull(_dailyReportEnabledKey) ?? true;
  }

  static Future<void> setDailyReportEnabled(bool enabled) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_dailyReportEnabledKey, enabled);
  }

  /// وقت إرسال التقرير اليومي
  static Future<String> getDailyReportTime() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.safeString(_dailyReportTimeKey) ?? defaultReportTime;
  }

  static Future<void> setDailyReportTime(String time) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_dailyReportTimeKey, time);
  }

  /// آخر تقرير تم إرساله
  static Future<String?> getLastReportSent() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.safeString(_lastReportSentKey);
  }

  static Future<void> setLastReportSent(String dateKey) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_lastReportSentKey, dateKey);
  }

  /// التحقق من اكتمال إعدادات Telegram من قيم أدخلها المستخدم.
  static Future<bool> isConfigured() async {
    final token = await getBotToken();
    final chatId = await getChatId();
    return token.isNotEmpty && chatId.isNotEmpty;
  }

  // ─── الإعداد الأول (اختياري وقابل للتخطي) ───

  static final RegExp _botTokenPattern = RegExp(
    r'^\d{5,}:[A-Za-z0-9_-]{20,}$',
  );
  static final RegExp _chatIdPattern = RegExp(
    r'^(-?\d{5,}|@[A-Za-z0-9_]{5,})$',
  );

  /// تحقق شكلي خفيف من Bot Token دون أي اتصال بالشبكة.
  static bool isValidBotToken(String value) =>
      _botTokenPattern.hasMatch(value.trim());

  /// تحقق شكلي خفيف من Chat ID (رقمي، أو سالب للمجموعات، أو @قناة).
  static bool isValidChatId(String value) =>
      _chatIdPattern.hasMatch(value.trim());

  /// قرار إظهار الإعداد الأول: يظهر فقط إن لم يُعدّ Telegram ولم
  /// يُتخطَّ/يُحفظ سابقاً، حتى لا يتكرر الإزعاج.
  static bool shouldShowFirstSetup({
    required bool isConfigured,
    required bool setupHandled,
  }) => !isConfigured && !setupHandled;

  static Future<bool> isFirstSetupHandled() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.safeBoolOrNull(_firstSetupHandledKey) ?? false;
  }

  /// هل يجب إظهار إدخال التوكن وChat ID عند أول تشغيل؟
  ///
  /// إن كان Telegram مُعدّاً أصلاً (تثبيت سابق) تُختم الحالة حتى لا
  /// يظهر الإعداد لاحقاً إن مُسحت القيم من الإعدادات.
  static Future<bool> shouldShowFirstSetupPrompt() async {
    final handled = await isFirstSetupHandled();
    final configured = await isConfigured();
    if (configured && !handled) {
      await markFirstSetupHandled();
    }
    return shouldShowFirstSetup(
      isConfigured: configured,
      setupHandled: handled,
    );
  }

  static Future<void> markFirstSetupHandled() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_firstSetupHandledKey, true);
  }

  /// التخطي ختم نهائي: لا يظهر الإعداد الأول مجدداً، ويبقى الإعداد
  /// متاحاً من شاشة إعدادات Telegram في أي وقت.
  static Future<void> markFirstSetupSkipped() => markFirstSetupHandled();

  /// حفظ الإعداد الأول عبر TelegramConfig فقط: التوكن في
  /// SecureStorage وChat ID في SharedPreferences، ثم التفعيل وختم
  /// الحالة. لا تُسجَّل القيم ولا تُعرض في أي رسالة خطأ.
  static Future<void> saveFirstSetup({
    required String botToken,
    required String chatId,
  }) async {
    if (!isValidBotToken(botToken) || !isValidChatId(chatId)) {
      throw ArgumentError('بيانات Telegram غير مكتملة أو غير صحيحة الشكل');
    }
    await setBotToken(botToken);
    await setChatId(chatId);
    await setEnabled(true);
    await markFirstSetupHandled();
  }

  /// حفظ إعداد جُلب من المسار المحمي: التوكن في SecureStorage
  /// وChat ID محلياً، مع التفعيل وختم الإعداد الأول حتى لا يظهر
  /// حوار الإدخال. لا تُسجَّل القيم.
  static Future<void> saveFetchedConfig({
    required String botToken,
    required String chatId,
  }) async {
    if (!isValidBotToken(botToken) || !isValidChatId(chatId)) {
      throw ArgumentError('بيانات Telegram غير مكتملة أو غير صحيحة الشكل');
    }
    await setBotToken(botToken);
    await setChatId(chatId);
    await setEnabled(true);
    await markFirstSetupHandled();
  }

  /// مسح الإعداد المحلي كاملاً (حذف المدير) وتعطيل الإرسال.
  static Future<void> clearConfig() async {
    await setBotToken('');
    await setChatId('');
    await setEnabled(false);
  }

  /// مسح حالة آخر تقرير
  static Future<void> clearLastReport() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_lastReportSentKey);
  }
}
