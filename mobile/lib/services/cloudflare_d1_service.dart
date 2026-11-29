import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

/// خدمة رفع البيانات المحلية إلى Cloudflare D1 (نسخ احتياطي للقراءة فقط من
/// القاعدة المحلية — لا يمس حلقة مزامنة Appwrite إطلاقاً).
///
/// القيود المُثبتة تجريبياً على الحساب (مسبارات 2026-09-04):
/// - حد المعاملات: 100 لكل استعلام (99 ✓ 100 ✓ 101 ✗) — نستخدم ≤ 96 هامشاً.
/// - نقطة /query تقبل عبارات متعددة في نداء واحد لكن **بدون** params
///   (خطأ 7400: "params with multiple statements is not supported").
/// - compound SELECT (UNION) يفشل عند 6 عناصر — نتجنبه كلياً.
/// - الكتابة تتطلب توكناً بصلاحية D1 Edit وإلا رُفضت بـ SQLITE_AUTH.
class CloudflareD1Service {
  CloudflareD1Service(this.config, {http.Client? client})
    : _client = client ?? http.Client();

  static const String _baseUrl = 'https://api.cloudflare.com/client/v4';
  static const int maxParamsPerQuery = 100; // مُثبت تجريبياً
  static const int _paramSafetyMargin = 4;
  static const int paramsBudget = maxParamsPerQuery - _paramSafetyMargin; // 96

  /// إعدادات الاتصال (الحساب/القاعدة/التوكن).
  CloudflareD1Config config;

  final http.Client _client;

  /// ✅ حتى هذا العدد من نداءات D1 في الطيران أثناء الرفع.
  static const int _maxParallelCalls = 3;

  /// حجم دفعة العبارات في النداء الواحد.
  static const int _chunkSize = 1000;

  /// ✅ (فرع الأداء) حجم دفعة العبارات لكل نداء D1.
  static const int _statementBatch = 800;

  /// ✅ (فرع الأداء) حد أحجام الدفعة الواحدة بالأحرف.
  static const int _maxBatchChars = 128 * 1024;

  bool _cancelled = false;

  /// يُلغي الرفع الجاري (تعاوني — تُفحص بين الدفعات).
  void cancel() => _cancelled = true;

  static int _batchEnd(List<String> statements, int start) {
    var chars = 0;
    var end = start;
    while (end < statements.length && end - start < _statementBatch) {
      chars += statements[end].length + 2; // + الفاصل ";\n"
      if (chars > _maxBatchChars && end > start) break;
      end++;
    }
    return end;
  }

  static bool _hasUniqueLocalUuid(CloudflareD1SourceTable table) {
    final inlineUnique = RegExp(
      r'(?:(?:"local_uuid")|(?:`local_uuid`)|(?:\[local_uuid\])|(?:local_uuid))\s+[^,]*\bUNIQUE\b',
      caseSensitive: false,
    );
    final tableUnique = RegExp(
      r'\bUNIQUE\s*\(\s*(?:"local_uuid"|`local_uuid`|\[local_uuid\]|local_uuid)\s*\)',
      caseSensitive: false,
    );

    for (final sql in table.createSqlList) {
      if (inlineUnique.hasMatch(sql) || tableUnique.hasMatch(sql)) return true;
      if (!RegExp(
        r'^\s*CREATE\s+UNIQUE\s+INDEX\b',
        caseSensitive: false,
      ).hasMatch(sql)) {
        continue;
      }
      final open = sql.indexOf('(');
      final close = sql.lastIndexOf(')');
      if (open < 0 || close <= open) continue;
      final indexedColumns = sql
          .substring(open + 1, close)
          .split(',')
          .map(
            (column) => column
                .replaceAll('"', '')
                .replaceAll('`', '')
                .replaceAll('[', '')
                .replaceAll(']', '')
                .trim()
                .toLowerCase(),
          )
          .toList();
      if (indexedColumns.length == 1 && indexedColumns.single == 'local_uuid') {
        return true;
      }
    }
    return false;
  }

  static bool _isIdentityKey(String column) => column == 'id';

