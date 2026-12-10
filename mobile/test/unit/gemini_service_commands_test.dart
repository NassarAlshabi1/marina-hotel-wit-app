// اختبارات GeminiService — أوامر AI والتقارير عبر قاعدة ملف حقيقية.
//
// الاستراتيجية: يُخدع path_provider ليعيد مجلداً مؤقتاً، فينشئ
// DatabaseManager.instance قاعدة ملف حقيقية، ثم تُنفَّذ جميع فروع
// executeCommand (أوامر أسعار/حجوزات/ديون/مصروفات/تقارير) على بيانات مزروعة.
// هذا يغطي الجزء الأكبر من gemini_service.dart دون أي شبكة أو Firebase.
import 'dart:io';

import 'package:drift/drift.dart' as d;
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

import 'package:marina_hotel_mobile/services/gemini_service.dart';
import 'package:marina_hotel_mobile/services/local_db.dart';
import 'package:marina_hotel_mobile/services/payment_session_context.dart';

class _TempPathProvider extends PathProviderPlatform {
  final String root;
  _TempPathProvider(this.root);

  @override
  Future<String?> getApplicationDocumentsPath() async => root;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;
  late PathProviderPlatform originalPlatform;
  late AppDatabase db;
  final svc = GeminiService.instance;

  Future<void> seedRoom({
    required String number,
    required String status,
    String type = 'double',
    double price = 10000,
  }) async {
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    await db
        .into(db.rooms)
        .insert(
          RoomsCompanion.insert(
            localUuid: 'room-$number',
            createdAt: nowMs,
            updatedAt: nowMs,
            lastModified: nowMs,
            roomNumber: number,
            type: type,
            price: price,
            status: status,
          ),
        );
  }

  Future<void> seedActiveBooking({
    required String roomNumber,
    required String guestName,
  }) async {
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final today = DateTime.now().toIso8601String().split('T')[0];
    await db
        .into(db.bookings)
        .insert(
          BookingsCompanion.insert(
            localUuid: 'booking-$roomNumber-$guestName',
            createdAt: nowMs,
            updatedAt: nowMs,
            lastModified: nowMs,
            guestPhone: '777123456',
            guestNationality: 'يمني',
            roomNumber: roomNumber,
            guestName: guestName,
            checkinDate: today,
            status: 'checked_in',
            expectedNights: const d.Value(3),
            calculatedNights: const d.Value(3),
          ),
        );
  }

  setUpAll(() async {
    tempDir = Directory.systemTemp.createTempSync('gemini');
    originalPlatform = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _TempPathProvider(tempDir.path);

    // جلسة مستخدم نشطة مطلوبة لتسجيل الدفعات عبر PaymentsRepository
    PaymentSessionContext.start(
      userId: 1,
      userName: 'admin',
      sessionUuid: 'test-session-uuid',
    );

    db = DatabaseManager.instance;

    // غرف بحالات مختلفة
    await seedRoom(number: '101', status: 'occupied');
    await seedRoom(number: '102', status: 'available');
    await seedRoom(number: '103', status: 'maintenance');
    await seedRoom(number: '104', status: 'cleaning', type: 'suite');
    await seedRoom(number: '105', status: 'occupied', type: 'suite');
    // حجوزات نشطة على 101 و 105
    await seedActiveBooking(roomNumber: '101', guestName: 'محمد علي');
    await seedActiveBooking(roomNumber: '105', guestName: 'أحمد سعيد');

    // دين غير مسدد
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final today = DateTime.now().toIso8601String().split('T')[0];
    await db
        .into(db.debts)
        .insert(
          DebtsCompanion.insert(
            localUuid: 'debt-1',
            createdAt: nowMs,
            updatedAt: nowMs,
            lastModified: nowMs,
            guestName: 'محمد علي',
            checkinDate: today,
            checkoutDate: today,
            totalAmount: 50000,
            paidAmount: 10000,
            remainingAmount: 40000,
            paymentDate: today,
            isSettled: const d.Value(0),
          ),
        );

    // موظف لتقرير الرواتب
    await db
        .into(db.employees)
        .insert(
          EmployeesCompanion.insert(
            localUuid: 'emp-1',
            createdAt: nowMs,
            updatedAt: nowMs,
            lastModified: nowMs,
            name: 'موظف تجريبي',
            basicSalary: 100000,
            status: 'active',
          ),
        );
  });

