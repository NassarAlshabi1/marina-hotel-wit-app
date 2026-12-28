import 'package:drift/drift.dart';
import 'package:uuid/uuid.dart';

import '../utils/debug_log.dart';
import '../utils/hotel_time_engine.dart';
import '../utils/time.dart';
import 'auto_backup_manager.dart';
import 'booking_derived_fields_service.dart';
import 'daos/outbox_dao.dart';
import 'local_db.dart';

class PriceAdjustmentService {
  PriceAdjustmentService(this.db);
  final AppDatabase db;
  static const _uuid = Uuid();

  /// ذرية: التعديل + سعر الغرفة + outbox + إعادة الحساب +
  /// التدقيق في معاملة واحدة — لا سعر بلا عملية رفع ولا عكس.
  Future<PriceAdjustmentResult> applyRoomPriceChange({
    required String roomNumber,
    required double oldPrice,
    required double newPrice,
    required String appliedBy,
    String? reason,
    DateTime? effectiveFrom,
  }) => db.transaction(
    () => _applyRoomPriceChangeInner(
      roomNumber: roomNumber,
      oldPrice: oldPrice,
      newPrice: newPrice,
      appliedBy: appliedBy,
      reason: reason,
      effectiveFrom: effectiveFrom,
    ),
  );

  Future<PriceAdjustmentResult> _applyRoomPriceChangeInner({
    required String roomNumber,
    required double oldPrice,
    required double newPrice,
    required String appliedBy,
    String? reason,
    DateTime? effectiveFrom,
  }) async {
    final now = HotelTimeEngine.calculationMoment();
    final effectiveDate = effectiveFrom ?? now;
    // منتصف الليل تمامًا من منتقي تاريخ يعني ذلك اليوم الفندقي
    // نفسه، لا اليوم السابق بحدّ 14:01.
    final isDateOnlyMidnight =
        effectiveDate.hour == 0 &&
        effectiveDate.minute == 0 &&
        effectiveDate.second == 0 &&
        effectiveDate.millisecond == 0;
    final effectiveHotelDay = isDateOnlyMidnight
        ? Time.dateToString(effectiveDate)
        : HotelTimeEngine.getHotelDayKey(dateTime: effectiveDate);
    final appliedAtEpoch = now.millisecondsSinceEpoch ~/ 1000;

    final room = await (db.select(
      db.rooms,
    )..where((r) => r.roomNumber.equals(roomNumber))).getSingleOrNull();

    if (room == null) {
      return PriceAdjustmentResult(
        success: false,
        error: 'الغرفة غير موجودة: $roomNumber',
      );
    }
    // نظير Kotlin 85cbd466: تعديل بلا هوية غرفة عالمية لا يُنشأ —
    // targetUuid فارغ يكسر الربط عبر الأجهزة صمتاً.
    if (room.localUuid.trim().isEmpty) {
      return PriceAdjustmentResult(
        success: false,
        error: 'الغرفة بلا معرّف UUID: $roomNumber',
      );
    }

    final adjustmentUuid = _uuid.v4();
    final adjustmentRecord = PriceAdjustmentsCompanion(
      localUuid: Value(adjustmentUuid),
      createdAt: Value(Time.nowEpoch()),
      updatedAt: Value(Time.nowEpoch()),
      lastModified: Value(Time.nowEpoch()),
      targetType: const Value('room'),
      targetUuid: Value(room.localUuid),
      adjustmentType: const Value('price_change'),
      previousValue: Value(
        oldPrice,
      ), // ✅ Wave 6b: double (no .round() truncation)
      newValue: Value(newPrice), // ✅ Wave 6b: double (no .round() truncation)
      reason: Value(reason),
      effectiveDate: Value(effectiveDate.toIso8601String()),
      appliedBy: Value(appliedBy),
      hotelDayKey: Value(effectiveHotelDay),
      appliedAt: Value(appliedAtEpoch),
      isReversed: const Value(false),
    );

    await db.into(db.priceAdjustments).insert(adjustmentRecord);

    // ─── إنشاء outbox entry لمزامنة price_adjustments ───
    // بدون هذا الإدخال، تغييرات سعر الغرفة لا تُرفع إلى Appwrite
    final outboxDao = OutboxDao(db);
    await outboxDao.merge(
      entity: 'price_adjustments',
      op: 'create',
      localUuid: adjustmentUuid,
      payload: {
        'targetType': 'room',
        'targetUuid': room.localUuid,
        'adjustmentType': 'price_change',
        'previousValue': oldPrice, // ✅ Wave 6b: double (no .round() truncation)
        'newValue': newPrice, // ✅ Wave 6b: double (no .round() truncation)
        'reason': reason,
        'effectiveDate': effectiveDate.toIso8601String(),
        'appliedBy': appliedBy,
        'hotelDayKey': effectiveHotelDay,
        'appliedAt': appliedAtEpoch,
        'isReversed': false,
      },
      clientTs: Time.nowEpoch(),
    );

    // ─── إصلاح BUG #1: تحديث سعر الغرفة في جدول rooms ───
    // كان الخطأ: لم يُحدَّث room.price، فأي إعادة حساب عبر
    // EnhancedBookingCalculationService كانت تقرأ السعر القديم
    // وتمسح تعديلات nightlyRate اليدوية.
    //
    // ─── إصلاح BUG المزامنة: إنشاء outbox entry لتحديث الغرفة ───
    // التحديث المباشر لـ rooms يتجاوز RoomsDao ولا يُنشئ outbox entry،
    // لذلك نُنشئه يدوياً لضمان مزامنة السعر الجديد.
    // ✅ bump version لتفعيل OCC عند الدفع لاحقاً
    await (db.update(
      db.rooms,
    )..where((r) => r.roomNumber.equals(roomNumber))).write(
      RoomsCompanion(
        price: Value(newPrice),
        updatedAt: Value(Time.nowEpoch()),
        lastModified: Value(Time.nowEpoch()),
        version: Value(room.version + 1),
      ),
    );

    // إنشاء outbox entry لتحديث سعر الغرفة — الكيان المحفوظ
    // كاملاً مع لقطة ما قبل التعديل (نظير Kotlin baseObject).
    final savedRoom = await (db.select(
      db.rooms,
    )..where((r) => r.roomNumber.equals(roomNumber))).getSingleOrNull();
    if (savedRoom != null) {
      await outboxDao.merge(
        entity: 'rooms',
        op: 'update',
        localUuid: room.localUuid,
        serverId: room.serverId,
        payload: savedRoom.toJson(),
        clientTs: Time.nowEpoch(),
        basePayload: room.toJson(),
      );
    }

    final activeBookings = await _getActiveBookingsForRoom(roomNumber);

    int nightsUpdated = 0;
    int bookingsAffected = 0;
    final auditEntries = <String>[];

    for (final booking in activeBookings) {
      // حساب عدد الليالي المتأثرة (قبل إعادة الحساب)
      final nightsBefore =
          await (db.select(db.bookingNights)
                ..where((n) => n.bookingLocalId.equals(booking.id))
                ..where((n) => n.deletedAt.isNull())
                ..where(
                  (n) => n.hotelDayKey.isBiggerOrEqualValue(effectiveHotelDay),
                ))
              .get();

      final oldTotal = nightsBefore.fold<double>(
        0,
        (sum, n) => sum + n.nightlyRate,
      );

      // ─── إعادة حساب عبر EnhancedBookingCalculationService ───
      // هذه الدالة تستخدم room.price الجديد كـ baseRate وتطبق
      // التخفيضات (legacy + booking_price_adjustments) بشكل صحيح
      // وتُحدّث جميع حقول booking_nights (baseRate, adjustment, finalRate, ...)
      try {
        await BookingDerivedFieldsService(
          db,
        ).refreshForBookingId(booking.id, forceRebuild: true);
      } catch (e) {
        dlog(() => '⚠️ خطأ في إعادة حساب حجز ${booking.id}: $e');
      }

      // حساب النتيجة بعد إعادة الحساب
      final nightsAfter =
          await (db.select(db.bookingNights)
                ..where((n) => n.bookingLocalId.equals(booking.id))
                ..where((n) => n.deletedAt.isNull()))
              .get();

      final newTotal = nightsAfter.fold<double>(
        0,
        (sum, n) => sum + n.nightlyRate,
      );
      final nightsAffected = nightsBefore.length;

      if (nightsAffected > 0 && (oldTotal - newTotal).abs() > 0.01) {
        bookingsAffected++;
        nightsUpdated += nightsAffected;
        auditEntries.add(
          'حجز ${booking.guestName}: ${oldTotal.toStringAsFixed(0)} → ${newTotal.toStringAsFixed(0)} ($nightsAffected ليلة)',
        );
      }
    }

    for (final entry in auditEntries) {
      await _createAuditLog(
        adjustmentUuid,
        action: 'price_adjustment_applied',
        details: entry,
        performedBy: appliedBy,
      );
    }

    await AutoBackupManager.instance.onDataChange(
      'price_adjustments',
      'INSERT',
      recordData: adjustmentRecord.toColumns(false),
    );

    return PriceAdjustmentResult(
      success: true,
      adjustmentUuid: adjustmentUuid,
      bookingsAffected: bookingsAffected,
      nightsUpdated: nightsUpdated,
      auditEntries: auditEntries,
    );
  }

