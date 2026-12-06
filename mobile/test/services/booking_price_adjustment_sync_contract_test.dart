// ============================================================================
//  booking_price_adjustment_sync_contract_test.dart — 2026-12-07
// ============================================================================
//  ✅ اختبار انحدار لجذر «لماذا لا يُسحَب booking_price_adjustments»:
//
//  المشكلة المُصلَّحة (ثلاث طبقات في مسار الرفع):
//  1. المحوّل toJson كان يقرأ bookingUuid/appliedAt في fromJson (Wave 6b
//     غطّت السحب) لكنه لا يرسلهما أبداً — فلا يصل الرابط المحمول
//     booking_uuid إلى D1، وعند السحب على جهاز آخر تفشل ترجمة FK
//     (booking_local_uuid طبيعي قديم) ويستحيل الشفاء (healFromCache يحتاج
//     booking_uuid) → الصف يُؤجَّل ثم يُحجر → «لا يتم السحب».
//  2. حمولة إنشاء outbox لم تكن تحمل bookingUuid أصلاً.
//  3. حمولتا الإلغاء/التعديل كانتا جزئيتين — وعقد OutboxDao.merge هو
//     الاستبدال، فالإلغاء قبل رفع الإنشاء كان يستبدل حمولة الإنشاء
//     بسطر جزئي (amount افتراضي 0 على D1) — نفس نمط فقدان البيانات
//     الموثّق في OutboxDao.merge.
//
//  العقد بعد الإصلاح: كل حمولة outbox لـ booking_price_adjustments
//  (create/update) لقطة صف كاملة تحمل bookingUuid + bookingLocalUuid،
//  والمحوّل يرسل booking_uuid/applied_at على السلك.
// ============================================================================

import 'dart:convert';

import 'package:drift/drift.dart' hide isNotNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:marina_hotel_mobile/services/adapters/adapter_registry.dart';
import 'package:marina_hotel_mobile/services/adapters/source.dart';
import 'package:marina_hotel_mobile/services/booking_price_adjustment_service.dart';
import 'package:marina_hotel_mobile/services/local_db.dart';
import 'package:marina_hotel_mobile/utils/id.dart';
import 'package:marina_hotel_mobile/utils/time.dart';

