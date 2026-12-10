import 'dart:convert';
import 'dart:developer' as developer;
import 'dart:io';

import 'package:device_info_plus/device_info_plus.dart';
import 'package:file_picker/file_picker.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:share_plus/share_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite/sqflite.dart';

import '../providers/repository_providers.dart';
import '../utils/app_logger.dart';
import '../utils/debug_log.dart';
import '../utils/json_isolate.dart';
import 'backup_serializers.dart';
import 'adapters/adapter_registry.dart';
import 'adapters/source.dart';
import 'google_drive_backup_service.dart';
import 'local_db.dart';
import 'sqlite_backup_restore.dart';
import 'sync_locks.dart';
import 'sync_core/financial_link_relink_service.dart';

export 'google_drive_backup_service.dart' show BackupFormat;

class LocalBackupFile {
  LocalBackupFile({
    required this.fileName,
    required this.filePath,
    required this.createdTime,
    required this.sizeBytes,
    this.metadata,
    this.format = BackupFormat.json,
  });

  factory LocalBackupFile.fromFile(
    File file, {
    BackupMetadata? metadata,
    BackupFormat format = BackupFormat.json,
  }) {
    final stat = file.statSync();
    return LocalBackupFile(
      fileName: file.path.split('/').last,
      filePath: file.path,
      createdTime: stat.modified,
      sizeBytes: stat.size,
      metadata: metadata,
      format: format,
    );
  }
  final String fileName;
  final String filePath;
  final DateTime createdTime;
  final int sizeBytes;
  final BackupMetadata? metadata;
  final BackupFormat format;
}

class LocalBackupService {
  static const String _backupFolderName = 'MarinaHotelBackups';
  static const String _backupFilePrefix = 'marina_hotel_backup_';
  static const String _prefsLastLocalBackupKey = 'last_local_backup_timestamp';
  static const String _prefsAutoLocalBackupKey = 'auto_local_backup_enabled';
  static const String _prefsAutoLocalBackupFrequencyKey =
      'auto_local_backup_frequency';
  static const String _prefsLocalBackupPathKey = 'local_backup_path';
  static const String _prefsBackupFormatKey = 'local_backup_format';
  static const String _backupFilePrefixImported = 'imported_backup_';

  Directory? _backupDirectory;

  /// التحقق من الأذونات المطلوبة
  ///
  /// ✅ FIX: عند رفض MANAGE_EXTERNAL_STORAGE، لا نُفشل сразу بل نُعيّن
  /// مجلد تخزين بديل (app-private) حتى تبقى وظائف النسخ تعمل.
  Future<bool> checkPermissions() async {
    try {
      if (Platform.isAndroid) {
        final deviceInfo = DeviceInfoPlugin();
        final androidInfo = await deviceInfo.androidInfo;

        // Android 11+ يحتاج MANAGE_EXTERNAL_STORAGE للوصول الكامل
        if (androidInfo.version.sdkInt >= 30) {
          final granted = await Permission.manageExternalStorage
              .request()
              .isGranted;
          if (granted) {
            dlog('✅ MANAGE_EXTERNAL_STORAGE granted');
            return true;
          }
          // ✅ الإذن مرفوض — نستخدم مجلد app-private كبديل
          // لضمان عمل النسخ الاحتياطي حتى بدون صلاحية التخزين الخارجي.
          dlog(
            '⚠️ MANAGE_EXTERNAL_STORAGE denied — '
            'falling back to app-private backup directory',
          );
          _backupDirectory ??= await getApplicationDocumentsDirectory();
          return true;
        }
        // Android < 11
        final storagePermission = await Permission.storage.request();
        return storagePermission.isGranted;
      }
      return true; // على iOS أو منصات أخرى
    } catch (e) {
      dlog(() => '❌ خطأ في التحقق من الأذونات: $e');
      return false;
    }
  }

