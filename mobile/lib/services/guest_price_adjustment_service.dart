import 'dart:convert';
import 'dart:math' as math;

import 'package:drift/drift.dart';

import '../utils/booking_payment_matcher.dart';
import '../utils/counted_payment.dart';
import '../utils/hotel_day_ticker.dart';
import '../utils/hotel_time_engine.dart';
import '../utils/id.dart';
import 'adapters/source.dart';
import 'auth_local_store.dart';
import 'booking_price_adjustment_service.dart'
    show AdjustmentMode, AdjustmentType, BookingPriceAdjustmentService;
import 'daos/outbox_dao.dart';
import 'enhanced_booking_calculation_service.dart';
import 'guest_settlement_engine.dart';
import '../utils/status_utils.dart';
import 'local_db.dart';

/// مسودة تعديل جديد من إدارة الضيوف.
class PriceAdjustmentDraft {
  const PriceAdjustmentDraft({
    required this.amount,
    required this.type,
    required this.mode,
    required this.fromDay,
    this.toDay,
    this.reason,
    this.roomNumber,
  });

  final int amount;

  /// 0 تخفيض، 1 زيادة.
  final int type;

  /// per_night أو total (المقطوع بفترة صريحة).
  final String mode;
  final DateTime fromDay;
  final DateTime? toDay;
  final String? reason;

  /// نطاق الغرفة/مقطع الإقامة صراحة؛ null = غرفة الحجز الحالية.
  /// لا يُعاد كتابة نطاق فترة تاريخية عند النقل أو التصحيح.
  final String? roomNumber;

  PriceAdjustmentDraft copyWith({DateTime? fromDay}) => PriceAdjustmentDraft(
    amount: amount,
    type: type,
    mode: mode,
    fromDay: fromDay ?? this.fromDay,
    toDay: toDay,
    reason: reason,
    roomNumber: roomNumber,
  );
}

class _Context {
  const _Context({
    required this.booking,
    required this.nights,
    required this.projectedNights,
    required this.checkinDay,
    required this.adjustments,
    required this.legacy,
    required this.paid,
    required this.futureBaseRate,
    required this.futureStartDay,
    required this.today,
    required this.moment,
  });

  final Booking booking;

  /// ليالٍ منقضية/جارية فقط — أفق الدفع والمغادرة نفسه.
  final List<SettlementNightInput> nights;

  /// أفق توقّع منفصل حتى نهاية مقترحة/مغادرة مخططة.
  final List<SettlementNightInput> projectedNights;
  final DateTime checkinDay;
  final List<BookingPriceAdjustment> adjustments;
  final LegacyDiscount legacy;
  final int paid;
  final int futureBaseRate;
  final DateTime futureStartDay;
  final DateTime today;
  final DateTime moment;
}

/// خدمة تعديلات سعر الضيف المؤرخة (خطة التسوية مراحل 1–4) — المسار
/// الوحيد لإضافة/تغيير/إيقاف/تصحيح `booking_price_adjustments` من
/// إدارة الضيوف، بنفس محرك المعاينة النقي [GuestSettlementEngine]
/// الذي تعرضه الواجهة قبل التأكيد، مطابقة لعقد Kotlin
/// `GuestPriceAdjustmentService`.
///
/// الحرّاس قبل أي كتابة: صلاحية `payments.discount` أو المدير
/// الكامل ولو بلا مفتاح، حجز مكتمل مجمّد إلا تصحيح
/// مدير رجعي، سبب إلزامي للتخفيض والرجعي، لا ليلة بأقل من ريال
/// واحد بعد جمع كل التعديلات والخصم الإرثي، تداخل فترات أو خصم
/// إرثي قائم لا يمرّان صامتاً (إقرار صريح)، وكل كتابة ذرية مع
/// إعادة بناء الليالي والإجماليات ورفعها والتدقيق في معاملة واحدة.
/// لا رد نقدي أثناء الإقامة هنا: الرصيد الدائن يبقى ويُرد عند
/// المغادرة فقط عبر مسارها القائم.
class GuestPriceAdjustmentService {
  GuestPriceAdjustmentService(this.db);

  final AppDatabase db;

  EnhancedBookingCalculationService get _calculation =>
      EnhancedBookingCalculationService(db);

  /// معاينة نقية بلا كتابة: قبل/بعد على أفق الليالي المنقضية
  /// نفسه في الدفع والمغادرة والتقارير، وتوقّع منفصل معلّم حتى
  /// نهاية الفترة المقترحة/المغادرة المخططة فلا يختلط الرقمان.
  Future<SettlementPreview> preview(
    int bookingId,
    List<BookingPriceAdjustment> afterAdjustments,
  ) async {
    final context = await _loadContext(bookingId, afterAdjustments);
    return GuestSettlementEngine.preview(
      nights: context.nights,
      beforeAdjustments: context.adjustments,
      afterAdjustments: afterAdjustments,
      legacy: context.legacy,
      paid: context.paid,
      futureBaseRate: context.futureBaseRate,
      futureStartDay: context.futureStartDay,
      todayHotelDay: context.today,
      projectedNights: _projectedWithProposed(context, afterAdjustments),
    );
  }

  /// تسوية الحجز الحالية كما هي — بطاقة التسوية بعد الحفظ.
  Future<GuestSettlement> currentSettlement(int bookingId) async {
    final context = await _loadContext(bookingId, const []);
    return GuestSettlementEngine.settle(
      nights: context.nights,
      adjustments: context.adjustments,
      legacy: context.legacy,
      paid: context.paid,
      futureBaseRate: context.futureBaseRate,
      futureStartDay: context.futureStartDay,
    );
  }

  /// التعديلات النشطة الحالية للحجز باتحاد روابطه — لقائمة الواجهة
  /// وبناء «بعد» للمعاينة من نفس مصدر الخدمة.
  Future<List<BookingPriceAdjustment>> activeAdjustments(int bookingId) async {
    final booking = await (db.select(
      db.bookings,
    )..where((b) => b.id.equals(bookingId))).getSingleOrNull();
    if (booking == null) return const [];
    final inputs = await _calculation.settlementInputs(booking);
    return inputs.adjustments;
  }

  /// إضافة زيادة/تخفيض مؤرخة جديدة بهوية UUID مستقلة.
  Future<BookingPriceAdjustment> add({
    required int bookingId,
    required PriceAdjustmentDraft draft,
    String? appliedBy,
    bool overlapAcknowledged = false,
    bool legacyAcknowledged = false,
    DateTime? now,
    String? expectedHotelDayKey,
  }) => _addInternal(
    bookingId: bookingId,
    draft: draft,
    appliedBy: appliedBy,
    overlapAcknowledged: overlapAcknowledged,
    legacyAcknowledged: legacyAcknowledged,
    operationType: 'price_adjustment_add',
    allowRetroactiveDiscount: false,
    now: now,
    expectedHotelDayKey: expectedHotelDayKey,
  );

