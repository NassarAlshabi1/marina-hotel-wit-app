import 'dart:math' as math;

import 'package:drift/drift.dart' show Value;

import 'local_db.dart';

/// محرك فترات/تسوية الضيف الواحد (خطة زيادة/تخفيض/نقل وتسوية
/// الضيف، مراحل 0–4) — نقي بلا كتابة ولا قاعدة بيانات، فتستخدمه
/// المعاينة قبل الحفظ وبطاقة التسوية والاختبارات بنفس الأرقام،
/// مطابقاً سلوكياً لعقد Kotlin `GuestSettlementEngine` حرفياً.
///
/// القاعدة الحاكمة: صافي كل ليلة = أساس مقطع الإقامة + الزيادات
/// السارية في يومها الفندقي − التخفيضات السارية فيه − الخصم الإرثي
/// الليلي الساري. كل المبالغ ريالات صحيحة، واليوم الفندقي مفتاح
/// `yyyy-MM-dd` بحدّ 14:01 Asia/Aden (يحسبه HotelTimeEngine عند
/// الإدخال؛ هنا أيام صريحة فقط، ممثلة بتاريخ UTC منتصف الليل حتى
/// لا تنزاح بمنطقة الجهاز).
///
/// الماضي لا يتغير بتغيير مستقبلي: تغيير السعر من تاريخ = إغلاق
/// الفترة القديمة في اليوم السابق وفتح فترة جديدة بهوية UUID جديدة
/// ([GuestSettlementEngine.closeAndOpen])، والإيقاف إغلاق عند اليوم
/// السابق لبداية الإيقاف ([GuestSettlementEngine.stopFrom])،
/// والإلغاء الرجعي الكامل استثناء مدير موثّق في طبقة الخدمة.

/// ليلة واحدة بأساس مقطعها (غرفة/سعر تاريخي لا يُعاد تسعيره).
class SettlementNightInput {
  const SettlementNightInput({
    required this.day,
    required this.roomNumber,
    required this.baseRate,
    this.baseKnown = true,
    this.roomKnown = true,
  });

  final DateTime day;
  final String roomNumber;
  final int baseRate;

  /// أساس مخزن/مقطع معروف؛ false = ليلة ماضية بلا أساس مخزن.
  final bool baseKnown;

  /// غرفة مقطع مؤكدة؛ false عند تعارض نسب التعديلات.
  final bool roomKnown;
}

/// الخصم الإداري الإرثي `bookings.discount` كما هو مخزّن.
class LegacyDiscount {
  const LegacyDiscount({
    this.amount = 0,
    this.type = 'per_night',
    this.startDay,
  });

  final int amount;
  final String type;
  final DateTime? startDay;

  bool get isPerNight => amount > 0 && type != 'total';
  bool get isTotal => amount > 0 && type == 'total';
}

/// فترة متصلة بنفس الغرفة والأساس والتعديلات — صف جدول التسوية.
class SettlementPeriod {
  const SettlementPeriod({
    required this.fromDay,
    required this.toDay,
    required this.roomNumber,
    required this.nights,
    required this.basePerNight,
    required this.surchargePerNight,
    required this.discountPerNight,
    required this.netPerNight,
    required this.due,
    required this.paidAllocated,
    this.roomKnown = true,
    this.baseKnown = true,
  });

  final DateTime fromDay;
  final DateTime toDay;
  final String roomNumber;
  final int nights;
  final int basePerNight;
  final int surchargePerNight;
  final int discountPerNight;
  final int netPerNight;

  /// مستحق الفترة بعد توزيع الخصم الإرثي الكلي تناسبياً.
  final int due;

  /// نصيب الفترة من المدفوع المحسوب (الأقدم أولاً).
  final int paidAllocated;
  final bool roomKnown;
  final bool baseKnown;

  int get remaining => math.max(0, due - paidAllocated);
}

/// فترتا تعديل نشطتان متداخلتان من نفس النوع والنمط.
class AdjustmentOverlap {
  const AdjustmentOverlap({
    required this.firstUuid,
    required this.secondUuid,
    required this.fromDay,
    required this.toDay,
  });

  final String firstUuid;
  final String secondUuid;
  final DateTime fromDay;
  final DateTime? toDay;
}

class GuestSettlement {
  const GuestSettlement({
    required this.periods,
    required this.nightsCount,
    required this.grossDue,
    required this.legacyTotalApplied,
    required this.totalDue,
    required this.paid,
    required this.remaining,
    required this.credit,
    required this.coveredFutureNights,
    required this.coverageEndDay,
    required this.freeNightViolations,
    required this.overlaps,
    required this.horizonDay,
    this.excessDiscount = 0,
    this.unknownBaseDays = const [],
  });

  final List<SettlementPeriod> periods;
  final int nightsCount;

  /// المستحق قبل الخصم الإرثي الكلي.
  final int grossDue;

  /// الخصم الإرثي الكلي المطبق فعلاً بعد حدّ ريال/ليلة.
  final int legacyTotalApplied;
  final int totalDue;

  /// المدفوع المحسوب فقط (بلا ملغاة/معلقة/رد مغادرة ملغي).
  final int paid;

  /// المتبقي كما يُعرض: لا سالب أبداً.
  final int remaining;

  /// الرصيد الدائن للنزيل (يبقى أثناء الإقامة، يُرد عند المغادرة).
  final int credit;

  /// ليالٍ قادمة يغطيها الرصيد الدائن كاملة؛ null = تغطية بلا حدّ معروف.
  final int? coveredFutureNights;
  final DateTime? coverageEndDay;