  tearDownAll(() async {
    PaymentSessionContext.clear();
    await DatabaseManager.close();
    PathProviderPlatform.instance = originalPlatform;
    tempDir.deleteSync(recursive: true);
  });

  group('أوامر الأسعار', () {
    test('AiQueryCommand يعيد الوصف كما هو', () async {
      final result = await svc.executeCommand(
        const AiQueryCommand(description: 'استفسار فقط'),
      );
      expect(result, contains('استفسار فقط'));
    });

    test('تحديث سعر غرفة غير موجودة', () async {
      final result = await svc.executeCommand(
        const AiUpdateRoomPriceCommand(
          roomNumber: '999',
          newPrice: 15000,
          description: 'تغيير سعر',
        ),
      );
      expect(result, contains('غير موجودة'));
    });

    test('تحديث سعر غرفة متاحة ينجح', () async {
      final result = await svc.executeCommand(
        const AiUpdateRoomPriceCommand(
          roomNumber: '102',
          newPrice: 15000,
          description: 'تغيير سعر',
          reason: 'موسم',
        ),
      );
      expect(result, contains('سعر الغرفة 102'));
      expect(result, contains('15000'));
    });

    test('تعديل جماعي بنسبة لنوع معين', () async {
      final result = await svc.executeCommand(
        const AiBulkPriceAdjustCommand(
          mode: 'percent_increase',
          value: 10,
          roomType: 'double',
          description: 'زيادة 10%',
        ),
      );
      expect(result, isNotEmpty);
    });

    test('تعديل جماعي بمبلغ ثابت لجميع الغرف', () async {
      final result = await svc.executeCommand(
        const AiBulkPriceAdjustCommand(
          mode: 'fixed_decrease',
          value: 500,
          description: 'تخفيض 500',
        ),
      );
      expect(result, isNotEmpty);
    });

    test('خصم على حجز نشط ينجح', () async {
      final result = await svc.executeCommand(
        const AiBookingDiscountCommand(
          roomNumber: '101',
          discountAmount: 2000,
          discountType: 'total',
          description: 'خصم',
          reason: 'خصم ولاء',
        ),
      );
      expect(result, isNotEmpty);
    });

    test('خصم لغرفة بلا حجز نشط', () async {
      final result = await svc.executeCommand(
        const AiBookingDiscountCommand(
          roomNumber: '102',
          discountAmount: 2000,
          discountType: 'total',
          description: 'خصم',
        ),
      );
      expect(result, contains('لا يوجد حجز نشط'));
    });
  });

