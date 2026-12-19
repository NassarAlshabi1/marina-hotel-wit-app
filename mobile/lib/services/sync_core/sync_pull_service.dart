// ignore_for_file: unused_element, deprecated_member_use
import 'dart:async';
import 'dart:convert';

import 'package:appwrite/appwrite.dart';
import 'package:collection/collection.dart';
import 'package:drift/drift.dart' as drift;
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../appwrite_config.dart';
import '../appwrite_logger.dart';
import '../appwrite_service.dart';
import '../daos/ancestor_cache_dao.dart';
import '../daos/outbox_dao.dart';
import '../local_db.dart';
import '../vector_clock_service.dart';

/// خدمة سحب التغييرات من Appwrite Cloud إلى القاعدة المحلية
///
/// ✅ Audit Fix (2026-08-06): تمت إضافة `checkAndResolveConflict` — منطق
/// كشف وحل التعارضات الذي كان مُلصقاً في 17 موقعاً في AppwriteSyncManager.
/// الآن SyncPullService هو المسؤول الوحيد عن:
///   - بناء delta queries
///   - إدارة pull timestamps
///   - **كشف وحل التعارضات** (جديد)
///
/// AppwriteSyncManager._isRemoteDataNewer يُفوّض الآن إلى
/// `_pullService.checkAndResolveConflict(...)`.
class SyncPullService {
  SyncPullService({
    required this.appwriteService,
    required this.database,
    required this.outboxDao,
    AppwriteLogger? logger,
  }) : _logger = logger ?? AppwriteLogger(),
       _ancestorCacheDao = null;

  final AppwriteService appwriteService;
  final AppDatabase database;
  final OutboxDao outboxDao;
  final AppwriteLogger _logger;

  /// مخزن الأسلاف القديم. يبقى الحقن لأجل توافق المستدعين الحاليين؛ سياسة
  /// التعارض الحالية لا تعتمد عليه، بل تختار أحدث lastModified تلقائياً.
  AncestorCacheDao? _ancestorCacheDao;

  /// وصول تشخيصي للـ ancestor cache المُحقن (يمنع unused_field مع بقاء
  /// عقد الحقن [setAncestorCacheDao] كما هو للمستدعين الحاليين).
  // ignore: unused_field
  AncestorCacheDao? get ancestorCacheDiagnostics => _ancestorCacheDao;

  /// ✅ Audit Fix: deviceId الحالي (لـ LWW tie-break).
  String? _currentDeviceId;

  /// ✅ Unified Pull: حقن مخزن الـ checkpoints من AppwriteSyncManager.
  /// ملاحظة (2026-08-31): أُزيل حقل _checkpointStore وsetter الخاص به —
  /// كانا يُكتبان ولا يُقرآن أبداً (unused_field). المحرك الموحد
  /// (UnifiedPullEngine) يحتفظ بالمخزن مباشرة ولا يحتاج هذه الخدمة إليه.

  /// ✅ Audit Fix: حقن AncestorCacheDao من AppwriteSyncManager.
  /// هذا يسمح لـ SyncPullService بالوصول إلى الـ ancestor cache
  /// بدون إنشاء instance منفصل (يضمن استخدام نفس الـ DAO).
  void setAncestorCacheDao(AncestorCacheDao dao, {String? deviceId}) {
    _ancestorCacheDao = dao;
    _currentDeviceId = deviceId;
  }

  // ── Conflict Detection & Resolution ──────────────────────────────────

