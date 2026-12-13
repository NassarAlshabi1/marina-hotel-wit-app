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
import 'booking_derived_fields_service.dart';
import 'daos/outbox_dao.dart';
import 'local_db.dart';
import 'repositories/debts_repository.dart';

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
            'originalPaymentId': payment.id,
            'bookingUuid': bookingUuid,
            'voidedAmount': payment.amount.round(),
            'voidReason': voidReason,
            'voidedBy': voidedBy,
            'voidedAt': nowEpoch,
            'voidedAtIso': nowIso,
            'hotelDayKey': hotelDayKey,
            if (approvedBy != null) 'approvedBy': approvedBy,
          },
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
        );

        // 6) تحديث الحقول المشتقة للحجز فوراً (الرصيد الفعلي) — حتى لا
        // تبقى totalPaidCached/remainingBalanceCached تحسب الدفعة الملغاة
        // إلى أن يُTrigger تحديث لاحق. معاملة متداخلة (savepoint) آمنة.
        if (payment.bookingLocalId != null) {
          await BookingDerivedFieldsService(
            _db,
          ).refreshForBookingId(payment.bookingLocalId!);
        }

        // 7) ✅ (D1 — ملحق مراجعة النطاق الموسع 2026-12-10): عكس أثر
        // الإلغاء على الدين المرتبط. إيصال سداد الدين (linkedDebtUuid)
        // كان يُلغى دون أن تُمَس حالة الدين — فيبقى الدين مسدداً بالكامل
        // بينما الإيصال الملغى مستثنى من كل الإجماليات: يظهر الدين
        // مسدداً في تقرير الديون والصندوق بلا مقابل. الآن يُخصم مبلغ
        // الإيصال الملغى من المبلغ المسدد وتُشتق حالة التسديد من جديد
        // — كل ذلك داخل المعاملة نفسها، ثم يمر الدين عبر مستودع الديون
        // فيُسجّل في قائمة المزامنة بنفس مسار تحديث الديون المعتمد.
        final linkedDebtUuid = payment.linkedDebtUuid?.trim() ?? '';
        if (linkedDebtUuid.isNotEmpty) {
          await _recomputeDebtAfterVoid(
            debtUuid: linkedDebtUuid,
            voidedAmount: payment.amount,
            paymentUuid: paymentUuid,
          );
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

  /// يُرجع note محدثاً فقط إذا وُجد عنصر سجل يحمل UUID الإيصال المُلغى.
  /// النص الحر/JSON القديم بلا payment_uuid يبقى كما هو.
  String? _removeVoidedPaymentFromHistory(String? note, String paymentUuid) {
    if (note == null || !note.startsWith('{')) return null;
    try {
      final decoded = jsonDecode(note);
      if (decoded is! Map<String, dynamic>) return null;
      final payments = decoded['payments'];
      if (payments is! List<dynamic>) return null;
      final remaining = payments.where((entry) {
        if (entry is! Map) return true;
        return entry['payment_uuid'] != paymentUuid;
      }).toList();
      if (remaining.length == payments.length) return null;
      return jsonEncode({...decoded, 'payments': remaining});
    } catch (_) {
      return null;
    }
  }

  /// ✅ (D1) عكس أثر إلغاء إيصال سداد الدين على صف الدين نفسه.
  ///
  /// الطرح لا الجمع: مصدر حقيقة المبلغ المسدد هو صف الدين، بما يشمل
  /// الدفعات اليدوية السابقة أو المسدد المبدئي الذي قد لا يحمل إيصالاً.
  /// الإيصالات الجزئية الجديدة تُربط بعنصر سجل JSON عبر payment_uuid؛
  /// عند إلغاء الإيصال يُحذف ذلك العنصر وحده داخل المعاملة نفسها.
  ///
  /// الكتابة تمر عبر [DebtsRepository.update] — نفس مسار تحديث الديون
  /// المعتمد (bump version + outbox للمزامنة + نسخ احتياطي) — فترى بقية
  /// الأجهزة عودة الدين إلى قيد السداد عبر المزامنة العادية.
  Future<void> _recomputeDebtAfterVoid({
    required String debtUuid,
    required double voidedAmount,
    required String paymentUuid,
  }) async {
    final debt =
        await (_db.select(_db.debts)
              ..where((t) => t.localUuid.equals(debtUuid))
              ..limit(1))
            .getSingleOrNull();
    if (debt == null) {
      // الدين محذوف حذفاً نهائياً — لا صف لعكسه؛ السجل المالي يبقى
      // صحيحاً لأن الدفعة الملغاة مستثناة من التقارير أصلاً.
      dlog(
        () => '⚠️ PaymentVoid: الدين المرتبط $debtUuid غير موجود — تخطي العكس',
      );
      return;
    }

    final newPaid = (debt.paidAmount - voidedAmount).clamp(
      0.0,
      debt.totalAmount,
    );
    final remaining = (debt.totalAmount - newPaid).clamp(
      0.0,
      double.infinity,
    );
    final settled = remaining <= 0 ? 1 : 0;

    final updatedRows = await DebtsRepository(_db).update(
      id: debt.id,
      paidAmount: newPaid,
      remainingAmount: remaining,
      isSettled: settled,
      note: _removeVoidedPaymentFromHistory(debt.note, paymentUuid),
    );
    if (updatedRows != 1) {
      // داخل معاملة الإلغاء: الفشل هنا يُرجع كل شيء (الدفع، سجل الإلغاء،
      // السجل التدقيقي) — لا يبقى الدين مسدداً بينما الإيصال ملغى.
      throw StateError('تعذر عكس أثر الإلغاء على سجل الدين');
    }
    dlog(
      () =>
          '✅ PaymentVoid: عُكس أثر الإلغاء على الدين $debtUuid '
          '(المسدد $newPaid، المتبقي $remaining، التسديد $settled)',
    );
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