  /// تفاوض شاشة الدفع داخل عقد التسوية نفسه لا مسار خاص: صلاحية
  /// خصم أو مدير كامل، سبب إلزامي، معاينة/تدقيق قبل-بعد، وسريان
  /// رجعي للمدير فقط. سقف التفاوض القائم 5,000/ليلة مجموعاً ومنع
  /// تكرار الضغطة خلال 10 ثوانٍ يبقيان. يعيد false عند تكرار
  /// مطابق حديث فلا تُضاعف الزيادة والدفعة تكمل.
  Future<bool> negotiate({
    required int bookingId,
    required int increasePerNight,
    required DateTime fromDay,
    required String? reason,
    String? appliedBy,
    bool overlapAcknowledged = false,
    bool legacyAcknowledged = false,
    DateTime? now,
    String? expectedHotelDayKey,
  }) async {
    await _requireEditor();
    if (increasePerNight < 1 ||
        increasePerNight > maxNegotiatedPerNightIncrease) {
      throw ArgumentError(
        'الزيادة التفاوضية يجب أن تكون بين 1 و'
        '$maxNegotiatedPerNightIncrease ريال لكل ليلة',
      );
    }
    if (reason == null || reason.trim().isEmpty) {
      throw ArgumentError('سبب التفاوض إلزامي');
    }
    var created = true;
    await db.transaction(() async {
      final (moment, actor) = await _commitGuard(
        appliedBy,
        now: now,
        expectedHotelDayKey: expectedHotelDayKey,
      );
      final context = await _loadContext(bookingId, const [], now: moment);
      if (fromDay.isBefore(context.checkinDay)) {
        throw StateError('يوم سريان التفاوض قبل يوم دخول النزيل الفندقي');
      }
      await _requireOrdinaryAllowed(
        context,
        fromDay.isBefore(context.today),
        reason,
      );
      final nowSeconds = context.moment.millisecondsSinceEpoch ~/ 1000;
      final duplicate = context.adjustments.any(
        (adj) =>
            adj.adjustmentType == 1 &&
            ((adj.adjustmentMode?.trim().isNotEmpty ?? false)
                    ? adj.adjustmentMode!.trim()
                    : 'per_night') ==
                'per_night' &&
            GuestSettlementEngine.wholeAmount(adj.amount) == increasePerNight &&
            adj.effectiveHotelDay == GuestSettlementEngine.formatDay(fromDay) &&
            (adj.reason?.contains(reason.trim()) ?? false) &&
            (adj.appliedAt ?? 0) >= nowSeconds - 10,
      );
      if (duplicate) {
        created = false;
        return;
      }
      final existingPerNight = context.adjustments
          .where(
            (adj) =>
                adj.adjustmentType == 1 &&
                ((adj.adjustmentMode?.trim().isNotEmpty ?? false)
                        ? adj.adjustmentMode!.trim()
                        : 'per_night') ==
                    'per_night' &&
                GuestSettlementEngine.coversDay(adj, fromDay),
          )
          .fold<int>(
            0,
            (sum, adj) =>
                sum +
                GuestSettlementEngine.effectiveShareForDay(
                  adj,
                  fromDay,
                  context.adjustments,
                ),
          );
      if (existingPerNight + increasePerNight > maxNegotiatedPerNightIncrease) {
        throw StateError(
          'سعر الليلة النهائي يتجاوز حد التفاوض — الزيادات '
          'السارية ($existingPerNight) + المدخلة '
          '($increasePerNight) > $maxNegotiatedPerNightIncrease. '
          'للتعديلات الأكبر استخدم إدارة الضيوف',
        );
      }
      await _addInTransaction(
        context,
        PriceAdjustmentDraft(
          amount: increasePerNight,
          type: 1,
          mode: 'per_night',
          fromDay: fromDay,
          reason: reason.trim(),
        ),
        appliedBy: actor,
        overlapAcknowledged: overlapAcknowledged,
        legacyAcknowledged: legacyAcknowledged,
        operationType: 'price_adjustment_negotiated',
        allowRetroactiveDiscount: false,
        alreadyGuarded: true,
      );
    });
    return created;
  }

  static const int maxNegotiatedPerNightIncrease = 5000;
  static const int maxNegotiatedPerNightDecrease = 3000;

  /// علامة سبب موحّدة لتعديلات التفاوض من شاشة الدفع.
  static const String negotiatedRateReason = 'تفاوض سعر الغرفة من شاشة الدفع';

  /// تخفيض تفاوضي من شاشة الدفع داخل عقد التسوية نفسه: سقف
  /// تراكمي 3,000/ليلة، سبب إلزامي، وبوابة رجعي للمدير عبر
  /// [add] — لا مسار تفاوض موازٍ خارج الخدمة.
  Future<BookingPriceAdjustment> negotiateDecrease({
    required int bookingId,
    required int decreasePerNight,
    required DateTime fromDay,
    required String? reason,
    String? appliedBy,
    bool overlapAcknowledged = false,
    bool legacyAcknowledged = false,
    DateTime? now,
    String? expectedHotelDayKey,
  }) async {
    await _requireEditor();
    if (decreasePerNight < 1 ||
        decreasePerNight > maxNegotiatedPerNightDecrease) {
      throw ArgumentError(
        'التخفيض التفاوضي يجب أن يكون بين 1 و'
        '$maxNegotiatedPerNightDecrease ريال لكل ليلة',
      );
    }
    if (reason == null || reason.trim().isEmpty) {
      throw ArgumentError('سبب التفاوض إلزامي');
    }
    // فحص السقف ومنع تكرار الضغطة والإنشاء في معاملة واحدة
    // كتفاوض الزيادة: فحص خارج المعاملة كان يقرأ قائمة قد
    // تتغير قبل الإنشاء، وضغطة مكررة خلال 10 ثوانٍ كانت
    // تصنع تخفيضاً ثانياً مطابقاً بلا حارس.
    return db.transaction(() async {
      final (moment, actor) = await _commitGuard(
        appliedBy,
        now: now,
        expectedHotelDayKey: expectedHotelDayKey,
      );
      final context = await _loadContext(bookingId, const [], now: moment);
      if (fromDay.isBefore(context.checkinDay)) {
        throw StateError('يوم سريان التفاوض قبل يوم دخول النزيل الفندقي');
      }
      await _requireOrdinaryAllowed(
        context,
        fromDay.isBefore(context.today),
        reason,
      );
      final nowSeconds = context.moment.millisecondsSinceEpoch ~/ 1000;
      for (final adj in context.adjustments) {
        if (adj.adjustmentType == 0 &&
            ((adj.adjustmentMode?.trim().isNotEmpty ?? false)
                    ? adj.adjustmentMode!.trim()
                    : 'per_night') ==
                'per_night' &&
            GuestSettlementEngine.wholeAmount(adj.amount) == decreasePerNight &&
            adj.effectiveHotelDay == GuestSettlementEngine.formatDay(fromDay) &&
            (adj.reason?.contains(reason.trim()) ?? false) &&
            (adj.appliedAt ?? 0) >= nowSeconds - 10) {
          return adj;
        }
      }
      final existingDecrease = context.adjustments
          .where(
            (adj) =>
                adj.adjustmentType == 0 &&
                ((adj.adjustmentMode?.trim().isNotEmpty ?? false)
                        ? adj.adjustmentMode!.trim()
                        : 'per_night') ==
                    'per_night' &&
                GuestSettlementEngine.coversDay(adj, fromDay),
          )
          .fold<int>(
            0,
            (sum, adj) =>
                sum -
                GuestSettlementEngine.effectiveShareForDay(
                  adj,
                  fromDay,
                  context.adjustments,
                ),
          );
      if (existingDecrease + decreasePerNight > maxNegotiatedPerNightDecrease) {
        throw StateError(
          'التعديل التراكمي يتجاوز الحد — التعديلات النشطة '
          '($existingDecrease) + المُدخل ($decreasePerNight) = '
          '${existingDecrease + decreasePerNight} > '
          '$maxNegotiatedPerNightDecrease ريال لليلة',
        );
      }
      return _addInTransaction(
        context,
        PriceAdjustmentDraft(
          amount: decreasePerNight,
          type: 0,
          mode: 'per_night',
          fromDay: fromDay,
          reason: reason.trim(),
        ),
        appliedBy: actor,
        overlapAcknowledged: overlapAcknowledged,
        legacyAcknowledged: legacyAcknowledged,
        operationType: 'price_adjustment_add',
        allowRetroactiveDiscount: false,
        alreadyGuarded: true,
      );
    });
  }