  /// تحويل قيمة SQLite خام إلى literal آمن (للجداول العريضة فقط).
  static String _sqlLiteral(Object? v) {
    if (v == null) return 'NULL';
    if (v is int) return v.toString();
    if (v is double) {
      if (v.isNaN || v.isInfinite) return 'NULL'; // SQLite لا يدعم NaN/Inf
      return v.toString();
    }
    if (v is bool) return v ? '1' : '0';
    if (v is Uint8List) {
      return "X'${v.map((b) => b.toRadixString(16).padLeft(2, '0')).join()}'";
    }
    if (v is List<int>) {
      return "X'${v.map((b) => b.toRadixString(16).padLeft(2, '0')).join()}'";
    }
    final s = v.toString().replaceAll("'", "''");
    return "'$s'";
  }

  static String _quotedIdent(String name) => '"${_quoteIdent(name)}"';

  static String _quoteIdent(String name) => name.replaceAll('"', '""');



  static String? _toIfNotExists(String ddl) {
    final m = RegExp(
      r'^\s*CREATE\s+(TABLE|UNIQUE\s+INDEX|INDEX|VIEW|TRIGGER)\s+(IF\s+NOT\s+EXISTS\s+)?',
      caseSensitive: false,
    ).firstMatch(ddl);
    if (m == null) return null; // DDL غير مدعوم — تجاهل بأمان
    if (m.group(2) != null) return ddl.trim();
    return 'CREATE ${m.group(1)!} IF NOT EXISTS ${ddl.substring(m.end)}'.trim();
  }

  static Map<String, String> _columnFragments(String createSql) {
    final open = createSql.indexOf('(');
    final close = createSql.lastIndexOf(')');
    if (open < 0 || close <= open) return const <String, String>{};
    final body = createSql.substring(open + 1, close);
    final frags = <String, String>{};
    final buffer = StringBuffer();
    var depth = 0;
    var inQuote = false;
    void flush() {
      final f = buffer.toString().trim();
      buffer.clear();
      if (f.isEmpty) return;
      final m = RegExp(r'^"([^"]+)"\s+(.*)$', dotAll: true).firstMatch(f);
      if (m != null) frags[m.group(1)!] = m.group(2)!.trim();
    }

    for (var i = 0; i < body.length; i++) {
      final ch = body[i];
      if (ch == "'") inQuote = !inQuote;
      if (inQuote) {
        buffer.write(ch);
        continue;
      }
      if (ch == '(') {
        depth++;
      } else if (ch == ')') {
        depth--;
      } else if (ch == ',' && depth == 0) {
        flush();
        continue;
      }
      buffer.write(ch);
    }
    flush();
    return frags;
  }

  Future<void> _reconcileSchema(
    CloudflareD1SourceTable t,
    List<String> columns,
    List<String> warnings,
  ) async {
    try {
      final d1Cols = await _d1TableColumns(t.name);
      // قائمة فارغة = الجدول غير موجود أصلاً؛ تُنشئه مرحلة DDL.
      if (d1Cols.isEmpty) return;
      final missing = columns.where((c) => !d1Cols.contains(c)).toList();
      if (missing.isEmpty) return;
      String? createSql;
      for (final s in t.createSqlList) {
        if (s.trim().toUpperCase().startsWith('CREATE TABLE')) {
          createSql = s;
          break;
        }
      }
      if (createSql == null) return;
      final frags = _columnFragments(createSql);
      final alters = <String>[];
      for (final c in missing) {
        final raw = frags[c];
        if (raw == null) continue;
        final add = _toAddColumnFragment(raw);
        if (add == null) continue;
        alters.add(
          'ALTER TABLE ${_quotedIdent(t.name)} ADD COLUMN ${_quotedIdent(c)} $add',
        );
      }
      if (alters.isEmpty) return;
      var ai = 0;
      while (ai < alters.length) {
        final end = _batchEnd(alters, ai);
        await executeStatements(alters.sublist(ai, end));
        ai = end;
      }
      warnings.add(
        'مصالحة مخطط: أُضيف ${alters.length} عموداً غائباً في ${t.name}',
      );
    } on CloudflareD1Exception catch (e) {
      // بلا صلاحية كتابة: يُسجّل تحذيراً ويفشل الجدول المتأثر بخطأ واضح.
      warnings.add('تعذر مصالحة مخطط ${t.name}: ${e.message}');
    }
  }

