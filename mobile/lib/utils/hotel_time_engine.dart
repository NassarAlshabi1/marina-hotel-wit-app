import 'hotel_timezone.dart';
import 'time.dart';

/// محرك الوقت الفندقي — المصدر الوحيد للحسابات
///
/// **مبدأ التصميم:**
/// - لا يخزن أي قيمة — يحسب فقط
/// - كل حسابات الليالي والمبالغ تمر من هنا
/// - يُستخدم مباشرة من UI عبر BookingComputedStreamService
/// - لا يعتمد على أي حقل محسوب في قاعدة البيانات
///
/// **توقيت الفندق وحدّ القطع اليومي في جميع الأجهزة:**
/// - كل أسئلة «الآن» تُجاب بتوقيت الفندق (Asia/Aden) عبر [HotelTimezone.now]
///   وليس بساعة الجهاز المحلية — فالأجهزة قد تكون بمناطق زمنية مختلفة.
/// - عمليات المزامنة والمقارنة تلتقط لحظة حساب موحدة واحدة عبر
///   [calculationMoment] وتُمررها صراحة إلى محرك الحساب عبر معامل `now`
///   بدل التقاط لحظات متفرقة داخل كل استدعاء.
///
/// **قاعدة 14:01:**
/// - اليوم الفندقي يمتد من 14:01 حتى 14:00 من اليوم التالي
/// - check-in قبل 14:01 = يوم فندقي سابق
/// - check-in في 14:01 أو بعد = يوم فندقي جديد
/// - checkout بعد 14:01 = ليلة إضافية
class HotelTimeEngine {
  HotelTimeEngine._();

  // ═══════════════════════════════════════════════════════════════
  // ثوابت
  // ═══════════════════════════════════════════════════════════════

  /// ساعة بداية اليوم الفندقي (14).
  static const int boundaryHour = Time.hotelDayBoundaryHour;

  /// دقيقة بداية اليوم الفندقي (01).
  /// اليوم الفندقي يبدأ الساعة 14:01 وليس 14:00.
  static const int boundaryMinute = Time.hotelDayBoundaryMinute;

  // ═══════════════════════════════════════════════════════════
  // لحظة الحساب الموحدة (توقيت الفندق)
  // ═══════════════════════════════════════════════════════════

  /// لحظة الحساب الموحدة بتوقيت الفندق (Asia/Aden) — مهما كانت منطقة
  /// الجهاز الزمنية.
  ///
  /// **عقد الاستخدام في المزامنة والمقارنة:**
  /// تُلتقط مرة واحدة لكل دورة مزامنة أو مقارنة:
  /// ```dart
  /// final calcMoment = HotelTimeEngine.calculationMoment();
  /// await derivedFields.refreshForBookingId(id, now: calcMoment);
  /// await BookingDerivedFieldsService.isFrozenCompletedStay(b, now: calcMoment);
  /// ```
  /// وتُمرر صراحة عبر معامل `now` إلى محرك الحساب، حتى لا تحصل كل خطوة
  /// على لحظة مختلفة (خاصة عند عبور حدّ 14:01 أثناء دورة طويلة).
  ///
  /// إذا مُررت [asOf] (لحظة ملتقطة مسبقاً) تُعاد كما هي — لا تُشتق لحظة ثانية.
  static DateTime calculationMoment([DateTime? asOf]) =>
      asOf ?? HotelTimezone.now();

