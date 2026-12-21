import 'package:drift/drift.dart' as d;
import 'package:intl/intl.dart';
import '../utils/booking_payment_matcher.dart';
import '../utils/hotel_time_engine.dart';
import '../utils/status_utils.dart';
import '../utils/time.dart';
import 'enhanced_booking_calculation_service.dart';
import 'local_db.dart';

/// نموذج تفصيلي لحسابات المدفوعات والأيام للنزيل الواحد
class GuestPaymentCalculation {
  GuestPaymentCalculation({
    required this.booking,
    required this.payments,
    required this.actualDaysSpent,
    required this.plannedDaysRemaining,
    required this.nightlyRate,
    required this.costSoFar,
    required this.totalPlannedCost,
    required this.totalPaid,
    required this.remainingBalance,
    required this.isOverdue,
    required this.overdueDays,
    required this.overdueCost,
    required this.hasCredit,
    required this.creditDays,
  });
  final Booking booking;
  final List<Payment> payments;
  final int actualDaysSpent;
  final int plannedDaysRemaining;
  final double nightlyRate;
  final double costSoFar;
  final double totalPlannedCost;
  final double totalPaid;
  final double remainingBalance;
  final bool isOverdue;
  final int overdueDays;
  final double overdueCost;
  final bool hasCredit;
  final int creditDays;

  /// هل تم دفع كل التكاليف الحالية؟
  bool get isCurrentlyFullyPaid => totalPaid >= costSoFar;

  /// نسبة الدفع من التكاليف الحالية (0-100)
  double get paymentPercentage =>
      costSoFar > 0 ? (totalPaid / costSoFar * 100).clamp(0.0, 100.0) : 100;

  /// الحالة الوصفية للنزيل
  String get statusDescription {
    if (isOverdue && overdueDays > 0) {
      return 'متأخر عن المغادرة بـ $overdueDays يوم';
    }
    if (hasCredit) {
      return 'له رصيد: ${remainingBalance.abs()} ريال';
    }
    if (remainingBalance > 0) {
      return 'عليه: $remainingBalance ريال';
    }
    return 'مسدد';
  }

  /// ملخص نصي للحساب
  String getSummary() {
    final df = DateFormat('yyyy/MM/dd');
    final checkinDate = DateTime.tryParse(booking.checkinDate);
    final checkoutDate = DateTime.tryParse(booking.checkoutDate ?? '');

    final buffer = StringBuffer();
    buffer.writeln('=== كشف حساب النزيل ===');
    buffer.writeln('النزيل: ${booking.guestName}');
    buffer.writeln('الغرفة: ${booking.roomNumber}');
    buffer.writeln(
      'الدخول: ${checkinDate != null ? df.format(checkinDate) : "---"}',
    );
    buffer.writeln(
      'المغادرة المتوقعة: ${checkoutDate != null ? df.format(checkoutDate) : "---"}',
    );
    buffer.writeln();
    buffer.writeln('--- الأيام والتكاليف ---');
    buffer.writeln('الأيام المقضية: $actualDaysSpent يوم');
    buffer.writeln('الأيام المتبقية: $plannedDaysRemaining يوم');
    buffer.writeln('سعر الليلة: $nightlyRate ريال');
    buffer.writeln('التكلفة حتى الآن: $costSoFar ريال');
    buffer.writeln();
    buffer.writeln('--- المدفوعات ---');
    buffer.writeln('إجمالي المدفوع: $totalPaid ريال');
    buffer.writeln('الرصيد المتبقي: $remainingBalance ريال');
    buffer.writeln('نسبة الدفع: ${paymentPercentage.toStringAsFixed(1)}%');

    if (isOverdue && overdueDays > 0) {
      buffer.writeln();
      buffer.writeln('⚠️ التأخير: $overdueDays يوم');
      buffer.writeln('تكلفة التأخير: $overdueCost ريال');
    }

    return buffer.toString();
  }
}

/// خدمة حساب مدفوعات النزلاء المتقدمة
class GuestPaymentCalculationService {
  GuestPaymentCalculationService(this.db);

  final AppDatabase db;

