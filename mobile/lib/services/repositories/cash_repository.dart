import 'package:drift/drift.dart' as d;

import '../crashlytics_service.dart';
import '../daos/cash_transactions_dao.dart';
import '../daos/outbox_dao.dart';
import '../local_db.dart';

class CashRepository {
  CashRepository(this.db)
    : outbox = OutboxDao(db),
      dao = CashTransactionsDao(db, OutboxDao(db));
  final AppDatabase db;
  final OutboxDao outbox;
  final CashTransactionsDao dao;

  Stream<List<CashTransaction>> watchAll({int? limit, int offset = 0}) =>
      dao.watchList(limit: limit, offset: offset);
  Stream<CashTransaction?> watchOne(int id) => dao.watchById(id);

  Future<List<CashTransaction>> listByReference({
    required String referenceType,
    required int referenceId,
    bool includeDeleted = false,
  }) => dao.listByReference(
    referenceType: referenceType,
    referenceId: referenceId,
    includeDeleted: includeDeleted,
  );

  Future<int> create({
    required String type,
    required double amount,
    required String transactionTime,
    int? registerId,
    String? referenceType,
    int? referenceId,
    String? description,
    int? createdBy,
  }) async {
    try {
      return await dao.insertOne(
        CashTransactionsCompanion(
          registerId: d.Value(registerId),
          transactionType: d.Value(type),
          amount: d.Value(amount),
          referenceType: d.Value(referenceType),
          referenceId: d.Value(referenceId),
          description: d.Value(description),
          transactionTime: d.Value(transactionTime),
          createdBy: d.Value(createdBy),
        ),
      );
    } catch (e, stack) {
      await CrashlyticsService.instance.recordScreenError(
        screen: 'CashRepository',
        action: 'create',
        error: e,
        stackTrace: stack,
        severity: CrashlyticsSeverity.fatal,
        extra: {'type': type, 'amount': '$amount'},
      );
      rethrow;
    }
  }

  Future<int> update(
    int id, {
    int? registerId,
    String? type,
    double? amount,
    String? referenceType,
    int? referenceId,
    String? description,
    String? transactionTime,
    int? createdBy,
  }) async {
    try {
      return await dao.updateById(
        id,
        CashTransactionsCompanion(
          // ✅ استخدام Value.absent() بدلاً من Value(null) لمنع مسح الحقول
          registerId: registerId == null
              ? const d.Value.absent()
              : d.Value(registerId),
          transactionType: type == null
              ? const d.Value.absent()
              : d.Value(type),
          amount: amount == null ? const d.Value.absent() : d.Value(amount),
          referenceType: referenceType == null
              ? const d.Value.absent()
              : d.Value(referenceType),
          referenceId: referenceId == null
              ? const d.Value.absent()
              : d.Value(referenceId),
          description: description == null
              ? const d.Value.absent()
              : d.Value(description),
          transactionTime: transactionTime == null
              ? const d.Value.absent()
              : d.Value(transactionTime),
          createdBy: createdBy == null
              ? const d.Value.absent()
              : d.Value(createdBy),
        ),
      );
    } catch (e, stack) {
      await CrashlyticsService.instance.recordScreenError(
        screen: 'CashRepository',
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
      return await dao.softDelete(id);
    } catch (e, stack) {
      await CrashlyticsService.instance.recordScreenError(
        screen: 'CashRepository',
        action: 'delete',
        error: e,
        stackTrace: stack,
        extra: {'id': '$id'},
      );
      rethrow;
    }
  }

  // دوال النسخ الاحتياطي

  /// تصدير بيانات المعاملات النقدية
  Future<Map<String, dynamic>> exportData() async {
    final transactionsData = await dao.exportToJson();
    final recordCount = await dao.getRecordCount();

    return {
      'data': transactionsData,
      'count': recordCount,
      'entity': 'cash_transactions',
    };
  }

  /// استيراد بيانات المعاملات النقدية
  Future<void> importData(Map<String, dynamic> data) async {
    if (data.containsKey('data') && data['data'] is List) {
      await dao.importFromJson(
        List<Map<String, dynamic>>.from(data['data'] as List),
      );
    }
  }

  /// مسح جميع البيانات
  Future<void> clearAllData() async {
    await dao.clearAllData();
  }

  /// الحصول على إجمالي عدد السجلات
  Future<int> getRecordCount() {
    return dao.getRecordCount();
  }
}