  /// دالة لتحديد بداية ونهاية اليوم الفندقي لتاريخ معين.
  /// اليوم الفندقي يبدأ الساعة 14:01 وينتهي في اليوم التالي الساعة 14:00:59.
  ///
  /// ⚠️ المدخل يُطبَّع على توقيت الفندق (Asia/Aden) قبل قراءة الساعة —
  /// فالأجهزة قد تكون بمناطق زمنية مختلفة، ومقارنة الساعة بحدّ 14:01
  /// على ساعة الجهاز كانت تزيح النطاق بمقدار فرق المنطقة الزمنية.
  /// TZDateTime (مثل HotelTimezone.now()) يمر كما هو، والقيم بلا منطقة
  /// زمنية تُعامل كتوقيت فندق وفق اصطلاح [HotelTimezone.toHotelDateTime].
  static Map<String, DateTime> getHotelDayRange(DateTime date) {
    final hotelDate = HotelTimezone.toHotelDateTime(date);

    DateTime hotelDayStart;
    DateTime hotelDayEnd;

    // إذا كان الوقت الحالي قبل الساعة 14:01
    if (hotelDate.hour < boundaryHour ||
        (hotelDate.hour == boundaryHour && hotelDate.minute < boundaryMinute)) {
      // اليوم الفندقي بدأ أمس الساعة 14:01
      hotelDayStart = HotelTimezone.atHotelTime(
        hotelDate.year,
        hotelDate.month,
        hotelDate.day - 1,
        boundaryHour,
        boundaryMinute,
      );
      // وينتهي اليوم الساعة 14:00:59
      hotelDayEnd = HotelTimezone.atHotelTime(
        hotelDate.year,
        hotelDate.month,
        hotelDate.day,
        boundaryHour,
        0,
        59,
        999,
      );
    } else {
      // إذا كان الوقت الحالي بعد أو يساوي الساعة 14:01
      // اليوم الفندقي بدأ اليوم الساعة 14:01
      hotelDayStart = HotelTimezone.atHotelTime(
        hotelDate.year,
        hotelDate.month,
        hotelDate.day,
        boundaryHour,
        boundaryMinute,
      );
      // وينتهي غداً الساعة 14:00:59
      hotelDayEnd = HotelTimezone.atHotelTime(
        hotelDate.year,
        hotelDate.month,
        hotelDate.day + 1,
        boundaryHour,
        0,
        59,
        999,
      );
    }

    return {'start': hotelDayStart, 'end': hotelDayEnd};
  }

  // ═══════════════════════════════════════════════════════════════
  // تحويل التاريخ إلى يوم فندقي
  // ═══════════════════════════════════════════════════════════════

  /// تحويل أي DateTime إلى "يوم فندقي" (Date فقط، بدون وقت).
  ///
  /// القاعدة:
  /// - الوقت >= 14:01:00 → نفس اليوم (يوم فندقي جديد)
  /// - الوقت < 14:01:00 → اليوم السابق
  ///
  /// 14:00:59 بالضبط = نهاية اليوم الفندقي الحالي (يعود لليوم السابق).
  /// 14:01:00 = بداية اليوم الفندقي الجديد.
  ///
  /// مثال:
  /// - 2025-01-15 13:59 → 2025-01-14 (يوم فندقي سابق)
  /// - 2025-01-15 14:00 → 2025-01-14 (نهاية اليوم الفندقي 14)
  /// - 2025-01-15 14:01 → 2025-01-15 (بداية يوم فندقي جديد)
  static DateTime getHotelDay(DateTime dt) {
    final hotelTime = HotelTimezone.toHotelDateTime(dt);
    final isAfterBoundary =
        hotelTime.hour > boundaryHour ||
        (hotelTime.hour == boundaryHour && hotelTime.minute >= boundaryMinute);
    if (isAfterBoundary) {
      return DateTime(hotelTime.year, hotelTime.month, hotelTime.day);
    } else {
      final prev = hotelTime.subtract(const Duration(days: 1));
      return DateTime(prev.year, prev.month, prev.day);
    }
  }

  /// مفتاح اليوم الفندقي كنص YYYY-MM-DD.
  static String getHotelDayKey({DateTime? dateTime}) {
    final dt = dateTime ?? HotelTimezone.now();
    return Time.dateToString(getHotelDay(dt));
  }

  /// تحويل ISO string إلى مفتاح يوم فندقي.
  static String getHotelDayKeyFromIso(String? isoString) {
    if (isoString == null || isoString.trim().isEmpty) {
      return getHotelDayKey();
    }
    try {
      final normalized = isoString.trim().contains('T')
          ? isoString.trim()
          : isoString.trim().replaceFirst(' ', 'T');
      final dt = HotelTimezone.parseHotelDateTime(normalized);
      return getHotelDayKey(dateTime: dt);
    } catch (_) {
      return getHotelDayKey();
    }
  }

