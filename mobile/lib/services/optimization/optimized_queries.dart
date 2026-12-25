// ============================================================
// Marina Hotel - Optimized Queries
// ============================================================
// Pre-optimized queries for common operations
// Single-query alternatives to multiple queries
// ============================================================

import 'package:drift/drift.dart';
import '../../utils/hotel_time_engine.dart';
import '../local_db.dart' as local_db;

class OptimizedQueries {
  OptimizedQueries(this.db);

  final local_db.AppDatabase db;

  // ─── DASHBOARD: Single query instead of 4-5 queries ───

  /// إحصاءات لوحة التحكم لليوم الفندقي الحالي (المخزّن يغلب، والقديم
  /// يُشتق من وقت التسجيل بحدّ 14:01؛ المعلّقة خارج الإيراد).
  Future<Map<String, dynamic>> getDashboardStats() async {
    final today = _todayKey();
    final rooms = await db.select(db.rooms).get();
    final liveRooms = rooms.where((r) => r.deletedAt == null).toList();
    final occupiedRooms = liveRooms.where((r) => r.status == 'occupied').length;
    final cleanRooms = liveRooms.where((r) => r.status == 'clean').length;
    final payments = await db.select(db.payments).get();
    final totalIncome = payments
        .where(
          (p) =>
              p.deletedAt == null &&
              !p.isVoided &&
              !p.isPendingBalance &&
              HotelTimeEngine.paymentBelongsToHotelDay(
                storedHotelDayKey: p.hotelDayKey,
                paymentDate: p.paymentDate,
                hotelDayKey: today,
              ),
        )
        .fold<double>(0, (sum, p) => sum + p.amount);
    final expenses = await db.select(db.expenses).get();
    final totalExpenses = expenses
        .where(
          (e) =>
              e.deletedAt == null &&
              HotelTimeEngine.belongsToHotelDay(
                storedHotelDayKey: e.hotelDayKey,
                date: e.date,
                hotelDayKey: today,
              ),
        )
        .fold<double>(0, (sum, e) => sum + e.amount);
    final bookings = await db.select(db.bookings).get();
    final totalBookings = bookings
        .where(
          (b) =>
              b.deletedAt == null &&
              b.status != 'checked_out' &&
              b.status != 'cancelled' &&
              HotelTimeEngine.resolveHotelDayKey(
                    storedHotelDayKey: b.hotelDayCheckin,
                    date: b.checkinDate,
                  ) ==
                  today,
        )
        .length;
    return {
      'totalRooms': liveRooms.length,
      'occupiedRooms': occupiedRooms,
      'cleanRooms': cleanRooms,
      'totalIncome': totalIncome,
      'totalExpenses': totalExpenses,
      'totalBookings': totalBookings,
      'occupancyRate': liveRooms.isNotEmpty
          ? (occupiedRooms / liveRooms.length * 100)
          : 0.0,
      'netProfit': totalIncome - totalExpenses,
    };
  }

  // ─── REPORTS: Optimized queries ───

  /// دخل/مصروف شهري مجمّع بمفتاح اليوم الفندقي المحلول.
  Future<List<Map<String, dynamic>>> getMonthlyIncomeExpense(
    int year,
    int month,
  ) async {
    final prefix = '$year-${month.toString().padLeft(2, '0')}-';
    final byDay = <String, Map<String, dynamic>>{};
    Map<String, dynamic> rowFor(String day) => byDay.putIfAbsent(
      day,
      () => {'day': day, 'income': 0.0, 'expense': 0.0},
    );
    for (final p in await db.select(db.payments).get()) {
      if (p.deletedAt != null || p.isVoided || p.isPendingBalance) continue;
      final day = HotelTimeEngine.resolvePaymentHotelDayKey(
        storedHotelDayKey: p.hotelDayKey,
        paymentDate: p.paymentDate,
      );
      if (day == null || !day.startsWith(prefix)) continue;
      rowFor(day)['income'] = (rowFor(day)['income'] as double) + p.amount;
    }
    for (final e in await db.select(db.expenses).get()) {
      if (e.deletedAt != null) continue;
      final day = HotelTimeEngine.resolveHotelDayKey(
        storedHotelDayKey: e.hotelDayKey,
        date: e.date,
      );
      if (day == null || !day.startsWith(prefix)) continue;
      rowFor(day)['expense'] = (rowFor(day)['expense'] as double) + e.amount;
    }
    final rows = byDay.values.toList()
      ..sort((a, b) => (a['day'] as String).compareTo(b['day'] as String));
    return rows;
  }

