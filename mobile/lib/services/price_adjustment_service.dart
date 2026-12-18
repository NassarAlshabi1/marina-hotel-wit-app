import 'package:drift/drift.dart';
import 'package:uuid/uuid.dart';

import '../utils/hotel_time_engine.dart';
import '../utils/time.dart';
import 'auto_backup_manager.dart';
import 'booking_derived_fields_service.dart';
import 'daos/outbox_dao.dart';
import 'local_db.dart';
import 'package:marina_hotel_mobile/utils/debug_log.dart';

class PriceAdjustmentService {
  PriceAdjustmentService(this.db);
  final AppDatabase db;
  static const _uuid = Uuid();

  Future<PriceAdjustmentResult> applyRoomPriceChange({
    required String roomNumber,
    required double oldPrice,
    required double newPrice,
    required String appliedBy,
    String? reason,
    DateTime? effectiveFrom,
  }) async {
    final now = DateTime.now();
    final effectiveDate = effectiveFrom ?? now;
    final effectiveHotelDay = HotelTimeEngine.getHotelDayKey(
      dateTime: effectiveDate,
    );
    final oldPriceInt = oldPrice.round();
    final newPriceInt = newPrice.round();

    final room = await (db.select(
      db.rooms,
    )..where((r) => r.roomNumber.equals(roomNumber))).getSingleOrNull();

    if (room == null) {
      return PriceAdjustmentResult(
        success: false,
        error: 'الغرفة غير موجودة: $roomNumber',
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
      previousValue: Value(oldPriceInt.toDouble()),
      newValue: Value(newPriceInt.toDouble()),
      reason: Value(reason),
      effectiveDate: Value(effectiveDate.toIso8601String()),
      appliedBy: Value(appliedBy),
      hotelDayKey: Value(effectiveHotelDay),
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
        // نوعا الحقلين في عقد المزامنة double؛ القيمة نفسها صحيحة بلا كسور.
        'previousValue': oldPriceInt.toDouble(),
        'newValue': newPriceInt.toDouble(),
        'reason': reason,
        'effectiveDate': effectiveDate.toIso8601String(),
        'appliedBy': appliedBy,
        'hotelDayKey': effectiveHotelDay,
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
        price: Value(newPriceInt.toDouble()),
        updatedAt: Value(Time.nowEpoch()),
        lastModified: Value(Time.nowEpoch()),
        version: Value(room.version + 1),
      ),
    );

    // إنشاء outbox entry لتحديث سعر الغرفة
    await outboxDao.merge(
      entity: 'rooms',
      op: 'update',
      localUuid: room.localUuid,
      serverId: room.serverId,
      // نوع price في عقد المزامنة double؛ لا نرسل قيمة كسرية.
      payload: {'room_number': roomNumber, 'price': newPriceInt.toDouble()},
      clientTs: Time.nowEpoch(),
    );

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

      final oldTotal = nightsBefore.fold<int>(
        0,
        (sum, n) => sum + n.nightlyRate.round(),
      );

      // ─── إعادة حساب عبر EnhancedBookingCalculationService ───
      // المحرك يبقي الليالي المنقضية على baseRate المخزّن (تقسيم
      // الإقامة عند النقل)؛ لذلك تغيير السعر بتاريخ سريان ماضٍ يجب أن
      // يعيد تأسيس الليالي من تاريخ السريان فقط إلى السعر الجديد قبل
      // إعادة الحساب، وتبقى الليالي قبله بسعرها الأصلي. السريان
      // اليوم/المستقبل: ليلة اليوم وما بعدها بالجديد من تاريخه عبر
      // المحرك وسجل price_adjustments.
      try {
        // فقط الليالي المسعّرة أصلاً بسعر هذه الغرفة القديم — ليلة
        // قضاها الضيف في غرفة أخرى قبل النقل إليها لا تُمسّ ولو وقعت
        // بعد تاريخ السريان.
        final nightsToRebase = nightsBefore
            .where(
              (n) =>
                  n.baseRate.round() == oldPriceInt &&
                  n.baseRate.round() != newPriceInt,
            )
            .toList(growable: false);
        if (nightsToRebase.isNotEmpty) {
          final stamp = Time.nowEpoch();
          for (final night in nightsToRebase) {
            await (db.update(
              db.bookingNights,
            )..where((n) => n.localUuid.equals(night.localUuid))).write(
              BookingNightsCompanion(
                baseRate: Value(newPriceInt.toDouble()),
                updatedAt: Value(stamp),
                lastModified: Value(stamp),
                lastModifiedEpoch: Value(stamp),
              ),
            );
          }
          await outboxDao.mergeBatch([
            for (final night in nightsToRebase)
              <String, dynamic>{
                'entity': 'booking_nights',
                'op': 'update',
                'localUuid': night.localUuid,
                'payload': <String, dynamic>{
                  'localUuid': night.localUuid,
                  'baseRate': newPriceInt.toDouble(),
                },
                'clientTs': stamp,
              },
          ]);
        }
        await BookingDerivedFieldsService(
          db,
        ).refreshForBookingId(booking.id, forceRebuild: true);
      } catch (e) {
        dlog(() => '⚠️ خطأ في إعادة حساب حجز ${booking.id}: $e');
      }

      // حساب النتيجة بعد إعادة الحساب — على نفس مجموعة الليالي
      // المتأثرة (من تاريخ السريان) لا كل ليالي الإقامة.
      final nightsAfter =
          await (db.select(db.bookingNights)
                ..where((n) => n.bookingLocalId.equals(booking.id))
                ..where((n) => n.deletedAt.isNull())
                ..where(
                  (n) => n.hotelDayKey.isBiggerOrEqualValue(effectiveHotelDay),
                ))
              .get();

      final newTotal = nightsAfter.fold<int>(
        0,
        (sum, n) => sum + n.nightlyRate.round(),
      );
      final nightsAffected = nightsBefore.length;

      if (nightsAffected > 0 && oldTotal != newTotal) {
        bookingsAffected++;
        nightsUpdated += nightsAffected;
        auditEntries.add(
          'حجز ${booking.guestName}: ${oldTotal.toStringAsFixed(0)} → ${newTotal.toStringAsFixed(0)} ($nightsAffected ليلة)',
        );
      }
    }