  /// كشف التعارضات وحلها تلقائياً.
  ///
  /// هذه الدالة هي القلب المنطقي للمزامنة — تحدد ما إذا كان يجب تطبيق
  /// البيانات البعيدة. عند التعارض المتزامن تحفظ الطرفين وتطبق LWW،
  /// وتستخدم معرف الجهاز ومحتوى النسخة لكسر تعادل الطوابع الزمنية.
  ///
  /// المعاملات:
  /// - [remoteData] — بيانات المستند البعيد (من Appwrite).
  /// - [localLastModified] — timestamp آخر تعديل محلي (epoch seconds).
  /// - [localDeletedAt] — timestamp الحذف المحلي (null إذا غير محذوف).
  /// - [remoteUpdatedAtSec] — `$updatedAt` من Appwrite (seconds).
  /// - [localVectorClock] — VC المحلي (JSON string).
  /// - [entityName] — اسم الكيان لتسجيل التعارض.
  /// - [localUuid] — UUID المحلي للسجل.
  /// - [localData] — البيانات المحلية الكاملة لحفظ نسختي التعارض.
  ///
  /// Returns: [RemoteCheckResult] مع `shouldApplyRemote` وبيانات الدمج.
  Future<RemoteCheckResult> checkAndResolveConflict(
    Map<String, dynamic> remoteData,
    int? localLastModified, {
    int? localDeletedAt,
    int? remoteUpdatedAtSec,
    String? localVectorClock,
    String? entityName,
    String? localUuid,
    Map<String, dynamic>? localData,
  }) async {
    // 1) حماية الحذف المحلي (soft delete) — له أولوية أعلى
    if (localDeletedAt != null) {
      final remoteDeletedAt =
          _asIntNullable(remoteData['deletedAt']) ??
          _asIntNullable(remoteData['deleted_at']);
      if (remoteDeletedAt != null) {
        return const RemoteCheckResult(shouldApplyRemote: true);
      }
      return const RemoteCheckResult(shouldApplyRemote: false);
    }

    // ✅ Sync Safety Wave 4 (2026-08-12): Durable tombstone from remote.
    //
    // إذا كان البعيد يحتوي على `deletedAt` (tombstone) والمحلي غير محذوف،
    // يجب تطبيق الـ tombstone دائماً (تجاوز فحص الـ VC وtimestamp).
    //
    // السبب: جهاز-A حذف softly ورفع tombstone. جهاز-B لديه السجل نشطاً
    // محلياً ولا يعرف بالحذف. عند سحب الـ tombstone، يجب أن يُطبَّق لتوصيل
    // الحذف إلى جهاز-B. بدون هذا التجاوز، قد يفوز المحلي في مقارنة VC
    // (لأن جهاز-B قد يكون لديه VC أحدث من تعديل صغير) → السجل يبقى نشطاً
    // على جهاز-B رغم حذفه على الجهاز-A → resurrection.
    if (localDeletedAt == null) {
      final remoteDeletedAt =
          _asIntNullable(remoteData['deletedAt']) ??
          _asIntNullable(remoteData['deleted_at']);
      if (remoteDeletedAt != null && remoteDeletedAt > 0) {
        // ✅ تطبيق الـ tombstone دائماً (تجاوز VC وtimestamp)
        return const RemoteCheckResult(shouldApplyRemote: true);
      }
    }

    // 2) السجل غير موجود محلياً → يجب إضافته
    if (localLastModified == null) {
      return const RemoteCheckResult(shouldApplyRemote: true);
    }

    // 3) استخراج timestamp البعيد
    final remoteLastModified =
        _asIntNullable(remoteData['lastModified']) ??
        _asIntNullable(remoteData['last_modified']) ??
        _asIntNullable(remoteData['lastModifiedEpoch']);
    // استخدم أحدث طابع متاح؛ قد يكون lastModified وقت كتابة الجهاز، بينما
    // remoteUpdatedAtSec يعكس تحديث Appwrite اللاحق الذي يجب ألا نتجاهله.
    // يُستخدم هذا الأحدث في مسارات Vector Clock فقط؛ أما حسم LWW عند
    // غياب VC فيعتمد طابع محتوى البعيد نفسه (انظر أدناه)، لأن $updatedAt
    // وقت استلام الخادم يتجاوز lastModified طبيعياً، واعتماده وحده يجعل
    // كل إعادة سحب بلا تغييرات تعيد كتابة كل الصفوف إلى ما لا نهاية
    // (الصف المطبَّق يحفظ lastModified الأقدم فلا يتقدم أبداً نحوه).
    final effectiveRemoteTs = [
      remoteLastModified,
      remoteUpdatedAtSec,
    ].whereType<int>().fold<int?>(null, (latest, value) {
      return latest == null || value > latest ? value : latest;
    });
    final lwwRemoteTs = remoteLastModified ?? remoteUpdatedAtSec;

    if (effectiveRemoteTs == null) {
      // لا timestamp متاح → تطبيق البعيد كحل آمن
      _logger.debug(
        'checkAndResolveConflict: no remote timestamp — applying remote. '
        'uuid=$localUuid',
        tag: 'SYNC',
      );
      return const RemoteCheckResult(shouldApplyRemote: true);
    }

    // 4) Vector Clock comparison
    final remoteVcStr =
        (remoteData['vectorClock'] as String?) ??
        (remoteData['vector_clock'] as String?) ??
        '{}';

    // إذا كانت كلتا الساعتين فارغتين → LWW
    if ((localVectorClock == null ||
            localVectorClock.isEmpty ||
            localVectorClock == '{}') &&
        (remoteVcStr.isEmpty || remoteVcStr == '{}')) {
      final normalizedRemoteTs = _normalizeSyncEpoch(lwwRemoteTs!);
      final normalizedLocalTs = _normalizeSyncEpoch(localLastModified);
      if (normalizedRemoteTs != normalizedLocalTs) {
        return RemoteCheckResult(
          shouldApplyRemote: normalizedRemoteTs > normalizedLocalTs,
        );
      }
      // تعادل طابع المحتوى: تحديث Appwrite لاحق ($updatedAt) بمحتوى
      // مختلف فعلاً (تعديل خارج التطبيق لم يرفع lastModified) يُطبَّق،
      // أما إعادة سحب المحتوى نفسه فتُتخطى حتى تبقى idempotent.
      final serverUpdatedLater =
          remoteLastModified != null &&
          remoteUpdatedAtSec != null &&
          _normalizeSyncEpoch(remoteUpdatedAtSec) > normalizedLocalTs;
      return RemoteCheckResult(
        shouldApplyRemote:
            serverUpdatedLater &&
            localData != null &&
            !_remoteContentMatchesLocal(localData, remoteData),
      );
    }

    final localVc = VectorClock.fromString(localVectorClock ?? '{}');
    final remoteVc = VectorClock.fromString(remoteVcStr);

    if (kDebugMode && (localVc.isEmpty || remoteVc.isEmpty)) {
      _logger.info(
        'VC empty: entity=$entityName, uuid=$localUuid, '
        'localVc=${localVc.isEmpty ? "empty" : "non-empty"}, '
        'remoteVc=${remoteVc.isEmpty ? "empty" : "non-empty"}',
        tag: 'VC_HEALTH',
      );
    }

    // سجلات Appwrite القديمة قد تفتقد vectorClock. في هذه الحالة لا يمكن
    // إثبات السببية من VC أحادي الطرف، لذا نعود إلى LWW بدلاً من اعتبار
    // الساعة المحلية غير الفارغة أحدث دائماً وإسقاط تحديث بعيد أحدث.
    if (localVc.isEmpty || remoteVc.isEmpty) {
      // LWW بطابع محتوى البعيد لا بوقت استلام الخادم (انظر lwwRemoteTs).
      final normalizedRemoteTs = _normalizeSyncEpoch(lwwRemoteTs!);
      final normalizedLocalTs = _normalizeSyncEpoch(localLastModified);
      final remoteDeviceId = (remoteData['deviceId'] as String?) ?? '';
      final localDeviceId = _currentDeviceId ?? '';
      return RemoteCheckResult(
        shouldApplyRemote:
            normalizedRemoteTs > normalizedLocalTs ||
            (normalizedRemoteTs == normalizedLocalTs &&
                remoteDeviceId.compareTo(localDeviceId) < 0),
      );
    }

    final comparison = VectorClockComparator.compare(localVc, remoteVc);

    switch (comparison) {
      case VectorClockComparison.equal:
        // ✅ Fix (2026-08-08): لا نرفض السجل صامتاً عند تطابق الـ VC.
        // Appwrite لا يزيد الـ vectorClock تلقائياً عند التخزين، لذا قد يتطابق
        // VC رغم اختلاف البيانات الفعلية (مثل تغيّر status/actualCheckout).
        // اختلاف المحتوى هنا تعارض فعلي، لذلك يُحسم بالطابع الزمني نفسه.
        if (localData != null && !_contentEquals(localData, remoteData)) {
          final normalizedLocalTs = _normalizeSyncEpoch(localLastModified);
          final normalizedRemoteTs = _normalizeSyncEpoch(effectiveRemoteTs);
          final remoteWins = _remoteWinsLastWrite(
            remoteData: remoteData,
            localData: localData,
            localLastModified: localLastModified,
            remoteLastModified: effectiveRemoteTs,
          );
          if (entityName != null &&
              entityName.isNotEmpty &&
              localUuid != null &&
              localUuid.isNotEmpty) {
            await _persistConflictAndHoldOutbox(
              entity: entityName,
              uuid: localUuid,
              localData: localData,
              remoteData: remoteData,
              resolution: <String, dynamic>{
                'type': 'last_write_wins',
                'winner': remoteWins ? 'cloud' : 'local',
                'localLastModified': normalizedLocalTs,
                'remoteLastModified': normalizedRemoteTs,
                'tieBreak': normalizedRemoteTs == normalizedLocalTs
                    ? 'device_id_then_snapshot'
                    : null,
                'resolvedAt': DateTime.now().toIso8601String(),
              },
              holdOutbox: false,
              supersedeOutbox: remoteWins,
            );
          }
          return RemoteCheckResult(
          shouldApplyRemote: remoteWins,
        );
        }
        return const RemoteCheckResult(shouldApplyRemote: false);

      case VectorClockComparison.remoteNewer:
        return const RemoteCheckResult(shouldApplyRemote: true);

      case VectorClockComparison.localNewer:
        return const RemoteCheckResult(shouldApplyRemote: false);

      case VectorClockComparison.concurrent:
        // كلا الجهازين عدّلا السجل باستقلال. المصروفات تتطلب مراجعة يدوية
        // حتى لا يُحسم أثر مالي تلقائياً، بينما تحافظ بقية الكيانات على
        // سياسة LWW الحتمية المتوافقة مع دورة المزامنة الحالية.
        if (entityName == null ||
            entityName.isEmpty ||
            localUuid == null ||
            localUuid.isEmpty ||
            localData == null) {
          throw StateError(
            'Concurrent conflict lacks a complete local snapshot identity: '
            'entity=$entityName uuid=$localUuid localData=${localData != null}',
          );
        }

        final normalizedLocalTs = _normalizeSyncEpoch(localLastModified);
        final normalizedRemoteTs = _normalizeSyncEpoch(effectiveRemoteTs);
        final requiresManualReview = entityName == 'expenses';
        if (requiresManualReview) {
          _logger.warning(
            'CONCURRENT CONFLICT (manual review): entity=$entityName, '
            'uuid=$localUuid, localVectorClock=$localVectorClock, '
            'cloudVectorClock=$remoteVcStr, '
            'localLastModified=$normalizedLocalTs, '
            'cloudLastModified=$normalizedRemoteTs, '
            'winner=manual_review',
            tag: 'CONFLICT',
          );

          await _persistConflictAndHoldOutbox(
            entity: entityName,
            uuid: localUuid,
            localData: localData,
            remoteData: remoteData,
            resolution: null,
            holdOutbox: true,
          );

          return const RemoteCheckResult(shouldApplyRemote: false);
        }

        final remoteWins = _remoteWinsLastWrite(
          remoteData: remoteData,
          localData: localData,
          localLastModified: localLastModified,
          remoteLastModified: effectiveRemoteTs,
        );
        _logger.warning(
          'CONCURRENT CONFLICT (last-write-wins): entity=$entityName, '
          'uuid=$localUuid, localVectorClock=$localVectorClock, '
          'cloudVectorClock=$remoteVcStr, '
          'localLastModified=$normalizedLocalTs, '
          'cloudLastModified=$normalizedRemoteTs, '
          'winner=${remoteWins ? "cloud" : "local"}',
          tag: 'CONFLICT',
        );

        await _persistConflictAndHoldOutbox(
          entity: entityName,
          uuid: localUuid,
          localData: localData,
          remoteData: remoteData,
          resolution: <String, dynamic>{
            'type': 'last_write_wins',
            'winner': remoteWins ? 'cloud' : 'local',
            'localLastModified': normalizedLocalTs,
            'remoteLastModified': normalizedRemoteTs,
            'tieBreak': normalizedRemoteTs == normalizedLocalTs
                ? 'device_id_then_snapshot'
                : null,
            'resolvedAt': DateTime.now().toIso8601String(),
          },
          holdOutbox: false,
          supersedeOutbox: remoteWins,
        );

        return RemoteCheckResult(
          shouldApplyRemote: remoteWins,
        );
    }
  }

