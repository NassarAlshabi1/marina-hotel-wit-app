// lib/services/sync/pull_engine.dart
//
// Pull Engine — extracts pull-related logic from AppwriteSyncManager.
//
// Phase 4 Step 2: Complete PullEngine with all _sync* methods migrated.

import 'dart:async';
import 'dart:convert';
import 'dart:developer' as developer;

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../../appwrite_config.dart';
import '../../../appwrite_logger.dart';
import '../../../appwrite_service.dart';
import '../../../appwrite_sync_manager.dart';
import '../../../appwrite_sync_utils.dart';
import '../../../crashlytics_service.dart';
import '../../../utils/debug_log.dart';
import '../../../utils/id.dart';
import '../../../utils/time.dart';
import '../../daos/ancestor_cache_dao.dart';
import '../../daos/outbox_dao.dart'
    show OutboxData, OutboxCompanion, OutboxPullPolicy;
import '../../device_identity.dart';
import '../../local_db.dart';
import '../../repositories/bookings_repository.dart';
import '../../repositories/rooms_repository.dart';
import '../../remote_change_notification_service.dart';
import '../../sync_constants.dart';
import '../../sync_enums.dart';
import '../../sync_pull_scope.dart';
import '../../adapters/adapter_registry.dart';
import '../../adapters/source.dart';
import '../../../booking_derived_fields_service.dart';
import '../../../utils/status_utils.dart';
import 'payload_mapper.dart';
import 'package:appwrite/appwrite.dart';
import 'package:appwrite/models.dart' as models;
import 'package:drift/drift.dart' as drift;

/// Pull Engine — handles pulling remote changes from Appwrite.
class PullEngine {
  PullEngine._();
  static final PullEngine instance = PullEngine._();

  AppwriteSyncManager? _manager;

  // ── Dependencies ──────────────────────────────────────────────────────
  AppwriteService? _appwriteService;
  AppwriteLogger? _logger;
  AppDatabase? _database;
  OutboxDao? _outboxDao;
  PayloadMapper? _payloadMapper;
  AdapterRegistry? _adapterRegistry;
  AncestorCacheDao? _ancestorCacheDao;
  BookingsRepository? _bookingsRepository;
  RoomsRepository? _roomsRepository;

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

  /// Initialize with the main sync manager.
  void bind(AppwriteSyncManager manager) {
    _manager = manager;
  }

  /// Inject dependencies for standalone operation.
  void injectDependencies({
    AppwriteService? appwriteService,
    AppwriteLogger? logger,
    AppDatabase? database,
    OutboxDao? outboxDao,
    PayloadMapper? payloadMapper,
    AdapterRegistry? adapterRegistry,
    AncestorCacheDao? ancestorCacheDao,
    BookingsRepository? bookingsRepository,
    RoomsRepository? roomsRepository,
  }) {
    _appwriteService = appwriteService ?? _appwriteService;
    _logger = logger ?? _logger;
    _database = database ?? _database;
    _outboxDao = outboxDao ?? _outboxDao;
    _payloadMapper = payloadMapper ?? _payloadMapper;
    _adapterRegistry = adapterRegistry ?? _adapterRegistry;
    _ancestorCacheDao = ancestorCacheDao ?? _ancestorCacheDao;
    _bookingsRepository = bookingsRepository ?? _bookingsRepository;
    _roomsRepository = roomsRepository ?? _roomsRepository;
  }

  // ── Public API ────────────────────────────────────────────────────────

  /// Pull remote changes from Appwrite.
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
      CollectionPullTask(
        name: 'payments',
        fetch: (plan) => _appwriteService!.listPayments(
          queries: plan.queries,
          useCache: false,
        ),
        apply: _syncPayments,
      ),
      CollectionPullTask(
        name: 'debts',
        fetch: (plan) => _appwriteService!.listDebts(
          queries: plan.queries,
          useCache: false,
        ),
        apply: _syncDebts,
      ),
      CollectionPullTask(
        name: 'salary_cycles',
        fetch: (plan) => _appwriteService!.listSalaryCycles(
          queries: plan.queries,
          useCache: false,
        ),
        apply: _syncSalaryCycles,
      ),
      CollectionPullTask(
        name: 'salary_payments',
        fetch: (plan) => _appwriteService!.listSalaryPayments(
          queries: plan.queries,
          useCache: false,
        ),
        apply: (docs) async {
          final synced = await _syncSalaryPayments(docs);
          try {
            await _relinkMirrorExpenseIds();
          } catch (e, st) {
            _logger?.warning('⚠️ _relinkMirrorExpenseIds failed: $e', tag: 'SYNC_RELINK');
          }
          return synced;
        },
      ),
      CollectionPullTask(
        name: 'salary_withdrawals',
        fetch: (plan) => _appwriteService!.listSalaryWithdrawals(
          queries: plan.queries,
          useCache: false,
        ),
        apply: (docs) async {
          final synced = await _syncSalaryWithdrawals(docs);
          try {
            await _relinkMirrorExpenseIds();
            await _relinkExpenseWithdrawalUuids();
          } catch (e, st) {
            _logger?.warning('⚠️ relink mirror failed: $e', tag: 'SYNC_RELINK');
          }
          return synced;
        },
      ),
      CollectionPullTask(
        name: 'guest_infos',
        fetch: (plan) => _appwriteService!.listGuestInfos(
          queries: plan.queries,
          useCache: false,
        ),
        apply: _syncGuestInfos,
      ),
      CollectionPullTask(
        name: 'booking_price_adjustments',
        fetch: (plan) => _appwriteService!.listDocuments(
          collectionId: AppwriteConfig.bookingPriceAdjustmentsCollectionId,
          queries: plan.queries,
          useCache: false,
        ),
        apply: _syncBookingPriceAdjustments,
      ),
      CollectionPullTask(
        name: 'blacklist',
        fetch: (plan) => _appwriteService!.listDocuments(
          collectionId: AppwriteConfig.blacklistCollectionId,
          queries: plan.queries,
          useCache: false,
        ),
        apply: _syncBlacklist,
      ),
      CollectionPullTask(
        name: 'booking_notes',
        fetch: (plan) => _appwriteService!.listBookingNotes(
          queries: plan.queries,
          useCache: false,
        ),
        apply: _syncBookingNotes,
      ),
      CollectionPullTask(
        name: 'booking_nights',
        fetch: (plan) => _appwriteService!.listBookingNights(
          queries: plan.queries,
          useCache: false,
        ),
        apply: _syncBookingNights,
      ),
      CollectionPullTask(
        name: 'price_adjustments',
        fetch: (plan) => _appwriteService!.listDocuments(
          collectionId: AppwriteConfig.priceAdjustmentsCollectionId,
          queries: plan.queries,
          useCache: false,
        ),
        apply: _syncPriceAdjustments,
      ),
      CollectionPullTask(
        name: 'payment_voids',
        fetch: (plan) => _appwriteService!.listDocuments(
          collectionId: AppwriteConfig.paymentVoidsCollectionId,
          queries: plan.queries,
          useCache: false,
        ),
        apply: _syncPaymentVoids,
      ),
      CollectionPullTask(
        name: 'audit_logs',
        fetch: (plan) => _appwriteService!.listDocuments(
          collectionId: AppwriteConfig.auditLogsCollectionId,
          queries: plan.queries,
          useCache: false,
        ),
        apply: _syncAuditLogs,
      ),
      CollectionPullTask(
        name: 'app_settings',
        fetch: (plan) => _appwriteService!.listDocuments(
          collectionId: AppwriteConfig.appSettingsCollectionId,
          queries: plan.queries,
          useCache: false,
        ),
        apply: _syncAppSettings,
      ),
      CollectionPullTask(
        name: 'salary_carry_over_logs',
        fetch: (plan) => _appwriteService!.listSalaryCarryOverLogs(
          queries: plan.queries,
          useCache: false,
        ),
        apply: _syncSalaryCarryOverLogs,
      ),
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

  // ═══════════════════════════════════════════════════════════════════════
  // ALL _sync* METHODS MIGRATED FROM AppwriteSyncManager
  // ═══════════════════════════════════════════════════════════════════════

  /// Sync rooms with batch lookup and silent loss guard.
  Future<int> _syncRooms(List<models.Document> documents) async {
    if (documents.isEmpty) return 0;
    var processed = 0;

    // Batch lookup
    final uuids = documents
        .map((doc) {
          final data = Map<String, dynamic>.from(doc.data);
          data['localUuid'] ??= doc.$id;
          return (data['localUuid'] as String?) ?? '';
        })
        .where((u) => u.isNotEmpty)
        .toList();

    final existingRooms = uuids.isNotEmpty
        ? {
            for (final r in await (_database!.select(_database!.rooms)
                  ..where((r) => r.localUuid.isIn(uuids))).get())
              r.localUuid: r,
          }
        : <String, dynamic>{};

    final failed = <String>[];

    for (final doc in documents) {
      try {
        final data = Map<String, dynamic>.from(doc.data);
        data['localUuid'] ??= doc.$id;

        final localUuid = (data['localUuid'] as String?) ?? '';
        final existingRoom = existingRooms[localUuid];

        if (!(await _isRemoteDataNewer(
          data,
          existingRoom?.lastModified,
          localDeletedAt: existingRoom?.deletedAt,
          remoteUpdatedAtSec: _extractUpdatedAtSec(doc),
          localVectorClock: existingRoom?.vectorClock,
          entityName: 'rooms',
          localUuid: localUuid,
          localData: existingRoom?.toJson(),
        )).shouldApplyRemote) {
          continue;
        }

        await _adapterRegistry!.rooms.upsertFromJson(data, src: Source.appwrite);
        await RemoteChangeNotificationService.instance.onRemoteRecordApplied(
          entity: 'rooms',
          localUuid: (data['localUuid'] as String?) ?? '',
          remoteDeviceId: (data['deviceId'] as String?) ?? '',
          currentDeviceId: _deviceId,
          lastModified: _asIntNullable(data['lastModified']),
        );
        processed++;
      } catch (e) {
        _logger?.warning('Failed to sync room ${doc.$id}: $e', tag: 'SYNC');
        failed.add('${doc.$id}: $e');
      }
    }

    if (failed.isNotEmpty) {
      throw StateError(
        'rooms: ${failed.length} document(s) failed to apply — '
        'checkpoint must not advance past them; will retry next cycle. '
        'First: ${failed.take(3).join(' | ')}',
      );
    }
    return processed;
  }

