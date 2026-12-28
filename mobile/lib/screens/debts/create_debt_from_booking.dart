import 'dart:async';
import 'dart:ui' as ui;

import 'package:drift/drift.dart' hide Column;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';

import '../../providers/appwrite_providers.dart';
import '../../providers/repository_providers.dart';
import '../../services/local_db.dart';
import '../../utils/hotel_time_engine.dart';
import '../../utils/currency_formatter.dart';
import '../../utils/english_digits_input_formatter.dart';
import '../../utils/root_save_notifications.dart';
import '../../utils/status_utils.dart';

class CreateDebtFromBookingScreen extends ConsumerStatefulWidget {
  const CreateDebtFromBookingScreen({super.key});

  @override
  ConsumerState<CreateDebtFromBookingScreen> createState() =>
      _CreateDebtFromBookingScreenState();
}

class _CreateDebtFromBookingScreenState
    extends ConsumerState<CreateDebtFromBookingScreen> {
  Booking? _selectedBooking;
  final ValueNotifier<bool> _isComputing = ValueNotifier<bool>(false);
  final ValueNotifier<bool> _isProcessing = ValueNotifier<bool>(false);
  _DebtData? _debtData;

  DateTime _fromDate = DateTime.now();
  DateTime _toDate = DateTime.now();
  final _amountController = TextEditingController();
  final _notesController = TextEditingController();
  final _dateFormat = DateFormat('yyyy-MM-dd', 'en_US');
  static const _titleStyle = TextStyle(
    fontSize: 14,
    fontWeight: FontWeight.bold,
  );
  static const _labelStyle = TextStyle(
    fontSize: 13,
    fontWeight: FontWeight.bold,
  );
  static const _fieldStyle = TextStyle(
    fontSize: 12,
    fontWeight: FontWeight.bold,
  );

  @override
  void dispose() {
    _amountController.dispose();
    _notesController.dispose();
    _isComputing.dispose();
    _isProcessing.dispose();
    super.dispose();
  }

  String _formatDate(DateTime date) => _dateFormat.format(date);

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: !_hasUnsavedChanges,
      onPopInvokedWithResult: (didPop, result) {
        if (didPop) {
          return;
        }
        _showDiscardDialog(context);
      },
      child: Scaffold(
        appBar: AppBar(title: const Text('إنشاء دين من حجز')),
        body: SingleChildScrollView(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _buildBookingSelector(),
              if (_selectedBooking != null) ...[
                const SizedBox(height: 16),
                _buildBookingInfo(),
                const SizedBox(height: 16),
                _buildDateRangeSelector(),
                const SizedBox(height: 16),
                _buildComputeButton(),
                if (_debtData != null) ...[
                  const SizedBox(height: 16),
                  _buildDebtSummary(),
                  const SizedBox(height: 16),
                  _buildAmountField(),
                  const SizedBox(height: 16),
                  _buildNotesField(),
                  const SizedBox(height: 24),
                  _buildCreateButton(),
                ],
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildBookingSelector() {
    // ✅ استبدال StreamBuilder بـ Riverpod provider
    // مصدر نشط مفلتر في SQL بلا LIMIT — الفلتر المحلي أدناه يبقى
    // حارساً (خروج فعلي مسجل) بنفس الدلالات.
    final bookingsAsync = ref.watch(activeBookingsForDebtProvider);
    // نشطة فعلاً فقط: مكتمل/ملغى بأي لغة حالة أو خروج فعلي مسجل
    // لا يُنشأ منه دين يدوي جديد.
    final bookings = (bookingsAsync.valueOrNull ?? [])
        .where(
          (b) =>
              b.deletedAt == null &&
              (StatusUtils.isActiveBooking(b.status) ||
                  const {
                    'مؤكد',
                    'مسجل دخول',
                    'checked_in',
                    'checked-in',
                  }.contains(b.status.trim().toLowerCase())) &&
              (b.actualCheckout == null || b.actualCheckout!.isEmpty),
        )
        .toList();

    if (bookingsAsync.isLoading) {
      return const Center(child: CircularProgressIndicator());
    }
    if (bookings.isEmpty) {
      return const Card(
        child: Padding(
          padding: EdgeInsets.all(16),
          child: Text('لا توجد حجوزات نشطة'),
        ),
      );
    }
    final dropdownColor = Theme.of(context).textTheme.bodyMedium?.color;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('اختر الحجز', style: _titleStyle),
            const SizedBox(height: 8),
            DropdownButtonFormField<Booking>(
              initialValue: bookings.contains(_selectedBooking)
                  ? _selectedBooking
                  : null,
              isExpanded: true,
              style: _fieldStyle.copyWith(color: dropdownColor),
              decoration: const InputDecoration(
                border: OutlineInputBorder(),
                contentPadding: EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 8,
                ),
              ),
              items: bookings.map((booking) {
                return DropdownMenuItem(
                  value: booking,
                  child: Text(
                    '${booking.roomNumber} - ${booking.guestName}',
                    overflow: TextOverflow.ellipsis,
                    style: _fieldStyle.copyWith(color: dropdownColor),
                  ),
                );
              }).toList(),
              onChanged: (booking) {
                setState(() {
                  _selectedBooking = booking;
                  _debtData = null;
                  if (booking != null) {
                    final checkin = DateTime.tryParse(booking.checkinDate);
                    if (checkin != null) {
                      _fromDate = checkin;
                      _toDate = _resolveCheckout(booking);
                    }
                  }
                });
              },
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildBookingInfo() {
    final booking = _selectedBooking!;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('معلومات الحجز', style: _titleStyle),
            const SizedBox(height: 8),
            _buildInfoRow('الغرفة', booking.roomNumber),
            _buildInfoRow('الضيف', booking.guestName),
            _buildInfoRow('الهوية', booking.guestIdNumber),
            _buildInfoRow('تاريخ الدخول', booking.checkinDate.split(' ')[0]),
            if (booking.checkoutDate != null)
              _buildInfoRow(
                'تاريخ الخروج',
                booking.checkoutDate!.split(' ')[0],
              ),
            _buildInfoRow('الحالة', booking.status),
            _buildInfoRow(
              'الإجمالي المستحق',
              CurrencyFormatter.formatAmount(booking.totalDueCached),
            ),
            _buildInfoRow(
              'المدفوع',
              CurrencyFormatter.formatAmount(booking.totalPaidCached),
            ),
            _buildInfoRow(
              'المتبقي',
              CurrencyFormatter.formatAmount(booking.remainingBalanceCached),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildInfoRow(String label, String value) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(
        children: [
          SizedBox(
            width: 110,
            child: Text(
              '$label:',
              style: const TextStyle(
                color: Colors.grey,
                fontSize: 13,
                fontWeight: FontWeight.bold,
              ),
            ),
          ),
          Expanded(child: Text(value, style: _fieldStyle)),
        ],
      ),
    );
  }

  Widget _buildDateRangeSelector() {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('فترة الدين', style: _titleStyle),
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  child: _buildDateField(
                    'من',
                    _fromDate,
                    (date) => setState(() => _fromDate = date),
                  ),
                ),
                const SizedBox(width: 16),
                Expanded(
                  child: _buildDateField(
                    'إلى',
                    _toDate,
                    (date) => setState(() => _toDate = date),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildDateField(
    String label,
    DateTime date,
    ValueChanged<DateTime> onChanged,
  ) {
    return InkWell(
      onTap: () async {
        final picked = await showDatePicker(
          context: context,
          initialDate: date,
          firstDate: DateTime(2020),
          lastDate: DateTime.now().add(const Duration(days: 365)),
        );
        if (picked != null) {
          onChanged(picked);
        }
      },
      child: InputDecorator(
        decoration: InputDecoration(
          labelText: label,
          labelStyle: _labelStyle,
          floatingLabelStyle: _labelStyle,
          border: const OutlineInputBorder(),
          suffixIcon: const Icon(Icons.calendar_today, size: 18),
        ),
        child: Text(_formatDate(date), style: _fieldStyle),
      ),
    );
  }

  Widget _buildComputeButton() {
    return ValueListenableBuilder<bool>(
      valueListenable: _isComputing,
      builder: (context, isComputing, _) {
        return ElevatedButton.icon(
          onPressed: isComputing ? null : _computeDebt,
          icon: isComputing
              ? const SizedBox(
                  width: 20,
                  height: 20,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Icon(Icons.calculate),
          label: Text(isComputing ? 'جاري الحساب...' : 'احسب الدين'),
        );
      },
    );
  }

  Future<void> _computeDebt() async {
    if (_selectedBooking == null || _isComputing.value || _isProcessing.value) {
      return;
    }

    _isComputing.value = true;

    try {
      final booking = _selectedBooking!;
      final nights = _toDate.difference(_fromDate).inDays;
      if (nights <= 0) {
        _showError('فترة غير صالحة');
        return;
      }

      // ريالات صحيحة مقتطعة، وسقف بمتبقي الحجز الفعلي ناقص تغطية
      // ديونه غير المسددة القائمة فلا تكرار ولا دين فوق المستحق.
      final dueWhole = CurrencyFormatter.truncateAmount(
        booking.totalDueCached,
      ).clamp(0, double.infinity).toDouble();
      final paidWhole = CurrencyFormatter.truncateAmount(
        booking.totalPaidCached,
      ).clamp(0, double.infinity).toDouble();
      final nightlyRate = booking.totalNightsCached > 0
          ? CurrencyFormatter.truncateAmount(
              dueWhole / booking.totalNightsCached,
            )
          : 0.0;
      final total = booking.totalNightsCached > 0
          ? CurrencyFormatter.truncateAmount(
              dueWhole * nights / booking.totalNightsCached,
            )
          : 0.0;
      final cap = await _uncoveredCap(booking, ref.read(databaseProvider));

      if (!mounted) {
        return;
      }
      setState(() {
        _debtData = _DebtData(
          nights: nights,
          roomRate: nightlyRate,
          total: total,
          paid: paidWhole,
          cap: cap,
        );
        _amountController.text = CurrencyFormatter.formatAmount(
          _debtData!.remaining,
        );
      });
      if (cap <= 0) {
        _showError('متبقي هذا الحجز مغطى بدين قائم أو لا متبقي عليه');
      }
    } finally {
      if (mounted) {
        _isComputing.value = false;
      }
    }
  }

  Widget _buildDebtSummary() {
    final data = _debtData!;
    return Card(
      color: Colors.orange.shade50,
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('ملخص الدين', style: _titleStyle),
            const SizedBox(height: 8),
            _buildInfoRow('عدد الليالي', '${data.nights}'),
            _buildInfoRow(
              'سعر الليلة',
              CurrencyFormatter.formatAmount(data.roomRate),
            ),
            _buildInfoRow(
              'الإجمالي',
              CurrencyFormatter.formatAmount(data.total),
            ),
            _buildInfoRow('المدفوع', CurrencyFormatter.formatAmount(data.paid)),
            const Divider(),
            _buildInfoRow(
              'المتبقي (الدين)',
              CurrencyFormatter.formatAmount(data.remaining),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildAmountField() {
    return TextFormField(
      controller: _amountController,
      keyboardType: TextInputType.number,
      inputFormatters: const [englishIntegerInputFormatter],
      style: _fieldStyle,
      decoration: const InputDecoration(
        labelText: 'مبلغ الدين',
        labelStyle: _labelStyle,
        floatingLabelStyle: _labelStyle,
        border: OutlineInputBorder(),
        prefixIcon: Icon(Icons.attach_money),
      ),
    );
  }

  Widget _buildNotesField() {
    return TextFormField(
      controller: _notesController,
      maxLines: 3,
      style: _fieldStyle,
      decoration: const InputDecoration(
        labelText: 'ملاحظات',
        labelStyle: _labelStyle,
        floatingLabelStyle: _labelStyle,
        border: OutlineInputBorder(),
        prefixIcon: Icon(Icons.note),
      ),
    );
  }

  Widget _buildCreateButton() {
    return ValueListenableBuilder<bool>(
      valueListenable: _isProcessing,
      builder: (context, isProcessing, _) {
        return ElevatedButton.icon(
          onPressed: isProcessing ? null : _createDebt,
          style: ElevatedButton.styleFrom(
            backgroundColor: Colors.orange,
            foregroundColor: Colors.white,
            padding: const EdgeInsets.symmetric(vertical: 16),
          ),
          icon: isProcessing
              ? const SizedBox(
                  width: 20,
                  height: 20,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: Colors.white,
                  ),
                )
              : const Icon(Icons.add),
          label: Text(isProcessing ? 'جاري الإنشاء...' : 'إنشاء الدين'),
        );
      },
    );
  }

  /// سقف الدين الجديد: متبقي الحجز مقتطعاً ناقص تغطية ديونه غير
  /// المسددة القائمة (بالحجز المحلي أو UUID الحجز).
  Future<double> _uncoveredCap(Booking booking, AppDatabase db) async {
    final bookingUuid = booking.localUuid.trim();
    final debts =
        await (db.select(db.debts)..where(
              (t) =>
                  t.deletedAt.isNull() &
                  (bookingUuid.isEmpty
                      ? t.bookingLocalId.equals(booking.id)
                      : t.bookingLocalId.equals(booking.id) |
                            t.bookingUuidCache.equals(bookingUuid)),
            ))
            .get();
    final covered = debts
        .where((d) => d.isSettled != 1 && d.remainingAmount > 0)
        .fold<double>(
          0,
          (sum, d) => sum + CurrencyFormatter.truncateAmount(d.remainingAmount),
        );
    final bookingRemaining = CurrencyFormatter.truncateAmount(
      booking.remainingBalanceCached,
    ).clamp(0, double.infinity).toDouble();
    return (bookingRemaining - covered).clamp(0, double.infinity).toDouble();
  }

  Future<void> _createDebt() async {
    // منع الإرسال المزدوج حتى قبل إعادة بناء الزر المعطّل.
    if (_isProcessing.value || _selectedBooking == null || _debtData == null) {
      return;
    }

    final parsed = CurrencyFormatter.parseAmount(_amountController.text);
    final amount = parsed == null
        ? null
        : CurrencyFormatter.truncateAmount(parsed);
    if (amount == null || amount <= 0) {
      _showError('يرجى إدخال مبلغ صحيح بريالات كاملة');
      return;
    }
    if (amount > _debtData!.remaining) {
      _showError(
        'المبلغ يتجاوز متبقي الحجز غير المغطى بدين قائم '
        '(${CurrencyFormatter.formatAmount(_debtData!.remaining)} ريال)',
      );
      return;
    }

    // التقاط المسار والهوية والخدمات والقيم قبل أي await: إن فُكّت
    // الشاشة أثناء الإنشاء تصل إشارة النجاح عبر القناة الجذرية مرة
    // واحدة، ولا يُلمس ref/المتحكمات بعد فكّها.
    final routeCapture = SaveRouteCapture.of(context);
    final saveEventId = RootSaveNotifications.instance.newEventId(
      'create_debt_from_booking',
    );
    final booking = _selectedBooking!;
    final debtsRepo = ref.read(debtsRepoProvider);
    final database = ref.read(databaseProvider);
    final syncManager = ref.read(appwriteSyncManagerProvider);
    final fromDate = _fromDate;
    final toDate = _toDate;
    final note = _notesController.text.isNotEmpty
        ? _notesController.text
        : null;

    _isProcessing.value = true;

    try {
      // إعادة فحص التغطية لحظة الإنشاء: دين أُنشئ بعد الحساب لا يكرر.
      if (amount > await _uncoveredCap(booking, database)) {
        RootSaveNotifications.instance.showMessageOnce(
          eventId: '$saveEventId:covered',
          message: 'متبقي الحجز صار مغطى بدين قائم — أعد الحساب',
          backgroundColor: Colors.red,
        );
        return;
      }
      // تاريخا تصنيف الدين: مفتاح اليوم الفندقي الحالي (عند 01:00
      // يوم 25 يُكتب 2026-12-24) لا التاريخ التقويمي.
      final hotelDayKey = HotelTimeEngine.getHotelDayKey();

      await debtsRepo.create(
        bookingLocalId: booking.id,
        guestName: booking.guestName,
        checkinDate: _formatDate(fromDate),
        checkoutDate: _formatDate(toDate),
        dateRecorded: hotelDayKey,
        debtReason:
            'دين من حجز الغرفة ${booking.roomNumber} للفترة ${_formatDate(fromDate)} - ${_formatDate(toDate)}',
        totalAmount: amount,
        paidAmount: 0,
        paymentDate: hotelDayKey,
        note: note,
      );

      // ✅ رفع فوري لدين جديد منشأ من حجز إلى Appwrite Cloud.
      unawaited(syncManager.pushLocalChanges());

      RootSaveNotifications.instance.showMessageOnce(
        eventId: saveEventId,
        message:
            'تم إنشاء الدين بمبلغ ${CurrencyFormatter.formatAmount(amount)}',
        backgroundColor: Colors.green,
      );
      routeCapture.popIfCurrent();
    } catch (e) {
      RootSaveNotifications.instance.showMessageOnce(
        eventId: '$saveEventId:error',
        message: 'حدث خطأ: $e',
        backgroundColor: Colors.red,
      );
    } finally {
      if (mounted) {
        _isProcessing.value = false;
      }
    }
  }

  void _showError(String message) {
    if (!mounted) {
      return;
    }
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message), backgroundColor: Colors.red),
    );
  }

  DateTime _resolveCheckout(Booking booking) {
    if (booking.actualCheckout != null && booking.actualCheckout!.isNotEmpty) {
      final actual = DateTime.tryParse(booking.actualCheckout!);
      if (actual != null) {
        return actual;
      }
    }
    if (booking.checkoutDate != null && booking.checkoutDate!.isNotEmpty) {
      final checkout = DateTime.tryParse(booking.checkoutDate!);
      if (checkout != null) {
        return checkout;
      }
    }
    return DateTime.now();
  }

  bool get _hasUnsavedChanges =>
      _selectedBooking != null ||
      _debtData != null ||
      _amountController.text.isNotEmpty ||
      _notesController.text.isNotEmpty;

  void _showDiscardDialog(BuildContext context) {
    // أثناء إنشاء الدين لا مغادرة بتأكيد تجاهل؛ النتيجة تصل جذرياً.
    if (_isProcessing.value) {
      return;
    }
    unawaited(
      showDialog<void>(
        context: context,
        builder: (ctx) => Directionality(
          textDirection: ui.TextDirection.rtl,
          child: AlertDialog(
            title: const Text('تأكيد'),
            content: const Text('هل تريد المغادرة بدون حفظ التغييرات؟'),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: const Text('لا'),
              ),
              TextButton(
                onPressed: () {
                  Navigator.pop(ctx);
                  Navigator.of(context).pop();
                },
                child: const Text('نعم'),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _DebtData {
  const _DebtData({
    required this.nights,
    required this.roomRate,
    required this.total,
    required this.paid,
    this.cap = double.infinity,
  });
  final int nights;
  final double roomRate;
  final double total;
  final double paid;

  /// سقف الدين الجديد: متبقي الحجز بعد تغطية ديونه القائمة.
  final double cap;

  double get remaining => CurrencyFormatter.truncateAmount(
    total - paid,
  ).clamp(0, cap < 0 ? 0 : cap).toDouble();
}