  /// يحفظ الطرفين ويوقف فقط عمليات UUID المتعارض داخل معاملة واحدة.
  /// لا تُحذف أو تُستبدل بيانات Outbox؛ حالة المراجعة ليست ضمن takeBatch.
  Future<void> _persistConflictAndHoldOutbox({
    required String entity,
    required String uuid,
    required Map<String, dynamic> localData,
    required Map<String, dynamic> remoteData,
    Map<String, dynamic>? resolution,
    bool holdOutbox = true,
    bool supersedeOutbox = false,
  }) async {
    final localSnapshot = Map<String, dynamic>.from(localData)
      ..putIfAbsent('localUuid', () => uuid);
    final remoteSnapshot = Map<String, dynamic>.from(remoteData)
      ..putIfAbsent('localUuid', () => uuid);
    final now = DateTime.now().toIso8601String();

    await database.transaction(() async {
      final existing =
          await (database.select(database.syncConflicts)
                ..where(
                  (c) =>
                      c.targetTable.equals(entity) &
                      c.uuid.equals(uuid) &
                      c.resolution.equals(''),
                )
                ..orderBy([(c) => drift.OrderingTerm.desc(c.id)])
                ..limit(1))
              .getSingleOrNull();

      if (existing == null) {
        final logId = await database
            .into(database.syncLog)
            .insert(
              SyncLogCompanion.insert(
                syncId:
                    '${entity}_${uuid}_${DateTime.now().microsecondsSinceEpoch}',
                direction: 'conflict',
                deviceId: _currentDeviceId ?? 'unknown',
                metadata: jsonEncode({'entity': entity, 'uuid': uuid}),
                status: drift.Value(
                  resolution == null
                      ? 'conflict_pending_review'
                      : 'conflict_auto_resolved',
                ),
                createdAt: now,
                completedAt: resolution == null
                    ? const drift.Value.absent()
                    : drift.Value(now),
              ),
            );
        await database
            .into(database.syncConflicts)
            .insert(
              SyncConflictsCompanion.insert(
                logId: logId,
                targetTable: entity,
                uuid: uuid,
                localPayload: jsonEncode(localSnapshot),
                remotePayload: jsonEncode(remoteSnapshot),
                resolution: resolution == null ? '' : jsonEncode(resolution),
                createdAt: now,
              ),
            );
      } else {
        await (database.update(
          database.syncConflicts,
        )..where((c) => c.id.equals(existing.id))).write(
          SyncConflictsCompanion(
            localPayload: drift.Value(jsonEncode(localSnapshot)),
            remotePayload: drift.Value(jsonEncode(remoteSnapshot)),
            resolution: resolution == null
                ? const drift.Value.absent()
                : drift.Value(jsonEncode(resolution)),
          ),
        );
        await (database.update(
          database.syncLog,
        )..where((l) => l.id.equals(existing.logId))).write(
          SyncLogCompanion(
            status: drift.Value(
              resolution == null
                  ? 'conflict_pending_review'
                  : 'conflict_auto_resolved',
            ),
            completedAt: resolution == null
                ? const drift.Value.absent()
                : drift.Value(now),
          ),
        );
      }

      if (supersedeOutbox && resolution != null) {
        // فوز نسخة السحابة يعني أن أي عملية محلية نشطة لهذا السجل أصبحت
        // قديمة. علّمها superseded كي لا ترفع بيانات أقدم فوق النسخة الفائزة.
        await (database.update(database.outbox)..where(
              (o) =>
                  o.entity.equals(entity) &
                  o.localUuid.equals(uuid) &
                  o.processingStatus.isIn(const [
                    'pending',
                    'processing',
                    'failed',
                    'conflict_pending_review',
                  ]),
            ))
            .write(
              const OutboxCompanion(
                processingStatus: drift.Value('superseded_by_cloud'),
                processingStartedAt: drift.Value(null),
                processingWorker: drift.Value(null),
                processingPayloadVersion: drift.Value(null),
                lastError: drift.Value(
                  'superseded_by_cloud: last-write-wins selected cloud snapshot',
                ),
              ),
            );
      } else if (!holdOutbox && resolution != null) {
        // فاز المحلي: أعد عمليات Outbox التي كانت معلقة للمراجعة إلى pending.
        final mergedPayload = resolution['mergedPayload'];
        final heldRows =
            await (database.select(database.outbox)..where(
                  (o) =>
                      o.entity.equals(entity) &
                      o.localUuid.equals(uuid) &
                      o.processingStatus.equals('conflict_pending_review'),
                ))
                .get();
        var releasedAt = DateTime.now().millisecondsSinceEpoch ~/ 1000;
        for (final row in heldRows) {
          final rowReleasedAt = releasedAt++;
          final nextPayload = mergedPayload is Map<String, dynamic>
              ? jsonEncode(mergedPayload)
              : row.payload;
          await (database.update(
            database.outbox,
          )..where((o) => o.id.equals(row.id))).write(
            OutboxCompanion(
              payload: drift.Value(nextPayload),
              clientTs: drift.Value(rowReleasedAt),
              idempotencyKey: drift.Value(
                '$entity:${row.op}:$uuid:$rowReleasedAt',
              ),
              processingStatus: const drift.Value('pending'),
              processingStartedAt: const drift.Value(null),
              processingWorker: const drift.Value(null),
              processingPayloadVersion: const drift.Value(null),
              payloadVersion: drift.Value(row.payloadVersion + 1),
              deliveredToPrimary: const drift.Value(false),
              attempts: const drift.Value(0),
              lastError: const drift.Value(null),
            ),
          );
        }
      }

      if (holdOutbox) {
        await (database.update(database.outbox)..where(
              (o) =>
                  o.entity.equals(entity) &
                  o.localUuid.equals(uuid) &
                  o.processingStatus.isIn(const [
                    'pending',
                    'processing',
                    'failed',
                  ]),
            ))
            .write(
              const OutboxCompanion(
                processingStatus: drift.Value('conflict_pending_review'),
                processingStartedAt: drift.Value(null),
                processingWorker: drift.Value(null),
                processingPayloadVersion: drift.Value(null),
                lastError: drift.Value(
                  'conflict_pending_review: both local and remote snapshots preserved; '
                  'manual resolution required',
                ),
              ),
            );
      }
    });
  }

