import 'dart:convert';

import 'package:drift/drift.dart' as d;

import '../../utils/hotel_time_engine.dart';
import '../../utils/id.dart';
import '../../utils/time.dart';
import '../blacklist_ack_store.dart';
import '../blacklist_name_matcher.dart';
import '../daos/outbox_dao.dart';
import '../local_db.dart';

/// تطابق Blacklist واحد: السجل + نتيجة المحرك (مستوى، أجزاء
/// متطابقة/مختلفة بمواضعها، أسباب صريحة).
class BlacklistMatch {
  const BlacklistMatch({required this.entry, required this.result});

  final BlacklistEntry entry;
  final BlacklistMatchResult result;
}

class BlacklistEntry {
  const BlacklistEntry({
    required this.id,
    required this.name,
    required this.createdAt,
    this.nationality,
    this.nationalId,
    this.phone,
    this.reason,
    this.notes,
    this.reportedBy = 'police',
    this.active = true,
    this.localUuid,
    this.serverId,
    this.version,
    this.origin,
    this.vectorClock,
    this.deviceId,
    this.syncTimestamp,
    this.idempotencyKey,
    this.deletedAt,
    this.updatedAt,
  });
  final int id;
  final String name;
  final String? nationality;
  final String? nationalId;
  final String? phone;
  final String? reason;
  final String? notes;
  final String reportedBy;
  final bool active;
  final DateTime createdAt;
  final String? localUuid;
  final int? serverId;
  final int? version;
  final String? origin;
  final String? vectorClock;
  final String? deviceId;
  final int? syncTimestamp;
  final String? idempotencyKey;
  final int? deletedAt;
  final int? updatedAt;

  /// هوية السجل للإقرارات ومنع التكرار: UUID حصرًا، لا `id` الرقمي.
  /// سجل قديم بلا UUID يُعرَّف ببصمة اسمه المطبّع.
  String get uuidKey => localUuid != null && localUuid!.isNotEmpty
      ? localUuid!
      : 'blacklist-no-uuid:${BlacklistNameMatcher.nameFingerprint(name)}';
}

class BlacklistRepository {
  BlacklistRepository(this.db) : _outboxDao = OutboxDao(db);
  final AppDatabase db;
  final OutboxDao _outboxDao;

  // فهرس حرف أول + هوية/هاتف لحصر المرشحين قبل أي مسافة تحرير.
  // يُبنى من جديد فقط عند تغيّر بصمة القائمة (UUID+version).
  String? _indexFingerprint;
  List<BlacklistEntry> _indexedEntries = const [];
  Map<String, Set<int>> _firstLetterIndex = const {};
  Map<String, Set<int>> _identityIndex = const {};
  Map<String, Set<int>> _phoneIndex = const {};

  BlacklistEntry _fromRow(BlacklistEntryRow row) {
    return BlacklistEntry(
      id: row.id,
      name: row.name,
      nationality: row.nationality,
      nationalId: row.nationalId,
      phone: row.phone,
      reason: row.reason,
      notes: row.notes,
      reportedBy: row.reportedBy,
      active: row.active,
      createdAt: DateTime.fromMillisecondsSinceEpoch(row.createdAt * 1000),
      localUuid: row.localUuid.isEmpty ? null : row.localUuid,
      serverId: row.serverId,
      version: row.version,
      origin: row.origin,
      vectorClock: row.vectorClock,
      deviceId: row.deviceId,
      syncTimestamp: row.syncTimestamp,
      idempotencyKey: row.idempotencyKey,
      deletedAt: row.deletedAt,
      updatedAt: row.updatedAt,
    );
  }

  Stream<List<BlacklistEntry>> watchAll() {
    final query = (db.select(db.blacklistEntries)
      ..where((t) => t.deletedAt.isNull())
      ..orderBy([(t) => d.OrderingTerm.desc(t.createdAt)]));
    return query.watch().map((rows) => rows.map(_fromRow).toList());
  }

