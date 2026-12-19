import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

/// خدمة رفع البيانات المحلية إلى Cloudflare D1 (نسخ احتياطي للقراءة فقط من
/// القاعدة المحلية — لا يمس حلقة مزامنة Appwrite إطلاقاً).
///
/// القيود المُثبتة تجريبياً على الحساب (مسبارات 2026-09-04/05):
/// - نقطة /query تقبل عبارات متعددة في نداء واحد لكن **بدون** params
///   (خطأ 7400: "params with multiple statements is not supported")؛
///   والنمط الحرفي نجح بـ 800 عبارة (187KB) في النداء الواحد (635ms) —
///   الرفع الموحد الآن عبارات حرفية بدفعة تصل إلى 800 (_statementBatch).
/// - compound SELECT (UNION) يفشل عند 6 عناصر — نتجنبه كلياً.
/// - الكتابة تتطلب توكناً بصلاحية كتابة وإلا رُفضت بـ SQLITE_AUTH؛
///   ومُثبت أن ALTER TABLE ADD COLUMN يُسمح به أحياناً بينما CREATE
///   TABLE يُرفض — لذا تُصالَح أعمدة الجداول الموجودة تلقائياً.
class CloudflareD1Service {
  CloudflareD1Service(this.config, {http.Client? client})
    : _client = client ?? http.Client(),
      _ownsClient = client == null;

  static const String _baseUrl = 'https://api.cloudflare.com/client/v4';

  /// ✅ تسريع الرفع (مُثبت تجريبياً على هذا الحساب 2026-09-05):
  /// النمط الحرفي (عبارات INSERT بلا معاملات، منضمة بـ ";\n") نجح بـ 800
  /// عبارة (187KB) في نداء واحد خلال 635ms — والزمن شبه ثابت من 50 حتى
  /// 800 عبارة (يقوده RTT ~0.6s لا الحجم) بدل نمط المعاملات الذي كان يرسل
  /// 96÷عدد الأعمدة صفاً لكل نداء (3-5 صفوف فقط للجداول المتزامنة).
  ///
  /// ✅ تسريع إضافي (2026-10-12): بما أن زمن النداء ثابت تقريباً، فالزمن
  /// الكلي ≈ عدد النداءات × RTT — لذا رُفع سقف العبارات من 200 إلى 800
  /// (نفس القيمة المثبتة تجريبياً) ووُزّعت الدفعات بالتوازي المحدود
  /// (‏_maxParallelCalls) بدل الانتظار التسلسلي لكل نداء.
  /// المقاس في اختبار الانحدار (test/unit/cloudflare_d1_upload_speed_test):
  /// 5000 صف ضيق = 10 نداءات بدل 25 (‏2.5×)؛ و5000 صف عريض = 15 بدل 25
  /// لأن _maxBatchChars (128KB) يتقدّم على سقف العدد — والسقف لا يُرفع فوق
  /// القيمة المثبتة تجريبياً.
  static const int _statementBatch = 800;

  /// ✅ تسريع إضافي (2026-10-12): حتى هذا العدد من النداءات يكون في الطيران
  /// داخل الجدول الواحد. صفوف الجدول الواحد هويتها فريدة (ON CONFLICT DO
  /// NOTHING على المفتاح المحلي) فلا يُنشئ التوازي
  /// تعارضاً، بينما ترتيب الجداول نفسه يبقى متسلسلاً لحفظ علاقات
  /// FOREIGN KEY (D1 يفرضها افتراضياً).
  /// التوازي محافظ عن قصد: D1 أحادي الخيط ويُصدر "overloaded" عند تجاوز
  /// طابوره، وسقف Cloudflare العام 1200 طلب/5 دقائق لكل مستخدم.
  static const int _maxParallelCalls = 3;

  /// محاولات إعادة الطلب عند أعطال الشبكة (كما كان: محاولة إضافية واحدة).
  static const int _networkAttempts = 2;

  /// محاولات إعادة الطلب عند ردود عابرة: 429 (سقف معدل Cloudflare) و5xx —
  /// أرخص من عطل الشبكة وأكثر احتمالاً مع التوازي، فتُمنح محاولات أكثر
  /// بمهلة تصاعدية تحترم Retry-After. الكتابة idempotent فالإعادة آمنة.
  static const int _statusAttempts = 4;

  /// سقف حجم الدفعة الحرفية بالبايتات الفعلية بعد ترميز UTF-8.
  /// القياس مهم للنص العربي لأن حجمه بالبايت قد يتجاوز String.length.
  /// الدفعة تُقسم عند تجاوز عدد العبارات أو الحجم أيهما أسبق.
  static const int _maxBatchChars = 128 * 1024;

  /// حقول مشتقة/وصفية لا تُرفع أبداً إلى D1 من مسار النسخ الاحتياطي:
  /// - حقول الحجز المحسوبة (نظير snake_case لقائمة
  ///   HotelTimeEngine.bookingComputedFields): تُشتق محلياً على كل جهاز،
  ///   ورفعها يجعلها تتنافس مع قرار LWW ويولّد تعارضات ضجيجية.
  /// - server_id/sync_timestamp/sync_origin: بيانات وصفية يملكها
  ///   Worker/D1، وكتابتها من نسخة محلية قديمة تطمس ختم الخادم.
  static const Set<String> _neverUploadColumns = <String>{
    'server_id',
    'sync_timestamp',
    'sync_origin',
    // bookingComputedFields بصيغة snake_case (أسماء أعمدة SQLite/D1).
    'calculated_nights',
    'total_nights_cached',
    'stay_duration_iso',
    'last_night_epoch',
    'is_overdue',
    'needs_checkout_review',
    'total_due_cached',
    'total_paid_cached',
    'remaining_balance_cached',
    'is_fully_paid',
    'hotel_day_checkin',
    'hotel_day_checkout',
  };

  /// إعدادات الاتصال (الحساب/القاعدة/التوكن).
  CloudflareD1Config config;

  final http.Client _client;
  final bool _ownsClient;
  bool _cancelled = false;

  /// تحرير عميل HTTP إذا أنشأته الخدمة بنفسها.
  void close() {
    if (_ownsClient) _client.close();
  }

