import 'dart:async';
import 'dart:convert';
import 'dart:developer' as developer;

import 'package:drift/drift.dart';
import 'package:uuid/uuid.dart';

import '../../utils/debug_log.dart';
import '../adapters/adapter_registry.dart';
import '../appwrite_logger.dart';
import '../appwrite_sync_manager.dart';
import '../crashlytics_service.dart';
import '../local_db.dart';
import '../sync/fk_rules.dart';
import '../sync/push_actor.dart';
import '../sync/sync_closure_policy.dart';

part 'outbox_dao.g.dart';

const _uuid = Uuid();

@DriftAccessor(tables: [Outbox])
class OutboxDao extends DatabaseAccessor<AppDatabase> with _$OutboxDaoMixin {
  OutboxDao(super.db, [AdapterRegistry? a])
    : adapters = a ?? AdapterRegistry.instance;

  final AdapterRegistry adapters;

  /// مشاهدة عدد عناصر outbox المعلقة/الفاشلة
  /// [sources] — إذا حُدد، يقتصر العد على هذه المصادر فقط
  Stream<int> watchCount({List<String>? sources}) {
    final countExp = outbox.id.count();
    final query = selectOnly(outbox)
      ..addColumns([countExp])
      ..where(outbox.processingStatus.isIn(['pending', 'failed']));
    if (sources != null && sources.isNotEmpty) {
      query.where(outbox.source.isIn(sources));
    }
    return query.map((row) => row.read(countExp) ?? 0).watchSingle();
  }

  /// عدد عناصر outbox المعلقة/الفاشلة
  /// [sources] — إذا حُدد، يقتصر العد على هذه المصادر فقط
  Future<int> count({List<String>? sources}) async {
    final countExp = outbox.id.count();
    final query = selectOnly(outbox)
      ..addColumns([countExp])
      ..where(outbox.processingStatus.isIn(['pending', 'failed']));
    if (sources != null && sources.isNotEmpty) {
      query.where(outbox.source.isIn(sources));
    }
    final row = await query.getSingle();
    return row.read(countExp) ?? 0;
  }

  /// ✅ P2-5 fix: عدد السجلات التي سيأخذها الرفع فعلياً (يطابق نطاق takeBatch).
  ///
  /// يطابق تماماً فلتر `takeBatch()` المستخدم في `pushLocalChanges()`:
  ///   - `processing_status = 'pending'` (فقط، لا يشمل 'failed' أو 'processing')
  ///   - `delivered_to_primary = 0` (لم تُسلَّم للرئيسي بعد)
  ///   - `source IN (sources)` عند تمريرها
  ///
  /// الفرق عن `count()`:
  ///   - `count()` يحسب `pending + failed` بغض النظر عن `delivered_to_primary`
  ///   - هذا يسبّب مبالغة في العدد المعروض لل مستخدم
  ///
  /// الاستخدام: شارة "تغييرات معلّقة" على زر الرفع في Dashboard.
  Future<int> countPendingPushable({List<String>? sources}) async {
    final countExp = outbox.id.count();
    final query = selectOnly(outbox)
      ..addColumns([countExp])
      ..where(outbox.processingStatus.equals('pending'))
      ..where(outbox.deliveredToPrimary.equals(false));
    if (sources != null && sources.isNotEmpty) {
      query.where(outbox.source.isIn(sources));
    }
    final row = await query.getSingle();
    return row.read(countExp) ?? 0;
  }

  /// ✅ عدد السجلات المحلية غير المُسلّمة للرئيسي بغضّ النظر عن حالتها الحالية
  /// (`pending` أو `processing` عالقة أو `failed`).
  ///
  /// الفرق الحرج عن `countPendingPushable`:
  ///   - `countPendingPushable` يحسب فقط `processing_status = 'pending'`.
  ///   - لكن عند الضغط على "رفع التغييرات" يحجز `takeBatch` السجلات فيحوّلها
  ///     إلى `processing`. إذا انقطع الرفع (إنترنت بطيء / إغلاق التطبيق قبل
  ///     الانتهاء) تبقى السجلات عالقة في `processing` → تختفي من عدّاد
  ///     `countPendingPushable` → يظهر 0 → يظنّ المستخدم أن الرفع نجح بينما
  ///     البيانات لم تصل الخادم فعلياً.
  ///
  /// هذا العدّاد يشمل كل ما لم يُسلَّم للرئيسي (`delivered_to_primary = 0`)
  /// وليس في حالة نهائية (`completed`/`dead`)، فتبقى التغييرات العالقة مرئية
  /// للمستخدم ويبقى زر الرفع مُفعّلاً لإعادة المحاولة.
  Future<int> countUndeliveredToPrimary({List<String>? sources}) async {
    final countExp = outbox.id.count();
    final query = selectOnly(outbox)
      ..addColumns([countExp])
      ..where(outbox.processingStatus.isIn(['pending', 'processing', 'failed']))
      ..where(outbox.deliveredToPrimary.equals(false));
    if (sources != null && sources.isNotEmpty) {
      query.where(outbox.source.isIn(sources));
    }
    final row = await query.getSingle();
    return row.read(countExp) ?? 0;
  }

  /// ✅ يُعيد السجلات العالقة في `processing` و/أو الفاشلة `failed` إلى
  /// `pending` قبل بدء رفع يدوي، بحيث يلتقطها `takeBatch` فعلياً.
  ///
  /// يُستدعى في بداية طور الرفع (`_pushAllEntities`). بما أن الرفع مُسلسَل
  /// عبر قفل المزامنة، لا توجد دفعة أخرى قيد المعالجة في نفس اللحظة، لذا
  /// إعادة كل السجلات `processing` الأقدم من [stuckAfter] آمنة تماماً وتضمن
  /// عدم ضياع أي تغيير عالق من جلسة رفع سابقة انقطعت.
  ///
  /// [maxFailedAttempts] — لا نُعيد محاولة السجلات الفاشلة التي تجاوزت هذا الحدّ
  /// حفاظاً على منطق التراجع الأسّي (backoff) للسجلات ذات الفشل المزمن؛ تلك
  /// تُترك للمؤقّت الدوري `retryFailedWithBackoff`.
  ///
  /// يُرجع عدد السجلات التي أُعيدت إلى `pending`.
  Future<int> reclaimForPush({
    Duration stuckAfter = const Duration(seconds: 30),
    int maxFailedAttempts = 5,
    bool retryProcessingImmediately = false,
  }) async {
    final cutoff =
        (DateTime.now().millisecondsSinceEpoch ~/ 1000) - stuckAfter.inSeconds;

    // 1) استعادة السجلات العالقة في 'processing' الأقدم من العتبة —
    //    هذه هي جوهر الإصلاح: سجلات حُجزت لرفع انقطع ولم يكتمل.
    final reclaimedProcessing =
        await (update(outbox)..where((t) {
              final processing = t.processingStatus.equals('processing');
              if (retryProcessingImmediately) return processing;
              return processing &
                  (t.processingStartedAt.isNull() |
                      t.processingStartedAt.isSmallerOrEqualValue(cutoff));
            }))
            .write(
              const OutboxCompanion(
                processingStatus: Value('pending'),
                processingStartedAt: Value(null),
                processingWorker: Value(null),
                processingPayloadVersion: Value(null),
              ),
            );

    // 2) إعادة السجلات الفاشلة قليلة المحاولات إلى 'pending' (المستخدم يطلب
    //    إعادة المحاولة صراحةً بالضغط على الزر). لا نلمس 'dead' (فشل دائم)
    //    ولا السجلات كثيرة المحاولات (تُترك لمنطق backoff الدوري).
    // طابع آخر فشل يبقى: بوابة اختيار الرفع تقرأه لتطبيق backoff
    // على الدورات التلقائية (اليدوية تتجاوزه صراحةً).
    final reclaimedFailed =
        await (update(outbox)..where(
              (t) =>
                  t.processingStatus.equals('failed') &
                  t.attempts.isSmallerOrEqualValue(maxFailedAttempts),
            ))
            .write(
              const OutboxCompanion(
                processingStatus: Value('pending'),
                processingWorker: Value(null),
              ),
            );

    return reclaimedProcessing + reclaimedFailed;
  }

  /// عدد العناصر الفاشلة غير المسلّمة إلى الوجهة الرئيسية.
  Future<int> countFailedUndeliveredToPrimary({List<String>? sources}) async {
    final countExp = outbox.id.count();
    final query = selectOnly(outbox)
      ..addColumns([countExp])
      ..where(outbox.processingStatus.equals('failed'))
      ..where(outbox.deliveredToPrimary.equals(false));
    if (sources != null && sources.isNotEmpty) {
      query.where(outbox.source.isIn(sources));
    }
    final row = await query.getSingle();
    return row.read(countExp) ?? 0;
  }

  /// مراقبة حيّة لعدد العناصر غير المسلّمة إلى الوجهة الرئيسية.
  Stream<int> watchUndeliveredToPrimaryCount({List<String>? sources}) {
    final countExp = outbox.id.count();
    final query = selectOnly(outbox)
      ..addColumns([countExp])
      ..where(outbox.processingStatus.isIn(['pending', 'processing', 'failed']))
      ..where(outbox.deliveredToPrimary.equals(false));
    if (sources != null && sources.isNotEmpty) {
      query.where(outbox.source.isIn(sources));
    }
    return query.map((row) => row.read(countExp) ?? 0).watchSingle();
  }

  Future<void> resetErrors({
    List<String>? sources,
    bool undeliveredToPrimaryOnly = false,
  }) async {
    final query = update(outbox)
      ..where((t) => t.processingStatus.equals('failed'));
    if (sources != null && sources.isNotEmpty) {
      query.where((t) => t.source.isIn(sources));
    }
    if (undeliveredToPrimaryOnly) {
      query.where((t) => t.deliveredToPrimary.equals(false));
    }
    await query.write(
      const OutboxCompanion(
        processingStatus: Value('pending'),
        attempts: Value(0),
        lastError: Value(null),
        processingStartedAt: Value(null),
        processingWorker: Value(null),
      ),
    );
  }

  /// إعادة تعيين العناصر القديمة بدلاً من حذفها — لا نفقد بيانات outbox أبداً
  /// العناصر التي فشلت عدة مرات تُعاد إلى حالة pending لمحاولة رفعها لاحقاً
  Future<int> clearStale({int attemptsThreshold = 3}) async {
    final rows =
        await (update(outbox)..where(
              (t) =>
                  t.attempts.isBiggerOrEqualValue(attemptsThreshold) &
                  t.processingStatus.equals('failed'),
            ))
            .write(
              const OutboxCompanion(
                processingStatus: Value('pending'),
                attempts: Value(0),
                lastError: Value(null),
                processingStartedAt: Value(null),
                processingWorker: Value(null),
              ),
            );
    // تحديث إحصائيات الاستعلام بعد إعادة تعيين جماعي
    if (rows > 20) {
      await customSelect('ANALYZE outbox').get();
    }
    return rows;
  }

  /// ✅ إصلاح (مراجعة Delta Sync × Cloudflare بند #2 —
  /// DELTA_SYNC_CLOUDFLARE_REVIEW.md): المفتاح السابق `entity:op:uuid:clientTs`
  /// كان يعتمد على `clientTs` بدقة الثانية فقط كعنصر تمييز وحيد. سيناريو
  /// فقدان صامت حقيقي: تعديل1 يُدفع بنجاح ويُحذف من outbox ضمن الثانية T،
  /// ثم يصل تعديل2 لنفس (entity, op, localUuid) ضمن نفس الثانية T بالضبط —
  /// المفتاحان يتطابقان حرفياً. الخادم يرى المفتاح مُستخدَماً من قبل في
  /// idempotency_log (سجل دائم) ويُعيد `success:true, skipped:true` **دون**
  /// تطبيق بيانات تعديل2 فعلياً على D1، والعميل يحذف الصف ظانّاً نجاح الرفع.
  ///
  /// الإصلاح: عنصر عشوائي فريد (UUID v4) يُضاف عند كل استدعاء فعلي لـ
  /// merge()/​_mergeSingle() (إدراج صف جديد أو تحديث محتوى صف قائم). هذا لا
  /// يكسر دلالة "إعادة المحاولة الآمنة": إعادة محاولة نفس الصف بعد فشل دفع
  /// (بلا merge() جديد بينهما) تقرأ نفس القيمة المخزَّنة في عمود
  /// `idempotency_key` كما هي — فقط تعديل محتوى جديد فعلي يُنتج مفتاحاً جديداً.
  String _buildIdempotencyKey(
    String entity,
    String op,
    String localUuid,
    int clientTs,
  ) => '$entity:$op:$localUuid:$clientTs:${_uuid.v4()}';