  Future<List<BlacklistEntry>> listAll() async {
    final rows =
        await (db.select(db.blacklistEntries)
              ..where((t) => t.deletedAt.isNull())
              ..orderBy([(t) => d.OrderingTerm.desc(t.createdAt)]))
            .get();
    return rows.map(_fromRow).toList();
  }

  Future<int> addEntry({
    required String name,
    String? nationality,
    String? nationalId,
    String? phone,
    String? reason,
    String? notes,
    String reportedBy = 'police',
    bool active = true,
  }) async {
    final now = Time.nowEpoch();
    final uuid = IdGen.uuid();
    return db.transaction(() async {
      final id = await db
          .into(db.blacklistEntries)
          .insert(
            BlacklistEntriesCompanion(
              name: d.Value(name.trim()),
              nationality: d.Value(nationality?.trim()),
              nationalId: d.Value(nationalId?.trim()),
              phone: d.Value(phone?.trim()),
              reason: d.Value(reason?.trim()),
              notes: d.Value(notes?.trim()),
              reportedBy: d.Value(reportedBy),
              active: d.Value(active),
              createdAt: d.Value(now),
              updatedAt: d.Value(now),
              lastModified: d.Value(now),
              localUuid: d.Value(uuid),
              version: const d.Value(1),
              origin: const d.Value('local'),
              vectorClock: const d.Value('{}'),
              deviceId: const d.Value(''),
              syncTimestamp: const d.Value(0),
            ),
          );

      await _outboxDao.merge(
        entity: 'blacklist',
        op: 'create',
        localUuid: uuid,
        payload: {
          'name': name.trim(),
          'nationality': nationality?.trim() ?? '',
          'nationalId': nationalId?.trim() ?? '',
          'phone': phone?.trim() ?? '',
          'reason': reason?.trim() ?? '',
          'notes': notes?.trim() ?? '',
          'reportedBy': reportedBy,
          'active': active,
          'createdAt': now,
          'lastModified': now,
          'origin': 'mobile',
        },
        clientTs: now,
      );

      return id;
    });
  }

  Future<bool> updateActive(int id, bool active) async {
    return db.transaction(() async {
      final row = await (db.select(
        db.blacklistEntries,
      )..where((t) => t.id.equals(id))).getSingleOrNull();
      if (row == null) {
        return false;
      }
      final now = Time.nowEpoch();
      final updated =
          await (db.update(db.blacklistEntries)
                ..where((t) => t.id.equals(id) & t.version.equals(row.version)))
              .write(
                BlacklistEntriesCompanion(
                  active: d.Value(active),
                  updatedAt: d.Value(now),
                  lastModified: d.Value(now),
                  version: d.Value(row.version + 1),
                ),
              );

      if (updated > 0) {
        await _outboxDao.merge(
          entity: 'blacklist',
          op: 'update',
          localUuid: row.localUuid,
          serverId: row.serverId,
          payload: {'active': active, 'lastModified': now},
          clientTs: now,
        );
      }

      return updated > 0;
    });
  }