  /// أيام صافيها أقل من ريال واحد رغم أساس موجب — تُرفض قبل الحفظ.
  final List<DateTime> freeNightViolations;
  final List<AdjustmentOverlap> overlaps;

  /// فائض خصم قائم تجاوز صافي ليالٍ أو حدّ ريال/ليلة: مرئي
  /// ومحفوظ، يقاصّ مستحق ليالٍ أخرى في الأفق نفسه أولاً. ليس
  /// رصيداً نقدياً يُردّ ما لم يقابله مدفوع فعلي في [credit].
  final int excessDiscount;

  /// ليالٍ ماضية بلا أساس مخزن — لا تُسعّر بسعر اليوم صامتاً.
  final List<DateTime> unknownBaseDays;

  /// آخر يوم فندقي داخل نطاق هذه التسوية (أفق المعاينة).
  final DateTime? horizonDay;
}

class SettlementPreview {
  const SettlementPreview({
    required this.before,
    required this.after,
    required this.projectedBefore,
    required this.projectedAfter,
    required this.dueDifference,
    required this.affectedNights,
    required this.isRetroactive,
  });

  final GuestSettlement before;
  final GuestSettlement after;

  /// توقّع حتى نهاية الفترة المقترحة/المغادرة إن امتد الأفق.
  final GuestSettlement projectedBefore;
  final GuestSettlement projectedAfter;

  /// فرق المستحق (بعد − قبل) بريالات صحيحة موقّعة.
  final int dueDifference;

  /// ليالٍ تغيّر صافيها فعلاً بين قبل/بعد.
  final int affectedNights;

  /// هل يمسّ التغيير ليالٍ قبل اليوم الفندقي الحالي؟
  final bool isRetroactive;
}

/// تفسيرات «تخفيض مبلغ من السعر الجاري» الثلاثة الصريحة.
enum ReductionMeaning { stopIncreaseToBase, belowBase, lumpSum }

class ReductionOption {
  const ReductionOption({
    required this.meaning,
    required this.resultingNetPerNight,
    required this.label,
  });

  final ReductionMeaning meaning;

  /// صافي الليلة الناتج (للمقطوع: صافي الليلة بعد إيقاف الزيادة).
  final int resultingNetPerNight;
  final String label;
}

/// قرار استمرار/إيقاف التعديلات عند نقل الغرفة — لا افتراضي صامت.
enum TransferDecision { continueAdjustments, stopAdjustments }

sealed class TransferAction {
  const TransferAction();
}

/// إغلاق فترة الغرفة القديمة عند اليوم السابق للنقل.
class TransferClose extends TransferAction {
  const TransferClose(this.closed);
  final BookingPriceAdjustment closed;
}

/// فتح فترة الغرفة الجديدة من يوم النقل بهوية جديدة.
class TransferOpen extends TransferAction {
  const TransferOpen(this.opened);
  final BookingPriceAdjustment opened;
}

/// تعديل يبدأ يوم النقل/بعده: استمراره إعادة نسبة لغرفته الجديدة فقط.
class TransferRetagRoom extends TransferAction {
  const TransferRetagRoom(this.updated);
  final BookingPriceAdjustment updated;
}

/// إيقاف تعديل يبدأ يوم النقل/بعده: تعطيل موثّق لا حذف.
class TransferDeactivate extends TransferAction {
  const TransferDeactivate(this.adjustment);
  final BookingPriceAdjustment adjustment;
}

class _Row {
  const _Row(this.night, this.surcharge, this.discount, this.net);
  final SettlementNightInput night;
  final int surcharge;
  final int discount;
  final int net;
}

/// تعديل مُحلَّل مرة واحدة (بداية/نهاية/نمط/نوع/إقرار) بدل إعادة
/// تحليل التواريخ لكل ليلة — تقارير/Telegram بحجوزات كثيرة كانت
/// تدفع O(ليالٍ × تعديلات²) تحليلات. النتائج مطابقة حرفياً.
class _Prepared {
  _Prepared(this.adj)
    : start = GuestSettlementEngine.parseDay(adj.effectiveHotelDay),
      end = GuestSettlementEngine.parseDay(adj.endHotelDay),
      mode = GuestSettlementEngine._modeOf(adj),
      type = adj.adjustmentType ?? 0,
      magnitude = GuestSettlementEngine.wholeAmount(adj.amount),
      ack = GuestSettlementEngine.isStackAcknowledged(adj);

  final BookingPriceAdjustment adj;
  final DateTime? start;
  final DateTime? end;
  final String mode;
  final int type;
  final int magnitude;
  final bool ack;

  /// فترات أسبق من نفس النوع والنمط تتداخل هذه — تُكبت حصتها في
  /// أيام التداخل ما لم يُقرّ الجمع (نفس effectiveShareForDay).
  final List<_Prepared> earlierOverlaps = [];

  bool get usable =>
      adj.isActive && adj.reason != 'legacy_discount' && start != null;

  bool covers(DateTime day) =>
      usable && !day.isBefore(start!) && (end == null || !day.isAfter(end!));

  int share(DateTime day) {
    if (!covers(day) || magnitude <= 0) return 0;
    final signed = type == 0 ? -magnitude : magnitude;
    if (mode != 'total') return signed;
    if (end == null) return day == start ? signed : 0;
    final span = math.max(1, end!.difference(start!).inDays + 1);
    final index = day.difference(start!).inDays;
    final part = magnitude ~/ span + (index < magnitude % span ? 1 : 0);
    return signed < 0 ? -part : part;
  }