  /// حساب تفصيلي كامل لمدفوعات نزيل واحد
  Future<GuestPaymentCalculation> calculateForBooking(
    Booking booking, {
    DateTime? now,
  }) async {
    final moment = now ?? HotelTimeEngine.calculationMoment();

    // جلب الغرفة لمعرفة السعر الأساسي
    final room =
        await (db.select(db.rooms)
              ..where((r) => r.roomNumber.equals(booking.roomNumber))
              ..where((r) => r.deletedAt.isNull()))
            .getSingleOrNull();

    // جلب المدفوعات الفعلية للحجز (استبعاد الملغاة والمعلّقة وغير المتعلقة بالغرف)
    final rawPayments =
        await (db.select(db.payments)
              // الربط بـ UUID الثابت + الرقم المحلي معًا لتجنّب تضارب bookingLocalId
              ..where(
                (p) =>
                    p.bookingLocalId.equals(booking.id) |
                    p.bookingUuidCache.isIn(
                      BookingPaymentMatcher.uuidCandidates(booking.localUuid),
                    ),
              )
              ..where((p) => p.deletedAt.isNull())
              ..where((p) => p.isVoided.equals(false))
              ..where((p) => p.isPendingBalance.equals(false))
              ..orderBy([(p) => d.OrderingTerm(expression: p.paymentDate)]))
            .get();
    final payments = rawPayments
        .where((payment) => BookingPaymentMatcher.matches(payment, booking))
        .toList();

    // حساب الأيام المقضية بناءً على قاعدة الساعة 14:00 مع سقف زمن المغادرة
    // الفعلي ومراعاة الحجوزات المغلقة (محاذاة refactor): حجز مغلق بلا
    // مغادرة فعلية مسجلة يتوقف تراكم لياليه عند المغادرة المخططة — لا
    // يستمر إلى «الآن» إلى ما لا نهاية.
    final checkin = DateTime.tryParse(booking.checkinDate) ?? moment;
    final actualCheckout =
        booking.actualCheckout != null && booking.actualCheckout!.isNotEmpty
        ? DateTime.tryParse(booking.actualCheckout!)
        : null;
    final plannedCheckout = DateTime.tryParse(booking.checkoutDate ?? '');
    final DateTime effectiveStayEnd;
    if (actualCheckout != null) {
      effectiveStayEnd = actualCheckout.isAfter(moment)
          ? moment
          : actualCheckout;
    } else if (!StatusUtils.isActiveBooking(booking.status)) {
      effectiveStayEnd = plannedCheckout ?? moment;
    } else {
      effectiveStayEnd = moment;
    }
    final actualDaysSpent = Time.nightsWithCutoff(
      checkin,
      checkout: effectiveStayEnd,
    );

    // حساب الأيام المتبقية حتى موعد المغادرة المخطط
    int plannedDaysRemaining = 0;
    if (plannedCheckout != null && !plannedCheckout.isBefore(moment)) {
      plannedDaysRemaining = Time.nightsWithCutoff(
        moment,
        checkout: plannedCheckout,
      );
    }

    // حساب سعر الليلة الواحدة بناءً على السعر المخزن في الغرفة
    final nightlyRate = room?.price ?? 0;

    // ✅ (محاذاة refactor) استخدم نفس محرك التسعير المعتمد في شاشة
    // المدفوعات والتقارير؛ فهو يطبق تعديلات الأسعار والخصومات القديمة
    // والخصم الإجمالي مرة واحدة.
    final enhanced = EnhancedBookingCalculationService(db);
    final financials = await enhanced.calculateFinancials(booking, now: moment);
    final totalPlannedDays = financials.totalNights > 0
        ? financials.totalNights
        : (booking.calculatedNights > 0
              ? booking.calculatedNights
              : actualDaysSpent);
    final totalPlannedCost = financials.totalDue.toDouble();

    // ✅ (محاذاة refactor) تكلفة الليالي المستهلكة: الأولوية لسجلات الليالي
    // الفعلية التي تحمل finalRate (وتتضمن الخصومات/الزيادات لكل ليلة).
    // لا نستخدم سعر الغرفة الحالي لإعادة تسعير ليالٍ تاريخية إذا كانت
    // السجلات متوفرة.
    final storedNights =
        await (db.select(db.bookingNights)
              ..where(
                (n) =>
                    n.bookingLocalId.equals(booking.id) |
                    n.bookingUuidCache.isIn(
                      BookingPaymentMatcher.uuidCandidates(booking.localUuid),
                    ),
              )
              ..where((n) => n.deletedAt.isNull())
              ..orderBy([(n) => d.OrderingTerm.asc(n.hotelDayKey)]))
            .get();

    double costSoFar;
    if (storedNights.length >= actualDaysSpent && actualDaysSpent > 0) {
      final consumedNights = storedNights.take(actualDaysSpent).toList();
      costSoFar = consumedNights.fold<double>(0, (sum, night) {
        final rate = night.finalRate > 0
            ? night.finalRate
            : (night.nightlyRate > 0 ? night.nightlyRate : nightlyRate);
        return sum + rate;
      });
      // الخصم الإجمالي لا يُخزّن على مستوى الليلة.
      if (booking.discountType == 'total' &&
          booking.discount > 0 &&
          totalPlannedDays > 0) {
        // الخصم الكلي مجمّد كاملاً لا نسبياً، بأرضية ريال/ليلة.
        final floorCost = costSoFar < actualDaysSpent
            ? costSoFar
            : actualDaysSpent.toDouble();
        costSoFar = (costSoFar - booking.discount.truncate())
            .clamp(floorCost, costSoFar)
            .toDouble();
      }
    } else {
      // احتياط جزئي/قديم: المنقضية الموجودة بسعرها المخزّن، والجارية/
      // المفقودة بسعر الغرفة الحالية — لا إعادة تسعير الماضي بالجديد.
      final storedByKey = {
        for (final night in storedNights) night.hotelDayKey: night,
      };
      final currentHotelDayKey = HotelTimeEngine.getHotelDayKey(
        dateTime: moment,
      );
      final firstHotelDay = HotelTimeEngine.getHotelDay(checkin);
      final discountStart = booking.discountStartDate == null
          ? null
          : DateTime.tryParse(booking.discountStartDate!);
      final discountStartKey = discountStart == null
          ? null
          : HotelTimeEngine.getHotelDayKey(dateTime: discountStart);
      var fallbackCost = 0.0;
      var fallbackDiscountedNights = 0;
      for (var i = 0; i < actualDaysSpent; i++) {
        final key = Time.dateToString(firstHotelDay.add(Duration(days: i)));
        final stored = storedByKey[key];
        if (stored != null && key.compareTo(currentHotelDayKey) < 0) {
          fallbackCost += stored.finalRate > 0
              ? stored.finalRate.truncateToDouble()
              : (stored.nightlyRate > 0
                    ? stored.nightlyRate.truncateToDouble()
                    : nightlyRate.truncateToDouble());
        } else {
          fallbackCost += nightlyRate.truncateToDouble();
          if (booking.discountType == 'per_night' &&
              booking.discount > 0 &&
              (discountStartKey == null ||
                  key.compareTo(discountStartKey) >= 0)) {
            fallbackDiscountedNights++;
          }
        }
      }
      costSoFar = fallbackCost;
      if (booking.discountType == 'per_night' && booking.discount > 0) {
        costSoFar =
            (costSoFar - booking.discount.truncate() * fallbackDiscountedNights)
                .clamp(0.0, costSoFar)
                .toDouble();
      } else if (booking.discountType == 'total' && booking.discount > 0) {
        final floorCost = costSoFar < actualDaysSpent
            ? costSoFar
            : actualDaysSpent.toDouble();
        costSoFar = (costSoFar - booking.discount.truncate())
            .clamp(floorCost, costSoFar)
            .toDouble();
      }
    }

    // حساب إجمالي المدفوع
    final totalPaid = payments.fold<double>(0, (sum, p) => sum + p.amount);

    // حساب الرصيد المتبقي (سالب = رصيد للنزيل، موجب = عليه)
    final remainingBalance = costSoFar - totalPaid;

    // حساب التأخير
    final isOverdue =
        plannedCheckout != null &&
        moment.isAfter(plannedCheckout) &&
        actualCheckout == null;
    int overdueDays = 0;
    if (isOverdue) {
      overdueDays = Time.nightsWithCutoff(plannedCheckout, checkout: moment);
    }
    final overdueCost = overdueDays * nightlyRate;

    // حساب الأيام المغطاة بالرصيد (إذا كان هناك رصيد)
    final hasCredit = remainingBalance < 0;
    int creditDays = 0;
    if (hasCredit) {
      final credit = -remainingBalance;
      // ✅ حماية من القسمة على صفر
      creditDays = nightlyRate > 0 ? (credit / nightlyRate).floor() : 0;
    }

    return GuestPaymentCalculation(
      booking: booking,
      payments: payments,
      actualDaysSpent: actualDaysSpent,
      plannedDaysRemaining: plannedDaysRemaining,
      nightlyRate: nightlyRate,
      costSoFar: costSoFar,
      totalPlannedCost: totalPlannedCost,
      totalPaid: totalPaid,
      remainingBalance: remainingBalance,
      isOverdue: isOverdue,
      overdueDays: overdueDays,
      overdueCost: overdueCost,
      hasCredit: hasCredit,
      creditDays: creditDays,
    );
  }