  Future<List<Booking>> _getActiveBookingsForRoom(String roomNumber) async {
    final activeStatuses = [
      'مؤكد',
      'confirmed',
      'نشط',
      'active',
      'مسجل دخول',
      'checked_in',
    ];

    // استعلام مستهدف بالغرفة (نظير Kotlin 1aa92215) لا مسح جدول:
    // المرشحات بالغرفة والحالة في SQL، والمغادرة الفارغة نصياً
    // ('' أو مسافات) إقامة مفتوحة كـ NULL تماماً.
    final candidates =
        await (db.select(db.bookings)
              ..where((b) => b.roomNumber.equals(roomNumber))
              ..where((b) => b.deletedAt.isNull())
              ..where((b) => b.status.isIn(activeStatuses)))
            .get();
    return candidates
        .where((b) => (b.actualCheckout?.trim() ?? '').isEmpty)
        .toList();
  }

  Future<void> _createAuditLog(
    String entityUuid, {
    required String action,
    required String details,
    required String performedBy,
  }) async {
    final now = DateTime.now();
    final epoch = Time.nowEpoch();
    final auditUuid = _uuid.v4();
    await db
        .into(db.auditLogs)
        .insert(
          AuditLogsCompanion(
            localUuid: Value(auditUuid),
            operationType: Value(action),
            entityType: const Value('booking_nights'),
            // نظير Kotlin 85cbd466: التدقيق مربوط بهوية التعديل
            // نفسه لا ""، فيُتتبَّع أثره عبر الأجهزة.
            entityUuid: Value(entityUuid),
            previousState: const Value(null),
            newState: Value(details),
            performedBy: Value(performedBy),
            deviceId: const Value('app'),
            hotelDayKey: Value(HotelTimeEngine.getHotelDayKey(dateTime: now)),
            timestamp: Value(epoch),
            timestampIso: Value(now.toIso8601String()),
            isFinancial: const Value(true),
            createdAt: Value(epoch),
            // ✅ FIX: SyncFields مطلوبة في schema الـ DB — بدونها يفشل الإدراج
            updatedAt: Value(epoch),
            lastModified: Value(epoch),
            origin: const Value('local'),
            version: const Value(1),
            vectorClock: const Value('{}'),
          ),
        );
    // ✅ عقد المزامنة (2026-09-05): audit_logs ضمن النطاق الافتراضي
    // (pull/push + outbox delta sync) — الكاتب المحلي الوحيد لهذا الجدول
    // كان يكتب محلياً فقط فلا تصل سجلات التدقيق للأجهزة الأخرى.
    final outboxDao = OutboxDao(db);
    await outboxDao.merge(
      entity: 'audit_logs',
      op: 'create',
      localUuid: auditUuid,
      payload: <String, dynamic>{
        'local_uuid': auditUuid,
        'operation_type': action,
        'entity_type': 'booking_nights',
        'entity_uuid': entityUuid,
        'new_state': details,
        'performed_by': performedBy,
        'device_id': 'app',
        'hotel_day_key': HotelTimeEngine.getHotelDayKey(dateTime: now),
        'timestamp': epoch,
        'timestamp_iso': now.toIso8601String(),
        'is_financial': 1,
        'created_at': epoch,
        'updated_at': epoch,
        'last_modified': epoch,
        'origin': 'local',
        'version': 1,
      },
      clientTs: epoch,
    );
  }