  /// الحصول على مجلد النسخ الاحتياطي المحلي
  ///
  /// ✅ FIX: عند فشل الوصول للمجلد الخارجي (أذونات مرفوضة مثلاً)،
  /// ننتقل تلقائياً إلى مجلد app-private الخاص بالتطبيق.
  Future<Directory> getBackupDirectory() async {
    if (_backupDirectory != null && _backupDirectory!.existsSync()) {
      return _backupDirectory!;
    }

    try {
      Directory selectedDir;

      if (Platform.isAndroid) {
        final externalDir = Directory(
          '/storage/emulated/0/Documents/$_backupFolderName',
        );
        try {
          if (!externalDir.existsSync()) {
            await externalDir.create(recursive: true);
          }
          selectedDir = externalDir;
          dlog(() => '✅ مجلد النسخ الاحتياطي الخارجي: ${selectedDir.path}');
        } catch (e) {
          // ✅ فشل الوصول للتخزين الخارجي — نستخدم app-private كبديل
          dlog(
            () =>
                '⚠️ فشل الوصول للتخزين الخارجي ($e) — '
                'الانتقال إلى مجلد التطبيق',
          );
          selectedDir = await getApplicationDocumentsDirectory();
        }
      } else {
        selectedDir = await getApplicationDocumentsDirectory();
      }

      if (!selectedDir.existsSync()) {
        await selectedDir.create(recursive: true);
      }

      _backupDirectory = selectedDir;

      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_prefsLocalBackupPathKey, _backupDirectory!.path);

      return _backupDirectory!;
    } catch (e) {
      dlog(() => '❌ خطأ في إنشاء مجلد النسخ الاحتياطي: $e');
      // ✅终极 fallback: استخدام directoriy المؤقت
      _backupDirectory = Directory.systemTemp.createTempSync('marina_backup_');
      dlog(() => '⚠️ استخدام مجلد مؤقت: ${_backupDirectory!.path}');
      return _backupDirectory!;
    }
  }

  /// إنشاء نسخة احتياطية محلية
  ///
  /// الافتراضي JSON لأنه التنسيق الوحيد المقبول للاستعادة الآمنة.
  /// يمكن تصدير SQLite كلقطة محلية، لكن استبدال القاعدة الحية به معطّل.
  Future<String> createLocalBackup({
    BackupFormat format = BackupFormat.json,
  }) async {
    try {
      dlog(() => '🔄 بدء إنشاء نسخة احتياطية محلية (${format.name})...');

      final hasPermission = await checkPermissions();
      if (!hasPermission) {
        throw Exception('لا توجد أذونات للوصول للتخزين المحلي');
      }

      final backupDir = await getBackupDirectory();
      final db = getDatabase();
      final timestamp = DateTime.now();
      final baseName =
          '$_backupFilePrefix${timestamp.toIso8601String().split('T')[0]}_${timestamp.millisecondsSinceEpoch}';
      final deviceLabel = Platform.isAndroid ? 'Android Local' : 'iOS Local';

      if (format == BackupFormat.json) {
        final roomsData = await db.select(db.rooms).get();
        final bookingsData = await db.select(db.bookings).get();
        final bookingNotesData = await db.select(db.bookingNotes).get();
        final employeesData = await db.select(db.employees).get();
        final expensesData = await db.select(db.expenses).get();
        final cashTransactionsData = await db.select(db.cashTransactions).get();
        final paymentsData = await db.select(db.payments).get();
        final syncStateData = await db.select(db.syncState).get();
        final debtsData = await db.select(db.debts).get();
        final bookingNightsData = await db.select(db.bookingNights).get();
        final ledgerData = await db.select(db.hotelDayLedger).get();
        final shiftNotesData = await db.select(db.shiftNotes).get();
        final salaryCyclesData = await db.select(db.salaryCycles).get();
        final salaryPaymentsData = await db.select(db.salaryPayments).get();
        final priceAdjustmentsData = await db.select(db.priceAdjustments).get();
        final bookingPriceAdjData = await db
            .select(db.bookingPriceAdjustments)
            .get();
        final auditLogsData = await db.select(db.auditLogs).get();
        final paymentVoidsData = await db.select(db.paymentVoids).get();
        final guestInfosData = await db.select(db.guestInfos).get();
        final salaryWithdrawalsData = await db
            .select(db.salaryWithdrawals)
            .get();
        final salaryCarryOverLogsData = await db
            .select(db.salaryCarryOverLogs)
            .get();
        final inventoryItemsData = await db.select(db.inventoryItems).get();
        final inventoryTransactionsData = await db
            .select(db.inventoryTransactions)
            .get();
        final blacklistData = await db.select(db.blacklist).get();

        final tableData = BackupTableData(
          roomsData: roomsData,
          bookingsData: bookingsData,
          bookingNotesData: bookingNotesData,
          bookingNightsData: bookingNightsData,
          ledgerData: ledgerData,
          shiftNotesData: shiftNotesData,
          employeesData: employeesData,
          expensesData: expensesData,
          cashTransactionsData: cashTransactionsData,
          paymentsData: paymentsData,
          debtsData: debtsData,
          salaryCyclesData: salaryCyclesData,
          salaryPaymentsData: salaryPaymentsData,
          priceAdjustmentsData: priceAdjustmentsData,
          bookingPriceAdjData: bookingPriceAdjData,
          auditLogsData: auditLogsData,
          paymentVoidsData: paymentVoidsData,
          guestInfosData: guestInfosData,
          salaryWithdrawalsData: salaryWithdrawalsData,
          salaryCarryOverLogsData: salaryCarryOverLogsData,
          inventoryItemsData: inventoryItemsData,
          inventoryTransactionsData: inventoryTransactionsData,
          blacklistData: blacklistData,
        );

        final totalRecords = tableData.totalRecords;

        final metadata = BackupMetadata(
          appVersion: '1.2.0+3',
          databaseVersion: db.schemaVersion,
          backupTimestamp: timestamp,
          totalRecords: totalRecords,
          deviceInfo: deviceLabel,
        );

        final backupData = tableData.toBackupDataMap(
          metadata: metadata.toJson(),
          syncStateData: syncStateData.isNotEmpty
              ? syncStateData.first.toJson()
              : <String, dynamic>{},
        );
        final backupMetadata = Map<String, dynamic>.from(
          backupData['metadata'] as Map,
        );
        backupMetadata['data_hash'] =
            GoogleDriveBackupService.computeBackupChecksum(backupData);
        backupData['metadata'] = backupMetadata;

        final filePath = '${backupDir.path}/$baseName.json.gz';
        final file = File(filePath);

        // JSON مضغوط بدون مسافات + gzip level 6
        final jsonBytes = utf8.encode(jsonEncode(backupData));
        final compressedBytes = GZipCodec().encode(jsonBytes);
        await file.writeAsBytes(compressedBytes);

        dlog(
          () =>
              '✅ نسخة محلية مضغوطة: '
              '${(jsonBytes.length / 1024).toStringAsFixed(1)} KB → '
              '${(compressedBytes.length / 1024).toStringAsFixed(1)} KB',
        );

        final prefs = await SharedPreferences.getInstance();
        await prefs.setString(
          _prefsLastLocalBackupKey,
          timestamp.toIso8601String(),
        );

        dlog(() => '✅ تم إنشاء النسخة الاحتياطية المحلية (JSON): $filePath');
        dlog(() => '📊 السجلات المحفوظة: $totalRecords');
        // ✅ Pre-existing fix: استخدام lengthSync() بدلاً من await داخل lambda
        dlog(() => '📁 حجم الملف: ${file.lengthSync()} بايت');

        return filePath;
      }

      if (format == BackupFormat.sqlite) {
        final counts = await _collectRecordCounts(db);
        final totalRecords = counts.values.fold<int>(
          0,
          (prev, element) => prev + element,
        );
        final metadata = BackupMetadata(
          appVersion: '1.2.0+3',
          databaseVersion: db.schemaVersion,
          backupTimestamp: timestamp,
          totalRecords: totalRecords,
          deviceInfo: deviceLabel,
          format: BackupFormat.sqlite,
        );

        final dbPath = await _getDatabaseFilePath();
        // ✅ الحفظ المحلي بصيغة .db — نسخة خام من ملف قاعدة SQLite
        final destinationPath = '${backupDir.path}/$baseName.db';

        // يجب أن تكون النسخة متسقة قبل نسخ ملف .db. لا نستمر عند
        // فشل checkpoint لأن ذلك قد ينتج نسخة تخلو من معاملات موجودة في WAL.
        final checkpoint = await db
            .customSelect('PRAGMA wal_checkpoint(TRUNCATE)')
            .getSingle();
        final checkpointBusy = checkpoint.data['busy'];
        if (checkpointBusy is num && checkpointBusy != 0) {
          throw StateError(
            'لا يمكن إنشاء نسخة SQLite متسقة أثناء وجود قارئ نشط لملف WAL',
          );
        }

        // VACUUM ليس شرطًا للسلامة ويستهلك I/O وذاكرة كبيرة، خصوصًا على
        // الأجهزة الضعيفة؛ لذلك لا نجريه ضمن مسار النسخ الاحتياطي.
        await File(dbPath).copy(destinationPath);

        // ✅ التحقق من سلامة النسخة المنتجة — يضمن أن ملف .db نسخة كاملة
        // قابلة للفتح (يرصد النسخ المبتورة بسبب انقطاع النسخ أو امتلاء
        // التخزين) بدلاً من اكتشاف التلف وقت الاستعادة.
        // عند الفشل نحذف الملف التالف فوراً حتى لا يبقى في قائمة النسخ
        // ملف "كامل الشكل" لكنه غير صالح للاستعادة.
        try {
          await SqliteBackupRestore.verifyBackupIntegrity(
            File(destinationPath),
          );
        } catch (verifyError) {
          final badFile = File(destinationPath);
          if (badFile.existsSync()) {
            await badFile.delete();
          }
          dlog(() => '❌ حُذفت نسخة تالفة بعد التحقق من سلامتها: $verifyError');
          rethrow;
        }

        final metadataFile = File(_metadataFilePath(destinationPath));
        await metadataFile.writeAsString(jsonEncode(metadata.toJson()));

        final prefs = await SharedPreferences.getInstance();
        await prefs.setString(
          _prefsLastLocalBackupKey,
          timestamp.toIso8601String(),
        );

        dlog(
          () =>
              '✅ تم إنشاء النسخة الاحتياطية المحلية (SQLite): $destinationPath',
        );
        return destinationPath;
      }

      throw UnsupportedError(
        'تنسيق النسخة الاحتياطية غير مدعوم: ${format.name}',
      );
    } catch (e) {
      dlog(() => '❌ خطأ في إنشاء النسخة الاحتياطية المحلية: $e');
      rethrow;
    }
  }

  Future<Map<String, int>> _collectRecordCounts(AppDatabase db) async {
    // ✅ عدّ كامل: نجمع كل جداول المستخدم من sqlite_master بدلاً من 7 جداول
    // فقط، حتى تعكس metadata.totalRecords حجم قاعدة البيانات بالكامل
    // (33 جدولاً في schemaVersion 65) بما يتوافق مع طبيعة نسخة .db الكاملة.
    final tables = await db
        .customSelect(
          "SELECT name FROM sqlite_master "
          "WHERE type = 'table' AND name NOT LIKE 'sqlite_%' "
          'ORDER BY name',
        )
        .get();
    final counts = <String, int>{};
    for (final table in tables) {
      final name = table.data['name'] as String;
      final row = await db
          .customSelect('SELECT COUNT(*) AS count FROM "$name"')
          .getSingle();
      final value = row.data['count'];
      counts[name] = value is int ? value : (value is num ? value.toInt() : 0);
    }
    return counts;
  }

  Future<Map<String, int>> _collectRecordCountsFromRawDb(Database db) async {
    // ✅ عدّ كامل من sqlite_master (متوافق مع _collectRecordCounts)
    final tables = await db.rawQuery(
      "SELECT name FROM sqlite_master "
      "WHERE type = 'table' AND name NOT LIKE 'sqlite_%' "
      'ORDER BY name',
    );
    final counts = <String, int>{};
    for (final row in tables) {
      final name = row['name'] as String;
      final result = await db.rawQuery('SELECT COUNT(*) AS count FROM "$name"');
      if (result.isEmpty) {
        counts[name] = 0;
        continue;
      }
      final value = result.first['count'];
      counts[name] = value is int ? value : (value is num ? value.toInt() : 0);
    }
    return counts;
  }

  Future<String> _getDatabaseFilePath() async {
    final databasesPath = await getDatabasesPath();
    return p.join(databasesPath, 'marina_hotel.db');
  }

  /// عرض قائمة النسخ الاحتياطية المحلية
  Future<List<LocalBackupFile>> listLocalBackups() async {
    try {
      final backupDir = await getBackupDirectory();

      if (!backupDir.existsSync()) {
        return [];
      }

      final files = backupDir
          .listSync()
          .where(
            (entity) =>
                entity is File &&
                (entity.path.endsWith('.json.gz') ||
                    entity.path.endsWith('.json') ||
                    entity.path.endsWith('.sqlite') ||
                    entity.path.endsWith('.db')) &&
                entity.path.contains(_backupFilePrefix),
          )
          .map((entity) => entity as File)
          .toList();

      final backupFiles = <LocalBackupFile>[];

      for (final file in files) {
        final extension = p.extension(file.path).toLowerCase();
        final format = (extension == '.sqlite' || extension == '.db')
            ? BackupFormat.sqlite
            : BackupFormat.json;
        // ignore: unused_local_variable
        final isGz = extension == '.gz';

        try {
          BackupMetadata? metadata;

          if (format == BackupFormat.json) {
            // قراءة مع دعم فك ضغط gzip
            final List<int> rawBytes = await file.readAsBytes();
            String content;
            if (rawBytes.length >= 2 &&
                rawBytes[0] == 0x1f &&
                rawBytes[1] == 0x8b) {
              content = utf8.decode(gzip.decode(rawBytes));
            } else {
              content = utf8.decode(rawBytes);
            }
            final jsonData = jsonDecode(content) as Map<String, dynamic>;
            if (jsonData.containsKey('metadata')) {
              final metadataSource = jsonData['metadata'];
              if (metadataSource is Map) {
                metadata = BackupMetadata.fromJson(
                  Map<String, dynamic>.from(metadataSource),
                );
              }
            }
          } else {
            final metadataFile = File(_metadataFilePath(file.path));
            if (metadataFile.existsSync()) {
              final metaContent = await metadataFile.readAsString();
              metadata = BackupMetadata.fromJson(
                jsonDecode(metaContent) as Map<String, dynamic>,
              );
            }
          }

          backupFiles.add(
            LocalBackupFile.fromFile(file, metadata: metadata, format: format),
          );
        } catch (e) {
          dlog(() => '⚠️ خطأ في قراءة ملف النسخة الاحتياطية ${file.path}: $e');
          backupFiles.add(LocalBackupFile.fromFile(file, format: format));
        }
      }

      // ترتيب حسب تاريخ الإنشاء (الأحدث أولاً)
      backupFiles.sort((a, b) => b.createdTime.compareTo(a.createdTime));

      dlog(() => '✅ تم جلب ${backupFiles.length} نسخة احتياطية محلية');
      return backupFiles;
    } catch (e) {
      dlog(() => '❌ خطأ في جلب قائمة النسخ الاحتياطية المحلية: $e');
      return [];
    }
  }

  String _metadataFilePath(String sqliteFilePath) =>
      p.setExtension(sqliteFilePath, '.metadata.json');

  /// استعادة من نسخة احتياطية محلية
  Future<void> restoreFromLocalBackup(String filePath) async {
    // نفس قفل push/pull في Cloudflare: الاستعادة لا تتداخل مع المزامنة.
    await SyncLocks.runMain(() async {
      try {
        dlog(() => '🔄 بدء استعادة النسخة الاحتياطية من: $filePath');

        final extension = p.extension(filePath).toLowerCase();
        if (extension == '.sqlite' || extension == '.db') {
          throw UnsupportedError(
            'استبدال قاعدة SQLite الحية معطّل لحماية البيانات. '
            'استخدم نسخة JSON المتحقّق منها.',
          );
        }

        if (extension == '.json' || extension == '.gz') {
          await _restoreFromJsonBackup(filePath);
          return;
        }

        throw UnsupportedError(
          'تنسيق النسخة الاحتياطية غير مدعوم للاستعادة: $extension',
        );
      } catch (e) {
        dlog(() => '❌ خطأ في استعادة البيانات من النسخة المحلية: $e');
        rethrow;
      }
    });
  }

  /// ✅ (وثيقة §9.1/§9.2/§8.3 — PR-6) خطوة ما بعد الاستعادة الموحدة:
  ///
  /// 1. **relink مالي** (§9.1: «بعد import، ينفذ LocalLinkResolver.relink
  ///    محلياً بلا outbox/version bump»؛ §9.2: «Full restore: يعيد اشتقاق
  ///    employeeId/relatedId/expenseId من UUID — لا يكتفي بإعادة ربط
  ///    payments/debts؛ يشمل expenses وsalary_withdrawals وsalary_cycles
  ///    وsalary_payments وsalary_carry_over_logs»).
  /// 2. **مسح checkpoints** (§8.3: «عند restore قاعدة محلية: امسح
  ///    checkpoints لإجبار pull مناسب، ولا تمسح outbox غير المرفوع»)
  ///    — يشمل جدول sync_checkpoints المخصص وجدول sync_state؛ outbox
  ///    غير المرفوع يبقى كما هو.
  Future<void> _postRestoreRelinkAndCheckpoints() async {
    // 1) مسح checkpoints — يُجبر السحب الكامل المناسب بعد الاستعادة.
    try {
      final db = getDatabase();
      await db.customStatement('DELETE FROM sync_checkpoints');
      dlog('🧹 تم مسح sync_checkpoints — السحب سيبدأ مناسباً بعد الاستعادة');
    } catch (_) {
      // الجدول المخصص قد لا يكون مُنشأً بعد على نسخة قديمة — غير حرج.
    }
    try {
      final db = getDatabase();
      await db.delete(db.syncState).go();
      dlog('🧹 تم مسح sync_state — إجبار pull مناسب بعد الاستعادة');
    } catch (e) {
      dlog(() => '⚠️ فشل مسح sync_state بعد الاستعادة: $e');
    }

    // 2) إعادة اشتقاق الأرقام المحلية من UUID — بلا outbox/version bump.
    try {
      final db = getDatabase();
      final report = await FinancialLinkRelinkService(db).relinkAll();
      dlog(() => '🔗 relink مالي بعد الاستعادة: $report');
    } catch (e) {
      // فشل relink لا يُفشل الاستعادة نفسها — الأرقام تُشتق أيضاً في
      // مسارات السحب/التشغيل، والخلل يظهر في تقرير السلامة (§11).
      dlog(() => '⚠️ فشل relink مالي بعد الاستعادة: $e');
    }
  }

  /// يمسح الجداول التي تمثل snapshot قابلاً للاستبدال أثناء استعادة JSON.
  ///
  /// لا يمسح [outbox] عمداً: فهو يحتوي تغييرات محلية قد تكون غير مرفوعة بعد
  /// ولا يجوز لعملية restore من جهاز آخر أن تفقدها. كما أن جداول حالة المزامنة
  /// تُمسح لأن checkpoints الخاصة بالجهاز المصدر لا تصلح للجهاز الحالي.
  Future<void> clearRestorableData(AppDatabase db) async {
    // Level 2 (FK→ Level 0/1)
    await db.delete(db.salaryPayments).go();
    await db.delete(db.inventoryTransactions).go();
    await db.delete(db.salaryWithdrawals).go();
    await db.delete(db.salaryCarryOverLogs).go();
    await db.delete(db.integrityViolations).go();
    await db.delete(db.bookingPriceAdjustments).go();
    await db.delete(db.bookingNights).go();
    await db.delete(db.bookingNotes).go();
    await db.delete(db.debts).go();
    await db.delete(db.payments).go();
    // Level 1
    await db.delete(db.bookings).go();
    await db.delete(db.salaryCycles).go();
    await db.delete(db.syncConflicts).go();
    // Level 0
    await db.delete(db.expenses).go();
    await db.delete(db.inventoryItems).go();
    await db.delete(db.cashTransactions).go();
    await db.delete(db.employees).go();
    await db.delete(db.rooms).go();
    await db.delete(db.hotelDayLedger).go();
    await db.delete(db.shiftNotes).go();
    await db.delete(db.priceAdjustments).go();
    await db.delete(db.paymentVoids).go();
    await db.delete(db.guestInfos).go();
    await db.delete(db.autoFixRuns).go();
    await db.delete(db.appSessions).go();
    // لا تحذف outbox: تغييرات المستخدم غير المرفوعة يجب أن تبقى.
    await db.delete(db.syncQueue).go();
    await db.delete(db.syncLog).go();
    await db.delete(db.restoreFixLog).go();
    await db.delete(db.syncState).go();
    await db.delete(db.syncRemoteMeta).go();
  }

  void _validateRecognizedBackupTables(Map<String, dynamic> backupData) {
    const recognizedTables = <String>{
      'rooms',
      'employees',
      'inventory_items',
      'inventory_transactions',
      'cash_transactions',
      'shift_notes',
      'hotel_day_ledger',
      'price_adjustments',
      'audit_logs',
      'payment_voids',
      'guest_infos',
      'bookings',
      'expenses',
      'salary_cycles',
      'booking_notes',
      'booking_nights',
      'booking_price_adjustments',
      'payments',
      'debts',
      'salary_payments',
      'salary_withdrawals',
      'salary_carry_over_logs',
      'outbox',
      'sync_state',
      'sync_remote_meta',
    };
    for (final key in recognizedTables) {
      if (!backupData.containsKey(key)) continue;
      final rows = backupData[key];
      // sync_state يُسلسل كصف Map في النسخ المحلية الحديثة، بينما قد
      // تأتي النسخ القديمة كقائمة صفوف. لا نستعيد محتواه أصلاً (نمسحه
      // لبدء مزامنة جديدة)، لكن نقبل الشكلين بعد التحقق من نوع الحاوية.
      if (key == 'sync_state' && rows is Map) continue;
      if (rows is! List || rows.any((row) => row is! Map)) {
        throw FormatException(
          'حقل النسخة الاحتياطية "$key" يجب أن يكون قائمة من الصفوف',
        );
      }
    }
  }

  Future<void> _assertSafeRestoreAdmission(
    AppDatabase db,
    SharedPreferences prefs,
  ) async {
    final pending = await db
        .customSelect(
          "SELECT COUNT(*) AS n FROM outbox "
          "WHERE source = 'local' AND delivered_to_primary = 0",
          readsFrom: {db.outbox},
        )
        .getSingle();
    final pendingCount = pending.read<int>('n');
    if (pendingCount > 0) {
      throw StateError(
        'تعذرت الاستعادة: توجد $pendingCount تغييرات محلية لم تُسلَّم. '
        'زامنها أو راجعها أولاً؛ لن تُحذف تلقائياً.',
      );
    }

    const guardedKeys = [
      'cf_pull_blocked_pending',
      'cf_pull_quarantined_records',
    ];
    for (final key in guardedKeys) {
      final raw = prefs.getString(key);
      if (raw == null || raw.trim().isEmpty || raw.trim() == '{}') continue;
      try {
        final decoded = jsonDecode(raw);
        if (decoded is Map && decoded.isEmpty) continue;
      } catch (_) {
        // حالة حجر تالفة ليست دليلاً على عدم وجود سجلات؛ نفشل بأمان.
      }
      throw StateError(
        'تعذرت الاستعادة: توجد سجلات مزامنة معلّقة أو محجورة للمراجعة. '
        'لن يحذفها الاستيراد تلقائياً.',
      );
    }
  }

  Future<void> _resetSyncCheckpointsBeforeRestore(
    SharedPreferences prefs,
  ) async {
    await prefs.setInt('cf_last_pull_cursor', 0);
    await prefs.setBool('cf_full_sync_completed', false);
    await prefs.setBool('cf_timestamp_normalization_v1_done', false);
    await prefs.setBool('cf_restore_replay_pending', true);
    await prefs.remove('cf_sync_stats_v1');
    await prefs.remove('cf_tombstone_sweep_v1_done');
    await prefs.remove('cf_tombstone_sweep_v1_cursor');
  }

  Future<void> _restoreFromJsonBackup(String filePath) async {
    final file = File(filePath);
    if (!file.existsSync()) {
      throw Exception('ملف النسخة الاحتياطية غير موجود');
    }

    // فك الضغط تلقائياً مع دعم النسخ القديمة غير المضغوطة
    final List<int> rawBytes = await file.readAsBytes();
    List<int> decodedBytes;
    if (rawBytes.length >= 2 && rawBytes[0] == 0x1f && rawBytes[1] == 0x8b) {
      decodedBytes = gzip.decode(rawBytes);
      dlog(
        () =>
            '📦 فك ضغط gzip: ${(rawBytes.length / 1024).toStringAsFixed(1)} KB → ${(decodedBytes.length / 1024).toStringAsFixed(1)} KB',
      );
    } else {
      decodedBytes = rawBytes;
    }
    final jsonString = utf8.decode(decodedBytes);
    // ✅ Performance: استخدم Isolate لـ JSON parsing للأحمال الكبيرة
    // (backup files can be 10+ MB → causes ANR on weak devices)
    final backupData = await JsonIsolate.decodeAsMap(jsonString);

    final metadataSource = backupData['metadata'];
    final BackupMetadata metadata;
    if (metadataSource is Map) {
      metadata = BackupMetadata.fromJson(
        Map<String, dynamic>.from(metadataSource),
      );
    } else {
      // ✅ توافق مع النسخ القديمة (قبل إضافة حقل metadata):
      // تحتوي على بيانات الجداول فقط بدون بيانات وصفية — نكمل بقيم
      // افتراضية بدلاً من رفض الاستعادة.
      final fileStat = await file.stat();
      metadata = BackupMetadata(
        appVersion: '',
        databaseVersion: AppDatabase().schemaVersion,
        backupTimestamp: fileStat.modified,
        totalRecords: 0,
        deviceInfo: 'legacy-backup',
        format: BackupFormat.json,
      );
      dlog(
        '⚠️ النسخة الاحتياطية لا تحتوي على بيانات وصفية — '
        'تم الاستعادة بوضع التوافق مع النسخ القديمة',
      );
    }
    if (metadata.databaseVersion > AppDatabase().schemaVersion) {
      throw Exception(
        'إصدار قاعدة البيانات في النسخة الاحتياطية أحدث من التطبيق الحالي',
      );
    }

    if (!GoogleDriveBackupService.verifyBackupChecksum(backupData)) {
      throw StateError(
        'النسخة الاحتياطية المحلية تالفة: تجزئة البيانات غير مطابقة',
      );
    }

    dlog('🔄 بدء استعادة البيانات من نسخة JSON...');
    _validateRecognizedBackupTables(backupData);
    final db = getDatabase();
    final adapterRegistry = AdapterRegistry.instance;
    final prefs = await SharedPreferences.getInstance();

    // تعطيل FOREIGN KEYS أثناء الحذف والاستعادة بالكامل
    // (يجب أن يكون خارج transaction لأن SQLite يتجاهل PRAGMA داخل transaction)
    await db.customStatement('PRAGMA foreign_keys = OFF');
    var restoredRows = 0;
    try {
      // ✅ إصلاح حرج (audit agent-7 F.4 + engineer recommendation):
      // لف كل عمليات الحذف والإدراج في transaction واحد لضمان atomicity.
      // إذا فشل أي جزء → rollback تلقائي → لا قاعدة بيانات ناقصة.
      await db.transaction(() async {
        await _assertSafeRestoreAdmission(db, prefs);
        // ✅ إصلاح حرج (audit agent-7, agent-10):
        // كانت الاستعادة تحذف وتُدرج فقط 8 جداول، مما يُسبب فقدان صامت
        // لـ 12 جدولاً آخر (booking_nights, shift_notes, salary_cycles, ...).
        // الآن نحذف كل الجداول الـ20 بالترتيب الصحيح (children قبل parents):
        // Level 2 (FK→ Level 0/1)
        await clearRestorableData(db);

        Future<void> insertList<T>(
          String key,
          Future<void> Function(Map<String, dynamic> json) insert,
        ) async {
          if (!backupData.containsKey(key)) {
            dlog(
              () =>
                  '⚠️ النسخة الاحتياطية لا تحتوي على الجدول "$key" — تم التخطي',
            );
            return;
          }
          final list = backupData[key] as List<dynamic>;
          for (final json in list) {
            restoredRows++;
            await insert(Map<String, dynamic>.from(json as Map));
          }
        }

        // ✅ الاستعادة بالترتيب الصحيح (parents قبل children):
        // Level 0
        await insertList<dynamic>('rooms', (json) async {
          final map = Map<String, dynamic>.from(json as Map);
          final data = Room.fromJson(map, serializer: lenientValueSerializer);
          await db.into(db.rooms).insertOnConflictUpdate(data);
        });
        await insertList<dynamic>('employees', (json) async {
          final map = Map<String, dynamic>.from(json as Map);
          final data = Employee.fromJson(
            map,
            serializer: lenientValueSerializer,
          );
          await db.into(db.employees).insertOnConflictUpdate(data);
        });
        await insertList<dynamic>('inventory_items', (json) async {
          await adapterRegistry.inventoryItems.upsertFromJson(
            Map<String, dynamic>.from(json as Map),
            src: Source.drive,
          );
        });
        await insertList<dynamic>('inventory_transactions', (json) async {
          await adapterRegistry.inventoryTransactions.upsertFromJson(
            Map<String, dynamic>.from(json as Map),
            src: Source.drive,
          );
        });
        await insertList<dynamic>('cash_transactions', (json) async {
          final map = Map<String, dynamic>.from(json as Map);
          final data = CashTransaction.fromJson(
            map,
            serializer: lenientValueSerializer,
          );
          await db.into(db.cashTransactions).insertOnConflictUpdate(data);
        });
        await insertList<dynamic>('shift_notes', (json) async {
          final map = Map<String, dynamic>.from(json as Map);
          final data = ShiftNote.fromJson(
            map,
            serializer: lenientValueSerializer,
          );
          await db.into(db.shiftNotes).insertOnConflictUpdate(data);
        });
        await insertList<dynamic>('hotel_day_ledger', (json) async {
          final map = Map<String, dynamic>.from(json as Map);
          final data = HotelDayLedgerEntry.fromJson(
            map,
            serializer: lenientValueSerializer,
          );
          await db.into(db.hotelDayLedger).insertOnConflictUpdate(data);
        });
        await insertList<dynamic>('price_adjustments', (json) async {
          final map = Map<String, dynamic>.from(json as Map);
          final data = PriceAdjustment.fromJson(
            map,
            serializer: lenientValueSerializer,
          );
          await db.into(db.priceAdjustments).insertOnConflictUpdate(data);
        });
        await insertList<dynamic>('payment_voids', (json) async {
          final map = Map<String, dynamic>.from(json as Map);
          final data = PaymentVoid.fromJson(
            map,
            serializer: lenientValueSerializer,
          );
          await db.into(db.paymentVoids).insertOnConflictUpdate(data);
        });
        await insertList<dynamic>('guest_infos', (json) async {
          final map = Map<String, dynamic>.from(json as Map);
          final data = GuestInfo.fromJson(
            map,
            serializer: lenientValueSerializer,
          );
          await db.into(db.guestInfos).insertOnConflictUpdate(data);
        });
        // Level 1
        await insertList<dynamic>('bookings', (json) async {
          final map = Map<String, dynamic>.from(json as Map);
          final data = Booking.fromJson(
            map,
            serializer: lenientValueSerializer,
          );
          await db.into(db.bookings).insertOnConflictUpdate(data);
        });
        await insertList<dynamic>('expenses', (json) async {
          final map = Map<String, dynamic>.from(json as Map);
          final data = Expense.fromJson(
            map,
            serializer: lenientValueSerializer,
          );
          await db.into(db.expenses).insertOnConflictUpdate(data);
        });
        await insertList<dynamic>('salary_cycles', (json) async {
          final map = Map<String, dynamic>.from(json as Map);
          final data = SalaryCycle.fromJson(
            map,
            serializer: lenientValueSerializer,
          );
          await db.into(db.salaryCycles).insertOnConflictUpdate(data);
        });
        // Level 2
        await insertList<dynamic>('booking_notes', (json) async {
          final map = Map<String, dynamic>.from(json as Map);
          final data = BookingNote.fromJson(
            map,
            serializer: lenientValueSerializer,
          );
          await db.into(db.bookingNotes).insertOnConflictUpdate(data);
        });
        // ✅ (2026-11-30) الليالي تُستعاد عبر طبقة المزامنة الموحّدة لا
        // بإدراج Drift مباشر: BaseRepository يضمن (أ) وجود localUuid صالحاً
        // (ب) حل مرجع الحجز قبل الإدراج (ج) احترام قيد
        // UNIQUE(booking_local_id, hotel_day_key) بدل رمي استثناء يكسر
        // الاستعادة كاملة عند وجود ليلة مكرّرة أو معلّقة الحجز.
        await insertList<dynamic>('booking_nights', (json) async {
          await adapterRegistry.nights.upsertFromJson(
            Map<String, dynamic>.from(json as Map),
            src: Source.drive,
          );
        });
        await insertList<dynamic>('booking_price_adjustments', (json) async {
          final map = Map<String, dynamic>.from(json as Map);
          final data = BookingPriceAdjustment.fromJson(
            map,
            serializer: lenientValueSerializer,
          );
          await db
              .into(db.bookingPriceAdjustments)
              .insertOnConflictUpdate(data);
        });
        await insertList<dynamic>('payments', (json) async {
          final map = Map<String, dynamic>.from(json as Map);
          final data = Payment.fromJson(
            map,
            serializer: lenientValueSerializer,
          );
          await db.into(db.payments).insertOnConflictUpdate(data);
        });
        await insertList<dynamic>('debts', (json) async {
          final map = Map<String, dynamic>.from(json as Map);
          final data = Debt.fromJson(map, serializer: lenientValueSerializer);
          await db.into(db.debts).insertOnConflictUpdate(data);
        });
        await insertList<dynamic>('salary_payments', (json) async {
          final map = Map<String, dynamic>.from(json as Map);
          final data = SalaryPayment.fromJson(
            map,
            serializer: lenientValueSerializer,
          );
          await db.into(db.salaryPayments).insertOnConflictUpdate(data);
        });
        await insertList<dynamic>('salary_withdrawals', (json) async {
          final map = Map<String, dynamic>.from(json as Map);
          final data = SalaryWithdrawal.fromJson(
            map,
            serializer: lenientValueSerializer,
          );
          await db.into(db.salaryWithdrawals).insertOnConflictUpdate(data);
        });
        await insertList<dynamic>('salary_carry_over_logs', (json) async {
          final map = Map<String, dynamic>.from(json as Map);
          final data = SalaryCarryOverLog.fromJson(
            map,
            serializer: lenientValueSerializer,
          );
          await db.into(db.salaryCarryOverLogs).insertOnConflictUpdate(data);
        });

        // BUG-3 FIX: Don't restore sync_state - let new device sync from scratch
        // sync_state contains lastPullTs/deviceId from source device
        if (backupData.containsKey('sync_state')) {
          await db.delete(db.syncState).go();
          dlog('🔄 تم مسح sync_state — الجهاز الجديد سيبدأ مزامنة كاملة');
        }
      }); // ✅ نهاية transaction — atomic: إما كل العمليات تنجح أو تفشل معاً

      // لا نمسح تفضيلات المزامنة داخل transaction: Drift يمكنه التراجع عن
      // قاعدة البيانات لكنه لا يتراجع عن SharedPreferences. نعيد ضبطها فقط
      // بعد نجاح commit، ثم ننظّف checkpoints ونعيد الربط المالي.
      await _resetSyncCheckpointsBeforeRestore(prefs);
      await _postRestoreRelinkAndCheckpoints();

      dlog(
        () =>
            '✅ تم استعادة '
            '${metadata.totalRecords > 0 ? metadata.totalRecords : restoredRows} '
            'سجل بنجاح من نسخة JSON '
            '(جداول الأعمال، مع حفظ outbox وسجل التدقيق) — atomic transaction',
      );
    } finally {
      // إعادة تشغيل FOREIGN KEYS بعد الانتهاء من الاستعادة بالكامل
      await db.customStatement('PRAGMA foreign_keys = ON');
      dlog('🔓 تم إعادة تشغيل FOREIGN KEYS');

      // ✅ تحقق من سلامة المفاتيح الأجنبية بعد إعادة التفعيل
      try {
        final violations = await db
            .customSelect(
              'PRAGMA foreign_key_check',
              readsFrom: Set.unmodifiable({}),
            )
            .get();
        if (violations.isNotEmpty) {
          developer.log(
            '⚠️ FK violations after sync: ${violations.length} rows',
            name: 'SyncSafety',
          );
        }
      } catch (_) {}
    }
  }

  // ✅ تمت إزالة _deleteSidecarFiles (2026-06-28) — غير مستخدم بعد
  // التحويل إلى SqliteBackupRestore.restoreDatabase الذي يتعامل مع
  // الملفات المساعدة (-wal, -shm) داخلياً.

  /// مشاركة نسخة احتياطية
  Future<void> shareBackup(String filePath) async {
    try {
      final file = File(filePath);
      if (!file.existsSync()) {
        throw Exception('ملف النسخة الاحتياطية غير موجود');
      }

      final fileName = filePath.split('/').last;

      await Share.shareXFiles(
        [XFile(filePath)],
        subject: 'نسخة احتياطية - تطبيق مارينا هوتيل',
        text:
            'نسخة احتياطية من بيانات تطبيق مارينا هوتيل\nاسم الملف: $fileName',
      );

      dlog(() => '✅ تم مشاركة النسخة الاحتياطية: $fileName');
    } catch (e) {
      dlog(() => '❌ خطأ في مشاركة النسخة الاحتياطية: $e');
      rethrow;
    }
  }

  /// استيراد نسخة احتياطية من ملف خارجي
  Future<String> importBackupFromFile() async {
    try {
      dlog('🔄 بدء استيراد نسخة احتياطية من ملف خارجي...');

      final result = await FilePicker.platform.pickFiles(
        type: FileType.custom,
        allowedExtensions: ['json', 'sqlite', 'db', 'gz'],
      );

      if (result == null || result.files.isEmpty) {
        throw Exception('لم يتم اختيار ملف');
      }

      final pickedFile = result.files.first;
      final pickedPath = pickedFile.path;
      if (pickedPath == null) {
        throw Exception('مسار الملف غير صحيح');
      }

      final extension = p.extension(pickedPath).toLowerCase();
      final sourceFile = File(pickedPath);
      final backupDir = await getBackupDirectory();
      final timestamp = DateTime.now().millisecondsSinceEpoch;
      final baseName = '$_backupFilePrefixImported$timestamp';

      if (extension == '.json' || extension == '.gz') {
        // فك الضغط تلقائياً إن كان مضغوطاً
        final rawBytes = await sourceFile.readAsBytes();
        String content;
        List<int> copyBytes;
        if (rawBytes.length >= 2 &&
            rawBytes[0] == 0x1f &&
            rawBytes[1] == 0x8b) {
          copyBytes = rawBytes;
          content = utf8.decode(gzip.decode(rawBytes));
        } else {
          copyBytes = rawBytes;
          content = utf8.decode(rawBytes);
        }
        final jsonData = jsonDecode(content) as Map<String, dynamic>;
        if (!jsonData.containsKey('metadata')) {
          // ✅ توافق مع النسخ القديمة: تُستورد وتُستعاد بوضع التوافق
          dlog(
            '⚠️ الملف المختار بدون بيانات وصفية (نسخة قديمة) — '
            'سيتم استيراده بوضع التوافق',
          );
        }
        if (!GoogleDriveBackupService.verifyBackupChecksum(jsonData)) {
          throw StateError('الملف المختار تالف: تجزئة البيانات غير مطابقة');
        }

        final ext = extension == '.gz' ? '.json.gz' : '.json';
        final newFilePath = '${backupDir.path}/$baseName$ext';
        await File(newFilePath).writeAsBytes(copyBytes);
        dlog(() => '✅ تم استيراد النسخة الاحتياطية (JSON): $newFilePath');
        return newFilePath;
      }

      if (extension == '.sqlite' || extension == '.db') {
        final newFilePath = '${backupDir.path}/$baseName$extension';
        await sourceFile.copy(newFilePath);

        Database? tempDb;
        try {
          tempDb = await openDatabase(newFilePath, readOnly: true);
          final pragma = await tempDb.rawQuery('PRAGMA user_version;');
          final rawVersion = pragma.isNotEmpty ? pragma.first.values.first : 0;
          final dbVersion = rawVersion is int
              ? rawVersion
              : rawVersion is num
              ? rawVersion.toInt()
              : 0;

          if (dbVersion > AppDatabase().schemaVersion) {
            throw Exception(
              'إصدار قاعدة البيانات في النسخة الاحتياطية أحدث من التطبيق الحالي',
            );
          }

          final counts = await _collectRecordCountsFromRawDb(tempDb);
          final totalRecords = counts.values.fold<int>(
            0,
            (prev, element) => prev + element,
          );
          final metadata = BackupMetadata(
            appVersion: '1.2.0+3',
            databaseVersion: dbVersion,
            backupTimestamp: DateTime.now(),
            totalRecords: totalRecords,
            deviceInfo: 'Imported Local',
            format: BackupFormat.sqlite,
          );

          final metadataFile = File(_metadataFilePath(newFilePath));
          await metadataFile.writeAsString(jsonEncode(metadata.toJson()));
          dlog(() => '✅ تم استيراد النسخة الاحتياطية (SQLite): $newFilePath');
          return newFilePath;
        } catch (e) {
          try {
            await File(newFilePath).delete();
          } catch (e, st) {
            // تجاهل مقصود — تنظيف أفضل جهد
            AppLogger.warning(
              'فشل حذف ملف مؤقت أثناء الاستعادة',
              tag: 'BACKUP',
              error: e,
              stackTrace: st,
            );
          }
          rethrow;
        } finally {
          await tempDb?.close();
        }
      }

      throw UnsupportedError('تنسيق الملف غير مدعوم للاستيراد: $extension');
    } catch (e) {
      dlog(() => '❌ خطأ في استيراد النسخة الاحتياطية: $e');
      rethrow;
    }
  }

  /// حذف نسخة احتياطية محلية
  Future<void> deleteLocalBackup(String filePath) async {
    try {
      final file = File(filePath);
      if (file.existsSync()) {
        await file.delete();
        dlog(() => '✅ تم حذف النسخة الاحتياطية: $filePath');
      }
      // ✅ إصلاح: حذف ملف .metadata.json المرافق لنسخ SQLite
      // نسخ SQLite تُخزَّن مع ملف .metadata.json بجانبها (انظر _metadataFilePath).
      // بدون هذا، تتراكم ملفات metadata يتيمة على القرص بعد حذف النسخة الأصلية.
      final metadataPath = _metadataFilePath(filePath);
      final metadataFile = File(metadataPath);
      if (metadataFile.existsSync()) {
        await metadataFile.delete();
        dlog(() => '🧹 تم حذف ملف metadata المرافق: $metadataPath');
      }
    } catch (e) {
      dlog(() => '❌ خطأ في حذف النسخة الاحتياطية: $e');
      rethrow;
    }
  }

  /// تصدير نسخة احتياطية إلى مجلد Downloads
  Future<String> exportToDownloads() async {
    try {
      dlog('🔄 تصدير نسخة احتياطية إلى مجلد Downloads...');

      // إنشاء النسخة الاحتياطية بالصّيغة المفضلة أولاً، ثم استخدام المسار
      // العائد مباشرةً بدلاً من الاعتماد على ترتيب ملفات المجلد.
      final preferredFormat = await getPreferredBackupFormat();
      final backupPath = await createLocalBackup(format: preferredFormat);

      // محاولة الحصول على مجلد Downloads
      Directory? downloadsDir;

      if (Platform.isAndroid) {
        // محاولة الوصول لـ Downloads directory
        final externalDirs = await getExternalStorageDirectories(
          type: StorageDirectory.downloads,
        );
        if (externalDirs != null && externalDirs.isNotEmpty) {
          downloadsDir = externalDirs.first;
        } else {
          // fallback إلى external storage
          final externalStorage = await getExternalStorageDirectories();
          if (externalStorage != null && externalStorage.isNotEmpty) {
            downloadsDir = Directory(
              '${externalStorage.first.parent.parent.parent.parent.path}/Download',
            );
          }
        }
      }

      downloadsDir ??= await getBackupDirectory();

      // نسخ الملف مع الحفاظ على امتداده الحقيقي (.json.gz أو .db).
      final sourceFile = File(backupPath);
      if (!sourceFile.existsSync()) {
        throw Exception('تعذر العثور على النسخة التي تم إنشاؤها');
      }
      final timestamp = DateTime.now();
      final sourceExtension = p.extension(sourceFile.path).toLowerCase();
      final exportFileName =
          'marina_hotel_export_${timestamp.toIso8601String().split('T')[0]}$sourceExtension';
      final exportPath = p.join(downloadsDir.path, exportFileName);

      await sourceFile.copy(exportPath);

      dlog(() => '✅ تم تصدير النسخة الاحتياطية إلى: $exportPath');
      return exportPath;
    } catch (e) {
      dlog(() => '❌ خطأ في تصدير النسخة الاحتياطية: $e');
      rethrow;
    }
  }

  /// إعدادات النسخ التلقائي المحلي
  Future<void> setAutoLocalBackupEnabled(bool enabled) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_prefsAutoLocalBackupKey, enabled);
  }

  Future<bool> isAutoLocalBackupEnabled() async {
    final prefs = await SharedPreferences.getInstance();
    if (!prefs.containsKey(_prefsAutoLocalBackupKey)) {
      await prefs.setBool(_prefsAutoLocalBackupKey, true);
      return true;
    }
    return prefs.getBool(_prefsAutoLocalBackupKey) ?? true;
  }

  Future<void> setPreferredBackupFormat(BackupFormat format) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_prefsBackupFormatKey, format.name);
  }

  Future<BackupFormat> getPreferredBackupFormat() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_prefsBackupFormatKey);
    // الافتراضي JSON — الصيغة الوحيدة المقبولة للاستعادة والتحقق.
    return BackupFormat.values.firstWhere(
      (format) => format.name == raw,
      orElse: () => BackupFormat.json,
    );
  }

  Future<void> setAutoLocalBackupFrequency(String frequency) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_prefsAutoLocalBackupFrequencyKey, frequency);
  }

  Future<String> getAutoLocalBackupFrequency() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(_prefsAutoLocalBackupFrequencyKey) ?? 'daily';
  }

  /// الحصول على وقت آخر نسخة احتياطية محلية
  Future<DateTime?> getLastLocalBackupTime() async {
    final prefs = await SharedPreferences.getInstance();
    final timeString = prefs.getString(_prefsLastLocalBackupKey);
    return timeString != null ? DateTime.parse(timeString) : null;
  }

  /// تنظيف النسخ القديمة (الاحتفاظ بآخر 10 نسخ فقط)
  Future<void> cleanOldBackups({int keepCount = 10}) async {
    try {
      final backups = await listLocalBackups();

      if (backups.length <= keepCount) {
        return; // لا حاجة للتنظيف
      }

      // ترتيب حسب التاريخ (الأحدث أولاً) وحذف القديم
      backups.sort((a, b) => b.createdTime.compareTo(a.createdTime));

      final backupsToDelete = backups.skip(keepCount).toList();

      for (final backup in backupsToDelete) {
        await deleteLocalBackup(backup.filePath);
      }

      dlog(() => '✅ تم تنظيف ${backupsToDelete.length} نسخة احتياطية قديمة');
    } catch (e) {
      dlog(() => '❌ خطأ في تنظيف النسخ القديمة: $e');
    }
  }

  /// تقدير حجم جميع النسخ المحلية
  Future<int> getTotalBackupsSize() async {
    try {
      final backups = await listLocalBackups();
      return backups.fold<int>(0, (total, backup) => total + backup.sizeBytes);
    } catch (e) {
      dlog(() => '❌ خطأ في حساب حجم النسخ: $e');
      return 0;
    }
  }

  /// الحصول على معلومات مجلد النسخ الاحتياطي
  Future<Map<String, dynamic>> getBackupFolderInfo() async {
    try {
      final backupDir = await getBackupDirectory();
      final backups = await listLocalBackups();
      final totalSize = await getTotalBackupsSize();

      return {
        'path': backupDir.path,
        'exists': backupDir.existsSync(),
        'backups_count': backups.length,
        'total_size_bytes': totalSize,
        'total_size_mb': (totalSize / (1024 * 1024)).toStringAsFixed(2),
      };
    } catch (e) {
      dlog(() => '❌ خطأ في الحصول على معلومات مجلد النسخ: $e');
      return {};
    }
  }
}
