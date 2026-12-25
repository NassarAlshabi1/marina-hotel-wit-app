// Windows desktop layout regression tests.
//
// ملاحظة حدود: هذه اختبارات widget تعمل على أي مضيف (محليًا وCI،
// ومنها مشغّل Windows) وتحاكي عرض النافذة وDPI وتكبير الخط
// ولوحة المفاتيح، لكنها ليست تشغيلًا فعليًا لتطبيق Windows:
// لا طباعة ولا IME عربي ولا نوافذ Win32 حقيقية هنا.
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:marina_hotel_mobile/components/admin_layout.dart';
import 'package:marina_hotel_mobile/components/admin_sidebar.dart';
import 'package:marina_hotel_mobile/screens/auth/login_screen.dart';
import 'package:marina_hotel_mobile/utils/responsive.dart';
import 'package:marina_hotel_mobile/utils/theme.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  testWidgets('adaptiveColumns uses container width after sidebar', (
    tester,
  ) async {
    int? byScreen;
    int? byContainer;
    await tester.pumpWidget(
      MediaQuery(
        data: const MediaQueryData(size: Size(1280, 720)),
        child: Builder(
          builder: (context) {
            byScreen = context.adaptiveColumns(mobile: 4, itemMinWidth: 170);
            byContainer = context.adaptiveColumns(
              mobile: 4,
              itemMinWidth: 170,
              availableWidth: 920,
            );
            return const SizedBox.shrink();
          },
        ),
      ),
    );
    expect(byScreen, 7);
    expect(byContainer, 5);
  });

  test('scroll behavior allows mouse and trackpad drag', () {
    const behavior = AppScrollBehavior();
    expect(behavior.dragDevices, contains(PointerDeviceKind.mouse));
    expect(behavior.dragDevices, contains(PointerDeviceKind.trackpad));
    expect(behavior.dragDevices, contains(PointerDeviceKind.touch));
  });

  testWidgets('Ctrl+K triggers desktop search shortcut', (tester) async {
    var searched = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: DesktopSearchShortcuts(
          onSearch: () => searched++,
          child: const Scaffold(body: Text('home')),
        ),
      ),
    );
    await tester.pump();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyK);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    expect(searched, 1);
  });

  testWidgets('dialog and bottom sheet stay readable on wide windows', (
    tester,
  ) async {
    tester.view
      ..physicalSize = const Size(1600, 900)
      ..devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(),
        home: Scaffold(
          body: Builder(
            builder: (context) => Column(
              children: [
                ElevatedButton(
                  onPressed: () => showDialog<void>(
                    context: context,
                    builder: (_) => const AlertDialog(
                      title: Text('dialog'),
                      content: SizedBox(width: 1200, child: Text('body')),
                    ),
                  ),
                  child: const Text('open dialog'),
                ),
                ElevatedButton(
                  onPressed: () => showAppModalBottomSheet<void>(
                    context: context,
                    builder: (_) => const SizedBox(
                      height: 200,
                      child: Center(child: Text('sheet')),
                    ),
                  ),
                  child: const Text('open sheet'),
                ),
              ],
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('open dialog'));
    await tester.pumpAndSettle();
    expect(
      tester.getSize(find.text('body')).width,
      lessThanOrEqualTo(640),
    );
    await tester.tapAt(const Offset(10, 10));
    await tester.pumpAndSettle();

    await tester.tap(find.text('open sheet'));
    await tester.pumpAndSettle();
    expect(tester.getSize(find.text('sheet')).width, lessThanOrEqualTo(760));
    expect(
      find
          .ancestor(of: find.text('sheet'), matching: find.byType(BottomSheet))
          .evaluate()
          .length,
      1,
    );
    final sheetRect = tester.getRect(
      find
          .ancestor(of: find.text('sheet'), matching: find.byType(Material))
          .first,
    );
    expect(sheetRect.width, lessThanOrEqualTo(760));
  });

  testWidgets('ResponsiveContent caps wide content and paints background', (
    tester,
  ) async {
    tester.view
      ..physicalSize = const Size(1920, 1080)
      ..devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      const MaterialApp(
        home: ResponsiveContent(
          child: SizedBox.expand(key: Key('content')),
        ),
      ),
    );
    expect(tester.getSize(find.byKey(const Key('content'))).width, 1400);
    expect(find.byType(ColoredBox), findsWidgets);
  });

  // ─── نافذة ضيقة 860 (أصغر عرض عملي لنافذة Windows مقسومة) ───

  Future<void> pumpAdminAt860(
    WidgetTester tester, {
    double devicePixelRatio = 1.0,
    double textScale = 1.0,
    ThemeData? theme,
  }) async {
    tester.view
      ..physicalSize = Size(860 * devicePixelRatio, 640 * devicePixelRatio)
      ..devicePixelRatio = devicePixelRatio;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          theme: theme ?? buildTheme(),
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(
              context,
            ).copyWith(textScaler: TextScaler.linear(textScale)),
            child: child!,
          ),
          home: const AdminLayout(
            currentRoute: '/dashboard',
            title: 'لوحة متابعة فندق مارينا',
            body: SingleChildScrollView(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  StatCard(
                    title: 'إيرادات اليوم الفندقي الحالي',
                    value: '123456',
                    subtitle: 'مقارنة باليوم الفندقي السابق',
                    icon: Icons.payments,
                    color: AppColors.primaryColor,
                  ),
                  AdminTable(
                    headers: ['رقم الغرفة', 'اسم النزيل', 'المبلغ المتبقي'],
                    rows: [
                      [
                        Text('503'),
                        Text('نزيل مقيم منذ فترة طويلة'),
                        Text('0'),
                      ],
                    ],
                  ),
                  Text(
                    'نص عربي طويل للتحقق من الاتجاه من اليمين إلى اليسار '
                    'وعدم فيضان التخطيط في نافذة ضيقة مع تكبير الخط',
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('860: شريط جانبي وشريط علوي بلا فيضان ونص عربي RTL', (
    tester,
  ) async {
    await pumpAdminAt860(tester);
    expect(find.byType(AdminSidebar), findsOneWidget);
    expect(find.byType(AppBar), findsNothing);
    expect(tester.getSize(find.byType(AdminSidebar)).width, 280);
    final title = find.text('لوحة متابعة فندق مارينا');
    expect(title, findsOneWidget);
    expect(
      Directionality.of(tester.element(title)),
      TextDirection.rtl,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('860 ليلي: نص الشريط العلوي والبطاقة والجدول أبيض ناصع', (
    tester,
  ) async {
    await pumpAdminAt860(tester, theme: buildDarkTheme());
    final title = tester.widget<Text>(find.text('لوحة متابعة فندق مارينا'));
    expect(title.style?.color, Colors.white);
    final statTitle = tester.widget<Text>(
      find.text('إيرادات اليوم الفندقي الحالي'),
    );
    expect(statTitle.style?.color, Colors.white);
    final statSubtitle = tester.widget<Text>(
      find.text('مقارنة باليوم الفندقي السابق'),
    );
    expect(statSubtitle.style?.color, Colors.white);
    final table = tester.widget<DataTable>(find.byType(DataTable));
    expect(table.headingTextStyle?.color, Colors.white);
    expect(tester.takeException(), isNull);
  });

  testWidgets('860 مع DPI 1.5 وتكبير خط 1.3 بلا فيضان', (tester) async {
    await pumpAdminAt860(tester, devicePixelRatio: 1.5, textScale: 1.3);
    expect(find.byType(AdminSidebar), findsOneWidget);
    expect(find.text('لوحة متابعة فندق مارينا'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('860: حوار وورقة سفلية بعرض محدود ونص عربي', (tester) async {
    tester.view
      ..physicalSize = const Size(860, 640)
      ..devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(),
        home: Directionality(
          textDirection: TextDirection.rtl,
          child: Scaffold(
            body: Builder(
              builder: (context) => Column(
                children: [
                  ElevatedButton(
                    onPressed: () => showDialog<void>(
                      context: context,
                      builder: (_) => const AlertDialog(
                        title: Text('تأكيد العملية'),
                        content: SizedBox(
                          width: 1200,
                          child: Text('هل تريد متابعة العملية الحالية؟'),
                        ),
                      ),
                    ),
                    child: const Text('فتح الحوار'),
                  ),
                  ElevatedButton(
                    onPressed: () => showAppModalBottomSheet<void>(
                      context: context,
                      builder: (_) => const SizedBox(
                        height: 200,
                        child: Center(child: Text('ورقة سفلية')),
                      ),
                    ),
                    child: const Text('فتح الورقة'),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('فتح الحوار'));
    await tester.pumpAndSettle();
    // عرض محتوى الحوار محدود رغم طلب 1200، كما في اختبار 1600.
    expect(
      tester.getSize(find.text('هل تريد متابعة العملية الحالية؟')).width,
      lessThanOrEqualTo(640),
    );
    expect(tester.takeException(), isNull);
    await tester.tapAt(const Offset(5, 5));
    await tester.pumpAndSettle();

    await tester.tap(find.text('فتح الورقة'));
    await tester.pumpAndSettle();
    final sheetRect = tester.getRect(
      find
          .ancestor(
            of: find.text('ورقة سفلية'),
            matching: find.byType(Material),
          )
          .first,
    );
    expect(sheetRect.width, lessThanOrEqualTo(760));
    expect(sheetRect.width, lessThan(860));
    expect(tester.takeException(), isNull);
  });

  testWidgets('دخول 860: Tab وEnter ينقلان التركيز وEnter يرسل النموذج', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    tester.view
      ..physicalSize = const Size(860, 640)
      ..devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      const ProviderScope(child: MaterialApp(home: LoginScreen())),
    );
    await tester.pumpAndSettle();

    bool fieldFocused(int index) => tester
        .widgetList<EditableText>(find.byType(EditableText))
        .elementAt(index)
        .focusNode
        .hasFocus;

    await tester.tap(find.byType(TextFormField).first);
    await tester.pumpAndSettle();
    expect(fieldFocused(0), isTrue);
    await tester.enterText(find.byType(TextFormField).first, 'manager');
    // Tab ينقل التركيز من اسم المستخدم إلى كلمة المرور.
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pumpAndSettle();
    expect(fieldFocused(1), isTrue);
    // والعودة لاسم المستخدم ثم Enter («التالي») ينقلها مجددًا.
    // على جهاز حقيقي يترجم المحرك Enter إلى TextInputAction،
    // وsendKeyEvent وحده لا يفعل (وثائق EditableText.onSubmitted).
    await tester.tap(find.byType(TextFormField).first);
    await tester.pumpAndSettle();
    await tester.testTextInput.receiveAction(TextInputAction.next);
    await tester.pumpAndSettle();
    expect(fieldFocused(1), isTrue);

    // Enter في كلمة المرور الفارغة يرسل النموذج فيظهر خطأ التحقق
    // العربي دون أي محاولة دخول.
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(find.text('يرجى إدخال كلمة المرور'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
