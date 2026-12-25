// ═══════════════════════════════════════════════════════════════
//  salary_mirror_matcher.dart
//
//  عقد الربط الثابت:
//   • local_uuid هو هوية كل سجل.
//   • expenses.employee_uuid / salary_withdrawals.employee_uuid يربطان
//     الموظف عبر الأجهزة.
//   • salary_withdrawals.expense_uuid / expenses.withdrawal_uuid يربطان
//     المرآة المالية عبر الأجهزة.
//
//  expense_id وreason=exp_<id> لا يُستخدمان إلا كمسار توافق لبيانات
//  محلية قديمة تفتقد روابط UUID؛ لا يُعتمدان كهوية مزامنة.
// ═══════════════════════════════════════════════════════════════

import 'package:drift/drift.dart';

import '../utils/hotel_time_engine.dart';
import 'local_db.dart';
import 'salary_expense_classifier.dart';
import 'sync/payload_mapper.dart';

class SalaryMirrorMatcher {
  SalaryMirrorMatcher._();

  static final RegExp _expenseRefPattern = RegExp(r'exp_(\d+)');

  /// هل توجد علامة رابط للمرآة؟ تُستكمل العلامات العكسية من expenses
  /// في dedupeMirrorDuplicates لأن هذه الدالة لا تقرأ قاعدة البيانات.

  /// ✅ علامة المرآة بحقول صريحة (عقد فرع الأداء) — بلا قراءة Drift.
  static bool hasMirrorMarkerFields({
    required int? expenseId,
    required String? reason,
  }) {
    final rawReason = (reason ?? '').trim();
    if (rawReason.startsWith('direct_withdrawal_')) return false;
    if (expenseId != null && expenseId > 0) return true;
    return RegExp(r'exp_\d+').hasMatch(rawReason);
  }

  static bool hasMirrorMarker(SalaryWithdrawal sw) {
    if (_nonEmpty(sw.expenseUuid) != null) return true;
    if (sw.expenseId != null && sw.expenseId! > 0) return true;
    final reason = sw.reason;
    return reason != null && _expenseRefPattern.hasMatch(reason);
  }

  /// رابط UUID متوافق بين سجل المصروف وسجل السحبة.
  /// إذا وُجدت مراجع UUID متعارضة، لا نُسقطها إلى مطابقة رقمية.
  static bool hasStableExpenseLink(Expense expense, SalaryWithdrawal sw) {
    final expenseRef = _nonEmpty(sw.expenseUuid);
    final withdrawalRef = _nonEmpty(expense.withdrawalUuid);

    if (expenseRef != null && expenseRef != expense.localUuid) return false;
    if (withdrawalRef != null && withdrawalRef != sw.localUuid) return false;

    return expenseRef == expense.localUuid || withdrawalRef == sw.localUuid;
  }

  /// مطابقة الموظف عبر UUID أولاً. لا نستخدم الأرقام المحلية إذا كان
  /// أحد الطرفين يحمل UUID؛ اختلاف UUID دليل تعارض لا يجوز تجاهله.
  static bool employeesMatch(Expense expense, SalaryWithdrawal sw) {
    final expenseUuid = _nonEmpty(expense.employeeUuid);
    final withdrawalUuid = _nonEmpty(sw.employeeUuid);
    if (expenseUuid != null || withdrawalUuid != null) {
      return expenseUuid != null &&
          withdrawalUuid != null &&
          expenseUuid == withdrawalUuid;
    }
    if (expense.employeeLinkCleared != 0) return false;
    return expense.relatedId != null && expense.relatedId == sw.employeeId;
  }

  /// يحل مرجع السحبة إلى local_uuid للمصروف الحي.
  /// UUID هو المصدر الأول والمرجع الرقمي لا يُستخدم إلا إذا كان UUID
  /// مفقوداً بالكامل في السجل القديم.
  static Future<String?> resolveLinkedExpenseUuid(
    AppDatabase db,
    SalaryWithdrawal sw,
  ) async {
    final stableRef = _nonEmpty(sw.expenseUuid);
    if (stableRef != null) {
      final expense = await _liveExpenseByUuid(db, stableRef);
      return expense != null &&
              PayloadMapper.isSalaryExpenseType(expense.expenseType) &&
              hasStableExpenseLink(expense, sw)
          ? stableRef
          : null;
    }

    // الرابط العكسي المستقر في expenses.
    final reverseRows =
        await (db.select(db.expenses)..where(
              (e) =>
                  e.withdrawalUuid.equals(sw.localUuid) & e.deletedAt.isNull(),
            ))
            .get();
    final reverseUuids = reverseRows
        .where((e) => PayloadMapper.isSalaryExpenseType(e.expenseType))
        .map((e) => e.localUuid)
        .where((uuid) => uuid.isNotEmpty)
        .toSet();
    if (reverseUuids.length == 1) return reverseUuids.single;
    if (reverseUuids.length > 1) return null;

    // توافق فقط لسجلات محلية قديمة لم تُخزّن expense_uuid.
    final legacyId = sw.expenseId;
    if (legacyId != null && legacyId > 0) {
      final uuid = await _liveExpenseUuidByLocalId(db, legacyId);
      if (uuid != null) return uuid;
    }

    final reason = sw.reason;
    if (reason == null || reason.isEmpty) return null;
    final candidateIds = _expenseRefPattern
        .allMatches(reason)
        .map((m) => int.tryParse(m.group(1)!))
        .whereType<int>()
        .toSet();
    final liveUuids = <String>{};
    for (final id in candidateIds) {
      final uuid = await _liveExpenseUuidByLocalId(db, id);
      if (uuid != null) liveUuids.add(uuid);
    }
    return liveUuids.length == 1 ? liveUuids.single : null;
  }

