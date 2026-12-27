// أوامر AI الكاتبة لا تتجاوز بوابات صلاحية الواجهة: خصم بلا
// payments.discount (موظف/مشرف) يُرفض قبل أي كتابة، والمدير
// الكامل يمرّ للتنفيذ.
import 'dart:convert';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:marina_hotel_mobile/services/gemini_service.dart';
import 'package:marina_hotel_mobile/services/local_db.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AppDatabase db;

  setUp(() {
    db = AppDatabase.forTesting(NativeDatabase.memory());
    DatabaseManager.attachForTesting(db);
  });

  tearDown(() async {
    DatabaseManager.detachForTesting();
    await db.close();
  });

  Future<void> session(String userType, List<String> permissions) async {
    SharedPreferences.setMockInitialValues(<String, Object>{
      'current_user': jsonEncode({
        'user_type': userType,
        'permissions': permissions,
      }),
    });
  }

  const discount = AiBookingDiscountCommand(
    roomNumber: '101',
    discountAmount: 5000,
    discountType: 'total',
    description: 'خصم',
  );

  test('موظف بلا payments.discount يُرفض', () async {
    await session('employee', ['payments', 'bookings']);
    final result = await GeminiService.instance.executeCommand(discount);
    expect(result, contains('ليست لديك صلاحية'));
  });

  test('مشرف لا يرث الخصم فيُرفض', () async {
    await session('supervisor', ['payments', 'bookings']);
    final result = await GeminiService.instance.executeCommand(discount);
    expect(result, contains('ليست لديك صلاحية'));
  });

  test('مدير كامل يمرّ البوابة إلى التنفيذ', () async {
    await session('manager', const []);
    final result = await GeminiService.instance.executeCommand(discount);
    expect(result, contains('لا يوجد حجز نشط'));
  });

  test('غياب الجلسة يرفض الكتابة لا يمرّرها', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final result = await GeminiService.instance.executeCommand(discount);
    expect(result, contains('ليست لديك صلاحية'));
    expect(result, contains('لا توجد جلسة'));
  });

  const report = AiReportCommand(
    reportType: 'daily',
    description: 'تقرير يومي',
  );

  test('تقرير بلا جلسة يُرفض', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final result = await GeminiService.instance.executeCommand(report);
    expect(result, contains('ليست لديك صلاحية'));
  });

  test('تقرير بلا صلاحية التقارير يُرفض وبها يمرّ', () async {
    await session('employee', ['bookings', 'payments']);
    var result = await GeminiService.instance.executeCommand(report);
    expect(result, contains('ليست لديك صلاحية'));

    await session('employee', ['reports']);
    result = await GeminiService.instance.executeCommand(report);
    expect(result, isNot(contains('ليست لديك صلاحية')));
  });

  test('مغادرة بلا bookings.checkout تُرفض', () async {
    await session('employee', ['bookings']);
    final result = await GeminiService.instance.executeCommand(
      const AiCheckoutCommand(roomNumber: '101', description: 'مغادرة'),
    );
    expect(result, contains('ليست لديك صلاحية'));
  });
}
