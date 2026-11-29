// ═══════════════════════════════════════════════════════════════
//  cloudflare_sdk_compat.dart
//  بدائل متوافقة لأسطح Appwrite Dart SDK مستندة إلى Cloudflare.
//
//  يوفّر هذا الملف نفس واجهات الأنواع التي كان الكود يستوردها من
//  `package:appwrite` (Document / AppwriteException / Query / Client /
//  Databases) لكن بتسميات Cloudflare وبطبقة نقل HTTP تخاطب الـ
//  Cloudflare Worker مباشرة:
//    - CloudflareDocument      ← models.Document
//    - CloudflareDocumentList  ← models.DocumentList
//    - CloudflareException     ← AppwriteException
//    - CloudflareQuery         ← Query (بنّاؤو الاستعلامات)
//    - CloudflareClient        ← Client
//    - CloudflareDatabases     ← Databases
//
//  صُمّمت التواقيع (الوسائط المسماة وترتيب الوسائط الموضعية) لتطابق
//  ما يستخدمه الكود المنقول حرفياً، فلا يتغير سلوك منطق الأعمال.
// ═══════════════════════════════════════════════════════════════

import 'dart:convert';

import 'package:http/http.dart' as http;

/// استثناء مكافئ لـ AppwriteException — نفس الوسائط الموضعية:
/// `CloudflareException(message, code, type)`.
class CloudflareException implements Exception {
  CloudflareException([this.message, this.code, this.type]);
  String? message;
  int? code;
  String? type;

  @override
  String toString() {
    final msg = message ?? 'Cloudflare error';
    if (code != null && type != null) {
      return 'CloudflareException: $msg, $code ($type)';
    }
    if (code != null) return 'CloudflareException: $msg, $code';
    return 'CloudflareException: $msg';
  }

  /// هل الخطأ "غير موجود" (404 أو أنماط document_not_found)؟
  bool get isNotFound =>
      code == 404 ||
      (type == 'document_not_found') ||
      ((message ?? '').contains('could not be found'));

  /// هل الخطأ تعارض كتابة (409 / document_already_exists)؟
  bool get isConflict =>
      code == 409 || type == 'document_already_exists' || type == 'conflict';
}

/// مستند مكافئ لـ models.Document — يحمل نفس الحقول المسبوقة بـ $
/// (بما فيها $sequence) وخريطة البيانات `data`.
class CloudflareDocument {
  CloudflareDocument({
    required this.$id,
    required this.$collectionId,
    required this.$databaseId,
    required this.$createdAt,
    required this.$updatedAt,
    required this.data,
    this.$sequence = 0,
    this.$permissions = const <String>[],
  });

  /// بناء مستند من خريطة JSON قادمة من الـ Worker — يُفصل حقول
  /// النظام ($) عن بيانات المستند.
  factory CloudflareDocument.fromMap(Map<String, dynamic> map) {
    final systemKeys = <String>{
      r'$id',
      r'$sequence',
      r'$collectionId',
      r'$databaseId',
      r'$createdAt',
      r'$updatedAt',
      r'$permissions',
    };
    final docData = <String, dynamic>{};
    for (final entry in map.entries) {
      if (!systemKeys.contains(entry.key)) {
        docData[entry.key] = entry.value;
      }
    }
    return CloudflareDocument(
      $id: map[r'$id']?.toString() ?? '',
      $sequence: (map[r'$sequence'] as num?)?.toInt() ?? 0,
      $collectionId: map[r'$collectionId']?.toString() ?? '',
      $databaseId: map[r'$databaseId']?.toString() ?? '',
      $createdAt: map[r'$createdAt']?.toString() ?? '',
      $updatedAt: map[r'$updatedAt']?.toString() ?? '',
      $permissions: ((map[r'$permissions'] as List?) ?? const [])
          .map((e) => e.toString())
          .toList(),
      data: docData,
    );
  }
  final String $id;
  final int $sequence;
  final String $collectionId;
  final String $databaseId;
  final String $createdAt;
  final String $updatedAt;
  final List<String> $permissions;
  final Map<String, dynamic> data;