  /// خصم مبلغ من شاشة الدفع كتعديل مؤرخ `total` على الليالي
  /// المنقضية (الدخول..اليوم الفندقي) لا خصم إرثي جديد ولا
  /// تحويل صامت لقائم: سبب ومعاينة وتدقيق وحارس لا ليلة مجانية
  /// داخل الخدمة، والقائم الإرثي يبقى محسوباً بلا ازدواج.
  Future<BookingPriceAdjustment> addSettlementDiscount({
    required int bookingId,
    required int amount,
    required String? reason,
    String? appliedBy,
    bool overlapAcknowledged = false,
    bool legacyAcknowledged = false,
    String? expectedHotelDayKey,
  }) async {
    await _requireEditor();
    if (amount <= 0) {
      throw ArgumentError('مبلغ الخصم يجب أن يكون أكبر من صفر');
    }
    if (reason == null || reason.trim().isEmpty) {
      throw ArgumentError('سبب الخصم إلزامي');
    }
    return db.transaction(() async {
      final (moment, actor) = await _commitGuard(
        appliedBy,
        expectedHotelDayKey: expectedHotelDayKey,
      );
      final context = await _loadContext(bookingId, const [], now: moment);
      if (context.nights.isEmpty) {
        // حجز مستقبلي/بلا ليالٍ منقضية: فترة total من الدخول
        // إلى اليوم كانت تنقلب (نهاية قبل بداية) أو تُحمّل على
        // ليالٍ لم تنقضِ — الخصم المقطوع على منقضٍ فقط.
        throw StateError('لا ليالٍ منقضية بعد ليُخصم عليها مبلغ مقطوع');
      }
      final toDay = context.nights.last.day;
      return _addInTransaction(
        context,
        PriceAdjustmentDraft(
          amount: amount,
          type: 0,
          mode: 'total',
          fromDay: context.checkinDay,
          toDay: toDay,
          reason: reason.trim(),
        ),
        appliedBy: actor,
        overlapAcknowledged: overlapAcknowledged,
        legacyAcknowledged: legacyAcknowledged,
        operationType: 'price_adjustment_settlement_discount',
        // خصم على ليالٍ منقضية بصلاحية الخصم/المدير وسبب
        // وتدقيق؛ الزيادة الرجعية وحدها للمدير فقط.
        allowRetroactiveDiscount: true,
        alreadyGuarded: false,
      );
    });
  }

  Future<BookingPriceAdjustment> _addInternal({
    required int bookingId,
    required PriceAdjustmentDraft draft,
    String? appliedBy,
    required bool overlapAcknowledged,
    required bool legacyAcknowledged,
    required String operationType,
    required bool allowRetroactiveDiscount,
    DateTime? now,
    String? expectedHotelDayKey,
  }) async {
    await _requireEditor();
    _validateDraft(draft);
    return db.transaction(() async {
      final (moment, actor) = await _commitGuard(
        appliedBy,
        now: now,
        expectedHotelDayKey: expectedHotelDayKey,
      );
      final context = await _loadContext(bookingId, const [], now: moment);
      return _addInTransaction(
        context,
        draft,
        appliedBy: actor,
        overlapAcknowledged: overlapAcknowledged,
        legacyAcknowledged: legacyAcknowledged,
        operationType: operationType,
        allowRetroactiveDiscount: allowRetroactiveDiscount,
        alreadyGuarded: false,
      );
    });
  }

  Future<BookingPriceAdjustment> _addInTransaction(
    _Context context,
    PriceAdjustmentDraft draft, {
    String? appliedBy,
    required bool overlapAcknowledged,
    required bool legacyAcknowledged,
    required String operationType,
    required bool allowRetroactiveDiscount,
    required bool alreadyGuarded,
  }) async {
    _validateDraft(draft);
    if (draft.fromDay.isBefore(context.checkinDay)) {
      throw StateError('يوم سريان التعديل قبل يوم دخول النزيل الفندقي');
    }
    if (!alreadyGuarded) {
      final retroactive =
          draft.fromDay.isBefore(context.today) &&
          !(allowRetroactiveDiscount && draft.type == 0);
      await _requireOrdinaryAllowed(context, retroactive, draft.reason);
    }
    final opened = _newAdjustment(
      context: context,
      amount: draft.amount,
      type: draft.type,
      mode: draft.mode,
      fromDay: draft.fromDay,
      toDay: draft.toDay,
      reason: overlapAcknowledged
          ? GuestSettlementEngine.withStackAcknowledgement(draft.reason)
          : (draft.reason?.trim().isNotEmpty == true
                ? draft.reason!.trim()
                : null),
      appliedBy: appliedBy,
      roomNumber: draft.roomNumber,
    );
    final preview = _previewIn(context, [...context.adjustments, opened]);
    _guardPreview(
      context,
      preview,
      draft.fromDay,
      overlapAcknowledged,
      legacyAcknowledged,
    );
    await _insertAdjustment(opened, moment: context.moment);
    await _finishWrite(
      context,
      preview,
      operationType: operationType,
      entityUuid: opened.localUuid,
      previous: const {'exists': false},
      newState: _adjustmentState(opened),
      appliedBy: appliedBy,
    );
    return opened;
  }

  /// تغيير سعر اعتباراً من تاريخ: إغلاق الفترة القديمة في اليوم
  /// السابق وفتح فترة جديدة — الماضي لا يتغير. تغيير عند/قبل
  /// بداية الفترة تصحيح رجعي بمسار [correctInPlace] للمدير فقط.
  Future<void> changeFrom({
    required String adjustmentUuid,
    required DateTime changeDay,
    required PriceAdjustmentDraft draft,
    String? appliedBy,
    bool overlapAcknowledged = false,
    bool legacyAcknowledged = false,
    String? expectedHotelDayKey,
  }) async {
    await _requireEditor();
    _validateDraft(draft.copyWith(fromDay: changeDay));
    await db.transaction(() async {
      final (moment, actor) = await _commitGuard(
        appliedBy,
        expectedHotelDayKey: expectedHotelDayKey,
      );
      appliedBy = actor;
      final (context, current) = await _loadAdjustmentContext(
        adjustmentUuid,
        now: moment,
      );
      if (changeDay.isBefore(context.checkinDay)) {
        throw StateError('يوم تغيير السعر قبل يوم دخول النزيل الفندقي');
      }
      final retroactive = changeDay.isBefore(context.today);
      await _requireOrdinaryAllowed(context, retroactive, draft.reason);
      final result = GuestSettlementEngine.closeAndOpen(
        adjustment: current,
        changeDay: changeDay,
        newAmount: draft.amount,
        newType: draft.type,
        newMode: draft.mode,
        newReason: draft.reason?.trim().isNotEmpty == true
            ? draft.reason!.trim()
            : null,
        newUuid: IdGen.uuid(),
        roomNumber: (draft.roomNumber?.trim().isNotEmpty ?? false)
            ? draft.roomNumber!.trim()
            : context.booking.roomNumber,
        appliedBy: appliedBy,
      );
      if (result == null) {
        throw StateError(
          'تغيير عند/قبل بداية الفترة أو بعد نهايتها تصحيح رجعي — '
          'للمدير فقط من خيار تصحيح خطأ سابق',
        );
      }
      final (closed, openedBase) = result;
      final opened = openedBase.copyWith(
        endHotelDay: Value(
          draft.toDay == null
              ? openedBase.endHotelDay
              : GuestSettlementEngine.formatDay(draft.toDay!),
        ),
        reason: Value(
          overlapAcknowledged
              ? GuestSettlementEngine.withStackAcknowledgement(
                  openedBase.reason,
                )
              : openedBase.reason,
        ),
        appliedAt: Value(context.moment.millisecondsSinceEpoch ~/ 1000),
      );
      final after = [
        for (final adj in context.adjustments)
          adj.localUuid == current.localUuid ? closed : adj,
        opened,
      ];
      final preview = _previewIn(context, after);
      _guardPreview(
        context,
        preview,
        changeDay,
        overlapAcknowledged,
        legacyAcknowledged,
      );
      await _persistClosed(closed, appliedBy, moment: context.moment);
      await _insertAdjustment(opened, moment: context.moment);
      await _finishWrite(
        context,
        preview,
        operationType: 'price_adjustment_change_from',
        entityUuid: opened.localUuid,
        previous: _adjustmentState(current),
        newState: {
          ..._adjustmentState(opened),
          'closed_previous_uuid': closed.localUuid,
          'closed_end_hotel_day': closed.endHotelDay,
        },
        appliedBy: appliedBy,
      );
    });
  }