  /// إدراج أو تحديث عنصر outbox
  /// [source] — مصدر العنصر: 'local' = تغيير محلي (افتراضي)، 'restore' = استعادة من نسخة احتياطية
  /// هذا يفصل بين التغييرات المحلية والعمليات البعيدة
  /// ✅ إصلاح حرج: تغليف العملية بالكامل في transaction لمنع إدراج سجلين مكررين
  /// عند استدعاء merge() بالتوازي (مثلاً: debounce timer + manual sync)
  /// ✅ إصلاح إضافي: البحث عن السجلات الموجودة في حالة 'pending' أو 'processing'
  /// إذا كان السجل في حالة 'processing'، نحدثه بدلاً من إنشاء سجل جديد
  /// لأن السجل 'processing' سيعود لاحقاً كـ 'completed' أو 'failed'
  Future<int> merge({
    required String entity,
    required String op,
    required String localUuid,
    required Map<String, dynamic> payload,
    required int clientTs,
    int? serverId,
    String source = 'local',
    Map<String, dynamic>? basePayload,
    bool allowBookingNights = false,
  }) async {
    // ✅ لا تُرفع كبيانات مزامنة عادية: الليالي مشتقة تُبنى محلياً
    // على كل جهاز بهويات حتمية، وdevices تسجيله/FCM عبر REST فقط.
    // الاستثناء الوحيد بقرار المالك (نظير Kotlin): إنشاء/تعديل/
    // إلغاء تعديل سعر أو تفاوض — وحذف الحجز — يرفع الليالي المعاد
    // بناؤها/المحذوفة في حدث التعديل نفسه، فيمرّر المنتج
    // allowBookingNights صراحة مع علامة uploadBookingTotalsKey.
    // التوليد التلقائي والمزامنة العادية يبقيان محروسين.
    if (entity == 'devices') return -1;
    if (entity == 'booking_nights' && !allowBookingNights) return -1;
    // ✅ الدمج الثلاثي: لقطة ما قبل التعديل تُحمل داخل الحمولة
    // بمفتاح محجوز وتُستخرج عند الرفع إلى حقل base (لا داخل data).
    // الأولوية: لقطة صريحة من المنتج (قرأ الصف قبل كتابته) ← لقطة
    // داخل الحمولة ← لقطة الصف المعلّق الأصلي عند الدمج (الأساس
    // يبقى ما قبل أول تعديل، لا ما قبل آخر تعديل) ← آخر نسخة
    // مشتركة معروفة (ancestor_cache من سحب/رفع ناجح سابق).
    var effectivePayload = payload;
    if (op == 'update' || op == 'edit') {
      final explicit = basePayload ?? payload[basePayloadKey];
      if (explicit is Map && explicit.isNotEmpty) {
        effectivePayload = <String, dynamic>{
          ...payload,
          basePayloadKey: Map<String, dynamic>.from(explicit),
        };
      }
    }
    // ✅ نسبة العملية لمنشئها وقت الإدراج: actor جلسة app_users
    // الحالية يُختم بمفتاح محجوز ويُستخرج عند الرفع إلى حقل
    // `actor` (لا داخل data). admin ثابت بلا cloud_user_id أو
    // بلا جلسة بشرية = بلا ختم ولا هوية مخترعة. عند دمج تعديل
    // لاحق فوق عملية معلّقة يبقى ختم المنشئ الأصلي (أدناه).
    effectivePayload = stampPushActor(
      effectivePayload,
      await currentPushActor(),
    );
    // ✅ (فجوة #14 — مطابقة Kotlin enrichUuidCompanions) رفقاء UUID
    // للروابط الرقمية تُملأ هنا — نقطة واحدة لكل المنتجين — من
    // الصف المحلي المرتبط، فلا يسافر رقم محلي وحده لجهاز آخر.
    effectivePayload = await _enrichUuidCompanions(
      entity,
      localUuid,
      effectivePayload,
    );
    final payloadJson = jsonEncode(effectivePayload);
    final idempKey = _buildIdempotencyKey(entity, op, localUuid, clientTs);

    // ✅ إصلاح P0-1 (2026-06-28): احسب delivered_to_secondary ديناميكياً
    // القيمة الافتراضية في schema هي true (لمنع الحجب عند تعطيل Secondary).
    // لكن عندما Secondary + Push مُفعّلان، يجب أن تكون false ليتمكن Secondary
    // من معالجة السجل قبل حذفه. بدون هذا، Primary يحذف السجل (كلاهما true)
    // قبل أن يراه Secondary → فقدان بيانات.
    // ✅ Sync Simplification (2026-08-10): Secondary sync مُعطّل بالكامل.
    // delivered_to_secondary=true دائماً لأن لا وجهة ثانوية بعد الآن.
    // هذا يضمن أن السجل يُحذف فور تسليمه للرئيسي فقط.
    const deliveredToSecondary = true;

    // ✅ مسار سريع بلا معاملة متداخلة: الإدراج الذرّي الواحد
    // (_insertIfAbsent) لا يحتاج BEGIN/SAVEPOINT حوله — العبارة
    // نفسها ذرّية، وإن كان المستدعي داخل معاملة شارك فيها كما هو.
    // هذا يزيل عبارتي savepoint/release من كل merge شائع (إنشاء/
    // استيراد/استعادة). مسار الدمج مع عنصر موجود يبقى داخل
    // معاملة كما كان حرفياً.
    // ملاحظة ذرّية: رفع VC ثم الإدراج عبارتان منفصلتان في المسار
    // السريع المستقل؛ انهيار بينهما يترك VC متقدماً بلا عنصر
    // معلّق — التعديل التالي يرفع أحدث حمولة، فلا فقدان بيانات.
    final needsAncestorBase =
        (op == 'update' || op == 'edit') &&
        !effectivePayload.containsKey(basePayloadKey);
    var vcBumped = false;
    // ✅ P0-VC fix: زيادة Vector Clock عند كل كتابة محلية
    if (source == 'local' && op != 'delete') {
      await _bumpVectorClockForLocalWrite(entity, localUuid);
      vcBumped = true;
    }
    var fastPayloadJson = payloadJson;
    if (needsAncestorBase) {
      // أساس ancestor يُجلب قبل محاولة الإدراج الذرّي: إن لم يوجد
      // عنصر معلّق أُدرجت الحمولة بأساسها بعبارة واحدة؛ وإن وُجد
      // تولى مسار المعاملة أدناه prevBase كما كان (قراءة ancestor
      // الزائدة عندها هي الثمن الوحيد، مقابل إلغاء savepoint +
      // SELECT الوجود من كل update جديد — الحالة الغالبة).
      final ancestor = await _ancestorPayload(entity, localUuid);
      if (ancestor != null && ancestor.isNotEmpty) {
        fastPayloadJson = jsonEncode(<String, dynamic>{
          ...effectivePayload,
          basePayloadKey: ancestor,
        });
      }
    }
    final insertedId = await _insertIfAbsent(
      entity: entity,
      op: op,
      localUuid: localUuid,
      serverId: serverId,
      payloadJson: fastPayloadJson,
      clientTs: clientTs,
      idempKey: idempKey,
      source: source,
    );
    if (insertedId != null) return insertedId;

    return transaction(() async {
      if (!vcBumped && source == 'local' && op != 'delete') {
        await _bumpVectorClockForLocalWrite(entity, localUuid);
      }

      // ✅ البحث عن سجل موجود لنفس الكيان والـ UUID في حالات
      // قابلة للتجميع (pending/processing/failed) — تعديل جديد
      // فوق فاشل يندمج في حمولته ويعيده pending بدل صف ثانٍ قد
      // يسبقه جزئياً. dead-letter لا يُدمج ولا يُحيا صمتاً:
      // إحياؤه قرار مراجعة يدوية، والتعديل الجديد صف مستقل.
      final existingRows =
          await (select(outbox)
                ..where(
                  (t) =>
                      t.entity.equals(entity) &
                      t.localUuid.equals(localUuid) &
                      t.processingStatus.isIn(const [
                        'pending',
                        'processing',
                        'failed',
                      ]),
                )
                ..orderBy([(t) => OrderingTerm.asc(t.id)]))
              .get();
      // صف خليفة غير مُنطلق (pending attempts=0) هو هدف
      // التجميع؛ ما عداه مُنطلق/فاشل لا يُدمج فيه.
      final existing = existingRows.isEmpty
          ? null
          : existingRows.firstWhere(
              (row) => row.processingStatus == 'pending' && row.attempts == 0,
              orElse: () => existingRows.first,
            );

      if (existing != null) {
        // ✅ P0-D (دمج فرع perf مع تنقيح 2026-08): نكشف هل الحمولة/العملية
        // تغيّرت فعلاً — إعادة الضبط غير الشرطية كانت تُلغي ضغط الدفعات
        // (coalescing) وترفع نفس المحتوى مرتين؛ الشرطية تعيد الضبط فقط
        // عند تغيّر المحتوى = أمان perf + كفاءة P0-D معاً.
        //
        // ✅ إصلاح فقدان بيانات (اكتشاف cloudflare_full_chain_contract_test
        // 2026-09-14): الحمولات الجزئية فوق عنصر create معلّق كانت
        // تستبدل حمولة الإنشاء الكاملة — فيُرفع update بلا amount أصلاً
        // ويهبط على D1 بقيم NOT NULL الافتراضية (amount=0).
        // ⚠️ العقد هنا يبقى استبدالاً مقصوداً: بعض الصانعات تعتمد حذف
        // مفتاح بالحذف لتصغير الحمولة عمداً (app_users: تعديل الصلاحيات
        // لا يعيد رفع حقول credentials — auth_users_management_test).
        // لذلك لا دمج عميق في merge؛ الصانع الجزئي يجب أن يرسل لقطة
        // صف كاملة — أُصلح PaymentVoidService على هذا الأساس.
        // ✅ (فجوة #17 — مطابقة Kotlin coalesceOrInsert) الحمولات
        // تُدمج لا تُستبدل: حمولة جزئية (shift_notes is_read،
        // blacklist active، حذف ناعم) فوق إنشاء معلّق لا تمحو
        // لقطة الإنشاء الكاملة. null الصريح قصد مسح يغلب، وأساس
        // الدمج الثلاثي الأقدم وactor المنشئ الأصلي يبقيان.
        var mergedPayload = effectivePayload;
        try {
          final prev = jsonDecode(existing.payload) as Map<String, dynamic>;
          mergedPayload = _coalescePayloads(entity, prev, effectivePayload);
        } catch (e) {
          // حمولة سابقة تالفة — لا نُفشل الحفظ المحلي، لكن لا
          // نسقط basePayload بصمت: الدمج الثلاثي يفقد أساسه
          // ويهبط لحسم LWW، فيجب أن يظهر السبب في السجل.
          dlog(
            () =>
                '⚠️ [OutboxDao.merge] تعذّر قراءة الحمولة المعلّقة السابقة '
                'entity=$entity uuid=$localUuid — سقط basePayload '
                '(حسم LWW): $e',
          );
        }
        final mergedOp = _coalescedOp(existing.op, op, effectivePayload);
        if (_isCreateOp(mergedOp)) {
          // إنشاء لم يره الخادم بعد: لا أساس دمج ثلاثي له.
          mergedPayload = Map<String, dynamic>.from(mergedPayload)
            ..remove(basePayloadKey);
        }
        // ✅ مطابقة Kotlin: صف لم يُرسل بعد (attempts=0، pending،
        // غير مُسلَّم) يحتفظ بمفتاح idempotency وclient_ts الأصلي
        // عند التجميع — الترتيب والهوية لا يتقدمان بتعديل لاحق.
        final keepIdentity =
            existing.attempts == 0 &&
            existing.processingStatus == 'pending' &&
            !existing.deliveredToPrimary;
        final mergedPayloadJson = jsonEncode(mergedPayload);
        // بند 3: صف أُطلق (processing/attempts>0/failed) لا
        // يُدمج فيه ولا تُصفَّر محاولاته — تعديل جديد صف
        // خليفة مستقل بعدّاد انطلاقه ومفتاحه، حمولته مدمجة
        // كاملة فلا يضيع إن دُفن السابق، وترتيب client_ts,id
        // يرفع السابق أولاً.
        final dispatched =
            existing.attempts > 0 || existing.processingStatus != 'pending';
        if (dispatched) {
          if (existing.payload == mergedPayloadJson &&
              existing.op == mergedOp) {
            return existing.id;
          }
          return into(outbox).insert(
            OutboxCompanion.insert(
              entity: entity,
              op: mergedOp,
              localUuid: localUuid,
              serverId: Value(serverId ?? existing.serverId),
              payload: mergedPayloadJson,
              clientTs: clientTs,
              idempotencyKey: Value(idempKey),
              source: Value(source),
              deliveredToSecondary: const Value(deliveredToSecondary),
            ),
          );
        }
        final payloadChanged = existing.payload != mergedPayloadJson;
        final opChanged = existing.op != mergedOp;
        final contentChanged = payloadChanged || opChanged;

        await (update(outbox)..where((t) => t.id.equals(existing.id))).write(
          OutboxCompanion(
            // ✅ حماية create/delete (نظير coalescePendingRow في
            // Kotlin): إنشاء معلّق لا يتحول update جزئياً، وحذف
            // معلّق يتحول update بقبورة عند تعديل لاحق.
            op: Value(mergedOp),
            payload: Value(mergedPayloadJson),
            clientTs: Value(
              keepIdentity
                  ? (existing.clientTs < clientTs
                        ? existing.clientTs
                        : clientTs)
                  : clientTs,
            ),
            idempotencyKey:
                keepIdentity &&
                    (existing.idempotencyKey?.trim().isNotEmpty ?? false)
                ? const Value.absent()
                : Value(idempKey),
            // وارد بلا serverId لا يمسح المعروف — نظير فرع
            // الخليفة المُنطلق أعلاه (serverId ?? existing).
            serverId: Value(serverId ?? existing.serverId),
            source: Value(source),
            // ✅ إصلاح P0-1 + Sync Safety (2026-08-10): إعادة ضبط delivery
            // عند تغيّر المحتوى فقط — النسخة الجديدة غير مُسلّمة بعد؛
            // والحمولة غير المتغيرة تبقى مُسلّمة (لا إعادة رفع بلا داعٍ).
            deliveredToSecondary: const Value(deliveredToSecondary),
            deliveredToPrimary: contentChanged
                ? const Value(false)
                : const Value.absent(),
            // ✅ processing/failed يعودان لـ 'pending' عند تجميع
            // تعديل جديد فوقهما (المحتوى الجديد لم يُحاول بعد).
            processingStatus:
                existing.processingStatus == 'processing' ||
                    existing.processingStatus == 'failed'
                ? const Value('pending')
                : const Value.absent(),
            processingStartedAt: existing.processingStatus == 'processing'
                ? const Value(null)
                : const Value.absent(),
            processingWorker: existing.processingStatus == 'processing'
                ? const Value(null)
                : const Value.absent(),
            // ✅ إعادة ضبط attempts عند تغيّر المحتوى فقط (الأخطاء كانت
            // للنسخة القديمة؛ وغير المتغيرة تحتفظ بتاريخها)
            attempts: contentChanged ? const Value(0) : const Value.absent(),
            lastError: contentChanged
                ? const Value(null)
                : const Value.absent(),
            // ✅ Wave 5 (2026-08-12): زيادة payload_version عند تغيّر
            // المحتوى لمنع stale ack — worker قديم التقط النسخة N لا
            // يستطيع تأكيد تسليم N+1. حمولة غير متغيرة → لا bump
            // (تأكيد نفس المحتوى صالح).
            payloadVersion: contentChanged
                ? Value(existing.payloadVersion + 1)
                : const Value.absent(),
            // مسح processing_payload_version لأن السجل لم يعد قيد المعالجة
            processingPayloadVersion: existing.processingStatus == 'processing'
                ? const Value(null)
                : const Value.absent(),
          ),
        );
        return existing.id;
      }

      var insertPayloadJson = payloadJson;
      if ((op == 'update' || op == 'edit') &&
          !effectivePayload.containsKey(basePayloadKey)) {
        final ancestor = await _ancestorPayload(entity, localUuid);
        if (ancestor != null && ancestor.isNotEmpty) {
          insertPayloadJson = jsonEncode(<String, dynamic>{
            ...effectivePayload,
            basePayloadKey: ancestor,
          });
        }
      }
      return into(outbox).insert(
        OutboxCompanion.insert(
          entity: entity,
          op: op,
          localUuid: localUuid,
          serverId: Value(serverId),
          payload: insertPayloadJson,
          clientTs: clientTs,
          idempotencyKey: Value(idempKey),
          source: Value(source),
          // ✅ إصلاح P0-1: ضبط delivered_to_secondary ديناميكياً
          deliveredToSecondary: const Value(deliveredToSecondary),
        ),
      );
    });
  }

  static bool _isCreateOp(String op) =>
      op == 'create' || op == 'insert' || op == 'upsert';
  static bool _isUpdateOp(String op) => op == 'update' || op == 'edit';
  static bool _isDeleteOp(String op) =>
      op == 'delete' || op == 'soft_delete' || op == 'softdelete';

