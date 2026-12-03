import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:marina_hotel_mobile/screens/bookings/widgets/detailed_booking_row.dart';

// ============================================================================
//  Detailed Booking Row — widget tests
// ============================================================================
//  تثبيت الأجزاء القابلة للاختبار من صف الحجز التفصيلي بعد استخراجه من
//  `_BookingRow.build`:
//    L1: تنسيق التاريخ dd/MM/yyyy مع صفر بادئ.
//    L2: النص غير القابل للتحليل يُعاد كما هو (لا رمي استثناء).
//    L3: شارة حالة الحجز تترجم كل حالة إلى نصها وخلفيتها.
//    L4: الحالات غير المعروفة تُعرض كما هي بخلفية رمادية.
// ============================================================================

Future<void> _pumpChip(
  WidgetTester tester, {
  required String status,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: BookingStatusChip(
          status: status,
          baseTextStyle: const TextStyle(color: Colors.black),
        ),
      ),
    ),
  );
}

Color? _chipBackground(WidgetTester tester) {
  final container = tester.widget<Container>(
    find.descendant(
      of: find.byType(BookingStatusChip),
      matching: find.byType(Container),
    ),
  );
  return (container.decoration! as BoxDecoration).color;
}

void main() {
  group('formatBookingDate', () {
    test('يصيغ التاريخ بصيغة dd/MM/yyyy', () {
      expect(formatBookingDate('2026-03-07'), '07/03/2026');
      expect(formatBookingDate('2026-12-25T14:00:00'), '25/12/2026');
    });

    test('يعيد النص الأصلي عند تعذّر التحليل', () {
      expect(formatBookingDate('غير تاريخ'), 'غير تاريخ');
      expect(formatBookingDate(''), '');
    });
  });

  group('BookingStatusChip', () {
    testWidgets('الحجز المؤقت يعرض «مؤقت» بخلفية برتقالية', (tester) async {
      await _pumpChip(tester, status: 'provisional');

      expect(find.text('مؤقت'), findsOneWidget);
      expect(_chipBackground(tester), Colors.orange.shade100);
    });

    testWidgets('الحجز النشط يعرض «محجوزة» بخلفية خضراء', (tester) async {
      await _pumpChip(tester, status: 'active');

      expect(find.text('محجوزة'), findsOneWidget);
      expect(_chipBackground(tester), Colors.green.shade100);
    });

    testWidgets('الحجز المكتمل يعرض «مكتمل» بالعربية والإنجليزية', (
      tester,
    ) async {
      await _pumpChip(tester, status: 'completed');
      expect(find.text('مكتمل'), findsOneWidget);

      await _pumpChip(tester, status: 'مكتمل');
      expect(find.text('مكتمل'), findsOneWidget);
    });

    testWidgets('الحجز الملغي يعرض «ملغي»', (tester) async {
      await _pumpChip(tester, status: 'cancelled');
      expect(find.text('ملغي'), findsOneWidget);

      await _pumpChip(tester, status: 'ملغي');
      expect(find.text('ملغي'), findsOneWidget);
    });

    testWidgets('الحالة غير المعروفة تُعرض كما هي بخلفية رمادية', (tester) async {
      await _pumpChip(tester, status: 'unknown_state');

      expect(find.text('unknown_state'), findsOneWidget);
      expect(_chipBackground(tester), Colors.grey.shade100);
    });
  });
}
