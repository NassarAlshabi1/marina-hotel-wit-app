import 'dart:async';

import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

import '../components/widgets/neu_card.dart';
import '../utils/hotel_day_ticker.dart';
import '../utils/hotel_time_engine.dart';
import '../utils/hotel_timezone.dart';

/// نطاق تاريخ للتقرير
class DateRange {
  const DateRange({this.from, this.to});
  final DateTime? from;
  final DateTime? to;

  bool get isValid => from != null && to != null;
}

/// تحكم برمجي بفلتر التاريخ — يسمح بقراءة وتعديل التواريخ من خارج الويدجت
class DateFilterController {
  _ReportDateFilterWidgetState? _state;

  /// قراءة التاريخ الحالي "من"
  DateTime? get fromDate => _state?._fromDate;

  /// قراءة التاريخ الحالي "إلى"
  DateTime? get toDate => _state?._toDate;

  /// قراءة النطاق الكامل
  DateRange get dateRange => DateRange(from: fromDate, to: toDate);

  void _attach(_ReportDateFilterWidgetState state) {
    _state = state;
  }

  void _detach() {
    _state = null;
  }

  /// تطبيق فلتر سريع برمجياً
  void applyQuickFilter(String type) {
    _state?._applyQuickFilter(type);
  }

  /// نهاية اليوم الفندقي المختار «إلى»: 14:00:59 من اليوم التالي،
  /// فيشمل اليوم المختار كاملًا بحدّ 14:01 لا ينزاح لليوم السابق.
  static DateTime hotelDayEndFor(DateTime pickedDay) => DateTime(
    pickedDay.year,
    pickedDay.month,
    pickedDay.day + 1,
    HotelTimeEngine.boundaryHour,
    0,
    59,
    999,
  );

  /// اليوم الفندقي الذي تمثّله نهاية نطاق [to] (14:00:59 غدًا ←
  /// يوم اليوم): ما يعرضه زر «إلى» وما يفتح عليه المنتقي، لا
  /// تاريخ الغد الخام.
  static DateTime hotelDayOfEnd(DateTime to) =>
      DateTime(to.year, to.month, to.day - 1);

  /// تعيين تواريخ يدوياً مع مراعاة قواعد 14:01/14:00
  void setDates(DateTime? from, DateTime? to) {
    _state?._setDates(from, to);
  }

  /// النطاق الافتراضي لليوم الفندقي الحالي (14:01 → 14:00 من اليوم التالي)
  /// بتوقيت الفندق Asia/Aden لا منطقة الجهاز.
  static DateRange getDefaultHotelDayRange({DateTime? now}) {
    final range = HotelTimeEngine.getHotelDayRange(
      now ?? HotelTimezone.now(),
    );
    return DateRange(from: range['start'], to: range['end']);
  }

  /// حساب نطاق زمني لفلتر سريع محدد.
  ///
  /// الأساس هو تاريخ اليوم الفندقي الحالي في عدن: الأسبوع من اثنينه،
  /// والشهر من أوله، والسنة من أولها — كلها 14:01، والنهاية 14:00:59
  /// من اليوم التالي لليوم الفندقي الحالي. لا انزياح لليوم السابق
  /// (كان أول الشهر منتصف الليل فيُحسب آخر يوم من الشهر السابق).
  /// [now] لحظة مطلقة (UTC) أو وقت جداري فندقي للاختبارات.
  static DateRange computeQuickFilterRange(String type, {DateTime? now}) {
    final hotelNow = HotelTimezone.toHotelDateTime(
      now ?? HotelTimezone.now(),
    );
    final hotelDay = HotelTimeEngine.getHotelDay(hotelNow);
    DateTime startOf(DateTime day) => DateTime(
      day.year,
      day.month,
      day.day,
      HotelTimeEngine.boundaryHour,
      HotelTimeEngine.boundaryMinute,
    );
    final end = DateTime(
      hotelDay.year,
      hotelDay.month,
      hotelDay.day + 1,
      HotelTimeEngine.boundaryHour,
      0,
      59,
      999,
    );
    switch (type) {
      case 'week':
        final monday = DateTime(
          hotelDay.year,
          hotelDay.month,
          hotelDay.day - (hotelDay.weekday - 1),
        );
        return DateRange(from: startOf(monday), to: end);
      case 'month':
        return DateRange(
          from: startOf(DateTime(hotelDay.year, hotelDay.month)),
          to: end,
        );
      case 'year':
        return DateRange(from: startOf(DateTime(hotelDay.year)), to: end);
      case 'hotelDay':
      default:
        return getDefaultHotelDayRange(now: hotelNow);
    }
  }
}

