import 'dart:async';

import 'package:drift/drift.dart' as d;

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
          bookingLocalId: bookingLocalId == null
              ? const d.Value.absent()
              : d.Value(bookingLocalId),
          guestName: guestName == null
              ? const d.Value.absent()
              : d.Value(guestName),
          checkinDate: checkinDate == null
              ? const d.Value.absent()
              : d.Value(checkinDate),
          checkoutDate: checkoutDate == null
              ? const d.Value.absent()
              : d.Value(checkoutDate),
          dateRecorded: dateRecorded == null
              ? const d.Value.absent()
              : d.Value(dateRecorded),
          debtReason: debtReason == null
              ? const d.Value.absent()
              : d.Value(debtReason),
          totalAmount: totalAmount == null
              ? const d.Value.absent()
              : d.Value(totalAmount),
          paidAmount: paidAmount == null
              ? const d.Value.absent()
              : d.Value(paidAmount),
          remainingAmount: d.Value(remaining),
          paymentDate: paymentDate == null
              ? const d.Value.absent()
              : d.Value(paymentDate),
          isSettled: isSettled == null
              ? d.Value(shouldSettle ? 1 : 0)
              : d.Value(isSettled),
          pledge: pledge == null ? const d.Value.absent() : d.Value(pledge),
          pledgeType: pledgeType == null
              ? const d.Value.absent()
              : d.Value(pledgeType),
          note: note == null ? const d.Value.absent() : d.Value(note),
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
