import 'package:flutter/material.dart';

import '../utils/performance_monitor.dart';
import 'widgets/sync_action_button.dart';

/// الهيكل المرئي للشاشة (AppBar + body + FAB).
///
/// هذا الملف لا يستورد أي شاشة، لذلك يمكن لكل الشاشات استيراده
/// دون إنشاء دورة استيراد (import cycle).
class AppScaffoldView extends StatelessWidget {
  const AppScaffoldView({
    required this.title,
    required this.body,
    super.key,
    this.actions,
    this.fab,
    this.subtitle,
    this.appBarBackgroundColor,
    this.titleColor,
    this.subtitleColor,
    this.titleAlign,
  });
  final String title;
  final Widget body;
  final List<Widget>? actions;
  final Widget? fab;

  /// عنوان ثانوي يظهر أسفل العنوان الرئيسي في الـ AppBar
  /// (مثال: عنوان التقرير بخط أصغر وتوسيط)
  final String? subtitle;

  /// لون خلفية الـ AppBar (إذا لم يُحدد يستخدم لون الثيم)
  final Color? appBarBackgroundColor;

  /// لون العنوان الرئيسي
  final Color? titleColor;

  /// لون العنوان الثانوي
  final Color? subtitleColor;

  /// محاذاة العنوان الرئيسي (الافتراضي: توسيط)
  /// استخدم TextAlign.end للمحاذاة اليمنى في RTL
  final TextAlign? titleAlign;

  @override
  Widget build(BuildContext context) {
    final isLightBg =
        appBarBackgroundColor != null &&
        appBarBackgroundColor!.computeLuminance() > 0.5;

    return Directionality(
      textDirection: TextDirection.rtl,
      child: Scaffold(
        appBar: AppBar(
          toolbarHeight: subtitle != null ? 64 : null,
          backgroundColor: appBarBackgroundColor,
          foregroundColor: isLightBg ? Colors.black87 : null,
          elevation: appBarBackgroundColor != null ? 1 : null,
          title: subtitle != null
              ? Column(
                  crossAxisAlignment: titleAlign == TextAlign.end
                      ? CrossAxisAlignment.end
                      : CrossAxisAlignment.center,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      title,
                      textAlign: titleAlign ?? TextAlign.center,
                      style: TextStyle(
                        fontSize: 17,
                        fontWeight: FontWeight.bold,
                        color:
                            titleColor ??
                            (isLightBg ? Colors.black : Colors.white),
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      subtitle!,
                      style: TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w600,
                        color:
                            subtitleColor ??
                            (isLightBg ? Colors.black54 : Colors.white70),
                      ),
                    ),
                  ],
                )
              : Text(title),
          actions: [
            const SyncActionButton(),
            if (actions != null) ...actions!,
          ],
        ),
        body: SafeArea(
          child: PerformanceInspector(name: title, child: body),
        ),
        floatingActionButton: fab,
      ),
    );
  }
}