  String _canonicalConflictSnapshot(Map<String, dynamic> snapshot) {
    dynamic sortValue(dynamic value) {
      if (value is Map) {
        final keys = value.keys.map((key) => key.toString()).toList()..sort();
        return <String, dynamic>{
          for (final key in keys) key: sortValue(value[key]),
        };
      }
      if (value is List) return value.map(sortValue).toList();
      return value;
    }

    return jsonEncode(sortValue(snapshot));
  }

  int _normalizeSyncEpoch(int timestamp) =>
      timestamp > 10000000000 ? timestamp ~/ 1000 : timestamp;

  bool _remoteWinsLastWrite({
    required Map<String, dynamic> remoteData,
    required Map<String, dynamic> localData,
    required int localLastModified,
    required int remoteLastModified,
  }) {
    final localTs = _normalizeSyncEpoch(localLastModified);
    final remoteTs = _normalizeSyncEpoch(remoteLastModified);
    if (remoteTs != localTs) return remoteTs > localTs;

    final remoteDeviceId = (remoteData['deviceId'] as String?) ?? '';
    final localDeviceId =
        (localData['deviceId'] as String?) ?? _currentDeviceId ?? '';
    if (remoteDeviceId.isNotEmpty &&
        localDeviceId.isNotEmpty &&
        remoteDeviceId != localDeviceId) {
      return remoteDeviceId.compareTo(localDeviceId) < 0;
    }
    return _canonicalConflictSnapshot(
          remoteData,
        ).compareTo(_canonicalConflictSnapshot(localData)) >
        0;
  }

  // ── Helper Methods ─────────────────────────────────────────────────────

  bool? _remoteEpochIsMillis;

  // ── Helper Methods ─────────────────────────────────────────────────────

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

  /// ✅ Fix (2026-08-08): يقارن محتوى البيانات الفعلي متجاهلاً الحقول الوصفية
  /// (timestamps/version/vectorClock/ids). يُستخدم لمنع تخطّي سجل تغيّرت
  /// بياناته رغم تطابق vectorClock — الحالة التي تحدث عندما يرفع نفس الجهاز
  /// نفس السجل بقيم مختلفة دون أن يزيد Appwrite الـ VC تلقائياً.
  static bool _contentEquals(Map<String, dynamic> a, Map<String, dynamic> b) {
    const skip = _contentSkipKeys;
    final keys = <String>{...a.keys, ...b.keys}..removeWhere(skip.contains);
    const eq = DeepCollectionEquality();
    for (final k in keys) {
      if (!eq.equals(a[k], b[k])) return false;
    }
    return true;
  }

  /// هل كل حقول محتوى البعيد مطابقة للمحلي؟ مقارنة جزئية بمفاتيح
  /// البعيد فقط: المحلي (toJson) يحمل أعمدة إضافية بقيم افتراضية
  /// (isProcessedByAutoFix=false مثلاً) لا وجود لها في المستند البعيد،
  /// ومقارنتها بغيابها كانت تجعل المحتوى «مختلفاً» دائماً. الحقول
  /// الوصفية ومعرفات FK الرقمية المحلية لكل جهاز تُتخطى كما في
  /// [_contentEquals]، وbool المحلي يقابل 1/0 البعيد.
  static bool _remoteContentMatchesLocal(
    Map<String, dynamic> localData,
    Map<String, dynamic> remoteData,
  ) {
    const eq = DeepCollectionEquality();
    for (final entry in remoteData.entries) {
      final key = entry.key;
      if (_contentSkipKeys.contains(key) ||
          key.endsWith('LocalId') ||
          key.endsWith('_local_id')) {
        continue;
      }
      final localValue = localData[key];
      final remoteValue = entry.value;
      if (eq.equals(localValue, remoteValue)) continue;
      if (localValue is bool &&
          remoteValue is num &&
          (remoteValue != 0) == localValue) {
        continue;
      }
      return false;
    }
    return true;
  }

