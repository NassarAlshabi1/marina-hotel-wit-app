import 'dart:async' show StreamSubscription, unawaited;

import 'package:drift/drift.dart' show Value;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../services/guest_price_adjustment_service.dart';
import '../../services/guest_settlement_engine.dart';
import '../../services/local_db.dart' hide GuestInfo;
import '../../utils/currency_formatter.dart';
import '../../utils/english_digits_input_formatter.dart';
import '../../utils/hotel_day_ticker.dart';
import '../../utils/hotel_time_engine.dart';
import '../../widgets/hotel_day_crossing_banner.dart';
import '../../utils/status_utils.dart';

/// قسم تعديلات السعر والتسوية في إدارة الضيوف (خطة التسوية
/// مراحل 2/4): بطاقة فترات ومدفوع محسوب ومتبقٍ/رصيد دائن
/// وليالٍ مغطاة، وإضافة مؤرخة وتغيير من تاريخ وإيقاف من اليوم
/// وتخفيض من السعر الجاري بمعانيه الثلاثة، وتصحيح/إلغاء رجعي
/// للمدير — كلها بمعاينة قبل الحفظ ولا رد أثناء الإقامة.
/// العرض لكل المستخدمين بلا استثناء؛ الرؤية لا تمنح التعديل.
class PriceAdjustmentSettlementSection extends StatefulWidget {
  const PriceAdjustmentSettlementSection({
    required this.booking,
    required this.db,
    required this.canDiscountPayments,
    required this.canRetroactive,
    required this.appliedBy,
    this.onChanged,
    super.key,
  });

  final Booking booking;
  final AppDatabase db;

  /// تحرير/إضافة التعديلات فقط؛ العرض لكل المستخدمين.
  final bool canDiscountPayments;
  final bool canRetroactive;
  final String? appliedBy;
  final VoidCallback? onChanged;

  @override
  State<PriceAdjustmentSettlementSection> createState() =>
      _PriceAdjustmentSettlementSectionState();
}

enum _ActionKind { add, changeFrom, stop, reduce, correct, retroCancel }

class _Action {
  const _Action(this.kind, [this.adjustment]);
  final _ActionKind kind;
  final BookingPriceAdjustment? adjustment;
}