    for (final entry in auditEntries) {
      await _createAuditLog(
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

    return (db.select(db.bookings)
          ..where((b) => b.roomNumber.equals(roomNumber))
          ..where((b) => b.deletedAt.isNull())
          ..where((b) => b.actualCheckout.isNull())
          ..where((b) => b.status.isIn(activeStatuses)))
        .get();
  }

  Future<void> _createAuditLog({
    required String action,
    required String details,
    required String performedBy,
  }) async {
    final now = DateTime.now();
    final epoch = Time.nowEpoch();
    await db
        .into(db.auditLogs)
        .insert(
          AuditLogsCompanion(
            localUuid: Value(_uuid.v4()),
            operationType: Value(action),
            entityType: const Value('booking_nights'),
            entityUuid: const Value(''),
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
    final newPriceInt = newPrice.round();
    final activeBookings = await _getActiveBookingsForRoom(roomNumber);

    int totalNightsAffected = 0;
    int totalOldAmount = 0;
    int totalNewAmount = 0;
    final bookingPreviews = <Map<String, dynamic>>[];

    for (final booking in activeBookings) {
      final nights = await (db.select(db.bookingNights)
            ..where((n) => n.bookingLocalId.equals(booking.id))
            ..where((n) => n.deletedAt.isNull())
            ..where((n) => n.hotelDayKey.isBiggerOrEqualValue(effectiveHotelDay)))
          .get();
      if (nights.isEmpty) continue;

      final adjustments = await (db.select(db.bookingPriceAdjustments)
            ..where((a) => a.bookingLocalUuid.equals(booking.localUuid))
            ..where((a) => a.isActive.equals(true))
            ..where((a) => a.deletedAt.isNull()))
          .get();

      int bookingOldTotal = 0;
      int bookingNewTotal = 0;
      for (final night in nights) {
        final nightDate = DateTime.tryParse(night.hotelDayKey);
        if (nightDate == null) continue;
        bookingOldTotal += night.nightlyRate.round();

        var adjustedRate = newPriceInt;
        if (booking.discount > 0 && booking.discountType != 'total') {
          final discountStart = booking.discountStartDate == null
              ? null
              : DateTime.tryParse(booking.discountStartDate!);
          final discountStartDay = discountStart == null
              ? null
              : DateTime.parse(
                  HotelTimeEngine.getHotelDayKey(dateTime: discountStart),
                );
          if (discountStartDay == null ||
              !nightDate.isBefore(discountStartDay)) {
            adjustedRate -= booking.discount.round();
          }
        }

        for (final adjustment in adjustments) {
          final start = DateTime.tryParse(adjustment.effectiveHotelDay);
          if (start == null || nightDate.isBefore(start)) continue;
          final end = adjustment.endHotelDay == null
              ? null
              : DateTime.tryParse(adjustment.endHotelDay!);
          if (end != null && nightDate.isAfter(end)) continue;

          var amount = adjustment.amount.round();
          if (adjustment.adjustmentMode == 'total') {
            final rangeNights = nights.where((candidate) {
              final date = DateTime.tryParse(candidate.hotelDayKey);
              return date != null &&
                  !date.isBefore(start) &&
                  (end == null || !date.isAfter(end));
            }).toList();
            if (rangeNights.isNotEmpty) {
              final index = rangeNights.indexWhere(
                (candidate) => candidate.hotelDayKey == night.hotelDayKey,
              );
              final base = amount ~/ rangeNights.length;
              amount =
                  base + (index >= 0 && index < amount % rangeNights.length ? 1 : 0);
            }
          }
          adjustedRate += adjustment.adjustmentType == 0 ? -amount : amount;
        }
        bookingNewTotal += adjustedRate.clamp(0, 1 << 31).toInt();
      }

      // الخصم الكلي يخص الإقامة كلها قبل التغيير وبعده بالقدر نفسه،
      // فلا يُطرح من مجموع الليالي المتأثرة وحده (كان يشوّه الفرق).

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
