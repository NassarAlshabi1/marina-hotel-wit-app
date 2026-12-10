import 'dart:convert';

import 'package:drift/drift.dart' as drift;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:marina_hotel_mobile/services/adapters/adapter_registry.dart';
import 'package:marina_hotel_mobile/services/daos/outbox_dao.dart';
import 'package:marina_hotel_mobile/services/local_db.dart';
import 'package:marina_hotel_mobile/services/sync_conflict_resolver.dart';

void main() {
  late AppDatabase db;
  late OutboxDao outboxDao;
  late SyncConflictResolver resolver;

  setUp(() {
    db = AppDatabase.forTesting(NativeDatabase.memory());
    outboxDao = OutboxDao(db, AdapterRegistry(db));
    resolver = SyncConflictResolver(db);
  });

  tearDown(() async {
    await db.close();
  });

  Future<int> createConflict({
    required String entity,
    required String uuid,
    required Map<String, dynamic> local,
    required Map<String, dynamic> remote,
    bool createHeldOutbox = true,
  }) async {
    final now = DateTime.now().toIso8601String();
    final logId = await db
        .into(db.syncLog)
        .insert(
          SyncLogCompanion.insert(
            syncId: 'test-conflict-$uuid',
            direction: 'conflict',
            deviceId: 'test-device',
            metadata: jsonEncode({'entity': entity, 'uuid': uuid}),
            status: const drift.Value('conflict_pending_review'),
            createdAt: now,
          ),
        );
    final conflictId = await db
        .into(db.syncConflicts)
        .insert(
          SyncConflictsCompanion.insert(
            logId: logId,
            targetTable: entity,
            uuid: uuid,
            localPayload: jsonEncode(local),
            remotePayload: jsonEncode(remote),
            resolution: '',
            createdAt: now,
          ),
        );
    if (createHeldOutbox) {
      final outboxId = await outboxDao.merge(
        entity: entity,
        op: 'update',
        localUuid: uuid,
        payload: local,
        clientTs: DateTime.now().millisecondsSinceEpoch ~/ 1000,
        source: 'local',
      );
      await (db.update(
        db.outbox,
      )..where((row) => row.id.equals(outboxId))).write(
        const OutboxCompanion(
          processingStatus: drift.Value('conflict_pending_review'),
          lastError: drift.Value('held for manual conflict review'),
        ),
      );
    }
    return conflictId;
  }

  test('اعتماد المحلي يعيد Outbox الموقوف دون تغيير payload', () async {
    const payload = {'status': 'local-value', 'amount': 120};
    final id = await createConflict(
      entity: 'rooms',
      uuid: 'room-local-choice',
      local: payload,
      remote: const {'status': 'cloud-value', 'amount': 125},
    );
    final before = (await db.select(db.outbox).getSingle()).payload;

    await resolver.resolveManually(conflictId: id, useRemote: false);

    final operation = await db.select(db.outbox).getSingle();
    final conflict = await (db.select(
      db.syncConflicts,
    )..where((row) => row.id.equals(id))).getSingle();
    final log = await (db.select(
      db.syncLog,
    )..where((row) => row.id.equals(conflict.logId))).getSingle();
    expect(operation.processingStatus, 'pending');
    expect(operation.payload, before);
    expect(jsonDecode(operation.payload), payload);
    expect(operation.deliveredToPrimary, isFalse);
    expect(conflict.resolution, contains('manual_local'));
    expect(log.status, 'conflict_resolved_manual');
    expect(log.completedAt, isNotNull);
  });

  test(
    'اعتماد السحابة يطبق الغرفة ويعلّم العملية المحلية superseded',
    () async {
      const uuid = 'room-cloud-choice';
      final id = await createConflict(
        entity: 'rooms',
        uuid: uuid,
        local: const {
          'localUuid': uuid,
          'roomNumber': '201',
          'type': 'مفردة',
          'price': 90,
          'status': 'محجوزة',
        },
        remote: const {
          'localUuid': uuid,
          'roomNumber': '201',
          'type': 'مفردة',
          'price': 95,
          'status': 'شاغرة',
          'createdAt': 1790000000,
          'lastModified': 1790000000,
          'version': 4,
          'vectorClock': '{"cloud":4}',
        },
      );

      await resolver.resolveManually(conflictId: id, useRemote: true);

      final room = await (db.select(
        db.rooms,
      )..where((row) => row.localUuid.equals(uuid))).getSingle();
      final operation = await db.select(db.outbox).getSingle();
      final conflict = await (db.select(
        db.syncConflicts,
      )..where((row) => row.id.equals(id))).getSingle();
      expect(room.status, 'شاغرة');
      expect(room.price, 95);
      expect(operation.processingStatus, 'superseded_by_cloud');
      expect(conflict.resolution, contains('manual_cloud'));
    },
  );

  test('فشل اعتماد كيان سحابي غير مدعوم يتراجع دون إغلاق التعارض', () async {
    final id = await createConflict(
      entity: 'unsupported_entity',
      uuid: 'unknown-cloud-choice',
      local: const {'localUuid': 'unknown-cloud-choice'},
      remote: const {'localUuid': 'unknown-cloud-choice'},
    );

    await expectLater(
      resolver.resolveManually(conflictId: id, useRemote: true),
      throwsA(isA<UnsupportedError>()),
    );

    final operation = await db.select(db.outbox).getSingle();
    final conflict = await (db.select(
      db.syncConflicts,
    )..where((row) => row.id.equals(id))).getSingle();
    final log = await (db.select(
      db.syncLog,
    )..where((row) => row.id.equals(conflict.logId))).getSingle();
    expect(operation.processingStatus, 'conflict_pending_review');
    expect(conflict.resolution, isEmpty);
    expect(log.status, 'conflict_pending_review');
  });

  test('نسخة السحابة بهوية مختلفة لا تُطبق ولا تُغلق التعارض', () async {
    const uuid = 'expected-conflict-uuid';
    final id = await createConflict(
      entity: 'rooms',
      uuid: uuid,
      local: const {'localUuid': uuid},
      remote: const {
        'localUuid': 'different-record-uuid',
        'roomNumber': '999',
        'type': 'مفردة',
        'price': 50,
        'status': 'شاغرة',
      },
    );

    await expectLater(
      resolver.resolveManually(conflictId: id, useRemote: true),
      throwsA(isA<StateError>()),
    );

    expect(await db.select(db.rooms).get(), isEmpty);
    expect(
      (await db.select(db.outbox).getSingle()).processingStatus,
      'conflict_pending_review',
    );
    expect(
      (await (db.select(
        db.syncConflicts,
      )..where((row) => row.id.equals(id))).getSingle()).resolution,
      isEmpty,
    );
  });
}
