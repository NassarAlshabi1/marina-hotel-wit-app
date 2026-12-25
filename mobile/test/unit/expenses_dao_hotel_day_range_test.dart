import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:marina_hotel_mobile/services/daos/expenses_dao.dart';
import 'package:marina_hotel_mobile/services/daos/outbox_dao.dart';
import 'package:marina_hotel_mobile/services/local_db.dart';
import 'package:marina_hotel_mobile/utils/id.dart';
import 'package:marina_hotel_mobile/utils/time.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AppDatabase db;
  late ExpensesDao expensesDao;

  setUp(() {
    db = AppDatabase.forTesting(NativeDatabase.memory());
    expensesDao = ExpensesDao(db, OutboxDao(db));
  });

  tearDown(() async {
    await db.close();
  });

  test(
    'empty hotel_day_key falls back to date and includes the full end day',
    () async {
      final now = Time.nowEpoch();
      Future<void> insertExpense({
        required String date,
        required String hotelDayKey,
      }) async {
        await db
            .into(db.expenses)
            .insert(
              ExpensesCompanion(
                localUuid: Value(IdGen.uuid()),
                expenseType: const Value('صيانة'),
                description: const Value('fixture'),
                amount: const Value(10),
                date: Value(date),
                hotelDayKey: Value(hotelDayKey),
                createdAt: Value(now),
                updatedAt: Value(now),
                lastModified: Value(now),
              ),
            );
      }

      await insertExpense(date: '2026-09-25 23:59:59', hotelDayKey: '');
      // صباح اليوم التالي قبل 14:01 ينتمي لليوم الفندقي 2026-09-25.
      await insertExpense(date: '2026-09-26 00:00:00', hotelDayKey: '');
      await insertExpense(date: '2026-09-26 14:01:00', hotelDayKey: '');

      final rows = await expensesDao.listFilteredByHotelDay(
        fromHotelDay: '2026-09-25',
        toHotelDay: '2026-09-25',
      );

      expect(rows, hasLength(2));
      expect(
        rows.map((r) => r.date),
        containsAll(['2026-09-25 23:59:59', '2026-09-26 00:00:00']),
      );
    },
  );

  test('search normalizes Arabic, multi-word, amount and literal %', () async {
    final now = Time.nowEpoch();
    Future<void> add(String desc, String type, double amount) => db
        .into(db.expenses)
        .insert(
          ExpensesCompanion(
            localUuid: Value(IdGen.uuid()),
            expenseType: Value(type),
            description: Value(desc),
            amount: Value(amount),
            date: const Value('2026-09-25 15:00:00'),
            hotelDayKey: const Value('2026-09-25'),
            createdAt: Value(now),
            updatedAt: Value(now),
            lastModified: Value(now),
          ),
        );
    await add('أحمد صيانة كهرباء', 'صيانة', 15000);
    await add('خصم 50% للمورد', 'مشتريات', 9000);
    await add('وقود', 'نقل', 15000);

    Future<int> count(String q) async =>
        (await expensesDao.listFilteredByHotelDay(
          fromHotelDay: '2026-09-25',
          toHotelDay: '2026-09-25',
          search: q,
        )).length;

    expect(await count('احمد كهرباء'), 1);
    expect(await count('١٥٠٠٠'), 2);
    expect(await count('50%'), 1);
    expect(await count('احمد وقود'), 0);
  });
}