  Future<bool> updateEntry({
    required int id,
    required String name,
    String? nationality,
    String? nationalId,
    String? phone,
    String? reason,
    String? notes,
    String? reportedBy,
  }) async {
    return db.transaction(() async {
      final row = await (db.select(
        db.blacklistEntries,
      )..where((t) => t.id.equals(id))).getSingleOrNull();
      if (row == null) {
        return false;
      }
      final now = Time.nowEpoch();
      final updated =
          await (db.update(db.blacklistEntries)
                ..where((t) => t.id.equals(id) & t.version.equals(row.version)))
              .write(
                BlacklistEntriesCompanion(
                  name: d.Value(name.trim()),
                  nationality: d.Value(nationality?.trim()),
                  nationalId: d.Value(nationalId?.trim()),
                  phone: d.Value(phone?.trim()),
                  reason: d.Value(reason?.trim()),
                  notes: d.Value(notes?.trim()),
                  reportedBy: d.Value(reportedBy ?? row.reportedBy),
                  updatedAt: d.Value(now),
                  lastModified: d.Value(now),
                  version: d.Value(row.version + 1),
                ),
              );

      if (updated > 0) {
        await _outboxDao.merge(
          entity: 'blacklist',
          op: 'update',
          localUuid: row.localUuid,
          serverId: row.serverId,
          payload: {
            'name': name.trim(),
            'nationality': nationality?.trim() ?? '',
            'nationalId': nationalId?.trim() ?? '',
            'phone': phone?.trim() ?? '',
            'reason': reason?.trim() ?? '',
            'notes': notes?.trim() ?? '',
            'reportedBy': reportedBy ?? row.reportedBy,
            'active': row.active,
            'lastModified': now,
          },
          clientTs: now,
        );
      }

      return updated > 0;
    });
  }

  /// ✅ إصلاح: حذف ناعم (soft delete) بدلاً من الحذف الفعلي
  /// لتوافق مع آلية المزامنة التي تعتمد على deletedAt
  Future<bool> delete(int id) async {
    return db.transaction(() async {
      final row = await (db.select(
        db.blacklistEntries,
      )..where((t) => t.id.equals(id))).getSingleOrNull();
      if (row == null) {
        return false;
      }

      final now = Time.nowEpoch();
      final nowIso = DateTime.now().toUtc().toIso8601String();

      final updated =
          await (db.update(
            db.blacklistEntries,
          )..where((t) => t.id.equals(id))).write(
            BlacklistEntriesCompanion(
              deletedAt: d.Value(now),
              deletedAtIso: d.Value(nowIso),
              updatedAt: d.Value(now),
              lastModified: d.Value(now),
              version: d.Value(row.version + 1),
            ),
          );

      if (updated > 0) {
        await _outboxDao.merge(
          entity: 'blacklist',
          op: 'update',
          localUuid: row.localUuid,
          serverId: row.serverId,
          payload: {
            'deleted_at': now,
            'updated_at': now,
            'last_modified': now,
            'deleted_at_iso': nowIso,
          },
          clientTs: now,
        );
      }

      return updated > 0;
    });
  }

  /// كل التطابقات القابلة للتنبيه مرتبة بالمستوى ثم الدرجة.
  ///
  /// المحرك [BlacklistNameMatcher] بعقد المالك: أجزاء الاسم الأربعة
  /// مستقلة، 2=مراجعة 3=عالٍ 4=عالٍ جدًا، جزء واحد ضعيف لا يُعاد
  /// هنا إلا بهوية/هاتف (هوية وحدها عالٍ جدًا، هاتف عالٍ على
  /// الأقل)، تقارب مقيد لا يخلط محمد/محمود، أوزان ندرة وموضع.
  /// التشابه ليس إثبات هوية ولا يمنع الحجز تلقائيًا.
  Future<List<BlacklistMatch>> findBlacklistMatches(
    String name, {
    String? nationalId,
    String? phone,
  }) async {
    final entries = await listAll();
    return matchEntries(
      entries,
      name: name,
      nationalId: nationalId,
      phone: phone,
    );
  }