  /// هل ينتمي سجل مالي (دفعة/مصروف/سحب راتب/دين) إلى اليوم الفندقي
  /// المحدد؟ المفتاح المخزّن يغلب، وبدونه يُشتق من وقت التسجيل.
  static bool belongsToHotelDay({
    required String? storedHotelDayKey,
    required String date,
    required String hotelDayKey,
  }) {
    return resolveHotelDayKey(
          storedHotelDayKey: storedHotelDayKey,
          date: date,
        ) ==
        hotelDayKey;
  }

  /// هل تنتمي الدفعة إلى اليوم الفندقي المحدد؟
  ///
  /// يكون [storedHotelDayKey] هو المصدر المعتمد إن كان محفوظاً. أما السجلات
  /// القديمة التي لا تملك مفتاحاً، فيُشتق اليوم من وقت الدفعة وحدّ 14:01.
  /// التاريخ بلا وقت يُعامل كيوم تقويمي، والتاريخ غير الصالح يُرفض.
  static bool paymentBelongsToHotelDay({
    required String? storedHotelDayKey,
    required String paymentDate,
    required String hotelDayKey,
  }) {
    return belongsToHotelDay(
      storedHotelDayKey: storedHotelDayKey,
      date: paymentDate,
      hotelDayKey: hotelDayKey,
    );
  }

  /// حلّ مفتاح اليوم الفندقي لأي سجل مالي دون إسناد تاريخ غير صالح
  /// إلى اليوم الحالي: المفتاح المخزّن يغلب، وبدونه يُشتق من وقت
  /// التسجيل بحدّ 14:01 (Asia/Aden). التاريخ بلا وقت يُعامل كيوم
  /// تقويمي محدد عند حد اليوم الفندقي.
  static String? resolveHotelDayKey({
    required String? storedHotelDayKey,
    required String date,
  }) {
    final storedKey = storedHotelDayKey?.trim();
    if (storedKey != null && storedKey.isNotEmpty) {
      return storedKey;
    }

    final rawDate = date.trim();
    if (rawDate.isEmpty) return null;
    final normalized = rawDate.contains('T')
        ? rawDate
        : rawDate.replaceFirst(' ', 'T');
    try {
      // ✅ (فرع الأداء) ISO بلا منطقة يُفسَّر كتوقيت جدار الفندق
      // (Asia/Aden) — لا كتوقيت جهاز الاختبار.
      final parsedDate = HotelTimezone.parseHotelDateTime(normalized);
      // التاريخ بلا وقت لا يمكن إسناده إلى صباح أو مساء؛ يُعامل كيوم
      // تقويمي محدد عند حد اليوم الفندقي، مثل HotelDayKeyFixService.
      if (rawDate.length == 10) {
        return getHotelDayKey(
          dateTime: DateTime(
            parsedDate.year,
            parsedDate.month,
            parsedDate.day,
            boundaryHour,
            boundaryMinute,
          ),
        );
      }
      return getHotelDayKey(dateTime: parsedDate);
    } catch (_) {
      return null;
    }
  }

  /// حلّ مفتاح اليوم الفندقي للدفعة — نظير [resolveHotelDayKey].
  static String? resolvePaymentHotelDayKey({
    required String? storedHotelDayKey,
    required String paymentDate,
  }) {
    return resolveHotelDayKey(
      storedHotelDayKey: storedHotelDayKey,
      date: paymentDate,
    );
  }

  /// عمر سجل (دين مثلاً) بالأيام الفندقية: اليوم الفندقي الحالي ناقص
  /// يومه الفندقي المحلول (المخزّن يغلب). null عند تعذر الحل.
  static int? hotelDayAgeInDays({
    required String? storedHotelDayKey,
    required String date,
    DateTime? now,
  }) {
    final key = resolveHotelDayKey(
      storedHotelDayKey: storedHotelDayKey,
      date: date,
    );
    if (key == null) return null;
    final day = DateTime.tryParse(key);
    if (day == null) return null;
    final today = getHotelDay(now ?? HotelTimezone.now());
    return DateTime(
      today.year,
      today.month,
      today.day,
    ).difference(DateTime(day.year, day.month, day.day)).inDays;
  }