  /// حساب تفصيلي لمجموعة من الحجوزات
  Future<List<GuestPaymentCalculation>> calculateForMultipleBookings(
    List<Booking> bookings, {
    DateTime? now,
  }) async {
    final results = <GuestPaymentCalculation>[];
    for (final booking in bookings) {
      final calc = await calculateForBooking(booking, now: now);
      results.add(calc);
    }
    return results;
  }

  /// إنشاء تقرير ملخص لمجموعة من الحجوزات
  Future<PaymentsSummaryReport> generateSummaryReport(
    List<Booking> bookings, {
    DateTime? now,
  }) async {
    final calculations = await calculateForMultipleBookings(bookings, now: now);

    final totalGuests = calculations.length;
    final totalPaid = calculations.fold<double>(
      0,
      (sum, c) => sum + c.totalPaid,
    );
    final totalRemaining = calculations.fold<double>(
      0,
      (sum, c) => sum + (c.remainingBalance > 0 ? c.remainingBalance : 0),
    );
    final totalCredit = calculations.fold<double>(
      0,
      (sum, c) => sum + (c.remainingBalance < 0 ? -c.remainingBalance : 0),
    );
    final overdueCount = calculations.where((c) => c.isOverdue).length;
    final fullyPaidCount = calculations
        .where((c) => c.remainingBalance <= 0 && !c.hasCredit)
        .length;

    return PaymentsSummaryReport(
      generatedAt: now ?? HotelTimeEngine.calculationMoment(),
      totalGuests: totalGuests,
      totalPaid: totalPaid,
      totalRemaining: totalRemaining,
      totalCredit: totalCredit,
      overdueCount: overdueCount,
      fullyPaidCount: fullyPaidCount,
      calculations: calculations,
    );
  }
}