/// ويدجت فلتر التاريخ المشترك لجميع شاشات التقارير
///
/// يوفر:
/// - شيبس الفلترة السريعة (اليوم الفندقي، الأسبوع، الشهر، السنة)
/// - أزرار اختيار التاريخ مع ضبط تلقائي 14:01 / 14:00
/// - منطق اليوم الفندقي عبر [HotelTimeEngine]
///
/// **الاستخدام الأساسي:**
/// ```dart
/// ReportDateFilterWidget(
///   controller: _filterController,
///   onDateRangeChanged: (range) {
///     _fromDate = range.from;
///     _toDate = range.to;
///     _fetchReport();
///   },
/// )
/// ```
class ReportDateFilterWidget extends StatefulWidget {
  const ReportDateFilterWidget({
    required this.onDateRangeChanged,
    super.key,
    this.controller,
    this.extraChips,
    this.dateButtonsBuilder,
    this.dateButtonsFirst = false,
  });

  /// تحكم برمجي (اختياري) — للقراءة والتعديل من خارج الويدجت
  final DateFilterController? controller;

  /// يُستدعى عند تغيير النطاق الزمني (مطلوب)
  final ValueChanged<DateRange> onDateRangeChanged;

  /// شيبس إضافية تُعرض بعد شيبس الفلترة السريعة (اختياري)
  final List<Widget>? extraChips;

  /// بناء مخصص لأزرار التاريخ (اختياري).
  ///
  /// عند توفيره، يُستدعى بدلاً من الأزرار الافتراضية (OutlinedButton).
  /// يُمرَّر `onPickFrom` و `onPickTo` لربطها بمُنتقي التاريخ الداخلي.
  final List<Widget> Function(
    BuildContext context,
    VoidCallback onPickFrom,
    VoidCallback onPickTo,
  )?
  dateButtonsBuilder;

  /// إذا كان true، تظهر أزرار التاريخ قبل شيبس الفلترة.
  /// الافتراضي false (الشيبس أولاً ثم أزرار التاريخ).
  final bool dateButtonsFirst;

  @override
  State<ReportDateFilterWidget> createState() => _ReportDateFilterWidgetState();
}

class _ReportDateFilterWidgetState extends State<ReportDateFilterWidget> {
  late DateTime _fromDate;
  late DateTime _toDate;
  String _quickFilterType = 'hotelDay';
  bool _manualRange = false;
  StreamSubscription<String>? _hotelDaySub;
  String? _rangeHotelDayKey;

  @override
  void initState() {
    super.initState();
    // تهيئة النطاق الافتراضي: اليوم الفندقي الحالي (14:01 → 14:00)
    final range = DateFilterController.getDefaultHotelDayRange();
    _fromDate = range.from!;
    _toDate = range.to!;
    widget.controller?._attach(this);
    _rangeHotelDayKey = HotelDayTicker.instance.currentDayKey;
    // عبور 14:01: الافتراضي/السريع يعيد حسابه ويُشعر الأب
    // ليعيد الجلب؛ النطاق اليدوي لا يُمس.
    _hotelDaySub = HotelDayTicker.instance.dayChanges.listen((day) {
      if (!mounted || day == _rangeHotelDayKey) return;
      _rangeHotelDayKey = day;
      if (!_manualRange) _applyQuickFilter(_quickFilterType);
    });
  }