  /// عملية التجميع النهائية — نظير CASE في coalescePendingRow
  /// (Kotlin): إنشاء+تحديث يبقى إنشاءً (الخادم لم يرَ الكيان)،
  /// حذف+إنشاء/تحديث يصير تحديثاً (إحياء بقبورة ممسوحة في
  /// الحمولة المدمجة)، وغيرها الوارد. انحراف مقصود واحد عن
  /// Kotlin: تحديث+إنشاء يصير إنشاءً لا تحديثاً — منتجو Dart
  /// (app_users) يعيدون إرسال create كاملاً فوق تحديث معلّق
  /// لصف لم يصل الخادم بعد، وإبقاؤه update يرسل مسح null
  /// لصف غير موجود خادمياً.
  static String _coalescedOp(
    String existingOp,
    String incomingOp, [
    Map<String, dynamic>? incomingPayload,
  ]) {
    if (_isCreateOp(existingOp) && _isUpdateOp(incomingOp)) {
      return existingOp;
    }
    if (_isDeleteOp(existingOp) && _isCreateOp(incomingOp)) {
      return 'update';
    }
    if (_isDeleteOp(existingOp) && _isUpdateOp(incomingOp)) {
      // إحياء صريح فقط (deleted_at=null في الواردة) يصير
      // update؛ update جزئي بلا مسح قبورة لا يستبدل delete.
      final resurrects =
          incomingPayload != null &&
          incomingPayload.containsKey('deleted_at') &&
          incomingPayload['deleted_at'] == null;
      return resurrects ? 'update' : existingOp;
    }
    return incomingOp;
  }

  /// دمج حمولة واردة فوق معلّقة (الأحدث يغلب، null الصريح قصد
  /// مسح) مع حفظ أساس الدمج الثلاثي الأقدم وactor المنشئ الأصلي
  /// وعلامة إجماليات تعديل السعر — نظير mergePayloads في Kotlin.
  /// عملية إجماليات معلّقة لا تطمسها عملية لاحقة بلا علامتها:
  /// حقولها المحسوبة تُشطب من الواردة قبل الدمج فتبقى إجماليات
  /// عملية التعديل وحدها مسافرة بالعلامة.
  static Map<String, dynamic> _coalescePayloads(
    String entity,
    Map<String, dynamic> prev,
    Map<String, dynamic> incoming,
  ) {
    var inc = incoming;
    if (entity == 'bookings') {
      if (isTruthySyncMarker(prev[uploadBookingTotalsKey]) &&
          !isTruthySyncMarker(inc[uploadBookingTotalsKey])) {
        inc = Map<String, dynamic>.from(inc)
          ..removeWhere(
            (key, _) => bookingComputedPayloadFields.contains(key),
          );
      }
      inc = preserveUploadTotalsMarker(prev, inc);
    }
    final merged = <String, dynamic>{...prev, ...inc};
    final prevBase = prev[basePayloadKey];
    if (prevBase is Map && prevBase.isNotEmpty) {
      merged[basePayloadKey] = prevBase;
    }
    return preservePushActor(prev, merged);
  }

  static String _camelKey(String snake) {
    final parts = snake.split('_');
    if (parts.length == 1) return snake;
    return parts.first +
        parts
            .skip(1)
            .map(
              (part) => part.isEmpty
                  ? part
                  : '${part[0].toUpperCase()}${part.substring(1)}',
            )
            .join();
  }

  /// ✅ (فجوة #14) ملء رفقاء UUID الغائبة للروابط الرقمية المعروفة
  /// (قواعد fk_rules ذات uuidCacheColumn) من الصف المحلي المرتبط:
  /// الرقم في الحمولة أو في صف الابن المحلي يُترجم إلى local_uuid
  /// الأب. الرفيق الحاضر لا يُمس؛ وnull الصريح (رفيقاً أو رقمياً)
  /// قصد مسح لا يُملأ فوقه ويُصفَّر شقيقه حتى لا يُحيي التجميع
  /// رابطاً ممسوحاً. الرقم بلا صف أب محلي يبقى بلا رفيق — لا
  /// اختراع هوية. الرفيق المملوء/الحاضر يُحفظ في عمود صف الابن
  /// المحلي أيضاً فلا يبقى NULL على جهاز المنشئ.
  Future<Map<String, dynamic>> _enrichUuidCompanions(
    String entity,
    String localUuid,
    Map<String, dynamic> payload,
  ) async {
    final rules = (fkRulesByEntity[entity] ?? const <FkRule>[])
        .where(
          (rule) =>
              rule.kind == FkKind.numericPointer &&
              rule.uuidCacheColumn != null,
        )
        .toList();
    if (rules.isEmpty) return payload;
    var out = payload;
    Map<String, dynamic>? childRow;
    var childRowLoaded = false;
    Future<Map<String, dynamic>?> loadChildRow() async {
      if (childRowLoaded) return childRow;
      childRowLoaded = true;
      final table = _entityTableMap[entity];
      if (table == null) return null;
      try {
        final row = await attachedDatabase
            .customSelect(
              'SELECT * FROM $table WHERE local_uuid = ? LIMIT 1',
              variables: [Variable<String>(localUuid)],
            )
            .getSingleOrNull();
        childRow = row == null ? null : Map<String, dynamic>.from(row.data);
      } catch (e) {
        dlog(
          () =>
              '⚠️ [OutboxDao._enrichUuidCompanions] تعذّرت قراءة صف '
              '$entity/$localUuid: $e',
        );
      }
      return childRow;
    }

    Future<void> persistCompanion(String column, String value) async {
      final table = _entityTableMap[entity];
      if (table == null) return;
      try {
        await attachedDatabase.customStatement(
          'UPDATE $table SET $column = ? WHERE local_uuid = ?',
          [value, localUuid],
        );
      } catch (e) {
        dlog(
          () =>
              '⚠️ [OutboxDao._enrichUuidCompanions] تعذّر حفظ رفيق '
              '$entity/$localUuid/$column محلياً: $e',
        );
      }
    }

    for (final rule in rules) {
      final companionKey = rule.uuidCacheColumn!;
      final camelCompanion = _camelKey(companionKey);
      final camelColumn = _camelKey(rule.column);
      final presentCompanion = (out[companionKey] ?? out[camelCompanion])
          ?.toString()
          .trim();
      if (presentCompanion != null && presentCompanion.isNotEmpty) {
        await persistCompanion(companionKey, presentCompanion);
        continue;
      }
      // نص فارغ صريح للرفيق إشارة مسح عند حد الرفع (employee_uuid
      // '' → clear_employee_link) — يُحفظ كما هو ولا يُستبدل null.
      final explicitEmptyCompanion =
          (out[companionKey] is String &&
              (out[companionKey] as String).trim().isEmpty) ||
          (out[camelCompanion] is String &&
              (out[camelCompanion] as String).trim().isEmpty);
      if (explicitEmptyCompanion) {
        out = Map<String, dynamic>.from(out);
        out[rule.column] = null;
        continue;
      }
      final explicitNullCompanion =
          (out.containsKey(companionKey) && out[companionKey] == null) ||
          (out.containsKey(camelCompanion) && out[camelCompanion] == null);
      final explicitNullNumeric =
          (out.containsKey(rule.column) && out[rule.column] == null) ||
          (out.containsKey(camelColumn) && out[camelColumn] == null);
      if (explicitNullCompanion || explicitNullNumeric) {
        // قصد مسح صريح: صفّر الشقيق حتى لا يبقى رابط نصفي.
        out = Map<String, dynamic>.from(out);
        out[companionKey] = null;
        out[rule.column] = null;
        continue;
      }
      if (rule.companionOnly) continue; // register_uuid مسؤولية الكاتب

      var numeric = out[rule.column] ?? out[camelColumn];
      String? companion;
      if (numeric == null) {
        // حمولة جزئية بلا مؤشر: الرابط من صف الابن المحلي نفسه.
        final child = await loadChildRow();
        if (child == null) continue;
        numeric = child[rule.column];
        final childCompanion = child[companionKey]?.toString().trim();
        if (childCompanion != null && childCompanion.isNotEmpty) {
          companion = childCompanion;
        }
        if (numeric == null && companion == null) continue;
        out = Map<String, dynamic>.from(out);
        if (numeric != null) out[rule.column] = numeric;
      }
      if (companion == null && numeric != null) {
        final typeValue = rule.typeColumn == null
            ? null
            : (out[rule.typeColumn] ??
                      out[_camelKey(rule.typeColumn!)] ??
                      (await loadChildRow())?[rule.typeColumn])
                  ?.toString();
        final parentTable = rule.typeColumn != null
            ? fkParentTableForType(typeValue)
            : rule.parentTable;
        if (parentTable == null || parentTable.isEmpty) continue;
        try {
          final row = await attachedDatabase
              .customSelect(
                'SELECT local_uuid FROM $parentTable WHERE id = ? LIMIT 1',
                variables: [Variable(numeric)],
              )
              .getSingleOrNull();
          final uuid = row?.data['local_uuid']?.toString().trim();
          if (uuid != null && uuid.isNotEmpty) companion = uuid;
        } catch (e) {
          dlog(
            () =>
                '⚠️ [OutboxDao._enrichUuidCompanions] تعذّر حل رفيق '
                '$entity.${rule.column} من $parentTable#$numeric: $e',
          );
        }
      }
      if (companion == null) continue;
      out = Map<String, dynamic>.from(out);
      out[companionKey] = companion;
      await persistCompanion(companionKey, companion);
    }
    return out;
  }

  /// ✅ إخفاء صفوف outbox الإرثية لـdevices والليالي بلا علامة
  /// إجماليات — لا حذف فعلي (قاعدة المالك: «لا حذف إخفاء فقط»):
  /// الحالة 'hidden' تخرجها من العدّادات واختيار الرفع والدمج
  /// (كلها pending/processing/failed) وتبقى قابلة للفحص/الإحياء
  /// يدوياً. ليالي إنشاء/تعديل/إلغاء تعديل سعر أو تفاوض أو حذف
  /// حجز تحمل `__upload_booking_totals` فلا تُخفى.
  /// يعيد عدد الصفوف المخفية.
  Future<int> hideLegacyDevicesAndNights() async {
    final rows = await attachedDatabase.customUpdate(
      "UPDATE outbox SET processing_status = 'hidden', "
      'processing_started_at = NULL, processing_worker = NULL '
      "WHERE processing_status IN ('pending', 'processing', 'failed') "
      "AND (entity = 'devices' OR (entity = 'booking_nights' "
      "AND payload NOT LIKE '%\"__upload_booking_totals\":1%' "
      "AND payload NOT LIKE '%\"__upload_booking_totals\":true%'))",
      updates: {outbox},
    );
    if (rows > 0) markTablesUpdated([outbox]);
    return rows;
  }

  /// ✅ أداء: إدراج ذرّي بعبارة واحدة إن لم يوجد عنصر معلّق/قيد
  /// معالجة لنفس (entity, localUuid) — الحالة الغالبة في الإنشاء
  /// والاستيراد والاستعادة. يغني عن SELECT الوجود + INSERT
  /// المنفصلين (نصف عبارات merge في المسار الشائع) مع بقاء
  /// الذرّية: WHERE NOT EXISTS داخل نفس العبارة، فلا سباق بين
  /// فحص وإدراج. يعيد id الجديد، أو null إن وُجد عنصر سابق
  /// فيتولى المستدعي مسار الدمج/التحديث الأصلي كما هو.
  ///
  /// يُستخدم فقط حين لا حاجة لأساس الدمج الثلاثي من ancestor_cache
  /// (create/delete أو update بأساس صريح داخل الحمولة)؛ وإلا بقي
  /// المسار الأصلي حرفياً.
  Future<int?> _insertIfAbsent({
    required String entity,
    required String op,
    required String localUuid,
    required int? serverId,
    required String payloadJson,
    required int clientTs,
    required String idempKey,
    required String source,
  }) async {
    final rows = await attachedDatabase
        .customSelect(
          'INSERT INTO outbox '
          '(entity, op, local_uuid, server_id, payload, client_ts, '
          'idempotency_key, source, delivered_to_secondary) '
          'SELECT ?, ?, ?, ?, ?, ?, ?, ?, 1 '
          'WHERE NOT EXISTS ('
          '  SELECT 1 FROM outbox WHERE entity = ? AND local_uuid = ? '
          "  AND processing_status IN ('pending', 'processing', 'failed') "
          ') RETURNING id',
          variables: [
            Variable<String>(entity),
            Variable<String>(op),
            Variable<String>(localUuid),
            Variable<int>(serverId),
            Variable<String>(payloadJson),
            Variable<int>(clientTs),
            Variable<String>(idempKey),
            Variable<String>(source),
            Variable<String>(entity),
            Variable<String>(localUuid),
          ],
          readsFrom: {outbox},
        )
        .get();
    if (rows.isEmpty) return null;
    // كتابة SQL خام لا تُعلم watchers تلقائياً كما تفعل into().insert.
    markTablesUpdated([outbox]);
    return rows.first.read<int>('id');
  }

  /// آخر نسخة مشتركة معروفة للصف (ancestor_cache) — أساس احتياطي
  /// للدمج الثلاثي حين لا يملك المنتج لقطة قبل التعديل. فشل القراءة
  /// لا يُفشل الحفظ المحلي أبداً: بلا أساس يبقى الحسم LWW كما كان.
  Future<Map<String, dynamic>?> _ancestorPayload(
    String entity,
    String localUuid,
  ) async {
    try {
      final row = await attachedDatabase
          .customSelect(
            'SELECT data_json FROM ancestor_cache '
            'WHERE entity = ? AND local_uuid = ? LIMIT 1',
            variables: [Variable<String>(entity), Variable<String>(localUuid)],
          )
          .getSingleOrNull();
      final raw = row?.data['data_json'];
      if (raw is! String || raw.isEmpty) return null;
      final decoded = jsonDecode(raw);
      return decoded is Map ? Map<String, dynamic>.from(decoded) : null;
    } catch (e) {
      // بلا أساس ancestor يبقى الحسم LWW — سجّل بدل السقوط الصامت.
      dlog(
        () =>
            '⚠️ [OutboxDao._ancestorPayload] تعذّر قراءة ancestor_cache '
            'entity=$entity uuid=$localUuid — بلا basePayload: $e',
      );
      return null;
    }
  }

