import 'dart:async';

import 'package:drift/drift.dart' as d;

import '../utils/status_utils.dart';
import '../services/auto_backup_manager.dart';
import '../services/crashlytics_service.dart';
import '../services/daos/employees_dao.dart';
import '../services/daos/outbox_dao.dart';
import '../services/employee_link_consistency_service.dart';
import '../services/local_db.dart';
import '../utils/debug_log.dart';

class EmployeesRepository {
  EmployeesRepository(this.db)
    : outbox = OutboxDao(db),
      dao = EmployeesDao(db, OutboxDao(db)),
      linkConsistency = EmployeeLinkConsistencyService(db);
  final AppDatabase db;
  final OutboxDao outbox;
  final EmployeesDao dao;
  final EmployeeLinkConsistencyService linkConsistency;

  /// ✅ قاعدة صاحب الفندق (2026-09-14): عند تعديل بيانات الموظف يجب
  /// تحديث الجداول المرتبطة به بحيث لا تتكوّن سجلات يتيمة — يُنفَّذ
  /// بعد نجاح أي تعديل (update/terminate/reactivate) ولا يُفشل التعديل
  /// إن فشل الإصلاح (يُسجَّل فقط).
  Future<void> _repairLinkedRecords(int employeeId) async {
    try {
      final report = await linkConsistency.repairLinksForEmployee(employeeId);
      if (report.hasRepairs || report.orphanWithdrawalsUnrescuable > 0) {
        dlog(
          () =>
              '🔗 EmployeeLinks #$employeeId → ${report.notes.take(5).join(' | ')}',
        );
      }
    } catch (_) {
      // الإصلاح لا يعترض مسار التعديل أبداً
    }
  }

  Stream<List<Employee>> watchAll({
    String? search,
    int? limit,
    int offset = 0,
  }) => dao.watchList(search: search, limit: limit, offset: offset);
  Stream<Employee?> watchOne(int id) => dao.watchById(id);

  String _normalizeStatus(String status) =>
      StatusUtils.canonicalEmployeeStatus(status);

  Future<int> create({
    required String name,
    required String status,
    double? basicSalary,
    double? salary,
    String? position,
    String? phone,
    String? hireDate,
  }) async {
    try {
      final s = salary ?? basicSalary ?? 0.0;
      final normalizedStatus = _normalizeStatus(status);
      final result = await dao.insertOne(
        EmployeesCompanion(
          name: d.Value(name),
          basicSalary: d.Value(s),
          position: d.Value(position ?? 'موظف'),
          phone: d.Value(phone ?? ''),
          hireDate: d.Value(hireDate ?? ''),
          status: d.Value(normalizedStatus),
        ),
      );
      unawaited(
        AutoBackupManager.instance.onDataChange(
          'employees',
          'INSERT',
          recordData: {'name': name},
        ),
      );
      return result;
    } catch (e, stack) {
      await CrashlyticsService.instance.recordScreenError(
        screen: 'EmployeesRepository',
        action: 'create',
        error: e,
        stackTrace: stack,
        severity: CrashlyticsSeverity.fatal,
        extra: {'name': name, 'status': status},
      );
      rethrow;
    }
  }

  Future<int> update(
    int id, {
    String? name,
    double? basicSalary,
    double? salary,
    String? position,
    String? phone,
    String? hireDate,
    String? status,
    String? terminationDate,
    String? terminationReason,
  }) async {
    try {
      final result = await dao.updateById(
        id,
        EmployeesCompanion(
          name: name != null ? d.Value(name) : const d.Value.absent(),
          basicSalary: (salary ?? basicSalary) != null
              ? d.Value((salary ?? basicSalary)!)
              : const d.Value.absent(),
          position: position != null
              ? d.Value(position)
              : const d.Value.absent(),
          phone: phone != null ? d.Value(phone) : const d.Value.absent(),
          hireDate: hireDate != null
              ? d.Value(hireDate)
              : const d.Value.absent(),
          status: status != null
              ? d.Value(_normalizeStatus(status))
              : const d.Value.absent(),
          terminationDate: terminationDate != null
              ? d.Value(terminationDate)
              : const d.Value.absent(),
          terminationReason: terminationReason != null
              ? d.Value(terminationReason)
              : const d.Value.absent(),
        ),
      );
      if (result > 0) {
        unawaited(
          AutoBackupManager.instance.onDataChange(
            'employees',
            'UPDATE',
            recordData: {'id': id},
          ),
        );
        await _repairLinkedRecords(id);
      }
      return result;
    } catch (e, stack) {
      await CrashlyticsService.instance.recordScreenError(
        screen: 'EmployeesRepository',
        action: 'update',
        error: e,
        stackTrace: stack,
        extra: {'id': '$id'},
      );
      rethrow;
    }
  }

