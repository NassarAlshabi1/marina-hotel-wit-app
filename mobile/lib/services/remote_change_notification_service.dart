// lib/services/remote_change_notification_service.dart
//
// ✅ Wave 7 (2026-08-12): Local notifications for remote changes from other devices.
//
// This service provides a single, centralized hook for showing local notifications
// when remote changes from another device are successfully applied locally.
//
// ## Design Decisions (evidence-based from code trace)
//
// 1. **Hook point**: `AppwriteSyncManager._notifyRemoteChangesApplied()` is called
//    from each `_sync*` method after `adapter.upsertFromJson()` succeeds.
//    This is the ONLY point where we know the change was actually applied.
//
// 2. **"From another device" detection**: Uses `deviceId` field from remote
//    document data (`remoteData['deviceId']`), compared with `_currentDeviceId`.
//    Both are confirmed from code:
//    - `_currentDeviceId` is set from SharedPreferences (sync_manager.dart:307)
//    - `remoteData['deviceId']` is read in `SyncPullService.checkAndResolveConflict` (sync_pull_service.dart:262)
//    - `deviceId` is stored on every record via `SyncFields` mixin (local_db.dart)
//
// 3. **Dedup**: Uses SharedPreferences with a fingerprint key:
//    `entity:localUuid:deviceId:lastModified`
//    This survives app restart (persistent dedup).
//
// 4. **Batching**: Collects changes during a sync cycle, then shows ONE
//    notification per cycle (not per record). Uses a simple timer-based
//    debounce: if multiple changes arrive within 5 seconds, they're batched.
//
// 5. **No FCM dependency**: This service does NOT listen to FCM directly.
//    It only fires after local apply succeeds — no false positives from
//    FCM messages without actual data changes.
//
// 6. **No self-notification**: If `remoteDeviceId == _currentDeviceId`,
//    the change is from this device — no notification shown.

import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../utils/debug_log.dart';
import '../utils/safe_prefs.dart';
import 'sync_notification_manager.dart';

/// ✅ Wave 7: Service for showing local notifications when remote changes
/// from another device are successfully applied locally.
///
/// ## Usage
/// Called from `AppwriteSyncManager` after each `upsertFromJson` succeeds:
/// ```dart
/// await RemoteChangeNotificationService.instance.onRemoteRecordApplied(
///   entity: 'rooms',
///   localUuid: 'room-uuid-123',
///   remoteDeviceId: 'device-abc',
///   currentDeviceId: _currentDeviceId,
///   lastModified: 1700000000,
/// );
/// ```
///
/// After all sync phases complete, call:
/// ```dart
/// await RemoteChangeNotificationService.instance.flushPendingNotifications();
/// ```
/// سجل بعيد طُبّق محلياً — مدخل [RemoteChangeNotificationService]
/// .onRemoteRecordsAppliedBatch.
class RemoteRecordApplied {
  const RemoteRecordApplied({
    required this.entity,
    required this.localUuid,
    required this.remoteDeviceId,
    required this.currentDeviceId,
    required this.lastModified,
  });

  final String entity;
  final String localUuid;
  final String remoteDeviceId;
  final String? currentDeviceId;
  final int? lastModified;

  String get fingerprint =>
      '$entity:$localUuid:$remoteDeviceId:${lastModified ?? 0}';
}

class RemoteChangeNotificationService {
  RemoteChangeNotificationService._();
  static RemoteChangeNotificationService? _instance;
  // ignore: prefer_constructors_over_static_methods
  static RemoteChangeNotificationService get instance =>
      _instance ??= RemoteChangeNotificationService._();

  /// Dedup key prefix in SharedPreferences.
  static const String _dedupKeyPrefix = 'remote_notif_dedup_';

  /// ✅ Wave 7 tighten: Timestamp index key — tracks when each dedup key
  /// was created, so we can evict oldest entries (LRU) instead of arbitrary
  /// ones. SharedPreferences doesn't support ordering, so we maintain a
  /// separate index: `remote_notif_dedup_index` → JSON map of
  /// `fingerprint → timestamp`.
  static const String _dedupIndexKey = 'remote_notif_dedup_index';

  /// Max dedup keys to keep (cleanup old entries).
  static const int _maxDedupKeys = 500;

  /// Pending changes collected during a sync cycle.
  /// Key: deviceId, Value: count of changes from that device.
  final Map<String, int> _pendingChanges = {};

  /// ✅ Wave 7 tighten: Track entities for richer notification body.
  final Set<String> _pendingEntities = {};

  /// Set of dedup fingerprints already notified in this session.
  final Set<String> _sessionNotified = {};

