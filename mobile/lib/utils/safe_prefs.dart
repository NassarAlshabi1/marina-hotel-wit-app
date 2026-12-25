import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import 'app_logger.dart';

/// قراءات SharedPreferences آمنة ضد فساد التخزين المحلي.
///
/// المشكلة: getters المكتوبة النوع في SharedPreferences
/// (`getBool`/`getInt`/`getString`/`getStringList`) ترمي TypeError
/// إذا اختلف نوع القيمة المخزّنة عن المتوقع (فساد/ترحيل قديم/كتابة
/// من نسخة أخرى)، و`jsonDecode` يرمي FormatException على نص فاسد.
/// في مسار الإقلاع كان ذلك يعني: تعليق شاشة الاستعادة، أو فقدان
/// إعدادات سليمة مجاورة، أو عدم فتح التطبيق أصلاً — والحل اليدوي
/// الوحيد مسح بيانات التطبيق (ومعه قاعدة البيانات والـoutbox).
///
/// هذه الامتدادات تقرأ القيمة الخام عبر `get` وتتحقق من نوعها:
/// - غائبة ⇒ fallback (السلوك التاريخي `?? default` نفسه).
/// - نوع صحيح ⇒ القيمة كما هي (أعداد `num` تُحوَّل int/double).
/// - نوع فاسد/قيمة خارج النطاق ⇒ corruptFallback إن أُعطي وإلا
///   fallback، مع تسجيل تحذير بالمفتاح والنوعين فقط — **دون
///   القيمة** (قد تكون سراً). لا حذف ولا كتابة: القيمة الفاسدة تبقى
///   مكانها ولا تمس قاعدة البيانات أو الـoutbox، والكتابة التالية
///   الشرعية للمفتاح تستبدلها.
///
/// فصل fallback عن corruptFallback مقصود للأعلام الحساسة:
/// غياب `remember_me` تاريخياً يعني جلسة محفوظة، لكن قيمته الفاسدة
/// يجب ألا تمنح جلسة — فالغائب true والفاسد false.
extension SafePrefs on SharedPreferences {
  void _warnCorrupt(String key, String expected, Object? raw) {
    AppLogger.warning(
      'قيمة تفضيلات فاسدة للمفتاح "$key": متوقع $expected '
      'ووجد ${raw.runtimeType} — استُخدم الافتراضي الآمن',
      tag: 'PREFS',
    );
  }

  bool safeBool(String key, {required bool fallback, bool? corruptFallback}) {
    final raw = get(key);
    if (raw == null) return fallback;
    if (raw is bool) return raw;
    _warnCorrupt(key, 'bool', raw);
    return corruptFallback ?? fallback;
  }

  /// [min]/[max]: قيمة عددية خارج النطاق تُعامل فاسدة (افتراضي آمن)
  /// لا تُقصّ صامتاً — ساعة قطع 99 ليست 23.
  int safeInt(
    String key, {
    required int fallback,
    int? corruptFallback,
    int? min,
    int? max,
  }) {
    final raw = get(key);
    if (raw == null) return fallback;
    if (raw is num && raw.isFinite) {
      final value = raw.toInt();
      if ((min == null || value >= min) && (max == null || value <= max)) {
        return value;
      }
    }
    _warnCorrupt(key, 'int', raw);
    return corruptFallback ?? fallback;
  }

  double safeDouble(
    String key, {
    required double fallback,
    double? corruptFallback,
    double? min,
    double? max,
  }) {
    final raw = get(key);
    if (raw == null) return fallback;
    if (raw is num && raw.isFinite) {
      final value = raw.toDouble();
      if ((min == null || value >= min) && (max == null || value <= max)) {
        return value;
      }
    }
    _warnCorrupt(key, 'double', raw);
    return corruptFallback ?? fallback;
  }

  String? safeString(String key) {
    final raw = get(key);
    if (raw == null) return null;
    if (raw is String) return raw;
    _warnCorrupt(key, 'String', raw);
    return null;
  }

  List<String> safeStringList(
    String key, {
    List<String> fallback = const [],
  }) {
    final raw = get(key);
    if (raw == null) return fallback;
    if (raw is List) {
      return [
        for (final e in raw)
          if (e is String) e,
      ];
    }
    _warnCorrupt(key, 'List<String>', raw);
    return fallback;
  }

  // ─── نسخ nullable بنفس عقد getters الأصلية ───
  // بديل مباشر عن getBool/getInt/getDouble/getStringList في
  // المواضع التي تفرّق بين «غائب» وقيمة (null-check أو `??`
  // افتراضي تاريخي عند المستدعي): الغائب والفاسد كلاهما null،
  // فيسري افتراضي المستدعي كما كان، دون TypeError. حيث يجب أن
  // يختلف الفاسد عن الغائب (منح جلسة/صلاحية) تُستخدم safeBool
  // بـcorruptFallback بدل هذه.

  bool? safeBoolOrNull(String key) {
    final raw = get(key);
    if (raw == null) return null;
    if (raw is bool) return raw;
    _warnCorrupt(key, 'bool', raw);
    return null;
  }

  int? safeIntOrNull(String key) {
    final raw = get(key);
    if (raw == null) return null;
    if (raw is num && raw.isFinite) return raw.toInt();
    _warnCorrupt(key, 'int', raw);
    return null;
  }

  double? safeDoubleOrNull(String key) {
    final raw = get(key);
    if (raw == null) return null;
    if (raw is num && raw.isFinite) return raw.toDouble();
    _warnCorrupt(key, 'double', raw);
    return null;
  }

  List<String>? safeStringListOrNull(String key) {
    final raw = get(key);
    if (raw == null) return null;
    if (raw is List) {
      return [
        for (final e in raw)
          if (e is String) e,
      ];
    }
    _warnCorrupt(key, 'List<String>', raw);
    return null;
  }

  /// خريطة JSON مخزّنة كنص — فاسد/غير خريطة ⇒ null مع تسجيل.
  Map<String, dynamic>? safeJsonMap(String key) {
    final raw = safeString(key);
    if (raw == null || raw.isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map) {
        return decoded.map((k, v) => MapEntry(k.toString(), v));
      }
      _warnCorrupt(key, 'JSON object', decoded);
    } catch (e) {
      AppLogger.warning(
        'JSON تفضيلات فاسد للمفتاح "$key" — استُخدم الافتراضي الآمن',
        tag: 'PREFS',
        error: e,
      );
    }
    return null;
  }
}

/// تحليل وقت "HH:mm" مخزّن — فاسد/ناقص/خارج النطاق ⇒ الافتراضي.
/// كان `parts[1]` يرمي RangeError على قيمة بلا نقطتين (مثل "21").
({int hour, int minute}) parseStoredTime(
  String? raw, {
  required int fallbackHour,
  required int fallbackMinute,
}) {
  final parts = (raw ?? '').split(':');
  if (parts.length == 2) {
    final hour = int.tryParse(parts[0].trim());
    final minute = int.tryParse(parts[1].trim());
    if (hour != null &&
        minute != null &&
        hour >= 0 &&
        hour <= 23 &&
        minute >= 0 &&
        minute <= 59) {
      return (hour: hour, minute: minute);
    }
  }
  if (raw != null && raw.isNotEmpty) {
    AppLogger.warning(
      'وقت مخزّن فاسد — استُخدم الافتراضي '
      '$fallbackHour:$fallbackMinute',
      tag: 'PREFS',
    );
  }
  return (hour: fallbackHour, minute: fallbackMinute);
}