  Future<int> updateByLocalUuid(
    String localUuid, {
    String? name,
    double? basicSalary,
    double? salary,
    String? position,
    String? phone,
    String? hireDate,
    String? status,
    String? terminationDate,
    String? terminationReason,
  }) async {
    final existing = await dao.getByLocalUuid(localUuid);
    final result = await dao.updateByLocalUuid(
      localUuid,
      EmployeesCompanion(
        name: name != null ? d.Value(name) : const d.Value.absent(),
        basicSalary: (salary ?? basicSalary) != null
            ? d.Value((salary ?? basicSalary)!)
            : const d.Value.absent(),
        position: position != null ? d.Value(position) : const d.Value.absent(),
        phone: phone != null ? d.Value(phone) : const d.Value.absent(),
        hireDate: hireDate != null ? d.Value(hireDate) : const d.Value.absent(),
        status: status != null
            ? d.Value(_normalizeStatus(status))
            : const d.Value.absent(),
        terminationDate: terminationDate != null
            ? d.Value(terminationDate)
            : const d.Value.absent(),
        terminationReason: terminationReason != null
            ? d.Value(terminationReason)
            : const d.Value.absent(),
      ),
    );
    if (result > 0 && existing != null) {
      await _repairLinkedRecords(existing.id);
    }
    return result;
  }

  /// إنهاء خدمة موظف - يغير الحالة ويسجل تاريخ وسبب الإنهاء
  Future<int> terminate({
    required int id,
    required String terminationType,
    required String terminationDate,
    String? terminationReason,
  }) async {
    try {
      final result = await dao.updateById(
        id,
        EmployeesCompanion(
          status: d.Value(_normalizeStatus(terminationType)),
          terminationDate: d.Value(terminationDate),
          terminationReason: d.Value(terminationReason ?? ''),
        ),
      );
      if (result > 0) {
        unawaited(
          AutoBackupManager.instance.onDataChange(
            'employees',
            'TERMINATE',
            recordData: {'id': id, 'type': terminationType},
          ),
        );
        await _repairLinkedRecords(id);
      }
      return result;
    } catch (e, stack) {
      await CrashlyticsService.instance.recordScreenError(
        screen: 'EmployeesRepository',
        action: 'terminate',
        error: e,
        stackTrace: stack,
        severity: CrashlyticsSeverity.fatal,
        extra: {'id': '$id', 'type': terminationType},
      );
      rethrow;
    }
  }

  /// إعادة تفعيل موظف مفصول / مستغنى عنه
  Future<int> reactivate({required int id}) async {
    try {
      final result = await dao.updateById(
        id,
        const EmployeesCompanion(
          status: d.Value('active'),
          terminationDate: d.Value<String?>(null),
          terminationReason: d.Value<String?>(null),
        ),
      );
      if (result > 0) {
        unawaited(
          AutoBackupManager.instance.onDataChange(
            'employees',
            'REACTIVATE',
            recordData: {'id': id},
          ),
        );
        await _repairLinkedRecords(id);
      }
      return result;
    } catch (e, stack) {
      await CrashlyticsService.instance.recordScreenError(
        screen: 'EmployeesRepository',
        action: 'reactivate',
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
            'employees',
            'DELETE',
            recordData: {'id': id},
          ),
        );
      }
      return result;
    } catch (e, stack) {
      await CrashlyticsService.instance.recordScreenError(
        screen: 'EmployeesRepository',
        action: 'delete',
        error: e,
        stackTrace: stack,
        extra: {'id': '$id'},
      );
      rethrow;
    }
  }

  Future<int> terminateByLocalUuid({
    required String localUuid,
    required String terminationType,
    required String terminationDate,
    String? terminationReason,
  }) async {
    final employee = await dao.getByLocalUuid(localUuid);
    if (employee == null) return 0;
    return terminate(
      id: employee.id,
      terminationType: terminationType,
      terminationDate: terminationDate,
      terminationReason: terminationReason,
    );
  }

  Future<int> reactivateByLocalUuid({required String localUuid}) async {
    final employee = await dao.getByLocalUuid(localUuid);
    if (employee == null) return 0;
    return reactivate(id: employee.id);
  }

  Future<int> deleteByLocalUuid(String localUuid) async {
    final employee = await dao.getByLocalUuid(localUuid);
    if (employee == null) return 0;
    return delete(employee.id);
  }

  Future<int> financialRecordsCountByLocalUuid(String localUuid) async {
    final employee = await dao.getByLocalUuid(localUuid);
    if (employee == null) return 0;
    return dao.countFinancialRecords(employee.id, employee.localUuid);
  }

  /// ✅ حارس حذف الموظفين: عدد السجلات المالية المرتبطة بالموظف
  /// (مصروفات رواتب/سلف + سحوبات غير مكررة). يُستخدم في حوار الحذف
  /// لتحذير صاحب الفندق قبل يتم التاريخ المالي لموظف على بقية الأجهزة.
  /// تُعدّ السجلات حتى لو كان الموظف محذوفاً منطقياً (يتيم أصلاً).
  Future<int> financialRecordsCount(int id) async {
    final employee = await dao.getById(id);
    if (employee == null) {
      return 0;
    }
    return dao.countFinancialRecords(id, employee.localUuid);
  }

  // دوال النسخ الاحتياطي

  /// تصدير بيانات الموظفين
  Future<Map<String, dynamic>> exportData() async {
    final employeesData = await dao.exportToJson();
    final recordCount = await dao.getRecordCount();

    return {'data': employeesData, 'count': recordCount, 'entity': 'employees'};
  }

  /// استيراد بيانات الموظفين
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
  Future<int> getRecordCount() async {
    return dao.getRecordCount();
  }
}