  static const Set<String> _contentSkipKeys = {
    'lastModified',
    'updatedAt',
    'version',
    'vectorClock',
    'vector_clock',
    'last_modified',
    'last_modified_epoch',
    'updated_at',
    'createdAt',
    'created_at',
    'deletedAt',
    'deleted_at',
    'syncTimestamp',
    'sync_origin',
    'localUuid',
    'serverId',
    'id',
    'idempotencyKey',
    'lastModifiedEpoch',
    'createdAtEpoch',
    'createdAtIso',
    'updatedAtIso',
    'deletedAtIso',
    '\$id',
    '\$createdAt',
    '\$updatedAt',
    '\$permissions',
    // ✅ (2026-11-02) معرفات FK الرقمية المحلية لكل جهاز — مطابقة لقائمة
    // ConflictDetector._deviceLocalIdFields: بدون تخطيها كانت مقارنة
    // المحتوى تفشل دائماً بين جهازين (relatedId/employeeId/… تختلف حتماً)
    // فيُعاد تطبيق نفس السجل الذي لم يتغير فعلياً في كل دورة سحب، مع
    // إشعارات «تغييرات جديدة» متكررة لنفس البيانات.
    'relatedId',
    'related_id',
    'cashTransactionId',
    'cash_transaction_id',
    'employeeId',
    'employee_id',
    'expenseId',
    'expense_id',
    'bookingId',
    'booking_id',
    'cycleId',
    'cycle_id',
  };

  /// يحدد ما إذا كان الطابع الزمني البعيد مُعبَّرًا عنه بالميلي ثانية أم بالثواني.
  /// يُستخدم لبناء delta queries بالوحدة الصحيحة.
  Future<bool> isRemoteEpochMillis() async {
    final cached = _remoteEpochIsMillis;
    if (cached != null) {
      return cached;
    }
    try {
      final info = appwriteService.getProjectInfo();
      final dbId = info['databaseId'] ?? AppwriteConfig.databaseId;

      // ✅ (2026-08-31) Query.select للحمولات: الكشف كان ينزّل صف rooms
      // كاملاً (أعرض جدول + بيانات ضيوف) ليقرأ حقول lastModified التي لا
      // توجد أصلاً في مخطط rooms. نتيجة الكشف يستهلكها اليوم مسارٌ واحد
      // (bookingNightsDeltaQueries) الذي يتجاهلها — select($id) يجعل
      // القيمة false حتمياً (كما هي فعلاً) دون أي تنزيل بيانات ضيوف.
      final list = await appwriteService.databases.listDocuments(
        databaseId: dbId,
        collectionId: AppwriteConfig.roomsCollectionId,
        queries: [
          Query.select([r'$id']),
          Query.limit(1),
        ],
      );

      if (list.documents.isEmpty) {
        _remoteEpochIsMillis = false;
        return false;
      }

      final data = list.documents.first.data;
      final raw =
          data['lastModified'] ??
          data['last_modified'] ??
          data['last_modified_epoch'];

      final value = raw is int
          ? raw
          : raw is num
          ? raw.toInt()
          : raw is String
          ? int.tryParse(raw)
          : null;

      final isMillis = value != null && value > 10000000000;
      _remoteEpochIsMillis = isMillis;
      return isMillis;
    } catch (_) {
      _remoteEpochIsMillis = false;
      return false;
    }
  }

  /// ✅ إصلاح جوهري: يبني استعلامات delta للسحب التزايدي بناءً على **زمن الخادم**
  /// (`$updatedAt`) بدل زمن الحدث المحلي (`lastModified`).
  ///
  /// المشكلة القديمة: الفلترة بـ `lastModified` (زمن إنشاء السجل على جهاز المصدر)
  /// كانت تُفوّت السجلات على الأجهزة البطيئة. السيناريو:
  /// - الجهاز A يُنشئ دفعة الساعة 10:00 → lastModified = 10:00
  /// - الرفع يتأخر → يصل السحابة 10:05 (لكن lastModified ما زال 10:00)
  /// - الجهاز B يسحب 10:06 بفلتر lastModified > (lastPullTs - 5)
  /// - السجل (10:00) أقل من cutoff → يُستبعد للأبد ❌
  ///
  /// الحل: `$updatedAt` حقل نظام في Appwrite يُضبط لحظة كتابة المستند فعلياً
  /// على الخادم، فيراه أي سحب لاحق مهما كان lastModified قديماً.
  ///
  /// المؤشر: يُشتق من `max($updatedAt)` في الصفحة المسحوبة (سلطة الخادم)،
  /// لا من `Time.nowEpoch()` (وقت الجهاز الساحب).
  ///
  /// نافذة الأمان: 300 ثانية (كانت 15 ثانية).
  ///
  /// ✅ (2026-09-21) توسيع إلزامي مع Resumable Full Sync: السحب الكامل
  /// التدفقي أصبح طويلاً (بلا سقف — آلاف الصفحات على شبكة ضعيفة)، وسجل
  /// قد يُحدَّث على الخادم **بعد** أن مرّت صفحته في المسح لكن قبل اكتمال
  /// الدورة. نافذة 15 ثانية كانت كافية زمن الدورات القصيرة السابقة، أما
  /// مع دورات تدوم دقائق فتُفوّت هذه التحديثات إلى الأبد (فحص
  /// `_isRemoteDataNewer` يتخطى المطابق محلياً). 300 ثانية تغطي دورة
  /// سحب كاملة نموذجية وتكلفة الجلب المكرر ضئيلة (المستندات المتغيرة
  /// داخل النافذة فقط — استعلام خادم مفهرس بـ $updatedAt).
  ///
  /// fallback: `lastModified` يُستخدم فقط إذا كان `lastPullTs` قديماً جداً
  /// (قبل تطبيق هذا الإصلاح) — لضمان عدم فقدان السجلات القديمة.
  ///
  /// إذا كان lastPullTs <= 0 → يُعيد قائمة فارغة (سحب كامل).
  static const int _safetyWindowSeconds = 300;

  /// استعلام السحب الكامل للكيانات المتزامنة.
  ///
  /// لا تُعاد مستندات الـ tombstone (`deletedAt > 0`) إلى هاتف جديد أو
  /// بعد إعادة السحب الكامل. هذا يمنع إدخال سجل محذوف محلياً ثم ظهوره من
  /// جديد في الواجهة. نسمح كذلك بالقيمة القديمة `deletedAt = 0` لأنها تعني
  /// سجلاً نشطاً في الإصدارات السابقة. الحذف الناعم يبقى محفوظاً في Appwrite
  /// كسجل تاريخي، لكنه ليس جزءاً من بيانات التشغيل النشطة.
  ///
  /// ✅ (2026-09-02) استثناء كيانات الآباء FK — [entityNeedsTombstoneParents]:
  /// استبعاد tombstones الشامل كان يمنع جهازاً جديداً من تنزيل الموظفين
  /// المحذوفين ناعماً، فيفشل حل FK في salary_withdrawals/salary_cycles
  /// (المحلل يبحث بالـ serverId) وتُتخطى سجلات مالية كاملة كـ"أيتام" —
  /// 128 سحوبة (654,500 وحدة) في بيانات الإنتاج. للكيانات هذه تُسمح
  /// الـ tombstones بالتنزيل (تُدرج صفوفاً غير مرئية deletedAt>0 كالسابق).
  static List<String> buildFullSyncQueries({bool includeTombstones = false}) =>
      includeTombstones
      ? <String>[]
      : [
          Query.or([Query.isNull('deletedAt'), Query.equal('deletedAt', 0)]),
        ];