class _PriceAdjustmentSettlementSectionState
    extends State<PriceAdjustmentSettlementSection> {
  GuestSettlement? _settlement;
  List<BookingPriceAdjustment> _adjustments = const [];
  String? _error;
  bool _loading = true;
  int _loadToken = 0;
  StreamSubscription<String>? _hotelDaySub;
  String? _loadedHotelDayKey;

  GuestPriceAdjustmentService get _service =>
      GuestPriceAdjustmentService(widget.db);

  bool get _completed {
    final raw = widget.booking.actualCheckout?.trim();
    final checkout = (raw == null || raw.isEmpty)
        ? null
        : DateTime.tryParse(raw);
    return StatusUtils.isBookingCompleted(widget.booking.status) ||
        (checkout != null && !checkout.isAfter(DateTime.now()));
  }

  @override
  void initState() {
    super.initState();
    _loadedHotelDayKey = HotelDayTicker.instance.currentDayKey;
    unawaited(_load());
    // سطح تسوية مفتوح عند العبور يعيد الجلب لليوم الجديد.
    _hotelDaySub = HotelDayTicker.instance.dayChanges.listen((day) {
      if (day == _loadedHotelDayKey) return;
      _loadedHotelDayKey = day;
      if (mounted) unawaited(_load());
    });
  }

  @override
  void dispose() {
    unawaited(_hotelDaySub?.cancel());
    super.dispose();
  }

  @override
  void didUpdateWidget(PriceAdjustmentSettlementSection oldWidget) {
    super.didUpdateWidget(oldWidget);
    // أي حقل يغيّر التسوية/التجميد يعيد التحميل: الحالة
    // والمغادرة والغرفة ونوع/بداية الخصم الإرثي، لا الخصم وحده.
    final old = oldWidget.booking;
    final booking = widget.booking;
    if (old.id != booking.id ||
        old.discount != booking.discount ||
        old.discountType != booking.discountType ||
        old.discountStartDate != booking.discountStartDate ||
        old.status != booking.status ||
        old.actualCheckout != booking.actualCheckout ||
        old.roomNumber != booking.roomNumber ||
        old.checkinDate != booking.checkinDate) {
      unawaited(_load());
    }
  }

  Future<void> _load() async {
    final token = ++_loadToken;
    try {
      final settlement = await _service.currentSettlement(widget.booking.id);
      final adjustments = await _service.activeAdjustments(widget.booking.id);
      if (!mounted || token != _loadToken) return;
      setState(() {
        _settlement = settlement;
        _adjustments = adjustments;
        _error = null;
        _loading = false;
      });
    } catch (e) {
      if (!mounted || token != _loadToken) return;
      setState(() {
        _error = '$e';
        _loading = false;
      });
    }
  }

  Future<void> _run(_Action action) async {
    final result = await showDialog<_DialogResult>(
      context: context,
      builder: (context) => _SettlementActionDialog(
        booking: widget.booking,
        adjustments: _adjustments,
        settlement: _settlement,
        action: action,
        previewProvider: (after) => _service.preview(widget.booking.id, after),
      ),
    );
    if (result == null || !mounted) return;
    try {
      final adj = action.adjustment;
      switch (action.kind) {
        case _ActionKind.add:
          await _service.add(
            bookingId: widget.booking.id,
            draft: result.draft,
            appliedBy: widget.appliedBy,
            expectedHotelDayKey: result.previewHotelDayKey,
            overlapAcknowledged: result.overlapAck,
            legacyAcknowledged: result.legacyAck,
          );
        case _ActionKind.changeFrom:
          await _service.changeFrom(
            adjustmentUuid: adj!.localUuid,
            changeDay: result.draft.fromDay,
            draft: result.draft,
            appliedBy: widget.appliedBy,
            expectedHotelDayKey: result.previewHotelDayKey,
            overlapAcknowledged: result.overlapAck,
            legacyAcknowledged: result.legacyAck,
          );
        case _ActionKind.stop:
          await _service.stopFrom(
            adjustmentUuid: adj!.localUuid,
            stopDay: result.draft.fromDay,
            reason: result.draft.reason,
            appliedBy: widget.appliedBy,
            expectedHotelDayKey: result.previewHotelDayKey,
          );
        case _ActionKind.reduce:
          await _service.reduceFromSurcharge(
            adjustmentUuid: adj!.localUuid,
            amount: result.draft.amount,
            fromDay: result.draft.fromDay,
            meaning: result.meaning!,
            reason: result.draft.reason,
            lumpToDay: result.lumpToDay,
            appliedBy: widget.appliedBy,
            expectedHotelDayKey: result.previewHotelDayKey,
            overlapAcknowledged: result.overlapAck,
            legacyAcknowledged: result.legacyAck,
          );
        case _ActionKind.correct:
          await _service.correctInPlace(
            adjustmentUuid: adj!.localUuid,
            draft: result.draft,
            appliedBy: widget.appliedBy,
            expectedHotelDayKey: result.previewHotelDayKey,
            overlapAcknowledged: result.overlapAck,
            legacyAcknowledged: result.legacyAck,
          );
        case _ActionKind.retroCancel:
          await _service.retroactiveCancel(
            adjustmentUuid: adj!.localUuid,
            reason: result.draft.reason,
            appliedBy: widget.appliedBy,
            expectedHotelDayKey: result.previewHotelDayKey,
          );
      }
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('تم حفظ تعديل السعر وتحديث التسوية'),
          backgroundColor: Colors.green,
        ),
      );
      widget.onChanged?.call();
      await _load();
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('تعذر الحفظ: $e'), backgroundColor: Colors.red),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    // بطاقة التخفيض/الزيادة والتسوية تظهر لكل المستخدمين بلا
    // استثناء؛ أزرار الإضافة/التغيير/الإيقاف وحدها بالصلاحية.
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          'تعديلات السعر والتسوية',
          style: theme.textTheme.titleSmall?.copyWith(
            fontWeight: FontWeight.bold,
          ),
        ),
        const SizedBox(height: 8),
        if (_loading)
          const Text('جارٍ حساب التسوية بالفترات…')
        else if (_error != null)
          Text('تعذر حساب التسوية: $_error')
        else if (_settlement != null)
          _SettlementCard(settlement: _settlement!, booking: widget.booking),
        if (_completed) ...[
          const SizedBox(height: 8),
          const _Warning(
            'حجز مكتمل ومجمّد: لا إضافة/تغيير/إيقاف عادي. أي '
            'تصحيح بمسار المدير المنفصل فقط (تصحيح خطأ سابق أو '
            'إلغاء بأثر رجعي) بمعاينة فرق وسبب وتدقيق.',
          ),
        ],
        if (_settlement != null && _settlement!.overlaps.isNotEmpty)
          _overlapResolution(context),
        const SizedBox(height: 12),
        if (_adjustments.isEmpty)
          Text(
            'لا تعديلات سعر نشطة',
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        for (final adj in _adjustments) _adjustmentTile(context, adj),
        if (widget.canDiscountPayments && !_completed) ...[
          const SizedBox(height: 8),
          OutlinedButton.icon(
            onPressed: () => _run(const _Action(_ActionKind.add)),
            style: OutlinedButton.styleFrom(
              minimumSize: const Size.fromHeight(48),
            ),
            icon: const Icon(Icons.add_circle_outline),
            label: const Text('إضافة زيادة / تخفيض مؤرخة'),
          ),
        ] else ...[
          const SizedBox(height: 4),
          Text(
            'العرض للجميع؛ التعديل بصلاحية الخصم فقط',
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        ],
      ],
    );
  }

  /// حسم تعارض فترات متداخلة مرئياً: كل تعارض بفترتيه ومبلغيه،
  /// ومسارات الحسم القائمة (إيقاف اللاحق من اليوم، أو تصحيح/
  /// إلغاء رجعي للمدير) — لا جمع صامت ولا حذف.
  Widget _overlapResolution(BuildContext context) {
    final theme = Theme.of(context);
    BookingPriceAdjustment? byUuid(String uuid) {
      for (final adj in _adjustments) {
        if (adj.localUuid == uuid) return adj;
      }
      return null;
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SizedBox(height: 12),
        Text(
          'حسم تعارض فترات متداخلة',
          style: theme.textTheme.titleSmall?.copyWith(
            fontWeight: FontWeight.bold,
          ),
        ),
        for (final overlap in _settlement!.overlaps) ...[
          Text(
            'تداخل من ${GuestSettlementEngine.formatDay(overlap.fromDay)}'
            '${overlap.toDay == null ? ' (مفتوح)' : ' إلى ${GuestSettlementEngine.formatDay(overlap.toDay!)}'}'
            ': أسبق ${_fmt(GuestSettlementEngine.wholeAmount(byUuid(overlap.firstUuid)?.amount ?? 0))} ريال'
            ' • لاحق ${_fmt(GuestSettlementEngine.wholeAmount(byUuid(overlap.secondUuid)?.amount ?? 0))} ريال'
            ' — اللاحق لا يُجمع في أيام التداخل حتى يُحسم '
            'أو يُقرّ جمعه عند إنشائه.',
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
          if (widget.canDiscountPayments &&
              !_completed &&
              byUuid(overlap.secondUuid) != null)
            Wrap(
              spacing: 4,
              children: [
                TextButton(
                  onPressed: () => _run(
                    _Action(_ActionKind.stop, byUuid(overlap.secondUuid)),
                  ),
                  child: const Text('إيقاف اللاحق من اليوم'),
                ),
                if (widget.canRetroactive) ...[
                  TextButton(
                    onPressed: () => _run(
                      _Action(_ActionKind.correct, byUuid(overlap.secondUuid)),
                    ),
                    child: const Text('تصحيح اللاحق (مدير)'),
                  ),
                  TextButton(
                    onPressed: () => _run(
                      _Action(
                        _ActionKind.retroCancel,
                        byUuid(overlap.secondUuid),
                      ),
                    ),
                    style: TextButton.styleFrom(
                      foregroundColor: theme.colorScheme.error,
                    ),
                    child: const Text('إلغاء اللاحق بأثر رجعي (مدير)'),
                  ),
                ],
              ],
            ),
        ],
      ],
    );
  }

  Widget _adjustmentTile(BuildContext context, BookingPriceAdjustment adj) {
    final theme = Theme.of(context);
    // دلالة المحرك: صفر تخفيض وأي قيمة أخرى زيادة — عرض
    // نوع إرثي غير 0/1 تخفيضاً كان يعاكس حسابه الفعلي.
    final isSurcharge = (adj.adjustmentType ?? 0) != 0;
    final range = (adj.endHotelDay == null || adj.endHotelDay!.isEmpty)
        ? 'من ${adj.effectiveHotelDay} (مفتوحة)'
        : 'من ${adj.effectiveHotelDay} إلى ${adj.endHotelDay}';
    final room = (adj.roomNumber?.trim().isNotEmpty ?? false)
        ? ' • غرفة ${adj.roomNumber}'
        : '';
    final reason = (adj.reason?.trim().isNotEmpty ?? false)
        ? ' • ${adj.reason}'
        : '';
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '${isSurcharge ? 'زيادة' : 'تخفيض'} '
            '${_fmt(GuestSettlementEngine.wholeAmount(adj.amount))} ريال • '
            '${adj.adjustmentMode == 'total' ? 'مبلغ مقطوع على الفترة' : 'لكل ليلة'}',
            style: const TextStyle(fontWeight: FontWeight.bold),
          ),
          Text(
            '$range$room$reason',
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
          if (widget.canDiscountPayments)
            Wrap(
              spacing: 4,
              children: [
                if (!_completed) ...[
                  TextButton(
                    onPressed: () => _run(_Action(_ActionKind.changeFrom, adj)),
                    child: const Text('تغيير من تاريخ'),
                  ),
                  // خدمة التخفيض من الجاري تشترط نوع زيادة صريحاً
                  // 1 ونمط لكل ليلة (أو فارغاً) — لا زر يرفضه الحفظ.
                  if (adj.adjustmentType == 1 &&
                      ((adj.adjustmentMode?.trim().isEmpty ?? true) ||
                          adj.adjustmentMode!.trim() == 'per_night'))
                    TextButton(
                      onPressed: () => _run(_Action(_ActionKind.reduce, adj)),
                      child: const Text('تخفيض من السعر الجاري'),
                    ),
                  TextButton(
                    onPressed: () => _run(_Action(_ActionKind.stop, adj)),
                    child: const Text('إيقاف من اليوم'),
                  ),
                ],
                if (widget.canRetroactive) ...[
                  TextButton(
                    onPressed: () => _run(_Action(_ActionKind.correct, adj)),
                    child: const Text('تصحيح خطأ سابق'),
                  ),
                  TextButton(
                    onPressed: () =>
                        _run(_Action(_ActionKind.retroCancel, adj)),
                    style: TextButton.styleFrom(
                      foregroundColor: theme.colorScheme.error,
                    ),
                    child: const Text('إلغاء بأثر رجعي'),
                  ),
                ],
              ],
            ),
        ],
      ),
    );
  }
}

String _fmt(int amount) => CurrencyFormatter.formatAmount(amount.toDouble());

String _fmtSigned(int amount) => amount > 0 ? '+${_fmt(amount)}' : _fmt(amount);

class _SettlementCard extends StatelessWidget {
  const _SettlementCard({required this.settlement, required this.booking});

