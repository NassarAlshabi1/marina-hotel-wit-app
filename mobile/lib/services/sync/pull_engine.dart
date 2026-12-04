// lib/services/sync/pull_engine.dart
//
// Pull Engine — extracts pull-related logic from AppwriteSyncManager.
//
// Phase 4 Step 2: Extract PullEngine from AppwriteSyncManager.

import 'dart:async';
import 'dart:convert';
import 'dart:developer' as developer;

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../appwrite_config.dart';
import '../../appwrite_logger.dart';
import '../../appwrite_service.dart';
import '../../appwrite_sync_manager.dart';
import '../../appwrite_sync_utils.dart';
import '../../crashlytics_service.dart';
import '../../utils/debug_log.dart';
import '../../utils/id.dart';
import '../../utils/time.dart';
import '../daos/ancestor_cache_dao.dart';
import '../daos/outbox_dao.dart'
    show OutboxData, OutboxCompanion, OutboxPullPolicy;
import '../device_identity.dart';
import '../local_db.dart';
import '../sync_constants.dart';
import '../sync_enums.dart';
import '../sync_pull_scope.dart';
import 'payload_mapper.dart';
import 'package:appwrite/appwrite.dart';
import 'package:appwrite/models.dart' as models;
import 'package:drift/drift.dart' as drift;

/// Pull Engine — handles pulling remote changes from Appwrite.
class PullEngine {
  PullEngine._();
  static final PullEngine instance = PullEngine._();

  AppwriteSyncManager? _manager;

  // ── Dependencies (injected during bind) ───────────────────────────────
  AppwriteService? _appwriteService;
  AppwriteLogger? _logger;
  AppDatabase? _database;
  OutboxDao? _outboxDao;
  PayloadMapper? _payloadMapper;
  AdapterRegistry? _adapterRegistry;
  AncestorCacheDao? _ancestorCacheDao;

  // ── Pull state ────────────────────────────────────────────────────────
  int? _maxUpdatedAtInPull;
  int? _currentCheckpointTs;

  String? _deviceId;
  String? _deviceLocalUuid;

  String? get deviceId => _deviceId;
  String? get deviceLocalUuid => _deviceLocalUuid;

  void setDeviceState({String? deviceId, String? localUuid}) {
    _deviceId = deviceId ?? _deviceId;
    _deviceLocalUuid = localUuid ?? _deviceLocalUuid;
  }

  /// Initialize with the main sync manager (called during bootstrap).
  void bind(AppwriteSyncManager manager) {
    _manager = manager;
  }

  /// Inject dependencies for standalone operation (future migration).
  void injectDependencies({
    AppwriteService? appwriteService,
    AppwriteLogger? logger,
    AppDatabase? database,
    OutboxDao? outboxDao,
    PayloadMapper? payloadMapper,
    AdapterRegistry? adapterRegistry,
    AncestorCacheDao? ancestorCacheDao,
  }) {
    _appwriteService = appwriteService ?? _appwriteService;
    _logger = logger ?? _logger;
    _database = database ?? _database;
    _outboxDao = outboxDao ?? _outboxDao;
    _payloadMapper = payloadMapper ?? _payloadMapper;
    _adapterRegistry = adapterRegistry ?? _adapterRegistry;
    _ancestorCacheDao = ancestorCacheDao ?? _ancestorCacheDao;
  }

  // ── Public API ────────────────────────────────────────────────────────

  /// Pull remote changes from Appwrite.
  /// Returns true if any records were pulled, false otherwise.
  Future<bool> pullRemoteChanges() async {
    if (_manager != null) {
      return await _manager!.pullRemoteChanges();
    }
    final outcome = await _pullRemoteChangesDetailed();
    return outcome.recordsPulled > 0;
  }