  /// تمثيل JSON كامل (حقول النظام + البيانات) — الشكل الذي يُرسل
  /// ويُستقبل عبر REST الخاص بالـ Worker.
  Map<String, dynamic> toMap() => <String, dynamic>{
    r'$id': $id,
    r'$sequence': $sequence,
    r'$collectionId': $collectionId,
    r'$databaseId': $databaseId,
    r'$createdAt': $createdAt,
    r'$updatedAt': $updatedAt,
    r'$permissions': $permissions,
    ...data,
  };

  @override
  String toString() => 'CloudflareDocument(${$id})';
}

/// قائمة مستندات مكافئة لـ models.DocumentList.
class CloudflareDocumentList {
  CloudflareDocumentList({required this.total, required this.documents});
  final int total;
  final List<CloudflareDocument> documents;
}

/// بنّاؤو استعلامات مكافئون لـ Query في Appwrite SDK — ينتجون نفس
/// ترميز JSON للاستعلامات (method/attribute/values) الذي تفهمه طبقة
/// الخادم، فتظل دلالات التصفية/الترتيب/الترقيم المؤشّري كما هي.
class CloudflareQuery {
  CloudflareQuery._();

  static String _build(
    String method, {
    String? attribute,
    List<Object?>? values,
  }) {
    final q = <String, dynamic>{'method': method};
    if (attribute != null) q['attribute'] = attribute;
    if (values != null) q['values'] = values;
    return jsonEncode(q);
  }

  static String equal(String attribute, Object value) =>
      _build('equal', attribute: attribute, values: [value]);

  static String notEqual(String attribute, Object value) =>
      _build('notEqual', attribute: attribute, values: [value]);

  static String lessThan(String attribute, Object value) =>
      _build('lessThan', attribute: attribute, values: [value]);

  static String lessThanEqual(String attribute, Object value) =>
      _build('lessThanEqual', attribute: attribute, values: [value]);

  static String greaterThan(String attribute, Object value) =>
      _build('greaterThan', attribute: attribute, values: [value]);

  static String greaterThanEqual(String attribute, Object value) =>
      _build('greaterThanEqual', attribute: attribute, values: [value]);

  static String search(String attribute, String value) =>
      _build('search', attribute: attribute, values: [value]);

  static String isNull(String attribute) =>
      _build('isNull', attribute: attribute);

  static String isNotNull(String attribute) =>
      _build('isNotNull', attribute: attribute);

  static String between(
    String attribute,
    Object start,
    Object end,
  ) => _build('between', attribute: attribute, values: [start, end]);

  static String startsWith(String attribute, String value) =>
      _build('startsWith', attribute: attribute, values: [value]);

  static String endsWith(String attribute, String value) =>
      _build('endsWith', attribute: attribute, values: [value]);

  static String orderDesc(String attribute) =>
      _build('orderDesc', attribute: attribute);

  static String orderAsc(String attribute) =>
      _build('orderAsc', attribute: attribute);

  static String limit(int limit) => _build('limit', values: [limit]);

  static String offset(int offset) => _build('offset', values: [offset]);

  static String cursorAfter(String documentId) =>
      _build('cursorAfter', values: [documentId]);

  static String select(List<String> attributes) =>
      _build('select', values: [attributes]);

  static String or(List<String> queries) {
    // ✅ (مطابقة بيانات المزامنة 2026-11-29) عقد سلك Appwrite
    // الحقيقي (Query.or في SDK dart الرسمي) يستخدم
    // 'values' كمفتاح الحاوية — لا 'queries'. المتوافق
    // يحاكي نفس العقد فيجب أن يطابقه حرفياً
    // (فرع الأداء نجح بهذا الشكل ضد الـ SDK الحقيقي).
    return jsonEncode({
      'method': 'or',
      'values': queries.map(jsonDecode).toList(),
    });
  }

  static String and(List<String> queries) {
    return jsonEncode({
      'method': 'and',
      'queries': queries.map(jsonDecode).toList(),
    });
  }
}