  /// «تخفيض مبلغ من السعر الجاري» بتفسيره الصريح المختار:
  /// الافتراضي إيقاف الزيادة والعودة إلى الأساس، أو النزول تحت
  /// الأساس بتخفيض جديد، أو خصم مقطوع بفترة — إغلاق الزيادة
  /// وفتح التخفيض ذرياً فلا تُعدَّل فترة الزيادة الماضية أبداً.
  Future<void> reduceFromSurcharge({
    required String adjustmentUuid,
    required int amount,
    required DateTime fromDay,
    required ReductionMeaning meaning,
    required String? reason,
    DateTime? lumpToDay,
    String? appliedBy,
    bool overlapAcknowledged = false,
    bool legacyAcknowledged = false,
    String? expectedHotelDayKey,
  }) async {
    await _requireEditor();
    if (amount <= 0) {
      throw ArgumentError('مبلغ التخفيض يجب أن يكون أكبر من صفر');
    }
    if (reason == null || reason.trim().isEmpty) {
      throw ArgumentError('سبب التخفيض إلزامي');
    }
    await db.transaction(() async {
      final (moment, actor) = await _commitGuard(
        appliedBy,
        expectedHotelDayKey: expectedHotelDayKey,
      );
      appliedBy = actor;
      final (context, current) = await _loadAdjustmentContext(
        adjustmentUuid,
        now: moment,
      );
      if (current.adjustmentType != 1) {
        throw StateError('التخفيض من السعر الجاري يبدأ من زيادة نشطة');
      }
      final mode = (current.adjustmentMode?.trim().isNotEmpty ?? false)
          ? current.adjustmentMode!.trim()
          : 'per_night';
      if (mode != 'per_night') {
        throw StateError('التخفيض من السعر الجاري لزيادة لكل ليلة فقط');
      }
      // «إيقاف الزيادة» يعني إيقافها كاملة: مبلغ جزئي لا
      // يُفسَّر صامتاً إيقافاً كاملاً — إما المبلغ كاملاً أو
      // اختيار النزول/المقطوع صراحة.
      if (meaning == ReductionMeaning.stopIncreaseToBase) {
        final whole = GuestSettlementEngine.wholeAmount(current.amount);
        if (amount != whole) {
          throw ArgumentError(
            'إيقاف الزيادة يكون بمبلغها الكامل $whole ريال لليلة — '
            'لتخفيض جزئي اختر النزول تحت الأساس أو الخصم المقطوع',
          );
        }
      }
      if (fromDay.isBefore(context.checkinDay)) {
        throw StateError('يوم سريان التخفيض قبل يوم دخول النزيل الفندقي');
      }
      // تخفيض بعد انتهاء الزيادة أصلاً لا يوقف شيئاً: كان يمرّ
      // صامتاً كتخفيض جديد بمعنى مضلّل (stopFrom يعيد الصف
      // كما هو). المعنى يقتضي يوماً داخل فترة الزيادة نفسها.
      final currentEnd = GuestSettlementEngine.parseDay(current.endHotelDay);
      if (currentEnd != null && fromDay.isAfter(currentEnd)) {
        throw StateError(
          'الزيادة منتهية أصلاً قبل يوم التخفيض — '
          'للتخفيض الجديد استخدم إضافة تخفيض مؤرخة',
        );
      }
      await _requireOrdinaryAllowed(
        context,
        fromDay.isBefore(context.today),
        reason,
      );
      final closed = GuestSettlementEngine.stopFrom(current, fromDay);
      if (closed == null) {
        throw StateError('تخفيض عند/قبل بداية الزيادة إلغاء رجعي — للمدير فقط');
      }
      final BookingPriceAdjustment? openedRaw = switch (meaning) {
        ReductionMeaning.stopIncreaseToBase => null,
        ReductionMeaning.belowBase => _newAdjustment(
          context: context,
          amount: amount,
          type: 0,
          mode: 'per_night',
          fromDay: fromDay,
          toDay: GuestSettlementEngine.parseDay(current.endHotelDay),
          reason: reason.trim(),
          appliedBy: appliedBy,
        ),
        ReductionMeaning.lumpSum => () {
          final toDay = lumpToDay ?? fromDay;
          if (toDay.isBefore(fromDay)) {
            throw ArgumentError('يوم نهاية الخصم المقطوع قبل بدايته');
          }
          return _newAdjustment(
            context: context,
            amount: amount,
            type: 0,
            mode: 'total',
            fromDay: fromDay,
            toDay: toDay,
            reason: reason.trim(),
            appliedBy: appliedBy,
          );
        }(),
      };
      final opened = openedRaw == null
          ? null
          : (overlapAcknowledged
                ? openedRaw.copyWith(
                    reason: Value(
                      GuestSettlementEngine.withStackAcknowledgement(
                        openedRaw.reason,
                      ),
                    ),
                  )
                : openedRaw);
      final after = [
        for (final adj in context.adjustments)
          adj.localUuid == current.localUuid ? closed : adj,
        ?opened,
      ];
      final preview = _previewIn(context, after);
      _guardPreview(
        context,
        preview,
        fromDay,
        overlapAcknowledged,
        legacyAcknowledged,
      );
      await _persistClosed(closed, appliedBy, moment: context.moment);
      if (opened != null)
        await _insertAdjustment(opened, moment: context.moment);
      await _finishWrite(
        context,
        preview,
        operationType: 'price_adjustment_reduce_from_current',
        entityUuid: opened?.localUuid ?? closed.localUuid,
        previous: _adjustmentState(current),
        newState: {
          ..._adjustmentState(opened ?? closed),
          'reduction_meaning': meaning.name,
          'closed_previous_uuid': closed.localUuid,
        },
        appliedBy: appliedBy,
      );
    });
  }

  /// إيقاف من اليوم الفندقي الحالي افتراضياً (إغلاق عند أمس) —
  /// لا إلغاء رجعي صامت. إيقاف عند/قبل البداية إلغاء كامل رجعي
  /// للمدير فقط عبر [retroactiveCancel].
  Future<void> stopFrom({
    required String adjustmentUuid,
    required DateTime stopDay,
    String? reason,
    String? appliedBy,
    String? expectedHotelDayKey,
  }) async {
    await _requireEditor();
    await db.transaction(() async {
      final (moment, actor) = await _commitGuard(
        appliedBy,
        expectedHotelDayKey: expectedHotelDayKey,
      );
      appliedBy = actor;
      final (context, current) = await _loadAdjustmentContext(
        adjustmentUuid,
        now: moment,
      );
      await _requireOrdinaryAllowed(
        context,
        stopDay.isBefore(context.today),
        reason,
      );
      final closed = GuestSettlementEngine.stopFrom(current, stopDay);
      if (closed == null) {
        throw StateError(
          'إيقاف عند/قبل بداية الفترة إلغاء بأثر رجعي — للمدير فقط',
        );
      }
      if (closed.endHotelDay == current.endHotelDay) {
        throw StateError('هذا التعديل منتهٍ أصلاً قبل يوم الإيقاف');
      }
      final after = [
        for (final adj in context.adjustments)
          adj.localUuid == current.localUuid ? closed : adj,
      ];
      final preview = _previewIn(context, after);
      _guardFreeNights(preview, stopDay);
      _guardUnknownBase(context, preview, stopDay);
      await _persistClosed(closed, appliedBy, moment: context.moment);
      await _finishWrite(
        context,
        preview,
        operationType: 'price_adjustment_stop',
        entityUuid: closed.localUuid,
        previous: _adjustmentState(current),
        newState: {
          ..._adjustmentState(closed),
          'stop_reason': reason?.trim().isNotEmpty == true
              ? reason!.trim()
              : null,
        },
        appliedBy: appliedBy,
      );
    });
  }