  /// Date/time for display: hotel-day calendar date plus the actual
  /// hotel-local registration time. The stored instant is unchanged —
  /// e.g. a payment at 2026-12-25 01:00 displays 2026-12-24 01:00.
  static DateTime? hotelDateTime({
    required String? storedHotelDayKey,
    required String date,
  }) {
    final hotelDayKey = resolveHotelDayKey(
      storedHotelDayKey: storedHotelDayKey,
      date: date,
    );
    if (hotelDayKey == null) return null;
    final hotelDay = DateTime.tryParse(hotelDayKey);
    if (hotelDay == null) return null;
    try {
      final hotelTime = HotelTimezone.parseHotelDateTime(date);
      return DateTime(
        hotelDay.year,
        hotelDay.month,
        hotelDay.day,
        hotelTime.hour,
        hotelTime.minute,
        hotelTime.second,
        hotelTime.millisecond,
        hotelTime.microsecond,
      );
    } catch (_) {
      return null;
    }
  }

  /// حسم مفتاح تعديل سعر (نظير Worker database.ts بعد 7a886f6):
  /// المخزّن غير الفارغ يغلب، وإلا `effectiveDate` (تاريخ فقط =
  /// نفسه، وtimestamp بحدّ 14:01 عدن)، وإلا `appliedAt` epoch
  /// (ثوانٍ، وقيم المللي ثانية تُطبَّع) بحدّ 14:01. لا يعيد فارغًا
  /// إلا إذا غابت كل المصادر.
  static String? deriveAdjustmentHotelDayKey({
    String? storedHotelDayKey,
    String? effectiveDate,
    int? appliedAtEpoch,
  }) {
    final fromEffective = resolveHotelDayKey(
      storedHotelDayKey: storedHotelDayKey,
      date: effectiveDate ?? '',
    );
    if (fromEffective != null) return fromEffective;
    final applied = appliedAtEpoch;
    if (applied != null && applied > 0) {
      final seconds = applied > 4102444800 ? applied ~/ 1000 : applied;
      return getHotelDayKey(
        dateTime: DateTime.fromMillisecondsSinceEpoch(
          seconds * 1000,
          isUtc: true,
        ),
      );
    }
    return null;
  }

  /// نظير [hotelDateTime] للدفعات.
  static DateTime? paymentHotelDateTime({
    required String? storedHotelDayKey,
    required String paymentDate,
  }) {
    return hotelDateTime(
      storedHotelDayKey: storedHotelDayKey,
      date: paymentDate,
    );
  }

  /// مفتاح اليوم الفندقي السابق لمفتاح معطى (التسمية D تغطي
  /// [D 14:01, D+1 14:00:59] — فالسابق لتسمية D هو D−1 حتماً).
  /// ✅ (2026-09-05) يستخدمه نطاق «إجمالي النوبة» — نوبة تعبر حد
  /// 14:01 يوزع استلاماتها على مفتاحين، والإجمالي الكامل للنوبة
  /// يحتاج المفتاحين معاً.
  static String? previousHotelDayKey(String? hotelDayKey) {
    if (hotelDayKey == null || hotelDayKey.trim().isEmpty) return null;
    try {
      final dt = DateTime.parse(hotelDayKey.trim());
      final prev = dt.subtract(const Duration(days: 1));
      return Time.dateToString(prev);
    } catch (_) {
      return null;
    }
  }

  // ═══════════════════════════════════════════════════════════════
  // حساب الليالي (المصدر الوحيد)
  // ═══════════════════════════════════════════════════════════════

