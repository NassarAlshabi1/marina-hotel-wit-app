// بنود مطابقة Kotlin: RestoreFix (final_rate/اتحاد id-uuid/تعديلات
// نشطة في الاحتياطي/substr checkin/صيانة)، شمول app_users و
// custom_list_items في النسخ المحلي، enqueue بكيان محفوظ كامل +
// base في Rooms/Inventory/PaymentVoids، وحفظ الصيانة في
// refreshAllRoomOccupancy.
import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart' hide isNotNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:marina_hotel_mobile/services/backup_data_service.dart';
import 'package:marina_hotel_mobile/services/backup_serializers.dart';
import 'package:marina_hotel_mobile/services/daos/outbox_dao.dart';
import 'package:marina_hotel_mobile/services/daos/rooms_dao.dart';
import 'package:marina_hotel_mobile/services/local_backup_service.dart';
import 'package:marina_hotel_mobile/services/local_db.dart';
import 'package:marina_hotel_mobile/services/payment_void_service.dart';
import 'package:marina_hotel_mobile/services/repositories/inventory_repository.dart';
import 'package:marina_hotel_mobile/services/repositories/rooms_repository.dart';
import 'package:marina_hotel_mobile/services/restore_fix_service.dart';
import 'package:marina_hotel_mobile/utils/id.dart';
import 'package:marina_hotel_mobile/utils/time.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AppDatabase db;
  final now = Time.nowEpoch();

  setUp(() {
    db = AppDatabase.forTesting(NativeDatabase.memory());
  });
  tearDown(() async => db.close());

  Future<int> insertRoom(String number, double price, String status) {
    return db
        .into(db.rooms)
        .insert(
          RoomsCompanion.insert(
            localUuid: IdGen.uuid(),
            roomNumber: number,
            type: 'single',
            price: price,
            status: status,
            createdAt: now,
            updatedAt: now,
            lastModified: now,
          ),
        );
  }

  Future<({int id, String uuid})> insertBooking(
    String roomNumber, {
    required DateTime checkin,
    required DateTime checkout,
    double discount = 0,
    String discountType = 'per_night',
  }) async {
    final uuid = IdGen.uuid();
    final id = await db
        .into(db.bookings)
        .insert(
          BookingsCompanion.insert(
            localUuid: uuid,
            roomNumber: roomNumber,
            guestName: 'نزيل',
            guestPhone: '0500000000',
            guestNationality: 'يمني',
            checkinDate: checkin.toIso8601String(),
            checkoutDate: Value(checkout.toIso8601String()),
            status: 'محجوزة',
            discount: Value(discount),
            discountType: Value(discountType),
            createdAt: now,
            updatedAt: now,
            lastModified: now,
          ),
        );
    return (id: id, uuid: uuid);
  }

  Future<void> insertDebt(String bookingUuid) async {
    await db
        .into(db.debts)
        .insert(
          DebtsCompanion.insert(
            localUuid: IdGen.uuid(),
            bookingUuidCache: Value(bookingUuid),
            guestName: 'نزيل',
            checkinDate: '2026-01-01',
            checkoutDate: '2026-01-03',
            totalAmount: 9999,
            paidAmount: 0,
            remainingAmount: 9999,
            paymentDate: '2026-01-01',
            createdAt: now,
            updatedAt: now,
            lastModified: now,
          ),
        );
  }

  test(
    'RestoreFix: final_rate باتحاد id/uuid وصفر حقيقي لا nightly_rate',
    () async {
      await insertRoom('101', 1000, 'محجوزة');
      await insertRoom('102', 1000, 'شاغرة');
      final checkin = DateTime.now().subtract(const Duration(days: 2));
      final target = await insertBooking(
        '101',
        checkin: checkin,
        checkout: DateTime.now().add(const Duration(days: 2)),
      );
      final dummy = await insertBooking(
        '102',
        checkin: checkin,
        checkout: DateTime.now().add(const Duration(days: 2)),
      );
      // ليالٍ مرتبطة رقمياً بحجز آخر وبالـUUID بالحجز الهدف.
      for (final (day, finalRate, adjustment) in [
        ('2026-01-01', 700.0, -300.0),
        ('2026-01-02', 0.0, -1000.0),
      ]) {
        await db
            .into(db.bookingNights)
            .insert(
              BookingNightsCompanion.insert(
                localUuid: IdGen.uuid(),
                bookingLocalId: dummy.id,
                bookingUuidCache: Value(target.uuid),
                hotelDayKey: day,
                nightStart: '${day}T14:01:00',
                nightEnd: '${day}T23:59:00',
                nightlyRate: const Value(1000),
                baseRate: const Value(1000),
                adjustment: Value(adjustment),
                finalRate: Value(finalRate),
                createdAt: now,
                updatedAt: now,
                lastModified: now,
              ),
            );
      }
      await insertDebt(target.uuid);

      final report = await RestoreFixService(db).runAutoFixAfterRestore();
      expect(report.success, isTrue);
      final debt = await (db.select(
        db.debts,
      )..where((d) => d.bookingUuidCache.equals(target.uuid))).getSingle();
      expect(debt.totalAmount, 700);
    },
  );

  test('RestoreFix: الاحتياطي بلا دفتر يشمل التعديلات النشطة', () async {
    await insertRoom('201', 1000, 'محجوزة');
    final checkin = DateTime.now().subtract(const Duration(hours: 25));
    final target = await insertBooking(
      '201',
      checkin: checkin,
      checkout: DateTime.now().add(const Duration(days: 3)),
    );
    final firstDay = Time.hotelDayKey(now: checkin);
    await db
        .into(db.bookingPriceAdjustments)
        .insert(
          BookingPriceAdjustmentsCompanion.insert(
            localUuid: IdGen.uuid(),
            bookingLocalUuid: target.uuid,
            bookingUuid: Value(target.uuid),
            roomNumber: const Value('201'),
            amount: const Value(200),
            effectiveHotelDay: firstDay,
            endHotelDay: Value(
              Time.dateToString(
                DateTime.parse(firstDay).add(const Duration(days: 10)),
              ),
            ),
            isActive: const Value(true),
            reason: const Value('تخفيض متفق'),
            adjustmentType: const Value(0),
            adjustmentMode: const Value('per_night'),
            createdAt: now,
            updatedAt: now,
            lastModified: now,
          ),
        );
    await insertDebt(target.uuid);

    final nights = Time.nightsWithCutoff(checkin, checkout: DateTime.now());
    final report = await RestoreFixService(db).runAutoFixAfterRestore();
    expect(report.success, isTrue);
    final debt = await (db.select(
      db.debts,
    )..where((d) => d.bookingUuidCache.equals(target.uuid))).getSingle();
    expect(debt.totalAmount, nights * 800);
  });

  test(
    'RestoreFix: substr checkin يحرّر دخول الغد ويحفظ الصيانة',
    () async {
      await insertRoom('301', 1000, 'صيانة');
      await insertRoom('302', 1000, 'محجوزة');
      await insertBooking(
        '301',
        checkin: DateTime.now().subtract(const Duration(days: 1)),
        checkout: DateTime.now().add(const Duration(days: 2)),
      );
      await insertBooking(
        '302',
        checkin: DateTime.now().add(const Duration(days: 1)),
        checkout: DateTime.now().add(const Duration(days: 3)),
      );

      final report = await RestoreFixService(db).runAutoFixAfterRestore();
      expect(report.success, isTrue);
      final rooms = await db.select(db.rooms).get();
      expect(
        rooms.firstWhere((r) => r.roomNumber == '301').status,
        'صيانة',
      );
      expect(
        rooms.firstWhere((r) => r.roomNumber == '302').status,
        'شاغرة',
      );
    },
  );

  test('النسخ المحلي يشمل app_users وcustom_list_items دون devices', () async {
    await db
        .into(db.appUsers)
        .insert(
          AppUsersCompanion.insert(
            localUuid: IdGen.uuid(),
            username: 'clerk',
            createdAt: now,
            updatedAt: now,
            lastModified: now,
          ),
        );
    await db
        .into(db.customListItems)
        .insert(
          CustomListItemsCompanion.insert(
            localUuid: IdGen.uuid(),
            listKey: 'expense_categories',
            name: 'كهرباء',
            createdAt: now,
            updatedAt: now,
            lastModified: now,
          ),
        );
    final map = buildBackupDataMap(
      metadata: const {},
      roomsData: const [],
      bookingsData: const [],
      bookingNotesData: const [],
      bookingNightsData: const [],
      ledgerData: const [],
      shiftNotesData: const [],
      employeesData: const [],
      expensesData: const [],
      cashTransactionsData: const [],
      paymentsData: const [],
      debtsData: const [],
      salaryCyclesData: const [],
      salaryPaymentsData: const [],
      priceAdjustmentsData: const [],
      bookingPriceAdjData: const [],
      auditLogsData: const [],
      paymentVoidsData: const [],
      guestInfosData: const [],
      salaryWithdrawalsData: const [],
      salaryCarryOverLogsData: const [],
      inventoryItemsData: const [],
      inventoryTransactionsData: const [],
      appUsersData: await db.select(db.appUsers).get(),
      customListItemsData: await db.select(db.customListItems).get(),
    );
    expect(((map['app_users'] as List).single as Map)['username'], 'clerk');
    expect(
      ((map['custom_list_items'] as List).single as Map)['name'],
      'كهرباء',
    );
    expect(map.containsKey('devices'), isFalse);
  });

  test('استعادة محلية تستبدل app_users وcustom_list_items', () async {
    SharedPreferences.setMockInitialValues({});
    DatabaseManager.attachForTesting(db);
    addTearDown(DatabaseManager.detachForTesting);
    // حساب/عنصر حاليان يجب أن يختفيا لصالح النسخة.
    await db
        .into(db.appUsers)
        .insert(
          AppUsersCompanion.insert(
            localUuid: IdGen.uuid(),
            username: 'old-user',
            createdAt: now,
            updatedAt: now,
            lastModified: now,
          ),
        );
    final userUuid = IdGen.uuid();
    final itemUuid = IdGen.uuid();
    final backupData = <String, dynamic>{
      'metadata': <String, dynamic>{
        'app_version': 'test',
        'database_version': db.schemaVersion,
        'backup_timestamp': DateTime.now().toIso8601String(),
        'total_records': 2,
        'device_info': 'test',
      },
      'app_users': [
        {
          'localUuid': userUuid,
          'createdAt': now,
          'updatedAt': now,
          'lastModified': now,
          'createdAtEpoch': now,
          'lastModifiedEpoch': now,
          'version': 1,
          'origin': 'local',
          'vectorClock': '{}',
          'deviceId': '',
          'syncTimestamp': 0,
          'id': 7,
          'username': 'restored-user',
          'fullName': 'مستعاد',
          'userType': 'employee',
          'permissions': '["dashboard"]',
          'active': true,
          'credentialsVersion': 3,
        },
      ],
      'custom_list_items': [
        {
          'localUuid': itemUuid,
          'createdAt': now,
          'updatedAt': now,
          'lastModified': now,
          'createdAtEpoch': now,
          'lastModifiedEpoch': now,
          'version': 1,
          'origin': 'local',
          'vectorClock': '{}',
          'deviceId': '',
          'syncTimestamp': 0,
          'id': 9,
          'listKey': 'expense_categories',
          'name': 'ماء',
          'sortOrder': 1,
          'isActive': true,
          'isSystem': false,
        },
      ],
    };
    (backupData['metadata'] as Map<String, dynamic>)['data_hash'] =
        BackupDataService.computeBackupChecksum(backupData);
    final dir = await Directory.systemTemp.createTemp('marina_restore_');
    addTearDown(() => dir.delete(recursive: true));
    final file = File('${dir.path}/backup.json');
    await file.writeAsString(jsonEncode(backupData));

    await LocalBackupService().restoreFromLocalBackup(file.path);

    final users = await db.select(db.appUsers).get();
    expect(users.single.username, 'restored-user');
    expect(users.single.credentialsVersion, 3);
    final items = await db.select(db.customListItems).get();
    expect(items.single.name, 'ماء');
  });

  test('Rooms/Inventory enqueue بكيان كامل وbase عند التحديث', () async {
    final roomsDao = RoomsDao(db, OutboxDao(db));
    await roomsDao.insertOne(
      const RoomsCompanion(
        roomNumber: Value('401'),
        type: Value('single'),
        price: Value(1000),
        status: Value('شاغرة'),
      ),
    );
    final room = await roomsDao.getByNumber('401');
    // الإنشاء سُلّم سلفاً: التحديث صف مستقل بأساس دمج ثلاثي،
    // لا مدمجاً في إنشاء معلّق.
    await db.delete(db.outbox).go();
    await roomsDao.updateById(
      room!.id,
      const RoomsCompanion(price: Value(1200)),
    );

    final inventory = InventoryRepository(db);
    final itemId = await inventory.createItem(
      name: 'مناشف',
      unit: 'قطعة',
      initialQuantity: 5,
      minimumQuantity: 1,
    );
    await (db.delete(
      db.outbox,
    )..where((t) => t.entity.equals('inventory_items'))).go();
    await inventory.recordMovement(
      itemId: itemId,
      movementType: 'out',
      quantity: 2,
    );

    final entries = await db.select(db.outbox).get();
    Map<String, dynamic> payloadOf(String entity, String op) =>
        jsonDecode(
              entries
                  .lastWhere((e) => e.entity == entity && e.op == op)
                  .payload,
            )
            as Map<String, dynamic>;

    final roomUpdate = payloadOf('rooms', 'update');
    expect(roomUpdate['price'], 1200);
    expect(roomUpdate['roomNumber'], '401');
    expect(roomUpdate.containsKey('cleaningStatus'), isTrue);
    expect((roomUpdate['__base'] as Map)['price'], 1000);

    final itemUpdate = payloadOf('inventory_items', 'update');
    expect(itemUpdate['quantity'], 3);
    expect((itemUpdate['__base'] as Map)['quantity'], 5);
    final movement = payloadOf('inventory_transactions', 'create');
    expect(movement['itemLocalUuid'], isNotNull);
    expect(movement['balanceAfter'], 3);
  });

  test('PaymentVoids enqueue بكيان كامل وbase للدفعة', () async {
    await db
        .into(db.payments)
        .insert(
          PaymentsCompanion.insert(
            localUuid: 'pay-parity-uuid',
            amount: 500,
            paymentDate: DateTime.now().toIso8601String(),
            paymentMethod: 'cash',
            revenueType: 'room',
            bookingUuidCache: const Value('booking-parity-uuid'),
            createdAt: now,
            updatedAt: now,
            lastModified: now,
          ),
        );
    final ok = await PaymentVoidService(db).voidPayment(
      paymentUuid: 'pay-parity-uuid',
      voidReason: 'تصحيح',
      voidedBy: 'manager',
    );
    expect(ok, isTrue);
    final entries = await db.select(db.outbox).get();
    final voidPayload =
        jsonDecode(
              entries.singleWhere((e) => e.entity == 'payment_voids').payload,
            )
            as Map<String, dynamic>;
    expect(voidPayload['localUuid'], isNotNull);
    expect(voidPayload['createdAt'], isNotNull);
    expect(voidPayload['version'], isNotNull);
    expect(voidPayload['origin'], 'local');
    final paymentPayload =
        jsonDecode(
              entries.singleWhere((e) => e.entity == 'payments').payload,
            )
            as Map<String, dynamic>;
    expect((paymentPayload['__base'] as Map)['isVoided'], isFalse);
  });

  test('refreshAllRoomOccupancy يحفظ الصيانة', () async {
    await insertRoom('501', 1000, 'صيانة');
    await insertRoom('502', 1000, 'محجوزة');
    await RoomsRepository(db).refreshAllRoomOccupancy();
    final rooms = await db.select(db.rooms).get();
    expect(rooms.firstWhere((r) => r.roomNumber == '501').status, 'صيانة');
    expect(rooms.firstWhere((r) => r.roomNumber == '502').status, 'شاغرة');
  });
}
