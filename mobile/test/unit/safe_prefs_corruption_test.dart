// فساد التخزين المحلي عند الإقلاع (مقابل DataStore في Kotlin):
// قيم SharedPreferences فاسدة النوع/JSON يجب أن ترجع افتراضيات
// آمنة مع تسجيل، وتفتح التطبيق دون مسح قاعدة البيانات/outbox،
// ودون منح جلسة أو صلاحية من قيمة فاسدة.
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:marina_hotel_mobile/providers/auth_provider.dart';
import 'package:marina_hotel_mobile/providers/settings_provider.dart';
import 'package:marina_hotel_mobile/providers/theme_provider.dart';
import 'package:marina_hotel_mobile/services/api_config_service.dart';
import 'package:marina_hotel_mobile/services/auth_local_store.dart';
import 'package:marina_hotel_mobile/services/cloudflare_config.dart';
import 'package:marina_hotel_mobile/services/sync/app_open_pull_gate.dart';
import 'package:marina_hotel_mobile/services/sync_constants.dart';
import 'package:marina_hotel_mobile/services/telegram/telegram_config.dart';
import 'package:marina_hotel_mobile/services/worker_endpoints.dart';
import 'package:marina_hotel_mobile/utils/safe_prefs.dart';
import 'package:shared_preferences/shared_preferences.dart';