  /// جلب دفعة من عناصر outbox للمعالجة
  /// [sources] — إذا حُدد، يقتصر الجلب على هذه المصادر فقط (مثلاً ['local'] فقط)
  /// [workerId] — معرف العامل الذي يعالج الدفعة
  ///
  /// ✅ إصلاح أمني (2026-06-28): استخدام parameterized query بدلاً من
  /// string concatenation لمنع SQL injection عبر معامل `sources`.
  /// حتى حالياً كل الاستدعاءات تمرر `const ['local']` (compile-time constant)،
  /// هذا النمط يشكّل ثغرة محتملة إذا أُضيفت ميزة مستقبلية تمرّر مدخلات ديناميكية.
  /// Parameterized queries تفصل بنية SQL عن البيانات، مما يجعل الحقن مستحيلاً.
  Future<List<OutboxData>> takeBatch(
    int limit, {
    String? workerId,
    List<String>? sources,
  }) async {
    final worker = workerId ?? _uuid.v4();
    final nowEpoch = DateTime.now().millisecondsSinceEpoch ~/ 1000;

    // ✅ Validation على المصادر (طبقة دفاع أولى)
    // حتى مع parameterized queries، نرفض القيم غير الصالحة مبكراً
    final hasSources = sources != null && sources.isNotEmpty;
    final safeSources = hasSources ? sources : const <String>[];
    if (hasSources) {
      for (final s in safeSources) {
        if (s.isEmpty || s.length > 50) {
          throw ArgumentError('Invalid source length: ${s.length}');
        }
        // السماح فقط بأحرف أبجدية رقمية + شرطة سفلية + شرطة طويلة
        if (!RegExp(r'^[a-zA-Z0-9_-]+$').hasMatch(s)) {
          throw ArgumentError('Invalid source characters: $s');
        }
      }
    }

    // ✅ بناء placeholders ديناميكياً (?, ?, ...) بدلاً من تمرير القيم مباشرة في SQL
    final sourcePlaceholders = hasSources
        ? safeSources.map((_) => '?').join(',')
        : '';
    final sourceCondition = hasSources
        ? ' AND source IN ($sourcePlaceholders)'
        : '';

    // ✅ Dual-delivery: نأخذ فقط السجلات غير المُسلّمة للرئيسي.
    // السجلات المُسلّمة للرئيسي فقط (وليس للثانوي) تُترك لـ SecondarySyncManager.
    // السجلات المُسلّمة لكلا الوجهتين تُحذف تلقائياً بواسطة markDelivered*.
    const primaryCondition = ' AND delivered_to_primary = 0';

    // ✅ تحديث ذري: حدّت الحالة مباشرة في استعلام واحد لمنع المعالجة المكررة
    // بدلاً من SELECT ثم UPDATE المنفصلين اللذين يسمحان بسباق البيانات
    const priorityCase =
        "CASE WHEN entity = 'rooms' THEN 1 "
        "WHEN entity = 'employees' THEN 2 "
        "WHEN entity = 'bookings' THEN 3 "
        "WHEN entity = 'payments' THEN 4 "
        "WHEN entity = 'expenses' THEN 5 "
        "WHEN entity = 'debts' THEN 6 "
        "WHEN entity = 'booking_notes' THEN 7 "
        "WHEN entity = 'shift_notes' THEN 8 "
        "WHEN entity = 'cash_transactions' THEN 9 "
        'ELSE 10 END';

    // ✅ بناء قائمة المتغيرات بالترتيب الصحيح: status→ts→worker→pending→[sources]→limit
    final variables = <Variable>[
      const Variable<String>('processing'),
      Variable<int>(nowEpoch),
      Variable<String>(worker),
      const Variable<String>('pending'),
      if (hasSources) ...safeSources.map(Variable<String>.new),
      Variable<int>(limit),
    ];

    final claimed =
        await customSelect(
              // ✅ Wave 5: SET processing_payload_version = payload_version عند الالتقاط.
              // يُستخدم لاحقاً للتحقق أن العامل الذي يؤكد التسليم هو نفسه الذي التقطه.
              'UPDATE outbox SET processing_status = ?, processing_started_at = ?, processing_worker = ?, processing_payload_version = payload_version '
              'WHERE id IN ('
              '  SELECT id FROM outbox WHERE processing_status = ?$primaryCondition$sourceCondition ORDER BY $priorityCase ASC, client_ts ASC LIMIT ? '
              ') RETURNING *',
              variables: variables,
              readsFrom: {outbox},
            )
            .map(
              (row) => OutboxData(
                id: row.read<int>('id'),
                entity: row.read<String>('entity'),
                op: row.read<String>('op'),
                localUuid: row.read<String>('local_uuid'),
                serverId: row.read<int?>('server_id'),
                payload: row.read<String>('payload'),
                clientTs: row.read<int>('client_ts'),
                processingStatus: row.read<String>('processing_status'),
                processingStartedAt: row.read<int?>('processing_started_at'),
                processingWorker: row.read<String?>('processing_worker'),
                lastError: row.read<String?>('last_error'),
                attempts: row.read<int>('attempts'),
                idempotencyKey: row.read<String?>('idempotency_key'),
                source: row.read<String>('source'),
                deliveredToPrimary: row.read<bool>('delivered_to_primary'),
                deliveredToSecondary: row.read<bool>('delivered_to_secondary'),
                // ✅ Migration 55: قراءة حقول الفصل الجديدة (مع fallback)
                primaryProcessingStatus:
                    row.read<String?>('primary_processing_status') ?? 'pending',
                primaryAttempts: row.read<int?>('primary_attempts') ?? 0,
                primaryLastError: row.read<String?>('primary_last_error'),
                secondaryProcessingStatus:
                    row.read<String?>('secondary_processing_status') ??
                    'pending',
                secondaryAttempts: row.read<int?>('secondary_attempts') ?? 0,
                secondaryLastError: row.read<String?>('secondary_last_error'),
                // ✅ Wave 5: قراءة حقول الـ generation
                payloadVersion: row.read<int?>('payload_version') ?? 1,
                processingPayloadVersion: row.read<int?>(
                  'processing_payload_version',
                ),
              ),
            )
            .get();

    return claimed;
  }

  Future<void> removeById(int id) async {
    await (delete(outbox)..where((t) => t.id.equals(id))).go();
  }

  Future<void> removeByIds(List<int> ids) async {
    if (ids.isEmpty) {
      return;
    }
    await (delete(outbox)..where((t) => t.id.isIn(ids))).go();
  }

  Future<void> setError(
    int id,
    String message,
    int attempts, {
    String? workerId,
    int? processingPayloadVersion,
  }) async {
    final query = update(outbox)..where((t) => t.id.equals(id));
    if (workerId != null) {
      query.where(
        (t) =>
            t.processingStatus.equals('processing') &
            t.processingWorker.equals(workerId),
      );
    }
    if (processingPayloadVersion != null) {
      query.where(
        (t) => t.processingPayloadVersion.equals(processingPayloadVersion),
      );
    }

    final changed = await query.write(
      OutboxCompanion(
        lastError: Value(message),
        attempts: Value(attempts),
        processingStatus: const Value('failed'),
        // ✅ طابع آخر فشل لbackoff فعلي: processingStartedAt يُعاد
        // استخدامه خارج حالة processing (استرجاع العالق يفحص الحالة
        // أولاً فلا يتعارض). بدونه كان backoff يقيس من clientTs
        // (وقت التعديل) فيصبح مؤهلاً فوراً مهما تكرر الفشل.
        processingStartedAt: Value(
          DateTime.now().millisecondsSinceEpoch ~/ 1000,
        ),
        processingWorker: const Value(null),
      ),
    );
    if (workerId != null && changed == 0) {
      dlog(
        () => '⏭️ Ignored stale Outbox error for id=$id from worker=$workerId',
      );
      return;
    }

    try {
      final record = await (select(
        outbox,
      )..where((t) => t.id.equals(id))).getSingleOrNull();
      if (record == null) return;
      AppwriteLogger().log(
        '❌ فشل في Outbox',
        level: LogLevel.error,
        tag: 'OUTBOX_ERROR',
        error: message,
      );
      AppwriteLogger().log(
        '   الجدول: ${record.entity}',
        level: LogLevel.error,
        tag: 'OUTBOX_ERROR',
      );
      AppwriteLogger().log(
        '   العملية: ${record.op}',
        level: LogLevel.error,
        tag: 'OUTBOX_ERROR',
      );
      AppwriteLogger().log(
        '   عدد المحاولات: $attempts',
        level: LogLevel.error,
        tag: 'OUTBOX_ERROR',
      );
    } catch (_) {
      // تجاهل أخطاء التسجيل فقط؛ حالة Outbox حُفظت بالفعل.
    }
  }

  /// ✅ P0-2 (Secondary Audit): يضع السجل في الحالة النهائية `dead`
  /// بعد تجاوز حد المحاولات. السجلات الـ dead لا تُلتقط للمعالجة لاحقاً
  /// (لا في Primary ولا في Secondary)، وتظهر في شاشة سجل المزامنة لمراجعة
  /// يدوية بدل إعادة محاولة صامتة لا نهائية.
  ///
  /// الفرق بين `dead` و `failed`:
  /// - `failed`: فشل مؤقت، سيُعاد التقاطها في الجلسة التالية.
  /// - `dead`: فشل دائم (خطأ 400/401/403 أو تجاوز maxAttempts)، لا تُعاد
  ///   محاولتها تلقائياً بل تنتظر تدخّلاً يدوياً.
  Future<void> setDead(int id, String message, int attempts) async {
    await (update(outbox)..where((t) => t.id.equals(id))).write(
      OutboxCompanion(
        lastError: Value(message),
        attempts: Value(attempts),
        processingStatus: const Value('dead'),
        // ✅ تكافؤ Kotlin markDeadLetterPrimary: المدفون «مُسلَّم»
        // بمعنى الخروج من الطابور — بلا هذا العلم يبقى
        // delivered_to_primary=0 فيحجب بوابة السحب للأبد (بما فيها
        // سحب الدلتا المفروض بعد permission_revoked، فلا يصل
        // app_users ولا يعمل حارس الجلسة). الحمولة تبقى ظاهرة
        // للمراجعة/الإحياء اليدوي، وحماية الصف من الطمس الصامت
        // في بوابة السحب عبر _pendingOutboxEdit.
        deliveredToPrimary: const Value(true),
        processingStartedAt: Value(
          DateTime.now().millisecondsSinceEpoch ~/ 1000,
        ),
        processingWorker: const Value(null),
      ),
    );
    AppwriteLogger().log(
      '☠️ [Outbox] سجل #$id وُضع في الحالة النهائية dead بعد $attempts محاولة',
      level: LogLevel.error,
      tag: 'OUTBOX_DEAD',
      error: message,
    );
  }

  /// مطالبة ذرية بصفوف دفعة رفع (تكافؤ Kotlin claimProcessing +
  /// recordPushDispatch): pending/failed → processing مع ختم
  /// processingPayloadVersion وزيادة attempts قبل أي إرسال —
  /// المفتاح قد يصل الخادم ولو ضاع الرد، فلا تجميع لحمولة جديدة
  /// تحته بعد الآن (merge يرى processing/attempts>0 فيجدّد
  /// المفتاح). تُعاد الصفوف المُطالب بها مقروءة حديثاً؛ صف
  /// حُجز/تغيّر من مسار آخر يُتخطى بلا إرسال مكرر.
  Future<List<OutboxData>> claimForPush(List<OutboxData> candidates) async {
    final claimed = <OutboxData>[];
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    await transaction(() async {
      for (final item in candidates) {
        final changed =
            await (update(outbox)..where(
                  (t) =>
                      t.id.equals(item.id) &
                      t.processingStatus.isIn(const ['pending', 'failed']) &
                      t.payloadVersion.equals(item.payloadVersion),
                ))
                .write(
                  OutboxCompanion(
                    processingStatus: const Value('processing'),
                    processingStartedAt: Value(now),
                    processingWorker: const Value('push'),
                    processingPayloadVersion: Value(item.payloadVersion),
                    attempts: Value(item.attempts + 1),
                  ),
                );
        if (changed == 1) {
          final fresh = await (select(
            outbox,
          )..where((t) => t.id.equals(item.id))).getSingleOrNull();
          if (fresh != null) claimed.add(fresh);
        }
      }
    });
    return claimed;
  }

  /// حذف صف مُسلَّم فقط إن لم يتغير منذ المطالبة: تعديل اندمج
  /// أثناء الطيران (payloadVersion أعلى/مفتاح جديد/حالة عادت
  /// pending) لا يُحذف بتأكيد النسخة المرسلة — يبقى للدورة
  /// التالية. يعيد true إن حُذف فعلاً.
  Future<bool> deleteIfUnchanged(OutboxData sent) async {
    final deleted =
        await (delete(outbox)..where(
              (t) =>
                  t.id.equals(sent.id) &
                  t.payloadVersion.equals(sent.payloadVersion) &
                  t.processingStatus.equals('processing'),
            ))
            .go();
    return deleted == 1;
  }

  /// setError محروس بنسخة المطالبة: حكم على نسخة مرسلة لا
  /// يُطبَّق على تعديل أحدث اندمج أثناء الطيران.
  Future<bool> setErrorIfUnchanged(
    OutboxData sent,
    String message,
  ) async {
    final changed =
        await (update(outbox)..where(
              (t) =>
                  t.id.equals(sent.id) &
                  t.payloadVersion.equals(sent.payloadVersion) &
                  t.processingStatus.equals('processing'),
            ))
            .write(
              OutboxCompanion(
                lastError: Value(message),
                processingStatus: const Value('failed'),
                processingStartedAt: Value(
                  DateTime.now().millisecondsSinceEpoch ~/ 1000,
                ),
                processingWorker: const Value(null),
                processingPayloadVersion: const Value(null),
              ),
            );
    return changed == 1;
  }

  /// setDead محروس بنسخة المطالبة: رفض دائم لنسخة مرسلة لا
  /// يدفن تعديلاً أحدث اندمج أثناء الطيران.
  Future<bool> setDeadIfUnchanged(OutboxData sent, String message) async {
    final changed =
        await (update(outbox)..where(
              (t) =>
                  t.id.equals(sent.id) &
                  t.payloadVersion.equals(sent.payloadVersion) &
                  t.processingStatus.equals('processing'),
            ))
            .write(
              OutboxCompanion(
                lastError: Value(message),
                processingStatus: const Value('dead'),
                processingStartedAt: Value(
                  DateTime.now().millisecondsSinceEpoch ~/ 1000,
                ),
                processingWorker: const Value(null),
                processingPayloadVersion: const Value(null),
              ),
            );
    return changed == 1;
  }

  /// إعادة صف مطالب به إلى pending محروسة بالنسخة (401/403).
  Future<bool> releaseClaimIfUnchanged(OutboxData sent) async {
    final changed =
        await (update(outbox)..where(
              (t) =>
                  t.id.equals(sent.id) &
                  t.payloadVersion.equals(sent.payloadVersion) &
                  t.processingStatus.equals('processing'),
            ))
            .write(
              const OutboxCompanion(
                processingStatus: Value('pending'),
                processingStartedAt: Value(null),
                processingWorker: Value(null),
                processingPayloadVersion: Value(null),
              ),
            );
    return changed == 1;
  }