  Future<List<PriceAdjustment>> getAdjustmentsForRoom(String roomUuid) async {
    return (db.select(db.priceAdjustments)
          ..where((p) => p.targetType.equals('room'))
          ..where((p) => p.targetUuid.equals(roomUuid))
          ..orderBy([(p) => OrderingTerm.desc(p.createdAt)]))
        .get();
  }

  Future<List<PriceAdjustment>> getAdjustmentsInDateRange(
    String startDate,
    String endDate,
  ) async {
    return (db.select(db.priceAdjustments)
          ..where((p) => p.hotelDayKey.isBiggerOrEqualValue(startDate))
          ..where((p) => p.hotelDayKey.isSmallerOrEqualValue(endDate))
          ..orderBy([(p) => OrderingTerm.desc(p.createdAt)]))
        .get();
  }

  Future<Map<String, dynamic>> previewPriceChange({
    required String roomNumber,
    required double newPrice,
    DateTime? effectiveFrom,
  }) async {
    final effectiveDate = effectiveFrom ?? DateTime.now();
    final effectiveHotelDay = HotelTimeEngine.getHotelDayKey(
      dateTime: effectiveDate,
    );

    final activeBookings = await _getActiveBookingsForRoom(roomNumber);

    int totalNightsAffected = 0;
    double totalOldAmount = 0;
    double totalNewAmount = 0;
    final bookingPreviews = <Map<String, dynamic>>[];

    for (final booking in activeBookings) {
      final nights =
          await (db.select(db.bookingNights)
                ..where((n) => n.bookingLocalId.equals(booking.id))
                ..where((n) => n.deletedAt.isNull())
                ..where(
                  (n) => n.hotelDayKey.isBiggerOrEqualValue(effectiveHotelDay),
                ))
              .get();

      if (nights.isEmpty) {
        continue;
      }

      double bookingOldTotal = 0;
      double bookingNewTotal = 0;

      for (final night in nights) {
        bookingOldTotal += night.nightlyRate;

        double adjustedRate = newPrice;
        if (booking.discount > 0 && booking.discountType != 'total') {
          adjustedRate = (newPrice - booking.discount).clamp(0.0, newPrice);
        }
        bookingNewTotal += adjustedRate;
      }

      totalNightsAffected += nights.length;
      totalOldAmount += bookingOldTotal;
      totalNewAmount += bookingNewTotal;

      bookingPreviews.add({
        'guestName': booking.guestName,
        'bookingUuid': booking.localUuid,
        'nightsAffected': nights.length,
        'oldTotal': bookingOldTotal,
        'newTotal': bookingNewTotal,
        'difference': bookingNewTotal - bookingOldTotal,
      });
    }

    return {
      'roomNumber': roomNumber,
      'effectiveDate': effectiveDate.toIso8601String(),
      'effectiveHotelDay': effectiveHotelDay,
      'bookingsAffected': activeBookings.length,
      'totalNightsAffected': totalNightsAffected,
      'totalOldAmount': totalOldAmount,
      'totalNewAmount': totalNewAmount,
      'totalDifference': totalNewAmount - totalOldAmount,
      'bookings': bookingPreviews,
    };
  }
}

class PriceAdjustmentResult {
  PriceAdjustmentResult({
    required this.success,
    this.error,
    this.adjustmentUuid,
    this.bookingsAffected = 0,
    this.nightsUpdated = 0,
    this.auditEntries = const [],
  });
  final bool success;
  final String? error;
  final String? adjustmentUuid;
  final int bookingsAffected;
  final int nightsUpdated;
  final List<String> auditEntries;
}