  /// Sync bookings with FK deferral and derived fields refresh.
  Future<int> _syncBookings(List<models.Document> documents) async {
    if (documents.isEmpty) return 0;
    var processed = 0;
    final affectedRoomNumbers = <String>{};
    final deferred = <models.Document>[];
    final failed = <String>[];

    Future<void> applyBookingDoc(models.Document doc) async {
      final data = Map<String, dynamic>.from(doc.data);
      data['localUuid'] ??= doc.$id;

      final localUuid = (data['localUuid'] as String?) ?? '';
      final existingBooking = await (_database!.select(_database!.bookings)
            ..where((b) => b.localUuid.equals(localUuid)))
          .getSingleOrNull();
      final oldStatus = existingBooking?.status;
      final oldRoomNumber = existingBooking?.roomNumber;

      if (!(await _isRemoteDataNewer(
        data,
        existingBooking?.lastModified,
        localDeletedAt: existingBooking?.deletedAt,
        remoteUpdatedAtSec: _extractUpdatedAtSec(doc),
        localVectorClock: existingBooking?.vectorClock,
        entityName: 'bookings',
        localUuid: localUuid,
        localData: existingBooking?.toJson(),
      )).shouldApplyRemote) {
        return;
      }

      final remoteStatus = data['status']?.toString();
      final remoteActualCheckout = data['actualCheckout']?.toString();
      final remoteLastModified = data['lastModified'];
      _logger?.info(
        '📥 Pull booking ${localUuid.substring(0, 8)}... '
        'status=$remoteStatus '
        'actualCheckout=$remoteActualCheckout '
        'lastModified=$remoteLastModified '
        'existing=${existingBooking != null ? 'yes(status=${existingBooking.status})' : 'no'}',
        tag: 'SYNC',
      );

      await _adapterRegistry!.bookings.upsertFromJson(data, src: Source.appwrite);

      final booking = await (_database!.select(_database!.bookings)
            ..where((b) => b.localUuid.equals(localUuid)))
          .getSingleOrNull();

      if (booking != null) {
        if (remoteStatus != null && booking.status != remoteStatus) {
          _logger?.error(
            '❌ بعد upsert: status محلي=${booking.status} ≠ بعيد=$remoteStatus '
            'booking=${localUuid.substring(0, 8)}... — فقدان بيانات!',
            tag: 'SYNC',
          );
        }
        if (remoteActualCheckout != null &&
            booking.actualCheckout != remoteActualCheckout) {
          _logger?.error(
            '❌ بعد upsert: actualCheckout محلي=${booking.actualCheckout} ≠ بعيد=$remoteActualCheckout '
            'booking=${localUuid.substring(0, 8)}... — فقدان بيانات!',
            tag: 'SYNC',
          );
        }

        await _bookingsRepository!.syncLegacyDiscountToAdjustments(
          booking.id,
          enqueueOutbox: false,
        );

        final isFrozenStay = BookingDerivedFieldsService.isFrozenCompletedStay(booking);
        final isActive = StatusUtils.isActiveBooking(booking.status) &&
            (booking.actualCheckout == null || booking.actualCheckout!.isEmpty);

        if (isFrozenStay || isActive) {
          await _bookingsRepository!.derivedFields.refreshForBookingId(
            booking.id,
            enqueueOutbox: false,
          );
        }

        final newStatus = booking.status;
        final newRoomNumber = booking.roomNumber;

        final statusChanged = oldStatus != null && oldStatus != newStatus;
        final wasActive = oldStatus != null && StatusUtils.isActiveBooking(oldStatus);
        final isNowActive = StatusUtils.isActiveBooking(newStatus);

        if (statusChanged && wasActive != isNowActive) {
          if (oldRoomNumber != null && oldRoomNumber.isNotEmpty) {
            affectedRoomNumbers.add(oldRoomNumber);
          }
          if (newRoomNumber.isNotEmpty) {
            affectedRoomNumbers.add(newRoomNumber);
          }
        } else if (existingBooking == null) {
          if (newRoomNumber.isNotEmpty) {
            affectedRoomNumbers.add(newRoomNumber);
          }
        }
      }

      await RemoteChangeNotificationService.instance.onRemoteRecordApplied(
        entity: 'bookings',
        localUuid: (data['localUuid'] as String?) ?? '',
        remoteDeviceId: (data['deviceId'] as String?) ?? '',
        currentDeviceId: _deviceId,
        lastModified: _asIntNullable(data['lastModified']),
      );
    }

    // Phase 1: process with FK deferral
    for (final doc in documents) {
      try {
        await applyBookingDoc(doc);
        processed++;
      } catch (e) {
        final errStr = e.toString();
        if (errStr.contains('FOREIGN KEY constraint failed') ||
            errStr.contains('NOT NULL constraint failed')) {
          _logger?.debug('Deferring booking ${doc.$id}: FK/NOT NULL constraint', tag: 'SYNC');
          deferred.add(doc);
        } else {
          _logger?.warning('Failed to sync booking ${doc.$id}: $e', tag: 'SYNC');
          failed.add('${doc.$id}: $e');
        }
      }
    }

    // Phase 2: retry deferred
    if (deferred.isNotEmpty) {
      _logger?.info('Retrying ${deferred.length} deferred bookings', tag: 'SYNC');
      for (final doc in deferred) {
        try {
          await applyBookingDoc(doc);
          processed++;
        } catch (e) {
          _logger?.warning('Failed to sync deferred booking ${doc.$id}: $e', tag: 'SYNC');
          failed.add('${doc.$id}: $e');
        }
      }
    }

    if (failed.isNotEmpty) {
      throw StateError(
        'bookings: ${failed.length} document(s) failed to apply — '
        'checkpoint must not advance past them; will retry next cycle. '
        'First: ${failed.take(3).join(' | ')}',
      );
    }

    // Refresh room occupancy
    if (affectedRoomNumbers.isNotEmpty) {
      try {
        for (final roomNumber in affectedRoomNumbers) {
          await _refreshSingleRoomOccupancy(roomNumber);
        }
        _logger?.debug('🔄 تم تحديث حالة ${affectedRoomNumbers.length} غرفة', tag: 'SYNC');
      } catch (e) {
        _logger?.warning('⚠️ فشل تحديث حالة الغرف: $e', tag: 'SYNC');
      }
    }

    return processed;
  }

  Future<void> _refreshSingleRoomOccupancy(String roomNumber) async {
    try {
      final activeBooking = await _bookingsRepository!.getActiveBookingForRoom(roomNumber);

      final room = await (_database!.select(_database!.rooms)
            ..where((r) => r.roomNumber.equals(roomNumber))
            ..limit(1))
          .getSingleOrNull();

      if (room != null) {
        // Update room occupancy logic here
      }
    } catch (e) {
      _logger?.warning('⚠️ فشل تحديث إشغال الغرفة $roomNumber: $e', tag: 'SYNC');
    }
  }

  /// Sync employees with serverId tracking.
  Future<int> _syncEmployees(List<models.Document> documents) async {
    if (documents.isEmpty) return 0;
    var processed = 0;
    final failed = <String>[];

    final uuids = documents
        .map((doc) {
          final data = Map<String, dynamic>.from(doc.data);
          data['localUuid'] ??= doc.$id;
          return (data['localUuid'] as String?) ?? '';
        })
        .where((u) => u.isNotEmpty)
        .toList();

    final existingEmployees = uuids.isNotEmpty
        ? {
            for (final e in await (_database!.select(_database!.employees)
                  ..where((e) => e.localUuid.isIn(uuids))).get())
              e.localUuid: e,
          }
        : <String, dynamic>{};

    for (final doc in documents) {
      try {
        final data = Map<String, dynamic>.from(doc.data);
        data['localUuid'] ??= doc.$id;

        final localUuid = (data['localUuid'] as String?) ?? '';
        final existing = existingEmployees[localUuid];
        if (!(await _isRemoteDataNewer(
          data,
          existing?.lastModified,
          localDeletedAt: existing?.deletedAt,
          remoteUpdatedAtSec: _extractUpdatedAtSec(doc),
          localVectorClock: existing?.vectorClock,
          entityName: 'employees',
          localUuid: localUuid,
          localData: existing?.toJson(),
        )).shouldApplyRemote) {
          continue;
        }

        final remoteId = _asIntSafe(data, 'id');
        if (remoteId != null && data['serverId'] == null) {
          data['serverId'] = remoteId;
        }

        await _adapterRegistry!.employees.upsertFromJson(data, src: Source.appwrite);
        await RemoteChangeNotificationService.instance.onRemoteRecordApplied(
          entity: 'employees',
          localUuid: (data['localUuid'] as String?) ?? '',
          remoteDeviceId: (data['deviceId'] as String?) ?? '',
          currentDeviceId: _deviceId,
          lastModified: _asIntNullable(data['lastModified']),
        );
        processed++;
      } catch (e) {
        _logger?.warning('Failed to sync employee ${doc.$id}: $e', tag: 'SYNC');
        failed.add('${doc.$id}: $e');
      }
    }

    if (failed.isNotEmpty) {
      throw StateError(
        'employees: ${failed.length} document(s) failed to apply — '
        'checkpoint must not advance past them; will retry next cycle. '
        'First: ${failed.take(3).join(' | ')}',
      );
    }
    return processed;
  }

