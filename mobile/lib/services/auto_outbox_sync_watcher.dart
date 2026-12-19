// AutoOutboxSyncWatcher — watches the outbox table and automatically
// triggers pushLocalChanges whenever new entries appear.
//
// Centralized solution: any write to outbox (from any DAO/repository/screen)
// automatically triggers a debounced push. No per-screen sync calls needed.
//
// ✅ Offline-aware: if no internet, skips push and retries when connectivity
//    is restored. Outbox entries remain in 'pending' status until successful
//    push, so no data is lost.
// ✅ Weak-device friendly: uses a single stream subscription (no polling),
//    debounced push (2s), and prevents overlapping pushes.

import 'dart:async';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:drift/drift.dart';

import 'local_db.dart';

import 'package:marina_hotel_mobile/utils/debug_log.dart';

import 'sync_constants.dart';
import 'sync_guard.dart';

class AutoOutboxSyncWatcher {
  AutoOutboxSyncWatcher._();
  static final AutoOutboxSyncWatcher instance = AutoOutboxSyncWatcher._();

  StreamSubscription<int>? _subscription;
  StreamSubscription<List<ConnectivityResult>>? _connectivitySub;
  Timer? _debounceTimer;
  bool _pushing = false;
  bool _started = false;
  bool _isOnline = false;

  /// محاولات فاشلة متتالية — تقود backoff صريحاً (5s→10s→…→5m) بدل
  /// انتظار تغيّر outbox التالي الذي قد لا يأتي أبداً.
  int _consecutiveFailures = 0;

  /// مهلة إعادة المحاولة بعد [failures] فشل متتالٍ: أسّية بسقف 5 دقائق.
  static Duration retryBackoffFor(int failures) {
    if (failures <= 0) return const Duration(seconds: 5);
    final seconds = 5 << (failures - 1).clamp(0, 6);
    return Duration(seconds: seconds > 300 ? 300 : seconds);
  }

  /// The push function — set during app init.
  /// Returns number of records pushed.
  static Future<int> Function()? _pushFn;

  /// Sets the push function (call in main.dart after sync manager init).
  static set pushFunction(Future<int> Function() fn) {
    _pushFn = fn;
  }

  /// ✅ Batch push function — pushes outbox entries in configurable batches.
  /// Prevents huge API calls that can fail on slow connections.
  static Future<int> Function()? _pushFnBatched;
  static set pushFunctionBatched(Future<int> Function() fn) {
    _pushFnBatched = fn;
  }

  /// Starts watching the outbox + connectivity.
  ///
  /// ✅ Code Review Fix (2026-08-06): تحويل لـ async + await connectivity check.
  /// سابقاً، كان `checkConnectivity().then(...)` غير مُنتظر، فلو fire الـ outbox
  /// listener قبل اكتمال الفحص (مثلاً على جهاز بطيء)، الـ first push كان
  /// يُؤجّل لأن `_isOnline = false` افتراضياً. الآن نُنتظر الفحص قبل تسجيل
  /// الـ listeners لضمان أن `_isOnline` صحيح عند أول outbox event.
  ///
  /// التوافق: main.dart يستدعي start() بشكل unawaited (لا ينتظر التهيئة)،
  /// لكن هذا مقبول لأن الـ outbox entries تبقى في حالة 'pending' حتى
  /// يكتمل الفحص (~50ms عادةً). لو فشل الفحص، نُعامل الحالة كـ offline
  /// (آمن: لا push بدون تأكيد الاتصال).
  Future<void> start(AppDatabase db) async {
    if (_started) return;
    _started = true;

    // ✅ Code Review Fix: نُنتظر الفحص قبل تسجيل الـ listeners.
    // هذا يضمن أن `_isOnline` صحيح عند أول outbox event.
    try {
      final results = await Connectivity().checkConnectivity();
      _isOnline = results.any((r) => r != ConnectivityResult.none);
    } catch (e) {
      // فشل الفحص (نادر) — نُعامل كـ offline (آمن)
      _isOnline = false;
      dlog(
        () =>
            '⚠️ AutoSync: initial connectivity check failed: $e '
            '(treating as offline)',
      );
    }

    // 1. Watch connectivity — track online/offline state
    _connectivitySub = Connectivity().onConnectivityChanged.listen((results) {
      final wasOnline = _isOnline;
      _isOnline = results.any((r) => r != ConnectivityResult.none);

      if (_isOnline && !wasOnline) {
        // Just came back online → flush pending outbox
        _consecutiveFailures = 0;
        dlog('🌐 AutoSync: back online → flushing outbox');
        _schedulePush();
      } else if (!_isOnline && wasOnline) {
        dlog('📴 AutoSync: went offline → push paused');
      }
    });

    // 2. Watch outbox table for new pending entries
    // ✅ الآن `_isOnline` صحيح، فلو كان هناك pending entries عند البدء
    // و online، الـ first push سيحدث بشكل صحيح بعد مهلة debounce ثانيتين.
    _subscription = db
        .customSelect(
          'SELECT COUNT(*) AS cnt FROM outbox WHERE processing_status = ?',
          variables: [Variable.withString('pending')],
          readsFrom: {db.outbox},
        )
        .watchSingle()
        .map((row) => row.read<int>('cnt'))
        .listen((count) {
          if (count > 0) {
            _schedulePush();
          }
        });

    dlog(
      '👁️ AutoOutboxSyncWatcher started (offline-aware, '
      'initial online=$_isOnline)',
    );
  }

