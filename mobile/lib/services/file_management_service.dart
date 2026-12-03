import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import 'google_drive_backup_service.dart';
import 'local_backup_service.dart';
import 'package:marina_hotel_mobile/utils/debug_log.dart';

class FileManagementService {
  static const String _exportFolderName = 'MarinaHotelExports';

  /// تصدير البيانات بتنسيقات متعددة
  Future<String> exportToCSV() async {
    try {
      dlog('📊 بدء تصدير البيانات إلى CSV...');

      // الحصول على مجلد التصدير
      final exportDir = await _getExportDirectory();

      // تصدير كل جدول إلى CSV منفصل
      final timestamp = DateTime.now();
      final folderName =
          'marina_hotel_csv_export_${timestamp.millisecondsSinceEpoch}';
      final csvFolder = Directory('${exportDir.path}/$folderName');
      await csvFolder.create(recursive: true);

      // تصدير الجداول
      await _exportTableToCSV(csvFolder, 'rooms');
      await _exportTableToCSV(csvFolder, 'bookings');
      await _exportTableToCSV(csvFolder, 'booking_notes');
      await _exportTableToCSV(csvFolder, 'employees');
      await _exportTableToCSV(csvFolder, 'expenses');
      await _exportTableToCSV(
        csvFolder,
        'cash_transactions',
        'cash_transactions',
      );
      await _exportTableToCSV(csvFolder, 'payments');

      dlog(() => '✅ تم تصدير البيانات إلى: ${csvFolder.path}');
      return csvFolder.path;
    } catch (e) {
      dlog(() => '❌ خطأ في تصدير البيانات إلى CSV: $e');
      rethrow;
    }
  }

  /// تصدير تقرير شامل بتنسيق JSON قابل للقراءة
  Future<String> exportReadableReport() async {
    try {
      dlog('📋 بدء تصدير التقرير الشامل...');

      final exportDir = await _getExportDirectory();
      final timestamp = DateTime.now();

      // إنشاء البيانات الخلاصة
      final backupService = GoogleDriveBackupService();
      final backupData = await backupService.exportDatabaseToJson();

      // إنشاء تقرير قابل للقراءة
      final report = {
        'تقرير_مارينا_هوتيل': {
          'معلومات_عامة': {
            'تاريخ_التقرير': timestamp.toIso8601String(),
            'إصدار_التطبيق': backupData['metadata']['app_version'],
            'إجمالي_السجلات': backupData['metadata']['total_records'],
          },
          'ملخص_البيانات': {
            'عدد_الغرف': (backupData['rooms'] as List).length,
            'عدد_الحجوزات': (backupData['bookings'] as List).length,
            'عدد_الموظفين': (backupData['employees'] as List).length,
            'عدد_المصروفات': (backupData['expenses'] as List).length,
            'عدد_المدفوعات': (backupData['payments'] as List).length,
            'عدد_المعاملات_النقدية':
                (backupData['cash_transactions'] as List).length,
          },
          'بيانات_مفصلة': backupData,
        },
      };

      final fileName =
          'marina_hotel_report_${timestamp.toIso8601String().split('T')[0]}.json';
      final filePath = '${exportDir.path}/$fileName';

      final file = File(filePath);
      final jsonString = const JsonEncoder.withIndent('  ').convert(report);
      await file.writeAsString(jsonString);

      dlog(() => '✅ تم إنشاء التقرير الشامل: $filePath');
      return filePath;
    } catch (e) {
      dlog(() => '❌ خطأ في إنشاء التقرير الشامل: $e');
      rethrow;
    }
  }