  /// Pull on foreground if due (interval-based).
  Future<bool> pullOnForegroundIfDue() async {
    if (_manager != null) {
      // Delegate to manager until full migration
      return false;
    }

    try {
      final prefs = await SharedPreferences.getInstance();
      if (!(prefs.getBool('appwrite_sync_enabled') ?? true)) {
        _logger?.info(
          'Foreground Appwrite pull skipped because sync is disabled in settings',
          tag: 'SYNC',
        );
        return true;
      }
      final lastSuccessfulPullEpoch = _readLastSuccessfulPullEpoch(prefs);
      final now = DateTime.now();
      if (!isPullDue(
        lastSuccessfulPullEpoch: lastSuccessfulPullEpoch,
        now: now,
      )) {
        _logger?.info(
          'Foreground Appwrite pull skipped; last successful pull is less '
          'than one hour old',
          tag: 'SYNC',
        );
        return true;
      }

      final isOnline = await _hasNetworkConnection();
      final pendingLocalChanges = await _outboxDao?.countUndeliveredToPrimary() ?? 0;

      if (!isOnline || pendingLocalChanges > 0) {
        if (!isOnline) {
          _logger?.info('Foreground pull skipped — offline', tag: 'SYNC');
        } else {
          _logger?.info(
            'Foreground pull skipped — $pendingLocalChanges undelivered local Outbox entries',
            tag: 'SYNC',
          );
        }
        return true;
      }

      final outcome = await _pullRemoteChangesDetailed();
      if (outcome.succeeded) {
        await _saveLastSuccessfulPullTime(prefs, DateTime.now());
      }
      return outcome.succeeded;
    } catch (e, stackTrace) {
      _logger?.error(
        'Foreground pull error',
        error: e,
        stackTrace: stackTrace,
        tag: 'SYNC',
      );
      return false;
    }
  }

  /// Check if pull is due based on last successful pull time.
  static bool isPullDue({
    required int? lastSuccessfulPullEpoch,
    required DateTime now,
  }) {
    if (lastSuccessfulPullEpoch == null) return true;
    final lastSuccessfulPull = DateTime.fromMillisecondsSinceEpoch(
      lastSuccessfulPullEpoch,
    );
    return lastSuccessfulPull.isAfter(now) ||
        now.difference(lastSuccessfulPull) >= SyncConstants.foregroundPullInterval;
  }

  /// Read last successful pull epoch from preferences.
  static int? _readLastSuccessfulPullEpoch(SharedPreferences preferences) =>
      preferences.getInt(AppwriteSyncManager.lastSuccessfulPullPreferenceKey);

  /// Save last successful pull time.
  static Future<void> _saveLastSuccessfulPullTime(
    SharedPreferences preferences,
    DateTime completedAt,
  ) async {
    await preferences.setInt(
      AppwriteSyncManager.lastSuccessfulPullPreferenceKey,
      completedAt.millisecondsSinceEpoch,
    );
  }

  /// Check network connectivity.
  Future<bool> _hasNetworkConnection() async {
    try {
      final results = await Connectivity().checkConnectivity();
      return results.any((result) => result != ConnectivityResult.none);
    } catch (_) {
      return false;
    }
  }

  /// Detailed pull execution returning outcome with records pulled and failures.
  Future<PullExecutionOutcome> _pullRemoteChangesDetailed() async {
    if (_database == null || _appwriteService == null || _logger == null) {
      return const PullExecutionOutcome.skipped();
    }

    final startTime = DateTime.now();
    _maxUpdatedAtInPull = null;
    int recordsPulled = 0;
    final failedCollections = <String>[];

    try {
      final tasks = _buildPullTasks();

      for (final task in tasks) {
        if (!SyncPullScope.isDisabled(task.name)) {
          try {
            final plan = PullPlan(
              queries: _buildQueries(task.name),
              checkpointTs: _currentCheckpointTs,
            );
            final documents = await task.fetch(plan);
            final synced = await _applyPullDocumentsWithIdentityGuard(
              task.name,
              task.apply,
              documents,
            );
            recordsPulled += synced;
          } catch (e, st) {
            failedCollections.add(task.name);
            _logger?.warning(
              '⚠️ Failed to pull ${task.name}: $e',
              tag: 'SYNC',
              error: e,
              stackTrace: st,
            );
          }
        }
      }

      // Update checkpoint if successful
      if (failedCollections.isEmpty) {
        final newPullTs = _maxUpdatedAtInPull ?? Time.nowEpoch();
        await _updateLastPullTs(newPullTs);
        _logger?.info('✅ تم سحب $recordsPulled سجل من Appwrite', tag: 'SYNC');
      } else {
        _logger?.warning(
          '⚠️ ${failedCollections.length} collections فشلت: '
          '${failedCollections.join(", ")} — لن يتم تحديث lastPullTs',
          tag: 'SYNC',
        );
      }

      final outcome = PullExecutionOutcome(
        completed: true,
        recordsPulled: recordsPulled,
        failedCollections: List.unmodifiable(failedCollections),
      );

      if (outcome.succeeded) {
        final prefs = await SharedPreferences.getInstance();
        await _saveLastSuccessfulPullTime(prefs, DateTime.now());
      }

      return outcome;
    } catch (e, stackTrace) {
      _logger?.error(
        '❌ خطأ في سحب التغييرات من Appwrite',
        error: e,
        stackTrace: stackTrace,
        tag: 'SYNC',
      );
      await CrashlyticsService.instance.recordFatalSyncError(
        operation: 'pullRemoteChanges',
        error: e,
        stackTrace: stackTrace,
      );
      return const PullExecutionOutcome(completed: false);
    }
  }