  final GuestSettlement settlement;
  final Booking booking;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final muted = theme.textTheme.bodySmall?.copyWith(
      color: theme.colorScheme.onSurfaceVariant,
    );
    return Semantics(
      label:
          'بطاقة تسوية: المستحق ${_fmt(settlement.totalDue)} ريال، '
          'المدفوع المحسوب ${_fmt(settlement.paid)} ريال، '
          '${settlement.credit > 0 ? 'رصيد دائن ${_fmt(settlement.credit)}' : 'المتبقي ${_fmt(settlement.remaining)}'} ريال',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          for (final period in settlement.periods) ...[
            Text(
              '${GuestSettlementEngine.formatDay(period.fromDay)} ← '
              '${GuestSettlementEngine.formatDay(period.toDay)} • غرفة '
              '${period.roomKnown ? period.roomNumber : 'غير مؤكدة'}'
              '${period.baseKnown ? '' : ' • أساس غير مؤكد'}'
              ' • ${period.nights} ليلة',
              style: theme.textTheme.bodySmall?.copyWith(
                fontWeight: FontWeight.bold,
              ),
            ),
            Text(
              'أساسي ${_fmt(period.basePerNight)}'
              '${period.surchargePerNight > 0 ? ' + زيادة ${_fmt(period.surchargePerNight)}' : ''}'
              '${period.discountPerNight > 0 ? ' − تخفيض ${_fmt(period.discountPerNight)}' : ''}'
              ' = ${_fmt(period.netPerNight)} ريال/ليلة • '
              'مستحق ${_fmt(period.due)} • مدفوع مخصص '
              '${_fmt(period.paidAllocated)} • متبقي ${_fmt(period.remaining)}',
              style: muted,
            ),
            const SizedBox(height: 4),
          ],
          if (settlement.excessDiscount > 0)
            Text(
              'فائض خصم محفوظ: ${_fmt(settlement.excessDiscount)} ريال '
              'يقاصّ ليالٍ أخرى ولا يُعامل نقداً بلا مدفوع',
              style: theme.textTheme.bodySmall,
            ),
          if (settlement.unknownBaseDays.isNotEmpty)
            _Warning(
              GuestSettlementEngine.unknownBaseMessage(
                settlement.unknownBaseDays,
              ),
            ),
          if (settlement.legacyTotalApplied > 0)
            Text(
              'خصم إرثي كلي مطبق: −${_fmt(settlement.legacyTotalApplied)} ريال',
              style: theme.textTheme.bodySmall,
            ),
          Text(
            'المستحق حتى '
            '${settlement.horizonDay == null ? '-' : GuestSettlementEngine.formatDay(settlement.horizonDay!)}: '
            '${_fmt(settlement.totalDue)} ريال • المدفوع المحسوب: '
            '${_fmt(settlement.paid)} ريال',
            style: const TextStyle(fontWeight: FontWeight.bold),
          ),
          if (settlement.credit > 0) ...[
            Text(
              'رصيد دائن للنزيل: ${_fmt(settlement.credit)} ريال'
              '${settlement.coveredFutureNights != null ? ' • يغطي ${settlement.coveredFutureNights} ليلة قادمة${settlement.coverageEndDay != null ? ' حتى ${GuestSettlementEngine.formatDay(settlement.coverageEndDay!)}' : ''}' : ' • يبقى رصيداً تراكمياً'}',
              style: TextStyle(
                fontWeight: FontWeight.bold,
                color: theme.colorScheme.primary,
              ),
            ),
            Text(
              'لا رد نقدي أثناء الإقامة؛ يُرد عند المغادرة فقط',
              style: muted,
            ),
          ] else
            Text(
              'المتبقي على النزيل: ${_fmt(settlement.remaining)} ريال',
              style: TextStyle(
                fontWeight: FontWeight.bold,
                color: settlement.remaining > 0
                    ? theme.colorScheme.error
                    : theme.colorScheme.primary,
              ),
            ),
          if (booking.discount > 0)
            _Warning(
              'خصم إداري إرثي قائم: ${_fmt(booking.discount.truncate())} ريال '
              '${booking.discountType == 'total' ? 'على الإجمالي${settlement.legacyTotalApplied > 0 ? ' (المطبق فعلاً ${_fmt(settlement.legacyTotalApplied)} ريال بعد حدّ ريال لكل ليلة)' : ''}' : 'لكل ليلة ${((booking.discountStartDate?.trim().length ?? 0) >= 10) ? 'من ${booking.discountStartDate!.trim().substring(0, 10)}' : 'من بداية الإقامة'}'}'
              ' — يُجمع مع تعديلات السعر المؤرخة ولا يُستبدل '
              'صامتاً، والجديد من زر الإضافة.',
            ),
          if (settlement.overlaps.isNotEmpty)
            const _Warning(
              'توجد فترات تعديل متداخلة من نفس النوع والنمط: الأسبق '
              'يسري أيام التداخل واللاحق لا يُجمع صامتاً إلا بإقرار '
              'صريح — التعارض مرئي بلا فقدان.',
            ),
          if (settlement.freeNightViolations.isNotEmpty)
            _Warning(
              'تنبيه: صافي ليالٍ قائمة أقل من ريال واحد '
              '(${GuestSettlementEngine.formatDay(settlement.freeNightViolations.first)}) — '
              'بيانات تاريخية لا تُعاد كتابتها صامتاً.',
            ),
        ],
      ),
    );
  }
}

class _Warning extends StatelessWidget {
  const _Warning(this.text);
  final String text;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(
            Icons.warning_amber,
            size: 18,
            color: theme.colorScheme.tertiary,
          ),
          const SizedBox(width: 8),
          Expanded(child: Text(text, style: theme.textTheme.bodySmall)),
        ],
      ),
    );
  }
}

class _DialogResult {
  const _DialogResult({
    required this.draft,
    required this.meaning,
    required this.lumpToDay,
    required this.overlapAck,
    required this.legacyAck,
    required this.previewHotelDayKey,
  });

  final PriceAdjustmentDraft draft;
  final ReductionMeaning? meaning;
  final DateTime? lumpToDay;
  final bool overlapAck;
  final bool legacyAck;
  final String previewHotelDayKey;
}

class _SettlementActionDialog extends StatefulWidget {
  const _SettlementActionDialog({
    required this.booking,
    required this.adjustments,
    required this.settlement,
    required this.action,
    required this.previewProvider,
  });

  final Booking booking;
  final List<BookingPriceAdjustment> adjustments;
  final GuestSettlement? settlement;
  final _Action action;
  final Future<SettlementPreview> Function(List<BookingPriceAdjustment> after)
  previewProvider;

  @override
  State<_SettlementActionDialog> createState() =>
      _SettlementActionDialogState();
}

class _SettlementActionDialogState extends State<_SettlementActionDialog> {
  late final TextEditingController _amountController;
  late final TextEditingController _reasonController;
  late int _type;
  late String _mode;
  late DateTime _fromDay;
  DateTime? _toDay;
  ReductionMeaning _meaning = ReductionMeaning.stopIncreaseToBase;
  late String _scopeRoom;
  DateTime? _lumpToDay;
  bool _overlapAck = false;
  bool _legacyAck = false;
  SettlementPreview? _preview;
  String? _previewError;
  int _previewToken = 0;
  late String _previewHotelDayKey;
  bool _fromDayTouched = false;
  bool _toDayTouched = false;
  bool _lumpToDayTouched = false;
  bool _crossedDay = false;
  bool _retroAck = false;
  StreamSubscription<String>? _hotelDaySub;

  bool get _previewStale =>
      _previewHotelDayKey != HotelDayTicker.instance.currentDayKey;
  bool get _needsRetroAck =>
      _crossedDay &&
      _fromDay.isBefore(_today) &&
      widget.action.kind != _ActionKind.retroCancel;

