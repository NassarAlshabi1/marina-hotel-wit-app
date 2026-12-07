/// خطافات جدولة النسخ التلقائي.
///
/// تُسجَّل من main عند بدء التطبيق، حتى لا تستورد خدمة النسخ الاحتياطي
/// مهام الخلفية (AlarmBackup / AutoBackupTask) ولا العكس، وهو ما كان
/// ينشئ دورة استيراد بين خدمات النسخ.
class BackupSchedulerHooks {
  BackupSchedulerHooks._();

  /// النسخة الوحيدة التي تُسجَّل خطافاتها at startup.
  static final BackupSchedulerHooks instance = BackupSchedulerHooks._();

  /// إعادة جدولة النسخ اليومي على الساعة والدقيقة المحددتين.
  Future<void> Function(int hour, int minute)? rescheduleDaily;

  /// جدولة المهمة الدورية (workmanager).
  Future<void> Function({required String time})? scheduleDailyTask;

  /// إلغاء منبّه النسخ.
  Future<void> Function()? cancelAlarm;

  /// إلغاء المهمة الدورية.
  Future<void> Function()? cancelScheduledTask;

  /// تهيئة معالج مهام الخلفية.
  Future<void> Function()? initializeTasks;

  /// معرّفات مهمة النسخ التلقائي (تُسجَّل من AutoBackupTask).
  String taskId = 'autoBackup';
  String taskName = 'autoBackupTask';
}