  /// مشاركة متعددة الملفات
  Future<void> shareMultipleFiles(
    List<String> filePaths, {
    String? customMessage,
  }) async {
    try {
      if (filePaths.isEmpty) {
        throw Exception('لا توجد ملفات للمشاركة');
      }

      final xFiles = filePaths.map(XFile.new).toList();

      await Share.shareXFiles(
        xFiles,
        subject: 'ملفات مارينا هوتيل',
        text:
            customMessage ??
            'ملفات مُصدرة من تطبيق مارينا هوتيل لإدارة الفنادق',
      );

      dlog(() => '✅ تم مشاركة ${filePaths.length} ملف');
    } catch (e) {
      dlog(() => '❌ خطأ في مشاركة الملفات: $e');
      rethrow;
    }
  }

  /// استيراد ملفات متعددة
  Future<List<String>> importMultipleFiles({
    FileType fileType = FileType.custom,
    List<String>? allowedExtensions,
  }) async {
    try {
      dlog('📁 بدء استيراد ملفات متعددة...');

      final result = await FilePicker.platform.pickFiles(
        type: fileType,
        allowedExtensions: allowedExtensions ?? ['json', 'csv'],
        allowMultiple: true,
      );

      if (result == null || result.files.isEmpty) {
        return [];
      }

      final importedPaths = <String>[];
      final importDir = await _getImportDirectory();

      for (final pickedFile in result.files) {
        if (pickedFile.path != null) {
          final sourceFile = File(pickedFile.path!);
          final targetPath = '${importDir.path}/${pickedFile.name}';

          await sourceFile.copy(targetPath);
          importedPaths.add(targetPath);
        }
      }

      dlog(() => '✅ تم استيراد ${importedPaths.length} ملف');
      return importedPaths;
    } catch (e) {
      dlog(() => '❌ خطأ في استيراد الملفات: $e');
      rethrow;
    }
  }

  /// تنظيم الملفات بحسب التاريخ
  Future<Map<String, List<String>>> organizeBackupsByDate(
    List<String> backupPaths,
  ) async {
    final organized = <String, List<String>>{};

    for (final path in backupPaths) {
      try {
        final file = File(path);
        if (!file.existsSync()) {
          continue;
        }

        final stat = await file.stat();
        final dateKey =
            '${stat.modified.year}-${stat.modified.month.toString().padLeft(2, '0')}-${stat.modified.day.toString().padLeft(2, '0')}';

        organized.putIfAbsent(dateKey, () => []).add(path);
      } catch (e) {
        dlog(() => '⚠️ خطأ في معالجة ملف $path: $e');
      }
    }

    return organized;
  }

  /// ضغط ملفات متعددة (محاكاة ZIP)
  Future<String> createArchive(
    List<String> filePaths,
    String archiveName,
  ) async {
    try {
      dlog(() => '📦 إنشاء أرشيف: $archiveName');

      final exportDir = await _getExportDirectory();
      final archiveFolder = Directory('${exportDir.path}/$archiveName');
      await archiveFolder.create(recursive: true);

      for (int i = 0; i < filePaths.length; i++) {
        final sourcePath = filePaths[i];
        final sourceFile = File(sourcePath);

        if (sourceFile.existsSync()) {
          final fileName = sourceFile.path.split('/').last;
          final targetPath = '${archiveFolder.path}/${i + 1}_$fileName';
          await sourceFile.copy(targetPath);
        }
      }

      // إنشاء ملف index للأرشيف
      final indexFile = File('${archiveFolder.path}/index.txt');
      final indexContent = filePaths
          .asMap()
          .entries
          .map((entry) => '${entry.key + 1}. ${entry.value.split('/').last}')
          .join('\n');
      await indexFile.writeAsString(
        'محتويات أرشيف مارينا هوتيل\n\n$indexContent',
      );

      dlog(() => '✅ تم إنشاء الأرشيف: ${archiveFolder.path}');
      return archiveFolder.path;
    } catch (e) {
      dlog(() => '❌ خطأ في إنشاء الأرشيف: $e');
      rethrow;
    }
  }

