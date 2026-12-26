import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../providers/auth_provider.dart';
import '../services/telegram/telegram_config.dart';
import '../services/telegram/telegram_config_sync_service.dart';
import '../utils/performance_monitor.dart';
import '../utils/theme.dart';
import 'admin_sidebar.dart';
import 'shell_navigation.dart';
import 'telegram_first_setup_dialog.dart';

class AdminLayout extends ConsumerStatefulWidget {
  const AdminLayout({
    required this.body,
    required this.currentRoute,
    super.key,
    this.title,
    this.actions,
    this.floatingActionButton,
    this.appBar,
    this.onRouteSelected,
  });
  final Widget body;
  final String currentRoute;
  final String? title;
  final List<Widget>? actions;
  final Widget? floatingActionButton;
  final PreferredSizeWidget? appBar;
  final void Function(String)? onRouteSelected;

  @override
  ConsumerState<AdminLayout> createState() => _AdminLayoutState();
}

class _AdminLayoutState extends ConsumerState<AdminLayout> {
  /// حراس مغادرة شاشة الجسم الحالية (انظر ShellBackVeto).
  final Set<ShellBackVeto> _backVetoes = {};

  /// لمعرفة هل الدرج مفتوح عند العودة: PopScope يعترض العودة قبل
  /// إدخال التاريخ المحلي للدرج، فبدون هذا الفحص تذهب العودة من
  /// شاشة فرعية والدرج مفتوح إلى Dashboard والدرج فوقها، بدل
  /// إغلاق الدرج والبقاء في الشاشة.
  final GlobalKey<ScaffoldState> _mobileScaffoldKey =
      GlobalKey<ScaffoldState>();

  void _registerVeto(ShellBackVeto veto) => _backVetoes.add(veto);
  void _unregisterVeto(ShellBackVeto veto) => _backVetoes.remove(veto);

  /// طلب الانتقال لوجهة جذر — من القائمة أو عودةً إلى Dashboard.
  /// اختيار الوجهة الحالية بلا أثر (لا إعادة بناء ولا تكديس)،
  /// وحارس مغادرة معترض يوقف الانتقال حتى يقبله المستخدم فتتم
  /// الوجهة المطلوبة نفسها.
  void _requestRoute(String route) {
    if (route == widget.currentRoute || widget.onRouteSelected == null) {
      return;
    }
    void proceed() => widget.onRouteSelected?.call(route);
    for (final veto in List<ShellBackVeto>.of(_backVetoes)) {
      if (veto(proceed)) return;
    }
    proceed();
  }

  /// فحص الإعداد الأول مرة واحدة في عمر العملية حتى لا تتكرر
  /// الحوارات مع إعادة بناء التخطيط أو التنقل بين الشاشات.
  static bool _telegramSetupCheckStarted = false;

