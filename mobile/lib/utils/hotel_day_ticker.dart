import 'dart:async';

import 'package:flutter/foundation.dart';

import 'hotel_time_engine.dart';
import 'hotel_timezone.dart';

/// استثناء رفض تنفيذ اختلف يوم معاينته عن يوم الالتزام الفندقي.
/// الإدخال لا يضيع: الواجهة تبقي الحوار وتطلب إعادة معاينة.
class HotelDayChangedException implements Exception {
  const HotelDayChangedException({
    required this.previewHotelDayKey,
    required this.commitHotelDayKey,
  });

  final String previewHotelDayKey;
  final String commitHotelDayKey;

  @override
  String toString() =>
      'تغيّر اليوم الفندقي أثناء المعاينة '
      '($previewHotelDayKey ← $commitHotelDayKey) — '
      'أعد المعاينة لليوم الحالي قبل التأكيد، إدخالك محفوظ';
}

/// مصدر اليوم الفندقي الحالي التفاعلي الوحيد (Asia/Aden، حدّ 14:01).
///
/// عقد العبور:
/// - كل مستمع يستلم نبضة فورية بمفتاح اليوم الحالي عند الاشتراك،
///   ثم نبضة عند كل عبور — لا شاشة تنتظر إعادة فتحها.
/// - مؤقّت دقيق لحدّ 14:01 بتوقيت عدن (لا ساعة/منطقة الجهاز) +
///   فحص دوري قصير يكشف قفزات ساعة الجهاز، و[checkNow] عند
///   الإقلاع والعودة من الخلفية (resumed) من جذر التطبيق.
/// - حارس رتابة: مفتاح اليوم لا يرجع للخلف داخل الجلسة لو أُرجعت
///   ساعة الجهاز؛ يُسجَّل تحذير انحراف بدل تحويل كتابة جديدة إلى
///   رجعية صامتة. إعادة تشغيل التطبيق تعيد التقييم من الصفر.
/// - انحراف خادمي: [noteServerTimeEpoch] يقارن server_time من
///   ردود المزامنة بساعة الجهاز ويعلن تحذيراً عند فرق مؤثر،
///   دون تغيير أي حساب (التنبيه لا يزوّر الوقت).
class HotelDayTicker {
  HotelDayTicker._();
  static final HotelDayTicker instance = HotelDayTicker._();

  static const int _hotelStartHour = HotelTimeEngine.boundaryHour;
  static const int _hotelStartMinute = HotelTimeEngine.boundaryMinute;

  /// فرق ساعة جهاز/خادم يستحق تنبيهاً مرئياً.
  static const Duration skewWarningThreshold = Duration(minutes: 5);

  StreamController<String>? _controller;
  Timer? _boundaryTimer;
  Timer? _safetyTimer;
  bool _timersEnabled = false;
  String? _currentDayKey;
  DateTime? _lastWallClock;
  final Stopwatch _monotonic = Stopwatch();

  /// مفتاح اليوم الحالي تفاعلياً لمن يفضّل ValueListenable.
  final ValueNotifier<String> dayKeyNotifier = ValueNotifier<String>(
    HotelTimeEngine.getHotelDayKey(),
  );

  /// تحذير انحراف ساعة (قفزة جهاز أو فرق خادمي) — null = سليم.
  final ValueNotifier<String?> clockSkewWarning = ValueNotifier<String?>(
    null,
  );

  DateTime Function()? _nowOverride;

  /// الآن بتوقيت الفندق — بساعة محقونة في الاختبارات إن ضُبطت.
  DateTime now() {
    final override = _nowOverride;
    if (override != null) {
      return HotelTimezone.toHotelDateTime(override());
    }
    return HotelTimezone.now();
  }

  /// مفتاح اليوم الفندقي الحالي (مع حارس الرتابة).
  String get currentDayKey => checkNow();

  /// تيار مفتاح اليوم: نبضة فورية لكل مستمع + نبضة عند العبور.
  Stream<String> get stream => dayChanges;

  Stream<String> get dayChanges {
    _ensureStarted();
    return Stream<String>.multi((listener) {
      listener.add(checkNow());
      final sub = _controller!.stream.listen(
        listener.add,
        onError: listener.addError,
      );
      listener.onCancel = () => sub.cancel();
    });
  }

  /// فحص فوري (إقلاع/resumed/قبل التزام مالي): يعيد المفتاح
  /// الحالي ويُصدر نبضة إن تغيّر منذ آخر فحص.
  String checkNow() {
    _ensureStarted();
    final wall = now();
    _detectClockJump(wall);
    final computed = HotelTimeEngine.getHotelDayKey(dateTime: wall);
    final previous = _currentDayKey;
    if (previous == null) {
      _currentDayKey = computed;
      dayKeyNotifier.value = computed;
      return computed;
    }
    if (computed.compareTo(previous) < 0) {
      clockSkewWarning.value =
          'ساعة الجهاز رجعت إلى يوم فندقي سابق ($computed) — '
          'أُبقي اليوم الحالي $previous حتى تُصحَّح الساعة';
      return previous;
    }
    if (computed != previous) {
      _currentDayKey = computed;
      dayKeyNotifier.value = computed;
      if (_controller != null && !_controller!.isClosed) {
        _controller!.add(computed);
      }
      _scheduleNext();
    }
    return _currentDayKey!;
  }