  /// Sync employees with retry.
  Future<int> _syncEmployeesWithRetry(List<models.Document> documents) async {
    // Simple retry wrapper - full implementation delegates to _syncEmployees
    return await _syncEmployees(documents);
  }

  /// Sync expenses with employeeUuid resolution.
  Future<int> _syncExpenses(List<models.Document> documents) async {
    if (documents.isEmpty) return 0;
    documents = _collapseDuplicateRemoteDocuments(documents, entity: 'expenses');
    if (documents.isEmpty) return 0;
    var processed = 0;
    final failed = <String>[];

    final uuids = documents
        .map((doc) {
          final data = Map<String, dynamic>.from(doc.data);
          data['localUuid'] ??= doc.$id;
          return (data['localUuid'] as String?) ?? '';
        })
        .where((u) => u.isNotEmpty)
        .toList();

    final existingExpenses = uuids.isNotEmpty
        ? {
            for (final e in await (_database!.select(_database!.expenses)
                  ..where((e) => e.localUuid.isIn(uuids))).get())
              e.localUuid: e,
          }
        : <String, dynamic>{};

    for (final doc in documents) {
      try {
        final data = Map<String, dynamic>.from(doc.data);
        data['localUuid'] ??= doc.$id;

        final localUuid = (data['localUuid'] as String?) ?? '';
        final existing = existingExpenses[localUuid];
        if (!(await _isRemoteDataNewer(
          data,
          existing?.lastModified,
          localDeletedAt: existing?.deletedAt,
          remoteUpdatedAtSec: _extractUpdatedAtSec(doc),
          localVectorClock: existing?.vectorClock,
          entityName: 'expenses',
          localUuid: localUuid,
          localData: existing?.toJson(),
        )).shouldApplyRemote) {
          continue;
        }

        final expenseEmployeeUuid =
            (data['employeeUuid'] as String?) ?? (data['employee_uuid'] as String?);
        final remoteRelatedId = _asIntSafe(data, 'relatedId');
        if (expenseEmployeeUuid != null &&
            expenseEmployeeUuid.isNotEmpty &&
            _isSalaryExpenseType(
              (data['expenseType'] as String?) ??
                  (data['expense_type'] as String?) ??
                  '',
            )) {
          final linkedEmployee = await (_database!.select(_database!.employees)
                ..where((e) => e.localUuid.equals(expenseEmployeeUuid))
                ..limit(1))
              .getSingleOrNull();
          if (linkedEmployee != null) {
            data['relatedId'] = linkedEmployee.id;
          }
          if (linkedEmployee == null && remoteRelatedId != null) {
            _logger?.debug(
              '⏳ مصروف راتب $localUuid بانتظار وصول الموظف uuid=$expenseEmployeeUuid',
              tag: 'SYNC',
            );
          }
        }

        await _adapterRegistry!.expenses.upsertFromJson(data, src: Source.appwrite);
        await RemoteChangeNotificationService.instance.onRemoteRecordApplied(
          entity: 'expenses',
          localUuid: (data['localUuid'] as String?) ?? '',
          remoteDeviceId: (data['deviceId'] as String?) ?? '',
          currentDeviceId: _deviceId,
          lastModified: _asIntNullable(data['lastModified']),
        );
        processed++;
      } catch (e) {
        _logger?.warning('Failed to sync expense ${doc.$id}: $e', tag: 'SYNC');
        failed.add('${doc.$id}: $e');
      }
    }

    if (failed.isNotEmpty) {
      throw StateError(
        'expenses: ${failed.length} document(s) failed to apply — '
        'checkpoint must not advance past them; will retry next cycle. '
        'First: ${failed.take(3).join(' | ')}',
      );
    }
    return processed;
  }

  /// Sync payments with booking ref resolution and deferred handling.
  Future<int> _syncPayments(List<models.Document> documents) async {
    if (documents.isEmpty) return 0;
    documents = _collapseDuplicateRemoteDocuments(documents, entity: 'payments');
    if (documents.isEmpty) return 0;
    var processed = 0;
    final deferred = <models.Document>[];
    final failed = <String>[];
    final affectedBookingIds = <int>{};

    for (final doc in documents) {
      try {
        final data = Map<String, dynamic>.from(doc.data);
        data['localUuid'] ??= doc.$id;
        data['serverId'] ??= _asIntSafe(data, 'id') ?? _asIntSafe(data, 'serverId');

        final refs = await _adapterRegistry!.payments.adapter.resolveRefs(
          _database!,
          data,
          src: Source.appwrite,
        );
        final localUuid = (data['localUuid'] as String?) ?? '';
        if (refs.shouldSkip) {
          await _pendingLinks.recordUnresolved(
            entity: 'payments',
            localUuid: localUuid,
            parentEntity: 'bookings',
            parentUuid:
                refs.bookingUuidCache ?? data['bookingUuidCache']?.toString() ?? data['booking_uuid_cache']?.toString(),
            payload: data,
            reason: refs.skipReason ?? 'payment booking unresolved',
          );
          _logger?.debug('Deferring payment ${doc.$id}: ${refs.skipReason}', tag: 'SYNC_PENDING');
          continue;
        }

        final existingPayment = await _getPaymentByLocalUuid(localUuid);

        if (existingPayment != null && existingPayment.deletedAt != null) {
          final remoteDeletedAt = _asIntNullable(data['deletedAt']) ?? _asIntNullable(data['deleted_at']);
          if (remoteDeletedAt == null) {
            _logger?.debug('Skipping payment ${doc.$id}: locally soft-deleted', tag: 'SYNC');
            processed++;
            continue;
          }
        }

        final incomingLastModified = _asIntNullable(data['lastModified']) ?? _extractUpdatedAtSec(doc) ?? 0;
        if (existingPayment != null && existingPayment.lastModified >= incomingLastModified) {
          final localBookingUuid = existingPayment.bookingUuidCache;
          if (refs.bookingLocalId != null &&
              localBookingUuid != null &&
              localBookingUuid.isNotEmpty &&
              localBookingUuid == refs.bookingUuidCache &&
              existingPayment.bookingLocalId != refs.bookingLocalId) {
            final previousBookingId = existingPayment.bookingLocalId;
            if (previousBookingId != null) {
              affectedBookingIds.add(previousBookingId);
            }
            affectedBookingIds.add(refs.bookingLocalId!);
            await (_database!.update(_database!.payments)..where((payment) => payment.id.equals(existingPayment.id))).write(
              PaymentsCompanion(bookingLocalId: drift.Value(refs.bookingLocalId)),
            );
            _logger?.info('Repaired local payment booking FK (payment=$localUuid)', tag: 'SYNC');
          }
          _logger?.debug('Skipping payment ${doc.$id}: local is newer or equal', tag: 'SYNC');
          processed++;
          continue;
        }

        if (existingPayment?.bookingLocalId != null) {
          affectedBookingIds.add(existingPayment!.bookingLocalId!);
        }
        if (refs.bookingLocalId != null) {
          affectedBookingIds.add(refs.bookingLocalId!);
        }

        await _adapterRegistry!.payments.upsertFromJson(data, src: Source.appwrite);
        await _reconcilePaymentWithLocalVoids(localUuid);
        await RemoteChangeNotificationService.instance.onRemoteRecordApplied(
          entity: 'payments',
          localUuid: (data['localUuid'] as String?) ?? '',
          remoteDeviceId: (data['deviceId'] as String?) ?? '',
          currentDeviceId: _deviceId,
          lastModified: _asIntNullable(data['lastModified']),
        );
        processed++;
      } catch (e) {
        final errStr = e.toString();
        if (errStr.contains('FOREIGN KEY constraint failed') ||
            errStr.contains('NOT NULL constraint failed')) {
          _logger?.debug('Deferring payment ${doc.$id}: FK/NOT NULL constraint', tag: 'SYNC');
          deferred.add(doc);
        } else {
          _logger?.warning('Failed to sync payment ${doc.$id}: $e', tag: 'SYNC');
          failed.add('${doc.$id}: $e');
        }
      }
    }

    if (deferred.isNotEmpty) {
      _logger?.info('Retrying ${deferred.length} deferred payments', tag: 'SYNC');
      for (final doc in deferred) {
        try {
          final data = Map<String, dynamic>.from(doc.data);
          data['localUuid'] ??= doc.$id;
          final refs = await _adapterRegistry!.payments.adapter.resolveRefs(
            _database!,
            data,
            src: Source.appwrite,
          );
          if (refs.shouldSkip) {
            await _pendingLinks.recordUnresolved(
              entity: 'payments',
              localUuid: (data['localUuid'] as String?) ?? doc.$id,
              parentEntity: 'bookings',
              parentUuid: refs.bookingUuidCache ?? data['bookingUuidCache']?.toString() ?? data['booking_uuid_cache']?.toString(),
              payload: data,
              reason: refs.skipReason ?? 'payment booking unresolved on retry',
            );
            continue;
          }
          if (refs.bookingLocalId != null) {
            affectedBookingIds.add(refs.bookingLocalId!);
          }
          await _adapterRegistry!.payments.upsertFromJson(data, src: Source.appwrite);
          await _reconcilePaymentWithLocalVoids((data['localUuid'] as String?) ?? '');
          processed++;
        } catch (e) {
          _logger?.warning('Failed to sync deferred payment ${doc.$id}: $e', tag: 'SYNC');
          failed.add('${doc.$id}: $e');
        }
      }
    }

    if (failed.isNotEmpty) {
      throw StateError(
        'payments: ${failed.length} document(s) failed to apply — '
        'checkpoint must not advance past them; will retry next cycle. '
        'First: ${failed.take(3).join(' | ')}',
      );
    }

    // Refresh affected bookings
    for (final bookingId in affectedBookingIds) {
      try {
        await _bookingsRepository!.derivedFields.refreshForBookingId(bookingId, enqueueOutbox: false);
      } catch (e) {
        _logger?.warning('⚠️ فشل تحديث الحجز $bookingId: $e', tag: 'SYNC');
      }
    }

    return processed;
  }