  /// ✅ Resumable Full Sync (2026-09-21): استعلام صفحة واحدة من السحب الكامل.
  ///
  /// يبني استعلامات صفحة واحدة (لا حلقة ترقيم داخلية — المتصل
  /// [UnifiedPullEngine] يدير الحلقة بنفسه ليطبّق كل صفحة قبل جلب التالية):
  ///   - `orderAsc($id)` — ترتيب حتمي عبر الصفحات (شرط cursorAfter).
  ///   - `limit(pageSize)` — صفحة واحدة.
  ///   - `cursorAfter(cursor)` — استئناف بعد آخر `$id` تم تطبيقه.
  ///
  /// [baseQueries] عادة ناتج [buildFullSyncQueries] (فلتر tombstones أو لا).
  static List<String> buildFullSyncPageQueries({
    required List<String> baseQueries,
    required String? cursor,
    required int pageSize,
  }) {
    final queries = List<String>.from(baseQueries);
    // ترتيب ثابت بـ $id مطلوب في كل صفحة (متطلب cursor pagination).
    queries.add(Query.orderAsc(r'$id'));
    queries.add(Query.limit(pageSize));
    if (cursor != null && cursor.isNotEmpty) {
      queries.add(Query.cursorAfter(cursor));
    }
    return queries;
  }

  /// كيانات "الآباء" المرجعية التي يجب سحب tombstones الخاصة بها حتى على
  /// جهاز جديد، لأن أبناءها (سجلات مالية) يُحلّ FK ضدّها عبر serverId.
  ///
  /// الأدلة (2026-09-02):
  /// - `_syncEmployees`: "salary_withdrawals و salary_cycles يستخدمان
  ///   employeeId البعيد الذي يساوي id الموظف على جهاز المصدر. بتخزينه في
  ///   serverId يمكن حل FK بالبحث عن serverId = remoteEmployeeId".
  /// - سحابة الإنتاج: الموظفان المحذوفان serverId=11 و serverId=12 مرتبط
  ///   بهما 128 سحوبة راتب (382,000 + 272,500).
  /// - نفس قرار "لا ربط خاطئ عبر الأجهزة" المعمول به في resolveBooking
  ///   (id_resolver.dart) و expenses_adapter: بدون الموظف المحذوف محلياً
  ///   لا يمكن حل المرجع إطلاقاً — فالسحب ضرورة سلامة بيانات لا رفاهية.
  static bool entityNeedsTombstoneParents(String entity) =>
      entity == 'employees';

  /// ✅ (2026-08-30) الفجوتان 3+4 — حساب معرّفات المستندات المتغيرة فعلاً
  /// بمقارنة metadata الخادم بالخريطة المحلية (sync_remote_meta).
  ///
  /// دالة نقية (قابلة للاختبار مباشرة). القاعدة:
  /// - مستند غائب محلياً أو طابعه اختلف → متغيّر (يُجلب كاملاً).
  /// - مستند طابعه مطابق → نملك محتوى ذلك الإصدار بالضبط (الخريطة تُكتب
  ///   بعد نجاح التطبيق فقط) → تُتخطى.
  /// - [unknownTsDocIds]: مستندات تعذّر قراءة $updatedAt لها من الخادم —
  ///   تُجلب كاملة احتياطاً بدل المخاطرة بتخطيها.
  static List<String> computeChangedIds({
    required Map<String, int> serverMeta,
    required Map<String, int> localMeta,
    List<String> unknownTsDocIds = const [],
  }) {
    final changed = <String>[];
    serverMeta.forEach((id, ts) {
      final local = localMeta[id];
      if (local == null || local != ts) changed.add(id);
    });
    changed.addAll(unknownTsDocIds);
    return changed;
  }

  /// ✅ (2026-08-31) استبعاد tombstones من السحب — تقليل السحب على مستوى
  /// السجل للمحذوف.
  ///
  /// سجل محذوف على الخادم وغير معروف محلياً (لا صف له ولا إدخال في
  /// sync_remote_meta) لا فائدة من تنزيله: كان يُجلب كاملاً (بكل أعمدته
  /// وبياناته الحساسة) ثم يُدرَج محلياً كصف tombstone غير مرئي عبر فرع
  /// "غير موجود → أضف دائماً" في [checkAndResolveConflict]. يُتخطى بدل
  /// ذلك ويُعلَّم في sync_remote_meta كي لا يُعاد تعداده كل دورة.
  ///
  /// المحذوف **المعروف** محلياً لا يُتخطى عمداً: توصيل الحذف إلى هذا
  /// الجهاز يعتمد على تنزيل الـ tombstone وتطبيقه — انظر فرع "tombstone
  /// يتجاوز VC والطوابع" في [checkAndResolveConflict]. تخطيه هنا يعني
  /// سجلات شبحية تبقى نشطة محلياً بعد حذفها من جهاز آخر (resurrection).
  ///
  /// دالة نقية (قابلة للاختبار مباشرة).
  static Set<String> tombstoneSkipIds({
    required Map<String, int> deletedTs,
    required Map<String, int> localMeta,
  }) {
    final skip = <String>{};
    deletedTs.forEach((id, _) {
      if (!localMeta.containsKey(id)) skip.add(id);
    });
    return skip;
  }

  Future<List<String>> buildDeltaQueries(int lastPullTs) async {
    // ✅ Sync Safety Wave 2 (2026-08-12): Full Sync Bootstrap Guard.
    //
    // قبل هذا الإصلاح، كان الاعتماد فقط على `lastPullTs <= 0` لتحديد
    // "full sync mode". لكن هذا يعني أن أي lastPullTs > 0 (حتى لو كان
    // من دورة فاشلة جزئياً) يسمح بـ delta sync — مما قد يفقد سجلات
    // لم تُسحب بعد.
    //
    // الآن: نتحقق من `full_sync_complete` flag أولاً. إذا كان false
    // (الجهاز لم يكمل أول full sync بنجاح)، نُرجع قائمة فارغة (full fetch)
    // بغض النظر عن `lastPullTs`.
    //
    // **الأداء**: هذه القراءة من SQLite سريعة جداً (single row by PK)
    // وتحدث مرة واحدة في بداية كل دورة سحب (لا تؤثر على الأداء).
    final isFullSyncDone = await isFullSyncComplete();
    // ✅ (2026-08-30) تشخيص أحادي السطر (SYNC_DIAGNOSTIC): لو لاحظت "Full
    // Sync" في كل دورة فالسبب واحد من هذين المفتاحين — fullSyncComplete=0
    // (لم يكتمل full sync بنجاح أو فشل كولكشن) أو lastPullTs<=0.
    _logger.debug(
      'SYNC_DIAGNOSTIC: lastPullTs=$lastPullTs, '
      'fullSyncComplete=$isFullSyncDone → '
      '${(!isFullSyncDone || lastPullTs <= 0) ? 'FULL pull' : 'delta pull'}',
      tag: 'SYNC_DIAGNOSTIC',
    );
    if (!isFullSyncDone) {
      // الجهاز في مرحلة bootstrap — نُجبر full fetch
      return [];
    }

    if (lastPullTs <= 0) {
      return [];
    }
    final cutoffSeconds = lastPullTs - _safetyWindowSeconds;
    final cutoffIso = DateTime.fromMillisecondsSinceEpoch(
      cutoffSeconds * 1000,
      isUtc: true,
    ).toIso8601String();
    return [Query.greaterThan(r'$updatedAt', cutoffIso)];
  }

