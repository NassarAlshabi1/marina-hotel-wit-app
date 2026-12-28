import 'dart:async';
import 'dart:ui' as ui;

import 'package:drift/drift.dart' hide Column;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';

import '../../components/app_scaffold.dart';
import '../../mixins/sync_on_exit_mixin.dart';
import '../../providers/auth_provider.dart';
import '../../providers/repository_providers.dart';
import '../../services/booking_derived_fields_service.dart';
import '../../services/checkout_refund_service.dart';
import '../../services/guest_settlement_engine.dart';
import '../../services/local_db.dart';
import '../../services/stay_balance_calculator.dart';
import '../../utils/booking_night_coverage.dart';
import '../../utils/checkout_moment.dart';
import '../../utils/currency_formatter.dart';
import '../../utils/date_parser.dart';
import '../../utils/english_digits_input_formatter.dart';
import '../../utils/hotel_date_helper.dart';
import '../../utils/hotel_day_ticker.dart';
import '../../utils/hotel_time_engine.dart';
import '../../utils/hotel_timezone.dart';
import '../../utils/root_save_notifications.dart';
import '../../utils/time.dart';
import 'package:marina_hotel_mobile/utils/debug_log.dart';

/// تعديلات أسعار الحجز النشطة للمغادرة — بالمعرّف المحلي أو UUID
/// الحجز (نفس مطابقة محرك الحساب: سجل متزامن قد يصل بلا
/// bookingLocalId محلول بعد، فمطابقة المعرّف وحده تُسقطه).
final _checkoutPriceAdjustmentsProvider = StreamProvider.autoDispose
    .family<
      List<BookingPriceAdjustment>,
      ({int bookingId, String bookingUuid})
    >((ref, key) {
      final db = ref.watch(databaseProvider);
      return (db.select(db.bookingPriceAdjustments)
            ..where(
              (a) =>
                  a.bookingLocalId.equals(key.bookingId) |
                  a.bookingLocalUuid.equals(key.bookingUuid) |
                  a.bookingUuid.equals(key.bookingUuid),
            )
            ..where((a) => a.isActive.equals(true))
            ..where((a) => a.deletedAt.isNull()))
          .watch();
    });

/// إجمالي ليالي المغادرة عند غياب الليالي المخزنة أو عدم نظافتها.
///
/// كان الاحتياطي `actualNights × roomPrice` (+ خصم ليلي قديم) ويتجاهل
/// `booking_price_adjustments` كلياً، فيختلف المستحق المعروض وبوابة
/// إتمام المغادرة عن محرك الحساب الذي يردّ الرصيد الدائن فعلياً.
/// هنا تُطبَّق التعديلات النشطة لكل ليلة بنفس فلترة/توزيع المحرك
/// (per_night كاملاً، total موزعاً على ليالي نطاقه، مبالغ صحيحة
/// بالقطع، وسعر الليلة النهائي مقيّد [0, السعر×100] كما في المحرك)،
/// ويبقى الخصم الليلي القديم على آخر [discountedNights] ليلة كما
/// كان يُحسب قبلاً — فبلا تعديلات النتيجة مطابقة للاحتياطي السابق.
@visibleForTesting
double checkoutFallbackNightTotal({
  required Booking booking,
  required DateTime checkin,
  required int actualNights,
  required double roomPrice,
  required List<BookingPriceAdjustment> priceAdjustments,
  required double legacyPerNightDiscount,
  required int discountedNights,
}) {
  if (actualNights <= 0) return 0;
  final firstHotelDay = DateTime.parse(Time.hotelDayKey(now: checkin));
  final lastHotelDay = firstHotelDay.add(Duration(days: actualNights - 1));
  final plannedCheckoutRaw = booking.checkoutDate == null
      ? null
      : DateTime.tryParse(booking.checkoutDate!);
  // المغادرة المخططة تُمرَّر فقط إن كانت بعد آخر ليلة فعلية (توزيع
  // total مستقبلي)؛ تمريرها عند التجاوز كان يقطع تعديل per_night
  // مفتوح النهاية عند المخطط، والمحرك يطبّقه على ليالي التجاوز أيضاً.
  final plannedCheckout =
      plannedCheckoutRaw != null &&
          DateTime.parse(
            HotelTimeEngine.getHotelDayKey(dateTime: plannedCheckoutRaw),
          ).isAfter(lastHotelDay)
      ? plannedCheckoutRaw
      : null;
  final filtered = StayBalanceCalculator.filterActiveAdjustments(
    booking,
    priceAdjustments,
  );
  final perNightAdjustments = StayBalanceCalculator.buildPerNightAdjustments(
    [
      for (final adj in filtered)
        adj.copyWith(amount: adj.amount.truncateToDouble()),
    ],
    firstHotelDay,
    plannedCheckout,
    distributionEnd: lastHotelDay,
  );
  final legacyNights = discountedNights.clamp(0, actualNights);
  var total = 0.0;
  for (var i = 0; i < actualNights; i++) {
    final key = Time.dateToString(firstHotelDay.add(Duration(days: i)));
    final legacy = i >= actualNights - legacyNights
        ? legacyPerNightDiscount
        : 0.0;
    // فائض خصم ليلة يقاصّ ليالٍ أخرى؛ المجموع لا ينزل تحت صفر
    // والفائض لا يتحول نقداً بلا مدفوع.
    total += roomPrice + (perNightAdjustments[key] ?? 0) - legacy;
  }
  return total < 0 ? 0 : total;
}

