import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';

import '../../components/widgets/empty_state.dart';
import '../../mixins/pdf_export_guard_mixin.dart';
import '../../providers/repository_providers.dart';
import '../../services/booking_derived_fields_service.dart';
import '../../services/enhanced_booking_calculation_service.dart';
import '../../services/daos/outbox_dao.dart';
import '../../services/daos/payments_dao.dart';
import '../../services/local_db.dart';
import '../../src/pdf/report_templates/payments_report_pdf.dart';
import '../../utils/debug_log.dart';
import '../../utils/counted_payment.dart';
import '../../utils/currency_formatter.dart';
import '../../utils/hotel_time_engine.dart';
import '../../widgets/report_date_filter.dart';
import 'report_page_scaffold.dart';

class PaymentsReportScreen extends ConsumerStatefulWidget {
  const PaymentsReportScreen({super.key});

  @override
  ConsumerState<PaymentsReportScreen> createState() =>
      _PaymentsReportScreenState();
}

class _PaymentsReportScreenState extends ConsumerState<PaymentsReportScreen>
    with PdfExportGuardMixin {
  final DateFormat _dateLabelFormat = DateFormat('yyyy/MM/dd HH:mm');
  final _filterController = DateFilterController();

  DateTime? _fromDate;
  DateTime? _toDate;
  String? _selectedRoom;
  bool _loading = false;
  bool _roomsLoaded = false;

  final List<_PaymentReportRow> _rows = [];
  final List<String> _availableRooms = [];

  double _totalPaid = 0;
  double _totalOtherPaid = 0;
  double _totalRemaining = 0;
  double _totalDue = 0;

  // دفعات غير منسوبة لحجز معروف — تقرير استثناءات (المرحلة 2.3 —
  // منطق refactor/performance-fixes-v2).
  int _unattributedCount = 0;
  double _unattributedTotal = 0;

  String _formatBookingCode(int bookingId) =>
      bookingId.toString().padLeft(6, '0');

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_roomsLoaded) {
      _roomsLoaded = true;
      unawaited(_initializeDefaults());
    }
  }

  Future<void> _initializeDefaults() async {
    // الافتراضي: من بداية اليوم إلى نهاية اليوم التالي
    final range = DateFilterController.getDefaultHotelDayRange();
    _fromDate = range.from;
    _toDate = range.to;
    await _loadRooms();
    // تحديث القيم المحسوبة (totalDueCached, totalPaidCached, remainingBalanceCached)
    // لضمان دقة المجاميع في التقرير
    // ✅ (2026-09-30) enqueueOutbox:false — فتح التقرير قراءة؛ نفس منطق
    // شاشة تذكير المتبقي (W2 موثقة) — لا تلوث لطابور outbox عند كل فتح.
    try {
      final db = ref.read(databaseProvider);
      final derivedService = BookingDerivedFieldsService(db);
      await derivedService.refreshAllActiveBookings(
        enqueueOutbox: false,
        promoteProvisional: false,
      );
    } catch (_) {}
    await _fetchReport();
  }

  Future<void> _loadRooms() async {
    final db = ref.read(databaseProvider);
    final rooms = await db.select(db.rooms).get();
    if (mounted) {
      setState(() {
        _availableRooms
          ..clear()
          ..addAll(rooms.map((e) => e.roomNumber).toList()..sort());
        if (_availableRooms.isNotEmpty &&
            !_availableRooms.contains(_selectedRoom)) {
          _selectedRoom = null;
        }
      });
    }
  }

  Future<void> _fetchReport() async {
    if (_loading) return;

    // ✅ حارس: تفادي null في التواريخ
    if (_fromDate == null || _toDate == null) {
      // يمكن إظهار رسالة أو تجاهل الطلب
      return;
    }

    setState(() {
      _loading = true;
    });
    try {
      final db = ref.read(databaseProvider);
      final result = await _loadPaymentsReport(db);
      if (mounted) {
        setState(() {
          _rows
            ..clear()
            ..addAll(result.rows);
          _totalPaid = result.totalPaid;
          _totalOtherPaid = result.totalOtherPaid;
          _totalRemaining = result.totalRemaining;
          _totalDue = result.totalDue;
          _unattributedCount = result.unattributedCount;
          _unattributedTotal = result.unattributedTotal;
        });
      }
    } finally {
      if (mounted) {
        setState(() {
          _loading = false;
        });
      }
    }
  }

  Future<_PaymentsReportResult> _loadPaymentsReport(AppDatabase db) async {
    // ✅ إصلاح: تحويل نطاق التاريخ إلى مفاتيح أيام فندقية
    // نستخدم HotelTimeEngine.getHotelDayKey للتوافق مع البيانات المُخزنة
    // لأن PaymentsRepository.create() يخزن hotelDayKey باستخدام HotelTimeEngine
    //
    // ⚠️ ملاحظة حرجة: getHotelDayKey تعتبر 14:00:59 بالضبط نهاية اليوم السابق
    // (14:01:00 = بداية اليوم الجديد). بما أن _fromDate يأتي دائماً بوقت 14:01:00
    // من ReportDateFilterWidget، نحتاج إضافة ثانية واحدة لضمان
    // أن getHotelDayKey يُعيد اليوم الصحيح (وليس السابق)
    //
    // مثال: فلتر "اليوم" عند 10:00 صباح 2026-05-19:
    //   _fromDate = 18-May 14:01 → +1s → fromHotelDay = "2026-05-18" ✓
    //   _toDate  = 19-May 14:00:59 → toHotelDay   = "2026-05-18" ✓
    //   → فقط مدفوعات hotelDayKey="2026-05-18" ✅
    final fromHotelDay = _fromDate != null
        ? HotelTimeEngine.getHotelDayKey(
            dateTime: _fromDate!.add(const Duration(seconds: 1)),
          )
        : null;
    final toHotelDay = _toDate != null
        ? HotelTimeEngine.getHotelDayKey(dateTime: _toDate)
        : null;

    final outboxDao = OutboxDao(db);
    final paymentsDao = PaymentsDao(db, outboxDao);

    // ✅ إصلاح: استخدام listFilteredByHotelDay بدلاً من list()
    // الفلترة بـ hotelDayKey تضمن一致性 (consistency) مع باقي التقارير
    // وتصنف المدفوعات حسب اليوم الفندقي الصحيح (14:01 كحد فاصل)
    final payments = await paymentsDao.listFilteredByHotelDay(
      fromHotelDay: fromHotelDay,
      toHotelDay: toHotelDay,
      roomNumber: _selectedRoom,
      excludeVoided: true,
      excludePendingBalance: true,
    );

    // ✅ إزالة فلترة الغرفة في الذاكرة — يتم الآن على مستوى قاعدة البيانات
    final filteredPayments = payments;

    final bookingIds = filteredPayments
        .map((p) => p.bookingLocalId)
        .whereType<int>()
        .toSet();
    final bookingsByIds = bookingIds.isEmpty
        ? <Booking>[]
        : await (db.select(
            db.bookings,
          )..where((tbl) => tbl.id.isIn(bookingIds))).get();
    // ✅ الحل بالهوية العابرة (منطق refactor/performance-fixes-v2):
    // دفعات مزامنة من جهاز آخر قد تحمل bookingUuidCache بلا معرف محلي
    // صالح على هذا الجهاز — تُحل بالـ UUID بصيغتيه (بشرطات + مطبّع).
    final uuidVariants = <String>{};
    for (final p in filteredPayments) {
      final uuid = (p.bookingUuidCache ?? '').trim();
      if (uuid.isEmpty) {
        continue;
      }
      uuidVariants
        ..add(uuid)
        ..add(uuid.replaceAll('-', ''));
    }
    final bookingsByUuids = uuidVariants.isEmpty
        ? <Booking>[]
        : await (db.select(
            db.bookings,
          )..where((tbl) => tbl.localUuid.isIn(uuidVariants))).get();
    final bookings = [...bookingsByIds, ...bookingsByUuids];
    final bookingMap = {for (final b in bookings) b.id: b};
    // فهرس UUID بصيغتيه (بشرطات + مطبّع بلا شرطات)
    final bookingByUuid = <String, Booking>{};
    for (final b in bookings) {
      bookingByUuid[b.localUuid] = b;
      final compact = b.localUuid.replaceAll('-', '');
      if (compact != b.localUuid) {
        bookingByUuid[compact] = b;
      }
    }

    final rows = <_PaymentReportRow>[];
    double totalRoomPaid = 0;
    double totalOtherPaid = 0;
    int unattributedCount = 0;
    double unattributedTotal = 0;
    final relevantBookingIds = <int>{};

    // مسند محسوب موحّد فوق فلتر DAO: ملغاة بعلامة
    // voided_at/void_reason ورد مغادرة حجز نشط لا تظهر في الصفوف
    // ولا الإجماليات ولا سجل الاستثناء.
    final countedPredicate = CountedPaymentPredicate(bookings);
    for (final payment in filteredPayments.where(countedPredicate.call)) {
      // تاريخ الصف والتصدير يعتمدان اليوم الفندقي، والساعة تبقى ساعة القبض
      // (منطق refactor/performance-fixes-v2).
      final paymentDate =
          HotelTimeEngine.paymentHotelDateTime(
            storedHotelDayKey: payment.hotelDayKey,
            paymentDate: payment.paymentDate,
          ) ??
          _parseDateTime(payment.paymentDate);
      if (paymentDate == null) {
        // لا يمكن تحديد تاريخ الدفعة، نهملها مع إمكانية تسجيل خطأ
        dlog(() => 'تجاهل دفعة ذات تاريخ غير صالح: ${payment.paymentDate}');
        continue;
      }

      // ✅ إزالة الفلترة المكررة: نثق أن قاعدة البيانات أرجعَت دفعات ضمن النطاق

      // ✅ الحل بالهوية العابرة: المحلي أولاً ثم UUID (بصيغتيه) — لا تذويب.
      final booking =
          bookingMap[payment.bookingLocalId] ??
          (payment.bookingUuidCache != null &&
                  payment.bookingUuidCache!.trim().isNotEmpty
              ? bookingByUuid[payment.bookingUuidCache] ??
                    bookingByUuid[payment.bookingUuidCache!.replaceAll('-', '')]
              : null);
      if (booking == null) {
        // دفعة غير منسوبة لأي حجز معروف — تُحصى في تقرير الاستثناءات
        // بدل أن تذوب بلا نزيل/غرفة (قاعدة المرحلة 2.3).
        unattributedCount++;
        unattributedTotal += payment.amount.truncateToDouble();
      }
      final roomNumber =
          booking?.roomNumber ?? payment.roomNumber ?? 'غير محدد';
      final payerName = booking?.guestName ?? payment.revenueType;
      final bookingCode = booking != null
          ? _formatBookingCode(booking.id)
          : null;

      if (_isRoomPayment(payment.revenueType)) {
        totalRoomPaid += payment.amount.truncateToDouble();
      } else {
        totalOtherPaid += payment.amount.truncateToDouble();
      }

      if (booking != null) {
        relevantBookingIds.add(booking.id);
      }

      rows.add(
        _PaymentReportRow(
          paymentDate: paymentDate,
          amount: payment.amount,
          roomNumber: roomNumber,
          payerName: payerName,
          bookingId: booking?.id,
          bookingCode: bookingCode ?? 'غير متوفر',
          booking: booking,
          payment: payment,
        ),
      );
    }

    // إجمالي المستحق والمتبقي بإعادة حساب المحرك الموحد لا الكاش.
    double totalDue = 0;
    double totalRemaining = 0;
    if (relevantBookingIds.isNotEmpty) {
      final relevant = [
        for (final id in relevantBookingIds)
          if (bookingMap[id] != null) bookingMap[id]!,
      ];
      final recomputed = await EnhancedBookingCalculationService(
        db,
      ).withRecomputedBalances(relevant);
      for (final booking in recomputed) {
        totalDue += booking.totalDueCached;
        totalRemaining += booking.remainingBalanceCached;
      }
    }

    return _PaymentsReportResult(
      rows: rows,
      totalPaid: totalRoomPaid,
      totalOtherPaid: totalOtherPaid,
      totalRemaining: totalRemaining,
      totalDue: totalDue,
      unattributedCount: unattributedCount,
      unattributedTotal: unattributedTotal,
    );
  }

  Future<void> _exportPdf() async {
    if (_rows.isEmpty) {
      return;
    }
    await runProtectedPdfExport(_buildAndSharePaymentsPdf);
  }

  Future<void> _buildAndSharePaymentsPdf() async {
    // نسخة مرتبة بدون تعديل _rows الأصلية:
    // 1) paymentDate من الأحدث إلى الأقدم.
    // 2) عند تطابق التاريخ: roomNumber تصاعدياً.
    // 3) عند تطابق الغرفة: bookingCode تصاعدياً.
    final sortedRows = List<_PaymentReportRow>.from(_rows)
      ..sort((a, b) {
        final byDate = b.paymentDate.compareTo(a.paymentDate);
        if (byDate != 0) return byDate;
        final byRoom = a.roomNumber.compareTo(b.roomNumber);
        if (byRoom != 0) return byRoom;
        return a.bookingCode.compareTo(b.bookingCode);
      });

    // ✅ الشاشة تُمرّر بيانات فقط — التصميم بالكامل في القالب المستقل
    // lib/src/pdf/report_templates/payments_report_pdf.dart.
    await PaymentsReportPdf.share(
      PaymentsReportData(
        rows: sortedRows
            .map(
              (row) => PaymentsReportRow(
                paymentDate: row.paymentDate,
                amount: row.amount,
                roomNumber: row.roomNumber,
                payerName: row.booking?.guestName ?? row.payerName,
                bookingCode: row.bookingCode,
                paymentMethod: _translatePaymentMethod(
                  row.payment.paymentMethod,
                ),
              ),
            )
            .toList(),
        totalRoomPaid: _totalPaid,
        totalOtherPaid: _totalOtherPaid,
        totalRemaining: _totalRemaining,
        totalDue: _totalDue,
        fromDate: _fromDate,
        toDate: _toDate,
        roomFilterLabel: _selectedRoom?.isNotEmpty ?? false
            ? _selectedRoom
            : null,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return ReportPageScaffold(
      title: 'تقرير دفوعات النزلاء',
      filterController: _filterController,
      onDateRangeChanged: (range) {
        setState(() {
          _fromDate = range.from;
          _toDate = range.to;
        });
        unawaited(_fetchReport());
      },
      onExportPdf: _exportPdf,
      onSearch: _fetchReport,
      isPdfEnabled: _rows.isNotEmpty && !isPdfExporting,
      isLoading: _loading,
      filterWidgets: [
        SizedBox(
          width: 140,
          child: DropdownButtonFormField<String?>(
            initialValue: _selectedRoom,
            decoration: const InputDecoration(
              labelText: 'الغرفة',
              isDense: true,
              contentPadding: EdgeInsets.symmetric(horizontal: 8, vertical: 6),
            ),
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.bold,
              color: Theme.of(context).textTheme.bodyMedium?.color,
            ),
            items: [
              DropdownMenuItem<String?>(
                child: Text(
                  'الكل',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.bold,
                    color: Theme.of(context).textTheme.bodyMedium?.color,
                  ),
                ),
              ),
              ..._availableRooms.map(
                (room) => DropdownMenuItem<String?>(
                  value: room,
                  child: Text(
                    room,
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.bold,
                      color: Theme.of(context).textTheme.bodyMedium?.color,
                    ),
                  ),
                ),
              ),
            ],
            onChanged: (value) {
              setState(() {
                _selectedRoom = value;
              });
              unawaited(_fetchReport());
            },
          ),
        ),
      ],
      summaryWidget: _buildSummary(),
      contentWidget: _loading
          ? const Center(child: CircularProgressIndicator())
          : _rows.isEmpty
          ? const EmptyState(
              title: 'لا توجد بيانات',
              message: 'لم يتم العثور على دفوعات ضمن النطاق المحدد.',
              icon: Icons.receipt_long,
            )
          : ListView.separated(
              padding: const EdgeInsets.only(bottom: 8),
              // +1 لصف بانر الاستثناءات إن وُجدت دفعات غير منسوبة
              itemCount: _rows.length + (_unattributedCount > 0 ? 1 : 0),
              separatorBuilder: (_, _) => const SizedBox(height: 5),
              itemBuilder: (context, index) {
                if (_unattributedCount > 0 && index == 0) {
                  return Padding(
                    padding: const EdgeInsets.only(
                      left: 8,
                      right: 8,
                      top: 4,
                      bottom: 4,
                    ),
                    child: _buildUnattributedBanner(),
                  );
                }
                final row = _rows[_unattributedCount > 0 ? index - 1 : index];
                return RepaintBoundary(child: _buildPaymentCard(row));
              },
            ),
    );
  }

  /// بانر تقرير الاستثناءات: دفعات دخلت الإجماليات لكنها غير منسوبة
  /// لأي حجز معروف (لا معرف محلي ولا UUID قابل للحل) — تُعلن ولا تذوب
  /// (منطق refactor/performance-fixes-v2 — المرحلة 2.3).
  Widget _buildUnattributedBanner() {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: Colors.orange.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: Colors.orange.withValues(alpha: 0.6)),
      ),
      child: Row(
        children: [
          const Icon(
            Icons.warning_amber_rounded,
            size: 18,
            color: Colors.orange,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              'تنبيه استثناءات: $_unattributedCount دفعة '
              '(${CurrencyFormatter.formatAmount(_unattributedTotal)} ريال) غير منسوبة لحجز معروف '
              '— دخلت الإجماليات دون نزيل أو غرفة وتحتاج مراجعة ربط.',
              style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w600),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildPaymentCard(_PaymentReportRow row) {
    return Card(
      elevation: 0.5,
      margin: EdgeInsets.zero,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text(
                  _dateLabelFormat.format(row.paymentDate),
                  style: const TextStyle(
                    fontWeight: FontWeight.w600,
                    fontSize: 11,
                    color: Colors.grey,
                  ),
                ),
                Text(
                  CurrencyFormatter.formatAmount(row.amount),
                  style: const TextStyle(
                    fontWeight: FontWeight.bold,
                    fontSize: 13,
                    color: Colors.green,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Row(
              children: [
                const Icon(Icons.room, size: 13, color: Colors.blue),
                const SizedBox(width: 3),
                Text(
                  row.roomNumber,
                  style: const TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w500,
                  ),
                ),
                const SizedBox(width: 12),
                const Icon(Icons.person, size: 13, color: Colors.grey),
                const SizedBox(width: 3),
                Expanded(
                  child: Text(
                    row.payerName,
                    style: const TextStyle(fontSize: 11),
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 4),
            Row(
              children: [
                const Icon(Icons.payment, size: 13, color: Colors.grey),
                const SizedBox(width: 3),
                Text(
                  _translatePaymentMethod(row.payment.paymentMethod),
                  style: const TextStyle(fontSize: 10, color: Colors.grey),
                ),
                const Spacer(),
                Text(
                  '#${row.bookingCode}',
                  style: const TextStyle(fontSize: 10, color: Colors.grey),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildSummary() {
    final totalAll = _totalPaid + _totalOtherPaid;
    return Card(
      elevation: 0.5,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
        child: Column(
          children: [
            Row(
              children: [
                Expanded(
                  child: _buildSummaryTile(
                    'مدفوعات الغرفة',
                    CurrencyFormatter.formatAmount(_totalPaid),
                    Colors.green,
                  ),
                ),
                Container(width: 1, height: 28, color: Colors.grey.shade200),
                Expanded(
                  child: _buildSummaryTile(
                    'مدفوعات أخرى',
                    CurrencyFormatter.formatAmount(_totalOtherPaid),
                    Colors.teal,
                  ),
                ),
              ],
            ),
            const Divider(height: 16),
            Row(
              children: [
                Expanded(
                  child: _buildSummaryTile(
                    'إجمالي المدفوعات',
                    CurrencyFormatter.formatAmount(totalAll),
                    Colors.indigo,
                    isLarge: true,
                  ),
                ),
                Container(width: 1, height: 28, color: Colors.grey.shade200),
                Expanded(
                  child: _buildSummaryTile(
                    'المبلغ المتبقي',
                    CurrencyFormatter.formatAmount(_totalRemaining),
                    _totalRemaining > 0 ? Colors.red : Colors.green,
                    isLarge: true,
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  String _translatePaymentMethod(String value) {
    final normalized = value.toLowerCase();
    if (normalized.contains('cash') || normalized.contains('نقد')) {
      return 'نقداً';
    }
    if (normalized.contains('card') || normalized.contains('بطاق')) {
      return 'بطاقة';
    }
    if (normalized.contains('transfer') || normalized.contains('تحويل')) {
      return 'تحويل';
    }
    if (normalized.contains('check') || normalized.contains('شيك')) {
      return 'شيك';
    }
    return value;
  }

  static bool _isRoomPayment(String? revenueType) {
    if (revenueType == null || revenueType.isEmpty) {
      return true;
    }
    final r = revenueType.toLowerCase();
    return r == 'room' || r == 'غرفة' || r == 'إقامة';
  }

  Widget _buildSummaryTile(
    String label,
    String value,
    Color color, {
    bool isLarge = false,
  }) {
    return Column(
      children: [
        Text(
          value,
          style: TextStyle(
            fontWeight: FontWeight.bold,
            fontSize: isLarge ? 18 : 13,
            color: color,
          ),
        ),
        const SizedBox(height: 2),
        Text(
          label,
          style: TextStyle(
            fontSize: isLarge ? 12 : 10,
            color: isLarge ? Colors.black87 : Colors.grey,
            fontWeight: isLarge ? FontWeight.bold : FontWeight.normal,
          ),
        ),
      ],
    );
  }

  /// ✅ تحسين تحليل التاريخ: إرجاع null عند فشل التحليل بدلاً من DateTime.now()
  DateTime? _parseDateTime(String value) {
    final normalized = value.contains('T')
        ? value
        : value.replaceFirst(' ', 'T');
    try {
      return DateTime.parse(normalized);
    } catch (_) {
      // طباعة الخطأ (اختياري) وإرجاع null ليتجاهل المُستدعي السجل
      dlog(() => '_parseDateTime: فشل تحليل "$value"');
      return null;
    }
  }
}

// ------------ الكلاسات المساعدة (دون تغيير) ------------

class _PaymentReportRow {
  _PaymentReportRow({
    required this.paymentDate,
    required this.amount,
    required this.roomNumber,
    required this.payerName,
    required this.bookingId,
    required this.bookingCode,
    required this.booking,
    required this.payment,
  });

  final DateTime paymentDate;
  final double amount;
  final String roomNumber;
  final String payerName;
  final int? bookingId;
  final String bookingCode;
  final Booking? booking;
  final Payment payment;
}

class _PaymentsReportResult {
  _PaymentsReportResult({
    required this.rows,
    required this.totalPaid,
    required this.totalOtherPaid,
    required this.totalRemaining,
    required this.totalDue,
    this.unattributedCount = 0,
    this.unattributedTotal = 0,
  });

  final List<_PaymentReportRow> rows;
  final double totalPaid;
  final double totalOtherPaid;
  final double totalRemaining;
  final double totalDue;

  /// دفعات لم تُنسب لأي حجز معروف (لا معرف محلي ولا UUID قابل للحل)
  /// — تُعرض في تقرير الاستثناءات بدل أن تذوب في الإجماليات بلا نزيل.
  final int unattributedCount;
  final double unattributedTotal;
}