  /// تحليل وإحصائيات الملفات
  Future<Map<String, dynamic>> analyzeBackupFiles() async {
    try {
      final localService = LocalBackupService();
      final localBackups = await localService.listLocalBackups();

      if (localBackups.isEmpty) {
        return {
          'total_files': 0,
          'total_size_bytes': 0,
          'oldest_backup': null,
          'newest_backup': null,
          'average_size': 0,
        };
      }

      final totalSize = localBackups.fold<int>(
        0,
        (sum, backup) => sum + backup.sizeBytes,
      );
      final averageSize = totalSize / localBackups.length;

      localBackups.sort((a, b) => a.createdTime.compareTo(b.createdTime));

      return {
        'total_files': localBackups.length,
        'total_size_bytes': totalSize,
        'total_size_mb': (totalSize / (1024 * 1024)).toStringAsFixed(2),
        'oldest_backup': localBackups.first.createdTime.toIso8601String(),
        'newest_backup': localBackups.last.createdTime.toIso8601String(),
        'average_size_mb': (averageSize / (1024 * 1024)).toStringAsFixed(2),
        'files_by_month': _groupFilesByMonth(localBackups),
      };
    } catch (e) {
      dlog(() => '❌ خطأ في تحليل الملفات: $e');
      return {};
    }
  }

  Map<String, int> _groupFilesByMonth(List<LocalBackupFile> backups) {
    final byMonth = <String, int>{};

    for (final backup in backups) {
      final monthKey =
          '${backup.createdTime.year}-${backup.createdTime.month.toString().padLeft(2, '0')}';
      byMonth[monthKey] = (byMonth[monthKey] ?? 0) + 1;
    }

    return byMonth;
  }

  /// الحصول على مجلد التصدير
  Future<Directory> _getExportDirectory() async {
    Directory baseDir;

    if (Platform.isAndroid) {
      final externalDirs = await getExternalStorageDirectories();
      if (externalDirs != null && externalDirs.isNotEmpty) {
        baseDir = externalDirs.first;
      } else {
        baseDir = await getApplicationDocumentsDirectory();
      }
    } else {
      baseDir = await getApplicationDocumentsDirectory();
    }

    final exportDir = Directory('${baseDir.path}/$_exportFolderName');
    if (!exportDir.existsSync()) {
      await exportDir.create(recursive: true);
    }

    return exportDir;
  }

  /// الحصول على مجلد الاستيراد
  Future<Directory> _getImportDirectory() async {
    final baseDir = await getApplicationDocumentsDirectory();
    final importDir = Directory('${baseDir.path}/imports');

    if (!importDir.existsSync()) {
      await importDir.create(recursive: true);
    }

    return importDir;
  }

  /// تصدير جدول واحد إلى CSV
  Future<void> _exportTableToCSV(
    Directory csvFolder,
    String tableName, [
    String? tableKey,
  ]) async {
    final key = tableKey ?? tableName;
    try {
      // الحصول على البيانات من الخدمة
      final backupService = GoogleDriveBackupService();
      final backupData = await backupService.exportDatabaseToJson();

      if (!backupData.containsKey(key) || backupData[key] is! List) {
        dlog(() => '⚠️ لا توجد بيانات للجدول: $tableName');
        return;
      }

      final tableData = backupData[key] as List<dynamic>;
      if (tableData.isEmpty) {
        dlog(() => '⚠️ الجدول $tableName فارغ');
        return;
      }

      // إنشاء CSV
      final csvFile = File('${csvFolder.path}/$tableName.csv');
      final csvContent = StringBuffer();

      // إضافة العناوين
      final firstRow = tableData.first as Map<String, dynamic>;
      final headers = firstRow.keys.map(_translateColumnName).join(',');
      csvContent.writeln(headers);

      // إضافة البيانات
      for (final row in tableData) {
        final values = (row as Map<String, dynamic>).values
            .map((value) => _escapeCsvValue(value?.toString() ?? ''))
            .join(',');
        csvContent.writeln(values);
      }

      await csvFile.writeAsString(csvContent.toString());
      dlog(() => '✅ تم تصدير جدول $tableName إلى CSV');
    } catch (e) {
      dlog(() => '❌ خطأ في تصدير الجدول $tableName: $e');
    }
  }

