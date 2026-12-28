import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';

import '../../components/app_scaffold.dart';
import '../../providers/auth_provider.dart';
import '../../providers/repository_providers.dart';
import '../../services/local_db.dart';
import '../../services/payment_void_service.dart';
import '../../utils/currency_formatter.dart';
import '../../utils/hotel_time_engine.dart';
import '../../utils/manual_sync_trigger.dart';
import '../../utils/performance_config.dart';
import '../../utils/time.dart';

class PaymentHistoryScreen extends ConsumerStatefulWidget {
  const PaymentHistoryScreen({super.key, this.bookingId});
  final String? bookingId;

  @override
  ConsumerState<PaymentHistoryScreen> createState() =>
      _PaymentHistoryScreenState();
}

class _PaymentHistoryScreenState extends ConsumerState<PaymentHistoryScreen> {
  String? _selectedRevenueType;
  String? _selectedPaymentMethod;
  DateTime? _fromDate;
  DateTime? _toDate;

  final List<String> _revenueTypes = ['room', 'service', 'deposit', 'other'];
  final List<String> _paymentMethods = ['نقدي', 'تحويل'];

  @override
  Widget build(BuildContext context) {
    final paymentsRepo = ref.watch(paymentsRepoProvider);
    final database = ref.watch(databaseProvider);

    return AppScaffold(
      title: 'تاريخ المدفوعات',
      actions: [
        IconButton(
          icon: const Icon(Icons.filter_list),
          tooltip: 'تصفية',
          onPressed: _showFilterDialog,
        ),
        IconButton(
          icon: const Icon(Icons.clear),
          tooltip: 'مسح التصفية',
          onPressed: _clearFilters,
        ),
      ],
      body: RepaintBoundary(
        child: Column(
          children: [
            if (_hasActiveFilters()) _buildActiveFiltersChips(),
            Expanded(
              child: widget.bookingId == null
                  ? _buildPaymentsList(paymentsRepo.watchAll())
                  : StreamBuilder<Booking?>(
                      stream:
                          (database.select(database.bookings)..where(
                                (t) => t.localUuid.equals(widget.bookingId!),
                              ))
                              .watchSingleOrNull(),
                      builder: (context, bookingSnap) {
                        if (bookingSnap.connectionState ==
                            ConnectionState.waiting) {
                          return const Center(
                            child: CircularProgressIndicator(),
                          );
                        }
                        if (bookingSnap.hasError) {
                          return Center(
                            child: Text(
                              'خطأ في جلب بيانات الحجز: ${bookingSnap.error}',
                            ),
                          );
                        }
                        final booking = bookingSnap.data;
                        if (booking == null) {
                          return const Center(
                            child: Text('لم يتم العثور على الحجز'),
                          );
                        }
                        return _buildPaymentsList(
                          paymentsRepo.paymentsByBooking(booking.id),
                        );
                      },
                    ),
            ),
          ],
        ),
      ), // RepaintBoundary
    );
  }

