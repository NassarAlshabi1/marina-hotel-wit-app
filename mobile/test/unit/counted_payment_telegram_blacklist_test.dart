// مسند الدفعات المحسوبة الموحّد + صافي Telegram النقدي + إقرار
// Blacklist في audit_logs + بوابة Telegram + منصة Firebase.
// حالة الرد الملغي ‎-134000: مغادرة أُلغيت وبقي رد CHECKOUT_REFUND
// بعلامة إلغاء دون علم is_voided — لا يدخل أي سطح محسوب.
import 'dart:convert';

import 'package:drift/drift.dart' show InsertMode, Value;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:marina_hotel_mobile/providers/auth_provider.dart';
import 'package:marina_hotel_mobile/services/blacklist_ack_store.dart';
import 'package:marina_hotel_mobile/services/blacklist_name_matcher.dart';
import 'package:marina_hotel_mobile/services/fcm_service.dart';
import 'package:marina_hotel_mobile/services/local_db.dart';
import 'package:marina_hotel_mobile/services/repositories/blacklist_repository.dart';
import 'package:marina_hotel_mobile/services/telegram/telegram_report_service.dart';
import 'package:marina_hotel_mobile/utils/counted_payment.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const day = '2026-12-25';
  const now = 1766700000;

  late AppDatabase db;
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    db = AppDatabase.forTesting(NativeDatabase.memory());
  });
  tearDown(() => db.close());

  Future<int> insertBooking({
    required String uuid,
    String room = '401',
    String? actualCheckout,
  }) async {
    await db
        .into(db.rooms)
        .insert(
          RoomsCompanion.insert(
            localUuid: 'room-$room',
            createdAt: now,
            updatedAt: now,
            lastModified: now,
            roomNumber: room,
            type: 'عادية',
            price: 10000,
            status: 'مشغولة',
          ),
          mode: InsertMode.insertOrIgnore,
        );
    return db
        .into(db.bookings)
        .insert(
          BookingsCompanion.insert(
            localUuid: uuid,
            createdAt: now,
            updatedAt: now,
            lastModified: now,
            roomNumber: room,
            guestName: 'نزيل اختبار',
            guestPhone: '700000000',
            guestNationality: 'يمني',
            checkinDate: '2026-12-20T15:00:00',
            checkoutDate: const Value('2026-12-27T14:00:00'),
            actualCheckout: Value(actualCheckout),
            status: actualCheckout == null ? 'نشط' : 'مكتمل',
            hotelDayCheckin: const Value('2026-12-20'),
            hotelDayCheckout: const Value(day),
          ),
        );
  }

  Future<void> insertPayment({
    required String uuid,
    required double amount,
    int? bookingId,
    String? bookingUuid,
    String? reference,
    bool voided = false,
    int? voidedAt,
    String? voidReason,
    bool pending = false,
  }) {
    return db
        .into(db.payments)
        .insert(
          PaymentsCompanion.insert(
            localUuid: uuid,
            createdAt: now,
            updatedAt: now,
            lastModified: now,
            amount: amount,
            paymentDate: '${day}T16:00:00',
            paymentMethod: 'نقدي',
            revenueType: 'إقامة',
            bookingLocalId: Value(bookingId),
            bookingUuidCache: Value(bookingUuid),
            referenceNumber: Value(reference),
            hotelDayKey: const Value(day),
            isVoided: Value(voided),
            voidedAt: Value(voidedAt),
            voidReason: Value(voidReason),
            isPendingBalance: Value(pending),
          ),
        );
  }

  group('CountedPaymentPredicate', () {
    test(
      'رد ‎-134000 الملغي بعلامة وحده خارج، والصحيح بعد مغادرة داخل',
      () async {
        final activeId = await insertBooking(uuid: 'booking-active');
        final leftId = await insertBooking(
          uuid: 'booking-left',
          room: '402',
          actualCheckout: '${day}T15:00:00',
        );
        await insertPayment(
          uuid: 'pay-normal',
          amount: 200000,
          bookingId: activeId,
          bookingUuid: 'booking-active',
        );
        // الرد الملغي: is_voided=0 لكن voided_at/void_reason موجودان.
        await insertPayment(
          uuid: 'pay-voided-refund',
          amount: -134000,
          bookingId: activeId,
          bookingUuid: 'booking-active',
          reference: 'CHECKOUT_REFUND',
          voidedAt: now,
          voidReason: 'إلغاء مغادرة خاطئة',
        );
        // رد بلا علامة إلغاء لكن الحجز نشط بلا مغادرة فعلية: خارج.
        await insertPayment(
          uuid: 'pay-active-refund',
          amount: -5000,
          bookingId: activeId,
          bookingUuid: 'booking-active',
          reference: 'CHECKOUT_REFUND',
        );
        // رد صحيح بعد مغادرة فعلية: محسوب.
        await insertPayment(
          uuid: 'pay-left-refund',
          amount: -7000,
          bookingId: leftId,
          bookingUuid: 'booking-left',
          reference: 'CHECKOUT_REFUND',
        );
        await insertPayment(
          uuid: 'pay-pending',
          amount: 9000,
          bookingId: activeId,
          bookingUuid: 'booking-active',
          pending: true,
        );

        final bookings = await db.select(db.bookings).get();
        final payments = await db.select(db.payments).get();
        final predicate = CountedPaymentPredicate(bookings);
        final counted = payments.where(predicate.call).toList();
        expect(counted.map((p) => p.localUuid), [
          'pay-normal',
          'pay-left-refund',
        ]);
        expect(
          counted.fold<double>(0, (s, p) => s + p.amount),
          193000,
        );
      },
    );
  });

  group('Telegram/NightAudit gather', () {
    test('إيراد بلا الرد الملغي ومصروف نقدي بسحوبات مباشرة فقط', () async {
      final activeId = await insertBooking(uuid: 'booking-active');
      await insertPayment(
        uuid: 'pay-normal',
        amount: 200000,
        bookingId: activeId,
        bookingUuid: 'booking-active',
      );
      await insertPayment(
        uuid: 'pay-voided-refund',
        amount: -134000,
        bookingId: activeId,
        bookingUuid: 'booking-active',
        reference: 'CHECKOUT_REFUND',
        voidedAt: now,
        voidReason: 'إلغاء مغادرة خاطئة',
      );
      // مصروف رواتب نقدي + تسوية غير نقدية + مصروف عادي.
      Future<void> expense(
        String uuid,
        String type,
        String? kind,
        double amount, {
        int? relatedId,
        String? withdrawalUuid,
      }) {
        return db
            .into(db.expenses)
            .insert(
              ExpensesCompanion.insert(
                localUuid: uuid,
                createdAt: now,
                updatedAt: now,
                lastModified: now,
                expenseType: type,
                expenseKind: Value(kind),
                relatedId: Value(relatedId),
                description: type,
                amount: amount,
                date: '${day}T16:00:00',
                hotelDayKey: const Value(day),
                withdrawalUuid: Value(withdrawalUuid),
              ),
            );
      }

      await expense(
        'exp-salary',
        'سحب راتب',
        'salary_withdrawal',
        10000,
        relatedId: 1,
        withdrawalUuid: 'wd-mirror',
      );
      await expense('exp-deduction', 'خصم راتب', 'salary_deduction', 3000);
      await expense('exp-normal', 'كهرباء', 'normal', 4000);

      // موظف + سحبة مرآة (مقابلة للمصروف) + سحبة مباشرة بلا مقابل.
      await db
          .into(db.employees)
          .insert(
            EmployeesCompanion.insert(
              localUuid: 'emp-1',
              createdAt: now,
              updatedAt: now,
              lastModified: now,
              name: 'موظف',
              basicSalary: 100000,
              status: 'نشط',
            ),
          );
      Future<void> withdrawal(
        String uuid,
        double amount, {
        String? reason,
        String? expenseUuid,
      }) {
        return db
            .into(db.salaryWithdrawals)
            .insert(
              SalaryWithdrawalsCompanion.insert(
                localUuid: uuid,
                createdAt: now,
                updatedAt: now,
                lastModified: now,
                employeeId: 1,
                amount: amount,
                withdrawDate: '${day}T16:00:00',
                reason: Value(reason),
                hotelDayKey: const Value(day),
                withdrawalType: const Value('سحب راتب'),
                expenseUuid: Value(expenseUuid),
              ),
            );
      }

      await withdrawal('wd-mirror', 10000, expenseUuid: 'exp-salary');
      await withdrawal('wd-direct', 6000, reason: 'direct_withdrawal_1');

      final data = await TelegramReportService.gatherDailyReportData(
        db: db,
        hotelDayKey: day,
      );
      expect(data, isNotNull);
      // الإيراد بلا ‎-134000 الملغي.
      expect(data!.todayRevenue, 200000);
      expect(data.paymentsCount, 1);
      expect(data.voidedPayments, -134000);
      expect(data.voidedPaymentCount, 1);
      // نقدي: 10000 راتب + 4000 عادي + 6000 مباشرة؛ الخصم 3000 خارج.
      expect(data.todayExpenses, 20000);
      expect(data.expensesCount, 3);
      expect(data.salaryExpenses, 16000);
      expect(data.salaryExpensesCount, 2);
      expect(data.directSalaryWithdrawals, 6000);
      expect(data.directSalaryWithdrawalCount, 1);
      expect(data.nonCashSalaryAdjustments, 3000);
      expect(data.nonCashSalaryAdjustmentCount, 1);
      expect(data.netProfit, 180000);

      final message = TelegramReportService.buildReportMessage(data);
      expect(message, contains('سحوبات مباشرة بلا مصروف مقابل'));
      expect(message, contains('تسويات رواتب غير نقدية مستبعدة'));
      expect(message, contains('دفعات ملغاة اليوم (غير محتسبة): 1'));
    });
  });

  group('Blacklist ack audit_logs', () {
    test('كتابة بمفاتيح Kotlin + outbox وقراءة وكتم، وprefs احتياط', () async {
      final repo = BlacklistRepository(db);
      const guest = 'محمد أحمد علي الشعيبي';
      await repo.recordAcknowledgement(
        BlacklistAcknowledgement(
          bookingUuid: 'booking-1',
          blacklistUuid: 'blacklist-1',
          level: BlacklistMatchLevel.high,
          userName: 'manager1',
          acknowledgedAtIso: '2026-12-25T16:00:00Z',
          nameFingerprint: BlacklistNameMatcher.nameFingerprint(guest),
          summary: 'high summary',
          identityMatch: true,
          guestNameNormalized: BlacklistNameMatcher.normalize(guest),
        ),
      );

      final rows = await db.select(db.auditLogs).get();
      expect(rows, hasLength(1));
      expect(rows.single.operationType, 'blacklist_ack');
      expect(rows.single.entityType, 'bookings');
      expect(rows.single.entityUuid, 'booking-1');
      final payload = jsonDecode(rows.single.newState!) as Map<String, dynamic>;
      expect(payload['blacklist_uuid'], 'blacklist-1');
      expect(payload['level'], 'HIGH');
      expect(
        payload['guest_name_normalized'],
        BlacklistNameMatcher.normalize(guest),
      );
      expect(payload['identity_match'], isTrue);
      expect(payload['phone_match'], isFalse);

      final outbox = await db.select(db.outbox).get();
      expect(outbox, hasLength(1));
      expect(outbox.single.entity, 'audit_logs');
      expect(outbox.single.localUuid, rows.single.localUuid);

      expect(
        await repo.isAcknowledged(
          bookingUuid: 'booking-1',
          blacklistUuid: 'blacklist-1',
          level: BlacklistMatchLevel.review,
          guestName: guest,
          identityMatch: true,
        ),
        isTrue,
      );
      // دليل هاتف جديد أو اسم مختلف يعيد التنبيه.
      expect(
        await repo.isAcknowledged(
          bookingUuid: 'booking-1',
          blacklistUuid: 'blacklist-1',
          level: BlacklistMatchLevel.review,
          guestName: guest,
          identityMatch: true,
          phoneMatch: true,
        ),
        isFalse,
      );
      expect(
        await repo.isAcknowledged(
          bookingUuid: 'booking-1',
          blacklistUuid: 'blacklist-1',
          level: BlacklistMatchLevel.review,
          guestName: 'اسم آخر تماما هنا',
        ),
        isFalse,
      );

      // إقرار prefs قديم يُقرأ احتياطًا دون كتابة جديدة فيه.
      // ignore: deprecated_member_use_from_same_package
      await BlacklistAckStore().recordAck(
        BlacklistAcknowledgement(
          bookingUuid: 'booking-legacy',
          blacklistUuid: 'blacklist-2',
          level: BlacklistMatchLevel.review,
          userName: 'old',
          acknowledgedAtIso: '2026-12-20T00:00:00Z',
          nameFingerprint: BlacklistNameMatcher.nameFingerprint(guest),
          summary: 'legacy',
        ),
      );
      expect(
        await repo.isAcknowledged(
          bookingUuid: 'booking-legacy',
          blacklistUuid: 'blacklist-2',
          level: BlacklistMatchLevel.review,
          guestName: guest,
        ),
        isTrue,
      );
    });

    test('فشل التوثيق يرمي ليُعلَن لا يُبتلع', () async {
      final repo = BlacklistRepository(db);
      expect(
        () => repo.recordAcknowledgement(
          const BlacklistAcknowledgement(
            bookingUuid: '',
            blacklistUuid: 'blacklist-1',
            level: BlacklistMatchLevel.review,
            userName: 'manager1',
            acknowledgedAtIso: '2026-12-25T16:00:00Z',
            nameFingerprint: 'x',
            summary: 's',
          ),
        ),
        throwsArgumentError,
      );
    });
  });

  group('بوابات', () {
    AuthUser user(String type, [List<String> perms = const []]) => AuthUser(
      id: 1,
      username: 'u',
      fullName: 'U',
      userType: type,
      permissions: perms,
    );

    test('Telegram: admin/manager فقط', () {
      expect(user('admin').canManageTelegramConfig, isTrue);
      expect(user('manager').canManageTelegramConfig, isTrue);
      expect(user(' Manager ').canManageTelegramConfig, isTrue);
      expect(user('supervisor').canManageTelegramConfig, isFalse);
      expect(user('employee').canManageTelegramConfig, isFalse);
      expect(user('employee', ['all']).canManageTelegramConfig, isTrue);
    });

    test('Firebase/FCM: Windows/Linux/Web غير مدعومة', () {
      expect(firebaseMessagingSupported(isAndroid: true), isTrue);
      expect(firebaseMessagingSupported(isIOS: true), isTrue);
      expect(firebaseMessagingSupported(isMacOS: true), isTrue);
      expect(firebaseMessagingSupported(), isFalse);
      expect(
        firebaseMessagingSupported(isWeb: true, isAndroid: true),
        isFalse,
      );
    });
  });
}