class BookingCheckoutScreen extends ConsumerStatefulWidget {
  const BookingCheckoutScreen({required this.booking, super.key});
  final Booking booking;

  @override
  ConsumerState<BookingCheckoutScreen> createState() =>
      _BookingCheckoutScreenState();
}

class _BookingCheckoutScreenState extends ConsumerState<BookingCheckoutScreen>
    with SyncOnExitMixin {
  @override
  String get screenId => 'booking_checkout';

  /// تاريخ العرض: اليوم الفندقي + الوقت الفعلي بتوقيت الفندق
  /// (منطق refactor/performance-fixes-v2 — عرض موحّد عبر الأجهزة).
  String _formatPaymentDate(Payment payment) {
    final date = HotelTimeEngine.paymentHotelDateTime(
      storedHotelDayKey: payment.hotelDayKey,
      paymentDate: payment.paymentDate,
    );
    return date == null
        ? payment.paymentDate
        : DateFormat('yyyy/MM/dd HH:mm').format(date);
  }

  /// ✅ تحسين أداء: ValueNotifier بدلاً من bool + setState —
  /// يمنع إعادة بناء الشاشة كاملة عند تبديل حالة المعالجة (processing).
  /// فقط الـ widgets التي تقرأ القيمة تُعاد بناؤها عبر ValueListenableBuilder.
  final ValueNotifier<bool> _isProcessingNotifier = ValueNotifier<bool>(false);
  bool get _isProcessing => _isProcessingNotifier.value;
  set _isProcessing(bool value) => _isProcessingNotifier.value = value;

  StreamSubscription<void>? _hotelDayTickerSub;

  @override
  void initState() {
    super.initState();
    unawaited(_refreshBookingNights());
    _startHotelDayAutoRefresh();
  }

  /// بدء الاستماع للتيار العالمي لبداية اليوم الفندقي الجديد
  void _startHotelDayAutoRefresh() {
    _hotelDayTickerSub = HotelDayTicker.instance.stream.listen((_) {
      if (mounted) {
        setState(() {});
        unawaited(_refreshBookingNights());
      }
    });
  }

  Future<void> _refreshBookingNights() async {
    final db = ref.read(databaseProvider);
    final derivedService = BookingDerivedFieldsService(db);
    // ✅ (2026-09-30) enqueueOutbox:false — تُستدعى من initState ومن مؤقّت
    // اليوم الفندقي للعرض فقط؛ تسجيل الخروج الفعلي يتم عبر bookingsRepo
    // (W1) ولا يعتمد على هذا الاستدعاء — كان كل فتح للشاشة يدمج سجل
    // bookings/update في outbox بلا أي تغيير مادي (نمط شاشة التذكير).
    await derivedService.refreshForBookingId(
      widget.booking.id,
      enqueueOutbox: false,
    );
  }

  DateTime? _parseDateTime(String? value) => DateParser.parse(value);

  /// يتحقق من نظافة سجلات BookingNight:
  /// - لا تكرار في sequence
  /// - لا فجوات في sequence
  /// - لا ليالٍ مستقبلية تتجاوز actualNights
  /// - finalRate/nightlyRate > 0
  bool _validateNightsIntegrity(List<BookingNight> nights, int expectedNights) {
    if (nights.isEmpty) return false;

    // 1) لا تكرار في sequence
    final sequences = nights.map((n) => n.sequence).toList();
    if (sequences.length != sequences.toSet().length) {
      dwarn(() => "⚠️ [NightsIntegrity] تكرار في sequence: $sequences");
      return false;
    }

    // 2) لا فجوات — sequence يجب أن يكون 1..n متواصلاً
    sequences.sort();
    for (int i = 0; i < sequences.length; i++) {
      if (sequences[i] != i + 1) {
        dwarn(
          () =>
              "⚠️ [NightsIntegrity] فجوة في sequence عند الفهرس $i: ${sequences[i]}",
        );
        return false;
      }
    }

    // 3) عدد السجلات لا يتجاوز الليالي المتوقعة (منع ليالٍ مستقبلية زائدة)
    if (nights.length > expectedNights) {
      dwarn(
        () =>
            "⚠️ [NightsIntegrity] سجلات الليالي (${nights.length}) > الليالي المتوقعة ($expectedNights)",
      );
      return false;
    }

    // 4) كل ليلة لها سعر صحيح (> 0)
    for (final n in nights) {
      final rate = n.finalRate > 0 ? n.finalRate : n.nightlyRate;
      if (rate <= 0) {
        dwarn(
          () =>
              "⚠️ [NightsIntegrity] ليلة sequence=${n.sequence} بسعر غير صالح: finalRate=${n.finalRate}, nightlyRate=${n.nightlyRate}",
        );
        return false;
      }
    }

    return true;
  }

  @override
  void dispose() {
    unawaited(_hotelDayTickerSub?.cancel());
    _isProcessingNotifier.dispose(); // ✅ تنظيف ValueNotifier لمنع memory leak
    super.dispose();
  }

  int _countNightsWithDiscount(
    DateTime checkin,
    DateTime checkout,
    DateTime? discountStartDate,
  ) {
    if (discountStartDate == null) {
      return Time.nightsWithCutoff(checkin, checkout: checkout);
    }
    final discountDayStart = DateTime(
      discountStartDate.year,
      discountStartDate.month,
      discountStartDate.day,
      14,
    );
    final effectiveStart = discountDayStart.isAfter(checkin)
        ? discountDayStart
        : checkin;
    if (!checkout.isAfter(effectiveStart)) {
      return 0;
    }
    return Time.nightsWithCutoff(effectiveStart, checkout: checkout);
  }

  @override
  Widget build(BuildContext context) {
    // عبور اليوم الفندقي يعيد بناء السطح لليوم الجديد.
    ref.watch(hotelDayTickerProvider);
    // ✅ إعادة هيكلة: استبدال 4 StreamBuilders متداخلة بـ Riverpod providers مسطحة.
    final roomAsync = ref.watch(
      liveRoomByNumberProvider(widget.booking.roomNumber),
    );
    final nightsAsync = ref.watch(bookingNightsProvider(widget.booking.id));
    final paymentsAsync = ref.watch(
      bookingPaymentsDirectProvider(widget.booking.id),
    );
    final adjustmentsAsync = ref.watch(
      _checkoutPriceAdjustmentsProvider((
        bookingId: widget.booking.id,
        bookingUuid: widget.booking.localUuid,
      )),
    );

    // ✅ إصلاح Gemini: التحقق من loading state لمنع حسابات خاطئة
    if (roomAsync.isLoading ||
        nightsAsync.isLoading ||
        paymentsAsync.isLoading ||
        adjustmentsAsync.isLoading) {
      return wrapWithSyncOnExit(
        child: const AppScaffold(
          title: 'دفع الحجز',
          body: Center(child: CircularProgressIndicator()),
        ),
      );
    }

    final roomPrice = roomAsync.valueOrNull?.price ?? 0.0;
    final rawNights = nightsAsync.valueOrNull ?? const <BookingNight>[];
    final payments = paymentsAsync.valueOrNull ?? const <Payment>[];

    final checkin = DateTime.tryParse(widget.booking.checkinDate);
    final plannedCheckout = widget.booking.checkoutDate != null
        ? DateTime.tryParse(widget.booking.checkoutDate!)
        : null;
    final actualCheckout = widget.booking.actualCheckout != null
        ? DateTime.tryParse(widget.booking.actualCheckout!)
        : null;
    final expectedNights = widget.booking.expectedNights > 0
        ? widget.booking.expectedNights
        : (checkin != null
              ? Time.nightsWithCutoff(checkin, checkout: plannedCheckout)
              : 1);
    final now = DateTime.now();
    final effectiveCheckout = Time.effectiveStayEnd(
      actualCheckout: actualCheckout,
      now: now,
    );
    final hasNotCheckedOut =
        actualCheckout == null || actualCheckout.isAfter(now);
    final nowIsAfterCutoff = HotelDateHelper.isNowAfterCutoff();
    final actualNights = checkin != null
        ? Time.nightsWithCutoff(checkin, checkout: effectiveCheckout)
        : expectedNights;
    final nights = checkin == null
        ? const <BookingNight>[]
        : BookingNightCoverage.completeForStay(
                nights: rawNights,
                bookingLocalId: widget.booking.id,
                bookingUuid: widget.booking.localUuid,
                checkin: checkin,
                expectedNights: actualNights,
              ) ??
              const <BookingNight>[];

    final discount = widget.booking.discount;
    final discountType = widget.booking.discountType;
    final discountStartDate = _parseDateTime(widget.booking.discountStartDate);

    // ── حارس سلامة لسجلات الليالي (منطق refactor/performance-fixes-v2):
    // تكلفة الإقامة من الليالي المخزنة فقط إن كانت نظيفة؛ وإلا نرجع
    // للحساب الفعلي حتى لا تُعرض أرقام مالية من سجلات مكررة/مكسورة.
    final bool nightsAreClean = _validateNightsIntegrity(nights, actualNights);
    final nightsCount = (nightsAreClean && nights.isNotEmpty)
        ? nights.length
        : actualNights;
    final double nightTotal = (nightsAreClean && nights.isNotEmpty)
        ? nights.fold<double>(
            0,
            (sum, n) => sum + (n.finalRate > 0 ? n.finalRate : n.nightlyRate),
          )
        : checkin == null
        ? actualNights * roomPrice
        // غياب/عدم نظافة الليالي: الاحتياطي يحسب
        // booking_price_adjustments أيضاً، لا سعر الغرفة وحده.
        : checkoutFallbackNightTotal(
            booking: widget.booking,
            checkin: checkin,
            actualNights: actualNights,
            roomPrice: roomPrice,
            priceAdjustments:
                adjustmentsAsync.valueOrNull ??
                const <BookingPriceAdjustment>[],
            legacyPerNightDiscount: discount > 0 && discountType == 'per_night'
                ? discount
                : 0,
            discountedNights: discount > 0 && discountType == 'per_night'
                ? _countNightsWithDiscount(
                    checkin,
                    effectiveCheckout,
                    discountStartDate,
                  )
                : 0,
          );

    // الخصم الكلي مجمّد بأرضية ريال/ليلة.
    final totalDue = discount > 0 && discountType == 'total'
        ? (nightTotal - discount.truncate())
              .clamp(
                nightTotal < nightsCount ? nightTotal : nightsCount.toDouble(),
                nightTotal,
              )
              .toDouble()
        : nightTotal;

    // ✅ الرصيد الفعلي (قاعدة موحدة مع المحرك، منطق
    // refactor/performance-fixes-v2): الدفعات الفعلية فقط — غير الملغاة
    // وغير المعلّقة، بغض النظر عن نوع الإيراد (deposit/service أموال
    // فعلية تُخصم من المتبقي) — حساب مرة واحدة بدلاً من StreamBuilder مكرر.
    final totalPaid = payments
        .where((p) => !p.isVoided && !p.isPendingBalance)
        .fold<double>(0, (sum, p) => sum + p.amount);
    // احتفظ بالرصيد الموقّع؛ القيمة السالبة رصيد دائن للنزيل.
    final remainingAmount = totalDue - totalPaid;
    // أساس ماضٍ مجهول: رسالة تشغيلية واحدة، لا تسعير بسعر اليوم.
    final unknownBaseDays = checkin == null || actualNights <= 0
        ? const <DateTime>[]
        : GuestSettlementEngine.unknownPastDays(
            checkinDay: GuestSettlementEngine.parseDay(
              HotelTimeEngine.getHotelDayKey(dateTime: checkin),
            ),
            horizonDay: GuestSettlementEngine.parseDay(
              HotelTimeEngine.getHotelDayKey(dateTime: checkin),
            )?.add(Duration(days: actualNights - 1)),
            storedDays: [
              for (final n in rawNights)
                if (n.baseRate > 0 ||
                    (n.finalRate - n.adjustment).truncate() > 0)
                  GuestSettlementEngine.parseDay(n.hotelDayKey),
            ].whereType<DateTime>(),
            todayHotelDay: GuestSettlementEngine.parseDay(
              HotelTimeEngine.getHotelDayKey(dateTime: now),
            )!,
          );

    return wrapWithSyncOnExit(
      child: AppScaffold(
        title: 'دفع الحجز',
        body: Padding(
          padding: const EdgeInsets.all(16.0),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(16.0),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'معلومات الحجز',
                        style: Theme.of(context).textTheme.titleLarge,
                      ),
                      const SizedBox(height: 8),
                      Text('النزيل: ${widget.booking.guestName}'),
                      Text(
                        'الهاتف: ${widget.booking.guestPhone.isEmpty ? 'غير متوفر' : widget.booking.guestPhone}',
                      ),
                      Text('رقم الغرفة: ${widget.booking.roomNumber}'),
                      Text('نوع الهوية: ${widget.booking.guestIdType}'),
                      if (widget.booking.guestIdNumber.isNotEmpty)
                        Text('رقم الهوية: ${widget.booking.guestIdNumber}'),
                      Text('الجنسية: ${widget.booking.guestNationality}'),
                      Text('تاريخ الدخول: ${widget.booking.checkinDate}'),
                      if (widget.booking.checkoutDate != null)
                        Text(
                          'تاريخ المغادرة المخطط: ${widget.booking.checkoutDate}',
                        ),
                      if (widget.booking.actualCheckout != null)
                        Text(
                          'تاريخ المغادرة الفعلي: ${widget.booking.actualCheckout}',
                        ),
                      // نظير Kotlin cf3a9ed3e7: بلا مغادرة فعلية بعد
                      // يُعرض تاريخ ووقت المغادرة الحالي واليوم الفندقي.
                      if (actualCheckout == null)
                        Text(
                          'تاريخ ووقت المغادرة: '
                          '${DateFormat('yyyy/MM/dd HH:mm', 'en_US').format(HotelTimezone.now())}'
                          ' — اليوم الفندقي: '
                          '${CheckoutMoment.hotelDayKey(HotelTimezone.now())}',
                        ),
                      Text('الليالي المتوقعة: $expectedNights'),
                      if (actualCheckout != null)
                        Text('الليالي الفعلية: $nightsCount'),
                      // مؤشر إضافة ليالي بعد الساعة 14:00 للنزلاء الذين لم يسجلوا خروج
                      if (hasNotCheckedOut &&
                          nowIsAfterCutoff &&
                          actualNights > expectedNights)
                        Container(
                          margin: const EdgeInsets.only(top: 6),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 6,
                          ),
                          decoration: BoxDecoration(
                            color: Colors.orange.shade100,
                            borderRadius: BorderRadius.circular(8),
                            border: Border.all(color: Colors.orange.shade400),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                Icons.schedule,
                                size: 16,
                                color: Colors.orange.shade700,
                              ),
                              const SizedBox(width: 6),
                              Text(
                                'تمت إضافة ${actualNights - expectedNights} ليلة بعد الساعة 14:00 (لم يسجل النزيل خروج)',
                                style: TextStyle(
                                  fontSize: 12,
                                  color: Colors.orange.shade700,
                                  fontWeight: FontWeight.bold,
                                ),
                              ),
                            ],
                          ),
                        ),
                      Text(
                        'سعر الليلة: ${CurrencyFormatter.formatAmount(roomPrice)}',
                      ),
                      // التخفيض يُعرض لكل المستخدمين بلا استثناء.
                      if (discount > 0)
                        Text(
                          'التخفيض: ${CurrencyFormatter.formatAmount(discount)}',
                          style: const TextStyle(color: Colors.purple),
                        ),
                      Text(
                        'المبلغ المستحق: ${CurrencyFormatter.formatAmount(totalDue)}',
                      ),
                      if (unknownBaseDays.isNotEmpty)
                        Padding(
                          padding: const EdgeInsets.only(top: 6),
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Icon(
                                Icons.warning_amber,
                                size: 18,
                                color: Theme.of(context).colorScheme.tertiary,
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Text(
                                  GuestSettlementEngine.unknownBaseMessage(
                                    unknownBaseDays,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      Text('الحالة: ${widget.booking.status}'),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 16),
              Text(
                'المدفوعات السابقة',
                style: Theme.of(context).textTheme.titleMedium,
              ),
              const SizedBox(height: 8),
              Expanded(
                flex: 2,
                child: payments.isEmpty
                    ? const Card(
                        child: Padding(
                          padding: EdgeInsets.all(16.0),
                          child: Text(
                            'لا توجد مدفوعات سابقة',
                            textAlign: TextAlign.center,
                          ),
                        ),
                      )
                    : Column(
                        children: [
                          Card(
                            color: Colors.blue.shade50,
                            child: Padding(
                              padding: const EdgeInsets.all(12.0),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  _buildSummaryRow(
                                    'المبلغ المستحق',
                                    totalDue,
                                    Colors.blue,
                                  ),
                                  const SizedBox(height: 6),
                                  _buildSummaryRow(
                                    'إجمالي المدفوع',
                                    totalPaid,
                                    Colors.green,
                                  ),
                                  const SizedBox(height: 6),
                                  // المتبقي لا يُعرض سالباً؛ الفائض رصيد
                                  // دائن بمبلغ موجب في صف مستقل.
                                  _buildSummaryRow(
                                    'المتبقي',
                                    remainingAmount > 0 ? remainingAmount : 0,
                                    remainingAmount <= 0
                                        ? Colors.green
                                        : Colors.red,
                                  ),
                                  if (remainingAmount < 0) ...[
                                    const SizedBox(height: 6),
                                    _buildSummaryRow(
                                      'رصيد دائن للنزيل',
                                      -remainingAmount,
                                      Colors.green,
                                    ),
                                  ],
                                ],
                              ),
                            ),
                          ),
                          const SizedBox(height: 8),
                          Expanded(
                            child: RefreshIndicator(
                              onRefresh: _refreshBookingNights,
                              child: ListView.builder(
                                itemCount: payments.length,
                                itemBuilder: (context, index) {
                                  final payment = payments[index];
                                  return Card(
                                    child: ListTile(
                                      leading: Icon(
                                        payment.paymentMethod == 'تحويل'
                                            ? Icons.account_balance
                                            : Icons.money,
                                        color: payment.paymentMethod == 'تحويل'
                                            ? Colors.blue
                                            : Colors.green,
                                      ),
                                      title: Text(
                                        CurrencyFormatter.formatAmount(
                                          payment.amount,
                                        ),
                                        style: const TextStyle(
                                          fontWeight: FontWeight.bold,
                                        ),
                                      ),
                                      subtitle: Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: [
                                          Text(
                                            'طريقة الدفع: ${payment.paymentMethod}',
                                          ),
                                          Text('النوع: ${payment.revenueType}'),
                                          Text(
                                            'التاريخ: ${_formatPaymentDate(payment)}',
                                          ),
                                          if (payment.notes != null &&
                                              payment.notes!.isNotEmpty)
                                            Text('ملاحظات: ${payment.notes}'),
                                        ],
                                      ),
                                      trailing: payment.roomNumber != null
                                          ? Chip(
                                              label: Text(payment.roomNumber!),
                                              backgroundColor:
                                                  Colors.blue.shade50,
                                            )
                                          : null,
                                    ),
                                  );
                                },
                              ),
                            ),
                          ),
                        ],
                      ),
              ),
              const SizedBox(height: 16),
              Row(
                children: [
                  Expanded(
                    child: ElevatedButton.icon(
                      onPressed: _isProcessing
                          ? null
                          : () => _addPayment(context),
                      icon: const Icon(Icons.add_circle),
                      label: const Text('إضافة دفعة جديدة'),
                      style: ElevatedButton.styleFrom(
                        backgroundColor: Colors.green,
                        foregroundColor: Colors.white,
                      ),
                    ),
                  ),
                  if (ref
                          .watch(authProvider)
                          .currentUser
                          ?.canCheckoutBookings ??
                      false) ...[
                    const SizedBox(width: 8),
                    Expanded(
                      child: ElevatedButton.icon(
                        onPressed: _isProcessing || remainingAmount > 0
                            ? null
                            : () => _completeCheckout(context),
                        icon: const Icon(Icons.check_circle),
                        label: const Text('إتمام الحجز'),
                        style: ElevatedButton.styleFrom(
                          backgroundColor: Colors.blue,
                          foregroundColor: Colors.white,
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildSummaryRow(String label, double amount, Color color) {
    return Row(
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      children: [
        Text(
          label,
          style: TextStyle(fontWeight: FontWeight.bold, color: color),
        ),
        Text(
          CurrencyFormatter.formatAmount(amount),
          style: TextStyle(fontWeight: FontWeight.bold, color: color),
        ),
      ],
    );
  }

  Future<void> _addPayment(BuildContext context) async {
    // منع الإرسال المزدوج: حواران متوازيان كانا يسجلان دفعتين.
    if (_isProcessing) {
      return;
    }
    // التقاط الهوية والخدمات قبل أي await؛ النتيجة تصل جذرياً مرة
    // واحدة حتى لو فُكّت الشاشة أثناء الحوار أو الحفظ.
    final saveEventId = RootSaveNotifications.instance.newEventId(
      'booking_checkout_add_payment',
    );
    final paymentsRepo = ref.read(paymentsRepoProvider);
    final bookingId = widget.booking.id;
    final roomNumber = widget.booking.roomNumber;
    setState(() => _isProcessing = true);
    final amountController = TextEditingController();
    final notesController = TextEditingController();
    String selectedMethod = 'نقدي';
    String selectedType = 'room';

    try {
      final result = await showDialog<bool>(
        context: context,
        builder: (ctx) => Directionality(
          textDirection: ui.TextDirection.rtl,
          child: AlertDialog(
            title: const Text('إضافة دفعة جديدة'),
            content: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  TextField(
                    controller: amountController,
                    keyboardType: TextInputType.number,
                    inputFormatters: const [englishIntegerInputFormatter],
                    decoration: const InputDecoration(
                      labelText: 'المبلغ *',
                      border: OutlineInputBorder(),
                    ),
                  ),
                  const SizedBox(height: 16),
                  DropdownButtonFormField<String>(
                    initialValue: selectedMethod,
                    style: TextStyle(
                      fontWeight: FontWeight.bold,
                      color: Theme.of(ctx).textTheme.bodyMedium?.color,
                    ),
                    decoration: const InputDecoration(
                      labelText: 'طريقة الدفع',
                      border: OutlineInputBorder(),
                    ),
                    items: [
                      DropdownMenuItem(
                        value: 'نقدي',
                        child: Text(
                          'نقدي',
                          style: TextStyle(
                            fontWeight: FontWeight.bold,
                            color: Theme.of(ctx).textTheme.bodyMedium?.color,
                          ),
                        ),
                      ),
                      DropdownMenuItem(
                        value: 'تحويل',
                        child: Text(
                          'تحويل بنكي',
                          style: TextStyle(
                            fontWeight: FontWeight.bold,
                            color: Theme.of(ctx).textTheme.bodyMedium?.color,
                          ),
                        ),
                      ),
                    ],
                    onChanged: (value) => selectedMethod = value!,
                  ),
                  const SizedBox(height: 16),
                  DropdownButtonFormField<String>(
                    initialValue: selectedType,
                    style: TextStyle(
                      fontWeight: FontWeight.bold,
                      color: Theme.of(ctx).textTheme.bodyMedium?.color,
                    ),
                    decoration: const InputDecoration(
                      labelText: 'نوع الإيراد',
                      border: OutlineInputBorder(),
                    ),
                    items: [
                      DropdownMenuItem(
                        value: 'room',
                        child: Text(
                          'إيراد غرفة',
                          style: TextStyle(
                            fontWeight: FontWeight.bold,
                            color: Theme.of(ctx).textTheme.bodyMedium?.color,
                          ),
                        ),
                      ),
                      DropdownMenuItem(
                        value: 'service',
                        child: Text(
                          'خدمات إضافية',
                          style: TextStyle(
                            fontWeight: FontWeight.bold,
                            color: Theme.of(ctx).textTheme.bodyMedium?.color,
                          ),
                        ),
                      ),
                      DropdownMenuItem(
                        value: 'deposit',
                        child: Text(
                          'عربون',
                          style: TextStyle(
                            fontWeight: FontWeight.bold,
                            color: Theme.of(ctx).textTheme.bodyMedium?.color,
                          ),
                        ),
                      ),
                      DropdownMenuItem(
                        value: 'other',
                        child: Text(
                          'أخرى',
                          style: TextStyle(
                            fontWeight: FontWeight.bold,
                            color: Theme.of(ctx).textTheme.bodyMedium?.color,
                          ),
                        ),
                      ),
                    ],
                    onChanged: (value) => selectedType = value!,
                  ),
                  const SizedBox(height: 16),
                  TextField(
                    controller: notesController,
                    maxLines: 3,
                    decoration: const InputDecoration(
                      labelText: 'ملاحظات (اختياري)',
                      border: OutlineInputBorder(),
                    ),
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(ctx).pop(false),
                child: const Text('إلغاء'),
              ),
              ElevatedButton(
                onPressed: () => Navigator.of(ctx).pop(true),
                child: const Text('حفظ'),
              ),
            ],
          ),
        ),
      );

      if (result ?? false) {
        final parsedAmount = CurrencyFormatter.parseAmount(
          amountController.text,
        );
        if (parsedAmount == null || parsedAmount <= 0) {
          RootSaveNotifications.instance.showMessageOnce(
            eventId: '$saveEventId:invalid_amount',
            message: 'يرجى إدخال مبلغ صحيح',
            backgroundColor: Colors.red,
          );
          return;
        }
        if (parsedAmount % 1 != 0) {
          RootSaveNotifications.instance.showMessageOnce(
            eventId: '$saveEventId:fractional_amount',
            message: 'المبلغ يجب أن يكون بدون كسور',
            backgroundColor: Colors.red,
          );
          return;
        }
        final double amount = parsedAmount;

        try {
          await paymentsRepo.create(
            bookingLocalId: bookingId,
            roomNumber: roomNumber,
            amount: amount,
            paymentDate: Time.nowPaymentIso(),
            notes: notesController.text.isEmpty ? null : notesController.text,
            paymentMethod: selectedMethod,
            revenueType: selectedType,
          );
          if (mounted) {
            markDataChanged();
            // ✅ مزامنة فورية بعد الحفظ
            unawaited(syncNow());
          }

          RootSaveNotifications.instance.showOnce(
            eventId: saveEventId,
            snackBar: SnackBar(
              content: const Text('تم إضافة الدفعة بنجاح'),
              backgroundColor: Colors.green,
              duration: const Duration(seconds: 5),
              action: SnackBarAction(
                label: 'إغلاق',
                textColor: Colors.white,
                onPressed: () => rootScaffoldMessengerKey.currentState
                    ?.hideCurrentSnackBar(),
              ),
            ),
          );
        } catch (e) {
          RootSaveNotifications.instance.showMessageOnce(
            eventId: '$saveEventId:error',
            message: 'حدث خطأ: $e',
            backgroundColor: Colors.red,
          );
        }
      }
    } finally {
      // بعد فك الشاشة يكون الـ ValueNotifier قد تخلّص منه؛ لمسه يرمي.
      if (mounted) {
        setState(() => _isProcessing = false);
      }
      amountController.dispose();
      notesController.dispose();
    }
  }

  Future<void> _completeCheckout(BuildContext context) async {
    // منع الإرسال المزدوج عبر حوارَي تأكيد متوازيين.
    if (_isProcessing) {
      return;
    }
    if (!(ref.read(authProvider).currentUser?.canCheckoutBookings ?? false)) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('ليست لديك صلاحية تسجيل مغادرة — راجع مدير النظام'),
          backgroundColor: Colors.red,
        ),
      );
      return;
    }
    // التقاط المسار والهوية وقاعدة البيانات قبل أي await.
    final routeCapture = SaveRouteCapture.of(context);
    final saveEventId = RootSaveNotifications.instance.newEventId(
      'booking_checkout_complete',
    );
    final database = ref.read(databaseProvider);
    final bookingId = widget.booking.id;
    final checkinDate = widget.booking.checkinDate;
    setState(() => _isProcessing = true);
    try {
      final checkinForDialog =
          DateTime.tryParse(checkinDate) ?? HotelTimezone.now();
      var selectedCheckout = HotelTimezone.now();
      final result = await showDialog<DateTime>(
        context: context,
        builder: (ctx) => Directionality(
          textDirection: ui.TextDirection.rtl,
          child: StatefulBuilder(
            builder: (ctx, setDialogState) => AlertDialog(
              title: const Text('تأكيد إتمام الحجز'),
              content: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    'هل أنت متأكد من إتمام هذا الحجز؟ سيتم تحديث حالة الحجز إلى "مكتمل" وحالة الغرفة إلى "شاغرة".',
                  ),
                  const SizedBox(height: 12),
                  Text(
                    'تاريخ ووقت المغادرة: '
                    '${DateFormat('yyyy/MM/dd HH:mm', 'en_US').format(selectedCheckout)}',
                    style: const TextStyle(fontWeight: FontWeight.bold),
                  ),
                  Text(
                    'اليوم الفندقي: '
                    '${CheckoutMoment.hotelDayKey(selectedCheckout)}'
                    ' — الليالي: ${CheckoutMoment.nights(checkin: checkinForDialog, selected: selectedCheckout)}',
                  ),
                  const Text(
                    'الرصيد الدائن محسوب حتى اليوم الحالي؛ تغيير '
                    'التاريخ لتصحيح نسيان التسجيل فقط.',
                    style: TextStyle(fontSize: 12),
                  ),
                  Row(
                    children: [
                      TextButton.icon(
                        onPressed: () async {
                          final nowWall = HotelTimezone.now();
                          final picked = await showDatePicker(
                            context: ctx,
                            initialDate: DateTime(
                              selectedCheckout.year,
                              selectedCheckout.month,
                              selectedCheckout.day,
                            ),
                            firstDate: DateTime(
                              checkinForDialog.year,
                              checkinForDialog.month,
                              checkinForDialog.day,
                            ),
                            lastDate: DateTime(
                              nowWall.year,
                              nowWall.month,
                              nowWall.day,
                            ),
                          );
                          if (picked == null) return;
                          setDialogState(() {
                            selectedCheckout = CheckoutMoment.clamp(
                              selected: HotelTimezone.atHotelTime(
                                picked.year,
                                picked.month,
                                picked.day,
                                selectedCheckout.hour,
                                selectedCheckout.minute,
                              ),
                              checkin: checkinForDialog,
                              now: HotelTimezone.now(),
                            );
                          });
                        },
                        icon: const Icon(Icons.calendar_today, size: 16),
                        label: const Text('تغيير التاريخ'),
                      ),
                      TextButton.icon(
                        onPressed: () async {
                          final picked = await showTimePicker(
                            context: ctx,
                            initialTime: TimeOfDay(
                              hour: selectedCheckout.hour,
                              minute: selectedCheckout.minute,
                            ),
                          );
                          if (picked == null) return;
                          setDialogState(() {
                            selectedCheckout = CheckoutMoment.clamp(
                              selected: HotelTimezone.atHotelTime(
                                selectedCheckout.year,
                                selectedCheckout.month,
                                selectedCheckout.day,
                                picked.hour,
                                picked.minute,
                              ),
                              checkin: checkinForDialog,
                              now: HotelTimezone.now(),
                            );
                          });
                        },
                        icon: const Icon(Icons.schedule, size: 16),
                        label: const Text('تغيير الساعة'),
                      ),
                    ],
                  ),
                ],
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.of(ctx).pop(),
                  child: const Text('إلغاء'),
                ),
                ElevatedButton(
                  onPressed: () => Navigator.of(ctx).pop(selectedCheckout),
                  style: ElevatedButton.styleFrom(
                    backgroundColor: Colors.green,
                  ),
                  child: const Text('إتمام'),
                ),
              ],
            ),
          ),
        ),
      );

      if (result == null) {
        return;
      }

      try {
        final checkin = DateTime.tryParse(checkinDate) ?? DateTime.now();
        final creditAsOf = HotelTimezone.now();
        final checkoutMoment = CheckoutMoment.clamp(
          selected: result,
          checkin: checkin,
          now: creditAsOf,
        );
        final nowIso = CheckoutMoment.toStoredIso(checkoutMoment);
        final actualNights = CheckoutMoment.nights(
          checkin: checkin,
          selected: checkoutMoment,
        );

        // ✅ تسجيل المغادرة + تحديث إشغال جميع الغرف في معاملة واحدة
        // (منطق refactor/performance-fixes-v2 — completeCheckoutAndRefreshRoomOccupancy):
        // بعد إتمام الحجز لا نفرض «شاغرة» على الغرفة يدوياً؛ فقد يكون
        // هناك حجز نشط آخر لنفس الغرفة فتبقى محجوزة، وإلا تصبح شاغرة
        // تلقائياً — وفشل تحديث الحجز يرمي خطأً بدلاً من نجاح صامت.
        // المغادرة + ردّ الرصيد الدائن ذرياً (لا ردّ مزدوج).
        final checkoutResult =
            await CheckoutRefundService(
              database,
            ).completeCheckoutWithCreditRefund(
              bookingId: bookingId,
              actualCheckout: nowIso,
              calculatedNights: actualNights,
              refundNote: 'رد نقدي — رصيد دائن عند المغادرة',
              creditAsOf: creditAsOf,
            );
        if (checkoutResult.updated == 0) {
          throw StateError('تعذر العثور على الحجز لإتمام تسجيل المغادرة');
        }
        if (mounted) {
          markDataChanged();
          // ✅ مزامنة فورية بعد الحفظ
          unawaited(syncNow());
        }

        RootSaveNotifications.instance.showOnce(
          eventId: saveEventId,
          snackBar: SnackBar(
            content: Text(
              checkoutResult.refundAmount > 0
                  ? 'تم إتمام الحجز — رُدّ رصيد دائن ${checkoutResult.refundAmount} نقداً'
                  : 'تم إتمام الحجز بنجاح',
            ),
            backgroundColor: Colors.green,
            duration: const Duration(seconds: 5),
            action: SnackBarAction(
              label: 'إغلاق',
              textColor: Colors.white,
              onPressed: () =>
                  rootScaffoldMessengerKey.currentState?.hideCurrentSnackBar(),
            ),
          ),
        );
        routeCapture.popIfCurrent();
      } catch (e) {
        RootSaveNotifications.instance.showMessageOnce(
          eventId: '$saveEventId:error',
          message: 'حدث خطأ: $e',
          backgroundColor: Colors.red,
        );
      }
    } finally {
      // بعد فك الشاشة يكون الـ ValueNotifier قد تخلّص منه؛ لمسه يرمي.
      if (mounted) {
        setState(() => _isProcessing = false);
      }
    }
  }
}
