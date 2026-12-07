/// تنسيق الوقت النسبي (منذ 5 دقائق، الآن، …).
///
/// فُصل عن DateTimeFormatter لتقليل تعقيد الصنف (class-metrics):
/// هذا الصنف مسؤول عن «المدة المنقضية» فقط، والآخر عن صيغ التاريخ.
class RelativeTimeFormatter {
  RelativeTimeFormatter._();

  /// Get relative time (منذ 5 دقائق، منذ ساعة، إلخ)
  static String getRelativeTime(String? isoString) {
    if (isoString == null || isoString.isEmpty) {
      return 'لا يوجد';
    }

    try {
      final date = DateTime.parse(isoString);
      final now = DateTime.now();
      final difference = now.difference(date);

      if (difference.inSeconds < 60) {
        return 'منذ لحظات';
      } else if (difference.inMinutes < 60) {
        final minutes = difference.inMinutes;
        return 'منذ $minutes ${minutes == 1 ? 'دقيقة' : 'دقائق'}';
      } else if (difference.inHours < 24) {
        final hours = difference.inHours;
        return 'منذ $hours ${hours == 1 ? 'ساعة' : 'ساعات'}';
      } else if (difference.inDays < 7) {
        final days = difference.inDays;
        return 'منذ $days ${days == 1 ? 'يوم' : 'أيام'}';
      } else if (difference.inDays < 30) {
        final weeks = (difference.inDays / 7).floor();
        return 'منذ $weeks ${weeks == 1 ? 'أسبوع' : 'أسابيع'}';
      } else if (difference.inDays < 365) {
        final months = (difference.inDays / 30).floor();
        return 'منذ $months ${months == 1 ? 'شهر' : 'أشهر'}';
      } else {
        final years = (difference.inDays / 365).floor();
        return 'منذ $years ${years == 1 ? 'سنة' : 'سنوات'}';
      }
    } catch (e) {
      return 'تاريخ غير صالح';
    }
  }

  /// Get time ago in short format (5د، 2س، 3ي)
  static String getTimeAgoShort(String? isoString) {
    if (isoString == null || isoString.isEmpty) {
      return '-';
    }

    try {
      final date = DateTime.parse(isoString);
      final now = DateTime.now();
      final difference = now.difference(date);

      if (difference.inSeconds < 60) {
        return 'الآن';
      } else if (difference.inMinutes < 60) {
        return '${difference.inMinutes}د';
      } else if (difference.inHours < 24) {
        return '${difference.inHours}س';
      } else if (difference.inDays < 365) {
        return '${difference.inDays}ي';
      } else {
        return '${(difference.inDays / 365).floor()}سنة';
      }
    } catch (e) {
      return '-';
    }
  }
}