  group('أوامر الغرف والحجوزات', () {
    test('تغيير حالة غرفة موجودة', () async {
      final result = await svc.executeCommand(
        const AiUpdateRoomStatusCommand(
          roomNumber: '104',
          newStatus: 'cleaning',
          description: 'حالة',
        ),
      );
      expect(result, isNotEmpty);
    });

    test('تغيير حالة غرفة غير موجودة', () async {
      final result = await svc.executeCommand(
        const AiUpdateRoomStatusCommand(
          roomNumber: '999',
          newStatus: 'cleaning',
          description: 'حالة',
        ),
      );
      expect(result, contains('غير موجودة'));
    });

    test('تسجيل دفعة لحجز نشط', () async {
      final result = await svc.executeCommand(
        const AiAddPaymentCommand(
          roomNumber: '101',
          amount: 30000,
          description: 'دفعة',
          notes: 'دفعة أولى',
        ),
      );
      expect(result, contains('تم تسجيل دفعة'));
    });

    test('تسجيل دفعة لغرفة بلا حجز نشط', () async {
      final result = await svc.executeCommand(
        const AiAddPaymentCommand(
          roomNumber: '102',
          amount: 30000,
          description: 'دفعة',
        ),
      );
      expect(result, contains('لا يوجد حجز نشط'));
    });

    test('إضافة مصروف', () async {
      final result = await svc.executeCommand(
        const AiAddExpenseCommand(
          expenseType: 'كهرباء',
          amount: 15000,
          desc: 'فاتورة كهرباء',
          description: 'مصروف',
        ),
      );
      expect(result, contains('تم إضافة مصروف'));
    });

    test('إصلاح مدفوعات حجز نشط', () async {
      final result = await svc.executeCommand(
        const AiFixPaymentsCommand(roomNumber: '101', description: 'إصلاح'),
      );
      expect(result, isNotEmpty);
    });

    test('إصلاح مدفوعات لغرفة بلا حجز', () async {
      final result = await svc.executeCommand(
        const AiFixPaymentsCommand(roomNumber: '999', description: 'إصلاح'),
      );
      expect(result, contains('لا يوجد حجز نشط'));
    });

    test('تسجيل خروج حجز نشط (غرفة 105)', () async {
      final result = await svc.executeCommand(
        const AiCheckoutCommand(roomNumber: '105', description: 'خروج'),
      );
      expect(result, isNotEmpty);
    });

    test('تسجيل خروج لغرفة بلا حجز', () async {
      final result = await svc.executeCommand(
        const AiCheckoutCommand(roomNumber: '999', description: 'خروج'),
      );
      expect(result, contains('لا يوجد حجز نشط'));
    });

    test('حجز جديد لغرفة متاحة ينجح', () async {
      final today = DateTime.now().toIso8601String().split('T')[0];
      final result = await svc.executeCommand(
        AiAddBookingCommand(
          roomNumber: '102',
          guestName: 'ضيف جديد',
          guestPhone: '777000111',
          guestNationality: 'يمني',
          checkinDate: today,
          expectedNights: 2,
          price: 12000,
          description: 'حجز',
        ),
      );
      expect(result, contains('تم حجز الغرفة 102'));
    });

    test('حجز لغرفة غير متاحة يُرفض', () async {
      final today = DateTime.now().toIso8601String().split('T')[0];
      final result = await svc.executeCommand(
        AiAddBookingCommand(
          roomNumber: '103',
          guestName: 'ضيف',
          guestPhone: '',
          guestNationality: '',
          checkinDate: today,
          expectedNights: 1,
          description: 'حجز',
        ),
      );
      expect(result, contains('غير متاحة'));
    });

    test('حجز لغرفة غير موجودة', () async {
      final today = DateTime.now().toIso8601String().split('T')[0];
      final result = await svc.executeCommand(
        AiAddBookingCommand(
          roomNumber: '999',
          guestName: 'ضيف',
          guestPhone: '',
          guestNationality: '',
          checkinDate: today,
          expectedNights: 1,
          description: 'حجز',
        ),
      );
      expect(result, contains('غير موجودة'));
    });

    test('تحديث بيانات ضيف في حجز نشط', () async {
      final result = await svc.executeCommand(
        const AiUpdateBookingGuestCommand(
          roomNumber: '101',
          guestName: 'محمد علي حسن',
          guestPhone: '777999888',
          description: 'تحديث ضيف',
        ),
      );
      expect(result, contains('تم تحديث بيانات الغرفة 101'));
    });

    test('تحديث ضيف لغرفة بلا حجز نشط', () async {
      final result = await svc.executeCommand(
        const AiUpdateBookingGuestCommand(
          roomNumber: '999',
          guestName: 'لا أحد',
          description: 'تحديث ضيف',
        ),
      );
      expect(result, contains('لا يوجد حجز نشط'));
    });

    test('أمر بلا إجراء', () async {
      final result = await svc.executeCommand(
        const AiNoActionCommand(description: 'لا شيء'),
      );
      expect(result, isNotEmpty);
    });
  });

  group('أوامر الديون', () {
    test('تسديد جزئي لدين موجود بالاسم', () async {
      final result = await svc.executeCommand(
        const AiSettleDebtCommand(
          guestName: 'محمد',
          amount: 5000,
          description: 'تسديد',
        ),
      );
      expect(result, contains('تم تسجيل دفعة'));
    });

    test('دين غير موجود', () async {
      final result = await svc.executeCommand(
        const AiSettleDebtCommand(
          guestName: 'غير-موجود',
          amount: 5000,
          description: 'تسديد',
        ),
      );
      expect(result, contains('لم يتم العثور على دين'));
    });
  });

