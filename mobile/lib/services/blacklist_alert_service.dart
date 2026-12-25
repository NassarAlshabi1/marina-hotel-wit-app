// ignore_for_file: discarded_futures, use_build_context_synchronously
// ═══════════════════════════════════════════════════════════════
//  blacklist_alert_service.dart — خدمة تنبيهات القائمة السوداء
//  تراقب تسجيل دخول النزلاء وتطابق أسماءهم مع القائمة السوداء
//  تعرض تنبيه فوري على الشاشة الرئيسية عند المطابقة
// ═══════════════════════════════════════════════════════════════

import 'dart:async';
import 'dart:convert';

import 'package:drift/drift.dart' show Variable;
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../services/local_db.dart';
import '../services/repositories/blacklist_repository.dart';
import '../utils/safe_prefs.dart';
import 'blacklist_ack_store.dart';
import 'blacklist_name_matcher.dart';
import 'sync_notification_manager.dart';

/// نموذج تنبيه القائمة السوداء
class BlacklistAlert {
  const BlacklistAlert({
    required this.guestName,
    required this.roomNumber,
    required this.bookingId,
    required this.blacklistEntry,
    required this.detectedAt,
    this.level = BlacklistMatchLevel.review,
    this.bookingUuid,
  });

  factory BlacklistAlert.fromJson(
    Map<String, dynamic> json,
    BlacklistEntry entry,
  ) {
    return BlacklistAlert(
      guestName: json['guestName'] as String,
      roomNumber: json['roomNumber'] as String,
      bookingId: json['bookingId'] as int,
      blacklistEntry: entry,
      detectedAt: DateTime.parse(json['detectedAt'] as String),
      level: BlacklistMatchLevel.values.firstWhere(
        (l) => l.name == json['level'],
        orElse: () => BlacklistMatchLevel.review,
      ),
      bookingUuid: json['bookingUuid'] as String?,
    );
  }

  final String guestName;
  final String roomNumber;
  final int bookingId;
  final BlacklistEntry blacklistEntry;
  final DateTime detectedAt;
  final BlacklistMatchLevel level;
  final String? bookingUuid;

  String get displayName => '${blacklistEntry.name} (غرفة $roomNumber)';

  String get reasonText => blacklistEntry.reason ?? 'سبب غير محدد';

  Map<String, dynamic> toJson() => {
    'guestName': guestName,
    'roomNumber': roomNumber,
    'bookingId': bookingId,
    'blacklistName': blacklistEntry.name,
    'blacklistUuid': blacklistEntry.uuidKey,
    'level': level.name,
    'bookingUuid': bookingUuid,
    'detectedAt': detectedAt.toIso8601String(),
  };
}

/// خدمة تنبيهات القائمة السوداء — Singleton
class BlacklistAlertService {
  BlacklistAlertService([BlacklistRepository? repo]) : _injectedRepo = repo;
  BlacklistAlertService._() : _injectedRepo = null;
  static final BlacklistAlertService instance = BlacklistAlertService._();

  /// ✅ (توافق فرع الأداء) بناء بخزنة محقونة — تستخدمه اختبارات
  /// test/neww التي تفحص التنبيه مباشرة دون المرور بقاعدة كاملة.
  final BlacklistRepository? _injectedRepo;

  /// ✅ (منقول من فرع الأداء) يفحص [guestName] ضد القائمة السوداء
  /// ويرسل إشعار نظام عند المطابقة. يعيد عنصر القائمة المطابق أو
  /// null عند عدم المطابقة/الفشل — فشل الإشعار نفسه لا يمنع إرجاع
  /// المطابقة (قناة الإشعارات قد تكون غير متاحة في الاختبارات).
  Future<BlacklistEntry?> notifyIfBlacklisted({
    required String guestName,
    int? bookingId,
    String? roomNumber,
    String? nationalId,
    String? phone,
    String? bookingUuid,
  }) async {
    try {
      final matches = await _injectedRepo!.findBlacklistMatches(
        guestName,
        nationalId: nationalId,
        phone: phone,
      );
      if (matches.isEmpty) return null;
      final top = matches.first;
      final match = top.entry;
      // منع تكرار الإشعار لنفس الحجز×السجل بمستوى لا يرتفع؛
      // الربط بـUUID الحجز حصرًا لا برقمه المحلي.
      if (bookingUuid != null && bookingUuid.isNotEmpty) {
        final store = BlacklistAckStore();
        if (await store.wasNotified(
          bookingUuid: bookingUuid,
          blacklistUuid: match.uuidKey,
          level: top.result.level,
        )) {
          return match;
        }
        await store.markNotified(
          bookingUuid: bookingUuid,
          blacklistUuid: match.uuidKey,
          level: top.result.level,
        );
      }
      try {
        final where = [
          if (roomNumber != null && roomNumber.isNotEmpty) 'غرفة $roomNumber',
          if (bookingId != null) 'حجز #$bookingId',
        ].join(' — ');
        await SyncNotificationManager.instance.showSystemNotification(
          title: 'تحذير أمني — مطلوب في القائمة السوداء',
          // بلا هوية/هاتف/سبب في الإشعار — المستوى والاسم فقط،
          // والتشابه ليس إثبات هوية.
          body:
              '${match.name}${where.isEmpty ? '' : ' ($where)'} — '
              '${top.result.level.label}. التشابه ليس إثباتًا '
              'للهوية؛ راجع الحجز قبل أي إجراء.',
          payload: 'blacklist:${match.uuidKey}',
        );
      } catch (_) {
        // فشل الإشعار لا يلغي المطابقة — المتصل قد يعرض تنبيهاً بديلاً.
      }
      return match;
    } catch (_) {
      return null;
    }
  }

