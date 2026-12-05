import 'package:flutter_test/flutter_test.dart';
import 'package:marina_hotel_mobile/services/sync/idempotency_key_builder.dart';
import 'package:marina_hotel_mobile/services/sync/sync_manager_port.dart';

void main() {
  group('IdempotencyKeyBuilder', () {
    test('creates a stable key without mutating the original payload', () {
      final payload = <String, dynamic>{
        'localUuid': 'booking-42',
        'amount': 1250,
      };

      final result = IdempotencyKeyBuilder.add(
        payload: payload,
        outboxEntryId: 17,
        entity: 'bookings',
        op: 'update',
        localUuid: 'booking-42',
      );

      expect(result, {
        'localUuid': 'booking-42',
        'amount': 1250,
        'idempotencyKey': 'bookings:update:booking-42:17',
      });
      expect(payload, {
        'localUuid': 'booking-42',
        'amount': 1250,
      });
    });

    test('preserves a null local UUID deterministically', () {
      final result = IdempotencyKeyBuilder.add(
        payload: const <String, dynamic>{'op': 'delete'},
        outboxEntryId: 9,
        entity: 'rooms',
        op: 'delete',
        localUuid: null,
      );

      expect(result['idempotencyKey'], 'rooms:delete:null:9');
    });

    test('overwrites an existing key with the canonical value', () {
      final result = IdempotencyKeyBuilder.add(
        payload: const <String, dynamic>{
          'idempotencyKey': 'legacy-value',
        },
        outboxEntryId: 3,
        entity: 'payments',
        op: 'create',
        localUuid: 'payment-3',
      );

      expect(result['idempotencyKey'], 'payments:create:payment-3:3');
    });
  });

  group('SyncManagerPort', () {
    test('defines the operations required by extracted engines', () async {
      final manager = _FakeSyncManagerPort();

      expect(
        await manager.pushLocalChanges(retryProcessingImmediately: true),
        4,
      );
      expect(await manager.pushAllLocalData(), {'bookings': 2});
      expect(await manager.pullRemoteChanges(), isTrue);

      await manager.enqueueMergedForCloudPush(
        entity: 'bookings',
        localUuid: 'booking-1',
        mergedData: const {'version': 2},
        serverId: 12,
      );
      await manager.supersedeConflictingOutboxOps('bookings', 'booking-1');

      expect(manager.mergedCalls, hasLength(1));
      expect(manager.mergedCalls.single.entity, 'bookings');
      expect(manager.mergedCalls.single.localUuid, 'booking-1');
      expect(manager.mergedCalls.single.serverId, 12);
      expect(manager.superseded, ['bookings/booking-1']);
    });
  });
}

final class _FakeSyncManagerPort implements SyncManagerPort {
  final mergedCalls = <_MergedCall>[];
  final superseded = <String>[];

  @override
  Future<int> pushLocalChanges({
    bool retryProcessingImmediately = false,
  }) async => retryProcessingImmediately ? 4 : 3;

  @override
  Future<Map<String, int>> pushAllLocalData() async => {'bookings': 2};

  @override
  Future<bool> pullRemoteChanges() async => true;

  @override
  Future<void> enqueueMergedForCloudPush({
    required String entity,
    required String localUuid,
    required Map<String, dynamic> mergedData,
    int? serverId,
  }) async {
    mergedCalls.add(
      _MergedCall(
        entity: entity,
        localUuid: localUuid,
        mergedData: mergedData,
        serverId: serverId,
      ),
    );
  }

  @override
  Future<void> supersedeConflictingOutboxOps(
    String? entityName,
    String? localUuid,
  ) async {
    superseded.add('$entityName/$localUuid');
  }
}

final class _MergedCall {
  const _MergedCall({
    required this.entity,
    required this.localUuid,
    required this.mergedData,
    required this.serverId,
  });

  final String entity;
  final String localUuid;
  final Map<String, dynamic> mergedData;
  final int? serverId;
}