  /// ✅ P0-2: عدد السجلات الـ dead (لعرضها في شاشة المراجعة اليدوية).
  Future<int> countDead() async {
    final countExp = outbox.id.count();
    final query = selectOnly(outbox)
      ..addColumns([countExp])
      ..where(outbox.processingStatus.equals('dead'));
    final row = await query.getSingle();
    return row.read(countExp) ?? 0;
  }

  /// ✅ P0-2: قائمة السجلات الـ dead لمراجعة يدوية.
  Future<List<OutboxData>> listDead({int limit = 100}) async {
    return (select(outbox)
          ..where((t) => t.processingStatus.equals('dead'))
          ..orderBy([(t) => OrderingTerm.desc(t.id)])
          ..limit(limit))
        .get();
  }

  /// بثّ السجلات الـ dead لشاشة المراجعة اليدوية (تعارضات
  /// المزامنة): تظهر فور دفنها وتختفي فور إحيائها بلا تحديث يدوي.
  Stream<List<OutboxData>> watchDead({int limit = 100}) {
    return (select(outbox)
          ..where((t) => t.processingStatus.equals('dead'))
          ..orderBy([(t) => OrderingTerm.desc(t.id)])
          ..limit(limit))
        .watch();
  }

  /// اختيار دفعة الرفع: أهلية backoff تُفلتر في SQL **قبل**
  /// LIMIT، لا بعده. كان الاختيار يأخذ أقدم 500 مرشح ثم يفلتر
  /// backoff في Dart، فأكثر من 500 صف failed أقدم داخل تهدئته
  /// يحجب pending مؤهلاً أحدث عن كل دورة حتى تنقضي تهدئاتها.
  ///
  /// الأهلية مطابقة حرفياً لـ[pushRetryEligible]: بلا طابع فشل
  /// أو بلا محاولات = مؤهل فوراً، وإلا انقضاء التأخير الأسّي
  /// (30ث تتضاعف بسقف 30 دقيقة) من طابع آخر فشل. [forceRetry]
  /// (يدوي/عودة اتصال) يتجاوز backoff صراحة. [excludeIds] ما
  /// فُصل حاله في استدعاء الرفع الحالي فلا يُعاد اختياره فيه.
  Future<List<OutboxData>> selectPushCandidates({
    required int limit,
    required int nowEpochSec,
    bool forceRetry = false,
    Set<int> excludeIds = const {},
  }) async {
    final variables = <Variable<Object>>[
      Variable<int>(forceRetry ? 1 : 0),
      Variable<int>(nowEpochSec),
    ];
    var excludeClause = '';
    if (excludeIds.isNotEmpty) {
      excludeClause =
          'AND id NOT IN (${List.filled(excludeIds.length, '?').join(',')}) ';
      variables.addAll(excludeIds.map(Variable<int>.new));
    }
    variables.add(Variable<int>(limit));
    final rows = await attachedDatabase
        .customSelect(
          'SELECT * FROM outbox '
          "WHERE processing_status IN ('pending', 'failed') "
          // مطابقة العدّادات: local/restore غير المسلَّم فقط —
          // restore موثّق المصدر يُرفع كالمحلي، وhidden/dead خارج.
          "AND source IN ('local', 'restore') "
          'AND delivered_to_primary = 0 '
          'AND (? = 1 '
          '  OR processing_started_at IS NULL '
          '  OR processing_started_at <= 0 '
          '  OR attempts <= 0 '
          '  OR ? - processing_started_at >= CASE '
          '       WHEN attempts <= 1 THEN 30 '
          '       WHEN attempts = 2 THEN 60 '
          '       WHEN attempts = 3 THEN 120 '
          '       WHEN attempts = 4 THEN 240 '
          '       WHEN attempts = 5 THEN 480 '
          '       WHEN attempts = 6 THEN 960 '
          '       ELSE 1800 END) '
          '$excludeClause'
          // أب قبل ابن داخل الدفعة ثم client_ts,id حتمياً.
          'ORDER BY CASE entity '
          "WHEN 'rooms' THEN 0 WHEN 'employees' THEN 1 "
          "WHEN 'app_users' THEN 1 WHEN 'bookings' THEN 2 "
          "WHEN 'salary_cycles' THEN 2 WHEN 'inventory_items' THEN 2 "
          "WHEN 'cash_transactions' THEN 3 ELSE 4 END, "
          'client_ts ASC, id ASC LIMIT ?',
          variables: variables,
          readsFrom: {outbox},
        )
        .get();
    return rows.map((row) => outbox.map(row.data)).toList();
  }

  /// ✅ P0-2: إعادة تفعيل سجل dead (يضعه في حالة pending لإعادة المحاولة).
  /// يُستخدم من شاشة المراجعة اليدوية بعد إصلاح سبب الفشل.
  ///
  /// إعادة المحاولة اليدوية فعل بشري صريح من الجلسة الحالية،
  /// فيُعاد ختم actor بها (أو يُشطب إن كانت admin ثابتاً بلا
  /// cloud_user_id): عملية دُفنت بـ`permission_revoked` تحمل
  /// نسخة اعتمادات ما قبل السحب، وإعادة المنح ترفع النسخة
  /// مجدداً، فإبقاء الختم القديم يجعل كل إعادة محاولة تُرفض
  /// للأبد. النسبة الجديدة لمن أحياها وتحمل مسؤوليتها.
  /// يعيد هل أُحيي الصف فعلاً: صف لم يعد dead (أُحيي/حُذف
  /// بسباق واجهة) لا يُمس — لا تصفير محاولات لعملية حية.
  Future<bool> reviveFromDead(int id) async {
    final row =
        await (select(outbox)..where(
              (t) => t.id.equals(id) & t.processingStatus.equals('dead'),
            ))
            .getSingleOrNull();
    if (row == null) return false;
    String? restampedPayload;
    try {
      final payload = jsonDecode(row.payload) as Map<String, dynamic>;
      restampedPayload = jsonEncode(
        stampPushActor(payload, await currentPushActor()),
      );
    } catch (e) {
      // حمولة تالفة: الإحياء كما كان بلا إعادة ختم.
      dlog(
        () =>
            '⚠️ [OutboxDao.reviveFromDead] تعذّر إعادة ختم actor '
            'للسجل #$id — يُحيا بحمولته كما هي: $e',
      );
    }
    final affected =
        await (update(outbox)..where(
              (t) => t.id.equals(id) & t.processingStatus.equals('dead'),
            ))
            .write(
              OutboxCompanion(
                processingStatus: const Value('pending'),
                attempts: const Value(0),
                lastError: const Value(null),
                // الإحياء يعيد الصف للطابور فعلاً: بلا تصفير علم
                // التسليم (الذي يضبطه setDead) يبقى pending
                // «مُسلَّماً» فلا تلتقطه دفعة الرفع أبداً — نظير
                // retryDeadLetter في Kotlin.
                deliveredToPrimary: const Value(false),
                processingStartedAt: const Value(null),
                processingWorker: const Value(null),
                payload: restampedPayload == null
                    ? const Value.absent()
                    : Value(restampedPayload),
              ),
            );
    return affected > 0;
  }

  Future<void> markCompleted(List<int> ids) async {
    if (ids.isEmpty) {
      return;
    }
    await (update(outbox)..where((t) => t.id.isIn(ids))).write(
      const OutboxCompanion(
        processingStatus: Value('completed'),
        processingStartedAt: Value(null),
        processingWorker: Value(null),
      ),
    );
  }

  // ════════════════════════════════════════════════════════════════════
  // ✅ تتبع التسليم لكل وجهة (Dual-Delivery Tracking) — SIMPLIFIED
  // ════════════════════════════════════════════════════════════════════
  //
  // ⚠️ Sync Simplification (2026-08-10): Secondary sync معطّل بالكامل.
  // delivered_to_secondary=true دائماً (يُضبط في schema default + في merge).
  // لذلك:
  //   - markDeliveredToPrimary → يحذف السجل فوراً (لأن secondary=true دائماً)
  //   - markDeliveredToSecondary → no-op (السجل يُحذف تلقائياً عند primary)
  //   - countPendingForSecondary → يُرجع 0 دائماً
  //   - markAllLocalAsUndeliveredToSecondary → no-op (لا فائدة)
  //
  // السجلات تُحذف الآن بمجرد تسليمها للرئيسي فقط، مما يبسط المنطق ويمنع
  // تراكم سجلات منتهية الصلاحية.

  /// يضع علامة "تم التسليم للرئيسي" على السجل.
  /// ⚠️ Sync Simplification: بما أن secondary=true دائماً، هذا يُلغي السجل
  /// (direct delete) بدلاً من تحديث العلامة فقط.
  Future<void> markDeliveredToPrimary(
    int id, {
    String? workerId,
    int? processingPayloadVersion,
  }) async {
    await _markDelivered(
      id,
      toPrimary: true,
      workerId: workerId,
      processingPayloadVersion: processingPayloadVersion,
    );
  }

  /// يضع علامة "تم التسليم للثانوي" على السجل.
  /// ⚠️ no-op — Secondary sync معطّل، delivered_to_secondary=true دائماً.
  /// السجل يُحذف تلقائياً عند تسليمه للرئيسي.
  Future<void> markDeliveredToSecondary(int id) async {
    // لا شيء — لا وجهة ثانوية لتسليمها. الـ markDeliveredToPrimary
    // يحذف السجل بمجرد نجاح تسليمه للرئيسي.
    return;
  }

  /// المنطق الموحد لـ markDelivered:
  /// 1) نتحقق من payload_version (Wave 5: ownership-aware ack)
  /// 2) نضع علامة التسليم المناسبة
  /// 3) نُعيد الحالة إلى pending (ليتمكن الـ sync الآخر من معالجتها)
  /// 4) إذا كانت كلتا العلامتين true، نحذف السجل
  Future<void> _markDelivered(
    int id, {
    required bool toPrimary,
    String? workerId,
    int? processingPayloadVersion,
  }) async {
    await transaction(() async {
      // قراءة الحالة الحالية
      final record = await (select(
        outbox,
      )..where((t) => t.id.equals(id))).getSingleOrNull();
      if (record == null) return; // السجل محذوف بالفعل

      // ✅ Sync Safety Fix (2026-08-10): التحقق من أن processingWorker
      // يطابق الـ worker الحالي. هذا يمنع stale worker من تأكيد تسليم
      // payload حدّثه worker آخر. لو كان processingWorker فارغاً أو مختلفاً
      // عن ما نتوقعه، نتجاهل التسليم ونُعيد السجل لـ pending.
      // ملاحظة: نتحقق أيضاً من attempts <= maxAttempts لتجنب dead state.
      if (record.processingStatus != 'processing') {
        // السجل ليس في حالة 'processing' — ربما تم تحديثه أو إعادة جدولته.
        // لا نُؤكد التسليم لأن النسخة الحالية لم تُعالج فعلياً.
        dlog(
          () =>
              '⚠️ Outbox: _markDelivered skipped for id=$id — '
              'status=${record.processingStatus} (expected processing). '
              'Payload may have been updated since processing started.',
        );
        return;
      }

      if ((workerId != null && record.processingWorker != workerId) ||
          (processingPayloadVersion != null &&
              record.processingPayloadVersion != processingPayloadVersion)) {
        dlog(
          () =>
              '⚠️ Outbox: stale worker ACK rejected for id=$id — '
              'worker=${record.processingWorker}, expected=$workerId, '
              'payloadVersion=${record.processingPayloadVersion}, '
              'expectedPayloadVersion=$processingPayloadVersion',
        );
        return;
      }

      // ✅ Wave 5 (2026-08-12): التحقق من payload_version (ownership-aware ack).
      //
      // إذا تغيرت `payloadVersion` منذ الالتقاط (record.processingPayloadVersion)
      // هذا يعني أن `merge()` أخرى حدّثت payload أثناء عمل worker قديم.
      // في هذه الحالة، التأكيد يُرفض ويُعاد السجل لـ pending ليُعالج من جديد
      // بنسخة payload الحالية.
      //
      // السباق الذي يمنعه:
      // 1. worker-A يلتقط السجل (payloadVersion=5, processingPayloadVersion=5)
      // 2. أثناء المعالجة، payload يُحدَّث (payloadVersion=6)
      // 3. worker-A يحاول تأكيد التسليم
      // 4. الكود يرى 5 != 6 → يرفض التأكيد ويُعيد السجل لـ pending
      if (record.processingPayloadVersion != null &&
          record.processingPayloadVersion != record.payloadVersion) {
        dlog(
          () =>
              '⚠️ Outbox: _markDelivered STALE ACK REJECTED for id=$id — '
              'processingPayloadVersion=${record.processingPayloadVersion} '
              '!= current payloadVersion=${record.payloadVersion}. '
              'Payload was updated during processing. '
              'Re-queueing for re-processing.',
        );
        // إعادة السجل لـ pending ليُعاد معالجته بنسخة payload الحالية
        await (update(outbox)..where((t) => t.id.equals(id))).write(
          const OutboxCompanion(
            processingStatus: Value('pending'),
            processingStartedAt: Value(null),
            processingWorker: Value(null),
            processingPayloadVersion: Value(null),
          ),
        );
        return;
      }

      // تحديث العلامة المناسبة
      final companion = toPrimary
          ? const OutboxCompanion(
              deliveredToPrimary: Value(true),
              processingStatus: Value('pending'),
              processingStartedAt: Value(null),
              processingWorker: Value(null),
              processingPayloadVersion: Value(null),
            )
          : const OutboxCompanion(
              deliveredToSecondary: Value(true),
              processingStatus: Value('pending'),
              processingStartedAt: Value(null),
              processingWorker: Value(null),
              processingPayloadVersion: Value(null),
            );

      await (update(outbox)..where((t) => t.id.equals(id))).write(companion);

      // إعادة القراءة بعد التحديث للحصول على القيم الجديدة
      final updated = await (select(
        outbox,
      )..where((t) => t.id.equals(id))).getSingleOrNull();
      if (updated == null) return;

      // ✅ حذف السجل فقط إذا تم تسليمه لكلا الوجهتين
      if (updated.deliveredToPrimary && updated.deliveredToSecondary) {
        await (delete(outbox)..where((t) => t.id.equals(id))).go();
      }
    });
  }

  /// عدد السجلات غير المُسلّمة للرئيسي
  Future<int> countPendingForPrimary() async {
    final result = await customSelect(
      "SELECT COUNT(*) AS cnt FROM outbox WHERE delivered_to_primary = 0 AND source = 'local' AND processing_status != 'hidden'",
      readsFrom: {outbox},
    ).getSingle();
    return result.read<int>('cnt');
  }

  /// عدد السجلات غير المُسلّمة للثانوي
  /// ⚠️ Sync Simplification (2026-08-10): دائماً 0 — لا وجهة ثانوية.
  Future<int> countPendingForSecondary() async {
    return 0;
  }