  /// إلغاء كامل بأثر رجعي: مدير فقط، سبب إلزامي، تعطيل موثّق لا حذف.
  Future<void> retroactiveCancel({
    required String adjustmentUuid,
    required String? reason,
    String? appliedBy,
    String? expectedHotelDayKey,
  }) async {
    await _requireRetroactiveManager();
    if (reason == null || reason.trim().isEmpty) {
      throw ArgumentError('سبب الإلغاء الرجعي إلزامي');
    }
    await db.transaction(() async {
      final (moment, actor) = await _commitGuard(
        appliedBy,
        retroactiveManager: true,
        expectedHotelDayKey: expectedHotelDayKey,
      );
      appliedBy = actor;
      final (context, current) = await _loadAdjustmentContext(
        adjustmentUuid,
        now: moment,
      );
      final after = context.adjustments
          .where((adj) => adj.localUuid != current.localUuid)
          .toList(growable: false);
      final preview = _previewIn(context, after);
      // إلغاء زيادة قد يكشف تخفيضاً يجعل ليلة مجانية.
      final effectiveDay =
          GuestSettlementEngine.parseDay(current.effectiveHotelDay) ??
          context.today;
      _guardFreeNights(preview, effectiveDay);
      _guardUnknownBase(context, preview, effectiveDay);
      final now = context.moment.millisecondsSinceEpoch ~/ 1000;
      final deactivated = current.copyWith(
        isActive: false,
        cancelledAt: Value(context.moment.toUtc().toIso8601String()),
        cancelledBy: Value(appliedBy),
        updatedAt: now,
        lastModified: now,
        lastModifiedEpoch: now,
      );
      await _updateAdjustmentRow(deactivated, moment: context.moment);
      await _finishWrite(
        context,
        preview,
        operationType: 'price_adjustment_retroactive_cancel',
        entityUuid: current.localUuid,
        previous: _adjustmentState(current),
        newState: {
          ..._adjustmentState(deactivated),
          'retroactive_reason': reason.trim(),
        },
        appliedBy: appliedBy,
      );
    });
  }

  /// تصحيح خطأ إدخال في الصف نفسه بأثر رجعي — مدير فقط مع سبب
  /// ومعاينة فرق وتدقيق. ليس طريقة تغيير سعر مستقبلي.
  Future<void> correctInPlace({
    required String adjustmentUuid,
    required PriceAdjustmentDraft draft,
    String? appliedBy,
    bool overlapAcknowledged = false,
    bool legacyAcknowledged = false,
    DateTime? now,
    String? expectedHotelDayKey,
  }) async {
    await _requireRetroactiveManager();
    _validateDraft(draft);
    if (draft.reason == null || draft.reason!.trim().isEmpty) {
      throw ArgumentError('سبب التصحيح الرجعي إلزامي');
    }
    await db.transaction(() async {
      final (moment, actor) = await _commitGuard(
        appliedBy,
        retroactiveManager: true,
        now: now,
        expectedHotelDayKey: expectedHotelDayKey,
      );
      appliedBy = actor;
      final (context, current) = await _loadAdjustmentContext(
        adjustmentUuid,
        now: moment,
      );
      if (draft.fromDay.isBefore(context.checkinDay)) {
        throw StateError('يوم سريان التصحيح قبل يوم دخول النزيل الفندقي');
      }
      final corrected = current.copyWith(
        amount: draft.amount.toDouble(),
        effectiveHotelDay: GuestSettlementEngine.formatDay(draft.fromDay),
        endHotelDay: Value(
          draft.toDay == null
              ? null
              : GuestSettlementEngine.formatDay(draft.toDay!),
        ),
        adjustmentType: Value(draft.type),
        adjustmentMode: Value(draft.mode),
        appliedBy: Value(appliedBy),
        reason: Value(
          overlapAcknowledged
              ? GuestSettlementEngine.withStackAcknowledgement(draft.reason)
              : draft.reason!.trim(),
        ),
      );
      final after = [
        for (final adj in context.adjustments)
          adj.localUuid == current.localUuid ? corrected : adj,
      ];
      final preview = _previewIn(context, after);
      _guardPreview(
        context,
        preview,
        draft.fromDay,
        overlapAcknowledged,
        legacyAcknowledged,
      );
      await _updateAdjustmentRow(corrected, moment: context.moment);
      await _finishWrite(
        context,
        preview,
        operationType: 'price_adjustment_retroactive_correction',
        entityUuid: corrected.localUuid,
        previous: _adjustmentState(current),
        newState: _adjustmentState(corrected),
        appliedBy: appliedBy,
      );
    });
  }

  // ─── حرّاس ومساعدات ──────────────────────────────────────────

  Future<void> _requireEditor() => AuthLocalStore().requireSessionPermission(
    'payments',
    'discount',
    'ليست لديك صلاحية تعديل الخصم أو الزيادة',
  );

  Future<void> _requireRetroactiveManager() =>
      AuthLocalStore().requireRetroactivePriceCorrection(
        'التصحيح/الإلغاء/السريان بأثر رجعي للمدير فقط',
      );

  /// حارس الالتزام داخل المعاملة: لحظة حساب واحدة، إعادة فحص
  /// الصلاحية لحظة الكتابة (إلغاء أثناء حوار مفتوح لا يمرّ)،
  /// appliedBy من الجلسة لا ادعاء المستدعي، ورفض تنفيذ اختلف
  /// يوم التزامه عن يوم معاينته. يعيد (اللحظة، المنفّذ).
  Future<(DateTime, String?)> _commitGuard(
    String? claimedAppliedBy, {
    bool retroactiveManager = false,
    DateTime? now,
    String? expectedHotelDayKey,
  }) async {
    final moment = now ?? HotelTimeEngine.calculationMoment();
    if (expectedHotelDayKey != null) {
      final commitDay = HotelTimeEngine.getHotelDayKey(dateTime: moment);
      if (commitDay != expectedHotelDayKey) {
        throw HotelDayChangedException(
          previewHotelDayKey: expectedHotelDayKey,
          commitHotelDayKey: commitDay,
        );
      }
    }
    if (retroactiveManager) {
      await _requireRetroactiveManager();
    } else {
      await _requireEditor();
    }
    final sessionActor = await AuthLocalStore().sessionActorName();
    return (moment, sessionActor ?? claimedAppliedBy);
  }

  void _validateDraft(PriceAdjustmentDraft draft) {
    if (draft.amount <= 0) {
      throw ArgumentError('المبلغ يجب أن يكون ريالات صحيحة أكبر من صفر');
    }
    if (draft.type != 0 && draft.type != 1) {
      throw ArgumentError('النوع يجب أن يكون تخفيضاً أو زيادة');
    }
    if (draft.mode != 'per_night' && draft.mode != 'total') {
      throw ArgumentError('النمط يجب أن يكون لكل ليلة أو مبلغاً مقطوعاً');
    }
    if (draft.toDay != null && draft.toDay!.isBefore(draft.fromDay)) {
      throw ArgumentError('يوم نهاية الفترة قبل بدايتها');
    }
    if (draft.mode == 'total' && draft.toDay == null) {
      throw ArgumentError(
        'المبلغ المقطوع يحتاج فترة صريحة (من يوم إلى يوم) حتى يوزع عليها',
      );
    }
    if (draft.type == 0 &&
        (draft.reason == null || draft.reason!.trim().isEmpty)) {
      throw ArgumentError('سبب التخفيض إلزامي');
    }
  }