  void _schedulePush() {
    _debounceTimer?.cancel();
    _debounceTimer = Timer(SyncConstants.outboxDebounceWindow, _doPush);
  }

  void _scheduleRetryAfterContention() {
    if (!_started || !_isOnline) return;
    _debounceTimer?.cancel();
    _debounceTimer = Timer(const Duration(seconds: 5), _doPush);
  }

  /// بعد فشل دفع: إعادة جدولة صريحة بـbackoff أسّي ما دام المراقب
  /// يعمل والجهاز متصلاً — لا اعتماد على تغيّر outbox أو عودة شبكة.
  void _scheduleRetryAfterFailure() {
    if (!_started || !_isOnline) return;
    _consecutiveFailures++;
    final delay = retryBackoffFor(_consecutiveFailures);
    dlog(
      () =>
          '🔁 AutoSync: retry #$_consecutiveFailures in '
          '${delay.inSeconds}s (exponential backoff)',
    );
    _debounceTimer?.cancel();
    _debounceTimer = Timer(delay, _doPush);
  }

  Future<void> _doPush() async {
    // ✅ Offline check: don't attempt push if no internet
    if (!_isOnline) {
      dlog('📴 AutoSync: offline — push deferred (outbox retains entries)');
      return;
    }

    if (_pushing) {
      dlog('⏭️ AutoSync: push already in progress');
      _scheduleRetryAfterContention();
      return;
    }

    // ✅ Wave 5: ownership-safe tryAcquire (with token).
    final token = SyncGuard.tryAcquire(label: 'auto_outbox_push');
    if (token == null) {
      dlog(
        '⏸️ AutoSync skipped — another sync active (${SyncGuard.activeLabel})',
      );
      _scheduleRetryAfterContention();
      return;
    }

    _pushing = true;
    try {
      // ✅ يُفضّل الدفع المُجمّع (دفعات أصغر تمنع طلبات API ضخمة تفشل
      // على الاتصالات البطيئة)، مع الرجوع إلى الدفع العادي إن لم يُضبط.
      final fn = _pushFnBatched ?? _pushFn;
      if (fn == null) return;
      final result = await fn();
      if (result > 0) {
        _consecutiveFailures = 0;
        dlog(() => '📤 AutoSync: pushed $result changes');
      } else if (result < 0) {
        // pushLocalChanges يعيد -1 عند فشل sync() — فشل صريح لا نجاح
        // صفري، فيُعاد بجدولة backoff بدل انتظار تغيّر قادم.
        dlog('⚠️ AutoSync push failed (result=$result)');
        _scheduleRetryAfterFailure();
      }
    } catch (e) {
      dlog(() => '⚠️ AutoSync push error: $e');
      _scheduleRetryAfterFailure();
    } finally {
      _pushing = false;
      SyncGuard.release(token);
    }
  }

  /// Manually triggers a push (e.g., from a sync button).
  /// لا يأخذ القفل هنا؛ [_doPush] هو المالك الوحيد ويحرره في finally.
  Future<void> pushNow() async {
    _debounceTimer?.cancel();
    await _doPush();
  }

  /// Whether the device is currently online.
  bool get isOnline => _isOnline;

  /// Whether a push is currently in progress.
  bool get isPushing => _pushing;

  void stop() {
    _subscription?.cancel();
    _connectivitySub?.cancel();
    _debounceTimer?.cancel();
    _started = false;
  }

  /// إغلاق الموارد (alias لـ [stop]) — متوافق مع نمط dispose() في Flutter.
  void dispose() => stop();

  bool get isRunning => _started;
}