  /// مطابقة ضد قائمة معطاة دون إعادة قراءة قاعدة البيانات لكل حجز.
  /// تعيد القابلة للتنبيه فقط (الضعيف مستبعد).
  List<BlacklistMatch> matchEntries(
    List<BlacklistEntry> entries, {
    required String name,
    String? nationalId,
    String? phone,
  }) {
    final active = entries.where((e) => e.active).toList();
    _ensureIndex(active);
    final candidates = _candidateIndexes(
      name: name,
      nationalId: nationalId,
      phone: phone,
    );
    final matches = <BlacklistMatch>[];
    for (final i in candidates) {
      final entry = _indexedEntries[i];
      final result = BlacklistNameMatcher.match(
        blacklistName: entry.name,
        bookingName: name,
        blacklistNationalId: entry.nationalId,
        bookingNationalId: nationalId,
        blacklistPhone: entry.phone,
        bookingPhone: phone,
      );
      if (result.shouldAlert) {
        matches.add(BlacklistMatch(entry: entry, result: result));
      }
    }
    matches.sort((a, b) {
      final byLevel = b.result.level.index.compareTo(a.result.level.index);
      if (byLevel != 0) return byLevel;
      final byScore = b.result.score.compareTo(a.result.score);
      if (byScore != 0) return byScore;
      return b.result.matchedCount.compareTo(a.result.matchedCount);
    });
    return matches;
  }

  /// UUIDs الحجوزات ذات تنبيه قائم (بلا بيانات حساسة)، بـUUID حصرًا.
  Set<String> flaggedBookingUuids(
    List<BlacklistEntry> entries,
    List<({String uuid, String name, String? nationalId, String? phone})>
    guests,
  ) {
    if (entries.isEmpty || guests.isEmpty) return const {};
    final flagged = <String>{};
    for (final guest in guests) {
      final matches = matchEntries(
        entries,
        name: guest.name,
        nationalId: guest.nationalId,
        phone: guest.phone,
      );
      if (matches.isNotEmpty) flagged.add(guest.uuid);
    }
    return flagged;
  }

  void _ensureIndex(List<BlacklistEntry> active) {
    final fingerprint = active
        .map((e) => '${e.uuidKey}:${e.version ?? 0}')
        .join('|');
    if (fingerprint == _indexFingerprint) return;
    _indexFingerprint = fingerprint;
    _indexedEntries = active;
    final letterIndex = <String, Set<int>>{};
    final identityIndex = <String, Set<int>>{};
    final phoneIndex = <String, Set<int>>{};
    for (var i = 0; i < active.length; i++) {
      final entry = active[i];
      final entryTokens = BlacklistNameMatcher.tokens(entry.name);
      final roles = BlacklistNameMatcher.rolesForTokens(entryTokens);
      for (var t = 0; t < entryTokens.length; t++) {
        for (final letter in _indexLetters(entryTokens[t], roles[t])) {
          letterIndex.putIfAbsent(letter, () => <int>{}).add(i);
        }
      }
      final id = BlacklistNameMatcher.normalizeNationalId(entry.nationalId);
      if (id != null) identityIndex.putIfAbsent(id, () => <int>{}).add(i);
      final phone = BlacklistNameMatcher.normalizePhone(entry.phone);
      if (phone != null) {
        phoneIndex.putIfAbsent(phone, () => <int>{}).add(i);
      }
    }
    _firstLetterIndex = letterIndex;
    _identityIndex = identityIndex;
    _phoneIndex = phoneIndex;
  }

  Set<String> _indexLetters(String token, BlacklistNamePart role) {
    final letters = <String>{};
    final canonical = BlacklistNameMatcher.canonicalToken(
      token,
      isSurname: role == BlacklistNamePart.surname,
    );
    if (canonical.isNotEmpty) letters.add(canonical[0]);
    final asSurname = BlacklistNameMatcher.canonicalToken(
      token,
      isSurname: true,
    );
    if (asSurname.isNotEmpty) letters.add(asSurname[0]);
    if (token.isNotEmpty) letters.add(token[0]);
    return letters;
  }

