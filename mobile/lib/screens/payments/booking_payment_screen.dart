// ignore_for_file: use_build_context_synchronously
// ignore_for_file: unused_element

import 'dart:async';
import 'dart:ui' as ui;

import 'package:drift/drift.dart' hide Column;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../components/app_scaffold.dart';
import '../../mixins/sync_on_exit_mixin.dart';
import '../../models/payment_models.dart';
import '../../providers/appwrite_providers.dart';
import '../../providers/auth_provider.dart';
import '../../providers/repository_providers.dart';
import '../../services/booking_derived_fields_service.dart';
import '../../services/booking_price_adjustment_service.dart';
import '../../services/checkout_refund_service.dart';
import '../../services/enhanced_booking_calculation_service.dart';
import '../../services/guest_price_adjustment_service.dart';
import '../../services/guest_settlement_engine.dart';
import '../../services/local_db.dart' as db;
import '../../services/payment_session_context.dart';
import '../../services/repositories/payments_repository.dart';
import '../../services/repositories/rooms_repository.dart';
import '../../services/stay_balance_calculator.dart';
import '../../services/whatsapp_service.dart';
import '../../utils/booking_night_coverage.dart';
import '../../utils/checkout_moment.dart';
import '../../utils/counted_payment.dart';
import '../../utils/currency_formatter.dart';
import '../../utils/date_parser.dart';
import '../../utils/debug_log.dart';
import '../../utils/english_digits_input_formatter.dart';
import '../../utils/hotel_date_helper.dart';
import '../../utils/hotel_day_ticker.dart';
import '../../utils/hotel_time_engine.dart';
import '../../utils/hotel_timezone.dart';
import '../../widgets/hotel_day_crossing_banner.dart';
import '../../utils/loading_snackbar.dart';
import '../../utils/root_save_notifications.dart';
import '../../utils/safe_file_name.dart';
import '../../utils/status_utils.dart';
import '../../utils/time.dart';
import 'payment_history_screen.dart';
import 'widgets/actions_tab.dart';
import 'widgets/payment_summary_card.dart';

class BookingPaymentScreen extends ConsumerStatefulWidget {
  const BookingPaymentScreen({
    required this.booking,
    this.refreshDerivedFieldsOnInit = true,
    this.listenToHotelDayTicker = true,
    super.key,
  });
  final db.Booking booking;

  /// يظل مفعّلاً في الإنتاج؛ يُعطّل فقط في اختبارات بناء الواجهة المعزولة
  /// حتى لا يقيس الـ benchmark كتابة قاعدة البيانات أو تفعيل المزامنة.
  final bool refreshDerivedFieldsOnInit;

  /// يبقى الاشتراك مفعلاً في التطبيق؛ يوقف في benchmark الواجهة المعزول
  /// لأن مؤقت اليوم الفندقي العام لا يقيس بناء شاشة الدفع.
  final bool listenToHotelDayTicker;

  @override
  ConsumerState<BookingPaymentScreen> createState() =>
      _BookingPaymentScreenState();
}

