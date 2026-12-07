import 'hotel_timezone.dart';

class Time {
  static const int earlyCheckinGraceHour = 8;

  /// حد اليوم الفندقي الموحد: يبدأ اليوم الجديد عند 14:01 بالضبط.
  static const int hotelDayBoundaryHour = 14;
  static const int hotelDayBoundaryMinute = 1;

  /// نهاية الإقامة المحاسبية: لا يوقف التراكم إلا actualCheckout مسجل
  /// وغير مستقبلي؛ plannedCheckout وحالة الحجز لا يحددان نهاية الإقامة.
  static DateTime effectiveStayEnd({
    required DateTime? actualCheckout,
    DateTime? now,
  }) {
    final moment = now ?? DateTime.now();
    if (actualCheckout != null && !actualCheckout.isAfter(moment)) {
      return actualCheckout;
    }
    return moment;
  }

  static int nowEpoch() => DateTime.now().millisecondsSinceEpoch ~/ 1000;
  static String nowIso() => DateTime.now().toIso8601String();
  static String nowPaymentIso() => HotelTimezone.nowPaymentTimestamp();

  static String paymentIsoFromInstant(DateTime instant) =>
      HotelTimezone.paymentTimestampFromInstant(instant);
  static String nowDateString() {
    final now = DateTime.now();
    return '${now.year.toString().padLeft(4, '0')}-${now.month.toString().padLeft(2, '0')}-${now.day.toString().padLeft(2, '0')}';
  }

  static String dateToString(DateTime dateTime) {
    return '${dateTime.year.toString().padLeft(4, '0')}-${dateTime.month.toString().padLeft(2, '0')}-${dateTime.day.toString().padLeft(2, '0')}';
  }

  static String hotelDayKey({
    DateTime? now,
    int cutoffHour = hotelDayBoundaryHour,
    int cutoffMinute = hotelDayBoundaryMinute,
  }) {
    final base = now == null
        ? HotelTimezone.now()
        : HotelTimezone.toHotelDateTime(now);
    final shifted = base.subtract(
      Duration(hours: cutoffHour, minutes: cutoffMinute),
    );
    return dateToString(shifted);
  }

  static String hotelDayKeyFromIso(
    String? isoString, {
    int cutoffHour = hotelDayBoundaryHour,
    int cutoffMinute = hotelDayBoundaryMinute,
  }) {
    if (isoString == null || isoString.trim().isEmpty) {
      return hotelDayKey(cutoffHour: cutoffHour, cutoffMinute: cutoffMinute);
    }
    final raw = isoString.trim();
    final normalized = raw.contains('T') ? raw : raw.replaceFirst(' ', 'T');
    try {
      return hotelDayKey(
        // ISO بلا منطقة زمنية يُفسَّر كتوقيت جدار الفندق (Asia/Aden) —
        // لا كتوقيت جهاز القراءة، لذا تتطابق النتيجة عبر الأجهزة.
        now: HotelTimezone.parseHotelDateTime(normalized),
        cutoffHour: cutoffHour,
        cutoffMinute: cutoffMinute,
      );
    } catch (_) {
      return hotelDayKey(cutoffHour: cutoffHour, cutoffMinute: cutoffMinute);
    }
  }

  static DateTime hotelDayStart(
    DateTime value, {
    int cutoffHour = hotelDayBoundaryHour,
    int cutoffMinute = hotelDayBoundaryMinute,
  }) {
    final start = DateTime(
      value.year,
      value.month,
      value.day,
      cutoffHour,
      cutoffMinute,
    );
    if (value.isBefore(start)) {
      final previous = start.subtract(const Duration(days: 1));
      return DateTime(
        previous.year,
        previous.month,
        previous.day,
        cutoffHour,
        cutoffMinute,
      );
    }
    return start;
  }

  static DateTime hotelDayStartForNewBooking(
    DateTime checkin, {
    int cutoffHour = hotelDayBoundaryHour,
    int cutoffMinute = hotelDayBoundaryMinute,
  }) {
    // الحجز قبل 14:01 ينتمي إلى اليوم الفندقي السابق؛ يعيد hotelDayStart
    // بداية ذلك اليوم بدلاً من إعادة وقت قطع مستقبلي في اليوم التقويمي نفسه.
    return hotelDayStart(
      checkin,
      cutoffHour: cutoffHour,
      cutoffMinute: cutoffMinute,
    );
  }

  static String hotelDayStartIso(
    String hotelDay, {
    int cutoffHour = hotelDayBoundaryHour,
    int cutoffMinute = hotelDayBoundaryMinute,
  }) {
    final h = cutoffHour.toString().padLeft(2, '0');
    final m = cutoffMinute.toString().padLeft(2, '0');
    return '${hotelDay}T$h:$m:00';
  }