  /// Build pull queries for a collection.
  List<String> _buildQueries(String collectionName) {
    // Simplified - in full migration this would build proper queries
    return [];
  }

  /// Build all pull tasks.
  List<CollectionPullTask> _buildPullTasks() {
    final tasks = <CollectionPullTask>[
      CollectionPullTask(
        name: 'rooms',
        fetch: (plan) => _appwriteService!.listRooms(
          queries: plan.queries,
          useCache: false,
        ),
        apply: _syncRooms,
      ),
      CollectionPullTask(
        name: 'employees',
        fetch: (plan) => _appwriteService!.listEmployees(
          queries: plan.queries,
          useCache: false,
        ),
        apply: (docs) async {
          final synced = await _syncEmployeesWithRetry(docs);
          try {
            await _relinkOrphanSalaryExpenses();
          } catch (e, st) {
            _logger?.warning('⚠️ _relinkOrphanSalaryExpenses failed: $e', tag: 'SYNC_RELINK');
          }
          try {
            await _retryPendingFinancialLinks();
          } catch (e, st) {
            _logger?.warning('⚠️ _retryPendingFinancialLinks failed: $e', tag: 'SYNC_PENDING');
          }
          return synced;
        },
      ),
      CollectionPullTask(
        name: 'inventory_items',
        fetch: (plan) => _appwriteService!.listDocuments(
          collectionId: AppwriteConfig.inventoryItemsCollectionId,
          queries: plan.queries,
          useCache: false,
        ),
        apply: _syncInventoryItems,
      ),
      CollectionPullTask(
        name: 'inventory_transactions',
        fetch: (plan) => _appwriteService!.listDocuments(
          collectionId: AppwriteConfig.inventoryItemsCollectionId,
          queries: plan.queries,
          useCache: false,
        ),
        apply: _syncInventoryTransactions,
      ),
      CollectionPullTask(
        name: 'bookings',
        fetch: (plan) => _appwriteService!.listBookings(
          queries: plan.queries,
          useCache: false,
        ),
        apply: (docs) async {
          final synced = await _syncBookings(docs);
          try {
            await _relinkOrphanedPayments();
            await _relinkOrphanedDebts();
          } catch (e, st) {
            _logger?.warning('⚠️ relink orphans failed: $e', tag: 'SYNC_RELINK');
          }
          try {
            await _retryPendingFinancialLinks();
          } catch (e, st) {
            _logger?.warning('⚠️ retry pending failed: $e', tag: 'SYNC_PENDING');
          }
          return synced;
        },
      ),
      CollectionPullTask(
        name: 'cash_transactions',
        fetch: (plan) => _appwriteService!.listCashTransactions(
          queries: plan.queries,
          useCache: false,
        ),
        apply: _syncCashTransactions,
      ),
      CollectionPullTask(
        name: 'expenses',
        fetch: (plan) => _appwriteService!.listExpenses(
          queries: plan.queries,
          useCache: false,
        ),
        apply: (docs) async {
          final synced = await _syncExpenses(docs);
          try {
            await _relinkMirrorExpenseIds();
          } catch (e, st) {
            _logger?.warning('⚠️ _relinkMirrorExpenseIds failed: $e', tag: 'SYNC_RELINK');
          }
          try {
            await _relinkExpenseWithdrawalUuids();
          } catch (e, st) {
            _logger?.warning('⚠️ _relinkExpenseWithdrawalUuids failed: $e', tag: 'SYNC_RELINK');
          }
          return synced;
        },
      ),
      // Additional tasks will be added in full migration
    ];

    // Apply scope filtering and identity guard
    final scoped = tasks
        .where((t) => !SyncPullScope.isDisabled(t.name))
        .toList(growable: false);

    return scoped.map((task) {
      return CollectionPullTask(
        name: task.name,
        fetch: task.fetch,
        apply: (docs) => _applyPullDocumentsWithIdentityGuard(
          task.name,
          task.apply,
          docs,
        ),
      );
    }).toList(growable: false);
  }

