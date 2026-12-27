import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';

import '../../components/app_scaffold.dart';
import '../../mixins/pdf_export_guard_mixin.dart';
import '../../providers/repository_providers.dart';
import '../../services/enhanced_booking_calculation_service.dart';
import '../../services/local_db.dart';
import '../../services/stay_balance_calculator.dart';
import '../../src/pdf/report_templates/guest_statement_pdf.dart';
import '../../utils/currency_formatter.dart';
import '../../utils/debug_log.dart';
import '../../utils/hotel_day_ticker.dart';
import '../../utils/hotel_time_engine.dart';
import '../../utils/hotel_timezone.dart';
import '../../utils/status_utils.dart';
import '../../utils/time.dart';

// ─────────────────────────────────────────────────────────────────
// يستخدم StayBalanceCalculator المحرك الموحد لحساب الرصيد والتواريخ
// التعريفات في: services/stay_balance_calculator.dart
// ─────────────────────────────────────────────────────────────────

/// تقرير تفصيلي لمدفوعات النزلاء مع حساب الأيام والمبالغ والمغادرة المخططة
class GuestPaymentsDetailReportScreen extends ConsumerStatefulWidget {
  const GuestPaymentsDetailReportScreen({super.key});

  @override
  ConsumerState<GuestPaymentsDetailReportScreen> createState() =>
      _GuestPaymentsDetailReportScreenState();
}