/// عميل HTTP مكافئ لـ Client في Appwrite SDK — يحمل إعدادات الاتصال
/// (endPoint/config/headers) ويوقّع طلبات REST نحو الـ Worker.
class CloudflareClient {
  final Map<String, String> config = <String, String>{};
  final Map<String, String> headers = <String, String>{};
  String _endPoint = 'https://cloudflareworkers.dev';
  Duration timeout = const Duration(seconds: 30);

  /// نقطة النهاية الفعّالة (عنوان الـ Cloudflare Worker).
  String get endPoint => _endPoint;

  CloudflareClient setEndpoint(String endpoint) {
    _endPoint = endpoint;
    return this;
  }

  CloudflareClient setProject(String projectId) {
    config['project'] = projectId;
    return this;
  }

  CloudflareClient setSelfSigned({bool status = true}) {
    // التوافق فقط — الـ Worker يعمل بشهادة صالحة دائماً.
    return this;
  }

  CloudflareClient setLocale(String locale) {
    config['locale'] = locale;
    return this;
  }

  CloudflareClient addHeader(String key, String value) {
    headers[key] = value;
    return this;
  }

  /// مفتاح مطوّر — يُرسل بنفس ترويسة المفتاح القياسية.
  CloudflareClient setDevKey(String devKey) =>
      addHeader('X-Cloudflare-Key', devKey);

  Map<String, String> get effectiveHeaders => <String, String>{
    'Content-Type': 'application/json',
    ...headers,
  };
}

/// طبقة قواعد البيانات المكافئة لـ Databases في Appwrite SDK —
/// عمليات CRUD على المستندات عبر REST الخاص بالـ Worker:
///   GET    /api/documents
///   GET    /api/documents/{documentId}
///   POST   /api/documents
///   PATCH  /api/documents/{documentId}
///   DELETE /api/documents/{documentId}
class CloudflareDatabases {
  CloudflareDatabases(this.client);
  final CloudflareClient client;

  http.Client get _http => http.Client();

  Uri _uri(String path, [Map<String, String>? query]) =>
      Uri.parse('${client.endPoint}$path').replace(
        queryParameters: query == null || query.isEmpty ? null : query,
      );

  Never _throwForStatus(http.Response res) {
    String? type;
    var message = res.body;
    try {
      final decoded = jsonDecode(res.body);
      if (decoded is Map<String, dynamic>) {
        message = (decoded['message'] ?? decoded['error'] ?? res.body)
            .toString();
        type = decoded['type']?.toString();
      }
    } catch (_) {
      // النص الخام يكفي
    }
    if (res.statusCode == 404) {
      type ??= 'document_not_found';
    } else if (res.statusCode == 409) {
      type ??= 'document_already_exists';
    } else if (res.statusCode == 429) {
      type ??= 'rate_limit';
    }
    throw CloudflareException(
      message.isEmpty ? 'HTTP ${res.statusCode}' : message,
      res.statusCode,
      type,
    );
  }

  /// سرد المستندات مع الاستعلامات (تصفية/ترتيب/ترقيم مؤشّري).
  Future<CloudflareDocumentList> listDocuments({
    required String databaseId,
    required String collectionId,
    List<String>? queries,
  }) async {
    final res = await _http.get(
      _uri('/api/documents', <String, String>{
        'databaseId': databaseId,
        'collectionId': collectionId,
        if (queries != null && queries.isNotEmpty)
          'queries': jsonEncode(queries),
      }),
      headers: client.effectiveHeaders,
    );
    if (res.statusCode != 200) _throwForStatus(res);
    final decoded = jsonDecode(res.body);
    final docs = (decoded is Map<String, dynamic>)
        ? (decoded['documents'] as List? ?? const [])
        : (decoded as List? ?? const []);
    return CloudflareDocumentList(
      total: (decoded is Map<String, dynamic>)
          ? ((decoded['total'] as num?)?.toInt() ?? docs.length)
          : docs.length,
      documents: docs
          .map(
            (d) => CloudflareDocument.fromMap(
              Map<String, dynamic>.from(d as Map),
            ),
          )
          .toList(),
    );
  }

