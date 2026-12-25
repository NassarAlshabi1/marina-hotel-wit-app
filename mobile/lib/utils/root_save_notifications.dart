import 'package:flutter/material.dart';

import 'id.dart';

/// مفتاح الرسائل الجذري للتطبيق كله.
///
/// يُربط بـ`MaterialApp.scaffoldMessengerKey` في `main.dart` حتى تبقى
/// إشارة نجاح/فشل الحفظ قابلة للعرض حتى لو فُكّت الشاشة التي بدأت
/// الحفظ أثناء `await` (إغلاق المسار، استبداله، أو تبدّل الجذر الفرعي).
/// التدوير وحده لا يفك `State` في Flutter، لكن إغلاق الشاشة يفعل.
final rootScaffoldMessengerKey = GlobalKey<ScaffoldMessengerState>(
  debugLabel: 'rootScaffoldMessenger',
);

/// مفتاح التنقّل الجذري، لأفعال رسائل ما بعد الحفظ فقط (مثل «عرض
/// الديون») حين لا يعود سياق الشاشة الأصلية موجوداً. إغلاق مسار بعينه
/// لا يتم من هنا؛ يتم بالمسار الملتقط قبل `await` وبشرط بقائه الحالي.
final rootNavigatorKey = GlobalKey<NavigatorState>(
  debugLabel: 'rootNavigator',
);

/// قناة إشعارات ما بعد الحفظ: حدث واحد بهوية واحدة يُعرض مرة واحدة.
///
/// - الهوية تُولّد قبل بدء الحفظ (`newEventId`) وتُمرّر مع النتيجة،
///   فإعادة استدعاء العرض لنفس محاولة الحفظ لا تكرر الرسالة.
/// - إن لم يكن الجذر مرتبطاً بعد تُحفظ الرسالة في قائمة انتظار وتُعرض
///   عند `flushPending` (يستدعيها `MaterialApp.builder`) بدل ضياعها.
/// - ذاكرة الهويات محدودة بأحدث [_maxRememberedEventIds] حدثاً حتى لا
///   تنمو بلا حد طوال جلسة التطبيق؛ التكرار العملي لنفس المحاولة يقع
///   فوراً، داخل هذه النافذة.
class RootSaveNotifications {
  RootSaveNotifications({GlobalKey<ScaffoldMessengerState>? messengerKey})
    : _messengerKey = messengerKey ?? rootScaffoldMessengerKey;

  static final RootSaveNotifications instance = RootSaveNotifications();

  static const int _maxRememberedEventIds = 200;
  static const int _maxPending = 50;

  final GlobalKey<ScaffoldMessengerState> _messengerKey;

  /// هويات مقبولة (عُرضت أو في الانتظار) بترتيب قبولها.
  final Set<String> _acceptedEventIds = <String>{};
  final List<SnackBar> _pending = <SnackBar>[];

  /// هوية حدث جديدة لمحاولة حفظ واحدة، بنطاق يميّز مصدرها في السجلات.
  String newEventId(String scope) => '$scope:${IdGen.uuid()}';

  /// يعرض [snackBar] مرة واحدة لهوية [eventId].
  ///
  /// يعيد `true` إن قُبل الحدث (عُرض الآن أو وُضع في الانتظار)، و`false`
  /// إن سبق قبول الهوية نفسها فلم يُعرض شيء جديد.
  bool showOnce({required String eventId, required SnackBar snackBar}) {
    if (eventId.trim().isEmpty) {
      throw ArgumentError.value(eventId, 'eventId', 'must not be empty');
    }
    if (!_acceptedEventIds.add(eventId)) {
      return false;
    }
    while (_acceptedEventIds.length > _maxRememberedEventIds) {
      _acceptedEventIds.remove(_acceptedEventIds.first);
    }

    final messenger = _messengerKey.currentState;
    if (messenger == null) {
      if (_pending.length >= _maxPending) {
        _pending.removeAt(0);
      }
      _pending.add(snackBar);
      return true;
    }
    messenger.showSnackBar(snackBar);
    return true;
  }

  /// صورة مختصرة من [showOnce] لرسالة نصية بنفس ألوان/مدد الشاشات.
  bool showMessageOnce({
    required String eventId,
    required String message,
    Color? backgroundColor,
    Duration duration = const Duration(seconds: 4),
    SnackBarAction? action,
    SnackBarBehavior? behavior,
  }) {
    return showOnce(
      eventId: eventId,
      snackBar: SnackBar(
        content: Text(message),
        backgroundColor: backgroundColor,
        duration: duration,
        action: action,
        behavior: behavior,
      ),
    );
  }

  /// رسالة عابرة عبر الجذر بهوية جديدة لكل استدعاء — للشاشات
  /// المالية/الحفظ التي كانت تعرض SnackBar بسياقها فتضيع إن
  /// أُغلقت أثناء `await`. محاولات الحفظ القابلة لإعادة الاستدعاء
  /// تبقى على [showMessageOnce] بهوية مولّدة قبل الحفظ.
  bool showMessage({
    required String scope,
    required String message,
    Color? backgroundColor,
    Duration duration = const Duration(seconds: 4),
    SnackBarAction? action,
    SnackBarBehavior? behavior,
  }) {
    return showMessageOnce(
      eventId: newEventId(scope),
      message: message,
      backgroundColor: backgroundColor,
      duration: duration,
      action: action,
      behavior: behavior,
    );
  }

  /// يعرض الرسائل المنتظرة إن صار الجذر مرتبطاً. يعيد عدد ما عُرض.
  int flushPending() {
    if (_pending.isEmpty) {
      return 0;
    }
    final messenger = _messengerKey.currentState;
    if (messenger == null) {
      return 0;
    }
    final pending = List<SnackBar>.of(_pending);
    _pending.clear();
    pending.forEach(messenger.showSnackBar);
    return pending.length;
  }

  /// جدولة تفريغ الانتظار بعد الإطار الحالي (من `MaterialApp.builder`).
  void scheduleFlush() {
    if (_pending.isEmpty) {
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) => flushPending());
  }

  @visibleForTesting
  bool hasAccepted(String eventId) => _acceptedEventIds.contains(eventId);

  @visibleForTesting
  int get pendingCount => _pending.length;

  @visibleForTesting
  void resetForTesting() {
    _acceptedEventIds.clear();
    _pending.clear();
  }
}

/// التقاط المتنقّل والمسار قبل `await` لإغلاق ما بعد الحفظ بأمان.
///
/// الإغلاق يتم فقط إن بقي المسار الملتقط هو الحالي: إن فُكّت الشاشة
/// أثناء الحفظ فلا مسار يُغلق (وهي مغلقة أصلاً)، وإن دُفع مسار آخر فوقها
/// لا يُغلق المسار الخطأ. إشارة النجاح نفسها تصل عبر
/// [RootSaveNotifications] في الحالتين.
class SaveRouteCapture {
  SaveRouteCapture.of(BuildContext context)
    : navigator = Navigator.of(context),
      route = ModalRoute.of(context);

  final NavigatorState navigator;
  final ModalRoute<dynamic>? route;

  /// يغلق المسار الملتقط إن كان ما يزال الحالي. يعيد هل أُغلق فعلاً.
  bool popIfCurrent() {
    final captured = route;
    if (captured == null || !captured.isCurrent) {
      return false;
    }
    navigator.pop();
    return true;
  }
}