/// نموذج تقرير ملخص المدفوعات
class PaymentsSummaryReport {
  PaymentsSummaryReport({
    required this.generatedAt,
    required this.totalGuests,
    required this.totalPaid,
    required this.totalRemaining,
    required this.totalCredit,
    required this.overdueCount,
    required this.fullyPaidCount,
    required this.calculations,
  });
  final DateTime generatedAt;
  final int totalGuests;
  final double totalPaid;
  final double totalRemaining;
  final double totalCredit;
  final int overdueCount;
  final int fullyPaidCount;
  final List<GuestPaymentCalculation> calculations;

  /// نسبة الحجوزات المسددة بالكامل
  double get fullyPaidPercentage =>
      totalGuests > 0 ? (fullyPaidCount / totalGuests * 100) : 0;

  /// نسبة الحجوزات المتأخرة
  double get overduePercentage =>
      totalGuests > 0 ? (overdueCount / totalGuests * 100) : 0;

  /// ملخص نصي للتقرير
  String getSummary() {
    final df = DateFormat('yyyy/MM/dd HH:mm');
    final buffer = StringBuffer();

    buffer.writeln('=== تقرير ملخص المدفوعات ===');
    buffer.writeln('تم الإنشاء: ${df.format(generatedAt)}');
    buffer.writeln();
    buffer.writeln('--- الإحصائيات العامة ---');
    buffer.writeln('عدد النزلاء: $totalGuests');
    buffer.writeln('إجمالي المحصل: $totalPaid ريال');
    buffer.writeln('إجمالي المتبقي: $totalRemaining ريال');
    buffer.writeln('إجمالي الأرصدة (للنزلاء): $totalCredit ريال');
    buffer.writeln();
    buffer.writeln('--- الحالات ---');
    buffer.writeln(
      'المسددة بالكامل: $fullyPaidCount (${fullyPaidPercentage.toStringAsFixed(1)}%)',
    );
    buffer.writeln(
      'المتأخرة: $overdueCount (${overduePercentage.toStringAsFixed(1)}%)',
    );

    return buffer.toString();
  }
}