  /// ✅ Unified Pull (2026-08-31): بناء استعلامات Delta على مستوى مجموعة واحدة.
  ///
  /// يختلف عن [buildDeltaQueries] في أنه لا يفحص علامة `full_sync_complete`
  /// العامة — فحص الاكتمال أصبح لكل مجموعة مستقلة عبر UnifiedPullEngine
  /// وجدول `sync_checkpoints` (فشل مجموعة لا يُجبر البقية على Full pull).
  List<String> buildDeltaQueriesForCollection(int lastPullTs) {
    if (lastPullTs <= 0) {
      return [];
    }
    final cutoffSeconds = lastPullTs - _safetyWindowSeconds;
    final cutoffIso = DateTime.fromMillisecondsSinceEpoch(
      cutoffSeconds * 1000,
      isUtc: true,
    ).toIso8601String();
    return [Query.greaterThan(r'$updatedAt', cutoffIso)];
  }

  /// ✅ إصلاح جوهري: يبني delta queries خاصة بـ booking_nights بنفس النهج
  /// (فلترة بـ `$updatedAt` بدل `lastModified`).
  ///
  /// نسخة متزامنة (non-async) تستقبل remoteEpochIsMillis كمعامل للتوافق
  /// مع الكود الموجود، لكنها تتجاهله الآن لأن `$updatedAt` بصيغة ISO
  /// (لا يتأثر بوحدة الثواني/الميلي ثانية).
  List<String> bookingNightsDeltaQueries(
    int lastPullTs, {
    required bool remoteEpochIsMillis,
  }) {
    if (lastPullTs > 0) {
      final cutoffSeconds = lastPullTs - _safetyWindowSeconds;
      final cutoffIso = DateTime.fromMillisecondsSinceEpoch(
        cutoffSeconds * 1000,
        isUtc: true,
      ).toIso8601String();
      return [Query.greaterThan(r'$updatedAt', cutoffIso)];
    }
    return []; // full fetch
  }

  // ── Booking Nights Pull Timestamp ──────────────────────────────────────

  /// يقرأ آخر timestamp لسحب booking_nights من SharedPreferences.
  /// يُعالج الحالة التي يكون فيها الطابع الزمني بالميلي ثانية بتحويله للثواني.
  Future<int> getBookingNightsPullTs() async {
    final prefs = await SharedPreferences.getInstance();
    final ts = prefs.getInt('sync_last_pull_booking_nights') ?? 0;
    if (ts > 10000000000) {
      return ts ~/ 1000;
    }
    return ts;
  }