  Future<void> _requireOrdinaryAllowed(
    _Context context,
    bool retroactive,
    String? reason,
  ) async {
    final checkoutRaw = context.booking.actualCheckout?.trim();
    final checkout = (checkoutRaw == null || checkoutRaw.isEmpty)
        ? null
        : DateTime.tryParse(checkoutRaw);
    final completed =
        StatusUtils.isBookingCompleted(context.booking.status) ||
        (checkout != null && !checkout.isAfter(context.moment));
    if (completed) {
      throw StateError(
        'الحجز مكتمل ومجمّد — أي تصحيح بعده بمسار المدير الرجعي فقط',
      );
    }
    if (retroactive) {
      await _requireRetroactiveManager();
      if (reason == null || reason.trim().isEmpty) {
        throw ArgumentError('سبب الأثر الرجعي إلزامي');
      }
    }
  }

  /// إغلاق بحصة منقضية صفر: تعطيل موثّق لا حذف ولا مبلغ صفر.
  Future<void> _persistClosed(
    BookingPriceAdjustment closed,
    String? appliedBy, {
    required DateTime moment,
  }) async {
    if (closed.amount <= 0) {
      final now = moment.millisecondsSinceEpoch ~/ 1000;
      await _updateAdjustmentRow(
        closed.copyWith(
          isActive: false,
          cancelledAt: Value(moment.toUtc().toIso8601String()),
          cancelledBy: Value(appliedBy),
          updatedAt: now,
          lastModified: now,
          lastModifiedEpoch: now,
        ),
        moment: moment,
      );
    } else {
      await _updateAdjustmentRow(closed, moment: moment);
    }
  }

  void _guardUnknownBase(
    _Context context,
    SettlementPreview preview,
    DateTime fromDay,
  ) {
    final unknownTouched = preview.after.unknownBaseDays
        .where((day) => day.isBefore(context.today) && !day.isBefore(fromDay))
        .toList(growable: false);
    if (unknownTouched.isNotEmpty) {
      throw StateError(
        GuestSettlementEngine.unknownBaseMessage(unknownTouched),
      );
    }
  }

  void _guardPreview(
    _Context context,
    SettlementPreview preview,
    DateTime fromDay,
    bool overlapAcknowledged,
    bool legacyAcknowledged,
  ) {
    _guardFreeNights(preview, fromDay);
    _guardUnknownBase(context, preview, fromDay);
    final newOverlaps = preview.projectedAfter.overlaps.where(
      (overlap) => !preview.projectedBefore.overlaps.any(
        (before) =>
            before.firstUuid == overlap.firstUuid &&
            before.secondUuid == overlap.secondUuid,
      ),
    );
    if (newOverlaps.isNotEmpty && !overlapAcknowledged) {
      throw StateError(
        'توجد فترات تعديل متداخلة من نفس النوع والنمط ستُجمع معاً — '
        'راجع المعاينة وأقرّ الجمع صراحة قبل الحفظ',
      );
    }
    if (context.legacy.amount > 0 && !legacyAcknowledged) {
      throw StateError(
        'على هذا الحجز خصم إداري إرثي قائم سيُجمع مع التعديل الجديد — '
        'راجع مجموعهما في المعاينة وأقرّ صراحة، ولا يُستبدل صامتاً',
      );
    }
  }

  void _guardFreeNights(SettlementPreview preview, DateTime fromDay) {
    final violation = preview.projectedAfter.freeNightViolations
        .where((day) => !day.isBefore(fromDay))
        .firstOrNull;
    if (violation != null) {
      throw StateError(
        'لا ليالٍ مجانية: صافي ليلة '
        '${GuestSettlementEngine.formatDay(violation)} أقل من ريال واحد '
        'بعد جمع كل التعديلات والخصم الإرثي — قلّل التخفيض قبل الحفظ',
      );
    }
  }

  /// توقّع ممتد لنهاية أي فترة مقترحة (بسقف سنة من اليوم).
  List<SettlementNightInput> _projectedWithProposed(
    _Context context,
    List<BookingPriceAdjustment> after,
  ) {
    final horizonCap = context.today.add(const Duration(days: 366));
    DateTime? proposedHorizon;
    for (final adj in after) {
      final day =
          GuestSettlementEngine.parseDay(adj.endHotelDay) ??
          GuestSettlementEngine.parseDay(adj.effectiveHotelDay);
      if (day != null &&
          (proposedHorizon == null || day.isAfter(proposedHorizon))) {
        proposedHorizon = day;
      }
    }
    if (proposedHorizon == null || context.projectedNights.isEmpty) {
      return context.projectedNights;
    }
    final end = proposedHorizon.isAfter(horizonCap)
        ? horizonCap
        : proposedHorizon;
    if (!context.projectedNights.last.day.isBefore(end)) {
      return context.projectedNights;
    }
    final extended = [...context.projectedNights];
    var day = extended.last.day.add(const Duration(days: 1));
    while (!day.isAfter(end)) {
      extended.add(
        SettlementNightInput(
          day: day,
          roomNumber: context.booking.roomNumber,
          baseRate: context.futureBaseRate,
        ),
      );
      day = day.add(const Duration(days: 1));
    }
    return extended;
  }

  SettlementPreview _previewIn(
    _Context context,
    List<BookingPriceAdjustment> after,
  ) {
    // أفق منقضٍ موحّد مع الدفع/المغادرة، وتوقّع منفصل يمتد
    // لنهاية أي فترة مقترحة بسقف سنة من اليوم.
    return GuestSettlementEngine.preview(
      nights: context.nights,
      beforeAdjustments: context.adjustments,
      afterAdjustments: after,
      legacy: context.legacy,
      paid: context.paid,
      futureBaseRate: context.futureBaseRate,
      futureStartDay: context.futureStartDay,
      todayHotelDay: context.today,
      projectedNights: _projectedWithProposed(context, after),
    );
  }

  BookingPriceAdjustment _newAdjustment({
    required _Context context,
    required int amount,
    required int type,
    required String mode,
    required DateTime fromDay,
    required DateTime? toDay,
    required String? reason,
    required String? appliedBy,
    String? roomNumber,
  }) {
    final now = context.moment.millisecondsSinceEpoch ~/ 1000;
    return BookingPriceAdjustment(
      localUuid: IdGen.uuid(),
      createdAt: now,
      updatedAt: now,
      lastModified: now,
      createdAtEpoch: now,
      lastModifiedEpoch: now,
      version: 1,
      origin: 'local',
      vectorClock: '{}',
      deviceId: '',
      syncTimestamp: 0,
      id: 0,
      bookingLocalUuid: context.booking.localUuid,
      bookingLocalId: context.booking.id,
      roomNumber: (roomNumber?.trim().isNotEmpty ?? false)
          ? roomNumber!.trim()
          : context.booking.roomNumber,
      amount: amount.toDouble(),
      effectiveHotelDay: GuestSettlementEngine.formatDay(fromDay),
      endHotelDay: toDay == null
          ? null
          : GuestSettlementEngine.formatDay(toDay),
      isActive: true,
      reason: reason,
      appliedBy: appliedBy,
      bookingUuid: context.booking.localUuid,
      adjustmentType: type,
      adjustmentMode: mode,
      appliedAt: now,
    );
  }

  /// لقطة صف كاملة لحمولة outbox — الجزئية فوق إنشاء معلّق كانت
  /// تمسح booking_uuid/amount على D1 (عقد OutboxDao.merge).
  Map<String, dynamic> _adjustmentPayload(
    OutboxDao outboxDao,
    BookingPriceAdjustment row,
  ) {
    final normalized = row.copyWith(
      appliedAt: Value(
        BookingPriceAdjustmentService.normalizeAppliedAtSeconds(row.appliedAt),
      ),
    );
    final payload = outboxDao.adapters.bookingPriceAdjustments.toJsonForSource(
      normalized,
      src: Source.appwrite,
    );
    payload['appliedAt'] = normalized.appliedAt;
    payload['bookingUuid'] ??= normalized.bookingLocalUuid;
    return payload;
  }

