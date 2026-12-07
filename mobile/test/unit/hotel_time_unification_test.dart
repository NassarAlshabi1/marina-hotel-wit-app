// اختبار توحيد محرك الوقت الفندقي (HotelTimeEngine)
//
// يثبّت العقد الهندسي المُنفَّذ في هذا الفرع:
//  1. HotelTimeEngine هو المحرك الموحد لتحديد اليوم الفندقي — كل الأجهزة
//     تلتزم بتوقيت الفندق (Asia/Aden) وحدّ القطع اليومي 14:01 لا بساعة الجهاز.
//  2. لحظة الحساب الموحدة (calculationMoment) تُمرر صراحة إلى محرك الحساب
//     في عمليات المزامنة والمقارنة ولا تُشتق لحظة ثانية.
//  3. HotelDateHelper واجهة توافق قديمة مفوَّضة بالكامل إلى المحرك الموحد.
//  4. حقول المزامنة (bookingComputedFields) سلوكها محفوظ كما هو.
import 'package:flutter_test/flutter_test.dart';
import 'package:marina_hotel_mobile/utils/hotel_date_helper.dart';
import 'package:marina_hotel_mobile/utils/hotel_time_engine.dart';
import 'package:marina_hotel_mobile/utils/hotel_timezone.dart';
import 'package:marina_hotel_mobile/utils/time.dart';