  /// طلب إيقاف الرفع (يُفحص بين الدفعات).
  void cancel() => _cancelled = true;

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
    // إعادة محاولة عند أعطال الشبكة (محاولة إضافية واحدة كما كان) وعند
    // الردود العابرة 429/5xx (بمهلة تصاعدية) — عمليات الرفع idempotent عبر
    // local_uuid/مفتاح السجل المناسب، فالإعادة لا تُنشئ تكراراً.
    Object? lastError;
    var networkAttempt = 0;
    var statusAttempt = 0;
    while (true) {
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
        Map<String, dynamic>? decoded;
        try {
          final value = jsonDecode(utf8.decode(resp.bodyBytes));
          if (value is Map<String, dynamic>) decoded = value;
        } on FormatException {
          // قد يعيد Cloudflare صفحة نصية/HTML عند أخطاء البوابة؛ لا نعاملها
          // كعطل شبكة ولا نكرر طلباً غير قابل للتحليل بلا داعٍ.
        }
        if (resp.statusCode < 200 ||
            resp.statusCode >= 300 ||
            decoded == null ||
            decoded['success'] != true) {
          final responseText = utf8.decode(
            resp.bodyBytes,
            allowMalformed: true,
          );
          final errors =
              decoded?['errors']?.toString() ??
              (responseText.length > 1200
                  ? responseText.substring(0, 1200)
                  : responseText);
          if (_isTransientStatus(resp.statusCode) &&
              statusAttempt + 1 < _statusAttempts) {
            lastError = 'HTTP ${resp.statusCode}: $errors';
            await Future<void>.delayed(_retryDelay(statusAttempt, resp));
            statusAttempt++;
            continue;
          }
          throw CloudflareD1Exception(
            'فشل نداء Cloudflare (HTTP ${resp.statusCode})',
            details: errors,
          );
        }
        return decoded;
      } on CloudflareD1Exception {
        rethrow;
      } catch (e) {
        lastError = e;
        networkAttempt++;
        if (networkAttempt >= _networkAttempts) break;
        await Future<void>.delayed(_retryDelay(networkAttempt - 1, null));
      }
    }
    throw CloudflareD1Exception(
      'تعذر الاتصال بـ Cloudflare',
      // lastError مضمونة التعيين: الحلقة لا تخرج إلا بعد التقاط خطأ.
      details: lastError.toString(),
    );
  }

  /// رد عابر يستحق إعادة المحاولة: سقف المعدل أو عطل مؤقت في الخدمة.
  static bool _isTransientStatus(int status) =>
      status == 429 || status == 408 || status >= 500;

  /// مهلة تصاعدية (300ms ثم 600ms ثم 1200ms) مع احترام Retry-After إن أرسله
  /// Cloudflare (يُقيَّد بـ 10s حتى لا يتجمد الرفع بلا سبب).
  static Duration _retryDelay(int attempt, http.Response? resp) {
    final raw = resp?.headers['retry-after']?.trim();
    final seconds = raw == null ? null : int.tryParse(raw);
    if (seconds != null && seconds > 0) {
      return Duration(milliseconds: (seconds * 1000).clamp(0, 10000));
    }
    return Duration(milliseconds: 300 * (1 << attempt));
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

  /// تنفيذ عبارات وإرجاع `meta.changes` لكل عبارة بترتيبها.
  ///
  /// هذا هو الدليل الوحيد على أن INSERT طُبّق فعلاً: صف رفضه حارس
  /// الحداثة أو تخطّاه DO NOTHING يرجع changes=0 رغم نجاح النداء،
  /// فعدّه «مرفوعاً» كان يقدّم علامة الماء فوقه فيخرج من نافذة
  /// «التغييرات فقط» نهائياً. غياب meta/المجموعات (ردود قديمة أو
  /// محاكاة) يرجع null للعبارة فيُعامل كغير معروف لا كمطبق مؤكد.
  Future<List<int?>> executeStatementsWithChanges(
    List<String> statements,
  ) async {
    if (statements.isEmpty) return const <int?>[];
    final sets = await _query(statements.join(';\n'));
    return List<int?>.generate(statements.length, (i) {
      if (i >= sets.length) return null;
      final meta = sets[i]['meta'];
      if (meta is! Map) return null;
      final changes = meta['changes'];
      return changes is num ? changes.toInt() : null;
    });
  }

  // ════════════════════════════════════════════════════════════════
  //  الفحص والاكتشاف
  // ════════════════════════════════════════════════════════════════

  /// فحص التوكن + الوصول للقاعدة + صلاحيات الكتابة.
  ///
  /// مُثبت تجريبياً على هذا الحساب: DML (INSERT/UPDATE/DELETE) مصرّح به
  /// بينما DDL (CREATE TABLE) قد يُرفض بـ SQLITE_AUTH حسب صلاحية التوكن.
  /// لذلك الفحص يفصل بينهما: صلاحية DML كافية للرفع الكامل ما دام
  /// المخطط موجوداً في D1 (وهو موجود مسبقاً في marina-hotel-db).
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
      tokenValid = (verify['result']?['status'] == 'active');
    } on CloudflareD1Exception catch (e) {
      // توكنات المستخدم (cfut_) تُفحص عبر نقطة /user/tokens/verify
      try {
        final verify = await _call('GET', '/user/tokens/verify');
        tokenValid = (verify['result']?['status'] == 'active');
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
      // DML: محاولة INSERT على جدول غير موجود — إن كان الخطأ "no such table"
      // فهذا يعني أن العبارة اجتازت طبقة التصريح (لا شيء يُكتب فعلياً).
      try {
        await _query('INSERT INTO _cf_probe_missing_table (a) VALUES (1)');
        dmlAllowed = true; // نظرياً لا يحدث — الجدول غير موجود
      } on CloudflareD1Exception catch (e) {
        final blob = '${e.message} ${e.details ?? ''}'.toLowerCase();
        if (blob.contains('no such table') || blob.contains('sqlite_error')) {
          dmlAllowed = true;
        } else {
          dmlError =
              '${e.message}${e.details != null ? ' — ${e.details}' : ''}';
        }
      }
      // DDL: إنشاء/حذف جدول اختبار حقيقي.
      try {
        await executeStatements(const [
          'CREATE TABLE IF NOT EXISTS _cf_write_probe (id INTEGER)',
          'DROP TABLE IF EXISTS _cf_write_probe',
        ]);
        ddlAllowed = true;
      } on CloudflareD1Exception catch (_) {
        ddlAllowed = false; // ليس قاتلاً — المخطط موجود مسبقاً في D1
      }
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

  /// براغما تأجيل المفاتيح الأجنبية — مسبوقة لكل دفعة بيانات. مسموح في D1
  /// (بعكس foreign_keys=OFF الممنوع) ويُعاد ضبطه تلقائياً بعد كل معاملة.
  static const String _deferFkPragma = 'PRAGMA defer_foreign_keys = on';

  /// مساحة البراغما في النداء: نصها + الفاصل ";\n".
  static final int _deferFkPragmaChars = utf8.encode(_deferFkPragma).length + 2;

  /// مرجع مركّب لالتقاط `REFERENCES <table>` من DDL الجداول المحلية.
  static final RegExp _fkReferencesRegExp = RegExp(
    r'\bREFERENCES\s+"?([A-Za-z_][A-Za-z0-9_]*)"?',
    caseSensitive: false,
  );

  /// ترتيب الجداول «الأب قبل الابن» وفق قيود المفاتيح الأجنبية في DDL
  /// المحلي (REFERENCES).
  ///
  /// D1 يفرض المفاتيح الأجنبية ولا يدعم `PRAGMA foreign_keys = OFF` (يوفر
  /// فقط `PRAGMA defer_foreign_keys` المؤجّل لنهاية المعاملة). لذا كان رفع
  /// الجداول بالترتيب الأبجدي يفشل في الجداول الابنة — مثلاً
  /// booking_price_adjustments وbooking_nights وbooking_notes قبل bookings،
  /// وbookings قبل rooms — بخطأ `FOREIGN KEY constraint failed` فلا تُرفع
  /// بياناتها إطلاقاً. هنا نضمن أن أي جدول مرجَع (أب) داخل المجموعة يُرفع
  /// قبل جداوله المرجِعة (أبنائه)، مع الحفاظ على الترتيب الأبجدي بين
  /// الجداول المستقلة لثبات السلوك، والآباء خارج المجموعة المحددة لا
  /// يؤثرون على الترتيب (يفترض وجودهم مسبقاً في D1). الدورات تُكسر
  /// بترتيب الإدخال.
  static List<CloudflareD1SourceTable> orderForForeignKeyConstraints(
    List<CloudflareD1SourceTable> tables,
  ) {
    if (tables.length <= 1) return List.of(tables);

    final byName = <String, CloudflareD1SourceTable>{
      for (final t in tables) t.name.toLowerCase(): t,
    };
    final names = byName.keys.toSet();
    // child → مجموعة الآباء داخل المجموعة نفسها فقط.
    final parentsOf = <String, Set<String>>{};
    for (final t in tables) {
      final self = t.name.toLowerCase();
      final parents = <String>{};
      for (final sql in t.createSqlList) {
        for (final m in _fkReferencesRegExp.allMatches(sql)) {
          final parent = m.group(1)!.toLowerCase();
          if (parent != self && names.contains(parent)) {
            parents.add(parent);
          }
        }
      }
      parentsOf[self] = parents;
    }

    // Kahn: نأخذ في كل دورة كل الجداول الجاهزة (كل آبائها صدرت) مرتبة
    // أبجدياً، فيضمن الترتيب المستقر بين المستويات المستقلة.
    final ordered = <CloudflareD1SourceTable>[];
    final emitted = <String>{};
    var pending = names.toSet();
    while (pending.isNotEmpty) {
      final ready =
          pending
              .where((name) => parentsOf[name]!.every(emitted.contains))
              .toList()
            ..sort();
      if (ready.isEmpty) {
        // دورة في المخطط — كسرها بالترتيب الأبجدي للبقية بلا توقف.
        final cycleBreak = pending.toList()..sort();
        for (final name in cycleBreak) {
          ordered.add(byName[name]!);
          emitted.add(name);
        }
        pending = const <String>{};
        break;
      }
      for (final name in ready) {
        ordered.add(byName[name]!);
        emitted.add(name);
        pending.remove(name);
      }
    }
    return ordered;
  }

  /// رفع الجداول المحددة إلى D1 (مخطط + بيانات):
  /// - [overwrite] == false (الافتراضي): ON CONFLICT DO NOTHING — التعارضات
  ///   مع المفاتيح الفريدة تتخطى السجل الموجود ولا تستبدله.
  /// - [overwrite] == true: ON CONFLICT DO UPDATE محروس — لا يكتب فوق
  ///   السجل المتطابق إلا إذا كان الوارد أحدث فعلاً (هيمنة ساعة متجهة، أو
  ///   حداثة أعلى، أو تعادل حداثة مع version أعلى؛ التعادل وحده لا يطمس
  ///   نسخة الخادم)، ولا يستبدل id/local_uuid، ويرفع version، ويدمج
  ///   vector_clock ويقدّمه (انظر _guardedOverwriteClause).
  /// - updated_at لكل صف يُختم بطابع فريد محجوز ذرياً من sync_clock في D1
  ///   (نظير مخصّص Worker) لا بوقت جهاز واحد لكل الصفوف: مجموعات الثانية
  ///   الواحدة قد تقع خلف مؤشر دلتا ساحب متزامن، وساعة جهاز متقدمة كانت
  ///   تختم مستقبلاً فيتقدم مؤشر الجميع فوق كتابات Worker اللاحقة.
  ///   last_modified يبقى طابع التعديل المحلي مقصوصاً بوقت الخادم حتى لا
  ///   يهيمن طابع مستقبلي على حارس الحداثة.
  ///   الحقول المشتقة والوصفية (_neverUploadColumns) لا تُرفع أصلاً.
  ///   id المحلي autoincrement يُسكَت من الأعمدة عندما يكون local_uuid
  ///   فريداً (D1 يملك تسلسله الخاص).
  Future<CloudflareD1UploadResult> uploadData({
    required List<CloudflareD1SourceTable> tables,
    String? deviceLabel,
    bool overwrite = false,
    void Function(CloudflareD1Progress progress)? onProgress,
  }) async {
    _cancelled = false;
    final sw = Stopwatch()..start();
    var rowsUploaded = 0;
    var rowsProcessed = 0;
    var rowsSkipped = 0;
    final tableStats = <String, CloudflareD1TableUploadStats>{};
    final errors = <String>[];
    final warnings = <String>[];
    final doneTables = <String>[];
    var callCount = 0;
    // local integer id -> D1 integer id لكل جدول ذي local_uuid فريد.
    // يمنع كسر FK عندما يكون D1 قد أنشأ أرقاماً مختلفة عن SQLite.
    final remoteIdsByTable = <String, Map<int, int>>{};
    final parentsNeedingIdMap = <String>{};
    for (final child in tables) {
      for (final relation in _foreignKeyIdColumns(child).values) {
        if (relation.parentColumn.toLowerCase() == 'id') {
          parentsNeedingIdMap.add(relation.parentTable.toLowerCase());
        }
      }
    }
    final selectedNames = tables.map((t) => t.name.toLowerCase()).toSet();
    final missingParents =
        parentsNeedingIdMap
            .where((name) => !selectedNames.contains(name))
            .toList()
          ..sort();
    if (missingParents.isNotEmpty) {
      warnings.add(
        'لم تُحدد بعض جداول الأب (${missingParents.join(', ')}). '
        'ستبقى مفاتيحها الرقمية كما هي؛ اختر جداول الأب أيضاً إذا لم تكن '
        'معرّفاتها في D1 مطابقة للمعرّفات المحلية.',
      );
    }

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

    // موزّع طوابع updated_at الفريدة من sync_clock (انظر
    // _ensureStampPool). الأرضية = أحدث updated_at سليم موجود أصلاً في
    // الجداول المحددة: طابع مستقبلي قديم من ختم جهاز متقدم قد يكون فوق
    // sync_clock وقد تقدّم مؤشر الساحبين فوقه، فحجز فوقه وحده يعيد تقديم
    // المعدَّل إليهم؛ والقصّ بأسبوع فوق وقت الخادم داخل عبارة الحجز يمنع
    // طابعاً مسموماً بعيداً من تسميم الساعة نفسها.
    final stampPool = _SyncStampPool();
    if (!_cancelled) {
      stampPool.floor = await _existingStampFloor(
        tables,
        onCall: () => callCount++,
      );
    }

    // 2) بيانات الجداول — بترتيب «الأب قبل الابن» وفق المفاتيح الأجنبية
    //    (انظر orderForForeignKeyConstraints أعلاه: بدون هذا الترتيب تفشل
    //    الجداول الابنة على D1 بـ FOREIGN KEY constraint failed).
    final uploadOrder = orderForForeignKeyConstraints(tables);
    final totalTables = uploadOrder.length;
    for (var ti = 0; ti < totalTables; ti++) {
      if (_cancelled) break;
      final t = uploadOrder[ti];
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

      try {
        // استخرج الأعمدة من DDL المحلي حتى للجداول الفارغة؛ لا نعتمد على
        // وجود صف أول لمعرفة المخطط، وإلا ستبقى أعمدة/فهارس الجداول الفارغة ناقصة.
        final localColumns = <String>{};
        for (final ddlSql in t.createSqlList) {
          if (ddlSql.trimLeft().toUpperCase().startsWith('CREATE TABLE')) {
            localColumns.addAll(_columnFragments(ddlSql).keys);
          }
        }
        var d1Columns = const <String>{};
        if (localColumns.isNotEmpty) {
          d1Columns = await _reconcileSchema(
            t,
            localColumns.toList(),
            warnings,
          );
          await _ensureIndexes(t, warnings);
        }
        if (t.rowCount == 0) {
          if (parentsNeedingIdMap.contains(t.name.toLowerCase()) &&
              localColumns.contains('local_uuid') &&
              _hasAutoIncrementId(t) &&
              _hasUniqueLocalUuid(t)) {
            remoteIdsByTable[t.name.toLowerCase()] = <int, int>{};
          }
          doneTables.add(t.name);
          tableStats[t.name] = CloudflareD1TableUploadStats(
            table: t.name,
            processed: 0,
            applied: 0,
            skipped: 0,
            unknown: 0,
          );
          continue;
        }

        var offset = 0;
        List<String> columns = const [];
        var rowsForTable = 0;
        var appliedForTable = 0;
        var skippedForTable = 0;
        var unknownForTable = 0;
        final fkErrors = <String>[];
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
          // الأعمدة تُستنتج من كل دفعة على حدة (اتحاد مفاتيح كل صفوفها
          // وأعمدة DDL الحاضرة فيها) لا من أول صف في أول دفعة: عمود يظهر
          // في صف لاحق أو دفعة لاحقة كان يُسقط صامتاً من كل الرفع.
          // لا نستبعد id إلا عندما يكون local_uuid فريداً في DDL المحلي.
          // في الجداول المحلية/المساعدة غير ذات الهوية الفريدة يبقى id
          // مفتاحاً يمنع تكرار السجل عند تكرار رفع النسخة الاحتياطية.
          final localIdIsAutoIncrement = _hasAutoIncrementId(t);
          final chunkKeys = <String>{for (final row in chunk) ...row.keys};
          final hasStableLocalUuid =
              chunkKeys.contains('local_uuid') && _hasUniqueLocalUuid(t);
          columns =
              <String>{...chunkKeys, ...localColumns.where(chunkKeys.contains)}
                  .where(
                    (c) =>
                        !(c == 'id' &&
                            localIdIsAutoIncrement &&
                            hasStableLocalUuid) &&
                        !_neverUploadColumns.contains(c.toLowerCase()),
                  )
                  .toList();
          final colCount = columns.length;
          if (colCount <= 0) {
            offset += chunk.length;
            continue;
          }
          // ✅ سياسة التعارض حسب الطلب: DO NOTHING (الافتراضي) يتخطى أي
          // تعارض فريد (local_uuid أو id أو مفتاح مركّب) دون تغيير الصف
          // الموجود. DO UPDATE (overwrite) كان يكتب فوق الصف المتطابق
          // بلا شرط، فطمس نسخاً أحدث على الخادم (من أجهزة أخرى/Worker)،
          // وأحيا محذوفاً، واستبدل local_uuid عند التعارض على id،
          // وتراجع بـ version/vector_clock والطوابع فصار التغيير غير
          // مرئي لدلتا الأجهزة الأخرى وولّد تعارضات. الآن الكتابة فوق
          // محروسة (انظر _guardedOverwriteClause): لا تحديث إلا بوارد
          // أحدث فعلاً، والهوية لا تُستبدل، وversion يُرفع وvector_clock
          // يُدمج ويُقدَّم.
          final lowerColumns = columns.map((c) => c.toLowerCase()).toSet();
          final hasUpdatedAt = lowerColumns.contains('updated_at');
          final hasLastModified = lowerColumns.contains('last_modified');
          // حجز طوابع فريدة لهذه الدفعة (ونطاق بقية الجدول دفعة واحدة
          // حتى لا يتكاثر النداء) + وقت الخادم سقفاً لقصّ طوابع الجهاز.
          // الجداول بلا طوابع مزامنة لا تلمس sync_clock إطلاقاً.
          if (hasUpdatedAt || hasLastModified) {
            await _ensureStampPool(
              stampPool,
              needed: hasUpdatedAt ? chunk.length : 0,
              refillHint: t.rowCount - offset,
              warnings: warnings,
              onCall: () => callCount++,
            );
          }
          final serverNow = stampPool.serverNow;
          final statements = <String>[];
          final fkColumns = _foreignKeyIdColumns(t);
          // حلّ المفاتيح الأجنبية الناقصة من خريطة الأب قبل بناء العبارات:
          // في وضع «التغييرات فقط» خريطة الأب لا تشمل إلا الصفوف المعدّلة،
          // فموظف لم يتغير (مثل المحلي 11) يغيب عنها رغم وجوده في D1
          // بمعرّف مختلف. المطابقة بالهوية الثابتة: employee_uuid ←
          // employees.local_uuid، ثم employee_id النصي في employees.
          await _resolveMissingForeignKeys(
            table: t,
            chunk: chunk,
            fkColumns: fkColumns,
            remoteIdsByTable: remoteIdsByTable,
            onQuery: () => callCount++,
          );
          // رفقاء UUID لا يمكن اشتقاقهم من الصف (رابط رقمي بلا سلسلة
          // UUID محلية): نقارن الرقم الوارد بالموجود في D1 — إن تغيّر
          // الرابط صُفّر الرفيق القديم بدل بقائه يشير لصف آخر يفضّله
          // Kotlin، وإن لم يتغير تُرك العمود خارج الكتابة فيبقى الرفيق
          // الصحيح الذي كتبه Kotlin/Worker.
          final existingCompanions = overwrite
              ? await _existingCompanionRows(t.name, chunk, d1Columns)
              : const <String, Map<String, Object?>>{};
          for (final rawRow in chunk) {
            final row = _effectiveRow(t.name, rawRow, d1Columns);
            // صف رابطه الأجنبي غير قابل للمطابقة يُتخطى وحده ويُحسب
            // متجاوزاً غير مطبق (لا يُفشل الجدول كله ولا يتقدم فوقه
            // مؤشر)، بدل ربطه برقم محلي قد يشير لصف آخر في D1.
            String? unresolvedFk;
            for (final entry in fkColumns.entries) {
              final relation = entry.value;
              if (relation.parentColumn.toLowerCase() != 'id') continue;
              final rawFk =
                  row[columns.firstWhere(
                    (c) => c.toLowerCase() == entry.key,
                    orElse: () => entry.key,
                  )];
              if (rawFk is! num) continue;
              final parentMap =
                  remoteIdsByTable[relation.parentTable.toLowerCase()];
              if (parentMap == null || !parentMap.containsKey(rawFk.toInt())) {
                unresolvedFk =
                    '${t.name}.${entry.key}: لم يُعثر على معرّف D1 '
                    'المقابل للسجل المحلي ${rawFk.toInt()} في جدول '
                    '${relation.parentTable} لا بالـUUID ولا بالمعرّف النصي.';
                break;
              }
            }
            if (unresolvedFk != null) {
              skippedForTable++;
              if (!fkErrors.contains(unresolvedFk)) {
                fkErrors.add(unresolvedFk);
              }
              continue;
            }
            // NaN/Infinity لا يقبلهما SQLite؛ تحويلهما إلى NULL صامتاً
            // كان يطمس قيمة مالية/كمية بلا أثر. الصف يُتخطى ويُحسب
            // متجاوزاً (علامة الماء لا تتقدم فوقه) مع خطأ صريح.
            final nonFinite = columns.where((c) {
              final v = row[c];
              return v is double && (v.isNaN || v.isInfinite);
            }).toList();
            if (nonFinite.isNotEmpty) {
              skippedForTable++;
              final msg =
                  '${t.name}.${nonFinite.join(',')}: قيمة غير منتهية '
                  '(NaN/Infinity) في صف local_uuid='
                  '${row['local_uuid']} — لم تُرفع ولم تُحوّل إلى NULL.';
              if (!fkErrors.contains(msg)) fkErrors.add(msg);
              continue;
            }
            // طابع فريد لهذا الصف وحده من النطاق المحجوز ذرياً — لا
            // وقت جهاز مشترك لمجموعة ثانية واحدة قد تقع خلف مؤشر دلتا
            // ساحب متزامن أو تتقدم مستقبلاً بساعة جهاز متقدمة.
            final allocatedStamp = hasUpdatedAt ? stampPool.next() : null;
            // حداثة الوارد الأصلية (تعديل محلي) مقصوصة بوقت الخادم:
            // هي مدخل حارس الكتابة فوق، لا الطابع المحجوز (المخصص
            // للدلتا) ولا طابع جهاز مستقبلي يهيمن على المقارنة.
            final freshRaw = hasLastModified
                ? row[columns.firstWhere(
                    (c) => c.toLowerCase() == 'last_modified',
                  )]
                : (hasUpdatedAt
                      ? row[columns.firstWhere(
                          (c) => c.toLowerCase() == 'updated_at',
                        )]
                      : null);
            final incomingFreshSec = _clippedFreshSeconds(freshRaw, serverNow);
            // أعمدة هذا الصف: الأساس + مرايا/رفقاء أضافهم _effectiveRow
            // (مفاتيح row الزائدة عن columns) + تصفير رفقاء تغيّر رابطهم.
            final rowColumns = <String>[
              ...columns,
              // فقط ما أضافه _effectiveRow (مرايا) — لا إعادة إدخال
              // أعمدة استُبعدت عمداً من الأساس مثل id المحلي.
              ...row.keys.where(
                (c) =>
                    !columns.contains(c) &&
                    !rawRow.containsKey(c) &&
                    !_neverUploadColumns.contains(c.toLowerCase()),
              ),
            ];
            final companionExprs = _companionSqlExprs(
              table: t.name,
              row: row,
              d1Columns: d1Columns,
              fkColumns: fkColumns,
              remoteIdsByTable: remoteIdsByTable,
              existing:
                  existingCompanions[_normalizeUuidValue(row['local_uuid'])],
            );
            for (final c in companionExprs.keys) {
              if (!rowColumns.contains(c)) rowColumns.add(c);
            }
            final rowSetColumns = rowColumns
                .where((c) => !_isIdentityKey(c))
                .toList();
            // هدف التعارض صريح بالهوية: ON CONFLICT بلا هدف كان يدمج
            // صفّي UUID مختلفين عند تعارض فريد آخر (room_number مثلاً)
            // فيكتب فوق صف آخر. بهدف local_uuid يصبح التعارض الآخر
            // خطأً صريحاً يوقف الجدول ولا يتقدم فوقه مؤشر.
            final conflictTarget = _conflictTarget(t, rowColumns);
            final conflictClause =
                overwrite && rowSetColumns.isNotEmpty && conflictTarget != null
                ? _guardedOverwriteClause(
                    t.name,
                    rowColumns,
                    rowSetColumns,
                    serverNow: serverNow,
                    incomingFreshSec: incomingFreshSec,
                    conflictTarget: conflictTarget,
                  )
                : (conflictTarget != null
                      ? 'ON CONFLICT(${_quotedIdent(conflictTarget)}) '
                            'DO NOTHING'
                      : 'ON CONFLICT DO NOTHING');
            final values = rowColumns
                .map((c) {
                  final companionExpr = companionExprs[c];
                  if (companionExpr != null) return companionExpr;
                  final relation = fkColumns[c.toLowerCase()];
                  final raw = row[c];
                  if (relation != null &&
                      relation.parentColumn.toLowerCase() == 'id' &&
                      raw is num) {
                    final parentName = relation.parentTable.toLowerCase();
                    final parentMap = remoteIdsByTable[parentName];
                    // الصفوف غير القابلة للمطابقة تُخطيت أعلاه وحُسبت
                    // متجاوزة، فالوصول هنا يعني وجود مقابل مؤكد.
                    return _sqlLiteral(parentMap![raw.toInt()]);
                  }
                  final lc = c.toLowerCase();
                  if (lc == 'updated_at') {
                    // دلتا سحب Worker مفتاحها updated_at > cursor وحده:
                    // الطابع المحجوز فريد وفوق sync_clock والأرضية
                    // الموجودة، فيصل الصف كل جهاز مرة واحدة بالضبط.
                    return allocatedStamp.toString();
                  }
                  if (lc == 'last_modified') {
                    // طابع التعديل المحلي كما هو بعد تطبيع ms وقصّ ما
                    // يتجاوز وقت الخادم — رفعه إلى «الآن» كان سيجعل أي
                    // وارد قديم يطمس الأحدث في حارس الحداثة.
                    return incomingFreshSec.toString();
                  }
                  if (lc == 'last_modified_epoch') {
                    // مرآة last_modified (ثوانٍ أو ms): تُقصّ بنفس سقف
                    // الخادم حتى لا يبقى طابع مستقبلي في أي مرآة.
                    final v = raw is num
                        ? raw.toInt()
                        : int.tryParse(raw?.toString() ?? '');
                    if (v == null || v <= 0 || serverNow <= 0) {
                      return _sqlLiteral(raw);
                    }
                    final ceiling = v > 2000000000
                        ? serverNow * 1000
                        : serverNow;
                    return (v > ceiling ? ceiling : v).toString();
                  }
                  return _sqlLiteral(raw);
                })
                .join(',');
            statements.add(
              'INSERT INTO ${_quotedIdent(t.name)} '
              '(${rowColumns.map(_quotedIdent).join(',')}) VALUES ($values) '
              '$conflictClause',
            );
          }
          var bi = 0;
          while (bi < statements.length) {
            if (_cancelled || firstBatchError != null) break;
            final end = _batchEnd(
              statements,
              bi,
              reservedChars: _deferFkPragmaChars,
            );
            final batch = statements.sublist(bi, end);
            final batchRows = end - bi;
            // ضغط خلفي: لا نبني الدفعة التالية قبل توفّر خانة في النافذة،
            // فلا تتكدّس عبارات جدول كبير في الذاكرة.
            await awaitSlot();
            inFlight.add(() async {
              try {
                // D1 يفرض المفاتيح الأجنبية ولا يدعم إيقافها؛ تأجيل التحقق
                // إلى نهاية معاملة الدفعة يجعل التداخل داخل الدفعة الواحدة
                // مقبولاً، والترتيب الجدولي أعلاه يضمن الصفوف العابرة
                // للدفعات (البراغما يُعاد ضبطه تلقائياً بعد كل معاملة).
                final changes = await executeStatementsWithChanges(<String>[
                  _deferFkPragma,
                  ...batch,
                ]);
                // changes لكل INSERT: 1 = طُبّق، 0 = تخطّاه الحارس أو
                // DO NOTHING، null = نتيجة غير معروفة فلا يُحسب مطبقاً.
                var applied = 0;
                var unknown = 0;
                for (var i = 1; i < changes.length; i++) {
                  if (changes[i] == null) {
                    unknown++;
                  } else if (changes[i]! > 0) {
                    applied++;
                  }
                }
                appliedForTable += applied + unknown;
                unknownForTable += unknown;
                skippedForTable += batchRows - applied - unknown;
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
        // بعد اكتمال رفع الجدول الأب، اقرأ ربط local_uuid -> id من D1.
        // الجداول ذات local_uuid الفريد لا نرسل id المحلي فيها لأن D1 قد
        // يملك تسلسلاً مختلفاً؛ لذلك يجب تحويل FK الرقمية في الجداول الأبناء.
        if (parentsNeedingIdMap.contains(t.name.toLowerCase()) &&
            columns.contains('local_uuid') &&
            !columns.contains('id') &&
            _hasUniqueLocalUuid(t)) {
          remoteIdsByTable[t.name.toLowerCase()] = await _loadRemoteIdMap(
            t,
            onQuery: () => callCount++,
            onWarning: warnings.add,
          );
        }
        // أخطاء مطابقة FK: الصفوف تُخطيت ولم تُطبق، فتظهر أخطاءً
        // صريحة ولا يتقدم مؤشر الجدول فوقها.
        errors.addAll(fkErrors);
        rowsProcessed += appliedForTable + skippedForTable;
        rowsUploaded += appliedForTable;
        rowsSkipped += skippedForTable;
        tableStats[t.name] = CloudflareD1TableUploadStats(
          table: t.name,
          processed: appliedForTable + skippedForTable,
          applied: appliedForTable,
          skipped: skippedForTable,
          unknown: unknownForTable,
        );
        if (fkErrors.isEmpty) doneTables.add(t.name);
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
      rowsProcessed: rowsProcessed,
      rowsSkipped: rowsSkipped,
      tableStats: tableStats,
      apiCalls: callCount,
      errors: errors,
      warnings: warnings,
      elapsed: sw.elapsed,
    );
  }

  /// نهاية الدفعة بدءاً من [start]: حد العدد (_statementBatch) أو حد
  /// الحجم بالبايت (_maxBatchChars) — أيهما أسبق. يضمن دفعة واحدة على الأقل
  /// للعبارة الأعرض من السقف (لا يمكن تقسيم عبارة واحدة).
  /// [reservedChars] مساحة محجوزة بالبايت لاحقاً في النداء (مثل براغما تأجيل
  /// المفاتيح الأجنبية المسبوقة لكل دفعة بيانات) — تُحسب من السقف منذ
  /// البداية حتى يبقى النداء المجمع تحت _maxBatchChars فعلياً.
  static int _batchEnd(
    List<String> statements,
    int start, {
    int reservedChars = 0,
  }) {
    var bytes = reservedChars;
    var end = start;
    while (end < statements.length && end - start < _statementBatch) {
      // Cloudflare يستقبل UTF-8؛ النص العربي قد يحتاج بايتات أكثر من
      // String.length (UTF-16)، لذلك يجب قياس الحجم الفعلي لا عدد المحارف.
      bytes += utf8.encode(statements[end]).length + 2; // الفاصل ";\n"
      if (bytes > _maxBatchChars && end > start) break;
      end++;
    }
    return end;
  }

  /// يجمع علاقات FK التي تشير إلى المفتاح الرقمي id في جدول أب.
  /// يدعم تعريف FK على مستوى الجدول والتعريف inline في SQLite DDL.
  static Map<String, _D1ForeignKey> _foreignKeyIdColumns(
    CloudflareD1SourceTable table,
  ) {
    final result = <String, _D1ForeignKey>{};
    final tableLevel = RegExp(
      r'FOREIGN\s+KEY\s*\(\s*["`\[]?([A-Za-z_][A-Za-z0-9_]*)["`\]]?\s*\)\s*REFERENCES\s+["`\[]?([A-Za-z_][A-Za-z0-9_]*)["`\]]?\s*\(\s*["`\[]?([A-Za-z_][A-Za-z0-9_]*)',
      caseSensitive: false,
    );
    final inline = RegExp(
      r'(?:^|[,\(\n])\s*["`\[]?([A-Za-z_][A-Za-z0-9_]*)["`\]]?\s+[^,]*?\bREFERENCES\s+["`\[]?([A-Za-z_][A-Za-z0-9_]*)["`\]]?\s*\(\s*["`\[]?([A-Za-z_][A-Za-z0-9_]*)',
      caseSensitive: false,
      multiLine: true,
    );
    for (final ddl in table.createSqlList) {
      for (final match in tableLevel.allMatches(ddl)) {
        result[match.group(1)!.toLowerCase()] = _D1ForeignKey(
          parentTable: match.group(2)!,
          parentColumn: match.group(3)!,
        );
      }
      for (final match in inline.allMatches(ddl)) {
        if (match.group(1)!.toUpperCase() == 'FOREIGN') continue;
        result[match.group(1)!.toLowerCase()] = _D1ForeignKey(
          parentTable: match.group(2)!,
          parentColumn: match.group(3)!,
        );
      }
    }
    return result;
  }

  /// حلّ روابط FK الرقمية الغائبة عن خريطة الأب من D1 بالهوية الثابتة.
  ///
  /// خريطة الأب تُبنى من صفوفه المرفوعة في هذا الرفع فقط، ففي وضع
  /// «التغييرات فقط» يغيب عنها أب لم يتغير (موظف محلي 11 موجود في D1
  /// بمعرّف 267 وemployee_id نصي '11'). المطابقة هنا:
  /// 1) عمود `<fk>_uuid` في صف الابن (employee_uuid) مقابل
  ///    `local_uuid` في جدول الأب.
  /// 2) لجدول employees فقط: `employee_id` النصي مقابل الرقم المحلي.
  /// لا يُستخدم id المحلي الخام أبداً بديلاً، فقد يشير لصف آخر في D1.
  Future<void> _resolveMissingForeignKeys({
    required CloudflareD1SourceTable table,
    required List<Map<String, Object?>> chunk,
    required Map<String, _D1ForeignKey> fkColumns,
    required Map<String, Map<int, int>> remoteIdsByTable,
    void Function()? onQuery,
  }) async {
    for (final entry in fkColumns.entries) {
      final relation = entry.value;
      if (relation.parentColumn.toLowerCase() != 'id') continue;
      final parentName = relation.parentTable.toLowerCase();
      final parentMap = remoteIdsByTable.putIfAbsent(
        parentName,
        () => <int, int>{},
      );
      // localId -> UUID المرشح من عمود الربط الثابت في صف الابن.
      final missing = <int, String?>{};
      final uuidColumn = entry.key.endsWith('_id')
          ? '${entry.key.substring(0, entry.key.length - 3)}_uuid'
          : null;
      for (final row in chunk) {
        final raw =
            row[entry.key] ??
            row.entries
                .where((e) => e.key.toLowerCase() == entry.key)
                .map((e) => e.value)
                .firstOrNull;
        if (raw is! num) continue;
        final localId = raw.toInt();
        if (parentMap.containsKey(localId)) continue;
        String? uuid;
        if (uuidColumn != null) {
          final value =
              row[uuidColumn] ??
              row.entries
                  .where((e) => e.key.toLowerCase() == uuidColumn)
                  .map((e) => e.value)
                  .firstOrNull;
          final text = value?.toString().trim() ?? '';
          if (text.isNotEmpty) uuid = text;
        }
        missing[localId] = uuid ?? missing[localId];
      }
      if (missing.isEmpty) continue;

      // 1) بالـUUID الثابت.
      final uuidToLocal = <String, int>{
        for (final e in missing.entries)
          if (e.value != null) e.value!: e.key,
      };
      if (uuidToLocal.isNotEmpty) {
        try {
          final inValues = uuidToLocal.keys.map(_sqlLiteral).join(',');
          final sets = await _query(
            'SELECT "local_uuid", "id" FROM ${_quotedIdent(parentName)} '
            'WHERE "local_uuid" IN ($inValues)',
          );
          onQuery?.call();
          final rows = sets.isEmpty
              ? const <dynamic>[]
              : (sets.first['results'] as List? ?? const <dynamic>[]);
          for (final value in rows) {
            if (value is! Map) continue;
            final localId = uuidToLocal[value['local_uuid']?.toString()];
            final remoteId = value['id'];
            if (localId != null && remoteId is num) {
              parentMap[localId] = remoteId.toInt();
            }
          }
        } on CloudflareD1Exception {
          // جدول أب بلا local_uuid أو غائب: جرّب المعرّف النصي أدناه.
        }
      }

      // 2) employees: employee_id النصي هو رقم الموظف المحلي الأصلي.
      final stillMissing = missing.keys
          .where((id) => !parentMap.containsKey(id))
          .toList();
      if (parentName == 'employees' && stillMissing.isNotEmpty) {
        try {
          final inValues = stillMissing
              .map((id) => _sqlLiteral(id.toString()))
              .join(',');
          final sets = await _query(
            'SELECT "employee_id", "id" FROM "employees" '
            'WHERE CAST("employee_id" AS TEXT) IN ($inValues)',
          );
          onQuery?.call();
          final rows = sets.isEmpty
              ? const <dynamic>[]
              : (sets.first['results'] as List? ?? const <dynamic>[]);
          for (final value in rows) {
            if (value is! Map) continue;
            final localId = int.tryParse(
              value['employee_id']?.toString() ?? '',
            );
            final remoteId = value['id'];
            if (localId != null && remoteId is num) {
              parentMap[localId] = remoteId.toInt();
            }
          }
        } on CloudflareD1Exception {
          // يبقى غير محلول فيُتخطى الصف ويُحسب متجاوزاً.
        }
      }
    }
  }

  /// يبني خريطة local id -> D1 id اعتماداً على UUID الثابت، على دفعات
  /// صغيرة لتجنب حدود طول SQL وIN-list في D1.
  Future<Map<int, int>> _loadRemoteIdMap(
    CloudflareD1SourceTable table, {
    void Function()? onQuery,
    void Function(String warning)? onWarning,
  }) async {
    final mapping = <int, int>{};
    var expectedMappings = 0;
    var sourceRowsRead = 0;
    var offset = 0;
    while (offset < table.rowCount) {
      if (_cancelled) break;
      final rows = await table.readChunk(500, offset);
      if (rows.isEmpty) break;
      sourceRowsRead += rows.length;
      final uuidToLocalId = <String, int>{};
      for (final row in rows) {
        final uuid = row['local_uuid']?.toString().trim() ?? '';
        final localId = row['id'];
        if (uuid.isNotEmpty && localId is num) {
          uuidToLocalId[uuid] = localId.toInt();
        }
      }
      if (uuidToLocalId.length != rows.length) {
        throw CloudflareD1Exception(
          'تعذر بناء خريطة هوية كاملة للجدول ${table.name}',
          details:
              'يوجد صف بلا local_uuid أو id صالح؛ لن نرفع الجداول التابعة '
              'حتى لا تتلف علاقات المفاتيح الأجنبية.',
        );
      }
      expectedMappings += uuidToLocalId.length;
      if (uuidToLocalId.isNotEmpty) {
        final inValues = uuidToLocalId.keys.map(_sqlLiteral).join(',');
        final sets = await _query(
          'SELECT "local_uuid", "id" FROM ${_quotedIdent(table.name)} '
          'WHERE "local_uuid" IN ($inValues)',
        );
        onQuery?.call();
        final remoteRows = sets.isEmpty
            ? const <dynamic>[]
            : (sets.first['results'] as List? ?? const <dynamic>[]);
        for (final value in remoteRows) {
          if (value is! Map) continue;
          final uuid = value['local_uuid']?.toString() ?? '';
          final remoteId = value['id'];
          final localId = uuidToLocalId[uuid];
          if (localId != null && remoteId is num) {
            mapping[localId] = remoteId.toInt();
          }
        }
      }
      offset += rows.length;
    }
    if (!_cancelled &&
        (sourceRowsRead != table.rowCount ||
            mapping.length != expectedMappings)) {
      onWarning?.call(
        'تعذر مطابقة كل معرّفات D1 في ${table.name}: '
        '$sourceRowsRead/${table.rowCount} صفاً، '
        '${mapping.length}/$expectedMappings UUID. '
        'أي سجل تابع يحتاج إلى معرّف غير متاح سيتوقف بدلاً من ربطه خطأً.',
      );
    }
    return mapping;
  }

  /// هل id مفتاح INTEGER PRIMARY KEY AUTOINCREMENT في DDL المحلي؟
  static bool _hasAutoIncrementId(
    CloudflareD1SourceTable table,
  ) => table.createSqlList.any(
    (sql) => RegExp(
      r'(?:(?:"id")|(?:`id`)|(?:\[id\])|(?:id))\s+INTEGER(?:\s+NOT\s+NULL)?\s+PRIMARY\s+KEY\s+AUTOINCREMENT',
      caseSensitive: false,
    ).hasMatch(sql),
  );

  /// هل local_uuid مفتاح فريد منفرد في DDL المحلي (وليس جزءاً من مفتاح
  /// مركّب)؟ إن لم يكن، نحتفظ بـid ونستخدم ON CONFLICT DO NOTHING للمفاتيح
  /// الفعلية للجدول.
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

  static const int _chunkSize = 1000;

  // ════════════════════════════════════════════════════════════════
  //  مصالحة المخطط (Schema Reconciliation)
  // ════════════════════════════════════════════════════════════════

  /// يعيد إنشاء فهارس الجدول بعد مصالحة الأعمدة؛ CREATE INDEX IF NOT
  /// EXISTS يجعل التكرار آمناً إذا نجحت مرحلة DDL الأولى.
  Future<void> _ensureIndexes(
    CloudflareD1SourceTable table,
    List<String> warnings,
  ) async {
    final indexes = table.createSqlList
        .where(
          (sql) => RegExp(
            r'^\s*CREATE\s+(?:UNIQUE\s+)?INDEX\b',
            caseSensitive: false,
          ).hasMatch(sql),
        )
        .map(_toIfNotExists)
        .whereType<String>()
        .toList();
    var offset = 0;
    while (offset < indexes.length) {
      final end = _batchEnd(indexes, offset);
      try {
        await executeStatements(indexes.sublist(offset, end));
      } on CloudflareD1Exception catch (e) {
        warnings.add('تعذر إنشاء بعض فهارس ${table.name}: ${e.message}');
        return;
      }
      offset = end;
    }
  }

  /// أعمدة جدول في D1 عبر pragma_table_info (مُثبت أنه يعمل على D1).
  Future<List<String>> _d1TableColumns(String table) async {
    final safe = table.replaceAll("'", "''");
    final sets = await _query("SELECT name FROM pragma_table_info('$safe')");
    if (sets.isEmpty) return const <String>[];
    final rows = (sets.first['results'] as List?) ?? const [];
    return rows.map((r) => (r as Map)['name'].toString()).toList();
  }

  /// قبل رفع بيانات الجدول: إن كانت أعمدة محلية غائبة عن D1 (مخطط D1
  /// أقدم من المحلي) تُضاف بـ ALTER TABLE ADD COLUMN مشتقة من DDL الجهاز
  /// المحلي نفسه — بلا تصلّب ولا تخمين.
  ///
  /// مُثبت تجريبياً على هذا الحساب (2026-09-05): ALTER TABLE ADD COLUMN
  /// يُسمح به لتوكن بصلاحية DML فقط بينما CREATE TABLE يُرفض بـ SQLITE_AUTH
  /// — لذا الجداول الغائبة كلياً تُنشأ فقط عبر مرحلة DDL أعلاه.
  /// يعيد أعمدة الجدول في D1 بعد المصالحة (فارغة إن غاب الجدول أو
  /// تعذّر الفحص) — تُستخدم لكتابة أعمدة المرآة/الرفقاء الموجودة فعلاً
  /// في D1 فقط، فلا يفشل الرفع بعمود غير موجود في مخطط أقدم.
  Future<Set<String>> _reconcileSchema(
    CloudflareD1SourceTable t,
    List<String> columns,
    List<String> warnings,
  ) async {
    try {
      final d1Cols = await _d1TableColumns(t.name);
      // قائمة فارغة = الجدول غير موجود أصلاً؛ تُنشئه مرحلة DDL.
      if (d1Cols.isEmpty) return const <String>{};
      final missing = columns.where((c) => !d1Cols.contains(c)).toList();
      if (missing.isEmpty) {
        return d1Cols.map((c) => c.toLowerCase()).toSet();
      }
      String? createSql;
      for (final s in t.createSqlList) {
        if (s.trim().toUpperCase().startsWith('CREATE TABLE')) {
          createSql = s;
          break;
        }
      }
      if (createSql == null) {
        return d1Cols.map((c) => c.toLowerCase()).toSet();
      }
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
      if (alters.isEmpty) {
        return d1Cols.map((c) => c.toLowerCase()).toSet();
      }
      var ai = 0;
      while (ai < alters.length) {
        final end = _batchEnd(alters, ai);
        await executeStatements(alters.sublist(ai, end));
        ai = end;
      }
      warnings.add(
        'مصالحة مخطط: أُضيف ${alters.length} عموداً غائباً في ${t.name}',
      );
      return <String>{
        ...d1Cols.map((c) => c.toLowerCase()),
        ...missing.map((c) => c.toLowerCase()),
      };
    } on CloudflareD1Exception catch (e) {
      // بلا صلاحية كتابة: يُسجّل تحذيراً ويفشل الجدول المتأثر بخطأ واضح.
      warnings.add('تعذر مصالحة مخطط ${t.name}: ${e.message}');
      return const <String>{};
    }
  }

  /// استخراج تعريفات الأعمدة من CREATE TABLE محلي (اسم → نص التعريف).
  /// قيود الجدول (PRIMARY KEY/UNIQUE/CHECK/FOREIGN KEY) تُتجاهل لأنها
  /// لا تبدأ باسم عمود مقتبس.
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

  /// تجهيز تعريف عمود لـ ADD COLUMN: تجريد ما يرفضه SQLite في ALTER
  /// (PRIMARY KEY/UNIQUE/REFERENCES، وNOT NULL بلا DEFAULT).
  /// القيم الفعلية تُرفع دائماً لكل الأعمدة NOT NULL فلا فقدان بيانات.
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
  //  أدوات مساعدة
  // ════════════════════════════════════════════════════════════════

  static String _quoteIdent(String name) => name.replaceAll('"', '""');

  static String _quotedIdent(String name) => '"${_quoteIdent(name)}"';

  /// أعمدة الهوية التي لا تدخل في SET الخاصة بـ DO UPDATE — تحديث id من
  /// excluded غير ضروري عند التعارض على id نفسه (القيمة متطابقة أصلاً)،
  /// وقد يصطدم بصف آخر في D1 يحمل نفس id عندما يكون التعارض على مفتاح
  /// فريد آخر. وlocal_uuid هو هوية المزامنة: استبداله عند التعارض على
  /// id يقطع ربط الصف بكل الأجهزة، فلا يُكتب فوقه أبداً. العمودان يبقيان
  /// ضمن أعمدة INSERT كالمعتاد.
  static bool _isIdentityKey(String column) =>
      column == 'id' || column.toLowerCase() == 'local_uuid';

  /// تطبيع طابع epoch إلى الثواني داخل SQL: القيم فوق عتبة المستقبل
  /// (2e9) ميلي ثانية (بعض جداول Dart المحلية تخزن ms بينما Worker/D1
  /// بالثواني)، ومقارنتها خاماً تجعل الوارد «أحدث» دائماً.
  static String _epochSecondsSql(String expr) =>
      '(CASE WHEN $expr > 2000000000 THEN $expr / 1000 ELSE $expr END)';

  /// تطبيع طابع حداثة وارد إلى الثواني وقصّه بوقت الخادم: ساعة جهاز
  /// متقدمة لا تختم مستقبلاً فتهيمن على حارس الحداثة وتتقدم بمؤشر
  /// الدلتا فوق كتابات لاحقة. الفارغ/الصفر يختم بوقت الخادم (صف بلا
  /// طابع تعديل معروف يُعامل كمعدَّل الآن، ويحسم التعادلَ version).
  static int _clippedFreshSeconds(Object? raw, int serverNow) {
    var v = raw is num ? raw.toInt() : int.tryParse(raw?.toString() ?? '') ?? 0;
    if (v > 2000000000) v ~/= 1000;
    if (v <= 0) return serverNow;
    return v > serverNow ? serverNow : v;
  }

  /// أحدث updated_at سليم موجود في الجداول المحددة (أرضية الحجز):
  /// طابع مستقبلي قديم من ختم جهاز متقدم قد يكون فوق sync_clock وقد
  /// تقدّم مؤشر الساحبين فوقه، فلا يعيد تقديم المعدَّل إليهم إلا حجز
  /// فوقه. الطوابع المسمومة (>2e9) تُستبعد من المسح — شفاء Worker
  /// يعيد ختمها — وقصّ الأرضية بأسبوع فوق وقت الخادم داخل عبارة
  /// الحجز يمنع طابعاً بعيداً من تسميم الساعة. نداء واحد متعدد
  /// العبارات؛ فشله (جدول غائب في D1 بعد) يترك الأرضية صفراً ويستمر
  /// الرفع بحجز فوق sync_clock ووقت الخادم فقط.
  Future<int> _existingStampFloor(
    List<CloudflareD1SourceTable> tables, {
    void Function()? onCall,
  }) async {
    final statements = <String>[];
    for (final t in tables) {
      var hasUpdatedAt = false;
      for (final ddlSql in t.createSqlList) {
        // DDL المحلي قد يقتبس أسماء الأعمدة أو لا يقتبسها؛ ذكر
        // updated_at في تعريف الجدول يكفي لغرض المسح (جدول بلا العمود
        // فعلاً يفشل المسح كله فيُترك الأرضية صفراً بأمان).
        if (ddlSql.trimLeft().toUpperCase().startsWith('CREATE TABLE') &&
            RegExp(r'\bupdated_at\b', caseSensitive: false).hasMatch(ddlSql)) {
          hasUpdatedAt = true;
          break;
        }
      }
      if (!hasUpdatedAt) continue;
      statements.add(
        'SELECT COALESCE(MAX(CAST("updated_at" AS INTEGER)), 0) AS m '
        'FROM ${_quotedIdent(t.name)} '
        'WHERE CAST("updated_at" AS INTEGER) <= 2000000000',
      );
    }
    if (statements.isEmpty) return 0;
    try {
      final sets = await _query(statements.join(';\n'));
      onCall?.call();
      var floor = 0;
      for (final set in sets) {
        final rows = set['results'];
        if (rows is! List || rows.isEmpty) continue;
        final first = rows.first;
        if (first is! Map) continue;
        final m = first['m'];
        final v = m is num ? m.toInt() : int.tryParse(m?.toString() ?? '');
        if (v != null && v > floor && v <= 2000000000) floor = v;
      }
      return floor;
    } on CloudflareD1Exception {
      return 0;
    }
  }

  /// ضمان توفر [needed] طابعاً فريداً في [pool] ووقت خادم معروف للقصّ.
  ///
  /// الحجز عبارة واحدة ذرية على sync_clock نظير مخصّص Worker
  /// (allocateUpdatedAt/reStampPoisoned): الأساس الأعلى من الساعة
  /// الحالية ووقت الخادم والأرضية الموجودة مقصوصة بأسبوع فوق وقت
  /// الخادم، ثم +N فيرجع النطاق (last_ts-N, last_ts] — لا يمكن لرفعين
  /// أو دفع Worker متزامنين تقاسم طابع، وكل صف يأخذ طابعه وحده فلا
  /// مجموعة ثانية واحدة تقع خلف مؤشر ساحب متزامن. الفجوات (صفوف
  /// رفضها الحارس/DO NOTHING أو إلغاء) غير ضارة: المؤشر يقفز فوقها.
  /// [refillHint] بقية صفوف الجدول حتى يكون الحجز نداءً واحداً للجدول
  /// لا لكل دفعة.
  ///
  /// غياب صف/جدول sync_clock يُزرع كسولاً نظير Worker. تعذّر الحجز
  /// كلياً (توكن بلا صلاحية كافية لقاعدة قديمة بلا sync_clock) لا
  /// يُفشل نسخة احتياطية طلبها المستخدم: يُستخدم احتياطي طوابع جهاز
  /// متزايدة فريدة داخل الرفع مع تحذير صريح — يبقى خطر ساعة الجهاز
  /// المتقدمة قائماً في هذا المسار وحده ومعلناً.
  Future<void> _ensureStampPool(
    _SyncStampPool pool, {
    required int needed,
    required int refillHint,
    required List<String> warnings,
    void Function()? onCall,
  }) async {
    if (pool.serverNow > 0 && pool.available >= needed) return;
    // needed == 0: جدول بلا updated_at يحتاج وقت الخادم للقصّ فقط،
    // فيُحجز طابع واحد لا نطاق بحجم الجدول.
    final reserve = needed == 0
        ? 1
        : (needed > refillHint ? needed : refillHint);
    final count = reserve < 1 ? 1 : reserve;
    if (!pool.fallback) {
      final reserved = await _reserveStampRange(pool.floor, count, onCall);
      if (reserved != null) {
        pool.nextStamp = reserved.$1;
        pool.endStamp = reserved.$2;
        pool.serverNow = reserved.$3;
        return;
      }
      pool.fallback = true;
      warnings.add(
        'تعذر حجز طوابع فريدة من sync_clock في D1؛ ستُستخدم طوابع '
        'جهاز متزايدة لهذا الرفع — تحقق من ساعة الجهاز قبل الاعتماد '
        'على ترتيب المزامنة.',
      );
    }
    // احتياطي: أساس وقت الجهاز الآن وطوابع متزايدة فريدة داخل الرفع.
    final deviceNow = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    if (pool.serverNow <= 0) pool.serverNow = deviceNow;
    final base = pool.endStamp >= deviceNow ? pool.endStamp : deviceNow;
    pool.nextStamp = base + 1;
    pool.endStamp = base + count;
  }

  /// محاولة حجز نطاق [count] طابعاً من sync_clock؛ ترجع
  /// (أول طابع، آخر طابع، وقت الخادم) أو null عند التعذر.
  Future<(int, int, int)?> _reserveStampRange(
    int floor,
    int count,
    void Function()? onCall,
  ) async {
    // أسبوع فوق وقت الخادم سقفاً للأرضية: طابع موجود أبعد من ذلك
    // مسموم عملياً فلا تُرفع الساعة إليه.
    const floorCapSeconds = 7 * 24 * 60 * 60;
    final update =
        'UPDATE sync_clock SET last_ts = MAX(last_ts, '
        "CAST(strftime('%s', 'now') AS INTEGER), "
        "MIN($floor, CAST(strftime('%s', 'now') AS INTEGER) "
        '+ $floorCapSeconds)) + $count '
        'WHERE id = 1 RETURNING last_ts, '
        "CAST(strftime('%s', 'now') AS INTEGER) AS server_now";
    Future<(int, int, int)?> attempt() async {
      final sets = await _query(update);
      onCall?.call();
      if (sets.isEmpty) return null;
      final rows = sets.first['results'];
      if (rows is! List || rows.isEmpty) return null;
      final first = rows.first;
      if (first is! Map) return null;
      final lastTs = first['last_ts'];
      final serverNow = first['server_now'];
      if (lastTs is! num || serverNow is! num) return null;
      final end = lastTs.toInt();
      return (end - count + 1, end, serverNow.toInt());
    }

    try {
      final first = await attempt();
      if (first != null) return first;
      // صف المفرد غائب (قاعدة قبل الزرع) — ازرع وأعد، نظير Worker.
      await _query(
        'INSERT OR IGNORE INTO sync_clock (id, last_ts) VALUES '
        "(1, CAST(strftime('%s', 'now') AS INTEGER))",
      );
      onCall?.call();
      final second = await attempt();
      if (second != null) return second;
      // الجدول نفسه غائب — أنشئه وازرعه ثم أعد (قد يُرفض DDL بتوكن
      // محدود، عندها يسقط للاحتياطي المعلن).
      await executeStatements(const [
        'CREATE TABLE IF NOT EXISTS sync_clock ('
            'id INTEGER PRIMARY KEY CHECK (id = 1), '
            'last_ts INTEGER NOT NULL)',
        'INSERT OR IGNORE INTO sync_clock (id, last_ts) VALUES '
            "(1, CAST(strftime('%s', 'now') AS INTEGER))",
      ]);
      onCall?.call();
      return await attempt();
    } on CloudflareD1Exception {
      return null;
    }
  }

  /// مسار JSON لمكوّن الساعة المتجهة الذي يقدّمه الرفع المباشر عند
  /// تطبيق تحديث: الدمج وحده قد يساوي ساعة الوارد فلا تتقدم النسخة
  /// سببياً، وتقديم مكوّن خاص بالرفع المباشر يجعل الناتج مهيمناً على
  /// الموجود والوارد معاً دون انتحال هوية جهاز آخر.
  static const String _directUploadVcPath = '\$."d1_direct_upload"';

  /// سقف version السليم — نظير MAX_SANE_VERSION في Worker: قيمة فوقه
  /// ملوثة (حقن ترحيل خام) فلا يُبنى عليها عند الرفع.
  static const int _maxSaneVersion = 1000000;

  /// تعبير كائن ساعة متجهة صالح من قيمة خام: فارغ/غير JSON صالح يعامل
  /// كساعة فارغة بدل إفشال دفعة كاملة بصف ملوث واحد.
  static String _vectorClockObjectSql(String expr) =>
      "CASE WHEN json_valid(COALESCE($expr, '{}')) "
      "THEN COALESCE($expr, '{}') ELSE '{}' END";

  /// هل توجد مفاتيح في [greater] تتجاوز نظيرتها في [other]؟ منه تُشتق
  /// الهيمنة الصارمة: وارد مهيمن = (وارد أكبر في مفتاح) ولا (موجود أكبر
  /// في أي مفتاح)، والعكس للموجود؛ وجودهما معاً = تزامن سببي.
  static String _vcHasGreaterKeySql(String greater, String other) =>
      'EXISTS (SELECT 1 FROM json_each($greater) g '
      'WHERE CAST(g.value AS INTEGER) > COALESCE('
      '(SELECT CAST(o.value AS INTEGER) FROM json_each($other) o '
      'WHERE o.key = g.key), 0))';

  /// عبارة ON CONFLICT DO UPDATE محروسة بعقد المزامنة:
  /// - حارس حداثة لا يطمس الأحدث خادمياً: يُطبَّق التحديث فقط إذا هيمنت
  ///   ساعة الوارد المتجهة سببياً على الموجودة، أو كانت حداثته
  ///   (last_modified وإلا updated_at الأصلي، مطبّعة للثواني ومقصوصة
  ///   بوقت الخادم) أعلى من حداثة الموجود مقصوصة بوقت الخادم أيضاً —
  ///   فطابع موجود مستقبلي (حجز جماعي/ساعة جهاز متقدمة) لا يرفض تعديلاً
  ///   أحدث فعلاً — أو داخل نافذة انحراف 90 ثانية (ومنها التعادل)
  ///   وتفوق version الوارد (كاسر تعادل Worker نفسه). التعادل وحده لا
  ///   يطمس، وهيمنة الموجود سببياً ترفض
  ///   وارداً قديماً ولو حمل طابع ساعة متقدمة. الإحياء من قبر لا يحدث
  ///   إلا بوارد أحدث من قبره (LWW مشروع).
  /// - updated_at = الطابع الفريد المحجوز من sync_clock (في VALUES) لا
  ///   MAX مع الموجود: إبقاء طابع مستقبلي كان يمنع إعادة تقديم المعدَّل
  ///   لمن تقدّم مؤشرهم فوقه، والمحجوز فوق الساعة والأرضية الموجودة.
  /// - last_modified = الأعلى من حداثة الموجود المقصوصة بوقت الخادم
  ///   وحداثة الوارد المقصوصة: لا تراجع ولا إبقاء مستقبلي يصدّ التعديل
  ///   التالي في الحارس.
  /// - version يُرفع فعلاً: MAX(موجود مطهَّر، وارد مطهَّر) + 1 نظير
  ///   Worker، لا MAX وحده الذي كان يبقي النسخة كما هي.
  /// - vector_clock يُدمج بمفتاح-مفتاح (الأعلى لكل مكوّن) ثم يُقدَّم
  ///   مكوّن الرفع المباشر، لا يُبقى الموجود وحده فيضيع تقدم الوارد.
  /// - last_modified_epoch مرآة مقصوصة في VALUES وتُكتب كما هي، فلا
  ///   يبقى طابع مستقبلي في المرآة بعد إزالته من الأصل.
  /// الجداول بلا أي عمود حداثة (محلية/مساعدة) تبقى كتابتها فوق بلا
  /// حارس كما كانت، فلا عقد مزامنة لها.
  static String _guardedOverwriteClause(
    String table,
    List<String> columns,
    List<String> setColumns, {
    required int serverNow,
    required int incomingFreshSec,
    required String conflictTarget,
  }) {
    final lower = columns.map((c) => c.toLowerCase()).toSet();
    String existing(String c) => '${_quotedIdent(table)}.${_quotedIdent(c)}';
    String incoming(String c) => 'excluded.${_quotedIdent(c)}';
    String columnNamed(String lowerName) =>
        columns.firstWhere((c) => c.toLowerCase() == lowerName);

    final assignments = <String>[];
    for (final c in setColumns) {
      final lc = c.toLowerCase();
      final String value;
      switch (lc) {
        case 'version':
          String sanitized(String expr) =>
              'CASE WHEN COALESCE($expr, 0) > $_maxSaneVersion '
              'THEN 1 ELSE COALESCE($expr, 0) END';
          value =
              'MAX(${sanitized(existing(c))}, '
              '${sanitized(incoming(c))}) + 1';
        case 'updated_at':
          value = incoming(c);
        case 'last_modified':
          value =
              'MAX(MIN(COALESCE(${_epochSecondsSql(existing(c))}, 0), '
              '$serverNow), '
              'COALESCE(${_epochSecondsSql(incoming(c))}, 0))';
        case 'vector_clock':
          final existingVc = _vectorClockObjectSql(existing(c));
          final incomingVc = _vectorClockObjectSql(incoming(c));
          final merged =
              "COALESCE((SELECT json_group_object(k, v) FROM "
              '(SELECT key AS k, MAX(CAST(value AS INTEGER)) AS v FROM '
              '(SELECT key, value FROM json_each($existingVc) '
              'UNION ALL SELECT key, value FROM json_each($incomingVc)) '
              "GROUP BY key)), '{}')";
          value =
              "json_set($merged, '$_directUploadVcPath', "
              'MAX(COALESCE(CAST(json_extract($existingVc, '
              "'$_directUploadVcPath') AS INTEGER), 0), "
              'COALESCE(CAST(json_extract($incomingVc, '
              "'$_directUploadVcPath') AS INTEGER), 0)) + 1)";
        default:
          value = incoming(c);
      }
      assignments.add('${_quotedIdent(c)}=$value');
    }

    final freshness = lower.contains('last_modified')
        ? 'last_modified'
        : (lower.contains('updated_at') ? 'updated_at' : null);
    var guard = '';
    if (freshness != null) {
      final col = columnNamed(freshness);
      // حداثة الموجود مقصوصة بوقت الخادم: طابع مستقبلي موجود لا يجعل
      // كل تعديل لاحق «أقدم» منه فيُرفض حتى يلحقه الزمن الحقيقي.
      final existingFresh =
          'MIN(COALESCE(${_epochSecondsSql(existing(col))}, 0), $serverNow)';
      // داخل نافذة انحراف الساعة (90 ثانية نظير CLOCK_SKEW_ALLOWANCE_S
      // في Worker) يحسم version الأعلى بدل الطابع — ومنها التعادل:
      // التعادل وحده بلا version أعلى لا يطمس نسخة الخادم.
      final versionWin = lower.contains('version')
          ? ' OR ($incomingFreshSec >= $existingFresh - 90 AND '
                'COALESCE(${incoming(columnNamed('version'))}, 0) > '
                'COALESCE(${existing(columnNamed('version'))}, 0))'
          : '';
      final timestampWin = '($incomingFreshSec > $existingFresh$versionWin)';
      if (lower.contains('vector_clock')) {
        final vcCol = columnNamed('vector_clock');
        final existingVc = _vectorClockObjectSql(existing(vcCol));
        final incomingVc = _vectorClockObjectSql(incoming(vcCol));
        final incomingGreater = _vcHasGreaterKeySql(incomingVc, existingVc);
        final existingGreater = _vcHasGreaterKeySql(existingVc, incomingVc);
        guard =
            ' WHERE (($incomingGreater) AND NOT ($existingGreater)) '
            'OR ((NOT ($existingGreater) OR ($incomingGreater)) '
            'AND $timestampWin)';
      } else {
        guard = ' WHERE $timestampWin';
      }
    }
    return 'ON CONFLICT(${_quotedIdent(conflictTarget)}) DO UPDATE SET '
        '${assignments.join(', ')}$guard';
  }

  /// هدف ON CONFLICT الصريح: local_uuid الفريد أولاً، وإلا id إن كان
  /// مفتاحاً أساسياً في DDL المحلي، وإلا null (لا كتابة فوق أبداً —
  /// DO NOTHING بلا هدف آمن لأنه لا يدمج صفين).
  static String? _conflictTarget(
    CloudflareD1SourceTable table,
    List<String> columns,
  ) {
    final lower = columns.map((c) => c.toLowerCase()).toSet();
    if (lower.contains('local_uuid') && _hasUniqueLocalUuid(table)) {
      return columns.firstWhere((c) => c.toLowerCase() == 'local_uuid');
    }
    if (lower.contains('id') &&
        table.createSqlList.any(
          (sql) => RegExp(
            r'(?:(?:"id")|(?:`id`)|(?:\[id\])|(?:\bid\b))\s+INTEGER(?:\s+NOT\s+NULL)?\s+PRIMARY\s+KEY',
            caseSensitive: false,
          ).hasMatch(sql),
        )) {
      return columns.firstWhere((c) => c.toLowerCase() == 'id');
    }
    return null;
  }

  /// تطبيع UUID مضغوط (32 hex بلا شرطات) إلى الصيغة المشروطة الصغيرة:
  /// Kotlin يطابق local_uuid حرفياً، فصف مضغوط يختفي عنه كأنه صف آخر.
  /// القيم غير الـUUID (معرفات نصية أخرى) تبقى كما هي.
  static String? _normalizeUuidValue(Object? value) {
    if (value == null) return null;
    final text = value.toString().trim();
    final compact = text.replaceAll('-', '');
    if (compact.length == 32 &&
        RegExp(r'^[0-9a-fA-F]{32}$').hasMatch(compact)) {
      final lower = compact.toLowerCase();
      return '${lower.substring(0, 8)}-${lower.substring(8, 12)}-'
          '${lower.substring(12, 16)}-${lower.substring(16, 20)}-'
          '${lower.substring(20)}';
    }
    return text;
  }

  static bool _isUuidColumn(String column) {
    final c = column.toLowerCase();
    return c == 'local_uuid' ||
        c.endsWith('_uuid') ||
        c.endsWith('_uuid_cache');
  }

  /// أزواج أعمدة المرآة (canonical في Kotlin/Worker ↔ legacy في Dart)
  /// نظير mirrorAliasedFields في Worker: الكتابة المباشرة إلى D1 كانت
  /// تكتب جانب Dart وحده فيبقى جانب Kotlin قديماً ويفضّله قارئه
  /// (كمية مخزون 5→3 تظهر 5). الآن يُكتب الجانبان بقيمة واحدة.
  static const Map<String, List<(String, String)>> _mirrorPairs =
      <String, List<(String, String)>>{
        'employees': [('employee_id', 'employee_i_d')],
        'inventory_items': [('current_quantity', 'quantity')],
        'inventory_transactions': [('transaction_type', 'movement_type')],
        'blacklist': [
          ('name', 'guest_name'),
          ('phone', 'guest_phone'),
          ('national_id', 'guest_id_number'),
          ('active', 'is_active'),
          ('reported_by', 'added_by'),
        ],
      };

  /// الصف الفعّال للرفع: نسخة مطبّعة الـUUID ومكتملة المرايا وقيم
  /// Worker الافتراضية، مقيدة بأعمدة موجودة فعلاً في D1 ([d1Columns]
  /// فارغة = مخطط غير معروف فلا تُضاف أعمدة جديدة).
  static Map<String, Object?> _effectiveRow(
    String table,
    Map<String, Object?> rawRow,
    Set<String> d1Columns,
  ) {
    final row = Map<String, Object?>.of(rawRow);
    for (final key in row.keys.toList()) {
      if (_isUuidColumn(key) && row[key] != null) {
        row[key] = _normalizeUuidValue(row[key]);
      }
    }
    final lowerTable = table.toLowerCase();
    for (final (canonical, legacy)
        in _mirrorPairs[lowerTable] ?? const <(String, String)>[]) {
      final hasCanonical = row.containsKey(canonical);
      final hasLegacy = row.containsKey(legacy);
      if (!hasCanonical && !hasLegacy) continue;
      // canonical يفوز عند حضوره (نظير Worker)، وإلا legacy يملؤه.
      final value = hasCanonical ? row[canonical] : row[legacy];
      if (d1Columns.contains(canonical)) row[canonical] = value;
      if (d1Columns.contains(legacy)) row[legacy] = value;
    }
    switch (lowerTable) {
      case 'employees':
        if ((row['position'] == null || row['position'] == '') &&
            row.containsKey('position')) {
          row['position'] = 'موظف';
        }
      case 'blacklist':
        final createdIso = row['created_at_iso']?.toString() ?? '';
        if (!row.containsKey('added_date') &&
            d1Columns.contains('added_date') &&
            createdIso.length >= 10) {
          row['added_date'] = createdIso.substring(0, 10);
        }
      case 'salary_withdrawals':
        final raw = row['withdraw_date'];
        if (raw != null) row['withdraw_date'] = _normalizeWithdrawDate(raw);
      case 'booking_price_adjustments':
        if (row.containsKey('adjustment_type') &&
            row['adjustment_type'] == null) {
          row['adjustment_type'] = 0;
        }
        if (row.containsKey('adjustment_mode') &&
            (row['adjustment_mode'] == null || row['adjustment_mode'] == '')) {
          row['adjustment_mode'] = 'per_night';
        }
        if (row['applied_at'] != null) {
          row['applied_at'] = _normalizeAppliedAtSeconds(row['applied_at']);
        }
      case 'price_adjustments':
        if (row.containsKey('hotel_day_key') && row['hotel_day_key'] == null) {
          row['hotel_day_key'] = '';
        }
        if (row.containsKey('adjustment_mode') &&
            (row['adjustment_mode'] == null || row['adjustment_mode'] == '')) {
          row['adjustment_mode'] = 'per_night';
        }
        if (row['applied_at'] != null) {
          row['applied_at'] = _normalizeAppliedAtSeconds(row['applied_at']);
        }
    }
    return row;
  }

  /// withdraw_date بصيغة yyyy-MM-dd (عقد Worker): epoch ثوانٍ/ميلي
  /// يُحوّل بتوقيت عدن، والنص الجاهز يبقى، وغيره يبقى كما هو.
  static Object? _normalizeWithdrawDate(Object? raw) {
    int? epochMs;
    if (raw is num && raw > 0) {
      epochMs = raw >= 1000000000000 ? raw.toInt() : (raw * 1000).toInt();
    } else if (raw is String) {
      final text = raw.trim();
      if (RegExp(r'^\d{4}-\d{2}-\d{2}$').hasMatch(text)) return text;
      if (RegExp(r'^\d{10,13}$').hasMatch(text)) {
        final n = int.parse(text);
        epochMs = n >= 1000000000000 ? n : n * 1000;
      } else if (text.length >= 10 &&
          RegExp(r'^\d{4}-\d{2}-\d{2}').hasMatch(text)) {
        return text.substring(0, 10);
      } else {
        return raw;
      }
    }
    if (epochMs == null) return raw;
    // عدن UTC+3 بلا توقيت صيفي.
    final aden = DateTime.fromMillisecondsSinceEpoch(
      epochMs,
      isUtc: true,
    ).add(const Duration(hours: 3));
    String two(int v) => v.toString().padLeft(2, '0');
    return '${aden.year}-${two(aden.month)}-${two(aden.day)}';
  }

  static Object? _normalizeAppliedAtSeconds(Object? raw) {
    final n = raw is num
        ? raw
        : (raw is String ? num.tryParse(raw.trim()) : null);
    if (n != null && n > 4102444800) return (n / 1000).floor();
    return raw;
  }

  /// رفقاء لا يُشتقون من الصف: (الرفيق، العمود الرقمي، عمود النوع).
  static const Map<String, List<(String, String, String?)>>
  _companionClearSpecs = <String, List<(String, String, String?)>>{
    'cash_transactions': [
      ('reference_uuid', 'reference_id', 'reference_type'),
      ('register_uuid', 'register_id', null),
      ('created_by_uuid', 'created_by', null),
    ],
    'inventory_transactions': [('user_uuid', 'user_id', null)],
  };

  /// الصفوف الموجودة في D1 لهذه الدفعة (لأعمدة الرفقاء فقط) بمفتاح
  /// local_uuid المطبّع. فشل الاستعلام يترك الخريطة فارغة: عندها لا
  /// يُصفَّر رفيق ولا يُكتب — الحفاظ على الموجود أأمن من مسح أعمى.
  Future<Map<String, Map<String, Object?>>> _existingCompanionRows(
    String table,
    List<Map<String, Object?>> chunk,
    Set<String> d1Columns,
  ) async {
    final specs = _companionClearSpecs[table.toLowerCase()];
    if (specs == null || d1Columns.isEmpty) {
      return const <String, Map<String, Object?>>{};
    }
    final wanted = <String>{
      'local_uuid',
      for (final (companion, numeric, typeCol) in specs) ...[
        companion,
        numeric,
        if (typeCol != null) typeCol,
      ],
    }.where(d1Columns.contains).toList();
    if (!wanted.contains('local_uuid')) {
      return const <String, Map<String, Object?>>{};
    }
    final uuids = <String>{
      for (final row in chunk)
        if (_normalizeUuidValue(row['local_uuid']) case final u?
            when u.isNotEmpty)
          u,
    };
    if (uuids.isEmpty) return const <String, Map<String, Object?>>{};
    try {
      final sets = await _query(
        'SELECT ${wanted.map(_quotedIdent).join(',')} '
        'FROM ${_quotedIdent(table)} WHERE "local_uuid" IN '
        '(${uuids.map(_sqlLiteral).join(',')})',
      );
      final rows = sets.isEmpty
          ? const <dynamic>[]
          : (sets.first['results'] as List? ?? const <dynamic>[]);
      return <String, Map<String, Object?>>{
        for (final value in rows)
          if (value is Map)
            _normalizeUuidValue(value['local_uuid']) ?? '': value.map(
              (k, v) => MapEntry(k.toString(), v),
            ),
      };
    } on CloudflareD1Exception {
      return const <String, Map<String, Object?>>{};
    }
  }

  /// تعبيرات SQL لأعمدة الرفقاء المشتقة/المصفّرة لهذا الصف. الاشتقاق
  /// بسلسلة UUID قائمة فقط أو بمعرّف D1 المحلول بالـUUID — لا ربط
  /// برقم محلي خام (مبدأ المالك).
  static Map<String, String> _companionSqlExprs({
    required String table,
    required Map<String, Object?> row,
    required Set<String> d1Columns,
    required Map<String, _D1ForeignKey> fkColumns,
    required Map<String, Map<int, int>> remoteIdsByTable,
    required Map<String, Object?>? existing,
  }) {
    if (d1Columns.isEmpty) return const <String, String>{};
    final exprs = <String, String>{};
    final lowerTable = table.toLowerCase();

    String? remappedParentUuid(String fkColumn, String parentTable) {
      final raw = row[fkColumn];
      if (raw == null) return 'NULL';
      if (raw is! num) return null;
      final remoteId = remoteIdsByTable[parentTable]?[raw.toInt()];
      if (remoteId == null) return null;
      return '(SELECT "local_uuid" FROM ${_quotedIdent(parentTable)} '
          'WHERE "id" = $remoteId)';
    }

    if (lowerTable == 'payments' &&
        d1Columns.contains('cash_transaction_uuid')) {
      final expr = remappedParentUuid(
        'cash_transaction_local_id',
        'cash_transactions',
      );
      if (expr != null) exprs['cash_transaction_uuid'] = expr;
    }
    if (lowerTable == 'payments' &&
        d1Columns.contains('received_by_user_uuid')) {
      final cloudId = row['received_by_cloud_id']?.toString().trim() ?? '';
      exprs['received_by_user_uuid'] = cloudId.isEmpty
          ? 'NULL'
          : 'CASE WHEN EXISTS (SELECT 1 FROM "app_users" '
                'WHERE "local_uuid" = ${_sqlLiteral(_normalizeUuidValue(cloudId))}) '
                'THEN ${_sqlLiteral(_normalizeUuidValue(cloudId))} '
                'ELSE NULL END';
    }
    if (lowerTable == 'expenses' &&
        d1Columns.contains('cash_transaction_uuid')) {
      final flowUuid = row['cash_flow_uuid']?.toString().trim() ?? '';
      if (flowUuid.isNotEmpty) {
        exprs['cash_transaction_uuid'] = _sqlLiteral(
          _normalizeUuidValue(flowUuid),
        );
      } else {
        final expr = remappedParentUuid(
          'cash_transaction_id',
          'cash_transactions',
        );
        if (expr != null) exprs['cash_transaction_uuid'] = expr;
      }
    }
    if (lowerTable == 'expenses' &&
        d1Columns.contains('employee_link_cleared')) {
      final employeeUuid = row['employee_uuid']?.toString().trim() ?? '';
      // نظير عقد Worker: رابط قائم = 0، ولا رابط = فكّ صريح 1 حتى لا
      // يُحيي سحبٌ لاحق رابطاً فكّه Dart وبقي علمه القديم صفراً.
      exprs['employee_link_cleared'] = employeeUuid.isNotEmpty ? '0' : '1';
    }
    // تصفير رفيق تغيّر رابطه الرقمي ولا سلسلة UUID لاشتقاق الجديد.
    if (existing != null) {
      for (final (companion, numeric, typeCol)
          in _companionClearSpecs[lowerTable] ??
              const <(String, String, String?)>[]) {
        if (!d1Columns.contains(companion)) continue;
        final incomingNumeric = row[numeric];
        final existingNumeric = existing[numeric];
        bool sameNum(Object? a, Object? b) =>
            (a == null && b == null) ||
            (a is num && b is num && a.toInt() == b.toInt());
        final typeChanged =
            typeCol != null &&
            (row[typeCol]?.toString() ?? '') !=
                (existing[typeCol]?.toString() ?? '');
        if (typeChanged || !sameNum(incomingNumeric, existingNumeric)) {
          exprs[companion] = 'NULL';
        }
      }
    }
    return exprs;
  }

  /// مرشح «التغييرات فقط» لعلامة الماء: updated_at وcreated_at
  /// وlast_modified كلها مطبّعة للثواني (طابع ميلي كان يخرج من النافذة
  /// نهائياً لأن شرطه <= قطع بالثواني لا يتحقق أبداً، وتغيّر
  /// last_modified وحده كان غير مرئي). يعيد WHERE ومتغيراته بالترتيب.
  static ({String where, List<int> variables}) changesOnlyFilter({
    required Set<String> columns,
    required int watermark,
    required int cutoff,
  }) {
    final clauses = <String>[];
    final variables = <int>[];
    for (final column in const ['updated_at', 'created_at', 'last_modified']) {
      if (!columns.contains(column)) continue;
      final seconds =
          '(CASE WHEN CAST("$column" AS INTEGER) > 2000000000 '
          'THEN CAST("$column" AS INTEGER) / 1000 '
          'ELSE CAST("$column" AS INTEGER) END)';
      clauses.add('($seconds > ? AND $seconds <= ?)');
      variables.addAll([watermark, cutoff]);
    }
    return (
      where: clauses.isEmpty ? '(0)' : '(${clauses.join(' OR ')})',
      variables: variables,
    );
  }

  /// علامة الماء التالية بعد رفع ناجح حتى [cutoff]: ثانية القطع نفسها
  /// تُعاد مسحها في الرفع التالي (تعديل وقع فيها بعد قراءة الدفعة كان
  /// يخرج نهائياً لأن علامته = القطع وشرطه > العلامة). الإعادة آمنة:
  /// الكتابة محروسة بالحداثة والهوية.
  static int nextWatermark(int cutoff) => cutoff > 0 ? cutoff - 1 : 0;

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

  /// إعادة صياغة CREATE → CREATE ... IF NOT EXISTS (للجداول والفهارس).
  static String? _toIfNotExists(String ddl) {
    final m = RegExp(
      r'^\s*CREATE\s+(TABLE|UNIQUE\s+INDEX|INDEX|VIEW|TRIGGER)\s+(IF\s+NOT\s+EXISTS\s+)?',
      caseSensitive: false,
    ).firstMatch(ddl);
    if (m == null) return null; // DDL غير مدعوم — تجاهل بأمان
    if (m.group(2) != null) return ddl.trim();
    return 'CREATE ${m.group(1)!} IF NOT EXISTS ${ddl.substring(m.end)}'.trim();
  }
}

// ══════════════════════════════════════════════════════════════════
//  النماذج
// ══════════════════════════════════════════════════════════════════

/// نطاق طوابع updated_at محجوز من sync_clock لهذا الرفع: كل صف يستهلك
/// طابعاً واحداً متزايداً، و[serverNow] وقت الخادم لحظة الحجز سقفاً
/// لقصّ طوابع الجهاز. [floor] أحدث طابع موجود سليم في الجداول المحددة.
class _SyncStampPool {
  int floor = 0;
  int serverNow = 0;
  int nextStamp = 0;
  int endStamp = -1;
  bool fallback = false;

  int get available => endStamp >= nextStamp ? endStamp - nextStamp + 1 : 0;

  int next() => nextStamp++;
}

class _D1ForeignKey {
  const _D1ForeignKey({required this.parentTable, required this.parentColumn});

  final String parentTable;
  final String parentColumn;
}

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

/// إحصاء جدول واحد في الرفع: المعالج = المطبق + المتجاوز.
/// المتجاوز صف أُرسل ولم يطبّقه D1 (حارس حداثة/DO NOTHING/FK غير
/// قابل للمطابقة/نتيجة غير معروفة) — لا يجوز تقديم علامة ماء الجدول
/// فوقه وإلا خرج من نافذة «التغييرات فقط» نهائياً.
class CloudflareD1TableUploadStats {
  const CloudflareD1TableUploadStats({
    required this.table,
    required this.processed,
    required this.applied,
    required this.skipped,
    this.unknown = 0,
  });

  final String table;
  final int processed;
  final int applied;
  final int skipped;

  /// صفوف بلا meta.changes في الرد: نتيجتها غير مؤكدة فلا تتقدم
  /// علامة الماء فوقها وإن حُسبت ضمن المرفوع تاريخياً.
  final int unknown;

  /// آمن لتقديم علامة الماء: كل صف عولج طُبّق فعلاً ومؤكداً.
  bool get watermarkSafe =>
      skipped == 0 && unknown == 0 && applied == processed;
}

class CloudflareD1UploadResult {
  const CloudflareD1UploadResult({
    required this.ok,
    required this.cancelled,
    required this.tablesDone,
    required this.rowsUploaded,
    this.rowsProcessed = 0,
    this.rowsSkipped = 0,
    this.tableStats = const <String, CloudflareD1TableUploadStats>{},
    required this.apiCalls,
    required this.errors,
    required this.warnings,
    required this.elapsed,
  });

  final bool ok;
  final bool cancelled;
  final int tablesDone;

  /// الصفوف المطبقة فعلاً في D1 (changes>0) لا المرسلة.
  final int rowsUploaded;
  final int rowsProcessed;
  final int rowsSkipped;
  final Map<String, CloudflareD1TableUploadStats> tableStats;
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
    this.createSqlList = const [],
    required this.readChunk,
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
  static const _watermarkPrefix = 'cf_d1_table_watermark_v1_';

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

  static String _watermarkKey(CloudflareD1Config config, String table) {
    final scope = '${config.accountId.trim()}_${config.databaseId.trim()}';
    final safeTable = table.replaceAll(RegExp(r'[^A-Za-z0-9_.-]'), '_');
    return '$_watermarkPrefix${scope}_$safeTable';
  }

  static Future<int> tableWatermark(
    CloudflareD1Config config,
    String table,
  ) async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getInt(_watermarkKey(config, table)) ?? 0;
  }

  static Future<void> saveTableWatermark(
    CloudflareD1Config config,
    String table,
    int epochSeconds,
  ) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(_watermarkKey(config, table), epochSeconds);
  }
}
