import 'dart:io';

export '../services/google_drive_backup_service.dart'
    show BackupFormat, DriveBackupFile;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:google_sign_in/google_sign_in.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../services/appwrite_sync_manager.dart';
import '../services/auto_backup_task.dart';
import '../services/file_management_service.dart';
import '../services/google_drive_auto_sync_engine.dart';
import '../services/google_drive_backup_service.dart'
    show GoogleDriveBackupService, BackupFormat, DriveBackupFile;
import '../services/google_drive_logger.dart';
import '../services/google_drive_unified_sync_coordinator.dart';
import '../services/local_backup_service.dart'
    show LocalBackupService, LocalBackupFile;
import '../services/local_db.dart';
import '../services/logging/log_models.dart';
import '../services/restore_fix_service.dart';
import '../services/smart_sync_manager.dart';
import '../services/sqlite_backup_restore.dart';
import 'appwrite_providers.dart';
import 'package:marina_hotel_mobile/utils/debug_log.dart';

const _driveLoginSkippedKey = 'drive_login_skipped';

// حالة النسخ الاحتياطي
enum BackupStatus {
  idle,
  signIn,
  uploading,
  downloading,
  restoring,
  success,
  error,
  checkingPermissions,
  importingFile,
}

// نوع النسخ الاحتياطي
enum BackupType { googleDrive, local, both }

// حالة النسخ التلقائي
class AutoBackupSettings {
  // تنسيق النسخ الاحتياطي المستخدم

  const AutoBackupSettings({
    this.isEnabled = true,
    this.frequency = 'daily',
    this.time = '02:00',
    this.weekday,
    this.day,
    this.backupType = BackupType.both,
    this.enableLocalBackup = true,
    this.enableGoogleDriveBackup = true,
    // ✅ إصلاح (2026-06-28): افتراضي SQLite .db بدلاً من JSON
    // المستخدم يفضّل النسخة السريعة الخام (.db) على JSON.
    // .db أسرع في الإنشاء والاستعادة (نسخ ملف بدلاً من serialize/deserialize).
    this.backupFormat = BackupFormat.sqlite,
  });
  final bool isEnabled;
  final String frequency; // daily, weekly, monthly
  final String time; // HH:mm format
  final int? weekday; // 1-7 للنسخ الأسبوعي
  final int? day; // 1-31 للنسخ الشهري
  final BackupType backupType; // نوع النسخ (Google Drive، محلي، أو كليهما)
  final bool enableLocalBackup; // تفعيل النسخ المحلي
  final bool enableGoogleDriveBackup; // تفعيل النسخ السحابي
  final BackupFormat backupFormat;

  AutoBackupSettings copyWith({
    bool? isEnabled,
    String? frequency,
    String? time,
    int? weekday,
    int? day,
    BackupType? backupType,
    bool? enableLocalBackup,
    bool? enableGoogleDriveBackup,
    BackupFormat? backupFormat,
  }) {
    return AutoBackupSettings(
      isEnabled: isEnabled ?? this.isEnabled,
      frequency: frequency ?? this.frequency,
      time: time ?? this.time,
      weekday: weekday ?? this.weekday,
      day: day ?? this.day,
      backupType: backupType ?? this.backupType,
      enableLocalBackup: enableLocalBackup ?? this.enableLocalBackup,
      enableGoogleDriveBackup:
          enableGoogleDriveBackup ?? this.enableGoogleDriveBackup,
      backupFormat: backupFormat ?? this.backupFormat,
    );
  }
}

// حالة عملية النسخ الاحتياطي
class BackupState {
  BackupState({
    this.status = BackupStatus.idle,
    this.message,
    this.progress,
    this.signedInAccount,
    this.lastBackupTime,
    this.availableBackups = const [],
    this.localBackups = const [],
    this.lastLocalBackupTime,
    this.autoSettings = const AutoBackupSettings(),
    this.databaseSizeBytes,
    this.hasStoragePermission = false,
    this.backupFolderInfo,
    this.lastSqliteBackupPath,
    this.driveLoginSkipped = false,
    this.googleDriveSyncEnabled = false,
    this.restartRequired = false,
  });
  final BackupStatus status;
  final String? message;
  final double? progress;
  final GoogleSignInAccount? signedInAccount;
  final DateTime? lastBackupTime;
  final List<DriveBackupFile> availableBackups;
  final List<LocalBackupFile> localBackups;
  final DateTime? lastLocalBackupTime;
  final AutoBackupSettings autoSettings;
  final int? databaseSizeBytes;
  final bool hasStoragePermission;
  final Map<String, dynamic>? backupFolderInfo;
  final String? lastSqliteBackupPath;
  final bool driveLoginSkipped;
  final bool googleDriveSyncEnabled;

  /// Set only by the update that finishes a SQLite file restore; any later
  /// state change clears it.
  final bool restartRequired;

  BackupState copyWith({
    BackupStatus? status,
    String? message,
    double? progress,
    GoogleSignInAccount? signedInAccount,
    DateTime? lastBackupTime,
    List<DriveBackupFile>? availableBackups,
    List<LocalBackupFile>? localBackups,
    DateTime? lastLocalBackupTime,
    AutoBackupSettings? autoSettings,
    int? databaseSizeBytes,
    bool? hasStoragePermission,
    Map<String, dynamic>? backupFolderInfo,
    String? lastSqliteBackupPath,
    bool? driveLoginSkipped,
    bool? googleDriveSyncEnabled,
    bool restartRequired = false,
  }) {
    return BackupState(
      status: status ?? this.status,
      message: message ?? this.message,
      progress: progress ?? this.progress,
      signedInAccount: signedInAccount ?? this.signedInAccount,
      lastBackupTime: lastBackupTime ?? this.lastBackupTime,
      availableBackups: availableBackups ?? this.availableBackups,
      localBackups: localBackups ?? this.localBackups,
      lastLocalBackupTime: lastLocalBackupTime ?? this.lastLocalBackupTime,
      autoSettings: autoSettings ?? this.autoSettings,
      databaseSizeBytes: databaseSizeBytes ?? this.databaseSizeBytes,
      hasStoragePermission: hasStoragePermission ?? this.hasStoragePermission,
      backupFolderInfo: backupFolderInfo ?? this.backupFolderInfo,
      lastSqliteBackupPath: lastSqliteBackupPath ?? this.lastSqliteBackupPath,
      driveLoginSkipped: driveLoginSkipped ?? this.driveLoginSkipped,
      googleDriveSyncEnabled:
          googleDriveSyncEnabled ?? this.googleDriveSyncEnabled,
      restartRequired: restartRequired,
    );
  }

  bool get isSignedIn => signedInAccount != null;
  bool get requiresDriveLogin => !isSignedIn && !driveLoginSkipped;
  bool get isWorking =>
      status == BackupStatus.signIn ||
      status == BackupStatus.uploading ||
      status == BackupStatus.downloading ||
      status == BackupStatus.restoring ||
      status == BackupStatus.checkingPermissions ||
      status == BackupStatus.importingFile;
}

// Notifier للتحكم في حالة النسخ الاحتياطي
class BackupStatusNotifier extends StateNotifier<BackupState> {
  BackupStatusNotifier(
    this._backupService,
    this._localBackupService,
    this._fileService,
    this._appwriteSyncManager,
    this._smartSyncManager,
  ) : super(BackupState()) {
    _initialize();
  }

