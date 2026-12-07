/// توقيع معالج تغيّر البيانات.
typedef BackupChangeHandler =
    Future<void> Function(
      String tableName,
      String operation, {
      Map<String, dynamic>? recordData,
      int? batchCount,
    });

/// نقطة اتصال محايدة بين طبقة المستودعات ومدير النسخ التلقائي.
///
/// المستودعات تُبلّغ عن تغيّر البيانات هنا، ويُسجَّل المعالج الحقيقي
/// (AutoBackupManager.onDataChange) عند بدء التطبيق، حتى لا تستورد
/// المستودعات مدير النسخ (دورة استيراد).
class BackupChangeNotifier {
  BackupChangeNotifier._();

  /// النسخة الوحيدة المستخدمة في التطبيق.
  static final BackupChangeNotifier instance = BackupChangeNotifier._();

  /// المعالج المسجَّل من طبقة الخدمات.
  BackupChangeHandler? handler;

  /// إبلاغ مدير النسخ بتغيّر بيانات (fire-and-forget من المستودعات).
  Future<void> notify(
    String tableName,
    String operation, {
    Map<String, dynamic>? recordData,
    int batchCount = 1,
  }) async {
    final current = handler;
    if (current == null) return;
    await current(
      tableName,
      operation,
      recordData: recordData,
      batchCount: batchCount,
    );
  }
}
