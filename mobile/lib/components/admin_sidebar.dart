import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../providers/auth_provider.dart';
import 'shell_navigation.dart';

class AdminSidebar extends ConsumerWidget {
  const AdminSidebar({
    required this.currentRoute,
    required this.onRouteSelected,
    super.key,
  });
  final String currentRoute;
  final void Function(String) onRouteSelected;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final auth = ref.watch(authProvider);
    bool can(String key) {
      final u = auth.currentUser;
      if (u == null) {
        return false;
      }
      return u.canAccessModule(key);
    }

    const sidebarColor = Color(0xFF0F172A);
    const headerColor = Color(0xFF16213C);
    final cardOverlay = Colors.white.withValues(alpha: 0.08);
    final dividerColor = Colors.white.withValues(alpha: 0.12);
    // نص الشريط الجانبي أبيض ناصع دائمًا (خلفيته داكنة في الوضعين)؛
    // تمييز العنصر النشط بخلفية التحديد لا بتخفيف النص.
    const inactiveColor = Colors.white;

    return Container(
      width: 280,
      color: sidebarColor,
      child: Column(
        children: [
          Container(
            padding: const EdgeInsets.all(24),
            decoration: BoxDecoration(
              color: headerColor,
              border: Border(bottom: BorderSide(color: dividerColor)),
            ),
            child: Column(
              children: [
                // Logo section
                Row(
                  children: [
                    Container(
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: cardOverlay,
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: const Icon(
                        Icons.hotel,
                        color: Colors.white,
                        size: 32,
                      ),
                    ),
                    const SizedBox(width: 16),
                    const Expanded(
                      child: Text(
                        'فندق مارينا',
                        style: TextStyle(
                          color: Colors.white,
                          fontSize: 18,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 20),

                // User info section
                Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: cardOverlay,
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Row(
                    children: [
                      CircleAvatar(
                        backgroundColor: Colors.white.withValues(alpha: 0.2),
                        child: const Icon(Icons.person, color: Colors.white),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              auth.currentUser?.name ?? 'مستخدم',
                              style: const TextStyle(
                                color: Colors.white,
                                fontWeight: FontWeight.w600,
                                fontSize: 14,
                              ),
                            ),
                            Text(
                              auth.currentUser?.userType == 'admin'
                                  ? 'مدير النظام'
                                  : 'موظف',
                              style: const TextStyle(
                                color: inactiveColor,
                                fontSize: 12,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),

          // Menu Items - exactly matching PHP sidebar
          Expanded(
            child: ListView(
              padding: const EdgeInsets.symmetric(vertical: 16),
              children: [
                for (final destination in shellDestinations)
                  if (can(destination.permissionModule))
                    _buildMenuItem(
                      icon: destination.icon,
                      title: destination.title,
                      route: destination.route,
                      isActive: isActiveShellRoute(
                        currentRoute,
                        destination.route,
                      ),
                      onTap: () => onRouteSelected(destination.route),
                      context: context,
                    ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.all(12),
            child: _buildMenuItem(
              icon: Icons.logout,
              title: 'تسجيل الخروج',
              route: '/logout',
              isActive: false,
              onTap: () async {
                // إغلاق الدرج (هاتف) قبل تسجيل الخروج؛ على سطح
                // المكتب لا درج فهو بلا أثر.
                Scaffold.maybeOf(context)?.closeDrawer();
                await ref.read(authProvider.notifier).logout();
              },
              context: context,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildMenuItem({
    required IconData icon,
    required String title,
    required String route,
    required bool isActive,
    required VoidCallback onTap,
    BuildContext? context,
  }) {
    return Material(
      color: isActive
          ? Colors.white.withValues(alpha: 0.12)
          : Colors.transparent,
      borderRadius: BorderRadius.circular(8),
      child: ListTile(
        leading: Icon(
          icon,
          color: Colors.white,
        ),
        title: Text(
          title,
          style: TextStyle(
            color: Colors.white,
            fontWeight: isActive ? FontWeight.w600 : FontWeight.normal,
          ),
        ),
        // تمييز دلالي للعنصر الحالي (قارئ شاشة) فوق الخلفية والخط
        // العريض؛ الألوان صريحة فلا يغيّرها لون التحديد في الثيم.
        selected: isActive,
        onTap: () {
          // إغلاق الدرج دلالياً قبل التنقل: Navigator.pop كان يعتمد
          // على إدخال التاريخ المحلي للدرج وcanPop، ولو وُضعت
          // القائمة يوماً في مسار مدفوع لأخرج الشاشة نفسها.
          // على سطح المكتب لا درج مفتوح فالإغلاق بلا أثر.
          if (context != null) {
            Scaffold.maybeOf(context)?.closeDrawer();
          }
          onTap();
        },
        contentPadding: const EdgeInsets.symmetric(horizontal: 16),
        dense: true,
        hoverColor: Colors.white.withValues(alpha: 0.08),
        focusColor: Colors.white.withValues(alpha: 0.14),
        mouseCursor: SystemMouseCursors.click,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(8),
        ),
      ),
    );
  }
}