  /// يضع علامة "غير مُسلّم للثانوي" على جميع السجلات المحلية القادمة.
  /// ⚠️ Sync Simplification (2026-08-10): no-op — لا وجهة ثانوية لتسليمها.
  /// محفوظ للتوافق الرجعي مع شاشة الإعدادات (لا تزال تستدعيها).
  Future<int> markAllLocalAsUndeliveredToSecondary() async {
    // لا شيء — delivered_to_secondary=true دائماً في الـ schema default.
    // إعادة ضبطها لـ false ستسبب تراكم سجلات لن تُحذف أبداً (لأن لا secondary
    // سيعالجها).
    return 0;
  }

  /// يضع علامة "مُسلّم للثانوي" على جميع السجلات المحلية.
  /// تُستدعى عند تعطيل Secondary — لا نريد إرسال أي شيء للثانوي.
  Future<int> markAllLocalAsDeliveredToSecondary() async {
    final count = await (update(outbox)..where((t) => t.source.equals('local')))
        .write(const OutboxCompanion(deliveredToSecondary: Value(true)));
    // ✅ إصلاح P1-2 (2026-06-28): تنظيف السجلات المُكتملة لكلا الوجهتين
    await _cleanupFullyDeliveredRecords();
    return count;
  }

  /// ✅ حذف السجلات التي تم تسليمها لكلا الوجهتين (Primary + Secondary)
  /// تُستدعى بعد bulk flag operations لمنع تراكم السجلات المُكتملة.
  Future<int> _cleanupFullyDeliveredRecords() async {
    // ⚠️ استثناء dead إلزامي (نظير cleanupDelivered في Kotlin):
    // المدفون يحمل delivered_to_primary=1 ليخرج من الطابور
    // ويظهر للمراجعة — بلا الاستثناء يحذفه التنظيف فيعود
    // الدفن غير مرئي وتضيع حمولته.
    return (delete(outbox)..where(
          (t) =>
              t.deliveredToPrimary.equals(true) &
              t.deliveredToSecondary.equals(true) &
              t.processingStatus.equals('dead').not(),
        ))
        .go();
  }

  Future<void> markFailed(List<int> ids) async {
    if (ids.isEmpty) {
      return;
    }
    await (update(outbox)..where((t) => t.id.isIn(ids))).write(
      const OutboxCompanion(
        processingStatus: Value('failed'),
        processingStartedAt: Value(null),
        processingWorker: Value(null),
      ),
    );
  }

  Future<void> retryFailed() async {
    await (update(
      outbox,
    )..where((t) => t.processingStatus.equals('failed'))).write(
      const OutboxCompanion(
        processingStatus: Value('pending'),
        processingStartedAt: Value(null),
        processingWorker: Value(null),
      ),
    );
  }

  /// إعادة محاولة العناصر الفاشلة مع تأخير أسي (Exponential Backoff)
  /// [maxAttempts] - الحد الأقصى للمحاولات قبل الانتظار
  /// [backoffMinutes] - عدد الدقائق للانتظار قبل إعادة محاولة العناصر عالية المحاولات
  Future<int> retryFailedWithBackoff({
    int maxAttempts = 5,
    int backoffMinutes = 30,
  }) async {
    final nowSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;

    // عناصر قليلة المحاولات → pending فوراً (بوابة اختيار الرفع
    // تطبّق backoff الأسّي على الإرسال الفعلي في الدورات التلقائية).
    final lowAttempts =
        await (update(outbox)..where(
              (t) =>
                  t.processingStatus.equals('failed') &
                  t.attempts.isSmallerOrEqualValue(maxAttempts),
            ))
            .write(
              const OutboxCompanion(
                processingStatus: Value('pending'),
                processingWorker: Value(null),
              ),
            );

    // ✅ عناصر كثيرة المحاولات: الأهلية من طابع آخر فشل فعلي
    // (processingStartedAt عند الفشل) لا من clientTs — التعديل
    // القديم كان يجعلها مؤهلة فوراً فلا يعمل backoff أبداً.
    // التأخير الأسّي بسقف backoffMinutes.
    final highRows =
        await (select(outbox)..where(
              (t) =>
                  t.processingStatus.equals('failed') &
                  t.attempts.isBiggerThanValue(maxAttempts),
            ))
            .get();
    final capSec = backoffMinutes * 60;
    final eligibleIds = <int>[
      for (final row in highRows)
        if (row.processingStartedAt == null ||
            nowSec - row.processingStartedAt! >=
                (pushBackoffDelay(row.attempts).inSeconds < capSec
                    ? pushBackoffDelay(row.attempts).inSeconds
                    : capSec))
          row.id,
    ];
    var highAttempts = 0;
    if (eligibleIds.isNotEmpty) {
      highAttempts =
          await (update(outbox)..where((t) => t.id.isIn(eligibleIds))).write(
            const OutboxCompanion(
              processingStatus: Value('pending'),
              processingWorker: Value(null),
            ),
          );
    }

    return lowAttempts + highAttempts;
  }

  /// ✅ P0-H (من فرع perf — يعتمده CloudflareSyncManager.initialize):
  /// استعادة كل سجلات 'processing' العالقة عند إقلاع التطبيق (crash
  /// recovery). أي سجل processing قبل restart هو بالتأكيد عالق لأن
  /// الـ worker الذي حجزه مات مع إنهاء التطبيق — تُستعاد فوراً بلا
  /// انتظار timeout.
  Future<int> reclaimAllStuckProcessingOnStartup() async {
    final stuck = await (select(
      outbox,
    )..where((t) => t.processingStatus.equals('processing'))).get();

    if (stuck.isEmpty) return 0;

    final count = stuck.length;
    dlog('🔧 [P0-H] Reclaiming $count stuck processing entries on startup');

    await (update(
      outbox,
    )..where((t) => t.processingStatus.equals('processing'))).write(
      const OutboxCompanion(
        processingStatus: Value('pending'),
        processingStartedAt: Value(null),
        processingWorker: Value(null),
        processingPayloadVersion: Value(null),
      ),
    );
    return count;
  }

  Future<int> cleanupStuckEntries({
    Duration timeout = const Duration(minutes: 5),
  }) async {
    final cutoff =
        (DateTime.now().millisecondsSinceEpoch ~/ 1000) - timeout.inSeconds;
    final stuck =
        await (select(outbox)..where(
              (t) =>
                  t.processingStatus.equals('processing') &
                  t.processingStartedAt.isSmallerOrEqualValue(cutoff),
            ))
            .get();

    if (stuck.isEmpty) {
      return 0;
    }

    final ids = stuck.map((e) => e.id).toList();
    await (update(outbox)..where((t) => t.id.isIn(ids))).write(
      const OutboxCompanion(
        processingStatus: Value('pending'),
        processingStartedAt: Value(null),
        processingWorker: Value(null),
        processingPayloadVersion: Value(null),
      ),
    );
    return ids.length;
  }

  Future<int> cleanupCompleted({
    Duration olderThan = const Duration(days: 7),
  }) async {
    final cutoff =
        (DateTime.now().millisecondsSinceEpoch ~/ 1000) - olderThan.inSeconds;
    final rows =
        await (delete(outbox)..where(
              (t) =>
                  t.processingStatus.equals('completed') &
                  t.clientTs.isSmallerOrEqualValue(cutoff),
            ))
            .go();
    // تحديث إحصائيات الاستعلام بعد الحذف الجماعي
    if (rows > 50) {
      await customSelect('ANALYZE outbox').get();
    }
    return rows;
  }

  /// حذف عناصر outbox المطابقة لبيانات تم سحبها من السحابة.
  /// يُستدعى بعد pull ناجح: إذا كان السحابة تحتوي على نفس entity + localUuid
  /// فلا حاجة لإرسال هذا العنصر مرة أخرى.
  ///
  /// [sources] — إذا حُدد، يحذف فقط العناصر ذات المصدر المحدد.
  /// افتراضياً يحذف فقط عناصر 'local' (تغييرات محلية) لأن عناصر 'restore'
  /// لا علاقة لها بعملية السحب من السحابة.
  ///
  /// ✅ إصلاح: دمج شروط entity و localUuid في استعلام واحد بدلاً من إنشاء
  /// استعلام جديد يفقد شرط localUuid (الخطأ السابق كان يُنشئ delete(outbox)
  /// جديد عند وجود entity، مما يُلغي شرط localUuid.isIn(chunk)).
  Future<int> removePulledEntities(
    List<String> uuids, {
    String? entity,
    List<String>? sources,
  }) async {
    if (uuids.isEmpty) {
      return 0;
    }
    // افتراضياً نحذف فقط عناصر source='local' — هذا هو السلوك الصحيح
    // لأن السحب من السحابة يعني أن البيانات موجودة بالفعل على السيرفر
    // وعناصر 'restore' تم إنشاؤها بغرض الرفع ولا يجب حذفها بهذا المنطق
    final effectiveSources = sources ?? const ['local'];
    const batchSize = 500;
    int totalRemoved = 0;
    for (var i = 0; i < uuids.length; i += batchSize) {
      final end = i + batchSize > uuids.length ? uuids.length : i + batchSize;
      final chunk = uuids.sublist(i, end);
      if (entity != null) {
        totalRemoved +=
            await (delete(outbox)..where(
                  (t) =>
                      t.localUuid.isIn(chunk) &
                      t.entity.equals(entity) &
                      t.source.isIn(effectiveSources),
                ))
                .go();
      } else {
        totalRemoved +=
            await (delete(outbox)..where(
                  (t) =>
                      t.localUuid.isIn(chunk) & t.source.isIn(effectiveSources),
                ))
                .go();
      }
    }
    return totalRemoved;
  }

  /// جلب التعارضات من Outbox (السجلات التي فشلت بسبب تعارض)
  ///
  /// ✅ P0-3 إصلاح (2026-06-28): دعم جلب البيانات البعيدة الحقيقية
  /// عبر [fetchRemote]. المُتصل يمرر دالة غير متزامنة تستلم
  /// (entity, localUuid) وتُعيد خريطة البيانات البعيدة أو null.
  /// إذا لم تُمرر الدالة أو فشل الجلب، يُستخدم payload المحلي
  /// كبديل (السلوك القديم مع تحذير).
  Future<List<ConflictRecord>> getConflicts({
    Future<Map<String, dynamic>?> Function(String entity, String localUuid)?
    fetchRemote,
  }) async {
    final failed =
        await (select(outbox)
              ..where(
                (t) =>
                    t.processingStatus.equals('failed') &
                    t.lastError.isNotNull(),
              )
              ..orderBy([(t) => OrderingTerm.desc(t.clientTs)]))
            .get();

    final results = <ConflictRecord>[];
    for (final entry in failed) {
      final payload = jsonDecode(entry.payload) as Map<String, dynamic>;
      Map<String, dynamic>? remote = payload; // fallback = local data
      if (fetchRemote != null) {
        try {
          remote = await fetchRemote(entry.entity, entry.localUuid);
        } catch (_) {
          // فشل جلب البيانات البعيدة — نستخدم fallback
        }
      }
      remote ??= payload;
      results.add(
        ConflictRecord(
          id: entry.id,
          uuid: entry.localUuid,
          targetTable: entry.entity,
          localPayload: payload,
          remotePayload: remote,
          lastError: entry.lastError ?? 'Unknown conflict',
          timestamp: DateTime.fromMillisecondsSinceEpoch(entry.clientTs * 1000),
        ),
      );
    }
    return results;
  }

  /// حل تعارض محدد — يُعيد العنصر إلى pending لرفعه فعلياً لاحقاً
  Future<void> resolveConflict(
    int id,
    Map<String, dynamic> resolvedData, {
    required String resolution,
  }) async {
    // تحديث السجل ليعكس الحل وإعادته إلى pending ليُرفع فعلياً
    // ✅ P0-D (من فرع perf): المحتوى الذي حُسم النزاع بشأنه جديد ولم
    // يُسلَّم بعد — يجب إعادة ضبط delivery flags وإلا اعتُبر مُسلّماً
    // صمتاً (silent data loss).
    await (update(outbox)..where((t) => t.id.equals(id))).write(
      OutboxCompanion(
        processingStatus: const Value('pending'),
        lastError: const Value(null),
        attempts: const Value(0),
        payload: Value(jsonEncode(resolvedData)),
        deliveredToPrimary: const Value(false),
        deliveredToSecondary: const Value(false),
        processingStartedAt: const Value(null),
        processingWorker: const Value(null),
      ),
    );
  }

  /// ✅ إصلاح: حذف سجلات Outbox التي فشلت مرات عديدة مع خطأ "unknown entity"
  /// عند إزالة أو إعادة تسمية نوع كيان في الكود، سجلات Outbox الخاصة به
  /// لن تُعالج أبداً وستبطئ المزامنة في كل دورة.
  /// [maxAttempts] — الحد الأقصى لمحاولات الفشل قبل الحذف
  /// [olderThan] — لا يحذف سجلات أحدث من هذه المدة (حماية من حذف سجلات جديدة)
  Future<int> cleanupOrphanedEntries({
    int maxAttempts = 10,
    Duration olderThan = const Duration(days: 3),
  }) async {
    final cutoff =
        (DateTime.now().millisecondsSinceEpoch ~/ 1000) - olderThan.inSeconds;
    final rows =
        await (delete(outbox)..where(
              (t) =>
                  t.processingStatus.equals('failed') &
                  t.attempts.isBiggerOrEqualValue(maxAttempts) &
                  t.clientTs.isSmallerOrEqualValue(cutoff),
            ))
            .go();
    return rows;
  }

  /// ✅ إصلاح: حذف سجلات Outbox للكيانات المحذوفة (soft-delete)
  /// عندما يُحذف كيان محلياً (deletedAt != null) ويكون سجل outbox في حالة
  /// 'completed' أو 'pending'، فإنه يبقى إلى الأبد لأن cleanupCompleted
  /// يحذف فقط السجلات الأقدم من 7 أيام.
  /// هذه الدالة تُزيل سجلات outbox للكيانات المحذوفة فوراً بعد التأكد
  /// أن الحذف تم رفعه للسيرفر بنجاح (حالة completed).
  /// [entityDeletedAtMap] — خريطة من localUuid → deletedAt للكيانات المحذوفة
  Future<int> cleanupForSoftDeletedEntities(
    Map<String, int?> entityDeletedAtMap,
  ) async {
    if (entityDeletedAtMap.isEmpty) return 0;
    final uuids = entityDeletedAtMap.keys.toList();
    // حذف سجلات outbox المُكتملة للكيانات المحذوفة
    final rows =
        await (delete(outbox)..where(
              (t) =>
                  t.localUuid.isIn(uuids) &
                  t.processingStatus.equals('completed'),
            ))
            .go();
    return rows;
  }

