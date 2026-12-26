import 'dart:convert';

import 'package:drift/native.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:marina_hotel_mobile/services/local_db.dart';
import 'package:marina_hotel_mobile/services/night_audit_service.dart';
import 'package:marina_hotel_mobile/services/telegram/telegram_config.dart';
import 'package:marina_hotel_mobile/services/telegram/telegram_config_sync_service.dart';
import 'package:marina_hotel_mobile/services/telegram/telegram_report_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

TelegramDailyReportData sampleData() {
  return const TelegramDailyReportData(
    reportDate: '2026-12-24',
    totalRooms: 12,
    occupiedRooms: 8,
    availableRooms: 3,
    cleaningRooms: 0,
    maintenanceRooms: 1,
    occupancyRate: 66.9,
    newBookingsToday: 4,
    checkInsToday: 3,
    checkOutsToday: 2,
    activeBookings: 8,
    todayRevenue: 45000,
    todayExpenses: 17700,
    netProfit: 27300,
    unsettledDebts: 2,
    alerts: [
      '💳 ديون غير مسددة: 2 دين بمبلغ 6,500 ريال',
      '🔧 1 غرف تحت الصيانة',
    ],
    paymentsCount: 9,
    expensesCount: 5,
    salaryExpenses: 12000,
    salaryExpensesCount: 3,
    activeBookingsRemaining: 31000,
    activeBookingsWithBalanceCount: 5,
    guestCreditBalance: 4000,
    guestCreditBookingsCount: 1,
    unsettledDebtsAmount: 6500,
    alertCount: 2,
  );
}