  /// حساب عدد الليالي الفندقية بين تاريخ الدخول والخروج.
  ///
  /// **هذه هي الدالة الوحيدة لحساب الليالي في التطبيق كله.**
  ///
  /// القواعد:
  /// - نفس اليوم = ليلة واحدة كحد أدنى
  /// - checkout بعد 14:01 (حتى دقيقة واحدة) = ليلة إضافية
  /// - checkout عند 14:00:59 بالضبط = لا تُحتسب ليلة إضافية
  ///
  /// مثال:
  /// - 01/01 14:01 → 02/01 14:01 = 2 ليالي
  /// - 01/01 14:01 → 02/01 14:00 = 1 ليلة
  /// - 01/01 14:01 → (الآن بعد 3 أيام) = 3 ليالي
  static int calculateDays(DateTime checkIn, {DateTime? checkOut}) {
    return Time.nightsWithCutoff(checkIn, checkout: checkOut);
  }

  /// حساب الليالي مع مراعاة تاريخ بداية الخصم.
  ///
  /// يُستخدم عند وجود خصم يبدأ في تاريخ محدد.
  static int calculateDaysWithDiscount({
    required DateTime checkIn,
    required DateTime checkOut,
    DateTime? discountStartDate,
  }) {
    if (discountStartDate == null) {
      return calculateDays(checkIn, checkOut: checkOut);
    }

    final hotelDiscountStart = HotelTimezone.toHotelDateTime(
      discountStartDate,
    );
    final discountDayStart = HotelTimezone.atHotelTime(
      hotelDiscountStart.year,
      hotelDiscountStart.month,
      hotelDiscountStart.day,
      boundaryHour,
      boundaryMinute,
    );
    final hotelCheckIn = HotelTimezone.toHotelDateTime(checkIn);
    final effectiveStart = discountDayStart.isAfter(hotelCheckIn)
        ? discountDayStart
        : hotelCheckIn;
    if (!HotelTimezone.toHotelDateTime(checkOut).isAfter(effectiveStart)) {
      return 0;
    }
    return calculateDays(effectiveStart, checkOut: checkOut);
  }

  // ═══════════════════════════════════════════════════════════════
  // فحوصات الوقت
  // ═══════════════════════════════════════════════════════════════

  /// هل الوقت الحالي بعد ساعة بداية اليوم الفندقي؟
  /// true إذا الوقت >= 14:01:00.
  static bool isNowAfterCutoff() {
    final now = HotelTimezone.now();
    return now.hour > boundaryHour ||
        (now.hour == boundaryHour && now.minute >= boundaryMinute);
  }

  /// هل الوقت المحدد بعد ساعة بداية اليوم الفندقي؟
  static bool isAfterCutoff(DateTime dateTime) {
    final hotelTime = HotelTimezone.toHotelDateTime(dateTime);
    return hotelTime.hour > boundaryHour ||
        (hotelTime.hour == boundaryHour && hotelTime.minute >= boundaryMinute);
  }

  // ═══════════════════════════════════════════════════════════════
  // الحسابات المالية (الواجهة الموحدة)
  // ═══════════════════════════════════════════════════════════════

  /// حساب المبلغ الإجمالي = الليالي × سعر الغرفة.
  ///
  /// [roomPrice] يُؤخذ من جدول الغرف (rooms.price) عبر roomNumber.
  static double calculateTotal({
    required int days,
    required double roomPrice,
    double discount = 0,
    String discountType = 'per_night',
  }) {
    if (days <= 0 || roomPrice <= 0) {
      return 0;
    }

    double total = days * roomPrice;

    if (discount > 0) {
      if (discountType == 'total') {
        total -= discount;
      } else {
        // per_night: خصم لكل ليلة
        total -= discount * days;
      }
    }

    return total < 0 ? 0 : total;
  }

  // ═══════════════════════════════════════════════════════════════
  // فحص الحالة
  // ═══════════════════════════════════════════════════════════════

