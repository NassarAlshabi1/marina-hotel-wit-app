// ignore_for_file: use_build_context_synchronously
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../providers/appwrite_providers.dart';
import '../providers/repository_providers.dart';
import '../services/appwrite_health_checker.dart';
import '../services/appwrite_sync_manager.dart';
import '../services/daos/outbox_dao.dart';
import '../services/daos/sync_log_dao.dart';
import '../services/auto_outbox_sync_watcher.dart';
// ✅ Wave 5 (2026-08-12): secondary_sync_provider.dart و secondary_sync_manager.dart
// أُزيلا بالكامل — Appwrite primary هو authority الوحيد.
import '../services/sync/sync_gate.dart';
import '../services/sync_guard.dart';
import '../utils/loading_snackbar.dart';
import 'package:marina_hotel_mobile/utils/debug_log.dart';

part 'dashboard_sync_button_actions.dart';

class DashboardSyncButton extends ConsumerStatefulWidget {
  const DashboardSyncButton({super.key});

  @override
  ConsumerState<DashboardSyncButton> createState() =>
      _DashboardSyncButtonState();
}

class _DashboardSyncButtonState extends ConsumerState<DashboardSyncButton>
    with TickerProviderStateMixin, DashboardSyncButtonActions {
  bool _isPulling = false;
  bool _isPushing = false;
  bool _waitingToPush = false;
  bool _appwriteEnabled = true;
  Timer? _pendingChangesTimer;
  Timer? _autoPushTimer;
  StreamSubscription<int>? _pendingChangesSubscription;
  late AnimationController _pullAnimationController;
  late AnimationController _pushAnimationController;
  int _pendingChangesCount = 0;
  DateTime? _lastSyncTime;
  bool _autoPushAttempted = false;

  @override
  void initState() {
    super.initState();
    _pullAnimationController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1200),
    );
    _pushAnimationController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1200),
    );

    _loadAppwriteEnabled();
    _watchPendingChangesCount();

    // إعدادات التفعيل محلية؛ يُعاد فحصها دوريًا. عداد Outbox نفسه يعتمد
    // على Stream تفاعلي كي تتغير حالة الزر فور تسليم آخر سجل.
    _pendingChangesTimer = Timer.periodic(const Duration(seconds: 15), (_) {
      if (mounted && !_isPulling && !_isPushing) {
        _loadAppwriteEnabled();
      }
    });
  }

  @override
  void dispose() {
    _pendingChangesTimer?.cancel();
    _autoPushTimer?.cancel();
    _pendingChangesSubscription?.cancel();
    _pullAnimationController.dispose();
    _pushAnimationController.dispose();
    super.dispose();
  }

  Future<void> _loadPendingChangesCount() async {
    try {
      final db = ref.read(databaseProvider);
      final outboxDao = OutboxDao(db);
      // ✅ إصلاح فقدان التغييرات العالقة: نحسب كل السجلات غير المُسلّمة
      // للرئيسي (pending + processing عالقة + failed) وليس 'pending' فقط.
      // السبب: عند انقطاع الرفع (إنترنت بطيء / إغلاق التطبيق) تبقى السجلات
      // عالقة في 'processing' وتختفي من countPendingPushable → تظهر 0 →
      // يظنّ المستخدم أن الرفع نجح. countUndeliveredToPrimary يُبقيها مرئية
      // ويُبقي زر الرفع مُفعّلاً لإعادة المحاولة.
      final count = await outboxDao.countUndeliveredToPrimary(
        sources: const ['local'],
      );
      if (mounted) {
        setState(() {
          _pendingChangesCount = count;
        });
      }
    } catch (e) {
      dlog(() => '❌ خطأ في تحميل عدد التغييرات المعلقة: $e');
    }
  }

  void _watchPendingChangesCount() {
    try {
      final outboxDao = OutboxDao(ref.read(databaseProvider));
      _pendingChangesSubscription = outboxDao
          .watchUndeliveredToPrimaryCount(sources: const ['local'])
          .listen(
            (count) {
              if (!mounted || count == _pendingChangesCount) return;
              setState(() => _pendingChangesCount = count);
              if (count == 0) {
                _autoPushTimer?.cancel();
                _autoPushTimer = null;
                _autoPushAttempted = false;
              } else {
                _scheduleAutoPush();
              }
            },
            onError: (Object error, StackTrace stackTrace) {
              dlog(() => '❌ خطأ في مراقبة سجلات Outbox: $error');
            },
          );
    } catch (e) {
      dlog(() => '❌ تعذر بدء مراقبة سجلات Outbox: $e');
    }
  }

  void _scheduleAutoPush() {
    if (_pendingChangesCount == 0 ||
        _autoPushAttempted ||
        _autoPushTimer != null) {
      return;
    }
    _autoPushTimer = Timer(const Duration(seconds: 2), () {
      _autoPushTimer = null;
      unawaited(_autoPushPendingChanges());
    });
  }

  Future<void> _autoPushPendingChanges() async {
    if (!mounted || _pendingChangesCount == 0 || _isPushing || _waitingToPush) {
      return;
    }

    final enabled = await _isAppwriteSyncEnabled();
    if (!mounted || !enabled) return;

    _autoPushAttempted = true;
    setState(() => _isPushing = true);
    unawaited(_pushAnimationController.repeat());
    try {
      // نفس مسار الرفع المركزي، مع الإبقاء على زر الرفع اليدوي لإعادة
      // المحاولة أو الرفع عند الطلب.
      await AutoOutboxSyncWatcher.instance.pushNow();
      await _loadPendingChangesCount();
    } catch (e) {
      dlog(() => '⚠️ فشل الرفع التلقائي من Dashboard: $e');
    } finally {
      _safeStopAnimation(_pushAnimationController);
      if (mounted) {
        setState(() => _isPushing = false);
      }
    }
  }

  Future<bool> _isAppwriteSyncEnabled() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool('appwrite_sync_enabled') ?? true;
  }

  Future<void> _loadAppwriteEnabled() async {
    try {
      final enabled = await _isAppwriteSyncEnabled();
      final wasEnabled = _appwriteEnabled;
      if (mounted) {
        setState(() => _appwriteEnabled = enabled);
      } else {
        _appwriteEnabled = enabled;
      }
      if (enabled && !wasEnabled && _pendingChangesCount > 0) {
        _scheduleAutoPush();
      }
    } catch (e) {
      dlog(() => '❌ خطأ في تحميل حالة Appwrite: $e');
      // في حالة الخطأ — نفترض مفعّل (احتياطي)
      if (mounted) {
        setState(() => _appwriteEnabled = true);
      } else {
        _appwriteEnabled = true;
      }
    }
  }

  /// سحب التغييرات من Appwrite (Pull فقط - بدون دفع)
  ///
  /// ✅ P3-5 (Global SyncGate): العملية بالكامل محاطة بـ runGuarded —
  /// إذا كانت أي عملية مزامنة أخرى جارية من أي مصدر (زر، سحب تلقائي،
  /// مؤقّت)، يُرفض الدخول فوراً ويُظهر إشعار للمستخدم.
  Future<void> _pullChanges(BuildContext context) async {
    final executed = await SyncGate.instance.runGuardedVoid(
      operation: 'pull',
      source: 'dashboard_button',
      task: () => _pullChangesInner(context),
    );
    if (!executed && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Row(
            children: [
              const Icon(Icons.lock_clock, color: Colors.white),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  '⏳ المزامنة مشغولة حالياً بعملية أخرى '
                  '(${SyncGate.instance.state.operation ?? "?"})',
                ),
              ),
            ],
          ),
          backgroundColor: Colors.blueGrey,
          duration: const Duration(seconds: 2),
        ),
      );
    }
  }

  Future<void> _pullChangesInner(BuildContext context) async {
    final stopwatch = Stopwatch()..start();
    final syncId = 'pull_${DateTime.now().millisecondsSinceEpoch}';
    String? deviceId;
    try {
      deviceId = await _getDeviceId();
    } catch (e) {
      deviceId = 'unknown';
    }

    // ✅ P1-2 fix: ضبط العلم متزامناً فوراً قبل أي await لمنع إعادة الدخول
    // (محلياً داخل هذا الـ widget — البوّابة العامة تحمي عبر المصادر)
    if (_isPulling) {
      return;
    }

    // سياسة Offline-first: السحب اليدوي غير متاح ما دامت تغييرات محلية
    // غير مُسلّمة موجودة في Outbox. يُرفع المستخدم التغييرات أولاً ثم يعيد
    // طلب السحب بعد تأكيد تفريغ الصف؛ لا يوجد خيار «سحب فقط» لتجنب دهسها.
    if (_pendingChangesCount > 0) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            '⬆️ يجب رفع $_pendingChangesCount تغييراً محلياً قبل سحب البيانات',
          ),
          backgroundColor: Colors.orange,
          action: SnackBarAction(
            label: 'رفع الآن',
            textColor: Colors.white,
            onPressed: () => _pushChanges(context),
          ),
        ),
      );
      return;
    }

    _isPulling = true;
    if (mounted) {
      setState(() {});
    }

    // ✅ P1-1 fix: كل الفحوص تتم قبل كتابة سجل in_progress
    // لا نكتم في_progress إلا بعد اجتياز كل فحوص ما-قبل-البدء
    // ✅ معرّف قبل try ليكون متاحاً في catch
    LoadingSnackBar? loading;

    try {
      final appwriteEnabled = await _isAppwriteSyncEnabled();
      if (!appwriteEnabled) {
        _isPulling = false;
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text(
                'مزامنة Appwrite معطلة - يرجى تفعيلها من الإعدادات',
              ),
              backgroundColor: Colors.orange,
            ),
          );
        }
        return;
      }

      await ref.read(connectionStatusProvider.notifier).checkConnection();
      final appwriteConnected = ref.read(connectionStatusProvider).isConnected;

      if (!appwriteConnected) {
        _isPulling = false;
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('لا يوجد اتصال بـ Appwrite'),
              backgroundColor: Colors.red,
            ),
          );
        }
        return;
      }

      // ✅ الآن بعد اجتياز كل الفحوص — نكتب سجل in_progress
      final db = ref.read(databaseProvider);
      final syncLogDao = SyncLogDao(db);
      await syncLogDao.logSync(
        syncId: syncId,
        direction: 'pull',
        deviceId: deviceId,
        target: 'Appwrite',
        status: 'in_progress',
      );

      unawaited(_pullAnimationController.repeat());

      // ✅ إشعار تحميل قابل للإغلاق برمجياً
      if (mounted) {
        loading = LoadingSnackBar.show(
          context,
          message: '⬇️ جاري سحب التغييرات من السيرفر...',
        );
      }

      final appwriteSyncManager = ref.read(appwriteSyncManagerProvider);
      // زر التحديث اليدوي يسحب فوراً — المحرك الموحد يضبط اتساع السحب عبر
      // checkpoints لكل مجموعة؛ منع التوازي عبر SyncGate أعلاه وبقية
      // الحمايات داخل sync() سارية (Outbox / SyncLocks / الاتصال).
      final pullResult = await appwriteSyncManager.sync(
        push: false,
        pull: true,
      );
      final pulledCount = pullResult.recordsPulled;

      // ✅ إغلاق إشعار التحميل فور انتهاء المزامنة
      loading?.close();

      // ✅ (2026-11-02) إصلاح «النجاح الكاذب» في زر السحب: كان الزر يعرض
      // «تم سحب التغييرات بنجاح» دائماً حتى لو حُجب السحب كلياً (Outbox
      // غير مُسلَّم والعداد المحلي متأخر) أو فشلت مجموعات بعينها مثل
      // bookings — فيظن المستخدم أن الحجوزات وصلت وهي لم تُسحب أصلاً.
      // الآن كل حالة تُعرض بصدق وتُسجَّل في sync_logs بمستوى مطابق.
      final wasBlocked =
          pullResult.status == SyncStatus.idle &&
          pullResult.errorMessage != null;
      final wasPartial = pullResult.hasPullFailures;

      // ✅ تسجيل العملية بمستوى يعكس النتيجة الفعلية (لا «success» أعمى)
      stopwatch.stop();
      await syncLogDao.logSync(
        syncId: syncId,
        direction: 'pull',
        deviceId: deviceId,
        target: 'Appwrite',
        status: wasBlocked ? 'blocked' : (wasPartial ? 'partial' : 'success'),
        recordsPulled: pulledCount,
        errorMessage: wasBlocked
            ? pullResult.errorMessage
            : (wasPartial
                  ? 'failed collections: ${pullResult.failedCollections.join(", ")}'
                  : null),
        durationMs: stopwatch.elapsedMilliseconds,
      );

      if (mounted) {
        setState(() {
          _lastSyncTime = DateTime.now();
        });
        // ✅ إغلاق إشعار "جاري" فوراً قبل إظهار النتيجة
        loading?.close();

        if (wasBlocked) {
          // سياسة Offline-first: السحب مرفوض فوق تغييرات محلية لم تُسلّم —
          // نفس رسالة الإجراء الوقائي أعلاه مع خيار الرفع المباشر.
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Row(
                children: [
                  const Icon(Icons.cloud_upload, color: Colors.white),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      pullResult.errorMessage ??
                          '⏸️ حُجب السحب — توجد تغييرات محلية لم تُرفع بعد',
                    ),
                  ),
                ],
              ),
              backgroundColor: Colors.orange,
              action: SnackBarAction(
                label: 'رفع الآن',
                textColor: Colors.white,
                onPressed: () => _pushChanges(context),
              ),
              duration: const Duration(seconds: 5),
            ),
          );
        } else if (wasPartial) {
          // سحب جزئي: مجموعات فشلت (مثل bookings) وستُعاد محاولتها
          // تلقائياً في الدورة التالية — مؤشراتها لم تتقدم.
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Row(
                    children: [
                      Icon(Icons.warning_amber_rounded, color: Colors.white),
                      SizedBox(width: 8),
                      Text(
                        '⚠️ سحب جزئي — بعض البيانات لم تصل',
                        style: TextStyle(fontWeight: FontWeight.bold),
                      ),
                    ],
                  ),
                  const SizedBox(height: 4),
                  Text(
                    'فشل سحب: ${pullResult.failedCollections.join("، ")}\n'
                    '⬇️ استُلِم: $pulledCount سجل — '
                    'ستُعاد المجموعات الفاشلة تلقائياً',
                    style: const TextStyle(fontSize: 12),
                  ),
                ],
              ),
              backgroundColor: Colors.orange,
              duration: const Duration(seconds: 5),
            ),
          );
        } else {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Row(
                    children: [
                      Icon(Icons.cloud_done, color: Colors.white),
                      SizedBox(width: 8),
                      Text(
                        '✅ تم سحب التغييرات بنجاح!',
                        style: TextStyle(fontWeight: FontWeight.bold),
                      ),
                    ],
                  ),
                  const SizedBox(height: 4),
                  Text(
                    '⬇️ استُلِم: $pulledCount سجل',
                    style: const TextStyle(fontSize: 12),
                  ),
                ],
              ),
              backgroundColor: Colors.green,
              duration: const Duration(seconds: 3),
            ),
          );
        }
      }
    } catch (e) {
      dlog(() => '❌ خطأ في سحب التغييرات: $e');

      // ✅ إغلاق إشعار "جاري" فوراً عند الفشل
      loading?.close();

      // ✅ تسجيل فشل العملية
      stopwatch.stop();
      try {
        final db = ref.read(databaseProvider);
        final syncLogDao = SyncLogDao(db);
        await syncLogDao.logSync(
          syncId: syncId,
          direction: 'pull',
          deviceId: deviceId,
          target: 'Appwrite',
          status: 'failed',
          errorMessage: e.toString(),
          durationMs: stopwatch.elapsedMilliseconds,
        );
      } catch (_) {}

      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Row(
              children: [
                const Icon(Icons.error_outline, color: Colors.white),
                const SizedBox(width: 8),
                Expanded(child: Text('تعذر سحب التغييرات: $e')),
              ],
            ),
            backgroundColor: Colors.red,
          ),
        );
      }
    } finally {
      // ✅ FIX: قد يكون الـ controller قد تم dispose أثناء await
      // (مثلاً إذا غادر المستخدم الشاشة). استدعاء .stop() على controller
      // مُدمَّر يُطلق "Null check operator used on a null value" لأن
      // _ticker الداخلي يصبح null بعد dispose.
      _safeStopAnimation(_pullAnimationController);
      if (mounted) {
        setState(() => _isPulling = false);
      }
    }
  }

  /// ✅ إيقاف وإعادة ضبط AnimationController بشكل آمن ضد Dispose.
  ///
  /// بعد dispose()، الـ controller الداخلي _ticker يصبح null، واستدعاء
  /// stop()/reset() يُطلق NullCheckOperatorException. نلتفّ حول ذلك
  /// بـ try-catch + فحص mounted.
  void _safeStopAnimation(AnimationController controller) {
    if (!mounted) return;
    try {
      controller.stop();
      controller.reset();
    } catch (_) {
      // الـ controller تم dispose — تجاهل
    }
  }

  /// رفع التغييرات المحلية (Push فقط)
  ///
  /// ✅ P3-5 (Global SyncGate): العملية بالكامل محاطة بـ runGuarded.
  Future<void> _pushChanges(BuildContext context) async {
    if (_isPushing || _waitingToPush) return;

    _autoPushTimer?.cancel();
    _autoPushTimer = null;
    _autoPushAttempted = true;
    _waitingToPush = true;
    if (mounted) setState(() {});

    try {
      while (mounted) {
        // الرفع التلقائي يستخدم SyncGuard، والسحب/المزامنة اليدوية تستخدم
        // SyncGate. لا نسقط طلب المستخدم بمهلة ثابتة؛ كما أن canStart يفحص
        // القفل المنتهي ويحرره، بخلاف isActive الذي قد يبقي الزر منتظراً إلى
        // أن تنتهي مهلة الانتظار قبل أن تبدأ المحاولة الفعلية. نحجز القفل
        // ذرياً قبل دخول SyncGate لتفادي بدء الرفع التلقائي بالتوازي.
        if (SyncGate.instance.isBusy) {
          await Future<void>.delayed(const Duration(milliseconds: 250));
          continue;
        }

        final syncToken = SyncGuard.tryAcquire(label: 'dashboard_manual_push');
        if (syncToken == null) {
          await Future<void>.delayed(const Duration(milliseconds: 250));
          continue;
        }

        try {
          final executed = await SyncGate.instance.runGuardedVoid(
            operation: 'push',
            source: 'dashboard_button',
            task: () => _pushChangesInner(context),
          );
          if (executed) return;
        } finally {
          SyncGuard.release(syncToken);
        }

        // قد يدخل مسار مزامنة آخر بين فحص الحالة واكتساب البوابة.
        await Future<void>.delayed(const Duration(milliseconds: 250));
      }
    } catch (e, stackTrace) {
      dlog(() => '❌ تعذر بدء الرفع اليدوي من Dashboard: $e\n$stackTrace');
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('تعذر بدء الرفع اليدوي. حاول مرة أخرى.'),
            backgroundColor: Colors.red,
          ),
        );
      }
    } finally {
      _waitingToPush = false;
      if (mounted) {
        setState(() {
          _isPushing = false;
        });
      }
    }
  }

  Future<void> _pushChangesInner(BuildContext context) async {
    if (_isPushing) return;
    _isPushing = true;
    _waitingToPush = false;
    if (mounted) {
      setState(() {});
    }

    final stopwatch = Stopwatch()..start();
    final syncId = 'push_${DateTime.now().millisecondsSinceEpoch}';
    String? deviceId;
    try {
      deviceId = await _getDeviceId();
    } catch (e) {
      deviceId = 'unknown';
    }

    // ✅ P1-1 fix: كل الفحوص قبل كتابة سجل in_progress
    // لا نعتمد على العداد الدوري (يُحدَّث كل 15 ثانية) عند الضغط اليدوي؛
    // قد يكون قديمًا بينما التغيير دخل للتو إلى Outbox أو رفعه التلقائي للتو.
    final freshPendingCount = await OutboxDao(
      ref.read(databaseProvider),
    ).countUndeliveredToPrimary(sources: const ['local']);
    if (mounted) {
      setState(() => _pendingChangesCount = freshPendingCount);
    }
    if (freshPendingCount == 0) {
      if (mounted) {
        setState(() => _isPushing = false);
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Row(
              children: [
                Icon(Icons.check_circle_outline, color: Colors.white),
                SizedBox(width: 8),
                Text('✅ لا توجد تغييرات جديدة للرفع'),
              ],
            ),
            backgroundColor: Colors.green,
            duration: Duration(seconds: 2),
          ),
        );
      }
      return;
    }

    // ✅ P1-1 fix موسّع (طابق مسار السحب): كل الفحوص قبل كتابة سجل
    // in_progress — لتفادي سجلات عالقة في in_progress عند المرتجعات المبكرة.
    final appwriteEnabled = await _isAppwriteSyncEnabled();
    if (!appwriteEnabled) {
      if (mounted) {
        setState(() => _isPushing = false);
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Row(
              children: [
                Icon(Icons.info_outline, color: Colors.white),
                SizedBox(width: 8),
                Expanded(
                  child: Text(
                    'ℹ️ مزامنة Appwrite معطلة - يرجى تفعيلها من الإعدادات',
                  ),
                ),
              ],
            ),
            backgroundColor: Colors.orange,
            duration: Duration(seconds: 3),
          ),
        );
      }
      return;
    }

    await ref.read(connectionStatusProvider.notifier).checkConnection();
    final appwriteConnected = ref.read(connectionStatusProvider).isConnected;
    if (!appwriteConnected) {
      if (mounted) {
        setState(() => _isPushing = false);
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Row(
              children: [
                Icon(Icons.cloud_off, color: Colors.white),
                SizedBox(width: 8),
                Expanded(child: Text('لا يوجد اتصال بـ Appwrite')),
              ],
            ),
            backgroundColor: Colors.red,
            duration: Duration(seconds: 3),
          ),
        );
      }
      return;
    }

    // ✅ الآن بعد اجتياز كل الفحوص — نكتب سجل in_progress
    final db = ref.read(databaseProvider);
    final syncLogDao = SyncLogDao(db);
    await syncLogDao.logSync(
      syncId: syncId,
      direction: 'push',
      deviceId: deviceId,
      target: 'Appwrite',
      status: 'in_progress',
    );

    unawaited(_pushAnimationController.repeat());
    // _isPushing ضُبط بالفعل في الأعلى (P1-2 fix)

    // ✅ إشعار تحميل قابل للإغلاق برمجياً
    LoadingSnackBar? pushLoading;
    if (mounted) {
      pushLoading = LoadingSnackBar.show(
        context,
        message: '⬆️ جاري رفع التغييرات إلى Appwrite...',
      );
    }

    try {
      // ✅ Sync Simplification: Appwrite هو الوجهة الوحيدة (secondary sync
      // مُعطّل بالكامل) — حُذف رفع Google Drive من زر «رفع التغييرات».
      final appwriteSyncManager = ref.read(appwriteSyncManagerProvider);

      // ✅ P1-3 موسّع: pushLocalChanges تُرجع -1 عند الفشل الحقيقي
      // (فشل sync() أو استثناء) — لا نعرض «نجاح» كاذماً عند بقاء Outbox ممتلئاً.
      final pushedCount = await appwriteSyncManager.pushLocalChanges(
        retryProcessingImmediately: true,
      );
      await _loadPendingChangesCount();

      final remaining = _pendingChangesCount;
      final bool failed = pushedCount < 0;
      final bool partial = !failed && remaining > 0;

      stopwatch.stop();
      await syncLogDao.logSync(
        syncId: syncId,
        direction: 'push',
        deviceId: deviceId,
        target: 'Appwrite',
        status: failed ? 'failed' : (partial ? 'partial' : 'success'),
        recordsPushed: pushedCount > 0 ? pushedCount : 0,
        durationMs: stopwatch.elapsedMilliseconds,
        errorMessage: failed
            ? 'تعذر إتمام sync() — راجع الاتصال وحالة المزامنة'
            : null,
      );

      if (mounted) {
        setState(() {
          _lastSyncTime = DateTime.now();
        });

        // ✅ إغلاق إشعار "جاري الرفع" فوراً قبل إظهار النتيجة
        pushLoading?.close();
        if (failed) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: const Row(
                children: [
                  Icon(Icons.error_outline, color: Colors.white),
                  SizedBox(width: 8),
                  Expanded(child: Text('❌ فشل رفع التغييرات')),
                ],
              ),
              backgroundColor: Colors.red,
              action: SnackBarAction(
                label: 'إعادة',
                textColor: Colors.white,
                onPressed: () => _pushChanges(context),
              ),
            ),
          );
        } else if (partial) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Row(
                    children: [
                      Icon(Icons.warning, color: Colors.white),
                      SizedBox(width: 8),
                      Text('⚠️ رُفع جزء من التغييرات'),
                    ],
                  ),
                  const SizedBox(height: 4),
                  Text(
                    '⬆️ أُرسل: ${pushedCount > 0 ? pushedCount : 0}',
                    style: const TextStyle(fontSize: 12),
                  ),
                  Text(
                    '⏳ بقي معلقاً في Outbox: $remaining',
                    style: const TextStyle(fontSize: 12),
                  ),
                ],
              ),
              backgroundColor: Colors.orange,
              action: SnackBarAction(
                label: 'إعادة',
                textColor: Colors.white,
                onPressed: () => _pushChanges(context),
              ),
            ),
          );
        } else {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Row(
                    children: [
                      Icon(Icons.cloud_done, color: Colors.white),
                      SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          '✅ تم رفع التغييرات بنجاح!',
                          style: TextStyle(fontWeight: FontWeight.bold),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 4),
                  Text(
                    '⬆️ أُرسل: ${pushedCount > 0 ? pushedCount : 0} عبر Appwrite',
                    style: const TextStyle(fontSize: 12),
                  ),
                ],
              ),
              backgroundColor: Colors.green,
            ),
          );
        }
      }
    } catch (e) {
      dlog(() => '❌ فشل رفع التغييرات: $e');

      // ✅ P2 fix: إغلاق إشعار "جاري الرفع" عند الفشل العام أيضاً —
      // وإلا يبقى معروضاً 10 دقائق (LoadingSnackBar غير قابل للسحب)
      // ويطاب طابور snackbar الخطأ.
      pushLoading?.close();

      // ✅ تسجيل فشل العملية
      stopwatch.stop();
      await syncLogDao.logSync(
        syncId: syncId,
        direction: 'push',
        deviceId: deviceId,
        target: 'Appwrite',
        status: 'failed',
        errorMessage: e.toString(),
        durationMs: stopwatch.elapsedMilliseconds,
      );

      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: const Row(
              children: [
                Icon(Icons.error_outline, color: Colors.white),
                SizedBox(width: 8),
                Expanded(
                  child: Text(
                    'تعذر رفع التغييرات. تحقق من الاتصال وبيانات الدخول',
                  ),
                ),
              ],
            ),
            backgroundColor: Colors.red,
            action: SnackBarAction(
              label: 'إعادة',
              textColor: Colors.white,
              onPressed: () => _pushChanges(context),
            ),
          ),
        );
      }
    } finally {
      // ✅ FIX: قد يكون الـ controller قد تم dispose أثناء await
      // (مثلاً إذا غادر المستخدم الشاشة أو ضغط back أثناء المزامنة).
      // استدعاء .stop() على controller مُدمَّر يُطلق
      // "Null check operator used on a null value" (animation_controller.dart:899)
      // لأن _ticker الداخلي يصبح null بعد dispose.
      _safeStopAnimation(_pushAnimationController);
      if (mounted) {
        setState(() => _isPushing = false);
      }
    }
  }

  /// ✅ P2-6 fix: الحصول على معرف الجهاز — يطابق المعرف الذي يستخدمه الـ sync.
  ///
  /// قبل الإصلاح: كانت هذه الدالة تولّد `device_<timestamp>` وتخزّنه تحت
  /// مفتاح `device_id` — وهو مفتاح مختلف عن `appwrite_device_id` الذي
  /// يستخدمه `AppwriteSyncManager`. النتيجة: سجلات sync_log تحمل deviceId
  /// مختلف عن deviceId الفعلي المستخدم في vector clocks و payload الرفع.
  ///
  /// بعد الإصلاح: نقرأ من المصدر الموثوق `appwriteSyncManager.currentDeviceId`
  /// (الذي يُحمَّل من `appwrite_device_id` SharedPreferences). إذا لم يكن
  /// مسجّلاً بعد (نادراً، فقط قبل أول sync)، نقرأ المفتاح مباشرة كـ fallback،
  /// ثم 'unknown_device' كحل أخير.
  Future<String> _getDeviceId() async {
    try {
      // 1) المصدر الموثوق: AppwriteSyncManager (يُحدَّث عند registerDevice)
      final appwriteSyncManager = ref.read(appwriteSyncManagerProvider);
      final canonical = appwriteSyncManager.currentDeviceId;
      if (canonical != null && canonical.isNotEmpty) {
        return canonical;
      }

      // 2) Fallback: اقرأ نفس المفتاح مباشرة من SharedPreferences
      final prefs = await SharedPreferences.getInstance();
      final stored = prefs.getString('appwrite_device_id');
      if (stored != null && stored.isNotEmpty) {
        return stored;
      }

      // 3) لم يُسجَّل الجهاز بعد — لا نولّد معرفاً وهمياً جديداً
      //    (ذلك يخلق تعارضاً مع sync). نُرجع قيمة محايدة.
      return 'unknown_device';
    } catch (e) {
      return 'unknown_device';
    }
  }

  String _formatLastSyncTime(DateTime? lastSync) {
    if (lastSync == null) {
      return '';
    }

    final now = DateTime.now();
    final difference = now.difference(lastSync);

    if (difference.inSeconds < 60) {
      return 'منذ ${difference.inSeconds} ثانية';
    } else if (difference.inMinutes < 60) {
      return 'منذ ${difference.inMinutes} دقيقة';
    } else if (difference.inHours < 24) {
      return 'منذ ${difference.inHours} ساعة';
    } else {
      return 'منذ ${difference.inDays} يوم';
    }
  }

  // ✅ تحسين: إضافة معامل pendingCount لعرض عدد التغييرات
  Widget _buildPullButton(
    bool hasRemoteChanges,
    int pendingCount,
    bool gateBusy,
  ) {
    // سياسة Offline-first: لا نسمح بالسحب اليدوي قبل تسليم كل تغييرات
    // Outbox المحلية إلى Appwrite. يبقى زر الرفع متاحاً لتفريغ الصف أولاً.
    final bool pullEnabled =
        _appwriteEnabled &&
        pendingCount == 0 &&
        !_isPulling &&
        !_isPushing &&
        !gateBusy;

    Color buttonColor;
    IconData buttonIcon;
    String buttonText;

    if (_isPulling) {
      buttonColor = Colors.blue;
      buttonIcon = Icons.cloud_download;
      buttonText = 'جاري السحب...';
    } else if (hasRemoteChanges) {
      buttonColor = Colors.blue;
      buttonIcon = Icons.cloud_download;
      buttonText = 'سحب التغييرات';
    } else {
      buttonColor = Colors.blue;
      buttonIcon = Icons.cloud_download;
      buttonText = 'سحب التغييرات';
    }

    return Tooltip(
      message: pendingCount > 0
          ? 'السحب معطّل حتى رفع $pendingCount تغييراً محلياً'
          : hasRemoteChanges
          ? 'يوجد تحديث من السيرفر — اضغط للسحب'
          : 'اضغط لسحب التغييرات من السيرفر',
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          AnimatedContainer(
            duration: const Duration(milliseconds: 300),
            decoration: BoxDecoration(
              gradient: LinearGradient(
                colors: [buttonColor.withValues(alpha: 0.85), buttonColor],
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
              ),
              borderRadius: BorderRadius.circular(10),
              boxShadow: [
                BoxShadow(
                  color: buttonColor.withValues(alpha: pullEnabled ? 0.4 : 0.1),
                  blurRadius: pullEnabled ? 8 : 4,
                  offset: const Offset(0, 2),
                ),
              ],
            ),
            child: Material(
              color: Colors.transparent,
              child: InkWell(
                borderRadius: BorderRadius.circular(10),
                onTap: pullEnabled ? () => _pullChanges(context) : null,
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 6,
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (_isPulling)
                        RotationTransition(
                          turns: _pullAnimationController,
                          child: Icon(
                            buttonIcon,
                            size: 14,
                            color: Colors.white,
                          ),
                        )
                      else
                        Icon(buttonIcon, size: 14, color: Colors.white),
                      const SizedBox(width: 6),
                      Text(
                        buttonText,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 11,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
          // ✅ تحسين: Badge يعرض عدد التغييرات المعلقة من السيرفر
          if (hasRemoteChanges && !_isPulling && pendingCount > 0)
            Positioned(
              top: -6,
              right: -6,
              child: Container(
                padding: const EdgeInsets.all(5),
                decoration: BoxDecoration(
                  color: Colors.blue,
                  shape: BoxShape.circle,
                  border: Border.all(color: Colors.white, width: 2),
                  boxShadow: [
                    BoxShadow(
                      color: Colors.blue.withValues(alpha: 0.5),
                      blurRadius: 4,
                    ),
                  ],
                ),
                constraints: const BoxConstraints(minWidth: 24, minHeight: 24),
                child: Center(
                  child: Text(
                    pendingCount > 99 ? '99+' : '$pendingCount',
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 10,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildPushButton(bool hasChanges) {
    final bool pushEnabled =
        _appwriteEnabled &&
        hasChanges &&
        !_isPulling &&
        !_isPushing &&
        !_waitingToPush;

    Color buttonColor;
    IconData buttonIcon;
    String buttonText;

    if (_isPushing) {
      buttonColor = Colors.purple;
      buttonIcon = Icons.cloud_upload;
      buttonText = 'جاري الرفع...';
    } else if (_waitingToPush) {
      buttonColor = Colors.blueGrey;
      buttonIcon = Icons.sync;
      buttonText = 'بانتظار المزامنة...';
    } else if (hasChanges) {
      buttonColor = Colors.purple;
      buttonIcon = Icons.cloud_upload;
      buttonText = 'رفع التغييرات';
    } else {
      buttonColor = Colors.grey;
      buttonIcon = Icons.cloud_done;
      buttonText = 'محدّث';
    }

    return Tooltip(
      message: _waitingToPush
          ? 'سيبدأ الرفع بعد انتهاء المزامنة الجارية'
          : hasChanges
          ? 'اضغط لرفع $_pendingChangesCount تغيير إلى السحابة'
          : 'لا توجد سجلات معلقة في Outbox',
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          AnimatedContainer(
            duration: const Duration(milliseconds: 300),
            decoration: BoxDecoration(
              gradient: LinearGradient(
                colors: [buttonColor.withValues(alpha: 0.85), buttonColor],
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
              ),
              borderRadius: BorderRadius.circular(10),
              boxShadow: [
                BoxShadow(
                  color: buttonColor.withValues(alpha: pushEnabled ? 0.4 : 0.1),
                  blurRadius: pushEnabled ? 8 : 4,
                  offset: const Offset(0, 2),
                ),
              ],
            ),
            child: Material(
              color: Colors.transparent,
              child: InkWell(
                borderRadius: BorderRadius.circular(10),
                onTap: pushEnabled ? () => _pushChanges(context) : null,
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 6,
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (_isPushing)
                        RotationTransition(
                          turns: _pushAnimationController,
                          child: Icon(
                            buttonIcon,
                            size: 14,
                            color: Colors.white,
                          ),
                        )
                      else
                        Icon(buttonIcon, size: 14, color: Colors.white),
                      const SizedBox(width: 6),
                      Text(
                        buttonText,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 11,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
          // Badge يظهر عدد التغييرات المعلقة
          if (hasChanges && !_isPushing)
            Positioned(
              top: -6,
              right: -6,
              child: Container(
                padding: const EdgeInsets.all(5),
                decoration: BoxDecoration(
                  color: Colors.red,
                  shape: BoxShape.circle,
                  border: Border.all(color: Colors.white, width: 2),
                  boxShadow: [
                    BoxShadow(
                      color: Colors.red.withValues(alpha: 0.5),
                      blurRadius: 4,
                    ),
                  ],
                ),
                constraints: const BoxConstraints(minWidth: 22, minHeight: 22),
                child: Center(
                  child: Text(
                    _pendingChangesCount > 99 ? '99+' : '$_pendingChangesCount',
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 10,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    // ✅ Sync Simplification: حُذفت مراقبة Google Drive من هذا الودجت —
    // زر «رفع التغييرات» يستهدف Appwrite فقط (secondary sync مُعطّل).

    // ✅ Appwrite Realtime معطّل في dashboard — استخدم قيمًا ثابتة بدلاً من
    // ValueListenableBuilder على hasRemoteChanges/pendingRemoteChangesCount.
    // قبل الإصلاح: كانت الـ widget تُعاد بناؤها كلما غيّر Realtime قيمة
    // hasRemoteChanges أو pendingRemoteChangesCount. الآن لم تعد تعتمد على
    // Realtime إطلاقاً — السحب يتم فقط عبر زر المستخدم أو السحب التلقائي
    // عند فتح التطبيق.
    const hasRemoteChanges = false;

    // ✅ P3-5 (Global SyncGate): مراقبة البوّابة العامة. إذا كانت مشغولة
    // بعملية من أي مصدر (زر آخر، سحب تلقائي، مؤقّت)، تُعطَّل الأزرار تلقائياً.
    return ValueListenableBuilder<SyncGateState>(
      valueListenable: SyncGate.instance.notifier,
      builder: (context, gateState, child) {
        final gateBusy = gateState.isBusy;
        // إذا البوّابة مشغولة بعمل من هذه الـ widget نفسها (push/pull محلي)،
        // فإن _isPulling/_isPushing بالفعل يُظهر التغذية الراجعة البصرية
        // المناسبة. أما إذا كانت مشغولة بمصدر خارجي (auto_open / timer /
        // background)، نُظهر حالة "مشغول" عامة.
        final externalBusy = gateBusy && !_isPulling && !_isPushing;
        final hasLocalChanges = _pendingChangesCount > 0;

        return Column(
          crossAxisAlignment: CrossAxisAlignment.end,
          mainAxisSize: MainAxisSize.min,
          children: [
            // صف الأزرار: زر السحب + زر الدفع
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                // زر السحب من السيرفر - ✅ تمرير عداد التغييرات المحلية
                // (يُفعّل حارس pendingCount==0 و tooltip السحب المعطّل)
                _buildPullButton(
                  hasRemoteChanges,
                  _pendingChangesCount,
                  gateBusy,
                ),
                const SizedBox(width: 8),
                // زر الدفع إلى السيرفر (Appwrite فقط — حُذف Google Drive)
                _buildPushButton(hasLocalChanges),
              ],
            ),
            const SizedBox(height: 6),
            // شريط الحالة
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
              decoration: BoxDecoration(
                color: _isPulling || _isPushing || externalBusy
                    ? Colors.blue.shade50
                    : (hasLocalChanges || hasRemoteChanges)
                    ? Colors.orange.shade50
                    : Colors.green.shade50,
                borderRadius: BorderRadius.circular(16),
                border: Border.all(
                  color: _isPulling || _isPushing || externalBusy
                      ? Colors.blue.shade200
                      : (hasLocalChanges || hasRemoteChanges)
                      ? Colors.orange.shade200
                      : Colors.green.shade200,
                  width: 1.5,
                ),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    hasLocalChanges || hasRemoteChanges
                        ? Icons.sync_problem
                        : (_isPulling || _isPushing || externalBusy
                              ? Icons.sync
                              : Icons.check_circle),
                    size: 12,
                    color: _isPulling || _isPushing || externalBusy
                        ? Colors.blue
                        : (hasLocalChanges || hasRemoteChanges)
                        ? Colors.orange
                        : Colors.green,
                  ),
                  const SizedBox(width: 5),
                  Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        _isPulling
                            ? 'جاري السحب...'
                            : _isPushing
                            ? 'جاري الرفع...'
                            : externalBusy
                            ? 'مزامنة من مصدر آخر (${gateState.operation ?? "?"})'
                            : hasLocalChanges
                            ? '$_pendingChangesCount تغيير محلي معلق'
                            // ✅ Appwrite Realtime معطّل — لا نعرض حالة
                            // "تحديث من السيرفر" لأن hasRemoteChanges=false دائماً.
                            : 'محدّث',
                        style: TextStyle(
                          fontSize: 11,
                          color: _isPulling || _isPushing || externalBusy
                              ? Colors.blue.shade900
                              : (hasLocalChanges || hasRemoteChanges)
                              ? Colors.orange.shade900
                              : Colors.green.shade900,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      if (!_isPulling && !_isPushing && !externalBusy)
                        FutureBuilder<SyncLogEntry?>(
                          future: SyncLogDao(
                            ref.read(databaseProvider),
                          ).getLastSync(),
                          builder: (context, snapshot) {
                            final lastSync =
                                snapshot.data?.createdAt ?? _lastSyncTime;
                            if (lastSync == null) {
                              return const SizedBox.shrink();
                            }
                            return Text(
                              'آخر مزامنة: ${_formatLastSyncTime(lastSync)}',
                              style: TextStyle(
                                fontSize: 8,
                                color: Colors.grey.shade600,
                                fontWeight: FontWeight.normal,
                              ),
                            );
                          },
                        ),
                      // ✅ مؤشر حالة Failover (Primary معطّل → قراءة من Secondary)
                      Consumer(
                        builder: (context, ref, _) {
                          final health = ref.watch(appwriteHealthProvider);
                          if (!health.shouldFailover) {
                            return const SizedBox.shrink();
                          }
                          return Container(
                            margin: const EdgeInsets.only(top: 2),
                            padding: const EdgeInsets.symmetric(
                              horizontal: 6,
                              vertical: 2,
                            ),
                            decoration: BoxDecoration(
                              color: Colors.orange.shade100,
                              borderRadius: BorderRadius.circular(4),
                              border: Border.all(
                                color: Colors.orange.shade400,
                                width: 0.5,
                              ),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(
                                  Icons.warning_amber,
                                  size: 10,
                                  color: Colors.orange.shade800,
                                ),
                                const SizedBox(width: 3),
                                Text(
                                  'وضع طوارئ: قراءة من الثانوي',
                                  style: TextStyle(
                                    fontSize: 8,
                                    color: Colors.orange.shade900,
                                    fontWeight: FontWeight.bold,
                                  ),
                                ),
                              ],
                            ),
                          );
                        },
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ],
        );
      },
    );
  }
}
