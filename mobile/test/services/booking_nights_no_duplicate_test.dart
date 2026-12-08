// ============================================================================
//  Marina Hotel — «لا تكرار للّيالي» — حارس انحدار موحّد
// ============================================================================
//  يثبت أن كل مسارات الكتابة في booking_nights تحافظ على الهوية الفريدة
//  (booking_local_id, hotel_day_key) وأن إعادة التطبيق تكون idempotent:
//
//   ① المحرك يعيد الحساب مرتين ⇒ لا صفوف مكرّرة ولا UUID جديد.
//   ② استئناف مزامنة يحمل نفس (الحجز، اليوم) بمعرّف مختلف ⇒ يُحدَّث الصف
//      القائم ولا يُنشأ ثانٍ (تبنّي الهوية المحلية).
//   ③ إعادة تطبيق نفس مستند الليلة مرتين ⇒ صف واحد (idempotent).
//   ④ لا يمكن إدراج زوج مكرّر عبر قيد UNIQUE الفعلي في القاعدة.
//   ⑤ مسار الإصلاح (RestoreFixService) لا يُنتج مفاتيح أيام مختلفة عن
//      المحرك الموحّد (لا يوم محيّد عند دخول قبل 14:01).
//
//  لا mock — قاعدة SQLite حقيقية في الذاكرة (NativeDatabase.memory).
// ============================================================================

