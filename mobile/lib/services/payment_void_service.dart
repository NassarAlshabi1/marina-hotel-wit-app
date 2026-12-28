// ignore_for_file: sort_constructors_first

import 'dart:convert';

import 'package:drift/drift.dart' as drift;

import '../utils/debug_log.dart';
import '../utils/hotel_time_engine.dart';
import '../utils/id.dart';
import '../utils/time.dart';
import 'adapters/adapter_registry.dart';
import 'adapters/source.dart';
import 'appwrite_sync_manager.dart';
import 'auth_local_store.dart';
import 'booking_derived_fields_service.dart';
import 'daos/outbox_dao.dart';
import 'local_db.dart';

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
  /// - `false` — فشل (الدفعة غير موجودة، مُلغاة مسبقاً، أو تعذر حل bookingUuid)
  ///
  /// Throws: لا يرمي استثناءات — كل الأخطاء تُسجّل ويُرجع false.
  Future<bool> voidPayment({
    required String paymentUuid,
    required String voidReason,
    required String voidedBy,
    String? approvedBy,
    // لحظة التنفيذ لحساب اليوم الفندقي الحالي (اختبارات/حتمية).
    DateTime? now,
    // استثناء مسمّى: حذف حجز/ضيف كاملاً يلغي دفعاته مهما كان يومها.
    bool allowOutsideCurrentHotelDayForBookingDeletion = false,
  }) async {
    try {
      return await _db.transaction(() async {
        // بوابة payments.void داخل المعاملة لحظة الالتزام — إلغاء
        // الصلاحية أثناء حوار مفتوح لا يمرّ. الرفض false كعقد الدالة.
        try {
          await AuthLocalStore().requireSessionPermission(
            'payments',
            'void',
            'ليست لديك صلاحية إلغاء دفعة — راجع مدير النظام',
          );
        } on StateError catch (e) {
          dlog(() => '⚠️ PaymentVoid: ${e.message}');
          return false;
        }
        // المنفّذ من الجلسة لا ادعاء المستدعي.
        voidedBy = await AuthLocalStore().sessionActorName() ?? voidedBy;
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

        // مبالغ صحيحة بلا كسور: مبلغ إرثي كسري يُقطع نحو الصفر في
        // سجل الإلغاء (100.5 ← 100) ولا يمنع الإلغاء.
        if (!payment.amount.isFinite) {
          dlog(() => 'PaymentVoid refused: amount is not finite');
          return false;
        }

        final nowEpoch = Time.nowEpoch();
        final nowIso = DateTime.now().toIso8601String();
        final voidUuid = IdGen.uuid();

        // 1.5) حل bookingUuid و hotelDayKey من الدفعة أو من الحجز المرتبط
        // ✅ OCR Comment #2: معالجة حالة عدم التمكن من حل bookingUuid/hotelDayKey
        String bookingUuid = payment.bookingUuidCache ?? '';
        final resolvedHotelDayKey = HotelTimeEngine.resolvePaymentHotelDayKey(
          storedHotelDayKey: payment.hotelDayKey,
          paymentDate: payment.paymentDate,
        );
        // سجل الإلغاء لا يحمل "" أبداً (نظير Kotlin 7a886f6): مخزّن
        // غير فارغ، وإلا مشتق من paymentDate، وإلا اليوم الحالي.
        final hotelDayKey =
            resolvedHotelDayKey ??
            HotelTimeEngine.getHotelDayKey(dateTime: now);

        // قرار المالك: إلغاء الدفعات لليوم الفندقي الحالي فقط (14:01 عدن)،
        // يُفرض في الخدمة لا الواجهة فقط. الحسم اليدوي للمعلّقة الإرثية
        // مستثنى لأنه قرار مستقل. البوابة على المفتاح المحلول من
        // الدفعة نفسها لا على fallback اليوم الحالي، فدفعة فاسدة
        // التاريخ لا تمرّ كأنها دفعة اليوم.
        if (!payment.isPendingBalance &&
            !allowOutsideCurrentHotelDayForBookingDeletion &&
            resolvedHotelDayKey !=
                HotelTimeEngine.getHotelDayKey(dateTime: now)) {
          dlog(() => '⚠️ PaymentVoid: إلغاء دفعات يوم سابق ممنوع');
          return false;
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

        // دفعة دين: حل الحجز من الدين المرتبط عند غيابه عن الدفعة.
        if (bookingUuid.isEmpty &&
            (payment.linkedDebtUuid ?? '').trim().isNotEmpty) {
          final debt = await _findLinkedDebt(
            payment.linkedDebtUuid!.trim(),
            excludeDeleted: false,
          );
          bookingUuid = (debt?.bookingUuidCache ?? '').trim();
          if (bookingUuid.isEmpty && debt?.bookingLocalId != null) {
            final booking =
                await (_db.select(_db.bookings)
                      ..where((t) => t.id.equals(debt!.bookingLocalId!))
                      ..limit(1))
                    .getSingleOrNull();
            bookingUuid = booking?.localUuid ?? '';
          }
        }

        // إذا لم نتمكن من حل bookingUuid، نرفض العملية
        // ✅ OCR Comment #2: هذا الفحص موجود بالفعل، الـ OCR لم يلحظه
        if (bookingUuid.isEmpty) {
          dlog(
            () =>
                '⚠️ PaymentVoid: تعذر حل bookingUuid للدفعة $paymentUuid '
                '(bookingLocalId=${payment.bookingLocalId}, '
                'bookingUuidCache=${payment.bookingUuidCache})',
          );
          return false;
        }

        // 2) إنشاء سجل PaymentVoid — الكيان المحفوظ كاملاً
        // لحمولة outbox (نظير Kotlin enqueueObject(entity.copy(id))).
        final savedVoid = await _db
            .into(_db.paymentVoids)
            .insertReturning(
              PaymentVoidsCompanion.insert(
                localUuid: voidUuid,
                originalPaymentUuid: paymentUuid,
                originalPaymentId: payment.id,
                bookingUuid: bookingUuid,
                voidedAmount: payment.amount.truncate(),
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
                amountImpact: drift.Value(payment.amount.truncate()),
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
          payload: savedVoid.toJson(),
        );

        // 5) تحديث outbox للدفعة المُلغاة (لأن isVoided تغيّر)
        // ✅ إصلاح فقدان بيانات (اكتشاف cloudflare_full_chain_contract_test
        // 2026-09-14): كانت الحمولة هنا جزئية ({isVoided, voided_*} فقط)
        // — وعند وجود عنصر create معلّق لنفس الدفعة (نافذة تجميع 3s أو
        // دون اتصال) كان الاستبدال يُسقط amount/payment_method كلياً،
        // فيتحول push إلى updateRecord بلا صف على D1 → createRecord
        // بقيم NOT NULL الافتراضية = دفعة تهبط بمبلغ 0. العقد: لقطة
        // صف كاملة عبر نفس محوّل PaymentsDao (toJsonForSource) — الصف
        // المقروء بعد التحديث يحمل حقول الإبطال أصلاً.
        final freshPayment = await (_db.select(
          _db.payments,
        )..where((t) => t.localUuid.equals(paymentUuid))).getSingle();
        await _outboxDao.merge(
          entity: 'payments',
          op: 'update',
          localUuid: paymentUuid,
          clientTs: nowEpoch,
          payload: AdapterRegistry(
            _db,
          ).payments.toJsonForSource(freshPayment, src: Source.appwrite),
          basePayload: payment.toJson(),
        );

        // 5.5) دفعة مرتبطة بدين: إلغاؤها يعيد فتح الدين بقدر الموزع
        // منه فعلاً (لا يتجاوز مدفوع الدين) داخل المعاملة نفسها،
        // مع outbox للدين وسجل دفعاته في note.
        final linkedDebtUuid = (payment.linkedDebtUuid ?? '').trim();
        if (linkedDebtUuid.isNotEmpty) {
          final debt = await _findLinkedDebt(
            linkedDebtUuid,
            excludeDeleted: true,
          );
          if (debt != null) {
            final totalWhole = debt.totalAmount.truncateToDouble();
            final paidWhole = debt.paidAmount.truncateToDouble();
            final allocated = payment.amount
                .truncateToDouble()
                .clamp(0, paidWhole < 0 ? 0 : paidWhole)
                .toDouble();
            if (allocated > 0) {
              final newPaid = paidWhole - allocated;
              final newRemaining = (totalWhole - newPaid)
                  .clamp(0, double.infinity)
                  .toDouble();
              // إزالة آخر قيد مطابق من سجل الدفعات الجزئية في note.
              var newNote = debt.note;
              final note = debt.note ?? '';
              if (note.startsWith('{')) {
                try {
                  final decoded = jsonDecode(note) as Map<String, dynamic>;
                  final history = (decoded['payments'] as List<dynamic>?)
                      ?.map((e) => Map<String, dynamic>.from(e as Map))
                      .toList();
                  if (history != null) {
                    final idx = history.lastIndexWhere(
                      (e) =>
                          ((e['amount'] as num?)?.toDouble() ?? 0)
                              .truncateToDouble() ==
                          allocated,
                    );
                    if (idx >= 0) {
                      history.removeAt(idx);
                      decoded['payments'] = history;
                      newNote = jsonEncode(decoded);
                    }
                  }
                } catch (_) {
                  // note غير منظم — يبقى كما هو.
                }
              }
              await (_db.update(
                _db.debts,
              )..where((t) => t.id.equals(debt.id))).write(
                DebtsCompanion(
                  paidAmount: drift.Value(newPaid),
                  remainingAmount: drift.Value(newRemaining),
                  isSettled: drift.Value(newRemaining <= 0 ? 1 : 0),
                  note: drift.Value(newNote),
                  updatedAt: drift.Value(nowEpoch),
                  lastModified: drift.Value(nowEpoch),
                  lastModifiedEpoch: drift.Value(nowEpoch),
                  version: drift.Value(debt.version + 1),
                ),
              );
              final freshDebt = await (_db.select(
                _db.debts,
              )..where((t) => t.id.equals(debt.id))).getSingle();
              await _outboxDao.merge(
                entity: 'debts',
                op: 'update',
                localUuid: debt.localUuid,
                clientTs: nowEpoch,
                payload: AdapterRegistry(
                  _db,
                ).debts.toJsonForSource(freshDebt, src: Source.appwrite),
                basePayload: debt.toJson(),
              );
            }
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
    } catch (e, st) {
      dlog(() => '❌ PaymentVoid: فشل إلغاء الدفعة $paymentUuid: $e');
      dlog(() => 'Stack: $st');
      return false;
    }
  }

  /// حسم يدوي فردي لدفعة معلّقة إرثية: تأكيدها مدفوعة فتدخل
  /// الاحتساب من الآن. بصلاحية payments.void (يمرّرها المستدعي من
  /// جلسة المستخدم — [authorized])، وباستثناء قاعدة اليوم الحالي:
  /// المعلّقة قديمة بطبيعتها وحسمها قرار مستقل. ذري: تحديث + outbox
  /// بلقطة كاملة + تحديث مشتقات الحجز في معاملة واحدة. ليست معلّقة/
  /// ملغاة/محذوفة = لا عمل (لا احتساب مزدوج).
  Future<bool> confirmPendingBalance({
    required String paymentUuid,
    required bool authorized,
  }) async {
    if (!authorized) {
      dlog(() => '⚠️ ConfirmPending: بلا صلاحية payments.void');
      return false;
    }
    try {
      return await _db.transaction(() async {
        final payment =
            await (_db.select(_db.payments)
                  ..where((t) => t.localUuid.equals(paymentUuid))
                  ..limit(1))
                .getSingleOrNull();
        if (payment == null ||
            !payment.isPendingBalance ||
            payment.isVoided ||
            payment.deletedAt != null) {
          return false;
        }
        final nowEpoch = Time.nowEpoch();
        await (_db.update(
          _db.payments,
        )..where((t) => t.localUuid.equals(paymentUuid))).write(
          PaymentsCompanion(
            isPendingBalance: const drift.Value(false),
            amount: drift.Value(payment.amount.truncateToDouble()),
            updatedAt: drift.Value(nowEpoch),
            lastModified: drift.Value(nowEpoch),
            version: drift.Value(payment.version + 1),
          ),
        );
        final fresh = await (_db.select(
          _db.payments,
        )..where((t) => t.localUuid.equals(paymentUuid))).getSingle();
        await _outboxDao.merge(
          entity: 'payments',
          op: 'update',
          localUuid: paymentUuid,
          clientTs: nowEpoch,
          payload: AdapterRegistry(
            _db,
          ).payments.toJsonForSource(fresh, src: Source.appwrite),
        );
        if (payment.bookingLocalId != null) {
          await BookingDerivedFieldsService(
            _db,
          ).refreshForBookingId(payment.bookingLocalId!);
        }
        return true;
      });
    } catch (e, st) {
      dlog(() => '❌ ConfirmPending: فشل حسم $paymentUuid: $e');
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

  /// جلب سجل الإلغاء لدفعة معينة — استعلام مستهدف بمطابقة UUID
  /// مُطبَّعة (حالة/شرطات) على الرجلين، الأحدث أولاً، بلا محذوفة
  /// (نظير Kotlin 1aa92215 getByPaymentUuidComparable).
  Future<PaymentVoid?> getVoidForPayment(String paymentUuid) async {
    final comparable = paymentUuid.trim().toLowerCase().replaceAll('-', '');
    if (comparable.isEmpty) return null;
    final rows = await _db
        .customSelect(
          'SELECT * FROM payment_voids WHERE deleted_at IS NULL '
          'AND (LOWER(REPLACE(original_payment_uuid, \'-\', \'\')) = ? '
          'OR (payment_uuid IS NOT NULL AND '
          'LOWER(REPLACE(payment_uuid, \'-\', \'\')) = ?)) '
          'ORDER BY id DESC LIMIT 1',
          variables: [
            drift.Variable.withString(comparable),
            drift.Variable.withString(comparable),
          ],
          readsFrom: {_db.paymentVoids},
        )
        .get();
    return rows.isEmpty ? null : _db.paymentVoids.map(rows.first.data);
  }

  /// دين مرتبط بهويته: local_uuid أولاً ثم debt_uuid التراثي
  /// (نظير Kotlin getByDebtUuid) — استعلام مستهدف واحد.
  Future<Debt?> _findLinkedDebt(
    String linkedDebtUuid, {
    required bool excludeDeleted,
  }) async {
    final rows = await _db
        .customSelect(
          'SELECT * FROM debts WHERE '
          '(local_uuid = ? OR debt_uuid = ?) '
          '${excludeDeleted ? 'AND deleted_at IS NULL ' : ''}'
          'ORDER BY CASE WHEN local_uuid = ? THEN 0 ELSE 1 END LIMIT 1',
          variables: [
            drift.Variable.withString(linkedDebtUuid),
            drift.Variable.withString(linkedDebtUuid),
            drift.Variable.withString(linkedDebtUuid),
          ],
          readsFrom: {_db.debts},
        )
        .get();
    return rows.isEmpty ? null : _db.debts.map(rows.first.data);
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