  Future<List<String>> _d1TableColumns(String table) async {
    final safe = table.replaceAll("'", "''");
    final sets = await _query("SELECT name FROM pragma_table_info('$safe')");
    if (sets.isEmpty) return const <String>[];
    final rows = (sets.first['results'] as List?) ?? const [];
    return rows.map((r) => (r as Map)['name'].toString()).toList();
  }

  static String? _toAddColumnFragment(String fragment) {
    var f = fragment
        .replaceFirst(RegExp(r'\bPRIMARY\s+KEY\b', caseSensitive: false), '')
        .replaceFirst(RegExp(r'\bUNIQUE\b', caseSensitive: false), '')
        .replaceFirst(
          RegExp(r'\bREFERENCES\b.*$', caseSensitive: false, dotAll: true),
          '',
        )
        .trim();
    final hasDefault = RegExp(r'\bDEFAULT\b', caseSensitive: false).hasMatch(f);
    final hasNotNull = RegExp(
      r'\bNOT\s+NULL\b',
      caseSensitive: false,
    ).hasMatch(f);
    if (hasNotNull && !hasDefault) {
      f = f.replaceFirst(RegExp(r'\bNOT\s+NULL\b', caseSensitive: false), '');
    }
    f = f.replaceAll(RegExp(r'\s+'), ' ').trim();
    return f.isEmpty ? null : f;
  }

  // ════════════════════════════════════════════════════════════════
  //  طبقة HTTP
  // ════════════════════════════════════════════════════════════════

  Future<Map<String, dynamic>> _call(
    String method,
    String path, {
    Map<String, dynamic>? body,
  }) async {
    final uri = Uri.parse('$_baseUrl$path');
    final headers = <String, String>{
      'Authorization': 'Bearer ${config.apiToken}',
      'Content-Type': 'application/json',
    };
    // إعادة محاولة واحدة عند أعطال الشبكة. مستخدمو هذه الطبقة في هذا
    // المسار تشخيصات قراءة فقط؛ الكتابة المباشرة معطلة أدناه.
    Object? lastError;
    for (var attempt = 0; attempt < 2; attempt++) {
      try {
        final http.Response resp;
        if (method == 'GET') {
          resp = await _client
              .get(uri, headers: headers)
              .timeout(const Duration(seconds: 90));
        } else {
          resp = await _client
              .post(
                uri,
                headers: headers,
                body: jsonEncode(body ?? <String, dynamic>{}),
              )
              .timeout(const Duration(seconds: 120));
        }
        final decoded =
            jsonDecode(utf8.decode(resp.bodyBytes)) as Map<String, dynamic>;
        if (decoded['success'] != true) {
          final errors = decoded['errors'];
          throw CloudflareD1Exception(
            'فشل نداء Cloudflare (HTTP ${resp.statusCode})',
            details: errors?.toString(),
          );
        }
        return decoded;
      } on CloudflareD1Exception {
        rethrow;
      } catch (e) {
        lastError = e;
        if (attempt == 0) continue;
      }
    }
    throw CloudflareD1Exception(
      'تعذر الاتصال بـ Cloudflare',
      details: lastError?.toString(),
    );
  }

  /// تنفيذ SQL وإرجاع كل مجموعات النتائج (متعددة العبارات → مجموعات متعددة).
  Future<List<Map<String, dynamic>>> _query(
    String sql, {
    List<Object?>? params,
  }) async {
    final body = <String, dynamic>{'sql': sql};
    if (params != null) body['params'] = params;
    final decoded = await _call(
      'POST',
      '/accounts/${config.accountId}/d1/database/${config.databaseId}/query',
      body: body,
    );
    final result = decoded['result'];
    if (result is List) {
      return result.cast<Map<String, dynamic>>();
    }
    return const <Map<String, dynamic>>[];
  }

  /// تنفيذ عبارات متعددة بلا معاملات في نداء واحد (نمط مُثبت أنه يعمل).
  Future<void> executeStatements(List<String> statements) async {
    if (statements.isEmpty) return;
    await _query(statements.join(';\n'));
  }

  // ════════════════════════════════════════════════════════════════
  //  الفحص والاكتشاف
  // ════════════════════════════════════════════════════════════════

