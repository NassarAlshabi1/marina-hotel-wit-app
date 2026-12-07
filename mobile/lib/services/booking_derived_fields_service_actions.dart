part of 'booking_derived_fields_service.dart';

/// مسؤولية مستخرجة من BookingDerivedFieldsService (class-metrics).
/// بلا `on` لأن `on C` مع `class C with M` غير صالح في Dart؛
/// الأعضاء المطلوبة معلنة هنا كمجردة ويوفّرها الصنف.
mixin BookingDerivedFieldsServiceActions {
  Future<void> _promoteProvisionalBooking(
    int bookingId, {
    required bool enqueueOutbox,
  });

  Future<void> _refreshForBookingInTransaction(
    Booking booking, {
    DateTime? now,
    bool forceRebuild,
    bool enqueueOutbox,
  });
  AppDatabase get db;

  Future<void> _refreshCompletedStay(
    Booking booking, {
    required EnhancedBookingCalculationService calcService,
    required DateTime moment,
    required int stamp,
    required String stampIso,
    required bool enqueueOutbox,
  }) async {
    int totalDue;
    int totalPaid;
    int? totalNights;

    final summary = await calcService.refreshCompletedStay(
      booking,
      enqueueOutbox: enqueueOutbox,
    );
    if (summary != null) {
      totalDue = summary.totalDue;
      totalPaid = summary.totalPaid;
      totalNights = summary.totalNights;
    } else if (booking.totalDueCached > 0) {
      // No nights on this device yet; the locally computed total is the best
      // historical figure available.
      totalDue = booking.totalDueCached.round();
      totalPaid = await calcService.totalPaymentsForBooking(booking);
    } else {
      // No nights and no trusted total (fresh device or restore). Estimate
      // from the current rate without persisting nights, so the stay is not
      // reported as fully paid; synced nights replace this estimate.
      final calculation = await calcService.calculateForBooking(
        booking,
        now: moment,
      );
      totalDue = calculation.financialSummary.totalDue;
      totalPaid = calculation.financialSummary.totalPaid;
      totalNights = calculation.financialSummary.totalNights;
      dwarn(
        () =>
            '⚠️ حجز مكتمل ${booking.localUuid} بلا ليالٍ محلية: '
            'تقدير المستحق مؤقتاً بسعر الغرفة الحالي',
      );
    }

    // الرصيد الموقع: السالب رصيد دائن للنزيل ولا يجوز قصّه إلى صفر.
    final remainingBalance = totalDue - totalPaid;

    await (db.update(db.bookings)..where((b) => b.id.equals(booking.id))).write(
      BookingsCompanion(
        totalDueCached: d.Value(totalDue.toDouble()),
        totalPaidCached: d.Value(totalPaid.toDouble()),
        remainingBalanceCached: d.Value(remainingBalance.toDouble()),
        isFullyPaid: d.Value(remainingBalance <= 0),
        needsCheckoutReview: d.Value(remainingBalance > 0),
        totalNightsCached: totalNights == null
            ? const d.Value.absent()
            : d.Value(totalNights),
        calculatedNights: totalNights == null
            ? const d.Value.absent()
            : d.Value(totalNights),
        updatedAt: d.Value(stamp),
        updatedAtIso: d.Value(stampIso),
      ),
    );
  }

  Future<int> refreshAllActiveBookings({
    DateTime? now,
    bool enqueueOutbox = true,
    bool promoteProvisional = true,
  }) async {
    final moment = now ?? DateTime.now();
    final activeBookings =
        await (db.select(db.bookings)
              ..where(
                (b) => b.actualCheckout.isNull() | b.actualCheckout.equals(''),
              )
              ..where((b) => b.deletedAt.isNull()))
            .get();

    final active = activeBookings.where(StatusUtils.isBookingActive).toList();

    int refreshed = 0;
    int promoted = 0;

    // ✅ معالجة جميع الحجوزات داخل معاملة واحدة لتجنب تنازع أقفال SQLite
    // بدلاً من Future.wait الذي يفتح معاملة لكل حجز على حدة ويسبب SQLITE_BUSY
    await db.transaction(() async {
      for (final booking in active) {
        try {
          if (promoteProvisional &&
              StatusUtils.isBookingProvisional(booking) &&
              HotelTimeEngine.isAfterCutoff(moment)) {
            await _promoteProvisionalBooking(
              booking.id,
              enqueueOutbox: enqueueOutbox,
            );
            promoted++;
          }
          await _refreshForBookingInTransaction(
            booking,
            now: moment,
            forceRebuild: true,
            enqueueOutbox: enqueueOutbox,
          );
          refreshed++;
        } catch (e) {
          dlog(() => '⚠️ خطأ في تحديث حجز ${booking.id}: $e');
        }
      }
    });

    if (promoted > 0) {
      dlog(() => '✅ تم تثبيت $promoted حجز مؤقت → محجوزة');
    }
    if (refreshed > 0) {
      dlog(() => '🔄 تم تجديد إقامة $refreshed حجز نشط تلقائياً');
    }
    return refreshed;
  }
}