  DateTime get _today =>
      GuestSettlementEngine.parseDay(HotelTimeEngine.getHotelDayKey())!;

  @override
  void initState() {
    super.initState();
    _previewHotelDayKey = HotelDayTicker.instance.currentDayKey;
    _hotelDaySub = HotelDayTicker.instance.dayChanges.listen((day) {
      if (!mounted || day == _previewHotelDayKey) return;
      // عبور أثناء حوار مفتوح: التأكيد يتعطل (valid) والبانر
      // يطلب إعادة معاينة — الإدخال واليدوي لا يُمسان.
      setState(() => _crossedDay = true);
    });
    final adj = widget.action.adjustment;
    _amountController = TextEditingController(
      text: switch (widget.action.kind) {
        _ActionKind.add || _ActionKind.reduce => '',
        // ريال كامل بدلالة المحرك: مبلغ سالب/كسري إرثي لا
        // يظهر نصاً يرفضه التحقق فوراً.
        _ =>
          adj == null
              ? ''
              : GuestSettlementEngine.wholeAmount(adj.amount).toString(),
      },
    );
    _reasonController = TextEditingController();
    _scopeRoom = (adj?.roomNumber?.trim().isNotEmpty ?? false)
        ? adj!.roomNumber!.trim()
        : widget.booking.roomNumber;
    // تطبيع بدلالة المحرك حتى لا تنهار القوائم المنسدلة على
    // قيمة إرثية خارج خياراتها (نوع غير 0/1 أو نمط غريب):
    // صفر تخفيض وغيره زيادة، وtotal وحده مقطوع وغيره لكل ليلة.
    _type = (adj?.adjustmentType ?? 1) == 0 ? 0 : 1;
    _mode = adj?.adjustmentMode?.trim() == 'total' ? 'total' : 'per_night';
    _fromDay = widget.action.kind == _ActionKind.correct
        ? GuestSettlementEngine.parseDay(adj?.effectiveHotelDay) ?? _today
        : _today;
    _toDay =
        (widget.action.kind == _ActionKind.correct ||
            widget.action.kind == _ActionKind.changeFrom)
        ? GuestSettlementEngine.parseDay(adj?.endHotelDay)
        : null;
    // مقطوع إرثي بلا نهاية: الحقل يعرض يوم السريان نهايةً،
    // فاجعله قيمة فعلية وإلا بقي التأكيد معطلاً/مرفوضاً عند
    // الحفظ رغم معاينة سليمة.
    if (_mode == 'total' && _toDay == null) {
      _toDay = _fromDay;
    }
    // تصحيح فترة مقرة الجمع: الإقرار محفوظ افتراضياً فلا
    // يسقط صامتاً من السبب الجديد ويتغير الجمع بلا قصد.
    if (widget.action.kind == _ActionKind.correct &&
        adj != null &&
        GuestSettlementEngine.isStackAcknowledged(adj)) {
      _overlapAck = true;
    }
    _amountController.addListener(_refreshPreview);
    _reasonController.addListener(_refreshPreview);
    _refreshPreview();
  }

  @override
  void dispose() {
    unawaited(_hotelDaySub?.cancel());
    _amountController.dispose();
    _reasonController.dispose();
    super.dispose();
  }

  /// إعادة معاينة لليوم الجديد: الافتراضي غير الملموس يتحدث
  /// لليوم الحالي، واليدوي يبقى (مع تحذير رجعي وإقرار إن صار
  /// ماضياً)، والمبلغ/السبب/الإقرارات الأخرى محفوظة.
  void _repreviewForNewDay() {
    final oldFromDay = _fromDay;
    setState(() {
      if (!_fromDayTouched && widget.action.kind != _ActionKind.correct) {
        _fromDay = _today;
      }
      if (_toDay != null && !_toDayTouched && _toDay == oldFromDay) {
        _toDay = _fromDay;
      }
      if (_lumpToDay != null &&
          !_lumpToDayTouched &&
          _lumpToDay == oldFromDay) {
        _lumpToDay = _fromDay;
      }
      _previewHotelDayKey = HotelDayTicker.instance.currentDayKey;
      _retroAck = false;
    });
    _refreshPreview();
  }

  int? get _amount {
    final value = int.tryParse(_amountController.text.trim());
    return (value != null && value > 0) ? value : null;
  }

  DateTime? get _checkinDay {
    final raw = widget.booking.checkinDate.trim();
    if (raw.length == 10) return GuestSettlementEngine.parseDay(raw);
    final parsed = DateTime.tryParse(raw.replaceFirst(' ', 'T'));
    if (parsed == null) return null;
    return GuestSettlementEngine.parseDay(
      HotelTimeEngine.getHotelDayKey(dateTime: parsed),
    );
  }

  /// غرفة مقطع سابق لا تُنسب لليلة اليوم/المستقبل: السريان
  /// الحالي أو القادم في غرفة الحجز الحالية حتماً، والماضي
  /// وحده يحتفظ بنطاق مقطعه التاريخي.
  String get _effectiveScopeRoom =>
      _fromDay.isBefore(_today) ? _scopeRoom : widget.booking.roomNumber;

  PriceAdjustmentDraft get _draft => PriceAdjustmentDraft(
    amount: _amount ?? 0,
    type: _type,
    mode: _mode,
    fromDay: _fromDay,
    toDay: _toDay,
    reason: _reasonController.text.trim().isEmpty
        ? null
        : _reasonController.text.trim(),
    roomNumber: _effectiveScopeRoom,
  );

  List<BookingPriceAdjustment>? get _afterWithAck {
    final after = _after;
    if (after == null || !_overlapAck) return after;
    return [
      for (final item in after)
        // التصحيح يحتفظ بـUUID الصف نفسه لا preview- — إقراره
        // يجب أن يظهر في المعاينة كما سيُكتب عند الحفظ تماماً.
        item.localUuid.startsWith('preview-') ||
                (widget.action.kind == _ActionKind.correct &&
                    item.localUuid == widget.action.adjustment?.localUuid)
            ? item.copyWith(
                reason: Value(
                  GuestSettlementEngine.withStackAcknowledgement(
                    item.reason,
                  ),
                ),
              )
            : item,
    ];
  }

  bool get _needsReason =>
      widget.action.kind == _ActionKind.reduce ||
      widget.action.kind == _ActionKind.correct ||
      widget.action.kind == _ActionKind.retroCancel ||
      (_type == 0 && widget.action.kind != _ActionKind.stop) ||
      _fromDay.isBefore(_today);

  List<BookingPriceAdjustment>? get _after => _buildAfterAdjustments(
    widget.booking,
    widget.adjustments,
    widget.action,
    _draft,
    _meaning,
    _lumpToDay,
  );

  void _refreshPreview() {
    final token = ++_previewToken;
    final after = _afterWithAck;
    if (after == null) {
      setState(() {
        _preview = null;
        _previewError = null;
      });
      return;
    }
    unawaited(
      widget
          .previewProvider(after)
          .then(
            (preview) {
              if (!mounted || token != _previewToken) return;
              setState(() {
                _preview = preview;
                _previewError = null;
              });
            },
            onError: (Object e) {
              if (!mounted || token != _previewToken) return;
              setState(() {
                _preview = null;
                _previewError = '$e';
              });
            },
          ),
    );
    if (mounted) setState(() {});
  }

  Future<void> _pickDay(
    void Function(DateTime day) onPicked, {
    DateTime? initialDay,
    void Function()? markTouched,
  }) async {
    // منتقي كل حقل يبدأ من قيمة حقله لا من يوم السريان دائماً.
    final initial = initialDay ?? _fromDay;
    final picked = await showDatePicker(
      context: context,
      initialDate: DateTime(initial.year, initial.month, initial.day),
      firstDate: DateTime(2020),
      lastDate: DateTime(2100),
    );
    if (picked == null || !mounted) return;
    setState(() {
      markTouched?.call();
      onPicked(DateTime.utc(picked.year, picked.month, picked.day));
    });
    _refreshPreview();
  }

