import 'dart:async';
import 'package:flutter/foundation.dart';
import 'hotel_day_ticker.dart';
import 'hotel_time_engine.dart';
import 'hotel_timezone.dart';

/// مساعد أيام الفندق (Hotel Day Logic)
///
/// نظام احتساب الأيام الفندقية يعتمد على ساعة بداية اليوم (14:01).
/// اليوم الفندقي يمتد من 14:01 حتى 14:00 من اليوم التالي.
/// أي تجاوز لساعة 14:01 = يبدأ يوم فندقي جديد.
///
/// ✅ توحيد: كل منطق اليوم الفندقي هنا مفوّض إلى [HotelTimeEngine] —
/// المحرك الموحد الوحيد لتحديد اليوم الفندقي — حتى تعتمد كل الأجهزة
/// توقيت الفندق (Asia/Aden) وحدّ القطع اليومي 14:01 بدل ساعة الجهاز.
/// هذا الصف واجهة توافق قديمة فقط ولا يحتفظ بأي حساب مستقل.
///
/// يحتوي أيضاً على قائمة الحقول المحسوبة التي يجب:
/// - عدم مزامنتها إلى Appwrite (مصدر حقيقة محلي فقط)
/// - إعادة حسابها محلياً بعد كل عملية سحب من السيرفر
class HotelDateHelper {
  /// ساعة بداية اليوم الفندقي (مفوضة إلى المحرك الموحد)
  static const int hotelStartHour = HotelTimeEngine.boundaryHour;

  /// دقيقة بداية اليوم الفندقي (مفوضة إلى المحرك الموحد)
  static const int hotelStartMinute = HotelTimeEngine.boundaryMinute;

  // ─── تحويل التاريخ إلى يوم فندقي ──────────────────────────────

  /// تحويل أي DateTime إلى "مفتاح اليوم الفندقي" (Hotel Day Key).
  ///
  /// القاعدة:
  /// - إذا الوقت **عند أو بعد** 14:01:00 → اليوم = نفس اليوم
  /// - إذا الوقت **قبل** 14:01:00 → اليوم = اليوم السابق
  ///
  /// ملاحظة مهمة: نستخدم `>=` (أكبر أو يساوي)
  /// لأن الساعة 14:01:00 بالضبط هي **بداية** اليوم الفندقي الجديد.
  /// الساعة 14:00:59 هي **نهاية** اليوم الفندقي السابق.
  ///
  /// مثال 1: 01/01 14:01 → 02/01 14:00 = 1 يوم ✅
  /// مثال 2: 01/01 14:01 → 02/01 14:01 = 2 يوم ✅
  static DateTime getHotelDay(DateTime dateTime) =>
      HotelTimeEngine.getHotelDay(dateTime);

  /// إرجاع مفتاح اليوم الفندقي كنص (YYYY-MM-DD).
  /// الافتراضي بلا معامل هو الآن بتوقيت الفندق (لا ساعة الجهاز).
  static String getHotelDayKey({DateTime? dateTime}) =>
      HotelTimeEngine.getHotelDayKey(dateTime: dateTime);

  /// تحويل ISO string إلى مفتاح يوم فندقي (تحليل واعٍ بالمنطقة الزمنية
  /// عبر المحرك الموحد: بلا منطقة = توقيت عدن، بـ Z/offset = لحظة مطلقة).
  static String getHotelDayKeyFromIso(String? isoString) =>
      HotelTimeEngine.getHotelDayKeyFromIso(isoString);

  // ─── حساب عدد الليالي ──────────────────────────────────────────

  /// حساب عدد الليالي الفندقية بين تاريخ الدخول والخروج.
  ///
  /// يستخدم خوارزمية المحرك الموحد (نفس نواة nightsWithCutoff المُثبتة):
  /// - الفرق بالأيام بين تاريخ الدخول والخروج
  /// - نفس اليوم = ليلة واحدة كحد أدنى
  /// - إذا وقت الخروج بعد 14:00:00 (حتى ثانية واحدة) = ليلة إضافية
  /// - عند 14:00:00 بالضبط = لا تُحتسب ليلة إضافية
  static int calculateNights({required DateTime checkIn, DateTime? checkOut}) {
    return HotelTimeEngine.calculateNights(
      checkIn: checkIn,
      checkOut: checkOut,
    );
  }

  /// حساب عدد الليالي مع مراعاة تاريخ بداية الخصم.
  static int calculateNightsWithDiscount({
    required DateTime checkIn,
    required DateTime checkOut,
    DateTime? discountStartDate,
  }) {
    if (discountStartDate == null) {
      return calculateNights(checkIn: checkIn, checkOut: checkOut);
    }

    final hotelDiscountStart = HotelTimezone.toHotelDateTime(
      discountStartDate,
    );
    final discountDayStart = HotelTimezone.atHotelTime(
      hotelDiscountStart.year,
      hotelDiscountStart.month,
      hotelDiscountStart.day,
      hotelStartHour,
      hotelStartMinute,
    );
    final hotelCheckIn = HotelTimezone.toHotelDateTime(checkIn);
    final effectiveStart = discountDayStart.isAfter(hotelCheckIn)
        ? discountDayStart
        : hotelCheckIn;
    if (!HotelTimezone.toHotelDateTime(checkOut).isAfter(effectiveStart)) {
      return 0;
    }
    return calculateNights(checkIn: effectiveStart, checkOut: checkOut);
  }