void main() {
  group('لحظة الحساب الموحدة (calculationMoment)', () {
    test('تُعيد اللحظة الممررة كما هي دون اشتقاق لحظة ثانية', () {
      final asOf = DateTime(2025, 6, 15, 13, 30);
      final moment = HotelTimeEngine.calculationMoment(asOf);
      expect(moment, same(asOf));
    });

    test('الافتراضي هو توقيت الفندق (Asia/Aden) وليس ساعة الجهاز', () {
      final before = HotelTimezone.now();
      final moment = HotelTimeEngine.calculationMoment();
      final after = HotelTimezone.now();
      expect(moment.isBefore(before), isFalse);
      expect(moment.isAfter(after), isFalse);
    });

    test('اللحظة الافتراضية تقع في منطقة توقيت الفندق', () {
      final moment = HotelTimeEngine.calculationMoment();
      final hotelNow = HotelTimezone.now();
      // نفس الجدار الزمني لعدن (فرق أقل من ثانية بين التقاطين).
      expect(moment.difference(hotelNow).inSeconds.abs() <= 1, isTrue);
    });
  });

  group('HotelDateHelper مفوَّض بالكامل إلى HotelTimeEngine', () {
    test('الثوابت مفوضة من المحرك الموحد', () {
      expect(HotelDateHelper.hotelStartHour, HotelTimeEngine.boundaryHour);
      expect(HotelDateHelper.hotelStartMinute, HotelTimeEngine.boundaryMinute);
      expect(HotelDateHelper.hotelStartHour, 14);
      expect(HotelDateHelper.hotelStartMinute, 1);
    });

    test('getHotelDay متطابق مع المحرك الموحد عند حدّ 14:01', () {
      final cases = <DateTime>[
        DateTime(2025, 1, 15, 13, 59),
        DateTime(2025, 1, 15, 14, 0),
        DateTime(2025, 1, 15, 14, 0, 59),
        DateTime(2025, 1, 15, 14, 1),
        DateTime(2025, 1, 15, 20, 0),
      ];
      for (final dt in cases) {
        expect(
          HotelDateHelper.getHotelDay(dt),
          HotelTimeEngine.getHotelDay(dt),
          reason: 'اختلاف عند ${dt.toIso8601String()}',
        );
      }
    });

    test('getHotelDay متطابق مع المحرك الموحد عبر منتصف الليل', () {
      // منتصف الليل قبل 14:01 → اليوم الفندقي السابق.
      expect(
        HotelDateHelper.getHotelDay(DateTime(2025, 1, 16, 0, 30)),
        DateTime(2025, 1, 15),
      );
    });

    test('getHotelDayKey بمُدخل صريح متطابق مع المحرك الموحد', () {
      final dt = DateTime(2025, 1, 15, 13, 59);
      expect(
        HotelDateHelper.getHotelDayKey(dateTime: dt),
        HotelTimeEngine.getHotelDayKey(dateTime: dt),
      );
      expect(HotelDateHelper.getHotelDayKey(dateTime: dt), '2025-01-14');
    });

    test('getHotelDayKeyFromIso واعٍ بالمنطقة الزمنية عبر المحرك الموحد', () {
      // بلا منطقة زمنية = توقيت عدن: 12:00 قبل 14:01 → اليوم السابق.
      expect(
        HotelDateHelper.getHotelDayKeyFromIso('2025-01-15T12:00:00'),
        '2025-01-14',
      );
      // لحظة مطلقة UTC: 12:00Z = 15:00 عدن → بعد 14:01 → نفس اليوم.
      expect(
        HotelDateHelper.getHotelDayKeyFromIso('2025-01-15T12:00:00Z'),
        '2025-01-15',
      );
    });

    test('calculateNights متطابق مع المحرك الموحد', () {
      expect(
        HotelDateHelper.calculateNights(
          checkIn: DateTime(2025, 1, 1, 14, 1),
          checkOut: DateTime(2025, 1, 2, 14, 1),
        ),
        2,
      );
      expect(
        HotelDateHelper.calculateNights(
          checkIn: DateTime(2025, 1, 1, 14, 1),
          checkOut: DateTime(2025, 1, 2, 14, 0),
        ),
        1,
      );
      expect(
        HotelDateHelper.calculateNights(
          checkIn: DateTime(2025, 1, 1, 14, 1),
          checkOut: DateTime(2025, 1, 2, 14, 1),
        ),
        HotelTimeEngine.calculateNights(
          checkIn: DateTime(2025, 1, 1, 14, 1),
          checkOut: DateTime(2025, 1, 2, 14, 1),
        ),
      );
    });

    test('isAfterCutoff متطابق مع المحرك الموحد', () {
      final cases = <DateTime>[
        DateTime(2025, 6, 15, 10, 0),
        DateTime(2025, 6, 15, 14, 0),
        DateTime(2025, 6, 15, 14, 1),
        DateTime(2025, 6, 15, 20, 0),
      ];
      for (final dt in cases) {
        expect(
          HotelDateHelper.isAfterCutoff(dt),
          HotelTimeEngine.isAfterCutoff(dt),
          reason: 'اختلاف عند ${dt.toIso8601String()}',
        );
      }
    });
  });

  group('توقيت الفندق في كل الأجهزة (لا ساعة الجهاز)', () {
    test('isOverdue يفسر القيم بلا منطقة زمنية كتوقيت عدن', () {
      String hotelDayString(DateTime hotelWall) =>
          '${hotelWall.year.toString().padLeft(4, '0')}-'
          '${hotelWall.month.toString().padLeft(2, '0')}-'
          '${hotelWall.day.toString().padLeft(2, '0')}T10:00:00';

      // بناء خروج "بعد يومين بتوقيت عدن" — لا يُعتبر متأخراً بغض النظر
      // عن المنطقة الزمنية للجهاز الذي يشغّل الاختبار. fromInstant يتكفل
      // بفرق التوقيت وانتقال الشهور/السنوات بشكل صحيح.
      final futureWall = HotelTimezone.fromInstant(
        DateTime.now().toUtc().add(const Duration(days: 2)),
      );
      expect(
        HotelTimeEngine.isOverdue(
          status: 'نشط',
          checkoutDate: hotelDayString(futureWall),
        ),
        isFalse,
      );

      // خروج "قبل يومين بتوقيت عدن" — متأخر بغض النظر عن ساعة الجهاز.
      final pastWall = HotelTimezone.fromInstant(
        DateTime.now().toUtc().subtract(const Duration(days: 2)),
      );
      expect(
        HotelTimeEngine.isOverdue(
          status: 'نشط',
          checkoutDate: hotelDayString(pastWall),
        ),
        isTrue,
      );
    });

    test('timeUntilNextHotelDay موجودة وداخل نطاق اليوم الفندقي', () {
      final until = HotelTimeEngine.timeUntilNextHotelDay();
      expect(until.inMilliseconds, greaterThan(0));
      expect(until.inHours, lessThanOrEqualTo(24));
    });

    test('حدّ القطع اليومي الموحد = Time.hotelDayBoundary (14:01)', () {
      expect(HotelTimeEngine.boundaryHour, Time.hotelDayBoundaryHour);
      expect(HotelTimeEngine.boundaryMinute, Time.hotelDayBoundaryMinute);
    });
  });

  group('حقول المزامنة — سلوك محفوظ لا يتغير', () {
    test(
      'قائمة دفع المزامنة (HotelDateHelper) لا تشمل حقول Appwrite المخبأة',
      () {
        // هذه الحقول موجودة في Appwrite ويجب مزامنتها بين الأجهزة.
        expect(
          HotelDateHelper.bookingComputedFields.contains('calculatedNights'),
          isFalse,
        );
        expect(
          HotelDateHelper.bookingComputedFields.contains('totalDueCached'),
          isFalse,
        );
        expect(
          HotelDateHelper.bookingComputedFields.contains('isFullyPaid'),
          isFalse,
        );
        // أما الحقول الديناميكية فتُزال قبل الدفع فقط.
        expect(
          HotelDateHelper.bookingComputedFields.contains('isOverdue'),
          isTrue,
        );
        expect(
          HotelDateHelper.bookingComputedFields.contains('stayDurationIso'),
          isTrue,
        );
      },
    );

    test('قائمة المحرك الموحد (HotelTimeEngine) محفوظة كما هي', () {
      expect(
        HotelTimeEngine.bookingComputedFields.contains('calculatedNights'),
        isTrue,
      );
      expect(
        HotelTimeEngine.bookingComputedFields.contains('isOverdue'),
        isTrue,
      );
    });

    test('stripComputedFieldsForEntity يزيل الحقول الديناميكية فقط', () {
      final payload = <String, dynamic>{
        'guestName': 'أحمد',
        'isOverdue': true,
        'needsCheckoutReview': true,
        'stayDurationIso': 'PT2H',
        'lastNightEpoch': 123,
        'calculatedNights': 3,
        'totalDueCached': 300,
      };
      final result = HotelDateHelper.stripComputedFieldsForEntity(
        'bookings',
        payload,
      );
      expect(result.containsKey('isOverdue'), isFalse);
      expect(result.containsKey('needsCheckoutReview'), isFalse);
      expect(result.containsKey('stayDurationIso'), isFalse);
      expect(result.containsKey('lastNightEpoch'), isFalse);
      // حقول المزامنة الفعلية تبقى كما هي.
      expect(result.containsKey('calculatedNights'), isTrue);
      expect(result.containsKey('totalDueCached'), isTrue);
      expect(result.containsKey('guestName'), isTrue);
    });
  });
}