  int effectiveShare(DateTime day) {
    final value = share(day);
    if (value == 0 || ack) return value;
    for (final other in earlierOverlaps) {
      if (!other.covers(day)) continue;
      // إقرار الجمع على فترة أسبق سرياناً لكنها أُنشئت بعد هذه
      // الفترة (appliedAt أحدث) كان إقراراً بجمعها فوق هذه
      // بعينها — كإضافة اليوم فوق زيادة تبدأ الشهر القادم.
      // بلا هذا الشرط كان الإقرار بلا أثر ويُكبت القائم صامتاً
      // فيُستبدل لا يُجمع. إقرار أقدم من هذه لا يرفع كبتها:
      // جمعها يحتاج إقرارها هي.
      final ackedAt = other.adj.appliedAt;
      if (other.ack && ackedAt != null && ackedAt > (adj.appliedAt ?? -1)) {
        continue;
      }
      return 0;
    }
    return value;
  }
}

/// فهرس حصص تعديلات مُحلَّل مرة واحدة لقائمة تعديلات حجز:
/// تفكيك الليالي/التقارير يسأل كل ليلة دون إعادة تحليل التواريخ
/// أو فحص التداخل من الصفر. النتائج مطابقة effectiveShareForDay.
class SettlementAdjustmentIndex {
  SettlementAdjustmentIndex(List<BookingPriceAdjustment> adjustments)
    : _prepared = _prepare(adjustments);

  final List<_Prepared> _prepared;

  /// الحصة الفعلية الموقّعة لكل تعديل في [day] بمفتاح UUID.
  Map<String, int> sharesForDay(DateTime day) => {
    for (final item in _prepared) item.adj.localUuid: item.effectiveShare(day),
  };
}

List<_Prepared> _prepare(List<BookingPriceAdjustment> adjustments) {
  final prepared = [for (final adj in adjustments) _Prepared(adj)];
  for (final item in prepared) {
    if (!item.usable) continue;
    for (final other in prepared) {
      if (identical(other, item) || !other.usable) continue;
      if (other.adj.localUuid == item.adj.localUuid) continue;
      if (other.type != item.type || other.mode != item.mode) continue;
      if (GuestSettlementEngine._isEarlierOverlap(other.adj, item.adj)) {
        item.earlierOverlaps.add(other);
      }
    }
  }
  return prepared;
}

abstract final class GuestSettlementEngine {
  static const int _maxCoverageNights = 3650;

  /// خيارات تخفيض [amount] من صافي جارٍ [currentNet] أساسه
  /// [baseNet]: الافتراضي العودة إلى الأساس بإيقاف الزيادة
  /// (17,000 − 2,000 = 15,000 لا 13,000)، والنزول تحت الأساس
  /// خيار منفصل صريح، والمقطوع مرة واحدة خيار ثالث.
  static List<ReductionOption> reductionOptions({
    required int currentNet,
    required int baseNet,
    required int amount,
  }) {
    if (amount <= 0) {
      throw ArgumentError('مبلغ التخفيض يجب أن يكون أكبر من صفر');
    }
    return [
      ReductionOption(
        meaning: ReductionMeaning.stopIncreaseToBase,
        resultingNetPerNight: baseNet,
        label: 'إيقاف الزيادة والعودة إلى $baseNet ريال لليلة',
      ),
      ReductionOption(
        meaning: ReductionMeaning.belowBase,
        resultingNetPerNight: baseNet - amount,
        label: 'تخفيض تحت السعر الأصلي إلى ${baseNet - amount} ريال لليلة',
      ),
      ReductionOption(
        meaning: ReductionMeaning.lumpSum,
        resultingNetPerNight: baseNet,
        label: 'خصم تسوية مقطوع $amount ريال مرة واحدة مع إيقاف الزيادة',
      ),
    ];
  }

  /// يوم فندقي صريح `yyyy-MM-dd` (أول 10 محارف) بتاريخ UTC، أو null.
  static DateTime? parseDay(String? raw) {
    final text = raw?.trim();
    if (text == null || text.length < 10) return null;
    final day = text.substring(0, 10);
    final match = RegExp(r'^(\d{4})-(\d{2})-(\d{2})$').firstMatch(day);
    if (match == null) return null;
    final year = int.parse(match.group(1)!);
    final month = int.parse(match.group(2)!);
    final dayOfMonth = int.parse(match.group(3)!);
    final parsed = DateTime.utc(year, month, dayOfMonth);
    if (parsed.year != year ||
        parsed.month != month ||
        parsed.day != dayOfMonth) {
      return null;
    }
    return parsed;
  }

  static String formatDay(DateTime day) =>
      '${day.year.toString().padLeft(4, '0')}-'
      '${day.month.toString().padLeft(2, '0')}-'
      '${day.day.toString().padLeft(2, '0')}';

  /// ليالٍ ماضية منقضية بلا صف دفتر مخزن بين الدخول والأفق:
  /// أساسها مجهول على هذا الجهاز فلا تُسعَّر بسعر اليوم صامتاً
  /// في الدفع/المغادرة، ورسالتها [unknownBaseMessage].
  static List<DateTime> unknownPastDays({
    required DateTime? checkinDay,
    required DateTime? horizonDay,
    required Iterable<DateTime> storedDays,
    required DateTime todayHotelDay,
  }) {
    if (checkinDay == null || horizonDay == null) return const [];
    final stored = storedDays.toSet();
    final yesterday = todayHotelDay.subtract(const Duration(days: 1));
    final lastPast = horizonDay.isBefore(yesterday) ? horizonDay : yesterday;
    if (lastPast.isBefore(checkinDay)) return const [];
    final result = <DateTime>[];
    var day = checkinDay;
    while (!day.isAfter(lastPast)) {
      if (!stored.contains(day)) result.add(day);
      day = day.add(const Duration(days: 1));
    }
    return result;
  }