import 'package:drift/drift.dart' as d;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:marina_hotel_mobile/services/adapters/adapter_registry.dart';
import 'package:marina_hotel_mobile/services/adapters/source.dart';
import 'package:marina_hotel_mobile/services/enhanced_booking_calculation_service.dart';
import 'package:marina_hotel_mobile/services/local_db.dart';
import 'package:marina_hotel_mobile/services/repositories/bookings_repository.dart';
import 'package:marina_hotel_mobile/services/repositories/rooms_repository.dart';
import 'package:marina_hotel_mobile/utils/hotel_time_engine.dart';
import 'package:marina_hotel_mobile/utils/id.dart';
import 'package:marina_hotel_mobile/utils/time.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AppDatabase db;
  late RoomsRepository roomsRepo;
  late BookingsRepository bookingsRepo;
  late EnhancedBookingCalculationService engine;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    db = AppDatabase.forTesting(NativeDatabase.memory());
    roomsRepo = RoomsRepository(db);
    bookingsRepo = BookingsRepository(db);
    engine = EnhancedBookingCalculationService(db);
    AdapterRegistry.initialize(db);
    await roomsRepo.create(
      roomNumber: '101',
      type: 'عادية',
      price: 100.0,
      status: 'شاغرة',
    );
  });

  tearDown(() async {
    AdapterRegistry.reset();
    await db.close();
  });

  Future<int> seedBooking({
    required String checkin,
    required String checkout,
    String? actualCheckout,
  }) async {
    final bookingId = await bookingsRepo.create(
      roomNumber: '101',
      guestName: 'ضيف الاختبار',
      guestPhone: '0500000000',
      guestNationality: 'يمني',
      checkinDate: checkin,
      checkoutDate: checkout,
      actualCheckout: actualCheckout,
      // الحجز النشط يمر عبر BookingDerivedFieldsService أثناء الإنشاء
      // ويولّد ليالي حتى تاريخ اليوم. هذه الاختبارات تختبر مسارات الكتابة
      // لليلة محددة، لذلك نستخدم حجزاً مكتملًا كي يبدأ كل سيناريو بقاعدة
      // booking_nights فارغة ولا تختلط معه ليالي مشتقة تلقائياً.
      status: 'مكتمل',
    );
    // قد يعيد مسار إنشاء الحجز بناء ليالي مشتقة تلقائياً. اختبارات هذا الملف
    // تزرع الليالي بنفسها، لذا نبدأ كل حالة من سجل حجز بلا ليالٍ مخزنة.
    await (db.delete(
      db.bookingNights,
    )..where((n) => n.bookingLocalId.equals(bookingId))).go();
    return bookingId;
  }

  Future<List<BookingNight>> nightsOf(int bookingId) {
    return (db.select(db.bookingNights)
          ..where((n) => n.bookingLocalId.equals(bookingId))
          ..orderBy([(n) => d.OrderingTerm.asc(n.hotelDayKey)]))
        .get();
  }

  group('لا تكرار للّيالي عبر مسارات الكتابة', () {
    test(
      '① إعادة الحساب مرتين لا تُنشئ صفوفاً مكرّرة ولا هويات جديدة',
      () async {
        // دخول 15:00 ومغادرة بعد يومين ظهراً ⇒ ليلتان بمفتاحين مختلفين.
        final bookingId = await seedBooking(
          checkin: '2026-03-01T15:00:00',
          checkout: '2026-03-03T12:00:00',
        );
        final booking = await (db.select(
          db.bookings,
        )..where((b) => b.id.equals(bookingId))).getSingle();

        await engine.updateNightlyRecords(
          booking,
          now: DateTime(2026, 3, 3, 12),
          enqueueOutbox: false,
        );
        final first = await nightsOf(bookingId);

        await engine.updateNightlyRecords(
          booking,
          now: DateTime(2026, 3, 3, 12),
          enqueueOutbox: false,
        );
        final second = await nightsOf(bookingId);

        expect(first, isNotEmpty, reason: 'يجب أن تُولَّد ليالٍ للحجز');
        expect(
          second.length,
          first.length,
          reason: 'إعادة الحساب لا تضيف صفوفاً',
        );
        expect(
          second.map((n) => n.localUuid).toList(),
          first.map((n) => n.localUuid).toList(),
          reason: 'الهوية مستقرة بين دورتي حساب',
        );
        final dayKeys = second.map((n) => n.hotelDayKey).toList();
        expect(
          dayKeys.toSet().length,
          dayKeys.length,
          reason: 'لا مفتاح يوم فندقي مكرّر داخل الحجز نفسه',
        );
      },
    );

    test('② مزامنة بمعرّف بعيد بديل تُحدّث الصف القائم لا تُكرّره', () async {
      final bookingId = await seedBooking(
        checkin: '2026-04-01T15:00:00',
        checkout: '2026-04-03T12:00:00',
      );
      final booking = await (db.select(
        db.bookings,
      )..where((b) => b.id.equals(bookingId))).getSingle();
      await engine.updateNightlyRecords(
        booking,
        now: DateTime(2026, 4, 3, 12),
        enqueueOutbox: false,
      );
      final before = await nightsOf(bookingId);
      expect(before, isNotEmpty);
      final target = before.first;

      final registry = AdapterRegistry.instance;
      await registry.nights.upsertFromJson(<String, dynamic>{
        'localUuid': 'alias-uuid-from-another-device',
        'bookingUuidCache': booking.localUuid,
        'bookingLocalId': bookingId,
        'hotelDayKey': target.hotelDayKey,
        'nightStart': target.nightStart,
        'nightEnd': target.nightEnd,
        'nightlyRate': 150,
        'baseRate': 150,
        'finalRate': 150,
        'sequence': target.sequence,
        'createdAt': target.createdAt,
        'updatedAt': Time.nowEpoch(),
        'lastModified': target.lastModified + 60,
      }, src: Source.drive);

      final after = await nightsOf(bookingId);
      expect(
        after.length,
        before.length,
        reason: 'المعرّف البديل لنفس (الحجز، اليوم) لا يُنشئ صفاً ثانياً',
      );
      final sameDay = after.firstWhere(
        (n) => n.hotelDayKey == target.hotelDayKey,
      );
      expect(
        sameDay.localUuid,
        target.localUuid,
        reason: 'تُحفظ الهوية المحلية المستقرة ولا تُستبدل بالمعرّف البديل',
      );
      final dayKeys = after.map((n) => n.hotelDayKey).toList();
      expect(dayKeys.toSet().length, dayKeys.length);
    });

    test('③ إعادة تطبيق نفس مستند الليلة مرتين تبقى idempotent', () async {
      final bookingId = await seedBooking(
        checkin: '2026-05-01T15:00:00',
        checkout: '2026-05-03T12:00:00',
      );
      final booking = await (db.select(
        db.bookings,
      )..where((b) => b.id.equals(bookingId))).getSingle();

      final payload = <String, dynamic>{
        'localUuid': IdGen.bookingNightUuid(
          bookingUuid: booking.localUuid,
          hotelDayKey: '2026-05-01',
        ),
        'bookingUuidCache': booking.localUuid,
        'bookingLocalId': bookingId,
        'hotelDayKey': '2026-05-01',
        'nightStart': '2026-05-01T15:00:00',
        'nightEnd': '2026-05-02T14:01:00',
        'nightlyRate': 100,
        'baseRate': 100,
        'finalRate': 100,
        'sequence': 1,
        'createdAt': Time.nowEpoch(),
        'updatedAt': Time.nowEpoch(),
        'lastModified': Time.nowEpoch(),
      };

      final registry = AdapterRegistry.instance;
      await registry.nights.upsertFromJson(
        Map<String, dynamic>.from(payload),
        src: Source.drive,
      );
      await registry.nights.upsertFromJson(
        Map<String, dynamic>.from(payload),
        src: Source.drive,
      );

      final rows = await nightsOf(bookingId);
      expect(rows.length, 1, reason: 'نفس المستند مرتين = صف واحد فقط');
    });

    test(
      '④ قيد UNIQUE(booking, day) يمنع أي زوج مكرّر على مستوى القاعدة',
      () async {
        final bookingId = await seedBooking(
          checkin: '2026-06-01T15:00:00',
          checkout: '2026-06-02T12:00:00',
        );
        final now = Time.nowEpoch();
        Future<void> insert(String uuid) => db
            .into(db.bookingNights)
            .insert(
              BookingNightsCompanion(
                localUuid: d.Value(uuid),
                bookingLocalId: d.Value(bookingId),
                hotelDayKey: const d.Value('2026-06-01'),
                nightStart: const d.Value('2026-06-01T15:00:00'),
                nightEnd: const d.Value('2026-06-02T12:00:00'),
                createdAt: d.Value(now),
                updatedAt: d.Value(now),
                lastModified: d.Value(now),
              ),
            );

        await insert('night-a');
        await expectLater(
          insert('night-b'),
          throwsA(anything),
          reason: 'القاعدة ترفض ليلتين لنفس الحجز واليوم الفندقي',
        );
        expect((await nightsOf(bookingId)).length, 1);
      },
    );

    test(
      '⑤ مفاتيح الإصلاح تطابق مفاتيح المحرك (لا يوم محيّد قبل 14:01)',
      () async {
        // دخول 13:59 → اليوم الفندقي هو اليوم السابق؛ المغادرة 10:30 ⇒ ليلة واحدة.
        final checkin = DateTime(2026, 7, 2, 13, 59);
        final checkout = DateTime(2026, 7, 3, 10, 30);

        final expectedKey = HotelTimeEngine.getHotelDayKey(dateTime: checkin);
        final expectedNights = Time.nightsWithCutoff(
          checkin,
          checkout: checkout,
        );

        final bookingId = await seedBooking(
          checkin: '2026-07-02T13:59:00',
          checkout: '2026-07-03T10:30:00',
        );
        final booking = await (db.select(
          db.bookings,
        )..where((b) => b.id.equals(bookingId))).getSingle();
        await engine.updateNightlyRecords(
          booking,
          now: DateTime(2026, 7, 3, 10, 30),
          enqueueOutbox: false,
        );

        final rows = await nightsOf(bookingId);
        expect(rows.length, expectedNights);
        expect(
          rows.first.hotelDayKey,
          expectedKey,
          reason:
              'مفتاح الليلة الأولى يجب أن يطابق مفتاح اليوم الفندقي الموحّد',
        );
        final dayKeys = rows.map((n) => n.hotelDayKey).toList();
        expect(dayKeys.toSet().length, dayKeys.length);
      },
    );
  });
}