  Set<int> _candidateIndexes({
    required String name,
    String? nationalId,
    String? phone,
  }) {
    final candidates = <int>{};
    final guestTokens = BlacklistNameMatcher.tokens(name);
    final roles = BlacklistNameMatcher.rolesForTokens(guestTokens);
    for (var t = 0; t < guestTokens.length; t++) {
      for (final letter in _indexLetters(guestTokens[t], roles[t])) {
        final bucket = _firstLetterIndex[letter];
        if (bucket != null) candidates.addAll(bucket);
      }
    }
    final id = BlacklistNameMatcher.normalizeNationalId(nationalId);
    if (id != null) {
      final bucket = _identityIndex[id];
      if (bucket != null) candidates.addAll(bucket);
    }
    final normalizedPhone = BlacklistNameMatcher.normalizePhone(phone);
    if (normalizedPhone != null) {
      final bucket = _phoneIndex[normalizedPhone];
      if (bucket != null) candidates.addAll(bucket);
    }
    return candidates;
  }

  /// عملية إقرار Blacklist في audit_logs — نفس مفتاح Kotlin.
  static const String ackOperation = 'blacklist_ack';

  /// إقرارات مراجعة موثّقة لحجز بالUUID من audit_logs المزامَن
  /// (نظير Kotlin `findAcknowledgements`): operation_type يميّز،
  /// entity_uuid = bookingUuid، وnew_state JSON بالمفاتيح نفسها.
  Future<List<BlacklistAcknowledgement>> findAcknowledgements(
    String bookingUuid,
  ) async {
    if (bookingUuid.trim().isEmpty) return const [];
    final rows =
        await (db.select(db.auditLogs)..where(
              (t) =>
                  t.operationType.equals(ackOperation) &
                  t.entityUuid.equals(bookingUuid) &
                  t.deletedAt.isNull(),
            ))
            .get();
    final acks = <BlacklistAcknowledgement>[];
    for (final row in rows) {
      final ack = _parseAcknowledgement(row);
      if (ack != null) acks.add(ack);
    }
    return acks;
  }

  BlacklistAcknowledgement? _parseAcknowledgement(AuditLog row) {
    try {
      final decoded = jsonDecode(row.newState ?? '');
      if (decoded is! Map<String, dynamic>) return null;
      final blacklistUuid = (decoded['blacklist_uuid'] ?? '').toString();
      if (blacklistUuid.trim().isEmpty) return null;
      final guestNameNormalized = (decoded['guest_name_normalized'] ?? '')
          .toString();
      return BlacklistAcknowledgement(
        bookingUuid: row.entityUuid,
        blacklistUuid: blacklistUuid,
        level: BlacklistAcknowledgement.levelFromWire(
          decoded['level']?.toString(),
        ),
        userName: row.performedBy,
        acknowledgedAtIso: row.timestampIso,
        nameFingerprint: guestNameNormalized.isEmpty
            ? ''
            : BlacklistNameMatcher.nameFingerprint(guestNameNormalized),
        summary: (decoded['summary'] ?? '').toString(),
        identityMatch: decoded['identity_match'] == true,
        phoneMatch: decoded['phone_match'] == true,
        guestNameNormalized: guestNameNormalized,
      );
    } catch (_) {
      return null;
    }
  }