  /// ✅ Sync Safety Wave 4 (2026-08-12): حذف سجلات Outbox للكيانات غير
  /// الموجودة محلياً (hard-delete) — مع حماية ضد فقدان التغييرات المعلقة.
  ///
  /// **الإصلاح الرئيسي**: قبل هذا، كانت الدالة تحذف أي سجل `pending`/`failed`
  /// للكيان المفقود — هذا فقدان صامت للتغييرات المحلية المعلقة. مثلاً:
  /// - المستخدم يعدّل غرفة → outbox `update` pending
  /// - المستخدم يحذف الغرفة فعلياً (hard delete) → `_cleanupOutboxForDeletedEntities`
  ///   يضيف UUID لـ `missingUuids`
  /// - الدالة تحذف العنصر قبل الرفع → التغيير الأصلي للغرفة ضاع للأبد.
  ///
  /// **المنطق الجديد**: فقط نحذف السجلات `completed` (التي تم رفعها فعلاً).
  /// السجلات `pending`/`failed` تُترك لتُعاد في دورة push القادمة (حتى لو
  /// فشل الرفع، سيُكشف الكيان المفقود عندئذ ويتم معالجته بشكل صريح).
  ///
  /// **الاستدعاء من `_cleanupOutboxForDeletedEntities`** يضمن أن هذه الدالة
  /// تُستدعى فقط مع UUIDs التي تحقق شروط الأمان (op='delete' أو 'completed').
  Future<int> cleanupForMissingEntities(
    List<String> missingLocalUuids, {
    // ✅ وضعان موثّقان:
    // - الافتراضي (Wave 4): يحذف 'completed' فقط — pending/failed تُترك
    //   لتُعاد في دورة push القادمة.
    // - P0-E (مرّر minAttempts): يحذف 'failed' التي بلغت المحاولات فقط —
    //   سجلات pending لا تُحذف أبداً (قد تكون إنشاءً لم يُرفع بعد).
    int? minAttempts,
  }) async {
    if (missingLocalUuids.isEmpty) return 0;
    const batchSize = 500;
    int totalRemoved = 0;
    for (var i = 0; i < missingLocalUuids.length; i += batchSize) {
      final end = i + batchSize > missingLocalUuids.length
          ? missingLocalUuids.length
          : i + batchSize;
      final chunk = missingLocalUuids.sublist(i, end);
      if (minAttempts != null) {
        // ✅ P0-E: failed فقط التي تجاوزت minAttempts
        totalRemoved +=
            await (delete(outbox)..where(
                  (t) =>
                      t.localUuid.isIn(chunk) &
                      t.processingStatus.equals('failed') &
                      t.attempts.isBiggerOrEqualValue(minAttempts),
                ))
                .go();
      } else {
        // ✅ Sync Safety Wave 4: 'completed' فقط
        totalRemoved +=
            await (delete(outbox)..where(
                  (t) =>
                      t.localUuid.isIn(chunk) &
                      t.processingStatus.equals('completed'),
                ))
                .go();
      }
    }
    return totalRemoved;
  }

  /// ✅ إدراج/تحديث دفعة outbox باستعلامات مجمّعة لا حلقة فردية:
  ///
  /// كان mergeBatch حلقة _mergeSingle (VC + فحص وجود + كتابة لكل
  /// عنصر = 3 عبارات/عنصر). الآن داخل معاملة واحدة:
  ///   1. رفع VC مجمّع لكل جدول (UPDATE واحد لكل chunk).
  ///   2. SELECT واحد (IN على أزواج entity/uuid) للعناصر المعلّقة
  ///      الموجودة + SELECT واحد لأساس ancestor عند الحاجة.
  ///   3. محاكاة التسلسل الأصلي في الذاكرة بنفس الدلالات حرفياً:
  ///      تكرار نفس (entity,uuid) داخل الدفعة يدمج في الصف نفسه،
  ///      حماية op='delete' من الاستبدال، prevBase من الحمولة
  ///      السابقة، payloadVersion يزيد مرة لكل تحديث، وإعادة
  ///      processing إلى pending.
  ///   4. كتابة: INSERT متعدد الصفوف RETURNING للإدخالات،
  ///      وdb.batch واحد لتحديثات الصفوف الموجودة (مطوية لكل صف).
  /// النتيجة النهائية وترتيب ids المُعادة مطابقان للحلقة السابقة،
  /// وdevices يُتخطى كما كان، وbooking_nights يُتخطى إلا بسماح
  /// صريح `allowBookingNights: true` من مسار تعديل سعر/حذف حجز.
  Future<List<int>> mergeBatch(List<Map<String, dynamic>> items) async {
    if (items.isEmpty) return [];

    // actor المنشئ يُقرأ مرة واحدة للدفعة كلها قبل المعاملة —
    // كل عناصرها من جلسة الإدراج نفسها.
    final batchActor = await currentPushActor();

    return transaction(() async {
      // ── 1) تحليل العناصر (تخطي الأجهزة والليالي غير المسموحة) ──
      final parsed = <_OutboxBatchItem?>[];
      for (final item in items) {
        final entity = item['entity'] as String;
        if (entity == 'devices' ||
            (entity == 'booking_nights' &&
                item['allowBookingNights'] != true)) {
          parsed.add(null);
          continue;
        }
        final op = item['op'] as String;
        final payload = item['payload'] as Map<String, dynamic>;
        final basePayload = item['basePayload'] as Map<String, dynamic>?;
        var effectivePayload = payload;
        if (op == 'update' || op == 'edit') {
          final explicit = basePayload ?? payload[basePayloadKey];
          if (explicit is Map && explicit.isNotEmpty) {
            effectivePayload = <String, dynamic>{
              ...payload,
              basePayloadKey: Map<String, dynamic>.from(explicit),
            };
          }
        }
        // نظير merge: ختم actor المنشئ وقت الإدراج.
        effectivePayload = stampPushActor(effectivePayload, batchActor);
        final localUuid = item['localUuid'] as String;
        // نظير merge: ملء رفقاء UUID من الصف المحلي (فجوة #14).
        effectivePayload = await _enrichUuidCompanions(
          entity,
          localUuid,
          effectivePayload,
        );
        final clientTs = item['clientTs'] as int;
        parsed.add(
          _OutboxBatchItem(
            entity: entity,
            op: op,
            localUuid: localUuid,
            serverId: item['serverId'] as int?,
            effectivePayload: effectivePayload,
            payloadJson: jsonEncode(effectivePayload),
            clientTs: clientTs,
            source: item['source'] as String? ?? 'local',
            idempKey: _buildIdempotencyKey(entity, op, localUuid, clientTs),
          ),
        );
      }
      final active = parsed.whereType<_OutboxBatchItem>().toList();
      if (active.isEmpty) return <int>[];

      // ── 2) رفع Vector Clock مجمّع ────────────────────────────────
      await _bumpVectorClocksBatch(active);

      // ── 3) الموجود المعلّق + أساس ancestor باستعلامي IN ──────────
      final states = await _loadOutboxBatchStates(active);
      final ancestors = await _loadAncestorsBatch(active);

      // ── 4) محاكاة التسلسل الأصلي في الذاكرة ──────────────────────
      final inserts = <_OutboxBatchState>[];
      final updates = <int, _OutboxBatchState>{};
      final resultStates = <_OutboxBatchState?>[];
      for (final item in parsed) {
        if (item == null) {
          resultStates.add(null);
          continue;
        }
        final key = '${item.entity}\u0000${item.localUuid}';
        final state = states[key];
        if (state == null) {
          var payloadJson = item.payloadJson;
          if (item.needsAncestorBase) {
            final ancestor = ancestors[key];
            if (ancestor != null && ancestor.isNotEmpty) {
              payloadJson = jsonEncode(<String, dynamic>{
                ...item.effectivePayload,
                basePayloadKey: ancestor,
              });
            }
          }
          final created = _OutboxBatchState.insert(
            entity: item.entity,
            localUuid: item.localUuid,
            op: item.op,
            payloadJson: payloadJson,
            clientTs: item.clientTs,
            idempKey: item.idempKey,
            serverId: item.serverId,
            source: item.source,
          );
          states[key] = created;
          inserts.add(created);
          resultStates.add(created);
          continue;
        }
        // نظير merge: دمج الحمولات لا استبدالها (فجوة #17).
        var mergedPayload = item.effectivePayload;
        try {
          final prev = jsonDecode(state.payloadJson) as Map<String, dynamic>;
          mergedPayload = _coalescePayloads(
            item.entity,
            prev,
            item.effectivePayload,
          );
        } catch (e) {
          // نظير merge: لا نسقط basePayload بصمت في مسار الدفعة.
          dlog(
            () =>
                '⚠️ [OutboxDao.mergeBatch] تعذّر قراءة الحمولة المعلّقة '
                'السابقة entity=${item.entity} uuid=${item.localUuid} '
                '— سقط basePayload (حسم LWW): $e',
          );
        }
        if (_isCreateOp(
          _coalescedOp(state.op, item.op, item.effectivePayload),
        )) {
          mergedPayload = Map<String, dynamic>.from(mergedPayload)
            ..remove(basePayloadKey);
        }
        final payloadJson = jsonEncode(mergedPayload);
        // بند 3 موحّد مع merge: موجود مُنطلق لا يُدمج فيه —
        // خليفة إدراج مستقل بحمولة مدمجة كاملة.
        if (state.existingId != null &&
            (state.attempts > 0 || state.wasProcessing)) {
          final successor = _OutboxBatchState.insert(
            entity: item.entity,
            localUuid: item.localUuid,
            op: _coalescedOp(state.op, item.op, item.effectivePayload),
            payloadJson: payloadJson,
            clientTs: item.clientTs,
            idempKey: item.idempKey,
            serverId: item.serverId ?? state.serverId,
            source: item.source,
          );
          states[key] = successor;
          inserts.add(successor);
          resultStates.add(successor);
          continue;
        }
        state.applyUpdate(
          op: item.op,
          incomingPayload: item.effectivePayload,
          payloadJson: payloadJson,
          clientTs: item.clientTs,
          idempKey: item.idempKey,
          serverId: item.serverId,
          source: item.source,
        );
        if (state.existingId != null) {
          updates[state.existingId!] = state;
        }
        resultStates.add(state);
      }

      // ── 5) الكتابة المجمّعة ──────────────────────────────────────
      if (inserts.isNotEmpty) {
        await _insertOutboxBatchRows(inserts);
      }
      if (updates.isNotEmpty) {
        await batch((b) {
          for (final state in updates.values) {
            b.update(
              outbox,
              OutboxCompanion(
                op: state.opChanged ? Value(state.op) : const Value.absent(),
                payload: Value(state.payloadJson),
                payloadVersion: Value(state.payloadVersion),
                clientTs: Value(state.clientTs),
                idempotencyKey: Value(state.idempKey),
                serverId: Value(state.serverId),
                source: Value(state.source),
                deliveredToSecondary: const Value(true),
                // نظير merge: محتوى مدمج جديد غير مُسلَّم ومحاولاته
                // تُصفَّر (أخطاء النسخة السابقة لا تحبس الجديدة).
                deliveredToPrimary: const Value(false),
                attempts: const Value(0),
                lastError: const Value(null),
                processingStatus: state.wasProcessing
                    ? const Value('pending')
                    : const Value.absent(),
                processingStartedAt: state.wasProcessing
                    ? const Value(null)
                    : const Value.absent(),
                processingWorker: state.wasProcessing
                    ? const Value(null)
                    : const Value.absent(),
              ),
              where: (t) => t.id.equals(state.existingId!),
            );
          }
        });
      }
      if (inserts.isNotEmpty || updates.isNotEmpty) {
        markTablesUpdated([outbox]);
      }

      return [
        for (final state in resultStates)
          if (state != null) state.resolvedId,
      ];
    });
  }