  /// جلب مستند واحد بمعرّفه.
  Future<CloudflareDocument> getDocument({
    required String databaseId,
    required String collectionId,
    required String documentId,
  }) async {
    final res = await _http.get(
      _uri('/api/documents/$documentId', <String, String>{
        'databaseId': databaseId,
        'collectionId': collectionId,
      }),
      headers: client.effectiveHeaders,
    );
    if (res.statusCode != 200) _throwForStatus(res);
    return CloudflareDocument.fromMap(
      Map<String, dynamic>.from(jsonDecode(res.body) as Map),
    );
  }

  /// إنشاء مستند (documentId اختياري — الخادم يولّده عند الغياب).
  Future<CloudflareDocument> createDocument({
    required String databaseId,
    required String collectionId,
    required Map<String, dynamic> data,
    String? documentId,
    List<String>? permissions,
  }) async {
    final res = await _http.post(
      _uri('/api/documents'),
      headers: client.effectiveHeaders,
      body: jsonEncode(<String, dynamic>{
        'databaseId': databaseId,
        'collectionId': collectionId,
        'documentId': documentId,
        'data': data,
        'permissions': permissions,
      }),
    );
    if (res.statusCode != 201 && res.statusCode != 200) _throwForStatus(res);
    return CloudflareDocument.fromMap(
      Map<String, dynamic>.from(jsonDecode(res.body) as Map),
    );
  }

  /// تحديث مستند موجود.
  Future<CloudflareDocument> updateDocument({
    required String databaseId,
    required String collectionId,
    required String documentId,
    required Map<String, dynamic> data,
    List<String>? permissions,
  }) async {
    final res = await _http.patch(
      _uri('/api/documents/$documentId'),
      headers: client.effectiveHeaders,
      body: jsonEncode(<String, dynamic>{
        'databaseId': databaseId,
        'collectionId': collectionId,
        'data': data,
        'permissions': permissions,
      }),
    );
    if (res.statusCode != 200) _throwForStatus(res);
    return CloudflareDocument.fromMap(
      Map<String, dynamic>.from(jsonDecode(res.body) as Map),
    );
  }

  /// حذف مستند.
  Future<void> deleteDocument({
    required String databaseId,
    required String collectionId,
    required String documentId,
  }) async {
    final res = await _http.delete(
      _uri('/api/documents/$documentId', <String, String>{
        'databaseId': databaseId,
        'collectionId': collectionId,
      }),
      headers: client.effectiveHeaders,
    );
    if (res.statusCode != 200 && res.statusCode != 204) _throwForStatus(res);
  }
}

/// ✅ حساب المستخدم — مكافئ Appwrite\Account لمسار Cloudflare.
/// مسار Cloudflare يدير التفضيلات عبر Worker؛ التحديث المحلي no-op.
class Account {
  // المُنشئ يقبل العميل لتوافق عقد Appwrite — المسار المحلي لا يستخدمه.
  Account(CloudflareClient _);

  Future<void> updatePrefs({required Map<String, dynamic> prefs}) async {
    // prefs mirror handled server-side on the Cloudflare path.
  }
}

/// رسالة Realtime واردة — مرآة شكل Appwrite\RealtimeMessage.
class RealtimeMessage {
  RealtimeMessage({this.events = const <String>[], this.payload = const {}});
  final List<String> events;
  final Map<String, dynamic> payload;
}

/// اشتراك Realtime — قناة فارغة على مسار Cloudflare (FCM هو مسار التسليم).
class RealtimeSubscription {
  RealtimeSubscription(this.stream);
  final Stream<dynamic> stream;
  Future<void> close() async {}
}

/// ✅ Realtime — مكافئ Appwrite\Realtime؛ قناة Cloudflare الفعلية في
/// cloudflare_realtime_sync.dart (WebSocket على SyncLockDO). هذا الغلاف
/// يحافظ على توافق شاشاتMessaging التي بُنيت على عقد Appwrite.
class Realtime {
  // المُنشئ يقبل العميل لتوافق عقد Appwrite — القناة الفعلية في ملف آخر.
  Realtime(CloudflareClient _);

  RealtimeSubscription subscribe(List<String> channels) =>
      RealtimeSubscription(const Stream<dynamic>.empty());
}
