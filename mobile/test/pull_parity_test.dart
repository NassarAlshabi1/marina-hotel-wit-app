// pull_parity_test.dart — مطابقة سحب Dart مع Kotlin على المدير الحقيقي:
// بوابة outbox، عزل أدوار، عقد صفحة صارم، حجر فشل التطبيق، LWW،
// حذفيات، افتراضيات غائبة، 401 داخل السحب، شفاء قبل الصفحات، صفحات.

import 'dart:convert';

import 'package:drift/drift.dart' show Variable;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:marina_hotel_mobile/services/cloudflare_sync_manager.dart';
import 'package:marina_hotel_mobile/services/daos/outbox_dao.dart';
import 'package:marina_hotel_mobile/services/local_db.dart';
import 'package:marina_hotel_mobile/services/sync_enums.dart';
import 'package:shared_preferences/shared_preferences.dart';

Map<String, dynamic> _room(
  String uuid, {
  int lm = 1700000100,
  int version = 1,
  double price = 100,
  String vc = '{}',
  int? deletedAt,
}) => {
  '_entity': 'rooms',
  'local_uuid': uuid,
  'room_number': 'RN-$uuid',
  'type': 'double',
  'price': price,
  'status': 'available',
  'cleaning_status': 'clean',
  'requires_maintenance': 0,
  'created_at': lm,
  'updated_at': lm,
  'last_modified': lm,
  'created_at_epoch': 0,
  'last_modified_epoch': 0,
  'version': version,
  'origin': 'local',
  'vector_clock': vc,
  'device_id': 'other-device',
  if (deletedAt != null) 'deleted_at': deletedAt,
};

Map<String, dynamic> _page(
  List<Map<String, dynamic>> changes, {
  int cursor = 1700000100,
  bool hasMore = false,
  List<dynamic> errors = const [],
  bool repairPending = false,
}) => {
  'changes': changes,
  'cursor': '$cursor',
  'has_more': hasMore,
  'errors': errors,
  if (repairPending) 'repair_pending': true,
};

class _Client extends http.BaseClient {
  _Client(this.pages, {this.unauthorizedFirstGet = false});

  final List<Map<String, dynamic>> pages;
  final bool unauthorizedFirstGet;
  final List<Uri> getUris = [];
  int _served = 0;
  int loginCalls = 0;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    http.StreamedResponse respond(int code, Object body) =>
        http.StreamedResponse(
          Stream.value(utf8.encode(jsonEncode(body))),
          code,
          headers: {'content-type': 'application/json'},
        );
    if (request.method == 'POST') {
      loginCalls++;
      return respond(200, {
        'token': 'fresh-token',
        'user': {'role': 'manager'},
      });
    }
    getUris.add(request.url);
    if (unauthorizedFirstGet && getUris.length == 1) {
      return respond(401, {'error': 'expired'});
    }
    if (_served >= pages.length) {
      throw StateError('pages exhausted: ${request.url}');
    }
    return respond(200, pages[_served++]);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AppDatabase db;

  setUp(() {
    db = AppDatabase.forTesting(NativeDatabase.memory());
  });

  tearDown(() async {
    await db.close();
  });

  Future<CloudflareSyncManager> makeManager(
    http.Client client, {
    Map<String, Object> prefsInit = const {},
    bool fullSyncCompleted = false,
    int lastPullCursor = 0,
    String token = 'test-token',
  }) async {
    SharedPreferences.setMockInitialValues(<String, Object>{
      'cloudflare_sync_local_override': true,
      'cf_device_id': 'parity-device',
      'cf_tombstone_sweep_v1_done': true,
      if (fullSyncCompleted) 'cf_full_sync_completed': true,
      ...prefsInit,
    });
    final manager = CloudflareSyncManager();
    manager.reset();
    manager.configureForTesting(
      database: db,
      httpClient: client,
      token: token,
      deviceId: 'parity-device',
      fullSyncCompleted: fullSyncCompleted,
      lastPullCursor: lastPullCursor,
    );
    return manager;
  }

  Future<Object?> pref(String key) async =>
      (await SharedPreferences.getInstance()).get(key);

  Future<Map<String, dynamic>?> roomRow(String uuid) async {
    final row = await db
        .customSelect(
          'SELECT * FROM rooms WHERE local_uuid = ?',
          variables: [Variable<String>(uuid)],
        )
        .getSingleOrNull();
    return row?.data;
  }

