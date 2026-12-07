// ============================================================================
//  Marina Hotel — انحدارية المغادرة الذرية (منطق refactor/performance-fixes-v2)
// ============================================================================
//  يغطي BookingsRepository.completeCheckoutAndRefreshRoomOccupancy وطبقة
//  الحماية من تسجيل المغادرة مرتين (P1 double-checkout):
//   ① المغادرة تسجّل الحجز «مكتمل» + actualCheckout وتُحدّث إشغال
//      الغرف في نفس المعاملة: الغرفة بلا حجوزات نشطة تصبح «شاغرة».
//   ② الغرفة التي لا يزال بها حجز نشط آخر (نمط السحب: حجز متزامن بلا
//      حجز محلي منافس) لا تصبح «شاغرة» عند مغادرة الحجز الأول.
//   ③ حرس الحتمية: بعد تسجيل actualCheckout لا يجوز استبداله بقيمة
//      مختلفة — update يرفض برسالة واضحة بدلاً من تضخيم الليالي.
//  لا mock — قاعدة SQLite حقيقية في الذاكرة.
// ============================================================================

// ignore_for_file: lines_longer_than_80_chars

import 'package:drift/drift.dart' as d;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:marina_hotel_mobile/services/local_db.dart';
import 'package:marina_hotel_mobile/services/payment_session_context.dart';
import 'package:marina_hotel_mobile/services/repositories/bookings_repository.dart';
import 'package:marina_hotel_mobile/services/repositories/rooms_repository.dart';
import 'package:marina_hotel_mobile/utils/time.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const rate = 100.0;
  late AppDatabase db;
  late RoomsRepository roomsRepo;
  late BookingsRepository bookingsRepo;

  setUp(() async {
    db = AppDatabase.forTesting(NativeDatabase.memory());
    roomsRepo = RoomsRepository(db);
    bookingsRepo = BookingsRepository(db);
    PaymentSessionContext.start(userId: 1, userName: 'اختبار');
    await roomsRepo.create(
      roomNumber: '101',
      type: 'عادية',
      price: rate,
      status: 'شاغرة',
    );
  });

  tearDown(() async {
    await db.close();
  });

  Future<Booking> fetchBooking(int id) =>
      (db.select(db.bookings)..where((b) => b.id.equals(id))).getSingle();

  Future<Room> fetchRoom(String roomNumber) => (db.select(
    db.rooms,
  )..where((r) => r.roomNumber.equals(roomNumber))).getSingle();

  test('① مغادرة ذرية: الحجز مكتمل + الغرفة تتحرر في المعاملة نفسها', () async {
    final id = await bookingsRepo.create(
      roomNumber: '101',
      guestName: 'أحمد',
      guestPhone: '0501234567',
      guestNationality: 'يمني',
      checkinDate: DateTime.now()
          .subtract(const Duration(days: 3))
          .toIso8601String(),
      status: 'نشط',
    );

    final updated = await bookingsRepo.completeCheckoutAndRefreshRoomOccupancy(
      id: id,
      actualCheckout: Time.nowIso(),
      calculatedNights: 3,
    );

    expect(updated, 1);
    final booking = await fetchBooking(id);
    expect(booking.status, 'مكتمل');
    expect(booking.actualCheckout, isNotNull);
    final room = await fetchRoom('101');
    expect(room.status, 'شاغرة');
  });

  test(
    '② غرفة بها حجز نشط آخر (نمط السحب) تبقى محجوزة بعد مغادرة الأول',
    () async {
      final id = await bookingsRepo.create(
        roomNumber: '101',
        guestName: 'أحمد',
        guestPhone: '0501234567',
        guestNationality: 'يمني',
        checkinDate: DateTime.now()
            .subtract(const Duration(days: 3))
            .toIso8601String(),
        status: 'نشط',
      );

      // حجز نشط ثانٍ لنفس الغرفة عبر DAO مباشرة — يحاكي حجزاً مسحوباً
      // من جهاز آخر (upsert السحب لا يمر بفحص الحجز المزدوج في المستودع).
      final syncedId = await bookingsRepo.dao.insertOne(
        BookingsCompanion(
          roomNumber: const d.Value('101'),
          guestName: const d.Value('سالم'),
          guestPhone: const d.Value('0509876543'),
          guestNationality: const d.Value('يمني'),
          checkinDate: d.Value(DateTime.now().toIso8601String()),
          status: const d.Value('نشط'),
          localUuid: const d.Value('pulled-booking-uuid'),
        ),
      );

      await bookingsRepo.completeCheckoutAndRefreshRoomOccupancy(
        id: id,
        actualCheckout: Time.nowIso(),
        calculatedNights: 3,
      );

      final room = await fetchRoom('101');
      expect(
        room.status,
        isNot('شاغرة'),
        reason: 'يجب أن تبقى الغرفة محجوزة ما دام الحجز المسحوب نشطاً',
      );
      // والحجز المسحوب نفسه لم يُمسّ.
      final synced = await fetchBooking(syncedId);
      expect(synced.status, 'نشط');
    },
  );

  test('③ حرس الحتمية: استبدال actualCheckout بقيمة مختلفة يُرفض', () async {
    final id = await bookingsRepo.create(
      roomNumber: '101',
      guestName: 'أحمد',
      guestPhone: '0501234567',
      guestNationality: 'يمني',
      checkinDate: DateTime.now()
          .subtract(const Duration(days: 3))
          .toIso8601String(),
      status: 'نشط',
    );

    final first = Time.nowIso();
    await bookingsRepo.completeCheckoutAndRefreshRoomOccupancy(
      id: id,
      actualCheckout: first,
      calculatedNights: 3,
    );

    // إعادة الضغط بوقت أحدث (مغادرة مبكرة/عادية ثانية) — يجب أن تُرفض
    // حتى لا تتمدد الليالي ويُنشأ مردود مزدوج.
    expect(
      () => bookingsRepo.update(
        id,
        status: 'مكتمل',
        actualCheckout: Time.nowIso(),
        calculatedNights: 4,
      ),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('لا يمكن تسجيل المغادرة مرتين'),
        ),
      ),
    );
  });
}