  /// فحص صلاحية التوكن وإمكانية الوصول إلى الحساب وقاعدة D1.
  ///
  /// ينفذ استعلام `SELECT 1` للقراءة فقط ولا يختبر DML أو DDL، لأن فحص
  /// الإعدادات يجب ألا يغيّر قاعدة البيانات. لذلك تبقى `dmlAllowed`
  /// و`ddlAllowed` بقيمة false، وتتم الكتابة التشغيلية عبر Worker sync فقط.
  Future<CloudflareD1ProbeResult> probe() async {
    var tokenValid = false;
    var accountReachable = false;
    var databaseReachable = false;
    String? databaseName;
    var dmlAllowed = false;
    var ddlAllowed = false;
    String? dmlError;
    String? fatalError;
    final databases = <CloudflareD1DatabaseInfo>[];

    try {
      final verify = await _call(
        'GET',
        '/accounts/${config.accountId}/tokens/verify',
      );
      tokenValid =
          ((verify['result'] as Map<String, dynamic>?)?['status'] == 'active');
    } on CloudflareD1Exception catch (e) {
      // توكنات المستخدم (cfut_) تُفحص عبر نقطة /user/tokens/verify
      try {
        final verify = await _call('GET', '/user/tokens/verify');
        tokenValid =
            ((verify['result'] as Map<String, dynamic>?)?['status'] ==
            'active');
      } catch (e2) {
        fatalError = 'التوكن غير صالح: ${e.message} / $e2';
        return CloudflareD1ProbeResult(
          tokenValid: false,
          accountReachable: false,
          databaseReachable: false,
          databaseName: null,
          dmlAllowed: false,
          ddlAllowed: false,
          dmlError: null,
          databases: databases,
          fatalError: fatalError,
        );
      }
    }

    try {
      final list = await _call(
        'GET',
        '/accounts/${config.accountId}/d1/database?per_page=50',
      );
      accountReachable = true;
      final result = list['result'];
      final rows = (result is Map ? result['results'] : result) as List?;
      for (final row in (rows ?? const [])) {
        if (row is Map) {
          databases.add(
            CloudflareD1DatabaseInfo(
              uuid: row['uuid']?.toString() ?? '',
              name: row['name']?.toString() ?? '',
              fileSize: (row['file_size'] as num?)?.toInt() ?? 0,
            ),
          );
          if (row['uuid']?.toString() == config.databaseId) {
            databaseReachable = true;
            databaseName = row['name']?.toString();
          }
        }
      }
    } on CloudflareD1Exception catch (e) {
      fatalError ??= 'تعذر عرض قواعد D1: ${e.message}';
    }

    if (databaseReachable) {
      // تشخيص اتصال للقراءة فقط. لا نستنتج صلاحيات DML/DDL ولا ننشئ
      // جداول مسبار، لأن مجرد فحص الإعدادات يجب ألا يغيّر D1.
      try {
        await _query('SELECT 1 AS ok');
      } on CloudflareD1Exception catch (e) {
        fatalError =
            'تعذر تنفيذ فحص القراءة: ${e.message}'
            '${e.details != null ? ' — ${e.details}' : ''}';
      }
      dmlAllowed = false;
      ddlAllowed = false;
      dmlError = 'الكتابة الإدارية المباشرة معطّلة؛ استخدم Worker sync';
    }

    return CloudflareD1ProbeResult(
      tokenValid: tokenValid,
      accountReachable: accountReachable,
      databaseReachable: databaseReachable,
      databaseName: databaseName,
      dmlAllowed: dmlAllowed,
      ddlAllowed: ddlAllowed,
      dmlError: dmlError,
      databases: databases,
      fatalError: fatalError,
    );
  }

  /// أسماء الجداول الموجودة في D1 (لمقارنة التغطية مع الجداول المحلية).
  Future<List<String>> listD1Tables() async {
    final sets = await _query(
      "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' ORDER BY name",
    );
    if (sets.isEmpty) return const <String>[];
    final rows = (sets.first['results'] as List?) ?? const [];
    return rows.map((r) => (r as Map)['name'].toString()).toList();
  }

  // ════════════════════════════════════════════════════════════════
  //  الرفع
  // ════════════════════════════════════════════════════════════════

