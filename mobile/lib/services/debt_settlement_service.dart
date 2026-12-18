import 'dart:convert';

import '../repositories/debts_repository.dart';
import '../repositories/payments_repository.dart';
import '../utils/time.dart';
import 'local_db.dart';

/// نتيجة سداد دين (كلي أو جزئي) كما حُسبت داخل المعاملة.
class DebtSettlementResult {
  const DebtSettlementResult({
    required this.amountNow,
    required this.newPaidAmount,
    required this.newRemainingAmount,
    required this.isSettled,
    required this.paymentId,
  });

  final double amountNow;
  final double newPaidAmount;
  final double newRemainingAmount;
  final bool isSettled;
  final int paymentId;
}

/// سداد الديون — المسار الوحيد الذي يحرّك `paidAmount`.
///
/// كل سداد داخل معاملة واحدة:
/// 1. إعادة قراءة الدين لحظة التنفيذ (لا نسخة الشاشة القديمة).
/// 2. رفض الدين المسدَّد أو مبلغ يتجاوز المتبقي الفعلي أو كسر عشري.
/// 3. تحديث الدين + إنشاء دفعة حقيقية مرتبطة (`linkedDebtUuid` +
///    `bookingUuidCache` + رقم الغرفة) — إما معاً أو لا شيء.
class DebtSettlementService {
  DebtSettlementService(this.db);

  final AppDatabase db;

  /// [amount] فارغ = سداد كامل المتبقي كما هو داخل المعاملة.
  /// [historyEntry] يُلحق بسجل الدفعات JSON في حقل note إن مُرّر.
  Future<DebtSettlementResult> settle({
    required int debtId,
    double? amount,
    required String paymentMethod,
    String? paymentDateIso,
    String? paymentNotes,
    Map<String, dynamic>? historyEntry,
  }) {
    return db.transaction(() async {
      final debt =
          await (db.select(db.debts)
                ..where((t) => t.id.equals(debtId))
                ..where((t) => t.deletedAt.isNull())
                ..limit(1))
              .getSingleOrNull();
      if (debt == null) {
        throw StateError('الدين غير موجود — ربما حُذف');
      }

      // المتبقي الفعلي من الإجمالي والمدفوع، لا من حقل مخزّن قديم.
      final remaining = (debt.totalAmount - debt.paidAmount)
          .clamp(0.0, double.infinity)
          .toDouble();
      if (debt.isSettled == 1 || remaining <= 0) {
        throw StateError('هذا الدين مسدَّد بالفعل — لا يمكن سداده مرتين');
      }

      final amountNow = amount ?? remaining;
      if (amountNow <= 0 || amountNow % 1 != 0) {
        throw StateError('مبلغ السداد يجب أن يكون صحيحاً بلا كسور وأكبر من صفر');
      }
      if (amountNow > remaining) {
        throw StateError(
          'مبلغ السداد يتجاوز المتبقي الفعلي (${remaining.toStringAsFixed(0)})',
        );
      }

      // ربط الحجز: UUID الثابت ورقم الغرفة من الحجز المحلي إن وُجد،
      // وإلا UUID المخزّن على الدين نفسه (حجز وصل بالمزامنة).
      Booking? booking;
      if (debt.bookingLocalId != null) {
        booking =
            await (db.select(db.bookings)
                  ..where((b) => b.id.equals(debt.bookingLocalId!))
                  ..limit(1))
                .getSingleOrNull();
      }
      final bookingUuidCache = booking?.localUuid ?? debt.bookingUuidCache;
      final roomNumber = booking?.roomNumber;

      final newPaid = debt.paidAmount + amountNow;
      final newRemaining = (debt.totalAmount - newPaid)
          .clamp(0.0, double.infinity)
          .toDouble();
      final settled = newRemaining <= 0;
      final paymentIso = paymentDateIso ?? Time.nowPaymentIso();

      final updatedRows = await DebtsRepository(db).update(
        id: debt.id,
        paidAmount: newPaid,
        remainingAmount: newRemaining,
        isSettled: settled ? 1 : 0,
        paymentDate: paymentIso.split('T').first,
        note: historyEntry == null
            ? null
            : _appendHistoryNote(debt, historyEntry),
        bookingUuidCache: bookingUuidCache,
        allowPaidAmountChangeFromPaymentFlow: true,
      );
      if (updatedRows != 1) {
        throw StateError('تعذر تحديث سجل الدين');
      }

      final paymentId = await PaymentsRepository(db).create(
        amount: amountNow,
        paymentDate: paymentIso,
        paymentMethod: paymentMethod,
        revenueType: 'other',
        bookingLocalId: debt.bookingLocalId,
        roomNumber: roomNumber,
        notes: paymentNotes ?? 'تسديد دين — ${debt.guestName}',
        linkedDebtUuid: debt.localUuid,
        bookingUuidCacheOverride: bookingUuidCache,
      );

      return DebtSettlementResult(
        amountNow: amountNow,
        newPaidAmount: newPaid,
        newRemainingAmount: newRemaining,
        isSettled: settled,
        paymentId: paymentId,
      );
    });
  }

  /// إلحاق دفعة بسجل JSON في note مع الحفاظ على النص الأصلي.
  String _appendHistoryNote(Debt debt, Map<String, dynamic> entry) {
    final payments = <Map<String, dynamic>>[];
    String? originalNote;
    final note = debt.note ?? '';
    if (note.startsWith('{')) {
      try {
        final decoded = jsonDecode(note) as Map<String, dynamic>;
        final raw = decoded['payments'];
        if (raw is List) {
          payments.addAll(
            raw.whereType<Map<String, dynamic>>().map(
              Map<String, dynamic>.from,
            ),
          );
        }
        originalNote = decoded['original_note'] as String?;
      } catch (_) {
        // JSON تالف — يُحفظ كنص أصلي بدل ضياعه.
        originalNote = note;
      }
    } else if (note.isNotEmpty) {
      originalNote = note;
    }
    payments.add(entry);
    return jsonEncode(<String, dynamic>{
      'payments': payments,
      if (originalNote != null && originalNote.isNotEmpty)
        'original_note': originalNote,
    });
  }
}