  /// ترجمة أسماء الأعمدة للعربية
  String _translateColumnName(String columnName) {
    final translations = {
      'id': 'المعرف',
      'roomNumber': 'رقم_الغرفة',
      'type': 'النوع',
      'price': 'السعر',
      'status': 'الحالة',
      'guestName': 'اسم_الضيف',
      'guestPhone': 'هاتف_الضيف',
      'checkinDate': 'تاريخ_الوصول',
      'checkoutDate': 'تاريخ_المغادرة',
      'name': 'الاسم',
      'basicSalary': 'الراتب_الأساسي',
      'position': 'المنصب',
      'amount': 'المبلغ',
      'description': 'الوصف',
      'date': 'التاريخ',
      'paymentMethod': 'طريقة_الدفع',
      'transactionType': 'نوع_المعاملة',
      'createdAt': 'تاريخ_الإنشاء',
      'updatedAt': 'تاريخ_التحديث',
    };

    return translations[columnName] ?? columnName;
  }

  /// تنظيف قيم CSV من المحارف الخاصة
  String _escapeCsvValue(String value) {
    if (value.contains(',') || value.contains('"') || value.contains('\n')) {
      return '"${value.replaceAll('"', '""')}"';
    }
    return value;
  }

  dynamic _canonicalizeJson(dynamic value) {
    if (value is Map) {
      final keys = value.keys.map((key) => key.toString()).toList()..sort();
      return <String, dynamic>{
        for (final key in keys) key: _canonicalizeJson(value[key]),
      };
    }
    if (value is List) return value.map(_canonicalizeJson).toList();
    return value;
  }

  /// دمج نسخ متعددة — لا تعاد أرقام SQLite ولا تدمج سجلات متعارضة.
  Future<String> mergeBackupFiles(
    List<String> backupPaths,
    String mergedFileName,
  ) async {
    try {
      dlog(() => '🔗 بدء دمج ${backupPaths.length} نسخة احتياطية...');

      final mergedData = <String, List<dynamic>>{
        'rooms': [],
        'bookings': [],
        'booking_notes': [],
        'employees': [],
        'expenses': [],
        'cash_transactions': [],
        'payments': [],
      };

      BackupMetadata? latestMetadata;
      var totalRecords = 0;
      final idsByUuid = <String, Map<String, int>>{
        for (final key in mergedData.keys) key: <String, int>{},
      };
      final uuidById = <String, Map<int, String>>{
        for (final key in mergedData.keys) key: <int, String>{},
      };
      final roomUuidByNumber = <String, String>{};
      final mergeState = _MergeState(
        mergedData: mergedData,
        idsByUuid: idsByUuid,
        uuidById: uuidById,
        roomUuidByNumber: roomUuidByNumber,
      );

      for (final backupPath in backupPaths) {
        try {
          final backupData = await _readBackupFile(backupPath);
          for (final key in mergedData.keys) {
            totalRecords += _mergeTable(mergeState, key, backupData[key]);
          }
          latestMetadata = _pickLatestMetadata(
            backupData['metadata'],
            latestMetadata,
          );
        } catch (e) {
          dlog(() => '❌ رفض دمج النسخة $backupPath بسبب تعارض/خطأ: $e');
          rethrow;
        }
      }

      _validatePaymentReferences(mergeState);

      final mergedPath = await _writeMergedBackup(
        mergedData: mergedData,
        latestMetadata: latestMetadata,
        totalRecords: totalRecords,
        sourceFiles: backupPaths.length,
        mergedFileName: mergedFileName,
      );

      dlog(() => '✅ تم دمج النسخ بنجاح: $mergedPath');
      dlog(() => '📊 إجمالي السجلات المدمجة: $totalRecords');

      return mergedPath;
    } catch (e) {
      dlog(() => '❌ خطأ في دمج النسخ الاحتياطية: $e');
      rethrow;
    }
  }