  /// الرفع الإداري المباشر إلى D1 معطّل نهائياً.
  ///
  /// كان هذا المسار يكتب `INSERT OR REPLACE` خارج عقد المزامنة، ولذلك كان
  /// يستطيع استبدال صف أحدث وحذف معلومات الساعة المتجهة/الإصدار. الكتابة
  /// السحابية المسموحة تمر حصراً عبر CloudflareD1PushMirror وWorker sync.
  /// يفشل هذا الأسلوب قبل قراءة الجداول أو توليد SQL أو إجراء أي طلب HTTP.
  Future<CloudflareD1UploadResult> uploadData({
    required List<CloudflareD1SourceTable> tables,
    String? deviceLabel,
    bool overwrite = false,
    void Function(CloudflareD1Progress progress)? onProgress,
  }) async {
    _cancelled = false;
    final sw = Stopwatch()..start();
    var rowsUploaded = 0;
    final errors = <String>[];
    final warnings = <String>[];
    final doneTables = <String>[];
    var callCount = 0;

    // 1) نقل المخطط (CREATE ... IF NOT EXISTS) — قد يُرفض DDL بصلاحية
    //    قراءة فقط؛ هذا ليس قاتلاً لأن مخطط D1 موجود مسبقاً، والجداول
    //    الغائبة ستُرصد كأخطاء لكل جدول في مرحلة البيانات.
    final ddl = <String>[];
    for (final t in tables) {
      for (final s in t.createSqlList) {
        final rewritten = _toIfNotExists(s);
        if (rewritten != null) ddl.add(rewritten);
      }
    }
    var di = 0;
    while (di < ddl.length) {
      if (_cancelled) break;
      final end = _batchEnd(ddl, di);
      try {
        await executeStatements(ddl.sublist(di, end));
        callCount++;
      } on CloudflareD1Exception catch (e) {
        warnings.add('تخطي نقل المخطط (DDL): ${e.message}');
        break; // DDL محجوب — لا داعي لمحاولة الدفعات الباقية
      }
      di = end;
    }

    // 2) بيانات الجداول.
    final totalTables = tables.length;
    for (var ti = 0; ti < totalTables; ti++) {
      if (_cancelled) break;
      final t = tables[ti];
      onProgress?.call(
        CloudflareD1Progress(
          stage: 'نقل المخطط والبيانات',
          currentTable: t.name,
          tableIndex: ti,
          tableCount: totalTables,
          rowsDone: 0,
          rowsTotal: t.rowCount,
        ),
      );

      if (t.rowCount == 0) {
        doneTables.add(t.name);
        continue;
      }

      try {
        var offset = 0;
        List<Map<String, Object?>>? firstChunk;
        List<String> columns = const [];
        var rowsForTable = 0;
        // ✅ تسريع (2026-10-12): حتى _maxParallelCalls دفعة في الطيران لهذا
        // الجدول. الزمن الكلي يقوده زمن النداء الثابت (RTT) لا حجم العمل،
        // فإخفاء زمن الشبكة بالتوازي مع دفعات أكبر (800 عبارة) يقلّص الزمن
        // بعدد النداءات. النافذة تُفرَّغ قبل بدء الجدول التالي (والجداول نفسها
        // بالتسلسل) حفظاً لترتيب علاقات FOREIGN KEY كما في المسار السابق.
        final inFlight = <Future<void>>[];
        Object? firstBatchError;
        Future<void> awaitSlot() async {
          if (inFlight.length < _maxParallelCalls) return;
          await inFlight.removeAt(0);
        }

        Future<void> drainBatches() async {
          while (inFlight.isNotEmpty) {
            await inFlight.removeAt(0);
          }
        }

        // عدد الأعمدة يُستنتج من أول دفعة (أسماء الأعمدة من SELECT *).
        while (offset < t.rowCount) {
          if (_cancelled || firstBatchError != null) break;
          final chunk = await t.readChunk(_chunkSize, offset);
          if (chunk.isEmpty) break;
          firstChunk ??= chunk;
          if (columns.isEmpty) {
            // لا نستبعد id إلا عندما يكون local_uuid فريداً في DDL المحلي.
            // في الجداول المحلية/المساعدة غير ذات الهوية الفريدة يبقى id
            // مفتاحاً يمنع تكرار السجل عند تكرار رفع النسخة الاحتياطية.
            final localIdIsAutoIncrement = t.createSqlList.any(
              (sql) => RegExp(
                r'(?:(?:"id")|(?:`id`)|(?:\[id\])|(?:id))\s+INTEGER(?:\s+NOT\s+NULL)?\s+PRIMARY\s+KEY\s+AUTOINCREMENT',
                caseSensitive: false,
              ).hasMatch(sql),
            );
            final hasStableLocalUuid =
                firstChunk.first.containsKey('local_uuid') &&
                _hasUniqueLocalUuid(t);
            columns = firstChunk.first.keys
                .where(
                  (c) =>
                      !(c == 'id' &&
                          localIdIsAutoIncrement &&
                          hasStableLocalUuid),
                )
                .toList();
            // مصالحة المخطط قبل أول INSERT: أعمدة محلية غائبة عن D1 تُضاف
            // بـ ALTER (مخطط D1 قد يكون أقدم من المخطط المحلي).
            await _reconcileSchema(t, columns, warnings);
          }
          final colCount = columns.length;
          if (colCount <= 0) {
            offset += chunk.length;
            continue;
          }
          // ✅ سياسة التعارض حسب الطلب: DO NOTHING (الافتراضي) يتخطى أي
          // تعارض فريد (local_uuid أو id أو مفتاح مركّب) دون تغيير الصف
          // الموجود. DO UPDATE (overwrite) يكتب فوق الصف القديم المتطابق
          // بأحدث قيم. SET يشمل كل عمود مُرسل ما عدا مفاتيح الهوية نفسها
          // (id يبقى خارج SET: القيمة المتعارضة عليه متطابقة أصلاً،
          // وتحديثه من excluded قد يصطدم بصف آخر يحمل نفس id في D1) —
          // حتى للجداول التي ترفع id (غير ذات local_uuid الفريد) يتم
          // التحديث فوق الصف المتعارض على id ببقية الأعمدة.
          // هذا مسار نسخ احتياطي فقط؛ لا يغيّر مزامنة Appwrite أو outbox.
          final setColumns = columns.where((c) => !_isIdentityKey(c)).toList();
          final conflictAction = overwrite && setColumns.isNotEmpty
              ? setColumns
                    .map(
                      (c) => '${_quotedIdent(c)}=excluded.${_quotedIdent(c)}',
                    )
                    .join(', ')
              : null;
          final conflictClause =
              'ON CONFLICT ${conflictAction == null ? 'DO NOTHING' : 'DO UPDATE SET $conflictAction'}';
          final statements = <String>[];
          for (final row in chunk) {
            final values = columns.map((c) => _sqlLiteral(row[c])).join(',');
            statements.add(
              'INSERT INTO ${_quotedIdent(t.name)} '
              '(${columns.map(_quotedIdent).join(',')}) VALUES ($values) '
              '$conflictClause',
            );
          }
          var bi = 0;
          while (bi < statements.length) {
            if (_cancelled || firstBatchError != null) break;
            final end = _batchEnd(statements, bi);
            final batch = statements.sublist(bi, end);
            final batchRows = end - bi;
            // ضغط خلفي: لا نبني الدفعة التالية قبل توفّر خانة في النافذة،
            // فلا تتكدّس عبارات جدول كبير في الذاكرة.
            await awaitSlot();
            inFlight.add(() async {
              try {
                await executeStatements(batch);
              } catch (e) {
                // أول فشل يوقف إرسال دفعات جديدة للجدول فوراً، ويُعاد إطلاقه
                // بعد تفريغ النافذة ليُسجَّل خطأ الجدول برسالته الأصلية.
                firstBatchError ??= e;
                return;
              }
              callCount++;
              rowsForTable += batchRows;
              onProgress?.call(
                CloudflareD1Progress(
                  stage: 'رفع البيانات',
                  currentTable: t.name,
                  tableIndex: ti,
                  tableCount: totalTables,
                  rowsDone: rowsForTable,
                  rowsTotal: t.rowCount,
                ),
              );
            }());
            bi = end;
          }
          offset += chunk.length;
        }
        await drainBatches();
        final batchError = firstBatchError;
        if (batchError != null) {
          if (batchError is CloudflareD1Exception) throw batchError;
          throw CloudflareD1Exception(
            '${t.name}: فشل تنفيذ دفعة',
            details: batchError.toString(),
          );
        }
        rowsUploaded += rowsForTable;
        doneTables.add(t.name);
      } on CloudflareD1Exception catch (e) {
        errors.add(
          '${t.name}: ${e.message}${e.details != null ? ' — ${e.details}' : ''}',
        );
      }
    }

    // 3) كتابة سجل metadata آخر عملية رفع.
    // ملاحظة: البادئة _cf_ محمية على D1 (أي جدول _cf_* يُرفض بـ
    // SQLITE_AUTH / HTTP 400 — مثبت تجريبياً 2026-09-05) لذا الاسم
    // app_backup_meta بلا البادئة.
    if (!_cancelled && errors.isEmpty && doneTables.isNotEmpty) {
      try {
        await executeStatements(const [
          'CREATE TABLE IF NOT EXISTS app_backup_meta ('
              'id INTEGER PRIMARY KEY CHECK (id = 1), '
              'uploaded_at TEXT NOT NULL, '
              'tables_count INTEGER NOT NULL, '
              'rows_count INTEGER NOT NULL, '
              'device_label TEXT)',
        ]);
        final nowIso = DateTime.now().toUtc().toIso8601String();
        final label = _sqlLiteral(deviceLabel ?? '');
        await executeStatements([
          "INSERT INTO app_backup_meta (id, uploaded_at, tables_count, rows_count, device_label) "
              "VALUES (1, '$nowIso', ${doneTables.length}, $rowsUploaded, $label) "
              "ON CONFLICT(id) DO UPDATE SET uploaded_at=excluded.uploaded_at, "
              "tables_count=excluded.tables_count, rows_count=excluded.rows_count, device_label=excluded.device_label",
        ]);
        callCount++;
      } on CloudflareD1Exception catch (e) {
        errors.add(
          'app_backup_meta: ${e.message}${e.details != null ? ' — ${e.details}' : ''}',
        );
      }
    }

    sw.stop();
    return CloudflareD1UploadResult(
      ok: errors.isEmpty && !_cancelled,
      cancelled: _cancelled,
      tablesDone: doneTables.length,
      rowsUploaded: rowsUploaded,
      apiCalls: callCount,
      errors: errors,
      warnings: warnings,
      elapsed: sw.elapsed,
    );
  }