  Future<void> _insertAdjustment(
    BookingPriceAdjustment row, {
    required DateTime moment,
  }) async {
    await db
        .into(db.bookingPriceAdjustments)
        .insert(row.toCompanion(false).copyWith(id: const Value.absent()));
    final outboxDao = OutboxDao(db);
    final fresh = await (db.select(
      db.bookingPriceAdjustments,
    )..where((a) => a.localUuid.equals(row.localUuid))).getSingle();
    await outboxDao.merge(
      entity: 'booking_price_adjustments',
      op: 'create',
      localUuid: row.localUuid,
      payload: _adjustmentPayload(outboxDao, fresh),
      clientTs: moment.millisecondsSinceEpoch ~/ 1000,
    );
  }

  Future<void> _updateAdjustmentRow(
    BookingPriceAdjustment row, {
    required DateTime moment,
  }) async {
    final now = moment.millisecondsSinceEpoch ~/ 1000;
    final stamped = row.copyWith(
      updatedAt: now,
      lastModified: now,
      lastModifiedEpoch: now,
      version: row.version + 1,
      appliedAt: Value(
        BookingPriceAdjustmentService.normalizeAppliedAtSeconds(row.appliedAt),
      ),
    );
    await (db.update(db.bookingPriceAdjustments)
          ..where((a) => a.localUuid.equals(row.localUuid)))
        .write(stamped.toCompanion(false));
    final outboxDao = OutboxDao(db);
    final fresh = await (db.select(
      db.bookingPriceAdjustments,
    )..where((a) => a.localUuid.equals(row.localUuid))).getSingle();
    await outboxDao.merge(
      entity: 'booking_price_adjustments',
      op: 'update',
      localUuid: row.localUuid,
      payload: _adjustmentPayload(outboxDao, fresh),
      clientTs: now,
    );
  }

  /// إعادة بناء ورفع الليالي المعدلة والإجماليات + تدقيق، ذرياً.
  Future<void> _finishWrite(
    _Context context,
    SettlementPreview preview, {
    required String operationType,
    required String entityUuid,
    required Map<String, Object?> previous,
    required Map<String, Object?> newState,
    required String? appliedBy,
  }) async {
    // أساس ماضٍ مجهول: التعديل والتدقيق يُرفعان، لكن الليالي
    // المعاد بناؤها بسعر اليوم لا تُرفع فوق تاريخ غير مؤكد.
    final unknownPast = preview.after.unknownBaseDays.any(
      (day) => day.isBefore(context.today),
    );
    await BookingPriceAdjustmentService(
      db,
    ).recalculateBookingNightsForPriceChange(
      context.booking.id,
      enqueueOutbox: !unknownPast,
      now: context.moment,
    );
    final now = context.moment.millisecondsSinceEpoch ~/ 1000;
    final auditUuid = IdGen.uuid();
    final newStateFull = <String, Object?>{
      ...newState,
      'booking_uuid': context.booking.localUuid,
      'room_number': context.booking.roomNumber,
      // غرفة/مقطع الفترة نفسها وفترتها وسببها ومنفذها وفرق
      // المستحق صراحة — عقد تدقيق الخطة كاملاً.
      'segment_room_number':
          newState['room_number'] ?? context.booking.roomNumber,
      'period_from_hotel_day': newState['effective_hotel_day'],
      'period_to_hotel_day': newState['end_hotel_day'],
      'reason':
          newState['reason'] ??
          newState['stop_reason'] ??
          newState['retroactive_reason'],
      'performed_by': (appliedBy == null || appliedBy.trim().isEmpty)
          ? 'unknown'
          : appliedBy.trim(),
      'due_before': preview.before.totalDue,
      'due_after': preview.after.totalDue,
      'due_difference': preview.dueDifference,
      'affected_nights': preview.affectedNights,
      'retroactive': preview.isRetroactive,
      'projected_due_before': preview.projectedBefore.totalDue,
      'projected_due_after': preview.projectedAfter.totalDue,
      'excess_discount_after': preview.after.excessDiscount,
      'unknown_base_days': [
        for (final day in preview.after.unknownBaseDays)
          GuestSettlementEngine.formatDay(day),
      ],
      'overlaps_after': preview.after.overlaps.length,
    };
    final changedFields = <String>{
      ...previous.keys,
      ...newState.keys,
    }.where((key) => previous[key] != newState[key]).toList(growable: false);
    final audit = AuditLog(
      localUuid: auditUuid,
      createdAt: now,
      updatedAt: now,
      lastModified: now,
      createdAtEpoch: now,
      lastModifiedEpoch: now,
      version: 1,
      origin: 'local',
      vectorClock: '{}',
      deviceId: '',
      syncTimestamp: 0,
      id: 0,
      operationType: operationType,
      action: operationType,
      entityType: 'booking_price_adjustments',
      entityUuid: entityUuid,
      previousState: jsonEncode(previous),
      newState: jsonEncode(newStateFull),
      changedFields: jsonEncode(changedFields),
      performedBy: (appliedBy == null || appliedBy.trim().isEmpty)
          ? 'unknown'
          : appliedBy.trim(),
      hotelDayKey: GuestSettlementEngine.formatDay(context.today),
      timestamp: now,
      timestampIso: context.moment.toUtc().toIso8601String(),
      isFinancial: true,
      amountImpact: preview.dueDifference,
    );
    await db
        .into(db.auditLogs)
        .insert(audit.toCompanion(false).copyWith(id: const Value.absent()));
    final outboxDao = OutboxDao(db);
    final fresh = await (db.select(
      db.auditLogs,
    )..where((a) => a.localUuid.equals(auditUuid))).getSingle();
    await outboxDao.merge(
      entity: 'audit_logs',
      op: 'create',
      localUuid: auditUuid,
      payload: outboxDao.adapters.auditLogs.toJsonForSource(
        fresh,
        src: Source.appwrite,
      ),
      clientTs: now,
    );
  }

  Map<String, Object?> _adjustmentState(BookingPriceAdjustment adj) => {
    'amount': adj.amount,
    'effective_hotel_day': adj.effectiveHotelDay,
    'end_hotel_day': adj.endHotelDay,
    'adjustment_type': adj.adjustmentType,
    'adjustment_mode': adj.adjustmentMode,
    'reason': adj.reason,
    'is_active': adj.isActive,
    'room_number': adj.roomNumber,
    'booking_uuid': adj.bookingUuid ?? adj.bookingLocalUuid,
  };

  Future<(_Context, BookingPriceAdjustment)> _loadAdjustmentContext(
    String adjustmentUuid, {
    DateTime? now,
  }) async {
    final entity =
        await (db.select(db.bookingPriceAdjustments)
              ..where((a) => a.localUuid.equals(adjustmentUuid.trim()))
              ..where((a) => a.deletedAt.isNull()))
            .getSingleOrNull();
    if (entity == null) {
      throw StateError('تعديل السعر غير موجود');
    }
    if (!entity.isActive) {
      throw StateError('تعديل السعر غير نشط');
    }
    int? bookingId = entity.bookingLocalId;
    if (bookingId == null) {
      final uuid = entity.bookingUuid ?? entity.bookingLocalUuid;
      final booking = await (db.select(
        db.bookings,
      )..where((b) => b.localUuid.equals(uuid))).getSingleOrNull();
      bookingId = booking?.id;
    }
    if (bookingId == null) {
      throw StateError('حجز تعديل السعر غير موجود');
    }
    final context = await _loadContext(bookingId, const [], now: now);
    final current =
        context.adjustments
            .where((adj) => adj.localUuid == entity.localUuid)
            .firstOrNull ??
        entity;
    return (context, current);
  }

