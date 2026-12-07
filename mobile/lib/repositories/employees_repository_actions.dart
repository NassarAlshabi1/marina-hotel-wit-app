part of 'employees_repository.dart';

/// مسؤولية مستخرجة من EmployeesRepository (class-metrics).
/// بلا `on` لأن `on C` مع `class C with M` غير صالح في Dart؛
/// الأعضاء المطلوبة معلنة هنا كمجردة ويوفّرها الصنف.
mixin EmployeesRepositoryActions {
  String _normalizeStatus(String status);
  Future<void> _repairLinkedRecords(int employeeId);
  EmployeesDao get dao;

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
}