void main() {
  group('Telegram/NightAudit report message', () {
    test('ملخص تنفيذي أولاً ثم كل الأقسام بأرقام متطابقة', () {
      final message = TelegramReportService.buildReportMessage(sampleData());

      final executive = message.indexOf('ملخص تنفيذي');
      final rooms = message.indexOf('حالة الغرف');
      final movement = message.indexOf('حركة الحجوزات');
      final financial = message.indexOf('ملخص مالي');
      final balances = message.indexOf('ملخص الأرصدة');
      final transactions = message.indexOf('معاملات اليوم');
      final alerts = message.indexOf('⚠️ <b>تنبيهات</b>');
      expect(executive, greaterThanOrEqualTo(0));
      expect(executive < rooms, isTrue);
      expect(rooms < movement, isTrue);
      expect(movement < financial, isTrue);
      expect(financial < balances, isTrue);
      expect(balances < transactions, isTrue);
      expect(transactions < alerts, isTrue);

      // ملخص تنفيذي: إشغال كامل بلا كسر، صافي، نشطة، حالة التنبيهات.
      expect(message, contains('الإشغال: 66% (8 من 12 غرفة)'));
      expect(message, contains('صافي اليوم: 27,300 ريال'));
      expect(message, contains('حجوزات نشطة: 8'));
      expect(message, contains('التنبيهات: 2 تنبيه'));

      // مالي باليوم الفندقي مع الأعداد وتفصيل الرواتب دون ازدواج:
      // 12,000 رواتب + 5,700 أخرى = 17,700 إجمالي المصروفات.
      expect(message, contains('الإيرادات: 45,000 ريال (عدد الدفعات: 9)'));
      expect(message, contains('المصروفات: 17,700 ريال (عدد المصروفات: 5)'));
      expect(message, contains('منها رواتب نقدية: 12,000 ريال (عددها: 3)'));
      expect(message, contains('مصروفات أخرى: 5,700 ريال (عددها: 2)'));
      expect(message, contains('الصافي: 27,300 ريال'));

      // أرصدة ومعاملات.
      expect(
        message,
        contains('متبقي الحجوزات النشطة: 31,000 ريال (5 حجز)'),
      );
      expect(message, contains('رصيد دائن للنزلاء: 4,000 ريال (1 حجز)'));
      expect(message, contains('ديون غير مسددة: 6,500 ريال (2 دين)'));
      expect(message, contains('إجمالي الحركات المالية: 14'));
    });

    test('ريالات كاملة بأرقام إنجليزية: لا دولار ولا كسور ولا أرقام عربية', () {
      final message = TelegramReportService.buildReportMessage(sampleData());
      expect(message, isNot(contains(String.fromCharCode(36))));
      expect(RegExp(r'\d+\.\d+').hasMatch(message), isFalse);
      expect(RegExp('[٠-٩]').hasMatch(message), isFalse);
      expect(message, contains('ريال'));
    });

    test('NightAudit يعرض نفس الملخصات والأرقام بعنوان إقفال', () {
      final night = NightAuditData.fromTelegramReport(sampleData());
      final message = NightAuditService.buildReportMessage(night);
      expect(message, contains('إقفال اليوم — Marina Hotel'));
      expect(message, contains('ملخص تنفيذي'));
      expect(message, contains('صافي اليوم: 27,300 ريال'));
      expect(message, contains('منها رواتب نقدية: 12,000 ريال'));
      expect(message, contains('ديون غير مسددة: 6,500 ريال (2 دين)'));
      expect(message, contains('تم إقفال اليوم'));
      expect(RegExp(r'\d+\.\d+').hasMatch(message), isFalse);
      // التحويل العكسي يحفظ الأرقام.
      final back = night.toTelegramReport();
      expect(back.todayRevenue, 45000);
      expect(back.salaryExpenses, 12000);
      expect(back.unsettledDebtsAmount, 6500);
      expect(back.effectiveAlertCount, 2);
    });

    test('بلا تنبيهات تظهر الحالة صراحة في الملخص والقسم', () {
      const data = TelegramDailyReportData(
        reportDate: '2026-12-24',
        totalRooms: 0,
        occupiedRooms: 0,
        availableRooms: 0,
        cleaningRooms: 0,
        maintenanceRooms: 0,
        occupancyRate: 0,
        newBookingsToday: 0,
        checkInsToday: 0,
        checkOutsToday: 0,
        activeBookings: 0,
        todayRevenue: 0,
        todayExpenses: 0,
        netProfit: 0,
        unsettledDebts: 0,
        alerts: [],
      );
      final message = TelegramReportService.buildReportMessage(data);
      expect(message, contains('التنبيهات: لا تنبيهات'));
      expect(message, contains('✅ لا تنبيهات'));
      expect(message, contains('الإشغال: 0% (0 من 0 غرفة)'));
    });
  });

  group('gatherDailyReportData — تجميع SQL باليوم الفندقي', () {
    late AppDatabase db;

    setUp(() {
      db = AppDatabase.forTesting(NativeDatabase.memory());
    });

    tearDown(() async {
      await db.close();
    });

    Future<void> seed() async {
      final createdInDay =
          DateTime.utc(2026, 12, 24, 12).millisecondsSinceEpoch ~/ 1000;
      final createdBefore =
          DateTime.utc(2026, 12, 20, 12).millisecondsSinceEpoch ~/ 1000;

      for (final (number, status) in [
        ('101', 'مشغولة'),
        ('102', 'شاغرة'),
        ('103', 'صيانة'),
        ('104', 'تنظيف'),
      ]) {
        await db.customStatement(
          'INSERT INTO rooms (room_number, type, price, status, '
          'local_uuid, created_at, updated_at, last_modified) '
          'VALUES (?, ?, ?, ?, ?, ?, ?, ?)',
          [number, 'مزدوجة', 10000, status, 'room-$number', 1, 1, 1],
        );
      }

      Future<void> booking({
        required String uuid,
        required String room,
        required String status,
        required String checkin,
        required double remaining,
        required int createdAt,
        String? hotelDayCheckin,
        String? checkout,
        String? actualCheckout,
        String? hotelDayCheckout,
      }) {
        return db.customStatement(
          'INSERT INTO bookings (room_number, guest_name, guest_phone, '
          'guest_nationality, checkin_date, checkout_date, '
          'actual_checkout, status, remaining_balance_cached, '
          'hotel_day_checkin, hotel_day_checkout, local_uuid, '
          'created_at, updated_at, last_modified) '
          'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
          [
            room,
            'نزيل $uuid',
            '700000000',
            'يمني',
            checkin,
            checkout,
            actualCheckout,
            status,
            remaining,
            hotelDayCheckin,
            hotelDayCheckout,
            uuid,
            createdAt,
            createdAt,
            createdAt,
          ],
        );
      }

      // نشط متأخر، دخل اليوم الفندقي، عليه متبقي.
      await booking(
        uuid: 'b1',
        room: '101',
        status: 'نشط',
        checkin: '2026-12-24T15:00:00',
        hotelDayCheckin: '2026-12-24',
        checkout: '2026-12-23T12:00:00',
        hotelDayCheckout: '2026-12-23',
        remaining: 5000,
        createdAt: createdInDay,
      );
      // نشط برصيد دائن.
      await booking(
        uuid: 'b2',
        room: '102',
        status: 'نشط',
        checkin: '2026-12-20T15:00:00',
        hotelDayCheckin: '2026-12-20',
        checkout: '2026-12-28T12:00:00',
        hotelDayCheckout: '2026-12-28',
        remaining: -2000,
        createdAt: createdBefore,
      );
      // غادر صباح 25 قبل 14:01 = يوم فندقي 24.
      await booking(
        uuid: 'b3',
        room: '104',
        status: 'مغادرة',
        checkin: '2026-12-22T15:00:00',
        hotelDayCheckin: '2026-12-22',
        checkout: '2026-12-25T10:00:00',
        actualCheckout: '2026-12-25T10:00:00',
        hotelDayCheckout: '2026-12-24',
        remaining: 0,
        createdAt: createdBefore,
      );

      Future<void> payment(
        String uuid,
        double amount,
        String date,
        String? hotelDayKey, {
        int voided = 0,
        int pending = 0,
      }) {
        return db.customStatement(
          'INSERT INTO payments (amount, payment_date, payment_method, '
          'revenue_type, hotel_day_key, is_voided, is_pending_balance, '
          'local_uuid, created_at, updated_at, last_modified) '
          'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
          [
            amount,
            date,
            'نقدي',
            'إيجار',
            hotelDayKey,
            voided,
            pending,
            uuid,
            1,
            1,
            1,
          ],
        );
      }

      await payment('p1', 10000, '2026-12-24T16:00:00', '2026-12-24');
      // بلا مفتاح: فجر 25 ينتمي لليوم الفندقي 24.
      await payment('p2', 3000, '2026-12-25T01:00:00', null);
      await payment('p3', 999, '2026-12-24T16:00:00', '2026-12-24', voided: 1);
      await payment(
        'p4',
        888,
        '2026-12-24T16:00:00',
        '2026-12-24',
        pending: 1,
      );
      await payment('p5', 777, '2026-12-23T16:00:00', '2026-12-23');

      Future<void> expense(
        String uuid,
        String type,
        String? kind,
        double amount,
        String date,
        String? hotelDayKey,
      ) {
        return db.customStatement(
          'INSERT INTO expenses (expense_type, expense_kind, description, '
          'amount, date, hotel_day_key, local_uuid, created_at, '
          'updated_at, last_modified) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
          [type, kind, 'مصروف $uuid', amount, date, hotelDayKey, uuid, 1, 1, 1],
        );
      }

      await expense(
        'e1',
        'رواتب',
        'salary_withdrawal',
        4000,
        '2026-12-24T16:00:00',
        '2026-12-24',
      );
      await expense(
        'e2',
        'سلفة',
        'salary_advance',
        1000,
        '2026-12-24T17:00:00',
        '2026-12-24',
      );
      // قسط سلفة غير نقدي: خارج الصافي النقدي كله (مطابقة Kotlin)،
      // ويظهر في قسم التسويات المستبعدة فقط.
      await expense(
        'e3',
        'خصم من الراتب',
        'salary_installment',
        500,
        '2026-12-24T18:00:00',
        '2026-12-24',
      );
      await expense(
        'e4',
        'مشتريات',
        'normal',
        1500,
        '2026-12-24T19:00:00',
        '2026-12-24',
      );
      // قديم بلا expense_kind: سلفة فجر 25 = يوم فندقي 24 وراتب نقدي.
      await expense('e5', 'سلفة', null, 700, '2026-12-25T02:00:00', null);

      Future<void> debt(String uuid, double remaining, int settled) {
        return db.customStatement(
          'INSERT INTO debts (guest_name, checkin_date, checkout_date, '
          'total_amount, paid_amount, remaining_amount, payment_date, '
          'is_settled, local_uuid, created_at, updated_at, last_modified) '
          'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
          [
            'مدين $uuid',
            '2026-12-20',
            '2026-12-22',
            remaining,
            0,
            remaining,
            '2026-12-22',
            settled,
            uuid,
            1,
            1,
            1,
          ],
        );
      }

      await debt('d1', 2500, 0);
      await debt('d2', 0, 0);
      await debt('d3', 900, 1);
    }

    test('أرقام اليوم الفندقي والرواتب والأرصدة والتنبيهات', () async {
      await seed();
      final data = await TelegramReportService.gatherDailyReportData(
        db: db,
        hotelDayKey: '2026-12-24',
      );
      expect(data, isNotNull);
      final d = data!;
      expect(d.totalRooms, 4);
      expect(d.occupiedRooms, 1);
      expect(d.maintenanceRooms, 1);
      expect(d.newBookingsToday, 1);
      expect(d.checkInsToday, 1);
      expect(d.checkOutsToday, 1);
      expect(d.activeBookings, 2);
      expect(d.todayRevenue, 13000);
      expect(d.paymentsCount, 2);
      expect(d.todayExpenses, 7200);
      expect(d.expensesCount, 4);
      expect(d.salaryExpenses, 5700);
      expect(d.salaryExpensesCount, 3);
      expect(d.otherExpenses, 1500);
      expect(d.otherExpensesCount, 1);
      expect(d.nonCashSalaryAdjustments, 500);
      expect(d.nonCashSalaryAdjustmentCount, 1);
      expect(d.netProfit, 5800);
      // الأرصدة بإعادة حساب المحرك لا الكاش المزروع: غرفة 101
      // ليلة 10,000 و102 خمس ليالٍ 50,000 بلا مدفوعات مرتبطة.
      expect(d.activeBookingsRemaining, 60000);
      expect(d.activeBookingsWithBalanceCount, 2);
      expect(d.guestCreditBalance, 0);
      expect(d.guestCreditBookingsCount, 0);
      expect(d.unsettledDebts, 1);
      expect(d.unsettledDebtsAmount, 2500);
      expect(d.overdueBookings, 1);
      // متأخر + ديون + صيانة.
      expect(d.effectiveAlertCount, 3);
      expect(d.alerts.join('\n'), contains('تأخير مغادرة — غرفة 101'));

      final night = NightAuditData.fromTelegramReport(d);
      expect(night.totalIncome, d.todayRevenue);
      expect(night.pendingBalances, 2500);
      expect(night.salaryExpenses, 5700);
    });
  });

  group('Telegram first setup', () {
    test('تحقق شكلي خفيف من التوكن وChat ID', () {
      // قيم وهمية للاختبار فقط — ليست بيانات حقيقية.
      expect(
        TelegramConfig.isValidBotToken(
          '123456789:AAEabcdefghijklmnopqrstuvwxyz0123',
        ),
        isTrue,
      );
      expect(TelegramConfig.isValidBotToken(''), isFalse);
      expect(TelegramConfig.isValidBotToken('not-a-token'), isFalse);
      expect(TelegramConfig.isValidBotToken('123:short'), isFalse);

      expect(TelegramConfig.isValidChatId('123456789'), isTrue);
      expect(TelegramConfig.isValidChatId('-1001234567890'), isTrue);
      expect(TelegramConfig.isValidChatId('@marina_hotel'), isTrue);
      expect(TelegramConfig.isValidChatId(''), isFalse);
      expect(TelegramConfig.isValidChatId('abc'), isFalse);
      expect(TelegramConfig.isValidChatId('12'), isFalse);
    });

    test('يظهر فقط إن لم يُعدّ ولم يُتخطَّ سابقاً', () {
      expect(
        TelegramConfig.shouldShowFirstSetup(
          isConfigured: false,
          setupHandled: false,
        ),
        isTrue,
      );
      expect(
        TelegramConfig.shouldShowFirstSetup(
          isConfigured: false,
          setupHandled: true,
        ),
        isFalse,
      );
      expect(
        TelegramConfig.shouldShowFirstSetup(
          isConfigured: true,
          setupHandled: false,
        ),
        isFalse,
      );
      expect(
        TelegramConfig.shouldShowFirstSetup(
          isConfigured: true,
          setupHandled: true,
        ),
        isFalse,
      );
    });
  });
  group('TelegramConfigSyncService — مسار محمي منفصل', () {
    // قيم وهمية للاختبار فقط — ليست بيانات حقيقية.
    const dummyToken = '123456789:AAEabcdefghijklmnopqrstuvwxyz0123';
    const dummyChatId = '123456789';

    setUp(() {
      SharedPreferences.setMockInitialValues({});
      FlutterSecureStorage.setMockInitialValues({});
    });

    TelegramConfigSyncService serviceWith(MockClient client) {
      return TelegramConfigSyncService(
        client: client,
        tokenProvider: () async => 'dummy-sync-jwt',
        baseUrlProvider: () => 'https://worker.example',
        tokenWait: Duration.zero,
      );
    }

    test('يجلب لكل الأدوار مرة واحدة ويحفظ محلياً آمناً', () async {
      var requests = 0;
      final client = MockClient((request) async {
        requests++;
        expect(request.method, 'GET');
        expect(request.url.path, '/api/telegram-config');
        expect(request.headers['Authorization'], 'Bearer dummy-sync-jwt');
        return http.Response(
          jsonEncode({
            'configured': true,
            'botToken': dummyToken,
            'chatId': dummyChatId,
          }),
          200,
        );
      });
      final service = serviceWith(client);

      // موظف (غير مدير) يجلب أيضاً ليعمل الإرسال تلقائياً.
      final first = await service.fetchOnce(
        accountKey: 'employee-1',
        isManager: false,
      );
      expect(first, TelegramConfigSyncResult.fetched);
      expect(await TelegramConfig.isConfigured(), isTrue);
      expect(await TelegramConfig.isEnabled(), isTrue);
      expect(await TelegramConfig.isFirstSetupHandled(), isTrue);

      final second = await service.fetchOnce(
        accountKey: 'employee-1',
        isManager: false,
      );
      expect(second, TelegramConfigSyncResult.alreadyDone);
      expect(requests, 1);
    });

    test('غياب الإعداد الخادمي لا يختم العلامة ويعاد لاحقاً', () async {
      var requests = 0;
      final client = MockClient((request) async {
        requests++;
        return http.Response(jsonEncode({'configured': false}), 200);
      });
      final service = serviceWith(client);
      expect(
        await service.fetchOnce(accountKey: 'manager-1', isManager: true),
        TelegramConfigSyncResult.notConfigured,
      );
      expect(
        await service.fetchOnce(accountKey: 'manager-1', isManager: true),
        TelegramConfigSyncResult.notConfigured,
      );
      expect(requests, 2);
      expect(await TelegramConfig.isConfigured(), isFalse);
    });

    test('فشل الشبكة يعيد المحاولة لاحقاً دون ختم', () async {
      var requests = 0;
      final client = MockClient((request) async {
        requests++;
        throw http.ClientException('offline');
      });
      final service = serviceWith(client);
      expect(
        await service.fetchOnce(accountKey: 'employee-2', isManager: false),
        TelegramConfigSyncResult.retryLater,
      );
      expect(
        await service.fetchOnce(accountKey: 'employee-2', isManager: false),
        TelegramConfigSyncResult.retryLater,
      );
      expect(requests, 2);
    });

    test('حفظ المدير محلياً يرفع PUT ثم حذف DELETE يمسح محلياً', () async {
      final methods = <String>[];
      final client = MockClient((request) async {
        methods.add(request.method);
        expect(request.url.path, '/api/telegram-config');
        if (request.method == 'PUT') {
          final body = jsonDecode(request.body) as Map<String, dynamic>;
          expect(body['botToken'], dummyToken);
          expect(body['chatId'], dummyChatId);
          return http.Response(jsonEncode({'configured': true}), 200);
        }
        return http.Response(jsonEncode({'configured': false}), 200);
      });
      final service = serviceWith(client);

      await TelegramConfig.saveFirstSetup(
        botToken: dummyToken,
        chatId: dummyChatId,
      );
      expect(await service.uploadLocalConfig(accountKey: 'manager-1'), isTrue);
      expect(
        await service.fetchOnce(accountKey: 'manager-1', isManager: true),
        TelegramConfigSyncResult.alreadyDone,
      );

      expect(await service.deleteConfig(accountKey: 'manager-1'), isTrue);
      expect(await TelegramConfig.isConfigured(), isFalse);
      expect(methods, ['PUT', 'DELETE']);
    });

    test('رفع فاشل يبقى معلّقاً ويعاد للمدير في جلب لاحق', () async {
      var putAttempts = 0;
      final client = MockClient((request) async {
        if (request.method == 'PUT') {
          putAttempts++;
          if (putAttempts == 1) throw http.ClientException('offline');
          return http.Response(jsonEncode({'configured': true}), 200);
        }
        return http.Response(jsonEncode({'configured': false}), 200);
      });
      final service = serviceWith(client);
      await TelegramConfig.saveFirstSetup(
        botToken: dummyToken,
        chatId: dummyChatId,
      );
      expect(await service.uploadLocalConfig(accountKey: 'manager-1'), isFalse);
      expect(await TelegramConfig.isConfigured(), isTrue);
      expect(
        await service.fetchOnce(accountKey: 'manager-1', isManager: true),
        TelegramConfigSyncResult.uploadedPending,
      );
      expect(putAttempts, 2);
    });
  });
}
