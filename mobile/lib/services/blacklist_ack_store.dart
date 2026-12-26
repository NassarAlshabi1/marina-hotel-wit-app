import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../utils/safe_prefs.dart';
import 'blacklist_name_matcher.dart';

/// إقرار موثّق بمراجعة تنبيه Blacklist قبل حفظ حجز.
///
/// المتابعة بعد حوار التنبيه = إقرار (مستخدم، وقت،
/// bookingUuid×blacklistUuid، مستوى، ملخص) محفوظ محليًا. سياسة
/// Kotlin الموحّدة (`BlacklistAckPolicy`): يُكتم التنبيه فقط لنفس
/// الحجز والسجل والاسم المطبّع وبمستوى لا يرتفع عن المُقرّ به ودون
/// دليل هوية/هاتف جديد؛ أي تغيّر يعيده. الربط بالUUID حصرًا — لا
/// `id` الرقمي. لا تُحفظ أسماء النزلاء هنا (بصمة الاسم المطبّع
/// فقط)، ولا يُسجَّل شيء في log.
///
/// التخزين الأساسي الآن `audit_logs` المزامَن عبر
/// `BlacklistRepository.recordAcknowledgement` بنفس مفاتيح Kotlin
/// (`blacklist_ack` × bookingUuid، وحمولة `blacklist_uuid`/`level`/
/// `summary`/`guest_name_normalized`/`identity_match`/`phone_match`).
/// هذا المخزن prefs احتياط قراءة فقط للإقرارات القديمة قبل النقل:
/// لا كتابة إقرارات جديدة هنا.
class BlacklistAcknowledgement {
  const BlacklistAcknowledgement({
    required this.bookingUuid,
    required this.blacklistUuid,
    required this.level,
    required this.userName,
    required this.acknowledgedAtIso,
    required this.nameFingerprint,
    required this.summary,
    this.identityMatch = false,
    this.phoneMatch = false,
    this.guestNameNormalized = '',
  });

  factory BlacklistAcknowledgement.fromJson(Map<String, dynamic> json) {
    return BlacklistAcknowledgement(
      bookingUuid: (json['bookingUuid'] ?? '').toString(),
      blacklistUuid: (json['blacklistUuid'] ?? '').toString(),
      level: BlacklistMatchLevel.values.firstWhere(
        (l) => l.name == json['level'],
        orElse: () => BlacklistMatchLevel.review,
      ),
      userName: (json['userName'] ?? '').toString(),
      acknowledgedAtIso: (json['acknowledgedAtIso'] ?? '').toString(),
      nameFingerprint: (json['nameFingerprint'] ?? '').toString(),
      summary: (json['summary'] ?? '').toString(),
      identityMatch: json['identityMatch'] == true,
      phoneMatch: json['phoneMatch'] == true,
    );
  }

  final String bookingUuid;
  final String blacklistUuid;
  final BlacklistMatchLevel level;
  final String userName;
  final String acknowledgedAtIso;

  /// بصمة اسم الحجز وقت الإقرار — تغيّرها يعيد التنبيه.
  final String nameFingerprint;

  /// ملخص المستوى والأجزاء (مواضع فقط، بلا أسماء).
  final String summary;

  /// هل كان دليل الهوية/الهاتف حاضرًا وقت الإقرار؟ ظهوره جديدًا
  /// يعيد التنبيه ولو بقي الاسم والمستوى.
  final bool identityMatch;
  final bool phoneMatch;

  /// اسم النزيل المطبّع لحظة الإقرار — بصمة Kotlin في
  /// `guest_name_normalized`؛ تغيّره يعيد التنبيه. الإقرارات
  /// القديمة في prefs تحمله فارغًا وتُقارن ببصمتها [nameFingerprint].
  final String guestNameNormalized;

  /// اسم المستوى على السلك كما يكتبه Kotlin (`Level.name`).
  String get levelWireName => switch (level) {
    BlacklistMatchLevel.none => 'NONE',
    BlacklistMatchLevel.weak => 'WEAK',
    BlacklistMatchLevel.review => 'REVIEW',
    BlacklistMatchLevel.high => 'HIGH',
    BlacklistMatchLevel.veryHigh => 'VERY_HIGH',
  };

  /// قراءة مستوى من السلك بصيغتي Kotlin وDart القديمة.
  static BlacklistMatchLevel levelFromWire(String? raw) =>
      switch ((raw ?? '').trim()) {
        'NONE' || 'none' => BlacklistMatchLevel.none,
        'WEAK' || 'weak' => BlacklistMatchLevel.weak,
        'HIGH' || 'high' => BlacklistMatchLevel.high,
        'VERY_HIGH' || 'veryHigh' => BlacklistMatchLevel.veryHigh,
        _ => BlacklistMatchLevel.review,
      };

  Map<String, dynamic> toJson() => {
    'bookingUuid': bookingUuid,
    'blacklistUuid': blacklistUuid,
    'level': level.name,
    'userName': userName,
    'acknowledgedAtIso': acknowledgedAtIso,
    'nameFingerprint': nameFingerprint,
    'summary': summary,
    'identityMatch': identityMatch,
    'phoneMatch': phoneMatch,
  };
}

