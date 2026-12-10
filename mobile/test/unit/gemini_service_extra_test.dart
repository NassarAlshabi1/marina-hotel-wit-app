// اختبارات GeminiService إضافية — فروع غير مغطاة في
// gemini_service_commands_test.dart.
//
// نفس الاستراتيجية: يُخدع path_provider ليعيد مجلداً مؤقتاً فينشئ
// DatabaseManager.instance قاعدة ملف حقيقية، ثم تُنفَّذ فروع executeCommand
// التي لم تمرّ في ملف الأوامر الأساسي:
// - أنماط التعديل الجماعي المتبقية (percent_decrease، fixed_increase،
//   تجاوز 100% مع التثبيت على صفر، نوع غير موجود، ملخص أكثر من 5 غرف).
// - الخصم الليلي (per_night)، تمديد الليالي، التحديث بلا تغييرات.
// - تسوية الدين بالكامل (isSettled) والتسوية بالمعرّف (debtId).
// - الخروج وتسجيل الدفعة مع التحقق من الكتابة الفعلية في قاعدة البيانات.
// - تقارير بأنماط/نطاقات صريحة إضافية، وSystem Prompt، ونماذج البيانات
//   العامة وسجل التدقيق.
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
            localUuid: 'room-x-$number',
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
            localUuid: 'booking-x-$roomNumber',
            createdAt: nowMs,
            updatedAt: nowMs,
            lastModified: nowMs,
            guestPhone: '777000999',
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

  Future<void> seedDebt({
    required String guestName,
    required double totalAmount,
    required double paidAmount,
  }) async {
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final today = DateTime.now().toIso8601String().split('T')[0];
    await db
        .into(db.debts)
        .insert(
          DebtsCompanion.insert(
            localUuid: 'debt-x-$guestName',
            createdAt: nowMs,
            updatedAt: nowMs,
            lastModified: nowMs,
            guestName: guestName,
            checkinDate: today,
            checkoutDate: today,
            totalAmount: totalAmount,
            paidAmount: paidAmount,
            remainingAmount: totalAmount - paidAmount,
            paymentDate: today,
            isSettled: const d.Value(0),
          ),
        );
  }

  setUpAll(() async {
    tempDir = Directory.systemTemp.createTempSync('gemini-extra');
    originalPlatform = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _TempPathProvider(tempDir.path);

    // جلسة مستخدم نشطة مطلوبة لتسجيل الدفعة عبر PaymentsRepository
    PaymentSessionContext.start(
      userId: 1,
      userName: 'admin',
      sessionUuid: 'test-session-extra',
    );

    db = DatabaseManager.instance;

    // غرف أنواع مختلفة — كل نوع بمجموعة معزولة لفروع التعديل الجماعي
    await seedRoom(number: '202', status: 'available'); // double
    await seedRoom(number: '203', status: 'available'); // double
    await seedRoom(
      number: '208',
      status: 'available',
      type: 'suite',
      price: 5000,
    );
    for (var i = 1; i <= 6; i++) {
      await seedRoom(
        number: '3$i$i',
        status: 'available',
        type: 'single',
        price: 8000,
      );
    }
    // نوع «twin» لإبقاء 205/206 خارج نطاق التعديل الجماعي لنوع «double»
    await seedRoom(number: '205', status: 'available', type: 'twin');
    await seedRoom(number: '206', status: 'available', type: 'twin');
    // غرفة 201 مشغولة بحجز نشط لأوامر الخصم/التمديد — الغرفة قبل الحجز
    // (قيود المفتاح الأجنبي على room_number). النوع "deluxe" لإبقائها خارج
    // نطاق التعديل الجماعي لنوع "double".
    await seedRoom(number: '201', status: 'occupied', type: 'deluxe');

    // حجوزات نشطة لأوامر الخصم/التمديد/الخروج/الدفعة
    await seedActiveBooking(roomNumber: '205', guestName: 'ضيف دفعة ذكية');
    await seedActiveBooking(roomNumber: '206', guestName: 'ضيف خروج ذكي');
    await seedActiveBooking(roomNumber: '201', guestName: 'ضيف أوامر إضافية');

    // دينان: أحدهما للتسوية الكاملة والآخر للتسوية بالمعرّف
    await seedDebt(
      guestName: 'ضيف تسوية كاملة',
      totalAmount: 30000,
      paidAmount: 10000,
    );
    await seedDebt(
      guestName: 'ضيف دين بالمعرف',
      totalAmount: 50000,
      paidAmount: 0,
    );
  });

  tearDownAll(() async {
    PaymentSessionContext.clear();
    await DatabaseManager.close();
    PathProviderPlatform.instance = originalPlatform;
    tempDir.deleteSync(recursive: true);
  });

  group('التعديل الجماعي للأسعار — فروع إضافية', () {
    test('percent_decrease يخفّض أسعار النوع المحدد ويكتبها فعلياً', () async {
      final result = await svc.executeCommand(
        const AiBulkPriceAdjustCommand(
          mode: 'percent_decrease',
          value: 10,
          roomType: 'double',
          description: 'تخفيض نسبة 10%',
        ),
      );
      expect(result, contains('تم تعديل 2 غرفة'));
      expect(result, contains('9000'));

      // التحقق من الكتابة الفعلية: الغرفتان المزدوجتان فقط تغيّرتا
      final room202 = await (db.select(
        db.rooms,
      )..where((t) => t.roomNumber.equals('202'))).getSingle();
      final room203 = await (db.select(
        db.rooms,
      )..where((t) => t.roomNumber.equals('203'))).getSingle();
      expect(room202.price, 9000);
      expect(room203.price, 9000);
    });

    test('fixed_increase على أكثر من 5 غرف يضيف سطر الباقي', () async {
      final result = await svc.executeCommand(
        const AiBulkPriceAdjustCommand(
          mode: 'fixed_increase',
          value: 500,
          roomType: 'single',
          description: 'زيادة ثابتة 500',
        ),
      );
      // 6 غرف single — الملخص يعرض أول 5 + «وN غرف أخرى»
      expect(result, contains('تم تعديل 6 غرفة'));
      expect(result, contains('غرف أخرى'));

      final room311 = await (db.select(
        db.rooms,
      )..where((t) => t.roomNumber.equals('311'))).getSingle();
      expect(room311.price, 8500);
    });

    test('percent_decrease فوق 100% يثبّت السعر على صفر', () async {
      final result = await svc.executeCommand(
        const AiBulkPriceAdjustCommand(
          mode: 'percent_decrease',
          value: 150,
          roomType: 'suite',
          description: 'تخفيض 150%',
        ),
      );
      expect(result, isNotEmpty);

      final room208 = await (db.select(
        db.rooms,
      )..where((t) => t.roomNumber.equals('208'))).getSingle();
      expect(room208.price, 0);
    });

    test('نوع غرف غير موجود يعيد رسالة عدم وجود غرف', () async {
      final result = await svc.executeCommand(
        const AiBulkPriceAdjustCommand(
          mode: 'percent_increase',
          value: 10,
          roomType: 'نوع-غير-موجود',
          description: 'تعديل لنوع معدوم',
        ),
      );
      expect(result, contains('لا توجد غرف من نوع'));
    });
  });

  group('الخصم الليلي وتحديث بيانات الضيف — فروع إضافية', () {
    test('خصم per_night يعرض التسمية الليلية ويكتب قيمة الخصم', () async {
      final result = await svc.executeCommand(
        const AiBookingDiscountCommand(
          roomNumber: '201',
          discountAmount: 1500,
          discountType: 'per_night',
          description: 'خصم ليلي',
        ),
      );
      expect(result, contains('لكل ليلة'));
      expect(result, contains('ضيف أوامر إضافية'));

      final booking = await (db.select(
        db.bookings,
      )..where((t) => t.guestName.equals('ضيف أوامر إضافية'))).getSingle();
      expect(booking.discount, 1500);
    });

    test(
      'تمديد الليالي يحدّث عدّاد الليالي ويكتبه في قاعدة البيانات',
      () async {
        // قراءة القيم قبل الأمر — الخصم السابق يعيد حساب الليالي المحسوبة
        // عبر BookingDerivedFieldsService فلا نعتمد على قيم مطلقة
        final before = await (db.select(
          db.bookings,
        )..where((t) => t.guestName.equals('ضيف أوامر إضافية'))).getSingle();
        final expectedMsg =
            '${before.expectedNights} -> ${before.expectedNights + 2}';

        final result = await svc.executeCommand(
          const AiUpdateBookingGuestCommand(
            roomNumber: '201',
            extendNights: 2,
            description: 'تمديد إقامة',
          ),
        );
        expect(result, contains('عدد الليالي'));
        expect(result, contains(expectedMsg));

        final after = await (db.select(
          db.bookings,
        )..where((t) => t.guestName.equals('ضيف أوامر إضافية'))).getSingle();
        expect(after.expectedNights, before.expectedNights + 2);
        expect(after.calculatedNights, before.calculatedNights + 2);
      },
    );

    test('تحديث بلا أي حقول يعيد رسالة عدم تحديد تغيير', () async {
      final result = await svc.executeCommand(
        const AiUpdateBookingGuestCommand(
          roomNumber: '201',
          description: 'تحديث فارغ',
        ),
      );
      expect(result, contains('لم يتم تحديد أي تغيير'));
    });
  });

  group('تسوية الديون — فروع إضافية', () {
    test('تسوية المتبقي بالكامل تعلّم الدين مسدداً', () async {
      final result = await svc.executeCommand(
        const AiSettleDebtCommand(
          guestName: 'ضيف تسوية كاملة',
          amount: 20000,
          description: 'سداد كامل',
        ),
      );
      expect(result, contains('بالكامل'));

      final debt = await (db.select(
        db.debts,
      )..where((t) => t.guestName.equals('ضيف تسوية كاملة'))).getSingle();
      expect(debt.isSettled, 1);
      expect(debt.remainingAmount, 0);
    });

    test('التسوية بالمعرّف (debtId) تستهدف الدين الصحيح مباشرة', () async {
      final debt = await (db.select(
        db.debts,
      )..where((t) => t.guestName.equals('ضيف دين بالمعرف'))).getSingle();

      final result = await svc.executeCommand(
        AiSettleDebtCommand(
          guestName: 'ضيف دين بالمعرف',
          amount: 7000,
          debtId: debt.id,
          description: 'سداد بالمعرف',
        ),
      );
      expect(result, contains('تم تسجيل دفعة 7000'));
      expect(result, contains('43000'));

      final updated = await (db.select(
        db.debts,
      )..where((t) => t.id.equals(debt.id))).getSingle();
      expect(updated.paidAmount, 7000);
      expect(updated.isSettled, 0);
    });
  });

  group('الخروج والدفعة — كتابة فعلية في قاعدة البيانات', () {
    test('تسجيل الخروج يحوّل الحجز إلى checked_out والغرفة شاغرة', () async {
      final result = await svc.executeCommand(
        const AiCheckoutCommand(roomNumber: '206', description: 'خروج ذكي'),
      );
      expect(result, contains('تم إنهاء حجز الغرفة 206'));
      expect(result, contains('ضيف خروج ذكي'));

      final booking = await (db.select(
        db.bookings,
      )..where((t) => t.guestName.equals('ضيف خروج ذكي'))).getSingle();
      expect(booking.status, 'checked_out');
      expect(booking.actualCheckout, isNotNull);

      final room = await (db.select(
        db.rooms,
      )..where((t) => t.roomNumber.equals('206'))).getSingle();
      expect(room.status, 'available');
    });

    test('تسجيل دفعة يكتب صف مدفوعات فعلياً مرتبطاً بالحجز', () async {
      final result = await svc.executeCommand(
        const AiAddPaymentCommand(
          roomNumber: '205',
          amount: 15000,
          notes: 'دفعة تجريبية إضافية',
          description: 'دفعة',
        ),
      );
      expect(result, contains('تم تسجيل دفعة 15000 ريال للغرفة 205'));

      final booking = await (db.select(
        db.bookings,
      )..where((t) => t.guestName.equals('ضيف دفعة ذكية'))).getSingle();
      final payments = await (db.select(
        db.payments,
      )..where((t) => t.bookingLocalId.equals(booking.id))).get();
      expect(payments, hasLength(1));
      expect(payments.first.amount, 15000);
      expect(payments.first.revenueType, 'room');
      expect(payments.first.roomNumber, '205');
    });
  });

  group('تقارير إضافية بنطاقات صريحة', () {
    test('أنماط التقارير المتبقية تعمل بمدى تواريخ صريح', () async {
      for (final type in ['occupancy', 'debts', 'room_prices', 'daily']) {
        final result = await svc.executeCommand(
          AiReportCommand(
            reportType: type,
            dateFrom: '2026-01-01',
            dateTo: '2026-12-31',
            description: 'تقرير $type بنطاق',
          ),
        );
        expect(result, isNotEmpty, reason: 'تقرير $type فارغ');
        expect(
          result,
          isNot(contains('فشل توليد التقرير')),
          reason: 'تقرير $type فشل: $result',
        );
      }
    });
  });

  group('System Prompt والنماذج العامة', () {
    test('buildSystemPrompt يبني تعليمات كاملة تحوي الهوية واليوم الفندقي', () {
      final prompt = svc.buildSystemPrompt();
      expect(prompt, isNotEmpty);
      expect(prompt, contains('ماريانا'));
      expect(prompt, contains('اليوم الفندقي'));
      expect(prompt, contains('اليمني'));
    });

    test('نماذج البيانات العامة: ChatMessage.copyWith وGeminiResponse '
        'وسجل التدقيق يُبنى ويُمسح', () {
      svc.clearAuditLog();
      expect(svc.auditLog, isEmpty);

      // ChatMessage: الطابع الزمني الافتراضي + نسخة معدّلة تحفظ الهوية
      final message = ChatMessage(id: 'm-1', text: 'أهلاً', isUser: true);
      expect(message.timestamp, isNotNull);
      expect(message.isExecuted, isFalse);
      final edited = message.copyWith(
        text: 'مرحباً',
        isExecuted: true,
        executionResult: '✅ نُفّذ',
      );
      expect(edited.id, 'm-1');
      expect(edited.text, 'مرحباً');
      expect(edited.isUser, isTrue);
      expect(edited.isExecuted, isTrue);
      expect(edited.executionResult, '✅ نُفّذ');
      expect(edited.timestamp, message.timestamp);

      // GeminiResponse: القيم الافتراضية + أمر مرفق
      const plain = GeminiResponse(text: 'رد بلا أمر');
      expect(plain.requiresConfirmation, isFalse);
      expect(plain.command, isNull);
      const withCommand = GeminiResponse(
        text: 'رد بأمر',
        command: AiNoActionCommand(description: 'لا شيء'),
      );
      expect(withCommand.command, isA<AiNoActionCommand>());

      // سجل التدقيق: يُسجَّل بمجموعة كاملة ثم يُمسح
      svc.logToAudit(
        userMessage: 'أمر تجريبي إضافي',
        aiResponse: '{"action": "no_action"}',
        executionResult: '✅ نُفّذ',
        wasConfirmed: false,
        command: const AiNoActionCommand(description: 'لا شيء'),
      );
      expect(svc.auditLog, hasLength(1));
      final entry = svc.auditLog.last;
      expect(entry.commandType, 'AiNoActionCommand');
      expect(entry.wasConfirmed, isFalse);
      expect(entry.toJson(), containsPair('commandType', 'AiNoActionCommand'));
      expect(entry.toJson(), containsPair('commandDescription', 'لا شيء'));
      svc.clearAuditLog();
      expect(svc.auditLog, isEmpty);
    });
  });
}
