import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../components/app_scaffold.dart';
import '../../providers/repository_providers.dart';
import '../../services/local_db.dart';
import '../../services/salary_entitlement_service.dart';
import '../../utils/hotel_time_engine.dart';
import '../../utils/currency_formatter.dart';
import '../../utils/debug_log.dart';
import '../../utils/root_save_notifications.dart';

class SalaryEntitlementsScreen extends ConsumerStatefulWidget {
  const SalaryEntitlementsScreen({super.key});

  @override
  ConsumerState<SalaryEntitlementsScreen> createState() =>
      _SalaryEntitlementsScreenState();
}

class _SalaryEntitlementsScreenState
    extends ConsumerState<SalaryEntitlementsScreen>
    with WidgetsBindingObserver {
  late SalaryEntitlementService _service;
  List<SalaryEntitlement> _entitlements = [];
  Map<String, dynamic> _summary = {};
  bool _isLoading = true;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _service = SalaryEntitlementService(ref.read(databaseProvider));
    unawaited(_loadData());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // ✅ تحديث تلقائي عند العودة للتطبيق
    if (state == AppLifecycleState.resumed) {
      unawaited(_loadData());
    }
  }

  Future<void> _loadData() async {
    setState(() => _isLoading = true);
    try {
      _summary = await _service.getSummary();
      _entitlements = _summary['entitlements'] as List<SalaryEntitlement>;
    } catch (e) {
      dlog(() => '❌ salary entitlements load failed: $e');
      RootSaveNotifications.instance.showMessage(
        scope: 'salary_entitlements_load',
        message: 'فشل تحميل بيانات الرواتب — حاول مجدداً',
        backgroundColor: Colors.red,
      );
    } finally {
      if (mounted) {
        setState(() => _isLoading = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return AppScaffold(
      title: 'استحقاقات الرواتب',
      actions: [
        IconButton(
          onPressed: _loadData,
          icon: const Icon(Icons.refresh),
          tooltip: 'تحديث',
        ),
      ],
      body: _isLoading
          ? const Center(child: CircularProgressIndicator())
          : _entitlements.isEmpty
          ? const Center(
              child: Text(
                'لا يوجد موظفين نشطين',
                style: TextStyle(fontSize: 12),
              ),
            )
          : RefreshIndicator(onRefresh: _loadData, child: _buildContent()),
    );
  }

  Widget _buildContent() {
    // ✅ ListView.builder: lazy rendering — يُحمّل فقط العناصر المرئية
    // بدلاً من تحميل كل الموظفين دفعة واحدة
    return ListView.builder(
      padding: const EdgeInsets.all(12),
      itemCount: _entitlements.length + 3, // +3: summary + text + spacing
      itemBuilder: (context, index) {
        if (index == 0) return _buildSummaryCard();
        if (index == 1) return const SizedBox(height: 8);
        if (index == 2) {
          return const Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'تفاصيل الموظفين:',
                style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold),
              ),
              SizedBox(height: 8),
            ],
          );
        }
        final entitlement = _entitlements[index - 3];
        return RepaintBoundary(child: _buildEmployeeCard(entitlement));
      },
    );
  }

  Widget _buildSummaryCard() {
    return Card(
      color: Colors.blue.shade50,
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              'ملخص الاستحقاقات',
              style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 8),
            _row('عدد الموظفين', '${_summary['count'] ?? 0}'),
            _row(
              'إجمالي الاستحقاقات',
              CurrencyFormatter.formatAmount(
                (_summary['totalEntitlements'] as num?)?.toDouble() ?? 0.0,
              ),
              Colors.green,
            ),
            _row(
              'إجمالي السحبيات',
              CurrencyFormatter.formatAmount(
                (_summary['totalWithdrawals'] as num?)?.toDouble() ?? 0.0,
              ),
              Colors.orange,
            ),
            // ✅ إضافة: إجمالي السلف
            _row(
              'إجمالي السلف',
              CurrencyFormatter.formatAmount(
                (_summary['totalAdvances'] as num?)?.toDouble() ?? 0.0,
              ),
              Colors.indigo,
            ),
            _row(
              'إجمالي الخصومات',
              CurrencyFormatter.formatAmount(
                (_summary['totalDeductions'] as num?)?.toDouble() ?? 0.0,
              ),
              Colors.red,
            ),
            const Divider(),
            _row(
              'صافي المستحقات',
              CurrencyFormatter.formatAmount(
                (_summary['totalNet'] as num?)?.toDouble() ?? 0.0,
              ),
              Colors.blue.shade700,
              true,
            ),
          ],
        ),
      ),
    );
  }

  Widget _row(String label, String value, [Color? color, bool bold = false]) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Text(label, style: const TextStyle(fontSize: 12)),
          Text(
            value,
            style: TextStyle(
              fontSize: 12,
              color: color,
              fontWeight: bold ? FontWeight.bold : FontWeight.normal,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildEmployeeCard(SalaryEntitlement ent) {
    final isPositive = ent.netEntitlement >= 0;
    return Card(
      margin: const EdgeInsets.only(bottom: 6),
      clipBehavior: Clip.antiAlias,
      child: ExpansionTile(
        dense: true,
        tilePadding: const EdgeInsets.symmetric(horizontal: 10),
        childrenPadding: const EdgeInsets.symmetric(
          horizontal: 10,
          vertical: 6,
        ),
        title: Text(
          ent.employee.name,
          style: const TextStyle(fontSize: 11, fontWeight: FontWeight.bold),
        ),
        subtitle: Text(
          'المتبقي: ${CurrencyFormatter.formatAmount(ent.netEntitlement)}',
          style: TextStyle(
            fontSize: 10,
            color: isPositive ? Colors.green : Colors.red,
          ),
        ),
        children: [
          _row('تاريخ التعيين', _formatDate(ent.hireDate)),
          _row('مدة العمل', '${ent.totalMonthsWorked} شهر'),
          _row(
            'الراتب الشهري',
            CurrencyFormatter.formatAmount(ent.basicSalary),
          ),
          const Divider(height: 6),
          _row(
            'إجمالي الاستحقاق',
            CurrencyFormatter.formatAmount(ent.totalEntitlement),
            Colors.green,
          ),
          _row(
            'السحبيات',
            '- ${CurrencyFormatter.formatAmount(ent.totalWithdrawals)}',
            Colors.orange,
          ),
          _row(
            'السلف',
            '- ${CurrencyFormatter.formatAmount(ent.totalAdvances)}',
            Colors.indigo,
          ),
          if (ent.totalAdvances > 0)
            _row(
              'رصيد السلف المتبقي',
              CurrencyFormatter.formatAmount(ent.advanceBalance),
              ent.advanceBalance > 0 ? Colors.indigo.shade300 : Colors.grey,
            ),
          _row(
            'الخصومات',
            '- ${CurrencyFormatter.formatAmount(ent.totalDeductions)}',
            Colors.red,
          ),
          const Divider(height: 6),
          _row(
            'المتبقي',
            CurrencyFormatter.formatAmount(ent.netEntitlement),
            isPositive ? Colors.green : Colors.red,
            true,
          ),
          const SizedBox(height: 6),
          _buildMonthlyCycleCard(ent.employee),
          if (ent.transactions.isNotEmpty) ...[
            const Divider(height: 6),
            Align(
              alignment: Alignment.centerRight,
              child: Text(
                'آخر المعاملات:',
                style: TextStyle(
                  fontSize: 10,
                  fontWeight: FontWeight.w600,
                  color: Colors.grey.shade700,
                ),
              ),
            ),
            const SizedBox(height: 2),
            ...ent.transactions.take(6).map(_buildTransactionRow),
          ],
        ],
      ),
    );
  }

  /// ✅ تحسين: عرض المعاملة بالفئة والوصف واللون المناسب
  Widget _buildTransactionRow(SalaryTransaction tx) {
    final Color typeColor;
    final IconData typeIcon;
    switch (tx.type) {
      case 'سلفة':
        typeColor = Colors.indigo;
        typeIcon = Icons.account_balance_wallet;
      case 'سحب':
        typeColor = Colors.orange;
        typeIcon = Icons.payments;
      case 'خصم':
        typeColor = Colors.red;
        typeIcon = Icons.remove_circle_outline;
      default:
        typeColor = Colors.grey;
        typeIcon = Icons.circle;
    }

    // تاريخ العرض: اليوم الفندقي المحلول (المخزّن يغلب).
    final dateStr =
        HotelTimeEngine.resolveHotelDayKey(
          storedHotelDayKey: tx.hotelDayKey,
          date: tx.date,
        ) ??
        (tx.date.length > 10 ? tx.date.substring(0, 10) : tx.date);

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(
        children: [
          // أيقونة النوع
          Icon(typeIcon, size: 12, color: typeColor),
          const SizedBox(width: 4),
          // الفئة (سحب راتب / سلفة / خصم / غياب)
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
            decoration: BoxDecoration(
              color: typeColor.withValues(alpha: 0.1),
              borderRadius: BorderRadius.circular(4),
            ),
            child: Text(
              tx.category ?? tx.type,
              style: TextStyle(
                fontSize: 9,
                color: typeColor,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
          const SizedBox(width: 6),
          // الوصف
          Expanded(
            child: Text(
              tx.note ?? '',
              style: const TextStyle(fontSize: 10, color: Colors.black87),
              overflow: TextOverflow.ellipsis,
              maxLines: 1,
            ),
          ),
          const SizedBox(width: 4),
          // المبلغ
          Text(
            CurrencyFormatter.formatAmount(tx.amount),
            style: TextStyle(
              fontSize: 10,
              fontWeight: FontWeight.w600,
              color: typeColor,
            ),
          ),
          const SizedBox(width: 6),
          // التاريخ
          Text(
            dateStr,
            style: TextStyle(fontSize: 9, color: Colors.grey.shade600),
          ),
        ],
      ),
    );
  }

  String _formatDate(DateTime d) =>
      '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

  /// ✅ بطاقة الدورة الشهرية الحالية — مصغّرة
  Widget _buildMonthlyCycleCard(Employee employee) {
    return FutureBuilder<MonthlySalaryCycle>(
      future: _service.calculateCurrentCycle(employee),
      builder: (context, snapshot) {
        if (!snapshot.hasData) {
          return const Padding(
            padding: EdgeInsets.all(4),
            child: Center(child: CircularProgressIndicator(strokeWidth: 1.5)),
          );
        }
        final cycle = snapshot.data!;
        final calculation = cycle.calculation;
        final remaining = calculation.remainingBalance;
        final hasExceeded = calculation.hasExceeded;
        final hasCarryOver = calculation.carriedOverFromPrevious > 0;

        return Container(
          width: double.infinity,
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
          decoration: BoxDecoration(
            color: hasExceeded
                ? Colors.red.shade50
                : (hasCarryOver ? Colors.orange.shade50 : Colors.blue.shade50),
            borderRadius: BorderRadius.circular(6),
            border: Border.all(
              color: hasExceeded
                  ? Colors.red.shade200
                  : (hasCarryOver
                        ? Colors.orange.shade200
                        : Colors.blue.shade200),
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(
                    Icons.calendar_month,
                    size: 12,
                    color: hasExceeded ? Colors.red : Colors.blue,
                  ),
                  const SizedBox(width: 4),
                  Expanded(
                    child: Text(
                      cycle.monthLabel,
                      style: TextStyle(
                        fontSize: 10,
                        fontWeight: FontWeight.bold,
                        color: hasExceeded ? Colors.red : Colors.blue,
                      ),
                    ),
                  ),
                  Text(
                    cycle.cycleKey,
                    style: TextStyle(fontSize: 8, color: Colors.grey.shade500),
                  ),
                ],
              ),
              const Divider(height: 4),
              _row(
                'الراتب',
                CurrencyFormatter.formatAmount(cycle.basicSalary),
                Colors.green,
              ),
              if (hasCarryOver)
                _row(
                  'مرحّل',
                  '- ${CurrencyFormatter.formatAmount(cycle.carriedOverFromPrevious)}',
                  Colors.orange.shade700,
                ),
              if (calculation.carriedOverFromPrevious < 0)
                _row(
                  'فائض مرحّل',
                  '+ ${CurrencyFormatter.formatAmount(-cycle.carriedOverFromPrevious)}',
                  Colors.green.shade700,
                ),
              if (cycle.totalWithdrawals > 0)
                _row(
                  'المسحوبات',
                  '- ${CurrencyFormatter.formatAmount(cycle.totalWithdrawals)}',
                  Colors.orange,
                ),
              if (calculation.advances > 0)
                _row(
                  'السلف',
                  '- ${CurrencyFormatter.formatAmount(calculation.advances.toDouble())}',
                  Colors.indigo,
                ),
              if (calculation.installmentsPaid > 0)
                _row(
                  'أقساط مسددة',
                  CurrencyFormatter.formatAmount(
                    calculation.installmentsPaid.toDouble(),
                  ),
                  Colors.indigo.shade300,
                ),
              if (calculation.advanceBalance > 0)
                _row(
                  'رصيد السلفة',
                  CurrencyFormatter.formatAmount(
                    calculation.advanceBalance.toDouble(),
                  ),
                  Colors.indigo.shade700,
                ),
              if (cycle.totalDeductions > 0)
                _row(
                  'الخصومات',
                  '- ${CurrencyFormatter.formatAmount(cycle.totalDeductions)}',
                  Colors.red,
                ),
              const Divider(height: 4),
              _row(
                'المتبقي',
                CurrencyFormatter.formatAmount(remaining.toDouble()),
                hasExceeded ? Colors.red : Colors.green,
                true,
              ),
              if (hasExceeded)
                Padding(
                  padding: const EdgeInsets.only(top: 2),
                  child: Row(
                    children: [
                      Icon(Icons.warning, size: 10, color: Colors.red.shade400),
                      const SizedBox(width: 3),
                      Expanded(
                        child: Text(
                          'تجاوز ${CurrencyFormatter.formatAmount(calculation.carryOverToNext.toDouble())} → يُرحّل',
                          style: const TextStyle(
                            fontSize: 8,
                            fontWeight: FontWeight.bold,
                            color: Colors.red,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              if (hasCarryOver && !hasExceeded)
                Padding(
                  padding: const EdgeInsets.only(top: 2),
                  child: Row(
                    children: [
                      Icon(
                        Icons.info_outline,
                        size: 10,
                        color: Colors.orange.shade400,
                      ),
                      const SizedBox(width: 3),
                      Expanded(
                        child: Text(
                          'خصم ${CurrencyFormatter.formatAmount(calculation.carriedOverFromPrevious.toDouble())} مرحّل',
                          style: TextStyle(
                            fontSize: 8,
                            color: Colors.orange.shade700,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
            ],
          ),
        );
      },
    );
  }
}