  @override
  void initState() {
    super.initState();
    if (!_telegramSetupCheckStarted) {
      _telegramSetupCheckStarted = true;
      // بعد أول إطار وبعد الدخول: إعداد Telegram اختياري قابل
      // للتخطي ولا يمنع الدخول أو العمل دون اتصال.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) unawaited(_fetchTelegramConfigOnce());
      });
    }
  }

  /// جلب إعداد Telegram مرة واحدة لكل تثبيت/حساب بعد الدخول —
  /// كل الأدوار حتى يعمل الإرسال والتقرير تلقائياً. حوار الإدخال
  /// الأول للمدير فقط عند غياب الإعداد الخادمي؛ الموظف لا يراه.
  /// فشل الشبكة يعيد المحاولة في تشغيل لاحق دون منع الأوفلاين.
  Future<void> _fetchTelegramConfigOnce() async {
    try {
      final user = ref.read(authProvider).currentUser;
      if (user == null) return;
      final accountKey = TelegramConfigSyncService.accountKeyFor(
        cloudUserId: user.cloudUserId,
        username: user.username,
        isManager: user.canManageTelegramConfig,
      );
      final result = await TelegramConfigSyncService.instance.fetchOnce(
        accountKey: accountKey,
        isManager: user.canManageTelegramConfig,
      );
      if (!mounted || !user.canManageTelegramConfig) return;
      if (result != TelegramConfigSyncResult.notConfigured &&
          result != TelegramConfigSyncResult.retryLater) {
        return;
      }
      if (await TelegramConfig.isConfigured() ||
          await TelegramConfig.isFirstSetupHandled()) {
        return;
      }
      if (mounted) {
        await TelegramFirstSetupDialog.show(context, accountKey: accountKey);
      }
    } catch (_) {
      // إعداد Telegram اختياري — أي فشل لا يعطّل الدخول أو الأوفلاين.
    }
  }

  @override
  Widget build(BuildContext context) {
    final body = widget.body;
    final currentRoute = widget.currentRoute;
    final title = widget.title;
    final actions = widget.actions;
    final floatingActionButton = widget.floatingActionButton;
    final appBar = widget.appBar;
    final isTablet = MediaQuery.of(context).size.width >= 768;

    // زر/إيماءة العودة في مسار الجذر: من أي شاشة فرعية تعود إلى
    // Dashboard بدل الخروج من التطبيق (الجسم يُستبدل بالمسار فلا
    // يوجد مسار مدفوع يُخرج). على Dashboard نفسها، أو بلا صلاحية
    // Dashboard، أو بلا معالج تنقل: تُترك العودة للنظام (خروج).
    // الشاشات المدفوعة فوق الجذر مسارات مستقلة فعودتها تخرجها هي
    // أولاً ولا تصل هنا؛ والدرج المفتوح يُغلق أولاً في المعالج أدناه.
    final canAccessDashboard =
        ref.watch(authProvider).currentUser?.canAccessModule('dashboard') ??
        false;
    final canPopRoot =
        currentRoute == shellDashboardRoute ||
        widget.onRouteSelected == null ||
        !canAccessDashboard;

    final Widget layout;
    if (isTablet) {
      // Desktop/Tablet layout with sidebar (like PHP admin)
      layout = Directionality(
        textDirection: TextDirection.rtl,
        child: Scaffold(
          body: Row(
            children: [
              AdminSidebar(
                currentRoute: currentRoute,
                onRouteSelected: _requestRoute,
              ),
              Expanded(
                child: Column(
                  children: [
                    if (widget.title != null || actions != null)
                      _buildTopBar(context),
                    Expanded(
                      child: ColoredBox(
                        color: Theme.of(context).scaffoldBackgroundColor,
                        child: PerformanceInspector(
                          name: title ?? currentRoute,
                          child: body,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          floatingActionButton: floatingActionButton,
        ),
      );
    } else {
      // Mobile layout with drawer
      layout = Directionality(
        textDirection: TextDirection.rtl,
        child: Scaffold(
          key: _mobileScaffoldKey,
          appBar: appBar ?? _buildMobileAppBar(context),
          drawer: AdminSidebar(
            currentRoute: currentRoute,
            onRouteSelected: _requestRoute,
          ),
          body: ColoredBox(
            color: Theme.of(context).scaffoldBackgroundColor,
            child: PerformanceInspector(
              name: title ?? currentRoute,
              child: body,
            ),
          ),
          floatingActionButton: floatingActionButton,
        ),
      );
    }

    return PopScope(
      canPop: canPopRoot,
      onPopInvokedWithResult: (didPop, result) {
        if (didPop) return;
        final scaffold = _mobileScaffoldKey.currentState;
        if (scaffold != null && scaffold.isDrawerOpen) {
          scaffold.closeDrawer();
          return;
        }
        _requestRoute(shellDashboardRoute);
      },
      child: ShellNavigationScope(
        registerVeto: _registerVeto,
        unregisterVeto: _unregisterVeto,
        child: layout,
      ),
    );
  }

  Widget _buildTopBar(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return Container(
      height: 60,
      decoration: BoxDecoration(
        color: isDark ? const Color(0xFF1E1E1E) : Colors.white,
        border: Border(
          bottom: BorderSide(
            color: isDark ? const Color(0xFF3D2048) : const Color(0xFFE0D0EA),
          ),
        ),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: isDark ? 0.3 : 0.05),
            blurRadius: 4,
            offset: const Offset(0, 2),
          ),
        ],
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 24),
        child: Row(
          children: [
            Expanded(
              child: widget.title != null
                  ? Text(
                      widget.title!,
                      style: TextStyle(
                        fontSize: 20,
                        fontWeight: FontWeight.w600,
                        // نص ليلي أبيض ناصع بقرار المالك.
                        color: isDark ? Colors.white : AppColors.textPrimary,
                      ),
                    )
                  : const SizedBox.shrink(),
            ),
            if (widget.actions != null) ...widget.actions!,
          ],
        ),
      ),
    );
  }

  PreferredSizeWidget _buildMobileAppBar(BuildContext context) {
    return AppBar(
      title: widget.title != null
          ? Text(widget.title!)
          : const Text('فندق مارينا'),
      backgroundColor: AppColors.primaryColor,
      foregroundColor: Colors.white,
      elevation: 0,
      // ✅ إصلاح: titleTextStyle من الثيم يضع color=textPrimary (أسود)
      // لكن الخلفية primaryColor (أزرق غامق) → نص أبيض إجباري
      titleTextStyle: const TextStyle(
        color: Colors.white,
        fontSize: 18,
        fontWeight: FontWeight.w700,
        fontFamily: 'Tajawal',
      ),
      iconTheme: const IconThemeData(color: Colors.white),
      actions: [if (widget.actions != null) ...widget.actions!],
    );
  }
}

// Bootstrap-like components for matching PHP design
class AdminCard extends StatelessWidget {
  const AdminCard({
    required this.child,
    super.key,
    this.padding,
    this.color,
    this.elevation,
    this.title,
    this.trailing,
  });
  final Widget child;
  final EdgeInsets? padding;
  final Color? color;
  final double? elevation;
  final String? title;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return Card(
      elevation: elevation ?? 1,
      color: color ?? (isDark ? const Color(0xFF1E1E1E) : Colors.white),
      margin: const EdgeInsets.all(8),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (title != null) ...[
            Container(
              padding: const EdgeInsets.all(16),
              decoration: BoxDecoration(
                color: isDark ? const Color(0xFF2C1E38) : AppColors.lightGray,
                borderRadius: const BorderRadius.only(
                  topLeft: Radius.circular(8),
                  topRight: Radius.circular(8),
                ),
              ),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      title!,
                      style: const TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  if (trailing != null) trailing!,
                ],
              ),
            ),
          ],
          Padding(padding: padding ?? const EdgeInsets.all(16), child: child),
        ],
      ),
    );
  }
}