  /// تسجيل إقرار مراجعة في audit_logs + outbox بمعاملة واحدة —
  /// نفس مفاتيح وبصمة Kotlin. يرمي عند الفشل ليُعلنه المستدعي؛
  /// لا ابتلاع صامت ولا رجوع لكتابة prefs.
  Future<void> recordAcknowledgement(BlacklistAcknowledgement ack) async {
    if (ack.bookingUuid.trim().isEmpty || ack.blacklistUuid.trim().isEmpty) {
      throw ArgumentError('إقرار Blacklist يتطلب bookingUuid وblacklistUuid');
    }
    final now = Time.nowEpoch();
    final uuid = IdGen.uuid();
    final payload = <String, dynamic>{
      'blacklist_uuid': ack.blacklistUuid,
      'level': ack.levelWireName,
      'summary': ack.summary,
      'guest_name_normalized': ack.guestNameNormalized,
      'identity_match': ack.identityMatch,
      'phone_match': ack.phoneMatch,
    };
    final newState = jsonEncode(payload);
    final hotelDayKey = HotelTimeEngine.getHotelDayKey();
    final timestampIso = Time.nowIso();
    final performedBy = ack.userName.trim().isEmpty
        ? 'unknown'
        : ack.userName.trim();
    await db.transaction(() async {
      await db
          .into(db.auditLogs)
          .insert(
            AuditLogsCompanion(
              operationType: const d.Value(ackOperation),
              action: const d.Value(ackOperation),
              entityType: const d.Value('bookings'),
              entityUuid: d.Value(ack.bookingUuid),
              newState: d.Value(newState),
              performedBy: d.Value(performedBy),
              hotelDayKey: d.Value(hotelDayKey),
              timestamp: d.Value(now),
              timestampIso: d.Value(timestampIso),
              localUuid: d.Value(uuid),
              createdAt: d.Value(now),
              updatedAt: d.Value(now),
              lastModified: d.Value(now),
              createdAtEpoch: d.Value(now),
              lastModifiedEpoch: d.Value(now),
              version: const d.Value(1),
              origin: const d.Value('local'),
              vectorClock: const d.Value('{}'),
              deviceId: const d.Value(''),
              syncTimestamp: const d.Value(0),
            ),
          );
      await _outboxDao.merge(
        entity: 'audit_logs',
        op: 'create',
        localUuid: uuid,
        payload: {
          'operationType': ackOperation,
          'action': ackOperation,
          'entityType': 'bookings',
          'entityUuid': ack.bookingUuid,
          'newState': newState,
          'performedBy': performedBy,
          'hotelDayKey': hotelDayKey,
          'timestamp': now,
          'timestampIso': timestampIso,
          'createdAt': now,
          'lastModified': now,
          'origin': 'mobile',
        },
        clientTs: now,
      );
    });
  }

  /// هل سبق الإقرار بهذا التنبيه؟ audit_logs أولًا، وprefs القديمة
  /// احتياط قراءة فقط. نفس سياسة Kotlin: نفس الحجز×السجل والاسم
  /// المطبّع/بصمته ومستوى لا يرتفع ودون دليل هوية/هاتف جديد.
  Future<bool> isAcknowledged({
    required String bookingUuid,
    required String blacklistUuid,
    required BlacklistMatchLevel level,
    required String guestName,
    bool identityMatch = false,
    bool phoneMatch = false,
  }) async {
    final normalized = BlacklistNameMatcher.normalize(guestName);
    final fingerprint = BlacklistNameMatcher.nameFingerprint(guestName);
    bool matches(BlacklistAcknowledgement a) =>
        a.blacklistUuid == blacklistUuid &&
        a.level.index >= level.index &&
        (a.guestNameNormalized == normalized ||
            (a.guestNameNormalized.isEmpty &&
                a.nameFingerprint == fingerprint)) &&
        (!identityMatch || a.identityMatch) &&
        (!phoneMatch || a.phoneMatch);
    final auditAcks = await findAcknowledgements(bookingUuid);
    if (auditAcks.any(matches)) return true;
    final legacyAcks = await BlacklistAckStore().loadAcks();
    return legacyAcks.where((a) => a.bookingUuid == bookingUuid).any(matches);
  }

  Future<bool> isNameBlacklisted(
    String name, {
    String? nationalId,
    String? phone,
  }) async {
    final matches = await findBlacklistMatches(
      name,
      nationalId: nationalId,
      phone: phone,
    );
    return matches.isNotEmpty;
  }

  /// أعلى تطابق قابل للتنبيه أو `null` (توافق مع المستدعين القدامى).
  Future<BlacklistEntry?> findBlacklistMatch(
    String name, {
    String? nationalId,
    String? phone,
  }) async {
    final matches = await findBlacklistMatches(
      name,
      nationalId: nationalId,
      phone: phone,
    );
    return matches.isEmpty ? null : matches.first.entry;
  }
}
