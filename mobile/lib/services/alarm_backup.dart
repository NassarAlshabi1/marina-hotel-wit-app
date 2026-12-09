import 'package:android_alarm_manager_plus/android_alarm_manager_plus.dart';

import 'dart:io' show Platform;

import 'package:flutter/widgets.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'google_drive_backup_service.dart';
import 'local_backup_service.dart';
import 'telegram/telegram_config.dart';
import 'telegram/telegram_report_service.dart';

import 'package:marina_hotel_mobile/utils/debug_log.dart';

class AlarmBackup {
  static const int alarmId = 0;
  static const int telegramReportAlarmId = 2;

  static final FlutterLocalNotificationsPlugin _notif =
      FlutterLocalNotificationsPlugin();

  /// استدعِ هذه في main() قبل runApp
  static Future<void> initAlarmSystem() async {
    if (!Platform.isAndroid) {
      dlog('ℹ️ Alarm system skipped on ${Platform.operatingSystem}');
      return;
    }
    await AndroidAlarmManager.initialize();
    // تهيئة الإشعارات
    const androidSettings = AndroidInitializationSettings(
      '@mipmap/ic_launcher',
    );
    const initSettings = InitializationSettings(android: androidSettings);
    await _notif.initialize(settings: initSettings);
    dlog('✅ Alarm system initialized');

    // تفعيل النسخ المجدول تلقائياً عند التثبيت لأول مرة
    final prefs = await SharedPreferences.getInstance();
    if (prefs.getBool('scheduled_backup_enabled') == null) {
      dlog('🚀 First run: Enable scheduled backup by default');
      await prefs.setBool('scheduled_backup_enabled', true);
      // وقت افتراضي 9:00 مساءً
      await prefs.setString('auto_backup_time', '21:00');
      await scheduleDailyAlarm(21, 0);
    }

    // تهيئة أولية لإعدادات تقرير WhatsApp/Telegram اليومي
    // مثل إنذار النسخ الاحتياطي — يُفعّل تلقائياً عند التثبيت لأول مرة
    if (prefs.getBool('telegram_enabled') == null) {
      dlog('🚀 First run: Enable WhatsApp/Telegram report by default');
      await prefs.setBool('telegram_enabled', true);
      await prefs.setBool('telegram_notifications_enabled', true);
      await prefs.setBool('telegram_daily_report_enabled', true);
      await prefs.setString('telegram_daily_report_time', '02:00');
    }

    // جدولة تقرير WhatsApp/Telegram اليومي إذا كان مفعّلاً
    await _scheduleTelegramReportIfNeeded(prefs);
  }

  static Future<void> scheduleDailyAlarm(int hour, int minute) async {
    if (!Platform.isAndroid) return;
    final now = DateTime.now();
    var scheduled = DateTime(now.year, now.month, now.day, hour, minute);
    if (scheduled.isBefore(now)) {
      scheduled = scheduled.add(const Duration(days: 1));
    }

    // استخدم oneShotAt مع exact و wakeup و allowWhileIdle
    await AndroidAlarmManager.oneShotAt(
      scheduled,
      alarmId,
      _alarmCallback,
      exact: true,
      wakeup: true, // يسمح بالإيقاظ من Doze
      rescheduleOnReboot: true,
      allowWhileIdle: true,
    );

    dlog(() => '✅ Alarm scheduled at $scheduled');
  }

  /// لإلغاء وإعادة جدولة — استخدمها عند تغيير الوقت
  static Future<void> rescheduleDaily(int hour, int minute) async {
    if (!Platform.isAndroid) return;
    await AndroidAlarmManager.cancel(alarmId);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    await scheduleDailyAlarm(hour, minute);
    dlog(() => '♻️ Alarm rescheduled to $hour:$minute');
  }

  /// الكولباك الذي ينفذ وقت الإنذار — يجب أن يكون top-level أو static annotated
  @pragma('vm:entry-point')
  static Future<void> _alarmCallback() async {
    WidgetsFlutterBinding.ensureInitialized();
    dlog('🔔 Alarm fired: performing backup');

    try {
      final prefs = await SharedPreferences.getInstance();
      final enableGoogleDrive = prefs.getBool('auto_backup_enabled') ?? false;
      final enableLocal = prefs.getBool('auto_local_backup_enabled') ?? true;

      final localService = LocalBackupService();
      final format = await localService.getPreferredBackupFormat();

      if (enableLocal) {
        try {
          await localService.createLocalBackup(format: format);
          dlog('✅ Local backup done from alarm');
        } catch (e) {
          dlog(() => '❌ Local backup error: $e');
        }
      }

      if (enableGoogleDrive) {
        try {
          final drive = GoogleDriveBackupService();

          // حاول تسجيل الدخول بهدوء
          final signed = await drive.signInSilentlyIfNeeded();
          if (signed) {
            await drive.performAutoBackup();
            dlog('✅ Drive backup done from alarm');
          } else {
            dlog('⚠️ Drive not signed in (alarm). Notifying user...');
            await _showOpenAppNotification();
          }
        } catch (e) {
          dlog(() => '❌ Drive backup error: $e');
        }
      }
    } catch (e) {
      dlog(() => '❌ Alarm backup general error: $e');
    } finally {
      // أعد جدولة الإنذار لليوم التالي
      final prefs = await SharedPreferences.getInstance();
      final timeString = prefs.getString('auto_backup_time') ?? '21:00';
      final parts = timeString.split(':');
      final hour = int.tryParse(parts[0]) ?? 21;
      final minute = int.tryParse(parts[1]) ?? 0;
      await scheduleDailyAlarm(hour, minute);
    }
  }