  /// رسالة تشغيل واحدة لأساس ماضٍ مجهول في كل واجهة (بطاقة
  /// التسوية/المعاينة/حارس الخدمة/ملخص الدفع/المغادرة): عدد
  /// الليالي ونطاقها، وأن إجراء المستخدم إكمال السحب/المزامنة،
  /// وأنه لا تغيير رجعي ولا تسعير بسعر اليوم حتى تصل بياناتها.
  static String unknownBaseMessage(List<DateTime> days) {
    if (days.isEmpty) return '';
    final ordered = days.toSet().toList()..sort();
    final range = ordered.length == 1
        ? 'ليلة ${formatDay(ordered.first)}'
        : '${ordered.length} ليالٍ ماضية من ${formatDay(ordered.first)} '
              'إلى ${formatDay(ordered.last)}';
    return 'ينقص سعر الأساس المخزن لـ$range على هذا الجهاز — '
        'لم تصل بيانات تلك الليالي كاملة بعد. أكمل السحب/'
        'المزامنة حتى تنتهي ثم أعد المحاولة؛ حتى تصل لن '
        'يُغيَّر مستحق تلك الليالي بأثر رجعي ولن تُسعَّر '
        'بسعر الغرفة الحالي.';
  }

  /// ريال صحيح بلا كسور: القطع نحو الصفر (لصق 100.5 يعطي 100).
  static int wholeAmount(double value) =>
      value.isFinite ? value.abs().truncate() : 0;

  /// ريال صحيح موقّع: القطع نحو الصفر مع حفظ الإشارة — مدفوع
  /// فيه رد مغادرة سالب لا يُجمع بقيمته المطلقة فيظهر دائن وهمي.
  static int signedWholeAmount(double value) =>
      value.isFinite ? value.truncate() : 0;

  /// حدّ صافي الإقامة بعد خصم كلي موزع تناسبياً: أصغر مجموع
  /// تبقى به حصة كل ليلة موجبة ريالاً واحداً على الأقل
  /// (ceil(المجموع/أصغر صافي)) — نفس أرضية الحساب الكنوني.
  static int minNetTotal(Iterable<int> rates) {
    final positive = rates.where((r) => r > 0).toList(growable: false);
    if (positive.isEmpty) return 0;
    final sum = positive.fold<int>(0, (s, r) => s + r);
    final minRate = positive.reduce(math.min);
    return math.max(1, (sum / minRate).ceil());
  }

  /// نصيب يوم فندقي من تعديل واحد موقّعاً: `per_night` كاملاً داخل
  /// النطاق، و`total` موزعاً على كامل مدة النطاق المعلنة بحصص
  /// صحيحة مجموعها المبلغ تماماً (الباقي +1 لأول الليالي)، وبلا
  /// نهاية مرة واحدة في يوم السريان — لا يُحمّل كله على ليلة ثم
  /// يُقصّ ويضيع باقيه. سجل `legacy_discount` مستثنى (مساره
  /// خصم الحجز نفسه، تمريره هنا تخفيض مزدوج).
  static int shareForDay(BookingPriceAdjustment adjustment, DateTime day) {
    if (!adjustment.isActive || adjustment.reason == 'legacy_discount') {
      return 0;
    }
    final start = parseDay(adjustment.effectiveHotelDay);
    if (start == null) return 0;
    final end = parseDay(adjustment.endHotelDay);
    if (day.isBefore(start) || (end != null && day.isAfter(end))) return 0;
    final magnitude = wholeAmount(adjustment.amount);
    if (magnitude <= 0) return 0;
    final signed = (adjustment.adjustmentType ?? 0) == 0
        ? -magnitude
        : magnitude;
    final mode = (adjustment.adjustmentMode?.trim().isNotEmpty ?? false)
        ? adjustment.adjustmentMode!.trim()
        : 'per_night';
    if (mode != 'total') return signed;
    if (end == null) return day == start ? signed : 0;
    final span = math.max(1, end.difference(start).inDays + 1);
    final index = day.difference(start).inDays;
    final share = magnitude ~/ span + (index < magnitude % span ? 1 : 0);
    return signed < 0 ? -share : share;
  }

  static bool coversDay(BookingPriceAdjustment adjustment, DateTime day) {
    if (!adjustment.isActive) return false;
    final start = parseDay(adjustment.effectiveHotelDay);
    if (start == null) return false;
    final end = parseDay(adjustment.endHotelDay);
    return !day.isBefore(start) && (end == null || !day.isAfter(end));
  }

  /// علامة إقرار جمع فترات متداخلة صراحة في المعاينة. تسافر في
  /// سبب التعديل نفسه عبر المزامنة بلا تغيير مخطط؛ بلا إقرار لا
  /// يُجمع المتداخل الوارد من جهازين صامتاً في التسوية.
  static const String stackAckMarker = '[جمع-مقر]';

  static bool isStackAcknowledged(BookingPriceAdjustment adjustment) =>
      adjustment.reason?.contains(stackAckMarker) ?? false;