  final GoogleDriveBackupService _backupService;
  final LocalBackupService _localBackupService;
  final FileManagementService _fileService;
  final AppwriteSyncManager _appwriteSyncManager;
  final SmartSyncManager _smartSyncManager;
  bool _mounted = true;

  /// تحديث حالة النسخ الاحتياطي
  void setStatus(BackupStatus status, String? message) {
    if (_mounted) {
      state = state.copyWith(status: status, message: message);
    }
  }

  Future<void> _initialize() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final skipPref = prefs.getBool(_driveLoginSkippedKey) ?? false;
      // جلب آخر وقت نسخ احتياطي (Google Drive)
      final lastBackup = await _backupService.getLastBackupTime();

      // جلب آخر وقت نسخ احتياطي محلي
      final lastLocalBackup = await _localBackupService
          .getLastLocalBackupTime();

      // جلب حجم قاعدة البيانات
      final dbSize = await _backupService.estimateDatabaseSize();

      // التحقق من أذونات التخزين المحلي
      final hasPermission = await _localBackupService.checkPermissions();

      // جلب معلومات مجلد النسخ المحلي
      Map<String, dynamic>? folderInfo;
      List<LocalBackupFile> localBackups = [];
      if (hasPermission) {
        folderInfo = await _localBackupService.getBackupFolderInfo();
        localBackups = await _localBackupService.listLocalBackups();
      }

      // جلب إعدادات النسخ التلقائي
      final autoEnabled = await _backupService.isAutoBackupEnabled();
      final frequency = await _backupService.getAutoBackupFrequency();
      final time = await _backupService.getAutoBackupTime();
      final enableLocal = await _localBackupService.isAutoLocalBackupEnabled();
      final localFreq = await _localBackupService.getAutoLocalBackupFrequency();

      final isAutoEnabled = autoEnabled || enableLocal;
      final resolvedFrequency = autoEnabled ? frequency : localFreq;
      final resolvedBackupType = enableLocal && autoEnabled
          ? BackupType.both
          : enableLocal
          ? BackupType.local
          : autoEnabled
          ? BackupType.googleDrive
          : BackupType.both;

      // محاولة استعادة جلسة Google Drive تلقائياً
      GoogleSignInAccount? account;
      try {
        account = await _backupService.attemptSilentSignIn();
      } catch (e) {
        dlog(() => '⚠️ خطأ في استعادة جلسة Google Drive: $e');
      }

      // التحقق من تسجيل الدخول في Google Drive
      List<DriveBackupFile> driveBackups = [];
      if (_backupService.isSignedIn && account != null) {
        // ✅ تعطيل المزامنة حتى مع تسجيل الدخول
        // لا نُشغّل المزامنة التلقائية إذا كانت معطّلة
        final gdSyncEnabled =
            prefs.getBool('google_drive_sync_enabled') ?? false;
        if (gdSyncEnabled) {
          // إشعار مديري المزامنة بنجاح تسجيل الدخول الصامت (مع معالجة الأخطاء)
          try {
            await _notifySyncManagers(true);
          } catch (e) {
            dlog(() => '⚠️ خطأ في إشعار مديري المزامنة: $e');
          }
        } else {
          dlog(
            '⏸️ Google Drive sync disabled - skipping sync manager notification at init',
          );
        }

        // جلب قائمة النسخ المتاحة في Google Drive (مع معالجة الأخطاء)
        try {
          driveBackups = await _backupService.listBackupFiles();
        } catch (e) {
          dlog(() => '⚠️ خطأ في جلب نسخ Google Drive: $e');
        }
      }

      if (account != null && skipPref) {
        await prefs.setBool(_driveLoginSkippedKey, false);
      }
      final driveLoginSkipped = account == null && skipPref;
      final gdSyncEnabled = prefs.getBool('google_drive_sync_enabled') ?? false;

