import 'package:intl/intl.dart';

/// Date and Time Formatting Utilities
///
/// مركز موحد لجميع عمليات تنسيق التاريخ والوقت في التطبيق
class DateTimeFormatter {
  DateTimeFormatter._();

  // Date formats
  static final DateFormat _dateFormat = DateFormat('yyyy-MM-dd');
  static final DateFormat _timeFormat = DateFormat('HH:mm');
  static final DateFormat _dateTimeFormat = DateFormat('yyyy-MM-dd HH:mm');
  static final DateFormat _dateTimeFullFormat = DateFormat(
    'yyyy-MM-dd HH:mm:ss',
  );
  static final DateFormat _arabicDateFormat = DateFormat('d MMMM yyyy', 'ar');
  static final DateFormat _arabicDateTimeFormat = DateFormat(
    'd MMMM yyyy - h:mm a',
    'ar',
  );

  /// Format ISO string to date and time (2024-01-29 18:30)
  static String formatDateTime(String? isoString) {
    if (isoString == null || isoString.isEmpty) {
      return 'لا يوجد';
    }

    try {
      final date = DateTime.parse(isoString);
      return _dateTimeFormat.format(date);
    } catch (e) {
      return 'تاريخ غير صالح';
    }
  }

  /// Format ISO string to date only (2024-01-29)
  static String formatDate(String? isoString) {
    if (isoString == null || isoString.isEmpty) {
      return 'لا يوجد';
    }

    try {
      final date = DateTime.parse(isoString);
      return _dateFormat.format(date);
    } catch (e) {
      return 'تاريخ غير صالح';
    }
  }

  /// Format ISO string to time only (18:30)
  static String formatTime(String? isoString) {
    if (isoString == null || isoString.isEmpty) {
      return 'لا يوجد';
    }

    try {
      final date = DateTime.parse(isoString);
      return _timeFormat.format(date);
    } catch (e) {
      return 'وقت غير صالح';
    }
  }

  /// Format ISO string to full date and time with seconds
  static String formatDateTimeFull(String? isoString) {
    if (isoString == null || isoString.isEmpty) {
      return 'لا يوجد';
    }

    try {
      final date = DateTime.parse(isoString);
      return _dateTimeFullFormat.format(date);
    } catch (e) {
      return 'تاريخ غير صالح';
    }
  }

  /// Format ISO string to Arabic date (29 يناير 2024)
  static String formatArabicDate(String? isoString) {
    if (isoString == null || isoString.isEmpty) {
      return 'لا يوجد';
    }

    try {
      final date = DateTime.parse(isoString);
      return _arabicDateFormat.format(date);
    } catch (e) {
      return 'تاريخ غير صالح';
    }
  }

  /// Format ISO string to Arabic date and time (29 يناير 2024 - 6:30 م)
  static String formatArabicDateTime(String? isoString) {
    if (isoString == null || isoString.isEmpty) {
      return 'لا يوجد';
    }

    try {
      final date = DateTime.parse(isoString);
      return _arabicDateTimeFormat.format(date);
    } catch (e) {
      return 'تاريخ غير صالح';
    }
  }

  /// Format DateTime to ISO string
  static String toIsoString(DateTime? dateTime) {
    return dateTime?.toIso8601String() ?? '';
  }

  /// Format duration (e.g., 1:30:45)
  static String formatDuration(Duration duration) {
    String twoDigits(int n) => n.toString().padLeft(2, '0');
    final hours = twoDigits(duration.inHours);
    final minutes = twoDigits(duration.inMinutes.remainder(60));
    final seconds = twoDigits(duration.inSeconds.remainder(60));
    return '$hours:$minutes:$seconds';
  }

  /// Format duration in Arabic (ساعة و30 دقيقة)
  static String formatDurationArabic(Duration duration) {
    final hours = duration.inHours;
    final minutes = duration.inMinutes.remainder(60);
    final seconds = duration.inSeconds.remainder(60);

    final parts = <String>[];
    if (hours > 0) {
      parts.add('$hours ${hours == 1 ? 'ساعة' : 'ساعات'}');
    }
    if (minutes > 0) {
      parts.add('$minutes ${minutes == 1 ? 'دقيقة' : 'دقائق'}');
    }
    if (seconds > 0 && hours == 0) {
      parts.add('$seconds ${seconds == 1 ? 'ثانية' : 'ثوان'}');
    }

    return parts.isEmpty ? '0 ثانية' : parts.join(' و ');
  }
}
