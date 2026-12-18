// ignore_for_file: sort_constructors_first

import 'package:drift/drift.dart' as drift;

import '../repositories/debts_repository.dart';
import '../utils/hotel_time_engine.dart';
import '../utils/id.dart';
import '../utils/time.dart';
import 'appwrite_sync_manager.dart';
import 'booking_derived_fields_service.dart';
import 'daos/outbox_dao.dart';
import 'local_db.dart';
import 'package:marina_hotel_mobile/utils/debug_log.dart';

/// خدمة إلغاء الدفعات (Payment Void)
///
/// خدمة مالية حرجة مسؤولة عن إلغاء الدفعات بشكل آمن وعكسي.
/// تستخدم transactions لضمان atomicity، وتُسجّل كل عملية في outbox للمزامنة.
///
/// ## الاستخدام
/// ```dart
/// final voidService = PaymentVoidService(db);
/// final success = await voidService.voidPayment(
///   paymentUuid: 'pay_abc123',
///   voidReason: 'دفعة مكررة - تم إنشاؤها بالخطأ',
///   voidedBy: 'admin',
///   approvedBy: 'manager', // اختياري
/// );
/// ```
///
/// ## عند إلغاء دفعة:
/// 1. تُنشأ سجل PaymentVoid يحوي تفاصيل الإلغاء (المبلغ، السبب، المُلغي، الوقت)
/// 2. تُحدَّث الدفعة الأصلية: isVoided=true, voidedAt, voidedBy, voidReason
/// 3. يُسجَّل PaymentVoid في outbox للمزامنة مع Appwrite Cloud
/// 4. تُحدَّث الدفعة في outbox أيضاً (لأن isVoided تغيّر)
/// 5. يُزاد version field للدفعة (Optimistic Concurrency Control)
///
/// ## الأمان
/// - كل العملية في transaction واحد (atomic)
/// - فحص مزدوج: الدفعة موجودة + غير مُلغاة مسبقاً
/// - bump version لمنع تعارض المزامنة
/// - تسجيل كل التفاصيل في outbox لـ audit trail
///
/// ✅ OCR Review (2026-08-06): تم تحسين التوثيق بناءً على مراجعة OCR.
class PaymentVoidService {
  final AppDatabase _db;
  final OutboxDao _outboxDao;

  PaymentVoidService(this._db) : _outboxDao = OutboxDao(_db);