  static Future<void> _showOpenAppNotification() async {
    const androidDetails = AndroidNotificationDetails(
      'backup_channel',
      'النسخ الاحتياطي',
      channelDescription: 'إشعارات النسخ الاحتياطي',
      importance: Importance.high,
      priority: Priority.high,
    );
    const details = NotificationDetails(android: androidDetails);
    await _notif.show(
      id: 0,
      title: '🔐 تسجيل الدخول لمزامنة Google Drive',
      body: 'يرجى فتح التطبيق لتسجيل الدخول وإكمال النسخة الاحتياطية',
      notificationDetails: details,
    );
  }

  /// إلغاء الإنذار
  static Future<void> cancelAlarm() async {
    if (!Platform.isAndroid) return;
    await AndroidAlarmManager.cancel(alarmId);
    dlog('🚫 Alarm cancelled');
  }

  /// جدولة تقرير Telegram/WhatsApp اليومي إذا كان مفعّلاً
  /// القيم الافتراضية = true لتتطابق مع TelegramConfig.isEnabled() و isDailyReportEnabled()
  static Future<void> _scheduleTelegramReportIfNeeded(
    SharedPreferences prefs,
  ) async {
    final tgEnabled = prefs.getBool('telegram_enabled') ?? true;
    final reportEnabled =
        prefs.getBool('telegram_daily_report_enabled') ?? true;

    if (tgEnabled && reportEnabled) {
      final timeString =
          prefs.getString('telegram_daily_report_time') ?? '02:00';
      final parts = timeString.split(':');
      final hour = int.tryParse(parts[0]) ?? 0;
      final minute = int.tryParse(parts[1]) ?? 0;
      await scheduleTelegramReportAlarm(hour, minute);
    } else {
      await AndroidAlarmManager.cancel(telegramReportAlarmId);
    }
  }

  /// جدولة إنذار يومي لإرسال تقرير Telegram
  static Future<void> scheduleTelegramReportAlarm(int hour, int minute) async {
    if (!Platform.isAndroid) return;
    final now = DateTime.now();
    var scheduled = DateTime(now.year, now.month, now.day, hour, minute);
    if (scheduled.isBefore(now)) {
      scheduled = scheduled.add(const Duration(days: 1));
    }

    await AndroidAlarmManager.oneShotAt(
      scheduled,
      telegramReportAlarmId,
      _telegramReportCallback,
      exact: true,
      wakeup: true,
      rescheduleOnReboot: true,
      allowWhileIdle: true,
    );

    dlog(() => '✅ Telegram report alarm scheduled at $scheduled');
  }

  /// إعادة جدولة تقرير Telegram
  static Future<void> rescheduleTelegramReport(int hour, int minute) async {
    if (!Platform.isAndroid) return;
    await AndroidAlarmManager.cancel(telegramReportAlarmId);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    await scheduleTelegramReportAlarm(hour, minute);
    dlog(() => '♻️ Telegram report alarm rescheduled to $hour:$minute');
  }

  /// إلغاء إنذار تقرير Telegram
  static Future<void> cancelTelegramReportAlarm() async {
    if (!Platform.isAndroid) return;
    await AndroidAlarmManager.cancel(telegramReportAlarmId);
    dlog('🚫 Telegram report alarm cancelled');
  }

  /// Callback لإرسال تقرير Telegram اليومي
  @pragma('vm:entry-point')
  static Future<void> _telegramReportCallback() async {
    WidgetsFlutterBinding.ensureInitialized();
    dlog('🔔 Telegram report alarm fired');

    try {
      final prefs = await SharedPreferences.getInstance();
      final tgEnabled = prefs.getBool('telegram_enabled') ?? true;
      final reportEnabled =
          prefs.getBool('telegram_daily_report_enabled') ?? true;

      if (tgEnabled && reportEnabled) {
        final configured = await TelegramConfig.isConfigured();
        if (configured) {
          final reportService = TelegramReportService.instance;
          await reportService.sendDailyReport();
          dlog('✅ Telegram daily report sent from alarm');
        } else {
          dlog(
            '⚠️ Telegram report skipped: bot token or chat ID not configured',
          );
        }
      }
    } catch (e) {
      dlog(() => '❌ Telegram report alarm error: $e');
    } finally {
      // أعد جدولة لليوم التالي
      try {
        final prefs = await SharedPreferences.getInstance();
        final timeString =
            prefs.getString('telegram_daily_report_time') ?? '02:00';
        final parts = timeString.split(':');
        final hour = int.tryParse(parts[0]) ?? 0;
        final minute = int.tryParse(parts[1]) ?? 1;
        await scheduleTelegramReportAlarm(hour, minute);
      } catch (e) {
        dlog(() => '❌ Failed to reschedule telegram report alarm: $e');
      }
    }
  }
}