  /// يحدّث آخر timestamp لسحب booking_nights في SharedPreferences.
  Future<void> updateBookingNightsPullTs(int ts) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt('sync_last_pull_booking_nights', ts);
  }

  // ── Global Pull Timestamp ──────────────────────────────────────────────

  /// يقرأ آخر timestamp لسحب كل البيانات من جدول SyncState.
  /// يُعالج الحالة التي يكون فيها الطابع الزمني بالميلي ثانية.
  Future<int> getLastPullTs() async {
    try {
      final state = await (database.select(
        database.syncState,
      )..where((t) => t.id.equals(1))).getSingleOrNull();
      final ts = state?.lastPullTs ?? 0;
      if (ts > 10000000000) {
        return ts ~/ 1000;
      }
      return ts;
    } catch (_) {
      _logger.warning('Failed to read lastPullTs, using 0', tag: 'SYNC');
      return 0;
    }
  }

  /// يحدّث آخر timestamp لسحب كل البيانات في جدول SyncState.
  /// نستخدم insertOnConflictUpdate بدلاً من update فقط
  /// لأن صف SyncState (id=1) قد لا يكون موجوداً بعد، مما يجعل UPDATE
  /// لا يؤثر على أي صف — وبالتالي lastPullTs يبقى 0 للأبد،
  /// وكل مزامنة تسحب كل البيانات بدلاً من التغييرات فقط (delta).
  Future<void> updateLastPullTs(int ts) async {
    try {
      await database
          .into(database.syncState)
          .insertOnConflictUpdate(
            SyncStateCompanion(
              id: const drift.Value(1),
              lastPullTs: drift.Value(ts),
            ),
          );
      _logger.debug('📍 Updated lastPullTs to $ts', tag: 'SYNC');
    } catch (e) {
      _logger.warning('Failed to update lastPullTs: $e', tag: 'SYNC');
    }
  }

  // ── Per-Entity Pull Timestamps (2026-08-30) ─────────────────────────────
  //
  // ✅ العلاج الجذري للمؤشر العالمي الواحد: كل كيان يحمل مؤشر سحب خاصاً به
  // ويتقدم باستقلال. فشل كيان ما (مثل guest_infos البطيء) لم يعُد يجمّد
  // مؤشر الكيانات الأخرى — وبالتالي لا تُعاد سحب deltas سليمة في كل دورة.
  //
  // التخزين في SharedPreferences (نفس نمط sync_last_pull_booking_nights
  // الموجود) بدل عمود جديد في sync_state — لا ترحيل قاعدة بيانات ولا
  // إعادة توليد كود Drift. القراءة من SPrefs مُخزّنة في الذاكرة بعد أول
  // تحميل فتكلفتها مهملة مقابل طلبات الشبكة.

  /// مفتاح SharedPreferences لخريطة مؤشرات السحب لكل كيان.
  static const String _entityPullTsMapKey = 'sync_entity_pull_ts_map';

  /// يقرأ خريطة مؤشرات السحب لكل كيان.
  Future<Map<String, int>> getEntityPullTsMap() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_entityPullTsMapKey);
      if (raw == null || raw.isEmpty) return {};
      final decoded = jsonDecode(raw) as Map<String, dynamic>;
      return decoded.map((k, v) => MapEntry(k, (v as num).toInt()));
    } catch (e) {
      _logger.warning('Failed to read entity pull ts map: $e', tag: 'SYNC');
      return {};
    }
  }

  /// يقرأ مؤشر السحب الخاص بكيان محدد.
  ///
  /// ✅ ترحيل كسول: الكيانات غير الموجودة في الخريطة تُهيّأ من المؤشر
  /// العالمي (`lastPullTs`) — هكذا تبقى دورة أول تشغيل بعد هذا التحديث
  /// مطابقة تماماً للسلوك السابق (نفس cutoff لكل الكيانات)، وتبدأ
  /// الاستقلالية من الدورة التالية دون أي سحب كامل إضافي.
  Future<int> getEntityPullTs(String entity) async {
    final map = await getEntityPullTsMap();
    if (map.containsKey(entity)) return map[entity] ?? 0;
    final globalTs = await getLastPullTs();
    await updateEntityPullTs(entity, globalTs);
    return globalTs;
  }

  /// يحدّث مؤشر السحب الخاص بكيان محدد — **تقدّم أحادي الاتجاه فقط**
  /// (المؤشر لا يتراجع أبداً حتى لو وصلت قيمة أصغر بخطأ ما).
  Future<void> updateEntityPullTs(String entity, int ts) async {
    try {
      final map = await getEntityPullTsMap();
      final existing = map[entity] ?? 0;
      if (ts <= existing) return;
      map[entity] = ts;
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_entityPullTsMapKey, jsonEncode(map));
    } catch (e) {
      _logger.warning(
        'Failed to update entity pull ts ($entity): $e',
        tag: 'SYNC',
      );
    }
  }

  /// يحذف خريطة مؤشرات الكيانات (تُستخدم عند إعادة ضبط المزامنة —
  /// ستعاد تهيئتها كسولاً من المؤشر العالمي في أول دورة تالية).
  Future<void> clearEntityPullTsMap() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_entityPullTsMapKey);
    } catch (_) {}
  }

  /// ✅ استعلامات delta خاصة بكيان واحد بناءً على مؤشره الخاص.
  ///
  /// - يُستدعى فقط في وضع delta (`isDelta == true` محسوب مسبقاً عبر
  ///   `buildDeltaQueries` الذي يتحقق من `full_sync_complete`).
  /// - مؤشر ≤ 0 (كيان بلا تاريخ) → قائمة فارغة = سحب كامل **لهذا الكيان
  ///   وحده** دون بقية الكيانات.
  /// - نفس نافذة الأمان 15 ثانية المستخدمة في المؤشر العالمي.
  Future<List<String>> entityDeltaQueries(String entity) async {
    final ts = await getEntityPullTs(entity);
    if (ts <= 0) return [];
    final cutoffSeconds = ts - _safetyWindowSeconds;
    final cutoffIso = DateTime.fromMillisecondsSinceEpoch(
      cutoffSeconds * 1000,
      isUtc: true,
    ).toIso8601String();
    return [Query.greaterThan(r'$updatedAt', cutoffIso)];
  }

  // ── Full Sync Bootstrap Flag ──────────────────────────────────────────

  /// ✅ Sync Safety Wave 2 (2026-08-12): هل اكتملت أول full sync؟
  ///
  /// القيمة الافتراضية: 0 (false) — الجهاز لم يكمل بعد أول full sync.
  /// تُضبط على 1 (true) فقط بعد نجاح دورة سحب كاملة بدون فشل أي collection.
  ///
  /// **الاستخدام**: تستخدم `buildDeltaQueries` هذا الـ flag لتحديد ما إذا كان
  /// يجب السماح بـ delta sync. إذا كان `full_sync_complete = 0`، فإن
  /// `buildDeltaQueries` تُرجع قائمة فارغة (full fetch) بغض النظر عن
  /// `lastPullTs`، لضمان عدم تحول الجهاز لـ delta mode قبل اكتمال
  /// جميع الكولكشنات.
  ///
  /// **متى تُستدعى**: في بداية كل دورة سحب لتحديد الوضع (full vs delta).
  Future<bool> isFullSyncComplete() async {
    try {
      final state = await (database.select(
        database.syncState,
      )..where((t) => t.id.equals(1))).getSingleOrNull();
      final flag = state?.fullSyncComplete ?? 0;
      return flag == 1;
    } catch (_) {
      // في حالة الخطأ، نُرجع false (تحفظياً) — نُجبر full sync
      _logger.warning(
        'Failed to read fullSyncComplete flag — assuming false (full sync required)',
        tag: 'SYNC',
      );
      return false;
    }
  }

  /// ✅ Sync Safety Wave 2 (2026-08-12): ضبط full_sync_complete = 1.
  ///
  /// تُستدعى فقط بعد التحقق من أن `failedCollections.isEmpty` في دورة سحب
  /// كاملة. هذا يضمن أن الجهاز لا يدخل delta mode قبل أن يكتمل سحب
  /// كل الكولكشنات بنجاح.
  Future<void> markFullSyncComplete() async {
    try {
      await database
          .into(database.syncState)
          .insertOnConflictUpdate(
            const SyncStateCompanion(
              id: drift.Value(1),
              fullSyncComplete: drift.Value(1),
            ),
          );
      _logger.info(
        '✅ Full sync marked complete — delta sync enabled',
        tag: 'SYNC',
      );
    } catch (e) {
      _logger.warning('Failed to mark full sync complete: $e', tag: 'SYNC');
    }
  }

  /// ✅ Sync Safety Wave 2 (2026-08-12): إعادة ضبط full_sync_complete = 0.
  ///
  /// تُستدعى عند الحاجة لإعادة full sync (مثلاً: تسجيل خروج + دخول بمستخدم
  /// جديد، استعادة نسخة احتياطية، أو اكتشاف عدم تطابق الـ schema).
  Future<void> resetFullSyncComplete() async {
    try {
      await database
          .into(database.syncState)
          .insertOnConflictUpdate(
            const SyncStateCompanion(
              id: drift.Value(1),
              fullSyncComplete: drift.Value(0),
            ),
          );
      _logger.info(
        '🔄 Full sync flag reset — full sync required next cycle',
        tag: 'SYNC',
      );
    } catch (e) {
      _logger.warning('Failed to reset full sync flag: $e', tag: 'SYNC');
    }
  }
}

/// ✅ Audit Fix (2026-08-06): نتيجة فحص التعارض.
///
/// تُماثل `_RemoteNewerResult` في AppwriteSyncManager لكنها public
/// لتسمح لـ SyncPullService بإرجاعها مباشرة.
class RemoteCheckResult {
  const RemoteCheckResult({
    required this.shouldApplyRemote,
    this.mergedData,
    this.pushedToRemote = false,
  });

  /// هل يجب تطبيق البيانات البعيدة؟
  final bool shouldApplyRemote;

  /// بيانات مركبة اختيارية لمسارات التوافق القديمة؛ سياسة التعارض الحالية لا تدمج السجل.
  final Map<String, dynamic>? mergedData;

  /// هل يجب رفع نتيجة محلية مركبة للسحابة؟ افتراضيًا لا ترفع مسارات السحب بيانات.
  final bool pushedToRemote;
}
