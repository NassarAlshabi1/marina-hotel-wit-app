import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

/// نقاط الانقطاع الاستجابية للتطبيق.
///
/// القاعدة: العرض < [tablet] هو مسار الهاتف (لا يُلمس)، والأعرض هو مسار
/// اللوحي/سطح المكتب الذي يبنيه `AdminLayout` أصلاً. كل الاستدعاءات
/// يجب أن تحافظ على ناتج الهاتف نفسه تحت [tablet] حتى لا تنكسر شاشات
/// الموبايل.
class AppBreakpoints {
  AppBreakpoints._();

  /// حد الهاتف/اللوحي — مطابق لشرط `AdminLayout` الحالي (768).
  static const double tablet = 768;

  /// عرض كافٍ ليُعتبر «سطح مكتب» (نافذة ويندوز/شاشة عريضة).
  static const double desktop = 1100;

  /// أقصى عرض لمنطقة المحتوى على الشاشات الواسعة — يبقي النماذج
  /// والقوائم مقروءة بدل التمدد على كامل الشاشة.
  static const double contentMaxWidth = 1400;
}

/// مساعدات قياس العرض على `BuildContext`.
extension ResponsiveContext on BuildContext {
  double get screenWidth => MediaQuery.sizeOf(this).width;

  /// مسار اللوحي/سطح المكتب (نفس شرط `AdminLayout`).
  bool get isWide => screenWidth >= AppBreakpoints.tablet;

  /// نافذة سطح مكتب/شاشة عريضة.
  bool get isDesktop => screenWidth >= AppBreakpoints.desktop;

  /// عدد أعمدة تكيفي للشبكات: يُرجع [mobile] حرفياً تحت حد اللوحي
  /// (سلوك الهاتف الحالي بلا تغيير)، وفوقه يوسع الأعمدة بما يسمح به
  /// العرض بحيث لا يقل عرض العمود عن [itemMinWidth] ولا يتجاوز العدد
  /// [max].
  int adaptiveColumns({
    required int mobile,
    double itemMinWidth = 220,
    int max = 8,
    double? availableWidth,
  }) {
    if (!isWide) {
      return mobile;
    }
    // العرض الفعلي للحاوية (بعد السايدبار والحشوات) هو المرجع على
    // سطح المكتب؛ عرض الشاشة وحده يضخّم الأعمدة فتصغر البطاقات عن
    // itemMinWidth المقصود.
    final width =
        (availableWidth != null &&
            availableWidth.isFinite &&
            availableWidth > 0)
        ? availableWidth
        : screenWidth;
    // ✅ (مطابقة بيانات المزامنة 2026-11-29 — فرع الأداء)
    // حامي القيم الغير صالحة: عرض عنصر 0 يجعل
    // القسمة لا نهاية (∞) فيرمي floor استثناءً
    // — الرجوع لعدد الهاتف.
    if (!itemMinWidth.isFinite || itemMinWidth <= 0 || max <= 0) {
      return mobile;
    }
    final cols = (width / itemMinWidth).floor();
    return cols < mobile ? mobile : (cols > max ? max : cols);
  }
}

/// حاوية المحتوى على الشاشات الواسعة: يمركز المحتوى ويحدّ عرضه بـ
/// [AppBreakpoints.contentMaxWidth] مع هامش جانبي. تحت حد اللوحي يعيد
/// [child] كما هو — لا أثر على الهاتف.
class ResponsiveContent extends StatelessWidget {
  const ResponsiveContent({required this.child, super.key, this.maxWidth});

  final Widget child;
  final double? maxWidth;

  @override
  Widget build(BuildContext context) {
    if (!context.isWide) {
      return child;
    }
    // خلفية ممتدة لكامل النافذة حتى لا تطفو منطقة المحتوى المحدودة
    // فوق لون مختلف في الوضع الليلي/الشاشات فائقة العرض.
    return ColoredBox(
      color: Theme.of(context).scaffoldBackgroundColor,
      child: Align(
        alignment: Alignment.topCenter,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 24),
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxWidth: maxWidth ?? AppBreakpoints.contentMaxWidth,
            ),
            child: child,
          ),
        ),
      ),
    );
  }
}

/// سلوك تمرير سطح المكتب: سحب بالفأرة ولوحة اللمس إضافة للمس،
/// مع إبقاء فيزياء المنصة الافتراضية.
class AppScrollBehavior extends MaterialScrollBehavior {
  const AppScrollBehavior();

  @override
  Set<PointerDeviceKind> get dragDevices => const {
    PointerDeviceKind.touch,
    PointerDeviceKind.mouse,
    PointerDeviceKind.trackpad,
    PointerDeviceKind.stylus,
    PointerDeviceKind.invertedStylus,
  };
}

/// اختصار بحث سطح المكتب Ctrl+K / Cmd+K حول الهيكل الرئيسي.
class DesktopSearchShortcuts extends StatelessWidget {
  const DesktopSearchShortcuts({
    required this.onSearch,
    required this.child,
    super.key,
  });

  final VoidCallback onSearch;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.keyK, control: true): onSearch,
        const SingleActivator(LogicalKeyboardKey.keyK, meta: true): onSearch,
      },
      child: Focus(autofocus: true, child: child),
    );
  }
}

/// Bottom sheet بعرض مقروء على النوافذ الواسعة؛ ثيم Material2 لا
/// يطبّق قيود العرض، فالقيود تمر صراحة هنا. الهاتف كما هو.
Future<T?> showAppModalBottomSheet<T>({
  required BuildContext context,
  required WidgetBuilder builder,
  bool isScrollControlled = false,
  Color? backgroundColor,
  ShapeBorder? shape,
}) {
  return showModalBottomSheet<T>(
    context: context,
    builder: builder,
    isScrollControlled: isScrollControlled,
    backgroundColor: backgroundColor,
    shape: shape,
    constraints: context.isWide ? const BoxConstraints(maxWidth: 760) : null,
  );
}