  static Future<String?> _liveExpenseUuidByLocalId(
    AppDatabase db,
    int expenseId,
  ) async {
    final row =
        await (db.select(db.expenses)..where(
              (e) => e.id.equals(expenseId) & e.deletedAt.isNull(),
            ))
            .getSingleOrNull();
    if (row == null || !PayloadMapper.isSalaryExpenseType(row.expenseType)) {
      return null;
    }
    return row.localUuid;
  }

  static Future<Expense?> _liveExpenseByUuid(
    AppDatabase db,
    String expenseUuid,
  ) async {
    return (db.select(db.expenses)..where(
          (e) => e.localUuid.equals(expenseUuid) & e.deletedAt.isNull(),
        ))
        .getSingleOrNull();
  }

  static String? _nonEmpty(String? value) {
    final trimmed = value?.trim();
    return trimmed == null || trimmed.isEmpty ? null : trimmed;
  }

  /// ✅ (من فرع الأداء) حل معرّف المصروف المرتبط بسحبة راتب عبر
  /// مستويات الهوية:
  /// - المستوى 0 (الهوية): [expenseUuid] → localUuid المصروف — حتمي.
  /// - المستوى 1: عمود expense_id الرقمي (محلي فقط).
  /// - المستوى 2: نمط reason=exp_N.
  static bool isMirrorOfReadExpense({
    required int? expenseId,
    required String? reason,
    required double amount,
    required String? hotelDayKey,
    required String withdrawDate,
    required int employeeId,
    required Iterable<MirrorExpenseCandidate> expenses,
    String? expenseUuid,
    String? withdrawalLocalUuid,
  }) {
    // ── الحارس: السحوبات المباشرة الحقيقية ليست مرايا أبداً ──
    // يُنشئها زر «سحب راتب» في شاشة الموظفين بلا مصروف مقابل — نقد خرج
    // فعلاً ويجب أن يُعَد مرة واحدة في التقارير والاستحقاق معاً.
    final rawReason0 = (reason ?? '').trim();
    if (rawReason0.startsWith('direct_withdrawal_')) return false;

    // ── المستوى 0: هوية العملية (UUID) — حتمي وعابر للأجهزة ──
    // رابط الهوية محسوم من مصدر البيانات نفسه (إنشاء/تعديل العملية)، فلا
    // يعتمد على اسم الموظف ولا اليوم ولا المبلغ — سحبتان متطابقتان تماماً
    // (نفس الموظف/اليوم/المبلغ) تظلان عمليتين مستقلتين لأن هويتهما مختلفة.
    final eu = (expenseUuid ?? '').trim();
    if (eu.isNotEmpty) {
      for (final e in expenses) {
        final candUuid = (e.localUuid ?? '').trim();
        if (candUuid.isNotEmpty && candUuid == eu) return true;
      }
    }
    final wlu = (withdrawalLocalUuid ?? '').trim();
    if (wlu.isNotEmpty) {
      for (final e in expenses) {
        final stamped = (e.withdrawalUuid ?? '').trim();
        // حارس الختم الذاتي الفاسد (خطأ تاريخي كان يختم المصروف بهويته هو)
        if (stamped.isEmpty || stamped == (e.localUuid ?? '').trim()) continue;
        if (stamped == wlu) return true;
      }
    }

    // ── المستوى 1: عمود expense_id → مصروف محلي مقروء ──
    if (expenseId != null && expenseId > 0) {
      for (final e in expenses) {
        if (e.id == expenseId) return true;
      }
    }

    // ── المستوى 2: reason=exp_N → معرف مصروف محلي مقروء ──
    final rawReason = (reason ?? '').trim();
    if (rawReason.isNotEmpty) {
      final match = RegExp(r'exp_(\d+)').firstMatch(rawReason);
      if (match != null) {
        final n = int.tryParse(match.group(1)!);
        if (n != null) {
          for (final e in expenses) {
            if (e.id == n) return true;
          }
          // 2-ب: معرف جهاز المصدر محفوظ في serverId للمصروف
          for (final e in expenses) {
            if (e.serverId != null && e.serverId == n) return true;
          }
        }
      }
    }

    // ── المستوى 3: مطابقة بيانات حتمية (نفس الموظف + نقدي + مبلغ + يوم) ──
    for (final e in expenses) {
      if (!SalaryExpenseClassifier.isSalaryCashOut(e.expenseType)) continue;
      if (e.relatedId != employeeId) continue;
      if (e.amount.abs() != amount.abs()) continue;
      if (!_sameDay(e, hotelDayKey, withdrawDate)) continue;
      return true;
    }

    // ✅ (وثيقة §6.3) المستوى 4 (تجاهل المبلغ) أُزيل من المطابقة التشغيلية.
    // المرآة ذات الرابط الأجنبي/المبلغ المعدّل التي لا تحسمها المستويات
    // 0-3 تُعَد غير محلولة هنا، وتظهر كـ«مرشّح مشتبه به» في تقرير
    // السلامة عبر SalaryLegacyMirrorAuditTool — دون نسب تشغيلي.
    return false;
  }

