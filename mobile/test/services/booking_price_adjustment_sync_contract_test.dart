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
import 'package:shared_preferences/shared_preferences.dart';
import 'package:marina_hotel_mobile/services/adapters/adapter_registry.dart';
import 'package:marina_hotel_mobile/services/adapters/source.dart';
import 'package:marina_hotel_mobile/services/booking_derived_fields_service.dart';
import 'package:marina_hotel_mobile/services/booking_price_adjustment_service.dart';
import 'package:marina_hotel_mobile/services/guest_price_adjustment_service.dart';
import 'package:marina_hotel_mobile/services/guest_settlement_engine.dart';
import 'package:marina_hotel_mobile/services/local_db.dart';
import 'package:marina_hotel_mobile/services/repositories/bookings_repository.dart';
import 'package:marina_hotel_mobile/utils/id.dart';
import 'package:marina_hotel_mobile/utils/time.dart';

void main() {
  late AppDatabase db;
  late BookingPriceAdjustmentService service;

  // التفاوض عبر خدمة التسوية مباشرة — لا مسار موازٍ قديم.
  Future<({BookingPriceAdjustment adjustment, bool isDuplicate})>
  negotiateViaService({
    required String bookingLocalUuid,
    required int amount,
    required AdjustmentType type,
    required String appliedBy,
    String? reason,
    DateTime? now,
    String? effectiveHotelDay,
    bool overlapAcknowledged = false,
    bool legacyAcknowledged = false,
  }) async {
    final booking = await (db.select(
      db.bookings,
    )..where((b) => b.localUuid.equals(bookingLocalUuid))).getSingle();
    final fromDay = GuestSettlementEngine.parseDay(
      effectiveHotelDay ?? Time.hotelDayKey(now: now),
    )!;
    final guestService = GuestPriceAdjustmentService(db);
    if (type == AdjustmentType.discount) {
      final adjustment = await guestService.negotiateDecrease(
        bookingId: booking.id,
        decreasePerNight: amount,
        fromDay: fromDay,
        appliedBy: appliedBy,
        reason: reason,
        now: now,
        overlapAcknowledged: overlapAcknowledged,
        legacyAcknowledged: legacyAcknowledged,
      );
      return (adjustment: adjustment, isDuplicate: false);
    }
    final created = await guestService.negotiate(
      bookingId: booking.id,
      increasePerNight: amount,
      fromDay: fromDay,
      appliedBy: appliedBy,
      reason: reason,
      now: now,
      overlapAcknowledged: overlapAcknowledged,
      legacyAcknowledged: legacyAcknowledged,
    );
    final active = await guestService.activeAdjustments(booking.id);
    final adjustment = active.lastWhere(
      (adj) =>
          adj.adjustmentType == 1 &&
          GuestSettlementEngine.wholeAmount(adj.amount) == amount &&
          adj.effectiveHotelDay == GuestSettlementEngine.formatDay(fromDay) &&
          (reason == null || (adj.reason?.contains(reason.trim()) ?? false)),
      orElse: () => active.last,
    );
    return (adjustment: adjustment, isDuplicate: !created);
  }

  setUp(() {
    SharedPreferences.setMockInitialValues({
      'current_user': jsonEncode({
        'username': 'tester',
        'user_type': 'manager',
        'permissions': <String>[],
      }),
    });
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
    final booking = await (db.select(
      db.bookings,
    )..where((b) => b.localUuid.equals(bookingUuid))).getSingle();
    // دفتر ليالٍ مخزن بأساساته: تعديل رجعي فوق ماضٍ بلا أساس
    // مخزن مرفوض بعقد التسوية.
    await BookingDerivedFieldsService(db).refreshForBookingId(
      booking.id,
      enqueueOutbox: false,
    );
    await db.delete(db.outbox).go();
    return booking;
  }

  Future<List<OutboxData>> outboxByEntity(String entity) async {
    return (db.select(
      db.outbox,
    )..where((o) => o.entity.equals(entity))).get();
  }

  Map<String, dynamic> payloadOf(OutboxData row) =>
      jsonDecode(row.payload) as Map<String, dynamic>;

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
      // المنفّذ من الجلسة لا ادعاء المستدعي.
      expect(payload['cancelledBy'], 'tester');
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
        reason: 'تصحيح موثق',
      );

      final payload = await lastOutboxPayload(adjustment.localUuid);
      expect(payload, isNotNull);
      expect(payload!['bookingUuid'], bookingUuid);
      expect(payload['bookingLocalUuid'], bookingUuid);
      expect(payload['amount'], 750);
      expect(payload['appliedBy'], 'tester');
      expect(payload.containsKey('updatedBy'), isFalse);
      expect(payload['lastModified'], isNotNull);
    },
  );

  test(
    'إنشاء تعديل سعر يرفع الليالي المعاد بناؤها وإجماليات الحجز بعلامة '
    'تعديل السعر، وappliedAt بالثواني في الصف والحمولة',
    () async {
      final bookingUuid = IdGen.uuid();
      final booking = await seedBooking(bookingUuid: bookingUuid);
      final beforeSec = Time.nowEpoch();

      final adjustment = await service.applyTemporaryAdjustment(
        bookingLocalUuid: bookingUuid,
        amount: 1000,
        type: AdjustmentType.discount,
        effectiveHotelDay: booking.checkinDate,
        endHotelDay: booking.checkinDate,
        reason: 'رفع الليالي',
      );

      expect(adjustment.appliedAt, isNotNull);
      expect(adjustment.appliedAt, greaterThanOrEqualTo(beforeSec));
      expect(
        adjustment.appliedAt,
        lessThanOrEqualTo(
          BookingPriceAdjustmentService.appliedAtMillisThreshold,
        ),
      );
      final adjPayload = await lastOutboxPayload(adjustment.localUuid);
      expect(adjPayload!['appliedAt'], adjustment.appliedAt);

      final nightRows = await outboxByEntity('booking_nights');
      expect(nightRows, isNotEmpty);
      for (final row in nightRows) {
        expect(payloadOf(row)['__upload_booking_totals'], 1);
        expect(payloadOf(row)['bookingUuidCache'], bookingUuid);
      }
      final discounted = nightRows
          .map(payloadOf)
          .where((p) => p['hotelDayKey'] == booking.checkinDate)
          .toList();
      expect(discounted, hasLength(1));
      expect(discounted.single['finalRate'], 14000);

      final bookingRows = await outboxByEntity('bookings');
      expect(bookingRows, hasLength(1));
      final bookingPayload = payloadOf(bookingRows.single);
      expect(bookingPayload['__upload_booking_totals'], 1);
      expect(bookingPayload['totalDueCached'], isNotNull);
    },
  );

  test(
    'إعادة الحساب بعد مزامنة لا ترفع ليالي ولا إجماليات (لا صدى)',
    () async {
      final bookingUuid = IdGen.uuid();
      final booking = await seedBooking(bookingUuid: bookingUuid);
      await service.applyTemporaryAdjustment(
        bookingLocalUuid: bookingUuid,
        amount: 1000,
        type: AdjustmentType.discount,
        effectiveHotelDay: booking.checkinDate,
        endHotelDay: booking.checkinDate,
        reason: 'قبل المزامنة',
      );
      await db.delete(db.outbox).go();

      await service.recalculateAfterSync(booking.id);

      expect(await outboxByEntity('booking_nights'), isEmpty);
      expect(await outboxByEntity('bookings'), isEmpty);
    },
  );

  test('تعديل وإلغاء تعديل السعر يرفعان الليالي والإجماليات', () async {
    final bookingUuid = IdGen.uuid();
    final booking = await seedBooking(bookingUuid: bookingUuid);
    final adjustment = await service.applyTemporaryAdjustment(
      bookingLocalUuid: bookingUuid,
      amount: 1000,
      type: AdjustmentType.surcharge,
      effectiveHotelDay: booking.checkinDate,
      reason: 'زيادة قابلة للتعديل',
    );
    await db.delete(db.outbox).go();

    await service.updateAdjustment(
      adjustmentUuid: adjustment.localUuid,
      amount: 2000,
      mode: AdjustmentMode.perNight,
      effectiveHotelDay: booking.checkinDate,
      reason: 'تصحيح موثق',
    );
    var nightRows = await outboxByEntity('booking_nights');
    expect(nightRows, isNotEmpty);
    expect(
      nightRows
          .map(payloadOf)
          .every(
            (p) => p['__upload_booking_totals'] == 1,
          ),
      isTrue,
    );
    expect(await outboxByEntity('bookings'), hasLength(1));
    await db.delete(db.outbox).go();

    await service.cancelAdjustment(adjustmentUuid: adjustment.localUuid);
    nightRows = await outboxByEntity('booking_nights');
    expect(nightRows, isNotEmpty);
    expect(await outboxByEntity('bookings'), hasLength(1));
  });

  test(
    'التفاوض ذرّي بإعادة بناء كنونية: تعديل وليالٍ وإجماليات معاً، '
    'والتكرار لا يضيف سجلاً',
    () async {
      final bookingUuid = IdGen.uuid();
      final seeded = await seedBooking(bookingUuid: bookingUuid);
      final now = DateTime.now();

      final first = await negotiateViaService(
        bookingLocalUuid: bookingUuid,
        amount: 500,
        type: AdjustmentType.surcharge,
        appliedBy: 'المدير',
        reason: 'تفاوض متفق عليه',
        effectiveHotelDay: seeded.checkinDate,
        now: now,
      );
      expect(first.isDuplicate, isFalse);
      expect(
        first.adjustment.appliedAt,
        now.millisecondsSinceEpoch ~/ 1000,
      );
      expect(await outboxByEntity('booking_nights'), isNotEmpty);
      expect(await outboxByEntity('bookings'), hasLength(1));
      final nights = await (db.select(
        db.bookingNights,
      )..where((n) => n.deletedAt.isNull())).get();
      expect(nights, isNotEmpty);
      expect(
        nights
            .where((n) => n.hotelDayKey.compareTo(Time.hotelDayKey()) <= 0)
            .every((n) => n.finalRate == 15500),
        isTrue,
        reason: nights.map((n) => '${n.hotelDayKey}:${n.finalRate}').join(','),
      );

      final duplicate = await negotiateViaService(
        bookingLocalUuid: bookingUuid,
        amount: 500,
        type: AdjustmentType.surcharge,
        appliedBy: 'المدير',
        reason: 'تفاوض متفق عليه',
        effectiveHotelDay: seeded.checkinDate,
        now: now.add(const Duration(seconds: 5)),
      );
      expect(duplicate.isDuplicate, isTrue);
      expect(duplicate.adjustment.localUuid, first.adjustment.localUuid);
      final adjustments = await db.select(db.bookingPriceAdjustments).get();
      expect(adjustments, hasLength(1));
    },
  );

  test(
    'appliedAt الميلي الإرثي يُطبَّع بالثواني عند القراءة والكتابة',
    () async {
      final bookingUuid = IdGen.uuid();
      final booking = await seedBooking(bookingUuid: bookingUuid);
      final adjustment = await service.applyTemporaryAdjustment(
        bookingLocalUuid: bookingUuid,
        amount: 1000,
        type: AdjustmentType.surcharge,
        effectiveHotelDay: booking.checkinDate,
        reason: 'ميلي إرثي',
      );
      const millis = 1766000000000;
      await (db.update(
        db.bookingPriceAdjustments,
      )..where((a) => a.localUuid.equals(adjustment.localUuid))).write(
        const BookingPriceAdjustmentsCompanion(
          appliedAt: Value(millis),
        ),
      );

      final read = await service.getActiveAdjustments(bookingUuid);
      expect(read.single.appliedAt, millis ~/ 1000);

      await service.updateAdjustment(
        adjustmentUuid: adjustment.localUuid,
        amount: 1500,
        mode: AdjustmentMode.perNight,
        effectiveHotelDay: booking.checkinDate,
        reason: 'تصحيح موثق',
      );
      final stored = await (db.select(
        db.bookingPriceAdjustments,
      )..where((a) => a.localUuid.equals(adjustment.localUuid))).getSingle();
      expect(stored.appliedAt, millis ~/ 1000);
      final payload = await lastOutboxPayload(adjustment.localUuid);
      expect(payload!['appliedAt'], millis ~/ 1000);
    },
  );

  test(
    'حذف الحجز بلا يتامى: التعديلات والليالي حذف ناعم مع tombstone outbox',
    () async {
      final bookingUuid = IdGen.uuid();
      final booking = await seedBooking(bookingUuid: bookingUuid);
      await service.applyTemporaryAdjustment(
        bookingLocalUuid: bookingUuid,
        amount: 1000,
        type: AdjustmentType.surcharge,
        effectiveHotelDay: booking.checkinDate,
        reason: 'قبل الحذف',
      );
      await db.delete(db.outbox).go();

      final result = await BookingsRepository(db).delete(booking.id);
      expect(result, 1);

      final adjustments = await db.select(db.bookingPriceAdjustments).get();
      expect(adjustments, isNotEmpty);
      expect(
        adjustments.every((a) => a.deletedAt != null && !a.isActive),
        isTrue,
      );
      final nights = await db.select(db.bookingNights).get();
      expect(nights, isNotEmpty);
      expect(nights.every((n) => n.deletedAt != null), isTrue);

      final adjDeletes = (await outboxByEntity(
        'booking_price_adjustments',
      )).where((r) => r.op == 'delete').toList();
      expect(adjDeletes, hasLength(adjustments.length));
      final nightDeletes = (await outboxByEntity(
        'booking_nights',
      )).where((r) => r.op == 'delete').toList();
      expect(nightDeletes, hasLength(nights.length));
      expect(
        nightDeletes
            .map(payloadOf)
            .every(
              (p) =>
                  p['__upload_booking_totals'] == 1 && p['deletedAt'] != null,
            ),
        isTrue,
      );
      expect(
        (await outboxByEntity('bookings')).single.op,
        'delete',
      );
    },
  );
}
