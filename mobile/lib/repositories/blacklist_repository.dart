import 'package:drift/drift.dart' as d;

import '../utils/id.dart';
import '../utils/time.dart';
import '../services/blacklist_name_matcher.dart';
import '../services/daos/outbox_dao.dart';
import '../services/local_db.dart';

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

  /// هوية السجل للإقرارات ومنع التكرار: UUID حصرًا، لا `id` الرقمي.
  /// سجل قديم بلا UUID (قبل المزامنة) يُعرَّف ببصمة اسمه المطبّع.
  String get uuidKey =>
      (localUuid != null && localUuid!.isNotEmpty)
      ? localUuid!
      : 'blacklist-no-uuid:${BlacklistNameMatcher.nameFingerprint(name)}';
}

class BlacklistRepository {
  BlacklistRepository(this.db) : _outboxDao = OutboxDao(db);
  final AppDatabase db;
  final OutboxDao _outboxDao;

  // ذاكرة أجزاء مطبّعة + فهرس حرف أول لحصر المرشحين قبل أي مسافة
  // تحرير (أداء الأجهزة الضعيفة). يُبنى من جديد فقط عند تغيّر بصمة
  // القائمة (UUID+version+active لكل سجل).
  String? _indexFingerprint;
  List<BlacklistEntry> _indexedEntries = const [];
  Map<String, Set<int>> _firstLetterIndex = const {};
  Map<String, Set<int>> _identityIndex = const {};
  Map<String, Set<int>> _phoneIndex = const {};

  BlacklistEntry _fromRow(BlacklistData row) {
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
      createdAt: row.createdAtIso != null
          ? DateTime.tryParse(row.createdAtIso!) ??
                DateTime.fromMillisecondsSinceEpoch(row.createdAt * 1000)
          : DateTime.fromMillisecondsSinceEpoch(row.createdAt * 1000),
      localUuid: row.localUuid,
      serverId: row.serverId,
      version: row.version,
    );
  }

  Stream<List<BlacklistEntry>> watchAll() {
    final query = (db.select(db.blacklist)
      ..where((t) => t.deletedAt.isNull())
      ..orderBy([(t) => d.OrderingTerm.desc(t.createdAt)]));
    return query.watch().map((rows) => rows.map(_fromRow).toList());
  }

  Future<List<BlacklistEntry>> listAll() async {
    final rows =
        await (db.select(db.blacklist)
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
          .into(db.blacklist)
          .insert(
            BlacklistCompanion(
              name: d.Value(name.trim()),
              nationality: d.Value(nationality?.trim()),
              nationalId: d.Value(nationalId?.trim()),
              phone: d.Value(phone?.trim()),
              reason: d.Value(reason?.trim()),
              notes: d.Value(notes?.trim()),
              reportedBy: d.Value(reportedBy),
              active: d.Value(active),
              createdAt: d.Value(now),
              createdAtIso: d.Value(DateTime.now().toIso8601String()),
              updatedAt: d.Value(now),
              lastModified: d.Value(now),
              localUuid: d.Value(uuid),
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
        db.blacklist,
      )..where((t) => t.id.equals(id))).getSingleOrNull();
      if (row == null) {
        return false;
      }
      final now = Time.nowEpoch();
      final updated =
          await (db.update(db.blacklist)
                ..where((t) => t.id.equals(id) & t.version.equals(row.version)))
              .write(
                BlacklistCompanion(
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
        db.blacklist,
      )..where((t) => t.id.equals(id))).getSingleOrNull();
      if (row == null) {
        return false;
      }
      final now = Time.nowEpoch();
      final updated =
          await (db.update(db.blacklist)
                ..where((t) => t.id.equals(id) & t.version.equals(row.version)))
              .write(
                BlacklistCompanion(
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
        db.blacklist,
      )..where((t) => t.id.equals(id))).getSingleOrNull();
      if (row == null) {
        return false;
      }

      final now = Time.nowEpoch();
      final nowIso = DateTime.now().toUtc().toIso8601String();

      final updated =
          await (db.update(db.blacklist)..where((t) => t.id.equals(id))).write(
            BlacklistCompanion(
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
          payload: {'deletedAt': now, 'lastModified': now},
          clientTs: now,
        );
      }

      return updated > 0;
    });
  }

  /// كل التطابقات القابلة للتنبيه مرتبة بالمستوى ثم الدرجة.
  ///
  /// المحرك هو [BlacklistNameMatcher] بعقده النهائي الموحّد حرفيًا
  /// مع Kotlin: تصنيف بالعدد الفعّال (عبر المواضع نصفًا) ≥4 مرتفع
  /// جدًا، ≥3 مرتفع، ≥2 مراجعة، ≥1 ضعيف لا يُعاد هنا؛ اكتمال
  /// 2/2 = مرتفع و3/3 = مرتفع جدًا؛ هوية مطابقة = مرتفع جدًا
  /// مستقل، هاتف مطابق = مرتفع على الأقل ويرفع جزأين فأكثر درجة.
  /// التشابه ليس إثبات هوية ولا يمنع الحجز.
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

  /// مطابقة ضد قائمة معطاة (للمؤشر القائم في قائمة الحجوزات دون
  /// إعادة قراءة قاعدة البيانات لكل حجز). تعيد القابلة للتنبيه فقط.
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

  /// UUIDs الحجوزات ذات تنبيه Blacklist قائم (مؤشر قائمة الحجوزات،
  /// بلا أي بيانات حساسة). الربط بـUUID الحجز حصرًا.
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
        // يُفهرس الحرف الأول للصورة القانونية ولصورة إسقاط «ال»
        // معًا حتى لا يفوت مرشح عبر المواضع (لقب × اسم ثانٍ).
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

  /// حروف أولى محتملة لجزء: قانونيته بموضعه، وقانونيته لو كان لقبًا.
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

  /// حصر المرشحين: من يشارك حرفًا أولًا مع أي جزء من اسم الحجز
  /// (التطابق التام والتقريب المقيد يشترطان الحرف الأول نفسه)،
  /// مضافًا إليهم مطابقو الهوية/الهاتف مهما اختلف الاسم.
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