  /// أعلى الغرف إيرادًا ضمن نطاق أيام فندقية [fromDate, toDate].
  Future<List<Map<String, dynamic>>> getTopRoomsByRevenue({
    int limit = 10,
    String? fromDate,
    String? toDate,
  }) async {
    final byRoom = <String, List<double>>{};
    for (final p in await db.select(db.payments).get()) {
      if (p.deletedAt != null || p.isVoided || p.isPendingBalance) continue;
      final room = p.roomNumber;
      if (room == null || room.isEmpty) continue;
      final day = HotelTimeEngine.resolvePaymentHotelDayKey(
        storedHotelDayKey: p.hotelDayKey,
        paymentDate: p.paymentDate,
      );
      if (day == null) continue;
      if (fromDate != null && day.compareTo(fromDate) < 0) continue;
      if (toDate != null && day.compareTo(toDate) > 0) continue;
      byRoom.putIfAbsent(room, () => []).add(p.amount);
    }
    final rows =
        [
          for (final entry in byRoom.entries)
            {
              'room_number': entry.key,
              'payment_count': entry.value.length,
              'total_revenue': entry.value.fold<double>(0, (a, b) => a + b),
              'avg_revenue':
                  entry.value.fold<double>(0, (a, b) => a + b) /
                  entry.value.length,
            },
        ]..sort(
          (a, b) => (b['total_revenue'] as double).compareTo(
            a['total_revenue'] as double,
          ),
        );
    return rows.take(limit).toList();
  }

  /// اتجاه إشغال آخر [days] أيام فندقية (يوم دخول محلول).
  Future<List<Map<String, dynamic>>> getOccupancyTrend({int days = 7}) async {
    final today = DateTime.parse(_todayKey());
    final from = today.subtract(Duration(days: days - 1));
    String keyOf(DateTime d) =>
        '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';
    final fromKey = keyOf(from);
    final totalRooms = (await db.select(db.rooms).get())
        .where((r) => r.deletedAt == null)
        .length;
    final roomsByDay = <String, Set<String>>{};
    for (final b in await db.select(db.bookings).get()) {
      if (b.deletedAt != null) continue;
      if (b.status == 'checked_out' || b.status == 'cancelled') continue;
      final day = HotelTimeEngine.resolveHotelDayKey(
        storedHotelDayKey: b.hotelDayCheckin,
        date: b.checkinDate,
      );
      if (day == null || day.compareTo(fromKey) < 0) continue;
      roomsByDay.putIfAbsent(day, () => {}).add(b.roomNumber);
    }
    final rows = [
      for (final entry in roomsByDay.entries)
        {
          'day': entry.key,
          'occupied': entry.value.length,
          'total_rooms': totalRooms,
          'occupancy_rate': totalRooms == 0
              ? 0.0
              : entry.value.length * 100.0 / totalRooms,
        },
    ]..sort((a, b) => (a['day'] as String).compareTo(b['day'] as String));
    return rows;
  }

  /// Get guest debts - optimized with index hint
  Future<List<local_db.Debt>> getOverdueDebts() async {
    final query = db.select(db.debts)
      ..where(
        (d) => d.isSettled.equals(0) & d.remainingAmount.isBiggerThanValue(0),
      )
      ..orderBy([(d) => OrderingTerm.desc(d.id)])
      ..limit(100);
    return query.get();
  }

  /// Get employee salary summary
  Future<Map<String, dynamic>> getEmployeeSalarySummary(int employeeId) async {
    final result = await db
        .customSelect(
          '''
      SELECT 
        e.name,
        e.basic_salary,
        COALESCE(SUM(sc.actual_paid), 0) as total_paid,
        COALESCE(SUM(sc.remaining_amount), 0) as total_remaining
      FROM employees e
      LEFT JOIN salary_cycles sc ON sc.employee_id = e.id
      WHERE e.id = ?
      GROUP BY e.id
    ''',
          variables: [Variable<int>(employeeId)],
        )
        .getSingle();

    final r = result.data;
    return {
      'name': r['name'],
      'basicSalary': r['basic_salary'],
      'totalPaid': r['total_paid'],
      'totalRemaining': r['total_remaining'],
    };
  }

  // ─── ROOMS: Fast room status lookup ───

