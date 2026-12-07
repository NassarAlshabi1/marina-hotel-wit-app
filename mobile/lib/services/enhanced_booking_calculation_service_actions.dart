part of 'enhanced_booking_calculation_service.dart';

/// Responsibility extracted from EnhancedBookingCalculationService (class-metrics).
/// No `on` constraint because `mixin M on C` with `class C with M` is invalid in Dart;
/// required members are declared abstract here and provided by the class.
mixin EnhancedBookingCalculationServiceCoreActions {
  // ── Dependencies (abstract, provided by EnhancedBookingCalculationService) ─
  AppDatabase get db;
  OutboxDao get _outboxDao;

  // ── Helpers ──────────────────────────────────────────────────────────────
  int _storedBaseRate(BookingNight night);

  Future<List<NightlyBreakdown>> _buildNightlyBreakdown(
    Booking booking, {
    required _BookingDateRange context,
  });

  Future<FinancialSummary> _buildFinancialSummary(
    Booking booking, {
    required List<NightlyBreakdown> breakdown,
    required int totalNights,
  });

  Future<int> totalPaymentsForBooking(Booking booking);

  Future<List<BookingPriceAdjustment>> _fetchActiveAdjustments(
    Booking booking,
  );

  Future<void> _replaceBookingNights({
    required Booking booking,
    required List<NightlyBreakdown> breakdown,
    required bool forceRebuild,
    bool inTransaction = false,
    bool enqueueOutbox = true,
  });

  bool _isLegacyDiscountApplicable(
    DateTime nightDate,
    DateTime? discountStartDate,
  );

  bool _isWithinRange(
    DateTime nightDate,
    DateTime effectiveDate,
    DateTime? endDate,
  );

  int _countNightsInRange(
    List<_NightSegment> segments,
    DateTime effectiveDate,
    DateTime? endDate,
  );

  int? _resolveLastNightEpoch(
    List<NightlyBreakdown> nights,
    DateTime fallback,
  );

  int _asInt(dynamic value);

  List<_NightSegment> _buildNightSegments(
    DateTime checkin,
    DateTime checkout, {
    int cutoffHour = Time.hotelDayBoundaryHour,
    int cutoffMinute = Time.hotelDayBoundaryMinute,
  });

  // ── Public operations ────────────────────────────────────────────────────
  Future<BookingCalculationResult> calculateForBooking(
    Booking booking, {
    DateTime? now,
  });

  Future<List<NightlyBreakdown>> calculateNightlyBreakdown(
    Booking booking, {
    DateTime? now,
  });

  Future<FinancialSummary> calculateFinancials(
    Booking booking, {
    DateTime? now,
    List<NightlyBreakdown>? breakdown,
  });

  Future<int> calculateManualExtensionCharge(
    Booking booking, {
    required DateTime currentCheckout,
    required DateTime newCheckout,
    required int additionalNights,
  });

  Future<int> calculateActualStayCost(
    Booking booking, {
    required DateTime actualCheckout,
    required int actualNights,
  });

  Future<void> updateNightlyRecords(
    Booking booking, {
    DateTime? now,
    bool forceRebuild = true,
    List<NightlyBreakdown>? breakdown,
    bool inTransaction = false,
    bool enqueueOutbox = true,
  });

  Future<void> recalculateAfterSync(int bookingId, {DateTime? now});

  Future<FinancialSummary?> refreshCompletedStay(
    Booking booking, {
    bool enqueueOutbox = true,
  });
}