  /// قراءة ملف نسخة احتياطية وفك ترميزه.
  Future<Map<String, dynamic>> _readBackupFile(String backupPath) async {
    final file = File(backupPath);
    final content = await file.readAsString();
    return jsonDecode(content) as Map<String, dynamic>;
  }

  /// دمج جدول كامل من نسخة واحدة — يُرجع عدد السجلات المضافة فعلياً.
  int _mergeTable(_MergeState state, String key, Object? tableData) {
    if (tableData is! List<dynamic>) {
      return 0;
    }
    var added = 0;
    for (final record in tableData) {
      if (_mergeRecord(state, key, record)) {
        added++;
      }
    }
    return added;
  }

  /// دمج سجل واحد — يُرجع `true` إن أُضيف سجل جديد.
  ///
  /// يرفع [StateError] عند أي تعارض لا يقبل الدمج التلقائي.
  bool _mergeRecord(_MergeState state, String key, dynamic record) {
    // تجنب التكرار باستخدام localUuid
    if (record is! Map) {
      throw StateError('Invalid $key record: expected JSON object');
    }
    final recordMap = Map<String, dynamic>.from(record);
    final uuidValue = recordMap['localUuid'];
    final idValue = recordMap['id'];
    if (uuidValue is! String || uuidValue.trim().isEmpty) {
      throw StateError('$key record has no trusted localUuid');
    }
    if (idValue is! num || idValue.toInt() != idValue) {
      throw StateError('$key/$uuidValue has no valid local SQLite id');
    }
    final uuid = uuidValue;
    final localId = idValue.toInt();

    if (key == 'rooms') {
      _registerRoomNumber(state, recordMap['roomNumber'], uuid);
    }

    final existingId = state.idsByUuid[key]![uuid];
    if (existingId != null) {
      _assertDuplicateRecordMatches(state, key, uuid, localId, recordMap);
      return false;
    }

    final idOwner = state.uuidById[key]![localId];
    if (idOwner != null && idOwner != uuid) {
      throw StateError(
        'SQLite primary-key collision in $key: id=$localId belongs to $idOwner and $uuid',
      );
    }
    state.idsByUuid[key]![uuid] = localId;
    state.uuidById[key]![localId] = uuid;
    state.mergedData[key]!.add(recordMap);
    return true;
  }

  /// تسجيل رقم الغرفة وضمان ألا يدّعيه UUID آخر.
  void _registerRoomNumber(_MergeState state, Object? roomNumber, String uuid) {
    if (roomNumber is! String || roomNumber.trim().isEmpty) {
      throw StateError('Room $uuid has no valid roomNumber');
    }
    final existingRoomUuid = state.roomUuidByNumber[roomNumber];
    if (existingRoomUuid != null && existingRoomUuid != uuid) {
      throw StateError(
        'roomNumber $roomNumber is claimed by multiple UUIDs; merge aborted',
      );
    }
    state.roomUuidByNumber[roomNumber] = uuid;
  }

  /// التحقق من تطابق نسخة مكرّرة (نفس UUID) مع النسخة المحفوظة.
  void _assertDuplicateRecordMatches(
    _MergeState state,
    String key,
    String uuid,
    int localId,
    Map<String, dynamic> recordMap,
  ) {
    final existing = state.mergedData[key]!
        .cast<Map<String, dynamic>>()
        .firstWhere((item) => item['localUuid'] == uuid);
    final sameId = state.idsByUuid[key]![uuid] == localId;
    final samePayload =
        jsonEncode(_canonicalizeJson(existing)) ==
        jsonEncode(_canonicalizeJson(recordMap));
    if (!sameId || !samePayload) {
      throw StateError(
        'Conflicting $key record for UUID $uuid; manual review required',
      );
    }
  }

