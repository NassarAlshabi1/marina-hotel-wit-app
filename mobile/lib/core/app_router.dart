import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../providers/auth_provider.dart';
import '../providers/backup_provider.dart' show driveLoginGateProvider;
import '../screens/ai/ai_chat_screen.dart';
import '../screens/auth/google_drive_login_screen.dart';
import '../screens/auth/login_screen.dart';
import '../screens/bookings/bookings_list.dart';
import '../screens/dashboard_screen.dart';
import '../screens/debts/debts_list.dart';
import '../screens/employees/employees_list.dart';
import '../screens/expenses/expenses_list.dart';
import '../screens/finance/finance_screen.dart';
import '../screens/information/information_screen.dart';
import '../screens/notes/notes_screen.dart';
import '../screens/payments/payments_main_screen.dart';
import '../screens/reports/reports_screen.dart';
import '../screens/rooms/rooms_list.dart';
import '../screens/security/blacklist_screen.dart';
import '../screens/settings/settings_screen.dart';
import 'home_shell.dart';

/// ✅ declarative routing (GoRouter) — بديل مُبدّل الشاشات اليدوي السابق
/// (RootRouter + HomeShell._currentRoute + _buildRoute switch).
///
/// البنية:
/// - `/loading`  شاشة انتظار استعادة الجلسة.
/// - `/login`    تسجيل الدخول المحلي/Appwrite.
/// - `/drive-login` بوابة تسجيل Google Drive (backup.requiresDriveLogin).
/// - ShellRoute يحتوي مسارات الوحدات الـ14 داخل [HomeShell] (AdminLayout).
///
/// إعادة التوجيه تعمل على تغيّر authProvider أو driveLoginGateProvider عبر
/// [refreshListenable] — بنفس سلوك RootRouter السابق (تلقائي عند نجاح الدخول).
final _rootNavigatorKey = GlobalKey<NavigatorState>(debugLabel: 'root');
final _shellNavigatorKey = GlobalKey<NavigatorState>(debugLabel: 'shell');

final appRouterProvider = Provider<GoRouter>((ref) {
  // إشعار GoRouter عند تغيّر حالة الجلسة لإعادة تقييم redirect.
  final refresh = ValueNotifier<int>(0);
  ref.listen(authProvider, (_, _) => refresh.value++);
  ref.listen(driveLoginGateProvider, (_, _) => refresh.value++);
  ref.onDispose(refresh.dispose);

  final router = GoRouter(
    navigatorKey: _rootNavigatorKey,
    initialLocation: '/dashboard',
    refreshListenable: refresh,
    debugLogDiagnostics: false,
    redirect: (context, state) {
      final auth = ref.read(authProvider);
      final requiresDriveLogin = ref.read(driveLoginGateProvider);
      final location = state.matchedLocation;

      // 1) أثناء استعادة الجلسة: شاشة انتظار فقط (كـ RootRouter السابق).
      if (auth.isRestoring) {
        return location == '/loading' ? null : '/loading';
      }
      // 2) غير مسجل + يتطلب تسجيل Drive: بوابة Google Drive.
      if (!auth.isAuthenticated && requiresDriveLogin) {
        return location == '/drive-login' ? null : '/drive-login';
      }
      // 3) غير مسجل: شاشة الدخول.
      if (!auth.isAuthenticated) {
        return location == '/login' ? null : '/login';
      }
      // 4) مسجل وتحاول فتح شاشات الجلسة: العودة للوحة التحكم.
      final isSessionRoute =
          location == '/login' || location == '/drive-login' ||
          location == '/loading';
      if (isSessionRoute) {
        return '/dashboard';
      }
      return null;
    },
    routes: [
      GoRoute(
        path: '/loading',
        builder: (context, state) => const _SessionLoadingScreen(),
      ),
      GoRoute(
        path: '/login',
        builder: (context, state) => const LoginScreen(),
      ),
      GoRoute(
        path: '/drive-login',
        builder: (context, state) => const GoogleDriveLoginScreen(),
      ),
      ShellRoute(
        navigatorKey: _shellNavigatorKey,
        builder: (context, state, child) => HomeShell(
          currentRoute: state.matchedLocation,
          child: child,
        ),
        routes: [
          GoRoute(
            path: '/dashboard',
            builder: (context, state) => const DashboardScreen(),
          ),
          GoRoute(
            path: '/rooms',
            builder: (context, state) => const RoomsListScreen(),
          ),
          GoRoute(
            path: '/bookings',
            builder: (context, state) => const BookingsListScreen(),
          ),
          GoRoute(
            path: '/payments',
            builder: (context, state) => const PaymentsMainScreen(),
          ),
          GoRoute(
            path: '/debts',
            builder: (context, state) => const DebtsListScreen(),
          ),
          GoRoute(
            path: '/employees',
            builder: (context, state) => const EmployeesListScreen(),
          ),
          GoRoute(
            path: '/expenses',
            builder: (context, state) => const ExpensesListScreen(),
          ),
          GoRoute(
            path: '/finance',
            builder: (context, state) => const FinanceScreen(),
          ),
          GoRoute(
            path: '/reports',
            builder: (context, state) => const ReportsScreen(),
          ),
          GoRoute(
            path: '/notes',
            builder: (context, state) => const NotesScreen(),
          ),
          GoRoute(
            path: '/blacklist',
            builder: (context, state) => const BlacklistScreen(),
          ),
          GoRoute(
            path: '/information',
            builder: (context, state) => const InformationScreen(),
          ),
          GoRoute(
            path: '/settings',
            builder: (context, state) => const SettingsScreen(),
          ),
          GoRoute(
            path: '/ai',
            builder: (context, state) => const AiChatScreen(),
          ),
        ],
      ),
    ],
  );

  ref.onDispose(router.dispose);
  return router;
});

/// شاشة انتظار استعادة الجلسة (كانت ضمن RootRouter سابقاً).
class _SessionLoadingScreen extends StatelessWidget {
  const _SessionLoadingScreen();

  @override
  Widget build(BuildContext context) {
    return const Directionality(
      textDirection: TextDirection.rtl,
      child: Scaffold(body: Center(child: CircularProgressIndicator())),
    );
  }
}