void main() {
  late AppDatabase db;
  late BookingPriceAdjustmentService service;

  setUp(() {
    db = AppDatabase.forTesting(NativeDatabase.memory());
    service = BookingPriceAdjustmentService(db);
  });

  tearDown(() async {
    await db.close();
  });

  Future<Booking> seedBooking({required String bookingUuid}) async {
    final now = Time.nowEpoch();
    await db
        .into(db.rooms)
        .insert(
          RoomsCompanion(
            localUuid: Value(IdGen.uuid()),
            roomNumber: const Value('201'),
            type: const Value('standard'),
            price: const Value(15000),
            status: const Value('occupied'),
            createdAt: Value(now),
            updatedAt: Value(now),
            lastModified: Value(now),
          ),
        );
    final currentHotelDay = DateTime.parse(Time.hotelDayKey());
    final checkin = DateTime(
      currentHotelDay.year,
      currentHotelDay.month,
      currentHotelDay.day - 5,
      15,
    );
    await db
        .into(db.bookings)
        .insert(
          BookingsCompanion(
            localUuid: Value(bookingUuid),
            roomNumber: const Value('201'),
            guestName: const Value('ضيف العقد'),
            guestPhone: const Value('0500000000'),
            guestNationality: const Value('يمني'),
            checkinDate: Value(Time.dateToString(checkin)),
            status: const Value('checked_in'),
            discount: const Value(0),
            discountType: const Value('nightly'),
            calculatedNights: const Value(10),
            expectedNights: const Value(10),
            createdAt: Value(now),
            updatedAt: Value(now),
            lastModified: Value(now),
          ),
        );
    return (db.select(
      db.bookings,
    )..where((b) => b.localUuid.equals(bookingUuid))).getSingle();
  }

  Future<Map<String, dynamic>?> lastOutboxPayload(String localUuid) async {
    final rows = await (db.select(
      db.outbox,
    )..where((o) => o.localUuid.equals(localUuid))).get();
    if (rows.isEmpty) return null;
    return jsonDecode(rows.single.payload) as Map<String, dynamic>;
  }

  test(
    'إنشاء التعديل: الصف المحلي يحمل booking_uuid (الرابط المحمول) '
    'وحمولة outbox تحمله مع bookingLocalUuid — عقد الرفع',
    () async {
      final bookingUuid = IdGen.uuid();
      final booking = await seedBooking(bookingUuid: bookingUuid);

      final adjustment = await service.applyTemporaryAdjustment(
        bookingLocalUuid: bookingUuid,
        amount: 1000,
        type: AdjustmentType.discount,
        effectiveHotelDay: booking.checkinDate,
        endHotelDay: booking.checkinDate,
        reason: 'عقد الرفع',
        appliedBy: 'المدير',
      );

      // 1) الصف المحلي يخزّن uuid-cache المحمول (نفس عقد booking_nights).
      expect(adjustment.bookingLocalUuid, bookingUuid);
      expect(
        adjustment.bookingUuid,
        bookingUuid,
        reason:
            'booking_uuid (uuid-cache) يجب أن يُخزَّن عند الإنشاء — '
            'بدونه لا يحل رابط الحجز على بقية الأجهزة عند السحب '
            '(uuidCacheColumn في fk_rules + healFromCache)',
      );

      // 2) حمولة outbox للإنشاء تحمل الرابطين + الحقول الجوهرية.
      final payload = await lastOutboxPayload(adjustment.localUuid);
      expect(payload, isNotNull);
      expect(payload!['bookingLocalUuid'], bookingUuid);
      expect(
        payload['bookingUuid'],
        bookingUuid,
        reason:
            'الرابط المحمول booking_uuid يجب أن يرتفع مع الإنشاء — '
            'غيابه كان يقطع حل FK عند السحب على بقية الأجهزة',
      );
      expect(payload['amount'], 1000);
      expect(payload['effectiveHotelDay'], booking.checkinDate);
      expect(payload['isActive'], isTrue);
      expect(payload['lastModified'], isNotNull);

      // 3) المحوّل يرسل booking_uuid/applied_at على السلك (الرفع D1) —
      // appliedAt اختياري عند الإنشاء؛ العقد هو وجود المفتاحين على
      // السلك (قيمة null صريحة تمر كما هي، لا حذف المفتاح).
      final wire = AdapterRegistry.instance.bookingPriceAdjustments
          .toJsonForSource(adjustment, src: Source.appwrite);
      expect(wire['bookingUuid'], bookingUuid);
      expect(wire.containsKey('appliedAt'), isTrue);
      expect(wire['bookingLocalUuid'], bookingUuid);
      expect(wire['amount'], 1000);
    },
  );

  test(
    'إلغاء التعديل: الحمولة لقطة صف كاملة (عقد merge = استبدال) '
    '— لا تُبدَّل حمولة الإنشاء بسطر جزئي',
    () async {
      final bookingUuid = IdGen.uuid();
      final booking = await seedBooking(bookingUuid: bookingUuid);
      final adjustment = await service.applyTemporaryAdjustment(
        bookingLocalUuid: bookingUuid,
        amount: 1000,
        type: AdjustmentType.discount,
        effectiveHotelDay: booking.checkinDate,
        endHotelDay: booking.checkinDate,
        reason: 'عقد الإلغاء',
      );

      await service.cancelAdjustment(
        adjustmentUuid: adjustment.localUuid,
        cancelledBy: 'المدير',
      );

      final payload = await lastOutboxPayload(adjustment.localUuid);
      expect(payload, isNotNull);
      // الحقول الجوهرية تبقى في الحمولة بعد الإلغاء — اللقطة كاملة.
      expect(
        payload!['bookingUuid'],
        bookingUuid,
        reason:
            'الإلغاء كان يستبدل الحمولة بسطر جزئي بلا الرابط المحمول — '
            'إن رُفع قبل الإنشاء تُنشأ على D1 بلا booking_uuid',
      );
      expect(payload['bookingLocalUuid'], bookingUuid);
      expect(payload['amount'], 1000);
      expect(payload['effectiveHotelDay'], booking.checkinDate);
      expect(payload['cancelledBy'], 'المدير');
      expect(payload['cancelledAt'], isNotNull);
      expect(payload.containsKey('isActive'), isTrue);
      // لا يوجد مفتاح ليس عموداً في الجدول (updatedBy السابق كان وهمياً).
      expect(payload.containsKey('updatedBy'), isFalse);
    },
  );

  test(
    'تعديل التعديل: الحمولة لقطة صف كاملة تحمل الرابط والقيم الجديدة '
    'وappliedBy — لا updatedBy الوهمي',
    () async {
      final bookingUuid = IdGen.uuid();
      final booking = await seedBooking(bookingUuid: bookingUuid);
      final adjustment = await service.applyTemporaryAdjustment(
        bookingLocalUuid: bookingUuid,
        amount: 1000,
        type: AdjustmentType.discount,
        effectiveHotelDay: booking.checkinDate,
        reason: 'عقد التعديل',
      );

      await service.updateAdjustment(
        adjustmentUuid: adjustment.localUuid,
        amount: 750,
        mode: AdjustmentMode.perNight,
        effectiveHotelDay: booking.checkinDate,
        updatedBy: 'المشرف',
      );

      final payload = await lastOutboxPayload(adjustment.localUuid);
      expect(payload, isNotNull);
      expect(payload!['bookingUuid'], bookingUuid);
      expect(payload['bookingLocalUuid'], bookingUuid);
      expect(payload['amount'], 750);
      expect(payload['appliedBy'], 'المشرف');
      expect(payload.containsKey('updatedBy'), isFalse);
      expect(payload['lastModified'], isNotNull);
    },
  );
}
