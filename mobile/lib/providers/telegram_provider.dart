import 'dart:async';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../services/alarm_backup.dart';
import '../services/telegram/telegram_config.dart';
import '../services/telegram/telegram_config_sync_service.dart';
import '../services/telegram/telegram_notification_service.dart';
import '../services/telegram/telegram_report_service.dart';
import '../services/telegram/telegram_service.dart';
import '../utils/debug_log.dart';

/// حالة إعداد Telegram
enum TelegramSetupStatus { idle, testing, success, error, sendingReport }

/// حالة Telegram الكاملة
class TelegramState {
  const TelegramState({
    this.status = TelegramSetupStatus.idle,
    this.message,
    this.isEnabled = false,
    this.isConfigured = false,
    this.isNotificationsEnabled = true,
    this.isDailyReportEnabled = true,
    this.hasBotToken = false,
    this.hasChatId = false,
    this.dailyReportTime = '02:00',
    this.lastReportSent,
  });
  final TelegramSetupStatus status;
  final String? message;
  final bool isEnabled;
  final bool isConfigured;
  final bool isNotificationsEnabled;
  final bool isDailyReportEnabled;

  /// وجود القيم فقط — لا تُحمل قيم التوكن/Chat ID في حالة العرض
  /// حتى لا تُعرض أو تُسجَّل بالخطأ.
  final bool hasBotToken;
  final bool hasChatId;
  final String dailyReportTime;
  final String? lastReportSent;

  TelegramState copyWith({
    TelegramSetupStatus? status,
    String? message,
    bool? isEnabled,
    bool? isConfigured,
    bool? isNotificationsEnabled,
    bool? isDailyReportEnabled,
    bool? hasBotToken,
    bool? hasChatId,
    String? dailyReportTime,
    String? lastReportSent,
  }) {
    return TelegramState(
      status: status ?? this.status,
      message: message ?? this.message,
      isEnabled: isEnabled ?? this.isEnabled,
      isConfigured: isConfigured ?? this.isConfigured,
      isNotificationsEnabled:
          isNotificationsEnabled ?? this.isNotificationsEnabled,
      isDailyReportEnabled: isDailyReportEnabled ?? this.isDailyReportEnabled,
      hasBotToken: hasBotToken ?? this.hasBotToken,
      hasChatId: hasChatId ?? this.hasChatId,
      dailyReportTime: dailyReportTime ?? this.dailyReportTime,
      lastReportSent: lastReportSent ?? this.lastReportSent,
    );
  }
}

/// Notifier للتحكم في حالة Telegram
class TelegramNotifier extends StateNotifier<TelegramState> {
  TelegramNotifier() : super(const TelegramState()) {
    unawaited(_initialize());
  }

  final TelegramApiClient _api = TelegramApiClient.instance;
  final TelegramReportService _reports = TelegramReportService.instance;
  bool _mounted = true;

  /// تهيئة الحالة من TelegramConfig — حقول فارغة قبل إعداد المستخدم،
  /// ولا قيم افتراضية حقيقية.
  Future<void> _initialize() async {
    try {
      state = state.copyWith(
        isEnabled: await TelegramConfig.isEnabled(),
        hasBotToken: await TelegramConfig.hasBotToken(),
        hasChatId: await TelegramConfig.hasChatId(),
        isConfigured: await TelegramConfig.isConfigured(),
        isNotificationsEnabled: await TelegramConfig.isNotificationsEnabled(),
        isDailyReportEnabled: await TelegramConfig.isDailyReportEnabled(),
        dailyReportTime: await TelegramConfig.getDailyReportTime(),
        lastReportSent: await TelegramConfig.getLastReportSent(),
      );
    } catch (e) {
      dlog(() => '❌ خطأ في تهيئة TelegramNotifier: $e');
    }
  }

  Future<void> _refreshConfigured() async {
    final configured = await TelegramConfig.isConfigured();
    if (configured) {
      await TelegramConfig.markFirstSetupHandled();
    }
    state = state.copyWith(
      hasBotToken: await TelegramConfig.hasBotToken(),
      hasChatId: await TelegramConfig.hasChatId(),
      isConfigured: configured,
      isEnabled: await TelegramConfig.isEnabled(),
    );
  }

