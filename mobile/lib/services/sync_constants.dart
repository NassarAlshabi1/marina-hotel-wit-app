class SyncConstants {
  SyncConstants._();

  /// ✅ إصلاح حرج (audit agent-10): ترتيب الجداول المتزامنة الكاملة
  /// محترماً قيود المفاتيح الأجنبية (Foreign Keys).
  ///
  /// المشكلة السابقة:
  ///   - payments كان قبل cash_transactions رغم أن payments.cash_transaction_local_id
  ///     FK→cash_transactions.id → انتهاك FK عند الاستعادة
  ///   - 6 جداول متزامنة كانت مفقودة تماماً (salary_withdrawals, price_adjustments,
  ///     booking_price_adjustments, audit_logs, payment_voids, guest_infos)
  ///     → فقدان صامت لهذه البيانات عند sync rollback
  ///
  /// الترتيب الجديد يتبع الترتيب الطوبولوجي (Topological Sort):
  ///   Level 0: جداول بدون FK صادر
  ///   Level 1: جداول FK→ Level 0
  ///   Level 2: جداول FK→ Level 0/1
  static const tableOrder = [
    // Level 0 — جداول مستقلة بدون FK صادر
    'rooms',
    'employees',
    'cash_transactions',
    'shift_notes',
    'hotel_day_ledger',
    'price_adjustments',
    'audit_logs',
    'payment_voids',
    'guest_infos',
    // ✅ (ت1 المكملة 2026-10-04) inventory_items كيان مستقل (Level 0) —
    // كان مفقوداً فكان يُرتَّب بـ 999 في فرز دلتا Drive.
    'inventory_items',
    'ancestor_cache', // ✅ Audit Fix (2026-08-06): كان مفقوداً — لا يُحذف في sync rollback
    'auto_fix_runs',
    'app_sessions',
    'outbox',
    'sync_state',
    'restore_fix_log',
    'sync_queue',
    'sync_log',
    // Level 1 — FK → Level 0
    'bookings', // FK→ rooms.roomNumber
    'expenses', // (لا FK فعلي لكن نضعه هنا للأمان)
    'salary_cycles', // FK→ employees.id
    'sync_conflicts', // FK→ sync_log.id
    // Level 2 — FK → Level 0/1
    'booking_notes', // FK→ bookings.id
    'payments', // FK→ bookings.id, cash_transactions.id
    'debts', // FK→ bookings.id
    'booking_nights', // FK→ bookings.id
    'booking_price_adjustments', // FK→ bookings.localUuid, bookings.id
    'salary_payments', // FK→ salary_cycles.id
    'salary_withdrawals', // FK→ employees.id
    'salary_carry_over_logs', // FK→ employees.id
    'integrity_violations', // FK→ auto_fix_runs.id
    // ✅ (ت1 المكملة 2026-10-04) inventory_transactions ابن inventory_items —
    // في الترتيب الأمامي يُدرج بعد الأب، وفي العكسي (الحذف) يُحذف قبله.
    'inventory_transactions', // FK→ inventory_items.localUuid
  ];

  /// للتوافق مع الكود القديم الذي يستخدم extraTables
  /// الآن كل الجداول في tableOrder، فextraTables فارغ
  static const extraTables = <String>[];

  static List<String> get allTablesInOrder => tableOrder;

  static List<String> get allTablesInReverseOrder =>
      allTablesInOrder.reversed.toList();

  static const int maxErrorMessageLength = 500;
  static const int maxMetricsPayloadLength = 4000;

  static const Duration defaultAutoSyncInterval = Duration(minutes: 15);

  /// ✅ تسريع الرفع الشامل (2026-12): عدد الطلبات المتوازية لكل كولكشن في
  /// «رفع جميع البيانات» (شاشة إعدادات Appwrite → قسم النسخ الاحتياطي).
  /// كان الرفع طلباً واحداً متسلسلاً لكل صف؛ التزامن المحدود يقلّص الزمن
  /// إلى جزئه مع بقاء الترتيب بين الكولكشنز (الأب قبل الابن) كما هو، و429
  /// يُعاد تلقائياً بانتظار داخل مساعد الشبكة فلا خطر من التزامن المحدود.
  static const int fullPushConcurrency = 6;

  /// إعدادات التطبيق محلية فقط حالياً ولا تدخل في دورة Appwrite.
  /// عند الحاجة إلى مزامنتها مستقبلاً، تُفعّل بعد توحيد مخططها واختبارات الترحيل.
  static const bool appSettingsSyncEnabled = false;

  /// ✅ (2026-08-30) استبعاد audit_logs من مزامنة Appwrite بالكامل
  /// (سحب + رفع + Realtime).
  ///
  /// التبرير: سجلات التدقيق عالية الحركة والحجم، وتُنشأ محلياً على كل جهاز،
  /// ولا تحتاج الواجهات المتبقية إلى نسخ أجهزة أخرى منها. استبعادها يقلّل
  /// السحب التزايدي والدورات الكاملة بشكل ملموس ويخفف الضغط على الـ outbox.
  ///
  /// تبقى السجلات محلية ويُحتفظ بها عبر النسخ الاحتياطي (Google Drive /
  /// local_backup) — الاستبعاد هنا يخص مزامنة Appwrite فقط.
  ///
  /// عند الاستبعاد: مدخلات الـ outbox القديمة الخاصة بـ audit_logs تُعدّ
  /// "مُسلَّمة" (تُسقط بأمان) بدل أن تتراكم بحالة failed.
  static const bool auditLogsSyncEnabled = false;

  /// ✅ Resumable Full Sync: حجم دفعة الكتابة المجمّعة (db.batch) لليالي
  /// الحجوزات في مسار السحب — ذرّة واحدة لكل 250 سجل مع fallback صف-بصف.
  ///
  /// (تاريخي): كان هناك سقف سحب أولي 1000 ليلة + ثابت مكرر
  /// `initialBookingNightsPullLimit` — أُزيلا كلياً (2026-09-21، إصلاح P0)
  /// بعد إثبات فقدان ~85% من الليالي عند التثبيت الجديد: السحب الأولي
  /// أصبح تدفقياً بلا سقف عبر UnifiedPullEngine._runStreamingFullPull،
  /// والثابت المتبقي كان كوداً ميتاً بصفر استخدامات في المستودع كله.
  static const int bookingNightsApplyChunkSize = 250;

  /// مفتاح SharedPreferences لفاصل المزامنة التلقائية (بالدقائق).
  /// يُسمح للمستخدم بتغييره من شاشة الإعدادات دون إعادة بناء التطبيق.
  /// القيم المقترحة:
  ///   5  — للموظفين النشطين (300 reads/hour/device)
  ///   15 — افتراضي (240 reads/hour/device × 3 = 720/hour)
  ///   30 — للأجهزة الثابتة (120 reads/hour/device)
  ///   60 — للأجهزة منخفضة الأولوية (60 reads/hour/device)
  static const String autoSyncIntervalPrefKey = 'auto_sync_interval_minutes';
  static const int autoSyncIntervalDefaultMinutes = 15;
  static const int autoSyncIntervalMinMinutes = 1;
  static const int autoSyncIntervalMaxMinutes = 120;

  /// مهلة تجميع الكتابات المحلية قبل دفعها إلى Appwrite.
  ///
  /// يُعاد تشغيل هذه المهلة عند كل إنشاء أو تعديل أو حذف مسجّل في Outbox؛
  /// لذلك تُرفع الدفعة بعد ثانيتين من **آخر** تغيير، لا بعد كل نقرة. هذا
  /// يحقق مزامنة شبه فورية من دون طلبات شبكة متتابعة على الأجهزة الضعيفة.
  static const Duration outboxDebounceWindow = Duration(seconds: 2);
  static const Duration guardianOutboxDebounce = Duration(seconds: 30);
  static const Duration guardianLocalChangeDebounce = Duration(seconds: 5);
  static const Duration shortPollingDelay = Duration(milliseconds: 500);
  static const Duration appForegroundDelay = Duration(milliseconds: 500);
  static const Duration appForegroundAppwriteDelay = Duration(
    milliseconds: 1000,
  );

  /// Minimum interval between automatic pulls triggered by app opens.
  static const Duration appOpenSyncInterval = Duration(hours: 1);

  /// Legacy app-open timestamp key, retained as a migration fallback.
  static const String lastAppOpenPullKey = 'last_app_open_pull_epoch_ms';

  /// ✅ (2026-08-30) حارس مركزي: الفاصل الأدنى بين دورتي سحب من أي مدخل
  /// (شاشة/جلسة/زر/مؤقت). يُقاس من **وقت الجهاز لآخر مزامنة مكتملة**
  /// (appwrite_last_sync_time) — وليس من lastPullTs لأنه أقصى $updatedAt
  /// على الخادم (زمن الخادم) وليس زمن السحب، فلا يصلح ساعةً للتقييد.
  /// المؤقت الدوري (15 دقيقة) والشاشات (ساعة) يتجاوزانه تلقائياً؛ دوره
  /// حماية أخيرة من عواصف السحب من مداخل غير متوقعة.
  static const Duration minPullGap = Duration(minutes: 2);

  /// ✅ (2026-09-01) صمام أمان الركود — سيناريو "المستخدم نسى المزامنة".
  ///
  /// إذا مرت [pullStalenessThreshold] على آخر **سحب** مكتمل (وليس أي دورة
  /// مزامنة — الرفع وحده لا يجلب بيانات الأجهزة الأخرى)، يُطلق حارس الركود
  /// سحباً تلقائياً **دلتا فقط** (deltaOnly=true — لا يبدأ Full Sync من
  /// الخلفية أبداً؛ الجهاز غير المُهيأ ينتظر المزامنة اليدوية/إقلاع
  /// التطبيق). يعمل حتى عند تعطيل المزامنة التلقائية — هذا هو الغرض —
  /// لكنه يحترم المفتاح الرئيسي appwrite_sync_enabled وwifi-only.
  static const Duration pullStalenessThreshold = Duration(hours: 1);

  /// ✅ (2026-09-01) فحص الركود كل 10 دقائق — تكلفة الفحص قراءة SharedPreferences
  /// ومقارنة طابع فقط؛ السحب الفعلي لا يبدأ إلا عند تجاوز العتبة.
  static const Duration pullStalenessCheckInterval = Duration(minutes: 10);

  /// ✅ (2026-09-01) مفتاح SharedPreferences لطابع آخر **سحب** مكتمل
  /// (ساعة الحائط للجهاز). يختلف عن appwrite_last_sync_time الذي يتقدم مع
  /// أي دورة (حتى رفع فقط)، وعن lastPullTs المشتق من أقصى $updatedAt على
  /// الخادم. كتابته عند اكتمال أي دورة نفّذت مرحلة سحب فعلية.
  static const String lastPullWallClockKey = 'appwrite_last_pull_wall_clock_ms';

  /// ✅ (2026-08-31) تفعيل Realtime الكامل — فترة تهيئة السحب المُطلَق بحدث
  /// Realtime داخل AppwriteRealtimeSync نفسها.
  ///
  /// حدث Realtime يعني أن الخادم أعلن تغييراً فعلياً — لذلك يُسمح له بمعدل
  /// أعلى بكثير من minPullGap (الدقيقتان لمداخل الشاشات/الأزرار/المؤقتات):
  ///   - ديبونس 500ms يجمّع العواصف.
  ///   - هذه التهيئة (15 ثانية) تحدّ السحب المُطلَق بـ 4 دورات/دقيقة كحد أقصى
  ///     تحت أعنف عاصفة مستمرة، وعادةً دورة واحدة لكل دفعة تغييرات.
  ///   - المسار العام AppwriteSyncManager.sync(realtimePriority: true)
  ///     يتجاوز حارس الدقيقتين لهذا المدخل لأنه مدخل موثوق مُسرَّع ذاتياً —
  ///     حماية الـ outbox و SyncLocks و connectivity تبقى سارية.
  ///   - Metadata-first يجعل كل دورة رخيصة ($id + $updatedAt فقط) عند عدم
  ///     وجود تغييرات.
  static const Duration realtimeEventPullCooldown = Duration(seconds: 15);

  /// ✅ (2026-08-31) فاصل السحب في وضع الـ fallback عندما يكون WebSocket
  /// معطلاً/فاشلاً (لا أحداث Realtime وصلت). كل tick (30 ثانية) يُحدّث علامة
  /// الـ UI فقط، وكل [realtimeFallbackPullInterval] يُطلق سحباً فعلياً خفيفاً
  /// حتى لا تبقى الأجهزة التي يفشل عندها WS بلا تحديثات.
  /// 5 دقائق توازن بين "شبه فوري" وتكلفة reads على Appwrite Cloud.
  static const Duration realtimeFallbackPullInterval = Duration(minutes: 5);

  static const int googleDriveDefaultShardBytes = 4 * 1024 * 1024;
  static const int estimatedBytesPerDeltaChange = 500;

  // ✅ Circuit Breaker — prevents battery drain during server outages.
  static const int circuitBreakerFailureThreshold = 5;
  static const int circuitBreakerMinCooldownMinutes = 5;
  static const int circuitBreakerMaxCooldownMinutes = 60;

  // ✅ Sync Timeout — force-release SyncGuard if held longer than this.
  static const Duration syncGuardMaxHoldDuration = Duration(minutes: 5);

  // ✅ Adaptive Fallback — initial interval when WebSocket disconnects.
  static const Duration realtimeFallbackBaseInterval = Duration(minutes: 5);
  static const Duration realtimeFallbackMaxInterval = Duration(minutes: 60);

  // ✅ Batch Push — push outbox entries in batches to avoid huge API calls.
  static const int outboxBatchSize = 50;
}
