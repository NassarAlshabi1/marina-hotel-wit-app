import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:marina_hotel_mobile/components/admin_layout.dart';
import 'package:marina_hotel_mobile/components/admin_sidebar.dart';
import 'package:marina_hotel_mobile/components/app_scaffold.dart';
import 'package:marina_hotel_mobile/components/shell_navigation.dart';
import 'package:marina_hotel_mobile/providers/auth_provider.dart';
import 'package:marina_hotel_mobile/providers/repository_providers.dart';

class _FakeAuthNotifier extends AuthNotifier {
  _FakeAuthNotifier(AuthState state) : super() {
    this.state = state;
  }
  @override
  Future<void> restoreSession() async {}
  @override
  Future<void> login(
    String username,
    String password, {
    bool rememberMe = false,
  }) async {}
  @override
  Future<void> logout() async {}
}

const _admin = AuthUser(
  id: 1,
  username: 'admin',
  fullName: 'المدير',
  userType: 'admin',
  permissions: ['all'],
);

/// هيكل يحاكي HomeShell: مسار واحد في الجذر وجسم يُستبدل بالمسار،
/// دون دفع نسخ جديدة على Navigator.
class _ShellHarness extends StatefulWidget {
  const _ShellHarness({this.initialRoute = '/dashboard', this.extraBody});
  final String initialRoute;
  final Widget? extraBody;
  @override
  State<_ShellHarness> createState() => _ShellHarnessState();
}

class _ShellHarnessState extends State<_ShellHarness> {
  late String _route = widget.initialRoute;
  final List<String> selected = [];

  @override
  Widget build(BuildContext context) {
    return AdminLayout(
      currentRoute: _route,
      onRouteSelected: (route) {
        selected.add(route);
        setState(() => _route = route);
      },
      body: Column(
        children: [
          Text('body:$_route'),
          if (widget.extraBody != null) widget.extraBody!,
          Builder(
            builder: (context) => TextButton(
              onPressed: () => Navigator.of(context).push<void>(
                MaterialPageRoute<void>(
                  builder: (_) => const Scaffold(body: Text('subpage')),
                ),
              ),
              child: const Text('open-subpage'),
            ),
          ),
        ],
      ),
    );
  }
}

/// جسم يسجّل حارس مغادرة يعرض تأكيداً كسجل المعلومية.
class _VetoBody extends StatefulWidget {
  const _VetoBody();
  @override
  State<_VetoBody> createState() => _VetoBodyState();
}

class _VetoBodyState extends State<_VetoBody> {
  ShellNavigationScope? _scope;
  late final ShellBackVeto _veto = (proceed) {
    unawaited(
      showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          content: const Text('تغييرات غير محفوظة'),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('إلغاء'),
            ),
            TextButton(
              onPressed: () {
                Navigator.pop(ctx);
                proceed();
              },
              child: const Text('مغادرة'),
            ),
          ],
        ),
      ),
    );
    return true;
  };

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final scope = ShellNavigationScope.maybeOf(context);
    if (scope != _scope) {
      _scope?.unregisterVeto(_veto);
      _scope = scope;
      _scope?.registerVeto(_veto);
    }
  }

  @override
  void dispose() {
    _scope?.unregisterVeto(_veto);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => const Text('veto-body');
}

