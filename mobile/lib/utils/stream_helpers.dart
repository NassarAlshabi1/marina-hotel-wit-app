import 'dart:async';
import 'package:flutter/foundation.dart';
// ✅ استخدمنا alias لتجنّب تعارض اسم الدالة signal<T>() مع الـ field/getter signal
// في الـ class StreamToSignal. بدون alias، يُفسّر Dart `signal<T>(...)` كمرجع
// للـ getter المحلي بدلاً من الدالة المستوردة من signals_flutter.
import 'package:signals_flutter/signals_flutter.dart'
    as signals
    show Signal, signal;
import 'debug_log.dart';

/// ✅ دمج دفعات الـ Stream بلا تأخير أول إصدار وبلا تجويع.
///
/// الدلالات (leading + trailing throttle بفترة [duration]):
/// - أول قيمة بعد سكون تُصدر فوراً (لا تنتظر [duration]) حتى لا تتأخر
///   أول رسمة للشاشة خلف مؤقّت.
/// - القيم الواردة داخل نافذة [duration] من آخر إصدار تُدمج ويُصدر
///   أحدثها عند نهاية النافذة حتماً — المؤقّت لا يُعاد ضبطه مع كل
///   قيمة، فلا يجوّع تيارٌ متدفق بلا توقف (sync طويل) المستمعَ أبداً.
/// - `null` قيمة شرعية تمرّ كغيرها (حارس `hasPending` لا فحص null).
/// - عند إغلاق المصدر تُفرَّغ القيمة المعلّقة قبل الإغلاق، وعند خطأ
///   يُمرَّر فوراً وتُسقط المعلّقة (الخطأ يطمسها)، وإلغاء الاشتراك
///   يلغي المؤقّت واشتراك المصدر معاً.
Stream<T> debounceStream<T>(Stream<T> source, Duration duration) {
  late StreamController<T> controller;
  StreamSubscription<T>? subscription;
  Timer? timer;
  var hasPending = false;
  T? pending;

  void emitPending() {
    if (!hasPending) return;
    hasPending = false;
    final value = pending as T;
    pending = null;
    controller.add(value);
  }

  void startWindow() {
    timer?.cancel();
    timer = Timer(duration, () {
      timer = null;
      if (hasPending) {
        emitPending();
        // نافذة جديدة من لحظة الإصدار الخلفي حتى يبقى المعدّل
        // مقيّداً بقيمة واحدة كل [duration] أثناء التدفق المستمر.
        startWindow();
      }
    });
  }

  controller = StreamController<T>(
    onListen: () {
      subscription = source.listen(
        (data) {
          if (timer == null) {
            // حافة أمامية: أول قيمة بعد سكون تمرّ فوراً.
            controller.add(data);
            if (duration > Duration.zero) startWindow();
          } else {
            pending = data;
            hasPending = true;
          }
        },
        onError: (Object error, StackTrace stack) {
          timer?.cancel();
          timer = null;
          hasPending = false;
          pending = null;
          controller.addError(error, stack);
        },
        onDone: () {
          timer?.cancel();
          timer = null;
          emitPending();
          unawaited(controller.close());
        },
      );
    },
    onPause: () => subscription?.pause(),
    onResume: () => subscription?.resume(),
    onCancel: () async {
      timer?.cancel();
      timer = null;
      hasPending = false;
      pending = null;
      await subscription?.cancel();
      subscription = null;
    },
  );
  return controller.stream;
}

/// ✅ P0: بديل StreamBuilder — Stream → ValueNotifier مع debounce.
/// أسرع من StreamBuilder لأنه لا يعيد بناء Widget tree بالكامل.
class StreamToValueNotifier<T> extends ValueNotifier<T> {
  StreamToValueNotifier({
    required Stream<T> source,
    required T initialValue,
    Duration? debounce,
  }) : super(initialValue) {
    var stream = source;
    if (debounce != null) {
      stream = debounceStream(stream, debounce);
    }
    _subscription = stream.listen(
      (data) {
        if (value != data) value = data;
      },
      onError: (Object error) {
        dlog(() => '❌ [StreamToValueNotifier] Stream error: $error');
      },
    );
  }

  StreamSubscription<T>? _subscription;

  @override
  void dispose() {
    unawaited(_subscription?.cancel());
    super.dispose();
  }
}

/// ✅ P0: Signals bridge — Stream → Signal (signals_flutter).
/// الأسرع على الإطلاق لأنه يحدّث الأجزاء المصابة فقط دون مس شجرة الـ Widget.
///
/// ## لماذا Signal أسرع من ValueNotifier؟
/// - Signal يخزّن القيمة في الذاكرة مباشرة (لا يمر عبر Widget tree)
/// - Signal يقارن التغييرات بدقة ذرية (يعرف بالضبط أي جزء تغير)
/// - تأثير جانبي صفري (Zero side-effect) على Widgets غير المتأثرة
///
/// ## الاستخدام مع signals_flutter:
/// ```dart
/// final signal = StreamToSignal(
///   source: repo.watchAll(),
///   initialValue: <Item>[],
/// );
///
/// // في build:
/// Watch((context) => myWidget(signal.signal.value))
/// ```
class StreamToSignal<T> {
  StreamToSignal({
    required Stream<T> source,
    required T initialValue,
    Duration? debounce,
  }) : _signal = signals.signal<T>(initialValue) {
    var stream = source;
    if (debounce != null) {
      stream = debounceStream(stream, debounce);
    }
    _subscription = stream.listen(
      (data) {
        _signal.value = data;
      },
      onError: (Object error) {
        dlog(() => '❌ [StreamToSignal] Stream error: $error');
      },
    );
  }

  StreamSubscription<T>? _subscription;
  // ✅ استخدمنا _signal (خاص) بدلاً من signal لتجنّب تعارض الاسم مع الدالة
  // signal<T>() من signals_flutter — كان يسبب 4 أخطاء compilation لأن Dart
  // يُفسّر `signal = signal<T>(...)` كمرجع للـ field نفسه (recursive) وليس للدالة.
  final signals.Signal<T> _signal;

  /// وصول للـ Signal للقراءة فقط (للاستخدام مع Watch/effect في signals_flutter).
  signals.Signal<T> get signal => _signal;

  /// تنظيف الموارد
  void dispose() {
    unawaited(_subscription?.cancel());
    _signal.dispose();
  }
}