  // ─── فحوصات الوقت ──────────────────────────────────────────────

  /// هل الوقت الحالي بعد ساعة بداية اليوم الفندقي؟
  /// true إذا الوقت >= 14:01:00 **بتوقيت الفندق** (لا ساعة الجهاز).
  static bool isNowAfterCutoff() => HotelTimeEngine.isNowAfterCutoff();

  /// هل الوقت المحدد بعد ساعة بداية اليوم الفندقي؟
  static bool isAfterCutoff(DateTime dateTime) =>
      HotelTimeEngine.isAfterCutoff(dateTime);

  // ─── تحديث تلقائي ──────────────────────────────────────────────

  /// الفترة المتبقية حتى بداية اليوم الفندقي التالي (14:01 بتوقيت الفندق).
  static Duration timeUntilNextHotelDay() =>
      HotelTimeEngine.timeUntilNextHotelDay();

  /// مفتاح اليوم الفندقي الحالي من المصدر التفاعلي الوحيد.
  static String get currentHotelDayKey => HotelDayTicker.instance.currentDayKey;

  /// تيار اليوم الحالي: نبضة فورية لكل مستمع + عند العبور.
  static Stream<String> get hotelDayChanges =>
      HotelDayTicker.instance.dayChanges;

  /// فحص فوري عند الإقلاع/العودة من الخلفية.
  static String checkHotelDayNow() => HotelDayTicker.instance.checkNow();

  /// إنشاء Timer يُطلق [onTick] عند كل عبور 14:01 بتوقيت عدن.
  ///
  /// إحياء للمساعد الميت: كان يجدول Timer بساعة الجهاز ويعيد
  /// إنشاء نفسه داخل التكرار فلا يستطيع المستدعي إلغاء
  /// التكرارات اللاحقة (تسرب). الآن اشتراك في مصدر اليوم
  /// الوحيد ملفوف في [Timer] قابل للإلغاء فعلاً، ونبضة الاشتراك
  /// الفورية لا تُطلق [onTick] (ليست عبوراً).
  static Timer createAutoRefreshTimer(VoidCallback onTick) {
    return _HotelDayTimer(onTick);
  }

  /// Timer دوري كل 30 ثانية يعيد فحص اليوم أولاً (يكشف قفزة
  /// ساعة/عبوراً فات أثناء النوم) ثم يُطلق [onTick].
  static Timer createPeriodicRefreshTimer(VoidCallback onTick) {
    return Timer.periodic(const Duration(seconds: 30), (_) {
      HotelDayTicker.instance.checkNow();
      onTick();
    });
  }

  // ─── الحقول المحسوبة (لا تُزامن إلى Appwrite) ───────────────

  /// الحقول المحسوبة في جدول الحجوزات (bookings) — لا تُزامن إلى Appwrite.
  ///
  /// هذه الحقول تعتمد على الوقت الحالي وتختلف من جهاز لآخر،
  /// لذا لا تُدفع إلى Appwrite ويُعاد حسابها محلياً بعد كل سحب.
  ///
  /// ⚠️ تم إزالة الحقول التالية من هذه القائمة لأنها موجودة في Appwrite
  /// Cloud مع بيانات ويجب مزامنتها بين الأجهزة (موجودة في _bookingToRemote):
  /// - calculatedNights, totalNightsCached, totalDueCached, totalPaidCached,
  ///   remainingBalanceCached, isFullyPaid, hotelDayCheckin, hotelDayCheckout
  static const bookingComputedFields = <String>{
    // ── حقول ديناميكية تعتمد على الوقت الحالي — لا تُزامن ──
    'stayDurationIso', // حساب مدة البقاء — يختلف حسب وقت الاستعلام
    'lastNightEpoch', // حساب آخر ليلة — يختلف حسب وقت الاستعلام
    'isOverdue', // يعتمد على الوقت الحالي
    'needsCheckoutReview', // يعتمد على الوقت الحالي
  };

  /// فحص هل حقل معين في الحجوزات هو حقل محسوب (لا يُزامن).
  static bool isBookingComputedField(String fieldName) {
    return bookingComputedFields.contains(fieldName);
  }

  /// تصفية بيانات الحجز من الحقول المحسوبة قبل الرفع إلى Appwrite.
  ///
  /// يُستدعى من `_sanitizePayload` في Delta Sync.
  static Map<String, dynamic> stripComputedFieldsForEntity(
    String entity,
    Map<String, dynamic> payload,
  ) {
    if (entity != 'bookings') {
      return payload;
    }

    final result = Map<String, dynamic>.from(payload);
    bookingComputedFields.forEach(result.remove);
    return result;
  }
}

/// [Timer] فوق اشتراك تيار اليوم الفندقي: cancel يلغي الاشتراك
/// فعلاً، وtick يعدّ العبورات.
class _HotelDayTimer implements Timer {
  _HotelDayTimer(VoidCallback onTick) {
    var firstPulse = true;
    _sub = HotelDayTicker.instance.dayChanges.listen((_) {
      if (firstPulse) {
        firstPulse = false;
        return;
      }
      _tick++;
      onTick();
    });
  }

  late final StreamSubscription<String> _sub;
  int _tick = 0;
  bool _active = true;

  @override
  void cancel() {
    _active = false;
    unawaited(_sub.cancel());
  }

  @override
  bool get isActive => _active;

  @override
  int get tick => _tick;
}
