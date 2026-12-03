import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:marina_hotel_mobile/services/repositories/blacklist_repository.dart';
import 'package:marina_hotel_mobile/screens/security/widgets/blacklist_entry_card.dart';

// ============================================================================
//  Blacklist Entry Card — widget tests
// ============================================================================
//  تثبيت سلوك بطاقة عنصر القائمة السوداء بعد استخراجها من `build()`:
//    L1: عنصر نشط → شارة «نشط» + لا شطب على الاسم.
//    L2: عنصر معطّل → شارة «معطّل» + شطب على الاسم.
//    L3: الحقول الفارغة لا تُولّد أسطراً فارغة.
//    L4: النقر على البطاقة يستدعي onEdit، وقائمة العنصر تستدعي ردود النداء.
// ============================================================================

BlacklistEntry _entry({
  String name = 'أحمد علي',
  bool active = true,
  String? nationality = 'يمني',
  String? nationalId = '123456',
  String? phone = '777000111',
  String? reason = 'شيك بدون رصيد',
}) {
  return BlacklistEntry(
    id: 1,
    name: name,
    active: active,
    nationality: nationality,
    nationalId: nationalId,
    phone: phone,
    reason: reason,
    createdAt: DateTime(2026, 1, 1),
  );
}

Future<void> _pumpCard(
  WidgetTester tester,
  BlacklistEntry entry, {
  VoidCallback? onEdit,
  VoidCallback? onToggleActive,
  VoidCallback? onDelete,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: BlacklistEntryCard(
          entry: entry,
          onEdit: onEdit ?? () {},
          onToggleActive: onToggleActive ?? () {},
          onDelete: onDelete ?? () {},
        ),
      ),
    ),
  );
}

void main() {
  testWidgets('العنصر النشط يعرض شارة «نشط» دون شطب', (tester) async {
    await _pumpCard(tester, _entry(active: true));

    expect(find.text('نشط'), findsOneWidget);
    expect(find.text('معطّل'), findsNothing);

    final name = tester.widget<Text>(find.text('أحمد علي'));
    expect(name.style?.decoration, TextDecoration.none);
  });

  testWidgets('العنصر المعطّل يعرض شارة «معطّل» مع شطب الاسم', (tester) async {
    await _pumpCard(tester, _entry(active: false));

    expect(find.text('معطّل'), findsOneWidget);
    expect(find.text('نشط'), findsNothing);

    final name = tester.widget<Text>(find.text('أحمد علي'));
    expect(name.style?.decoration, TextDecoration.lineThrough);
  });

  testWidgets('الحقول الفارغة لا تُنتج أسطراً', (tester) async {
    await _pumpCard(
      tester,
      _entry(nationality: null, nationalId: '', phone: null, reason: null),
    );

    expect(find.textContaining('الجنسية'), findsNothing);
    expect(find.textContaining('الهوية'), findsNothing);
    expect(find.textContaining('الهاتف'), findsNothing);
    expect(find.textContaining('السبب'), findsNothing);
  });

  testWidgets('الحقول المعبأة تُعرض بصيغة «العنوان: القيمة»', (tester) async {
    await _pumpCard(tester, _entry());

    expect(find.text('الجنسية: يمني'), findsOneWidget);
    expect(find.text('الهوية: 123456'), findsOneWidget);
    expect(find.text('الهاتف: 777000111'), findsOneWidget);
    expect(find.text('السبب: شيك بدون رصيد'), findsOneWidget);
  });

  testWidgets('النقر على البطاقة يستدعي onEdit', (tester) async {
    var edited = 0;
    await _pumpCard(tester, _entry(), onEdit: () => edited++);

    await tester.tap(find.text('أحمد علي'));
    await tester.pump();

    expect(edited, 1);
  });

  testWidgets('قائمة العنصر تستدعي onToggleActive ثم onDelete', (tester) async {
    var toggled = 0;
    var deleted = 0;
    await _pumpCard(
      tester,
      _entry(),
      onToggleActive: () => toggled++,
      onDelete: () => deleted++,
    );

    // تعطيل العنصر النشط.
    await tester.tap(find.byIcon(Icons.more_vert));
    await tester.pumpAndSettle();
    await tester.tap(find.text('تعطيل'));
    await tester.pumpAndSettle();
    expect(toggled, 1);

    // حذف العنصر.
    await tester.tap(find.byIcon(Icons.more_vert));
    await tester.pumpAndSettle();
    await tester.tap(find.text('حذف'));
    await tester.pumpAndSettle();
    expect(deleted, 1);
  });
}