class _BookingPaymentScreenState extends ConsumerState<BookingPaymentScreen>
    with SingleTickerProviderStateMixin, SyncOnExitMixin {
  @override
  String get screenId => 'booking_payment';
  late TabController _tabController;
  late TextEditingController _phoneController;
  final _currencyFmt = NumberFormat('#,##0', 'en_US');
  double _remainingAmount = 0;

  /// ✅ P1 (double-checkout): قفل تشغيلي يمنع تسجيل المغادرة مرتين
  /// (منطق refactor/performance-fixes-v2 — إعادة الضغط تستبدل actualCheckout
  /// بوقت أحدث فتمدد الليالي وتضخّم الفاتورة).
  bool _checkoutOperationInFlight = false;

  /// قفل إرسال موحّد لكل عمليات الحفظ في الشاشة (دفعة، مغادرة،
  /// تمديد، خصم، دين، إلغاء، تفاوض): عملية واحدة في كل مرة، فلا
  /// تتقاطع حوارات حفظ متوازية وتكرر الكتابة.
  bool _saveOperationInFlight = false;

  bool _tryBeginSaveOperation() {
    if (_saveOperationInFlight ||
        _isSavingPayment ||
        _checkoutOperationInFlight) {
      return false;
    }
    _saveOperationInFlight = true;
    return true;
  }

  void _endSaveOperation() {
    _saveOperationInFlight = false;
  }

  bool get _saveOperationBusy =>
      _saveOperationInFlight || _isSavingPayment || _checkoutOperationInFlight;
  late String _currentGuestPhone;
  // ✅ أداء: ValueNotifier بدلاً من bool + setState — يمنع إعادة بناء الشاشة كاملة
  final _isSavingPaymentNotifier = ValueNotifier<bool>(false);
  bool get _isSavingPayment => _isSavingPaymentNotifier.value;
  set _isSavingPayment(bool v) => _isSavingPaymentNotifier.value = v;
  double _debtAmount = 0;
  // ✅ قائمة الديون غير المسددة لهذا الحجز (تُستخدم لزر خصم مبلغ من الدين)
  List<db.Debt> _unsettledDebts = [];
  StreamSubscription<void>? _hotelDayTickerSub;

  Payment _mapDbPaymentToUi(db.Payment p) {
    return Payment(
      id: p.localUuid,
      bookingId: widget.booking.localUuid,
      amount: p.amount,
      method: _mapDbMethodToUi(p.paymentMethod),
      status: PaymentStatus.completed,
      // تاريخ العرض في الكشف/الجدول: اليوم الفندقي المحلول + وقت
      // القبض الفعلي — دفعة 2026-12-25 01:00 تُعرض 2026/12/24.
      paymentDate:
          HotelTimeEngine.paymentHotelDateTime(
            storedHotelDayKey: p.hotelDayKey,
            paymentDate: p.paymentDate,
          ) ??
          DateTime.tryParse(p.paymentDate) ??
          DateTime.now(),
      notes: p.notes,
      receivedBy: 'admin',
      createdAt: DateTime.now(),
      updatedAt: DateTime.now(),
    );
  }

  PaymentMethod _mapDbMethodToUi(String m) {
    switch (m) {
      case 'نقدي':
      case 'نقداً':
        return PaymentMethod.cash;
      case 'بطاقة':
      case 'بطاقة ائتمان':
        return PaymentMethod.card;
      case 'تحويل':
      case 'تحويل بنكي':
        return PaymentMethod.transfer;
      case 'شيك':
        return PaymentMethod.check;
      case 'تقسيط':
        return PaymentMethod.installment;
      default:
        return PaymentMethod.cash;
    }
  }

  String _mapUiMethodToDb(PaymentMethod m) {
    switch (m) {
      case PaymentMethod.cash:
        return 'نقدي';
      case PaymentMethod.card:
        return 'بطاقة';
      case PaymentMethod.transfer:
        return 'تحويل';
      case PaymentMethod.check:
        return 'شيك';
      case PaymentMethod.installment:
        return 'تقسيط';
    }
  }

  /// تنظيف وتنسيق رقم الهاتف — البادئة الافتراضية 967 (اليمن)
  String _cleanAndFormatPhone(String phone) {
    var digitsOnly = phone.replaceAll(RegExp(r'\D'), '');
    if (digitsOnly.isEmpty) {
      return '';
    }
    // إزالة 00 الدولية
    if (digitsOnly.startsWith('00')) {
      digitsOnly = digitsOnly.substring(2);
    }
    // سبق بإضافة +967
    if (digitsOnly.startsWith('967')) {
      return digitsOnly;
    }
    // 07xx → 967xx (محلي يمني)
    if (digitsOnly.startsWith('07')) {
      digitsOnly = '967${digitsOnly.substring(1)}';
    }
    // 7xx و 9 أرقام → 967xx (محلي يمني بدون صفر)
    else if (digitsOnly.startsWith('7') && digitsOnly.length == 9) {
      digitsOnly = '967$digitsOnly';
    }
    // سعودي: 5xx و 9 أرقام → 966xx
    else if (digitsOnly.startsWith('5') && digitsOnly.length == 9) {
      digitsOnly = '966$digitsOnly';
    }
    // سبق بإضافة +966
    else if (digitsOnly.startsWith('966')) {
      return digitsOnly;
    }
    // البادئة الافتراضية: أي رقم لا يبدأ بمعرف دولة → 967
    else if (digitsOnly.length <= 10 && !digitsOnly.startsWith('+')) {
      digitsOnly = '967$digitsOnly';
    }
    return digitsOnly;
  }

  @override
  void initState() {
    super.initState();
    _tabController = TabController(length: 2, vsync: this);
    _phoneController = TextEditingController(text: widget.booking.guestPhone);
    _currentGuestPhone = widget.booking.guestPhone;
    unawaited(_checkForDebts());
    if (widget.refreshDerivedFieldsOnInit) {
      unawaited(_refreshBookingNights());
    }
    if (widget.listenToHotelDayTicker) {
      _startHotelDayAutoRefresh();
    }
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

  Future<void> _checkForDebts() async {
    final debtsRepo = ref.read(debtsRepoProvider);
    final debts = await debtsRepo.listByBookingLocalId(widget.booking.id);
    if (mounted) {
      double totalDebt = 0;
      // ✅ حفظ الديون غير المسددة لاستخدامها في زر خصم مبلغ من الدين
      final unsettled = <db.Debt>[];
      for (final d in debts) {
        if (d.isSettled == 0 && d.remainingAmount > 0) {
          totalDebt += d.remainingAmount;
          unsettled.add(d);
        }
      }
      setState(() {
        _debtAmount = totalDebt;
        _unsettledDebts = unsettled;
      });
    }
  }

  /// يحدّث الحقول المشتقة للعرض فقط؛ فتح الشاشة ليس تغييراً من المستخدم.
  /// لذلك لا ينبغي أن ينشئ Outbox أو يغيّر قائمة التغييرات المحلية.
  Future<void> _refreshBookingNights() async {
    final db = ref.read(databaseProvider);
    final derivedService = BookingDerivedFieldsService(db);
    await derivedService.refreshForBookingId(
      widget.booking.id,
      enqueueOutbox: false,
    );
  }

  DateTime? _parseDateTime(String? value) => DateParser.parse(value);

  bool _isAlreadyCheckedOut(db.Booking b) =>
      b.actualCheckout?.trim().isNotEmpty == true;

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
      HotelTimeEngine.boundaryHour,
      HotelTimeEngine.boundaryMinute,
    );
    final effectiveStart = discountDayStart.isAfter(checkin)
        ? discountDayStart
        : checkin;
    if (!checkout.isAfter(effectiveStart)) {
      return 0;
    }
    return Time.nightsWithCutoff(effectiveStart, checkout: checkout);
  }

  /// ════════════════════════════════════════════════════════════════
  /// مصدر موحد لحساب الليالي والتكلفة — يزيل التباين بين
  /// العرض الرئيسي و _calculateCurrentTotals() ومسار التمديد.
  /// ═══════════════════════════════════════════════════════════════
  _StayCalculation _calculateStay({
    required DateTime checkin,
    required DateTime? actualCheckout,
    required List<db.BookingNight> nights,
    required double roomRate,
    required double discount,
    required String discountType,
    required DateTime? discountStartDate,
    List<db.BookingPriceAdjustment> adjustments = const [],
    String roomNumber = '',
    DateTime? asOf,
  }) {
    // التاريخ المخطط لا يوقف تراكم الليالي. نستخدم actualCheckout إذا
    // سُجّل وكان في الماضي، وإلا نواصل الحساب حتى اللحظة الحالية.
    final now = asOf ?? DateTime.now();
    final DateTime effectiveCheckout =
        actualCheckout != null && !actualCheckout.isAfter(now)
        ? actualCheckout
        : now;

    final int actualNights = Time.nightsWithCutoff(
      checkin,
      checkout: effectiveCheckout,
    );

    // ── حارس سلامة لسجلات الليالي ────────────────────────────────
    // لا نعتمد على nights.length عميّاً — نتأكد أن السجلات نظيفة:
    // لا تكرار، لا فجوات في التسلسل، لا ليالٍ مستقبلية زائدة، finalRate صحيح.
    final bool nightsAreClean = _validateNightsIntegrity(nights, actualNights);
    final int nightsCount = (nightsAreClean && nights.isNotEmpty)
        ? nights.length
        : actualNights;

    // ── تكلفة الليالي ──────────────────────────────────────────
    // دفتر نظيف بلا تعديلات: finalRate المخزن. مع تعديلات نشطة
    // يُعاد تسعير كل ليلة من أساس مقطعها المخزن + التعديلات
    // السارية في يومها + الخصم الإرثي الليلي بمحرك التسوية
    // الواحد، لا من نهائي دفتر قد يسبق وصول تعديل مسحوب.
    // بلا دفتر نظيف لا تُتجاهل تعديلات السعر أبداً (P0): كل
    // ليلة بسعر الغرفة + تعديلاتها السارية في يومها الفندقي.
    double nightTotal;
    double effectiveNightlyRate;
    double? engineTotalAmount;
    var unknownBaseDays = const <DateTime>[];
    // تفصيل الفاتورة الشاملة: الإجمالي قبل التخفيض/الزيادة
    // والمطبق منهما على الصافي، من مصدر الحساب نفسه حتى لا
    // ازدواج بين المؤرخ والإرثي ولا معادلة غير صحيحة.
    var grossAmount = 0.0;
    var engineDiscountRaw = 0.0;
    var engineSurchargeRaw = 0.0;
    var engineDiscountedNights = 0;
    var engineSurchargeNights = 0;
    var usedEngine = false;
    final legacy = LegacyDiscount(
      amount: discount > 0 ? discount.truncate() : 0,
      type: discountType,
      startDay: discountStartDate == null
          ? null
          : GuestSettlementEngine.parseDay(
              HotelTimeEngine.getHotelDayKey(dateTime: discountStartDate),
            ),
    );
    if (nightsAreClean && nights.isNotEmpty && adjustments.isEmpty) {
      final checkinDay = GuestSettlementEngine.parseDay(
        HotelTimeEngine.getHotelDayKey(dateTime: checkin),
      );
      final todayDay = GuestSettlementEngine.parseDay(
        HotelTimeEngine.getHotelDayKey(dateTime: now),
      );
      if (checkinDay != null && todayDay != null && actualNights > 0) {
        unknownBaseDays = GuestSettlementEngine.unknownPastDays(
          checkinDay: checkinDay,
          horizonDay: checkinDay.add(Duration(days: actualNights - 1)),
          storedDays: [
            for (final n in nights)
              if (n.baseRate > 0 || (n.finalRate - n.adjustment).truncate() > 0)
                GuestSettlementEngine.parseDay(n.hotelDayKey),
          ].whereType<DateTime>(),
          todayHotelDay: todayDay,
        );
      }
      nightTotal = nights.fold<double>(
        0,
        (sum, n) => sum + (n.finalRate > 0 ? n.finalRate : n.nightlyRate),
      );
      // أساس كل ليلة قبل تعديلها: الصريح، وإلا النهائي ناقص
      // تعديلها المخزن — بريالات كاملة.
      grossAmount = nights.fold<double>(0, (sum, n) {
        final base = n.baseRate > 0
            ? n.baseRate.truncate()
            : (n.finalRate - n.adjustment).truncate();
        return sum + (base > 0 ? base : 0);
      });
      effectiveNightlyRate = nightsCount > 0
          ? nightTotal / nightsCount
          : roomRate;
    } else {
      final checkinDay = GuestSettlementEngine.parseDay(
        HotelTimeEngine.getHotelDayKey(dateTime: checkin),
      )!;
      final storedByDay = {
        for (final n in nights) n.hotelDayKey: n,
      };
      final engineNights = <SettlementNightInput>[];
      for (var i = 0; i < actualNights; i++) {
        final day = checkinDay.add(Duration(days: i));
        final stored = storedByDay[GuestSettlementEngine.formatDay(day)];
        final storedBase = stored == null
            ? 0
            : (stored.baseRate > 0
                  ? stored.baseRate.truncate()
                  : (stored.finalRate - stored.adjustment).truncate());
        engineNights.add(
          SettlementNightInput(
            day: day,
            roomNumber: roomNumber,
            baseRate: storedBase > 0 ? storedBase : roomRate.truncate(),
            baseKnown: storedBase > 0 || i == actualNights - 1,
          ),
        );
      }
      final settlement = GuestSettlementEngine.settle(
        nights: engineNights,
        adjustments: adjustments,
        legacy: legacy,
      );
      nightTotal = settlement.grossDue.toDouble();
      engineTotalAmount = settlement.totalDue.toDouble();
      unknownBaseDays = settlement.unknownBaseDays;
      usedEngine = true;
      for (final period in settlement.periods) {
        grossAmount += period.basePerNight * period.nights;
        engineSurchargeRaw += period.surchargePerNight * period.nights;
        engineDiscountRaw += period.discountPerNight * period.nights;
        if (period.discountPerNight > 0) {
          engineDiscountedNights += period.nights;
        }
        if (period.surchargePerNight > 0) {
          engineSurchargeNights += period.nights;
        }
      }
      // الإرثي الكلي مرة واحدة بمقداره المطبق بعد حدّ ريال/ليلة.
      engineDiscountRaw += settlement.legacyTotalApplied;
      if (settlement.legacyTotalApplied > 0 &&
          engineDiscountedNights < actualNights) {
        engineDiscountedNights = actualNights;
      }
      effectiveNightlyRate = actualNights > 0
          ? nightTotal / actualNights
          : roomRate;
    }

    // الخصم الكلي بأرضية minNetTotal نفسها في المحرك والكنوني.
    final double totalAmount =
        engineTotalAmount ??
        (discount > 0 && discountType == 'total'
            ? (nightTotal - discount.truncate())
                  .clamp(
                    nightTotal < nightsCount
                        ? nightTotal
                        : nightsCount.toDouble(),
                    nightTotal,
                  )
                  .toDouble()
            : nightTotal);

    // ── تفصيل الخصم/الإضافات من السجلات النظيفة فقط ───────────────
    int discountedNights = 0;
    int surchargeNights = 0;
    int normalNights = nightsCount;
    double totalDiscount = 0;
    double totalSurcharge = 0;

    if (nightsAreClean && nights.isNotEmpty) {
      discountedNights = nights.where((n) => n.adjustment < 0).length;
      surchargeNights = nights.where((n) => n.adjustment > 0).length;
      normalNights = nightsCount - discountedNights - surchargeNights;
      if (normalNights < 0) normalNights = 0;
      totalDiscount = nights.fold<double>(
        0,
        (sum, n) => sum + (n.adjustment < 0 ? -n.adjustment : 0),
      );
      totalSurcharge = nights.fold<double>(
        0,
        (sum, n) => sum + (n.adjustment > 0 ? n.adjustment : 0),
      );
      // نفس منطق التنظيف الموجود في الكود الأصلي
      if (discount <= 0 && totalDiscount > 0) {
        final hasValidBaseRates = nights.any((n) => n.baseRate > 0);
        if (!hasValidBaseRates) {
          totalDiscount = 0;
          discountedNights = 0;
          normalNights = nightsCount;
        } else {
          final allRatesMatchBase = nights.every(
            (n) => (n.finalRate - n.baseRate).abs() < 0.01,
          );
          if (allRatesMatchBase) {
            totalDiscount = 0;
            discountedNights = 0;
            normalNights = nightsCount;
          }
        }
      }
    } else if (discount > 0 && discountType == 'per_night') {
      discountedNights = _countNightsWithDiscount(
        checkin,
        effectiveCheckout,
        discountStartDate,
      );
      normalNights = nightsCount - discountedNights;
      if (normalNights < 0) normalNights = 0;
      totalDiscount = discountedNights * discount;
    } else if (discount > 0 && discountType == 'total') {
      totalDiscount = discount;
    }

    // مسار المحرك هو مصدر الصافي، فعدادات التخفيض/الزيادة
    // وإجمالياتهما منه أيضاً لا من دفتر قد يسبق تعديلاً مسحوباً.
    if (usedEngine) {
      discountedNights = engineDiscountedNights;
      surchargeNights = engineSurchargeNights;
      normalNights = nightsCount - discountedNights - surchargeNights;
      if (normalNights < 0) normalNights = 0;
      totalDiscount = engineDiscountRaw;
      totalSurcharge = engineSurchargeRaw;
    }

    // المطبق فعلاً على الصافي: فائض الخصم وحدّ ريال/ليلة لا
    // يدخلان المعادلة. بلا دليل تخفيض (مؤرخ/إرثي) لا يُسمّى
    // فرق سعر يدوي تخفيضاً، وبلا زيادة مسجلة لا زيادة.
    final surchargeAmount = totalSurcharge.truncate().toDouble();
    final appliedDiscount =
        grossAmount.truncate() + surchargeAmount - totalAmount.truncate();
    final hasDiscountEvidence = usedEngine
        ? engineDiscountRaw > 0
        : (totalDiscount > 0 || discount > 0);
    final discountAmount = hasDiscountEvidence && appliedDiscount > 0
        ? appliedDiscount
        : 0.0;
    final breakdownGross =
        (discountAmount > 0 || surchargeAmount > 0) && appliedDiscount >= 0
        ? grossAmount.truncate().toDouble()
        : 0.0;

    return _StayCalculation(
      actualNights: actualNights,
      nightsCount: nightsCount,
      nightTotal: nightTotal,
      totalAmount: totalAmount,
      effectiveNightlyRate: effectiveNightlyRate,
      discountedNights: discountedNights,
      surchargeNights: surchargeNights,
      normalNights: normalNights,
      totalDiscount: totalDiscount,
      totalSurcharge: totalSurcharge,
      nightsAreClean: nightsAreClean,
      unknownBaseDays: unknownBaseDays,
      grossAmount: breakdownGross,
      discountAmount: discountAmount,
      surchargeAmount: breakdownGross > 0 ? surchargeAmount : 0,
    );
  }

  /// يتحقق من نظافة سجلات BookingNight:
  /// - لا تكرار في sequence
  /// - لا فجوات في sequence
  /// - لا ليالٍ مستقبلية تتجاوز actualNights
  /// - finalRate/nightlyRate > 0
  bool _validateNightsIntegrity(
    List<db.BookingNight> nights,
    int expectedNights,
  ) {
    if (nights.isEmpty) return false;

    // 1) لا تكرار في sequence
    final sequences = nights.map((n) => n.sequence).toList();
    if (sequences.length != sequences.toSet().length) {
      dwarn(() => '⚠️ [NightsIntegrity] تكرار في sequence: $sequences');
      return false;
    }

    // 2) لا فجوات — sequence يجب أن يكون 1..n متواصلاً
    sequences.sort();
    for (int i = 0; i < sequences.length; i++) {
      if (sequences[i] != i + 1) {
        dwarn(
          () =>
              '⚠️ [NightsIntegrity] فجوة في sequence عند الفهرس $i: ${sequences[i]}',
        );
        return false;
      }
    }

    // 3) عدد السجلات لا يتجاوز الليالي المتوقعة (منع ليالٍ مستقبلية زائدة)
    if (nights.length > expectedNights) {
      dwarn(
        () =>
            '⚠️ [NightsIntegrity] سجلات الليالي (${nights.length}) > الليالي المتوقعة ($expectedNights)',
      );
      return false;
    }

    // 4) كل ليلة لها سعر صحيح (> 0)
    for (final n in nights) {
      final rate = n.finalRate > 0 ? n.finalRate : n.nightlyRate;
      if (rate <= 0) {
        dwarn(
          () =>
              '⚠️ [NightsIntegrity] ليلة sequence=${n.sequence} بسعر غير صالح: finalRate=${n.finalRate}, nightlyRate=${n.nightlyRate}',
        );
        return false;
      }
    }

    return true;
  }

  @override
  void dispose() {
    unawaited(_hotelDayTickerSub?.cancel());
    _tabController.dispose();
    _phoneController.dispose();
    _isSavingPaymentNotifier.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // ✅ إعادة هيكلة: استبدال 5 StreamBuilders متداخلة بـ Riverpod providers
    // مسطحة. كل provider يُدار بشكل مستقل — لا pyramid of doom.
    final bookingAsync = ref.watch(liveBookingProvider(widget.booking.id));
    final booking = bookingAsync.valueOrNull ?? widget.booking;

    final roomAsync = ref.watch(liveRoomByNumberProvider(booking.roomNumber));
    final adjustmentsAsync = ref.watch(
      bookingPriceAdjustmentsProvider(booking.id),
    );
    final nightsAsync = ref.watch(bookingNightsProvider(booking.id));
    final paymentsAsync = ref.watch(bookingPaymentsDirectProvider(booking.id));

    // ✅ إصلاح Gemini: التحقق من loading state لمنع حسابات خاطئة
    if (bookingAsync.isLoading ||
        roomAsync.isLoading ||
        adjustmentsAsync.isLoading ||
        nightsAsync.isLoading ||
        paymentsAsync.isLoading) {
      return PopScope(
        canPop: !_isSavingPayment,
        child: const AppScaffold(
          title: 'معالجة المدفوعات',
          // تراجع المالك 2026-12-23 عن تكبير خط هذه الشاشة فقط.
          textScaleFactor: 0.9,
          body: Center(child: CircularProgressIndicator()),
        ),
      );
    }

    final room = roomAsync.valueOrNull;
    final double roomRate = room?.price ?? 0;

    final checkin = DateTime.tryParse(booking.checkinDate);
    if (checkin == null) {
      return PopScope(
        canPop: !_isSavingPayment,
        child: const AppScaffold(
          title: 'معالجة المدفوعات',
          textScaleFactor: 0.9,
          body: Center(child: Text('خطأ: تاريخ الوصول للحجز غير صالح.')),
        ),
      );
    }
    final plannedCheckout = booking.checkoutDate != null
        ? DateTime.tryParse(booking.checkoutDate!)
        : null;
    final actualCheckout = booking.actualCheckout != null
        ? DateTime.tryParse(booking.actualCheckout!)
        : null;
    final expectedNights = booking.expectedNights;
    final now = DateTime.now();
    final effectiveCheckout = Time.effectiveStayEnd(
      actualCheckout: actualCheckout,
      now: now,
    );
    final actualNights = Time.nightsWithCutoff(
      checkin,
      checkout: effectiveCheckout,
    );
    final hasNotCheckedOut =
        actualCheckout == null || actualCheckout.isAfter(now);
    final nowIsAfterCutoff = HotelDateHelper.isNowAfterCutoff();
    final discount = booking.discount;
    final discountType = booking.discountType;
    final discountStartDate = _parseDateTime(booking.discountStartDate);

    // تعديلات الأسعار (providers تم تعريفها في الأعلى)
    final rawAdjustments =
        adjustmentsAsync.valueOrNull ?? const <db.BookingPriceAdjustment>[];
    final filteredAdjustments = StayBalanceCalculator.filterActiveAdjustments(
      booking,
      rawAdjustments,
    );

    // ليالي الحجز (provider تم تعريفه في الأعلى)
    final rawNights = nightsAsync.valueOrNull ?? const <db.BookingNight>[];
    final nights =
        BookingNightCoverage.completeForStay(
          nights: rawNights,
          bookingLocalId: booking.id,
          bookingUuid: booking.localUuid,
          checkin: checkin,
          expectedNights: actualNights,
        ) ??
        const <db.BookingNight>[];
    final stayCalc = _calculateStay(
      checkin: checkin,
      actualCheckout: actualCheckout,
      nights: nights,
      roomRate: roomRate,
      discount: discount,
      discountType: discountType,
      discountStartDate: discountStartDate,
      adjustments: filteredAdjustments,
      roomNumber: booking.roomNumber,
      asOf: now,
    );
    final nightsCount = stayCalc.nightsCount;
    final double totalAmount = stayCalc.totalAmount;
    final discountedNights = stayCalc.discountedNights;
    final surchargeNights = stayCalc.surchargeNights;
    final normalNights = stayCalc.normalNights;
    final totalDiscount = stayCalc.totalDiscount;
    final totalSurcharge = stayCalc.totalSurcharge;

    // مدفوعات الحجز (provider تم تعريفه في الأعلى)
    // الرصيد الفعلي = مجموع الدفعات الفعلية: غير الملغاة وغير المعلّقة
    // (متطابق مع قاعدة EnhancedBookingCalculationService._getTotalPayments
    // حتى تتطابق رقاقة «المدفوع» مع totalPaidCached في كل الشاشات).
    final dbPayments = paymentsAsync.valueOrNull ?? const <db.Payment>[];
    final paidAmount = dbPayments
        .where((p) => !p.isVoided && !p.isPendingBalance)
        .fold<double>(0, (s, p) => s + p.amount);

    // ✅ بطاقة «آخر مبلغ مدفوع»: الاختيار باليوم الفندقي المحلول لا
    // بالتاريخ التقويمي (مطابقة Kotlin lastPaymentByHotelDay).
    final lastPayment = selectLastPaymentByHotelDay(dbPayments);
    final hotelDay = HotelTimeEngine.getHotelDayKey();
    final todayPaidAmount = dbPayments
        .where(
          (p) =>
              !p.isVoided &&
              !p.isPendingBalance &&
              HotelTimeEngine.paymentBelongsToHotelDay(
                storedHotelDayKey: p.hotelDayKey,
                paymentDate: p.paymentDate,
                hotelDayKey: hotelDay,
              ),
        )
        .fold<double>(0, (s, p) => s + p.amount);
    // الرصيد السالب يعني رصيداً دائناً للنزيل، وليس متبقياً صفراً
    // (منطق refactor/performance-fixes-v2 — قصّه إلى صفر كان يخفي
    // الفائض عن النزيل وعن مسارات الدفع اللاحقة).
    final remainingAmount = totalAmount - paidAmount;
    _remainingAmount = remainingAmount;
    final uiPayments = dbPayments.map(_mapDbPaymentToUi).toList();
    final summary = BookingPaymentSummary(
      bookingId: booking.localUuid,
      totalAmount: totalAmount,
      paidAmount: paidAmount,
      remainingAmount: remainingAmount,
      payments: uiPayments,
      overallStatus: remainingAmount <= 0
          ? PaymentStatus.completed
          : PaymentStatus.pending,
      grossAmount: stayCalc.grossAmount,
      discountAmount: stayCalc.discountAmount,
      surchargeAmount: stayCalc.surchargeAmount,
    );
    // عرض التخفيض/الزيادة لكل المستخدمين بلا استثناء؛ زر
    // التفاوض/التحرير وحده بصلاحية الخصم/المدير الكامل.
    final canDiscountPayments =
        ref.watch(authProvider).currentUser?.canDiscountPayments ?? false;

    return PopScope(
      canPop: !_isSavingPayment,
      onPopInvokedWithResult: (didPop, result) {
        if (didPop) return;
        unawaited(
          showDialog<void>(
            context: context,
            barrierDismissible: false,
            builder: (ctx) => const PopScope(
              canPop: false,
              child: AlertDialog(
                title: Row(
                  children: [
                    SizedBox(
                      width: 20,
                      height: 20,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                    SizedBox(width: 12),
                    Text('جاري الحفظ'),
                  ],
                ),
                content: Text('يرجى الانتظار حتى يتم حفظ الدفعة...'),
              ),
            ),
          ),
        );
      },
      child: AppScaffold(
        title: 'معالجة المدفوعات',
        // تراجع المالك 2026-12-23 عن تكبير خط هذه الشاشة فقط،
        // وباقي الشاشات والتحسينات كما هي.
        textScaleFactor: 0.9,
        actions: [
          IconButton(
            onPressed: () => Navigator.push<void>(
              context,
              MaterialPageRoute<void>(
                builder: (context) =>
                    PaymentHistoryScreen(bookingId: widget.booking.localUuid),
              ),
            ),
            icon: const Icon(Icons.history),
            tooltip: 'سجل المدفوعات',
          ),
        ],
        body: RepaintBoundary(
          child: Column(
            children: [
              // رأس قابل للتمرير: عرض ضيق/تكبير خط لا يفيض عمودياً
              // ولا يقص بطاقة الملخص — التبويبات تبقى ثابتة أسفله.
              Flexible(
                child: SingleChildScrollView(
                  child: Column(
                    children: [
                      RepaintBoundary(
                        child: PaymentSummaryCard(
                          summary: summary,
                          expectedNights: expectedNights,
                          actualNights: nightsCount,
                          checkin: checkin,
                          booking: booking,
                          guestPhone: _currentGuestPhone,
                          currencyFmt: _currencyFmt,
                          debtAmount: _debtAmount,
                          liveBooking: booking,
                          roomRate: roomRate,
                          priceAdjustments: filteredAdjustments,
                          plannedCheckout: plannedCheckout,
                          actualCheckout: actualCheckout,
                          discount: discount,
                          normalNights: normalNights,
                          discountedNights: discountedNights,
                          surchargeNights: surchargeNights,
                          totalDiscount: totalDiscount,
                          totalSurcharge: totalSurcharge,
                          hasNotCheckedOut: hasNotCheckedOut,
                          nowIsAfterCutoff: nowIsAfterCutoff,
                          actualNightsDynamic: actualNights,
                          todayPaidAmount: todayPaidAmount,
                          storedNightBaseRates: {
                            for (final night in nights)
                              if (night.baseRate > 0)
                                night.hotelDayKey: night.baseRate,
                          },
                          onAddBalancePayment: () => _showPaymentDialog(
                            PaymentMethod.cash,
                            null,
                            'رصيد تراكمي للنزيل',
                          ),
                        ),
                      ),
                      // ✅ بطاقة صغيرة: آخر مبلغ مدفوع — المبلغ فقط بدون زيادات
                      if (lastPayment != null)
                        RepaintBoundary(
                          child: _buildLastPaymentCard(lastPayment),
                        ),
                      if (canDiscountPayments &&
                          booking.actualCheckout?.trim().isNotEmpty != true &&
                          StatusUtils.isBookingActive(booking))
                        Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 16),
                          child: SizedBox(
                            width: double.infinity,
                            child: OutlinedButton.icon(
                              onPressed: () => _showRoomRateNegotiationDialog(
                                booking: booking,
                                baseRoomRate: roomRate,
                              ),
                              icon: const Icon(Icons.price_change),
                              label: const Text(
                                'تعديل سعر الغرفة (زيادة أو تخفيض)',
                              ),
                            ),
                          ),
                        ),
                      if (stayCalc.unknownBaseDays.isNotEmpty)
                        Padding(
                          padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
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
                                    stayCalc.unknownBaseDays,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 8),
              Container(
                margin: const EdgeInsets.symmetric(horizontal: 16),
                decoration: BoxDecoration(
                  color: Theme.of(context).colorScheme.surfaceContainerHighest,
                  borderRadius: BorderRadius.circular(25),
                ),
                child: TabBar(
                  controller: _tabController,
                  indicator: BoxDecoration(
                    borderRadius: BorderRadius.circular(25),
                    color: Theme.of(context).colorScheme.primary,
                  ),
                  indicatorSize: TabBarIndicatorSize.tab,
                  labelColor: Theme.of(context).colorScheme.onPrimary,
                  unselectedLabelColor: Theme.of(
                    context,
                  ).colorScheme.onSurfaceVariant,
                  labelStyle: const TextStyle(fontSize: 13),
                  unselectedLabelStyle: const TextStyle(fontSize: 13),
                  dividerColor: Colors.transparent,
                  tabs: const [
                    Tab(text: 'دفعة جديدة'),
                    Tab(text: 'الإجراءات'),
                  ],
                ),
              ),
              Expanded(
                child: TabBarView(
                  controller: _tabController,
                  children: [
                    RepaintBoundary(
                      child: _buildNewPaymentTab(
                        summary,
                        nights: nights,
                        remainingAmount: remainingAmount,
                        roomRate: roomRate,
                      ),
                    ),
                    RepaintBoundary(
                      child: ActionsTab(
                        summary: summary,
                        booking: booking,
                        nights: nights,
                        currencyFmt: _currencyFmt,
                        debtAmount: _debtAmount,
                        unsettledDebts: _unsettledDebts,
                        onGenerateInvoice: () => _generateInvoice(summary),
                        onShowPaymentHistory: () => Navigator.push<void>(
                          context,
                          MaterialPageRoute<void>(
                            builder: (context) => PaymentHistoryScreen(
                              bookingId: widget.booking.localUuid,
                            ),
                          ),
                        ),
                        onShowCheckoutConfirmation: (s, b, n) =>
                            _showCheckoutConfirmation(s, booking: b, nights: n),
                        onShowEarlyCheckout: _showEarlyCheckoutDialog,
                        onShowCancelTodayPayment: _showCancelTodayPaymentDialog,
                        onSendAccountStatement: _sendAccountStatement,
                        onCreateDebtFromRemaining:
                            _createDebtFromRemainingBalance,
                        onShowDiscountDialog: _showDiscountAmountDialog,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// ✅ بطاقة صغيرة تعرض آخر مبلغ مدفوع مع تاريخه الفندقي تحت المبلغ
  /// (مطابقة Kotlin LastPaymentCard): دفعة 2026-12-25 01:00 تُعرض
  /// 2026/12/24، والمفتاح المخزّن يغلب التاريخ.
  Widget _buildLastPaymentCard(db.Payment lastPayment) {
    final dateText = lastPaymentHotelDateLabel(lastPayment);
    return Container(
      margin: const EdgeInsets.symmetric(horizontal: 16),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: Colors.green.shade50,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: Colors.green.shade200),
      ),
      child: Row(
        children: [
          Expanded(
            child: Text(
              'آخر مبلغ مدفوع',
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.bold,
                color: Colors.grey.shade700,
              ),
            ),
          ),
          Column(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              Text(
                _currencyFmt.format(lastPayment.amount),
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.bold,
                  color: Colors.green.shade800,
                ),
              ),
              const SizedBox(height: 2),
              Text(
                dateText,
                style: TextStyle(fontSize: 11, color: Colors.grey.shade600),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildAmountChip(String label, double amount, Color color) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.1),
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: color.withValues(alpha: 0.3)),
      ),
      child: Column(
        children: [
          Text(
            _currencyFmt.format(amount),
            style: TextStyle(
              fontSize: 11,
              fontWeight: FontWeight.bold,
              color: color,
            ),
          ),
          Text(
            label,
            style: TextStyle(fontSize: 9, color: color.withValues(alpha: 0.8)),
            textAlign: TextAlign.center,
          ),
        ],
      ),
    );
  }

  Widget _buildDetailChip(
    BuildContext context, {
    required IconData icon,
    required String label,
    required String value,
    Color? color,
  }) {
    final chipColor = color ?? Theme.of(context).colorScheme.primary;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
      decoration: BoxDecoration(
        color: chipColor.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: chipColor.withValues(alpha: 0.2)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 12, color: chipColor),
          const SizedBox(width: 4),
          Text(
            label,
            style: TextStyle(
              color: chipColor,
              fontWeight: FontWeight.bold,
              fontSize: 10,
            ),
          ),
          const SizedBox(width: 2),
          Text(value, style: TextStyle(color: chipColor, fontSize: 10)),
        ],
      ),
    );
  }

  Widget _buildNewPaymentTab(
    BookingPaymentSummary summary, {
    List<db.BookingNight> nights = const [],
    double remainingAmount = 0,
    double roomRate = 0,
  }) {
    if (summary.isFullyPaid) {
      return Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            const Icon(Icons.check_circle, size: 80, color: Colors.green),
            const SizedBox(height: 16),
            const Text(
              'تم سداد المبلغ كاملاً',
              style: TextStyle(fontSize: 14, fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 8),
            // المتبقي صفر دائماً هنا؛ أي فائض رصيد دائن بمبلغ موجب.
            Text(
              'المتبقي: ${_currencyFmt.format(summary.displayRemainingAmount)}',
              style: const TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.bold,
                color: Colors.green,
              ),
            ),
            if (summary.creditAmount > 0) ...[
              const SizedBox(height: 4),
              Text(
                'رصيد دائن للنزيل: ${_currencyFmt.format(summary.creditAmount)}',
                style: const TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.bold,
                  color: Colors.green,
                ),
              ),
            ],
            const SizedBox(height: 8),
            const Text(
              'يمكنك الآن تسجيل مغادرة العميل',
              style: TextStyle(color: Colors.grey),
            ),
          ],
        ),
      );
    }

    return RefreshIndicator(
      onRefresh: _refreshBookingNights,
      child: SingleChildScrollView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.all(10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              'إضافة دفعة جديدة',
              style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 8),

            // نموذج إضافة الدفعة
            _buildPaymentForm(
              summary,
              nights: nights,
              remainingAmount: remainingAmount,
              roomRate: roomRate,
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildPaymentForm(
    BookingPaymentSummary summary, {
    List<db.BookingNight> nights = const [],
    double remainingAmount = 0,
    double roomRate = 0,
  }) {
    final remaining = CurrencyFormatter.roundToInt(
      summary.remainingAmount,
    ).abs();
    return Column(
      children: [
        // حقل رقم الهاتف مخفي - للاستخدام الداخلي فقط
        Visibility(
          visible: false,
          maintainState: true,
          child: TextFormField(
            controller: _phoneController,
            keyboardType: TextInputType.phone,
            inputFormatters: const [englishIntegerInputFormatter],
            decoration: const InputDecoration(
              labelText: 'رقم هاتف النزيل',
              border: OutlineInputBorder(),
            ),
            textDirection: ui.TextDirection.ltr,
          ),
        ),
        Builder(
          builder: (context) {
            final width = MediaQuery.sizeOf(context).width;
            final crossAxisCount = width < 320 ? 1 : 2;
            return GridView.builder(
              shrinkWrap: true,
              physics: const NeverScrollableScrollPhysics(),
              gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: crossAxisCount,
                childAspectRatio: 3.2,
                crossAxisSpacing: 8,
                mainAxisSpacing: 8,
              ),
              itemCount: 2,
              itemBuilder: (context, index) {
                final methods = [PaymentMethod.cash, PaymentMethod.transfer];
                final method = methods[index];
                return _buildPaymentMethodCard(method);
              },
            );
          },
        ),
        const SizedBox(height: 10),
        const Align(
          alignment: Alignment.centerRight,
          child: Text(
            'دفعات سريعة',
            style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold),
          ),
        ),
        const SizedBox(height: 8),
        Row(
          children: [
            Expanded(
              child: _buildQuickPaymentButton(
                '25%',
                (remaining * 25 / 100).round(),
                summary,
              ),
            ),
            const SizedBox(width: 6),
            Expanded(
              child: _buildQuickPaymentButton(
                '50%',
                (remaining * 50 / 100).round(),
                summary,
              ),
            ),
            const SizedBox(width: 6),
            Expanded(
              child: _buildQuickPaymentButton(
                '75%',
                (remaining * 75 / 100).round(),
                summary,
              ),
            ),
            const SizedBox(width: 6),
            Expanded(
              child: _buildQuickPaymentButton('100%', remaining, summary),
            ),
          ],
        ),
      ],
    );
  }

  Widget _buildPaymentMethodCard(PaymentMethod method) {
    return Card(
      elevation: 1,
      child: InkWell(
        onTap: () => _showPaymentDialog(method),
        borderRadius: BorderRadius.circular(8),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: method.color.withValues(alpha: 0.3)),
          ),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(method.icon, color: method.color, size: 14),
              const SizedBox(width: 4),
              Flexible(
                child: Text(
                  method.displayName,
                  style: TextStyle(
                    fontWeight: FontWeight.bold,
                    color: method.color,
                    fontSize: 11,
                  ),
                  textAlign: TextAlign.center,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildQuickPaymentButton(
    String label,
    int amount,
    BookingPaymentSummary summary,
  ) {
    return ElevatedButton(
      onPressed: amount > 0
          ? () => _showPaymentDialog(PaymentMethod.cash, amount)
          : null,
      style: ElevatedButton.styleFrom(
        backgroundColor: Colors.blue,
        foregroundColor: Colors.white,
        padding: const EdgeInsets.symmetric(vertical: 4),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
      ),
      child: Column(
        children: [
          Text(
            label,
            style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 10),
          ),
          Text(
            _currencyFmt.format(amount),
            style: const TextStyle(fontSize: 9),
          ),
        ],
      ),
    );
  }

  Widget _buildActionCard(
    String title,
    String subtitle,
    IconData icon,
    Color color,
    VoidCallback onTap,
  ) {
    return Card(
      elevation: 1,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(8),
        child: Padding(
          padding: const EdgeInsets.all(6),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              CircleAvatar(
                radius: 14,
                backgroundColor: color.withValues(alpha: 0.15),
                child: Icon(icon, color: color, size: 15),
              ),
              const SizedBox(height: 4),
              Text(
                title,
                style: const TextStyle(
                  fontWeight: FontWeight.bold,
                  fontSize: 10,
                ),
                textAlign: TextAlign.center,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
              const SizedBox(height: 1),
              Text(
                subtitle,
                style: TextStyle(fontSize: 8, color: Colors.grey.shade600),
                textAlign: TextAlign.center,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildInfoRow(String label, String value) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Row(
        children: [
          SizedBox(
            width: 80,
            child: Text(
              '$label:',
              style: const TextStyle(
                fontWeight: FontWeight.bold,
                color: Colors.grey,
                fontSize: 11,
              ),
            ),
          ),
          Expanded(
            child: Text(
              value,
              style: const TextStyle(fontSize: 11),
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ],
      ),
    );
  }

  void _showPaymentDialog(
    PaymentMethod method, [
    int? presetAmount,
    String? presetNotes,
    bool isPendingBalance = false,
  ]) {
    if (_saveOperationBusy) {
      return;
    }
    final amountController = TextEditingController(
      text: presetAmount != null ? presetAmount.toString() : '',
    );
    final notesController = TextEditingController(text: presetNotes ?? '');
    final referenceController = TextEditingController();
    final cardDigitsController = TextEditingController();
    final bankController = TextEditingController();

    // ✅ إصلاح تسرب ذاكرة: استخدام then للتأكد من dispose بعد إغلاق الحوار
    unawaited(
      showDialog<void>(
        context: context,
        builder: (context) => Directionality(
          textDirection: ui.TextDirection.rtl,
          child: AlertDialog(
            title: Row(
              children: [
                Icon(method.icon, color: method.color),
                const SizedBox(width: 8),
                Text('دفع ${method.displayName}'),
              ],
            ),
            content: SizedBox(
              width: double.maxFinite,
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    TextField(
                      controller: amountController,
                      decoration: const InputDecoration(
                        labelText: 'المبلغ*',
                        border: OutlineInputBorder(),
                      ),
                      keyboardType: TextInputType.number,
                      inputFormatters: const [englishIntegerInputFormatter],
                    ),

                    const SizedBox(height: 12),

                    // حقول إضافية حسب طريقة الدفع
                    if (method == PaymentMethod.card) ...[
                      TextField(
                        controller: cardDigitsController,
                        decoration: const InputDecoration(
                          labelText: 'آخر 4 أرقام من البطاقة',
                          border: OutlineInputBorder(),
                        ),
                        keyboardType: TextInputType.number,
                        maxLength: 4,
                        inputFormatters: const [englishIntegerInputFormatter],
                      ),
                      const SizedBox(height: 12),
                    ],

                    if (method == PaymentMethod.transfer) ...[
                      TextField(
                        controller: bankController,
                        decoration: const InputDecoration(
                          labelText: 'اسم البنك',
                          border: OutlineInputBorder(),
                        ),
                      ),
                      const SizedBox(height: 12),
                    ],

                    if (method == PaymentMethod.transfer ||
                        method == PaymentMethod.check) ...[
                      TextField(
                        controller: referenceController,
                        decoration: const InputDecoration(
                          labelText: 'رقم المرجع/الشيك',
                          border: OutlineInputBorder(),
                        ),
                      ),
                      const SizedBox(height: 12),
                    ],

                    TextField(
                      controller: notesController,
                      decoration: const InputDecoration(
                        labelText: 'ملاحظات (اختياري)',
                        border: OutlineInputBorder(),
                      ),
                      maxLines: 2,
                    ),
                  ],
                ),
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('إلغاء'),
              ),
              ElevatedButton(
                onPressed: _isSavingPayment
                    ? null
                    : () => _processPayment(
                        method,
                        amountController.text,
                        notesController.text,
                        referenceController.text,
                        cardDigitsController.text,
                        bankController.text,
                        isPendingBalance: isPendingBalance,
                        dialogContext: context,
                      ),
                child: _isSavingPayment
                    ? const SizedBox(
                        width: 20,
                        height: 20,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Text('تسجيل الدفعة'),
              ),
            ],
          ),
        ),
      ).then((_) {
        // ✅ إصلاح تسرب ذاكرة: dispose المتحكمات بعد إغلاق الحوار
        amountController.dispose();
        notesController.dispose();
        referenceController.dispose();
        cardDigitsController.dispose();
        bankController.dispose();
      }),
    );
  }

  Future<void> _sendPaymentConfirmation(
    double amountPaidNow,
    double remaining,
    String cleanedPhone, {
    required WhatsAppService whatsappService,
    required String guestName,
    required String roomNumber,
    required String saveEventId,
  }) async {
    if (cleanedPhone.isEmpty) {
      return;
    }

    final message = StringBuffer()
      ..writeln('عزيزي $guestName')
      ..writeln(
        'تم استلام دفعتك بقيمة ${_formatAmountForMessage(amountPaidNow)} ريال',
      )
      ..writeln('رقم الغرفة: $roomNumber')
      ..writeln('المبلغ المتبقي: ${_formatAmountForMessage(remaining)} ريال')
      ..writeln('شكراً لاختيارك فندق مارينا')
      ..write('للاستفسار: 9677734587456');

    try {
      final result = await whatsappService.sendMessage(
        phoneE164: cleanedPhone,
        message: message.toString(),
      );
      if (result.quotaMessage != null) {
        RootSaveNotifications.instance.showMessageOnce(
          eventId: '$saveEventId:whatsapp_quota',
          message: result.quotaMessage!,
          backgroundColor: Colors.orange,
        );
      }
    } catch (_) {
      RootSaveNotifications.instance.showMessageOnce(
        eventId: '$saveEventId:whatsapp_failed',
        message: 'تعذّر إرسال رسالة واتساب',
      );
    }
  }

  /// التحقق من وجود ليالي إضافية
  bool _shouldShowExtendedStayOptions(BookingPaymentSummary summary) {
    final checkin =
        DateTime.tryParse(widget.booking.checkinDate) ?? HotelTimezone.now();
    final now = HotelTimezone.now();
    final currentStay = Time.nightsWithCutoff(checkin, checkout: now);
    final expectedNights = widget.booking.expectedNights;

    // عرض خيارات الليالي الإضافية إذا:
    // 1. الليالي الحالية أكثر من المتوقعة
    // 2. أو إذا كان اليوم الحالي بعد تاريخ المغادرة المخطط
    final plannedCheckout = widget.booking.checkoutDate != null
        ? DateTime.tryParse(widget.booking.checkoutDate!)
        : null;
    final isPastCheckoutDate =
        plannedCheckout != null && now.isAfter(plannedCheckout);

    return currentStay > expectedNights || isPastCheckoutDate;
  }

  /// عرض خيارات دفع الليالي الإضافية
  Widget _buildExtendedStayPaymentOptions(BookingPaymentSummary summary) {
    final checkin =
        DateTime.tryParse(widget.booking.checkinDate) ?? DateTime.now();
    final now = DateTime.now();
    final currentStay = Time.nightsWithCutoff(checkin, checkout: now);
    final expectedNights = widget.booking.expectedNights;
    final extraNights = currentStay - expectedNights;

    if (extraNights <= 0) {
      return Container(
        padding: const EdgeInsets.all(16),
        decoration: BoxDecoration(
          color: Colors.blue.shade50,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: Colors.blue.shade200),
        ),
        child: Column(
          children: [
            const Icon(Icons.access_time, color: Colors.blue, size: 32),
            const SizedBox(height: 8),
            Text(
              'خيارات تمديد الإقامة ستظهر عند تجاوز الليالي المخططة',
              style: TextStyle(color: Colors.blue.shade700),
              textAlign: TextAlign.center,
            ),
          ],
        ),
      );
    }

    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: Colors.orange.shade50,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: Colors.orange.shade200),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.schedule, color: Colors.orange, size: 20),
              const SizedBox(width: 8),
              Text(
                'إقامة ممددة - $extraNights ليلة إضافية',
                style: TextStyle(
                  fontWeight: FontWeight.bold,
                  color: Colors.orange.shade800,
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),

          // دفع سريع للليالي الإضافية
          Row(
            children: [
              Expanded(
                child: _buildDailyPaymentButton('دفع ليلة واحدة', summary, 1),
              ),
              const SizedBox(width: 8),
              if (extraNights >= 2) ...[
                Expanded(
                  child: _buildDailyPaymentButton('دفع ليلتين', summary, 2),
                ),
                const SizedBox(width: 8),
              ],
              Expanded(
                child: _buildDailyPaymentButton(
                  'دفع كل الإضافي ($extraNights)',
                  summary,
                  extraNights,
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  /// زر دفع سريع للليالي الإضافية
  Widget _buildDailyPaymentButton(
    String label,
    BookingPaymentSummary summary,
    int nights,
  ) {
    // ✅ استبدال StreamBuilder بـ Riverpod provider (مسطح، لا تداخل)
    final roomAsync = ref.watch(
      liveRoomByNumberProvider(widget.booking.roomNumber),
    );
    final double roomRate = roomAsync.valueOrNull?.price ?? 0;
    final amount = nights * roomRate;

    return ElevatedButton(
      onPressed: amount > 0
          ? () => _showDailyPaymentDialog(nights, amount)
          : null,
      style: ElevatedButton.styleFrom(
        backgroundColor: Colors.orange,
        foregroundColor: Colors.white,
        padding: const EdgeInsets.symmetric(vertical: 12),
      ),
      child: Column(
        children: [
          Text(
            label,
            style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 12),
            textAlign: TextAlign.center,
          ),
          Text(
            _currencyFmt.format(amount),
            style: const TextStyle(fontSize: 11),
          ),
        ],
      ),
    );
  }

  /// نافذة دفع الليالي اليومية
  void _showDailyPaymentDialog(int nights, double amount) {
    if (_saveOperationBusy) {
      return;
    }
    final notesController = TextEditingController(
      text: nights == 1 ? 'دفع ليلة إضافية واحدة' : 'دفع $nights ليالي إضافية',
    );
    final perNight = nights > 0
        ? CurrencyFormatter.roundToInt(amount / nights)
        : 0;

    unawaited(
      showDialog<void>(
        context: context,
        builder: (context) => AlertDialog(
          title: Row(
            children: [
              const Icon(Icons.hotel, color: Colors.orange),
              const SizedBox(width: 8),
              Text('دفع $nights ${nights == 1 ? 'ليلة' : 'ليالي'} إضافية'),
            ],
          ),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                padding: const EdgeInsets.all(16),
                decoration: BoxDecoration(
                  color: Colors.orange.shade50,
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Column(
                  children: [
                    Text('المبلغ: ${_currencyFmt.format(amount)}'),
                    Text('عدد الليالي: $nights'),
                    Text('سعر الليلة: ${_currencyFmt.format(perNight)}'),
                  ],
                ),
              ),
              const SizedBox(height: 16),
              TextField(
                controller: notesController,
                decoration: const InputDecoration(
                  labelText: 'ملاحظات',
                  border: OutlineInputBorder(),
                ),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('إلغاء'),
            ),
            ElevatedButton(
              onPressed: () => _processDailyPayment(
                amount,
                notesController.text,
                nights,
                dialogContext: context,
              ),
              style: ElevatedButton.styleFrom(backgroundColor: Colors.orange),
              child: const Text('تسجيل الدفعة'),
            ),
          ],
        ),
      ).then((_) {
        // ✅ إصلاح تسرب ذاكرة: dispose المتحكم بعد إغلاق الحوار
        notesController.dispose();
      }),
    );
  }

  /// معالجة دفع الليالي الإضافية
  Future<void> _processDailyPayment(
    double amount,
    String notes,
    int nights, {
    BuildContext? dialogContext,
  }) async {
    if (!_tryBeginSaveOperation()) {
      return;
    }
    try {
      await _processDailyPaymentInner(
        amount,
        notes,
        nights,
        dialogContext: dialogContext,
      );
    } finally {
      _endSaveOperation();
    }
  }

  Future<void> _processDailyPaymentInner(
    double amount,
    String notes,
    int nights, {
    BuildContext? dialogContext,
  }) async {
    // التقاط مسار الحوار والهوية والخدمات قبل أي await؛ النتيجة تصل
    // جذرياً مرة واحدة حتى لو فُكّت الشاشة أثناء الحفظ، وإغلاق الحوار
    // لا يغلق الشاشة إن كان المستخدم قد أغلقه بنفسه.
    final routeCapture = SaveRouteCapture.of(dialogContext ?? context);
    final saveEventId = RootSaveNotifications.instance.newEventId(
      'booking_payment_daily',
    );
    final booking = widget.booking;
    final paymentsRepo = ref.read(paymentsRepoProvider);
    final roomsRepo = ref.read(roomsRepoProvider);
    final database = ref.read(databaseProvider);
    final syncManager = ref.read(appwriteSyncManagerProvider);
    final whatsappService = ref.read(whatsappServiceProvider);
    final guestPhone = _currentGuestPhone;

    try {
      await paymentsRepo.create(
        bookingLocalId: booking.id,
        serverBookingId: booking.serverBookingId,
        roomNumber: booking.roomNumber,
        amount: amount,
        paymentDate: Time.nowPaymentIso(),
        notes: notes.isEmpty
            ? 'دفع $nights ${nights == 1 ? 'ليلة' : 'ليالي'} إضافية'
            : notes,
        paymentMethod: 'نقدي', // افتراضي، يمكن تحسينه لاحقاً
        revenueType: 'room', // رسوم غرفة للليالي الإضافية
      );

      // ✅ رفع فوري للدفعة اليومية (إلغاء يوم إضافي / دفع ليلة إضافية).
      // قبل الإصلاح: لم يكن هناك push بعد هذه الدالة، فكانت التغييرات
      // تنتظر debounce الافتراضي (15s) أو مغادرة الشاشة.
      unawaited(syncManager.pushLocalChanges());

      routeCapture.popIfCurrent();

      // حساب المتبقي الجديد
      final room = await roomsRepo.watchByNumber(booking.roomNumber).first;
      final double roomRate = room?.price ?? 0;
      final checkin = DateTime.tryParse(booking.checkinDate) ?? DateTime.now();
      final actualCheckout = booking.actualCheckout == null
          ? null
          : DateTime.tryParse(booking.actualCheckout!);
      final storedNights =
          await (database.select(database.bookingNights)
                ..where((n) => n.bookingLocalId.equals(booking.id))
                ..where((n) => n.deletedAt.isNull())
                ..orderBy([(n) => OrderingTerm.asc(n.hotelDayKey)]))
              .get();
      // ✅ حساب موحد للإقامة (منطق refactor/performance-fixes-v2): قبل
      // الإصلاح كان المجموع = عدد الليالي × سعر الغرفة الأساسي فقط، فكان
      // يتجاهل الليالي المخزّنة بأسعارها الفعلية (تفاوض/خصم/تعديلات).
      final stayAdjustments = await BookingPriceAdjustmentService(
        database,
      ).getActiveAdjustments(booking.localUuid);
      final stayCalculation = _calculateStay(
        checkin: checkin,
        actualCheckout: actualCheckout,
        nights: storedNights,
        roomRate: roomRate,
        discount: booking.discount,
        discountType: booking.discountType,
        discountStartDate: _parseDateTime(booking.discountStartDate),
        adjustments: stayAdjustments,
        roomNumber: booking.roomNumber,
      );
      final currentTotal = stayCalculation.totalAmount;
      final allPayments = await paymentsRepo
          .paymentsByBooking(booking.id)
          .first;
      final totalPaid = allPayments
          .where(CountedPaymentPredicate([booking]).call)
          .fold<double>(0, (s, p) => s + p.amount);
      // Keep negative balances: they represent a credit/overpayment owed to the guest.
      final double newRemaining = currentTotal - totalPaid;

      // إرسال رسالة واتساب
      final cleanedPhone = _cleanAndFormatPhone(guestPhone);
      if (cleanedPhone.isNotEmpty) {
        await _sendExtendedStayPaymentConfirmation(
          amount,
          newRemaining,
          cleanedPhone,
          nights,
          whatsappService: whatsappService,
          guestName: booking.guestName,
          roomNumber: booking.roomNumber,
          saveEventId: saveEventId,
        );
      }

      RootSaveNotifications.instance.showMessageOnce(
        eventId: saveEventId,
        message:
            'تم تسجيل دفع $nights ${nights == 1 ? 'ليلة' : 'ليالي'} إضافية - ${_currencyFmt.format(amount)}',
        backgroundColor: Colors.green,
        duration: const Duration(seconds: 3),
      );
    } catch (e) {
      RootSaveNotifications.instance.showMessageOnce(
        eventId: '$saveEventId:error',
        message: 'تعذّر تسجيل الدفعة: $e',
        backgroundColor: Colors.red,
      );
    }
  }

  /// رسالة واتساب للدفع اليومي/الليالي الإضافية
  Future<void> _sendExtendedStayPaymentConfirmation(
    double amountPaidNow,
    double remaining,
    String cleanedPhone,
    int nightsPaid, {
    required WhatsAppService whatsappService,
    required String guestName,
    required String roomNumber,
    required String saveEventId,
  }) async {
    if (cleanedPhone.isEmpty) {
      return;
    }

    String message =
        'عزيزي $guestName، تم استلام دفعة بقيمة: ${_formatAmountForMessage(amountPaidNow)} ريال\n';
    message += 'رقم الغرفة: $roomNumber\n';
    message +=
        'دفع $nightsPaid ${nightsPaid == 1 ? 'ليلة إضافية' : 'ليالي إضافية'}\n';
    message += 'المبلغ المتبقي: ${_formatAmountForMessage(remaining)} ريال\n';
    message += 'شكراً لاختيارك فندق مارينا\n';
    message += 'للاستفسار: 9677734587456';

    try {
      final result = await whatsappService.sendMessage(
        phoneE164: cleanedPhone,
        message: message,
      );
      if (result.quotaMessage != null) {
        RootSaveNotifications.instance.showMessageOnce(
          eventId: '$saveEventId:whatsapp_quota',
          message: result.quotaMessage!,
          backgroundColor: Colors.orange,
        );
      }
    } catch (_) {
      RootSaveNotifications.instance.showMessageOnce(
        eventId: '$saveEventId:whatsapp_failed',
        message: 'تعذّر إرسال رسالة واتساب',
      );
    }
  }

  DateTime _effectiveCheckoutDate({
    required DateTime? actualCheckout,
    required DateTime now,
  }) => Time.effectiveStayEnd(actualCheckout: actualCheckout, now: now);

  Future<_PaymentTotals> _calculateCurrentTotals({
    required RoomsRepository roomsRepo,
    required PaymentsRepository paymentsRepo,
    required db.AppDatabase database,
    required db.Booking booking,
    DateTime? asOf,
  }) async {
    final dbInstance = database;
    final derivedService = BookingDerivedFieldsService(dbInstance);
    final calculationMoment = asOf ?? DateTime.now();

    // الحساب التمهيدي للعرض/التحقق لا يمثل عملية حفظ؛ لا تنشئ Outbox هنا.
    await derivedService.refreshForBookingId(
      booking.id,
      now: calculationMoment,
      enqueueOutbox: false,
    );

    final room = await roomsRepo.watchByNumber(booking.roomNumber).first;
    final double roomRate = room?.price ?? 0;

    final checkin = DateTime.tryParse(booking.checkinDate) ?? calculationMoment;
    final actualCheckout = booking.actualCheckout != null
        ? DateTime.tryParse(booking.actualCheckout!)
        : null;
    final effectiveCheckout = _effectiveCheckoutDate(
      actualCheckout: actualCheckout,
      now: calculationMoment,
    );
    final actualNights = Time.nightsWithCutoff(
      checkin,
      checkout: effectiveCheckout,
    );

    final rawNights =
        await (dbInstance.select(dbInstance.bookingNights)
              ..where((n) => n.bookingLocalId.equals(booking.id))
              ..where((n) => n.deletedAt.isNull()))
            .get();
    final nights =
        BookingNightCoverage.completeForStay(
          nights: rawNights,
          bookingLocalId: booking.id,
          bookingUuid: booking.localUuid,
          checkin: checkin,
          expectedNights: actualNights,
        ) ??
        const <db.BookingNight>[];
    final totalsAdjustments = await BookingPriceAdjustmentService(
      dbInstance,
    ).getActiveAdjustments(booking.localUuid);
    final stayCalc = _calculateStay(
      checkin: checkin,
      actualCheckout: actualCheckout,
      nights: nights,
      roomRate: roomRate,
      discount: booking.discount,
      discountType: booking.discountType,
      discountStartDate: _parseDateTime(booking.discountStartDate),
      adjustments: totalsAdjustments,
      roomNumber: booking.roomNumber,
      asOf: calculationMoment,
    );
    final double totalAmount = stayCalc.totalAmount;
    final payments = await paymentsRepo.paymentsByBooking(booking.id).first;
    // مسند محسوب موحّد بسياق الحجز: ملغاة بأي علامة ورد
    // مغادرة حجز عاد نشطاً خارج المدفوع.
    final paidAmount = payments
        .where(CountedPaymentPredicate([booking]).call)
        .fold<double>(0, (s, p) => s + p.amount);
    // الرصيد السالب يعني رصيداً دائناً للنزيل — لا يُقصّ إلى صفر هنا
    // (قرار الفائض في _processPayment يعتمد هذه القيمة كما هي).
    final remainingAmount = totalAmount - paidAmount;

    return _PaymentTotals(totalAmount, remainingAmount);
  }

  Future<void> _processPayment(
    PaymentMethod method,
    String amountText,
    String notes,
    String reference,
    String cardDigits,
    String bank, {
    bool isPendingBalance = false,
    BuildContext? dialogContext,
  }) async {
    if (!_tryBeginSaveOperation()) {
      return;
    }
    try {
      await _processPaymentInner(
        method,
        amountText,
        notes,
        reference,
        cardDigits,
        bank,
        isPendingBalance: isPendingBalance,
        dialogContext: dialogContext,
      );
    } finally {
      _endSaveOperation();
    }
  }

  Future<void> _processPaymentInner(
    PaymentMethod method,
    String amountText,
    String notes,
    String reference,
    String cardDigits,
    String bank, {
    bool isPendingBalance = false,
    BuildContext? dialogContext,
  }) async {
    if (_isSavingPayment) {
      return;
    }

    // التقاط مسار الحوار والهوية والخدمات والقيم قبل أي await؛
    // النتيجة تصل جذرياً مرة واحدة حتى لو فُكّت الشاشة أثناء الحفظ،
    // وإغلاق الحوار لا يغلق الشاشة إن أُغلق الحوار يدوياً قبله.
    final routeCapture = SaveRouteCapture.of(dialogContext ?? context);
    final saveEventId = RootSaveNotifications.instance.newEventId(
      'booking_payment_save',
    );
    final booking = widget.booking;
    final paymentsRepo = ref.read(paymentsRepoProvider);
    final bookingsRepo = ref.read(bookingsRepoProvider);
    final roomsRepo = ref.read(roomsRepoProvider);
    final database = ref.read(databaseProvider);
    final syncManager = ref.read(appwriteSyncManagerProvider);
    final whatsappService = ref.read(whatsappServiceProvider);
    final phoneText = _phoneController.text;

    final parsedAmount = CurrencyFormatter.parseAmount(amountText);
    if (parsedAmount == null || parsedAmount <= 0) {
      RootSaveNotifications.instance.showMessageOnce(
        eventId: '$saveEventId:invalid_amount',
        message: 'يرجى إدخال مبلغ صحيح',
      );
      return;
    }
    if (parsedAmount % 1 != 0) {
      RootSaveNotifications.instance.showMessageOnce(
        eventId: '$saveEventId:fractional_amount',
        message: 'المبلغ يجب أن يكون بدون كسور',
      );
      return;
    }
    final double amount = parsedAmount;

    _isSavingPayment = true;

    try {
      final paymentMoment = HotelTimeEngine.calculationMoment();
      final totals = await _calculateCurrentTotals(
        asOf: paymentMoment,
        roomsRepo: roomsRepo,
        paymentsRepo: paymentsRepo,
        database: database,
        booking: booking,
      );

      // ════════════════════════════════════════════════════════════════
      // معالجة الفائض (قراءة + حوار تأكيد) — قبل الـ transaction
      // ════════════════════════════════════════════════════════════════
      bool needsExtension = false;
      DateTime? newCheckout;
      int? newExpectedNights;
      int? extraNights;
      bool needsNegotiatedRate = false;
      _NegotiatedRatePreview? negotiatedPreview;
      bool keepAsCredit = false;

      // رصيد دائن قائم أصلاً: لا حوار فائض — يتراكم الدائن بصمت.
      // والحوار نفسه يعرض إبقاء الفائض رصيداً تراكمياً بلا فرض
      // تمديد/تفاوض (قرار المالك).
      if (!isPendingBalance &&
          totals.remaining > 0 &&
          amount > totals.remaining) {
        // المبلغ يتجاوز المتبقي — المستخدم المخوّل يختار المعالجة:
        // تفاوض على سعر الغرفة (زيادة على سعر الليلة) أو تمديد الإقامة
        final surplus = amount - totals.remaining;

        final action = await _chooseSurplusAction(
          surplus: surplus,
          remaining: totals.remaining,
        );
        if (action == null) {
          return; // إلغاء — لا يُكتب شيء
        }

        if (action == _SurplusAction.credit) {
          keepAsCredit = true;
        }

        if (action == _SurplusAction.negotiateRate) {
          // ══════════════════════════════════════════════════════════
          // المسار الجديد: التفاوض على سعر الغرفة — زيادة يدوية على
          // سعر الليلة لكامل ليالي الحجز (بلا أي تغيير في المدة).
          // ══════════════════════════════════════════════════════════
          final preview = await _promptNegotiatedRateIncrease(
            surplus: surplus,
            totals: totals,
            amount: amount,
            asOf: paymentMoment,
          );
          if (preview == null) {
            return; // ألغى أو رُفض المدخل — لا يُكتب شيء
          }
          negotiatedPreview = preview;
          needsNegotiatedRate = true;
        }

        if (action == _SurplusAction.extend) {
          // التمديد بالسعر الحدي المستقبلي (فرق مستحق المحرك قبل/بعد
          // الليالي المضافة) لا بمتوسط الماضي: الخصم الكلي مجمّد فلا
          // يخفّض سعر التمديد، وتعديلات المستقبل تسري من أيامها.
          final dbInstance = database;
          final currentCheckout =
              DateTime.tryParse(booking.checkoutDate ?? '') ??
              paymentMoment.add(const Duration(days: 1));
          try {
            extraNights = await EnhancedBookingCalculationService(dbInstance)
                .calculateSurplusExtensionNights(
                  booking,
                  currentCheckout: currentCheckout,
                  surplus: CurrencyFormatter.truncateToInt(surplus),
                );
          } catch (_) {
            RootSaveNotifications.instance.showMessageOnce(
              eventId: '$saveEventId:extension_unpriced',
              message: 'لا يمكن حساب الليالي الإضافية — السعر الحدي غير محدد',
              backgroundColor: Colors.red,
            );
            return;
          }
          if (extraNights <= 0) {
            return;
          }

          // تأكيد التمديد من المستخدم
          final confirmed = await showDialog<bool>(
            context: context,
            builder: (ctx) => AlertDialog(
              title: const Row(
                children: [
                  Icon(Icons.update, color: Colors.indigo),
                  SizedBox(width: 8),
                  Text('تسجيل دفعة مع تمديد'),
                ],
              ),
              content: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    'المبلغ يتجاوز المتبقي. سيتم تمديد الحجز تلقائياً:',
                  ),
                  const SizedBox(height: 12),
                  Text(
                    'المبلغ المتبقي الحالي: ${_currencyFmt.format(totals.remaining)}',
                  ),
                  Text('المبلغ الفائض: ${_currencyFmt.format(surplus)}'),
                  Text(
                    'سيتم إضافة: $extraNights ${extraNights == 1 ? 'ليلة' : 'ليالي'} قادمة',
                    style: const TextStyle(
                      fontWeight: FontWeight.bold,
                      color: Colors.indigo,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    booking.checkoutDate?.trim().isNotEmpty == true
                        ? 'سيتم تحديث تاريخ المغادرة وإضافة الليالي الجديدة'
                        : 'سيتم إضافة الليالي الجديدة دون تحديد مغادرة مخططة',
                    style: const TextStyle(color: Colors.grey, fontSize: 12),
                  ),
                ],
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(ctx, false),
                  child: const Text('إلغاء'),
                ),
                ElevatedButton(
                  onPressed: () => Navigator.pop(ctx, true),
                  style: ElevatedButton.styleFrom(
                    backgroundColor: Colors.indigo,
                  ),
                  child: const Text('تأكيد التمديد والدفع'),
                ),
              ],
            ),
          );

          if (confirmed != true) {
            return;
          }

          // حساب بيانات التمديد
          newCheckout = currentCheckout.add(
            Duration(days: extraNights),
          );
          newExpectedNights = booking.expectedNights + extraNights;
          needsExtension = true;
        }
      }

      // ═══════════════════════════════════════════════════════
      // Transaction واحد يحمي من كارثة مالية:
      // تمديد الحجز + تحديث الهاتف + إنشاء الدفعة
      // لو التطبيق انهار في المنتصف → كل العمليات تتراجع معاً
      // ═══════════════════════════════════════════════════════
      final cleanedPhone = _cleanAndFormatPhone(phoneText);
      var duplicateNegotiation = false;
      await database.transaction(() async {
        // 1) اعتماد السعر المتفاوض عليه (إن اختير) — قبل تسجيل الدفعة حتى
        //    تُحسب الإجماليات على السعر الجديد. التعديل مالي فقط: لا يمسّ
        //    تاريخ المغادرة ولا عدد الليالي ولا ينشئ دفعة وهمية.
        if (needsNegotiatedRate) {
          final created = await GuestPriceAdjustmentService(database).negotiate(
            bookingId: booking.id,
            increasePerNight: negotiatedPreview!.increase,
            fromDay: GuestSettlementEngine.parseDay(
              negotiatedPreview.effectiveHotelDay,
            )!,
            appliedBy: PaymentSessionContext.userName ?? 'admin',
            reason: negotiatedPreview.reason,
            expectedHotelDayKey: negotiatedPreview.previewHotelDayKey,
            overlapAcknowledged: negotiatedPreview.overlapAcknowledged,
            legacyAcknowledged: negotiatedPreview.legacyAcknowledged,
          );
          if (!created) {
            duplicateNegotiation = true;
            return;
          }
        }

        // 2) تمديد الحجز (إذا لزم)
        if (needsExtension) {
          await bookingsRepo.update(
            booking.id,
            // لا ننشئ checkout_date تلقائياً للحجز الذي تُرك بلا تاريخ
            // مخطط. يبقى تاريخ المغادرة التلقائية المحسوب من المدفوعات
            // منفصلاً عن الحقل اليدوي في الحجز.
            checkoutDate: booking.checkoutDate?.trim().isNotEmpty == true
                ? _formatDateTime(newCheckout ?? DateTime.now())
                : null,
            expectedNights: newExpectedNights,
            notes: booking.notes != null
                ? '${booking.notes}\nتمديد تلقائي: $extraNights ${extraNights == 1 ? 'ليلة' : 'ليالي'}'
                : 'تمديد تلقائي: $extraNights ${extraNights == 1 ? 'ليلة' : 'ليالي'}',
          );
          // إعادة حساب المبالغ بعد التمديد (قراءة داخل الـ tx)
          await _calculateCurrentTotals(
            roomsRepo: roomsRepo,
            paymentsRepo: paymentsRepo,
            database: database,
            booking: booking,
          );
        }

        // 3) تحديث رقم الهاتف الضيف
        await bookingsRepo.update(booking.id, guestPhone: cleanedPhone);
        if (mounted) {
          setState(() {
            _currentGuestPhone = cleanedPhone;
            if (_phoneController.text != cleanedPhone) {
              _phoneController.value = TextEditingValue(
                text: cleanedPhone,
                selection: TextSelection.collapsed(offset: cleanedPhone.length),
              );
            }
          });
        } else {
          _currentGuestPhone = cleanedPhone;
        }

        // 4) إنشاء الدفعة
        await paymentsRepo.create(
          bookingLocalId: booking.id,
          serverBookingId: booking.serverBookingId,
          roomNumber: booking.roomNumber,
          amount: amount,
          paymentDate: Time.nowPaymentIso(),
          notes: keepAsCredit || totals.remaining - amount < 0
              ? (notes.isEmpty
                    ? 'فائض أُبقي رصيدًا تراكميًا دائنًا للنزيل'
                    : '$notes — فائض أُبقي رصيدًا تراكميًا دائنًا للنزيل')
              : (notes.isEmpty ? null : notes),
          paymentMethod: _mapUiMethodToDb(method),
          revenueType: 'room',
        );
      });
      // ═══════════════════════════════════════════════════════
      // نهاية الـ Transaction — كل العمليات ناجحة أو لا شيء
      // ═══════════════════════════════════════════════════════
      if (duplicateNegotiation) {
        RootSaveNotifications.instance.showMessageOnce(
          eventId: '$saveEventId:duplicate_negotiation',
          message:
              'هذا التفاوض سُجل مسبقًا؛ لم تُسجل دفعة مكررة. حدّث المبلغ وحاول مجددًا.',
          backgroundColor: Colors.orange,
        );
        return;
      }

      unawaited(syncManager.pushLocalChanges());

      double newRemaining = totals.remaining - amount;
      if (needsNegotiatedRate && negotiatedPreview != null) {
        // الإجمالي ارتفع بمقدار الزيادة × الليالي — المتبقي بعد الدفعة
        // وفق السعر المتفاوض عليه المعتمد.
        newRemaining = negotiatedPreview.remainingAfter;
      }
      // لا قصّ إلى صفر: السالب رصيد دائن يظهر كما هو.

      if (cleanedPhone.isNotEmpty) {
        // إرسال رسالة الواتساب قبل إغلاق الشاشة لضمان وجود السياق (Context)
        // واستخدام رقم الهاتف الذي تم تنظيفه وتحديثه
        await _sendPaymentConfirmation(
          amount,
          newRemaining,
          cleanedPhone,
          whatsappService: whatsappService,
          guestName: booking.guestName,
          roomNumber: booking.roomNumber,
          saveEventId: saveEventId,
        );
      }

      routeCapture.popIfCurrent();

      if (mounted) {
        setState(() {
          _remainingAmount = newRemaining;
        });
      } else {
        _remainingAmount = newRemaining;
      }

      final receipt = Payment(
        id: DateTime.now().millisecondsSinceEpoch.toString(),
        bookingId: booking.localUuid,
        amount: amount,
        method: method,
        status: PaymentStatus.completed,
        paymentDate: DateTime.now(),
        notes: notes.isNotEmpty ? notes : null,
        referenceNumber: reference.isNotEmpty ? reference : null,
        cardLastFourDigits: cardDigits.isNotEmpty ? cardDigits : null,
        bankName: bank.isNotEmpty ? bank : null,
        receivedBy: 'admin',
        createdAt: DateTime.now(),
        updatedAt: DateTime.now(),
      );

      // حوار الإيصال يحتاج الشاشة حية؛ إشارة النجاح الجذرية لا تحتاجها.
      if (mounted) {
        _showReceiptDialog(receipt);
      }

      RootSaveNotifications.instance.showMessageOnce(
        eventId: saveEventId,
        message: 'تم تسجيل دفعة بقيمة ${_currencyFmt.format(amount)}',
        duration: const Duration(seconds: 3),
      );
    } catch (e) {
      RootSaveNotifications.instance.showMessageOnce(
        eventId: '$saveEventId:error',
        message: 'تعذّر تسجيل الدفعة: $e',
        backgroundColor: Colors.red,
      );
    } finally {
      // بعد فك الشاشة يكون الـ ValueNotifier قد تخلّص منه؛ لمسه يرمي.
      if (mounted) {
        _isSavingPayment = false;
      }
    }
  }

  // ════════════════════════════════════════════════════════════════
  // ✅ التفاوض على سعر الغرفة — معالجة فائض الدفعة (قاعدة 2026-11-01)
  // ════════════════════════════════════════════════════════════════

  /// حوار اختيار معالجة الفائض: التفاوض على سعر الغرفة (المسار الجديد)
  /// أو تمديد الإقامة (المسار القائم) أو الإلغاء. لا يُعتمد أي مسار
  /// تلقائياً دون قرار صريح من المستخدم المخوّل.
  Future<_SurplusAction?> _chooseSurplusAction({
    required double surplus,
    required double remaining,
  }) {
    return showDialog<_SurplusAction>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Row(
          children: [
            Icon(Icons.help_outline, color: Colors.indigo),
            SizedBox(width: 8),
            Text('المبلغ يتجاوز المتبقي'),
          ],
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('المبلغ المتبقي الحالي: ${_currencyFmt.format(remaining)}'),
            const SizedBox(height: 4),
            Text('المبلغ الفائض: ${_currencyFmt.format(surplus)}'),
            const SizedBox(height: 12),
            const Text(
              'كيف تريد معالجة المبلغ الفائض؟',
              style: TextStyle(fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 4),
            const Text(
              'إبقاؤه رصيدًا تراكميًا: يُسجَّل الفائض رصيدًا دائنًا '
              'للنزيل يخصم من ليالٍ قادمة أو يُردّ نقداً عند المغادرة، '
              'دون تمديد أو تفاوض.',
              style: TextStyle(fontSize: 12),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('إلغاء'),
          ),
          OutlinedButton.icon(
            onPressed: () => Navigator.pop(ctx, _SurplusAction.credit),
            icon: const Icon(Icons.savings),
            label: const Text('إبقاؤه رصيدًا تراكميًا'),
          ),
          OutlinedButton.icon(
            onPressed: () => Navigator.pop(ctx, _SurplusAction.extend),
            icon: const Icon(Icons.update),
            label: const Text('تمديد الإقامة'),
          ),
          ElevatedButton.icon(
            onPressed: () => Navigator.pop(ctx, _SurplusAction.negotiateRate),
            style: ElevatedButton.styleFrom(
              backgroundColor: Colors.indigo,
              foregroundColor: Colors.white,
            ),
            icon: const Icon(Icons.price_change),
            label: const Text('التفاوض على سعر الغرفة'),
          ),
        ],
      ),
    );
  }

  /// حوار التفاوض: إدخال قيمة الزيادة المتفق عليها لكل ليلة يدوياً،
  /// مع التحقق من سقف 5,000 ريال/ليلة، ومعاينة السعر الأصلي والسعر
  /// الجديد وعدد الليالي وإجمالي الإقامة بعد التعديل والمتبقي بعد
  /// الدفعة — كله قبل التأكيد. يعيد null عند الإلغاء أو الرفض.
  Future<_NegotiatedRatePreview?> _promptNegotiatedRateIncrease({
    required double surplus,
    required _PaymentTotals totals,
    required double amount,
    required DateTime asOf,
  }) async {
    // ✅ حرس الصلاحية/الحالة: التفاوض للحجوزات النشطة غير المسجَّل
    // مغادرتها فقط — بعد المغادرة يبقى مسار شاشة إدارة الضيوف كما هو.
    final bookingsRepo = ref.read(bookingsRepoProvider);
    final current = await bookingsRepo.watchOne(widget.booking.id).first;
    if (current == null) {
      throw StateError('الحجز غير موجود — ربما حُذف');
    }
    if (_isAlreadyCheckedOut(current) ||
        !StatusUtils.isBookingActive(current)) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
              'لا يمكن التفاوض على سعر الغرفة — الحجز غير نشط أو مسجّل مغادرته',
            ),
            backgroundColor: Colors.orange,
          ),
        );
      }
      return null;
    }

    // قيم المعاينة — من نفس مصادر الشاشة (الغرفة + الليالي + الحساب الموحد)
    final roomsRepo = ref.read(roomsRepoProvider);
    final dbInstance = ref.read(databaseProvider);
    final room = await roomsRepo.watchByNumber(widget.booking.roomNumber).first;
    final double baseRoomRate = room?.price ?? 0;

    final checkin = DateTime.tryParse(widget.booking.checkinDate) ?? asOf;
    final actualCheckout = widget.booking.actualCheckout != null
        ? DateTime.tryParse(widget.booking.actualCheckout!)
        : null;

    final nights =
        await (dbInstance.select(dbInstance.bookingNights)
              ..where((n) => n.bookingLocalId.equals(widget.booking.id))
              ..where((n) => n.deletedAt.isNull()))
            .get();

    final promptAdjustments = await BookingPriceAdjustmentService(
      dbInstance,
    ).getActiveAdjustments(widget.booking.localUuid);
    final stayCalc = _calculateStay(
      checkin: checkin,
      actualCheckout: actualCheckout,
      nights: nights,
      roomRate: baseRoomRate,
      discount: widget.booking.discount,
      discountType: widget.booking.discountType,
      discountStartDate: _parseDateTime(widget.booking.discountStartDate),
      adjustments: promptAdjustments,
      roomNumber: widget.booking.roomNumber,
      asOf: asOf,
    );

    final int nightsCount = stayCalc.nightsCount;
    if (nightsCount <= 0 || baseRoomRate <= 0) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('لا يمكن التفاوض — سعر الليلة أو الليالي غير محسوبة'),
            backgroundColor: Colors.orange,
          ),
        );
      }
      return null;
    }

    final activeAdjustments = await BookingPriceAdjustmentService(
      dbInstance,
    ).getActiveAdjustments(widget.booking.localUuid);
    // التفاوض يسري من اليوم الفندقي الحالي افتراضياً لا من
    // الدخول؛ السقوف والليالي المتأثرة تُحسب من يوم السريان.
    var todayHotelDay = HotelTimeEngine.getHotelDayKey();
    // الساري فعلاً في يوم السريان بحصة المحرك: بداية مستقبلية
    // لا تُحسب، نمط فارغ لكل ليلة، ريال كامل بالقطع لا
    // التقريب، والمتداخل المكبوت/الإرثي لا يضخّم السقف —
    // نفس حساب خدمة التنفيذ عند فحص حد التفاوض.
    int existingFor(String day, AdjustmentType type) {
      final parsedDay = GuestSettlementEngine.parseDay(day);
      if (parsedDay == null) return 0;
      return activeAdjustments
          .where(
            (adjustment) =>
                adjustment.adjustmentType == type.value &&
                ((adjustment.adjustmentMode?.trim().isNotEmpty ?? false)
                        ? adjustment.adjustmentMode!.trim()
                        : AdjustmentMode.perNight.value) ==
                    AdjustmentMode.perNight.value &&
                GuestSettlementEngine.coversDay(adjustment, parsedDay),
          )
          .fold<int>(
            0,
            (sum, adjustment) =>
                sum +
                GuestSettlementEngine.effectiveShareForDay(
                  adjustment,
                  parsedDay,
                  activeAdjustments,
                ).abs(),
          );
    }

    int affectedFrom(String day) =>
        nights.where((night) => night.hotelDayKey.compareTo(day) >= 0).length;
    const maxIncrease =
        GuestPriceAdjustmentService.maxNegotiatedPerNightIncrease;
    if (maxIncrease - existingFor(todayHotelDay, AdjustmentType.surcharge) <=
        0) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
              'وصل سعر الليلة إلى سقف الزيادة التفاوضية 5,000 ريال',
            ),
            backgroundColor: Colors.orange,
          ),
        );
      }
      return null;
    }
    final controller = TextEditingController();
    final reasonController = TextEditingController();
    try {
      return await showDialog<_NegotiatedRatePreview>(
        context: context,
        barrierDismissible: false,
        builder: (ctx) {
          int? parsed;
          String? errorText;
          var effectiveDay = todayHotelDay;
          var overlapAck = false;
          var legacyAck = false;
          var previewHotelDayKey = todayHotelDay;
          var effectiveTouched = false;
          var crossedDay = false;
          var retroAck = false;

          int availableFor(String day) =>
              (maxIncrease - existingFor(day, AdjustmentType.surcharge)).clamp(
                0,
                maxIncrease,
              );

          void validate() {
            final text = controller.text.trim();
            parsed = text.isEmpty ? null : int.tryParse(text);
            errorText = null;
            final value = parsed;
            if (value != null) {
              if (value < 1) {
                errorText = 'أدخل زيادة أكبر من صفر';
              } else if (value > availableFor(effectiveDay)) {
                errorText =
                    'المتاح حتى سقف التفاوض '
                    '${_currencyFmt.format(availableFor(effectiveDay))} ريال لليلة';
              } else if (affectedFrom(effectiveDay) == 0) {
                errorText = 'لا ليالٍ متأثرة من يوم السريان المختار';
              }
            }
          }

          validate();

          return StreamBuilder<String>(
            stream: HotelDayTicker.instance.dayChanges,
            builder: (ctx, daySnap) {
              final stale =
                  previewHotelDayKey != HotelDayTicker.instance.currentDayKey;
              if (stale) crossedDay = true;
              final needsRetroAck =
                  crossedDay && effectiveDay.compareTo(todayHotelDay) < 0;
              return StatefulBuilder(
                builder: (ctx, setDialogState) {
                  final increase = parsed;
                  final inputValid = increase != null && errorText == null;
                  final affected = affectedFrom(effectiveDay);
                  final existingNet =
                      existingFor(effectiveDay, AdjustmentType.surcharge) -
                      existingFor(effectiveDay, AdjustmentType.discount);
                  final currentRate = baseRoomRate + existingNet;
                  final newNightlyRate = inputValid
                      ? currentRate + increase
                      : currentRate;
                  final newStayTotal = inputValid
                      ? totals.total + increase * affected
                      : totals.total;
                  final rawRemainingAfter = inputValid
                      ? totals.remaining + increase * affected - amount
                      : totals.remaining - amount;
                  final hasOverlap =
                      existingFor(effectiveDay, AdjustmentType.surcharge) > 0;
                  final hasLegacy = widget.booking.discount > 0;
                  final canConfirm =
                      !stale &&
                      (!needsRetroAck || retroAck) &&
                      inputValid &&
                      rawRemainingAfter >= 0 &&
                      reasonController.text.trim().isNotEmpty &&
                      (!hasOverlap || overlapAck) &&
                      (!hasLegacy || legacyAck);
                  final remainingAfter = rawRemainingAfter < 0
                      ? 0.0
                      : rawRemainingAfter;

                  return AlertDialog(
                    title: const Row(
                      children: [
                        Icon(Icons.price_change, color: Colors.indigo),
                        SizedBox(width: 8),
                        Text('التفاوض على سعر الغرفة'),
                      ],
                    ),
                    content: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        HotelDayCrossingBanner(
                          previewHotelDayKey: previewHotelDayKey,
                          onRepreview: () => setDialogState(() {
                            previewHotelDayKey =
                                HotelDayTicker.instance.currentDayKey;
                            todayHotelDay = previewHotelDayKey;
                            if (!effectiveTouched) {
                              effectiveDay = todayHotelDay;
                            }
                            retroAck = false;
                            validate();
                          }),
                        ),
                        if (needsRetroAck)
                          CheckboxListTile(
                            value: retroAck,
                            onChanged: (v) =>
                                setDialogState(() => retroAck = v ?? false),
                            title: const Text(
                              'أقرّ أن يوم السريان صار رجعياً بعد عبور '
                              'اليوم الفندقي (للمدير فقط)',
                            ),
                            dense: true,
                            contentPadding: EdgeInsets.zero,
                          ),
                        const Text('أدخل قيمة الزيادة المتفق عليها لكل ليلة:'),
                        const SizedBox(height: 8),
                        TextField(
                          controller: controller,
                          autofocus: true,
                          keyboardType: TextInputType.number,
                          inputFormatters: [
                            const EnglishDigitsInputFormatter(),
                            FilteringTextInputFormatter.digitsOnly,
                          ],
                          decoration: InputDecoration(
                            labelText: 'الزيادة لكل ليلة (ريال)',
                            errorText: errorText,
                            border: const OutlineInputBorder(),
                          ),
                          onChanged: (_) => setDialogState(validate),
                        ),
                        const SizedBox(height: 8),
                        TextField(
                          controller: reasonController,
                          decoration: const InputDecoration(
                            labelText: 'سبب التفاوض (إلزامي)',
                            border: OutlineInputBorder(),
                          ),
                          onChanged: (_) => setDialogState(() {}),
                        ),
                        if (hasOverlap)
                          CheckboxListTile(
                            value: overlapAck,
                            onChanged: (v) =>
                                setDialogState(() => overlapAck = v ?? false),
                            title: const Text(
                              'أقرّ بجمع هذه الزيادة مع الزيادة السارية '
                              'في أيام التداخل',
                            ),
                            dense: true,
                            contentPadding: EdgeInsets.zero,
                          ),
                        if (hasLegacy)
                          CheckboxListTile(
                            value: legacyAck,
                            onChanged: (v) =>
                                setDialogState(() => legacyAck = v ?? false),
                            title: const Text(
                              'أقرّ بوجود خصم إرثي قائم محسوب مرة واحدة',
                            ),
                            dense: true,
                            contentPadding: EdgeInsets.zero,
                          ),
                        const SizedBox(height: 8),
                        Row(
                          children: [
                            const Expanded(
                              child: Text('اعتباراً من أي يوم فندقي؟'),
                            ),
                            TextButton.icon(
                              onPressed: () async {
                                final initial = GuestSettlementEngine.parseDay(
                                  effectiveDay,
                                )!;
                                final picked = await showDatePicker(
                                  context: ctx,
                                  initialDate: DateTime(
                                    initial.year,
                                    initial.month,
                                    initial.day,
                                  ),
                                  firstDate: DateTime(2020),
                                  lastDate: DateTime(2100),
                                );
                                if (picked == null) return;
                                setDialogState(() {
                                  effectiveTouched = true;
                                  effectiveDay =
                                      GuestSettlementEngine.formatDay(
                                        DateTime.utc(
                                          picked.year,
                                          picked.month,
                                          picked.day,
                                        ),
                                      );
                                  validate();
                                });
                              },
                              icon: const Icon(Icons.calendar_today, size: 16),
                              label: Text(effectiveDay),
                            ),
                          ],
                        ),
                        const Text(
                          'اليوم الفندقي يبدأ 14:01 بتوقيت عدن؛ '
                          'الافتراضي اليوم الحالي لا يوم الدخول.',
                          style: TextStyle(color: Colors.grey, fontSize: 12),
                        ),
                        if (effectiveDay.compareTo(todayHotelDay) < 0)
                          const Text(
                            'تحذير: يوم السريان رجعي — سيُعاد حساب '
                            'ليالٍ ماضية وتُرفع معدلة.',
                            style: TextStyle(
                              color: Colors.orange,
                              fontWeight: FontWeight.bold,
                              fontSize: 12,
                            ),
                          ),
                        if (inputValid) ...[
                          const SizedBox(height: 12),
                          Text(
                            'سعر الليلة الأصلي: ${_currencyFmt.format(baseRoomRate)}',
                          ),
                          if (existingNet != 0)
                            Text(
                              'صافي التعديلات النشطة: '
                              '${_currencyFmt.format(existingNet)}',
                            ),
                          Text('الزيادة: ${_currencyFmt.format(increase)}'),
                          Text(
                            'السعر الجديد لليلة: ${_currencyFmt.format(newNightlyRate)}',
                            style: const TextStyle(
                              fontWeight: FontWeight.bold,
                              color: Colors.indigo,
                            ),
                          ),
                          Text('الليالي المتأثرة من يوم السريان: $affected'),
                          Text(
                            'إجمالي الإقامة بعد التعديل: '
                            '${_currencyFmt.format(newStayTotal)}',
                            style: const TextStyle(fontWeight: FontWeight.bold),
                          ),
                          Text(
                            'المتبقي بعد هذه الدفعة: '
                            '${_currencyFmt.format(remainingAfter)}',
                          ),
                          if (rawRemainingAfter < 0)
                            Text(
                              'فائض غير مغطى بعد: '
                              '${_currencyFmt.format(-rawRemainingAfter)}. '
                              'خفّض مبلغ الدفعة أو اختر تمديد الإقامة.',
                              style: const TextStyle(
                                color: Colors.red,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                          const SizedBox(height: 8),
                          const Text(
                            'التعديل مالي فقط — لا يتغير تاريخ المغادرة '
                            'ولا عدد الليالي',
                            style: TextStyle(color: Colors.grey, fontSize: 12),
                          ),
                        ],
                      ],
                    ),
                    actions: [
                      TextButton(
                        onPressed: () => Navigator.pop(ctx),
                        child: const Text('إلغاء'),
                      ),
                      ElevatedButton.icon(
                        onPressed: canConfirm
                            ? () => Navigator.pop(
                                ctx,
                                _NegotiatedRatePreview(
                                  increase: increase,
                                  nights: affected,
                                  remainingAfter: remainingAfter,
                                  effectiveHotelDay: effectiveDay,
                                  reason: reasonController.text.trim(),
                                  previewHotelDayKey: previewHotelDayKey,
                                  overlapAcknowledged: overlapAck,
                                  legacyAcknowledged: legacyAck,
                                ),
                              )
                            : null,
                        style: ElevatedButton.styleFrom(
                          backgroundColor: Colors.indigo,
                          foregroundColor: Colors.white,
                        ),
                        icon: const Icon(Icons.check),
                        label: const Text('اعتماد السعر الجديد والدفع'),
                      ),
                    ],
                  );
                },
              );
            },
          );
        },
      );
    } finally {
      controller.dispose();
      reasonController.dispose();
    }
  }

  Future<void> _showRoomRateNegotiationDialog({
    required db.Booking booking,
    required double baseRoomRate,
  }) async {
    if (!_tryBeginSaveOperation()) {
      return;
    }
    try {
      await _showRoomRateNegotiationDialogInner(
        booking: booking,
        baseRoomRate: baseRoomRate,
      );
    } finally {
      _endSaveOperation();
    }
  }

  Future<void> _showRoomRateNegotiationDialogInner({
    required db.Booking booking,
    required double baseRoomRate,
  }) async {
    // التقاط الهوية والخدمات قبل أي await؛ النتيجة تصل جذرياً مرة
    // واحدة حتى لو فُكّت الشاشة أثناء الحوار أو الحفظ.
    final saveEventId = RootSaveNotifications.instance.newEventId(
      'booking_payment_rate_negotiation',
    );
    final bookingsRepo = ref.read(bookingsRepoProvider);
    final roomsRepo = ref.read(roomsRepoProvider);
    final paymentsRepo = ref.read(paymentsRepoProvider);
    final database = ref.read(databaseProvider);
    final syncManager = ref.read(appwriteSyncManagerProvider);
    final current = await bookingsRepo.watchOne(booking.id).first;
    if (current == null ||
        current.actualCheckout?.trim().isNotEmpty == true ||
        !StatusUtils.isBookingActive(current)) {
      RootSaveNotifications.instance.showMessageOnce(
        eventId: '$saveEventId:inactive_booking',
        message: 'لا يمكن تعديل سعر حجز غير نشط أو مسجل المغادرة',
        backgroundColor: Colors.orange,
      );
      return;
    }

    final now = HotelTimeEngine.calculationMoment();
    final totals = await _calculateCurrentTotals(
      asOf: now,
      roomsRepo: roomsRepo,
      paymentsRepo: paymentsRepo,
      database: database,
      booking: current,
    );
    final service = BookingPriceAdjustmentService(database);
    final activeAdjustments = await service.getActiveAdjustments(
      current.localUuid,
    );
    // التفاوض من اليوم الفندقي الحالي افتراضياً؛ السقوف
    // والليالي المتأثرة من يوم السريان المختار.
    var todayHotelDay = HotelTimeEngine.getHotelDayKey();
    // الساري فعلاً في يوم السريان بحصة المحرك: بداية مستقبلية
    // لا تُحسب، نمط فارغ لكل ليلة، ريال كامل بالقطع لا
    // التقريب، والمتداخل المكبوت/الإرثي لا يضخّم السقف —
    // نفس حساب خدمة التنفيذ عند فحص حد التفاوض.
    int existingFor(String day, AdjustmentType type) {
      final parsedDay = GuestSettlementEngine.parseDay(day);
      if (parsedDay == null) return 0;
      return activeAdjustments
          .where(
            (adjustment) =>
                adjustment.adjustmentType == type.value &&
                ((adjustment.adjustmentMode?.trim().isNotEmpty ?? false)
                        ? adjustment.adjustmentMode!.trim()
                        : AdjustmentMode.perNight.value) ==
                    AdjustmentMode.perNight.value &&
                GuestSettlementEngine.coversDay(adjustment, parsedDay),
          )
          .fold<int>(
            0,
            (sum, adjustment) =>
                sum +
                GuestSettlementEngine.effectiveShareForDay(
                  adjustment,
                  parsedDay,
                  activeAdjustments,
                ).abs(),
          );
    }

    final nights =
        await (database.select(database.bookingNights)
              ..where((night) => night.bookingLocalId.equals(current.id))
              ..where((night) => night.deletedAt.isNull()))
            .get();
    if (nights.isEmpty) {
      RootSaveNotifications.instance.showMessageOnce(
        eventId: '$saveEventId:no_nights',
        message: 'لا توجد ليالٍ محسوبة لتعديل سعرها',
      );
      return;
    }

    final payments = await paymentsRepo.paymentsByBooking(current.id).first;
    // الدفعات الفعلية فقط (غير الملغاة وغير المعلّقة) — منطق
    // refactor/performance-fixes-v2، حتى لا يبدو الحجز مدفوعاً أكثر من
    // الواقع فتُرفض تعديلات السعر الخافضة بلا سبب أو تُحسب بقايا خاطئة.
    final paidAmount = payments
        .where(CountedPaymentPredicate([current]).call)
        .fold<double>(0, (sum, payment) => sum + payment.amount);
    final currentAverageRate = totals.total / nights.length;
    final controller = TextEditingController();
    final reasonController = TextEditingController();
    _NegotiatedRateInput? input;
    try {
      input = await showDialog<_NegotiatedRateInput>(
        context: context,
        barrierDismissible: false,
        builder: (dialogContext) {
          var selectedType = AdjustmentType.surcharge;
          var effectiveDay = todayHotelDay;
          int? parsedAmount;
          String? errorText;
          var overlapAck = false;
          var legacyAck = false;
          var previewHotelDayKey = todayHotelDay;
          var effectiveTouched = false;
          var crossedDay = false;
          var retroAck = false;

          int affectedFrom(String day) => nights
              .where((night) => night.hotelDayKey.compareTo(day) >= 0)
              .length;

          void validate() {
            final text = controller.text.trim();
            parsedAmount = text.isEmpty ? null : int.tryParse(text);
            errorText = null;
            final value = parsedAmount;
            if (value == null) return;

            final isIncrease = selectedType == AdjustmentType.surcharge;
            final cap = isIncrease
                ? GuestPriceAdjustmentService.maxNegotiatedPerNightIncrease
                : GuestPriceAdjustmentService.maxNegotiatedPerNightDecrease;
            final activeAmount = existingFor(effectiveDay, selectedType);
            final available = (cap - activeAmount).clamp(0, cap);
            if (value <= 0) {
              errorText = 'أدخل قيمة أكبر من صفر';
            } else if (value > available) {
              errorText =
                  'المتاح لهذا النوع من التعديل ${_currencyFmt.format(available)} ريال لليلة';
            } else if (affectedFrom(effectiveDay) == 0) {
              errorText = 'لا ليالٍ متأثرة من يوم السريان المختار';
            } else if (!isIncrease &&
                totals.total - value * affectedFrom(effectiveDay) <
                    paidAmount) {
              errorText =
                  'سيصبح إجمالي السعر أقل من المدفوع؛ عالج الاسترداد أولًا';
            }
          }

          return StreamBuilder<String>(
            stream: HotelDayTicker.instance.dayChanges,
            builder: (dialogContext, daySnap) {
              final stale =
                  previewHotelDayKey != HotelDayTicker.instance.currentDayKey;
              if (stale) crossedDay = true;
              final needsRetroAck =
                  crossedDay && effectiveDay.compareTo(todayHotelDay) < 0;
              return StatefulBuilder(
                builder: (dialogContext, setDialogState) {
                  final value = parsedAmount;
                  final hasOverlap =
                      existingFor(effectiveDay, selectedType) > 0;
                  final hasLegacy = current.discount > 0;
                  final valid =
                      !stale &&
                      (!needsRetroAck || retroAck) &&
                      value != null &&
                      errorText == null &&
                      reasonController.text.trim().isNotEmpty &&
                      (!hasOverlap || overlapAck) &&
                      (!hasLegacy || legacyAck);
                  final isIncrease = selectedType == AdjustmentType.surcharge;
                  final sign = isIncrease ? 1 : -1;
                  final affected = affectedFrom(effectiveDay);
                  final newAverageRate =
                      currentAverageRate + (valid ? sign * value : 0);
                  final adjustedTotal =
                      totals.total + (valid ? sign * value * affected : 0);
                  final adjustedRemaining = adjustedTotal - paidAmount;

                  return AlertDialog(
                    title: const Text('تعديل سعر الغرفة'),
                    content: SingleChildScrollView(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          HotelDayCrossingBanner(
                            previewHotelDayKey: previewHotelDayKey,
                            onRepreview: () => setDialogState(() {
                              previewHotelDayKey =
                                  HotelDayTicker.instance.currentDayKey;
                              todayHotelDay = previewHotelDayKey;
                              if (!effectiveTouched) {
                                effectiveDay = todayHotelDay;
                              }
                              retroAck = false;
                              validate();
                            }),
                          ),
                          if (needsRetroAck)
                            CheckboxListTile(
                              value: retroAck,
                              onChanged: (v) =>
                                  setDialogState(() => retroAck = v ?? false),
                              title: const Text(
                                'أقرّ أن يوم السريان صار رجعياً بعد عبور '
                                'اليوم الفندقي (للمدير فقط)',
                              ),
                              dense: true,
                              contentPadding: EdgeInsets.zero,
                            ),
                          DropdownButtonFormField<AdjustmentType>(
                            initialValue: selectedType,
                            decoration: const InputDecoration(
                              labelText: 'نوع التفاوض',
                              border: OutlineInputBorder(),
                            ),
                            items: const [
                              DropdownMenuItem(
                                value: AdjustmentType.surcharge,
                                child: Text('زيادة على سعر الليلة (حد 5,000)'),
                              ),
                              DropdownMenuItem(
                                value: AdjustmentType.discount,
                                child: Text('تخفيض من سعر الليلة (حد 3,000)'),
                              ),
                            ],
                            onChanged: (type) {
                              if (type == null) return;
                              setDialogState(() {
                                selectedType = type;
                                validate();
                              });
                            },
                          ),
                          const SizedBox(height: 10),
                          TextField(
                            controller: controller,
                            autofocus: true,
                            keyboardType: TextInputType.number,
                            inputFormatters: [
                              const EnglishDigitsInputFormatter(),
                              FilteringTextInputFormatter.digitsOnly,
                            ],
                            decoration: InputDecoration(
                              labelText: isIncrease
                                  ? 'الزيادة لكل ليلة (ريال)'
                                  : 'التخفيض لكل ليلة (ريال)',
                              errorText: errorText,
                              border: const OutlineInputBorder(),
                            ),
                            onChanged: (_) => setDialogState(validate),
                          ),
                          const SizedBox(height: 8),
                          TextField(
                            controller: reasonController,
                            decoration: const InputDecoration(
                              labelText: 'سبب التفاوض (إلزامي)',
                              border: OutlineInputBorder(),
                            ),
                            onChanged: (_) => setDialogState(() {}),
                          ),
                          if (hasOverlap)
                            CheckboxListTile(
                              value: overlapAck,
                              onChanged: (v) =>
                                  setDialogState(() => overlapAck = v ?? false),
                              title: const Text(
                                'أقرّ بجمع هذا التعديل مع الساري من نوعه '
                                'في أيام التداخل',
                              ),
                              dense: true,
                              contentPadding: EdgeInsets.zero,
                            ),
                          if (hasLegacy)
                            CheckboxListTile(
                              value: legacyAck,
                              onChanged: (v) =>
                                  setDialogState(() => legacyAck = v ?? false),
                              title: const Text(
                                'أقرّ بوجود خصم إرثي قائم محسوب مرة واحدة',
                              ),
                              dense: true,
                              contentPadding: EdgeInsets.zero,
                            ),
                          const SizedBox(height: 8),
                          Row(
                            children: [
                              const Expanded(
                                child: Text('اعتباراً من أي يوم فندقي؟'),
                              ),
                              TextButton.icon(
                                onPressed: () async {
                                  final initial =
                                      GuestSettlementEngine.parseDay(
                                        effectiveDay,
                                      )!;
                                  final picked = await showDatePicker(
                                    context: dialogContext,
                                    initialDate: DateTime(
                                      initial.year,
                                      initial.month,
                                      initial.day,
                                    ),
                                    firstDate: DateTime(2020),
                                    lastDate: DateTime(2100),
                                  );
                                  if (picked == null) return;
                                  setDialogState(() {
                                    effectiveTouched = true;
                                    effectiveDay =
                                        GuestSettlementEngine.formatDay(
                                          DateTime.utc(
                                            picked.year,
                                            picked.month,
                                            picked.day,
                                          ),
                                        );
                                    validate();
                                  });
                                },
                                icon: const Icon(
                                  Icons.calendar_today,
                                  size: 16,
                                ),
                                label: Text(effectiveDay),
                              ),
                            ],
                          ),
                          const Text(
                            'اليوم الفندقي يبدأ 14:01 بتوقيت عدن؛ '
                            'الافتراضي اليوم الحالي لا يوم الدخول.',
                            style: TextStyle(color: Colors.grey, fontSize: 12),
                          ),
                          if (effectiveDay.compareTo(todayHotelDay) < 0)
                            const Text(
                              'تحذير: يوم السريان رجعي — سيُعاد حساب '
                              'ليالٍ ماضية وتُرفع معدلة.',
                              style: TextStyle(
                                color: Colors.orange,
                                fontWeight: FontWeight.bold,
                                fontSize: 12,
                              ),
                            ),
                          if (valid) ...[
                            const SizedBox(height: 12),
                            Text(
                              'سعر الغرفة الأساسي: ${_currencyFmt.format(baseRoomRate)}',
                            ),
                            Text(
                              'متوسط السعر الحالي لليلة: '
                              '${_currencyFmt.format(currentAverageRate)}',
                            ),
                            Text(
                              '${isIncrease ? 'الزيادة' : 'التخفيض'}: '
                              '${_currencyFmt.format(value)} لكل ليلة',
                            ),
                            Text(
                              'متوسط السعر بعد التعديل: '
                              '${_currencyFmt.format(newAverageRate)}',
                              style: const TextStyle(
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                            Text('الليالي المتأثرة من يوم السريان: $affected'),
                            Text(
                              'إجمالي الإقامة بعد التعديل: '
                              '${_currencyFmt.format(adjustedTotal)}',
                            ),
                            Text(
                              'المتبقي بعد الدفعات المسجلة: '
                              '${_currencyFmt.format(adjustedRemaining)}',
                            ),
                            if (!isIncrease)
                              const Padding(
                                padding: EdgeInsets.only(top: 8),
                                child: Text(
                                  'لا يُنشئ هذا الإجراء دفعة أو استردادًا؛ '
                                  'لا يُسمح بتخفيض يجعل المدفوع أعلى من إجمالي الإقامة.',
                                  style: TextStyle(
                                    color: Colors.orange,
                                    fontSize: 12,
                                  ),
                                ),
                              ),
                          ],
                        ],
                      ),
                    ),
                    actions: [
                      TextButton(
                        onPressed: () => Navigator.pop(dialogContext),
                        child: const Text('إلغاء'),
                      ),
                      ElevatedButton(
                        onPressed: valid
                            ? () => Navigator.pop(
                                dialogContext,
                                _NegotiatedRateInput(
                                  type: selectedType,
                                  amount: value,
                                  effectiveHotelDay: effectiveDay,
                                  reason: reasonController.text.trim(),
                                  previewHotelDayKey: previewHotelDayKey,
                                  overlapAcknowledged: overlapAck,
                                  legacyAcknowledged: legacyAck,
                                ),
                              )
                            : null,
                        child: const Text('تأكيد تعديل السعر'),
                      ),
                    ],
                  );
                },
              );
            },
          );
        },
      );
    } finally {
      controller.dispose();
      reasonController.dispose();
    }

    if (input == null) return;

    try {
      var wasDuplicate = false;
      await database.transaction(() async {
        final guestService = GuestPriceAdjustmentService(database);
        final fromDay = GuestSettlementEngine.parseDay(
          input!.effectiveHotelDay,
        );
        if (fromDay == null) {
          throw ArgumentError('يوم سريان التفاوض غير صالح');
        }
        if (input.type == AdjustmentType.surcharge) {
          final created = await guestService.negotiate(
            bookingId: current.id,
            increasePerNight: input.amount,
            fromDay: fromDay,
            appliedBy: PaymentSessionContext.userName ?? 'admin',
            reason: input.reason,
            expectedHotelDayKey: input.previewHotelDayKey,
            overlapAcknowledged: input.overlapAcknowledged,
            legacyAcknowledged: input.legacyAcknowledged,
          );
          wasDuplicate = !created;
        } else {
          await guestService.negotiateDecrease(
            bookingId: current.id,
            decreasePerNight: input.amount,
            fromDay: fromDay,
            appliedBy: PaymentSessionContext.userName ?? 'admin',
            reason: input.reason,
            expectedHotelDayKey: input.previewHotelDayKey,
            overlapAcknowledged: input.overlapAcknowledged,
            legacyAcknowledged: input.legacyAcknowledged,
          );
        }
      });
      if (wasDuplicate) {
        RootSaveNotifications.instance.showMessageOnce(
          eventId: '$saveEventId:duplicate',
          message: 'هذا التعديل سُجل مسبقًا',
        );
        return;
      }

      unawaited(syncManager.pushLocalChanges());
      final updatedTotals = await _calculateCurrentTotals(
        asOf: now,
        roomsRepo: roomsRepo,
        paymentsRepo: paymentsRepo,
        database: database,
        booking: current,
      );
      if (mounted) {
        setState(() => _remainingAmount = updatedTotals.remaining);
      }
      RootSaveNotifications.instance.showMessageOnce(
        eventId: saveEventId,
        message:
            'تم اعتماد ${input.type == AdjustmentType.surcharge ? 'الزيادة' : 'التخفيض'} '
            'التفاوضي وتحديث مستحقات الحجز',
        backgroundColor: Colors.green,
      );
    } catch (e) {
      RootSaveNotifications.instance.showMessageOnce(
        eventId: '$saveEventId:error',
        message: 'تعذّر تعديل سعر الغرفة: $e',
        backgroundColor: Colors.red,
      );
    }
  }

  void _showReceiptDialog(Payment payment) {
    if (!mounted) {
      return;
    }
    unawaited(
      showDialog<void>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('تم تسجيل الدفعة بنجاح'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.check_circle, color: Colors.green, size: 64),
              const SizedBox(height: 16),
              Text('المبلغ: ${_currencyFmt.format(payment.amount)}'),
              Text('طريقة الدفع: ${payment.method.displayName}'),
              Text('المتبقي: ${_currencyFmt.format(_remainingAmount)}'),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('إغلاق'),
            ),
            ElevatedButton(
              onPressed: () {
                Navigator.pop(context);
                unawaited(_generateReceipt(payment));
              },
              child: const Text('طباعة إيصال'),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _generateReceipt(Payment payment) async {
    if (!mounted) {
      return;
    }
    final messenger = ScaffoldMessenger.of(context);
    messenger.hideCurrentSnackBar();
    try {
      final receipt = Receipt(
        receiptNumber: 'REC${DateTime.now().millisecondsSinceEpoch}',
        payment: payment,
        guestName: widget.booking.guestName,
        guestPhone: _currentGuestPhone,
        roomNumber: widget.booking.roomNumber,
        generatedAt: DateTime.now(),
      );
      await receipt.generatePDF();
    } catch (e) {
      dlog(() => '❌ receipt PDF failed: $e');
      RootSaveNotifications.instance.showMessage(
        scope: 'booking_receipt_pdf',
        message: 'تعذّر إنشاء الإيصال — حاول مجدداً',
        backgroundColor: Colors.red,
      );
    }
  }

  Future<void> _generateInvoice(BookingPaymentSummary summary) async {
    if (!mounted) {
      return;
    }
    try {
      final checkin =
          DateTime.tryParse(widget.booking.checkinDate) ?? DateTime.now();
      final actualCheckout = widget.booking.actualCheckout != null
          ? DateTime.tryParse(widget.booking.actualCheckout!)
          : null;
      final checkout = _effectiveCheckoutDate(
        actualCheckout: actualCheckout,
        now: DateTime.now(),
      );
      final roomsRepo = ref.read(roomsRepoProvider);
      final room = await roomsRepo
          .watchByNumber(widget.booking.roomNumber)
          .first;
      final invoice = Invoice(
        invoiceNumber: 'INV${DateTime.now().millisecondsSinceEpoch}',
        bookingId: widget.booking.localUuid,
        guestName: widget.booking.guestName,
        guestPhone: _currentGuestPhone,
        roomNumber: widget.booking.roomNumber,
        checkinDate: checkin,
        checkoutDate: checkout,
        nights: Time.nightsWithCutoff(checkin, checkout: checkout),
        roomRate: room?.price ?? 0,
        totalAmount: summary.totalAmount,
        payments: summary.payments,
        remainingAmount: summary.remainingAmount,
        generatedAt: DateTime.now(),
        grossAmount: summary.grossAmount,
        discountAmount: summary.discountAmount,
        surchargeAmount: summary.surchargeAmount,
      );
      await invoice.generatePDF();
    } catch (e) {
      dlog(() => '❌ invoice PDF failed: $e');
      RootSaveNotifications.instance.showMessage(
        scope: 'booking_invoice_pdf',
        message: 'تعذّر إنشاء الفاتورة — حاول مجدداً',
        backgroundColor: Colors.red,
      );
    }
  }

  /// نافذة تأكيد المغادرة العادية
  Future<void> _showCheckoutConfirmation(
    BookingPaymentSummary summary, {
    required db.Booking booking,
    required List<db.BookingNight> nights,
  }) async {
    if (!mounted || _saveOperationBusy) return;
    if (!(ref.read(authProvider).currentUser?.canCheckoutBookings ?? false)) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('ليست لديك صلاحية تسجيل مغادرة — راجع مدير النظام'),
          backgroundColor: Colors.red,
        ),
      );
      return;
    }

    // ✅ P1 (منطق refactor/performance-fixes-v2): لا تُفتح نافذة مغادرة
    // لحجز مكتمل مسبقاً (الدعوة قد تصل من نسخة قديمة قبل إعادة بناء
    // ActionsTab الذي يخفي الزر).
    if (_isAlreadyCheckedOut(booking) ||
        !StatusUtils.isBookingActive(booking)) {
      dlog(
        () =>
            '🛡️ [CheckoutDialog] رفض فتح نافذة المغادرة — الحجز '
            '${booking.id} مكتمل (actualCheckout=${booking.actualCheckout})',
      );
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            'هذا الحجز مسجل مغادرته بالفعل${_isAlreadyCheckedOut(booking) ? ' بتاريخ ${booking.actualCheckout!.split(' ').first}' : ''} — لا يمكن تسجيلها مرتين',
          ),
          backgroundColor: Colors.orange.shade900,
        ),
      );
      return;
    }

    // حساب المبلغ المستحق
    final checkin = DateTime.tryParse(booking.checkinDate);
    final effectiveStayNights = checkin == null
        ? null
        : BookingNightCoverage.completeForStay(
            nights: nights,
            bookingLocalId: booking.id,
            bookingUuid: booking.localUuid,
            checkin: checkin,
            expectedNights: Time.nightsWithCutoff(
              checkin,
              checkout: Time.effectiveStayEnd(
                actualCheckout: DateTime.tryParse(booking.actualCheckout ?? ''),
              ),
            ),
          );
    final double effectiveNightTotal = effectiveStayNights != null
        ? effectiveStayNights.fold<double>(
            0,
            (sum, n) => sum + (n.finalRate > 0 ? n.finalRate : n.nightlyRate),
          )
        : summary.totalAmount;
    final effectiveRemaining = (effectiveNightTotal - summary.paidAmount).clamp(
      0.0,
      effectiveNightTotal,
    );
    final hasRemaining = effectiveRemaining > 0;
    final previewHotelDayKey = HotelDayTicker.instance.currentDayKey;
    // لحظة المغادرة المختارة (نظير Kotlin ed75fd96b5): الافتراضي الآن
    // بتوقيت عدن، والتعديل لتصحيح نسيان التسجيل بعد تجاوز اليوم
    // الفندقي. الرصيد الدائن والمتبقي يبقيان حتى اليوم الحالي.
    var selectedCheckout = HotelTimezone.now();

    // عرض نافذة التأكيد
    unawaited(
      showDialog<void>(
        context: context,
        builder: (context) => StreamBuilder<String>(
          stream: HotelDayTicker.instance.dayChanges,
          builder: (context, daySnap) {
            final stale =
                previewHotelDayKey != HotelDayTicker.instance.currentDayKey;
            return StatefulBuilder(
              builder: (context, setDialogState) => AlertDialog(
                title: Row(
                  children: [
                    Icon(
                      hasRemaining ? Icons.warning : Icons.check_circle,
                      color: hasRemaining ? Colors.red : Colors.green,
                    ),
                    const SizedBox(width: 8),
                    Text(
                      hasRemaining ? 'تحذير!' : 'تأكيد المغادرة',
                      style: TextStyle(color: hasRemaining ? Colors.red : null),
                    ),
                  ],
                ),
                content: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    HotelDayCrossingBanner(
                      previewHotelDayKey: previewHotelDayKey,
                      onRepreview: () {
                        Navigator.pop(context);
                        unawaited(
                          _showCheckoutConfirmation(
                            summary,
                            booking: booking,
                            nights: nights,
                          ),
                        );
                      },
                    ),
                    if (hasRemaining) ...[
                      Container(
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(
                          color: Colors.red.shade50,
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(color: Colors.red.shade200),
                        ),
                        child: Column(
                          children: [
                            Row(
                              children: [
                                const Icon(Icons.money_off, color: Colors.red),
                                const SizedBox(width: 8),
                                Text(
                                  'المبلغ المتبقي: ${_currencyFmt.format(effectiveRemaining)}',
                                  style: const TextStyle(
                                    fontWeight: FontWeight.bold,
                                    color: Colors.red,
                                    fontSize: 16,
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 12),
                            const Text(
                              '⚠️ سيتم خصم المبلغ من راتبكم',
                              style: TextStyle(
                                fontWeight: FontWeight.bold,
                                color: Colors.red,
                                fontSize: 14,
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 16),
                    ],
                    // بطاقة تاريخ ووقت المغادرة واليوم الفندقي (نظير
                    // Kotlin cf3a9ed3e7) مع تعديلهما (ed75fd96b5).
                    Card(
                      margin: EdgeInsets.zero,
                      child: Padding(
                        padding: const EdgeInsets.all(12),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              'تاريخ ووقت المغادرة: '
                              '${DateFormat('yyyy/MM/dd HH:mm', 'en_US').format(selectedCheckout)}',
                              style: const TextStyle(
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                            const SizedBox(height: 4),
                            Text(
                              'اليوم الفندقي: '
                              '${CheckoutMoment.hotelDayKey(selectedCheckout)}'
                              '${checkin == null ? '' : ' — الليالي: ${CheckoutMoment.nights(checkin: checkin, selected: selectedCheckout)}'}',
                            ),
                            const SizedBox(height: 4),
                            const Text(
                              'الرصيد الدائن والمتبقي محسوبان حتى اليوم '
                              'الحالي؛ تغيير التاريخ لتصحيح نسيان التسجيل فقط.',
                              style: TextStyle(fontSize: 12),
                            ),
                            Row(
                              children: [
                                TextButton.icon(
                                  onPressed: () async {
                                    final nowWall = HotelTimezone.now();
                                    final picked = await showDatePicker(
                                      context: context,
                                      initialDate: DateTime(
                                        selectedCheckout.year,
                                        selectedCheckout.month,
                                        selectedCheckout.day,
                                      ),
                                      firstDate: checkin == null
                                          ? DateTime(2020)
                                          : DateTime(
                                              checkin.year,
                                              checkin.month,
                                              checkin.day,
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
                                        checkin: checkin ?? picked,
                                        now: HotelTimezone.now(),
                                      );
                                    });
                                  },
                                  icon: const Icon(
                                    Icons.calendar_today,
                                    size: 16,
                                  ),
                                  label: const Text('تغيير التاريخ'),
                                ),
                                TextButton.icon(
                                  onPressed: () async {
                                    final picked = await showTimePicker(
                                      context: context,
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
                                        checkin: checkin ?? selectedCheckout,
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
                      ),
                    ),
                    const SizedBox(height: 12),
                    const Text('هل تريد تسجيل مغادرة العميل وتحرير الغرفة؟'),
                  ],
                ),
                actions: [
                  TextButton(
                    onPressed: () => Navigator.pop(context),
                    child: const Text('إلغاء'),
                  ),
                  ElevatedButton(
                    onPressed: stale
                        ? null
                        : () {
                            Navigator.pop(context);
                            unawaited(
                              _processCheckout(
                                selectedCheckout: selectedCheckout,
                              ),
                            );
                          },
                    style: ElevatedButton.styleFrom(
                      backgroundColor: hasRemaining ? Colors.red : Colors.green,
                    ),
                    child: Text(
                      hasRemaining ? 'متابعة رغم ذلك' : 'تأكيد المغادرة',
                    ),
                  ),
                ],
              ),
            );
          },
        ),
      ),
    );
  }

  /// نافذة المغادرة المبكرة مع حساب المردود
  Future<void> _showEarlyCheckoutDialog(BookingPaymentSummary summary) async {
    if (_saveOperationBusy) return;
    if (!(ref.read(authProvider).currentUser?.canCheckoutBookings ?? false)) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('ليست لديك صلاحية تسجيل مغادرة — راجع مدير النظام'),
          backgroundColor: Colors.red,
        ),
      );
      return;
    }
    final dbInstance = ref.read(databaseProvider);
    final checkin =
        DateTime.tryParse(widget.booking.checkinDate) ?? DateTime.now();
    final now = DateTime.now();
    final plannedCheckout = widget.booking.checkoutDate != null
        ? DateTime.tryParse(widget.booking.checkoutDate!)
        : null;

    if (plannedCheckout == null || !now.isBefore(plannedCheckout)) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'لا يوجد مغادرة مبكرة — الحجز انتهى أو لا يوجد تاريخ مغادرة مخطط',
          ),
        ),
      );
      return;
    }

    // حساب الليالي
    final actualNights = Time.nightsWithCutoff(checkin, checkout: now);
    final plannedNights = Time.nightsWithCutoff(
      checkin,
      checkout: plannedCheckout,
    );
    final unusedNights = plannedNights - actualNights;

    if (unusedNights <= 0) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('لا توجد ليالي غير مستخدمة للرد')),
      );
      return;
    }

    // تكلفة الليالي المستخدمة من المحرك الموحد: الماضي بسعره
    // المخزّن والخصم الكلي مجمّد كاملاً بأرضية ريال/ليلة — جمع
    // finalRate وحده كان يتجاهل الخصم الكلي فينقص الرد.
    double actualNightsCost;
    try {
      actualNightsCost =
          (await EnhancedBookingCalculationService(
                dbInstance,
              ).calculateActualStayCost(
                widget.booking,
                actualCheckout: now,
                actualNights: actualNights,
              ))
              .toDouble();
    } catch (_) {
      final roomsRepo = ref.read(roomsRepoProvider);
      final room = await roomsRepo
          .watchByNumber(widget.booking.roomNumber)
          .first;
      actualNightsCost = actualNights * (room?.price ?? 0);
    }

    final totalPaid = summary.paidAmount;
    final refundAmount = (totalPaid - actualNightsCost).clamp(0.0, totalPaid);

    if (!mounted) {
      return;
    }

    final dateFmt = DateFormat('dd/MM/yyyy');
    final previewHotelDayKey = HotelDayTicker.instance.currentDayKey;
    unawaited(
      showDialog<void>(
        context: context,
        builder: (context) => StreamBuilder<String>(
          stream: HotelDayTicker.instance.dayChanges,
          builder: (context, daySnap) {
            final stale =
                previewHotelDayKey != HotelDayTicker.instance.currentDayKey;
            return AlertDialog(
              title: const Row(
                children: [
                  Icon(Icons.currency_exchange, color: Colors.amber),
                  SizedBox(width: 8),
                  Text('مغادرة مبكرة — حساب المردود'),
                ],
              ),
              content: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    HotelDayCrossingBanner(
                      previewHotelDayKey: previewHotelDayKey,
                      onRepreview: () {
                        Navigator.pop(context);
                        unawaited(_showEarlyCheckoutDialog(summary));
                      },
                    ),
                    _buildRefundInfoRow('الوصول', dateFmt.format(checkin)),
                    _buildRefundInfoRow(
                      'المغادرة المخططة',
                      dateFmt.format(plannedCheckout),
                    ),
                    _buildRefundInfoRow(
                      'تاريخ المغادرة الفعلي',
                      dateFmt.format(now),
                    ),
                    const Divider(height: 20),
                    _buildRefundInfoRow(
                      'الليالي المدفوعة',
                      '$plannedNights ليلة',
                    ),
                    _buildRefundInfoRow(
                      'الليالي المستخدمة',
                      '$actualNights ليلة',
                    ),
                    _buildRefundInfoRow(
                      'الليالي غير المستخدمة',
                      '$unusedNights ليلة',
                      valueColor: Colors.orange,
                    ),
                    const Divider(height: 20),
                    _buildRefundInfoRow(
                      'إجمالي المدفوع',
                      _currencyFmt.format(totalPaid),
                    ),
                    _buildRefundInfoRow(
                      'تكلفة الليالي المستخدمة',
                      _currencyFmt.format(actualNightsCost),
                    ),
                    if (refundAmount > 0)
                      Container(
                        margin: const EdgeInsets.only(top: 12),
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(
                          color: Colors.green.shade50,
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(color: Colors.green.shade300),
                        ),
                        child: Row(
                          children: [
                            const Icon(Icons.money_off, color: Colors.green),
                            const SizedBox(width: 8),
                            Text(
                              'المبلغ المردود: ${_currencyFmt.format(CurrencyFormatter.roundToInt(refundAmount))}',
                              style: const TextStyle(
                                fontWeight: FontWeight.bold,
                                color: Colors.green,
                                fontSize: 16,
                              ),
                            ),
                          ],
                        ),
                      ),
                    if (refundAmount <= 0)
                      Container(
                        margin: const EdgeInsets.only(top: 12),
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(
                          color: Colors.orange.shade50,
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(color: Colors.orange.shade300),
                        ),
                        child: const Text(
                          'لا يوجد مردود — المدفوع يساوي تكلفة الليالي المستخدمة',
                          style: TextStyle(
                            fontWeight: FontWeight.bold,
                            color: Colors.orange,
                            fontSize: 13,
                          ),
                        ),
                      ),
                  ],
                ),
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(context),
                  child: const Text('إلغاء'),
                ),
                if (refundAmount > 0)
                  ElevatedButton.icon(
                    onPressed: stale
                        ? null
                        : () {
                            Navigator.pop(context);
                            unawaited(
                              _processEarlyCheckout(
                                CurrencyFormatter.roundToInt(refundAmount),
                                unusedNights,
                                actualNights,
                              ),
                            );
                          },
                    icon: const Icon(Icons.check_circle, size: 18),
                    label: const Text('تأكيد المغادرة والمردود'),
                    style: ElevatedButton.styleFrom(
                      backgroundColor: Colors.green,
                    ),
                  ),
                if (refundAmount <= 0)
                  ElevatedButton.icon(
                    onPressed: stale
                        ? null
                        : () {
                            Navigator.pop(context);
                            unawaited(_processCheckout());
                          },
                    icon: const Icon(Icons.check_circle, size: 18),
                    label: const Text('تأكيد المغادرة فقط'),
                    style: ElevatedButton.styleFrom(
                      backgroundColor: Colors.orange,
                    ),
                  ),
              ],
            );
          },
        ),
      ),
    );
  }

  Widget _buildRefundInfoRow(String label, String value, {Color? valueColor}) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Text(label, style: const TextStyle(color: Colors.grey, fontSize: 13)),
          Text(
            value,
            style: TextStyle(
              fontWeight: FontWeight.bold,
              fontSize: 13,
              color: valueColor,
            ),
          ),
        ],
      ),
    );
  }

  /// معالجة المغادرة المبكرة مع تسجيل المردود
  Future<void> _processEarlyCheckout(
    int previewRefundAmount,
    int unusedNights,
    int actualNights,
  ) async {
    if (!_tryBeginSaveOperation()) {
      return;
    }
    try {
      await _processEarlyCheckoutInner(
        previewRefundAmount,
        unusedNights,
        actualNights,
      );
    } finally {
      _endSaveOperation();
    }
  }

  Future<void> _processEarlyCheckoutInner(
    int previewRefundAmount,
    int unusedNights,
    int actualNights,
  ) async {
    var refundAmount = previewRefundAmount;
    // ✅ P1 (double-checkout، منطق refactor/performance-fixes-v2): نفس
    // قفل وحرس _processCheckout — إعادة ضغط «تأكيد المغادرة والمردود»
    // كانت تنشئ مردوداً نقدياً ثانياً وتستبدل actualCheckout بوقت أحدث.
    // الشاشة الآن تُغلق بعد النجاح أيضاً.
    if (_checkoutOperationInFlight) {
      dlog(() => '🛡️ [EarlyCheckout] عملية مغادرة جارية — تجاهل الطلب المكرر');
      return;
    }
    _checkoutOperationInFlight = true;
    // التقاط المسار والهوية والخدمات قبل أي await؛ النتيجة تصل
    // جذرياً مرة واحدة حتى لو فُكّت الشاشة أثناء المغادرة.
    final routeCapture = SaveRouteCapture.of(context);
    final saveEventId = RootSaveNotifications.instance.newEventId(
      'booking_payment_early_checkout',
    );
    final booking = widget.booking;
    final bookingsRepo = ref.read(bookingsRepoProvider);
    final database = ref.read(databaseProvider);
    final syncManager = ref.read(appwriteSyncManagerProvider);
    final whatsappService = ref.read(whatsappServiceProvider);
    final guestPhone = _currentGuestPhone;
    try {
      if (!(ref.read(authProvider).currentUser?.canCheckoutBookings ?? false)) {
        throw StateError('ليست لديك صلاحية تسجيل مغادرة');
      }
      // ✅ P1: قراءة الحالة الحية — لا مغادرة لحجز مكتمل مسبقاً.
      final current = await bookingsRepo.watchOne(booking.id).first;
      if (current == null) {
        RootSaveNotifications.instance.showMessageOnce(
          eventId: '$saveEventId:not_found',
          message: 'الحجز غير موجود — ربما حُذف',
          backgroundColor: Colors.red,
          duration: const Duration(seconds: 3),
        );
        return;
      }
      if (_isAlreadyCheckedOut(current) ||
          !StatusUtils.isBookingActive(current)) {
        dlog(
          () =>
              '🛡️ [EarlyCheckout] الحجز ${booking.id} مسجل مغادرته '
              'مسبقاً (actualCheckout=${current.actualCheckout}) — رفض',
        );
        RootSaveNotifications.instance.showMessageOnce(
          eventId: '$saveEventId:already_checked_out',
          message:
              'هذا الحجز مسجل مغادرته بالفعل${_isAlreadyCheckedOut(current) ? ' بتاريخ ${current.actualCheckout!.split(' ').first}' : ''} — لا يمكن تسجيلها مرتين',
          backgroundColor: Colors.orange.shade900,
        );
        return;
      }

      final nowIso = Time.nowIso();

      // ✅ تسجيل المغادرة وتحديث إشغال الغرف في معاملة واحدة. لا نفرض
      // «شاغرة» هنا (منطق refactor/performance-fixes-v2)؛ فقد يكون هناك
      // حجز نشط آخر للغرفة نفسها فتبقى محجوزة، وإلا تصبح شاغرة.
      // ذرياً: المغادرة + الرد المحسوب لحظة التنفيذ (الخصم الكلي
      // مجمّد) في معاملة واحدة — فشل الرد يُرجع المغادرة، والهوية
      // الحتمية تمنع رداً ثانياً. مبلغ الحوار معاينة فقط.
      final checkoutResult =
          await CheckoutRefundService(
            database,
          ).completeCheckoutWithCreditRefund(
            bookingId: booking.id,
            actualCheckout: nowIso,
            calculatedNights: actualNights,
            refundNote:
                'مردود مغادرة مبكرة - $unusedNights ${unusedNights == 1 ? 'ليلة' : 'ليالي'} غير مستخدمة',
          );
      if (checkoutResult.updated == 0) {
        throw StateError('تعذر العثور على الحجز لإتمام تسجيل المغادرة');
      }
      refundAmount = checkoutResult.refundAmount;

      // تم تحديث حالة الغرفة ذرياً مع الحجز؛ تبقى محجوزة إن كان هناك
      // حجز نشط آخر، وإلا تصبح شاغرة. يسجل هذا التغيير للمزامنة.
      if (mounted) {
        markDataChanged();
      }

      // ✅ رفع التغييرات إلى Appwrite Cloud فوراً (push-only بدون pull)
      // يضمن عدم حدوث سحب تلقائي بعد الرفع، وبالتالي تجنّب تعارض البيانات
      // عند المغادرة المبكرة. الـ outbox subscription في AppwriteSyncManager
      // يستخدم sync(pull: false) تلقائياً، لكن هذا الاستدعاء الصريح يضمن
      // الرفع الفوري بدون انتظار debounce الافتراضي.
      unawaited(
        syncManager
            .pushLocalChanges()
            .then((pushedCount) {
              dlog(
                () =>
                    '📤 [EarlyCheckout] push-only to Appwrite Cloud: '
                    '${pushedCount > 0 ? "success ($pushedCount records)" : "deferred (will retry via outbox)"}',
              );
            })
            .catchError((Object e) {
              dlog(
                () =>
                    '⚠️ [EarlyCheckout] push to Appwrite Cloud failed: $e — '
                    'سيتم إعادة المحاولة تلقائياً عبر outbox',
              );
            }),
      );

      // 4. إرسال رسالة واتساب
      final cleanedPhone = _cleanAndFormatPhone(guestPhone);
      if (cleanedPhone.isNotEmpty) {
        await _sendRefundConfirmation(
          refundAmount,
          unusedNights,
          cleanedPhone,
          whatsappService: whatsappService,
          guestName: booking.guestName,
          roomNumber: booking.roomNumber,
          saveEventId: saveEventId,
        );
      }

      RootSaveNotifications.instance.showMessageOnce(
        eventId: saveEventId,
        message:
            'تم تسجيل مغادرة مبكرة — المردود: ${_currencyFmt.format(refundAmount)} ($unusedNights ${unusedNights == 1 ? 'ليلة' : 'ليالي'})',
        backgroundColor: Colors.green,
        duration: const Duration(seconds: 3),
      );
      // ✅ P1: إغلاق شاشة الدفع بعد المغادرة — تماماً كما يفعل _processCheckout.
      // بقاء الشاشة مفتوحة بعد المغادرة كان يُبقي أزرار المغادرة قابلة
      // للإعادة، فتتمدد الليالي ويُنشأ مردود نقدي ثانٍ. الإغلاق
      // بالمسار الملتقط إن بقي الحالي فقط.
      routeCapture.popIfCurrent();
    } catch (e) {
      dlog(() => '❌ خطأ في المغادرة المبكرة: $e');
      RootSaveNotifications.instance.showMessageOnce(
        eventId: '$saveEventId:error',
        message: 'فشل تسجيل المغادرة المبكرة: $e',
        backgroundColor: Colors.red.shade900,
        duration: const Duration(seconds: 3),
      );
    } finally {
      // ✅ P1: تحرير القفل التشغيلي في كل المسارات (نجاح/فشل/رفض).
      _checkoutOperationInFlight = false;
    }
  }

  /// رسالة واتساب تأكيد المردود
  Future<void> _sendRefundConfirmation(
    int refundAmount,
    int unusedNights,
    String cleanedPhone, {
    required WhatsAppService whatsappService,
    required String guestName,
    required String roomNumber,
    required String saveEventId,
  }) async {
    if (cleanedPhone.isEmpty) {
      return;
    }

    String message = 'عزيزي $guestName، تم تسجيل مغادرتكم المبكرة\n';
    message += 'رقم الغرفة: $roomNumber\n';
    message += 'مبلغ المردود: ${_formatAmountForMessage(refundAmount)} ريال\n';
    message +=
        'عدد الليالي غير المستخدمة: $unusedNights ${unusedNights == 1 ? 'ليلة' : 'ليالي'}\n';
    message += 'شكراً لاختيارك فندق مارينا\n';
    message += 'للاستفسار: 9677734587456';

    try {
      final result = await whatsappService.sendMessage(
        phoneE164: cleanedPhone,
        message: message,
      );
      if (result.quotaMessage != null) {
        RootSaveNotifications.instance.showMessageOnce(
          eventId: '$saveEventId:whatsapp_quota',
          message: result.quotaMessage!,
          backgroundColor: Colors.orange,
        );
      }
    } catch (_) {
      // تجاهل الأخطاء
    }
  }

  /// ✅ إنشاء دين بالمبلغ المتبقي لدى النزيل
  /// يضيف الدين تلقائياً إلى جدول الديون مع ربطه بالحجز الحالي
  Future<void> _createDebtFromRemainingBalance(
    BookingPaymentSummary summary,
    db.Booking booking,
  ) async {
    if (!_tryBeginSaveOperation()) {
      return;
    }
    try {
      await _createDebtFromRemainingBalanceInner(summary, booking);
    } finally {
      _endSaveOperation();
    }
  }

  Future<void> _createDebtFromRemainingBalanceInner(
    BookingPaymentSummary summary,
    db.Booking booking,
  ) async {
    final remaining = summary.remainingAmount;
    if (remaining <= 0) return;

    // التقاط الهوية والخدمات قبل أي await؛ النتيجة وفعل «عرض الديون»
    // يعملان جذرياً حتى لو فُكّت الشاشة أثناء الإنشاء.
    final saveEventId = RootSaveNotifications.instance.newEventId(
      'booking_payment_create_debt',
    );
    final debtsRepo = ref.read(debtsRepoProvider);
    final syncManager = ref.read(appwriteSyncManagerProvider);

    // تأكيد المستخدم
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => Directionality(
        textDirection: ui.TextDirection.rtl,
        child: AlertDialog(
          title: const Row(
            children: [
              Icon(Icons.add_circle, color: Colors.orange),
              SizedBox(width: 8),
              Text('إنشاء دين بالمبلغ المتبقي'),
            ],
          ),
          content: Text(
            'سيتم إنشاء دين بقيمة ${_currencyFmt.format(remaining)} '
            'للنزيل ${booking.guestName} (غرفة ${booking.roomNumber}).\n\n'
            'الدين سيُضاف تلقائياً إلى قائمة الديون ويمكن متابعته '
            'وسداد لاحقاً.\n\nهل تريد المتابعة؟',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop<bool>(ctx, false),
              child: const Text('إلغاء'),
            ),
            ElevatedButton(
              onPressed: () => Navigator.pop<bool>(ctx, true),
              style: ElevatedButton.styleFrom(backgroundColor: Colors.orange),
              child: const Text('إنشاء الدين'),
            ),
          ],
        ),
      ),
    );

    if (confirmed != true) return;

    try {
      final nowIso = Time.nowIso();

      final debtResult = await debtsRepo.insertFromRemaining(
        bookingLocalId: booking.id,
        bookingUuid: booking.localUuid,
        guestName: booking.guestName,
        checkinDate: booking.checkinDate,
        checkoutDate: booking.actualCheckout ?? booking.checkoutDate ?? nowIso,
        dateRecorded: nowIso,
        debtReason: 'مبلغ متبقي من إقامة - غرفة ${booking.roomNumber}',
        bookingRemaining: CurrencyFormatter.truncateToInt(remaining),
        paymentDate: nowIso,
        note:
            'تم إنشاء هذا الدين تلقائياً من شاشة المدفوعات '
            'عند وجود مبلغ متبقي لدى النزيل.',
      );
      if (debtResult.createdAmount <= 0) {
        RootSaveNotifications.instance.showMessageOnce(
          eventId: '$saveEventId:covered',
          message:
              'يوجد دين قائم يغطي المتبقي '
              '(${_currencyFmt.format(debtResult.alreadyCoveredAmount)}) '
              '— لم يُنشأ دين مكرر',
          action: SnackBarAction(
            label: 'عرض الديون',
            textColor: Colors.white,
            onPressed: () {
              unawaited(
                rootNavigatorKey.currentState?.pushNamed('/debts') ??
                    Future<void>.value(),
              );
            },
          ),
        );
        return;
      }

      // ✅ تسجيل تغيير المزامنة
      if (mounted) {
        markDataChanged();
      }

      // ✅ رفع التغييرات إلى Appwrite Cloud فوراً (push-only)
      unawaited(
        syncManager
            .pushLocalChanges()
            .then((pushedCount) {
              dlog(
                () =>
                    '📤 [CreateDebt] push-only to Appwrite Cloud: '
                    '${pushedCount > 0 ? "success ($pushedCount records)" : "deferred"}',
              );
            })
            .catchError((Object e) {
              dlog(() => '⚠️ [CreateDebt] push failed: $e');
            }),
      );

      RootSaveNotifications.instance.showOnce(
        eventId: saveEventId,
        snackBar: SnackBar(
          content: Text(
            '✅ تم إنشاء دين بقيمة ${_currencyFmt.format(debtResult.createdAmount)} '
            'وإضافته إلى قائمة الديون',
          ),
          backgroundColor: Colors.orange,
          action: SnackBarAction(
            label: 'عرض الديون',
            textColor: Colors.white,
            onPressed: () {
              // التنقل لشاشة الديون عبر المتنقّل الجذري
              unawaited(
                rootNavigatorKey.currentState?.pushNamed('/debts') ??
                    Future<void>.value(),
              );
            },
          ),
        ),
      );
    } catch (e) {
      dlog(() => '❌ خطأ في إنشاء الدين: $e');
      RootSaveNotifications.instance.showMessageOnce(
        eventId: '$saveEventId:error',
        message: 'فشل إنشاء الدين: $e',
        backgroundColor: Colors.red,
      );
    }
  }

  /// ✅ خصم إداري كلي من الليالي الفعلية (تخفيض على إجمالي الفاتورة)
  ///
  /// يُسجَّل سجل تعديل سعر مستقل (booking_price_adjustments، total على
  /// الليالي الفعلية) — لا يُجمع فوق حقل `discount` الليلي ثم يُقلب
  /// نوعه إلى total، وهو ما كان يمحو الخصم الليلي المتراكم فيرفع
  /// المستحق (يقلبه زيادة) أو يصفّره. الخصم القائم بنوعيه يبقى كما
  /// هو، والسقف يبقي ريالاً واحداً على الأقل لكل ليلة.
  ///
  /// مثال: إجمالي 50,000 والمدفوع 20,000 → المتبقي 30,000.
  /// خصم 5,000 → الإجمالي الجديد 45,000 → المتبقي 25,000.
  Future<void> _showDiscountAmountDialog(
    BookingPaymentSummary summary,
    db.Booking booking,
  ) async {
    if (!_tryBeginSaveOperation()) {
      return;
    }
    try {
      await _showDiscountAmountDialogInner(summary, booking);
    } finally {
      _endSaveOperation();
    }
  }

  Future<void> _showDiscountAmountDialogInner(
    BookingPaymentSummary summary,
    db.Booking booking,
  ) async {
    // Defense-in-depth: بوابة payments.discount حتى لو استُدعيت
    // من مكان آخر (الزر مخفي أصلاً لغير المخوّل).
    // التقاط الهوية والخدمات قبل أي await؛ النتيجة تصل جذرياً مرة
    // واحدة حتى لو فُكّت الشاشة أثناء الحوار أو الحفظ.
    final saveEventId = RootSaveNotifications.instance.newEventId(
      'booking_payment_discount',
    );
    final currentUser = ref.read(authProvider).currentUser;
    if (currentUser == null || !currentUser.canDiscountPayments) {
      RootSaveNotifications.instance.showMessageOnce(
        eventId: '$saveEventId:no_permission',
        message: '⚠️ ليست لديك صلاحية خصم مبلغ — راجع مدير النظام',
        backgroundColor: Colors.red,
      );
      return;
    }

    final database = ref.read(databaseProvider);
    final syncManager = ref.read(appwriteSyncManagerProvider);
    final adjustmentService = BookingPriceAdjustmentService(database);
    var plan = await adjustmentService.planAdminTotalDiscount(booking);
    if (plan.maxAmount <= 0) {
      RootSaveNotifications.instance.showMessageOnce(
        eventId: '$saveEventId:no_room',
        message:
            '⚠️ لا يمكن خصم إضافي: قاعدة الفندق تبقي ريالاً واحداً على الأقل لكل ليلة',
        backgroundColor: Colors.red,
      );
      return;
    }
    var maxAllowed = plan.maxAmount < summary.remainingAmount
        ? plan.maxAmount
        : (summary.remainingAmount.isFinite
              ? summary.remainingAmount.floor()
              : 0);
    if (maxAllowed <= 0) {
      RootSaveNotifications.instance.showMessageOnce(
        eventId: '$saveEventId:no_remaining',
        message: '⚠️ لا يوجد متبقٍّ يمكن الخصم منه',
        backgroundColor: Colors.red,
      );
      return;
    }

    final amountController = TextEditingController();
    final reasonController = TextEditingController();
    // إقرار صريح قبل تراكب خصم كلي جديد فوق خصم إرثي أو
    // تخفيضات مؤرخة متداخلة — لا استبدال ولا تراكب صامت.
    final activeAdjustments = await adjustmentService.getActiveAdjustments(
      booking.localUuid,
    );
    var overlappingDiscounts = activeAdjustments.where((adjustment) {
      if (adjustment.adjustmentType != AdjustmentType.discount.value) {
        return false;
      }
      final start = adjustment.effectiveHotelDay;
      final end = adjustment.endHotelDay ?? '9999-12-31';
      return start.compareTo(plan.endHotelDay) <= 0 &&
          end.compareTo(plan.effectiveHotelDay) >= 0;
    }).toList();
    final hasLegacyDiscount = booking.discount > 0;
    var legacyAcknowledged = false;
    var overlapAcknowledged = false;
    var previewHotelDayKey = HotelDayTicker.instance.currentDayKey;

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => Directionality(
        textDirection: ui.TextDirection.rtl,
        child: StreamBuilder<String>(
          stream: HotelDayTicker.instance.dayChanges,
          builder: (ctx, daySnap) {
            final stale =
                previewHotelDayKey != HotelDayTicker.instance.currentDayKey;
            return StatefulBuilder(
              builder: (ctx, setDialogState) => AlertDialog(
                title: const Row(
                  children: [
                    Icon(Icons.discount, color: Colors.green),
                    SizedBox(width: 8),
                    Text('خصم مبلغ من الليالي الفعلية'),
                  ],
                ),
                content: SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      HotelDayCrossingBanner(
                        previewHotelDayKey: previewHotelDayKey,
                        onRepreview: () async {
                          // إعادة حساب كاملة: خطة/حد/تداخلات لليوم
                          // الجديد، والإدخال محفوظ.
                          final newPlan = await adjustmentService
                              .planAdminTotalDiscount(booking);
                          final freshActive = await adjustmentService
                              .getActiveAdjustments(booking.localUuid);
                          setDialogState(() {
                            plan = newPlan;
                            maxAllowed =
                                plan.maxAmount < summary.remainingAmount
                                ? plan.maxAmount
                                : (summary.remainingAmount.isFinite
                                      ? summary.remainingAmount.floor()
                                      : 0);
                            overlappingDiscounts = freshActive.where((
                              adjustment,
                            ) {
                              if (adjustment.adjustmentType !=
                                  AdjustmentType.discount.value) {
                                return false;
                              }
                              final start = adjustment.effectiveHotelDay;
                              final end =
                                  adjustment.endHotelDay ?? '9999-12-31';
                              return start.compareTo(plan.endHotelDay) <= 0 &&
                                  end.compareTo(plan.effectiveHotelDay) >= 0;
                            }).toList();
                            overlapAcknowledged = false;
                            previewHotelDayKey =
                                HotelDayTicker.instance.currentDayKey;
                          });
                        },
                      ),
                      Text(
                        'النزيل: ${booking.guestName} (غرفة ${booking.roomNumber})',
                        style: const TextStyle(fontWeight: FontWeight.bold),
                      ),
                      const SizedBox(height: 8),
                      _infoRow(
                        'إجمالي الفاتورة',
                        _currencyFmt.format(summary.totalAmount),
                      ),
                      _infoRow(
                        'المدفوع',
                        _currencyFmt.format(summary.paidAmount),
                      ),
                      _infoRow(
                        'المتبقي',
                        _currencyFmt.format(summary.remainingAmount),
                      ),
                      if (booking.discount > 0)
                        _infoRow(
                          booking.discountType == 'total'
                              ? 'خصم إداري كلي حالي (يبقى كما هو)'
                              : 'خصم ليلي حالي (يبقى كما هو)',
                          booking.discountType == 'total'
                              ? _currencyFmt.format(booking.discount)
                              : '${_currencyFmt.format(booking.discount)} / ليلة',
                        ),
                      _infoRow(
                        'الحد الأقصى للخصم الإضافي',
                        _currencyFmt.format(maxAllowed),
                      ),
                      const Divider(),
                      const Text(
                        'مبلغ الخصم الكلي الإضافي:',
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      const SizedBox(height: 4),
                      TextField(
                        controller: amountController,
                        keyboardType: TextInputType.number,
                        inputFormatters: const [englishIntegerInputFormatter],
                        decoration: const InputDecoration(
                          hintText: '0',
                          suffixText: 'ريال',
                          border: OutlineInputBorder(),
                          contentPadding: EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 8,
                          ),
                          prefixIcon: Icon(Icons.attach_money, size: 18),
                        ),
                      ),
                      const SizedBox(height: 8),
                      TextField(
                        controller: reasonController,
                        decoration: const InputDecoration(
                          labelText: 'سبب الخصم (إلزامي)',
                          border: OutlineInputBorder(),
                          contentPadding: EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 8,
                          ),
                        ),
                        onChanged: (_) => setDialogState(() {}),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        'يُسجَّل تعديلاً مؤرخاً بمبلغ كلي على الليالي الفعلية '
                        'دون تغيير حقل خصم الحجز، والمستحق قبل الخصم '
                        '${_currencyFmt.format(summary.totalAmount)} وبعده '
                        'ينقص بمبلغ الخصم المدخل.',
                        style: TextStyle(
                          fontSize: 10,
                          color: Colors.grey.shade700,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        'يُسجَّل خصماً كلياً مستقلاً على الليالي الفعلية دون تغيير '
                        'الخصم الحالي، وبسقف يبقي ريالاً واحداً على الأقل لكل ليلة.',
                        style: TextStyle(
                          fontSize: 10,
                          color: Colors.grey.shade700,
                        ),
                      ),
                      if (hasLegacyDiscount)
                        CheckboxListTile(
                          value: legacyAcknowledged,
                          onChanged: (value) => setDialogState(
                            () => legacyAcknowledged = value ?? false,
                          ),
                          title: const Text(
                            'أقرّ بوجود خصم إداري إرثي قائم يبقى كما هو، '
                            'وهذا خصم إضافي فوقه لا استبدال له',
                            style: TextStyle(fontSize: 12),
                          ),
                          contentPadding: EdgeInsets.zero,
                          dense: true,
                          controlAffinity: ListTileControlAffinity.leading,
                        ),
                      if (overlappingDiscounts.isNotEmpty)
                        CheckboxListTile(
                          value: overlapAcknowledged,
                          onChanged: (value) => setDialogState(
                            () => overlapAcknowledged = value ?? false,
                          ),
                          title: Text(
                            'أقرّ بوجود ${overlappingDiscounts.length} تخفيضات '
                            'مؤرخة متداخلة مع فترة هذا الخصم وستتراكب معه',
                            style: const TextStyle(fontSize: 12),
                          ),
                          contentPadding: EdgeInsets.zero,
                          dense: true,
                          controlAffinity: ListTileControlAffinity.leading,
                        ),
                    ],
                  ),
                ),
                actions: [
                  TextButton(
                    onPressed: () => Navigator.pop<bool>(ctx, false),
                    child: const Text('إلغاء'),
                  ),
                  ElevatedButton(
                    onPressed:
                        !stale &&
                            reasonController.text.trim().isNotEmpty &&
                            (!hasLegacyDiscount || legacyAcknowledged) &&
                            (overlappingDiscounts.isEmpty ||
                                overlapAcknowledged)
                        ? () => Navigator.pop<bool>(ctx, true)
                        : null,
                    style: ElevatedButton.styleFrom(
                      backgroundColor: Colors.green,
                    ),
                    child: const Text('تطبيق الخصم'),
                  ),
                ],
              ),
            );
          },
        ),
      ),
    );

    if (confirmed != true) {
      // تأجيل التخلص حتى تنتهي حركة إغلاق الحوار فلا يُبنى الحقل بعدها
      WidgetsBinding.instance.addPostFrameCallback((_) {
        amountController.dispose();
        reasonController.dispose();
      });
      return;
    }

    final amountStr = amountController.text.replaceAll(RegExp('[^0-9]'), '');
    final discountReason = reasonController.text.trim();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      amountController.dispose();
      reasonController.dispose();
    });
    final amount = int.tryParse(amountStr) ?? 0;
    if (amount <= 0) {
      RootSaveNotifications.instance.showMessageOnce(
        eventId: '$saveEventId:invalid_amount',
        message: '⚠️ المبلغ غير صالح',
        backgroundColor: Colors.red,
      );
      return;
    }

    if (amount > maxAllowed) {
      RootSaveNotifications.instance.showMessageOnce(
        eventId: '$saveEventId:over_cap',
        message:
            '⚠️ مبلغ الخصم يتجاوز الحد المسموح (${_currencyFmt.format(maxAllowed)}) — '
            'يبقى ريال واحد على الأقل لكل ليلة ولا يتجاوز المتبقي',
        backgroundColor: Colors.red,
      );
      return;
    }

    try {
      // خصم الدفع عبر خدمة التسوية: تعديل مؤرخ total بحرّاسها
      // وتدقيق قبل/بعد، لا كتابة في bookings.discount ولا مسار خاص.
      await GuestPriceAdjustmentService(database).addSettlementDiscount(
        bookingId: booking.id,
        amount: amount,
        reason: discountReason,
        appliedBy: currentUser.username,
        expectedHotelDayKey: previewHotelDayKey,
        overlapAcknowledged: overlapAcknowledged,
        legacyAcknowledged: legacyAcknowledged,
      );

      // ✅ تسجيل تغيير المزامنة + push فوري
      if (mounted) {
        markDataChanged();
      }
      unawaited(
        syncManager
            .pushLocalChanges()
            .then((pushedCount) {
              dlog(
                () =>
                    '📤 [DiscountNights] push to Appwrite: '
                    '${pushedCount > 0 ? "success ($pushedCount)" : "deferred"}',
              );
            })
            .catchError((Object e) {
              dlog(() => '⚠️ [DiscountNights] push failed: $e');
            }),
      );

      RootSaveNotifications.instance.showMessageOnce(
        eventId: saveEventId,
        message:
            '✅ تم خصم ${_currencyFmt.format(amount)} من الليالي الفعلية. '
            'المتبقي الجديد: ${_currencyFmt.format(summary.remainingAmount - amount)}',
        backgroundColor: Colors.green,
      );
    } catch (e) {
      dlog(() => '❌ خطأ في تطبيق الخصم: $e');
      RootSaveNotifications.instance.showMessageOnce(
        eventId: '$saveEventId:error',
        message: 'فشل تطبيق الخصم: $e',
        backgroundColor: Colors.red,
      );
    }
  }

  /// صف معلومات مدمج للـ dialog
  Widget _infoRow(String label, String value) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Text(label, style: const TextStyle(fontSize: 12)),
          Text(
            value,
            style: const TextStyle(fontSize: 12, fontWeight: FontWeight.bold),
          ),
        ],
      ),
    );
  }

  /// معالجة المغادرة العادية
  Future<void> _processCheckout({DateTime? selectedCheckout}) async {
    if (!_tryBeginSaveOperation()) {
      return;
    }
    try {
      await _processCheckoutInner(selectedCheckout: selectedCheckout);
    } finally {
      _endSaveOperation();
    }
  }

  Future<void> _processCheckoutInner({DateTime? selectedCheckout}) async {
    // ✅ P1 (double-checkout، منطق refactor/performance-fixes-v2): قفل
    // تشغيلي + حرس حالة حية — يمنع تسجيل المغادرة مرتين (إعادة الضغط
    // تستبدل actualCheckout بوقت أحدث فتمدد الليالي وتضخّم الفاتورة).
    // القراءة الحتمية في BookingsRepository.update تحمي كطبقة أخيرة.
    if (_checkoutOperationInFlight) {
      dlog(() => '🛡️ [Checkout] عملية مغادرة جارية — تجاهل الطلب المكرر');
      return;
    }
    _checkoutOperationInFlight = true;
    // التقاط المسار والهوية والخدمات قبل أي await؛ النتيجة تصل
    // جذرياً مرة واحدة حتى لو فُكّت الشاشة أثناء المغادرة.
    final routeCapture = SaveRouteCapture.of(context);
    final saveEventId = RootSaveNotifications.instance.newEventId(
      'booking_payment_checkout',
    );
    final booking = widget.booking;
    final bookingsRepo = ref.read(bookingsRepoProvider);
    final database = ref.read(databaseProvider);
    final syncManager = ref.read(appwriteSyncManagerProvider);
    try {
      // إعادة فحص صلاحية المغادرة لحظة الالتزام لا فتح الحوار.
      if (!(ref.read(authProvider).currentUser?.canCheckoutBookings ?? false)) {
        throw StateError('ليست لديك صلاحية تسجيل مغادرة');
      }
      // ✅ P1: قراءة الحالة الحية من قاعدة البيانات (لا نسخة widget القديمة).
      final current = await bookingsRepo.watchOne(booking.id).first;
      if (current == null) {
        RootSaveNotifications.instance.showMessageOnce(
          eventId: '$saveEventId:not_found',
          message: 'الحجز غير موجود — ربما حُذف',
          backgroundColor: Colors.red,
          duration: const Duration(seconds: 3),
        );
        return;
      }
      if (_isAlreadyCheckedOut(current) ||
          !StatusUtils.isBookingActive(current)) {
        dlog(
          () =>
              '🛡️ [Checkout] الحجز ${booking.id} مسجل مغادرته '
              'مسبقاً (actualCheckout=${current.actualCheckout}) — رفض',
        );
        RootSaveNotifications.instance.showMessageOnce(
          eventId: '$saveEventId:already_checked_out',
          message:
              'هذا الحجز مسجل مغادرته بالفعل${_isAlreadyCheckedOut(current) ? ' بتاريخ ${current.actualCheckout!.split(' ').first}' : ''} — لا يمكن تسجيلها مرتين',
          backgroundColor: Colors.orange.shade900,
        );
        return;
      }

      final checkin = DateTime.tryParse(booking.checkinDate) ?? DateTime.now();
      // لحظة المغادرة المختارة تُقيَّد عند الالتزام أيضاً: بعد الدخول
      // بدقيقة على الأقل ولا مستقبل. الدائن حتى اليوم الحالي.
      final creditAsOf = HotelTimezone.now();
      final checkoutMoment = selectedCheckout == null
          ? creditAsOf
          : CheckoutMoment.clamp(
              selected: selectedCheckout,
              checkin: checkin,
              now: creditAsOf,
            );
      final nowIso = CheckoutMoment.toStoredIso(checkoutMoment);
      final actualNights = CheckoutMoment.nights(
        checkin: checkin,
        selected: checkoutMoment,
      );
      // ✅ تسجيل المغادرة وتحديث إشغال الغرف في معاملة واحدة. لا نفرض
      // «شاغرة» هنا (منطق refactor/performance-fixes-v2)؛ فقد يكون هناك
      // حجز نشط آخر للغرفة نفسها فتبقى محجوزة، وإلا تصبح شاغرة.
      // المغادرة + ردّ أي رصيد دائن نقداً في معاملة واحدة (لا ردّ مزدوج).
      final checkoutResult =
          await CheckoutRefundService(
            database,
          ).completeCheckoutWithCreditRefund(
            bookingId: booking.id,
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
      }

      // ✅ رفع التغييرات إلى Appwrite Cloud فوراً (push-only بدون pull)
      // هذا يضمن عدم حدوث سحب تلقائي بعد الرفع، وبالتالي تجنّب تعارض
      // البيانات عند تسجيل المغادرة. الـ outbox subscription في
      // AppwriteSyncManager يستخدم sync(pull: false) تلقائياً، لكن هذا
      // الاستدعاء الصريح يضمن الرفع الفوري بدون انتظار debounce الافتراضي.
      unawaited(
        syncManager
            .pushLocalChanges()
            .then((pushedCount) {
              dlog(
                () =>
                    '📤 [Checkout] push-only to Appwrite Cloud: '
                    '${pushedCount > 0 ? "success ($pushedCount records)" : "deferred (will retry via outbox)"}',
              );
            })
            .catchError((Object e) {
              dlog(
                () =>
                    '⚠️ [Checkout] push to Appwrite Cloud failed: $e — '
                    'سيتم إعادة المحاولة تلقائياً عبر outbox',
              );
              // ✅ Fix: لا نُفشل المغادرة بسبب فشل push — البيانات المحلية
              // صحيحة، والـ outbox سيُعيد الرفع تلقائياً.
            }),
      );

      RootSaveNotifications.instance.showMessageOnce(
        eventId: saveEventId,
        message: checkoutResult.refundAmount > 0
            ? 'تم تسجيل المغادرة وتحرير الغرفة — رُدّ رصيد دائن '
                  '${_currencyFmt.format(checkoutResult.refundAmount)} نقداً'
            : 'تم تسجيل المغادرة بنجاح وتحرير الغرفة',
        backgroundColor: Colors.green,
        duration: const Duration(seconds: 3),
      );
      routeCapture.popIfCurrent();
    } catch (e) {
      dlog(() => '❌ خطأ في تسجيل المغادرة: $e');
      RootSaveNotifications.instance.showMessageOnce(
        eventId: '$saveEventId:error',
        message: 'فشل تسجيل المغادرة: $e',
        backgroundColor: Colors.red.shade900,
        duration: const Duration(seconds: 3),
      );
    } finally {
      // ✅ P1: تحرير القفل التشغيلي في كل المسارات (نجاح/فشل/رفض).
      _checkoutOperationInFlight = false;
    }
  }

  /// نافذة تأكيد إلغاء دفعة اليوم الفندقي فقط (بدون تسجيل خروج)
  /// تستخدم عندما يخرج النزيل قبل بداية اليوم الفندقي الجديد وينسى العامل
  /// تسجيل خروجه فيتم احتساب يوم إضافي بالخطأ
  void _showCancelTodayPaymentDialog(BookingPaymentSummary summary) {
    if (_saveOperationBusy) {
      return;
    }
    // ✅ دفاع عميق: إلغاء الدفعات للمدير والمشرف فقط
    final currentUser = ref.read(authProvider).currentUser;
    if (!(currentUser?.canVoidPayments ?? false)) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('⚠️ إلغاء الدفعات متاح للمدير والمشرف فقط'),
          backgroundColor: Colors.red,
        ),
      );
      return;
    }

    final paymentsRepo = ref.read(paymentsRepoProvider);
    var hotelDay = HotelTimeEngine.getHotelDayKey();

    // عرض نافذة التأكيد مع تفاصيل الدفعات
    unawaited(
      showDialog<void>(
        context: context,
        builder: (context) => StreamBuilder<String>(
          stream: HotelDayTicker.instance.dayChanges,
          builder: (context, daySnap) {
            final stale = hotelDay != HotelDayTicker.instance.currentDayKey;
            return StatefulBuilder(
              builder: (context, setDialogState) => FutureBuilder<List<db.Payment>>(
                future: paymentsRepo.paymentsByBooking(widget.booking.id).first,
                builder: (context, snapshot) {
                  if (!snapshot.hasData) {
                    return const AlertDialog(
                      content: Center(child: CircularProgressIndicator()),
                    );
                  }

                  final allPayments = snapshot.data ?? [];
                  // مسند موحّد بسياق الحجز: لا إلغاء جماعي لملغاة بعلامة
                  // أو رد مغادرة حجز نشط أو معلّقة.
                  final todayPayments = paymentsForHotelDay(
                    allPayments,
                    hotelDay,
                    bookings: [widget.booking],
                  );

                  if (todayPayments.isEmpty) {
                    return AlertDialog(
                      title: const Row(
                        children: [
                          Icon(Icons.info_outline, color: Colors.blue),
                          SizedBox(width: 8),
                          Text('لا توجد دفعات اليوم'),
                        ],
                      ),
                      content: const Text(
                        'لا توجد مدفوعات مسجلة في اليوم الفندقي الحالي لإلغائها.',
                      ),
                      actions: [
                        TextButton(
                          onPressed: () => Navigator.pop(context),
                          child: const Text('إغلاق'),
                        ),
                      ],
                    );
                  }

                  final todayTotal = todayPayments.fold<double>(
                    0,
                    (s, p) => s + p.amount,
                  );

                  return AlertDialog(
                    title: const Row(
                      children: [
                        Icon(Icons.remove_circle_outline, color: Colors.red),
                        SizedBox(width: 8),
                        Text('إلغاء دفعة اليوم الفندقي'),
                      ],
                    ),
                    content: SingleChildScrollView(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          HotelDayCrossingBanner(
                            previewHotelDayKey: hotelDay,
                            onRepreview: () => setDialogState(
                              () => hotelDay =
                                  HotelDayTicker.instance.currentDayKey,
                            ),
                          ),
                          Container(
                            padding: const EdgeInsets.all(12),
                            decoration: BoxDecoration(
                              color: Colors.red.shade50,
                              borderRadius: BorderRadius.circular(8),
                              border: Border.all(color: Colors.red.shade200),
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  'اليوم الفندقي: $hotelDay',
                                  style: const TextStyle(
                                    fontWeight: FontWeight.bold,
                                    fontSize: 13,
                                  ),
                                ),
                                const SizedBox(height: 8),
                                Text(
                                  'عدد المدفوعات المراد إلغاؤها: ${todayPayments.length}',
                                  style: const TextStyle(fontSize: 13),
                                ),
                                const SizedBox(height: 4),
                                Text(
                                  'إجمالي المبلغ المراد إلغاؤه: ${_currencyFmt.format(todayTotal)}',
                                  style: const TextStyle(
                                    fontWeight: FontWeight.bold,
                                    fontSize: 14,
                                    color: Colors.red,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          const SizedBox(height: 12),
                          const Text(
                            '⚠️ سيتم حذف دفعات اليوم الفندقي فقط. سجل خروج النزيل منفصل عبر زر "تسجيل المغادرة".',
                            style: TextStyle(fontSize: 12, color: Colors.grey),
                          ),
                          const SizedBox(height: 12),
                          const Text(
                            'تفاصيل المدفوعات المراد إلغاؤها:',
                            style: TextStyle(
                              fontWeight: FontWeight.bold,
                              fontSize: 12,
                            ),
                          ),
                          const SizedBox(height: 8),
                          ...todayPayments.map(
                            (p) => Padding(
                              padding: const EdgeInsets.symmetric(vertical: 2),
                              child: Row(
                                mainAxisAlignment:
                                    MainAxisAlignment.spaceBetween,
                                children: [
                                  Expanded(
                                    child: Text(
                                      p.notes ?? p.paymentMethod,
                                      style: const TextStyle(fontSize: 11),
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                  ),
                                  Text(
                                    _currencyFmt.format(p.amount),
                                    style: const TextStyle(
                                      fontWeight: FontWeight.bold,
                                      fontSize: 11,
                                      color: Colors.red,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                    actions: [
                      TextButton(
                        onPressed: () => Navigator.pop(context),
                        child: const Text('إلغاء'),
                      ),
                      ElevatedButton.icon(
                        onPressed: stale
                            ? null
                            : () {
                                Navigator.pop(context);
                                unawaited(
                                  _processCancelTodayPayments(todayPayments),
                                );
                              },
                        icon: const Icon(Icons.check_circle, size: 18),
                        label: const Text('تأكيد إلغاء الدفعات'),
                        style: ElevatedButton.styleFrom(
                          backgroundColor: Colors.red,
                        ),
                      ),
                    ],
                  );
                },
              ),
            );
          },
        ),
      ),
    );
  }

  /// معالجة إلغاء دفعات اليوم الفندقي فقط (بدون تسجيل خروج أو تحرير غرفة)
  /// paymentsRepo.delete صار يؤدي void (isVoided + voidedBy/voidReason) —
  /// لا tombstone — والدفعة الملغاة تبقى قابلة للتدقيق وتُستثنى من الأرصدة.
  Future<void> _processCancelTodayPayments(
    List<db.Payment> paymentsToCancel,
  ) async {
    if (!_tryBeginSaveOperation()) {
      return;
    }
    try {
      await _processCancelTodayPaymentsInner(paymentsToCancel);
    } finally {
      _endSaveOperation();
    }
  }

  Future<void> _processCancelTodayPaymentsInner(
    List<db.Payment> paymentsToCancel,
  ) async {
    // التقاط الهوية والخدمات قبل أي await؛ النتيجة تصل جذرياً مرة
    // واحدة حتى لو فُكّت الشاشة أثناء الإلغاء.
    final saveEventId = RootSaveNotifications.instance.newEventId(
      'booking_payment_cancel_today',
    );
    final paymentsRepo = ref.read(paymentsRepoProvider);
    final canVoidPayments =
        ref.read(authProvider).currentUser?.canVoidPayments ?? false;
    try {
      // ✅ دفاع عميق: إلغاء الدفعات للمدير والمشرف فقط
      if (!canVoidPayments) {
        throw StateError('إلغاء الدفعات متاح للمدير والمشرف فقط');
      }

      // إلغاء دفعة اليوم المحتسبة بالخطأ عبر مسار void (لا حذف) —
      // voidedBy يُحلّ من المستخدم الحالي داخل الـ repository.
      var cancelledCount = 0;
      for (final p in paymentsToCancel) {
        // خدمة الإلغاء ترفض دفعات يوم سابق (عبور أثناء الحوار)
        // وتعيد false — لا نجاح كاذب: نعدّ الفعلي فقط.
        final cancelled = await paymentsRepo.delete(
          p.id,
          voidReason: 'دفعة يوم فندقي محتسبة بالخطأ',
        );
        if (cancelled > 0) cancelledCount++;
      }

      // ✅ تسجيل تغيير المزامنة (نفس النمط الموجود في _processCheckout)
      if (mounted) {
        markDataChanged();
      }

      final allCancelled = cancelledCount == paymentsToCancel.length;
      RootSaveNotifications.instance.showMessageOnce(
        eventId: saveEventId,
        message: allCancelled
            ? 'تم إلغاء $cancelledCount دفعة بنجاح'
            : cancelledCount == 0
            ? 'لم تُلغَ أي دفعة — ربما عبر اليوم الفندقي أو أُلغيت '
                  'مسبقاً؛ حدّث القائمة وحاول مجدداً'
            : 'أُلغي $cancelledCount من ${paymentsToCancel.length} '
                  'دفعة فقط — الباقي لم يُلغَ (عبور يوم أو إلغاء سابق)',
        backgroundColor: allCancelled ? Colors.green : Colors.orange.shade900,
        duration: const Duration(seconds: 3),
      );
    } catch (e) {
      dlog(() => '❌ خطأ في إلغاء دفعات اليوم: $e');
      RootSaveNotifications.instance.showMessageOnce(
        eventId: '$saveEventId:error',
        message: 'فشل إلغاء الدفعات: $e',
        backgroundColor: Colors.red.shade900,
        duration: const Duration(seconds: 3),
      );
    }
  }

  void _sendAccountStatement(BookingPaymentSummary summary) {
    if (_currentGuestPhone.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('لا يوجد رقم هاتف للعميل'),
          backgroundColor: Colors.red,
        ),
      );
      return;
    }

    final messagePreview = _buildAccountStatementMessage(summary);

    unawaited(
      showDialog<void>(
        context: context,
        builder: (dialogContext) => StatefulBuilder(
          builder: (context, setDialogState) => AlertDialog(
            title: const Row(
              children: [
                Icon(Icons.receipt_long, color: Colors.orange),
                SizedBox(width: 8),
                Expanded(
                  child: Text(
                    'إرسال كشف حساب',
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ],
            ),
            content: SizedBox(
              width: double.maxFinite,
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    // ═════════════════════════════════════════════════════════
                    //  1) بطاقة معلومات العميل والإقامة
                    // ═════════════════════════════════════════════════════════
                    Container(
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: Colors.orange.shade50,
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(color: Colors.orange.shade200),
                      ),
                      child: Column(
                        children: [
                          _buildStatementPreviewRow(
                            'العميل',
                            widget.booking.guestName,
                          ),
                          _buildStatementPreviewRow(
                            'الغرفة',
                            widget.booking.roomNumber,
                          ),
                          _buildStatementPreviewRow(
                            'الهاتف',
                            _currentGuestPhone,
                          ),
                          _buildStatementPreviewRow(
                            'الإجمالي',
                            '${CurrencyFormatter.formatAmount(summary.totalAmount)} ريال',
                          ),
                          _buildStatementPreviewRow(
                            'المدفوع',
                            '${CurrencyFormatter.formatAmount(summary.paidAmount)} ريال',
                            valueColor: Colors.green,
                          ),
                          _buildStatementPreviewRow(
                            'المتبقي',
                            '${CurrencyFormatter.formatAmount(summary.remainingAmount)} ريال',
                            valueColor: summary.remainingAmount > 0
                                ? Colors.red
                                : Colors.green,
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 12),

                    // ═════════════════════════════════════════════════════════
                    //  2) جدول المدفوعات المفصّل (تواريخ + مبالغ) — مرئي افتراضياً
                    // ═════════════════════════════════════════════════════════
                    _buildDialogPaymentsTable(summary),

                    const SizedBox(height: 12),

                    // ═════════════════════════════════════════════════════════
                    //  3) زر معاينة رسالة WhatsApp
                    // ═════════════════════════════════════════════════════════
                    OutlinedButton.icon(
                      onPressed: () {
                        setDialogState(() {
                          _showFullPreview = !_showFullPreview;
                        });
                      },
                      icon: Icon(
                        _showFullPreview
                            ? Icons.visibility_off
                            : Icons.visibility,
                        size: 16,
                      ),
                      label: Text(
                        _showFullPreview
                            ? 'إخفاء المعاينة'
                            : 'معاينة رسالة WhatsApp',
                        style: const TextStyle(fontSize: 13),
                      ),
                      style: OutlinedButton.styleFrom(
                        foregroundColor: Colors.teal,
                        side: const BorderSide(color: Colors.teal),
                        padding: const EdgeInsets.symmetric(vertical: 6),
                      ),
                    ),

                    // معاينة الرسالة الكاملة
                    if (_showFullPreview) ...[
                      const SizedBox(height: 8),
                      Container(
                        constraints: const BoxConstraints(maxHeight: 260),
                        padding: const EdgeInsets.all(10),
                        decoration: BoxDecoration(
                          color: const Color(0xFFE8F5E9),
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(color: Colors.green.shade300),
                        ),
                        child: SingleChildScrollView(
                          child: SelectableText(
                            messagePreview,
                            style: const TextStyle(
                              fontSize: 12,
                              height: 1.6,
                              fontFamily: 'Courier',
                            ),
                            textAlign: TextAlign.right,
                          ),
                        ),
                      ),
                      const SizedBox(height: 4),
                      Align(
                        alignment: Alignment.centerLeft,
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              '${messagePreview.length}/1000 حرف',
                              style: TextStyle(
                                fontSize: 10,
                                fontWeight: FontWeight.bold,
                                color: messagePreview.length > 1000
                                    ? Colors.red
                                    : messagePreview.length > 900
                                    ? Colors.orange
                                    : Colors.grey.shade600,
                              ),
                            ),
                            if (messagePreview.length > 1000)
                              const Padding(
                                padding: EdgeInsets.only(right: 6),
                                child: Icon(
                                  Icons.warning,
                                  size: 12,
                                  color: Colors.red,
                                ),
                              ),
                          ],
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
            // Wrap prevents the three actions from overflowing on narrow phones.
            actions: [
              Wrap(
                alignment: WrapAlignment.end,
                spacing: 8,
                runSpacing: 4,
                children: [
                  TextButton(
                    onPressed: () => Navigator.pop(context),
                    child: const Text('إلغاء'),
                  ),
                  // ✅ مشاركة كنص WhatsApp
                  FilledButton.tonalIcon(
                    onPressed: () {
                      Navigator.pop(context);
                      unawaited(_sendStatementViaWhatsAppText(summary));
                    },
                    icon: const Icon(Icons.chat, size: 18),
                    label: const Text('إرسال كنص'),
                    style: FilledButton.styleFrom(
                      backgroundColor: Colors.green.shade100,
                    ),
                  ),
                  // ✅ مشاركة PDF عبر Share sheet
                  FilledButton.icon(
                    onPressed: () {
                      Navigator.pop(context);
                      unawaited(_sendStatementViaPdf(summary));
                    },
                    icon: const Icon(Icons.share, size: 18),
                    label: const Text('مشاركة PDF'),
                    style: FilledButton.styleFrom(
                      backgroundColor: Colors.orange,
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// ════════════════════════════════════════════════════════════════════
  ///  جدول المدفوعات المفصّل داخل نافذة الحوار
  ///  يعرض: التسلسل، التاريخ الكامل، طريقة الدفع، المبلغ، الحالة
  /// ════════════════════════════════════════════════════════════════════
  Widget _buildDialogPaymentsTable(BookingPaymentSummary summary) {
    // حالة عدم وجود دفعات
    if (summary.payments.isEmpty) {
      return Container(
        key: const ValueKey('payments_section'),
        width: double.infinity,
        padding: const EdgeInsets.symmetric(vertical: 14, horizontal: 12),
        decoration: BoxDecoration(
          color: Colors.grey.shade100,
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: Colors.grey.shade300),
        ),
        child: Row(
          children: [
            Icon(Icons.info_outline, size: 18, color: Colors.grey.shade600),
            const SizedBox(width: 8),
            const Text(
              'لا توجد دفعات مسجّلة بعد',
              style: TextStyle(fontSize: 13, color: Colors.grey),
            ),
          ],
        ),
      );
    }

    // ترتيب الدفعات حسب التاريخ تصاعدياً (الأقدم أولاً)
    final sortedPayments = List<Payment>.from(summary.payments)
      ..sort((a, b) => a.paymentDate.compareTo(b.paymentDate));

    return Column(
      key: const ValueKey('payments_section'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // عنوان القسم
        Row(
          children: [
            Container(
              width: 4,
              height: 14,
              decoration: BoxDecoration(
                color: Colors.teal,
                borderRadius: BorderRadius.circular(2),
              ),
            ),
            const SizedBox(width: 6),
            Text(
              'سجل المدفوعات المفصّل (${sortedPayments.length} ${sortedPayments.length == 1 ? "دفعة" : "دفعة"})',
              style: const TextStyle(
                fontWeight: FontWeight.bold,
                fontSize: 13,
                color: Colors.teal,
              ),
            ),
          ],
        ),
        const SizedBox(height: 6),
        // الجدول
        DecoratedBox(
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: Colors.grey.shade300),
          ),
          child: Column(
            children: [
              // رأس الجدول
              Container(
                padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 8),
                decoration: BoxDecoration(
                  color: Colors.teal.shade700,
                  borderRadius: const BorderRadius.only(
                    topRight: Radius.circular(7),
                    topLeft: Radius.circular(7),
                  ),
                ),
                child: const Row(
                  children: [
                    Expanded(
                      child: Text(
                        '#',
                        textAlign: TextAlign.center,
                        style: _tableHeaderStyle,
                      ),
                    ),
                    Expanded(
                      flex: 3,
                      child: Text(
                        'التاريخ',
                        textAlign: TextAlign.center,
                        style: _tableHeaderStyle,
                      ),
                    ),
                    Expanded(
                      flex: 2,
                      child: Text(
                        'طريقة الدفع',
                        textAlign: TextAlign.center,
                        style: _tableHeaderStyle,
                      ),
                    ),
                    Expanded(
                      flex: 2,
                      child: Text(
                        'المبلغ',
                        textAlign: TextAlign.center,
                        style: _tableHeaderStyle,
                      ),
                    ),
                  ],
                ),
              ),
              // صفوف الدفعات
              ...sortedPayments.asMap().entries.map((entry) {
                final i = entry.key + 1;
                final p = entry.value;
                final isLast = entry.key == sortedPayments.length - 1;
                final rowColor = entry.key.isEven
                    ? Colors.white
                    : Colors.grey.shade50;
                final dateStr = DateFormat('yyyy/MM/dd').format(p.paymentDate);
                final timeStr = DateFormat('HH:mm').format(p.paymentDate);
                return Container(
                  padding: const EdgeInsets.symmetric(
                    vertical: 8,
                    horizontal: 8,
                  ),
                  decoration: BoxDecoration(
                    color: rowColor,
                    border: isLast
                        ? null
                        : Border(
                            bottom: BorderSide(color: Colors.grey.shade200),
                          ),
                  ),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          '$i',
                          textAlign: TextAlign.center,
                          style: const TextStyle(
                            fontSize: 11,
                            color: Colors.grey,
                          ),
                        ),
                      ),
                      Expanded(
                        flex: 3,
                        child: Column(
                          children: [
                            Text(
                              dateStr,
                              style: const TextStyle(
                                fontSize: 11,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                            Text(
                              timeStr,
                              style: TextStyle(
                                fontSize: 9,
                                color: Colors.grey.shade600,
                              ),
                            ),
                          ],
                        ),
                      ),
                      Expanded(
                        flex: 2,
                        child: Row(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            Icon(
                              p.method.icon,
                              size: 12,
                              color: p.method.color,
                            ),
                            const SizedBox(width: 3),
                            Text(
                              p.method.displayName,
                              style: const TextStyle(fontSize: 10),
                            ),
                          ],
                        ),
                      ),
                      Expanded(
                        flex: 2,
                        child: Text(
                          '${CurrencyFormatter.formatAmount(p.amount)} ريال',
                          textAlign: TextAlign.center,
                          style: const TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.bold,
                            color: Colors.green,
                          ),
                        ),
                      ),
                    ],
                  ),
                );
              }),
              // صف الإجمالي
              Container(
                padding: const EdgeInsets.symmetric(
                  vertical: 10,
                  horizontal: 8,
                ),
                decoration: BoxDecoration(
                  color: Colors.orange.shade50,
                  borderRadius: const BorderRadius.only(
                    bottomRight: Radius.circular(7),
                    bottomLeft: Radius.circular(7),
                  ),
                  border: Border(
                    top: BorderSide(color: Colors.orange.shade200),
                  ),
                ),
                child: Row(
                  children: [
                    const Expanded(child: SizedBox()),
                    const Expanded(
                      flex: 3,
                      child: Text(
                        'الإجمالي المدفوع',
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.bold,
                          color: Colors.orange,
                        ),
                      ),
                    ),
                    const Expanded(flex: 2, child: SizedBox()),
                    Expanded(
                      flex: 2,
                      child: Text(
                        '${CurrencyFormatter.formatAmount(summary.paidAmount)} ريال',
                        textAlign: TextAlign.center,
                        style: const TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.bold,
                          color: Colors.green,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  static const _tableHeaderStyle = TextStyle(
    color: Colors.white,
    fontWeight: FontWeight.bold,
    fontSize: 11,
  );

  bool _showFullPreview = false;

  /// ✅ إرسال كشف الحساب كنص عبر واتساب — يفتح واتساب مباشرة
  /// المستخدم يختار الرقم بنفسه (لا حاجة لـ API)
  Future<void> _sendStatementViaWhatsAppText(
    BookingPaymentSummary summary,
  ) async {
    final message = _buildAccountStatementMessage(summary);
    final encodedMsg = Uri.encodeComponent(message);

    // فتح واتساب مباشرة مع النص جاهزاً — المستخدم يختار جهة الاتصال
    final whatsappUrl = 'https://wa.me/?text=$encodedMsg';

    try {
      final uri = Uri.parse(whatsappUrl);
      if (await canLaunchUrl(uri)) {
        await launchUrl(uri, mode: LaunchMode.externalApplication);
      } else {
        // fallback: محاولة فتح تطبيق واتساب مباشرة
        final appUri = Uri.parse('whatsapp://send?text=$encodedMsg');
        if (await canLaunchUrl(appUri)) {
          await launchUrl(appUri, mode: LaunchMode.externalApplication);
        } else {
          if (!mounted) return;
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('تطبيق واتساب غير مثبت على الجهاز'),
              backgroundColor: Colors.red,
            ),
          );
        }
      }
    } catch (e) {
      dlog(() => '❌ booking whatsapp statement failed: $e');
      RootSaveNotifications.instance.showMessage(
        scope: 'booking_whatsapp_statement',
        message: 'تعذّر إرسال كشف الحساب — حاول مجدداً',
        backgroundColor: Colors.red,
      );
    }
  }

  /// ✅ إرسال كشف الحساب كـ PDF عبر واتساب
  /// يولّد PDF محلياً ثم يستخدم share_plus لمشاركته عبر واتساب
  Future<void> _sendStatementViaPdf(BookingPaymentSummary summary) async {
    if (!mounted) return;

    // ✅ إشعار تحميل
    final loading = LoadingSnackBar.show(
      context,
      message: 'جاري إنشاء كشف الحساب PDF...',
    );

    try {
      // 1. توليد PDF
      final checkin =
          DateTime.tryParse(widget.booking.checkinDate) ?? DateTime.now();
      final actualCheckout = widget.booking.actualCheckout != null
          ? DateTime.tryParse(widget.booking.actualCheckout!)
          : null;
      final checkout = _effectiveCheckoutDate(
        actualCheckout: actualCheckout,
        now: DateTime.now(),
      );

      final roomsRepo = ref.read(roomsRepoProvider);
      final room = await roomsRepo
          .watchByNumber(widget.booking.roomNumber)
          .first;

      final invoice = Invoice(
        invoiceNumber: 'STMT${DateTime.now().millisecondsSinceEpoch}',
        bookingId: widget.booking.localUuid,
        guestName: widget.booking.guestName,
        guestPhone: _currentGuestPhone,
        roomNumber: widget.booking.roomNumber,
        checkinDate: checkin,
        checkoutDate: checkout,
        nights: Time.nightsWithCutoff(checkin, checkout: checkout),
        roomRate: room?.price ?? 0,
        totalAmount: summary.totalAmount,
        payments: summary.payments,
        remainingAmount: summary.remainingAmount,
        generatedAt: DateTime.now(),
        grossAmount: summary.grossAmount,
        discountAmount: summary.discountAmount,
        surchargeAmount: summary.surchargeAmount,
      );

      // 2. حفظ PDF في ملف مؤقت
      final pdfBytes = await invoice.generatePdfBytes();
      final tempDir = await getTemporaryDirectory();
      // اسم النزيل مُدخل يدويًا وقد يحمل `/` أو `../`: مقطع واحد
      // داخل مجلد المؤقت حتمًا.
      final file = fileWithinDirectory(
        tempDir,
        'كشف_حساب_${widget.booking.guestName}_${widget.booking.roomNumber}.pdf',
      );
      await file.writeAsBytes(pdfBytes);

      // 3. إغلاق إشعار التحميل
      if (mounted) loading.close();

      // 4. مشاركة الملف عبر واتساب (Share sheet — المستخدم يختار واتساب)
      if (!mounted) return;
      await Share.shareXFiles(
        [XFile(file.path)],
        text:
            'كشف حساب - ${widget.booking.guestName} - غرفة ${widget.booking.roomNumber}',
        subject: 'كشف حساب - MARINA HOTEL',
      );
    } catch (e) {
      if (mounted) loading.close();
      dlog(() => '❌ statement PDF failed: $e');
      RootSaveNotifications.instance.showMessage(
        scope: 'booking_statement_pdf',
        message: 'تعذّر إنشاء كشف الحساب PDF — حاول مجدداً',
        backgroundColor: Colors.red,
      );
    }
  }

  /// بناء رسالة كشف حساب مفصّلة (تتضمن تواريخ ومبالغ جميع الدفعات)
  /// الحد الأقصى 1000 حرف ليتوافق مع WhatsApp
  String _buildAccountStatementMessage(BookingPaymentSummary summary) {
    final b = widget.booking;
    final checkin = b.checkinDate.split(' ').first;
    final checkout = b.checkoutDate?.split(' ').first ?? 'لم يحدد';
    final actualCheckout = b.actualCheckout?.split(' ').first;
    final nights = b.calculatedNights;
    final total = summary.totalAmount;
    final paid = summary.paidAmount;
    final remaining = summary.remainingAmount;

    final buf = StringBuffer();

    // رأس الكشف
    buf.writeln('كشف حساب - MARINA HOTEL');
    buf.writeln('━━━━━━━━━━━');

    // بيانات العميل والإقامة (مضغوطة)
    buf.writeln('العميل: ${b.guestName}');
    buf.write('الغرفة: ${b.roomNumber} | $nights ليلة');
    buf.writeln(' | الوصول: $checkin');
    buf.writeln('المغادرة: ${actualCheckout ?? checkout}');

    // الملخص المالي
    buf.writeln('━━━━━━━━━━━');
    buf.writeln('الإجمالي: ${CurrencyFormatter.formatAmount(total)} ريال');
    if (b.discount > 0) {
      final dType = b.discountType == 'per_night' ? '/ليلة' : '';
      buf.writeln(
        'الخصم: -${CurrencyFormatter.formatAmount(b.discount)} ريال$dType',
      );
    }
    buf.writeln('المدفوع: ${CurrencyFormatter.formatAmount(paid)} ريال');
    buf.writeln('المتبقي: ${CurrencyFormatter.formatAmount(remaining)} ريال');
    buf.writeln(remaining <= 0 ? 'الحالة: مكتمل ✓' : 'الحالة: دفع جزئي');

    // ═══════════════════════════════════════════════════════════════════
    //  سجل المدفوعات المفصّل — لكل دفعة: التاريخ الكامل + الوقت + المبلغ + الطريقة
    // ═══════════════════════════════════════════════════════════════════
    if (summary.payments.isNotEmpty) {
      // ترتيب الدفعات حسب التاريخ تصاعدياً (الأقدم أولاً)
      final sortedPayments = List<Payment>.from(summary.payments)
        ..sort((a, b) => a.paymentDate.compareTo(b.paymentDate));

      buf.writeln('━━━━━━━━━━━');
      buf.writeln('سجل المدفوعات المفصّل (${sortedPayments.length}):');

      for (int i = 0; i < sortedPayments.length; i++) {
        final p = sortedPayments[i];
        // التاريخ الكامل + الوقت
        final pDate = DateFormat('yyyy/MM/dd').format(p.paymentDate);
        final pTime = DateFormat('HH:mm').format(p.paymentDate);
        final methodAr = _mapPaymentMethodToAr(p.method);
        final amountStr = CurrencyFormatter.formatAmount(p.amount);

        // سطر مفصّل لكل دفعة
        buf.writeln('${i + 1}. $amountStr ريال | $methodAr | $pDate $pTime');

        // إيقاف إذا اقتربنا من الحد الأقصى
        if (buf.length > 950) {
          final remaining2 = sortedPayments.length - i - 1;
          if (remaining2 > 0) {
            buf.writeln('+ $remaining2 دفعات أخرى...');
          }
          break;
        }
      }

      // سطر إجمالي المدفوع
      if (buf.length < 970) {
        buf.writeln(
          'إجمالي المدفوع: ${CurrencyFormatter.formatAmount(paid)} ريال',
        );
      }
    }

    // ديون إن وجدت
    if (_debtAmount > 0 && buf.length < 960) {
      buf.writeln('━━━━━━━━━━━');
      buf.writeln(
        'ديون سابقة: ${CurrencyFormatter.formatAmount(_debtAmount)} ريال',
      );
    }

    // تذييل مختصر
    if (buf.length < 980) {
      buf.writeln('━━━━━━━━━━━');
      buf.write('مارينا هوتل | 9677734587456');
    }

    final msg = buf.toString();
    // ضمان عدم تجاوز 1000 حرف
    if (msg.length > 1000) {
      return '${msg.substring(0, 997)}...';
    }
    return msg;
  }

  /// تحويل طريقة الدفع من enum إلى عربي
  String _mapPaymentMethodToAr(PaymentMethod method) {
    switch (method) {
      case PaymentMethod.cash:
        return 'نقدي';
      case PaymentMethod.card:
        return 'بطاقة ائتمانية';
      case PaymentMethod.transfer:
        return 'تحويل بنكي';
      case PaymentMethod.check:
        return 'شيك';
      case PaymentMethod.installment:
        return 'تقسيط';
    }
  }

  Widget _buildStatementPreviewRow(
    String label,
    String value, {
    Color? valueColor,
  }) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Text(label, style: const TextStyle(color: Colors.grey, fontSize: 13)),
          Flexible(
            child: Text(
              value,
              style: TextStyle(
                fontWeight: FontWeight.bold,
                color: valueColor,
                fontSize: 13,
              ),
              textAlign: TextAlign.end,
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _performSendAccountStatement(
    BookingPaymentSummary summary,
  ) async {
    final whatsappService = ref.read(whatsappServiceProvider);
    final message = _buildAccountStatementMessage(summary);

    // إظهار مؤشر التحميل
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Row(
            children: [
              SizedBox(
                width: 18,
                height: 18,
                child: CircularProgressIndicator(
                  strokeWidth: 2,
                  color: Colors.white,
                ),
              ),
              SizedBox(width: 12),
              Text('جاري إرسال كشف الحساب...'),
            ],
          ),
          // ✅ يبقى ظاهراً حتى تنتهي عملية الإرسال ثم يُستبدل بالنتيجة
          duration: Duration(minutes: 5),
          backgroundColor: Colors.orange,
        ),
      );
    }

    try {
      final cleanedPhone = _cleanAndFormatPhone(_currentGuestPhone);
      final result = await whatsappService.sendMessage(
        phoneE164: cleanedPhone,
        message: message,
      );
      final success = result.success;

      if (mounted) {
        ScaffoldMessenger.of(context).hideCurrentSnackBar();
        if (result.quotaMessage != null) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Row(
                children: [
                  const Icon(Icons.warning, color: Colors.white),
                  const SizedBox(width: 8),
                  Text(result.quotaMessage!),
                ],
              ),
              backgroundColor: Colors.orange,
            ),
          );
        } else {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Row(
                children: [
                  Icon(
                    success ? Icons.check_circle : Icons.error,
                    color: Colors.white,
                  ),
                  const SizedBox(width: 8),
                  Text(
                    success
                        ? 'تم إرسال كشف الحساب إلى ${widget.booking.guestName} بنجاح'
                        : 'فشل في إرسال كشف الحساب — تحقق من إعدادات الواتساب',
                  ),
                ],
              ),
              backgroundColor: success ? Colors.green : Colors.red,
            ),
          );
        }
      }
    } catch (e) {
      dlog(() => '❌ booking whatsapp send failed: $e');
      RootSaveNotifications.instance.showMessage(
        scope: 'booking_whatsapp_send',
        message: 'تعذّر إرسال رسالة واتساب — حاول مجدداً',
        backgroundColor: Colors.red,
      );
    }
  }

  Future<void> _sendPaymentReminder(BookingPaymentSummary summary) async {
    if (_currentGuestPhone.isEmpty) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('لا يوجد رقم هاتف للعميل')));
      return;
    }

    final whatsappService = ref.read(whatsappServiceProvider);

    // بناء رسالة تذكير بسيطة
    String reminder = 'عزيزي ${widget.booking.guestName}\n';
    reminder += 'تذكير بالمبلغ المتبقي\n';
    reminder += 'رقم الغرفة: ${widget.booking.roomNumber}\n';
    reminder +=
        'المبلغ الإجمالي: ${_currencyFmt.format(summary.totalAmount)}\n';
    reminder += 'المبلغ المدفوع: ${_currencyFmt.format(summary.paidAmount)}\n';
    reminder +=
        'المبلغ المتبقي: ${_currencyFmt.format(summary.remainingAmount)}\n\n';
    reminder += 'نرجو منكم تسديد المبلغ المتبقي في أقرب وقت ممكن\n\n';
    reminder += 'شكراً لتعاونكم معنا\n';
    reminder += 'للاستفسار: 9677734587456';

    try {
      final cleanedPhone = _cleanAndFormatPhone(_currentGuestPhone);
      final result = await whatsappService.sendMessage(
        phoneE164: cleanedPhone,
        message: reminder,
      );

      if (mounted) {
        if (result.quotaMessage != null) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(result.quotaMessage!),
              backgroundColor: Colors.orange,
            ),
          );
        } else if (result.success) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('تم إرسال تذكير الدفع للعميل بنجاح'),
              backgroundColor: Colors.green,
            ),
          );
        } else {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('فشل في إرسال تذكير الدفع'),
              backgroundColor: Colors.red,
            ),
          );
        }
      }
    } catch (e) {
      dlog(() => '❌ payment reminder failed: $e');
      RootSaveNotifications.instance.showMessage(
        scope: 'booking_payment_reminder',
        message: 'تعذّر إرسال تذكير الدفع — حاول مجدداً',
        backgroundColor: Colors.red,
      );
    }
  }

  /// نافذة حوار تمديد الإقامة
  void _showExtendStayDialog() {
    if (_saveOperationBusy) {
      return;
    }
    final nightsController = TextEditingController(text: '1');
    final notesController = TextEditingController();

    // ✅ استبدال StreamBuilder بـ ref.read (قيمة واحدة، لا stream)
    final room = ref
        .read(liveRoomByNumberProvider(widget.booking.roomNumber))
        .valueOrNull;
    final double roomRate = room?.price ?? 0;

    unawaited(
      showDialog<void>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Row(
            children: [
              Icon(Icons.add_circle_outline, color: Colors.blue),
              SizedBox(width: 8),
              Text('تمديد الإقامة'),
            ],
          ),
          content: StatefulBuilder(
            builder: (context, setState) {
              final nights = int.tryParse(nightsController.text) ?? 1;
              final totalCost = nights * roomRate;

              return Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: Colors.blue.shade50,
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Column(
                      children: [
                        Text('سعر الليلة: ${_currencyFmt.format(roomRate)}'),
                        Text('عدد الليالي: $nights'),
                        Text(
                          'التكلفة الإجمالية: ${_currencyFmt.format(totalCost)}',
                          style: const TextStyle(fontWeight: FontWeight.bold),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 16),
                  TextField(
                    controller: nightsController,
                    keyboardType: TextInputType.number,
                    inputFormatters: const [englishIntegerInputFormatter],
                    decoration: const InputDecoration(
                      labelText: 'عدد الليالي الإضافية',
                      border: OutlineInputBorder(),
                    ),
                    onChanged: (value) {
                      setState(() {}); // لتحديث التكلفة
                    },
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: notesController,
                    decoration: const InputDecoration(
                      labelText: 'ملاحظات',
                      border: OutlineInputBorder(),
                    ),
                  ),
                ],
              );
            },
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('إلغاء'),
            ),
            ElevatedButton(
              onPressed: () {
                Navigator.pop(context);
                unawaited(
                  _processExtendStay(
                    int.tryParse(nightsController.text) ?? 1,
                    roomRate,
                    notesController.text,
                  ),
                );
              },
              style: ElevatedButton.styleFrom(backgroundColor: Colors.blue),
              child: const Text('تمديد وتسجيل دفعة'),
            ),
          ],
        ),
      ).then((_) {
        // ✅ إصلاح تسرب ذاكرة: dispose المتحكمات بعد إغلاق الحوار
        nightsController.dispose();
        notesController.dispose();
      }),
    );
  }

  /// معالجة تمديد الإقامة
  Future<void> _processExtendStay(
    int additionalNights,
    double roomRate,
    String notes,
  ) async {
    if (!_tryBeginSaveOperation()) {
      return;
    }
    try {
      await _processExtendStayInner(additionalNights, roomRate, notes);
    } finally {
      _endSaveOperation();
    }
  }

  Future<void> _processExtendStayInner(
    int additionalNights,
    double roomRate,
    String notes,
  ) async {
    // التقاط الهوية والخدمات قبل أي await؛ النتيجة تصل جذرياً مرة
    // واحدة حتى لو فُكّت الشاشة أثناء التمديد.
    final saveEventId = RootSaveNotifications.instance.newEventId(
      'booking_payment_extend_stay',
    );
    final booking = widget.booking;
    final bookingsRepo = ref.read(bookingsRepoProvider);
    final paymentsRepo = ref.read(paymentsRepoProvider);
    final syncManager = ref.read(appwriteSyncManagerProvider);
    final whatsappService = ref.read(whatsappServiceProvider);
    final guestPhone = _currentGuestPhone;
    if (additionalNights <= 0 || roomRate <= 0) {
      RootSaveNotifications.instance.showMessageOnce(
        eventId: '$saveEventId:invalid_input',
        message: 'يرجى إدخال عدد ليالي صحيح وسعر غرفة صحيح',
        backgroundColor: Colors.red,
      );
      return;
    }

    try {
      // تحديث تاريخ المغادرة المخطط فقط إذا كان موجوداً يدوياً مسبقاً.
      // الحجز بلا checkout_date يبقى بلا تاريخ مخطط؛ التمديد يظهر عبر
      // حساب الليالي/المغادرة التلقائية وليس بكتابة حقل يدوي.
      final currentCheckout = booking.checkoutDate != null
          ? DateTime.tryParse(booking.checkoutDate!)
          : DateTime.now().add(const Duration(days: 1));

      final newCheckout = (currentCheckout ?? DateTime.now()).add(
        Duration(days: additionalNights),
      );

      final newExpectedNights = booking.expectedNights + additionalNights;

      // تحديث الحجز
      await bookingsRepo.update(
        booking.id,
        checkoutDate: booking.checkoutDate?.trim().isNotEmpty == true
            ? _formatDateTime(newCheckout)
            : null,
        expectedNights: newExpectedNights,
        notes: booking.notes != null
            ? '${booking.notes}\nتمديد: $additionalNights ${additionalNights == 1 ? 'ليلة' : 'ليالي'}'
            : 'تمديد: $additionalNights ${additionalNights == 1 ? 'ليلة' : 'ليالي'}',
      );

      // تسجيل دفعة الليالي الإضافية
      final double amount = additionalNights * roomRate;
      await paymentsRepo.create(
        bookingLocalId: booking.id,
        serverBookingId: booking.serverBookingId,
        roomNumber: booking.roomNumber,
        amount: amount,
        paymentDate: Time.nowPaymentIso(),
        notes: notes.isEmpty
            ? 'تمديد $additionalNights ${additionalNights == 1 ? 'ليلة إضافية' : 'ليالي إضافية'}'
            : notes,
        paymentMethod: 'نقدي',
        revenueType: 'room',
      );

      // ✅ رفع فوري بعد تمديد الإقامة (تحديث الحجز + دفعة الليالي الإضافية).
      // قبل الإصلاح: كانت التغييرات تنتظر SyncOnExitMixin عند مغادرة الشاشة.
      unawaited(syncManager.pushLocalChanges());

      // إرسال رسالة واتساب
      final cleanedPhone = _cleanAndFormatPhone(guestPhone);
      if (cleanedPhone.isNotEmpty) {
        await _sendExtensionConfirmation(
          additionalNights,
          amount,
          newCheckout,
          cleanedPhone,
          whatsappService: whatsappService,
          guestName: booking.guestName,
          roomNumber: booking.roomNumber,
          saveEventId: saveEventId,
        );
      }

      RootSaveNotifications.instance.showMessageOnce(
        eventId: saveEventId,
        message:
            'تم تمديد الإقامة $additionalNights ${additionalNights == 1 ? 'ليلة' : 'ليالي'} وتسجيل الدفعة',
        backgroundColor: Colors.green,
        duration: const Duration(seconds: 3),
      );
    } catch (e) {
      dlog(() => '❌ خطأ في تمديد الإقامة: $e');
      RootSaveNotifications.instance.showMessageOnce(
        eventId: '$saveEventId:error',
        message: 'فشل تمديد الإقامة: $e',
        backgroundColor: Colors.red.shade900,
        duration: const Duration(seconds: 3),
      );
    }
  }

  /// رسالة تأكيد تمديد الإقامة
  Future<void> _sendExtensionConfirmation(
    int additionalNights,
    double amount,
    DateTime newCheckout,
    String cleanedPhone, {
    required WhatsAppService whatsappService,
    required String guestName,
    required String roomNumber,
    required String saveEventId,
  }) async {
    String message = 'عزيزي $guestName، تم تمديد إقامتكم\n';
    message += 'رقم الغرفة: $roomNumber\n';
    message +=
        'ليالي إضافية: $additionalNights ${additionalNights == 1 ? 'ليلة' : 'ليالي'}\n';
    message += 'المبلغ المدفوع: ${_formatAmountForMessage(amount)} ريال\n';
    message +=
        'تاريخ المغادرة الجديد: ${newCheckout.day}/${newCheckout.month}/${newCheckout.year}\n';
    message += 'شكراً لاختيارك فندق مارينا\n';
    message += 'للاستفسار: 9677734587456';

    try {
      final result = await whatsappService.sendMessage(
        phoneE164: cleanedPhone,
        message: message,
      );
      if (result.quotaMessage != null) {
        RootSaveNotifications.instance.showMessageOnce(
          eventId: '$saveEventId:whatsapp_quota',
          message: result.quotaMessage!,
          backgroundColor: Colors.orange,
        );
      }
    } catch (_) {
      // تجاهل الأخطاء، الدفعة مسجلة بنجاح
    }
  }

  String _formatDate(String dateStr) {
    final date = DateParser.parse(dateStr);
    if (date == null) {
      return dateStr;
    }
    return '${date.day}/${date.month}/${date.year}';
  }

  String _formatAmountForMessage(num amount) {
    return _currencyFmt.format(amount);
  }

  String _formatDateTime(DateTime dt) {
    final y = dt.year.toString().padLeft(4, '0');
    final m = dt.month.toString().padLeft(2, '0');
    final d = dt.day.toString().padLeft(2, '0');
    final h = dt.hour.toString().padLeft(2, '0');
    final min = dt.minute.toString().padLeft(2, '0');
    final s = dt.second.toString().padLeft(2, '0');
    return '$y-$m-$d $h:$min:$s';
  }
}

/// نتيجة حوار التفاوض على سعر الغرفة قبل اعتماده.
class _NegotiatedRatePreview {
  const _NegotiatedRatePreview({
    required this.increase,
    required this.nights,
    required this.remainingAfter,
    required this.effectiveHotelDay,
    required this.reason,
    required this.previewHotelDayKey,
    this.overlapAcknowledged = false,
    this.legacyAcknowledged = false,
  });

  final String reason;

  /// يوم المعاينة الفندقي — الخدمة ترفض إن اختلف يوم الالتزام.
  final String previewHotelDayKey;
  final bool overlapAcknowledged;
  final bool legacyAcknowledged;

  /// قيمة الزيادة المتفق عليها لكل ليلة (يدخلها المستخدم المخوّل).
  final int increase;

  /// عدد الليالي المتأثرة من يوم السريان الفندقي.
  final int nights;

  /// يوم السريان الفندقي — افتراضيه اليوم الحالي لا الدخول.
  final String effectiveHotelDay;

  /// المتبقي بعد الدفعة وفق الإجمالي المعدّل (لا يقل عن صفر).
  final double remainingAfter;
}

class _NegotiatedRateInput {
  const _NegotiatedRateInput({
    required this.type,
    required this.amount,
    required this.effectiveHotelDay,
    required this.reason,
    required this.previewHotelDayKey,
    this.overlapAcknowledged = false,
    this.legacyAcknowledged = false,
  });

  final AdjustmentType type;
  final int amount;
  final String effectiveHotelDay;
  final String reason;
  final String previewHotelDayKey;
  final bool overlapAcknowledged;
  final bool legacyAcknowledged;
}

/// خيارات معالجة فائض الدفعة في شاشة الدفع.
enum _SurplusAction { credit, extend, negotiateRate }

class _StayCalculation {
  _StayCalculation({
    required this.actualNights,
    required this.nightsCount,
    required this.nightTotal,
    required this.totalAmount,
    required this.effectiveNightlyRate,
    required this.discountedNights,
    required this.surchargeNights,
    required this.normalNights,
    required this.totalDiscount,
    required this.totalSurcharge,
    required this.nightsAreClean,
    this.unknownBaseDays = const [],
    this.grossAmount = 0,
    this.discountAmount = 0,
    this.surchargeAmount = 0,
  });

  final int actualNights;
  final int nightsCount;
  final double nightTotal;
  final double totalAmount;
  final double effectiveNightlyRate;
  final int discountedNights;
  final int surchargeNights;
  final int normalNights;
  final double totalDiscount;
  final double totalSurcharge;
  final bool nightsAreClean;

  /// ليالٍ ماضية بلا أساس مخزن — رسالتها التشغيلية الموحدة.
  final List<DateTime> unknownBaseDays;

  /// تفصيل الفاتورة الشاملة: قبل التخفيض/الزيادة والمطبق
  /// منهما على [totalAmount]؛ صفر يعني لا تفصيل يُعرض.
  final double grossAmount;
  final double discountAmount;
  final double surchargeAmount;
}

class _PaymentTotals {
  const _PaymentTotals(this.total, this.remaining);
  final double total;
  final double remaining;
}

/// آخر دفعة بحسب اليوم الفندقي لا التاريخ التقويمي (مطابقة Kotlin
/// `BookingFinancials.lastPaymentByHotelDay`): دفعة 2026-12-25 01:00
/// تنتمي لليوم الفندقي 2026-12-24 فتتقدم دفعات ذلك اليوم ولا تتقدم
/// دفعة اليوم الفندقي 2026-12-25. المفتاح المخزّن يغلب التاريخ،
/// وداخل اليوم نفسه الأحدث وقتًا فعليًا ثم الأحدث إنشاءً/معرّفًا.
/// الملغاة والمعلّقة خارج الحساب.
db.Payment? selectLastPaymentByHotelDay(
  List<db.Payment> payments, {
  Iterable<db.Booking> bookings = const [],
}) {
  final counted = CountedPaymentPredicate(bookings);
  db.Payment? best;
  for (final payment in payments) {
    if (!counted(payment)) continue;
    if (best == null || _comparePaymentHotelRecency(payment, best) > 0) {
      best = payment;
    }
  }
  return best;
}

int _comparePaymentHotelRecency(db.Payment a, db.Payment b) {
  final keyA =
      HotelTimeEngine.resolvePaymentHotelDayKey(
        storedHotelDayKey: a.hotelDayKey,
        paymentDate: a.paymentDate,
      ) ??
      '';
  final keyB =
      HotelTimeEngine.resolvePaymentHotelDayKey(
        storedHotelDayKey: b.hotelDayKey,
        paymentDate: b.paymentDate,
      ) ??
      '';
  final byKey = keyA.compareTo(keyB);
  if (byKey != 0) return byKey;
  final byInstant = _paymentInstantMillis(
    a.paymentDate,
  ).compareTo(_paymentInstantMillis(b.paymentDate));
  if (byInstant != 0) return byInstant;
  final byCreated = a.createdAt.compareTo(b.createdAt);
  if (byCreated != 0) return byCreated;
  return a.id.compareTo(b.id);
}

int _paymentInstantMillis(String paymentDate) {
  try {
    return HotelTimezone.parseHotelDateTime(
      paymentDate,
    ).millisecondsSinceEpoch;
  } catch (_) {
    return -9223372036854775808;
  }
}

/// تاريخ شريط «آخر مبلغ مدفوع» بصيغة yyyy/MM/dd من اليوم الفندقي
/// المحلول، مع سقوط على بادئة التاريخ عند تعذر الحل.
String lastPaymentHotelDateLabel(db.Payment payment) {
  final key = HotelTimeEngine.resolvePaymentHotelDayKey(
    storedHotelDayKey: payment.hotelDayKey,
    paymentDate: payment.paymentDate,
  );
  if (key != null) return key.replaceAll('-', '/');
  final raw = payment.paymentDate.trim();
  return (raw.length >= 10 ? raw.substring(0, 10) : raw).replaceAll('-', '/');
}