  static String withStackAcknowledgement(String? reason) {
    final base = reason?.trim() ?? '';
    if (base.contains(stackAckMarker)) return base;
    return base.isEmpty ? stackAckMarker : '$base $stackAckMarker';
  }

  static String _modeOf(BookingPriceAdjustment adj) =>
      (adj.adjustmentMode?.trim().isNotEmpty ?? false)
      ? adj.adjustmentMode!.trim()
      : 'per_night';

  static bool _isEarlierOverlap(
    BookingPriceAdjustment first,
    BookingPriceAdjustment second,
  ) {
    final firstStart = parseDay(first.effectiveHotelDay);
    final secondStart = parseDay(second.effectiveHotelDay);
    if (firstStart != secondStart) {
      if (firstStart == null) return false;
      if (secondStart == null) return true;
      return firstStart.isBefore(secondStart);
    }
    final firstApplied = first.appliedAt ?? 1 << 62;
    final secondApplied = second.appliedAt ?? 1 << 62;
    if (firstApplied != secondApplied) return firstApplied < secondApplied;
    return first.localUuid.compareTo(second.localUuid) < 0;
  }

  /// النصيب الفعلي في التسوية: فترة متداخلة من نفس النوع والنمط
  /// مع فترة أسبق لا تُجمع فوقها في أيام التداخل ما لم يُقرّ
  /// جمعها صراحة ([stackAckMarker]) — تعارض جهازين يبقى مرئياً
  /// في [overlaps] وبياناته لا تُحذف. خارج التداخل تسري كاملة.
  static int effectiveShareForDay(
    BookingPriceAdjustment adjustment,
    DateTime day,
    List<BookingPriceAdjustment> all,
  ) {
    // نفس مسار _Prepared حرفياً (بما فيه إقرار جمع الأسبق
    // سرياناً الأحدث إنشاءً) حتى لا تختلف الحصة المفردة عن
    // حصة التسوية الكاملة.
    final prepared = _prepare(all);
    for (final item in prepared) {
      if (item.adj.localUuid == adjustment.localUuid &&
          identical(item.adj, adjustment)) {
        return item.effectiveShare(day);
      }
    }
    return _prepare([adjustment, ...all]).first.effectiveShare(day);
  }

  /// تقسيم مبلغ `total` عند يوم فاصل: حصة ما قبل الفاصل وحصة ما
  /// بعده من توزيع الفترة الأصلية نفسها، مجموعهما المبلغ الأصلي
  /// تماماً (10,000/10 ليالٍ نقل منتصفه يبقى 10,000).
  static (int, int) splitTotalAt(
    BookingPriceAdjustment adjustment,
    DateTime splitDay,
  ) {
    final magnitude = wholeAmount(adjustment.amount);
    if (_modeOf(adjustment) != 'total' || magnitude <= 0) {
      return (magnitude, magnitude);
    }
    final start = parseDay(adjustment.effectiveHotelDay);
    if (start == null) return (magnitude, 0);
    final end = parseDay(adjustment.endHotelDay);
    if (end == null) {
      return start.isBefore(splitDay) ? (magnitude, 0) : (0, magnitude);
    }
    // حصة ما قبل الفاصل حسابياً: أيام كاملة × حصة الأساس + باقي
    // التوزيع لأول الليالي — بلا حلقة يومية على فترة طويلة.
    final span = math.max(1, end.difference(start).inDays + 1);
    final elapsedDays = splitDay.isAfter(end)
        ? span
        : math.max(0, splitDay.difference(start).inDays);
    final before =
        elapsedDays * (magnitude ~/ span) +
        (elapsedDays < magnitude % span ? elapsedDays : magnitude % span);
    return (before, math.max(0, magnitude - before));
  }

  /// نسخة مغلقة عند اليوم السابق لـ[splitDay] بحصة total المنقضية.
  static BookingPriceAdjustment _closedAt(
    BookingPriceAdjustment adjustment,
    DateTime splitDay,
  ) {
    final (elapsed, _) = splitTotalAt(adjustment, splitDay);
    return adjustment.copyWith(
      amount: _modeOf(adjustment) == 'total'
          ? elapsed.toDouble()
          : adjustment.amount,
      endHotelDay: Value(formatDay(splitDay.subtract(const Duration(days: 1)))),
    );
  }

  /// تداخلات فترات نشطة من نفس النوع والنمط: تكديس زيادتين مشروع
  /// أحياناً (سقف التفاوض يجمعهما) لكنه لا يمر صامتاً — تُعرض في
  /// المعاينة وتحتاج إقراراً صريحاً قبل الحفظ، وتعـارض نفس الصف
  /// عند المزامنة يبقى بآلية التعارض اليدوي القائمة.
  static List<AdjustmentOverlap> overlaps(
    List<BookingPriceAdjustment> adjustments,
  ) {
    final active = _prepare(
      adjustments,
    ).where((item) => item.usable).toList(growable: false);
    final result = <AdjustmentOverlap>[];
    for (var i = 0; i < active.length; i++) {
      for (var j = i + 1; j < active.length; j++) {
        final a = active[i];
        final b = active[j];
        if (a.adj.localUuid.isNotEmpty && a.adj.localUuid == b.adj.localUuid) {
          continue;
        }
        if (a.type != b.type || a.mode != b.mode) continue;
        final from = a.start!.isAfter(b.start!) ? a.start! : b.start!;
        final DateTime? to;
        if (a.end == null) {
          to = b.end;
        } else if (b.end == null) {
          to = a.end;
        } else {
          to = a.end!.isBefore(b.end!) ? a.end : b.end;
        }
        if (to == null || !to.isBefore(from)) {
          // first هو الأسبق سرياناً دائماً وsecond اللاحق
          // المكبوت في أيام التداخل — ترتيب قائمة الإدخال
          // (جلب بلا ORDER BY) لا يسمّي الأسبق، والواجهة تعرض
          // «إيقاف اللاحق» على second فلا يجوز أن يكون الأسبق.
          final aEarlier = _isEarlierOverlap(a.adj, b.adj);
          result.add(
            AdjustmentOverlap(
              firstUuid: aEarlier ? a.adj.localUuid : b.adj.localUuid,
              secondUuid: aEarlier ? b.adj.localUuid : a.adj.localUuid,
              fromDay: from,
              toDay: to,
            ),
          );
        }
      }
    }
    return result;
  }

