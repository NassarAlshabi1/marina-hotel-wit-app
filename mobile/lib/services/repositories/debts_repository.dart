import 'dart:async';

import 'package:drift/drift.dart' as d;

import '../auth_local_store.dart';
import '../auto_backup_manager.dart';
import '../crashlytics_service.dart';
import '../daos/debts_dao.dart';
import '../daos/outbox_dao.dart';
import '../local_db.dart';

class DebtsRepository {
  DebtsRepository(this.db) : dao = DebtsDao(db, OutboxDao(db));

  final AppDatabase db;
  final DebtsDao dao;

  Stream<List<Debt>> watchAll({bool includeDeleted = false}) =>
      dao.watchList(includeDeleted: includeDeleted);

  Stream<Debt?> watchOne(int id) => dao.watchById(id);

  Future<Debt?> getOne(int id) => dao.getById(id);

  Future<List<Debt>> listByBookingLocalId(
    int bookingLocalId, {
    bool includeDeleted = false,
  }) =>
      dao.listByBookingLocalId(bookingLocalId, includeDeleted: includeDeleted);

  Future<int> create({
    required String guestName,
    required String checkinDate,
    required String checkoutDate,
    required double totalAmount,
    required double paidAmount,
    required String paymentDate,
    int? bookingLocalId,
    String? dateRecorded,
    String? debtReason,
    bool? isSettled,
    String? pledge,
    String? pledgeType,
    String? note,
  }) async {
    try {
      final remaining = (totalAmount - paidAmount)
          .clamp(0, double.infinity)
          .toDouble();
      final settled = isSettled ?? (remaining <= 0 ? true : false);
      final result = await dao.insertOne(
        DebtsCompanion(
          bookingLocalId: d.Value(bookingLocalId),
          guestName: d.Value(guestName),
          checkinDate: d.Value(checkinDate),
          checkoutDate: d.Value(checkoutDate),
          dateRecorded: d.Value(dateRecorded ?? checkinDate),
          debtReason: d.Value(debtReason ?? ''),
          totalAmount: d.Value(totalAmount),
          paidAmount: d.Value(paidAmount),
          remainingAmount: d.Value(remaining),
          paymentDate: d.Value(paymentDate),
          isSettled: d.Value(settled ? 1 : 0),
          pledge: d.Value(pledge),
          pledgeType: d.Value(pledgeType),
          note: d.Value(note),
        ),
      );
      unawaited(
        AutoBackupManager.instance.onDataChange(
          'debts',
          'INSERT',
          recordData: {'guest_name': guestName},
        ),
      );
      return result;
    } catch (e, stack) {
      await CrashlyticsService.instance.recordScreenError(
        screen: 'DebtsRepository',
        action: 'create',
        error: e,
        stackTrace: stack,
        severity: CrashlyticsSeverity.fatal,
        extra: {'guestName': guestName, 'totalAmount': '$totalAmount'},
      );
      rethrow;
    }
  }

  /// تحويل متبقٍ موجب إلى دين بقرار صريح (حوار التأكيد في
  /// الشاشة) وبوابة `debts.create` نفسها التي تحكم إضافة دين
  /// من شاشة الديون، ومنع تكرار داخل معاملة: دين تلقائي غير
  /// مسدد قائم يغطي المتبقي فلا دين ثانٍ (تحصيل مزدوج)، ونمو
  /// المتبقي لاحقاً يُنشأ بالفرق فقط. يعيد (المنشأ، المغطى).
  Future<({int createdAmount, int alreadyCoveredAmount})> insertFromRemaining({
    required int bookingLocalId,
    required String bookingUuid,
    required String guestName,
    required String checkinDate,
    required String checkoutDate,
    required String dateRecorded,
    required String debtReason,
    required int bookingRemaining,
    required String paymentDate,
    String? note,
  }) async {
    await AuthLocalStore().requireSessionPermission(
      'debts',
      'create',
      'ليست لديك صلاحية إنشاء دين — راجع مدير النظام',
    );
    if (bookingRemaining <= 0) {
      return (createdAmount: 0, alreadyCoveredAmount: 0);
    }
    return db.transaction(() async {
      final rows =
          await (db.select(db.debts)..where(
                (t) =>
                    t.deletedAt.isNull() &
                    (t.bookingLocalId.equals(bookingLocalId) |
                        t.bookingUuidCache.equals(bookingUuid)),
              ))
              .get();
      final covered = rows
          .where(
            (debt) =>
                debt.debtReason.startsWith('مبلغ متبقي من إقامة') &&
                debt.isSettled != 1 &&
                debt.remainingAmount > 0,
          )
          .fold<int>(0, (sum, debt) => sum + debt.remainingAmount.truncate());
      final delta = bookingRemaining - covered;
      if (delta <= 0) {
        return (createdAmount: 0, alreadyCoveredAmount: covered);
      }
      await dao.insertOne(
        DebtsCompanion(
          bookingLocalId: d.Value(bookingLocalId),
          bookingUuidCache: d.Value(bookingUuid),
          guestName: d.Value(guestName),
          checkinDate: d.Value(checkinDate),
          checkoutDate: d.Value(checkoutDate),
          dateRecorded: d.Value(dateRecorded),
          debtReason: d.Value(debtReason),
          totalAmount: d.Value(delta.toDouble()),
          paidAmount: const d.Value(0),
          remainingAmount: d.Value(delta.toDouble()),
          paymentDate: d.Value(paymentDate),
          isSettled: const d.Value(0),
          note: d.Value(note),
        ),
      );
      return (createdAmount: delta, alreadyCoveredAmount: covered);
    });
  }

