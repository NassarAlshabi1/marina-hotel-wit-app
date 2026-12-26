// ══════════════════════════════════════════════════════════════════
//  pull_parity_policy.dart — Kotlin pull-parity decisions (pure)
// ══════════════════════════════════════════════════════════════════
//
// قرارات سحب نقية مطابقة لعقد Kotlin الحالي
// (SyncManager.pullDelta + SyncIngestorRegistry.applyRecord +
// SyncPreferences.notePullRoleScope)، معزولة هنا لتُختبر مباشرة
// دون شبكة أو قاعدة بيانات. مدير المزامنة يملك التدفق والتسجيل؛
// هذا الملف يملك الحكم فقط.

import 'dart:convert';

/// حجم صفحة سحب الدلتا — Kotlin `DELTA_PULL_BATCH_SIZE`.
const int deltaPullPageSize = 250;

/// حجم صفحة السحب الكامل — Kotlin `FULL_PULL_BATCH_SIZE`.
const int fullPullPageSize = 500;

/// سقف شفاء الحجر قبل صفحات السحب — Kotlin `PULL_QUARANTINE_HEAL_LIMIT`.
const int pullQuarantineHealLimit = 500;

/// أقصى إعادة قراءة لصفحة `repair_pending` بلا تقدم مؤشر (Kotlin: 3).
const int repairPendingMaxRetries = 3;

/// مفتاح نطاق رؤية السحب — نفس مفتاح Kotlin `cf_pull_role_scope`
/// حتى يبقى المعنى واحداً عبر العميلين على الجهاز نفسه.
const String pullRoleScopePrefsKey = 'cf_pull_role_scope';

/// علم replay دور معلّق: توسّع اكتُشف أثناء دورة جارية فأُجّل تصفيره؛
/// دائم عبر موت العملية حتى لا يضيع طلب إعادة اللعب الكاملة.
const String pullRoleReplayPendingPrefsKey = 'cf_pull_role_replay_pending';

/// هل الدور مميّز الرؤية (يرى app_users/رواتب/تدقيق)؟
/// null = دور مجهول لا يغيّر شيئاً — نظير `isPrivilegedRole` في Kotlin.
bool? privilegedPullRole(String? role) {
  final normalized = role?.trim().toLowerCase();
  if (normalized == null || normalized.isEmpty) return null;
  return normalized == 'admin' ||
      normalized == 'manager' ||
      normalized == 'supervisor';
}

/// اسم نطاق الرؤية المخزّن لدور معلوم.
String pullRoleScopeName(bool privileged) =>
    privileged ? 'privileged' : 'restricted';

enum PullRoleScopeAction {
  /// دور مجهول أو نطاق لم يتغير — لا شيء.
  none,

  /// سجّل النطاق الجديد فقط (أول مشاهدة أو تضييق مقيّد بعد مميّز):
  /// التضييق لا يصفّر المؤشر، فالمرئي سابقاً لا يُنسى.
  recordOnly,

  /// توسّع مقيّد→مميّز: صفوف حساسة حجبتها جلسة مقيّدة وتقدم المؤشر
  /// فوقها؛ يُصفَّر المؤشر ويُطلب replay كامل وإلا اختفت للأبد.
  resetCursorForReplay,
}

/// حكم انتقال نطاق رؤية السحب — نظير `notePullRoleScope` في Kotlin.
PullRoleScopeAction pullRoleScopeAction({
  required String? previousScope,
  required bool? privileged,
}) {
  if (privileged == null) return PullRoleScopeAction.none;
  final scope = pullRoleScopeName(privileged);
  if (previousScope == scope) return PullRoleScopeAction.none;
  if (previousScope == 'restricted' && privileged) {
    return PullRoleScopeAction.resetCursorForReplay;
  }
  return PullRoleScopeAction.recordOnly;
}

/// دور JWT من حمولته دون تحقق توقيع (الخادم وحده يتحقق؛ هنا نقرأ
/// نطاق الرؤية فقط كما يفعل `jwtRole` في Kotlin). null عند أي تشوه.
String? jwtRoleClaim(String? token) {
  if (token == null || token.isEmpty) return null;
  final parts = token.split('.');
  if (parts.length != 3) return null;
  try {
    var payload = parts[1].replaceAll('-', '+').replaceAll('_', '/');
    payload = payload.padRight((payload.length + 3) ~/ 4 * 4, '=');
    final decoded = jsonDecode(utf8.decode(base64Decode(payload)));
    if (decoded is Map && decoded['role'] != null) {
      return decoded['role'].toString();
    }
  } catch (_) {
    return null;
  }
  return null;
}

/// سحب كامل عند مؤشر صفر أو علم اكتمال غير مضبوط، ما لم يكن دلتا
/// صريحة (deltaOnly لا يبدأ bootstrap صامتاً — نظير Kotlin).
bool isFullPullCycle({
  required bool deltaOnly,
  required bool fullSyncCompleted,
  required int cursor,
}) => !deltaOnly && (!fullSyncCompleted || cursor == 0);