  static const _storageKey = 'blacklist_alerts';

  final _alertsController = StreamController<List<BlacklistAlert>>.broadcast();
  Stream<List<BlacklistAlert>> get alertsStream => _alertsController.stream;

  List<BlacklistAlert> _activeAlerts = [];
  List<BlacklistAlert> get activeAlerts => List.unmodifiable(_activeAlerts);

  bool _initialized = false;

  /// تهيئة — تحميل التنبيهات المحفوظة + فحص النزلاء الحاليين
  Future<void> initialize(AppDatabase db) async {
    if (_initialized) return;
    _initialized = true;

    await _loadPersistedAlerts(db);
    await _scanCurrentGuests(db);
    _alertsController.add(_activeAlerts);
  }

  /// فحص نزيل جديد عند تسجيل الدخول
  Future<BlacklistAlert?> checkGuest({
    required AppDatabase db,
    required String guestName,
    required String roomNumber,
    required int bookingId,
    String? nationalId,
    String? phone,
    String? bookingUuid,
  }) async {
    final repo = BlacklistRepository(db);
    final matches = await repo.findBlacklistMatches(
      guestName,
      nationalId: nationalId,
      phone: phone,
    );
    if (matches.isEmpty) return null;
    final top = matches.first;
    final match = top.entry;

    // مُقرّ به قبل الحفظ لنفس الحجز×السجل؟ لا تنبيه مكرر.
    if (bookingUuid != null && bookingUuid.isNotEmpty) {
      final acked = await BlacklistAckStore().isAcknowledged(
        bookingUuid: bookingUuid,
        blacklistUuid: match.uuidKey,
        level: top.result.level,
        nameFingerprint: BlacklistNameMatcher.nameFingerprint(guestName),
        identityMatch: top.result.identityMatch,
        phoneMatch: top.result.phoneMatch,
      );
      if (acked) return null;
    }

    // تحقق من عدم وجود تنبيه مكرر لنفس الحجز×السجل
    final existing = _activeAlerts.where(
      (a) =>
          a.bookingId == bookingId && a.blacklistEntry.uuidKey == match.uuidKey,
    );
    if (existing.isNotEmpty) return existing.first;

    final alert = BlacklistAlert(
      guestName: guestName,
      roomNumber: roomNumber,
      bookingId: bookingId,
      blacklistEntry: match,
      detectedAt: DateTime.now(),
      level: top.result.level,
      bookingUuid: bookingUuid,
    );

    _activeAlerts.insert(0, alert);
    _alertsController.add(_activeAlerts);
    await _persistAlerts();

    debugPrint(
      '🚨 BLACKLIST ALERT: ${top.result.level.name} in room $roomNumber',
    );

    return alert;
  }

