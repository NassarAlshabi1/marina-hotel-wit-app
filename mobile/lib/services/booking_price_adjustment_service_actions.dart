part of 'booking_price_adjustment_service.dart';

/// Responsibility extracted from BookingPriceAdjustmentService (class-metrics).
/// No `on` constraint because `mixin M on C` with `class C with M` is invalid in Dart;
/// required members are declared abstract here and provided by the class.
mixin BookingPriceAdjustmentServiceCoreActions {
  // ── Dependencies (abstract, provided by BookingPriceAdjustmentService) ───
  AppDatabase get db;
  BookingDerivedFieldsService? get derivedFieldsService;

  // ── Helpers ──────────────────────────────────────────────────────────────
  Future<int> _sumActivePerNightSurcharges(
    String bookingLocalUuid, {
    String? excludingAdjustmentUuid,
  });

  Future<AdjustmentPreview> previewAdjustment({
    required int bookingId,
    required int amount,
    required AdjustmentType type,
    required String effectiveHotelDay,
    String? endHotelDay,
    AdjustmentMode mode = AdjustmentMode.perNight,
  });

  Future<void> _assertNoFreeNights({
    required Booking booking,
    required int amount,
    required AdjustmentType type,
    required AdjustmentMode mode,
    required String effectiveHotelDay,
    String? endHotelDay,
    String? excludingAdjustmentUuid,
  });

  Future<BookingPriceAdjustment> _createAdjustment({
    required Booking booking,
    required int amount,
    required AdjustmentType type,
    required AdjustmentMode mode,
    required String effectiveHotelDay,
    required String? endHotelDay,
    required String? reason,
    required String? appliedBy,
    int? appliedAt,
  });

  Future<void> _recalculateBookingNights(
    int bookingId, {
    bool enqueueOutbox = true,
  });

  // ── Public operations ────────────────────────────────────────────────────
  Future<BookingPriceAdjustment> applyNegotiatedRateIncrease({
    required String bookingLocalUuid,
    required int amount,
    required String appliedBy,
    String? reason,
  });

  Future<BookingPriceAdjustment> applyTemporaryAdjustment({
    required String bookingLocalUuid,
    required int amount,
    required AdjustmentType type,
    required String effectiveHotelDay,
    String? endHotelDay,
    String? reason,
    String? appliedBy,
    AdjustmentMode mode = AdjustmentMode.perNight,
  });

  Future<void> updateAdjustment({
    required String adjustmentUuid,
    required int amount,
    required AdjustmentMode mode,
    required String effectiveHotelDay,
    String? updatedBy,
  });

  Future<void> cancelAdjustment({
    required String adjustmentUuid,
    String? cancelledBy,
  });

  Future<List<BookingPriceAdjustment>> getActiveAdjustments(
    String bookingLocalUuid,
  );

  Future<List<BookingPriceAdjustment>> getAllAdjustments(
    String bookingLocalUuid,
  );

  Future<void> transferAdjustmentsToRoom({
    required int bookingId,
    required String newRoomNumber,
  });

  Future<void> recalculateAfterSync(int bookingId);

  Future<List<Booking>> getLongStayBookingsWithoutSurcharge({
    int minimumNights = 30,
  });

  Future<LostRevenueReport> generateLostRevenueReport({
    String? fromHotelDay,
    String? toHotelDay,
  });

  Stream<List<BookingPriceAdjustment>> watchActiveAdjustments(
    String bookingLocalUuid,
  );
}