/// حجم صفحة الدورة: كامل 500، دلتا 250 — ثابت كما في Kotlin.
int pullPageSizeFor({required bool fullPull}) =>
    fullPull ? fullPullPageSize : deltaPullPageSize;

/// طابع epoch بالثواني من قيمة سلك (رقم/نص)، مع ردّ الميلي لثوانٍ
/// فوق عتبة Kotlin `MILLIS_THRESHOLD` (1e11). null عند الغياب/التشوه.
int? epochSecondsOf(Object? value) {
  final int? raw = switch (value) {
    int() => value,
    num() => value.toInt(),
    String() => int.tryParse(value.trim()),
    _ => null,
  };
  if (raw == null) return null;
  return raw > 100000000000 ? raw ~/ 1000 : raw;
}

/// `deleted_at = 0` غياب لا حذفية (صفوف قديمة) — نظير Kotlin الذي
/// يحذف المفتاح قبل فحص الحذف. يعيد نسخة منظّفة أو الأصل إن لم يتغير.
Map<String, dynamic> withoutZeroDeletedAt(Map<String, dynamic> record) {
  if (!record.containsKey('deleted_at')) return record;
  if (epochSecondsOf(record['deleted_at']) != 0) return record;
  // H2: deleted_at=0 غياب/إحياء — يُكتب null صراحة لا يُحذف
  // المفتاح، فحذف المفتاح كان يترك حذفيّة محلية قائمة رغم
  // وصول صف حي أحدث (إحياء لا يصل).
  return Map<String, dynamic>.from(record)..['deleted_at'] = null;
}

// ── عقد صفحة السحب الصارم ────────────────────────────────────────

enum PullPageVerdict {
  /// صفحة سليمة تُطبَّق ويتقدم المؤشر إلى مؤشرها.
  apply,

  /// `repair_pending` بلا صفوف وبلا تقدم: أعد قراءة المؤشر نفسه
  /// (إصلاح خادمي مُقَرّ) ضمن سقف المحاولات.
  retryRepairPending,

  /// عقد مكسور: دورة فاشلة، لا تطبيق ولا تقدم مؤشر.
  reject,
}

class PullPageDecision {
  const PullPageDecision(this.verdict, {this.nextCursor, this.error});

  final PullPageVerdict verdict;
  final int? nextCursor;
  final String? error;
}

/// تحقق صارم من صفحة سحب قبل تطبيق أي صف منها — نظير Kotlin:
/// مؤشر غائب/فاسد أو `has_more` غائب أو تراجع مؤشر أو صفوف بلا
/// تقدم أو توقف ترقيم أو أخطاء جداول خادمية = رفض كامل قبل التطبيق.
/// الاستثناء الوحيد توقف `repair_pending` الفارغ ضمن سقف المحاولات.
PullPageDecision validatePullPage({
  required Map<String, dynamic> data,
  required int cursor,
  required int repairRetriesUsed,
  required int pagesDone,
  required int maxPagesPerCycle,
}) {
  PullPageDecision reject(String error) =>
      PullPageDecision(PullPageVerdict.reject, error: error);

  final tableErrors = data['errors'];
  if (tableErrors is List && tableErrors.isNotEmpty) {
    return reject(
      'Pull skipped ${tableErrors.length} remote table(s): '
      '${tableErrors.join('; ')}',
    );
  }
  if (tableErrors != null && tableErrors is! List) {
    return reject('Pull response errors field is not a list');
  }

  final rawChanges = data['changes'];
  if (rawChanges != null && rawChanges is! List) {
    return reject('Pull response changes field is not a list');
  }
  final changes = (rawChanges as List?) ?? const [];

  // M: مؤشر بالميلي ثانية يُرفض صراحة لا يُحوَّل صمتاً —
  // تحويله كان يخفي كسر عقد Worker ويقدّم مؤشراً ملتبساً.
  final rawCursor = data['cursor'];
  final rawCursorInt = rawCursor is num
      ? rawCursor.toInt()
      : int.tryParse(rawCursor?.toString().trim() ?? '');
  if (rawCursorInt != null && rawCursorInt > 100000000000) {
    return reject('Pull cursor is milliseconds, expected seconds');
  }
  final nextCursor = epochSecondsOf(data['cursor']);
  if (nextCursor == null) {
    return reject('Pull response is missing a valid cursor');
  }
  final hasMore = data['has_more'];
  if (hasMore is! bool) {
    return reject('Pull response is missing has_more');
  }
  if (nextCursor < cursor) {
    return reject('Pull cursor regressed from $cursor to $nextCursor');
  }
  if (changes.isNotEmpty && nextCursor <= cursor) {
    return reject('Pull returned records without advancing the cursor');
  }
  if (hasMore && nextCursor == cursor) {
    if (changes.isEmpty &&
        data['repair_pending'] == true &&
        repairRetriesUsed < repairPendingMaxRetries &&
        pagesDone + 1 < maxPagesPerCycle) {
      return PullPageDecision(
        PullPageVerdict.retryRepairPending,
        nextCursor: nextCursor,
      );
    }
    return reject('Pull pagination stalled at cursor $cursor');
  }
  return PullPageDecision(PullPageVerdict.apply, nextCursor: nextCursor);
}