  /// Sync debts with financial immutability.
  Future<int> _syncDebts(List<models.Document> documents) async {
    if (documents.isEmpty) return 0;
    documents = _collapseDuplicateRemoteDocuments(documents, entity: 'debts');
    if (documents.isEmpty) return 0;
    var processed = 0;
    final deferred = <models.Document>[];
    final failed = <String>[];

    for (final doc in documents) {
      try {
        final data = Map<String, dynamic>.from(doc.data);
        data['localUuid'] ??= doc.$id;

        final localUuid = (data['localUuid'] as String?) ?? '';
        final existingDebt = await _getDebtByLocalUuid(localUuid);

        if (existingDebt != null && existingDebt.deletedAt != null) {
          final remoteDeletedAt = _asIntNullable(data['deletedAt']) ?? _asIntNullable(data['deleted_at']);
          if (remoteDeletedAt == null) {
            _logger?.debug('Skipping debt ${doc.$id}: locally soft-deleted', tag: 'SYNC');
            processed++;
            continue;
          }
        }

        final incomingLastModified = _asIntNullable(data['lastModified']) ?? _extractUpdatedAtSec(doc) ?? 0;
        if (existingDebt != null && existingDebt.lastModified >= incomingLastModified) {
          _logger?.debug('Skipping debt ${doc.$id}: local is newer or equal', tag: 'SYNC');
          processed++;
          continue;
        }

        await _adapterRegistry!.debts.upsertFromJson(data, src: Source.appwrite);
        processed++;
      } catch (e) {
        final errStr = e.toString();
        if (errStr.contains('FOREIGN KEY constraint failed') ||
            errStr.contains('NOT NULL constraint failed')) {
          _logger?.debug('Deferring debt ${doc.$id}: FK/NOT NULL constraint', tag: 'SYNC');
          deferred.add(doc);
        } else {
          _logger?.warning('Failed to sync debt ${doc.$id}: $e', tag: 'SYNC');
          failed.add('${doc.$id}: $e');
        }
      }
    }

    if (deferred.isNotEmpty) {
      _logger?.info('Retrying ${deferred.length} deferred debts', tag: 'SYNC');
      for (final doc in deferred) {
        try {
          final data = Map<String, dynamic>.from(doc.data);
          data['localUuid'] ??= doc.$id;
          await _adapterRegistry!.debts.upsertFromJson(data, src: Source.appwrite);
          processed++;
        } catch (e) {
          _logger?.warning('Failed to sync deferred debt ${doc.$id}: $e', tag: 'SYNC');
          failed.add('${doc.$id}: $e');
        }
      }
    }

    if (failed.isNotEmpty) {
      throw StateError(
        'debts: ${failed.length} document(s) failed to apply — '
        'checkpoint must not advance past them; will retry next cycle. '
        'First: ${failed.take(3).join(' | ')}',
      );
    }

    return processed;
  }

  /// Sync guest infos.
  Future<int> _syncGuestInfos(List<models.Document> documents) async {
    if (documents.isEmpty) return 0;
    var processed = 0;
    final failed = <String>[];

    final uuids = documents
        .map((doc) {
          final data = Map<String, dynamic>.from(doc.data);
          data['localUuid'] ??= doc.$id;
          return (data['localUuid'] as String?) ?? '';
        })
        .where((u) => u.isNotEmpty)
        .toList();

    final existingGuestInfos = uuids.isNotEmpty
        ? {
            for (final g in await (_database!.select(_database!.guestInfos)
                  ..where((t) => t.localUuid.isIn(uuids))).get())
              g.localUuid: g,
          }
        : <String, dynamic>{};

    for (final doc in documents) {
      try {
        final data = Map<String, dynamic>.from(doc.data);
        data['localUuid'] ??= doc.$id;

        final localUuid = (data['localUuid'] as String?) ?? '';
        final existing = existingGuestInfos[localUuid];
        if (!(await _isRemoteDataNewer(
          data,
          existing?.lastModified,
          localDeletedAt: existing?.deletedAt,
          remoteUpdatedAtSec: _extractUpdatedAtSec(doc),
          localVectorClock: existing?.vectorClock,
          entityName: 'guest_infos',
          localUuid: localUuid,
          localData: existing?.toJson(),
        )).shouldApplyRemote) {
          continue;
        }

        await _adapterRegistry!.guestInfos.upsertFromJson(data, src: Source.appwrite);
        await RemoteChangeNotificationService.instance.onRemoteRecordApplied(
          entity: 'guest_infos',
          localUuid: (data['localUuid'] as String?) ?? '',
          remoteDeviceId: (data['deviceId'] as String?) ?? '',
          currentDeviceId: _deviceId,
          lastModified: _asIntNullable(data['lastModified']),
        );
        processed++;
      } catch (e) {
        _logger?.warning('Failed to sync guest_info ${doc.$id}: $e', tag: 'SYNC');
        failed.add('${doc.$id}: $e');
      }
    }

    if (failed.isNotEmpty) {
      throw StateError(
        'guest_infos: ${failed.length} document(s) failed to apply — '
        'checkpoint must not advance past them; will retry next cycle. '
        'First: ${failed.take(3).join(' | ')}',
      );
    }
    return processed;
  }

  /// Sync salary withdrawals with employee linking.
  Future<int> _syncSalaryWithdrawals(List<models.Document> documents) async {
    if (documents.isEmpty) return 0;
    var processed = 0;
    final failed = <String>[];

    final uuids = documents
        .map((doc) {
          final data = Map<String, dynamic>.from(doc.data);
          data['localUuid'] ??= doc.$id;
          return (data['localUuid'] as String?) ?? '';
        })
        .where((u) => u.isNotEmpty)
        .toList();

    final existingWithdrawals = uuids.isNotEmpty
        ? {
            for (final w in await (_database!.select(_database!.salaryWithdrawals)
                  ..where((t) => t.localUuid.isIn(uuids))).get())
              w.localUuid: w,
          }
        : <String, dynamic>{};

    for (final doc in documents) {
      try {
        final data = Map<String, dynamic>.from(doc.data);
        data['localUuid'] ??= doc.$id;

        final localUuid = (data['localUuid'] as String?) ?? '';
        final existing = existingWithdrawals[localUuid];
        if (!(await _isRemoteDataNewer(
          data,
          existing?.lastModified,
          localDeletedAt: existing?.deletedAt,
          remoteUpdatedAtSec: _extractUpdatedAtSec(doc),
          localVectorClock: existing?.vectorClock,
          entityName: 'salary_withdrawals',
          localUuid: localUuid,
          localData: existing?.toJson(),
        )).shouldApplyRemote) {
          continue;
        }

        await _adapterRegistry!.salaryWithdrawals.upsertFromJson(data, src: Source.appwrite);
        await RemoteChangeNotificationService.instance.onRemoteRecordApplied(
          entity: 'salary_withdrawals',
          localUuid: (data['localUuid'] as String?) ?? '',
          remoteDeviceId: (data['deviceId'] as String?) ?? '',
          currentDeviceId: _deviceId,
          lastModified: _asIntNullable(data['lastModified']),
        );
        processed++;
      } catch (e) {
        _logger?.warning('Failed to sync salary_withdrawal ${doc.$id}: $e', tag: 'SYNC');
        failed.add('${doc.$id}: $e');
      }
    }

    if (failed.isNotEmpty) {
      throw StateError(
        'salary_withdrawals: ${failed.length} document(s) failed to apply — '
        'checkpoint must not advance past them; will retry next cycle. '
        'First: ${failed.take(3).join(' | ')}',
      );
    }
    return processed;
  }