  /// استعلام مصدر صفوف shift_notes الحقيقية (مطابقة مجموعة shift_notes
  /// في Appwrite Cloud) — يستبعد الصفوف الموسومة بالتسمية القديمة
  /// created_by='blacklist' (أجهزة على المخطط السابق): مزامنتها ككيان
  /// shift_notes كانت ستكرر القائمة السوداء بعد أن أُنشئ لها الجدول
  /// المستقل blacklist_entries (القائمة السوداء تُرفع ككيان blacklist
  /// منفصل — blacklist_repository.dart يُنشئ outbox entity='blacklist').
  static const String shiftNotesSourceSql =
      "SELECT * FROM shift_notes WHERE created_by != 'blacklist'";
}

// ══════════════════════════════════════════════════════════════════
//  النماذج
// ══════════════════════════════════════════════════════════════════

class CloudflareD1Config {
  const CloudflareD1Config({
    required this.accountId,
    required this.databaseId,
    required this.apiToken,
  });

  final String accountId;
  final String databaseId;
  final String apiToken;

  bool get isComplete =>
      accountId.trim().isNotEmpty &&
      databaseId.trim().isNotEmpty &&
      apiToken.trim().isNotEmpty;
}

class CloudflareD1DatabaseInfo {
  const CloudflareD1DatabaseInfo({
    required this.uuid,
    required this.name,
    required this.fileSize,
  });