  /// حفظ الإعداد الأول (توكن + Chat ID) محلياً عبر TelegramConfig،
  /// ثم رفعه للمسار المحمي ليجلبه جهاز آخر مرة واحدة. فشل الرفع
  /// (أوفلاين) يبقيه عاملاً محلياً ومعلّقاً لإعادة لاحقة.
  Future<void> saveFirstSetup({
    required String botToken,
    required String chatId,
    String? accountKey,
  }) async {
    await TelegramConfig.saveFirstSetup(botToken: botToken, chatId: chatId);
    if (accountKey != null) {
      await TelegramConfigSyncService.instance.uploadLocalConfig(
        accountKey: accountKey,
      );
    }
    await _refreshConfigured();
  }

  /// رفع الإعداد المحلي الحالي للمسار المحمي بعد تعديل المدير.
  Future<bool> uploadLocalConfig({required String accountKey}) async {
    final uploaded = await TelegramConfigSyncService.instance.uploadLocalConfig(
      accountKey: accountKey,
    );
    await _refreshConfigured();
    return uploaded;
  }

  /// حذف الإعداد محلياً وخادمياً — للمدير فقط في الواجهة.
  Future<bool> deleteConfig({required String accountKey}) async {
    final deleted = await TelegramConfigSyncService.instance.deleteConfig(
      accountKey: accountKey,
    );
    await _refreshConfigured();
    return deleted;
  }

  /// تفعيل/تعطيل Telegram
  Future<void> setEnabled(bool enabled) async {
    await TelegramConfig.setEnabled(enabled);
    state = state.copyWith(
      isEnabled: enabled,
      status: TelegramSetupStatus.success,
      message: enabled ? 'تم تفعيل Telegram' : 'تم تعطيل Telegram',
    );
    _clearMessageAfterDelay();
  }

  /// تحديث Bot Token — قيمة فارغة تعني الإبقاء على المحفوظ.
  Future<void> setBotToken(String token) async {
    final trimmed = token.trim();
    if (trimmed.isEmpty) return;
    if (!TelegramConfig.isValidBotToken(trimmed)) {
      throw ArgumentError('صيغة Bot Token غير صحيحة');
    }
    await TelegramConfig.setBotToken(trimmed);
    await _refreshConfigured();
  }

  /// تحديث Chat ID — قيمة فارغة تعني الإبقاء على المحفوظ.
  Future<void> setChatId(String id) async {
    final trimmed = id.trim();
    if (trimmed.isEmpty) return;
    if (!TelegramConfig.isValidChatId(trimmed)) {
      throw ArgumentError('صيغة Chat ID غير صحيحة');
    }
    await TelegramConfig.setChatId(trimmed);
    await _refreshConfigured();
  }

  /// تفعيل/تعطيل الإشعارات الفورية
  Future<void> setNotificationsEnabled(bool enabled) async {
    await TelegramConfig.setNotificationsEnabled(enabled);
    state = state.copyWith(
      isNotificationsEnabled: enabled,
      status: TelegramSetupStatus.success,
      message: enabled
          ? 'تم تفعيل الإشعارات الفورية'
          : 'تم تعطيل الإشعارات الفورية',
    );
    _clearMessageAfterDelay();
  }

  /// تفعيل/تعطيل التقرير اليومي
  Future<void> setDailyReportEnabled(bool enabled) async {
    await TelegramConfig.setDailyReportEnabled(enabled);
    state = state.copyWith(
      isDailyReportEnabled: enabled,
      status: TelegramSetupStatus.success,
      message: enabled
          ? 'تم تفعيل التقرير اليومي التلقائي'
          : 'تم تعطيل التقرير اليومي التلقائي',
    );
    // جدولة/إلغاء إنذار التقرير اليومي
    try {
      if (enabled && state.isEnabled) {
        final parts = state.dailyReportTime.split(':');
        await AlarmBackup.rescheduleTelegramReport(
          int.parse(parts[0]),
          int.parse(parts[1]),
        );
      } else {
        await AlarmBackup.cancelTelegramReportAlarm();
      }
    } catch (e) {
      dlog(() => '⚠️ خطأ في جدولة إنذار Telegram: $e');
    }
    _clearMessageAfterDelay();
  }

