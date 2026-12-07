import 'package:flutter/material.dart';

import 'app_scaffold_view.dart';
import 'widgets/notes_bell_button.dart';

/// واجهة الهيكل العام مع زر التنبيهات.
///
/// الشاشات تستخدم [AppScaffold]؛ أما الشاشات التي قد تنشئ دورة استيراد
/// (مثل شاشة الملاحظات) فتستخدم [AppScaffoldView] مباشرة.
class AppScaffold extends StatelessWidget {
  const AppScaffold({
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
  final String? subtitle;
  final Color? appBarBackgroundColor;
  final Color? titleColor;
  final Color? subtitleColor;
  final TextAlign? titleAlign;

  @override
  Widget build(BuildContext context) {
    return AppScaffoldView(
      title: title,
      body: body,
      fab: fab,
      subtitle: subtitle,
      appBarBackgroundColor: appBarBackgroundColor,
      titleColor: titleColor,
      subtitleColor: subtitleColor,
      titleAlign: titleAlign,
      actions: [
        const NotesBellButton(),
        if (actions != null) ...actions!,
      ],
    );
  }
}