Future<void> _pumpShell(
  WidgetTester tester, {
  required Size size,
  AuthUser user = _admin,
  String initialRoute = '/dashboard',
  Widget? extraBody,
}) async {
  tester.view
    ..physicalSize = size
    ..devicePixelRatio = 1.0;
  addTearDown(() {
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
  });
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        authProvider.overrideWith(
          (ref) => _FakeAuthNotifier(
            AuthState(isAuthenticated: true, currentUser: user),
          ),
        ),
      ],
      child: MaterialApp(
        home: _ShellHarness(initialRoute: initialRoute, extraBody: extraBody),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Future<bool> _systemBack(WidgetTester tester) async {
  final nav = tester.state<NavigatorState>(find.byType(Navigator).first);
  final handled = await nav.maybePop();
  await tester.pumpAndSettle();
  return handled;
}

bool _drawerVisibleOnScreen(WidgetTester tester, double width) {
  final finder = find.byType(AdminSidebar, skipOffstage: false);
  if (finder.evaluate().isEmpty) return false;
  final rect = tester.getRect(finder);
  return rect.right > 0 && rect.left < width;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('هاتف: اختيار عنصر من الدرج يفتح وجهته ويغلق الدرج', (
    tester,
  ) async {
    await _pumpShell(tester, size: const Size(400, 800));
    expect(find.text('body:/dashboard'), findsOneWidget);

    await tester.tap(find.byIcon(Icons.menu));
    await tester.pumpAndSettle();
    expect(_drawerVisibleOnScreen(tester, 400), isTrue);

    await tester.tap(find.text('إدارة الغرف'));
    await tester.pumpAndSettle();

    expect(find.text('body:/rooms'), findsOneWidget);
    expect(
      _drawerVisibleOnScreen(tester, 400),
      isFalse,
      reason: 'الدرج يجب أن يُغلق بعد الاختيار حتى على مسار الجذر',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('هاتف: العودة من شاشة فرعية تذهب إلى Dashboard لا الخروج', (
    tester,
  ) async {
    await _pumpShell(
      tester,
      size: const Size(400, 800),
      initialRoute: '/rooms',
    );

    final handled = await _systemBack(tester);

    expect(handled, isTrue);
    expect(find.text('body:/dashboard'), findsOneWidget);
  });

  testWidgets('هاتف: العودة والدرج مفتوح تغلق الدرج وتبقى في الشاشة', (
    tester,
  ) async {
    await _pumpShell(
      tester,
      size: const Size(400, 800),
      initialRoute: '/rooms',
    );
    await tester.tap(find.byIcon(Icons.menu));
    await tester.pumpAndSettle();
    expect(_drawerVisibleOnScreen(tester, 400), isTrue);

    await _systemBack(tester);

    expect(find.text('body:/rooms'), findsOneWidget);
    expect(_drawerVisibleOnScreen(tester, 400), isFalse);
  });

  testWidgets('سطح مكتب: كل عنصر في القائمة يفتح وجهته الصحيحة', (
    tester,
  ) async {
    await _pumpShell(tester, size: const Size(1280, 900));
    expect(find.byIcon(Icons.menu), findsNothing);
    expect(find.byType(AdminSidebar), findsOneWidget);

    const destinations = <String, String>{
      'لوحة التحكم': '/dashboard',
      'إدارة الغرف': '/rooms',
      'إدارة الحجوزات': '/bookings',
      'إدارة المدفوعات': '/payments',
      'الديون': '/debts',
      'إدارة المصروفات': '/expenses',
      'الصندوق والمالية': '/finance',
      'التقارير': '/reports',
      'الملاحظات والتنبيهات': '/notes',
      'القائمة السوداء': '/blacklist',
      'سجل المعلومية': '/information',
      'المساعد الذكي': '/ai',
      'الإعدادات': '/settings',
    };
    for (final entry in destinations.entries) {
      await tester.scrollUntilVisible(
        find.text(entry.key),
        80,
        scrollable: find
            .descendant(
              of: find.byType(AdminSidebar),
              matching: find.byType(Scrollable),
            )
            .first,
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text(entry.key));
      await tester.pumpAndSettle();
      expect(
        find.text('body:${entry.value}'),
        findsOneWidget,
        reason: '${entry.key} يجب أن يفتح ${entry.value}',
      );
      // العنصر الحالي مميّز: selected على ListTile الخاص به وحده.
      final tile = tester.widget<ListTile>(
        find.ancestor(
          of: find.text(entry.key),
          matching: find.byType(ListTile),
        ),
      );
      expect(tile.selected, isTrue, reason: '${entry.key} هو العنصر الحالي');
    }
    expect(tester.takeException(), isNull);
  });

  testWidgets('شاشة مدفوعة فوق الجذر: العودة ترجع للشاشة نفسها لا Dashboard', (
    tester,
  ) async {
    await _pumpShell(
      tester,
      size: const Size(400, 800),
      initialRoute: '/rooms',
    );
    await tester.tap(find.text('open-subpage'));
    await tester.pumpAndSettle();
    expect(find.text('subpage'), findsOneWidget);

    await _systemBack(tester);

    expect(find.text('subpage'), findsNothing);
    expect(find.text('body:/rooms'), findsOneWidget);

    // عودة ثانية من الجذر الفرعي تذهب إلى Dashboard (لا حلقة ولا تكديس).
    await _systemBack(tester);
    expect(find.text('body:/dashboard'), findsOneWidget);
  });

  testWidgets('بدون صلاحية Dashboard: العودة لا تحبس المستخدم فيها', (
    tester,
  ) async {
    const user = AuthUser(
      id: 2,
      username: 'rooms-only',
      fullName: 'موظف غرف',
      userType: 'employee',
      permissions: ['rooms'],
    );
    await _pumpShell(
      tester,
      size: const Size(400, 800),
      user: user,
      initialRoute: '/rooms',
    );

    final handled = await _systemBack(tester);

    // maybePop على مسار الجذر يعيد false = تُترك العودة للنظام
    // (خروج) بدل حبس المستخدم في Dashboard بلا صلاحية.
    expect(handled, isFalse);
    expect(find.text('body:/dashboard'), findsNothing);
    expect(find.text('body:/rooms'), findsOneWidget);
  });

  testWidgets('هاتف: العودة والدرج مفتوح على Dashboard تغلق الدرج فقط', (
    tester,
  ) async {
    await _pumpShell(tester, size: const Size(400, 800));
    await tester.tap(find.byIcon(Icons.menu));
    await tester.pumpAndSettle();
    expect(_drawerVisibleOnScreen(tester, 400), isTrue);

    await _systemBack(tester);

    expect(find.text('body:/dashboard'), findsOneWidget);
    expect(_drawerVisibleOnScreen(tester, 400), isFalse);
  });

  test('ربط المسار بوحدة الصلاحية: blacklist/ai بوحدة settings', () {
    expect(permissionModuleForRoute('/blacklist'), 'settings');
    expect(permissionModuleForRoute('/ai'), 'settings');
    expect(permissionModuleForRoute('/employees'), 'employees');
    expect(permissionModuleForRoute('/unknown'), isNull);

    const settingsOnly = AuthUser(
      id: 3,
      username: 's',
      fullName: 'إعدادات',
      userType: 'employee',
      permissions: ['settings'],
    );
    // ما تراه القائمة يفتحه حارس الصفحة (نفس الوحدة ونفس الفحص).
    for (final route in ['/blacklist', '/ai', '/settings']) {
      expect(
        settingsOnly.canAccessModule(permissionModuleForRoute(route)!),
        isTrue,
        reason: route,
      );
    }
    const settler = AuthUser(
      id: 4,
      username: 'd',
      fullName: 'محصّل',
      userType: 'employee',
      permissions: ['debts.settle'],
    );
    expect(
      settler.canAccessModule(permissionModuleForRoute('/debts')!),
      isTrue,
    );
    expect(isActiveShellRoute('/ai', '/ai'), isTrue);
    expect(isActiveShellRoute('/air', '/ai'), isFalse);
    expect(isActiveShellRoute('/rooms/5', '/rooms'), isTrue);
    expect(isActiveShellRoute('/dashboard', '/rooms'), isFalse);
  });

  testWidgets('صلاحيات دقيقة: debts.settle وsettings تُظهران عناصرهما فقط', (
    tester,
  ) async {
    const user = AuthUser(
      id: 5,
      username: 'mix',
      fullName: 'مختلط',
      userType: 'employee',
      permissions: ['dashboard', 'debts.settle', 'settings'],
    );
    await _pumpShell(tester, size: const Size(1280, 900), user: user);

    expect(find.text('لوحة التحكم'), findsOneWidget);
    expect(find.text('الديون'), findsOneWidget);
    expect(find.text('إدارة الغرف'), findsNothing);
    expect(find.text('إدارة المدفوعات'), findsNothing);
    await tester.scrollUntilVisible(
      find.text('الإعدادات'),
      80,
      scrollable: find
          .descendant(
            of: find.byType(AdminSidebar),
            matching: find.byType(Scrollable),
          )
          .first,
    );
    await tester.pumpAndSettle();
    expect(find.text('القائمة السوداء'), findsOneWidget);
    expect(find.text('المساعد الذكي'), findsOneWidget);
    expect(find.text('الإعدادات'), findsOneWidget);
  });

  testWidgets('حارس المغادرة يعترض العودة واختيار القائمة حتى القبول', (
    tester,
  ) async {
    await _pumpShell(
      tester,
      size: const Size(1280, 900),
      initialRoute: '/information',
      extraBody: const _VetoBody(),
    );

    // عودة: تأكيد، إلغاء يبقى، ثم عودة ومغادرة تصل Dashboard.
    await _systemBack(tester);
    expect(find.text('تغييرات غير محفوظة'), findsOneWidget);
    expect(find.text('body:/information'), findsOneWidget);
    await tester.tap(find.text('إلغاء'));
    await tester.pumpAndSettle();
    expect(find.text('body:/information'), findsOneWidget);

    await _systemBack(tester);
    await tester.tap(find.text('مغادرة'));
    await tester.pumpAndSettle();
    expect(find.text('body:/dashboard'), findsOneWidget);

    // اختيار من القائمة يمر بالحارس نفسه (جسم الاختبار يبقى
    // مركّباً في الهيكل، بخلاف تبديل الجسم الحقيقي).
    await tester.tap(find.text('إدارة الغرف'));
    await tester.pumpAndSettle();
    expect(find.text('تغييرات غير محفوظة'), findsOneWidget);
    expect(find.text('body:/dashboard'), findsOneWidget);
    await tester.tap(find.text('مغادرة'));
    await tester.pumpAndSettle();
    expect(find.text('body:/rooms'), findsOneWidget);
  });

  testWidgets('جرس الملاحظات: محروس بالصلاحية ولا يكدّس نسخة فوق نفسها', (
    tester,
  ) async {
    Future<void> pumpBell(AuthUser user, {bool showNotesAction = true}) {
      return tester.pumpWidget(
        ProviderScope(
          // مفتاح جديد لكل حالة حتى لا يحتفظ Riverpod بالتجاوز الأول.
          key: ValueKey('${user.id}-$showNotesAction'),
          overrides: [
            authProvider.overrideWith(
              (ref) => _FakeAuthNotifier(
                AuthState(isAuthenticated: true, currentUser: user),
              ),
            ),
            simpleNotesUnreadCountProvider.overrideWith(
              (ref) => Stream<int>.value(0),
            ),
          ],
          child: MaterialApp(
            home: AppScaffold(
              title: 'شاشة',
              showNotesAction: showNotesAction,
              body: const Text('محتوى'),
            ),
          ),
        ),
      );
    }

    const noNotes = AuthUser(
      id: 6,
      username: 'n',
      fullName: 'بلا ملاحظات',
      userType: 'employee',
      permissions: ['rooms'],
    );
    await pumpBell(noNotes);
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.notifications_none), findsNothing);

    const withNotes = AuthUser(
      id: 7,
      username: 'y',
      fullName: 'مع ملاحظات',
      userType: 'employee',
      permissions: ['notes'],
    );
    await pumpBell(withNotes);
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.notifications_none), findsOneWidget);

    // شاشة الملاحظات نفسها تمرّر showNotesAction: false.
    await pumpBell(withNotes, showNotesAction: false);
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.notifications_none), findsNothing);
  });
}