      state = state.copyWith(
        lastBackupTime: lastBackup,
        lastLocalBackupTime: lastLocalBackup,
        databaseSizeBytes: dbSize,
        hasStoragePermission: hasPermission,
        backupFolderInfo: folderInfo,
        localBackups: localBackups,
        availableBackups: driveBackups,
        signedInAccount: account,
        autoSettings: AutoBackupSettings(
          isEnabled: isAutoEnabled,
          frequency: resolvedFrequency,
          time: time,
          enableLocalBackup: enableLocal,
          enableGoogleDriveBackup: autoEnabled,
          backupType: resolvedBackupType,
        ),
        driveLoginSkipped: driveLoginSkipped,
        googleDriveSyncEnabled: gdSyncEnabled,
      );
    } catch (e) {
      dlog(() => '❌ خطأ في تهيئة BackupStatusNotifier: $e');
      state = state.copyWith(
        status: BackupStatus.error,
        message: 'خطأ في التهيئة: $e',
      );
    }
  }

  Future<void> setSkippedDriveLogin(bool value) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_driveLoginSkippedKey, value);
    state = state.copyWith(driveLoginSkipped: value);
  }

  /// تفعيل/تعطيل مزامنة Google Drive
  Future<void> setGoogleDriveSyncEnabled(bool enabled) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool('google_drive_sync_enabled', enabled);

      // 1. التحكم في SmartSyncManager (يملك مؤقتات دورية مستقلة)
      try {
        final smartSync = SmartSyncManager.instance;
        await smartSync.setEnabled(enabled);
        dlog(() => '🔧 SmartSyncManager: ${enabled ? 'مُفعّل' : 'معطّل'}');
      } catch (e) {
        dlog(() => '⚠️ خطأ في التحكم بـ SmartSyncManager: $e');
      }

      // 2. التحكم في محرك المزامنة التلقائية (AutoSyncEngine)
      try {
        final autoSyncEngine = AutoSyncEngine.instance;
        if (enabled) {
          if (!autoSyncEngine.currentState.isRunning && state.isSignedIn) {
            await autoSyncEngine.start();
            dlog('🔧 AutoSyncEngine: تم التشغيل');
          }
        } else {
          autoSyncEngine.stop();
          dlog('🔧 AutoSyncEngine: تم الإيقاف');
        }
      } catch (e) {
        dlog(() => '⚠️ خطأ في التحكم بمحرك المزامنة التلقائية: $e');
      }

      // 3. التحكم في منسق المزامنة الموحد (UnifiedSyncCoordinator)
      try {
        final coordinator = GoogleDriveUnifiedSyncCoordinator.instance;
        if (enabled && state.isSignedIn && coordinator.isInitialized) {
          await coordinator.onSignInChanged(true);
          dlog('🔧 Coordinator: تم تفعيل المراقبة');
        } else if (!enabled) {
          await coordinator.onSignInChanged(false);
          dlog('🔧 Coordinator: تم إيقاف المراقبة');
        }
      } catch (e) {
        dlog(() => '⚠️ خطأ في التحكم بمنسق المزامنة: $e');
      }

      state = state.copyWith(
        googleDriveSyncEnabled: enabled,
        status: BackupStatus.success,
        message: enabled
            ? 'تم تفعيل النسخ الاحتياطي التلقائي على Google Drive'
            : 'تم تعطيل النسخ الاحتياطي التلقائي على Google Drive',
      );

      // مسح الرسالة بعد 3 ثوانٍ
      Future<void>.delayed(const Duration(seconds: 3), () {
        if (!_mounted) {
          return;
        }
        if (state.message ==
                'تم تفعيل النسخ الاحتياطي التلقائي على Google Drive' ||
            state.message ==
                'تم تعطيل النسخ الاحتياطي التلقائي على Google Drive') {
          clearMessage();
        }
      });
    } catch (e) {
      dlog(() => '❌ خطأ في تغيير حالة مزامنة Google Drive: $e');
      state = state.copyWith(
        status: BackupStatus.error,
        message: 'خطأ في تغيير إعداد المزامنة: $e',
      );
    }
  }

  /// إشعار مديري المزامنة بتغير حالة تسجيل الدخول
  Future<void> _notifySyncManagers(bool isSignedIn) async {
    // إشعار مدير المزامنة الذكية
    try {
      final smartSync = SmartSyncManager.instance;
      await smartSync.onGoogleDriveSignInChanged(isSignedIn);
    } catch (e) {
      dlog(() => '⚠️ خطأ في إشعار مدير المزامنة: $e');
    }

    // إشعار محرك المزامنة التلقائية
    try {
      final autoSyncEngine = AutoSyncEngine.instance;
      await autoSyncEngine.onSignInChanged(isSignedIn);
    } catch (e) {
      dlog(() => '⚠️ خطأ في إشعار محرك المزامنة التلقائية: $e');
    }
  }

  /// تسجيل الدخول الصامت في Google Drive — بدون إظهار واجهة للمستخدم
  Future<void> silentSignInToDrive() async {
    try {
      final account = await _backupService.attemptSilentSignIn();
      if (account != null) {
        await setSkippedDriveLogin(false);

        try {
          final backups = await _backupService.listBackupFiles();
          state = state.copyWith(availableBackups: backups);
        } catch (_) {
          // تجاهل متعمد: تحديث قائمة النسخ الاحتياطية اختياري ولا يفشل تسجيل الدخول.
        }

        try {
          await _notifySyncManagers(true);
        } catch (_) {
          // تجاهل متعمد: إشعار مدراء المزامنة اختياري ولا يفشل تسجيل الدخول.
        }

        state = state.copyWith(
          status: BackupStatus.success,
          signedInAccount: account,
        );
      }
    } catch (_) {
      // فشل الصامت — لا شيء
    }
  }

  /// تسجيل الدخول في Google Drive
  Future<void> signInToDrive() async {
    try {
      state = state.copyWith(
        status: BackupStatus.signIn,
        message: 'تسجيل الدخول في Google Drive...',
      );

      final account = await _backupService.signInForDrive();

      if (account != null) {
        await setSkippedDriveLogin(false);

        // جلب قائمة النسخ المتاحة (مع معالجة الأخطاء)
        List<DriveBackupFile> backups = [];
        try {
          backups = await _backupService.listBackupFiles();
        } catch (e) {
          dlog(() => '⚠️ خطأ في جلب قائمة النسخ الاحتياطية: $e');
        }

        // إشعار مديري المزامنة بتغير حالة تسجيل الدخول (مع معالجة الأخطاء)
        // ✅ تعطيل المزامنة حتى مع تسجيل الدخول
        final signInPrefs = await SharedPreferences.getInstance();
        final signInSyncEnabled =
            signInPrefs.getBool('google_drive_sync_enabled') ?? false;
        if (signInSyncEnabled) {
          try {
            await _notifySyncManagers(true);
          } catch (e) {
            dlog(() => '⚠️ خطأ في إشعار مديري المزامنة: $e');
          }
        } else {
          dlog(
            '⏸️ Google Drive sync disabled - skipping sync manager notification after sign-in',
          );
        }

        state = state.copyWith(
          status: BackupStatus.success,
          message: 'تم تسجيل الدخول بنجاح',
          signedInAccount: account,
          availableBackups: backups,
        );

        // مسح الرسالة تلقائياً بعد 3 ثوانٍ
        Future<void>.delayed(const Duration(seconds: 3), () {
          if (!_mounted) {
            return;
          }
          if (state.message == 'تم تسجيل الدخول بنجاح') {
            clearMessage();
          }
        });
      } else {
        state = state.copyWith(
          status: BackupStatus.error,
          message: 'فشل تسجيل الدخول',
        );
      }
    } catch (e) {
      dlog(() => '❌ خطأ في تسجيل الدخول: $e');
      state = state.copyWith(
        status: BackupStatus.error,
        message: 'خطأ في تسجيل الدخول: $e',
      );
    }
  }

  /// تسجيل الخروج من Google Drive
  Future<void> signOut() async {
    try {
      await _backupService.signOut();
      await setSkippedDriveLogin(false);

      // إشعار مديري المزامنة بتسجيل الخروج
      await _notifySyncManagers(false);

      state = state.copyWith(
        status: BackupStatus.success,
        message: 'تم تسجيل الخروج',
        availableBackups: [],
      );
    } catch (e) {
      dlog(() => '❌ خطأ في تسجيل الخروج: $e');
      state = state.copyWith(
        status: BackupStatus.error,
        message: 'خطأ في تسجيل الخروج: $e',
      );
    }
  }

  /// إنشاء نسخة احتياطية
  Future<void> createBackup() async {
    if (!state.isSignedIn) {
      state = state.copyWith(
        status: BackupStatus.error,
        message: 'يجب تسجيل الدخول أولاً',
      );
      return;
    }

    try {
      state = state.copyWith(
        status: BackupStatus.uploading,
        message: 'تجهيز النسخة الاحتياطية...',
        progress: 0.0,
      );

      state = state.copyWith(
        message: 'رفع النسخة الاحتياطية...',
        progress: 0.5,
      );

      final backupData = await _backupService.exportDatabaseToJson();
      // رفع كنسخة شاملة يدوية (isSync = false بشكل افتراضي)
      await _backupService.uploadBackup(backupData);

      state = state.copyWith(
        message: 'جلب قائمة النسخ المحدثة...',
        progress: 0.8,
      );

      // تحديث قائمة النسخ المتاحة
      final backups = await _backupService.listBackupFiles();
      final lastBackup = await _backupService.getLastBackupTime();

      state = state.copyWith(
        status: BackupStatus.success,
        message: 'تم إنشاء النسخة الاحتياطية بنجاح',
        progress: 1.0,
        availableBackups: backups,
        lastBackupTime: lastBackup,
      );
    } catch (e) {
      dlog(() => '❌ خطأ في إنشاء النسخة الاحتياطية: $e');
      state = state.copyWith(
        status: BackupStatus.error,
        message: 'خطأ في إنشاء النسخة الاحتياطية: $e',
      );
    }
  }

  /// Restore a Drive backup according to its detected file format.
  Future<bool> restoreDriveBackup(DriveBackupFile backup) async {
    if (backup.format == BackupFormat.sqlite) {
      return restoreGoogleDriveSqliteBackup(backup.fileId);
    }

    await restoreFromBackup(backup.fileId);
    return state.status == BackupStatus.success;
  }

  /// استعادة من نسخة احتياطية
  Future<void> restoreFromBackup(String fileId) async {
    if (!state.isSignedIn) {
      state = state.copyWith(
        status: BackupStatus.error,
        message: 'يجب تسجيل الدخول أولاً',
      );
      return;
    }

    try {
      DriveBackupFile? driveBackup;
      try {
        driveBackup = state.availableBackups.firstWhere(
          (backup) => backup.fileId == fileId,
        );
      } catch (_) {
        driveBackup = null;
      }

      if (driveBackup == null) {
        state = state.copyWith(
          status: BackupStatus.error,
          message: 'لم يتم العثور على النسخة الاحتياطية المحددة.',
        );
        return;
      }

      state = state.copyWith(
        status: BackupStatus.downloading,
        message: 'تنزيل النسخة الاحتياطية...',
        progress: 0.0,
      );

      final downloaded = await _backupService.downloadBackup(
        driveBackup.fileId,
      );

      state = state.copyWith(
        status: BackupStatus.restoring,
        message: 'استعادة البيانات...',
        progress: 0.5,
      );

      await DatabaseManager.runWithRestoreGuard(
        () => _backupService.restoreFromBackup(downloaded),
      );

      // تشغيل الإصلاح التلقائي
      state = state.copyWith(
        status: BackupStatus.restoring,
        message: 'تشغيل عملية الإصلاح التلقائي...',
        progress: 0.8,
      );

      final fixService = RestoreFixService(DatabaseManager.instance);
      final fixReport = await fixService.runAutoFixAfterRestore();

      if (!fixReport.success) {
        dlog(() => '⚠️ فشل الإصلاح التلقائي: ${fixReport.error}');
      } else {
        dlog(
          () =>
              '✅ اكتمل الإصلاح التلقائي: ${fixReport.bookingsFixed} حجز، ${fixReport.roomsUpdated} غرفة',
        );
      }

      state = state.copyWith(
        status: BackupStatus.success,
        message: 'تم استعادة البيانات بنجاح',
        progress: 1.0,
      );
    } catch (e) {
      dlog(() => '❌ خطأ في استعادة البيانات: $e');
      state = state.copyWith(
        status: BackupStatus.error,
        message: 'خطأ في استعادة البيانات: $e',
      );
    }
  }

  /// تحديث قائمة النسخ المتاحة
  Future<void> refreshBackupsList() async {
    if (!state.isSignedIn) {
      return;
    }

    try {
      final backups = await _backupService.listBackupFiles();
      state = state.copyWith(availableBackups: backups);
    } catch (e) {
      dlog(() => '❌ خطأ في تحديث قائمة النسخ: $e');
      state = state.copyWith(
        status: BackupStatus.error,
        message: 'خطأ في تحديث قائمة النسخ: $e',
      );
    }
  }

  /// تحديث حجم قاعدة البيانات
  Future<void> updateDatabaseSize() async {
    try {
      final size = await _backupService.estimateDatabaseSize();
      state = state.copyWith(databaseSizeBytes: size);
    } catch (e) {
      dlog(() => '❌ خطأ في تحديث حجم قاعدة البيانات: $e');
    }
  }

  /// تحديث إعدادات النسخ التلقائي
  Future<void> updateAutoBackupSettings(AutoBackupSettings settings) async {
    try {
      final enableDrive =
          settings.isEnabled && settings.enableGoogleDriveBackup;
      final enableLocal = settings.isEnabled && settings.enableLocalBackup;
      final shouldScheduleTask = enableDrive || enableLocal;

      await _backupService.setAutoBackupEnabled(enableDrive);
      await _backupService.setAutoBackupFrequency(settings.frequency);
      await _backupService.setAutoBackupTime(settings.time);

      await _localBackupService.setAutoLocalBackupEnabled(enableLocal);
      await _localBackupService.setAutoLocalBackupFrequency(settings.frequency);

      if (shouldScheduleTask) {
        switch (settings.frequency) {
          case 'daily':
            await AutoBackupTask.scheduleDaily(time: settings.time);
          case 'weekly':
            await AutoBackupTask.scheduleWeekly(
              time: settings.time,
              weekday: settings.weekday ?? 1,
            );
          case 'monthly':
            await AutoBackupTask.scheduleMonthly(
              time: settings.time,
              day: settings.day ?? 1,
            );
          default:
            await AutoBackupTask.scheduleDaily(time: settings.time);
        }
      } else {
        await AutoBackupTask.cancelScheduled();
      }

      final updatedBackupType = enableDrive && enableLocal
          ? BackupType.both
          : enableLocal
          ? BackupType.local
          : enableDrive
          ? BackupType.googleDrive
          : settings.backupType;

      state = state.copyWith(
        autoSettings: settings.copyWith(
          isEnabled: shouldScheduleTask,
          backupType: updatedBackupType,
        ),
        status: BackupStatus.success,
        message: 'تم تحديث إعدادات النسخ التلقائي',
      );
    } catch (e) {
      dlog(() => '❌ خطأ في تحديث إعدادات النسخ التلقائي: $e');
      state = state.copyWith(
        status: BackupStatus.error,
        message: 'خطأ في تحديث إعدادات النسخ التلقائي: $e',
      );
    }
  }

  /// مسح رسالة الحالة
  void clearMessage() {
    if (!_mounted) {
      return;
    }
    state = state.copyWith(status: BackupStatus.idle);
  }

  @override
  void dispose() {
    _mounted = false;
    super.dispose();
  }

  /// التحقق من حالة تسجيل الدخول وتحديثها
  Future<void> refreshSignInStatus() async {
    try {
      dlog('🔄 محاولة استعادة الدخول الصامت...');

      GoogleSignInAccount? account;
      try {
        account = await _backupService.attemptSilentSignIn();
      } catch (e) {
        dlog(() => '⚠️ فشل استعادة الدخول الصامت: $e');
      }

      final prefs = await SharedPreferences.getInstance();
      final skipPref = prefs.getBool(_driveLoginSkippedKey) ?? false;
      if (account != null && skipPref) {
        await prefs.setBool(_driveLoginSkippedKey, false);
      }

      final isActuallySignedIn = _backupService.isSignedIn;
      final currentUser = _backupService.currentUser ?? account;

      if (isActuallySignedIn &&
          currentUser != null &&
          state.signedInAccount == null) {
        dlog('✅ تم اكتشاف جلسة Google Drive نشطة - تحديث الحالة...');

        List<DriveBackupFile> driveBackups = [];
        try {
          driveBackups = await _backupService.listBackupFiles();
        } catch (e) {
          dlog(() => '⚠️ خطأ في جلب قائمة النسخ: $e');
        }

        // ✅ تعطيل المزامنة حتى مع تسجيل الدخول
        final refreshSyncEnabled =
            prefs.getBool('google_drive_sync_enabled') ?? false;
        if (refreshSyncEnabled) {
          try {
            await _notifySyncManagers(true);
          } catch (e) {
            dlog(() => '⚠️ خطأ في إشعار مديري المزامنة: $e');
          }
        } else {
          dlog(
            '⏸️ Google Drive sync disabled - skipping sync manager notification on refresh',
          );
        }

        state = state.copyWith(
          signedInAccount: currentUser,
          availableBackups: driveBackups,
          driveLoginSkipped: false,
        );

        dlog('✅ تم تحديث حالة تسجيل الدخول بنجاح');
      } else if (!isActuallySignedIn && state.signedInAccount != null) {
        dlog('⚠️ تم فقدان جلسة Google Drive - تحديث الحالة...');

        try {
          await _notifySyncManagers(false);
        } catch (e) {
          dlog(() => '⚠️ خطأ في إشعار مديري المزامنة: $e');
        }

        state = state.copyWith(availableBackups: []);

        dlog('✅ تم تحديث حالة تسجيل الخروج');
      } else {
        dlog('ℹ️ حالة تسجيل الدخول متطابقة - لا حاجة للتحديث');
      }
    } catch (e) {
      dlog(() => '❌ خطأ في تحديث حالة تسجيل الدخول: $e');
    }
  }

  // وظائف النسخ الاحتياطي المحلي

  /// التحقق من أذونات التخزين المحلي
  Future<void> checkStoragePermissions() async {
    try {
      state = state.copyWith(
        status: BackupStatus.checkingPermissions,
        message: 'التحقق من أذونات التخزين...',
      );

      final hasPermission = await _localBackupService.checkPermissions();

      if (hasPermission) {
        // جلب معلومات مجلد النسخ والنسخ المحفوظة
        final folderInfo = await _localBackupService.getBackupFolderInfo();
        final localBackups = await _localBackupService.listLocalBackups();

        state = state.copyWith(
          status: BackupStatus.success,
          message: 'تم الحصول على أذونات التخزين',
          hasStoragePermission: hasPermission,
          backupFolderInfo: folderInfo,
          localBackups: localBackups,
        );
      } else {
        state = state.copyWith(
          status: BackupStatus.error,
          message: 'لا توجد أذونات للوصول للتخزين المحلي',
          hasStoragePermission: hasPermission,
        );
      }
    } catch (e) {
      dlog(() => '❌ خطأ في التحقق من أذونات التخزين: $e');
      state = state.copyWith(
        status: BackupStatus.error,
        message: 'خطأ في التحقق من الأذونات: $e',
        hasStoragePermission: false,
      );
    }
  }

  /// إنشاء نسخة احتياطية محلية
  Future<void> createLocalBackup() async {
    if (!state.hasStoragePermission) {
      state = state.copyWith(
        status: BackupStatus.error,
        message: 'لا توجد أذونات للوصول للتخزين المحلي',
      );
      return;
    }

    try {
      state = state.copyWith(
        status: BackupStatus.uploading,
        message: 'إنشاء نسخة احتياطية محلية...',
        progress: 0.0,
      );

      final backupPath = await _localBackupService.createLocalBackup(
        format: state.autoSettings.backupFormat,
      );

      state = state.copyWith(message: 'تحديث قائمة النسخ...', progress: 0.8);

      // تحديث قائمة النسخ المحلية
      final localBackups = await _localBackupService.listLocalBackups();
      final lastLocalBackup = await _localBackupService
          .getLastLocalBackupTime();
      final folderInfo = await _localBackupService.getBackupFolderInfo();

      state = state.copyWith(
        status: BackupStatus.success,
        message: 'تم إنشاء النسخة الاحتياطية المحلية بنجاح في: $backupPath',
        progress: 1.0,
        localBackups: localBackups,
        lastLocalBackupTime: lastLocalBackup,
        backupFolderInfo: folderInfo,
      );

      dlog(() => '💾 Local backup saved at $backupPath');
    } catch (e) {
      dlog(() => '❌ خطأ في إنشاء النسخة الاحتياطية المحلية: $e');
      state = state.copyWith(
        status: BackupStatus.error,
        message: 'خطأ في إنشاء النسخة الاحتياطية المحلية: $e',
      );
    }
  }

  /// استعادة من نسخة احتياطية محلية
  static bool _replacesDatabaseFile(String path) {
    final lower = path.toLowerCase();
    return lower.endsWith('.db') || lower.endsWith('.sqlite');
  }

  Future<void> restoreFromLocalBackup(
    String filePath, {
    bool syncToCloud = false,
  }) async {
    try {
      state = state.copyWith(
        status: BackupStatus.restoring,
        message: 'استعادة النسخة الاحتياطية المحلية...',
        progress: 0.0,
      );

      await _localBackupService.restoreFromLocalBackup(filePath);

      // تشغيل الإصلاح التلقائي
      state = state.copyWith(
        status: BackupStatus.restoring,
        message: 'تشغيل عملية الإصلاح التلقائي...',
        progress: 0.5,
      );

      final fixService = RestoreFixService(DatabaseManager.instance);
      final fixReport = await fixService.runAutoFixAfterRestore();

      if (!fixReport.success) {
        dlog(() => '⚠️ فشل الإصلاح التلقائي: ${fixReport.error}');
      } else {
        dlog(
          () =>
              '✅ اكتمل الإصلاح التلقائي: ${fixReport.bookingsFixed} حجز، ${fixReport.roomsUpdated} غرفة',
        );
      }

      // مزامنة البيانات إلى السحابة إذا طُلب ذلك صراحةً فقط.
      // الاستعادة المحلية لا تكتب إلى Cloud افتراضياً لحماية بيانات Cloud الحالية.
      // ✅ فصل هندسي: عند طلبها صراحةً، ندفع مباشرة إلى Appwrite وGoogle Drive
      // دون إضافة بيانات إلى outbox — هذا يفصل عملية الاستعادة عن تتبع التغييرات المحلية
      if (syncToCloud) {
        state = state.copyWith(
          message: 'رفع البيانات إلى السحابة...',
          progress: 0.7,
        );

        try {
          // رفع إلى Appwrite مباشرة (بدون outbox) إذا كان مفعّلاً
          final prefs = await SharedPreferences.getInstance();
          final appwriteEnabled =
              prefs.getBool('appwrite_sync_enabled') ?? true;
          if (appwriteEnabled) {
            state = state.copyWith(
              message: 'رفع البيانات إلى Appwrite...',
              progress: 0.8,
            );
            try {
              await _appwriteSyncManager.pushAllLocalData();
              dlog('✅ تم رفع البيانات إلى Appwrite');
            } catch (e) {
              dlog(() => '⚠️ فشل رفع البيانات إلى Appwrite: $e');
            }
          }

          // رفع إلى Google Drive إذا كان مسجل الدخول
          if (state.isSignedIn) {
            state = state.copyWith(
              message: 'رفع البيانات إلى Google Drive...',
              progress: 0.9,
            );
            try {
              await _smartSyncManager.pushLocalChanges();
              dlog('✅ تم رفع البيانات إلى Google Drive');
            } catch (e) {
              dlog(() => '⚠️ فشل رفع البيانات إلى Google Drive: $e');
            }
          }
        } catch (e) {
          dlog(() => '⚠️ خطأ في مزامنة البيانات إلى السحابة: $e');
          // نستمر بالعملية حتى لو فشلت المزامنة
        }
      }

      state = state.copyWith(
        status: BackupStatus.success,
        message: syncToCloud
            ? 'تم استعادة البيانات ورفعها إلى السحابة بنجاح'
            : 'تم استعادة البيانات من النسخة المحلية بنجاح',
        progress: 1.0,
        restartRequired: _replacesDatabaseFile(filePath),
      );
    } catch (e) {
      dlog(() => '❌ خطأ في استعادة البيانات من النسخة المحلية: $e');
      state = state.copyWith(
        status: BackupStatus.error,
        message: 'خطأ في استعادة البيانات: $e',
      );
    }
  }

  /// إنشاء نسخة احتياطية لملف SQLite داخل مجلد Documents/MarinaHotelBackups المشارك مع المستخدم
  Future<void> createSqliteFileBackup() async {
    try {
      state = state.copyWith(
        status: BackupStatus.uploading,
        message: 'جاري إنشاء نسخة من ملف قاعدة البيانات...',
        progress: 0.0,
      );

      final path = await SqliteBackupRestore.backupDatabase();

      state = state.copyWith(
        status: BackupStatus.success,
        message: 'تم حفظ نسخة قاعدة البيانات في: $path',
        progress: 1.0,
        lastSqliteBackupPath: path,
      );
    } catch (e) {
      dlog(() => '❌ خطأ في النسخ الاحتياطي لملف SQLite: $e');
      state = state.copyWith(
        status: BackupStatus.error,
        message: 'فشل إنشاء نسخة ملف قاعدة البيانات: $e',
      );
    }
  }

  /// Upload a SQLite database backup to Google Drive.
  Future<void> uploadSqliteBackupToDrive() async {
    try {
      state = state.copyWith(
        status: BackupStatus.uploading,
        message: 'جاري إنشاء ورفع نسخة .db...',
        progress: 0.0,
      );

      await _backupService.uploadDbBackup();

      state = state.copyWith(
        status: BackupStatus.success,
        message: 'تم إنشاء نسخة .db ورفعها بنجاح',
        progress: 1.0,
      );
      await refreshBackupsList();
    } catch (e) {
      dlog(() => '❌ خطأ في رفع نسخة SQLite إلى Google Drive: $e');
      state = state.copyWith(
        status: BackupStatus.error,
        message: 'فشل رفع نسخة .db: $e',
      );
      rethrow;
    }
  }

  /// استعادة قاعدة البيانات من ملف .db محدد
  Future<void> restoreFromSqliteFile(String sourcePath) async {
    try {
      state = state.copyWith(
        status: BackupStatus.restoring,
        message: 'جاري استعادة ملف قاعدة البيانات...',
        progress: 0.0,
      );

      await SqliteBackupRestore.restoreDatabase(sourcePath);

      // تشغيل الإصلاح التلقائي
      state = state.copyWith(
        status: BackupStatus.restoring,
        message: 'تشغيل عملية الإصلاح التلقائي...',
        progress: 0.8,
      );

      final fixService = RestoreFixService(DatabaseManager.instance);
      final fixReport = await fixService.runAutoFixAfterRestore();

      if (!fixReport.success) {
        dlog(() => '⚠️ فشل الإصلاح التلقائي: ${fixReport.error}');
      } else {
        dlog(
          () =>
              '✅ اكتمل الإصلاح التلقائي: ${fixReport.bookingsFixed} حجز، ${fixReport.roomsUpdated} غرفة',
        );
      }

      state = state.copyWith(
        status: BackupStatus.success,
        message: 'تمت استعادة قاعدة البيانات بنجاح',
        restartRequired: true,
        progress: 1.0,
      );
    } catch (e) {
      dlog(() => '❌ خطأ في استعادة ملف SQLite: $e');
      state = state.copyWith(
        status: BackupStatus.error,
        message: 'فشل استعادة قاعدة البيانات: $e',
      );
    }
  }

  /// Restore a raw SQLite backup from Google Drive and run post-restore fixes.
  Future<bool> restoreGoogleDriveSqliteBackup(String fileId) async {
    try {
      state = state.copyWith(
        status: BackupStatus.downloading,
        message: 'جاري تنزيل نسخة .db...',
        progress: 0.0,
      );

      await _backupService.restoreDbBackup(fileId);

      state = state.copyWith(
        status: BackupStatus.restoring,
        message: 'جاري فحص وإصلاح البيانات بعد الاستعادة...',
        progress: 0.8,
      );

      final fixReport = await RestoreFixService(
        DatabaseManager.instance,
      ).runAutoFixAfterRestore();
      if (!fixReport.success) {
        dlog(
          () => '⚠️ فشل الإصلاح التلقائي بعد استعادة .db: ${fixReport.error}',
        );
      }

      await updateDatabaseSize();
      state = state.copyWith(
        status: BackupStatus.success,
        message: fixReport.success
            ? 'تمت استعادة قاعدة البيانات وإصلاحها بنجاح'
            : 'تمت الاستعادة، لكن يلزم فحص الإصلاحات يدوياً',
        progress: 1.0,
        restartRequired: true,
      );
      return true;
    } catch (e) {
      dlog(() => '❌ خطأ في استعادة نسخة .db من Google Drive: $e');
      state = state.copyWith(
        status: BackupStatus.error,
        message: 'فشل استعادة نسخة .db: $e',
      );
      return false;
    }
  }

  /// مشاركة نسخة احتياطية محلية
  Future<void> shareLocalBackup(String filePath) async {
    try {
      await _localBackupService.shareBackup(filePath);
      state = state.copyWith(
        status: BackupStatus.success,
        message: 'تم مشاركة النسخة الاحتياطية',
      );
    } catch (e) {
      dlog(() => '❌ خطأ في مشاركة النسخة الاحتياطية: $e');
      state = state.copyWith(
        status: BackupStatus.error,
        message: 'خطأ في مشاركة النسخة الاحتياطية: $e',
      );
    }
  }

  /// استيراد نسخة احتياطية من ملف خارجي
  Future<void> importBackupFromFile() async {
    try {
      state = state.copyWith(
        status: BackupStatus.importingFile,
        message: 'استيراد ملف النسخة الاحتياطية...',
        progress: 0.0,
      );

      final importedPath = await _localBackupService.importBackupFromFile();

      state = state.copyWith(message: 'تحديث قائمة النسخ...', progress: 0.8);

      // تحديث قائمة النسخ المحلية
      final localBackups = await _localBackupService.listLocalBackups();
      final folderInfo = await _localBackupService.getBackupFolderInfo();

      state = state.copyWith(
        status: BackupStatus.success,
        message: 'تم استيراد النسخة الاحتياطية من: $importedPath',
        progress: 1.0,
        localBackups: localBackups,
        backupFolderInfo: folderInfo,
      );

      dlog(() => '📥 Imported backup from $importedPath');
    } catch (e) {
      dlog(() => '❌ خطأ في استيراد النسخة الاحتياطية: $e');
      state = state.copyWith(
        status: BackupStatus.error,
        message: 'خطأ في استيراد النسخة الاحتياطية: $e',
      );
    }
  }

  /// استيراد نسخة احتياطية ثم استعادتها مباشرة
  Future<void> importAndRestoreBackup({bool syncToCloud = false}) async {
    try {
      state = state.copyWith(
        status: BackupStatus.importingFile,
        message: 'اختيار ملف النسخة الاحتياطية...',
        progress: 0.0,
      );

      final importedPath = await _localBackupService.importBackupFromFile();

      state = state.copyWith(
        status: BackupStatus.restoring,
        message: 'استعادة البيانات من النسخة المستوردة...',
        progress: 0.3,
      );

      await restoreFromLocalBackup(importedPath, syncToCloud: syncToCloud);
    } catch (e) {
      dlog(() => '❌ خطأ في استيراد واستعادة النسخة: $e');
      state = state.copyWith(
        status: BackupStatus.error,
        message: 'خطأ في الاستيراد والاستعادة: $e',
      );
    }
  }

  /// تصدير نسخة احتياطية إلى مجلد Downloads
  Future<void> exportToDownloads() async {
    try {
      state = state.copyWith(
        status: BackupStatus.uploading,
        message: 'تصدير النسخة الاحتياطية...',
        progress: 0.0,
      );

      final exportPath = await _localBackupService.exportToDownloads();

      state = state.copyWith(
        status: BackupStatus.success,
        message: 'تم تصدير النسخة الاحتياطية إلى: $exportPath',
        progress: 1.0,
      );

      dlog(() => '📤 Exported backup to $exportPath');
    } catch (e) {
      dlog(() => '❌ خطأ في تصدير النسخة الاحتياطية: $e');
      state = state.copyWith(
        status: BackupStatus.error,
        message: 'خطأ في تصدير النسخة الاحتياطية: $e',
      );
    }
  }

  /// حذف نسخة احتياطية محلية
  Future<void> deleteLocalBackup(String filePath) async {
    try {
      await _localBackupService.deleteLocalBackup(filePath);

      // تحديث قائمة النسخ المحلية
      final localBackups = await _localBackupService.listLocalBackups();
      final folderInfo = await _localBackupService.getBackupFolderInfo();

      state = state.copyWith(
        status: BackupStatus.success,
        message: 'تم حذف النسخة الاحتياطية',
        localBackups: localBackups,
        backupFolderInfo: folderInfo,
      );
    } catch (e) {
      dlog(() => '❌ خطأ في حذف النسخة الاحتياطية: $e');
      state = state.copyWith(
        status: BackupStatus.error,
        message: 'خطأ في حذف النسخة الاحتياطية: $e',
      );
    }
  }

  /// تحديث قائمة النسخ المحلية
  Future<void> refreshLocalBackups() async {
    if (!state.hasStoragePermission) {
      return;
    }

    try {
      final localBackups = await _localBackupService.listLocalBackups();
      final folderInfo = await _localBackupService.getBackupFolderInfo();

      state = state.copyWith(
        localBackups: localBackups,
        backupFolderInfo: folderInfo,
      );
    } catch (e) {
      dlog(() => '❌ خطأ في تحديث قائمة النسخ المحلية: $e');
    }
  }

  /// تنظيف النسخ القديمة
  Future<void> cleanOldLocalBackups({int keepCount = 10}) async {
    try {
      await _localBackupService.cleanOldBackups(keepCount: keepCount);

      // تحديث قائمة النسخ المحلية
      await refreshLocalBackups();

      state = state.copyWith(
        status: BackupStatus.success,
        message: 'تم تنظيف النسخ القديمة',
      );
    } catch (e) {
      dlog(() => '❌ خطأ في تنظيف النسخ القديمة: $e');
      state = state.copyWith(
        status: BackupStatus.error,
        message: 'خطأ في تنظيف النسخ القديمة: $e',
      );
    }
  }

  /// إنشاء نسخة احتياطية شاملة (محلي + Google Drive)
  Future<void> createComprehensiveBackup() async {
    String? tempSqlitePath;
    try {
      state = state.copyWith(
        status: BackupStatus.uploading,
        message: 'إنشاء نسخة احتياطية شاملة...',
        progress: 0.0,
      );

      String? localBackupPath;

      // إنشاء النسخة المحلية أولاً
      if (state.hasStoragePermission) {
        state = state.copyWith(
          message: 'إنشاء النسخة المحلية...',
          progress: 0.2,
        );
        localBackupPath = await _localBackupService.createLocalBackup(
          format: state.autoSettings.backupFormat,
        );
      }

      // ثم النسخة السحابية إذا كان المستخدم مسجل الدخول
      if (state.isSignedIn) {
        state = state.copyWith(
          message: 'رفع النسخة إلى Google Drive...',
          progress: 0.6,
        );
        if (state.autoSettings.backupFormat == BackupFormat.json) {
          final backupData = await _backupService.exportDatabaseToJson();
          await _backupService.uploadBackup(backupData);
        } else {
          final sqlitePath =
              localBackupPath ??
              (tempSqlitePath = await SqliteBackupRestore.backupDatabase());
          final sqliteFile = File(sqlitePath);
          if (!sqliteFile.existsSync()) {
            throw Exception(
              'تعذر العثور على ملف النسخة الاحتياطية SQLite لرفعه',
            );
          }
          final bytes = await sqliteFile.readAsBytes();
          final timestamp = DateTime.now();
          final fileName =
              '${GoogleDriveBackupService.fullBackupPrefix}${timestamp.toIso8601String().split('T')[0]}_${timestamp.millisecondsSinceEpoch}.sqlite';
          final appProps = <String, String>{
            'format': BackupFormat.sqlite.name,
            'backup_type': 'manual',
          };
          await _backupService.uploadBackupWithName(
            fileName,
            bytes,
            appProperties: appProps,
          );
        }
      }

      // تحديث جميع القوائم
      state = state.copyWith(message: 'تحديث القوائم...', progress: 0.9);

      await refreshLocalBackups();
      await refreshBackupsList();

      final lastLocalBackup = await _localBackupService
          .getLastLocalBackupTime();
      final lastDriveBackup = await _backupService.getLastBackupTime();

      state = state.copyWith(
        status: BackupStatus.success,
        message: 'تم إنشاء النسخة الاحتياطية الشاملة بنجاح',
        progress: 1.0,
        lastLocalBackupTime: lastLocalBackup,
        lastBackupTime: lastDriveBackup,
      );
    } catch (e) {
      dlog(() => '❌ خطأ في إنشاء النسخة الاحتياطية الشاملة: $e');
      state = state.copyWith(
        status: BackupStatus.error,
        message: 'خطأ في إنشاء النسخة الاحتياطية الشاملة: $e',
      );
    } finally {
      if (tempSqlitePath != null) {
        try {
          final tempFile = File(tempSqlitePath);
          if (tempFile.existsSync()) {
            await tempFile.delete();
            dlog(() => '🗑️ تم حذف ملف النسخة المؤقت: $tempSqlitePath');
          }
        } catch (cleanupError) {
          dlog(() => '⚠️ فشل حذف ملف النسخة المؤقت: $cleanupError');
        }
      }
    }
  }

  // وظائف إدارة الملفات

  /// تصدير البيانات إلى CSV
  Future<void> exportToCSV() async {
    try {
      state = state.copyWith(
        status: BackupStatus.uploading,
        message: 'تصدير البيانات إلى CSV...',
        progress: 0.0,
      );

      final csvPath = await _fileService.exportToCSV();

      state = state.copyWith(
        status: BackupStatus.success,
        message: 'تم تصدير البيانات إلى CSV: $csvPath',
        progress: 1.0,
      );

      dlog(() => '📊 CSV exported to $csvPath');
    } catch (e) {
      dlog(() => '❌ خطأ في تصدير البيانات إلى CSV: $e');
      state = state.copyWith(
        status: BackupStatus.error,
        message: 'خطأ في تصدير البيانات إلى CSV: $e',
      );
    }
  }

  /// إنشاء تقرير شامل قابل للقراءة
  Future<void> createReadableReport() async {
    try {
      state = state.copyWith(
        status: BackupStatus.uploading,
        message: 'إنشاء تقرير شامل...',
        progress: 0.0,
      );

      final reportPath = await _fileService.exportReadableReport();

      state = state.copyWith(
        status: BackupStatus.success,
        message: 'تم إنشاء التقرير الشامل في: $reportPath',
        progress: 1.0,
      );

      dlog(() => '📝 Readable report generated at $reportPath');
    } catch (e) {
      dlog(() => '❌ خطأ في إنشاء التقرير الشامل: $e');
      state = state.copyWith(
        status: BackupStatus.error,
        message: 'خطأ في إنشاء التقرير الشامل: $e',
      );
    }
  }

  /// مشاركة نسخ متعددة
  Future<void> shareMultipleBackups(List<String> filePaths) async {
    try {
      await _fileService.shareMultipleFiles(filePaths);
      state = state.copyWith(
        status: BackupStatus.success,
        message: 'تم مشاركة الملفات بنجاح',
      );
    } catch (e) {
      dlog(() => '❌ خطأ في مشاركة الملفات: $e');
      state = state.copyWith(
        status: BackupStatus.error,
        message: 'خطأ في مشاركة الملفات: $e',
      );
    }
  }

  /// دمج نسخ متعددة
  Future<void> mergeBackups(
    List<String> backupPaths,
    String mergedFileName,
  ) async {
    try {
      state = state.copyWith(
        status: BackupStatus.uploading,
        message: 'دمج النسخ الاحتياطية...',
        progress: 0.0,
      );

      final mergedPath = await _fileService.mergeBackupFiles(
        backupPaths,
        mergedFileName,
      );

      // تحديث قائمة النسخ المحلية
      await refreshLocalBackups();

      state = state.copyWith(
        status: BackupStatus.success,
        message: 'تم دمج النسخ الاحتياطية في: $mergedPath',
        progress: 1.0,
      );

      dlog(() => '🗂️ Backup files merged into $mergedPath');
    } catch (e) {
      dlog(() => '❌ خطأ في دمج النسخ الاحتياطية: $e');
      state = state.copyWith(
        status: BackupStatus.error,
        message: 'خطأ في دمج النسخ الاحتياطية: $e',
      );
    }
  }

  /// تحليل وإحصائيات الملفات
  Future<void> analyzeBackupFiles() async {
    try {
      final analysis = await _fileService.analyzeBackupFiles();
      dlog(() => '📊 تحليل النسخ الاحتياطية: $analysis');

      state = state.copyWith(
        status: BackupStatus.success,
        message: 'تم تحليل الملفات - راجع السجلات للتفاصيل',
      );
    } catch (e) {
      dlog(() => '❌ خطأ في تحليل الملفات: $e');
      state = state.copyWith(
        status: BackupStatus.error,
        message: 'خطأ في تحليل الملفات: $e',
      );
    }
  }

  /// تنظيف الملفات المؤقتة
  Future<void> cleanupTempFiles() async {
    try {
      await _fileService.cleanupTempFiles();
      state = state.copyWith(
        status: BackupStatus.success,
        message: 'تم تنظيف الملفات المؤقتة',
      );
    } catch (e) {
      dlog(() => '❌ خطأ في تنظيف الملفات المؤقتة: $e');
      state = state.copyWith(
        status: BackupStatus.error,
        message: 'خطأ في تنظيف الملفات المؤقتة: $e',
      );
    }
  }
}