  /// فحص كل النزلاء الحاليين (عند تشغيل التطبيق)
  Future<void> _scanCurrentGuests(AppDatabase db) async {
    try {
      final activeBookings = await db
          .customSelect(
            'SELECT id, local_uuid, guest_name, guest_phone, '
            'guest_id_number, room_number FROM bookings '
            'WHERE status = ? AND deleted_at IS NULL AND actual_checkout IS NULL',
            variables: [const Variable<String>('checked_in')],
          )
          .get();

      final repo = BlacklistRepository(db);
      var newAlerts = 0;

      final ackStore = BlacklistAckStore();
      for (final row in activeBookings) {
        final guestName = row.data['guest_name'] as String;
        final roomNumber = row.data['room_number'] as String;
        final bookingId = row.data['id'] as int;
        final bookingUuid = row.data['local_uuid'] as String?;
        final matches = await repo.findBlacklistMatches(
          guestName,
          nationalId: row.data['guest_id_number'] as String?,
          phone: row.data['guest_phone'] as String?,
        );
        for (final m in matches) {
          if (_activeAlerts.any(
            (a) =>
                a.bookingId == bookingId &&
                a.blacklistEntry.uuidKey == m.entry.uuidKey,
          )) {
            continue;
          }
          // إقرار موثق قبل الحفظ يكتم إعادة التنبيه لنفس
          // الحجز×السجل ما لم يرتفع المستوى أو يظهر دليل جديد.
          if (bookingUuid != null && bookingUuid.isNotEmpty) {
            final acked = await ackStore.isAcknowledged(
              bookingUuid: bookingUuid,
              blacklistUuid: m.entry.uuidKey,
              level: m.result.level,
              nameFingerprint: BlacklistNameMatcher.nameFingerprint(guestName),
              identityMatch: m.result.identityMatch,
              phoneMatch: m.result.phoneMatch,
            );
            if (acked) continue;
          }
          _activeAlerts.add(
            BlacklistAlert(
              guestName: guestName,
              roomNumber: roomNumber,
              bookingId: bookingId,
              blacklistEntry: m.entry,
              detectedAt: DateTime.now(),
              level: m.result.level,
              bookingUuid: bookingUuid,
            ),
          );
          newAlerts++;
        }
      }

      if (newAlerts > 0) {
        debugPrint('🚨 Blacklist scan: $newAlerts new alert(s) found');
        await _persistAlerts();
      }
    } catch (e) {
      debugPrint('⚠️ Blacklist scan failed: $e');
    }
  }

  /// إزالة تنبيه عند مغادرة النزيل
  Future<void> dismissAlert(int bookingId) async {
    _activeAlerts = _activeAlerts
        .where((a) => a.bookingId != bookingId)
        .toList();
    _alertsController.add(_activeAlerts);
    await _persistAlerts();
  }

  /// إزالة كل التنبيهات
  Future<void> clearAll() async {
    _activeAlerts = [];
    _alertsController.add(_activeAlerts);
    await _persistAlerts();
  }

  /// تحميل التنبيهات المحفوظة من SharedPreferences
  Future<void> _loadPersistedAlerts(AppDatabase db) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final jsonStr = prefs.safeString(_storageKey);
      if (jsonStr == null || jsonStr.isEmpty) return;

      final list = jsonDecode(jsonStr) as List;
      final repo = BlacklistRepository(db);
      final allEntries = await repo.listAll();

      _activeAlerts = [];
      for (final item in list) {
        final json = item as Map<String, dynamic>;
        final bookingId = json['bookingId'] as int;

        // تحقق من أن النزيل لا يزال مسجلاً
        final booking = await db
            .customSelect(
              'SELECT id FROM bookings WHERE id = ? AND status = ? AND deleted_at IS NULL',
              variables: [
                Variable<int>(bookingId),
                const Variable<String>('checked_in'),
              ],
            )
            .getSingleOrNull();

        if (booking == null) continue; // النزيل غادر — تخطى

        // ابحث بـUUID السجل أولًا، والاسم توافق للبيانات القديمة
        final uuid = json['blacklistUuid'] as String?;
        final name = json['blacklistName'] as String;
        final entry = allEntries
            .where((e) => uuid != null ? e.uuidKey == uuid : e.name == name)
            .firstOrNull;
        if (entry == null || !entry.active) continue;

        _activeAlerts.add(BlacklistAlert.fromJson(json, entry));
      }
    } catch (e) {
      debugPrint('⚠️ Failed to load blacklist alerts: $e');
    }
  }

  /// حفظ التنبيهات في SharedPreferences
  Future<void> _persistAlerts() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final jsonStr = jsonEncode(_activeAlerts.map((a) => a.toJson()).toList());
      await prefs.setString(_storageKey, jsonStr);
    } catch (e) {
      debugPrint('⚠️ Failed to persist blacklist alerts: $e');
    }
  }

  void dispose() {
    _alertsController.close();
  }
}

// ═══════════════════════════════════════════════════════════════
//  Riverpod Providers
// ═══════════════════════════════════════════════════════════════

/// Provider لخدمة تنبيهات القائمة السوداء
final blacklistAlertServiceProvider = Provider<BlacklistAlertService>((ref) {
  return BlacklistAlertService.instance;
});

/// Stream للتنبيهات النشطة (يُستخدم في الـ UI)
final blacklistAlertsProvider = StreamProvider<List<BlacklistAlert>>((ref) {
  final service = ref.read(blacklistAlertServiceProvider);
  return service.alertsStream;
});