  bool isPreviewStale(String previewHotelDayKey) =>
      previewHotelDayKey != checkNow();

  void requirePreviewDay(String previewHotelDayKey) {
    final commitDay = checkNow();
    if (previewHotelDayKey != commitDay) {
      throw HotelDayChangedException(
        previewHotelDayKey: previewHotelDayKey,
        commitHotelDayKey: commitDay,
      );
    }
  }

  void manualTick() {
    _ensureStarted();
    final key = checkNow();
    if (_controller != null && !_controller!.isClosed) {
      _controller!.add(key);
    }
  }

  Duration? noteServerTimeEpoch(int? serverEpochSeconds) {
    if (serverEpochSeconds == null || serverEpochSeconds <= 0) return null;
    final deviceEpoch = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final drift = Duration(seconds: deviceEpoch - serverEpochSeconds);
    if (drift.abs() >= skewWarningThreshold) {
      clockSkewWarning.value =
          'ساعة الجهاز تختلف عن الخادم بمقدار '
          '${drift.inMinutes.abs()} دقيقة — تحقق من ساعة الجهاز '
          'حتى لا ينزاح اليوم الفندقي';
    } else if (clockSkewWarning.value?.contains('الخادم') ?? false) {
      clockSkewWarning.value = null;
    }
    return drift;
  }

  void _detectClockJump(DateTime wall) {
    final last = _lastWallClock;
    if (last != null && _monotonic.isRunning) {
      final expected = last.add(_monotonic.elapsed);
      final drift = wall.difference(expected);
      if (drift.abs() >= const Duration(minutes: 2)) {
        clockSkewWarning.value =
            'قفزت ساعة الجهاز بمقدار ${drift.inMinutes} دقيقة — '
            'أُعيد فحص اليوم الفندقي بتوقيت عدن';
      }
    }
    _lastWallClock = wall;
    _monotonic
      ..reset()
      ..start();
  }

  /// تشغيل مؤقّتات العبور من جذر التطبيق مرة واحدة. الاشتراك
  /// وحده لا يبدأ مؤقّتات (شاشات/حوارات قد تُبنى في اختبارات
  /// ويدجت بلا جذر) — لكن checkNow/النبضة الفورية يعملان دائماً،
  /// وفي الإنتاج الجذر يشغّل المؤقّتات قبل أي شاشة.
  void start() {
    _timersEnabled = true;
    _ensureStarted();
    _scheduleNext();
    _safetyTimer?.cancel();
    _safetyTimer = Timer.periodic(
      const Duration(seconds: 30),
      (_) => checkNow(),
    );
  }

  void _ensureStarted() {
    if (_controller != null && !_controller!.isClosed) return;
    _controller = StreamController<String>.broadcast();
    _currentDayKey = HotelTimeEngine.getHotelDayKey(dateTime: now());
    dayKeyNotifier.value = _currentDayKey!;
    _lastWallClock = now();
    _monotonic
      ..reset()
      ..start();
    if (_timersEnabled) {
      _scheduleNext();
      _safetyTimer?.cancel();
      _safetyTimer = Timer.periodic(
        const Duration(seconds: 30),
        (_) => checkNow(),
      );
    }
  }

  void _scheduleNext() {
    if (!_timersEnabled) return;
    _boundaryTimer?.cancel();
    final wall = now();
    var next = HotelTimezone.atHotelTime(
      wall.year,
      wall.month,
      wall.day,
      _hotelStartHour,
      _hotelStartMinute,
    );
    if (!wall.isBefore(next)) {
      next = HotelTimezone.atHotelTime(
        wall.year,
        wall.month,
        wall.day + 1,
        _hotelStartHour,
        _hotelStartMinute,
      );
    }
    final delay = next.difference(wall);
    _boundaryTimer = Timer(delay, () {
      checkNow();
      _scheduleNext();
    });
  }

  void resetForTesting({DateTime Function()? nowProvider}) {
    _boundaryTimer?.cancel();
    _safetyTimer?.cancel();
    _timersEnabled = nowProvider != null;
    final controller = _controller;
    _controller = null;
    if (controller != null && !controller.isClosed) {
      unawaited(controller.close());
    }
    _nowOverride = nowProvider;
    HotelTimezone.nowOverrideForTesting = nowProvider;
    _currentDayKey = null;
    _lastWallClock = null;
    clockSkewWarning.value = null;
    _ensureStarted();
  }

  void dispose() {
    _timersEnabled = false;
    _boundaryTimer?.cancel();
    _boundaryTimer = null;
    _safetyTimer?.cancel();
    _safetyTimer = null;
    _monotonic.stop();
    if (_controller != null && !_controller!.isClosed) {
      unawaited(_controller!.close());
    }
    _controller = null;
    _currentDayKey = null;
  }
}