  /// Apply pull documents with identity guard (quarantine orphaned docs).
  Future<int> _applyPullDocumentsWithIdentityGuard(
    String entity,
    Future<int> Function(List<models.Document>) apply,
    List<models.Document> documents,
  ) async {
    if (documents.isEmpty) return 0;

    final eligible = <models.Document>[];
    var quarantined = 0;
    for (final doc in documents) {
      final rawUuid = doc.data['localUuid'];
      final localUuid = rawUuid?.toString().trim();
      if (localUuid != null && localUuid.isNotEmpty) {
        eligible.add(doc);
        continue;
      }

      final quarantinePayload = jsonEncode(<String, dynamic>{
        'remoteDocumentId': doc.$id,
        'collectionId': doc.$collectionId,
        'payload': doc.data,
      });

      if (_database != null) {
        final alreadyQuarantined = await (_database!.select(_database!.orphanQuarantine)..where(
          (row) =>
              row.entity.equals(entity) &
              row.payloadJson.equals(quarantinePayload),
        )).getSingleOrNull();

        if (alreadyQuarantined == null) {
          await _database!.into(_database!.orphanQuarantine).insert(
            OrphanQuarantineCompanion.insert(
              entity: entity,
              localUuid: const drift.Value(null),
              payloadJson: quarantinePayload,
              reason: 'missing localUuid; remote document was not applied',
              quarantinedAt: Time.nowEpoch(),
            ),
          );
          quarantined++;
        }
      }
    }

    if (quarantined > 0) {
      _logger?.warning(
        '⚠️ تم حجر $quarantined سجل(سجلات) بلا localUuid في $entity؛ '
        'استمر تطبيق بقية السجلات دون اختراع هوية',
        tag: 'SYNC_QUARANTINE',
      );
    }
    return eligible.isEmpty ? 0 : apply(eligible);
  }

  /// Extract updatedAt seconds from document and track max.
  int? _extractUpdatedAtSec(models.Document doc) {
    try {
      final updatedAtStr = doc.$updatedAt;
      if (updatedAtStr.isEmpty) return null;
      final dt = DateTime.parse(updatedAtStr);
      final sec = (dt.millisecondsSinceEpoch / 1000).round();
      final current = _maxUpdatedAtInPull;
      if (current == null || sec > current) {
        _maxUpdatedAtInPull = sec;
      }
      return sec;
    } catch (_) {
      return null;
    }
  }

  /// Update last pull timestamp.
  Future<void> _updateLastPullTs(int ts) async {
    // Implementation in full migration
  }

  // Placeholder sync methods - delegate to manager until full migration
  Future<int> _syncRooms(List<models.Document> docs) async => 0;
  Future<int> _syncEmployeesWithRetry(List<models.Document> docs) async => 0;
  Future<void> _relinkOrphanSalaryExpenses() async {}
  Future<void> _retryPendingFinancialLinks() async {}
  Future<int> _syncInventoryItems(List<models.Document> docs) async => 0;
  Future<int> _syncInventoryTransactions(List<models.Document> docs) async => 0;
  Future<int> _syncBookings(List<models.Document> docs) async => 0;
  Future<void> _relinkOrphanedPayments() async {}
  Future<void> _relinkOrphanedDebts() async {}
  Future<int> _syncCashTransactions(List<models.Document> docs) async => 0;
  Future<int> _syncExpenses(List<models.Document> docs) async => 0;
  Future<void> _relinkMirrorExpenseIds() async {}
  Future<void> _relinkExpenseWithdrawalUuids() async {}
}

/// Internal pull task definition.
class CollectionPullTask {
  const CollectionPullTask({
    required this.name,
    required this.fetch,
    required this.apply,
    this.shouldPull = true,
  });
  final String name;
  final Future<List<models.Document>> Function(PullPlan plan) fetch;
  final Future<int> Function(List<models.Document> documents) apply;
  final bool shouldPull;
}

/// Pull execution plan.
class PullPlan {
  const PullPlan({
    required this.queries,
    required this.checkpointTs,
  });
  final List<String> queries;
  final int? checkpointTs;
}

/// Pull execution outcome.
class PullExecutionOutcome {
  const PullExecutionOutcome({
    required this.completed,
    this.recordsPulled = 0,
    this.failedCollections = const [],
  });

  const PullExecutionOutcome.skipped() : this(completed: false);

  final bool completed;
  final int recordsPulled;
  final List<String> failedCollections;

  bool get succeeded => completed && failedCollections.isEmpty;
}