  static int? resolveLinkedExpenseId({
    required int? expenseId,
    required String? reason,
    required Iterable<MirrorExpenseCandidate> expenses,
    String? expenseUuid,
  }) {
    final rawReason = (reason ?? '').trim();
    if (rawReason.startsWith('direct_withdrawal_')) return null;

    // ── المستوى 0: هوية العملية (سحبة.expenseUuid == مصروف.localUuid) ──
    final eu = (expenseUuid ?? '').trim();
    if (eu.isNotEmpty) {
      for (final e in expenses) {
        final candUuid = (e.localUuid ?? '').trim();
        if (candUuid.isNotEmpty && candUuid == eu) return e.id;
      }
    }

    if (expenseId != null && expenseId > 0) {
      for (final e in expenses) {
        if (e.id == expenseId) return e.id;
      }
    }

    if (rawReason.isNotEmpty) {
      final match = RegExp(r'exp_(\d+)').firstMatch(rawReason);
      if (match != null) {
        final n = int.tryParse(match.group(1)!);
        if (n != null) {
          for (final e in expenses) {
            if (e.id == n) return e.id;
          }
          for (final e in expenses) {
            if (e.serverId != null && e.serverId == n) return e.id;
          }
        }
      }
    }
    return null;
  }

  static bool _sameDay(
    MirrorExpenseCandidate e,
    String? withdrawalHotelDayKey,
    String withdrawDate,
  ) {
    // اليوم الفندقي المحلول للطرفين: المخزّن يغلب، وبدونه الاشتقاق
    // من وقت التسجيل بحدّ 14:01.
    final eDay = HotelTimeEngine.resolveHotelDayKey(
      storedHotelDayKey: e.hotelDayKey,
      date: e.date ?? '',
    );
    final wDay = HotelTimeEngine.resolveHotelDayKey(
      storedHotelDayKey: withdrawalHotelDayKey,
      date: withdrawDate,
    );
    return eDay != null && eDay == wDay;
  }
}

/// ✅ (من فرع الأداء) أبسط تمثيل لمصروف لغرض المطابقة — يعزل المطابِق
/// عن أنواع Drift. يستخدمه مسار سحوبات الرواتب وأداة تدقيق المرايا
/// التاريخية (resolveLinkedExpenseId).
class MirrorExpenseCandidate {
  const MirrorExpenseCandidate({
    required this.id,
    required this.serverId,
    required this.expenseType,
    required this.amount,
    required this.date,
    required this.hotelDayKey,
    required this.relatedId,
    this.localUuid,
    this.withdrawalUuid,
  });
  final int id;
  final int? serverId;
  final String expenseType;
  final double amount;
  final String? date;
  final String? hotelDayKey;
  final int? relatedId;

  /// هوية المصروف الثابتة عبر الأجهزة — تُطابق ضد
  /// سحبة.expenseUuid في المستوى 0 (التمييز بهوية العملية نفسها).
  final String? localUuid;

  /// الختم العكسي: هوية المرآة المرتبطة بهذا المصروف
  /// (مصروف → سحبة). يُطابق ضد هوية السحبة في المستوى 0.
  final String? withdrawalUuid;

  /// مقارنة اليوم: hotelDayKey عند توفرهما، وإلا التاريخ التقويمي.
}