class _GuestPaymentsDetailReportScreenState
    extends ConsumerState<GuestPaymentsDetailReportScreen>
    with PdfExportGuardMixin {
  String _searchQuery = '';
  String _filterStatus = 'all'; // all, partial, unpaid, overpaid
  String _sortBy = 'room'; // room, name, remaining
  bool _showOnlyActive = true;
  bool _isLoading = true;

  /// خريطة تعديلات الأسعار النشطة مجمّعة حسب معرّف الحجز
  /// تُحدّث عند كل استدعاء لـ _refreshData()
  Map<int, List<BookingPriceAdjustment>> _adjustmentsByBookingId = const {};

  /// خريطة أسعار الغرف الأساسية لتمريرها إلى StayBalanceCalculator ومنع
  /// ازدواجية الخصم (منطق refactor/performance-fixes-v2).
  Map<String, double> _roomPricesByNumber = const {};

  /// ✅ إصلاح: تخزين مؤقت لنتائج _calculateCoverage لتجنب إعادة الحساب
  /// لكل بطاقة عدة مرات. المفتاح = معرّف الحجز.
  Map<int, StayBalanceResult> _coverageCache = {};

  /// أساسات الليالي المخزنة لكل حجز: الماضي بسعر غرفته الأصلية
  /// لا بسعر الغرفة الحالية بعد النقل.
  Map<int, Map<String, double>> _storedBasesByBookingId = const {};

  /// حجوزات بأرصدة معاد حسابها بالمحرك (نسخ قراءة فقط).
  Map<int, Booking> _recomputedById = const {};

  /// ✅ إصلاح: نسخة احتياطية آمنة من StayBalanceResult للاستخدام عند الخطأ
  /// عند فشل تحليل تاريخ الدخول، نستخدم تاريخ اليوم الفندقي بدلاً من HotelTimezone.now()
  /// الذي يُنتج نتائج خاطئة (0 أيام، تاريخ خروج خاطئ)
  static StayBalanceResult _safeFallback(Booking b) {
    final checkin = DateTime.tryParse(b.checkinDate);
    final checkout = (b.checkoutDate != null && b.checkoutDate!.isNotEmpty)
        ? DateTime.tryParse(b.checkoutDate!)
        : null;
    // ✅ إصلاح: إذا فشل تحليل تاريخ الدخول، نستخدم بداية اليوم الفندقي الحالي
    // بدلاً من HotelTimezone.now() الذي يُسبب حسابات خاطئة
    final hotelDay = HotelTimeEngine.getHotelDay(HotelTimezone.now());
    final safeCheckin =
        checkin ??
        DateTime(
          hotelDay.year,
          hotelDay.month,
          hotelDay.day,
          HotelTimeEngine.boundaryHour,
          HotelTimeEngine.boundaryMinute,
        );
    return StayBalanceResult(
      checkinDate: safeCheckin,
      manualCheckoutDate: checkout,
      autoCheckoutDate: checkout ?? safeCheckin.add(const Duration(days: 1)),
      totalPaid: b.totalPaidCached,
      nightlyRate: 0,
      effectiveNightlyRate: 0,
      actualNightsSpent: 0,
      totalPaidNights: 0,
      consumedCost: 0,
      effectiveBalance: b.remainingBalanceCached,
      manualNightsRemaining: 0,
      isAutoExtended: false,
      extraNightsBeyondManual: 0,
      surplusAfterAllNights: 0,
      rawRemainingBalance: b.remainingBalanceCached,
      coveredDates: const [],
    );
  }

  static final _dateFormatter = DateFormat('yyyy/MM/dd');

  /// حساب الأيام المقضية فعلياً بناءً على قاعدة الساعة 14:00
  /// ✅ إصلاح: عند فشل تحليل تاريخ الدخول، نستخدم اليوم الفندقي بدلاً من HotelTimezone.now()
  int _getActualDaysSpent(Booking b) {
    final checkin = DateTime.tryParse(b.checkinDate);
    if (checkin == null) return 0; // لا يمكن حساب بدون تاريخ دخول صالح
    final end = (b.actualCheckout != null && b.actualCheckout!.isNotEmpty)
        ? DateTime.tryParse(b.actualCheckout!)
        : HotelTimezone.now();
    return Time.nightsWithCutoff(checkin, checkout: end);
  }

  /// حساب الأيام المتبقية حتى تاريخ المغادرة المخطط
  // ignore: unused_element
  int _getDaysUntilCheckout(Booking b) {
    if (b.checkoutDate == null || b.checkoutDate!.isEmpty) {
      return 0;
    }
    final checkout = DateTime.tryParse(b.checkoutDate!);
    if (checkout == null) {
      return 0;
    }
    final now = HotelTimezone.now();
    if (checkout.isBefore(now)) {
      return 0;
    }
    return Time.nightsWithCutoff(now, checkout: checkout);
  }

  /// حساب متوسط سعر الليلة الواحدة للحجز
  /// يُفضّل السعر الفعلي من الغرفة، وإلا يُحسب من إجمالي العقد
  double _getAverageNightlyRate(Booking b) {
    final roomRate = _roomPricesByNumber[b.roomNumber];
    if (roomRate != null && roomRate > 0) {
      return roomRate;
    }
    final nights = b.calculatedNights > 0 ? b.calculatedNights : 1;
    // استخدام السعر الأساسي من الغرفة بدلاً من المتوسط الذي قد يتضمن خصومات
    // المتوسط يُستخدم فقط كاحتياطي عندما لا يتوفر سعر الغرفة
    return b.totalDueCached > 0 ? (b.totalDueCached / nights) : 0;
  }

  /// حساب التكلفة الفعلية حتى الآن (مع مراعاة تعديلات الأسعار)
  /// يُستخدم consumedCost من StayBalanceCalculator بدلاً من حساب بسيط
  // ignore: unused_element
  double _getConsumedCost(Booking b) {
    final coverage = _calculateCoverage(b);
    return coverage.consumedCost;
  }

  /// استخدام المحرك الموحد لحساب الرصيد والتاريخ التلقائي
  /// يمرّر تعديلات الأسعار من booking_price_adjustments للمحرك
  /// ✅ إصلاح: تخزين مؤقت + try-catch لمنع انهيار التطبيق
  StayBalanceResult _calculateCoverage(Booking b) {
    // التحقق من التخزين المؤقت أولاً
    final cached = _coverageCache[b.id];
    if (cached != null) {
      return cached;
    }

    try {
      final adjustments = _adjustmentsByBookingId[b.id];
      final filtered = StayBalanceCalculator.filterActiveAdjustments(
        b,
        adjustments ?? [],
      );
      final result = StayBalanceCalculator.calculate(
        b,
        // ✅ تمرير السعر الأساسي للغرفة يمنع ازدواجية الخصم
        // (منطق refactor/performance-fixes-v2).
        roomRate: _roomPricesByNumber[b.roomNumber],
        priceAdjustments: filtered,
        storedNightBaseRates: _storedBasesByBookingId[b.id],
      );
      // حفظ في التخزين المؤقت
      _coverageCache[b.id] = result;
      return result;
    } catch (e) {
      dlog(() => '⚠️ خطأ في حساب تغطية الحجز ${b.id}: $e');
      final fallback = _safeFallback(b);
      _coverageCache[b.id] = fallback;
      return fallback;
    }
  }

  /// هل الحجز تجاوز تاريخ المغادرة المخطط؟
  bool _isOverdue(Booking b) => b.isOverdue;

  /// حساب عدد أيام التأخير
  int _getOverdueDays(Booking b) {
    if (!_isOverdue(b)) {
      return 0;
    }
    final checkout = DateTime.tryParse(b.checkoutDate ?? '');
    if (checkout == null) {
      return 0;
    }
    return Time.nightsWithCutoff(checkout, checkout: HotelTimezone.now());
  }

  /// تكلفة أيام التأخير
  // ignore: unused_element
  double _getOverdueCost(Booking b) {
    final days = _getOverdueDays(b);
    if (days <= 0) {
      return 0;
    }
    return _getAverageNightlyRate(b) * days;
  }

  StreamSubscription<String>? _hotelDaySub;
  String? _loadedHotelDayKey;

  @override
  void initState() {
    super.initState();
    _loadedHotelDayKey = HotelDayTicker.instance.currentDayKey;
    unawaited(_refreshData());
    // عبور 14:01: إعادة جلب (لا نطاق يدوي هنا؛ البحث/الفلتر
    // النصي يبقيان كما هما).
    _hotelDaySub = HotelDayTicker.instance.dayChanges.listen((day) {
      if (!mounted || day == _loadedHotelDayKey) return;
      _loadedHotelDayKey = day;
      unawaited(_refreshData());
    });
  }

  @override
  void dispose() {
    unawaited(_hotelDaySub?.cancel());
    super.dispose();
  }

  Future<void> _refreshData() async {
    setState(() => _isLoading = true);
    try {
      final db = ref.read(databaseProvider);

      // ✅ إصلاح حرج: إزالة refreshAllActiveBookings(forceRebuild: true)
      // الذي يُعيد بناء سجلات الليالي لجميع الحجوزات النشطة بالتوازي
      // مما يسبب تجميد/انهيار التطبيق (OOM / ANR).
      // بدلاً من ذلك، نستخدم القيم المخزنة مسبقاً (cached) من قاعدة البيانات
      // التي تم تحديثها آخر مرة تم فيها فتح الشاشة أو إجراء عملية.

      // جلب جميع تعديلات الأسعار النشطة وتجميعها حسب معرّف الحجز فقط
      final allAdjustments =
          await (db.select(db.bookingPriceAdjustments)
                ..where((a) => a.isActive.equals(true))
                ..where((a) => a.deletedAt.isNull()))
              .get();

      // تجميع باتحاد روابط UUID: تعديل متزامن بلا معرّف محلي
      // محلول يُنسب لحجزه عبر bookingLocalUuid/bookingUuid،
      // وإزالة تكرار بـUUID التعديل نفسه — بلا فلتر غرفة.
      final bookingsForLinks = await ref
          .read(bookingsRepoProvider)
          .watch()
          .first;
      final bookingIdByUuid = <String, int>{
        for (final b in bookingsForLinks)
          if (b.localUuid.isNotEmpty) b.localUuid: b.id,
      };
      final grouped = <int, List<BookingPriceAdjustment>>{};
      final seenByBooking = <int, Set<String>>{};
      for (final adj in allAdjustments) {
        final bookingId =
            adj.bookingLocalId ??
            bookingIdByUuid[adj.bookingLocalUuid] ??
            bookingIdByUuid[adj.bookingUuid];
        if (bookingId == null) {
          continue;
        }
        final seen = seenByBooking.putIfAbsent(bookingId, () => {});
        if (!seen.add(adj.localUuid)) {
          continue;
        }
        grouped.putIfAbsent(bookingId, () => []);
        grouped[bookingId]!.add(adj);
      }

      // جلب أسعار الغرف الأساسية لتمريرها إلى StayBalanceCalculator
      // ومنع ازدواجية الخصم (منطق refactor/performance-fixes-v2).
      final allRooms = await (db.select(
        db.rooms,
      )..where((r) => r.deletedAt.isNull())).get();
      final roomPricesByNumber = <String, double>{
        for (final r in allRooms) r.roomNumber: r.price,
      };

      // ✅ إصلاح حرج: حساب مسبق لكل التغطيات هنا بدلاً من أثناء build
      // السبب: _calculateCoverage يستدعي StayBalanceCalculator.calculate الذي
      // يُنفّذ حلقات محاكاة يومية (حتى 3650 تكرار) — تشغيلها على الخيط
      // الرئيسي أثناء build يُسبب تجميد/انهيار التطبيق (ANR)
      final rawBookings = await ref.read(bookingsRepoProvider).watch().first;
      final bookings = await EnhancedBookingCalculationService(
        db,
      ).withRecomputedBalances(rawBookings);
      final storedNights = await (db.select(
        db.bookingNights,
      )..where((n) => n.deletedAt.isNull())).get();
      final storedBases = <int, Map<String, double>>{};
      for (final night in storedNights) {
        final base = night.baseRate > 0
            ? night.baseRate
            : night.finalRate - night.adjustment;
        if (base > 0) {
          storedBases.putIfAbsent(
            night.bookingLocalId,
            () => {},
          )[night.hotelDayKey] = base;
        }
      }
      final newCache = <int, StayBalanceResult>{};
      for (final b in bookings) {
        try {
          final adjustments = grouped[b.id];
          final filtered = StayBalanceCalculator.filterActiveAdjustments(
            b,
            adjustments ?? [],
          );
          newCache[b.id] = StayBalanceCalculator.calculate(
            b,
            // ✅ تمرير السعر الأساسي للغرفة يمنع ازدواجية الخصم
            // (منطق refactor/performance-fixes-v2).
            roomRate: roomPricesByNumber[b.roomNumber],
            priceAdjustments: filtered,
            storedNightBaseRates: storedBases[b.id],
          );
        } catch (e) {
          dlog(() => '⚠️ خطأ في حساب تغطية الحجز ${b.id}: $e');
          newCache[b.id] = _safeFallback(b);
        }
        // ✅ السماح بتحديث UI كل 10 حجوزات لمنع تجميد الشاشة
        if (newCache.length % 10 == 0) {
          await Future<void>.delayed(Duration.zero);
        }
      }

      if (mounted) {
        setState(() {
          _roomPricesByNumber = roomPricesByNumber;
          _adjustmentsByBookingId = grouped;
          _coverageCache = newCache;
          _storedBasesByBookingId = storedBases;
          _recomputedById = {for (final b in bookings) b.id: b};
        });
      }
    } catch (e) {
      dlog(() => 'Error refreshing data: $e');
    } finally {
      if (mounted) {
        setState(() => _isLoading = false);
      }
    }
  }

  List<Booking> _filterAndSort(List<Booking> allBookings) {
    var filtered = _showOnlyActive
        ? allBookings.where(StatusUtils.isBookingActive).toList()
        : allBookings.where((b) => b.deletedAt == null).toList();

    if (_searchQuery.isNotEmpty) {
      final q = _searchQuery.toLowerCase();
      filtered = filtered.where((b) {
        return b.guestName.toLowerCase().contains(q) ||
            b.roomNumber.toLowerCase().contains(q) ||
            b.guestPhone.toLowerCase().contains(q);
      }).toList();
    }

    if (_filterStatus == 'partial') {
      filtered = filtered
          .where((b) => b.totalPaidCached > 0 && b.remainingBalanceCached > 0)
          .toList();
    } else if (_filterStatus == 'unpaid') {
      filtered = filtered.where((b) => b.totalPaidCached <= 0).toList();
    } else if (_filterStatus == 'overpaid') {
      filtered = filtered.where((b) => b.remainingBalanceCached < 0).toList();
    }

    filtered.sort((a, b) {
      if (_sortBy == 'room') {
        return a.roomNumber.compareTo(b.roomNumber);
      }
      if (_sortBy == 'remaining') {
        return b.remainingBalanceCached.compareTo(a.remainingBalanceCached);
      }
      return a.guestName.compareTo(b.guestName);
    });

    return filtered;
  }

  // ألوان دلالية واعية بالسمة: لا أسطح بيضاء/نصوص سوداء ثابتة
  // تنكسر في الوضع الليلي (نص أبيض ناصع على سطح داكن).
  bool get _dark => Theme.of(context).brightness == Brightness.dark;
  Color _tone(Color light, Color dark) => _dark ? dark : light;
  Color get _surfaceTone =>
      Theme.of(context).colorScheme.surfaceContainerHighest.withValues(
        alpha: 0.45,
      );
  Color get _borderTone => Theme.of(context).colorScheme.outlineVariant;
  Color get _mutedTone => Theme.of(context).colorScheme.onSurfaceVariant;

  @override
  Widget build(BuildContext context) {
    final bookingsAsync = ref.watch(bookingsListProvider);

    return AppScaffold(
      title: 'مارينا هوتيل',
      subtitle: 'تقرير مدفوعات النزلاء التفصيلي',
      titleAlign: TextAlign.end,
      actions: [
        IconButton(
          icon: const Icon(Icons.print_outlined),
          onPressed: isPdfExporting ? null : _exportAllBookingsPdf,
          tooltip: 'طباعة التقرير',
        ),
        IconButton(
          icon: const Icon(Icons.refresh),
          onPressed: _refreshData,
          tooltip: 'تحديث البيانات',
        ),
      ],
      body: Column(
        children: [
          _buildSearchAndFilters(),
          Expanded(
            // ✅ إصلاح: انتظار اكتمال الحسابات قبل عرض البطاقات
            // _isLoading = true حتى تنتهي _refreshData من حساب كل التغطيات
            child: _isLoading
                ? const Center(
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        CircularProgressIndicator(),
                        SizedBox(height: 12),
                        Text(
                          'جاري حساب البيانات...',
                          style: TextStyle(
                            color: Colors.grey,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      ],
                    ),
                  )
                : bookingsAsync.when(
                    loading: () =>
                        const Center(child: CircularProgressIndicator()),
                    error: (e, _) => Center(
                      child: Padding(
                        padding: const EdgeInsets.all(24),
                        child: Column(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            const Icon(
                              Icons.error_outline,
                              size: 48,
                              color: Colors.red,
                            ),
                            const SizedBox(height: 12),
                            const Text(
                              'خطأ في تحميل البيانات',
                              style: TextStyle(
                                fontWeight: FontWeight.bold,
                                color: Colors.red,
                              ),
                            ),
                            const SizedBox(height: 8),
                            Text(
                              '$e',
                              style: const TextStyle(
                                fontSize: 12,
                                color: Colors.grey,
                              ),
                              textAlign: TextAlign.center,
                            ),
                            const SizedBox(height: 16),
                            FilledButton(
                              onPressed: _refreshData,
                              child: const Text('إعادة المحاولة'),
                            ),
                          ],
                        ),
                      ),
                    ),
                    data: _buildReportSafe,
                  ),
          ),
        ],
      ),
    );
  }

  // ───────────────────── الفلاتر والبحث ─────────────────────

  Widget _buildSearchAndFilters() {
    // حاوية دلالية من الثيم لا بيضاء صريحة — تتبع الوضع الليلي.
    final scheme = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.all(5),
      decoration: BoxDecoration(
        color: scheme.surface,
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.05),
            blurRadius: 4,
            offset: const Offset(0, 2),
          ),
        ],
      ),
      child: Column(
        children: [
          TextField(
            // بلا قصّ لخط Tajawal: لا isDense، وارتفاع أدنى 52 وحشوة
            // عمودية 10 وارتفاع سطر 1.45 للنص والتلميح معاً.
            style: const TextStyle(fontWeight: FontWeight.bold, height: 1.45),
            decoration: InputDecoration(
              hintText: 'ابحث باسم النزيل أو رقم الغرفة...',
              hintStyle: TextStyle(
                fontWeight: FontWeight.normal,
                height: 1.45,
                color: scheme.onSurfaceVariant,
              ),
              constraints: const BoxConstraints(minHeight: 52),
              prefixIcon: const Icon(Icons.search),
              suffixIcon: _searchQuery.isNotEmpty
                  ? IconButton(
                      icon: const Icon(Icons.clear, size: 20),
                      tooltip: 'مسح البحث',
                      onPressed: () => setState(() => _searchQuery = ''),
                    )
                  : null,
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(12),
              ),
              contentPadding: const EdgeInsets.symmetric(
                horizontal: 12,
                vertical: 10,
              ),
              filled: true,
              fillColor: scheme.surfaceContainerHighest,
            ),
            onChanged: (v) => setState(() => _searchQuery = v),
          ),
          const SizedBox(height: 8),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              children: [
                _buildFilterChip('الكل', 'all', Colors.blue),
                const SizedBox(width: 6),
                _buildFilterChip('دفع جزئي', 'partial', Colors.orange),
                const SizedBox(width: 6),
                _buildFilterChip('غير مدفوع', 'unpaid', Colors.red),
                const SizedBox(width: 6),
                _buildFilterChip('مدفوع زيادة', 'overpaid', Colors.green),
              ],
            ),
          ),
          const SizedBox(height: 5),
          Row(
            children: [
              Expanded(
                child: InkWell(
                  onTap: () =>
                      setState(() => _showOnlyActive = !_showOnlyActive),
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      vertical: 8,
                      horizontal: 12,
                    ),
                    decoration: BoxDecoration(
                      color: _showOnlyActive
                          ? _tone(Colors.blue.shade50, Colors.blue.shade900)
                          : _surfaceTone,
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(
                        color: _showOnlyActive
                            ? Colors.blue.shade200
                            : _borderTone,
                      ),
                    ),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Icon(
                          _showOnlyActive
                              ? Icons.check_circle
                              : Icons.circle_outlined,
                          size: 16,
                          color: _showOnlyActive ? Colors.blue : Colors.grey,
                        ),
                        const SizedBox(width: 8),
                        Text(
                          'النزلاء الحاليين فقط',
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.bold,
                            color: _showOnlyActive
                                ? Colors.blue.shade700
                                : _mutedTone,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: DropdownButtonFormField<String>(
                  initialValue: _sortBy,
                  decoration: InputDecoration(
                    labelText: 'ترتيب حسب',
                    labelStyle: const TextStyle(fontSize: 12),
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(8),
                    ),
                    contentPadding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 8,
                    ),
                    filled: true,
                    fillColor: _surfaceTone,
                  ),
                  style: TextStyle(
                    fontSize: 12,
                    color: Theme.of(context).colorScheme.onSurface,
                    fontWeight: FontWeight.bold,
                  ),
                  items: const [
                    DropdownMenuItem(value: 'room', child: Text('رقم الغرفة')),
                    DropdownMenuItem(value: 'name', child: Text('اسم النزيل')),
                    DropdownMenuItem(
                      value: 'remaining',
                      child: Text('المبلغ المتبقي'),
                    ),
                  ],
                  onChanged: (v) {
                    if (v != null) {
                      setState(() => _sortBy = v);
                    }
                  },
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildFilterChip(String label, String value, Color color) {
    final isSelected = _filterStatus == value;
    return FilterChip(
      label: Text(
        label,
        style: const TextStyle(fontSize: 12, fontWeight: FontWeight.bold),
      ),
      selected: isSelected,
      onSelected: (_) => setState(() => _filterStatus = value),
      selectedColor: color.withValues(alpha: 0.2),
      checkmarkColor: color,
      backgroundColor: Theme.of(context).colorScheme.surface,
      labelStyle: TextStyle(
        color: isSelected
            ? color
            : Theme.of(context).colorScheme.onSurfaceVariant,
      ),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
      padding: const EdgeInsets.symmetric(horizontal: 8),
    );
  }

  // ───────────────────── بناء التقرير ─────────────────────

  /// ✅ إصلاح: غلاف آمن لمنع انهيار التطبيق عند حدوث أي خطأ في بناء التقرير
  Widget _buildReportSafe(List<Booking> allBookings) {
    try {
      // الفلاتر والمجاميع والبطاقات على الأرصدة المعاد حسابها.
      return _buildReport([
        for (final b in allBookings) _recomputedById[b.id] ?? b,
      ]);
    } catch (e) {
      dlog(() => '⚠️ خطأ في بناء تقرير المدفوعات: $e');
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              const Icon(Icons.error_outline, size: 48, color: Colors.orange),
              const SizedBox(height: 12),
              const Text(
                'حدث خطأ أثناء عرض التقرير',
                style: TextStyle(
                  fontWeight: FontWeight.bold,
                  color: Colors.orange,
                ),
              ),
              const SizedBox(height: 8),
              Text(
                '$e',
                style: const TextStyle(fontSize: 11, color: Colors.grey),
                textAlign: TextAlign.center,
                maxLines: 3,
              ),
              const SizedBox(height: 16),
              FilledButton(
                onPressed: _refreshData,
                child: const Text('إعادة المحاولة'),
              ),
            ],
          ),
        ),
      );
    }
  }

  Widget _buildReport(List<Booking> allBookings) {
    final filtered = _filterAndSort(allBookings);

    if (filtered.isEmpty) {
      return Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(Icons.search_off, size: 48, color: Colors.grey.shade300),
            const SizedBox(height: 12),
            const Text(
              'لا توجد بيانات تطابق معايير البحث',
              style: TextStyle(color: Colors.grey, fontWeight: FontWeight.bold),
            ),
          ],
        ),
      );
    }

    final totalDue = filtered.fold(0.0, (s, b) => s + b.totalDueCached);
    final totalPaid = filtered.fold(0.0, (s, b) => s + b.totalPaidCached);
    final totalRemaining = filtered.fold(
      0.0,
      (s, b) =>
          s + (b.remainingBalanceCached > 0 ? b.remainingBalanceCached : 0),
    );
    final totalCredit = filtered.fold(
      0.0,
      (s, b) =>
          s + (b.remainingBalanceCached < 0 ? -b.remainingBalanceCached : 0),
    );

    return Column(
      children: [
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
          color: _tone(Colors.blue.shade900, Colors.blue.shade200),
          child: Row(
            children: [
              _buildSummaryItem('النزلاء', '${filtered.length}', Colors.white),
              const Spacer(),
              _buildSummaryItem(
                'المستحق',
                CurrencyFormatter.formatAmount(totalDue),
                Colors.amber.shade300,
              ),
              const Spacer(),
              _buildSummaryItem(
                'المحصل',
                CurrencyFormatter.formatAmount(totalPaid),
                Colors.green.shade300,
              ),
              const Spacer(),
              _buildSummaryItem(
                'المتبقي',
                CurrencyFormatter.formatAmount(totalRemaining),
                Colors.orange.shade300,
              ),
              if (totalCredit > 0) ...[
                const Spacer(),
                _buildSummaryItem(
                  'زيادة',
                  CurrencyFormatter.formatAmount(totalCredit),
                  Colors.teal.shade300,
                ),
              ],
            ],
          ),
        ),
        Expanded(
          child: ListView.builder(
            padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
            itemCount: filtered.length,
            itemBuilder: (context, index) =>
                RepaintBoundary(child: _buildBookingCard(filtered[index])),
          ),
        ),
      ],
    );
  }

  Widget _buildSummaryItem(String label, String value, Color valueColor) {
    return Column(
      children: [
        Text(label, style: const TextStyle(color: Colors.white70, fontSize: 9)),
        const SizedBox(height: 2),
        Text(
          value,
          style: TextStyle(
            color: valueColor,
            fontWeight: FontWeight.bold,
            fontSize: 12,
          ),
        ),
      ],
    );
  }

  // ───────────────────── بطاقة الحجز ─────────────────────

  Widget _buildBookingCard(Booking b) {
    final actualDays = _getActualDaysSpent(b);
    final coverage = _calculateCoverage(b);
    final nightlyRate = coverage.effectiveNightlyRate > 0
        ? coverage.effectiveNightlyRate
        : _getAverageNightlyRate(b);
    final plannedCheckout = coverage.autoCheckoutDate;
    final isAutoOverdue =
        HotelTimezone.now().isAfter(plannedCheckout) && coverage.hasPayments;
    final autoOverdueDays = isAutoOverdue
        ? Time.nightsWithCutoff(plannedCheckout, checkout: HotelTimezone.now())
        : 0;
    final autoOverdueCost = autoOverdueDays * nightlyRate;

    final consumedCost = coverage.consumedCost;
    final paidPercent = consumedCost > 0
        ? (b.totalPaidCached / consumedCost * 100)
        : 100.0;
    final remaining = b.remainingBalanceCached;
    final isCredit = remaining < 0;

    return Card(
      margin: const EdgeInsets.only(bottom: 4),
      elevation: 2,
      shadowColor: Colors.black26,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
      child: Column(
        children: [
          _buildCardHeader(b, nightlyRate),
          Padding(
            padding: const EdgeInsets.all(6),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                _buildDatesSection(b, coverage),
                const Divider(height: 8),
                _buildDaysSection(b, actualDays, coverage),
                const SizedBox(height: 5),
                _buildFinancialSection(
                  b,
                  nightlyRate,
                  paidPercent,
                  isCredit,
                  remaining,
                ),
                if (isAutoOverdue && autoOverdueDays > 0) ...[
                  const SizedBox(height: 5),
                  _buildOverdueAlert(autoOverdueDays, autoOverdueCost),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildCardHeader(Booking b, double nightlyRate) {
    final remaining = b.remainingBalanceCached;
    final isCredit = remaining < 0;
    final displayRemaining = isCredit ? -remaining : remaining;
    final remainingLabel = isCredit ? 'رصيد للنزيل' : 'متبقي';
    final remainingColor = isCredit
        ? _tone(Colors.green.shade700, Colors.green.shade300)
        : _tone(Colors.red.shade700, Colors.red.shade300);
    final remainingBgColor = isCredit
        ? _tone(Colors.green.shade50, Colors.green.shade900)
        : _tone(Colors.red.shade50, Colors.red.shade900);
    final remainingBorderColor = isCredit
        ? _tone(Colors.green.shade200, Colors.green.shade700)
        : _tone(Colors.red.shade200, Colors.red.shade700);

    return Container(
      padding: const EdgeInsets.all(6),
      decoration: BoxDecoration(
        color: _surfaceTone,
        borderRadius: const BorderRadius.vertical(top: Radius.circular(10)),
        border: Border(bottom: BorderSide(color: _borderTone)),
      ),
      child: Row(
        children: [
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
            decoration: BoxDecoration(
              color: Colors.blue.shade700,
              borderRadius: BorderRadius.circular(8),
            ),
            child: Text(
              'غرفة ${b.roomNumber}',
              style: const TextStyle(
                color: Colors.white,
                fontWeight: FontWeight.bold,
                fontSize: 12,
              ),
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  b.guestName,
                  style: const TextStyle(
                    fontWeight: FontWeight.bold,
                    fontSize: 13,
                  ),
                  overflow: TextOverflow.ellipsis,
                ),
                Text(
                  'سعر الليلة: ${CurrencyFormatter.formatAmount(nightlyRate)} ريال',
                  style: TextStyle(fontSize: 10, color: _mutedTone),
                ),
              ],
            ),
          ),
          // ✅ عرض المبلغ المتبقي بجانب الإجمالي في رأس البطاقة
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
            decoration: BoxDecoration(
              color: remainingBgColor,
              borderRadius: BorderRadius.circular(6),
              border: Border.all(color: remainingBorderColor),
            ),
            child: Column(
              children: [
                Text(
                  remainingLabel,
                  style: TextStyle(
                    fontSize: 8,
                    color: remainingColor,
                    fontWeight: FontWeight.bold,
                  ),
                ),
                Text(
                  CurrencyFormatter.formatAmount(displayRemaining),
                  style: TextStyle(
                    fontSize: 12,
                    color: remainingColor,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 4),
          IconButton(
            icon: const Icon(Icons.picture_as_pdf, color: Colors.red, size: 18),
            onPressed: isPdfExporting
                ? null
                : () => _exportGuestStatementPdf(b),
            tooltip: 'كشف حساب PDF',
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints(minWidth: 44, minHeight: 44),
          ),
        ],
      ),
    );
  }

  // ─── قسم التواريخ: المغادرة المخططة = محسوبة من المدفوعات والتكلفة ───

  Widget _buildDatesSection(Booking b, StayBalanceResult coverage) {
    final plannedCheckout = coverage.autoCheckoutDate;
    final isAutoOverdue =
        HotelTimezone.now().isAfter(plannedCheckout) && coverage.hasPayments;
    final autoOverdueDays = isAutoOverdue
        ? Time.nightsWithCutoff(plannedCheckout, checkout: HotelTimezone.now())
        : 0;

    return Column(
      children: [
        Row(
          children: [
            Expanded(
              child: _buildInfoItem(
                Icons.login,
                'الدخول',
                _dateFormatter.format(coverage.checkinDate),
              ),
            ),
            Expanded(
              child: _buildInfoItem(
                Icons.nights_stay,
                'الليالي المدفوعة',
                '${coverage.totalPaidNights} ليلة',
              ),
            ),
          ],
        ),
        const SizedBox(height: 3),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
          decoration: BoxDecoration(
            color: isAutoOverdue
                ? _tone(Colors.orange.shade50, Colors.orange.shade900)
                : _tone(Colors.blue.shade50, Colors.blue.shade900),
            borderRadius: BorderRadius.circular(8),
            border: Border.all(
              color: isAutoOverdue
                  ? _tone(Colors.orange.shade200, Colors.orange.shade700)
                  : _tone(Colors.blue.shade200, Colors.blue.shade700),
            ),
          ),
          child: Row(
            children: [
              Icon(
                isAutoOverdue ? Icons.autorenew : Icons.event_available,
                size: 18,
                color: isAutoOverdue
                    ? _tone(Colors.orange.shade700, Colors.orange.shade300)
                    : _tone(Colors.blue.shade700, Colors.blue.shade300),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      isAutoOverdue
                          ? 'المغادرة المخططة (مُمدَّدة)'
                          : 'المغادرة المخططة (محسوبة)',
                      style: TextStyle(
                        fontSize: 9,
                        fontWeight: FontWeight.bold,
                        color: isAutoOverdue
                            ? Colors.orange.shade700
                            : Colors.blue.shade700,
                      ),
                    ),
                    const SizedBox(height: 1),
                    Row(
                      children: [
                        Text(
                          _dateFormatter.format(plannedCheckout),
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.bold,
                            color: isAutoOverdue
                                ? _tone(
                                    Colors.orange.shade900,
                                    Colors.orange.shade200,
                                  )
                                : _tone(
                                    _tone(
                                      Colors.blue.shade900,
                                      Colors.blue.shade200,
                                    ),
                                    Colors.blue.shade200,
                                  ),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
              if (isAutoOverdue && autoOverdueDays > 0)
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 6,
                    vertical: 3,
                  ),
                  decoration: BoxDecoration(
                    color: Colors.orange.shade700,
                    borderRadius: BorderRadius.circular(5),
                  ),
                  child: Text(
                    '+$autoOverdueDays يوم تمديد',
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 10,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ),
            ],
          ),
        ),
      ],
    );
  }

  // ─── قسم الأيام ───

  Widget _buildDaysSection(
    Booking b,
    int actualDays,
    StayBalanceResult coverage,
  ) {
    final plannedCheckout = coverage.autoCheckoutDate;
    final isAutoOverdue =
        HotelTimezone.now().isAfter(plannedCheckout) && coverage.hasPayments;
    final autoOverdueDays = isAutoOverdue
        ? Time.nightsWithCutoff(plannedCheckout, checkout: HotelTimezone.now())
        : 0;
    final nightsUntilPlanned =
        !isAutoOverdue && plannedCheckout.isAfter(HotelTimezone.now())
        ? Time.nightsWithCutoff(HotelTimezone.now(), checkout: plannedCheckout)
        : 0;

    return Row(
      children: [
        Expanded(child: _buildDaysStat('المقضية', '$actualDays', Colors.blue)),
        const SizedBox(width: 4),
        if (isAutoOverdue && autoOverdueDays > 0)
          Expanded(
            child: _buildDaysStat(
              'إضافية (تمديد)',
              '+$autoOverdueDays',
              Colors.orange,
            ),
          )
        else
          Expanded(
            child: _buildDaysStat(
              'المتبقية',
              '$nightsUntilPlanned',
              Colors.purple,
            ),
          ),
        const SizedBox(width: 4),
        Expanded(
          child: _buildDaysStat(
            'المخططة',
            '${coverage.totalPaidNights}',
            Colors.grey,
          ),
        ),
      ],
    );
  }

  // ─── قسم المبالغ المالية ───

  Widget _buildFinancialSection(
    Booking b,
    double nightlyRate,
    double paidPercent,
    bool isCredit,
    double remaining,
  ) {
    return Container(
      padding: const EdgeInsets.all(6),
      decoration: BoxDecoration(
        color: _surfaceTone,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: _borderTone),
      ),
      child: Column(
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(
                'تغطية التكاليف الحالية',
                style: TextStyle(
                  fontSize: 10,
                  fontWeight: FontWeight.bold,
                  color: _mutedTone,
                ),
              ),
              Text(
                CurrencyFormatter.formatPercent(paidPercent),
                style: TextStyle(
                  fontSize: 10,
                  fontWeight: FontWeight.bold,
                  color: paidPercent >= 100 ? Colors.green : Colors.orange,
                ),
              ),
            ],
          ),
          const SizedBox(height: 3),
          ClipRRect(
            borderRadius: BorderRadius.circular(3),
            child: LinearProgressIndicator(
              value: (paidPercent / 100).clamp(0.0, 1.0),
              minHeight: 4,
              backgroundColor: _borderTone,
              valueColor: AlwaysStoppedAnimation<Color>(
                paidPercent >= 100 ? Colors.green : Colors.orange,
              ),
            ),
          ),
          const SizedBox(height: 6),
          Row(
            children: [
              Expanded(
                child: _buildAmountDetail(
                  'إجمالي العقد',
                  b.totalDueCached,
                  _tone(Colors.blue.shade900, Colors.blue.shade200),
                ),
              ),
              Expanded(
                child: _buildAmountDetail(
                  'إجمالي المدفوع',
                  b.totalPaidCached,
                  _tone(Colors.green.shade800, Colors.green.shade300),
                ),
              ),
              Expanded(
                child: _buildAmountDetail(
                  isCredit ? 'رصيد للنزيل' : 'متبقي عليه',
                  isCredit ? -remaining : remaining,
                  isCredit
                      ? _tone(Colors.green.shade800, Colors.green.shade300)
                      : _tone(Colors.red.shade800, Colors.red.shade300),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  // ─── تنبيه التأخير ───

  Widget _buildOverdueAlert(int overdueDays, double overdueCost) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: _tone(Colors.red.shade50, Colors.red.shade900),
        borderRadius: BorderRadius.circular(6),
        border: Border.all(
          color: _tone(Colors.red.shade100, Colors.red.shade700),
        ),
      ),
      child: Row(
        children: [
          const Icon(Icons.warning_amber_rounded, size: 16, color: Colors.red),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              'تجاوز موعد المغادرة بـ $overdueDays يوم (تكلفة إضافية: ${CurrencyFormatter.formatAmount(overdueCost)} ريال)',
              style: const TextStyle(
                color: Colors.red,
                fontWeight: FontWeight.bold,
                fontSize: 10,
              ),
            ),
          ),
        ],
      ),
    );
  }

  // ───────────────────── عناصر واجهة المستخدم المساعدة ─────────────────────

  Widget _buildInfoItem(IconData icon, String label, String value) {
    return Row(
      children: [
        Icon(icon, size: 14, color: Colors.grey),
        const SizedBox(width: 6),
        Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              label,
              style: const TextStyle(fontSize: 9, color: Colors.grey),
            ),
            Text(
              value,
              style: const TextStyle(fontSize: 11, fontWeight: FontWeight.bold),
            ),
          ],
        ),
      ],
    );
  }

  Widget _buildDaysStat(String label, String value, Color color) {
    return Container(
      padding: const EdgeInsets.symmetric(vertical: 5),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: color.withValues(alpha: 0.2)),
      ),
      child: Column(
        children: [
          Text(
            value,
            style: TextStyle(
              fontSize: 15,
              fontWeight: FontWeight.bold,
              color: color,
            ),
          ),
          Text(
            label,
            style: TextStyle(
              fontSize: 9,
              color: color.withValues(alpha: 0.8),
              fontWeight: FontWeight.bold,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildAmountDetail(String label, double value, Color color) {
    return Column(
      children: [
        Text(
          CurrencyFormatter.formatAmount(value),
          style: TextStyle(
            fontSize: 11,
            fontWeight: FontWeight.bold,
            color: color,
          ),
        ),
        const SizedBox(height: 1),
        Text(
          label,
          style: TextStyle(
            fontSize: 8,
            color: _mutedTone,
            fontWeight: FontWeight.w500,
          ),
        ),
      ],
    );
  }

  // ───────────────────── تصدير PDF ─────────────────────

  Future<void> _exportGuestStatementPdf(Booking b) async {
    await runProtectedPdfExport(() => _buildAndShareGuestStatementPdf(b));
  }

  Future<void> _buildAndShareGuestStatementPdf(Booking b) async {
    final payments = await ref
        .read(paymentsRepoProvider)
        .paymentsByBooking(b.id)
        .first;
    final actualDays = _getActualDaysSpent(b);
    final coverage = _calculateCoverage(b);
    final consumedCost = coverage.consumedCost;
    final nightlyRate = coverage.effectiveNightlyRate > 0
        ? coverage.effectiveNightlyRate
        : _getAverageNightlyRate(b);

    // قسم المغادرة المخططة (محسوبة من المدفوعات) + التمديد عند التجاوز.
    final plannedCheckout = coverage.autoCheckoutDate;
    final isAutoOverdue =
        HotelTimezone.now().isAfter(plannedCheckout) && coverage.hasPayments;
    final autoOverdueDays = isAutoOverdue
        ? Time.nightsWithCutoff(plannedCheckout, checkout: HotelTimezone.now())
        : 0;
    final autoOverdueCost = autoOverdueDays * nightlyRate;

    // ✅ الشاشة تُمرّر بيانات فقط — التصميم بالكامل في القالب المستقل
    // lib/src/pdf/report_templates/guest_statement_pdf.dart.
    await GuestStatementPdf.share(
      GuestStatementData(
        guestName: b.guestName,
        roomNumber: b.roomNumber,
        checkinDate: coverage.checkinDate,
        manualCheckoutDate: coverage.manualCheckoutDate,
        actualDays: actualDays,
        nightsRemaining: coverage.manualNightsRemaining,
        nightlyRate: nightlyRate,
        consumedCost: consumedCost,
        remainingBalance: b.remainingBalanceCached,
        totalPaid: b.totalPaidCached,
        plannedCheckout: plannedCheckout,
        totalPaidNights: coverage.totalPaidNights,
        effectiveBalance: coverage.effectiveBalance,
        hasPayments: coverage.hasPayments,
        surplusAfterAllNights: coverage.surplusAfterAllNights,
        autoOverdueDays: autoOverdueDays,
        autoOverdueCost: autoOverdueCost,
        payments: payments
            .map(
              (p) => GuestStatementPayment(
                // تاريخ الكشف: اليوم الفندقي المحلول لا التقويمي.
                dateText:
                    HotelTimeEngine.resolvePaymentHotelDayKey(
                      storedHotelDayKey: p.hotelDayKey,
                      paymentDate: p.paymentDate,
                    ) ??
                    p.paymentDate,
                amount: p.amount,
                method: p.paymentMethod,
                reference: p.referenceNumber ?? '---',
                notes: p.notes ?? '',
              ),
            )
            .toList(),
      ),
    );
  }

  // ───────────────────── تصدير التقرير العام PDF ─────────────────────

  Future<void> _exportAllBookingsPdf() async {
    final db = ref.read(databaseProvider);
    final allBookings = await (db.select(
      db.bookings,
    )..where((b) => b.deletedAt.isNull())).get();

    final filtered = _filterAndSort(allBookings);
    if (filtered.isEmpty) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('لا توجد بيانات للتصدير')));
      }
      return;
    }

    await runProtectedPdfExport(() => _buildAndShareAllBookingsPdf(filtered));
  }

  Future<void> _buildAndShareAllBookingsPdf(List<Booking> filtered) async {
    final totalDue = filtered.fold(0.0, (s, b) => s + b.totalDueCached);
    final totalPaid = filtered.fold(0.0, (s, b) => s + b.totalPaidCached);
    final totalRemaining = filtered.fold(
      0.0,
      (s, b) =>
          s + (b.remainingBalanceCached > 0 ? b.remainingBalanceCached : 0),
    );
    final totalCredit = filtered.fold(
      0.0,
      (s, b) =>
          s + (b.remainingBalanceCached < 0 ? -b.remainingBalanceCached : 0),
    );

    final now = HotelTimezone.now();
    final dateStr = DateFormat('yyyy/MM/dd HH:mm').format(now);

    // ✅ الشاشة تُمرّر بيانات فقط — التصميم بالكامل في القالب المستقل
    // lib/src/pdf/report_templates/guest_statement_pdf.dart.
    await GuestsBalancesPdf.share(
      GuestsBalancesData(
        rows: filtered.map((b) {
          final actualDays = _getActualDaysSpent(b);
          final coverage = _calculateCoverage(b);
          final nightlyRate = _getAverageNightlyRate(b);
          return GuestBalanceRow(
            roomNumber: b.roomNumber,
            guestName: b.guestName,
            checkinDate: coverage.checkinDate,
            expectedCheckoutText: coverage.manualCheckoutDate != null
                ? _dateFormatter.format(coverage.manualCheckoutDate!)
                : 'غير محدد',
            actualDays: actualDays,
            nightlyRate: nightlyRate,
            contractTotal: b.totalDueCached,
            remainingBalance: b.remainingBalanceCached,
            totalPaid: b.totalPaidCached,
            hasPayments: coverage.hasPayments,
            autoCheckoutText: _dateFormatter.format(coverage.autoCheckoutDate),
            totalPaidNights: coverage.totalPaidNights,
            isAutoExtended: coverage.isAutoExtended,
            extraNightsBeyondManual: coverage.extraNightsBeyondManual,
            uncoveredDays: coverage.uncoveredDays,
          );
        }).toList(),
        totalDue: totalDue,
        totalPaid: totalPaid,
        totalRemaining: totalRemaining,
        totalCredit: totalCredit,
        reportDateText: dateStr,
      ),
    );
  }
}
