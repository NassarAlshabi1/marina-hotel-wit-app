import 'package:drift/drift.dart';

import '../../utils/id.dart';
import '../../utils/time.dart';
import '../appwrite_sync_manager.dart';
import '../local_db.dart';
import '../sync_core/optimistic_lock_helper.dart';
import 'outbox_dao.dart';

part 'rooms_dao.g.dart';

@DriftAccessor(tables: [Rooms])
class RoomsDao extends DatabaseAccessor<AppDatabase>
    with _$RoomsDaoMixin, OptimisticLockDaoMixin<Rooms, Room> {
  RoomsDao(super.db, this.outboxDao);
  final OutboxDao outboxDao;

  Future<List<Room>> list({
    String? search,
    bool includeDeleted = false,
    int? limit,
    int? offset,
  }) async {
    final q = select(rooms);
    if (!includeDeleted) {
      q.where((t) => t.deletedAt.isNull());
    }
    if (search != null && search.trim().isNotEmpty) {
      final s = '%${search.trim()}%';
      q.where((t) => t.roomNumber.like(s) | t.type.like(s) | t.status.like(s));
    }
    if (limit != null) {
      q.limit(limit, offset: offset ?? 0);
    }
    return q.get();
  }

  Stream<List<Room>> watchList({
    String? search,
    List<String>? statuses,
    bool includeDeleted = false,
    int? limit,
    int offset = 0,
  }) {
    final q = select(rooms);
    if (!includeDeleted) {
      q.where((t) => t.deletedAt.isNull());
    }
    if (statuses != null && statuses.isNotEmpty) {
      // فلترة الحالة في SQL قبل LIMIT — تطبيع trim+lower يطابق
      // StatusUtils.isRoomAvailable حتى لا تضيع صيغ الحالة المختلفة.
      final normalized = statuses
          .map((s) => s.trim().toLowerCase())
          .toList(growable: false);
      q.where((t) => t.status.trim().lower().isIn(normalized));
    }
    if (search != null && search.trim().isNotEmpty) {
      final s = '%${search.trim()}%';
      q.where((t) => t.roomNumber.like(s) | t.type.like(s) | t.status.like(s));
    }
    if (limit != null) {
      q.limit(limit, offset: offset);
    }
    return q.watch();
  }

  Future<Room?> getById(int id) =>
      (select(rooms)..where((t) => t.id.equals(id))).getSingleOrNull();
  Stream<Room?> watchById(int id) =>
      (select(rooms)..where((t) => t.id.equals(id))).watchSingleOrNull();
  Future<Room?> getByNumber(String roomNumber) => (select(
    rooms,
  )..where((t) => t.roomNumber.equals(roomNumber))).getSingleOrNull();
  Stream<Room?> watchByNumber(String roomNumber) => (select(
    rooms,
  )..where((t) => t.roomNumber.equals(roomNumber))).watchSingleOrNull();

  Future<String> insertOne(
    RoomsCompanion data, {
    bool originIsServer = false,
  }) async {
    return db.transaction(() async {
      final now = Time.nowEpoch();
      final uu = data.localUuid.present ? data.localUuid.value : IdGen.uuid();
      final comp = data.copyWith(
        localUuid: Value(uu),
        createdAt: Value(now),
        updatedAt: Value(now),
        lastModified: Value(now),
        origin: Value(originIsServer ? 'server' : 'local'),
        deviceId: originIsServer
            ? const Value.absent()
            : Value(AppwriteSyncManager.currentDeviceIdStatic ?? ''),
      );
      // الكيان المحفوظ كاملاً في الحمولة (نظير Kotlin
      // enqueueObject(saved)) لا حقول companion الحاضرة فقط.
      final saved = await into(rooms).insertReturning(comp);
      if (!originIsServer) {
        await outboxDao.merge(
          entity: 'rooms',
          op: 'create',
          localUuid: uu,
          payload: saved.toJson(),
          clientTs: now,
        );
      }
      return comp.roomNumber.value;
    });
  }

  Future<int> updateById(
    int id,
    RoomsCompanion data, {
    bool originIsServer = false,
  }) async {
    return db.transaction(() async {
      final now = Time.nowEpoch();
      final existing = await getById(id);
      if (existing == null) {
        return 0;
      }
      // ✅ إصلاح: عند originIsServer=true، نستخدم lastModified من البيانات الواردة
      // بدلاً من تعيين now، لمنع إعادة رفع البيانات المسحوبة من السيرفر
      final effectiveLastModified = originIsServer && data.lastModified.present
          ? data.lastModified
          : Value(now);
      final comp = data.copyWith(
        updatedAt: Value(now),
        lastModified: effectiveLastModified,
        version: Value(existing.version + 1),
      );
      final rows = await (update(
        rooms,
      )..where((t) => t.id.equals(id))).write(comp);
      if (rows > 0 && !originIsServer) {
        final saved = await getById(existing.id);
        if (saved != null) {
          await outboxDao.merge(
            entity: 'rooms',
            op: 'update',
            localUuid: existing.localUuid,
            serverId: existing.serverId,
            payload: saved.toJson(),
            clientTs: now,
            basePayload: existing.toJson(),
          );
        }
      }
      return rows;
    });
  }

  Future<int> updateByNumber(
    String roomNumber,
    RoomsCompanion data, {
    bool originIsServer = false,
  }) async {
    return db.transaction(() async {
      final now = Time.nowEpoch();
      final existing = await getByNumber(roomNumber);
      if (existing == null) {
        return 0;
      }
      // ✅ إصلاح: عند originIsServer=true، نستخدم lastModified من البيانات الواردة
      // بدلاً من تعيين now، لمنع إعادة رفع البيانات المسحوبة من السيرفر
      final effectiveLastModified = originIsServer && data.lastModified.present
          ? data.lastModified
          : Value(now);
      final comp = data.copyWith(
        updatedAt: Value(now),
        lastModified: effectiveLastModified,
        version: Value(existing.version + 1),
      );
      final rows = await (update(
        rooms,
      )..where((t) => t.roomNumber.equals(roomNumber))).write(comp);
      if (rows > 0 && !originIsServer) {
        final saved = await getById(existing.id);
        if (saved != null) {
          await outboxDao.merge(
            entity: 'rooms',
            op: 'update',
            localUuid: existing.localUuid,
            serverId: existing.serverId,
            payload: saved.toJson(),
            clientTs: now,
            basePayload: existing.toJson(),
          );
        }
      }
      return rows;
    });
  }

  Future<int> softDelete(
    String roomNumber, {
    bool originIsServer = false,
  }) async {
    return db.transaction(() async {
      final now = Time.nowEpoch();
      final existing = await getByNumber(roomNumber);
      if (existing == null) {
        return 0;
      }
      final rows =
          await (update(
            rooms,
          )..where((t) => t.roomNumber.equals(roomNumber))).write(
            RoomsCompanion(
              deletedAt: Value(now),
              updatedAt: Value(now),
              lastModified: Value(now),
            ),
          );
      if (rows > 0 && !originIsServer) {
        // ✅ نستخدم 'update' بدلاً من 'delete' لأن softDelete يحدّث deletedAt
        // ولا يحذف المستند من Appwrite — الجهاز الآخر يحتاج رؤية deletedAt
        // ✅ عقد الدفع (2026-09-05): الحمولة يجب أن تحمل أعمدة القبورة
        // (deleted_at/updated_at/last_modified) — حمولة {room_number} فقط
        // كانت تُطبَّق على الجهاز الآخر بلا deleted_at فلا يرى الحذف أبداً.
        final saved = await getById(existing.id);
        if (saved != null) {
          await outboxDao.merge(
            entity: 'rooms',
            op: 'update',
            localUuid: existing.localUuid,
            serverId: existing.serverId,
            payload: saved.toJson(),
            clientTs: now,
            basePayload: existing.toJson(),
          );
        }
      }
      return rows;
    });
  }

  // دوال النسخ الاحتياطي

  /// تصدير جميع الغرف إلى JSON
  Future<List<Map<String, dynamic>>> exportToJson() async {
    final roomsList = await list();
    return roomsList.map((room) => room.toJson()).toList();
  }

  /// استيراد الغرف من JSON
  Future<void> importFromJson(
    List<Map<String, dynamic>> data, {
    bool clearExisting = false,
  }) async {
    if (clearExisting) {
      await delete(rooms).go();
    }

    for (final roomJson in data) {
      final room = Room.fromJson(roomJson);
      await into(rooms).insertOnConflictUpdate(
        RoomsCompanion(
          roomNumber: Value(room.roomNumber),
          type: Value(room.type),
          price: Value(room.price),
          status: Value(room.status),
          imageUrl: Value(room.imageUrl),
          localUuid: Value(room.localUuid),
          serverId: Value(room.serverId),
          createdAt: Value(room.createdAt),
          updatedAt: Value(room.updatedAt),
          deletedAt: Value(room.deletedAt),
          lastModified: Value(room.lastModified),
          version: Value(room.version),
          origin: Value(room.origin),
        ),
      );
    }
  }

  /// الحصول على عدد السجلات
  Future<int> getRecordCount() async {
    final query = selectOnly(rooms)..addColumns([rooms.id.count()]);
    final result = await query.getSingle();
    return result.read(rooms.id.count()) ?? 0;
  }

  /// مسح جميع البيانات
  Future<void> clearAllData() async {
    await delete(rooms).go();
  }

  @override
  TableInfo<Rooms, Room> get optimisticTable => rooms;

  @override
  String get optimisticTableName => 'rooms';

  @override
  GeneratedColumn<String> get optimisticLocalUuid => rooms.localUuid;

  @override
  GeneratedColumn<int> get optimisticVersion => rooms.version;
}
