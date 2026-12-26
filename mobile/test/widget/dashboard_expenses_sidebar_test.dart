// بطاقة مصروفات Dashboard تفتح قائمة المصروفات، والمخزون مدخل
// علوي في القائمة الجانبية بصلاحيته، وعنوانها «فندق مارينا».
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:marina_hotel_mobile/components/admin_sidebar.dart';
import 'package:marina_hotel_mobile/components/shell_navigation.dart';
import 'package:marina_hotel_mobile/providers/auth_provider.dart';
import 'package:marina_hotel_mobile/screens/dashboard_screen.dart';
import 'package:marina_hotel_mobile/screens/expenses/expenses_list.dart';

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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('المخزون وجهة جانبية بعد المصروفات بوحدة inventory', () {
    final routes = shellDestinations.map((d) => d.route).toList();
    expect(routes.indexOf('/inventory'), routes.indexOf('/expenses') + 1);
    final inventory = shellDestinations.singleWhere(
      (d) => d.route == '/inventory',
    );
    expect(inventory.title, 'المخزون');
    expect(inventory.permissionModule, 'inventory');
    expect(permissionModuleForRoute('/inventory'), 'inventory');
  });

  testWidgets('وجهة بطاقة المصروفات هي قائمة المصروفات', (tester) async {
    late BuildContext capturedContext;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) {
            capturedContext = context;
            return const SizedBox.shrink();
          },
        ),
      ),
    );
    final destination = dashboardExpensesRoute().builder(capturedContext);
    expect(destination, isA<ExpensesListScreen>());
  });

  testWidgets('العنوان فندق مارينا والمخزون يظهر بصلاحيته فقط', (
    tester,
  ) async {
    Future<void> pumpSidebar(List<String> permissions) async {
      final user = AuthUser(
        id: 2,
        username: 'm',
        fullName: 'محمد',
        userType: 'supervisor',
        permissions: permissions,
      );
      await tester.pumpWidget(
        ProviderScope(
          // مفتاح جديد لكل ضخ: إعادة استخدام الشجرة نفسها تُبقي حالة
          // المزود السابقة فلا تنعكس صلاحيات المستخدم الثاني.
          key: UniqueKey(),
          overrides: [
            authProvider.overrideWith(
              (ref) => _FakeAuthNotifier(
                AuthState(isAuthenticated: true, currentUser: user),
              ),
            ),
          ],
          child: MaterialApp(
            home: Scaffold(
              body: AdminSidebar(
                currentRoute: '/dashboard',
                onRouteSelected: (_) {},
              ),
            ),
          ),
        ),
      );
      await tester.pump();
    }

    await pumpSidebar(['dashboard', 'inventory']);
    expect(find.text('فندق مارينا'), findsOneWidget);
    expect(find.text('فندق مارينا بلازا'), findsNothing);
    expect(find.text('المخزون'), findsOneWidget);

    await pumpSidebar(['dashboard']);
    expect(find.text('المخزون'), findsNothing);
  });
}