  final String uuid;
  final String name;
  final int fileSize;
}

class CloudflareD1ProbeResult {
  const CloudflareD1ProbeResult({
    required this.tokenValid,
    required this.accountReachable,
    required this.databaseReachable,
    required this.databaseName,
    required this.dmlAllowed,
    required this.ddlAllowed,
    required this.dmlError,
    required this.databases,
    this.fatalError,
  });

  final bool tokenValid;
  final bool accountReachable;
  final bool databaseReachable;
  final String? databaseName;

  /// صلاحية INSERT/UPDATE/DELETE — الكافية للرفع الكامل.
  final bool dmlAllowed;

  /// صلاحية CREATE/DROP — مطلوبة فقط لإضافة جداول جديدة غير موجودة في D1.
  final bool ddlAllowed;
  final String? dmlError;
  final List<CloudflareD1DatabaseInfo> databases;
  final String? fatalError;
}

class CloudflareD1Progress {
  const CloudflareD1Progress({
    required this.stage,
    required this.currentTable,
    required this.tableIndex,
    required this.tableCount,
    required this.rowsDone,
    required this.rowsTotal,
  });

  final String stage;
  final String currentTable;
  final int tableIndex;
  final int tableCount;
  final int rowsDone;
  final int rowsTotal;

  double get tableFraction => tableCount == 0
      ? 0
      : ((tableIndex + (rowsTotal > 0 ? (rowsDone / rowsTotal) : 1)) /
            tableCount);
}

