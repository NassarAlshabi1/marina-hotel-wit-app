import 'dart:convert';
import 'dart:io';

import 'package:intl/intl.dart';
import 'package:path_provider/path_provider.dart';

import 'cloudflare_app_config.dart';
import 'cloudflare_config_manager.dart';
import 'cloudflare_sdk_compat.dart';
import 'cloudflare_service.dart';

class AppwriteBackupResult {
  const AppwriteBackupResult({
    required this.file,
    required this.counts,
    required this.totalRecords,
    required this.timestamp,
  });
  final File file;
  final Map<String, int> counts;
  final int totalRecords;
  final DateTime timestamp;
}

class CloudflareBackupService {
  CloudflareBackupService({CloudflareService? appwriteService})
    : _appwriteService = appwriteService ?? CloudflareService();

  final CloudflareService _appwriteService;

  static const List<String> _defaultCollectionIds = [
    CloudflareAppConfig.roomsCollectionId,
    CloudflareAppConfig.bookingsCollectionId,
    CloudflareAppConfig.bookingNotesCollectionId,
    CloudflareAppConfig.bookingNightsCollectionId,
    CloudflareAppConfig.paymentsCollectionId,
    CloudflareAppConfig.expensesCollectionId,
    CloudflareAppConfig.cashTransactionsCollectionId,
    CloudflareAppConfig.debtsCollectionId,
    CloudflareAppConfig.employeesCollectionId,
    CloudflareAppConfig.salaryCyclesCollectionId,
    CloudflareAppConfig.salaryPaymentsCollectionId,
    // ❌ hotelDayLedgerCollectionId — جدول محلي فقط، لا يتم مزامنته
    CloudflareAppConfig.shiftNotesCollectionId,
    CloudflareAppConfig.priceAdjustmentsCollectionId,
    CloudflareAppConfig.bookingPriceAdjustmentsCollectionId,
    CloudflareAppConfig.auditLogsCollectionId,
    CloudflareAppConfig.paymentVoidsCollectionId,
    CloudflareAppConfig.devicesCollectionId,
    CloudflareAppConfig.syncLogsCollectionId,
    CloudflareAppConfig.appUsersCollectionId,
    CloudflareAppConfig.inventoryItemsCollectionId,
    CloudflareAppConfig.inventoryTransactionsCollectionId,
  ];

  Future<List<dynamic>> _listAllCollections() async {
    final allCollections = <dynamic>[];
    const limit = CloudflareAppConfig.maxPageSize;
    var offset = 0;
    var usedFallback = false;

    while (true) {
      try {
        final result = await (_appwriteService.databases as dynamic)
            .listCollections(
              databaseId: CloudflareConfigManager.databaseId,
              queries: [
                CloudflareQuery.limit(limit),
                CloudflareQuery.offset(offset),
              ],
            );
        final batch = (result as dynamic).collections as List<dynamic>? ?? [];
        if (batch.isEmpty) {
          break;
        }
        allCollections.addAll(batch);
        if (batch.length < limit) {
          break;
        }
        offset += limit;
      } catch (_) {
        usedFallback = true;
        break;
      }
    }

    if (allCollections.isEmpty && usedFallback) {
      for (final id in _defaultCollectionIds) {
        try {
          final collection = await (_appwriteService.databases as dynamic)
              .getCollection(
                databaseId: CloudflareConfigManager.databaseId,
                collectionId: id,
              );
          allCollections.add(collection);
        } catch (_) {
          allCollections.add({r'$id': id});
        }
      }
    }

    return allCollections;
  }

  Map<String, dynamic> _serializeCollection(dynamic collection) {
    if (collection is Map) {
      return Map<String, dynamic>.from(collection);
    }
    try {
      final map = (collection as dynamic).toMap();
      return Map<String, dynamic>.from(map as Map);
    } catch (_) {
      try {
        return {
          r'$id': (collection as dynamic).$id,
          'name': (collection as dynamic).name,
          'enabled': (collection as dynamic).enabled,
          'documentSecurity': (collection as dynamic).documentSecurity,
          'permissions': (collection as dynamic).permissions,
        };
      } catch (_) {
        return {'raw': collection.toString()};
      }
    }
  }

  Future<AppwriteBackupResult> exportBackup({
    String? deviceId,
    bool includeSchema = false,
    String? targetPath,
  }) async {
    await _appwriteService.initialize();

    final timestamp = DateTime.now().toUtc();
    final collections = <String, dynamic>{};
    final counts = <String, int>{};
    final schemaCollections = <Map<String, dynamic>>[];
    final collectionIds = <String>[];

    if (includeSchema) {
      final cloudCollections = await _listAllCollections();
      for (final collection in cloudCollections) {
        final id = (collection as dynamic).$id;
        if (id is String) {
          collectionIds.add(id);
        }
        schemaCollections.add(_serializeCollection(collection));
      }
    } else {
      collectionIds.addAll(_defaultCollectionIds);
    }

    for (final id in collectionIds) {
      final docs = await _appwriteService.listAllDocuments(
        collectionId: id,
        useCache: false,
      );
      collections[id] = docs
          .map((doc) => {r'$id': doc.$id, ...doc.data})
          .toList();
      counts[id] = docs.length;
    }

    final totalRecords = counts.values.fold<int>(0, (sum, v) => sum + v);

    final payload = {
      'metadata': {
        'timestamp': timestamp.toIso8601String(),
        'projectId': CloudflareConfigManager.projectId,
        'databaseId': CloudflareConfigManager.databaseId,
        'deviceId': deviceId,
        'totalRecords': totalRecords,
        'counts': counts,
        'includesSchema': includeSchema,
      },
      if (includeSchema) 'schema': {'collections': schemaCollections},
      'collections': collections,
    };

    final File file;
    if (targetPath != null && targetPath.trim().isNotEmpty) {
      // ✅ حفظ في المسار الذي يحدّده المستخدم (اختيار عبر FilePicker.saveFile)
      file = File(targetPath);
      final parent = file.parent;
      if (!parent.existsSync()) {
        await parent.create(recursive: true);
      }
    } else {
      final dir = await getApplicationDocumentsDirectory();
      final targetDir = Directory('${dir.path}/appwrite_backups');
      if (!targetDir.existsSync()) {
        await targetDir.create(recursive: true);
      }

      final prefix = includeSchema ? 'appwrite_full_backup' : 'appwrite_backup';
      final fileName =
          '${prefix}_${DateFormat('yyyyMMdd_HHmmss').format(timestamp)}.json';
      file = File('${targetDir.path}/$fileName');
    }
    await file.writeAsString(jsonEncode(payload));

    return AppwriteBackupResult(
      file: file,
      counts: counts,
      totalRecords: totalRecords,
      timestamp: timestamp,
    );
  }
}