  /// إلغاء دفعة موجودة بشكل آمن وعكسي.
  ///
  /// العملية atomic (كل أو لا شيء): إذا فشل أي خطوة، تُلغى كل التغييرات.
  ///
  /// [paymentUuid] — localUuid للدفعة المراد إلغاؤها (مطلوب)
  /// [voidReason] — سبب الإلغاء (مطلوب، يُسجّل للـ audit)
  /// [voidedBy] — اسم/معرف المستخدم الذي ألغى الدفعة (مطلوب)
  /// [approvedBy] — اسم/معرف المستخدم الذي وافق على الإلغاء (اختياري)
  ///
  /// Returns:
  /// - `true` — نجح الإلغاء
  /// - `false` — فشل (الدفعة غير موجودة، مُلغاة مسبقاً، أو مرجع حجزها
  ///   معلّق بلا صف حجز). دفعة بلا حجز أصلاً (سداد دين مستقل) تُلغى
  ///   بـ bookingUuid فارغ في سجل الإلغاء.
  ///
  /// Throws: StateError عند محاولة إلغاء دفعة يوم فندقي سابق بلا
  /// استثناء حذف الحجز — رفض صريح لا يمرّ صامتاً كنجاح. بقية
  /// الأخطاء تُسجّل ويُرجع false.
  Future<bool> voidPayment({
    required String paymentUuid,
    required String voidReason,
    required String voidedBy,
    String? approvedBy,
    // استثناء صريح مسمّى: حذف حجز/ضيف كاملاً يلغي دفعاته مهما كان
    // يومها الفندقي. أي إلغاء عادي يبقى لليوم الفندقي الحالي فقط.
    bool allowOutsideCurrentHotelDayForBookingDeletion = false,
    // لحظة التنفيذ لحساب اليوم الفندقي الحالي (اختبارات/حتمية).
    DateTime? now,
  }) async {
    try {
      return await _db.transaction(() async {
        // 1) جلب الدفعة الأصلية
        final payment =
            await (_db.select(_db.payments)
                  ..where((t) => t.localUuid.equals(paymentUuid))
                  ..limit(1))
                .getSingleOrNull();

        if (payment == null) {
          dlog(() => '⚠️ PaymentVoid: الدفعة $paymentUuid غير موجودة');
          return false;
        }

        // ✅ فحص مزدوج: الدفعة غير مُلغاة مسبقاً (OCR Comment #1 - كان موجوداً بالفعل)
        if (payment.isVoided) {
          dlog(() => '⚠️ PaymentVoid: الدفعة $paymentUuid مُلغاة مسبقاً');
          return false;
        }

        // No currency scale is declared: do not silently round REAL amounts
        // into the integer voidedAmount schema. Reject unrepresentable values.
        if (!payment.amount.isFinite ||
            payment.amount != payment.amount.roundToDouble()) {
          dlog(() => 'PaymentVoid refused: amount requires rounding');
          return false;
        }

        final nowEpoch = Time.nowEpoch();
        final nowIso = DateTime.now().toIso8601String();
        final voidUuid = IdGen.uuid();

        // 1.5) حل bookingUuid و hotelDayKey من الدفعة أو من الحجز المرتبط
        // ✅ OCR Comment #2: معالجة حالة عدم التمكن من حل bookingUuid/hotelDayKey
        String bookingUuid = payment.bookingUuidCache ?? '';
        final hotelDayKey = HotelTimeEngine.resolvePaymentHotelDayKey(
          storedHotelDayKey: payment.hotelDayKey,
          paymentDate: payment.paymentDate,
        );
        if (hotelDayKey == null) {
          throw StateError('تعذر تحديد اليوم الفندقي للدفعة المراد إلغاؤها');
        }

        // ✅ قاعدة اليوم الفندقي الحالي — إعادة فحص لحظة التنفيذ داخل
        // المعاملة (لا اعتماد على فحص الواجهة وقت فتح الحوار): دفعة
        // يوم سابق لا تُلغى، حتى لو عبرت منتصف اليوم الفندقي أثناء
        // بقاء الحوار مفتوحاً. الاستثناء الوحيد حذف حجز/ضيف كاملاً.
        if (!allowOutsideCurrentHotelDayForBookingDeletion &&
            hotelDayKey != HotelTimeEngine.getHotelDayKey(dateTime: now)) {
          throw StateError(
            'لا يمكن إلغاء دفعة من يوم فندقي سابق ($hotelDayKey) — '
            'الإلغاء لليوم الفندقي الحالي فقط',
          );
        }

        // إذا لم يكن bookingUuid متوفراً، نحاول حله من bookingLocalId
        if (bookingUuid.isEmpty && payment.bookingLocalId != null) {
          final booking =
              await (_db.select(_db.bookings)
                    ..where((t) => t.id.equals(payment.bookingLocalId!))
                    ..limit(1))
                  .getSingleOrNull();
          if (booking != null) {
            bookingUuid = booking.localUuid;
          }
        }

        // مرجع حجز موجود لكن صفّه مفقود = بيانات تالفة، نرفض.
        // أما دفعة بلا أي مرجع حجز أصلاً (سداد دين مستقل منشأ يدوياً
        // بلا حجز) فمشروعة: تُلغى بـ bookingUuid فارغ — العمود NOT NULL
        // ومحوّل المزامنة يستخدم '' أصلاً عند غياب القيمة — وإلغاؤها
        // يعيد فتح الدين المرتبط في الخطوة 5.5 أدناه.
        if (bookingUuid.isEmpty && payment.bookingLocalId != null) {
          dlog(
            () =>
                '⚠️ PaymentVoid: تعذر حل bookingUuid للدفعة $paymentUuid '
                '(bookingLocalId=${payment.bookingLocalId}, '
                'bookingUuidCache=${payment.bookingUuidCache})',
          );
          return false;
        }

        // 2) إنشاء سجل PaymentVoid
        await _db
            .into(_db.paymentVoids)
            .insert(
              PaymentVoidsCompanion.insert(
                localUuid: voidUuid,
                originalPaymentUuid: paymentUuid,
                originalPaymentId: payment.id,
                bookingUuid: bookingUuid,
                voidedAmount: payment.amount.toInt(),
                voidReason: voidReason,
                voidedBy: voidedBy,
                voidedAt: nowEpoch,
                voidedAtIso: nowIso,
                hotelDayKey: hotelDayKey,
                createdAt: nowEpoch,
                updatedAt: nowEpoch,
                lastModified: nowEpoch,
                origin: const drift.Value('local'),
                deviceId: drift.Value(
                  AppwriteSyncManager.currentDeviceIdStatic ?? '',
                ),
                approvedBy: drift.Value(approvedBy),
              ),
            );

        // Durable audit entry, in the same transaction as the void.
        await _db
            .into(_db.auditLogs)
            .insert(
              AuditLogsCompanion.insert(
                localUuid: voidUuid,
                operationType: 'void',
                entityType: 'payments',
                entityUuid: paymentUuid,
                entityId: drift.Value(payment.id),
                previousState: const drift.Value('{"isVoided":false}'),
                newState: const drift.Value('{"isVoided":true}'),
                changedFields: const drift.Value(
                  'isVoided,voidedAt,voidedBy,voidReason',
                ),
                performedBy: voidedBy,
                hotelDayKey: hotelDayKey,
                timestamp: nowEpoch,
                timestampIso: nowIso,
                updatedAt: nowEpoch,
                lastModified: nowEpoch,
                isFinancial: const drift.Value(true),
                amountImpact: drift.Value(payment.amount.toInt()),
                deviceId: drift.Value(
                  AppwriteSyncManager.currentDeviceIdStatic ?? '',
                ),
                createdAt: nowEpoch,
              ),
            );

        // 3) تحديث الدفعة الأصلية: isVoided=true + voidedAt + voidedBy
        // ✅ bump version لتفعيل OCC عند الدفع لاحقاً
        await (_db.update(
          _db.payments,
        )..where((t) => t.localUuid.equals(paymentUuid))).write(
          PaymentsCompanion(
            isVoided: const drift.Value(true),
            voidedAt: drift.Value(nowEpoch),
            voidedBy: drift.Value(voidedBy),
            voidReason: drift.Value(voidReason),
            // تصبح الدفعة الملغاة غير قابلة للتعديل محلياً، ويُرفع ذلك
            // مع سجل payment_voids ليبقى السلوك متطابقاً على كل جهاز.
            isImmutable: const drift.Value(true),
            updatedAt: drift.Value(nowEpoch),
            lastModified: drift.Value(nowEpoch),
            version: drift.Value(payment.version + 1),
          ),
        );

        // 4) تسجيل PaymentVoid في outbox للمزامنة
        await _outboxDao.merge(
          entity: 'payment_voids',
          op: 'create',
          localUuid: voidUuid,
          clientTs: nowEpoch,
          payload: {
            'originalPaymentUuid': paymentUuid,
            'bookingUuid': bookingUuid,
            'voidedAmount': payment.amount.toInt(),
            'voidReason': voidReason,
            'voidedBy': voidedBy,
            'voidedAt': nowEpoch,
            'voidedAtIso': nowIso,
            'hotelDayKey': hotelDayKey,
            if (approvedBy != null) 'approvedBy': approvedBy,
          },
        );

        // 5) تحديث outbox للدفعة المُلغاة (لأن isVoided تغيّر)
        await _outboxDao.merge(
          entity: 'payments',
          op: 'update',
          localUuid: paymentUuid,
          clientTs: nowEpoch,
          payload: {
            'isVoided': true,
            'voidedAt': nowEpoch,
            'voidedBy': voidedBy,
            'voidReason': voidReason,
            'isImmutable': true,
          },
        );

        // 5.5) دفعة سداد دين: إلغاؤها يعيد فتح الدين داخل نفس المعاملة
        // — ينقص paidAmount بمبلغها ويُعاد حساب المتبقي/المسدد، فلا
        // يبقى الدين «مسدداً» بلا مال فعلي خلفه.
        final linkedDebtUuid = payment.linkedDebtUuid?.trim() ?? '';
        if (linkedDebtUuid.isNotEmpty && payment.amount > 0) {
          final debt =
              await (_db.select(_db.debts)
                    ..where(
                      (t) => t.localUuid.isIn(IdGen.uuidVariants(linkedDebtUuid)),
                    )
                    ..where((t) => t.deletedAt.isNull())
                    ..limit(1))
                  .getSingleOrNull();
          if (debt != null) {
            final newPaid = (debt.paidAmount - payment.amount)
                .clamp(0.0, double.infinity)
                .toDouble();
            final newRemaining = (debt.totalAmount - newPaid)
                .clamp(0.0, double.infinity)
                .toDouble();
            await DebtsRepository(_db).update(
              id: debt.id,
              paidAmount: newPaid,
              remainingAmount: newRemaining,
              isSettled: newRemaining <= 0 ? 1 : 0,
              allowPaidAmountChangeFromPaymentFlow: true,
            );
          }
        }

        // 6) تحديث الحقول المشتقة للحجز فوراً (الرصيد الفعلي) — حتى لا
        // تبقى totalPaidCached/remainingBalanceCached تحسب الدفعة الملغاة
        // إلى أن يُTrigger تحديث لاحق. معاملة متداخلة (savepoint) آمنة.
        if (payment.bookingLocalId != null) {
          await BookingDerivedFieldsService(
            _db,
          ).refreshForBookingId(payment.bookingLocalId!);
        }

        dlog(() => '✅ PaymentVoid: تم إلغاء الدفعة $paymentUuid بنجاح');
        return true;
      });
    } on StateError {
      // رفض اليوم الفندقي/تعذر تحديده — يصل للمستدعي كفشل صريح.
      rethrow;
    } catch (e, st) {
      dlog(() => '❌ PaymentVoid: فشل إلغاء الدفعة $paymentUuid: $e');
      dlog(() => 'Stack: $st');
      return false;
    }
  }

  /// التحقق هل الدفعة مُلغاة
  Future<bool> isPaymentVoided(String paymentUuid) async {
    final payment =
        await (_db.select(_db.payments)
              ..where((t) => t.localUuid.equals(paymentUuid))
              ..limit(1))
            .getSingleOrNull();
    return payment?.isVoided ?? false;
  }

  /// جلب سجل الإلغاء لدفعة معينة
  Future<PaymentVoid?> getVoidForPayment(String paymentUuid) async {
    return (_db.select(_db.paymentVoids)
          ..where((t) => t.originalPaymentUuid.equals(paymentUuid))
          ..limit(1))
        .getSingleOrNull();
  }

  /// جلب كل عمليات الإلغاء في يوم فندقي معين
  Future<List<PaymentVoid>> getVoidsForHotelDay(String hotelDayKey) async {
    return (_db.select(_db.paymentVoids)
          ..where((t) => t.hotelDayKey.equals(hotelDayKey))
          ..where((t) => t.deletedAt.isNull())
          ..orderBy([(t) => drift.OrderingTerm.desc(t.voidedAt)]))
        .get();
  }
}