  /// Called after a remote record is successfully applied locally.
  ///
  /// [entity] — table name (e.g., 'rooms', 'bookings')
  /// [localUuid] — record UUID
  /// [remoteDeviceId] — deviceId from the remote document
  /// [currentDeviceId] — this device's deviceId
  /// [lastModified] — remote record's lastModified timestamp
  ///
  /// This method is safe to call from any sync method. It handles:
  /// - Self-change filtering (same deviceId → skip)
  /// - Dedup (persistent via SharedPreferences)
  /// - Batching (collects, doesn't show immediately)
  Future<void> onRemoteRecordApplied({
    required String entity,
    required String localUuid,
    required String remoteDeviceId,
    required String? currentDeviceId,
    required int? lastModified,
  }) => onRemoteRecordsAppliedBatch([
    RemoteRecordApplied(
      entity: entity,
      localUuid: localUuid,
      remoteDeviceId: remoteDeviceId,
      currentDeviceId: currentDeviceId,
      lastModified: lastModified,
    ),
  ]);

  /// ✅ أداء (سحب booking_nights: آلاف السجلات/دورة): نفس دلالات
  /// [onRemoteRecordApplied] تماماً (فلترة الجهاز الذاتي/الفارغ،
  /// dedup جلسة + دائم، عدّ pending لكل جهاز وكيان) لكن بقراءة
  /// وكتابة SharedPreferences واحدة للدفعة كلها.
  ///
  /// المسار الفردي السابق لكل سجل: getInstance + setBool + فكّ
  /// وترميز فهرس LRU (~500 مدخل) مرتين + تنظيف — أي O(n×500)
  /// CPU وكتابات قرص لكل سجل، وهو ما جعل إشعارات سحب 7000 ليلة
  /// أثقل من تطبيق الليالي نفسه.
  ///
  /// التخزين الدائم: فهرس البصمات نفسه (كان يُكتب أصلاً لكل سجل)
  /// هو مخزن dedup هنا؛ مفاتيح `remote_notif_dedup_*` القديمة
  /// تُقرأ للتوافق ولا تُكتب من جديد في المسار المجمّع (تُحذف عند
  /// إخلائها LRU). فشل prefs لا يُسقط الإشعار: تُعدّ السجلات كما
  /// كان المسار الفردي يفعل عند فشل dedup.
  Future<void> onRemoteRecordsAppliedBatch(
    List<RemoteRecordApplied> records,
  ) async {
    final candidates = <RemoteRecordApplied>[];
    final seenInBatch = <String>{};
    for (final r in records) {
      if (r.remoteDeviceId.isEmpty) continue;
      final current = r.currentDeviceId;
      if (current != null &&
          current.isNotEmpty &&
          r.remoteDeviceId == current) {
        continue;
      }
      if (_sessionNotified.contains(r.fingerprint)) continue;
      if (!seenInBatch.add(r.fingerprint)) continue;
      candidates.add(r);
    }
    if (candidates.isEmpty) return;

    var accepted = candidates;
    try {
      final prefs = await SharedPreferences.getInstance();
      final index = _readDedupIndex(prefs);
      accepted = [
        for (final r in candidates)
          if (!index.containsKey(r.fingerprint) &&
              prefs.safeBoolOrNull('$_dedupKeyPrefix${r.fingerprint}') != true)
            r,
      ];
      // بصمات مُخطاة بالفعل دائماً تدخل dedup الجلسة (كما كان).
      for (final r in candidates) {
        _sessionNotified.add(r.fingerprint);
      }
      if (accepted.isNotEmpty) {
        final nowMs = DateTime.now().millisecondsSinceEpoch;
        for (var i = 0; i < accepted.length; i++) {
          // +i يحفظ ترتيب الوصول داخل نفس الميلي ثانية لعدالة LRU.
          index[accepted[i].fingerprint] = nowMs + i;
        }
        await _evictAndWriteDedupIndex(prefs, index);
      }
    } catch (e) {
      dlog(() => '⚠️ RemoteChangeNotification: dedup check failed: $e');
      // كما كان: فشل dedup لا يمنع الإشعار.
      accepted = candidates;
      for (final r in candidates) {
        _sessionNotified.add(r.fingerprint);
      }
    }

    for (final r in accepted) {
      _pendingChanges[r.remoteDeviceId] =
          (_pendingChanges[r.remoteDeviceId] ?? 0) + 1;
      _pendingEntities.add(r.entity);
    }
  }

  Map<String, dynamic> _readDedupIndex(SharedPreferences prefs) {
    final indexJson = prefs.safeString(_dedupIndexKey) ?? '{}';
    return Map<String, dynamic>.from(
      jsonDecode(indexJson) as Map<String, dynamic>,
    );
  }

