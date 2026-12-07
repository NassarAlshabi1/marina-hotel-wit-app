/// فحوصات تاريخية بسيطة (اليوم / أمس).
///
/// منفصلة عن RelativeTimeFormatter حتى يبقى كل صنف تحت حد التعقيد
/// (class-metrics) وحتى يصف كل ملف مسؤولية واحدة.
class DatePredicates {
  DatePredicates._();

  /// Check if date is today
  static bool isToday(String? isoString) {
    if (isoString == null || isoString.isEmpty) {
      return false;
    }

    try {
      final date = DateTime.parse(isoString);
      final now = DateTime.now();
      return date.year == now.year &&
          date.month == now.month &&
          date.day == now.day;
    } catch (e) {
      return false;
    }
  }

  /// Check if date is yesterday
  static bool isYesterday(String? isoString) {
    if (isoString == null || isoString.isEmpty) {
      return false;
    }

    try {
      final date = DateTime.parse(isoString);
      final yesterday = DateTime.now().subtract(const Duration(days: 1));
      return date.year == yesterday.year &&
          date.month == yesterday.month &&
          date.day == yesterday.day;
    } catch (e) {
      return false;
    }
  }
}