  /// Get room with booking details (single join query)
  Future<Map<String, dynamic>?> getRoomWithBooking(String roomNumber) async {
    final result = await db
        .customSelect(
          '''
      SELECT 
        r.*,
        b.guest_name,
        b.checkin_date,
        b.checkout_date,
        b.status as booking_status
      FROM rooms r
      LEFT JOIN bookings b ON b.room_number = r.room_number
        AND b.status NOT IN ('checked_out', 'cancelled')
        AND b.room_number = ?
      WHERE r.room_number = ?
      LIMIT 1
    ''',
          variables: [
            Variable<String>(roomNumber),
            Variable<String>(roomNumber),
          ],
        )
        .getSingleOrNull();

    return result?.data;
  }

  /// Get room occupancy rate quickly
  Future<double> getOccupancyRate(String? hotelDay) async {
    // hotelDay parameter reserved for future date-specific queries

    final result = await db.customSelect('''
      SELECT 
        ROUND(
          COUNT(DISTINCT CASE WHEN status = 'occupied' THEN room_number END) * 100.0 /
          NULLIF(COUNT(DISTINCT room_number), 0),
        2
      ) as rate
      FROM rooms
    ''').getSingle();

    return (result.data['rate'] as num?)?.toDouble() ?? 0.0;
  }

  // ─── PAYMENTS: Aggregations ───

  /// إجمالي مدفوعات اليوم الفندقي الحالي (المعلّقة خارجة).
  Future<double> getTodayPayments() async {
    final today = _todayKey();
    final result = await db.select(db.payments).get();
    return result
        .where(
          (p) =>
              p.deletedAt == null &&
              !p.isVoided &&
              !p.isPendingBalance &&
              HotelTimeEngine.paymentBelongsToHotelDay(
                storedHotelDayKey: p.hotelDayKey,
                paymentDate: p.paymentDate,
                hotelDayKey: today,
              ),
        )
        .fold<double>(0, (sum, p) => sum + p.amount);
  }

  /// مدفوعات مجمّعة بنوع الإيراد ضمن نطاق أيام فندقية [from, to].
  Future<Map<String, double>> getPaymentsByRevenueType({
    required String from,
    required String to,
  }) async {
    final totals = <String, double>{};
    for (final p in await db.select(db.payments).get()) {
      if (p.deletedAt != null || p.isVoided || p.isPendingBalance) continue;
      final day = HotelTimeEngine.resolvePaymentHotelDayKey(
        storedHotelDayKey: p.hotelDayKey,
        paymentDate: p.paymentDate,
      );
      if (day == null || day.compareTo(from) < 0 || day.compareTo(to) > 0) {
        continue;
      }
      totals[p.revenueType] = (totals[p.revenueType] ?? 0) + p.amount;
    }
    return totals;
  }

  // ─── EXPENSES: Optimized queries ───

  /// ملخص مصروفات شهر بأيام فندقية محلولة.
  Future<Map<String, double>> getMonthlyExpenseSummary(
    int year,
    int month,
  ) async {
    final prefix = '$year-${month.toString().padLeft(2, '0')}-';
    final totals = <String, double>{};
    for (final e in await db.select(db.expenses).get()) {
      if (e.deletedAt != null) continue;
      final day = HotelTimeEngine.resolveHotelDayKey(
        storedHotelDayKey: e.hotelDayKey,
        date: e.date,
      );
      if (day == null || !day.startsWith(prefix)) continue;
      totals[e.expenseType] = (totals[e.expenseType] ?? 0) + e.amount;
    }
    return totals;
  }

  // ─── UTILITIES ───

  String _todayKey() => HotelTimeEngine.getHotelDayKey();

  /// Generic method for paginated queries with optimized limit.
  /// Uses raw SQL since Drift's typed select API requires compile-time
  /// table types, which is incompatible with a generic parameter.
  Future<List<Map<String, dynamic>>> getPaginated(
    String tableName, {
    required int page,
    required int limit,
    String? whereSql,
    List<Variable<Object>>? variables,
    String? orderBySql,
  }) async {
    final offset = (page - 1) * limit;
    final params = <Variable<Object>>[...?variables];

    var sql = 'SELECT * FROM $tableName';

    if (whereSql != null) {
      sql += ' WHERE $whereSql';
    }

    if (orderBySql != null) {
      sql += ' ORDER BY $orderBySql';
    }

    sql += ' LIMIT ? OFFSET ?';
    params
      ..add(Variable<int>(limit))
      ..add(Variable<int>(offset));

    final rows = await db.customSelect(sql, variables: params).get();
    return rows.map((row) => row.data).toList();
  }
}