// Provider للخدمة مع الحفاظ على حالة واحدة (Singleton)
final googleDriveBackupServiceProvider = Provider<GoogleDriveBackupService>((
  ref,
) {
  ref.keepAlive(); // المحافظة على الخدمة في الذاكرة
  return GoogleDriveBackupService();
});

final localBackupServiceProvider = Provider<LocalBackupService>((ref) {
  return LocalBackupService();
});

final fileManagementServiceProvider = Provider<FileManagementService>((ref) {
  return FileManagementService();
});

// Provider للحالة
final backupStatusProvider =
    StateNotifierProvider<BackupStatusNotifier, BackupState>((ref) {
      final driveService = ref.watch(googleDriveBackupServiceProvider);
      final localService = ref.watch(localBackupServiceProvider);
      final fileService = ref.watch(fileManagementServiceProvider);
      final appwriteSync = ref.watch(appwriteSyncManagerProvider);
      // ✅ نستخدم الـ singleton مباشرة بدل ref.watch(smartSyncManagerProvider)
      // — نفس الكائن تماماً (الـ provider يعيد SmartSyncManager.instance)
      // ويكسر حلقة الاستيراد الدائرية مع smart_sync_provider.dart.
      final smartSync = SmartSyncManager.instance;
      return BackupStatusNotifier(
        driveService,
        localService,
        fileService,
        appwriteSync,
        smartSync,
      );
    });