  /// تسوية كاملة من ليالٍ صريحة الأساس: فترات، مستحق، مدفوع،
  /// متبقٍ/رصيد دائن، ليالٍ مغطاة، وانتهاكات ليلة مجانية.
  /// [futureBaseRate]/[futureStartDay] لحساب التغطية فقط.
  static GuestSettlement settle({
    required List<SettlementNightInput> nights,
    required List<BookingPriceAdjustment> adjustments,
    LegacyDiscount legacy = const LegacyDiscount(),
    int paid = 0,
    int futureBaseRate = 0,
    DateTime? futureStartDay,
  }) {
    final ordered = [...nights]..sort((a, b) => a.day.compareTo(b.day));
    final prepared = _prepare(adjustments);
    final rows = <_Row>[];
    for (final night in ordered) {
      var surcharge = 0;
      var discount = 0;
      for (final adj in prepared) {
        final share = adj.effectiveShare(night.day);
        if (share > 0) {
          surcharge += share;
        } else {
          discount += -share;
        }
      }
      if (legacy.isPerNight &&
          (legacy.startDay == null || !night.day.isBefore(legacy.startDay!))) {
        discount += legacy.amount;
      }
      rows.add(
        _Row(night, surcharge, discount, night.baseRate + surcharge - discount),
      );
    }
    final violations = [
      for (final row in rows)
        if (row.night.baseRate > 0 && row.net < 1) row.night.day,
    ];
    // فائض خصم ليلة يقاصّ مستحق ليالٍ أخرى في الأفق نفسه ولا
    // يُقصّ عند صفر صامتاً؛ ما زاد عن كامل المستحق يبقى
    // excessDiscount مرئياً محفوظاً (لا رصيد نقدي بلا مدفوع).
    final clippedDue = rows.fold<int>(
      0,
      (sum, row) => sum + math.max(0, row.net),
    );
    final nightExcess = rows.fold<int>(
      0,
      (sum, row) => sum + math.max(0, -row.net),
    );
    final signedDue = clippedDue - nightExcess;
    final grossDue = math.max(0, signedDue);
    var legacyTotalApplied = 0;
    if (legacy.isTotal && grossDue > 0) {
      final floor = minNetTotal([for (final row in rows) row.net]);
      legacyTotalApplied = math.min(
        legacy.amount,
        math.max(0, grossDue - floor),
      );
    }
    final totalDue = grossDue - legacyTotalApplied;
    final int excessDiscount =
        math.max(0, -signedDue) +
        (legacy.isTotal ? math.max(0, legacy.amount - legacyTotalApplied) : 0);
    final paidWhole = math.max(0, paid);
    final remaining = math.max(0, totalDue - paidWhole);
    final credit = math.max(0, paidWhole - totalDue);

    // فترات متصلة: نفس الغرفة والأساس والزيادة والتخفيض.
    final rawPeriods = <List<_Row>>[];
    for (final row in rows) {
      final last = rawPeriods.isEmpty ? null : rawPeriods.last.last;
      final continues =
          last != null &&
          last.night.roomNumber == row.night.roomNumber &&
          last.night.baseRate == row.night.baseRate &&
          last.surcharge == row.surcharge &&
          last.discount == row.discount &&
          last.night.roomKnown == row.night.roomKnown &&
          last.night.baseKnown == row.night.baseKnown &&
          row.night.day == last.night.day.add(const Duration(days: 1));
      if (continues) {
        rawPeriods.last.add(row);
      } else {
        rawPeriods.add([row]);
      }
    }
    final rawDues = [
      for (final period in rawPeriods)
        period.fold<int>(0, (sum, row) => sum + math.max(0, row.net)),
    ];
    final periodDues = distribute(totalDue, rawDues);
    var paidLeft = paidWhole;
    final periods = <SettlementPeriod>[];
    for (var index = 0; index < rawPeriods.length; index++) {
      final period = rawPeriods[index];
      final due = periodDues[index];
      final allocated = math.min(paidLeft, due);
      paidLeft -= allocated;
      final first = period.first;
      periods.add(
        SettlementPeriod(
          fromDay: first.night.day,
          toDay: period.last.night.day,
          roomNumber: first.night.roomNumber,
          nights: period.length,
          basePerNight: first.night.baseRate,
          surchargePerNight: first.surcharge,
          discountPerNight: first.discount,
          netPerNight: first.net,
          due: due,
          paidAllocated: allocated,
          roomKnown: first.night.roomKnown,
          baseKnown: first.night.baseKnown,
        ),
      );
    }

    int? covered = 0;
    DateTime? coverageEnd;
    if (credit > 0 && futureStartDay != null) {
      var left = credit;
      var day = futureStartDay;
      var count = 0;
      covered = null;
      while (count <= _maxCoverageNights) {
        var rate = futureBaseRate;
        for (final adj in prepared) {
          rate += adj.effectiveShare(day);
        }
        if (legacy.isPerNight &&
            (legacy.startDay == null || !day.isBefore(legacy.startDay!))) {
          rate -= legacy.amount;
        }
        if (rate < 1) {
          // ليلة قادمة صفرية/سالبة: التغطية بلا حدّ منتهٍ
          // معروف — يُعرض الرصيد وحده بلا عدد مضلّل.
          covered = null;
          coverageEnd = null;
          break;
        }
        if (left < rate) {
          covered = count;
          break;
        }
        left -= rate;
        count++;
        coverageEnd = day;
        day = day.add(const Duration(days: 1));
        if (left == 0) {
          covered = count;
          break;
        }
      }
      if (count > _maxCoverageNights) {
        covered = null;
        coverageEnd = null;
      }
    }

    return GuestSettlement(
      periods: periods,
      nightsCount: ordered.length,
      grossDue: grossDue,
      legacyTotalApplied: legacyTotalApplied,
      totalDue: totalDue,
      paid: paidWhole,
      remaining: remaining,
      credit: credit,
      coveredFutureNights: covered,
      coverageEndDay: coverageEnd,
      freeNightViolations: violations,
      overlaps: overlaps(adjustments),
      excessDiscount: excessDiscount,
      unknownBaseDays: [
        for (final night in ordered)
          if (!night.baseKnown) night.day,
      ],
      horizonDay: ordered.isEmpty ? null : ordered.last.day,
    );
  }

