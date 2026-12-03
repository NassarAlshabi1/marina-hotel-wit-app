import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:marina_hotel_mobile/screens/security/widgets/blacklist_body.dart';
import 'package:marina_hotel_mobile/services/repositories/blacklist_repository.dart';

// ============================================================================
//  Blacklist Body — widget tests
// ============================================================================
//  تثبيت حالات جسم شاشة القائمة السوداء بعد استخراجه من `build()`:
//    L1: خطأ في الـ stream → حالة خطأ + زر إعادة المحاولة يعمل.
//    L2: لا بيانات بعد → مؤشر تحميل.
//    L3: قائمة فارغة بلا فلتر → حالة فارغة + زر الإضافة يعمل.
//    L4: قائمة فارغة مع فلتر → رسالة «لا نتائج» بلا زر إضافة.
//    L5: فلتر مطابق → عنصر واحد + شريط نتائج البحث.
//    L6: مسح الفلتر يستدعي onClearFilter.
// ============================================================================

BlacklistEntry _entry(int id, String name, {String? phone}) {
  return BlacklistEntry(
    id: id,
    name: name,
    phone: phone,
    createdAt: DateTime(2026, 1, 1),
  );
}

Future<void> _pumpBody(
  WidgetTester tester, {
  required AsyncSnapshot<List<BlacklistEntry>> snapshot,
  String filterText = '',
  VoidCallback? onRetry,
  VoidCallback? onClearFilter,
  VoidCallback? onAdd,
  VoidCallback? onRefresh,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: BlacklistBody(
          snapshot: snapshot,
          filterText: filterText,
          onRetry: onRetry ?? () {},
          onClearFilter: onClearFilter ?? () {},
          onAdd: onAdd ?? () {},
          onRefresh: onRefresh ?? () {},
          onEditEntry: (_) {},
          onToggleEntry: (_) {},
          onDeleteEntry: (_) {},
        ),
      ),
    ),
  );
}

void main() {
  testWidgets('خطأ الـ stream يعرض حالة خطأ وزر إعادة المحاولة يعمل', (
    tester,
  ) async {
    var retried = 0;
    await _pumpBody(
      tester,
      snapshot: AsyncSnapshot<List<BlacklistEntry>>.withError(
        ConnectionState.waiting,
        StateError('boom'),
      ),
      onRetry: () => retried++,
    );

    expect(find.byIcon(Icons.error_outline), findsOneWidget);
    expect(find.textContaining('boom'), findsOneWidget);

    await tester.tap(find.text('إعادة المحاولة'));
    expect(retried, 1);
  });

  testWidgets('غياب البيانات يعرض مؤشر تحميل', (tester) async {
    await _pumpBody(
      tester,
      snapshot: const AsyncSnapshot<List<BlacklistEntry>>.waiting(),
    );

    expect(find.byType(CircularProgressIndicator), findsOneWidget);
  });

  testWidgets('القائمة الفارغة بلا فلتر تعرض حالة فارغة وزر الإضافة يعمل', (
    tester,
  ) async {
    var added = 0;
    await _pumpBody(
      tester,
      snapshot: const AsyncSnapshot<List<BlacklistEntry>>.withData(
        ConnectionState.active,
        <BlacklistEntry>[],
      ),
      onAdd: () => added++,
    );

    expect(find.text('القائمة السوداء فارغة'), findsOneWidget);

    await tester.tap(find.text('إضافة شخص'));
    expect(added, 1);
  });

  testWidgets('القائمة الفارغة مع فلتر تعرض «لا نتائج» بلا زر إضافة', (
    tester,
  ) async {
    await _pumpBody(
      tester,
      snapshot: const AsyncSnapshot<List<BlacklistEntry>>.withData(
        ConnectionState.active,
        <BlacklistEntry>[],
      ),
      filterText: 'غير موجود',
    );

    expect(find.text('لا توجد نتائج مطابقة للبحث'), findsOneWidget);
    expect(find.text('إضافة شخص'), findsNothing);
  });

  testWidgets('الفلتر المطابق يعرض السجل وشريط نتائج البحث', (tester) async {
    await _pumpBody(
      tester,
      snapshot: AsyncSnapshot<List<BlacklistEntry>>.withData(
        ConnectionState.active,
        [_entry(1, 'أحمد علي', phone: '777000111'), _entry(2, 'سالم صنعاء')],
      ),
      filterText: 'أحمد',
    );

    expect(find.text('أحمد علي'), findsOneWidget);
    expect(find.text('سالم صنعاء'), findsNothing);
    expect(find.text('نتائج البحث: 1'), findsOneWidget);
  });

  testWidgets('البحث يشمل الهاتف أيضاً', (tester) async {
    await _pumpBody(
      tester,
      snapshot: AsyncSnapshot<List<BlacklistEntry>>.withData(
        ConnectionState.active,
        [_entry(1, 'أحمد علي', phone: '777000111'), _entry(2, 'سالم صنعاء')],
      ),
      filterText: '777',
    );

    expect(find.text('أحمد علي'), findsOneWidget);
    expect(find.text('سالم صنعاء'), findsNothing);
  });

  testWidgets('مسح الفلتر يستدعي onClearFilter', (tester) async {
    var cleared = 0;
    await _pumpBody(
      tester,
      snapshot: AsyncSnapshot<List<BlacklistEntry>>.withData(
        ConnectionState.active,
        [_entry(1, 'أحمد علي')],
      ),
      filterText: 'أحمد',
      onClearFilter: () => cleared++,
    );

    await tester.tap(find.text('مسح الفلتر'));
    expect(cleared, 1);
  });
}
