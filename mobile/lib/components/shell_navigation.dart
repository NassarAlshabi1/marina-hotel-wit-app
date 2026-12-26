import 'package:flutter/material.dart';

/// مصدر واحد لتنقّل هيكل التطبيق (HomeShell): وجهات القائمة الجانبية
/// وربط كل مسار بوحدة الصلاحية التي تحرسه.
///
/// قبل هذا الربط كان حارس الصفحة في HomeShell يفحص
/// `permissions.contains(routeKey)` حرفياً، بينما القائمة تفحص
/// `canAccessModule` — فمن يملك `debts.settle` أو `rooms.view` يرى
/// العنصر ثم يجد «ليس لديك صلاحية»، ومن يملك `settings` يرى
/// «القائمة السوداء» و«المساعد الذكي» ولا يفتحان لأن لا وحدة صلاحية
/// باسم `blacklist`/`ai` في الكتالوج (تُنقّى من الحساب أصلاً).
/// القاعدة الآن: القائمة والحارس يفحصان الوحدة نفسها بـ
/// `canAccessModule`، و`blacklist`/`ai` محروستان بوحدة `settings`
/// كما كانت القائمة تعرضهما.

/// مسار لوحة التحكم — وجهة العودة من أي شاشة فرعية في الجذر.
const String shellDashboardRoute = '/dashboard';

class ShellDestination {
  const ShellDestination({
    required this.route,
    required this.permissionModule,
    required this.title,
    required this.icon,
  });

  final String route;

  /// وحدة الصلاحية في `PermissionCatalog` التي تُظهر العنصر وتفتح الصفحة.
  final String permissionModule;
  final String title;
  final IconData icon;
}

/// وجهات القائمة الجانبية بترتيب عرضها. «الموظفون» ليست هنا عمداً
/// (أُزيلت من الشريط الجانبي بقرار سابق وتُدار من الإعدادات)،
/// لكن مسارها يبقى صالحاً ومحروساً أدناه.
const List<ShellDestination> shellDestinations = [
  ShellDestination(
    route: '/dashboard',
    permissionModule: 'dashboard',
    title: 'لوحة التحكم',
    icon: Icons.dashboard,
  ),
  ShellDestination(
    route: '/rooms',
    permissionModule: 'rooms',
    title: 'إدارة الغرف',
    icon: Icons.bed,
  ),
  ShellDestination(
    route: '/bookings',
    permissionModule: 'bookings',
    title: 'إدارة الحجوزات',
    icon: Icons.assignment,
  ),
  ShellDestination(
    route: '/payments',
    permissionModule: 'payments',
    title: 'إدارة المدفوعات',
    icon: Icons.attach_money,
  ),
  ShellDestination(
    route: '/debts',
    permissionModule: 'debts',
    title: 'الديون',
    icon: Icons.account_balance,
  ),
  ShellDestination(
    route: '/expenses',
    permissionModule: 'expenses',
    title: 'إدارة المصروفات',
    icon: Icons.receipt_long,
  ),
  // المخزون مدخل علوي كنظيره في Kotlin (بعد المصروفات)، محروس
  // بوحدة صلاحية inventory نفسها في القائمة والحارس.
  ShellDestination(
    route: '/inventory',
    permissionModule: 'inventory',
    title: 'المخزون',
    icon: Icons.inventory_2,
  ),
  ShellDestination(
    route: '/finance',
    permissionModule: 'finance',
    title: 'الصندوق والمالية',
    icon: Icons.account_balance_wallet,
  ),
  ShellDestination(
    route: '/reports',
    permissionModule: 'reports',
    title: 'التقارير',
    icon: Icons.bar_chart,
  ),
  ShellDestination(
    route: '/notes',
    permissionModule: 'notes',
    title: 'الملاحظات والتنبيهات',
    icon: Icons.note,
  ),
  ShellDestination(
    route: '/blacklist',
    permissionModule: 'settings',
    title: 'القائمة السوداء',
    icon: Icons.gavel,
  ),
  ShellDestination(
    route: '/information',
    permissionModule: 'information',
    title: 'سجل المعلومية',
    icon: Icons.badge,
  ),
  ShellDestination(
    route: '/ai',
    permissionModule: 'settings',
    title: 'المساعد الذكي',
    icon: Icons.smart_toy,
  ),
  ShellDestination(
    route: '/settings',
    permissionModule: 'settings',
    title: 'الإعدادات',
    icon: Icons.settings,
  ),
];

/// كل مسارات الجذر الصالحة ووحدة صلاحية كلٍّ منها (يشمل `/employees`
/// غير المعروض في القائمة).
const Map<String, String> shellRoutePermissionModules = {
  '/dashboard': 'dashboard',
  '/rooms': 'rooms',
  '/bookings': 'bookings',
  '/payments': 'payments',
  '/debts': 'debts',
  '/employees': 'employees',
  '/expenses': 'expenses',
  '/inventory': 'inventory',
  '/finance': 'finance',
  '/reports': 'reports',
  '/notes': 'notes',
  '/blacklist': 'settings',
  '/information': 'information',
  '/settings': 'settings',
  '/ai': 'settings',
};

/// وحدة الصلاحية الحارسة لمسار جذر، أو null لمسار غير معروف.
String? permissionModuleForRoute(String route) =>
    shellRoutePermissionModules[route];

/// هل [currentRoute] هو وجهة [destinationRoute] أو فرع منها؟
/// حدّ `/` يمنع مطابقة بادئة غريبة (`/ai` لا يطابق `/air`).
bool isActiveShellRoute(String currentRoute, String destinationRoute) =>
    currentRoute == destinationRoute ||
    currentRoute.startsWith('$destinationRoute/');

/// حارس مغادرة تسجّله شاشة الجسم الحالية (مثل سجل المعلومية عند
/// تغييرات غير مزامنة): يعيد true إن اعترض المغادرة (وعرض تأكيده)،
/// ويستدعي [proceed] عند قبول المستخدم المغادرة فتتم الوجهة
/// المطلوبة نفسها — عودةً إلى Dashboard أو اختياراً من القائمة —
/// دون دفع نسخ أو إخراج من التطبيق.
typedef ShellBackVeto = bool Function(VoidCallback proceed);

/// يتيح لشاشة الجسم تسجيل حارس مغادرة لدى AdminLayout، المالك
/// الوحيد لقرار العودة/الاختيار في مسار الجذر.
class ShellNavigationScope extends InheritedWidget {
  const ShellNavigationScope({
    required this.registerVeto,
    required this.unregisterVeto,
    required super.child,
    super.key,
  });

  final void Function(ShellBackVeto veto) registerVeto;
  final void Function(ShellBackVeto veto) unregisterVeto;

  static ShellNavigationScope? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<ShellNavigationScope>();

  @override
  bool updateShouldNotify(ShellNavigationScope oldWidget) =>
      registerVeto != oldWidget.registerVeto ||
      unregisterVeto != oldWidget.unregisterVeto;
}