// Provider للنسخ المتاحة (Google Drive)
final availableBackupsProvider = Provider<List<DriveBackupFile>>((ref) {
  final state = ref.watch(backupStatusProvider);
  return state.availableBackups;
});

// Provider للنسخ المحلية
final localBackupsProvider = Provider<List<LocalBackupFile>>((ref) {
  final state = ref.watch(backupStatusProvider);
  return state.localBackups;
});

// Provider لحالة تسجيل الدخول
final googleDriveSignInStatusProvider = Provider<bool>((ref) {
  final state = ref.watch(backupStatusProvider);
  return state.isSignedIn;
});

// Provider لحالة أذونات التخزين المحلي
final storagePermissionProvider = Provider<bool>((ref) {
  final state = ref.watch(backupStatusProvider);
  return state.hasStoragePermission;
});

// Provider لآخر وقت نسخ احتياطي (Google Drive)
final lastBackupTimeProvider = Provider<DateTime?>((ref) {
  final state = ref.watch(backupStatusProvider);
  return state.lastBackupTime;
});

// Provider لآخر وقت نسخ احتياطي محلي
final lastLocalBackupTimeProvider = Provider<DateTime?>((ref) {
  final state = ref.watch(backupStatusProvider);
  return state.lastLocalBackupTime;
});