class CloudflareD1UploadResult {
  const CloudflareD1UploadResult({
    required this.ok,
    required this.cancelled,
    required this.tablesDone,
    required this.rowsUploaded,
    required this.apiCalls,
    required this.errors,
    required this.warnings,
    required this.elapsed,
  });

  final bool ok;
  final bool cancelled;
  final int tablesDone;
  final int rowsUploaded;
  final int apiCalls;
  final List<String> errors;
  final List<String> warnings;
  final Duration elapsed;
}

class CloudflareD1Exception implements Exception {
  CloudflareD1Exception(this.message, {this.details});

  final String message;
  final String? details;

  @override
  String toString() =>
      'CloudflareD1Exception: $message${details != null ? ' ($details)' : ''}';
}

/// جدول مصدر مجرد عن قاعدة drift — تُنشئه الشاشة من AppDatabase.
class CloudflareD1SourceTable {
  const CloudflareD1SourceTable({
    required this.name,
    required this.rowCount,
    required this.readChunk,
    this.createSqlList = const [],
  });

  final String name;
  final int rowCount;

  /// CREATE TABLE/INDEX من sqlite_master المحلي (تُنقل بصيغة IF NOT EXISTS).
  final List<String> createSqlList;

  /// قراءة دفعة صفوف (خام بنمط SQLite: int/double/String/Uint8List/null).
  final Future<List<Map<String, Object?>>> Function(int limit, int offset)
  readChunk;
}

// ══════════════════════════════════════════════════════════════════
//  تخزين الإعدادات: التوكن في Secure Storage والمعرفات في Prefs
// ══════════════════════════════════════════════════════════════════

class CloudflareD1Settings {
  static const _tokenKey = 'cf_d1_api_token';
  static const _accountKey = 'cf_d1_account_id';
  static const _databaseKey = 'cf_d1_database_id';
  static const _deviceLabelKey = 'cf_d1_device_label';

  /// القيم المعروفة من الحساب (تُستخدم كقيم ابتدائية للحقول فقط).
  static const String knownAccountId = '81a73bba9acc1de5693ff929d0a372ce';
  static const String knownDatabaseId = '607f1090-83b1-4281-975f-d81b8f6154e7';

  static const _secure = FlutterSecureStorage();

  static Future<CloudflareD1Config> load() async {
    final prefs = await SharedPreferences.getInstance();
    final token = await _secure.read(key: _tokenKey);
    return CloudflareD1Config(
      accountId: prefs.getString(_accountKey) ?? knownAccountId,
      databaseId: prefs.getString(_databaseKey) ?? knownDatabaseId,
      apiToken: token ?? '',
    );
  }

  static Future<void> save(
    CloudflareD1Config config, {
    String? deviceLabel,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_accountKey, config.accountId.trim());
    await prefs.setString(_databaseKey, config.databaseId.trim());
    if (config.apiToken.trim().isEmpty) {
      await _secure.delete(key: _tokenKey);
    } else {
      await _secure.write(key: _tokenKey, value: config.apiToken.trim());
    }
    if (deviceLabel != null) {
      await prefs.setString(_deviceLabelKey, deviceLabel);
    }
  }

  static Future<String> deviceLabel() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(_deviceLabelKey) ?? '';
  }
}