  Future<_Context> _loadContext(
    int bookingId,
    List<BookingPriceAdjustment> proposedAdjustments, {
    DateTime? now,
  }) async {
    final booking = await (db.select(
      db.bookings,
    )..where((b) => b.id.equals(bookingId))).getSingleOrNull();
    if (booking == null) {
      throw StateError('الحجز غير موجود — ربما حُذف');
    }
    if (booking.localUuid.trim().isEmpty) {
      throw StateError('لا يمكن تعديل سعر حجز بلا local_uuid');
    }
    final moment = now ?? HotelTimeEngine.calculationMoment();
    final today = GuestSettlementEngine.parseDay(
      HotelTimeEngine.getHotelDayKey(dateTime: moment),
    )!;
    final breakdown = await _calculation.buildNightlyBreakdown(
      booking,
      now: moment,
    );
    final inputs = await _calculation.settlementInputs(booking);
    final adjustments = inputs.adjustments;
    final room =
        await (db.select(db.rooms)
              ..where((r) => r.roomNumber.equals(booking.roomNumber))
              ..where((r) => r.deletedAt.isNull()))
            .getSingleOrNull();
    final roomRate = room == null
        ? 0
        : GuestSettlementEngine.wholeAmount(room.price);
    // أفق المعاينة: آخر ليلة منقضية/جارية، أو المغادرة المخططة،
    // أو نهاية فترة مقترحة — بسقف سنة من اليوم حتى لا تنفجر
    // المعاينة بفترة مفتوحة بعيدة.
    final checkinDay = _hotelDayOf(booking.checkinDate) ?? today;
    final plannedDay = _hotelDayOf(booking.checkoutDate);
    DateTime? proposedEnd;
    DateTime? proposedStart;
    for (final adj in [...adjustments, ...proposedAdjustments]) {
      final end = GuestSettlementEngine.parseDay(adj.endHotelDay);
      if (end != null && (proposedEnd == null || end.isAfter(proposedEnd))) {
        proposedEnd = end;
      }
    }
    for (final adj in proposedAdjustments) {
      final start = GuestSettlementEngine.parseDay(adj.effectiveHotelDay);
      if (start != null &&
          (proposedStart == null || start.isAfter(proposedStart))) {
        proposedStart = start;
      }
    }
    // أفق التسوية/الدفع/المغادرة: آخر ليلة في التفكيك المنقضي
    // فقط، لا المغادرة المخططة. التوقّع أفق منفصل معلّم.
    final breakdownByDay = {for (final n in breakdown) n.hotelDayKey: n};
    // لا ليلة قبل يوم الدخول الفندقي ولا بعد اليوم الحالي في
    // الأفق الأساسي: تاريخ دخول بلا وقت لا يضيف ليلة سابقة.
    final elapsedDays = <DateTime>[
      for (final n in breakdown)
        if (GuestSettlementEngine.parseDay(n.hotelDayKey) case final day?
            when !day.isBefore(checkinDay) && !day.isAfter(today))
          day,
    ]..sort();
    final hasTransferEvidence = adjustments.any(
      (adj) =>
          (adj.roomNumber?.trim().isNotEmpty ?? false) &&
          adj.roomNumber!.trim() != booking.roomNumber,
    );
    SettlementNightInput nightInput(DateTime day) {
      final stored = breakdownByDay[GuestSettlementEngine.formatDay(day)];
      // غرفة المقطع بإجماع التعديلات السارية فقط، لا أول
      // تعديل: تعارض النسب يعلّم الغرفة غير مؤكدة.
      final coveringRooms = <String>{
        for (final adj in adjustments)
          if (GuestSettlementEngine.coversDay(adj, day) &&
              (adj.roomNumber?.trim().isNotEmpty ?? false))
            adj.roomNumber!.trim(),
      };
      final roomKnown = coveringRooms.length == 1
          ? true
          : coveringRooms.length > 1
          ? false
          : !(day.isBefore(today) && hasTransferEvidence);
      return SettlementNightInput(
        day: day,
        roomNumber: coveringRooms.length == 1
            ? coveringRooms.single
            : booking.roomNumber,
        baseRate: stored?.baseRate ?? roomRate,
        baseKnown: stored?.baseKnown ?? !day.isBefore(today),
        roomKnown: roomKnown,
      );
    }

    final nights = [for (final day in elapsedDays) nightInput(day)];
    final horizonCap = today.add(const Duration(days: 366));
    var projectedHorizon = today;
    for (final candidate in [
      elapsedDays.isEmpty ? null : elapsedDays.last,
      plannedDay?.subtract(const Duration(days: 1)),
      proposedEnd,
      proposedStart,
    ]) {
      if (candidate != null && candidate.isAfter(projectedHorizon)) {
        projectedHorizon = candidate;
      }
    }
    if (projectedHorizon.isAfter(horizonCap)) {
      projectedHorizon = horizonCap;
    }
    final elapsedDaySet = elapsedDays.toSet();
    final projectedNights = <SettlementNightInput>[];
    var projectedDay = elapsedDays.isEmpty ? checkinDay : elapsedDays.first;
    if (elapsedDays.isEmpty && projectedHorizon.isBefore(checkinDay)) {
      projectedHorizon = checkinDay;
    }
    while (!projectedDay.isAfter(projectedHorizon)) {
      projectedNights.add(
        elapsedDaySet.contains(projectedDay)
            ? nightInput(projectedDay)
            : SettlementNightInput(
                day: projectedDay,
                roomNumber: booking.roomNumber,
                baseRate: roomRate,
                baseKnown: !projectedDay.isBefore(today),
              ),
      );
      projectedDay = projectedDay.add(const Duration(days: 1));
    }
    final rawPayments =
        await (db.select(db.payments)
              ..where(
                (p) =>
                    p.bookingLocalId.equals(booking.id) |
                    p.bookingUuidCache.isIn(
                      BookingPaymentMatcher.uuidCandidates(booking.localUuid),
                    ),
              )
              ..where((p) => p.deletedAt.isNull()))
            .get();
    final predicate = CountedPaymentPredicate([booking]);
    final paid = rawPayments
        .where(
          (payment) =>
              BookingPaymentMatcher.matches(payment, booking) &&
              predicate(payment),
        )
        .fold<int>(
          0,
          (sum, payment) =>
              sum + GuestSettlementEngine.signedWholeAmount(payment.amount),
        );
    final legacy = LegacyDiscount(
      amount: math.max(
        0,
        GuestSettlementEngine.wholeAmount(booking.discount),
      ),
      type: booking.discountType,
      startDay: GuestSettlementEngine.parseDay(booking.discountStartDate),
    );
    return _Context(
      booking: booking,
      nights: nights,
      projectedNights: projectedNights,
      checkinDay: checkinDay,
      adjustments: adjustments,
      legacy: legacy,
      paid: paid,
      futureBaseRate: roomRate,
      futureStartDay: (elapsedDays.isEmpty ? today : elapsedDays.last).add(
        const Duration(days: 1),
      ),
      today: today,
      moment: moment,
    );
  }

  DateTime? _hotelDayOf(String? raw) {
    if (raw == null || raw.trim().isEmpty) return null;
    // تاريخ بلا وقت هو يوم فندقي بذاته — اشتقاقه من منتصف
    // الليل كان يرجعه لليوم السابق قبل حد 14:01 فيضيف ليلة.
    // أما طابع بوقت فلا يُقتطع تقويمياً: 01:00 يوم 25 فندقياً
    // يوم 24 بحد 14:01 Asia/Aden.
    final trimmed = raw.trim();
    if (trimmed.length == 10) {
      final dateOnly = GuestSettlementEngine.parseDay(trimmed);
      if (dateOnly != null) return dateOnly;
    }
    final parsed = DateTime.tryParse(raw.trim().replaceFirst(' ', 'T'));
    if (parsed == null) return null;
    return GuestSettlementEngine.parseDay(
      HotelTimeEngine.getHotelDayKey(dateTime: parsed),
    );
  }
}

/// اختصارات نوع/نمط للواجهة بنفس قيم الخدمة القديمة.
extension PriceAdjustmentDraftEnums on PriceAdjustmentDraft {
  AdjustmentType get adjustmentType => AdjustmentType.fromValue(type);
  AdjustmentMode get adjustmentMode => AdjustmentMode.fromValue(mode);
}
