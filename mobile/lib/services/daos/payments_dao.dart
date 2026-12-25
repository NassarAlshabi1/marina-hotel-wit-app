// ignore_for_file: comment_references
import 'dart:async';

import 'package:drift/drift.dart';

import '../../utils/hotel_time_engine.dart';
import '../../utils/id.dart';
import '../../utils/time.dart';
import '../adapters/adapter_registry.dart';
import '../adapters/source.dart';
import '../appwrite_sync_manager.dart';
import '../fcm_sender.dart';
import '../local_db.dart';
import '../sync_core/optimistic_lock_helper.dart';
import 'outbox_dao.dart';

part 'payments_dao.g.dart';

@DriftAccessor(tables: [Payments])
class PaymentsDao extends DatabaseAccessor<AppDatabase>
    with _$PaymentsDaoMixin, OptimisticLockDaoMixin<Payments, Payment> {
  PaymentsDao(super.db, this.outboxDao, [AdapterRegistry? a])
    : adapters = a ?? AdapterRegistry.instance;
  final OutboxDao outboxDao;
  final AdapterRegistry adapters;

  /// ✅ (2026-11-02 فرع الأداء — مطابقة بيانات المزامنة 2026-11-29)
  /// متغيرات شكل UUID الحجز (مع/بلا شرطات) — المطابقة
  /// عبر bookingUuidCache تقبل الصيغتين مهما كان مصدر التوليد.
  List<String> _bookingUuidVariants(String? rawUuid) {
    final trimmed = (rawUuid ?? '').trim();
    if (trimmed.isEmpty) return const [];
    final compact = trimmed.replaceAll('-', '');
    return <String>{
      trimmed,
      if (compact.isNotEmpty) compact,
    }.toList(growable: false);
  }

  Future<List<Payment>> list({
    int? bookingLocalId,
    String? from,
    String? to,
    String? revenueType,
    bool includeDeleted = false,
    bool excludeVoided = false,
    bool excludePendingBalance = false,
    int? limit,
    int? offset,
  }) async {
    final q = select(payments);
    if (!includeDeleted) {
      q.where((t) => t.deletedAt.isNull());
    }
    if (excludeVoided) {
      q.where((t) => t.isVoided.equals(false));
    }
    if (excludePendingBalance) {
      q.where((t) => t.isPendingBalance.equals(false));
    }
    if (bookingLocalId != null) {
      // ✅ (مطابقة بيانات المزامنة) دفعة مربوطة بـ UUID الحجز فقط
      // (bookingLocalId = null عند الجهاز المستقبل) تظهر في قائمة
      // دفعات الحجز من خلال مطابقة bookingUuidCache.
      final booking = await (db.select(
        db.bookings,
      )..where((b) => b.id.equals(bookingLocalId))).getSingleOrNull();
      final variants = _bookingUuidVariants(booking?.localUuid);
      q.where(
        (t) => variants.isEmpty
            ? t.bookingLocalId.equals(bookingLocalId)
            : (t.bookingLocalId.equals(bookingLocalId) |
                  t.bookingUuidCache.isIn(variants)),
      );
    }
    if (revenueType != null && revenueType.isNotEmpty) {
      q.where((t) => t.revenueType.equals(revenueType));
    }
    if (from != null && to != null) {
      q.where(
        (t) =>
            t.paymentDate.isBiggerOrEqualValue(from) &
            t.paymentDate.isSmallerOrEqualValue(to),
      );
    }
    q.orderBy([
      (t) => OrderingTerm(expression: t.paymentDate, mode: OrderingMode.desc),
    ]);
    if (limit != null) {
      q.limit(limit, offset: offset);
    }
    return q.get();
  }

  Future<List<Payment>> listForReport({
    String? from,
    String? to,
    String? roomNumber,
    bool includeDeleted = false,
    int? limit,
    int? offset,
  }) async {
    final q = select(payments);
    if (!includeDeleted) {
      q.where((t) => t.deletedAt.isNull());
    }
    // استبعاد المدفوعات المُلغاة والمعلقة من التقارير المالية
    q.where((t) => t.isVoided.equals(false));
    q.where((t) => t.isPendingBalance.equals(false));

    if (from != null && to != null) {
      q.where(
        (t) =>
            t.paymentDate.isBiggerOrEqualValue(from) &
            t.paymentDate.isSmallerOrEqualValue(to),
      );
    }

    if (roomNumber != null && roomNumber.isNotEmpty) {
      q.where((t) => t.roomNumber.equals(roomNumber));
    }

    q.orderBy([
      (t) => OrderingTerm(expression: t.paymentDate, mode: OrderingMode.desc),
    ]);
    if (limit != null) {
      q.limit(limit, offset: offset);
    }
    return q.get();
  }

  Stream<List<Payment>> watchList({
    int? bookingLocalId,
    bool includeDeleted = false,
    int? limit,
    int offset = 0,
  }) {
    if (bookingLocalId != null) {
      // ✅ (مطابقة بيانات المزامنة) مراقبة حساسة لصف الحجز نفسه:
      // تغيّر UUID الحجز (مثل إعادة الربط بعد السحب) يعيد
      // إصدار الاستعلام فتتماشى المطابقة بـ variants.
      final bookingStream = (db.select(
        db.bookings,
      )..where((b) => b.id.equals(bookingLocalId))).watchSingleOrNull();
      return bookingStream.asyncExpand((booking) {
        final scopedQuery = select(payments);
        if (!includeDeleted) {
          scopedQuery.where((t) => t.deletedAt.isNull());
        }
        final variants = _bookingUuidVariants(booking?.localUuid);
        scopedQuery.where(
          (t) => variants.isEmpty
              ? t.bookingLocalId.equals(bookingLocalId)
              : (t.bookingLocalId.equals(bookingLocalId) |
                    t.bookingUuidCache.isIn(variants)),
        );
        scopedQuery.orderBy([
          (t) =>
              OrderingTerm(expression: t.paymentDate, mode: OrderingMode.desc),
          (t) => OrderingTerm(expression: t.id, mode: OrderingMode.desc),
        ]);
        if (limit != null) {
          scopedQuery.limit(limit, offset: offset);
        }
        return scopedQuery.watch();
      });
    }

    final q = select(payments);
    if (!includeDeleted) {
      q.where((t) => t.deletedAt.isNull());
    }
    // ✅ إصلاح PR review: ترتيب deterministic قبل LIMIT لمنع تذبذب الصفحات
    // عبر التحديثات. id كـ tie-breaker يضمن استقرار الترتيب.
    q.orderBy([
      (t) => OrderingTerm(expression: t.paymentDate, mode: OrderingMode.desc),
      (t) => OrderingTerm(expression: t.id, mode: OrderingMode.desc),
    ]);
    if (limit != null) {
      q.limit(limit, offset: offset);
    }
    return q.watch();
  }

  /// مراقبة المدفوعات ليوم فندقي محدد (فلتر على مستوى قاعدة البيانات)
  ///
  /// ⚠️ **DEPRECATED** — استخدم `PaymentsRepository.watchTotalByHotelDayKey`
  /// الذي يستخدم SQL SUM() بدلاً من تحميل جميع صفوف المدفوعات (38 عمود)
  /// ثم جمعها في Dart. هذا الأسلوب القديم يستهلك ذاكرة و I/O مضاعف.
  @Deprecated(
    'استخدم PaymentsRepository.watchTotalByHotelDayKey (SQL SUM) بدلاً من ذلك',
  )
  Stream<List<Payment>> watchByHotelDayKey(
    String hotelDayKey, {
    bool includeVoided = false,
  }) {
    final q = select(payments);
    q.where((t) => t.deletedAt.isNull());
    if (!includeVoided) {
      q.where((t) => t.isVoided.equals(false));
    }
    q.where((t) => _hotelDayPredicate(t, hotelDayKey));
    return q.watch().map(
      (rows) => rows
          .where(
            (payment) => HotelTimeEngine.paymentBelongsToHotelDay(
              storedHotelDayKey: payment.hotelDayKey,
              paymentDate: payment.paymentDate,
              hotelDayKey: hotelDayKey,
            ),
          )
          .toList(growable: false),
    );
  }

  /// جلب مدفوعات يوم فندقي محدد ([date] مفتاح يوم فندقي yyyy-MM-dd):
  /// المفتاح المخزّن يغلب، والقديم بلا مفتاح يُشتق من وقت التسجيل
  /// بحدّ 14:01 — لا ببادئة التاريخ التقويمي.
  Future<List<Payment>> listByDate(
    String date, {
    bool includeDeleted = false,
    bool includeVoided = false,
  }) {
    return listByHotelDayKey(
      date,
      includeDeleted: includeDeleted,
      includeVoided: includeVoided,
    );
  }

  /// مسند SQL واسع (superset) ليوم فندقي واحد: المفتاح المخزّن، أو
  /// قديم بلا مفتاح (NULL/فارغ) تاريخه ضمن [اليوم، نهاية اليوم
  /// الفندقي) نصيًا. الحسم النهائي في Dart عبر resolvePaymentHotelDayKey
  /// (يعالج صباح اليوم التالي وطوابع Z).
  Expression<bool> _hotelDayPredicate($PaymentsTable t, String hotelDayKey) {
    final legacyDateMatch =
        t.paymentDate.isBiggerOrEqualValue(hotelDayKey) &
        t.paymentDate.isSmallerThanValue(Time.hotelDayEndIso(hotelDayKey));
    return t.hotelDayKey.equals(hotelDayKey) |
        ((t.hotelDayKey.isNull() | t.hotelDayKey.equals('')) &
            legacyDateMatch);
  }

  /// فلترة حسب نطاق الأيام الفندقية — الطريقة الصحيحة للتقارير
  ///
  /// على عكس [list] و [listForReport] التي تفلتر بحقل [paymentDate] الزمني
  /// (وتشمل مدفوعات الصباح التي تنتمي لليوم الفندقي السابق)،
  /// هذه الدالة تفلتر بحقل [hotelDayKey] وهو المفتاح الصحيح.
  ///
  /// مثال: إذا كان اليوم الفندقي "2026-05-18" والوقت 10:00 صباحاً
  /// فإن list(from:"2026-05-18") تجلب مدفوعات صباح 18 مايو
  /// التي تنتمي لليوم الفندقي 17 مايو — بينما هذه الدالة تجلب فقط
  /// المدفوعات التي hotelDayKey فيها بين fromHotelDay و toHotelDay.
  Future<List<Payment>> listFilteredByHotelDay({
    String? fromHotelDay,
    String? toHotelDay,
    String? roomNumber,
    String? revenueType,
    bool excludeVoided = false,
    bool excludePendingBalance = false,
    bool includeDeleted = false,
  }) async {
    final q = select(payments);
    if (!includeDeleted) {
      q.where((t) => t.deletedAt.isNull());
    }
    if (excludeVoided) {
      q.where((t) => t.isVoided.equals(false));
    }
    if (excludePendingBalance) {
      q.where((t) => t.isPendingBalance.equals(false));
    }
    if (fromHotelDay != null || toHotelDay != null) {
      q.where((t) {
        Expression<bool> hotelDayKeyRange = const Constant(true);
        Expression<bool> legacyDateRange = const Constant(true);
        if (fromHotelDay != null) {
          hotelDayKeyRange =
              hotelDayKeyRange &
              t.hotelDayKey.isBiggerOrEqualValue(fromHotelDay);
          legacyDateRange =
              legacyDateRange &
              t.paymentDate.isBiggerOrEqualValue(fromHotelDay);
        }
        if (toHotelDay != null) {
          hotelDayKeyRange =
              hotelDayKeyRange &
              t.hotelDayKey.isSmallerOrEqualValue(toHotelDay);
          legacyDateRange =
              legacyDateRange &
              t.paymentDate.isSmallerThanValue(Time.hotelDayEndIso(toHotelDay));
        }
        final hasHotelDayKey =
            t.hotelDayKey.isNotNull() & t.hotelDayKey.equals('').not();
        final hasNoHotelDayKey =
            t.hotelDayKey.isNull() | t.hotelDayKey.equals('');
        return (hasHotelDayKey & hotelDayKeyRange) |
            (hasNoHotelDayKey & legacyDateRange);
      });
    }
    if (roomNumber != null && roomNumber.isNotEmpty) {
      q.where((t) => t.roomNumber.equals(roomNumber));
    }
    if (revenueType != null && revenueType.isNotEmpty) {
      q.where((t) => t.revenueType.equals(revenueType));
    }
    q.orderBy([
      (t) => OrderingTerm(expression: t.paymentDate, mode: OrderingMode.desc),
    ]);
    final results = await q.get();
    if (fromHotelDay == null && toHotelDay == null) return results;
    return results
        .where((payment) {
          final hotelDayKey = HotelTimeEngine.resolvePaymentHotelDayKey(
            storedHotelDayKey: payment.hotelDayKey,
            paymentDate: payment.paymentDate,
          );
          if (hotelDayKey == null) return false;
          return (fromHotelDay == null ||
                  hotelDayKey.compareTo(fromHotelDay) >= 0) &&
              (toHotelDay == null || hotelDayKey.compareTo(toHotelDay) <= 0);
        })
        .toList(growable: false);
  }

  Future<List<Payment>> listByHotelDayKey(
    String hotelDayKey, {
    bool includeDeleted = false,
    bool includeVoided = false,
    String? revenueType,
  }) async {
    final q = select(payments);
    if (!includeDeleted) {
      q.where((t) => t.deletedAt.isNull());
    }
    if (!includeVoided) {
      q.where((t) => t.isVoided.equals(false));
    }

    q.where((t) => _hotelDayPredicate(t, hotelDayKey));

    if (revenueType != null && revenueType.isNotEmpty) {
      q.where((t) => t.revenueType.equals(revenueType));
    }

    final rows = await q.get();
    return rows
        .where(
          (payment) => HotelTimeEngine.paymentBelongsToHotelDay(
            storedHotelDayKey: payment.hotelDayKey,
            paymentDate: payment.paymentDate,
            hotelDayKey: hotelDayKey,
          ),
        )
        .toList(growable: false);
  }

  Future<Payment?> getById(int id) =>
      (select(payments)..where((t) => t.id.equals(id))).getSingleOrNull();
  Stream<Payment?> watchById(int id) =>
      (select(payments)..where((t) => t.id.equals(id))).watchSingleOrNull();

  /// يوحّد شكل UUID (بشرطات 8-4-4-4-12) كي تتطابق هويات المستندات
  /// البعيدة مع السجلات المحلية مهما كان مصدر التوليد.
  String _canonicalPaymentUuid(String value) {
    final trimmed = value.trim();
    if (trimmed.length == 32 && !trimmed.contains('-')) {
      return '${trimmed.substring(0, 8)}-${trimmed.substring(8, 12)}-'
          '${trimmed.substring(12, 16)}-${trimmed.substring(16, 20)}-'
          '${trimmed.substring(20)}';
    }
    return trimmed;
  }

  Future<int> insertOne(
    PaymentsCompanion data, {
    bool originIsServer = false,
  }) async {
    final now = Time.nowEpoch();
    final uu = _canonicalPaymentUuid(
      data.localUuid.present ? data.localUuid.value : IdGen.uuid(),
    );
    final deviceId = originIsServer
        ? null
        : await AppwriteSyncManager.ensureDeviceIdForLocalWrite();
    final comp = data.copyWith(
      localUuid: Value(uu),
      createdAt: Value(now),
      updatedAt: Value(now),
      lastModified: Value(now),
      origin: Value(originIsServer ? 'server' : 'local'),
      deviceId: originIsServer ? const Value.absent() : Value(deviceId!),
      serverId: data.serverPaymentId.present
          ? Value(data.serverPaymentId.value)
          : const Value.absent(),
    );

    // ✅ إصلاح PR review: إخراج FCM خارج transaction
    final id = await db.transaction(() async {
      // ✅ insertReturning: الصف الكامل (بالافتراضيات) من نفس
      // عبارة الإدراج — حمولة outbox بلا SELECT إعادة قراءة.
      final insertedRow = await into(payments).insertReturning(comp);
      if (!originIsServer) {
        await _mergeOutbox(
          op: 'create',
          localUuid: uu,
          serverId: comp.serverId.present ? comp.serverId.value : null,
          clientTs: now,
          payloadOverride: adapters.payments.toJsonForSource(
            insertedRow,
            src: Source.appwrite,
          ),
        );
      }
      return insertedRow.id;
    });

    // ✅ FCM: إشعار الأجهزة الأخرى بدفعة جديدة (fire-and-forget)
    // بعد نجاح الـ transaction — لن يُرسل لدفعة لم تُحفظ.
    if (!originIsServer && comp.amount.present) {
      // قراءة roomNumber من booking المرتبط (اختياري، best-effort)
      String? roomNumber;
      if (comp.bookingLocalId.present && comp.bookingLocalId.value != null) {
        try {
          final booking =
              await (db.select(db.bookings)
                    ..where((b) => b.id.equals(comp.bookingLocalId.value!)))
                  .getSingleOrNull();
          roomNumber = booking?.roomNumber;
        } catch (_) {
          // تجاهل — roomNumber اختياري في الإشعار
        }
      }
      unawaited(
        FcmSender().notifyPaymentAdded(
          amount: comp.amount.value,
          roomNumber: roomNumber ?? 'غير محدد',
        ),
      );
    }
    return id;
  }

  Future<int> updateById(
    int id,
    PaymentsCompanion data, {
    bool originIsServer = false,
  }) async {
    return db.transaction(() async {
      final now = Time.nowEpoch();
      final existing = await getById(id);
      if (existing == null) {
        return 0;
      }
      // ✅ (2026-11-02 فرع الأداء — مطابقة بيانات المزامنة 2026-11-29)
      // السجلات المالية المحصّنة لا تتغيّر إلا عبر عملية نطاق
      // مصرّحة مسبقاً مدقّقة (مثل PaymentVoidService).
      if (existing.isImmutable && !originIsServer) {
        return 0;
      }
      // ✅ إصلاح: عند originIsServer=true، نستخدم lastModified من البيانات الواردة
      // بدلاً من تعيين now، لمنع إعادة رفع البيانات المسحوبة من السيرفر
      final effectiveLastModified = originIsServer && data.lastModified.present
          ? data.lastModified
          : Value(now);
      final comp = data.copyWith(
        updatedAt: Value(now),
        lastModified: effectiveLastModified,
        version: Value(existing.version + 1),
      );
      final rows = await (update(
        payments,
      )..where((t) => t.id.equals(id))).write(comp);
      if (rows > 0 && !originIsServer) {
        await _mergeOutbox(
          op: 'update',
          localUuid: existing.localUuid,
          serverId: existing.serverId,
          clientTs: now,
        );
      }
      return rows;
    });
  }

  Future<int> softDelete(
    int id, {
    bool originIsServer = false,
    String? deletedByDevice,
    String? deletedByName,
  }) async {
    return db.transaction(() async {
      final now = Time.nowEpoch();
      final existing = await getById(id);
      if (existing == null) {
        return 0;
      }
      // ✅ (2026-11-02 فرع الأداء) المحصّن يمنع الحذف العادي —
      // المسح النهائي يمر حصراً عبر عملية مدقّقة.
      if (existing.isImmutable && !originIsServer) {
        return 0;
      }
      final rows = await (update(payments)..where((t) => t.id.equals(id)))
          .write(
            PaymentsCompanion(
              deletedAt: Value(now),
              updatedAt: Value(now),
              lastModified: Value(now),
              // ملاحظة: عمداويا هوية الحاذف
              // (deletedByDevice/deletedByName — migration 73 فرع الأداء) لم
              // تُضف إلى مخطط فرع Cloudflare بعد.
            ),
          );
      if (rows > 0 && !originIsServer) {
        // ✅ نستخدم 'update' بدلاً من 'delete' لأن softDelete يحدّث deletedAt
        // ولا يحذف المستند من Appwrite — الجهاز الآخر يحتاج رؤية deletedAt
        await _mergeOutbox(
          op: 'update',
          localUuid: existing.localUuid,
          serverId: existing.serverId,
          clientTs: now,
        );
      }
      return rows;
    });
  }

  Future<Map<String, dynamic>?> _payloadForLocalUuid(String localUuid) async {
    final row =
        await (select(payments)
              ..where((t) => t.localUuid.equals(localUuid))
              ..limit(1))
            .getSingleOrNull();
    if (row == null) {
      return null;
    }
    return adapters.payments.toJsonForSource(row, src: Source.appwrite);
  }

  Future<void> _mergeOutbox({
    required String op,
    required String localUuid,
    required int clientTs,
    int? serverId,
    Map<String, dynamic>? payloadOverride,
  }) async {
    // ✅ أداء: انظر bookings_dao — حمولة insertReturning بلا إعادة قراءة.
    final payload =
        payloadOverride ?? await _payloadForLocalUuid(localUuid);
    if (payload == null) {
      return;
    }
    await outboxDao.merge(
      entity: 'payments',
      op: op,
      localUuid: localUuid,
      serverId: serverId,
      payload: payload,
      clientTs: clientTs,
    );
  }

  // دوال النسخ الاحتياطي

  /// تصدير جميع المدفوعات إلى JSON
  Future<List<Map<String, dynamic>>> exportToJson() async {
    final paymentsList = await list();
    return paymentsList.map((payment) => payment.toJson()).toList();
  }

  /// استيراد المدفوعات من JSON
  /// ✅ إصلاح حرج: تغليف العملية بالكامل في transaction لمنع فقدان البيانات
  Future<void> importFromJson(
    List<Map<String, dynamic>> data, {
    bool clearExisting = false,
  }) async {
    await transaction(() async {
      if (clearExisting) {
        await delete(payments).go();
      }

      for (final paymentJson in data) {
        final payment = Payment.fromJson(paymentJson);
        await into(payments).insertOnConflictUpdate(
          PaymentsCompanion(
            serverPaymentId: Value(payment.serverPaymentId),
            bookingLocalId: Value(payment.bookingLocalId),
            serverBookingId: Value(payment.serverBookingId),
            roomNumber: Value(payment.roomNumber),
            amount: Value(payment.amount),
            paymentDate: Value(payment.paymentDate),
            notes: Value(payment.notes),
            paymentMethod: Value(payment.paymentMethod),
            revenueType: Value(payment.revenueType),
            hotelDayKey: Value(payment.hotelDayKey),
            linkedDebtUuid: Value(payment.linkedDebtUuid),
            bookingUuidCache: Value(payment.bookingUuidCache),
            cashTransactionLocalId: Value(payment.cashTransactionLocalId),
            cashTransactionServerId: Value(payment.cashTransactionServerId),
            serverId: Value(payment.serverId),
            createdAt: Value(payment.createdAt),
            updatedAt: Value(payment.updatedAt),
            deletedAt: Value(payment.deletedAt),
            lastModified: Value(payment.lastModified),
            version: Value(payment.version),
            origin: Value(payment.origin),
            receivedByUserId: Value(payment.receivedByUserId),
            receivedByName: Value(payment.receivedByName),
            receivedSessionUuid: Value(payment.receivedSessionUuid),
            receivedByCloudId: Value(payment.receivedByCloudId),
            // ✅ (2026-11-02 فرع الأداء — مطابقة بيانات المزامنة 2026-11-29)
            // أعلام الإلغاء والحصانة كانت تسقط عند
            // الاستيراد — فيعود السجل حياً وقابلاً للتعديل بعد
            // كل إعادة استيراد (إلغاء حقوق مفقودة).
            isVoided: Value(payment.isVoided),
            voidedAt: Value(payment.voidedAt),
            voidedBy: Value(payment.voidedBy),
            voidReason: Value(payment.voidReason),
            isPendingBalance: Value(payment.isPendingBalance),
            isImmutable: Value(payment.isImmutable),
            // حقول المزامنة المتبقية — طاقم السجل كاملاً.
            localUuid: Value(_canonicalPaymentUuid(payment.localUuid)),
            createdAtIso: Value(payment.createdAtIso),
            updatedAtIso: Value(payment.updatedAtIso),
            deletedAtIso: Value(payment.deletedAtIso),
            createdAtEpoch: Value(payment.createdAtEpoch),
            lastModifiedEpoch: Value(payment.lastModifiedEpoch),
            deviceId: Value(payment.deviceId),
            vectorClock: Value(payment.vectorClock),
            idempotencyKey: Value(payment.idempotencyKey),
          ),
        );
      }
    });
  }

  /// الحصول على عدد السجلات
  Future<int> getRecordCount() async {
    final query = selectOnly(payments)..addColumns([payments.id.count()]);
    final result = await query.getSingle();
    return result.read(payments.id.count()) ?? 0;
  }

  /// مسح جميع البيانات
  Future<void> clearAllData() async {
    await delete(payments).go();
  }

  @override
  TableInfo<Payments, Payment> get optimisticTable => payments;

  @override
  String get optimisticTableName => 'payments';

  @override
  GeneratedColumn<String> get optimisticLocalUuid => payments.localUuid;

  @override
  GeneratedColumn<int> get optimisticVersion => payments.version;
}