/// مخزن الإقرارات وإشعارات التنبيه المرسلة (منع التكرار).
class BlacklistAckStore {
  BlacklistAckStore({SharedPreferences? prefs}) : _prefs = prefs;

  final SharedPreferences? _prefs;

  static const String _ackKey = 'blacklist_ack_v1';
  static const String _notifiedKey = 'blacklist_notified_v1';

  /// حدّ لحجم المخزن المحلي — الأحدث يبقى.
  static const int _maxRecords = 500;

  Future<SharedPreferences> _instance() async =>
      _prefs ?? await SharedPreferences.getInstance();

  Future<List<BlacklistAcknowledgement>> loadAcks() async {
    try {
      final prefs = await _instance();
      final raw = prefs.safeString(_ackKey);
      if (raw == null || raw.isEmpty) return const [];
      final decoded = jsonDecode(raw);
      if (decoded is! List) return const [];
      return decoded
          .whereType<Map<String, dynamic>>()
          .map(BlacklistAcknowledgement.fromJson)
          .toList();
    } catch (_) {
      return const [];
    }
  }

  /// هل سبق الإقرار بهذا التنبيه (حجز×سجل×بصمة اسم) بمستوى لا
  /// يقل عن الحالي ودون دليل هوية/هاتف جديد؟ ارتفاع المستوى أو
  /// تغيّر الاسم أو دليل جديد يعيد التنبيه.
  Future<bool> isAcknowledged({
    required String bookingUuid,
    required String blacklistUuid,
    required BlacklistMatchLevel level,
    required String nameFingerprint,
    bool identityMatch = false,
    bool phoneMatch = false,
  }) async {
    final acks = await loadAcks();
    return acks.any(
      (a) =>
          a.bookingUuid == bookingUuid &&
          a.blacklistUuid == blacklistUuid &&
          a.level.index >= level.index &&
          a.nameFingerprint == nameFingerprint &&
          (!identityMatch || a.identityMatch) &&
          (!phoneMatch || a.phoneMatch),
    );
  }

  /// كتابة قديمة — لا تُستخدم للإقرارات الجديدة (audit_logs هو
  /// الأساس)؛ باقية لاختبارات التوافق وقراءة ما كُتب سابقًا.
  @Deprecated('استخدم BlacklistRepository.recordAcknowledgement')
  Future<void> recordAck(BlacklistAcknowledgement ack) async {
    final prefs = await _instance();
    final acks = await loadAcks();
    final kept =
        acks
            .where(
              (a) =>
                  !(a.bookingUuid == ack.bookingUuid &&
                      a.blacklistUuid == ack.blacklistUuid &&
                      a.nameFingerprint == ack.nameFingerprint),
            )
            .toList()
          ..add(ack);
    final trimmed = kept.length > _maxRecords
        ? kept.sublist(kept.length - _maxRecords)
        : kept;
    await prefs.setString(
      _ackKey,
      jsonEncode(trimmed.map((a) => a.toJson()).toList()),
    );
  }

  String _notifiedId(
    String bookingUuid,
    String blacklistUuid,
    BlacklistMatchLevel level,
  ) =>
      '${BlacklistNameMatcher.dedupeKey(bookingUuid, blacklistUuid)}'
      ':${level.name}';

  Future<List<String>> _loadNotified() async {
    try {
      final prefs = await _instance();
      return prefs.safeStringListOrNull(_notifiedKey) ?? const [];
    } catch (_) {
      return const [];
    }
  }

  /// هل أُرسل إشعار هذا التنبيه من قبل (نفس الحجز والسجل وبمستوى
  /// لا يقل عن الحالي)؟ ارتفاع المستوى يعيد الإشعار.
  Future<bool> wasNotified({
    required String bookingUuid,
    required String blacklistUuid,
    required BlacklistMatchLevel level,
  }) async {
    final notified = await _loadNotified();
    final prefix =
        '${BlacklistNameMatcher.dedupeKey(bookingUuid, blacklistUuid)}:';
    return notified.any((id) {
      if (!id.startsWith(prefix)) return false;
      final notifiedLevel = BlacklistMatchLevel.values.firstWhere(
        (l) => l.name == id.substring(prefix.length),
        orElse: () => BlacklistMatchLevel.none,
      );
      return notifiedLevel.index >= level.index;
    });
  }

  Future<void> markNotified({
    required String bookingUuid,
    required String blacklistUuid,
    required BlacklistMatchLevel level,
  }) async {
    final prefs = await _instance();
    final notified = await _loadNotified();
    final id = _notifiedId(bookingUuid, blacklistUuid, level);
    if (notified.contains(id)) return;
    final updated = [...notified, id];
    final trimmed = updated.length > _maxRecords
        ? updated.sublist(updated.length - _maxRecords)
        : updated;
    await prefs.setStringList(_notifiedKey, trimmed);
  }
}