class StatCard extends StatelessWidget {
  const StatCard({
    required this.title,
    required this.value,
    required this.icon,
    required this.color,
    super.key,
    this.subtitle,
  });
  final String title;
  final String value;
  final IconData icon;
  final Color color;
  final String? subtitle;

  @override
  Widget build(BuildContext context) {
    return Card(
      elevation: 2,
      margin: const EdgeInsets.all(8),
      child: Container(
        padding: const EdgeInsets.all(20),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(8),
          gradient: LinearGradient(
            begin: Alignment.topRight,
            end: Alignment.bottomLeft,
            colors: [color, color.withValues(alpha: 0.8)],
          ),
        ),
        child: Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    value,
                    style: const TextStyle(
                      fontSize: 28,
                      fontWeight: FontWeight.bold,
                      color: Colors.white,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    title,
                    style: const TextStyle(
                      fontSize: 14,
                      color: Colors.white,
                    ),
                  ),
                  if (subtitle != null) ...[
                    const SizedBox(height: 4),
                    Text(
                      subtitle!,
                      style: const TextStyle(
                        fontSize: 12,
                        color: Colors.white,
                      ),
                    ),
                  ],
                ],
              ),
            ),
            Container(
              padding: const EdgeInsets.all(16),
              decoration: BoxDecoration(
                color: Colors.white.withValues(alpha: 0.2),
                borderRadius: BorderRadius.circular(12),
              ),
              child: Icon(icon, size: 32, color: Colors.white),
            ),
          ],
        ),
      ),
    );
  }
}

class AdminTable extends StatefulWidget {
  const AdminTable({
    required this.headers,
    required this.rows,
    super.key,
    this.striped = true,
    this.bordered = true,
    this.rowsPerPage = 50,
  });
  final List<String> headers;
  final List<List<Widget>> rows;
  final bool striped;
  final bool bordered;
  final int rowsPerPage;