  /// تحديث وقت التقرير
  Future<void> setDailyReportTime(String time) async {
    await TelegramConfig.setDailyReportTime(time);
    state = state.copyWith(dailyReportTime: time);
    // إعادة جدولة إنذار التقرير بالوقت الجديد
    try {
      if (state.isDailyReportEnabled && state.isEnabled) {
        final parts = time.split(':');
        await AlarmBackup.rescheduleTelegramReport(
          int.parse(parts[0]),
          int.parse(parts[1]),
        );
      }
    } catch (e) {
      dlog(() => '⚠️ خطأ في إعادة جدولة إنذار Telegram: $e');
    }
  }

  /// اختبار الاتصال
  Future<void> testConnection() async {
    state = state.copyWith(
      status: TelegramSetupStatus.testing,
      message: 'جاري اختبار الاتصال...',
    );

    try {
      final success = await _api.testSendMessage();

      if (success) {
        state = state.copyWith(
          status: TelegramSetupStatus.success,
          message: '✅ تم اختبار الاتصال بنجاح! تحقق من Telegram',
        );
      } else {
        state = state.copyWith(
          status: TelegramSetupStatus.error,
          message: '❌ فشل اختبار الاتصال — تحقق من Bot Token و Chat ID',
        );
      }
    } catch (e) {
      state = state.copyWith(
        status: TelegramSetupStatus.error,
        message: '❌ خطأ في الاتصال: $e',
      );
    }

    _clearMessageAfterDelay();
  }

  /// إرسال تقرير تجريبي
  Future<void> sendTestReport() async {
    state = state.copyWith(
      status: TelegramSetupStatus.sendingReport,
      message: 'جاري تجميع وإرسال التقرير...',
    );

    try {
      final success = await _reports.sendReportNow();

      if (success) {
        state = state.copyWith(
          status: TelegramSetupStatus.success,
          message: '✅ تم إرسال التقرير التجريبي بنجاح!',
        );
      } else {
        state = state.copyWith(
          status: TelegramSetupStatus.error,
          message: '❌ فشل إرسال التقرير — تحقق من الإعدادات',
        );
      }
    } catch (e) {
      state = state.copyWith(
        status: TelegramSetupStatus.error,
        message: '❌ خطأ في إرسال التقرير: $e',
      );
    }

    _clearMessageAfterDelay();
  }

  /// إرسال التقرير اليومي
  Future<bool> sendDailyReport() async {
    try {
      return await _reports.sendDailyReport();
    } catch (e) {
      dlog(() => '❌ خطأ في إرسال التقرير اليومي: $e');
      return false;
    }
  }

  /// مسح رسالة الحالة
  void _clearMessageAfterDelay() {
    Future<void>.delayed(const Duration(seconds: 3), () {
      if (!_mounted) {
        return;
      }
      if (state.status == TelegramSetupStatus.success ||
          state.status == TelegramSetupStatus.error) {
        state = state.copyWith(status: TelegramSetupStatus.idle);
      }
    });
  }

  @override
  void dispose() {
    _mounted = false;
    super.dispose();
  }

  /// مسح حالة آخر تقرير
  Future<void> resetLastReport() async {
    await TelegramConfig.clearLastReport();
    state = state.copyWith();
  }
}

/// Provider رئيسي لـ Telegram
final telegramProvider = StateNotifierProvider<TelegramNotifier, TelegramState>(
  (ref) => TelegramNotifier(),
);

/// Provider للوصول إلى خدمة الإشعارات
final telegramNotificationServiceProvider =
    Provider<TelegramNotificationService>(
      (ref) => TelegramNotificationService.instance,
    );

/// Provider للوصول إلى خدمة التقارير
final telegramReportServiceProvider = Provider<TelegramReportService>(
  (ref) => TelegramReportService.instance,
);