  /// اختيار أحدث metadata بين الحالية والواردة.
  BackupMetadata? _pickLatestMetadata(
    Object? metadataSource,
    BackupMetadata? current,
  ) {
    if (metadataSource is! Map) {
      return current;
    }
    final metadata = BackupMetadata.fromJson(
      Map<String, dynamic>.from(metadataSource),
    );
    if (current == null ||
        metadata.backupTimestamp.isAfter(current.backupTimestamp)) {
      return metadata;
    }
    return current;
  }

  /// التأكد من أن كل دفعة مرتبطة بمعرّف حجز محلي معروف.
  void _validatePaymentReferences(_MergeState state) {
    final bookingIds = state.idsByUuid['bookings']!.values.toSet();
    for (final payment in state.mergedData['payments']!) {
      if (payment is! Map) {
        continue;
      }
      final bookingLocalId = payment['bookingLocalId'];
      if (bookingLocalId == null) {
        continue;
      }
      final isResolved =
          bookingLocalId is num && bookingIds.contains(bookingLocalId.toInt());
      if (!isResolved) {
        throw StateError(
          'Payment ${payment['localUuid']} references an unresolved local booking id; merge aborted',
        );
      }
    }
  }

  /// إنشاء ملف النسخة المدمجة وإرجاع مساره.
  Future<String> _writeMergedBackup({
    required Map<String, List<dynamic>> mergedData,
    required BackupMetadata? latestMetadata,
    required int totalRecords,
    required int sourceFiles,
    required String mergedFileName,
  }) async {
    final mergedBackup = {
      'metadata': {
        'app_version': latestMetadata?.appVersion ?? '1.2.0+3',
        'database_version': latestMetadata?.databaseVersion ?? 3,
        'backup_timestamp': DateTime.now().toIso8601String(),
        'total_records': totalRecords,
        'device_info': 'Merged Backup',
        'source_files': sourceFiles,
      },
      ...mergedData,
    };

    final exportDir = await _getExportDirectory();
    final mergedPath = '${exportDir.path}/$mergedFileName';
    final mergedFile = File(mergedPath);

    final jsonString = const JsonEncoder.withIndent('  ').convert(mergedBackup);
    await mergedFile.writeAsString(jsonString);
    return mergedPath;
  }

  /// تحويل النسخة الاحتياطية إلى تنسيق قابل للقراءة البشرية
  Future<String> convertToHumanReadable(String backupPath) async {
    try {
      final file = File(backupPath);
      final content = await file.readAsString();
      final backupData = jsonDecode(content) as Map<String, dynamic>;

      final readableContent = StringBuffer();

      // معلومات عامة
      readableContent.writeln('=== تقرير مارينا هوتيل ===\n');

      if (backupData.containsKey('metadata')) {
        final metadata = backupData['metadata'];
        readableContent.writeln('📋 معلومات النسخة الاحتياطية:');
        readableContent.writeln('   إصدار التطبيق: ${metadata['app_version']}');
        readableContent.writeln(
          '   تاريخ النسخة: ${metadata['backup_timestamp']}',
        );
        readableContent.writeln(
          '   إجمالي السجلات: ${metadata['total_records']}',
        );
        readableContent.writeln(
          '   معلومات الجهاز: ${metadata['device_info']}\n',
        );
      }

      // تفاصيل كل جدول
      final tables = {
        'rooms': '🏨 الغرف',
        'bookings': '📅 الحجوزات',
        'employees': '👥 الموظفين',
        'expenses': '💰 المصروفات',
        'payments': '💳 المدفوعات',
        'cash_transactions': '💵 المعاملات النقدية',
      };

      for (final entry in tables.entries) {
        final key = entry.key;
        final title = entry.value;

        if (backupData.containsKey(key) && backupData[key] is List) {
          final data = backupData[key] as List<dynamic>;
          readableContent.writeln('$title (${data.length} سجل):');

          if (data.isNotEmpty) {
            for (int i = 0; i < data.length && i < 5; i++) {
              final record = data[i] as Map<String, dynamic>;
              readableContent.writeln(
                '   ${i + 1}. ${_formatRecordForDisplay(record, key)}',
              );
            }

            if (data.length > 5) {
              readableContent.writeln(
                '   ... وسجلات أخرى (${data.length - 5})',
              );
            }
          }

          readableContent.writeln();
        }
      }

      // حفظ التقرير القابل للقراءة
      final exportDir = await _getExportDirectory();
      final timestamp = DateTime.now().millisecondsSinceEpoch;
      final readablePath =
          '${exportDir.path}/marina_hotel_readable_$timestamp.txt';

      final readableFile = File(readablePath);
      await readableFile.writeAsString(readableContent.toString());

      dlog(() => '✅ تم تحويل النسخة إلى تنسيق قابل للقراءة: $readablePath');
      return readablePath;
    } catch (e) {
      dlog(() => '❌ خطأ في تحويل النسخة إلى تنسيق قابل للقراءة: $e');
      rethrow;
    }
  }