  Future<int> update({
    required int id,
    int? bookingLocalId,
    String? guestName,
    String? checkinDate,
    String? checkoutDate,
    String? dateRecorded,
    String? debtReason,
    double? totalAmount,
    double? paidAmount,
    double? remainingAmount,
    String? paymentDate,
    int? isSettled,
    String? pledge,
    String? pledgeType,
    String? note,
  }) async {
    try {
      final existing = await dao.getById(id);
      if (existing == null) {
        return 0;
      }
      // زيادة المدفوع أو قلب الحالة لمسدد = سداد ببوابة
      // debts.settle الصريح أو debts.update الفعلي أو المدير —
      // حارس مستودع. تعديل بقية الحقول لا يُحجب.
      final settlesNow =
          (paidAmount != null && paidAmount > existing.paidAmount) ||
          (isSettled != null && isSettled != 0 && existing.isSettled == 0);
      if (settlesNow) {
        await AuthLocalStore().requireSessionPermission(
          'debts',
          'settle',
          'ليست لديك صلاحية سداد الدين — راجع مدير النظام',
        );
      }
      final newTotal = totalAmount ?? existing.totalAmount;
      final newPaid = paidAmount ?? existing.paidAmount;
      final remaining =
          remainingAmount ??
          (newTotal - newPaid).clamp(0, double.infinity).toDouble();
      // ✅ حساب تلقائي لـ isSettled بناءً على المبلغ المتبقي
      final shouldSettle = remaining <= 0;
      final result = await dao.updateById(
        id,
        DebtsCompanion(
          bookingLocalId: bookingLocalId != null
              ? d.Value(bookingLocalId)
              : const d.Value.absent(),
          guestName: guestName != null
              ? d.Value(guestName)
              : const d.Value.absent(),
          checkinDate: checkinDate != null
              ? d.Value(checkinDate)
              : const d.Value.absent(),
          checkoutDate: checkoutDate != null
              ? d.Value(checkoutDate)
              : const d.Value.absent(),
          dateRecorded: dateRecorded != null
              ? d.Value(dateRecorded)
              : const d.Value.absent(),
          debtReason: debtReason != null
              ? d.Value(debtReason)
              : const d.Value.absent(),
          totalAmount: totalAmount != null
              ? d.Value(totalAmount)
              : const d.Value.absent(),
          paidAmount: paidAmount != null
              ? d.Value(paidAmount)
              : const d.Value.absent(),
          remainingAmount: d.Value(remaining),
          paymentDate: paymentDate != null
              ? d.Value(paymentDate)
              : const d.Value.absent(),
          isSettled: isSettled != null
              ? d.Value(isSettled)
              : d.Value(shouldSettle ? 1 : 0),
          pledge: pledge != null ? d.Value(pledge) : const d.Value.absent(),
          pledgeType: pledgeType != null
              ? d.Value(pledgeType)
              : const d.Value.absent(),
          note: note != null ? d.Value(note) : const d.Value.absent(),
        ),
      );
      if (result > 0) {
        unawaited(
          AutoBackupManager.instance.onDataChange(
            'debts',
            'UPDATE',
            recordData: {'id': id},
          ),
        );
      }
      return result;
    } catch (e, stack) {
      await CrashlyticsService.instance.recordScreenError(
        screen: 'DebtsRepository',
        action: 'update',
        error: e,
        stackTrace: stack,
        extra: {'id': '$id'},
      );
      rethrow;
    }
  }

  Future<int> delete(int id) async {
    try {
      final result = await dao.softDelete(id);
      if (result > 0) {
        unawaited(
          AutoBackupManager.instance.onDataChange(
            'debts',
            'DELETE',
            recordData: {'id': id},
          ),
        );
      }
      return result;
    } catch (e, stack) {
      await CrashlyticsService.instance.recordScreenError(
        screen: 'DebtsRepository',
        action: 'delete',
        error: e,
        stackTrace: stack,
        extra: {'id': '$id'},
      );
      rethrow;
    }
  }

  Future<void> clearAll() => dao.clearAllData();

  Future<Map<String, dynamic>> exportData({bool includeDeleted = false}) async {
    final data = await dao.exportToJson(includeDeleted: includeDeleted);
    final count = await dao.getRecordCount();
    return {'entity': 'debts', 'count': count, 'data': data};
  }

  Future<void> importData(Map<String, dynamic> payload) async {
    if (!payload.containsKey('data')) {
      return;
    }
    final list = List<Map<String, dynamic>>.from(payload['data'] as List);
    await dao.importFromJson(list);
  }
}