  test('بوابة outbox تحجب السحب والكامل دون تصفير المؤشر', () async {
    final client = _Client([
      _page([_room('uuid-a')]),
    ]);
    final manager = await makeManager(
      client,
      fullSyncCompleted: true,
      lastPullCursor: 1700000000,
      prefsInit: {'cf_last_pull_cursor': 1700000000},
    );
    await OutboxDao(db).merge(
      entity: 'rooms',
      op: 'update',
      localUuid: 'uuid-pending',
      payload: _room('uuid-pending'),
      clientTs: 1700000099,
    );

    final delta = await manager.sync(push: false, deltaOnly: true);
    expect(delta.isSuccess, isFalse);
    expect(await roomRow('uuid-a'), isNull);
    expect(client.getUris, isEmpty);

    final full = await manager.fullSync();
    expect(full.status, SyncStatus.failed);
    expect(await pref('cf_last_pull_cursor'), 1700000000);
  });

  test('توسع دور مقيد إلى مدير يصفر المؤشر لreplay كامل', () async {
    String b64(Object v) =>
        base64Url.encode(utf8.encode(jsonEncode(v))).replaceAll('=', '');
    final jwt =
        '${b64({'alg': 'none'})}.${b64({
          'role': 'manager',
          'exp': 4102444800,
        })}.x';
    final manager = await makeManager(
      _Client([]),
      token: jwt,
      fullSyncCompleted: true,
      lastPullCursor: 1700000000,
      prefsInit: {
        'cf_pull_role_scope': 'restricted',
        'cf_last_pull_cursor': 1700000000,
        'cf_full_sync_completed': true,
      },
    );
    await manager.initialize(database: db);
    expect(await pref('cf_last_pull_cursor'), 0);
    expect(await pref('cf_full_sync_completed'), isNull);
    expect(await pref('cf_pull_role_scope'), 'privileged');
  });

  test('عقد صارم: غياب has_more وأخطاء جداول لا تطبق الصفحة', () async {
    final manager = await makeManager(
      _Client([
        {
          'changes': [_room('uuid-a')],
          'cursor': '1700000100',
        },
      ]),
    );
    expect((await manager.sync(push: false)).isSuccess, isFalse);
    expect(await roomRow('uuid-a'), isNull);

    final manager2 = await makeManager(
      _Client([
        _page(
          [_room('uuid-b')],
          errors: [
            {'entity': 'rooms', 'error': 'boom'},
          ],
        ),
      ]),
    );
    expect((await manager2.sync(push: false)).isSuccess, isFalse);
    expect(await roomRow('uuid-b'), isNull);
    expect(await pref('cf_last_pull_cursor'), isNull);
  });

  test('repair_pending يعيد قراءة المؤشر ثم يكمل', () async {
    final client = _Client([
      _page([], cursor: 1700000000, hasMore: true, repairPending: true),
      _page([_room('uuid-a')]),
    ]);
    final manager = await makeManager(
      client,
      fullSyncCompleted: true,
      lastPullCursor: 1700000000,
    );
    final result = await manager.sync(push: false, deltaOnly: true);
    expect(result.isSuccess, isTrue);
    expect(await roomRow('uuid-a'), isNotNull);
    expect(client.getUris.length, 2);
    expect(client.getUris.first.queryParameters['limit'], '250');
  });

  test('فشل تطبيق وكيان مجهول يعزلان حجرا والمؤشر يتقدم', () async {
    final manager = await makeManager(
      _Client([
        _page([
          {'_entity': 'no_such_entity', 'local_uuid': 'uuid-x', 'a': 1},
          {'_entity': 'rooms', 'room_number': 'no-uuid'},
          _room('uuid-ok'),
        ]),
      ]),
    );
    final result = await manager.sync(push: false);
    expect(result.isSuccess, isTrue);
    expect(await roomRow('uuid-ok'), isNotNull);
    expect(await pref('cf_last_pull_cursor'), 1700000100);
    final quarantined = await pref('cf_pull_quarantined_records');
    expect(quarantined.toString(), contains('no_such_entity'));
    expect(quarantined.toString(), contains('hash:'));
  });

  test('LWW: تعادل كامل للمحلي وversion أعلى يفوز وتعارض يسجل', () async {
    final manager = await makeManager(_Client([]));
    await manager.applyPulledRecords([
      (entity: 'rooms', record: _room('uuid-a')..remove('_entity')),
    ]);
    // تعادل last_modified وversion وساعة: المحلي يبقى.
    await manager.applyPulledRecords([
      (entity: 'rooms', record: _room('uuid-a', price: 200)..remove('_entity')),
    ]);
    expect((await roomRow('uuid-a'))?['price'], 100);
    // version أعلى عند التعادل: الوارد يفوز صفا كاملا.
    await manager.applyPulledRecords([
      (
        entity: 'rooms',
        record: _room('uuid-a', price: 300, version: 2)..remove('_entity'),
      ),
    ]);
    expect((await roomRow('uuid-a'))?['price'], 300);
    // تزامن ساعتين مع فرق جوهري: تعارض last_write_wins مسجل.
    await manager.applyPulledRecords([
      (
        entity: 'rooms',
        record: _room(
          'uuid-a',
          price: 400,
          lm: 1700000200,
          version: 3,
          vc: '{"b":1}',
        )..remove('_entity'),
      ),
    ]);
    await manager.applyPulledRecords([
      (
        entity: 'rooms',
        record: _room(
          'uuid-a',
          price: 500,
          lm: 1700000300,
          version: 4,
          vc: '{"a":1}',
        )..remove('_entity'),
      ),
    ]);
    final conflicts = await db
        .customSelect(
          "SELECT resolution FROM sync_conflicts WHERE uuid = 'uuid-a'",
        )
        .get();
    expect(
      conflicts.map((r) => r.data['resolution']),
      contains('last_write_wins'),
    );
    expect((await roomRow('uuid-a'))?['price'], 500);
  });

  test('حذفية أقدم ترفض بتعارض ولا تمس outbox وصفر غياب', () async {
    final manager = await makeManager(_Client([]));
    await manager.applyPulledRecords([
      (
        entity: 'rooms',
        record: _room('uuid-a', lm: 1700000500, version: 5)..remove('_entity'),
      ),
      (
        entity: 'rooms',
        record: _room('uuid-zero', deletedAt: 0)..remove('_entity'),
      ),
    ]);
    expect((await roomRow('uuid-zero'))?['deleted_at'], isNull);

    await OutboxDao(db).merge(
      entity: 'rooms',
      op: 'update',
      localUuid: 'uuid-a',
      payload: _room('uuid-a'),
      clientTs: 1700000501,
    );
    await manager.applyPulledRecords([
      (
        entity: 'rooms',
        record: _room(
          'uuid-a',
          lm: 1700000400,
          version: 5,
          deletedAt: 1700000400,
        )..remove('_entity'),
      ),
    ]);
    expect((await roomRow('uuid-a'))?['deleted_at'], isNull);
    final outbox = await db
        .customSelect("SELECT op FROM outbox WHERE local_uuid = 'uuid-a'")
        .get();
    expect(outbox.single.data['op'], 'update');
    final conflicts = await db
        .customSelect(
          "SELECT resolution FROM sync_conflicts WHERE uuid = 'uuid-a'",
        )
        .get();
    expect(
      conflicts.map((r) => r.data['resolution']),
      contains('stale_tombstone_rejected'),
    );
  });

  test('حقول غائبة افتراضية عند الإدراج', () async {
    final manager = await makeManager(_Client([]));
    final report = await manager.applyPulledRecords([
      (
        entity: 'rooms',
        record: {'local_uuid': 'uuid-min', 'room_number': '101'},
      ),
    ]);
    expect(report.errors, isEmpty);
    final row = await roomRow('uuid-min');
    expect(row, isNotNull);
    expect(row?['version'], 1);
    expect(row?['vector_clock'], '{}');
  });

  test('401 داخل السحب يعيد الدخول مرة ويكمل الصفحة', () async {
    final client = _Client(
      [
        _page([_room('uuid-a')]),
      ],
      unauthorizedFirstGet: true,
    );
    final manager = await makeManager(client);
    final result = await manager.sync(push: false);
    expect(result.isSuccess, isTrue);
    expect(client.loginCalls, 1);
    expect(await roomRow('uuid-a'), isNotNull);
    // سحب كامل: صفحة 500.
    expect(client.getUris.last.queryParameters['limit'], '500');
  });

  test('شفاء الحجر قبل الصفحات من الحمولة', () async {
    final quarantined = jsonEncode({
      'rooms/uuid-heal': {
        'entity': 'rooms',
        'local_uuid': 'uuid-heal',
        'first_seen': 1700000000,
        'record': _room('uuid-heal')..remove('_entity'),
      },
    });
    final manager = await makeManager(
      _Client([_page([], cursor: 1700000200)]),
      fullSyncCompleted: true,
      lastPullCursor: 1700000100,
      prefsInit: {'cf_pull_quarantined_records': quarantined},
    );
    // استعادة الحجر تحدث في initialize؛ هنا نحقنه عبر دورة دخول.
    await manager.initialize(database: db, forceRetry: true);
    final result = await manager.sync(push: false, deltaOnly: true);
    expect(result.isSuccess, isTrue);
    expect(await roomRow('uuid-heal'), isNotNull);
  });
}