  String _reductionLabel(ReductionMeaning option) {
    // فترة يوم السريان نفسه لا آخر فترة، والأساس بعد إيقاف
    // الزيادة = الصافي الجاري ناقص حصة هذه الزيادة — أساس
    // الغرفة وحده يتجاهل تخفيضات/زيادات أخرى سارية فيكذب
    // الرقم المعروض (مطابقة Kotlin).
    final periods = widget.settlement?.periods ?? const [];
    SettlementPeriod? period;
    for (final candidate in periods) {
      if (!_fromDay.isBefore(candidate.fromDay) &&
          !_fromDay.isAfter(candidate.toDay)) {
        period = candidate;
      }
    }
    period ??= periods.isEmpty ? null : periods.last;
    final adj = widget.action.adjustment;
    if (period == null || adj == null) {
      return switch (option) {
        ReductionMeaning.stopIncreaseToBase =>
          'إيقاف الزيادة والعودة إلى السعر الأصلي',
        ReductionMeaning.belowBase => 'تخفيض تحت السعر الأصلي بالمبلغ نفسه',
        ReductionMeaning.lumpSum => 'خصم مقطوع مرة واحدة مع إيقاف الزيادة',
      };
    }
    final running = period.netPerNight;
    final base = running - GuestSettlementEngine.shareForDay(adj, _fromDay);
    final amount = _amount ?? 0;
    return switch (option) {
      ReductionMeaning.stopIncreaseToBase =>
        'إيقاف الزيادة: صافي الليلة ${_fmt(running)} ← ${_fmt(base)} ريال',
      ReductionMeaning.belowBase =>
        'تخفيض تحت الأصلي: صافي الليلة ${_fmt(running)} ← '
            '${_fmt(base - amount)} ريال',
      ReductionMeaning.lumpSum =>
        'خصم مقطوع ${_fmt(amount)} ريال مع إيقاف الزيادة: '
            'صافي الليلة ${_fmt(running)} ← ${_fmt(base)} ريال',
    };
  }

