import 'package:drift/drift.dart';

import '../../utils/id.dart';
import '../../utils/time.dart';
import '../adapters/adapter_registry.dart';
import '../adapters/source.dart';
import '../cloudflare_sync_manager.dart';
import '../local_db.dart';
import 'outbox_dao.dart';

part 'employees_dao.g.dart';

@DriftAccessor(tables: [Employees])
class EmployeesDao extends DatabaseAccessor<AppDatabase>
    with _$EmployeesDaoMixin {
  EmployeesDao(super.db, this.outboxDao, [AdapterRegistry? a])
    : adapters = a ?? AdapterRegistry.instance;
  final OutboxDao outboxDao;
  final AdapterRegistry adapters;

  Future<List<Employee>> list({
    String? search,
    bool includeDeleted = false,
    int? limit,
    int offset = 0,
  }) async {
    final q = select(employees);
    if (!includeDeleted) {
      q.where((t) => t.deletedAt.isNull());
    }
    if (search != null && search.trim().isNotEmpty) {
      final s = '%${search.trim()}%';
      q.where((t) => t.name.like(s) | t.status.like(s));
    }
    if (limit != null) {
      q.limit(limit, offset: offset);
    }
    return q.get();
  }

  Stream<List<Employee>> watchList({
    String? search,
    bool includeDeleted = false,
    int? limit,
    int offset = 0,
  }) {
    final q = select(employees);
    if (!includeDeleted) {
      q.where((t) => t.deletedAt.isNull());
    }
    if (search != null && search.trim().isNotEmpty) {
      final s = '%${search.trim()}%';
      q.where((t) => t.name.like(s) | t.status.like(s));
    }
    // ✅ إصلاح PR review: ترتيب deterministic قبل LIMIT
    q.orderBy([
      (t) => OrderingTerm(expression: t.name),
      (t) => OrderingTerm(expression: t.id),
    ]);
    if (limit != null) {
      q.limit(limit, offset: offset);
    }
    return q.watch();
  }

  Future<Employee?> getById(int id) =>
      (select(employees)..where((t) => t.id.equals(id))).getSingleOrNull();
  Stream<Employee?> watchById(int id) =>
      (select(employees)..where((t) => t.id.equals(id))).watchSingleOrNull();
  Future<Employee?> getByLocalUuid(String localUuid) => (select(
    employees,
  )..where((t) => t.localUuid.equals(localUuid))).getSingleOrNull();
  Stream<Employee?> watchByLocalUuid(String localUuid) => (select(
    employees,
  )..where((t) => t.localUuid.equals(localUuid))).watchSingleOrNull();

  Future<int> insertOne(
    EmployeesCompanion data, {
    bool originIsServer = false,
  }) async {
    return db.transaction(() async {
      final now = Time.nowEpoch();
      final uu = data.localUuid.present ? data.localUuid.value : IdGen.uuid();
      final comp = data.copyWith(
        localUuid: Value(uu),
        createdAt: Value(now),
        updatedAt: Value(now),
        lastModified: Value(now),
        origin: Value(originIsServer ? 'server' : 'local'),
        deviceId: originIsServer
            ? const Value.absent()
            : Value(AppwriteSyncManager.currentDeviceIdStatic ?? ''),
      );
      final id = await into(employees).insert(comp);
      if (!originIsServer) {
        await _mergeOutbox(
          op: 'create',
          localUuid: uu,
          serverId: comp.serverId.present ? comp.serverId.value : null,
          clientTs: now,
        );
      }
      return id;
    });
  }

  Future<int> updateById(
    int id,
    EmployeesCompanion data, {
    bool originIsServer = false,
  }) async {
    return db.transaction(() async {
      final now = Time.nowEpoch();
      final existing = await getById(id);
      if (existing == null) {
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
        employees,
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

  Future<int> updateByLocalUuid(
    String localUuid,
    EmployeesCompanion data, {
    bool originIsServer = false,
  }) async {
    return db.transaction(() async {
      final now = Time.nowEpoch();
      final existing = await getByLocalUuid(localUuid);
      if (existing == null) {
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
        employees,
      )..where((t) => t.localUuid.equals(localUuid))).write(comp);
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

  Future<int> softDeleteByLocalUuid(
    String localUuid, {
    bool originIsServer = false,
  }) async {
    return db.transaction(() async {
      final existing = await getByLocalUuid(localUuid);
      if (existing == null) return 0;
      return _softDeleteExisting(
        existing,
        originIsServer: originIsServer,
        now: Time.nowEpoch(),
      );
    });
  }

  Future<int> softDelete(int id, {bool originIsServer = false}) async {
    return db.transaction(() async {
      final existing = await getById(id);
      if (existing == null || existing.deletedAt != null) {
        return 0;
      }
      return _softDeleteExisting(
        existing,
        originIsServer: originIsServer,
        now: Time.nowEpoch(),
      );
    });
  }

  Future<int> _softDeleteExisting(
    Employee existing, {
    required bool originIsServer,
    required int now,
  }) async {
    final isoNow = DateTime.now().toUtc().toIso8601String();
    final rows =
        await (update(employees)..where((t) => t.id.equals(existing.id))).write(
          EmployeesCompanion(
            deletedAt: Value(now),
            deletedAtIso: Value(isoNow),
            updatedAt: Value(now),
            updatedAtIso: Value(isoNow),
            lastModified: Value(now),
            lastModifiedEpoch: Value(now),
            version: Value(existing.version + 1),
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
  }

  Future<int> updateByServerId(
    String? serverId,
    EmployeesCompanion data, {
    bool originIsServer = false,
  }) async {
    return db.transaction(() async {
      final parsedServerId = _parseServerId(serverId);
      if (parsedServerId == null) {
        return 0;
      }
      final now = Time.nowEpoch();
      final existing = await (select(
        employees,
      )..where((t) => t.serverId.equals(parsedServerId))).getSingleOrNull();
      if (existing == null) {
        return 0;
      }
      // ✅ إصلاح: عند originIsServer=true، نستخدم lastModified من البيانات الواردة
      final effectiveLastModified = originIsServer && data.lastModified.present
          ? data.lastModified
          : Value(now);
      final comp = data.copyWith(
        updatedAt: Value(now),
        lastModified: effectiveLastModified,
        version: Value(existing.version + 1),
      );
      final rows = await (update(
        employees,
      )..where((t) => t.serverId.equals(parsedServerId))).write(comp);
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

  Future<int> hardDelete(int id) async {
    return (delete(employees)..where((t) => t.id.equals(id))).go();
  }

  /// ✅ حارس حذف الموظفين: عدد السجلات المالية المرتبطة بالموظف.
  ///
  /// المنطق (منع العدّ المزدوج):
  /// - مصروفات الرواتب/السلف المرتبطة (relatedId أو employeeUuid) —
  ///   كل مصروف مرتبط يُعدّ مرة واحدة.
  /// - سحوبات الرواتب غير المرتبطة بمصروف (expenseId فارغ) — السحب
  ///   المرتبط بمصروف سبق عده في المجموعة الأولى (العلاقة 1:1 عبر
  ///   expense_id كما في saveFromExpense/createFromExpense).
  /// الربط بـ UUID إلى جانب id يضمن التقاط السجلات الواصلة من أجهزة
  /// أخرى حيث قد يختلف المعرف الرقمي (autoIncrement) — نفس نهج
  /// EmployeeLinkConsistencyService.
  Future<int> countFinancialRecords(int employeeId, String localUuid) async {
    final employeeUuid = localUuid.trim();
    final expensesCountExp = db.expenses.id.count();
    final expensesQuery = db.selectOnly(db.expenses)
      ..addColumns([expensesCountExp])
      ..where(
        db.expenses.deletedAt.isNull() &
            (employeeUuid.isEmpty
                ? db.expenses.relatedId.equals(employeeId)
                : db.expenses.employeeUuid.equals(employeeUuid) |
                      ((db.expenses.employeeUuid.isNull() |
                              db.expenses.employeeUuid.equals('')) &
                          db.expenses.relatedId.equals(employeeId))),
      );
    final expensesCount =
        (await expensesQuery.getSingle()).read(expensesCountExp) ?? 0;

    final withdrawalsCountExp = db.salaryWithdrawals.id.count();
    final withdrawalsQuery = db.selectOnly(db.salaryWithdrawals)
      ..addColumns([withdrawalsCountExp])
      ..where(
        db.salaryWithdrawals.deletedAt.isNull() &
            (employeeUuid.isEmpty
                ? db.salaryWithdrawals.employeeId.equals(employeeId)
                : db.salaryWithdrawals.employeeUuid.equals(employeeUuid) |
                      ((db.salaryWithdrawals.employeeUuid.isNull() |
                              db.salaryWithdrawals.employeeUuid.equals('')) &
                          db.salaryWithdrawals.employeeId.equals(employeeId))) &
            (db.salaryWithdrawals.expenseId.isNull() |
                db.salaryWithdrawals.expenseId.equals(0)),
      );
    final unlinkedWithdrawalsCount =
        (await withdrawalsQuery.getSingle()).read(withdrawalsCountExp) ?? 0;

    return expensesCount + unlinkedWithdrawalsCount;
  }

  Future<Employee?> getByServerId(String serverId) {
    final parsedServerId = _parseServerId(serverId);
    if (parsedServerId == null) {
      return Future.value();
    }
    return (select(
      employees,
    )..where((t) => t.serverId.equals(parsedServerId))).getSingleOrNull();
  }

  int? _parseServerId(String? value) {
    if (value == null) {
      return null;
    }
    final trimmed = value.trim();
    if (trimmed.isEmpty) {
      return null;
    }
    return int.tryParse(trimmed);
  }

  Future<Map<String, dynamic>?> _payloadForLocalUuid(String localUuid) async {
    final row =
        await (select(employees)
              ..where((t) => t.localUuid.equals(localUuid))
              ..limit(1))
            .getSingleOrNull();
    if (row == null) {
      return null;
    }
    return adapters.employees.toJsonForSource(row, src: Source.appwrite);
  }

  Future<void> _mergeOutbox({
    required String op,
    required String localUuid,
    required int clientTs,
    int? serverId,
  }) async {
    final payload = await _payloadForLocalUuid(localUuid);
    if (payload == null) {
      return;
    }
    await outboxDao.merge(
      entity: 'employees',
      op: op,
      localUuid: localUuid,
      serverId: serverId,
      payload: payload,
      clientTs: clientTs,
    );
  }

  // دوال النسخ الاحتياطي

  /// تصدير جميع الموظفين، بما فيهم المحذوفون ناعماً، للحفاظ على هويات
  /// الربط والتاريخ المالي عند الاستعادة.
  Future<List<Map<String, dynamic>>> exportToJson() async {
    final employeesList = await list(includeDeleted: true);
    return employeesList.map((employee) => employee.toJson()).toList();
  }

  /// استيراد الموظفين من JSON
  Future<void> importFromJson(
    List<Map<String, dynamic>> data, {
    bool clearExisting = false,
  }) async {
    await transaction(() async {
      if (clearExisting) {
        await delete(employees).go();
      }

      for (final employeeJson in data) {
        final employee = Employee.fromJson(employeeJson);
        await into(employees).insertOnConflictUpdate(
          EmployeesCompanion(
            name: Value(employee.name),
            basicSalary: Value(employee.basicSalary),
            position: Value(employee.position),
            phone: Value(employee.phone),
            hireDate: Value(employee.hireDate),
            status: Value(employee.status),
            terminationDate: Value(employee.terminationDate),
            terminationReason: Value(employee.terminationReason),
            localUuid: Value(employee.localUuid),
            serverId: Value(employee.serverId),
            createdAt: Value(employee.createdAt),
            createdAtIso: Value(employee.createdAtIso),
            createdAtEpoch: Value(employee.createdAtEpoch),
            updatedAt: Value(employee.updatedAt),
            updatedAtIso: Value(employee.updatedAtIso),
            deletedAt: Value(employee.deletedAt),
            deletedAtIso: Value(employee.deletedAtIso),
            lastModified: Value(employee.lastModified),
            lastModifiedEpoch: Value(employee.lastModifiedEpoch),
            version: Value(employee.version),
            origin: Value(employee.origin),
            vectorClock: Value(employee.vectorClock),
            deviceId: Value(employee.deviceId),
            syncTimestamp: Value(employee.syncTimestamp),
            idempotencyKey: Value(employee.idempotencyKey),
            employeeID: Value(employee.employeeID),
          ),
        );
      }
    });
  }

  /// الحصول على عدد السجلات
  Future<int> getRecordCount() async {
    final query = selectOnly(employees)..addColumns([employees.id.count()]);
    final result = await query.getSingle();
    return result.read(employees.id.count()) ?? 0;
  }

  /// مسح جميع البيانات
  Future<void> clearAllData() async {
    await delete(employees).go();
  }
}