  /// إخلاء LRU (الأقدم أولاً) حتى حد [_maxDedupKeys] ثم كتابة
  /// الفهرس مرة واحدة — بديل _updateDedupIndex+_cleanupOldDedupKeys
  /// اللذين كانا يُفكّان/يُرمّزان الفهرس لكل سجل على حدة.
  Future<void> _evictAndWriteDedupIndex(
    SharedPreferences prefs,
    Map<String, dynamic> index,
  ) async {
    if (index.length > _maxDedupKeys) {
      final sorted = index.entries.toList()
        ..sort((a, b) {
          final tsA = (a.value as num?)?.toInt() ?? 0;
          final tsB = (b.value as num?)?.toInt() ?? 0;
          return tsA.compareTo(tsB);
        });
      final excess = index.length - _maxDedupKeys;
      var removed = 0;
      for (var i = 0; i < excess && i < sorted.length; i++) {
        final fingerprint = sorted[i].key;
        await prefs.remove('$_dedupKeyPrefix$fingerprint');
        index.remove(fingerprint);
        removed++;
      }
      if (removed > 0) {
        dlog(
          () =>
              '🧹 RemoteChangeNotification: LRU cleanup removed $removed oldest dedup keys',
        );
      }
    }
    await prefs.setString(_dedupIndexKey, jsonEncode(index));
  }

  /// Flush pending notifications — called after all sync phases complete.
  /// Shows a single notification summarizing all remote changes.
  Future<void> flushPendingNotifications() async {
    if (_pendingChanges.isEmpty) {
      return;
    }

    int totalChanges = 0;
    final deviceCount = _pendingChanges.length;
    for (final count in _pendingChanges.values) {
      totalChanges += count;
    }

    // Build notification message
    // Note: read from _pendingChanges BEFORE clearing
    String title;
    String body;

    if (deviceCount == 1) {
      final deviceId = _pendingChanges.keys.first;
      // Mask deviceId for privacy (show last 4 chars)
      final maskedId = deviceId.length > 4
          ? '****${deviceId.substring(deviceId.length - 4)}'
          : deviceId;

      title = totalChanges == 1
          ? 'تم تحديث بيانات من جهاز آخر 📱'
          : 'تم تحديث $totalChanges سجلات من جهاز آخر 📱';
      body = totalChanges == 1
          ? 'تمت مزامنة تغيير واحد من جهاز $maskedId'
          : 'تمت مزامنة $totalChanges تغيير من جهاز $maskedId';
    } else {
      title = 'تم تحديث بيانات من $deviceCount أجهزة 📱';
      body = 'تمت مزامنة $totalChanges تغيير إجمالي';
    }

    // ✅ Wave 7 tighten: Add entity breakdown to body for operational usefulness.
    if (_pendingEntities.isNotEmpty) {
      final entityList = _pendingEntities.take(5).join('، ');
      final extra = _pendingEntities.length > 5
          ? ' +${_pendingEntities.length - 5}'
          : '';
      body += '\nالكيانات: $entityList$extra';
    }

    // Clear pending AFTER building the message (prevents re-entry issues)
    _pendingChanges.clear();
    _pendingEntities.clear();

    // ✅ Show notification via existing SyncNotificationManager
    // Note: SyncNotificationManager.instance may throw MissingPluginException
    // in test environments (no platform channel). We catch it and continue.
    try {
      await SyncNotificationManager.instance.showSystemNotification(
        title: title,
        body: body,
        payload: 'remote_sync_completed',
      );
      dlog(
        () =>
            '🔔 RemoteChangeNotification: showed notification — '
            '$totalChanges changes from $deviceCount device(s)',
      );
    } catch (e) {
      // Non-critical — notification is best-effort. The data was already
      // applied locally; the notification is just a UX enhancement.
      dlog(
        () => '⚠️ RemoteChangeNotification: failed to show notification: $e',
      );
    }
  }

  /// Clear all pending changes (e.g., when sync fails).
  void clearPending() {
    _pendingChanges.clear();
    _pendingEntities.clear();
  }

  /// Clear session dedup cache (for testing).
  @visibleForTesting
  void clearSessionDedup() {
    _sessionNotified.clear();
  }

  /// Clear persistent dedup (for testing).
  @visibleForTesting
  Future<void> clearPersistentDedup() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final keys = prefs.getKeys();
      for (final key in keys) {
        if (key.startsWith(_dedupKeyPrefix) || key == _dedupIndexKey) {
          await prefs.remove(key);
        }
      }
      _sessionNotified.clear();
    } catch (e) {
      dlog(() => '⚠️ clearPersistentDedup failed: $e');
    }
  }

  /// Get pending changes count (for testing/diagnostics).
  int get pendingCount => _pendingChanges.values.fold(0, (a, b) => a + b);

  /// Get session notified count (for testing/diagnostics).
  int get sessionNotifiedCount => _sessionNotified.length;
}
