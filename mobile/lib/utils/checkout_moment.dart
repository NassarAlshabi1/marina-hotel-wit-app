import 'hotel_timezone.dart';
import 'time.dart';

/// لحظة مغادرة مختارة يدوياً (نظير التزامي Kotlin ‏cf3a9ed3e7
/// وed75fd96b5): تصحيح نسيان تسجيل مغادرة النزيل بعد تجاوز اليوم
/// الفندقي، فالاختيار للماضي فقط — لا مغادرة مستقبلية — وبحد أدنى
/// بعد الدخول بدقيقة. الرصيد الدائن يبقى محسوباً حتى اليوم الحالي
/// بقرار هادي، فلا يدخل هذا الاختيار في حساب الدائن إطلاقاً.
class CheckoutMoment {
  CheckoutMoment._();

  /// تقييد الاختيار: [checkin + دقيقة، الآن] بتوقيت جدار عدن.
  /// إن كان الدخول قبل دقيقة من الآن فالآن هو الحدّان معاً.
  static DateTime clamp({
    required DateTime selected,
    required DateTime checkin,
    required DateTime now,
  }) {
    final wallSelected = HotelTimezone.toHotelDateTime(selected);
    final wallNow = HotelTimezone.toHotelDateTime(now);
    final min = HotelTimezone.toHotelDateTime(
      checkin,
    ).add(const Duration(minutes: 1));
    if (wallSelected.isAfter(wallNow)) return wallNow;
    if (wallSelected.isBefore(min)) {
      return min.isAfter(wallNow) ? wallNow : min;
    }
    return wallSelected;
  }

  /// اليوم الفندقي (14:01 عدن) للحظة المختارة.
  static String hotelDayKey(DateTime selected) =>
      Time.hotelDayKey(now: selected);

  /// الليالي النهائية من الدخول حتى اللحظة المختارة بحدّ 14:01.
  static int nights({required DateTime checkin, required DateTime selected}) =>
      Time.nightsWithCutoff(checkin, checkout: selected);

  /// صيغة الحفظ: جدار عدن بلا منطقة، كما تُقرأ القيم التراثية.
  static String toStoredIso(DateTime selected) {
    final wall = HotelTimezone.toHotelDateTime(selected);
    String two(int v) => v.toString().padLeft(2, '0');
    return '${wall.year.toString().padLeft(4, '0')}-${two(wall.month)}-'
        '${two(wall.day)}T${two(wall.hour)}:${two(wall.minute)}:'
        '${two(wall.second)}';
  }
}