  @override
  void didUpdateWidget(covariant ReportDateFilterWidget oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller?._detach();
      widget.controller?._attach(this);
    }
  }

  @override
  void dispose() {
    unawaited(_hotelDaySub?.cancel());
    widget.controller?._detach();
    super.dispose();
  }

  // ═══════════════════════════════════════════════════════════════
  // منطق الفلترة
  // ═══════════════════════════════════════════════════════════════

  /// تطبيق فلتر سريع
  void _applyQuickFilter(String type) {
    _quickFilterType = type;
    _manualRange = false;
    final range = DateFilterController.computeQuickFilterRange(type);
    if (range.from != null && range.to != null) {
      setState(() {
        _fromDate = range.from!;
        _toDate = range.to!;
      });
      _notifyChanged();
    }
  }

  /// تعيين تواريخ يدوياً (من الخارج عبر Controller)
  void _setDates(DateTime? from, DateTime? to) {
    if (from == null || to == null) {
      return;
    }
    _manualRange = true;
    setState(() {
      _fromDate = from;
      _toDate = to;
    });
    _notifyChanged();
  }

  /// إرسال النطاق الجديد للشاشة الأب
  void _notifyChanged() {
    widget.onDateRangeChanged(DateRange(from: _fromDate, to: _toDate));
  }

  /// فتح منتقي التاريخ
  Future<void> _pickDate({required bool isFrom}) async {
    // «إلى» مخزّن نهايةً (14:00:59 غدًا)؛ المنتقي يفتح على اليوم
    // الفندقي نفسه لا الغد، وإلا أزاح الاختيار يومًا كاملًا.
    final initialDate = isFrom
        ? _fromDate
        : DateFilterController.hotelDayOfEnd(_toDate);
    final picked = await showDatePicker(
      context: context,
      initialDate: initialDate,
      firstDate: DateTime(2020),
      lastDate: DateTime(2100),
    );
    if (picked != null) {
      setState(() {
        _manualRange = true;
        if (isFrom) {
          // ✅ ضبط الساعة 14:01 تلقائياً (بداية اليوم الفندقي)
          _fromDate = DateTime(
            picked.year,
            picked.month,
            picked.day,
            HotelTimeEngine.boundaryHour,
            HotelTimeEngine.boundaryMinute,
          );
          // مقارنة بمفتاح اليوم الفندقي لا باللحظة المطلقة: الافتراضي
          // TZDateTime عدن والمختار جداري ساذج، فالمقارنة المطلقة
          // تخطئ على جهاز بمنطقة غير عدن ولا تصحح الانقلاب.
          if (HotelTimeEngine.getHotelDayKey(dateTime: _fromDate).compareTo(
                HotelTimeEngine.getHotelDayKey(dateTime: _toDate),
              ) >
              0) {
            // نهاية اليوم الفندقي = 14:00:59 من اليوم التالي
            _toDate = DateFilterController.hotelDayEndFor(picked);
          }
        } else {
          // نهاية اليوم الفندقي المختار نفسه: 14:00:59 من اليوم
          // التالي — اختيار «إلى» لا ينزاح لليوم السابق.
          _toDate = DateFilterController.hotelDayEndFor(picked);
          if (HotelTimeEngine.getHotelDayKey(dateTime: _toDate).compareTo(
                HotelTimeEngine.getHotelDayKey(dateTime: _fromDate),
              ) <
              0) {
            _fromDate = _toDate.subtract(const Duration(days: 1));
            _fromDate = DateTime(
              _fromDate.year,
              _fromDate.month,
              _fromDate.day,
              HotelTimeEngine.boundaryHour,
              HotelTimeEngine.boundaryMinute,
            );
          }
        }
      });
      _notifyChanged();
    }
  }

  // ═══════════════════════════════════════════════════════════════
  // فحوصات حالة الشيبس — تحديد الشريحة النشطة
  // ═══════════════════════════════════════════════════════════════

  /// هل الفلتر الحالي مطابق لليوم الفندقي؟
  bool _isHotelDayActive() {
    final range = DateFilterController.computeQuickFilterRange('hotelDay');
    return _fromDate.year == range.from!.year &&
        _fromDate.month == range.from!.month &&
        _fromDate.day == range.from!.day;
  }

  /// هل الفلتر الحالي مطابق لبداية الأسبوع الحالي؟
  bool _isThisWeekActive() {
    final range = DateFilterController.computeQuickFilterRange('week');
    return _fromDate.year == range.from!.year &&
        _fromDate.month == range.from!.month &&
        _fromDate.day == range.from!.day;
  }

  /// هل الفلتر الحالي مطابق لبداية الشهر الحالي؟
  bool _isThisMonthActive() {
    final range = DateFilterController.computeQuickFilterRange('month');
    return _fromDate.year == range.from!.year &&
        _fromDate.month == range.from!.month &&
        _fromDate.day == range.from!.day;
  }

  /// هل الفلتر الحالي مطابق لبداية السنة الحالية؟
  bool _isThisYearActive() {
    final range = DateFilterController.computeQuickFilterRange('year');
    return _fromDate.year == range.from!.year &&
        _fromDate.month == range.from!.month &&
        _fromDate.day == range.from!.day;
  }

  // ═══════════════════════════════════════════════════════════════
  // بناء الواجهة
  // ═══════════════════════════════════════════════════════════════

  @override
  Widget build(BuildContext context) {
    // بناء صف شيبس الفلترة السريعة
    final chipsRow = SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: Row(
        children: [
          NeuQuickFilterChip(
            label: 'اليوم الفندقي',
            selected: _isHotelDayActive(),
            onTap: () => _applyQuickFilter('hotelDay'),
          ),
          const SizedBox(width: 6),
          NeuQuickFilterChip(
            label: 'الأسبوع',
            selected: _isThisWeekActive(),
            onTap: () => _applyQuickFilter('week'),
          ),
          const SizedBox(width: 6),
          NeuQuickFilterChip(
            label: 'الشهر',
            selected: _isThisMonthActive(),
            onTap: () => _applyQuickFilter('month'),
          ),
          const SizedBox(width: 6),
          NeuQuickFilterChip(
            label: 'السنة',
            selected: _isThisYearActive(),
            onTap: () => _applyQuickFilter('year'),
          ),
          // شيبس إضافية من الشاشة الأب
          if (widget.extraChips != null) ...[
            const SizedBox(width: 6),
            ...widget.extraChips!,
          ],
        ],
      ),
    );

    // بناء أزرار التاريخ
    Widget dateButtons;
    if (widget.dateButtonsBuilder != null) {
      dateButtons = Row(
        children: widget.dateButtonsBuilder!(
          context,
          () => _pickDate(isFrom: true),
          () => _pickDate(isFrom: false),
        ),
      );
    } else {
      dateButtons = Wrap(
        spacing: 8,
        runSpacing: 8,
        children: [
          _buildDefaultDateSelector(
            label: 'من (14:01)',
            value: _fromDate,
            onPressed: () => _pickDate(isFrom: true),
          ),
          _buildDefaultDateSelector(
            label: 'إلى (14:00)',
            value: DateFilterController.hotelDayOfEnd(_toDate),
            onPressed: () => _pickDate(isFrom: false),
          ),
        ],
      );
    }

    // ترتيب العناصر حسب التفضيل
    final selectedRangeLabel =
        'النطاق: ${DateFormat('yyyy-MM-dd').format(_fromDate)} 14:01'
        ' - ${DateFormat('yyyy-MM-dd').format(DateFilterController.hotelDayOfEnd(_toDate))} 14:00';

    final children = widget.dateButtonsFirst
        ? [
            dateButtons,
            const SizedBox(height: 8),
            chipsRow,
            const SizedBox(height: 6),
            Text(
              selectedRangeLabel,
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                color: Theme.of(context).colorScheme.outline,
              ),
            ),
          ]
        : [
            chipsRow,
            const SizedBox(height: 8),
            dateButtons,
            const SizedBox(height: 6),
            Text(
              selectedRangeLabel,
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                color: Theme.of(context).colorScheme.outline,
              ),
            ),
          ];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: children,
    );
  }

  /// بناء زر تاريخ افتراضي (OutlinedButton)
  Widget _buildDefaultDateSelector({
    required String label,
    required DateTime? value,
    required VoidCallback onPressed,
  }) {
    final text = value != null ? DateFormat('yyyy-MM-dd').format(value) : '—';
    return OutlinedButton(
      onPressed: onPressed,
      style: OutlinedButton.styleFrom(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        textStyle: const TextStyle(fontSize: 11),
      ),
      child: Text('$label: $text'),
    );
  }
}