  String _formatRecordForDisplay(
    Map<String, dynamic> record,
    String tableType,
  ) {
    switch (tableType) {
      case 'rooms':
        return 'غرفة ${record['roomNumber'] ?? 'N/A'} - ${record['type'] ?? 'N/A'} - ${record['price'] ?? 'N/A'}';
      case 'bookings':
        return '${record['guestName'] ?? 'N/A'} - غرفة ${record['roomNumber'] ?? 'N/A'} - ${record['checkinDate'] ?? 'N/A'}';
      case 'employees':
        return '${record['name'] ?? 'N/A'} - ${record['position'] ?? 'N/A'} - ${record['basicSalary'] ?? 'N/A'}';
      case 'expenses':
        return '${record['description'] ?? 'N/A'} - ${record['amount'] ?? 'N/A'} - ${record['date'] ?? 'N/A'}';
      case 'payments':
        return 'دفعة ${record['amount'] ?? 'N/A'} - ${record['paymentMethod'] ?? 'N/A'} - ${record['paymentDate'] ?? 'N/A'}';
      case 'cash_transactions':
        return '${record['transactionType'] ?? 'N/A'} - ${record['amount'] ?? 'N/A'} - ${record['description'] ?? 'N/A'}';
      default:
        return record.toString();
    }
  }

  /// تنظيف الملفات المؤقتة
  Future<void> cleanupTempFiles() async {
    try {
      final importDir = await _getImportDirectory();
      final exportDir = await _getExportDirectory();

      // حذف ملفات الاستيراد الأقدم من 7 أيام
      await _cleanDirectoryOlderThan(importDir, const Duration(days: 7));

      // حذف ملفات التصدير الأقدم من 3 أيام
      await _cleanDirectoryOlderThan(exportDir, const Duration(days: 3));

      dlog('✅ تم تنظيف الملفات المؤقتة');
    } catch (e) {
      dlog(() => '❌ خطأ في تنظيف الملفات المؤقتة: $e');
    }
  }

  Future<void> _cleanDirectoryOlderThan(
    Directory dir,
    Duration duration,
  ) async {
    if (!dir.existsSync()) {
      return;
    }

    final cutoffTime = DateTime.now().subtract(duration);

    final entities = dir.listSync();
    for (final entity in entities) {
      try {
        final stat = await entity.stat();
        if (stat.modified.isBefore(cutoffTime)) {
          if (entity is File) {
            await entity.delete();
          } else if (entity is Directory) {
            await entity.delete(recursive: true);
          }
        }
      } catch (e) {
        dlog(() => '⚠️ خطأ في حذف ${entity.path}: $e');
      }
    }
  }
}

/// حالة تراكمية أثناء دمج النسخ الاحتياطية.
class _MergeState {
  _MergeState({
    required this.mergedData,
    required this.idsByUuid,
    required this.uuidById,
    required this.roomUuidByNumber,
  });

  final Map<String, List<dynamic>> mergedData;
  final Map<String, Map<String, int>> idsByUuid;
  final Map<String, Map<int, String>> uuidById;
  final Map<String, String> roomUuidByNumber;
}