  @override
  State<AdminTable> createState() => _AdminTableState();
}

class _AdminTableState extends State<AdminTable> {
  int _currentPage = 0;

  @override
  Widget build(BuildContext context) {
    final totalRows = widget.rows.length;
    final totalPages = (totalRows / widget.rowsPerPage).ceil();
    final startIndex = _currentPage * widget.rowsPerPage;
    final endIndex = (startIndex + widget.rowsPerPage).clamp(0, totalRows);
    final visibleRows = widget.rows.sublist(startIndex, endIndex);

    return Column(
      children: [
        if (totalRows > widget.rowsPerPage)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text(
                  'عرض ${startIndex + 1}-$endIndex من $totalRows',
                  style: TextStyle(
                    fontSize: 12,
                    color: Theme.of(context).brightness == Brightness.dark
                        ? Colors.white
                        : Colors.grey,
                  ),
                ),
                Row(
                  children: [
                    IconButton(
                      icon: const Icon(Icons.chevron_right, size: 20),
                      onPressed: _currentPage > 0
                          ? () => setState(() => _currentPage--)
                          : null,
                      tooltip: 'السابق',
                      padding: EdgeInsets.zero,
                      constraints: const BoxConstraints(
                        minWidth: MarinaTouchTarget.min,
                        minHeight: MarinaTouchTarget.min,
                      ),
                    ),
                    Text(
                      '${_currentPage + 1}/$totalPages',
                      style: const TextStyle(fontSize: 12),
                    ),
                    IconButton(
                      icon: const Icon(Icons.chevron_left, size: 20),
                      onPressed: _currentPage < totalPages - 1
                          ? () => setState(() => _currentPage++)
                          : null,
                      tooltip: 'التالي',
                      padding: EdgeInsets.zero,
                      constraints: const BoxConstraints(
                        minWidth: MarinaTouchTarget.min,
                        minHeight: MarinaTouchTarget.min,
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: DataTable(
            headingRowColor: WidgetStateProperty.all(
              Theme.of(context).brightness == Brightness.dark
                  ? const Color(0xFF2C1E38)
                  : AppColors.darkGray,
            ),
            // أبيض ناصع في الوضعين (خلفية العنوان داكنة دائمًا).
            headingTextStyle: const TextStyle(
              color: Colors.white,
              fontWeight: FontWeight.w600,
            ),
            decoration: widget.bordered
                ? BoxDecoration(
                    border: Border.all(
                      color: Theme.of(context).brightness == Brightness.dark
                          ? const Color(0xFF3D2048)
                          : AppColors.lightGray,
                    ),
                    borderRadius: BorderRadius.circular(8),
                  )
                : null,
            columns: widget.headers
                .map((header) => DataColumn(label: Text(header)))
                .toList(),
            rows: visibleRows
                .asMap()
                .entries
                .map(
                  (entry) => DataRow(
                    color: widget.striped && (startIndex + entry.key).isOdd
                        ? WidgetStateProperty.all(
                            AppColors.lightGray.withValues(alpha: 0.3),
                          )
                        : null,
                    cells: entry.value.map(DataCell.new).toList(),
                  ),
                )
                .toList(),
          ),
        ),
      ],
    );
  }
}

class StatusBadge extends StatelessWidget {
  const StatusBadge({required this.text, required this.color, super.key});

  factory StatusBadge.success(String text) {
    return StatusBadge(text: text, color: Colors.green);
  }

  factory StatusBadge.danger(String text) {
    return StatusBadge(text: text, color: Colors.red);
  }

  factory StatusBadge.warning(String text) {
    return StatusBadge(text: text, color: Colors.orange);
  }

  factory StatusBadge.info(String text) {
    return StatusBadge(text: text, color: Colors.blue);
  }
  final String text;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      decoration: BoxDecoration(
        color: color,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Text(
        text,
        style: const TextStyle(
          color: Colors.white,
          fontSize: 12,
          fontWeight: FontWeight.w500,
        ),
      ),
    );
  }
}