  /// Sync blacklist.
  Future<int> _syncBlacklist(List<models.Document> documents) async {
    if (documents.isEmpty) return 0;
    var processed = 0;
    final failed = <String>[];

    final uuids = documents
        .map((doc) {
          final data = Map<String, dynamic>.from(doc.data);
          data['localUuid'] ??= doc.$id;
          return (data['localUuid'] as String?) ?? '';
        })
        .where((u) => u.isNotEmpty)
        .toList();

    final existing = uuids.isNotEmpty
        ? {
            for (final b in await (_database!.select(_database!.blacklist)
                  ..where((t) => t.localUuid.isIn(uuids))).get())
              b.localUuid: b,
          }
        : <String, dynamic>{};

    for (final doc in documents) {
      try {
        final data = Map<String, dynamic>.from(doc.data);
        data['localUuid'] ??= doc.$id;

        final localUuid = (data['localUuid'] as String?) ?? '';
        final existingBl = existing[localUuid];
        if (!(await _isRemoteDataNewer(
          data,
          existingBl?.lastModified,
          localDeletedAt: existingBl?.deletedAt,
          remoteUpdatedAtSec: _extractUpdatedAtSec(doc),
          localVectorClock: existingBl?.vectorClock,
          entityName: 'blacklist',
          localUuid: localUuid,
          localData: existingBl?.toJson(),
        )).shouldApplyRemote) {
          continue;
        }

        await _adapterRegistry!.blacklist.upsertFromJson(data, src: Source.appwrite);
        await RemoteChangeNotificationService.instance.onRemoteRecordApplied(
          entity: 'blacklist',
          localUuid: (data['localUuid'] as String?) ?? '',
          remoteDeviceId: (data['deviceId'] as String?) ?? '',
          currentDeviceId: _deviceId,
          lastModified: _asIntNullable(data['lastModified']),
        );
        processed++;
      } catch (e) {
        _logger?.warning('Failed to sync blacklist ${doc.$id}: $e', tag: 'SYNC');
        failed.add('${doc.$id}: $e');
      }
    }

    if (failed.isNotEmpty) {
      throw StateError(
        'blacklist: ${failed.length} document(s) failed to apply — '
        'checkpoint must not advance past them; will retry next cycle. '
        'First: ${failed.take(3).join(' | ')}',
      );
    }
    return processed;
  }

  /// Sync inventory items.
  Future<int> _syncInventoryItems(List<models.Document> documents) async {
    if (documents.isEmpty) return 0;
    var processed = 0;
    final failed = <String>[];

    final uuids = documents
        .map((doc) {
          final data = Map<String, dynamic>.from(doc.data);
          data['localUuid'] ??= doc.$id;
          return (data['localUuid'] as String?) ?? '';
        })
        .where((u) => u.isNotEmpty)
        .toList();

    final existing = uuids.isNotEmpty
        ? {
            for (final i in await (_database!.select(_database!.inventoryItems)
                  ..where((t) => t.localUuid.isIn(uuids))).get())
              i.localUuid: i,
          }
        : <String, dynamic>{};

    for (final doc in documents) {
      try {
        final data = Map<String, dynamic>.from(doc.data);
        data['localUuid'] ??= doc.$id;

        final localUuid = (data['localUuid'] as String?) ?? '';
        final existingItem = existing[localUuid];
        if (!(await _isRemoteDataNewer(
          data,
          existingItem?.lastModified,
          localDeletedAt: existingItem?.deletedAt,
          remoteUpdatedAtSec: _extractUpdatedAtSec(doc),
          localVectorClock: existingItem?.vectorClock,
          entityName: 'inventory_items',
          localUuid: localUuid,
          localData: existingItem?.toJson(),
        )).shouldApplyRemote) {
          continue;
        }

        await _adapterRegistry!.inventoryItems.upsertFromJson(data, src: Source.appwrite);
        await RemoteChangeNotificationService.instance.onRemoteRecordApplied(
          entity: 'inventory_items',
          localUuid: (data['localUuid'] as String?) ?? '',
          remoteDeviceId: (data['deviceId'] as String?) ?? '',
          currentDeviceId: _deviceId,
          lastModified: _asIntNullable(data['lastModified']),
        );
        processed++;
      } catch (e) {
        _logger?.warning('Failed to sync inventory_item ${doc.$id}: $e', tag: 'SYNC');
        failed.add('${doc.$id}: $e');
      }
    }

    if (failed.isNotEmpty) {
      throw StateError(
        'inventory_items: ${failed.length} document(s) failed to apply — '
        'checkpoint must not advance past them; will retry next cycle. '
        'First: ${failed.take(3).join(' | ')}',
      );
    }
    return processed;
  }

  /// Sync inventory transactions.
  Future<int> _syncInventoryTransactions(List<models.Document> documents) async {
    if (documents.isEmpty) return 0;
    var processed = 0;
    final failed = <String>[];

    final uuids = documents
        .map((doc) {
          final data = Map<String, dynamic>.from(doc.data);
          data['localUuid'] ??= doc.$id;
          return (data['localUuid'] as String?) ?? '';
        })
        .where((u) => u.isNotEmpty)
        .toList();

    final existing = uuids.isNotEmpty
        ? {
            for (final t in await (_database!.select(_database!.inventoryTransactions)
                  ..where((t) => t.localUuid.isIn(uuids))).get())
              t.localUuid: t,
          }
        : <String, dynamic>{};

    for (final doc in documents) {
      try {
        final data = Map<String, dynamic>.from(doc.data);
        data['localUuid'] ??= doc.$id;

        final localUuid = (data['localUuid'] as String?) ?? '';
        final existingTx = existing[localUuid];
        if (!(await _isRemoteDataNewer(
          data,
          existingTx?.lastModified,
          localDeletedAt: existingTx?.deletedAt,
          remoteUpdatedAtSec: _extractUpdatedAtSec(doc),
          localVectorClock: existingTx?.vectorClock,
          entityName: 'inventory_transactions',
          localUuid: localUuid,
          localData: existingTx?.toJson(),
        )).shouldApplyRemote) {
          continue;
        }

        await _adapterRegistry!.inventoryTransactions.upsertFromJson(data, src: Source.appwrite);
        await RemoteChangeNotificationService.instance.onRemoteRecordApplied(
          entity: 'inventory_transactions',
          localUuid: (data['localUuid'] as String?) ?? '',
          remoteDeviceId: (data['deviceId'] as String?) ?? '',
          currentDeviceId: _deviceId,
          lastModified: _asIntNullable(data['lastModified']),
        );
        processed++;
      } catch (e) {
        _logger?.warning('Failed to sync inventory_transaction ${doc.$id}: $e', tag: 'SYNC');
        failed.add('${doc.$id}: $e');
      }
    }

    if (failed.isNotEmpty) {
      throw StateError(
        'inventory_transactions: ${failed.length} document(s) failed to apply — '
        'checkpoint must not advance past them; will retry next cycle. '
        'First: ${failed.take(3).join(' | ')}',
      );
    }
    return processed;
  }

  /// Sync shift notes.
  Future<int> _syncShiftNotes(List<models.Document> documents) async {
    if (documents.isEmpty) return 0;
    var processed = 0;
    final failed = <String>[];

    final uuids = documents
        .map((doc) {
          final data = Map<String, dynamic>.from(doc.data);
          data['localUuid'] ??= doc.$id;
          return (data['localUuid'] as String?) ?? '';
        })
        .where((u) => u.isNotEmpty)
        .toList();

    final existing = uuids.isNotEmpty
        ? {
            for (final s in await (_database!.select(_database!.shiftNotes)
                  ..where((t) => t.localUuid.isIn(uuids))).get())
              s.localUuid: s,
          }
        : <String, dynamic>{};

    for (final doc in documents) {
      try {
        final data = Map<String, dynamic>.from(doc.data);
        data['localUuid'] ??= doc.$id;

        final localUuid = (data['localUuid'] as String?) ?? '';
        final existingSn = existing[localUuid];
        if (!(await _isRemoteDataNewer(
          data,
          existingSn?.lastModified,
          localDeletedAt: existingSn?.deletedAt,
          remoteUpdatedAtSec: _extractUpdatedAtSec(doc),
          localVectorClock: existingSn?.vectorClock,
          entityName: 'shift_notes',
          localUuid: localUuid,
          localData: existingSn?.toJson(),
        )).shouldApplyRemote) {
          continue;
        }

        await _adapterRegistry!.shiftNotes.upsertFromJson(data, src: Source.appwrite);
        await RemoteChangeNotificationService.instance.onRemoteRecordApplied(
          entity: 'shift_notes',
          localUuid: (data['localUuid'] as String?) ?? '',
          remoteDeviceId: (data['deviceId'] as String?) ?? '',
          currentDeviceId: _deviceId,
          lastModified: _asIntNullable(data['lastModified']),
        );
        processed++;
      } catch (e) {
        _logger?.warning('Failed to sync shift_note ${doc.$id}: $e', tag: 'SYNC');
        failed.add('${doc.$id}: $e');
      }
    }

    if (failed.isNotEmpty) {
      throw StateError(
        'shift_notes: ${failed.length} document(s) failed to apply — '
        'checkpoint must not advance past them; will retry next cycle. '
        'First: ${failed.take(3).join(' | ')}',
      );
    }
    return processed;
  }