  /// نهاية يوم الفندق = بداية يوم الفندق التالي (حدّ حصري exclusive).
  /// ملاحظة: الحساب السابق `(cutoffMinute - 1)` كان يُنتج توقيتاً فاسداً مثل
  /// `14:-1:59` عندما cutoffMinute = 0، لأن `padLeft` لا يعالج القيم السالبة.
  static String hotelDayEndIso(
    String hotelDay, {
    int cutoffHour = hotelDayBoundaryHour,
    int cutoffMinute = hotelDayBoundaryMinute,
  }) {
    final next = _nextDateString(hotelDay);
    return hotelDayStartIso(
      next,
      cutoffHour: cutoffHour,
      cutoffMinute: cutoffMinute,
    );
  }

  /// Returns the ISO string for the next day (used for date range queries)
  static String nextDayIso(String dateIso) {
    final d = DateTime.parse(dateIso.substring(0, 10));
    return d.add(const Duration(days: 1)).toIso8601String();
  }

  /// ✅ OCR Review (2026-08-06): يحسب تاريخ اليوم التالي.
  ///
  /// [date] يجب أن يكون بصيغة `yyyy-MM-dd` أو ISO كامل.
  ///
  /// Returns: تاريخ اليوم التالي بصيغة `yyyy-MM-dd`.
  ///
  /// Throws: `FormatException` لو كان [date] غير صالح.
  /// سابقاً، كان يُرجع `nowDateString()` عند الفشل، مما يُخفي أخطاء الـ parse.
  /// الآن يرمي استثناء ليكتشفها المطور.
  ///
  /// ملاحظة حول leap year / month transitions:
  /// `DateTime.add(Duration(days: 1))` في Dart يستخدم calendar arithmetic
  /// صحيحاً — يتعامل مع السنة الكبيسة وانتقالات الشهور بشكل سليم.
  static String _nextDateString(String date) {
    final dt = DateTime.parse('${date}T00:00:00');
    final next = dt.add(const Duration(days: 1));
    return dateToString(next);
  }

  static String safeIsoToDateString(String? isoString) {
    if (isoString == null || isoString.isEmpty) {
      return nowDateString();
    }
    try {
      if (isoString.length >= 10 && isoString.contains('-')) {
        if (isoString.length >= 10) {
          return isoString.substring(0, 10);
        }
      }
      final dateTime = DateTime.parse(isoString);
      return dateToString(dateTime);
    } catch (e) {
      return nowDateString();
    }
  }

  /// حساب عدد الأيام مع قاعدة الساعة 14:01
  /// قاعدة احتساب اليوم: يُحتسب اليوم الواحد بدءاً من وقت تسجيل الدخول الفعلي
  /// وحتى الساعة 14:01 من اليوم التالي.
  /// أي مغادرة عند أو بعد الساعة 14:01، حتى لو بدقيقة واحدة، تؤدي إلى احتساب يوم إضافي كامل.
  static int nightsWithCutoff(
    DateTime checkin, {
    DateTime? checkout,
    int cutoffHour = hotelDayBoundaryHour,
    int cutoffMinute = hotelDayBoundaryMinute,
  }) {
    final hotelCheckin = HotelTimezone.toHotelDateTime(checkin);
    final end = checkout == null
        ? HotelTimezone.now()
        : HotelTimezone.toHotelDateTime(checkout);

    // تحديد بداية "يوم الفندق" لعملية تسجيل الدخول
    DateTime startOfCheckinHotelDay = HotelTimezone.atHotelTime(
      hotelCheckin.year,
      hotelCheckin.month,
      hotelCheckin.day,
      cutoffHour,
      cutoffMinute,
    );
    if (hotelCheckin.isBefore(startOfCheckinHotelDay)) {
      startOfCheckinHotelDay = startOfCheckinHotelDay.subtract(
        const Duration(days: 1),
      );
    }

    // حساب الفرق الزمني بين الوقت الحالي (أو وقت المغادرة) وبداية يوم الفندق للحجز
    final duration = end.difference(startOfCheckinHotelDay);
    final totalSeconds = duration.inSeconds;

    if (totalSeconds <= 0) {
      return 1;
    }

    const int secondsInDay = 24 * 3600;

    // عدد الليالي هو ناتج قسمة الثواني الكلية على ثواني اليوم الواحد + 1.
    // لا نخصم عند مضاعف 24 ساعة: الوصول إلى حد 14:01 بالضبط يبدأ
    // يوماً فندقياً جديداً ويجب أن يضيف ليلة كاملة.
    final nights = (totalSeconds ~/ secondsInDay) + 1;
    return nights > 0 ? nights : 1;
  }
}