Future<SharedPreferences> prefsWith(Map<String, Object> values) async {
  SharedPreferences.setMockInitialValues(values);
  return SharedPreferences.getInstance();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('SafePrefs', () {
    test('bool: غائب=fallback، صحيح=قيمته، فاسد=corruptFallback', () async {
      final prefs = await prefsWith({'a': true, 'b': 'true', 'c': 1});
      expect(prefs.safeBool('missing', fallback: true), isTrue);
      expect(prefs.safeBool('a', fallback: false), isTrue);
      // "true" نصاً لا تمنح جلسة/تفعيلاً
      expect(
        prefs.safeBool('b', fallback: true, corruptFallback: false),
        isFalse,
      );
      expect(prefs.safeBool('c', fallback: false), isFalse);
    });

    test('int: نوع فاسد وخارج النطاق يرجعان الافتراضي', () async {
      final prefs = await prefsWith({'a': 9, 'b': '9', 'c': 99, 'd': 7.0});
      expect(prefs.safeInt('missing', fallback: 14), 14);
      expect(prefs.safeInt('a', fallback: 14, min: 0, max: 23), 9);
      expect(prefs.safeInt('b', fallback: 14, min: 0, max: 23), 14);
      expect(prefs.safeInt('c', fallback: 14, min: 0, max: 23), 14);
      expect(prefs.safeInt('d', fallback: 14), 7);
    });

    test('string/list/json فاسدة ترجع null/افتراضي بلا رمي', () async {
      final prefs = await prefsWith({
        's': 42,
        'l': 'not-a-list',
        'mixed': <String>['x', 'y'],
        'badJson': '{broken',
        'listJson': '[1,2]',
        'okJson': '{"k":1}',
      });
      expect(prefs.safeString('s'), isNull);
      expect(prefs.safeStringList('l'), isEmpty);
      expect(prefs.safeStringList('mixed'), ['x', 'y']);
      expect(prefs.safeJsonMap('badJson'), isNull);
      expect(prefs.safeJsonMap('listJson'), isNull);
      expect(prefs.safeJsonMap('okJson'), {'k': 1});
    });

    test('parseStoredTime: ناقص/فاسد/خارج النطاق = افتراضي', () {
      expect(
        parseStoredTime('21:30', fallbackHour: 2, fallbackMinute: 0),
        (hour: 21, minute: 30),
      );
      // كان parts[1] يرمي RangeError هنا
      expect(
        parseStoredTime('21', fallbackHour: 2, fallbackMinute: 0),
        (hour: 2, minute: 0),
      );
      expect(
        parseStoredTime('99:99', fallbackHour: 2, fallbackMinute: 0),
        (hour: 2, minute: 0),
      );
      expect(
        parseStoredTime(null, fallbackHour: 2, fallbackMinute: 0),
        (hour: 2, minute: 0),
      );
    });
  });

  group('إعدادات الإقلاع', () {
    test('المظهر: dark_mode فاسد النوع = فاتح بلا تعليق', () async {
      await prefsWith({'dark_mode_enabled': 'yes'});
      final notifier = ThemeSettingsNotifier();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(notifier.state, isFalse);
      notifier.dispose();
    });

    test('ساعة القطع: فاسدة/خارج النطاق = 14، الصحيحة تبقى', () async {
      await prefsWith({'hotel_cutoff_hour': 'x'});
      expect(await SettingsProvider.getCutoffHour(), 14);
      await prefsWith({'hotel_cutoff_hour': 99});
      expect(await SettingsProvider.getCutoffHour(), 14);
      await prefsWith({'hotel_cutoff_hour': 9});
      expect(await SettingsProvider.getCutoffHour(), 9);
    });

    test('بوابة سحب الفتح: طابع فاسد/مستقبلي لا يقمع السحب', () async {
      final now = DateTime.fromMillisecondsSinceEpoch(1800000000000);
      var prefs = await prefsWith({
        SyncConstants.lastPullWallClockKey: 'corrupt',
      });
      expect(AppOpenPullGate.check(prefs, now: now).shouldPull, isTrue);

      prefs = await prefsWith({
        SyncConstants.lastPullWallClockKey:
            now.millisecondsSinceEpoch +
            const Duration(days: 365).inMilliseconds,
      });
      expect(AppOpenPullGate.check(prefs, now: now).shouldPull, isTrue);

      prefs = await prefsWith({
        SyncConstants.lastPullWallClockKey:
            now.millisecondsSinceEpoch -
            const Duration(minutes: 10).inMilliseconds,
      });
      expect(AppOpenPullGate.check(prefs, now: now).shouldPull, isFalse);
    });

    test('WorkerEndpoints: فساد مفتاح لا يُسقط الآخر', () async {
      WorkerEndpoints.resetForTests();
      WorkerEndpoints.setBuiltinCustomForTests('https://custom.example.com');
      WorkerEndpoints.setRelayForTests('');
      var prefs = await prefsWith({
        WorkerEndpoints.customUrlKey: 123,
        WorkerEndpoints.activeUrlKey: 'https://custom.example.com',
      });
      await WorkerEndpoints.load(prefs: prefs);
      expect(WorkerEndpoints.custom, isNull);
      expect(WorkerEndpoints.active, 'https://custom.example.com');

      WorkerEndpoints.resetForTests();
      WorkerEndpoints.setBuiltinCustomForTests('https://custom.example.com');
      WorkerEndpoints.setRelayForTests('');
      prefs = await prefsWith({
        WorkerEndpoints.customUrlKey: 'https://mine.example.com',
        WorkerEndpoints.activeUrlKey: 123,
      });
      await WorkerEndpoints.load(prefs: prefs);
      expect(WorkerEndpoints.active, 'https://mine.example.com');
      WorkerEndpoints.resetForTests();
    });

    test(
      'CloudflareConfig: اسم فاسد لا يمنع، وكلمة فاسدة لا تمنع الاسم',
      () async {
        CloudflareConfig.resetCredentialOverridesForTests();
        await prefsWith({CloudflareConfig.usernameOverrideKey: 123});
        await CloudflareConfig.loadCredentialOverrides();
        expect(CloudflareConfig.hasCredentialOverrides, isFalse);

        CloudflareConfig.resetCredentialOverridesForTests();
        await prefsWith({
          CloudflareConfig.usernameOverrideKey: 'hotel_admin',
          CloudflareConfig.passwordOverrideKey: 123,
        });
        await CloudflareConfig.loadCredentialOverrides();
        expect(CloudflareConfig.username, 'hotel_admin');
        CloudflareConfig.resetCredentialOverridesForTests();
      },
    );

    test('ApiConfig: إعداد فاسد = افتراضي، وسيرفر فاسد يُتخطى وحده', () async {
      await prefsWith({
        'php_api_config': 123,
        'php_server_list': jsonEncode([
          {'id': 1, 'addedAt': 'not-a-date'},
          {
            'id': 's1',
            'name': 'one',
            'url': 'https://example.com',
            'addedAt': '2026-01-01T00:00:00.000',
          },
          'garbage',
        ]),
      });
      await ApiConfigService.instance.initialize();
      expect(
        ApiConfigService.instance.currentConfig.baseUrl,
        ApiConfig.defaultConfig.baseUrl,
      );
      // العنصر الأول حقوله فاسدة النوع لكنه قابل للبناء بقيم فارغة،
      // و'garbage' وحده يُتخطى — القائمة لا تسقط كلها.
      expect(
        ApiConfigService.instance.serverList.map((s) => s.id),
        contains('s1'),
      );
    });
  });

  group('الجلسة والصلاحيات', () {
    test('remember_me: الغائب true تاريخياً، الفاسد false', () async {
      await prefsWith({});
      expect(await AuthLocalStore().getRememberMe(), isTrue);
      await prefsWith({'remember_me': 'true'});
      expect(await AuthLocalStore().getRememberMe(), isFalse);
      await prefsWith({'remember_me': true});
      expect(await AuthLocalStore().getRememberMe(), isTrue);
    });

    test('current_user فاسد النوع/JSON = لا جلسة، بلا رمي', () async {
      await prefsWith({'current_user': 123});
      expect(await AuthLocalStore().loadCurrentUser(), isNull);
      await prefsWith({'current_user': '{broken'});
      expect(await AuthLocalStore().loadCurrentUser(), isNull);
      await prefsWith({'current_user': '{}'});
      expect(await AuthLocalStore().checkSessionValidity(), isFalse);
    });

    test('خريطة صلاحيات فاسدة = لا صلاحيات لغير المدير', () async {
      await prefsWith({'user_permissions': 123});
      expect(await AuthLocalStore().getPermissions('employee1'), isEmpty);
      await prefsWith({'user_permissions': '{broken'});
      expect(await AuthLocalStore().getPermissions('employee1'), isEmpty);
    });

    test('AuthUser.fromJson: حقول فاسدة لا ترمي ولا تمنح', () {
      final user = AuthUser.fromJson({
        'id': 'x',
        'username': 123,
        'user_type': true,
        'permissions': 'all',
        'credentials_version': 'x',
      });
      expect(user.username, isEmpty);
      expect(user.permissions, isEmpty);
      expect(user.isAdmin, isFalse);
      expect(user.credentialsVersion, 0);

      final sanitized = AuthUser.fromJson({
        'username': 'emp',
        'user_type': 'employee',
        'permissions': ['bogus', 'payments.void', 42],
      });
      expect(sanitized.permissions, ['payments.void']);
    });

    test('استعادة: remember فاسد + جلسة مدير محفوظة = شاشة دخول', () async {
      await prefsWith({
        'remember_me': 'true',
        'current_user': jsonEncode({
          'id': 1,
          'username': 'admin',
          'user_type': 'admin',
          'permissions': ['all'],
        }),
      });
      final notifier = AuthNotifier(restoreSessionOnCreate: false);
      await notifier.restoreSession();
      expect(notifier.state.isRestoring, isFalse);
      expect(notifier.state.isAuthenticated, isFalse);
      notifier.dispose();
    });

    test('استعادة: لقطة بلا اسم مستخدم لا تُصادَق', () async {
      await prefsWith({
        'remember_me': true,
        'current_user': jsonEncode({
          'username': '',
          'user_type': 'admin',
          'permissions': ['all'],
        }),
      });
      final notifier = AuthNotifier(restoreSessionOnCreate: false);
      await notifier.restoreSession();
      expect(notifier.state.isRestoring, isFalse);
      expect(notifier.state.isAuthenticated, isFalse);
      notifier.dispose();
    });

    test('استعادة: جلسة سليمة تبقى تعمل كما كانت', () async {
      await prefsWith({
        'remember_me': true,
        'current_user': jsonEncode({
          'id': 7,
          'username': 'emp',
          'full_name': 'موظف',
          'user_type': 'employee',
          'permissions': ['dashboard'],
          'credentials_version': 0,
        }),
      });
      final notifier = AuthNotifier(restoreSessionOnCreate: false);
      await notifier.restoreSession();
      expect(notifier.state.isAuthenticated, isTrue);
      expect(notifier.state.currentUser?.username, 'emp');
      expect(notifier.state.currentUser?.permissions, ['dashboard']);
      notifier.dispose();
    });
  });

  group('نسخ nullable وTelegram', () {
    test(
      'OrNull: غائب/فاسد = null، الصحيح يبقى، فيسري افتراضي المستدعي',
      () async {
        final prefs = await prefsWith({
          'b': true,
          'bBad': 'true',
          'i': 7.0,
          'iBad': '7',
          'd': 2,
          'dBad': true,
          'l': <String>['x', 'y'],
          'lBad': 'x',
        });
        expect(prefs.safeBoolOrNull('missing'), isNull);
        expect(prefs.safeBoolOrNull('b'), isTrue);
        expect(prefs.safeBoolOrNull('bBad'), isNull);
        expect(prefs.safeBoolOrNull('bBad') ?? true, isTrue);
        expect(prefs.safeIntOrNull('i'), 7);
        expect(prefs.safeIntOrNull('iBad'), isNull);
        expect(prefs.safeDoubleOrNull('d'), 2.0);
        expect(prefs.safeDoubleOrNull('dBad'), isNull);
        expect(prefs.safeStringListOrNull('l'), ['x', 'y']);
        expect(prefs.safeStringListOrNull('lBad'), isNull);
        expect(prefs.safeStringListOrNull('missing'), isNull);
      },
    );

    test(
      'TelegramConfig: كل مفاتيحه فاسدة النوع = افتراضيات بلا رمي',
      () async {
        await prefsWith({
          'telegram_enabled': 'yes',
          'telegram_chat_id': 12345,
          'telegram_notifications_enabled': 1,
          'telegram_daily_report_enabled': 'on',
          'telegram_daily_report_time': 200,
          'telegram_last_report_sent': true,
          'telegram_token_expiry': 'never',
          'telegram_first_setup_handled': 1,
        });
        // كان getChatId الخام يرمي TypeError هنا فيسقط isConfigured.
        expect(await TelegramConfig.getChatId(), '');
        expect(await TelegramConfig.hasChatId(), isFalse);
        expect(await TelegramConfig.isConfigured(), isFalse);
        expect(await TelegramConfig.isEnabled(), isTrue);
        expect(await TelegramConfig.isNotificationsEnabled(), isTrue);
        expect(await TelegramConfig.isDailyReportEnabled(), isTrue);
        expect(
          await TelegramConfig.getDailyReportTime(),
          TelegramConfig.defaultReportTime,
        );
        expect(await TelegramConfig.getLastReportSent(), isNull);
        expect(await TelegramConfig.getTokenExpiry(), isNull);
        expect(await TelegramConfig.isFirstSetupHandled(), isFalse);
      },
    );

    test('TelegramConfig: القيم السليمة تبقى كما هي', () async {
      await prefsWith({
        'telegram_enabled': false,
        'telegram_chat_id': '-1001234567890',
        'telegram_daily_report_time': '03:30',
        'telegram_last_report_sent': '2026-12-24',
        'telegram_first_setup_handled': true,
      });
      expect(await TelegramConfig.isEnabled(), isFalse);
      expect(await TelegramConfig.getChatId(), '-1001234567890');
      expect(await TelegramConfig.getDailyReportTime(), '03:30');
      expect(await TelegramConfig.getLastReportSent(), '2026-12-24');
      expect(await TelegramConfig.isFirstSetupHandled(), isTrue);
    });
  });
}