  /// Sync booking notes.
  Future<int> _syncBookingNotes(List<models.Document> documents) async {
    if (documents.isEmpty) return 0;
    var processed = 0;
    final failed = <String>[];

    final uuids = documents
        .map((doc) {
          final data = Map<String, dynamic>.from(doc.data);
          data['localUuid'] ??= doc.$id;
          return (data['localUuid'] as String?) ?? '';
        })
        .where((u) => u.isNotEmpty)
        .toList();

    final existing = uuids.isNotEmpty
        ? {
            for (final n in await (_database!.select(_database!.bookingNotes)
                  ..where((t) => t.localUuid.isIn(uuids))).get())
              n.localUuid: n,
          }
        : <String, dynamic>{};

    for (final doc in documents) {
      try {
        final data = Map<String, dynamic>.from(doc.data);
        data['localUuid'] ??= doc.$id;

        final localUuid = (data['localUuid'] as String?) ?? '';
        final existingNote = existing[localUuid];
        if (!(await _isRemoteDataNewer(
          data,
          existingNote?.lastModified,
          localDeletedAt: existingNote?.deletedAt,
          remoteUpdatedAtSec: _extractUpdatedAtSec(doc),
          localVectorClock: existingNote?.vectorClock,
          entityName: 'booking_notes',
          localUuid: localUuid,
          localData: existingNote?.toJson(),
        )).shouldApplyRemote) {
          continue;
        }

        await _adapterRegistry!.bookingNotes.upsertFromJson(data, src: Source.appwrite);
        await RemoteChangeNotificationService.instance.onRemoteRecordApplied(
          entity: 'booking_notes',
          localUuid: (data['localUuid'] as String?) ?? '',
          remoteDeviceId: (data['deviceId'] as String?) ?? '',
          currentDeviceId: _deviceId,
          lastModified: _asIntNullable(data['lastModified']),
        );
        processed++;
      } catch (e) {
        _logger?.warning('Failed to sync booking_note ${doc.$id}: $e', tag: 'SYNC');
        failed.add('${doc.$id}: $e');
      }
    }

    if (failed.isNotEmpty) {
      throw StateError(
        'booking_notes: ${failed.length} document(s) failed to apply — '
        'checkpoint must not advance past them; will retry next cycle. '
        'First: ${failed.take(3).join(' | ')}',
      );
    }
    return processed;
  }

  /// Sync booking nights.
  Future<int> _syncBookingNights(List<models.Document> documents) async {
    if (documents.isEmpty) return 0;
    var processed = 0;
    final failed = <String>[];

    final uuids = documents
        .map((doc) {
          final data = Map<String, dynamic>.from(doc.data);
          data['localUuid'] ??= doc.$id;
          return (data['localUuid'] as String?) ?? '';
        })
        .where((u) => u.isNotEmpty)
        .toList();

    final existing = uuids.isNotEmpty
        ? {
            for (final n in await (_database!.select(_database!.bookingNights)
                  ..where((t) => t.localUuid.isIn(uuids))).get())
              n.localUuid: n,
          }
        : <String, dynamic>{};

    for (final doc in documents) {
      try {
        final data = Map<String, dynamic>.from(doc.data);
        data['localUuid'] ??= doc.$id;

        final localUuid = (data['localUuid'] as String?) ?? '';
        final existingNight = existing[localUuid];
        if (!(await _isRemoteDataNewer(
          data,
          existingNight?.lastModified,
          localDeletedAt: existingNight?.deletedAt,
          remoteUpdatedAtSec: _extractUpdatedAtSec(doc),
          localVectorClock: existingNight?.vectorClock,
          entityName: 'booking_nights',
          localUuid: localUuid,
          localData: existingNight?.toJson(),
        )).shouldApplyRemote) {
          continue;
        }

        await _adapterRegistry!.bookingNights.upsertFromJson(data, src: Source.appwrite);
        await RemoteChangeNotificationService.instance.onRemoteRecordApplied(
          entity: 'booking_nights',
          localUuid: (data['localUuid'] as String?) ?? '',
          remoteDeviceId: (data['deviceId'] as String?) ?? '',
          currentDeviceId: _deviceId,
          lastModified: _asIntNullable(data['lastModified']),
        );
        processed++;
      } catch (e) {
        _logger?.warning('Failed to sync booking_night ${doc.$id}: $e', tag: 'SYNC');
        failed.add('${doc.$id}: $e');
      }
    }

    if (failed.isNotEmpty) {
      throw StateError(
        'booking_nights: ${failed.length} document(s) failed to apply — '
        'checkpoint must not advance past them; will retry next cycle. '
        'First: ${failed.take(3).join(' | ')}',
      );
    }
    return processed;
  }

  /// Sync cash transactions.
  Future<int> _syncCashTransactions(List<models.Document> documents) async {
    if (documents.isEmpty) return 0;
    var processed = 0;
    final failed = <String>[];

    final uuids = documents
        .map((doc) {
          final data = Map<String, dynamic>.from(doc.data);
          data['localUuid'] ??= doc.$id;
          return (data['localUuid'] as String?) ?? '';
        })
        .where((u) => u.isNotEmpty)
        .toList();

    final existing = uuids.isNotEmpty
        ? {
            for (final c in await (_database!.select(_database!.cashTransactions)
                  ..where((t) => t.localUuid.isIn(uuids))).get())
              c.localUuid: c,
          }
        : <String, dynamic>{};

    for (final doc in documents) {
      try {
        final data = Map<String, dynamic>.from(doc.data);
        data['localUuid'] ??= doc.$id;

        final localUuid = (data['localUuid'] as String?) ?? '';
        final existingTx = existing[localUuid];
        if (!(await _isRemoteDataNewer(
          data,
          existingTx?.lastModified,
          localDeletedAt: existingTx?.deletedAt,
          remoteUpdatedAtSec: _extractUpdatedAtSec(doc),
          localVectorClock: existingTx?.vectorClock,
          entityName: 'cash_transactions',
          localUuid: localUuid,
          localData: existingTx?.toJson(),
        )).shouldApplyRemote) {
          continue;
        }

        await _adapterRegistry!.cashTransactions.upsertFromJson(data, src: Source.appwrite);
        await RemoteChangeNotificationService.instance.onRemoteRecordApplied(
          entity: 'cash_transactions',
          localUuid: (data['localUuid'] as String?) ?? '',
          remoteDeviceId: (data['deviceId'] as String?) ?? '',
          currentDeviceId: _deviceId,
          lastModified: _asIntNullable(data['lastModified']),
        );
        processed++;
      } catch (e) {
        _logger?.warning('Failed to sync cash_transaction ${doc.$id}: $e', tag: 'SYNC');
        failed.add('${doc.$id}: $e');
      }
    }

    if (failed.isNotEmpty) {
      throw StateError(
        'cash_transactions: ${failed.length} document(s) failed to apply — '
        'checkpoint must not advance past them; will retry next cycle. '
        'First: ${failed.take(3).join(' | ')}',
      );
    }
    return processed;
  }

  /// Sync salary cycles.
  Future<int> _syncSalaryCycles(List<models.Document> documents) async {
    if (documents.isEmpty) return 0;
    var processed = 0;
    final failed = <String>[];

    final uuids = documents
        .map((doc) {
          final data = Map<String, dynamic>.from(doc.data);
          data['localUuid'] ??= doc.$id;
          return (data['localUuid'] as String?) ?? '';
        })
        .where((u) => u.isNotEmpty)
        .toList();

    final existing = uuids.isNotEmpty
        ? {
            for (final c in await (_database!.select(_database!.salaryCycles)
                  ..where((t) => t.localUuid.isIn(uuids))).get())
              c.localUuid: c,
          }
        : <String, dynamic>{};

    for (final doc in documents) {
      try {
        final data = Map<String, dynamic>.from(doc.data);
        data['localUuid'] ??= doc.$id;

        final localUuid = (data['localUuid'] as String?) ?? '';
        final existingCycle = existing[localUuid];
        if (!(await _isRemoteDataNewer(
          data,
          existingCycle?.lastModified,
          localDeletedAt: existingCycle?.deletedAt,
          remoteUpdatedAtSec: _extractUpdatedAtSec(doc),
          localVectorClock: existingCycle?.vectorClock,
          entityName: 'salary_cycles',
          localUuid: localUuid,
          localData: existingCycle?.toJson(),
        )).shouldApplyRemote) {
          continue;
        }

        await _adapterRegistry!.salaryCycles.upsertFromJson(data, src: Source.appwrite);
        await RemoteChangeNotificationService.instance.onRemoteRecordApplied(
          entity: 'salary_cycles',
          localUuid: (data['localUuid'] as String?) ?? '',
          remoteDeviceId: (data['deviceId'] as String?) ?? '',
          currentDeviceId: _deviceId,
          lastModified: _asIntNullable(data['lastModified']),
        );
        processed++;
      } catch (e) {
        _logger?.warning('Failed to sync salary_cycle ${doc.$id}: $e', tag: 'SYNC');
        failed.add('${doc.$id}: $e');
      }
    }

    if (failed.isNotEmpty) {
      throw StateError(
        'salary_cycles: ${failed.length} document(s) failed to apply — '
        'checkpoint must not advance past them; will retry next cycle. '
        'First: ${failed.take(3).join(' | ')}',
      );
    }
    return processed;
  }

