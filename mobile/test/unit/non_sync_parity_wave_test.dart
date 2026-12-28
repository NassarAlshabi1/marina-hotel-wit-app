// موجة مطابقة غير sync: CSV نظيف، نسب مقربة كKotlin، منتقي تاريخ
// «إلى» بنهاية يوم فندقي، paymentsForHotelDay بسياق حجوزات ومسند
// موحّد، وتطبيع UUID بالمقارنة.
import 'dart:convert';

import 'package:drift/drift.dart' show InsertMode, Value;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:marina_hotel_mobile/services/local_db.dart';
import 'package:marina_hotel_mobile/src/pdf/report_templates/income_expense_report_pdf.dart';
import 'package:marina_hotel_mobile/utils/counted_payment.dart';
import 'package:marina_hotel_mobile/utils/currency_formatter.dart';
import 'package:marina_hotel_mobile/utils/income_expense_csv.dart';
import 'package:marina_hotel_mobile/widgets/report_date_filter.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('income/expense CSV (Kotlin buildCsv)', () {
    test('BOM first, quoted fields, whole riyals, type/category', () {
      final csv = buildIncomeExpenseCsv(
        incomeEntries: [
          IncomeExpenseIncomeEntry(
            date: DateTime(2026, 12, 25),
            description: 'دفعة, "غرفة 401"',
            amount: 10000.9,
          ),
        ],
        expenseEntries: [
          IncomeExpenseExpenseEntry(
            date: DateTime(2026, 12, 25),
            type: 'سحب راتب',
            description: '',
            amount: 3000.5,
            isSalary: true,
          ),
          IncomeExpenseExpenseEntry(
            date: DateTime(2026, 12, 24),
            type: 'كهرباء',
            description: 'فاتورة',
            amount: 2000,
            isSalary: false,
          ),
        ],
        incomeTotal: 10000.9,
        expenseTotal: 5000.5,
        salaryTotal: 3000.5,
        net: 5000.4,
      );
      expect(csv.startsWith('\uFEFFالنوع,التاريخ'), isTrue);
      expect(
        csv,
        contains('"دخل","2026-12-25","دفعة, ""غرفة 401""",10000,"دفعة"'),
      );
      // الراتب تصنيف لا نوع؛ النوع مصروف دائمًا.
      expect(csv, contains('"مصروف","2026-12-25","سحب راتب",3000,"راتب"'));
      expect(csv, contains('"مصروف","2026-12-24","فاتورة",2000,"كهرباء"'));
      expect(csv, contains('"إجمالي الدخل",10000'));
      expect(csv, isNot(contains('.0')));
      // UTF-8 حقيقي يحفظ العربية (لا codeUnits).
      // utf8.decode يبتلع BOM؛ نتحقق من بايتاته EF BB BF مباشرة.
      expect(utf8.encode(csv).sublist(0, 3), [0xEF, 0xBB, 0xBF]);
    });
  });

  group('percent rounding (Kotlin formatPercent)', () {
    test('rounds to nearest whole, no -0, no decimals', () {
      expect(CurrencyFormatter.formatPercent(99.6), '100%');
      expect(CurrencyFormatter.formatPercent(99.4), '99%');
      expect(CurrencyFormatter.formatPercent(-0.4), '0%');
      expect(CurrencyFormatter.formatPercent(double.nan), '0%');
      expect(CurrencyFormatter.formatPercentOf(1, 3), '33%');
      expect(CurrencyFormatter.formatPercentOf(5, 0), '0%');
      expect(CurrencyFormatter.formatRatio(1.75), '2');
    });
  });

  group('date picker to-end hotel day', () {
    test('end is next day 14:00:59.999 and maps back to picked day', () {
      final end = DateFilterController.hotelDayEndFor(DateTime(2026, 12, 25));
      expect(end, DateTime(2026, 12, 26, 14, 0, 59, 999));
      expect(
        DateFilterController.hotelDayOfEnd(end),
        DateTime(2026, 12, 25),
      );
      // نهاية شهر/سنة لا تنكسر.
      expect(
        DateFilterController.hotelDayEndFor(DateTime(2026, 12, 31)),
        DateTime(2027, 1, 1, 14, 0, 59, 999),
      );
    });
  });

  group('paymentsForHotelDay + UUID normalization', () {
    late AppDatabase db;
    const now = 1766700000;
    const day = '2026-12-25';
    const bookingUuid = 'AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE';

    setUp(() => db = AppDatabase.forTesting(NativeDatabase.memory()));
    tearDown(() => db.close());

    Future<void> seed() async {
      await db
          .into(db.rooms)
          .insert(
            RoomsCompanion.insert(
              localUuid: 'room-401',
              createdAt: now,
              updatedAt: now,
              lastModified: now,
              roomNumber: '401',
              type: 'عادية',
              price: 10000,
              status: 'مشغولة',
            ),
            mode: InsertMode.insertOrIgnore,
          );
      final bookingId = await db
          .into(db.bookings)
          .insert(
            BookingsCompanion.insert(
              localUuid: bookingUuid,
              createdAt: now,
              updatedAt: now,
              lastModified: now,
              roomNumber: '401',
              guestName: 'نزيل',
              guestPhone: '700000000',
              guestNationality: 'يمني',
              checkinDate: '2026-12-20T15:00:00',
              status: 'نشط',
            ),
          );
      Future<void> pay(
        String uuid, {
        String? reference,
        String? voidReason,
        bool pending = false,
        String? bookingUuidCache,
        String paymentDate = '${day}T16:00:00',
        String? hotelDayKey = day,
      }) {
        return db
            .into(db.payments)
            .insert(
              PaymentsCompanion.insert(
                localUuid: uuid,
                createdAt: now,
                updatedAt: now,
                lastModified: now,
                amount: 1000,
                paymentDate: paymentDate,
                paymentMethod: 'نقدي',
                revenueType: 'إقامة',
                bookingLocalId: Value(bookingId),
                bookingUuidCache: Value(bookingUuidCache),
                referenceNumber: Value(reference),
                hotelDayKey: Value(hotelDayKey),
                voidReason: Value(voidReason),
                isPendingBalance: Value(pending),
              ),
            );
      }

      await pay('p-normal');
      // ملغاة بعلامة فقط (بلا علم) — خارجة.
      await pay('p-marked', voidReason: 'خطأ');
      await pay('p-pending', pending: true);
      // رد مغادرة حجز نشط بـUUID مختلف الحالة وبلا شرطات — خارج.
      await pay(
        'p-refund',
        reference: 'CHECKOUT_REFUND:1',
        bookingUuidCache: ' aaaaaaaabbbbccccddddeeeeeeeeeeee ',
      );
      // 01:00 بلا مفتاح مخزّن = اليوم الفندقي السابق — خارج يومنا.
      await pay(
        'p-early',
        paymentDate: '2026-12-25T01:00:00',
        hotelDayKey: null,
      );
    }

    test('only counted payments of the hotel day, booking context', () async {
      await seed();
      final bookings = await db.select(db.bookings).get();
      final payments = await db.select(db.payments).get();
      final result = paymentsForHotelDay(payments, day, bookings: bookings);
      expect(result.map((p) => p.localUuid), ['p-normal']);
      expect(
        normalizeCountedUuid(' AAAA-BBBB '),
        normalizeCountedUuid('aaaabbbb'),
      );
    });
  });
}