  /// معاينة نقية قبل/بعد بلا كتابة — لا حفظ قبل تأكيدها.
  static SettlementPreview preview({
    required List<SettlementNightInput> nights,
    required List<BookingPriceAdjustment> beforeAdjustments,
    required List<BookingPriceAdjustment> afterAdjustments,
    required DateTime todayHotelDay,
    LegacyDiscount legacy = const LegacyDiscount(),
    int paid = 0,
    int futureBaseRate = 0,
    DateTime? futureStartDay,
    List<SettlementNightInput>? projectedNights,
  }) {
    final projected = projectedNights ?? nights;
    final before = settle(
      nights: nights,
      adjustments: beforeAdjustments,
      legacy: legacy,
      paid: paid,
      futureBaseRate: futureBaseRate,
      futureStartDay: futureStartDay,
    );
    final after = settle(
      nights: nights,
      adjustments: afterAdjustments,
      legacy: legacy,
      paid: paid,
      futureBaseRate: futureBaseRate,
      futureStartDay: futureStartDay,
    );
    final projectedBefore = settle(
      nights: projected,
      adjustments: beforeAdjustments,
      legacy: legacy,
      paid: paid,
      futureBaseRate: futureBaseRate,
      futureStartDay: projected.isEmpty
          ? futureStartDay
          : projected.last.day.add(const Duration(days: 1)),
    );
    final projectedAfter = settle(
      nights: projected,
      adjustments: afterAdjustments,
      legacy: legacy,
      paid: paid,
      futureBaseRate: futureBaseRate,
      futureStartDay: projected.isEmpty
          ? futureStartDay
          : projected.last.day.add(const Duration(days: 1)),
    );
    var affected = 0;
    var retroactive = false;
    final preparedBefore = _prepare(beforeAdjustments);
    final preparedAfter = _prepare(afterAdjustments);
    for (final night in projected) {
      final beforeShare = preparedBefore.fold<int>(
        0,
        (sum, adj) => sum + adj.effectiveShare(night.day),
      );
      final afterShare = preparedAfter.fold<int>(
        0,
        (sum, adj) => sum + adj.effectiveShare(night.day),
      );
      if (beforeShare != afterShare) {
        affected++;
        if (night.day.isBefore(todayHotelDay)) retroactive = true;
      }
    }
    return SettlementPreview(
      before: before,
      after: after,
      projectedBefore: projectedBefore,
      projectedAfter: projectedAfter,
      dueDifference: after.totalDue - before.totalDue,
      affectedNights: affected,
      isRetroactive: retroactive,
    );
  }

  /// تغيير سعر اعتباراً من [changeDay]: إغلاق القديمة في اليوم
  /// السابق وفتح جديدة بهوية [newUuid]. يعيد null متى كان التغيير
  /// عند/قبل بداية الفترة (تصحيح رجعي لا تغيير مستقبلي) أو الفترة
  /// منتهية قبل [changeDay] أصلاً.
  static (BookingPriceAdjustment, BookingPriceAdjustment)? closeAndOpen({
    required BookingPriceAdjustment adjustment,
    required DateTime changeDay,
    required int newAmount,
    required int newType,
    required String newMode,
    required String? newReason,
    required String newUuid,
    required String? roomNumber,
    required String? appliedBy,
  }) {
    final start = parseDay(adjustment.effectiveHotelDay);
    if (start == null) return null;
    final end = parseDay(adjustment.endHotelDay);
    if (!changeDay.isAfter(start)) return null;
    if (end != null && changeDay.isAfter(end)) return null;
    if (newAmount <= 0) {
      throw ArgumentError('مبلغ تعديل السعر يجب أن يكون أكبر من صفر');
    }
    // total مغلقة بحصة المنقضي فقط: لا إعادة تسعير للماضي
    // بتركيز كامل المبلغ فيه، والجديدة بمبلغ مسودتها الصريح.
    final closed = _closedAt(adjustment, changeDay);
    final opened = adjustment.copyWith(
      id: 0,
      amount: newAmount.toDouble(),
      effectiveHotelDay: formatDay(changeDay),
      endHotelDay: Value(adjustment.endHotelDay),
      isActive: true,
      reason: Value(newReason),
      adjustmentType: Value(newType),
      adjustmentMode: Value(newMode),
      roomNumber: Value(roomNumber ?? adjustment.roomNumber),
      appliedBy: Value(appliedBy),
      localUuid: newUuid,
    );
    return (closed, opened);
  }