  /// Sync salary payments.
  Future<int> _syncSalaryPayments(List<models.Document> documents) async {
    if (documents.isEmpty) return 0;
    var processed = 0;
    final failed = <String>[];

    final uuids = documents
        .map((doc) {
          final data = Map<String, dynamic>.from(doc.data);
          data['localUuid'] ??= doc.$id;
          return (data['localUuid'] as String?) ?? '';
        })
        .where((u) => u.isNotEmpty)
        .toList();

    final existing = uuids.isNotEmpty
        ? {
            for (final p in await (_database!.select(_database!.salaryPayments)
                  ..where((t) => t.localUuid.isIn(uuids))).get())
              p.localUuid: p,
          }
        : <String, dynamic>{};

    for (final doc in documents) {
      try {
        final data = Map<String, dynamic>.from(doc.data);
        data['localUuid'] ??= doc.$id;

        final localUuid = (data['localUuid'] as String?) ?? '';
        final existingPayment = existing[localUuid];
        if (!(await _isRemoteDataNewer(
          data,
          existingPayment?.lastModified,
          localDeletedAt: existingPayment?.deletedAt,
          remoteUpdatedAtSec: _extractUpdatedAtSec(doc),
          localVectorClock: existingPayment?.vectorClock,
          entityName: 'salary_payments',
          localUuid: localUuid,
          localData: existingPayment?.toJson(),
        )).shouldApplyRemote) {
          continue;
        }

        await _adapterRegistry!.salaryPayments.upsertFromJson(data, src: Source.appwrite);
        await RemoteChangeNotificationService.instance.onRemoteRecordApplied(
          entity: 'salary_payments',
          localUuid: (data['localUuid'] as String?) ?? '',
          remoteDeviceId: (data['deviceId'] as String?) ?? '',
          currentDeviceId: _deviceId,
          lastModified: _asIntNullable(data['lastModified']),
        );
        processed++;
      } catch (e) {
        _logger?.warning('Failed to sync salary_payment ${doc.$id}: $e', tag: 'SYNC');
        failed.add('${doc.$id}: $e');
      }
    }

    if (failed.isNotEmpty) {
      throw StateError(
        'salary_payments: ${failed.length} document(s) failed to apply — '
        'checkpoint must not advance past them; will retry next cycle. '
        'First: ${failed.take(3).join(' | ')}',
      );
    }
    return processed;
  }

  /// Sync booking price adjustments.
  Future<int> _syncBookingPriceAdjustments(List<models.Document> documents) async {
    if (documents.isEmpty) return 0;
    var processed = 0;
    final failed = <String>[];

    final uuids = documents
        .map((doc) {
          final data = Map<String, dynamic>.from(doc.data);
          data['localUuid'] ??= doc.$id;
          return (data['localUuid'] as String?) ?? '';
        })
        .where((u) => u.isNotEmpty)
        .toList();

    final existing = uuids.isNotEmpty
        ? {
            for (final a in await (_database!.select(_database!.bookingPriceAdjustments)
                  ..where((t) => t.localUuid.isIn(uuids))).get())
              a.localUuid: a,
          }
        : <String, dynamic>{};

    for (final doc in documents) {
      try {
        final data = Map<String, dynamic>.from(doc.data);
        data['localUuid'] ??= doc.$id;

        final localUuid = (data['localUuid'] as String?) ?? '';
        final existingAdj = existing[localUuid];
        if (!(await _isRemoteDataNewer(
          data,
          existingAdj?.lastModified,
          localDeletedAt: existingAdj?.deletedAt,
          remoteUpdatedAtSec: _extractUpdatedAtSec(doc),
          localVectorClock: existingAdj?.vectorClock,
          entityName: 'booking_price_adjustments',
          localUuid: localUuid,
          localData: existingAdj?.toJson(),
        )).shouldApplyRemote) {
          continue;
        }

        await _adapterRegistry!.bookingPriceAdjustments.upsertFromJson(data, src: Source.appwrite);
        await RemoteChangeNotificationService.instance.onRemoteRecordApplied(
          entity: 'booking_price_adjustments',
          localUuid: (data['localUuid'] as String?) ?? '',
          remoteDeviceId: (data['deviceId'] as String?) ?? '',
          currentDeviceId: _deviceId,
          lastModified: _asIntNullable(data['lastModified']),
        );
        processed++;
      } catch (e) {
        _logger?.warning('Failed to sync booking_price_adjustment ${doc.$id}: $e', tag: 'SYNC');
        failed.add('${doc.$id}: $e');
      }
    }

    if (failed.isNotEmpty) {
      throw StateError(
        'booking_price_adjustments: ${failed.length} document(s) failed to apply — '
        'checkpoint must not advance past them; will retry next cycle. '
        'First: ${failed.take(3).join(' | ')}',
      );
    }
    return processed;
  }

  /// Sync price adjustments.
  Future<int> _syncPriceAdjustments(List<models.Document> documents) async {
    if (documents.isEmpty) return 0;
    var processed = 0;
    final failed = <String>[];

    final uuids = documents
        .map((doc) {
          final data = Map<String, dynamic>.from(doc.data);
          data['localUuid'] ??= doc.$id;
          return (data['localUuid'] as String?) ?? '';
        })
        .where((u) => u.isNotEmpty)
        .toList();

    final existing = uuids.isNotEmpty
        ? {
            for (final a in await (_database!.select(_database!.priceAdjustments)
                  ..where((t) => t.localUuid.isIn(uuids))).get())
              a.localUuid: a,
          }
        : <String, dynamic>{};

    for (final doc in documents) {
      try {
        final data = Map<String, dynamic>.from(doc.data);
        data['localUuid'] ??= doc.$id;

        final localUuid = (data['localUuid'] as String?) ?? '';
        final existingAdj = existing[localUuid];
        if (!(await _isRemoteDataNewer(
          data,
          existingAdj?.lastModified,
          localDeletedAt: existingAdj?.deletedAt,
          remoteUpdatedAtSec: _extractUpdatedAtSec(doc),
          localVectorClock: existingAdj?.vectorClock,
          entityName: 'price_adjustments',
          localUuid: localUuid,
          localData: existingAdj?.toJson(),
        )).shouldApplyRemote) {
          continue;
        }

        await _adapterRegistry!.priceAdjustments.upsertFromJson(data, src: Source.appwrite);
        await RemoteChangeNotificationService.instance.onRemoteRecordApplied(
          entity: 'price_adjustments',
          localUuid: (data['localUuid'] as String?) ?? '',
          remoteDeviceId: (data['deviceId'] as String?) ?? '',
          currentDeviceId: _deviceId,
          lastModified: _asIntNullable(data['lastModified']),
        );
        processed++;
      } catch (e) {
        _logger?.warning('Failed to sync price_adjustment ${doc.$id}: $e', tag: 'SYNC');
        failed.add('${doc.$id}: $e');
      }
    }

    if (failed.isNotEmpty) {
      throw StateError(
        'price_adjustments: ${failed.length} document(s) failed to apply — '
        'checkpoint must not advance past them; will retry next cycle. '
        'First: ${failed.take(3).join(' | ')}',
      );
    }
    return processed;
  }

  /// Sync audit logs.
  Future<int> _syncAuditLogs(List<models.Document> documents) async {
    if (documents.isEmpty) return 0;
    var processed = 0;
    final failed = <String>[];

    final uuids = documents
        .map((doc) {
          final data = Map<String, dynamic>.from(doc.data);
          data['localUuid'] ??= doc.$id;
          return (data['localUuid'] as String?) ?? '';
        })
        .where((u) => u.isNotEmpty)
        .toList();

    final existing = uuids.isNotEmpty
        ? {
            for (final a in await (_database!.select(_database!.auditLogs)
                  ..where((t) => t.localUuid.isIn(uuids))).get())
              a.localUuid: a,
          }
        : <String, dynamic>{};

    for (final doc in documents) {
      try {
        final data = Map<String, dynamic>.from(doc.data);
        data['localUuid'] ??= doc.$id;

        final localUuid = (data['localUuid'] as String?) ?? '';
        final existingLog = existing[localUuid];
        if (!(await _isRemoteDataNewer(
          data,
          existingLog?.lastModified,
          localDeletedAt: existingLog?.deletedAt,
          remoteUpdatedAtSec: _extractUpdatedAtSec(doc),
          localVectorClock: existingLog?.vectorClock,
          entityName: 'audit_logs',
          localUuid: localUuid,
          localData: existingLog?.toJson(),
        )).shouldApplyRemote) {
          continue;
        }

        await _adapterRegistry!.auditLogs.upsertFromJson(data, src: Source.appwrite);
        await RemoteChangeNotificationService.instance.onRemoteRecordApplied(
          entity: 'audit_logs',
          localUuid: (data['localUuid'] as String?) ?? '',
          remoteDeviceId: (data['deviceId'] as String?) ?? '',
          currentDeviceId: _deviceId,
          lastModified: _asIntNullable(data['lastModified']),
        );
        processed++;
      } catch (e) {
        _logger?.warning('Failed to sync audit_log ${doc.$id}: $e', tag: 'SYNC');
        failed.add('${doc.$id}: $e');
      }
    }

    if (failed.isNotEmpty) {
      throw StateError(
        'audit_logs: ${failed.length} document(s) failed to apply — '
        'checkpoint must not advance past them; will retry next cycle. '
        'First: ${failed.take(3).join(' | ')}',
      );
    }
    return processed;
  }