  /// هل الحجز متأخر عن الخروج؟
  /// حجز نشط وتجاوز تاريخ الخروج المحدد.
  static bool isOverdue({
    required String status,
    required String? checkoutDate,
  }) {
    if (status != 'نشط') {
      return false;
    }
    if (checkoutDate == null || checkoutDate.isEmpty) {
      return false;
    }

    try {
      // توقيت الفندق: القيم بلا منطقة زمنية هي توقيت عدن حسب اتفاقية
      // HotelTimezone، والمقارنة تتم بتوقيت الفندق لا بساعة الجهاز.
      final checkoutHotelTime = HotelTimezone.parseHotelDateTime(
        checkoutDate.contains('T')
            ? checkoutDate
            : checkoutDate.replaceFirst(' ', 'T'),
      );
      return HotelTimezone.now().isAfter(checkoutHotelTime);
    } catch (_) {
      return false;
    }
  }

  /// هل يحتاج مراجعة الخروج؟
  /// إما متأخر أو لديه رصيد متبقي.
  static bool needsCheckoutReview({
    required bool isOverdue,
    required double remainingBalance,
  }) {
    return isOverdue || remainingBalance > 0;
  }

  // ═══════════════════════════════════════════════════════════════
  // التوافق مع HotelDateHelper (لا يكسر الكود القديم)
  // ═══════════════════════════════════════════════════════════════

  /// حساب عدد الليالي (واجهة توافقية مع HotelDateHelper).
  static int calculateNights({required DateTime checkIn, DateTime? checkOut}) {
    return calculateDays(checkIn, checkOut: checkOut);
  }

  /// الفترة المتبقية حتى بداية اليوم الفندقي التالي (14:01 بتوقيت الفندق).
  static Duration timeUntilNextHotelDay([DateTime? asOf]) {
    // كلا الطرفين بتوقيت عدن: مدة صحيحة مهما كانت منطقة الجهاز
    // (كان الطرف الثاني DateTime محلياً فاختلطت المنطقتان وانزاحت
    // مدة مؤقّت استلامات الغرف بمقدار فرق المنطقة).
    final now = asOf == null
        ? HotelTimezone.now()
        : HotelTimezone.toHotelDateTime(asOf);
    var next = HotelTimezone.atHotelTime(
      now.year,
      now.month,
      now.day,
      boundaryHour,
      boundaryMinute,
    );
    if (!now.isBefore(next)) {
      next = HotelTimezone.atHotelTime(
        now.year,
        now.month,
        now.day + 1,
        boundaryHour,
        boundaryMinute,
      );
    }
    return next.difference(now);
  }

  /// لحظة حدّ اليوم الفندقي التالي (14:01 عدن) كلحظة مطلقة.
  static DateTime nextHotelDayBoundary([DateTime? asOf]) {
    final now = asOf == null
        ? HotelTimezone.now()
        : HotelTimezone.toHotelDateTime(asOf);
    return now.add(timeUntilNextHotelDay(now));
  }

  // ═══════════════════════════════════════════════════════════════
  // حقول لا تُزامن (مصدر حقيقة محلي فقط)
  // ═══════════════════════════════════════════════════════════════

  /// الحقول المحسوبة التي يجب عدم مزامنتها إلى Appwrite.
  ///
  /// تُستخدم في:
  /// - Appwrite Delta Sync: حذفها قبل الدفع (push)
  /// - BookingComputedStreamService: تجاهلها عند القراءة
  static const bookingComputedFields = <String>{
    'calculatedNights',
    'totalNightsCached',
    'stayDurationIso',
    'lastNightEpoch',
    'isOverdue',
    'needsCheckoutReview',
    'totalDueCached',
    'totalPaidCached',
    'remainingBalanceCached',
    'isFullyPaid',
    'hotelDayCheckin',
    'hotelDayCheckout',
  };

  /// فحص هل حقل معين هو حقل محسوب.
  static bool isBookingComputedField(String fieldName) {
    return bookingComputedFields.contains(fieldName);
  }

  /// تصفية بيانات الحجز من الحقول المحسوبة قبل الرفع.
  static Map<String, dynamic> stripComputedFields(
    Map<String, dynamic> payload,
  ) {
    final result = Map<String, dynamic>.from(payload);
    bookingComputedFields.forEach(result.remove);
    return result;
  }
}