  @override
  Widget build(BuildContext context) {
    final kind = widget.action.kind;
    final title = switch (kind) {
      _ActionKind.add => 'إضافة زيادة / تخفيض مؤرخة',
      _ActionKind.changeFrom => 'تغيير السعر اعتباراً من تاريخ',
      _ActionKind.stop => 'إيقاف تعديل السعر',
      _ActionKind.reduce => 'تخفيض من السعر الجاري',
      _ActionKind.correct => 'تصحيح خطأ سابق (أثر رجعي)',
      _ActionKind.retroCancel => 'إلغاء بأثر رجعي (مدير فقط)',
    };
    final preview = _preview;
    final newOverlaps = preview == null
        ? const <AdjustmentOverlap>[]
        : preview.projectedAfter.overlaps
              .where(
                (overlap) => !preview.projectedBefore.overlaps.any(
                  (before) =>
                      before.firstUuid == overlap.firstUuid &&
                      before.secondUuid == overlap.secondUuid,
                ),
              )
              .toList(growable: false);
    // يوم حارس الخدمة: الإلغاء الرجعي يمسّ من بداية الفترة
    // لا من اليوم، وبقية المسارات من يوم سريانها.
    final guardFromDay = kind == _ActionKind.retroCancel
        ? GuestSettlementEngine.parseDay(
                widget.action.adjustment?.effectiveHotelDay,
              ) ??
              _today
        : _fromDay;
    // نفس أفق حارس الخدمة (التوقع الممتد): ليلة مجانية في
    // فترة مستقبلية مقترحة يجب أن تظهر هنا وإلا رفض الحفظ
    // بعد معاينة سليمة (مطابقة Kotlin).
    final violations = preview == null
        ? const <DateTime>[]
        : preview.projectedAfter.freeNightViolations
              .where((day) => !day.isBefore(guardFromDay))
              .toList(growable: false);
    final unknownTouched = preview == null
        ? const <DateTime>[]
        : preview.after.unknownBaseDays
              .where(
                (day) => day.isBefore(_today) && !day.isBefore(guardFromDay),
              )
              .toList(growable: false);
    final adjEnd = GuestSettlementEngine.parseDay(
      widget.action.adjustment?.endHotelDay,
    );
    final checkoutRaw = widget.booking.actualCheckout?.trim();
    final checkoutMoment = (checkoutRaw == null || checkoutRaw.isEmpty)
        ? null
        : DateTime.tryParse(checkoutRaw);
    final dialogCompleted =
        StatusUtils.isBookingCompleted(widget.booking.status) ||
        (checkoutMoment != null && !checkoutMoment.isAfter(DateTime.now()));
    final ordinaryKind =
        kind != _ActionKind.correct && kind != _ActionKind.retroCancel;
    final valid =
        !_previewStale &&
        (!_needsRetroAck || _retroAck) &&
        _after != null &&
        preview != null &&
        (_checkinDay == null || !_fromDay.isBefore(_checkinDay!)) &&
        !(dialogCompleted && ordinaryKind) &&
        violations.isEmpty &&
        unknownTouched.isEmpty &&
        (kind == _ActionKind.stop ||
            kind == _ActionKind.retroCancel ||
            _amount != null) &&
        (!_needsReason || _reasonController.text.trim().isNotEmpty) &&
        // فترة مقلوبة (نهاية قبل بداية) ترفضها الخدمة — لا
        // تأكيد مفعّلاً بمعاينة ثم رفض عند الحفظ.
        (_toDay == null || !_toDay!.isBefore(_fromDay)) &&
        (_mode != 'total' ||
            (kind != _ActionKind.add &&
                kind != _ActionKind.changeFrom &&
                kind != _ActionKind.correct) ||
            _toDay != null) &&
        // إيقاف/تخفيض بعد انتهاء الفترة أصلاً لا يوقف شيئاً.
        ((kind != _ActionKind.stop && kind != _ActionKind.reduce) ||
            adjEnd == null ||
            !_fromDay.isAfter(adjEnd)) &&
        // «إيقاف الزيادة» بمبلغها الكامل فقط كما تشترط الخدمة.
        (kind != _ActionKind.reduce ||
            _meaning != ReductionMeaning.stopIncreaseToBase ||
            _amount ==
                GuestSettlementEngine.wholeAmount(
                  widget.action.adjustment?.amount ?? 0,
                )) &&
        (kind != _ActionKind.reduce ||
            _meaning != ReductionMeaning.lumpSum ||
            _lumpToDay == null ||
            !_lumpToDay!.isBefore(_fromDay)) &&
        (newOverlaps.isEmpty || _overlapAck) &&
        (widget.booking.discount <= 0 ||
            _legacyAck ||
            kind == _ActionKind.stop ||
            kind == _ActionKind.retroCancel);

    return AlertDialog(
      title: Text(title),
      content: SizedBox(
        width: double.maxFinite,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              HotelDayCrossingBanner(
                previewHotelDayKey: _previewHotelDayKey,
                onRepreview: _repreviewForNewDay,
              ),
              if (_needsRetroAck)
                CheckboxListTile(
                  value: _retroAck,
                  onChanged: (v) => setState(() => _retroAck = v ?? false),
                  title: const Text(
                    'أقرّ أن يوم السريان صار رجعياً بعد عبور اليوم '
                    'الفندقي وسيُعاد حساب ليالٍ ماضية (للمدير فقط)',
                  ),
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                ),
              if (kind == _ActionKind.stop)
                const Text(
                  'يُغلق التعديل عند اليوم السابق ليوم الإيقاف، '
                  'فلا يتغير الماضي. الافتراضي اليوم الفندقي الحالي.',
                ),
              if (kind == _ActionKind.retroCancel)
                Text(
                  'تحذير: سيُلغى التعديل من بدايته فيتغير مستحق '
                  'ليالٍ مضت. تعطيل موثّق لا حذف، وللمدير فقط.',
                  style: TextStyle(
                    color: Theme.of(context).colorScheme.error,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              if (kind == _ActionKind.correct)
                Text(
                  'تحذير: تصحيح الصف نفسه يعيد حساب فترته السابقة. '
                  'لتغيير مستقبلي استخدم «تغيير من تاريخ».',
                  style: TextStyle(
                    color: Theme.of(context).colorScheme.error,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              if (kind == _ActionKind.changeFrom)
                const Text(
                  'تُغلق الفترة الحالية في اليوم السابق وتُفتح فترة '
                  'جديدة من اليوم المختار — الماضي لا يتغير.',
                ),
              const SizedBox(height: 12),
              if (kind != _ActionKind.stop &&
                  kind != _ActionKind.retroCancel) ...[
                TextField(
                  controller: _amountController,
                  keyboardType: TextInputType.number,
                  inputFormatters: [
                    englishIntegerInputFormatter,
                    FilteringTextInputFormatter.digitsOnly,
                  ],
                  decoration: const InputDecoration(
                    labelText: 'المبلغ بالريال (صحيح)',
                    border: OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 12),
              ],
              if (kind == _ActionKind.add ||
                  kind == _ActionKind.changeFrom ||
                  kind == _ActionKind.correct) ...[
                DropdownButtonFormField<int>(
                  initialValue: _type,
                  decoration: const InputDecoration(
                    labelText: 'النوع',
                    border: OutlineInputBorder(),
                  ),
                  items: const [
                    DropdownMenuItem(value: 1, child: Text('زيادة')),
                    DropdownMenuItem(value: 0, child: Text('تخفيض')),
                  ],
                  onChanged: (value) {
                    if (value == null) return;
                    setState(() => _type = value);
                    _refreshPreview();
                  },
                ),
                const SizedBox(height: 12),
                DropdownButtonFormField<String>(
                  initialValue: _mode,
                  decoration: const InputDecoration(
                    labelText: 'النمط',
                    border: OutlineInputBorder(),
                  ),
                  items: const [
                    DropdownMenuItem(
                      value: 'per_night',
                      child: Text('لكل ليلة'),
                    ),
                    DropdownMenuItem(
                      value: 'total',
                      child: Text('مبلغ مقطوع على فترة'),
                    ),
                  ],
                  onChanged: (value) {
                    if (value == null) return;
                    setState(() {
                      _mode = value;
                      // الحقل يعرض يوم السريان نهايةً افتراضية؛
                      // اجعلها قيمة فعلية لا عرضاً بلا قيمة
                      // يبقي التأكيد معطلاً حتى إعادة الاختيار.
                      if (value == 'total' && _toDay == null) {
                        _toDay = _fromDay;
                      }
                    });
                    _refreshPreview();
                  },
                ),
                const SizedBox(height: 12),
              ],
              if (kind == _ActionKind.add ||
                  kind == _ActionKind.changeFrom) ...[
                Builder(
                  builder: (context) {
                    final scopeOptions = _fromDay.isBefore(_today)
                        ? (<String>{
                            widget.booking.roomNumber,
                            for (final period
                                in widget.settlement?.periods ??
                                    const <SettlementPeriod>[])
                              period.roomNumber,
                            for (final adj in widget.adjustments)
                              if (adj.roomNumber?.trim().isNotEmpty ?? false)
                                adj.roomNumber!.trim(),
                          }.where((room) => room.trim().isNotEmpty).toList())
                        : [widget.booking.roomNumber];
                    if (!scopeOptions.contains(_effectiveScopeRoom)) {
                      scopeOptions.add(_effectiveScopeRoom);
                    }
                    return DropdownButtonFormField<String>(
                      key: ValueKey(
                        'scope-$_effectiveScopeRoom-'
                        '${_fromDay.isBefore(_today)}',
                      ),
                      initialValue: _effectiveScopeRoom,
                      decoration: const InputDecoration(
                        labelText: 'نطاق الغرفة / مقطع الإقامة',
                        border: OutlineInputBorder(),
                      ),
                      items: [
                        for (final room in scopeOptions)
                          DropdownMenuItem(
                            value: room,
                            child: Text(
                              room == widget.booking.roomNumber
                                  ? 'غرفة $room (الحالية)'
                                  : 'غرفة $room (مقطع سابق)',
                            ),
                          ),
                      ],
                      onChanged: (value) {
                        if (value == null) return;
                        setState(() => _scopeRoom = value);
                        _refreshPreview();
                      },
                    );
                  },
                ),
                const SizedBox(height: 12),
              ],
              if (dialogCompleted && ordinaryKind) ...[
                const _Warning(
                  'حجز مكتمل ومجمّد: هذا المسار العادي مرفوض. '
                  'التصحيح بمسار المدير المنفصل فقط بمعاينة '
                  'فرق وسبب وتدقيق.',
                ),
                const SizedBox(height: 12),
              ],
              if (_checkinDay != null && _fromDay.isBefore(_checkinDay!)) ...[
                _Warning(
                  'يوم السريان قبل يوم دخول النزيل الفندقي '
                  '(${GuestSettlementEngine.formatDay(_checkinDay!)}) — '
                  'اختر يوم الدخول أو بعده.',
                ),
                const SizedBox(height: 12),
              ],
              if (_toDay != null && _toDay!.isBefore(_fromDay)) ...[
                const _Warning(
                  'يوم نهاية الفترة قبل بدايتها — اختر نهاية في '
                  'يوم السريان أو بعده.',
                ),
                const SizedBox(height: 12),
              ],
              if ((kind == _ActionKind.stop || kind == _ActionKind.reduce) &&
                  adjEnd != null &&
                  _fromDay.isAfter(adjEnd)) ...[
                _Warning(
                  'هذا التعديل منتهٍ أصلاً في '
                  '${GuestSettlementEngine.formatDay(adjEnd)} — '
                  'اختر يوماً داخل فترته أو أضف تعديلاً جديداً.',
                ),
                const SizedBox(height: 12),
              ],
              if (kind == _ActionKind.reduce &&
                  _meaning == ReductionMeaning.stopIncreaseToBase &&
                  _amount != null &&
                  _amount !=
                      GuestSettlementEngine.wholeAmount(
                        widget.action.adjustment?.amount ?? 0,
                      )) ...[
                _Warning(
                  'إيقاف الزيادة يكون بمبلغها الكامل '
                  '${_fmt(GuestSettlementEngine.wholeAmount(widget.action.adjustment?.amount ?? 0))} '
                  'ريال لليلة — لتخفيض جزئي اختر النزول تحت '
                  'الأساس أو الخصم المقطوع.',
                ),
                const SizedBox(height: 12),
              ],
              if (kind == _ActionKind.reduce &&
                  _meaning == ReductionMeaning.lumpSum &&
                  _lumpToDay != null &&
                  _lumpToDay!.isBefore(_fromDay)) ...[
                const _Warning(
                  'نهاية فترة الخصم المقطوع قبل بدايتها — اختر '
                  'نهاية في يوم السريان أو بعده.',
                ),
                const SizedBox(height: 12),
              ],
              if (kind == _ActionKind.reduce) ...[
                const Text(
                  'ماذا تقصد بالتخفيض؟ الافتراضي العودة إلى السعر '
                  'الأصلي بإيقاف الزيادة، لا النزول تحته.',
                  style: TextStyle(fontWeight: FontWeight.bold),
                ),
                for (final option in ReductionMeaning.values)
                  RadioListTile<ReductionMeaning>(
                    value: option,
                    // ignore: deprecated_member_use
                    groupValue: _meaning,
                    // ignore: deprecated_member_use
                    onChanged: (value) {
                      if (value == null) return;
                      setState(() => _meaning = value);
                      _refreshPreview();
                    },
                    title: Text(_reductionLabel(option)),
                    contentPadding: EdgeInsets.zero,
                    dense: true,
                  ),
                if (_meaning == ReductionMeaning.lumpSum) ...[
                  _HotelDayField(
                    label: 'نهاية فترة الخصم المقطوع',
                    day: _lumpToDay ?? _fromDay,
                    onPick: () => _pickDay(
                      (day) => _lumpToDay = day,
                      initialDay: _lumpToDay ?? _fromDay,
                      markTouched: () => _lumpToDayTouched = true,
                    ),
                  ),
                  const SizedBox(height: 12),
                ],
              ],
              if (kind != _ActionKind.retroCancel) ...[
                _HotelDayField(
                  label: switch (kind) {
                    _ActionKind.stop => 'الإيقاف اعتباراً من يوم فندقي',
                    _ActionKind.correct => 'من يوم فندقي (تصحيح)',
                    _ => 'اعتباراً من يوم فندقي',
                  },
                  day: _fromDay,
                  onPick: () => _pickDay(
                    (day) => _fromDay = day,
                    markTouched: () => _fromDayTouched = true,
                  ),
                ),
                const SizedBox(height: 12),
              ],
              if ((kind == _ActionKind.add ||
                      kind == _ActionKind.changeFrom ||
                      kind == _ActionKind.correct) &&
                  _mode == 'total') ...[
                _HotelDayField(
                  label: 'إلى يوم فندقي (فترة المبلغ المقطوع)',
                  day: _toDay ?? _fromDay,
                  onPick: () => _pickDay(
                    (day) => _toDay = day,
                    initialDay: _toDay ?? _fromDay,
                    markTouched: () => _toDayTouched = true,
                  ),
                ),
                const SizedBox(height: 12),
              ] else if (kind == _ActionKind.add) ...[
                CheckboxListTile(
                  value: _toDay != null,
                  onChanged: (checked) {
                    setState(() {
                      _toDayTouched = true;
                      _toDay = (checked ?? false) ? _fromDay : null;
                    });
                    _refreshPreview();
                  },
                  title: const Text('فترة مغلقة بيوم نهاية (وإلا مفتوحة)'),
                  contentPadding: EdgeInsets.zero,
                  dense: true,
                ),
                if (_toDay != null) ...[
                  _HotelDayField(
                    label: 'إلى يوم فندقي',
                    day: _toDay!,
                    onPick: () => _pickDay(
                      (day) => _toDay = day,
                      initialDay: _toDay ?? _fromDay,
                      markTouched: () => _toDayTouched = true,
                    ),
                  ),
                  const SizedBox(height: 12),
                ],
              ],
              TextField(
                controller: _reasonController,
                decoration: InputDecoration(
                  labelText: _needsReason ? 'السبب (إلزامي)' : 'السبب',
                  border: const OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 12),
              // معاينة قبل الحفظ: لا حفظ قبل تأكيدها.
              if (_after == null)
                const _Warning(
                  'هذا المسار لا يصلح هنا: تغيير/إيقاف عند أو قبل '
                  'بداية الفترة أثر رجعي بمسار المدير فقط.',
                )
              else if (_previewError != null)
                _Warning('تعذرت المعاينة: $_previewError')
              else if (preview == null)
                const Text('جارٍ حساب المعاينة بالفترات…')
              else ...[
                Text(
                  'معاينة التسوية حتى '
                  '${preview.after.horizonDay == null ? '-' : GuestSettlementEngine.formatDay(preview.after.horizonDay!)}',
                  style: const TextStyle(fontWeight: FontWeight.bold),
                ),
                Text(
                  'المستحق قبل: ${_fmt(preview.before.totalDue)} ريال • '
                  'بعد: ${_fmt(preview.after.totalDue)} ريال • '
                  'الفرق: ${_fmtSigned(preview.dueDifference)} ريال',
                ),
                Text(
                  'المدفوع المحسوب: ${_fmt(preview.after.paid)} ريال • '
                  '${preview.after.credit > 0 ? 'رصيد دائن بعد: ${_fmt(preview.after.credit)} ريال${preview.after.coveredFutureNights != null ? ' يغطي ${preview.after.coveredFutureNights} ليلة قادمة' : ''}' : 'المتبقي بعد: ${_fmt(preview.after.remaining)} ريال'}',
                ),
                Text('ليالٍ متأثرة: ${preview.affectedNights}'),
                const SizedBox(height: 6),
                const Text(
                  'فترات ما بعد التغيير:',
                  style: TextStyle(fontWeight: FontWeight.bold),
                ),
                for (final period in preview.after.periods)
                  Text(
                    '${GuestSettlementEngine.formatDay(period.fromDay)} ← '
                    '${GuestSettlementEngine.formatDay(period.toDay)} • '
                    'غرفة ${period.roomKnown ? period.roomNumber : 'غير مؤكدة'}'
                    '${period.baseKnown ? '' : ' • أساس غير مؤكد'} • '
                    '${period.nights} ليلة • صافي '
                    '${_fmt(period.netPerNight)} ريال/ليلة • مستحق '
                    '${_fmt(period.due)} ريال',
                  ),
                if (preview.projectedAfter.horizonDay !=
                    preview.after.horizonDay)
                  Text(
                    'توقع منفصل حتى '
                    '${preview.projectedAfter.horizonDay == null ? '-' : GuestSettlementEngine.formatDay(preview.projectedAfter.horizonDay!)}: '
                    'المستحق المتوقع قبل '
                    '${_fmt(preview.projectedBefore.totalDue)} ريال، '
                    'بعد ${_fmt(preview.projectedAfter.totalDue)} ريال '
                    '(توقع لا أفق أساسي)',
                  ),
                if (preview.after.excessDiscount > 0)
                  Text(
                    'فائض خصم بعد: ${_fmt(preview.after.excessDiscount)} '
                    'ريال يقاصّ ليالٍ أخرى ولا يُعامل نقداً',
                  ),
                if (preview.after.unknownBaseDays.isNotEmpty)
                  _Warning(
                    GuestSettlementEngine.unknownBaseMessage(
                      preview.after.unknownBaseDays,
                    ),
                  ),
                if (dialogCompleted)
                  const _Warning(
                    'تحذير: حجز مكتمل — أي تغيير يمسّ '
                    'تسوية مغلقة ومساره المدير فقط.',
                  ),
                if (preview.before.paid > 0 &&
                    preview.before.remaining == 0 &&
                    preview.before.credit == 0)
                  _Warning(
                    'تحذير: الحجز مدفوع بالكامل حتى '
                    '${preview.before.horizonDay == null ? '-' : GuestSettlementEngine.formatDay(preview.before.horizonDay!)} — '
                    'أي زيادة ستولّد متبقياً جديداً وأي '
                    'تخفيض سيولّد رصيداً دائناً يبقى '
                    'أثناء الإقامة ويُرد عند المغادرة.',
                  ),
                if (preview.after.credit > 0)
                  _Warning(
                    'تغطية الرصيد الدائن بعد التغيير: '
                    '${_fmt(preview.after.credit)} ريال'
                    '${preview.after.coveredFutureNights != null ? ' يغطي ${preview.after.coveredFutureNights} ليلة قادمة${preview.after.coverageEndDay != null ? ' حتى ${GuestSettlementEngine.formatDay(preview.after.coverageEndDay!)}' : ''}' : ' يبقى رصيداً تراكمياً'}'
                    ' — لا رد نقدي أثناء الإقامة.',
                  ),
                if (preview.isRetroactive)
                  const _Warning(
                    'تحذير أثر رجعي: يتغير مستحق ليالٍ قبل '
                    'اليوم الفندقي الحالي — للمدير فقط وبسبب.',
                  ),
                if (violations.isNotEmpty)
                  _Warning(
                    'لا ليالٍ مجانية: صافي ليلة '
                    '${GuestSettlementEngine.formatDay(violations.first)} '
                    'أقل من ريال واحد — قلّل التخفيض قبل الحفظ.',
                  ),
              ],
              if (newOverlaps.isNotEmpty)
                CheckboxListTile(
                  value: _overlapAck,
                  onChanged: (checked) {
                    setState(() => _overlapAck = checked ?? false);
                    _refreshPreview();
                  },
                  title: const Text(
                    'أقرّ صراحة بجمع الفترات المتداخلة في أيام '
                    'التداخل (يُكتب الإقرار في سبب التعديل)',
                  ),
                  contentPadding: EdgeInsets.zero,
                  dense: true,
                ),
              if (widget.booking.discount > 0 &&
                  kind != _ActionKind.stop &&
                  kind != _ActionKind.retroCancel)
                CheckboxListTile(
                  value: _legacyAck,
                  onChanged: (checked) =>
                      setState(() => _legacyAck = checked ?? false),
                  title: const Text(
                    'أقرّ أن الخصم الإرثي القائم سيُجمع مع هذا '
                    'التعديل ولا يُستبدل',
                  ),
                  contentPadding: EdgeInsets.zero,
                  dense: true,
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
        FilledButton(
          onPressed: valid
              ? () => Navigator.pop(
                  context,
                  _DialogResult(
                    draft: _draft,
                    meaning: _meaning,
                    lumpToDay: _lumpToDay,
                    overlapAck: _overlapAck,
                    legacyAck: _legacyAck,
                    previewHotelDayKey: _previewHotelDayKey,
                  ),
                )
              : null,
          child: const Text('تأكيد المعاينة والحفظ'),
        ),
      ],
    );
  }
}

class _HotelDayField extends StatelessWidget {
  const _HotelDayField({
    required this.label,
    required this.day,
    required this.onPick,
  });

  final String label;
  final DateTime day;
  final VoidCallback onPick;

  @override
  Widget build(BuildContext context) {
    return TextFormField(
      key: ValueKey(GuestSettlementEngine.formatDay(day)),
      initialValue: GuestSettlementEngine.formatDay(day),
      readOnly: true,
      onTap: onPick,
      decoration: InputDecoration(
        labelText: label,
        helperText: 'يوم فندقي يبدأ 14:01 بتوقيت عدن',
        border: const OutlineInputBorder(),
        suffixIcon: IconButton(
          onPressed: onPick,
          icon: const Icon(Icons.calendar_today),
          tooltip: 'اختيار اليوم الفندقي',
        ),
      ),
    );
  }
}

/// قائمة «بعد» للمعاينة بنفس تحويلات الخدمة عند التنفيذ.
List<BookingPriceAdjustment>? _buildAfterAdjustments(
  Booking booking,
  List<BookingPriceAdjustment> adjustments,
  _Action action,
  PriceAdjustmentDraft draft,
  ReductionMeaning meaning,
  DateTime? lumpToDay,
) {
  final adj = action.adjustment;
  BookingPriceAdjustment draftAdjustment(String uuid) {
    const now = 0;
    return BookingPriceAdjustment(
      localUuid: uuid,
      createdAt: now,
      updatedAt: now,
      lastModified: now,
      createdAtEpoch: now,
      lastModifiedEpoch: now,
      version: 1,
      origin: 'local',
      vectorClock: '{}',
      deviceId: '',
      syncTimestamp: 0,
      id: 0,
      bookingLocalUuid: booking.localUuid,
      bookingLocalId: booking.id,
      roomNumber: (draft.roomNumber?.trim().isNotEmpty ?? false)
          ? draft.roomNumber!.trim()
          : booking.roomNumber,
      amount: draft.amount.toDouble(),
      effectiveHotelDay: GuestSettlementEngine.formatDay(draft.fromDay),
      endHotelDay: draft.toDay == null
          ? null
          : GuestSettlementEngine.formatDay(draft.toDay!),
      isActive: true,
      reason: draft.reason,
      bookingUuid: booking.localUuid,
      adjustmentType: draft.type,
      adjustmentMode: draft.mode,
      // إنشاء جديد عند الحفظ بـappliedAt الآن — المعاينة
      // بنفس الترتيب الزمني حتى لا يختلف إقرار الجمع.
      appliedAt: DateTime.now().millisecondsSinceEpoch ~/ 1000,
    );
  }

  switch (action.kind) {
    case _ActionKind.add:
      if (draft.amount <= 0) return null;
      return [...adjustments, draftAdjustment('preview-add')];
    case _ActionKind.changeFrom:
      if (adj == null || draft.amount <= 0) return null;
      final pair = GuestSettlementEngine.closeAndOpen(
        adjustment: adj,
        changeDay: draft.fromDay,
        newAmount: draft.amount,
        newType: draft.type,
        newMode: draft.mode,
        newReason: draft.reason,
        newUuid: 'preview-open',
        roomNumber: (draft.roomNumber?.trim().isNotEmpty ?? false)
            ? draft.roomNumber!.trim()
            : booking.roomNumber,
        appliedBy: null,
      );
      if (pair == null) return null;
      final (closed, opened) = pair;
      return [
        for (final item in adjustments)
          item.localUuid == adj.localUuid ? closed : item,
        opened.copyWith(
          endHotelDay: Value(
            draft.toDay == null
                ? opened.endHotelDay
                : GuestSettlementEngine.formatDay(draft.toDay!),
          ),
          // الخدمة تختم الفترة المفتوحة بـappliedAt الآن.
          appliedAt: Value(DateTime.now().millisecondsSinceEpoch ~/ 1000),
        ),
      ];
    case _ActionKind.stop:
      if (adj == null) return null;
      final closed = GuestSettlementEngine.stopFrom(adj, draft.fromDay);
      if (closed == null) return null;
      return [
        for (final item in adjustments)
          item.localUuid == adj.localUuid ? closed : item,
      ];
    case _ActionKind.reduce:
      if (adj == null || draft.amount <= 0) return null;
      final closed = GuestSettlementEngine.stopFrom(adj, draft.fromDay);
      if (closed == null) return null;
      // الخدمة تفتح تخفيض الجاري في غرفة الحجز الحالية
      // دائماً، لا نطاق مقطع الزيادة التاريخي.
      final opened = switch (meaning) {
        ReductionMeaning.stopIncreaseToBase => null,
        ReductionMeaning.belowBase =>
          draftAdjustment('preview-reduce').copyWith(
            adjustmentType: const Value(0),
            adjustmentMode: const Value('per_night'),
            endHotelDay: Value(adj.endHotelDay),
            roomNumber: Value(booking.roomNumber),
          ),
        ReductionMeaning.lumpSum => draftAdjustment('preview-reduce').copyWith(
          adjustmentType: const Value(0),
          adjustmentMode: const Value('total'),
          endHotelDay: Value(
            GuestSettlementEngine.formatDay(lumpToDay ?? draft.fromDay),
          ),
          roomNumber: Value(booking.roomNumber),
        ),
      };
      return [
        for (final item in adjustments)
          item.localUuid == adj.localUuid ? closed : item,
        ?opened,
      ];
    case _ActionKind.correct:
      if (adj == null || draft.amount <= 0) return null;
      return [
        for (final item in adjustments)
          item.localUuid == adj.localUuid
              // التصحيح في الخدمة يحفظ غرفة الصف وappliedAt
              // الأصليين — المعاينة بنفسهما لا بغرفة اليوم.
              ? draftAdjustment(adj.localUuid).copyWith(
                  roomNumber: Value(adj.roomNumber),
                  appliedAt: Value(adj.appliedAt),
                )
              : item,
      ];
    case _ActionKind.retroCancel:
      if (adj == null) return null;
      return adjustments
          .where((item) => item.localUuid != adj.localUuid)
          .toList(growable: false);
  }
}