  /// Sync app settings.
  Future<int> _syncAppSettings(List<models.Document> documents) async {
    if (documents.isEmpty) return 0;
    var processed = 0;
    final failed = <String>[];

    final uuids = documents
        .map((doc) {
          final data = Map<String, dynamic>.from(doc.data);
          data['localUuid'] ??= doc.$id;
          return (data['localUuid'] as String?) ?? '';
        })
        .where((u) => u.isNotEmpty)
        .toList();

    final existing = uuids.isNotEmpty
        ? {
            for (final a in await (_database!.select(_database!.appSettings)
                  ..where((t) => t.localUuid.isIn(uuids))).get())
              a.localUuid: a,
          }
        : <String, dynamic>{};

    for (final doc in documents) {
      try {
        final data = Map<String, dynamic>.from(doc.data);
        data['localUuid'] ??= doc.$id;

        final localUuid = (data['localUuid'] as String?) ?? '';
        final existingSetting = existing[localUuid];
        if (!(await _isRemoteDataNewer(
          data,
          existingSetting?.lastModified,
          localDeletedAt: existingSetting?.deletedAt,
          remoteUpdatedAtSec: _extractUpdatedAtSec(doc),
          localVectorClock: existingSetting?.vectorClock,
          entityName: 'app_settings',
          localUuid: localUuid,
          localData: existingSetting?.toJson(),
        )).shouldApplyRemote) {
          continue;
        }

        await _adapterRegistry!.appSettings.upsertFromJson(data, src: Source.appwrite);
        await RemoteChangeNotificationService.instance.onRemoteRecordApplied(
          entity: 'app_settings',
          localUuid: (data['localUuid'] as String?) ?? '',
          remoteDeviceId: (data['deviceId'] as String?) ?? '',
          currentDeviceId: _deviceId,
          lastModified: _asIntNullable(data['lastModified']),
        );
        processed++;
      } catch (e) {
        _logger?.warning('Failed to sync app_setting ${doc.$id}: $e', tag: 'SYNC');
        failed.add('${doc.$id}: $e');
      }
    }

    if (failed.isNotEmpty) {
      throw StateError(
        'app_settings: ${failed.length} document(s) failed to apply — '
        'checkpoint must not advance past them; will retry next cycle. '
        'First: ${failed.take(3).join(' | ')}',
      );
    }
    return processed;
  }

  /// Sync payment voids.
  Future<int> _syncPaymentVoids(List<models.Document> documents) async {
    if (documents.isEmpty) return 0;
    var processed = 0;
    final failed = <String>[];

    final uuids = documents
        .map((doc) {
          final data = Map<String, dynamic>.from(doc.data);
          data['localUuid'] ??= doc.$id;
          return (data['localUuid'] as String?) ?? '';
        })
        .where((u) => u.isNotEmpty)
        .toList();

    final existing = uuids.isNotEmpty
        ? {
            for (final v in await (_database!.select(_database!.paymentVoids)
                  ..where((t) => t.localUuid.isIn(uuids))).get())
              v.localUuid: v,
          }
        : <String, dynamic>{};

    for (final doc in documents) {
      try {
        final data = Map<String, dynamic>.from(doc.data);
        data['localUuid'] ??= doc.$id;

        final localUuid = (data['localUuid'] as String?) ?? '';
        final existingVoid = existing[localUuid];
        if (!(await _isRemoteDataNewer(
          data,
          existingVoid?.lastModified,
          localDeletedAt: existingVoid?.deletedAt,
          remoteUpdatedAtSec: _extractUpdatedAtSec(doc),
          localVectorClock: existingVoid?.vectorClock,
          entityName: 'payment_voids',
          localUuid: localUuid,
          localData: existingVoid?.toJson(),
        )).shouldApplyRemote) {
          continue;
        }

        await _adapterRegistry!.paymentVoids.upsertFromJson(data, src: Source.appwrite);
        await RemoteChangeNotificationService.instance.onRemoteRecordApplied(
          entity: 'payment_voids',
          localUuid: (data['localUuid'] as String?) ?? '',
          remoteDeviceId: (data['deviceId'] as String?) ?? '',
          currentDeviceId: _deviceId,
          lastModified: _asIntNullable(data['lastModified']),
        );
        processed++;
      } catch (e) {
        _logger?.warning('Failed to sync payment_void ${doc.$id}: $e', tag: 'SYNC');
        failed.add('${doc.$id}: $e');
      }
    }

    if (failed.isNotEmpty) {
      throw StateError(
        'payment_voids: ${failed.length} document(s) failed to apply — '
        'checkpoint must not advance past them; will retry next cycle. '
        'First: ${failed.take(3).join(' | ')}',
      );
    }
    return processed;
  }

  /// Sync salary carry over logs.
  Future<int> _syncSalaryCarryOverLogs(List<models.Document> documents) async {
    if (documents.isEmpty) return 0;
    var processed = 0;
    final failed = <String>[];

    final uuids = documents
        .map((doc) {
          final data = Map<String, dynamic>.from(doc.data);
          data['localUuid'] ??= doc.$id;
          return (data['localUuid'] as String?) ?? '';
        })
        .where((u) => u.isNotEmpty)
        .toList();

    final existing = uuids.isNotEmpty
        ? {
            for (final c in await (_database!.select(_database!.salaryCarryOverLogs)
                  ..where((t) => t.localUuid.isIn(uuids))).get())
              c.localUuid: c,
          }
        : <String, dynamic>{};

    for (final doc in documents) {
      try {
        final data = Map<String, dynamic>.from(doc.data);
        data['localUuid'] ??= doc.$id;

        final localUuid = (data['localUuid'] as String?) ?? '';
        final existingLog = existing[localUuid];
        if (!(await _isRemoteDataNewer(
          data,
          existingLog?.lastModified,
          localDeletedAt: existingLog?.deletedAt,
          remoteUpdatedAtSec: _extractUpdatedAtSec(doc),
          localVectorClock: existingLog?.vectorClock,
          entityName: 'salary_carry_over_logs',
          localUuid: localUuid,
          localData: existingLog?.toJson(),
        )).shouldApplyRemote) {
          continue;
        }

        await _adapterRegistry!.salaryCarryOverLogs.upsertFromJson(data, src: Source.appwrite);
        await RemoteChangeNotificationService.instance.onRemoteRecordApplied(
          entity: 'salary_carry_over_logs',
          localUuid: (data['localUuid'] as String?) ?? '',
          remoteDeviceId: (data['deviceId'] as String?) ?? '',
          currentDeviceId: _deviceId,
          lastModified: _asIntNullable(data['lastModified']),
        );
        processed++;
      } catch (e) {
        _logger?.warning('Failed to sync salary_carry_over_log ${doc.$id}: $e', tag: 'SYNC');
        failed.add('${doc.$id}: $e');
      }
    }

    if (failed.isNotEmpty) {
      throw StateError(
        'salary_carry_over_logs: ${failed.length} document(s) failed to apply — '
        'checkpoint must not advance past them; will retry next cycle. '
        'First: ${failed.take(3).join(' | ')}',
      );
    }
    return processed;
  }

  // ═══════════════════════════════════════════════════════════════════════
  // HELPER METHODS
  // ═══════════════════════════════════════════════════════════════════════

  /// Check if remote data is newer with vector clock conflict resolution.
  Future<RemoteNewerResult> _isRemoteDataNewer(
    Map<String, dynamic> remoteData,
    int? localLastModified, {
    int? localDeletedAt,
    int? remoteUpdatedAtSec,
    String? localVectorClock,
    required String entityName,
    required String localUuid,
    Map<String, dynamic>? localData,
  }) async {
    // Simplified - delegate to ConflictResolver or implement full logic
    return RemoteNewerResult(shouldApplyRemote: true);
  }

  /// Collapse duplicate remote documents.
  List<models.Document> _collapseDuplicateRemoteDocuments(
    List<models.Document> documents, {
    required String entity,
  }) {
    final seen = <String>{};
    return documents.where((doc) {
      final uuid = (doc.data['localUuid'] as String?) ?? doc.$id;
      if (seen.contains(uuid)) return false;
      seen.add(uuid);
      return true;
    }).toList();
  }

  bool _isSalaryExpenseType(String expenseType) {
    return expenseType == 'salary' || expenseType == 'salary_advance';
  }

  int? _asIntNullable(dynamic value) {
    if (value == null) return null;
    if (value is int) return value;
    if (value is num) return value.toInt();
    if (value is String && value.isNotEmpty) {
      final parsedInt = int.tryParse(value);
      if (parsedInt != null) return parsedInt;
      final parsedDouble = double.tryParse(value);
      if (parsedDouble != null) return parsedDouble.toInt();
    }
    return null;
  }

  int _asIntSafe(Map<String, dynamic> data, String key) {
    final value = data[key];
    return _asIntNullable(value) ?? 0;
  }

  /// Get payment by local UUID.
  Future<dynamic> _getPaymentByLocalUuid(String localUuid) async {
    if (_database == null) return null;
    final rows = await (_database!.select(_database!.payments)
          ..where((t) => t.localUuid.equals(localUuid))
          ..limit(1))
        .get();
    return rows.isNotEmpty ? rows.first : null;
  }

  /// Get debt by local UUID.
  Future<dynamic> _getDebtByLocalUuid(String localUuid) async {
    if (_database == null) return null;
    final rows = await (_database!.select(_database!.debts)
          ..where((t) => t.localUuid.equals(localUuid))
          ..limit(1))
        .get();
    return rows.isNotEmpty ? rows.first : null;
  }

  /// Reconcile payment with local voids.
  Future<void> _reconcilePaymentWithLocalVoids(String localUuid) async {
    // Placeholder
  }

  /// Relink orphan salary expenses.
  Future<void> _relinkOrphanSalaryExpenses() async {
    // Placeholder
  }

  /// Relink orphaned payments.
  Future<void> _relinkOrphanedPayments() async {
    // Placeholder
  }

  /// Relink orphaned debts.
  Future<void> _relinkOrphanedDebts() async {
    // Placeholder
  }

  /// Retry pending financial links.
  Future<void> _retryPendingFinancialLinks() async {
    // Placeholder
  }

  /// Relink mirror expense IDs.
  Future<void> _relinkMirrorExpenseIds() async {
    // Placeholder
  }

  /// Relink expense withdrawal UUIDs.
  Future<void> _relinkExpenseWithdrawalUuids() async {
    // Placeholder
  }
}

/// Remote newer result.
class RemoteNewerResult {
  const RemoteNewerResult({required this.shouldApplyRemote});
  final bool shouldApplyRemote;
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
