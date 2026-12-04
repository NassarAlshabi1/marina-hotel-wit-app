# Phase 4: Split AppwriteSyncManager (12,583 → ~4,000 lines)

## Objective
Split `lib/services/appwrite_sync_manager.dart` (12,583 lines, god object) into focused engines.

## Target Architecture
```
lib/services/sync/
├── appwrite_sync_manager.dart    (~500 lines — orchestrator)
├── push_engine.dart              (~2,000 lines)
├── pull_engine.dart              (~2,500 lines)
├── conflict_resolver.dart        (~1,500 lines)
├── outbox_manager.dart           (~1,000 lines)
├── device_registration.dart      (~500 lines)
├── sync_metrics.dart             (already exists)
└── sync_constants.dart           (already exists)
```

## Steps (Incremental — one per commit)

### Step 1: Extract PushEngine
- Move `pushLocalChanges()`, `_pushAllEntities()`, `_process...Entry`, `_enableDebouncedPush`, `_runInitialSeedIfNeeded`
- Move `_enqueueMergedForCloudPush`, `_occPushCheck`
- Keep facade calling `PushEngine.instance.push()`
- Run CI after: `flutter analyze` + `flutter test`

### Step 2: Extract PullEngine
- Move `pullRemoteChanges()`, `pullOnForegroundIfDue()`, `_pullRemoteChangesDetailed()`
- Move `_buildPullTasks()`, `_applyPullDocumentsWithIdentityGuard`, `_isRemoteDataNewer`
- Keep facade calling `PullEngine.instance.pull()`

### Step 3: Extract ConflictResolver
- Move vector clock logic, `_checkAndResolveConflict`, `_enqueueMergedForCloudPush`
- Keep facade calling `ConflictResolver.instance.resolve()`

### Step 4: Extract OutboxManager
- Move outbox queue management, stuck recovery, cleanup
- Keep facade calling `OutboxManager.instance.process()`

### Step 5: Extract DeviceRegistration
- Move `registerDevice()`, device identity, `_currentDeviceId`
- Keep facade calling `DeviceRegistration.instance.register()`

### Step 6: Thin Orchestrator
- `AppwriteSyncManager` becomes ~500 line facade
- Delegates to PushEngine, PullEngine, ConflictResolver, OutboxManager

## Risk Assessment
- **High risk** — 12K lines, many interdependencies
- **Mitigation:** Extract one engine at a time, run CI after each
- **Estimated effort:** 2-3 weeks (with tests)

## Current Status
- [x] Step 1: Extract PushEngine (skeleton + helpers + occPushCheck + pushTombstone + VC helpers + _pushAllEntities + 24 _process*Entry)
- [~] Step 2: Extract PullEngine (skeleton + pullRemoteChanges + _pullRemoteChangesDetailed + _buildPullTasks + _applyPullDocumentsWithIdentityGuard + _extractUpdatedAtSec, ~50 _sync* methods pending)
- [x] Step 3: Extract ConflictResolver (skeleton + VC read/write/bump + checkAndResolveConflict + enqueueMergedForCloudPush + supersedeConflictingOutboxOps + logConcurrentConflict)
- [x] Step 4: Extract OutboxManager (skeleton + process + reclaimForPush + cleanup + countUndelivered + hasPendingEntries + markDeliveredToPrimary + setError + takeBatch)
- [x] Step 5: DeviceRegistration (already exists as DeviceRegistrar)
- [x] Step 6: Thin Orchestrator (AppwriteSyncManager facade delegating to all engines)
- [ ] CI passes
- [ ] Performance verified on weak device (1GB RAM)