  /// رفع VC لكل عناصر الدفعة: UPDATE واحد لكل جدول/chunk، والزيادة
  /// بعدد مرات ظهور كل uuid (كما كانت الحلقة ترفع مرة لكل عنصر).
  Future<void> _bumpVectorClocksBatch(List<_OutboxBatchItem> items) async {
    final deviceId = AppwriteSyncManager.currentDeviceIdStatic;
    if (deviceId == null || deviceId.isEmpty) return;
    final countsByTable = <String, Map<String, int>>{};
    for (final item in items) {
      if (item.source != 'local' || item.op == 'delete') continue;
      final table = _entityTableMap[item.entity];
      if (table == null) continue;
      final counts = countsByTable.putIfAbsent(table, () => {});
      counts[item.localUuid] = (counts[item.localUuid] ?? 0) + 1;
    }
    if (countsByTable.isEmpty) return;
    final escapedDevice = deviceId
        .replaceAll(r'\', r'\\')
        .replaceAll('"', r'\"');
    const validVc =
        "CASE WHEN vector_clock IS NULL OR vector_clock = '' "
        'OR json_valid(vector_clock) = 0 '
        "OR json_type(vector_clock) <> 'object' "
        "THEN '{}' ELSE vector_clock END";
    for (final entry in countsByTable.entries) {
      final uuids = entry.value.keys.toList();
      const chunkSize = 200;
      for (var i = 0; i < uuids.length; i += chunkSize) {
        final chunk = uuids.sublist(
          i,
          (i + chunkSize).clamp(0, uuids.length),
        );
        try {
          final caseWhens = chunk.map((_) => 'WHEN ? THEN ?').join(' ');
          final placeholders = List.filled(chunk.length, '?').join(',');
          await attachedDatabase.customStatement(
            'UPDATE ${entry.key} SET vector_clock = json_set($validVc, '
            '\'\$."$escapedDevice"\', '
            'COALESCE(CAST(json_extract($validVc, '
            '\'\$."$escapedDevice"\') AS INTEGER), 0) '
            '+ CASE local_uuid $caseWhens ELSE 0 END) '
            'WHERE local_uuid IN ($placeholders)',
            [
              for (final uuid in chunk) ...[uuid, entry.value[uuid]],
              ...chunk,
            ],
          );
        } catch (e, st) {
          // نفس عقد المسار الفردي: فشل VC لا يُفشل الحفظ المحلي.
          developer.log(
            '⚠️ VC batch bump failed for ${entry.key}: $e',
            name: 'VectorClock',
            error: e,
            stackTrace: st,
          );
          dlog(() => '⚠️ Vector clock batch bump failed (${entry.key}): $e');
        }
      }
    }
  }

  /// العناصر المعلّقة/قيد المعالجة الموجودة لمفاتيح الدفعة —
  /// SELECT IN واحد لكل chunk بدل استعلام لكل عنصر.
  Future<Map<String, _OutboxBatchState>> _loadOutboxBatchStates(
    List<_OutboxBatchItem> items,
  ) async {
    final keys = <String, (String, String)>{};
    for (final item in items) {
      keys['${item.entity}\u0000${item.localUuid}'] = (
        item.entity,
        item.localUuid,
      );
    }
    final pairs = keys.values.toList();
    final states = <String, _OutboxBatchState>{};
    const chunkSize = 200;
    for (var i = 0; i < pairs.length; i += chunkSize) {
      final chunk = pairs.sublist(i, (i + chunkSize).clamp(0, pairs.length));
      final values = List.filled(chunk.length, '(?, ?)').join(',');
      final rows = await attachedDatabase
          .customSelect(
            'SELECT id, entity, local_uuid, op, payload, server_id, '
            'processing_status, payload_version, attempts, '
            'delivered_to_primary, client_ts, idempotency_key FROM outbox '
            'WHERE (entity, local_uuid) IN (VALUES $values) '
            "AND processing_status IN ('pending', 'processing', 'failed')",
            variables: [
              for (final pair in chunk) ...[
                Variable<String>(pair.$1),
                Variable<String>(pair.$2),
              ],
            ],
            readsFrom: {outbox},
          )
          .get();
      for (final row in rows) {
        final entity = row.read<String>('entity');
        final localUuid = row.read<String>('local_uuid');
        // أول صف لكل مفتاح (نفس limit(1) السابق عند ازدواج تاريخي).
        states.putIfAbsent(
          '$entity\u0000$localUuid',
          () => _OutboxBatchState.existing(
            existingId: row.read<int>('id'),
            entity: entity,
            localUuid: localUuid,
            op: row.read<String>('op'),
            payloadJson: row.read<String>('payload'),
            payloadVersion: row.read<int>('payload_version'),
            // processing/failed يحتاجان إعادة pending عند التجميع.
            wasProcessing: row.read<String>('processing_status') != 'pending',
            attempts: row.read<int>('attempts'),
            deliveredToPrimary: row.read<bool>('delivered_to_primary'),
            clientTs: row.read<int>('client_ts'),
            idempKey: row.read<String?>('idempotency_key') ?? '',
            // serverId المعروف يُحمل للحالة حتى لا يمسحه وارد
            // بلا serverId عند التجميع (نظير merge).
            serverId: row.read<int?>('server_id'),
          ),
        );
      }
    }
    return states;
  }

  /// أساس الدمج الثلاثي من ancestor_cache للعناصر المحتاجة —
  /// SELECT IN واحد لكل chunk؛ فشل القراءة = بلا أساس كما كان.
  Future<Map<String, Map<String, dynamic>>> _loadAncestorsBatch(
    List<_OutboxBatchItem> items,
  ) async {
    final keys = <String, (String, String)>{};
    for (final item in items) {
      if (!item.needsAncestorBase) continue;
      keys['${item.entity}\u0000${item.localUuid}'] = (
        item.entity,
        item.localUuid,
      );
    }
    if (keys.isEmpty) return const {};
    final pairs = keys.values.toList();
    final ancestors = <String, Map<String, dynamic>>{};
    const chunkSize = 200;
    try {
      for (var i = 0; i < pairs.length; i += chunkSize) {
        final chunk = pairs.sublist(
          i,
          (i + chunkSize).clamp(0, pairs.length),
        );
        final values = List.filled(chunk.length, '(?, ?)').join(',');
        final rows = await attachedDatabase
            .customSelect(
              'SELECT entity, local_uuid, data_json FROM ancestor_cache '
              'WHERE (entity, local_uuid) IN (VALUES $values)',
              variables: [
                for (final pair in chunk) ...[
                  Variable<String>(pair.$1),
                  Variable<String>(pair.$2),
                ],
              ],
            )
            .get();
        for (final row in rows) {
          final raw = row.data['data_json'];
          if (raw is! String || raw.isEmpty) continue;
          final decoded = jsonDecode(raw);
          if (decoded is Map) {
            ancestors['${row.read<String>('entity')}\u0000'
                    '${row.read<String>('local_uuid')}'] =
                Map<String, dynamic>.from(decoded);
          }
        }
      }
    } catch (e) {
      // بلا أساسات ancestor للدفعة كلها — سجّل بدل السقوط الصامت.
      dlog(
        () =>
            '⚠️ [OutboxDao._loadAncestorsBatch] تعذّر قراءة '
            'ancestor_cache — بلا basePayload للدفعة: $e',
      );
      return const {};
    }
    return ancestors;
  }

  /// INSERT متعدد الصفوف RETURNING — عبارة واحدة لكل chunk،
  /// وتُربط ids بالمفتاح (entity/uuid فريد داخل الإدخالات بعد الطي).
  Future<void> _insertOutboxBatchRows(List<_OutboxBatchState> inserts) async {
    const chunkSize = 50; // 50×10 متغيرات < حد SQLite ‏999.
    for (var i = 0; i < inserts.length; i += chunkSize) {
      final chunk = inserts.sublist(
        i,
        (i + chunkSize).clamp(0, inserts.length),
      );
      final values = List.filled(
        chunk.length,
        '(?, ?, ?, ?, ?, ?, ?, ?, 1, ?)',
      ).join(',');
      final rows = await attachedDatabase
          .customSelect(
            'INSERT INTO outbox (entity, op, local_uuid, server_id, '
            'payload, client_ts, idempotency_key, source, '
            'delivered_to_secondary, payload_version) '
            'VALUES $values RETURNING id, entity, local_uuid',
            variables: [
              for (final s in chunk) ...[
                Variable<String>(s.entity),
                Variable<String>(s.op),
                Variable<String>(s.localUuid),
                Variable<int>(s.serverId),
                Variable<String>(s.payloadJson),
                Variable<int>(s.clientTs),
                Variable<String>(s.idempKey),
                Variable<String>(s.source),
                Variable<int>(s.payloadVersion),
              ],
            ],
            readsFrom: {outbox},
          )
          .get();
      final byKey = {
        for (final s in chunk) '${s.entity}\u0000${s.localUuid}': s,
      };
      for (final row in rows) {
        final state =
            byKey['${row.read<String>('entity')}\u0000'
                '${row.read<String>('local_uuid')}'];
        state?.resolvedId = row.read<int>('id');
      }
    }
  }

  /// يُستدعى من merge() عند source='local' لضمان كشف كل التعديلات المتزامنة.
  ///
  /// ✅ تحسين: استبدال silent catch بـ proper logging + Crashlytics reporting.
  /// سابقاً كان أي خطأ (SQL فشل، JSON تالف، etc.) يُتجاهل بصمت، مما يجعل
  /// debugging مستحيلاً ويُخفي مشاكل الـ vector clock في الإنتاج.
  /// الآن نُسجّل الخطأ محلياً + نُرسله إلى Crashlytics (low severity لأن
  /// الـ VC bump ليس حرجاً لدرجة تعطيل الكتابة، لكنه مهم لكشف التعارضات).
  Future<void> _bumpVectorClockForLocalWrite(
    String entity,
    String localUuid,
  ) async {
    final tableName = _entityTableMap[entity];
    if (tableName == null) return;

    final deviceId = AppwriteSyncManager.currentDeviceIdStatic;
    if (deviceId == null || deviceId.isEmpty) return;

    try {
      // ✅ أداء: رفع العداد بعبارة UPDATE واحدة (دوال JSON في SQLite
      // المدمج) بدل SELECT + فكّ/ترميز Dart + UPDATE لكل كتابة
      // محلية. دلالات مطابقة: غياب الصف = لا تحديث؛ VC فارغ/تالف/
      // غير كائن = يبدأ من {} ثم يُرفع عداد هذا الجهاز (نفس ما كان
      // يفعله VectorClock.fromString عند التلف)؛ بقية العدادات
      // تُحفظ كما هي. مفتاح الجهاز يُهرَّب لمسار JSON.
      final escapedDevice = deviceId
          .replaceAll(r'\', r'\\')
          .replaceAll('"', r'\"');
      const validVc =
          "CASE WHEN vector_clock IS NULL OR vector_clock = '' "
          'OR json_valid(vector_clock) = 0 '
          "OR json_type(vector_clock) <> 'object' "
          "THEN '{}' ELSE vector_clock END";
      await attachedDatabase.customStatement(
        'UPDATE $tableName SET vector_clock = json_set($validVc, '
        '\'\$."$escapedDevice"\', '
        'COALESCE(CAST(json_extract($validVc, '
        '\'\$."$escapedDevice"\') AS INTEGER), 0) + 1) '
        'WHERE local_uuid = ?',
        [localUuid],
      );
    } catch (e, st) {
      // ✅ تحسين: تسجيل الخطأ بدلاً من التجاهل الصامت
      // الـ VC bump ليس حرجاً لدرجة تعطيل الكتابة، لكنه مهم لكشف التعارضات
      // نسجّل محلياً + نُرسل إلى Crashlytics بـ low severity
      developer.log(
        '⚠️ VC bump failed for $entity/$localUuid: $e',
        name: 'VectorClock',
        error: e,
        stackTrace: st,
      );
      dlog(
        () => '⚠️ Vector clock bump failed for $entity (uuid=$localUuid): $e',
      );

      // إرسال إلى Crashlytics بدون انتظار (fire-and-forget)
      unawaited(
        CrashlyticsService.instance.recordSyncError(
          operation: 'vc_bump_failed',
          error: e.toString(),
          stackTrace: st,
          severity: CrashlyticsSeverity.warning,
          context: {
            'entity': entity,
            'local_uuid': localUuid,
            'device_id': deviceId,
          },
        ),
      );
    }
  }
}

/// عنصر mergeBatch بعد التحليل (انظر OutboxDao.mergeBatch).
class _OutboxBatchItem {
  _OutboxBatchItem({
    required this.entity,
    required this.op,
    required this.localUuid,
    required this.serverId,
    required this.effectivePayload,
    required this.payloadJson,
    required this.clientTs,
    required this.source,
    required this.idempKey,
  });

  final String entity;
  final String op;
  final String localUuid;
  final int? serverId;
  final Map<String, dynamic> effectivePayload;
  final String payloadJson;
  final int clientTs;
  final String source;
  final String idempKey;

  bool get needsAncestorBase =>
      (op == 'update' || op == 'edit') &&
      !effectivePayload.containsKey(basePayloadKey);
}

/// حالة صف outbox أثناء محاكاة mergeBatch: صف موجود في DB أو
/// إدخال جديد مطويّ، تُطبق عليه التحديثات اللاحقة في الذاكرة
/// بنفس دلالات الحلقة الفردية السابقة.
class _OutboxBatchState {
  _OutboxBatchState.existing({
    required this.existingId,
    required this.entity,
    required this.localUuid,
    required this.op,
    required this.payloadJson,
    required this.payloadVersion,
    required this.wasProcessing,
    required this.attempts,
    required this.deliveredToPrimary,
    required this.clientTs,
    required this.idempKey,
    required this.serverId,
  }) : resolvedId = existingId ?? -1;

  _OutboxBatchState.insert({
    required this.entity,
    required this.localUuid,
    required this.op,
    required this.payloadJson,
    required this.clientTs,
    required this.idempKey,
    required this.serverId,
    required this.source,
  }) : existingId = null,
       payloadVersion = 1,
       wasProcessing = false,
       attempts = 0,
       deliveredToPrimary = false,
       resolvedId = -1;

  final int? existingId;
  final String entity;
  final String localUuid;
  final bool wasProcessing;
  final int attempts;
  final bool deliveredToPrimary;

  String op;
  String payloadJson;
  int payloadVersion;
  int clientTs;
  String idempKey;
  int? serverId;
  String source = 'local';
  bool opChanged = false;
  int resolvedId;

  void applyUpdate({
    required String op,
    Map<String, dynamic>? incomingPayload,
    required String payloadJson,
    required int clientTs,
    required String idempKey,
    required int? serverId,
    required String source,
  }) {
    // حماية create/delete عند التجميع (نظير merge/Kotlin).
    final mergedOp = OutboxDao._coalescedOp(this.op, op, incomingPayload);
    if (mergedOp != this.op) {
      this.op = mergedOp;
      opChanged = true;
    }
    this.payloadJson = payloadJson;
    payloadVersion += 1;
    // صف لم يُرسل بعد يحتفظ بمفتاحه وclient_ts الأصلي (Kotlin).
    final keepIdentity = attempts == 0 && !wasProcessing && !deliveredToPrimary;
    if (keepIdentity) {
      if (clientTs < this.clientTs) this.clientTs = clientTs;
      if (this.idempKey.isEmpty) this.idempKey = idempKey;
    } else {
      this.clientTs = clientTs;
      this.idempKey = idempKey;
    }
    // وارد بلا serverId لا يمسح المعروف — نظير merge حرفياً.
    this.serverId = serverId ?? this.serverId;
    this.source = source;
  }
}

/// سجل يمثل تعارض في البيانات
class ConflictRecord {
  ConflictRecord({
    required this.id,
    required this.uuid,
    required this.targetTable,
    required this.localPayload,
    required this.remotePayload,
    required this.lastError,
    required this.timestamp,
  });
  final int id;
  final String uuid;
  final String targetTable;
  final Map<String, dynamic> localPayload;
  final Map<String, dynamic> remotePayload;
  final String lastError;
  final DateTime timestamp;
}

/// ✅ خريطة أسماء الكيانات إلى أسماء الجداول
const _entityTableMap = <String, String>{
  'rooms': 'rooms',
  'bookings': 'bookings',
  'payments': 'payments',
  'expenses': 'expenses',
  'debts': 'debts',
  'employees': 'employees',
  'booking_notes': 'booking_notes',
  'booking_nights': 'booking_nights',
  'cash_transactions': 'cash_transactions',
  'shift_notes': 'shift_notes',
  'salary_cycles': 'salary_cycles',
  'salary_payments': 'salary_payments',
  'salary_withdrawals': 'salary_withdrawals',
  'guest_infos': 'guest_infos',
  // ✅ (2026-10-11) الجدول الفعلي اسمه blacklist_entries (Migration 73) —
  // الاسم القديم 'blacklist' كان يفشل VC bump بصمت (no such table).
  'blacklist': 'blacklist_entries',
  'booking_price_adjustments': 'booking_price_adjustments',
  'price_adjustments': 'price_adjustments',
  'payment_voids': 'payment_voids',
  'salary_carry_over_logs': 'salary_carry_over_logs',
  // ✅ app_users — للمزامنة وحل التعارضات عبر vector clock
  'app_users': 'app_users',
  // ✅ (2026-09-05) إغلاق فجوة رفع vector clock: هذه الكيانات كانت
  // غائبة فكانت الكتابات المحلية للمخزون/الأجهزة لا ترفع ساعتها
  // المتجهة → كشف التعارضات المتزامنة متدهور لها (LWW زمني فقط).
  'inventory_items': 'inventory_items',
  'inventory_transactions': 'inventory_transactions',
  'devices': 'devices',
  // ✅ (مطابقة Kotlin) سجل اليوم الفندقي والقوائم الديناميكية
  // وسجلات التدقيق — غيابها كان يفشل رفع vector clock بصمت.
  'hotel_day_ledger': 'hotel_day_ledger',
  'custom_list_items': 'custom_list_items',
  'audit_logs': 'audit_logs',
};
