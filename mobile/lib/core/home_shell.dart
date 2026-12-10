import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../components/admin_layout.dart';
import '../providers/auth_provider.dart';
import '../providers/repository_providers.dart' show simpleNotesUnreadCountProvider;

/// غلاف التطبيق الرئيسي (ShellRoute) — يبني [AdminLayout] حول محتوى المسار
/// الحالي القادم من GoRouter بدلاً من مُبدّل الشاشات اليدوي السابق.
///
/// ✅ declarative routing (GoRouter): التنقل يتم عبر `context.go(route)`،
/// والمسار الحالي يأتي من `state.matchedLocation` في [app_router.dart].
class HomeShell extends ConsumerWidget {
  const HomeShell({
    required this.currentRoute,
    required this.child,
    super.key,
  });

  /// المسار الحالي من GoRouter (مثل `/dashboard`).
  final String currentRoute;

  /// محتوى المسار المُبنى lazy من GoRouter.
  final Widget child;

  /// خريطة المسار → مفتاح الوحدة المستخدم في فحص الصلاحيات.
  static const _moduleByRoute = <String, String>{
    '/dashboard': 'dashboard',
    '/rooms': 'rooms',
    '/bookings': 'bookings',
    '/payments': 'payments',
    '/debts': 'debts',
    '/employees': 'employees',
    '/expenses': 'expenses',
    '/finance': 'finance',
    '/reports': 'reports',
    '/notes': 'notes',
    '/blacklist': 'blacklist',
    '/information': 'information',
    '/settings': 'settings',
    '/ai': 'ai',
  };

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final auth = ref.watch(authProvider);
    final module = _moduleByRoute[currentRoute] ?? 'dashboard';
    final allowed = auth.currentUser?.canAccessModule(module) ?? false;
    final body = allowed
        ? child
        : const Center(child: Text('ليس لديك صلاحية لعرض هذه الصفحة'));

    final actions = _buildGlobalActions(context, ref);

    return AdminLayout(
      currentRoute: currentRoute,
      body: body,
      actions: actions,
      onRouteSelected: (route) => context.go(route),
    );
  }

  List<Widget> _buildGlobalActions(BuildContext context, WidgetRef ref) {
    final unreadCountAsync = ref.watch(simpleNotesUnreadCountProvider);
    final unreadCount = unreadCountAsync.maybeWhen(
      data: (count) => count,
      orElse: () => 0,
    );
    final hasUnread = unreadCount > 0;

    return [
      IconButton(
        onPressed: () {
          // go بدل push: تبديل محتوى الغلاف (بدون تركيب غلاف ثانٍ فوق
          // الحالي) — يتوافق مع بقية التنقل عبر GoRouter ويحافظ على
          // دورة حياة شاشة لوحة التحكم (autoDispose providers).
          context.go('/notes');
        },
        tooltip: 'التنبيهات',
        icon: Stack(
          clipBehavior: Clip.none,
          children: [
            Icon(
              hasUnread ? Icons.notifications_active : Icons.notifications_none,
            ),
            if (hasUnread)
              Positioned(
                right: -2,
                top: -2,
                child: Container(
                  padding: const EdgeInsets.all(4),
                  decoration: const BoxDecoration(
                    color: Colors.red,
                    shape: BoxShape.circle,
                  ),
                  constraints: const BoxConstraints(
                    minWidth: 16,
                    minHeight: 16,
                  ),
                  child: Text(
                    unreadCount > 9 ? '9+' : '$unreadCount',
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 10,
                      fontWeight: FontWeight.bold,
                    ),
                    textAlign: TextAlign.center,
                  ),
                ),
              ),
          ],
        ),
      ),
    ];
  }
}