  Widget _buildPaymentsList(Stream<List<Payment>> stream) {
    return StreamBuilder<List<Payment>>(
      stream: stream,
      builder: (context, snapshot) {
        if (snapshot.connectionState == ConnectionState.waiting) {
          return const Center(child: CircularProgressIndicator());
        }

        if (snapshot.hasError) {
          return Center(
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(Icons.error_outline, size: 64, color: Colors.red.shade300),
                const SizedBox(height: 16),
                Text(
                  'حدث خطأ في تحميل البيانات',
                  style: Theme.of(context).textTheme.titleMedium,
                ),
                const SizedBox(height: 8),
                Text('${snapshot.error}'),
                const SizedBox(height: 16),
                ElevatedButton(
                  // ✅ إعادة المحاولة تُشغّل مزامنة فعلية من المصدر بدل مجرد
                  // setState الذي قد لا يُغيّر شيئاً لو كان الخطأ ثابتاً.
                  onPressed: () {
                    unawaited(
                      triggerManualCloudflareSync(
                        context,
                        ref,
                        showSuccessSnackbar: false,
                      ),
                    );
                    setState(() {});
                  },
                  child: const Text('إعادة المحاولة'),
                ),
              ],
            ),
          );
        }

        if (!snapshot.hasData || snapshot.data!.isEmpty) {
          return const Center(
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(Icons.payment_outlined, size: 64, color: Colors.grey),
                SizedBox(height: 16),
                Text(
                  'لا توجد مدفوعات مسجلة',
                  style: TextStyle(fontSize: 18, color: Colors.grey),
                ),
                SizedBox(height: 8),
                Text(
                  'عند إضافة مدفوعات جديدة ستظهر هنا',
                  style: TextStyle(color: Colors.grey),
                ),
              ],
            ),
          );
        }

        // الرصيد الفعلي: تُستثنى الدفعات الملغاة (voided) من القائمة
        // والإجمالي — متطابق مع تقارير المدفوعات المالية (محاذاة refactor).
        var payments = snapshot.data!.where((p) => !p.isVoided).toList();
        payments = _applyFilters(payments);

        if (payments.isEmpty) {
          return const Center(
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(Icons.filter_list_off, size: 64, color: Colors.grey),
                SizedBox(height: 16),
                Text(
                  'لا توجد مدفوعات تطابق الفلاتر المحددة',
                  style: TextStyle(fontSize: 16, color: Colors.grey),
                ),
                SizedBox(height: 8),
                Text(
                  'جرب تعديل الفلاتر أو إزالتها',
                  style: TextStyle(color: Colors.grey),
                ),
              ],
            ),
          );
        }

        // المعلّقة تظهر موسومة للحسم اليدوي لكنها لا تدخل الإجمالي
        // ولا العدد (قرار المالك) — ليست مالاً محتسباً بعد.
        final counted = payments.where((p) => !p.isPendingBalance).toList();
        final totalAmount = counted.fold<double>(
          0,
          (sum, payment) => sum + payment.amount.truncateToDouble(),
        );

        return Column(
          children: [
            Container(
              width: double.infinity,
              margin: const EdgeInsets.all(16),
              padding: const EdgeInsets.all(16),
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  colors: [Colors.green.shade400, Colors.green.shade600],
                ),
                borderRadius: BorderRadius.circular(12),
              ),
              child: Column(
                children: [
                  const Text(
                    'إجمالي المدفوعات',
                    style: TextStyle(color: Colors.white, fontSize: 16),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    CurrencyFormatter.formatAmount(totalAmount),
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 24,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    'عدد المدفوعات: ${counted.length}',
                    style: const TextStyle(color: Colors.white70, fontSize: 14),
                  ),
                ],
              ),
            ),
            Expanded(
              child: RefreshIndicator(
                onRefresh: () => triggerManualCloudflareSync(
                  context,
                  ref,
                  showSuccessSnackbar: false,
                ),
                child: ListView.builder(
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  scrollCacheExtent: optimizedScrollCacheExtent,
                  addAutomaticKeepAlives: false,
                  addRepaintBoundaries: false,
                  itemCount: payments.length,
                  itemBuilder: (context, index) {
                    final payment = payments[index];
                    return RepaintBoundary(
                      child: Card(
                        margin: const EdgeInsets.only(bottom: 8),
                        child: ListTile(
                          leading: Container(
                            padding: const EdgeInsets.all(8),
                            decoration: BoxDecoration(
                              color: _getPaymentMethodColor(
                                payment.paymentMethod,
                              ).withValues(alpha: 0.2),
                              borderRadius: BorderRadius.circular(8),
                            ),
                            child: Icon(
                              _getPaymentMethodIcon(payment.paymentMethod),
                              color: _getPaymentMethodColor(
                                payment.paymentMethod,
                              ),
                            ),
                          ),
                          title: Text(
                            CurrencyFormatter.formatAmount(payment.amount),
                            style: const TextStyle(
                              fontWeight: FontWeight.bold,
                              fontSize: 12,
                            ),
                          ),
                          subtitle: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              const SizedBox(height: 4),
                              Row(
                                children: [
                                  Icon(
                                    Icons.payment,
                                    size: 16,
                                    color: Colors.grey.shade600,
                                  ),
                                  const SizedBox(width: 4),
                                  Text(
                                    payment.paymentMethod,
                                    style: TextStyle(
                                      color: Colors.grey.shade700,
                                      fontSize: 10,
                                    ),
                                  ),
                                  const SizedBox(width: 12),
                                  Icon(
                                    Icons.category,
                                    size: 16,
                                    color: Colors.grey.shade600,
                                  ),
                                  const SizedBox(width: 4),
                                  Text(
                                    _getRevenueTypeLabel(payment.revenueType),
                                    style: TextStyle(
                                      color: Colors.grey.shade700,
                                      fontSize: 10,
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 2),
                              Row(
                                children: [
                                  Icon(
                                    Icons.calendar_today,
                                    size: 16,
                                    color: Colors.grey.shade600,
                                  ),
                                  const SizedBox(width: 4),
                                  Text(
                                    _formatPaymentDate(payment),
                                    style: TextStyle(
                                      color: Colors.grey.shade700,
                                      fontSize: 10,
                                    ),
                                  ),
                                ],
                              ),
                              if (payment.notes != null &&
                                  payment.notes!.isNotEmpty) ...[
                                const SizedBox(height: 2),
                                Row(
                                  children: [
                                    Icon(
                                      Icons.note,
                                      size: 16,
                                      color: Colors.grey.shade600,
                                    ),
                                    const SizedBox(width: 4),
                                    Expanded(
                                      child: Text(
                                        payment.notes!,
                                        style: TextStyle(
                                          color: Colors.grey.shade700,
                                          fontStyle: FontStyle.italic,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ],
                            ],
                          ),
                          trailing: payment.isPendingBalance
                              ? _pendingActions(payment)
                              : (payment.roomNumber != null
                                    ? Chip(
                                        label: Text(payment.roomNumber!),
                                        backgroundColor: Colors.blue.shade50,
                                      )
                                    : null),
                          onTap: () => _showPaymentDetails(payment),
                        ),
                      ),
                    );
                  },
                ),
              ),
            ),
          ],
        );
      },
    );
  }

  /// حسم فردي للمعلّقة بصلاحية payments.void: تأكيد مدفوعة أو
  /// إلغاء نهائي — باستثناء قاعدة اليوم الحالي (قرار مستقل).
  Widget _pendingActions(Payment payment) {
    final canResolve =
        ref.watch(authProvider).currentUser?.canVoidPayments ?? false;
    if (!canResolve) {
      return const Chip(
        label: Text('معلّقة — بانتظار الحسم'),
        backgroundColor: Colors.orange,
      );
    }
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        const Chip(
          label: Text('معلّقة'),
          backgroundColor: Colors.orange,
        ),
        IconButton(
          icon: const Icon(Icons.check_circle, color: Colors.green),
          tooltip: 'تأكيد مدفوعة',
          onPressed: () => unawaited(_confirmPending(payment)),
        ),
        IconButton(
          icon: const Icon(Icons.cancel, color: Colors.red),
          tooltip: 'إلغاء المعلّقة',
          onPressed: () => unawaited(_voidPending(payment)),
        ),
      ],
    );
  }

  Future<void> _confirmPending(Payment payment) async {
    final user = ref.read(authProvider).currentUser;
    final ok = await PaymentVoidService(ref.read(databaseProvider))
        .confirmPendingBalance(
          paymentUuid: payment.localUuid,
          authorized: user?.canVoidPayments ?? false,
        );
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          ok ? 'تم تأكيد الدفعة المعلّقة مدفوعة' : 'تعذر حسم الدفعة المعلّقة',
        ),
      ),
    );
  }

  Future<void> _voidPending(Payment payment) async {
    final user = ref.read(authProvider).currentUser;
    if (!(user?.canVoidPayments ?? false)) return;
    final ok = await PaymentVoidService(ref.read(databaseProvider)).voidPayment(
      paymentUuid: payment.localUuid,
      voidReason: 'إلغاء دفعة معلّقة عند الحسم اليدوي',
      voidedBy: user!.username,
    );
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(ok ? 'تم إلغاء الدفعة المعلّقة' : 'تعذر إلغاء الدفعة'),
      ),
    );
  }

  bool _hasActiveFilters() {
    return _selectedRevenueType != null ||
        _selectedPaymentMethod != null ||
        _fromDate != null ||
        _toDate != null;
  }

  Widget _buildActiveFiltersChips() {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      child: Wrap(
        spacing: 8,
        children: [
          if (_selectedRevenueType != null)
            Chip(
              label: Text(
                'النوع: ${_getRevenueTypeLabel(_selectedRevenueType!)}',
              ),
              onDeleted: () => setState(() => _selectedRevenueType = null),
            ),
          if (_selectedPaymentMethod != null)
            Chip(
              label: Text('الطريقة: $_selectedPaymentMethod'),
              onDeleted: () => setState(() => _selectedPaymentMethod = null),
            ),
          if (_fromDate != null)
            Chip(
              label: Text('من: ${Time.dateToString(_fromDate!)}'),
              onDeleted: () => setState(() => _fromDate = null),
            ),
          if (_toDate != null)
            Chip(
              label: Text('إلى: ${Time.dateToString(_toDate!)}'),
              onDeleted: () => setState(() => _toDate = null),
            ),
        ],
      ),
    );
  }

  List<Payment> _applyFilters(List<Payment> payments) {
    return payments.where((payment) {
      if (_selectedRevenueType != null &&
          payment.revenueType != _selectedRevenueType) {
        return false;
      }

      if (_selectedPaymentMethod != null &&
          payment.paymentMethod != _selectedPaymentMethod) {
        return false;
      }

      if (_fromDate != null || _toDate != null) {
        // ✅ (محاذاة refactor) الفلترة بمفتاح اليوم الفندقي الموحد (توقيت
        // الفندق Asia/Aden) لا بتحليل بتوقيت جهاز القارئ — تتطابق النتيجة
        // عبر الأجهزة ومع تقارير اليوم الفندقي.
        final hotelDayKey = HotelTimeEngine.resolvePaymentHotelDayKey(
          storedHotelDayKey: payment.hotelDayKey,
          paymentDate: payment.paymentDate,
        );
        if (hotelDayKey == null) return false;
        final fromKey = _fromDate == null
            ? null
            : Time.dateToString(_fromDate!);
        final toKey = _toDate == null ? null : Time.dateToString(_toDate!);
        if (fromKey != null && hotelDayKey.compareTo(fromKey) < 0) {
          return false;
        }
        if (toKey != null && hotelDayKey.compareTo(toKey) > 0) {
          return false;
        }
      }

      return true;
    }).toList();
  }

  /// تاريخ العرض: اليوم الفندقي + الوقت الفعلي بتوقيت الفندق.
  String _formatPaymentDate(Payment payment) {
    final date = HotelTimeEngine.paymentHotelDateTime(
      storedHotelDayKey: payment.hotelDayKey,
      paymentDate: payment.paymentDate,
    );
    return date == null
        ? payment.paymentDate
        : DateFormat('yyyy-MM-dd HH:mm').format(date);
  }

  void _showFilterDialog() {
    unawaited(
      showDialog<void>(
        context: context,
        builder: (ctx) => Directionality(
          textDirection: ui.TextDirection.rtl,
          child: StatefulBuilder(
            builder: (context, setDialogState) => AlertDialog(
              title: const Text('فلترة المدفوعات'),
              content: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    DropdownButtonFormField<String>(
                      initialValue: _revenueTypes.contains(_selectedRevenueType)
                          ? _selectedRevenueType
                          : null,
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
                          child: Text(
                            'جميع الأنواع',
                            style: TextStyle(
                              fontWeight: FontWeight.bold,
                              color: Theme.of(ctx).textTheme.bodyMedium?.color,
                            ),
                          ),
                        ),
                        ..._revenueTypes.map(
                          (type) => DropdownMenuItem(
                            value: type,
                            child: Text(
                              _getRevenueTypeLabel(type),
                              style: TextStyle(
                                fontWeight: FontWeight.bold,
                                color: Theme.of(
                                  ctx,
                                ).textTheme.bodyMedium?.color,
                              ),
                            ),
                          ),
                        ),
                      ],
                      onChanged: (value) =>
                          setDialogState(() => _selectedRevenueType = value),
                    ),
                    const SizedBox(height: 16),
                    DropdownButtonFormField<String>(
                      initialValue:
                          _paymentMethods.contains(_selectedPaymentMethod)
                          ? _selectedPaymentMethod
                          : null,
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
                          child: Text(
                            'جميع الطرق',
                            style: TextStyle(
                              fontWeight: FontWeight.bold,
                              color: Theme.of(ctx).textTheme.bodyMedium?.color,
                            ),
                          ),
                        ),
                        ..._paymentMethods.map(
                          (method) => DropdownMenuItem(
                            value: method,
                            child: Text(
                              method,
                              style: TextStyle(
                                fontWeight: FontWeight.bold,
                                color: Theme.of(
                                  ctx,
                                ).textTheme.bodyMedium?.color,
                              ),
                            ),
                          ),
                        ),
                      ],
                      onChanged: (value) =>
                          setDialogState(() => _selectedPaymentMethod = value),
                    ),
                    const SizedBox(height: 16),
                    ListTile(
                      title: const Text('من تاريخ'),
                      subtitle: Text(
                        _fromDate != null
                            ? Time.dateToString(_fromDate!)
                            : 'غير محدد',
                      ),
                      trailing: const Icon(Icons.calendar_today),
                      onTap: () async {
                        // الابتدائي/الأخير باليوم الفندقي الحالي بعدن
                        // لا تقويم الجهاز؛ والانقلاب يُصحح الطرف الآخر
                        // لليوم نفسه بدل قائمة فارغة.
                        final currentHotelDay = HotelTimeEngine.getHotelDay(
                          HotelTimeEngine.calculationMoment(),
                        );
                        final date = await showDatePicker(
                          context: ctx,
                          initialDate: _fromDate ?? currentHotelDay,
                          firstDate: DateTime(2020),
                          lastDate: currentHotelDay,
                        );
                        if (date != null) {
                          setDialogState(() {
                            _fromDate = date;
                            if (_toDate != null && _toDate!.isBefore(date)) {
                              _toDate = date;
                            }
                          });
                        }
                      },
                    ),
                    ListTile(
                      title: const Text('إلى تاريخ'),
                      subtitle: Text(
                        _toDate != null
                            ? Time.dateToString(_toDate!)
                            : 'غير محدد',
                      ),
                      trailing: const Icon(Icons.calendar_today),
                      onTap: () async {
                        final currentHotelDay = HotelTimeEngine.getHotelDay(
                          HotelTimeEngine.calculationMoment(),
                        );
                        final date = await showDatePicker(
                          context: ctx,
                          initialDate: _toDate ?? currentHotelDay,
                          firstDate: DateTime(2020),
                          lastDate: currentHotelDay,
                        );
                        if (date != null) {
                          setDialogState(() {
                            _toDate = date;
                            if (_fromDate != null && _fromDate!.isAfter(date)) {
                              _fromDate = date;
                            }
                          });
                        }
                      },
                    ),
                  ],
                ),
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.of(ctx).pop(),
                  child: const Text('إلغاء'),
                ),
                ElevatedButton(
                  onPressed: () {
                    setState(() {});
                    Navigator.of(ctx).pop();
                  },
                  child: const Text('تطبيق الفلاتر'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  void _clearFilters() {
    setState(() {
      _selectedRevenueType = null;
      _selectedPaymentMethod = null;
      _fromDate = null;
      _toDate = null;
    });
  }

  void _showPaymentDetails(Payment payment) {
    unawaited(
      showDialog<void>(
        context: context,
        builder: (ctx) => Directionality(
          textDirection: ui.TextDirection.rtl,
          child: AlertDialog(
            title: const Text('تفاصيل الدفعة'),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                _buildDetailRow(
                  'المبلغ',
                  CurrencyFormatter.formatAmount(payment.amount),
                ),
                _buildDetailRow('طريقة الدفع', payment.paymentMethod),
                _buildDetailRow(
                  'نوع الإيراد',
                  _getRevenueTypeLabel(payment.revenueType),
                ),
                _buildDetailRow('التاريخ', _formatPaymentDate(payment)),
                if (payment.roomNumber != null)
                  _buildDetailRow('رقم الغرفة', payment.roomNumber!),
                if (payment.notes != null && payment.notes!.isNotEmpty)
                  _buildDetailRow('ملاحظات', payment.notes!),
              ],
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(ctx).pop(),
                child: const Text('إغلاق'),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildDetailRow(String label, String value) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        children: [
          SizedBox(
            width: 80,
            child: Text(
              '$label:',
              style: const TextStyle(fontWeight: FontWeight.bold),
            ),
          ),
          Expanded(child: Text(value)),
        ],
      ),
    );
  }

  String _getRevenueTypeLabel(String type) {
    switch (type) {
      case 'room':
        return 'إيراد غرفة';
      case 'service':
        return 'خدمات إضافية';
      case 'deposit':
        return 'عربون';
      case 'other':
        return 'أخرى';
      default:
        return type;
    }
  }

  Color _getPaymentMethodColor(String method) {
    switch (method) {
      case 'نقدي':
        return Colors.green;
      case 'بطاقة':
        return Colors.blue;
      case 'تحويل':
        return Colors.orange;
      case 'شيك':
        return Colors.purple;
      default:
        return Colors.grey;
    }
  }

  IconData _getPaymentMethodIcon(String method) {
    switch (method) {
      case 'نقدي':
        return Icons.money;
      case 'بطاقة':
        return Icons.credit_card;
      case 'تحويل':
        return Icons.account_balance;
      case 'شيك':
        return Icons.receipt_long;
      default:
        return Icons.payment;
    }
  }
}