  group('التقارير', () {
    Future<void> expectReport(String type, {String? from, String? to}) async {
      final result = await svc.executeCommand(
        AiReportCommand(
          reportType: type,
          dateFrom: from,
          dateTo: to,
          description: 'تقرير $type',
        ),
      );
      expect(result, isNotEmpty, reason: 'تقرير $type فارغ');
      expect(
        result,
        isNot(contains('فشل توليد التقرير')),
        reason: 'تقرير $type فشل: $result',
      );
    }

    test('التقرير اليومي', () async {
      await expectReport('daily');
    });

    test('تقرير الإيرادات بمدى صريح', () async {
      await expectReport('revenue', from: '2025-01-01', to: '2025-12-31');
    });

    test('تقرير الإشغال', () async {
      await expectReport('occupancy');
    });

    test('تقرير الديون', () async {
      await expectReport('debts');
    });

    test('تقرير المصروفات بمدى صريح', () async {
      await expectReport('expenses', from: '2025-01-01', to: '2025-12-31');
    });

    test('تقرير أسعار الغرف', () async {
      await expectReport('room_prices');
    });

    test('التقرير المالي', () async {
      await expectReport('finance', from: '2025-01-01', to: '2025-12-31');
    });

    test('تقرير الرواتب', () async {
      await expectReport('payroll', from: '2025-01-01', to: '2025-12-31');
    });

    test('نوع تقرير غير معروف', () async {
      final result = await svc.executeCommand(
        const AiReportCommand(reportType: 'نوع-غريب', description: 'تقرير'),
      );
      expect(result, contains('نوع التقرير غير معروف'));
    });

    test('مفاتيح المدى النسبية تُحل دون رمي', () async {
      for (final key in [
        'today',
        'day',
        'week',
        'this_week',
        'last_week',
        'month',
        'this_month',
        'last_month',
      ]) {
        final result = await svc.executeCommand(
          AiReportCommand(
            reportType: 'revenue',
            dateFrom: key,
            description: 'تقرير $key',
          ),
        );
        expect(
          result,
          isNot(contains('فشل توليد التقرير')),
          reason: 'مفتاح $key فشل: $result',
        );
      }
    });
  });

  group('سياق الفندق والتهيئة', () {
    test('buildHotelContext يبني سياقاً غير فارغ', () async {
      final context = await svc.buildHotelContext();
      expect(context, isNotEmpty);
      expect(context, contains('سياق الفندق'));
    });

    test(
      'buildHotelContext يستخدم الذاكرة المؤقتة في الاستدعاء الثاني',
      () async {
        final first = await svc.buildHotelContext();
        final second = await svc.buildHotelContext();
        expect(second, first); // نفس الكائن المخزّن
      },
    );

    test('التهيئة بلا Firebase تسجل خطأ ولا ترمي', () async {
      await svc.initialize();
      // في بيئة الاختبار Firebase غير مهيأ → _initError يُسجل
      expect(svc.initError, isNotNull);
    });

    test('chat قبل التهيئة الناجحة يعيد رسالة عدم التوفر', () async {
      final response = await svc.chat('مرحبا');
      expect(response.text, contains('المساعد الذكي غير متاح'));
    });

    test('logToAudit يسجل في سجل التدقيق', () {
      svc.logToAudit(
        userMessage: 'غيّر سعر الغرفة 102',
        aiResponse: '{"action": "update_room_price"}',
        executionResult: '✅ تم',
        wasConfirmed: true,
        command: const AiQueryCommand(description: 'استفسار'),
      );
      expect(svc.auditLog, isNotEmpty);
      final entry = svc.auditLog.last;
      expect(entry.userMessage, 'غيّر سعر الغرفة 102');
      expect(entry.executionResult, '✅ تم');
      expect(entry.wasConfirmed, isTrue);
      expect(
        entry.toJson(),
        containsPair('userMessage', 'غيّر سعر الغرفة 102'),
      );
    });
  });
}