// Provider لحجم قاعدة البيانات
final databaseSizeProvider = Provider<int?>((ref) {
  final state = ref.watch(backupStatusProvider);
  return state.databaseSizeBytes;
});

// Provider لمعلومات مجلد النسخ المحلي
final backupFolderInfoProvider = Provider<Map<String, dynamic>?>((ref) {
  final state = ref.watch(backupStatusProvider);
  return state.backupFolderInfo;
});

// Provider لإعدادات النسخ التلقائي
final autoBackupSettingsProvider = Provider<AutoBackupSettings>((ref) {
  final state = ref.watch(backupStatusProvider);
  return state.autoSettings;
});

// Providers جديدة للإحصائيات والتحليل
final totalBackupsCountProvider = Provider<int>((ref) {
  final driveBackups = ref.watch(availableBackupsProvider);
  final localBackups = ref.watch(localBackupsProvider);
  return driveBackups.length + localBackups.length;
});

final hasAnyBackupsProvider = Provider<bool>((ref) {
  return ref.watch(totalBackupsCountProvider) > 0;
});

final backupStatusSummaryProvider = Provider<String>((ref) {
  final state = ref.watch(backupStatusProvider);
  final driveCount = state.availableBackups.length;
  final localCount = state.localBackups.length;

  if (driveCount == 0 && localCount == 0) {
    return 'لا توجد نسخ احتياطية';
  } else if (driveCount > 0 && localCount > 0) {
    return '$driveCount سحابي • $localCount محلي';
  } else if (driveCount > 0) {
    return '$driveCount نسخة سحابية';
  } else {
    return '$localCount نسخة محلية';
  }
});

final googleDriveLoggerProvider = ChangeNotifierProvider<GoogleDriveLogger>((
  ref,
) {
  final logger = GoogleDriveLogger();
  ref.onDispose(logger.dispose);
  return logger;
});

final googleDriveLogStatsProvider = Provider<Map<String, int>>((ref) {
  final logger = ref.watch(googleDriveLoggerProvider);
  return logger.getStatistics();
});

final googleDriveLogsProvider = Provider<List<LogEntry>>((ref) {
  final logger = ref.watch(googleDriveLoggerProvider);
  return logger.getLogs();
});