// ── LWW: last_modified ثم ساعة المتجه ثم version ─────────────────

/// ساعة متجه كخريطة عدّادات؛ التشوه/الغياب = فارغة.
Map<String, int> vectorClockCounters(Object? raw) {
  if (raw is Map) {
    return {
      for (final e in raw.entries)
        e.key.toString(): (e.value as num?)?.toInt() ?? 0,
    };
  }
  if (raw is String && raw.isNotEmpty && raw != '{}') {
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map) return vectorClockCounters(decoded);
    } catch (_) {
      return const {};
    }
  }
  return const {};
}

/// هل تهيمن [a] على [b] (لا عدّاد خلف وعدّاد واحد على الأقل أمام)؟
bool vectorClockDominates(Object? a, Object? b) {
  final left = vectorClockCounters(a);
  final right = vectorClockCounters(b);
  var ahead = false;
  for (final key in {...left.keys, ...right.keys}) {
    final l = left[key] ?? 0;
    final r = right[key] ?? 0;
    if (l < r) return false;
    if (l > r) ahead = true;
  }
  return ahead;
}

/// تزامن ساعتين: كل طرف متقدم على الآخر في عدّاد ما؛ الفارغة لا تتزامن.
bool vectorClocksConcurrent(Object? a, Object? b) {
  final left = vectorClockCounters(a);
  final right = vectorClockCounters(b);
  if (left.isEmpty || right.isEmpty) return false;
  var leftAhead = false;
  var rightAhead = false;
  for (final key in {...left.keys, ...right.keys}) {
    final l = left[key] ?? 0;
    final r = right[key] ?? 0;
    if (l > r) leftAhead = true;
    if (r > l) rightAhead = true;
  }
  return leftAhead && rightAhead;
}

/// ساعة محلية مصفّرة (عدّاد وحيد =1 منفصل عن مفاتيح الخادم وتاريخه
/// أعمق): تاريخ مفقود لا تزامن حقيقي — تُعتمد نسخة الخادم.
bool isZeroedLocalClock(Object? local, Object? remote) {
  final left = vectorClockCounters(local);
  if (left.length != 1) return false;
  final right = vectorClockCounters(remote);
  if (right.isEmpty) return false;
  final entry = left.entries.single;
  if (entry.value != 1 || right.containsKey(entry.key)) return false;
  final remoteHistory = right.values.fold<int>(0, (sum, c) => sum + c);
  return remoteHistory > 1;
}

/// دمج ساعتين (الأقصى لكل عدّاد) بصيغة JSON المحلية.
String mergedVectorClock(Object? a, Object? b) {
  final merged = {...vectorClockCounters(a)};
  vectorClockCounters(b).forEach((key, value) {
    if (value > (merged[key] ?? 0)) merged[key] = value;
  });
  return jsonEncode(merged);
}

/// حكم LWW لصف وارد فوق صف محلي قائم — نظير Kotlin حرفياً:
/// `last_modified` أولاً؛ التعادل لهيمنة ساعة المتجه ثم `version`
/// والتعادل الكامل للمحلي؛ والوارد الأقدم طابعاً يفوز فقط إن كان
/// `version` أعلى (حارس انزياح ساعة الجهاز، الخادم يختم version).
bool remoteWinsLww({
  required int localLastModified,
  required int remoteLastModified,
  required Object? localVectorClock,
  required Object? remoteVectorClock,
  required int localVersion,
  required int remoteVersion,
}) {
  if (remoteLastModified > localLastModified) return true;
  if (remoteLastModified == localLastModified) {
    if (vectorClockDominates(remoteVectorClock, localVectorClock)) {
      return true;
    }
    if (vectorClockDominates(localVectorClock, remoteVectorClock)) {
      return false;
    }
    return remoteVersion > localVersion;
  }
  return remoteVersion > localVersion;
}

/// حذفية واردة أقدم من المحلي تُرفض — نظير `isStaleRemoteTombstone`:
/// محلي محذوف أصلاً بطابع أحدث/مساوٍ، أو محلي حيّ تعديله أحدث من
/// الحذف ونسخة الوارد ليست أعلى.
bool isStaleRemoteTombstone({
  required int? localDeletedAt,
  required int localLastModified,
  required int localVersion,
  required int remoteDeletedAt,
  required int remoteVersion,
}) {
  if (localDeletedAt != null) return localDeletedAt >= remoteDeletedAt;
  return remoteDeletedAt < localLastModified && remoteVersion <= localVersion;
}