  /// إيقاف اعتباراً من [stopDay] (الافتراضي اليوم الفندقي الحالي):
  /// إغلاق عند اليوم السابق فلا يتغير الماضي. يعيد null متى كان
  /// الإيقاف عند/قبل البداية — ذاك إلغاء رجعي كامل بمسار المدير.
  /// فترة منتهية قبل الإيقاف تبقى كما هي.
  static BookingPriceAdjustment? stopFrom(
    BookingPriceAdjustment adjustment,
    DateTime stopDay,
  ) {
    final start = parseDay(adjustment.effectiveHotelDay);
    if (start == null) return null;
    if (!stopDay.isAfter(start)) return null;
    final end = parseDay(adjustment.endHotelDay);
    final newEnd = stopDay.subtract(const Duration(days: 1));
    if (end != null && !end.isAfter(newEnd)) return adjustment;
    // إيقاف total مبكراً يبقي حصة المنقضي فقط؛ الباقي موقوف
    // صراحة لا مركّز في الماضي.
    return _closedAt(adjustment, stopDay);
  }

  /// خطة نقل بالمقاطع: المنتهي قبل النقل تاريخ لا يُمسّ، والجاري
  /// يُغلق عند اليوم السابق ويُفتح من يوم النقل عند الاستمرار،
  /// والقادم يُنسب للغرفة الجديدة أو يُعطَّل عند الإيقاف. لا
  /// إعادة كتابة `room_number` في سجل تاريخي أبداً.
  static List<TransferAction> transferPlan({
    required List<BookingPriceAdjustment> adjustments,
    required DateTime transferDay,
    required TransferDecision decision,
    required String newRoomNumber,
    required String? appliedBy,
    required String Function() newUuid,
  }) {
    final actions = <TransferAction>[];
    for (final adj in adjustments) {
      if (!adj.isActive || adj.reason == 'legacy_discount') continue;
      final start = parseDay(adj.effectiveHotelDay);
      if (start == null) continue;
      final end = parseDay(adj.endHotelDay);
      if (end != null && end.isBefore(transferDay)) continue;
      if (start.isBefore(transferDay)) {
        // total: المغلقة بحصة ما قبل النقل والمفتوحة بالباقي
        // فقط — مجموعهما الأصلي، لا مضاعفة.
        final (_, remainingTotal) = splitTotalAt(adj, transferDay);
        actions.add(TransferClose(_closedAt(adj, transferDay)));
        if (decision == TransferDecision.continueAdjustments &&
            (_modeOf(adj) != 'total' || remainingTotal > 0)) {
          actions.add(
            TransferOpen(
              adj.copyWith(
                id: 0,
                amount: _modeOf(adj) == 'total'
                    ? remainingTotal.toDouble()
                    : adj.amount,
                effectiveHotelDay: formatDay(transferDay),
                endHotelDay: Value(adj.endHotelDay),
                roomNumber: Value(newRoomNumber),
                appliedBy: Value(appliedBy ?? adj.appliedBy),
                localUuid: newUuid(),
              ),
            ),
          );
        }
      } else if (decision == TransferDecision.continueAdjustments) {
        actions.add(
          TransferRetagRoom(adj.copyWith(roomNumber: Value(newRoomNumber))),
        );
      } else {
        actions.add(TransferDeactivate(adj));
      }
    }
    return actions;
  }

  /// هل توجد تعديلات يمسّها نقل في [transferDay] فيلزم سؤال صريح؟
  static bool transferNeedsDecision(
    List<BookingPriceAdjustment> adjustments,
    DateTime transferDay,
  ) => adjustments.any((adj) {
    if (!adj.isActive || adj.reason == 'legacy_discount') return false;
    final end = parseDay(adj.endHotelDay);
    return parseDay(adj.effectiveHotelDay) != null &&
        (end == null || !end.isBefore(transferDay));
  });

  /// توزيع مبلغ صحيح على أوزان بحصص صحيحة مجموعها المبلغ تماماً.
  static List<int> distribute(int total, List<int> weights) {
    if (weights.isEmpty) return const [];
    final clean = [for (final w in weights) math.max(0, w)];
    final sum = clean.fold<int>(0, (s, w) => s + w);
    if (total <= 0) return List<int>.filled(weights.length, 0);
    if (sum <= 0) {
      final base = total ~/ weights.length;
      var remainder = total % weights.length;
      return [for (final _ in weights) base + (remainder-- > 0 ? 1 : 0)];
    }
    final shares = [for (final w in clean) total * w ~/ sum];
    var remainder = total - shares.fold<int>(0, (s, v) => s + v);
    final order = List<int>.generate(clean.length, (i) => i)
      ..sort((a, b) {
        final byRemainder = ((total * clean[b]) % sum).compareTo(
          (total * clean[a]) % sum,
        );
        return byRemainder != 0 ? byRemainder : a.compareTo(b);
      });
    var cursor = 0;
    while (remainder > 0) {
      shares[order[cursor % order.length]]++;
      remainder--;
      cursor++;
    }
    return shares;
  }
}
