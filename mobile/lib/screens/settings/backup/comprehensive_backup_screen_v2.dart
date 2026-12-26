import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../components/app_scaffold.dart';
import '../../../core/core.dart';
import '../../../providers/auth_provider.dart';
import 'tabs/cloudflare_d1_tab.dart';
import 'tabs/local_backups_tab.dart';

/// Comprehensive Backup Screen - الشاشة الرئيسية للنسخ الاحتياطي
///
/// ✅ تحسين (audit agent-9):
/// تم إزالة تبويب "نظرة عامة" (كان mock ببيانات hardcoded من 2024-01-29)
/// وتبويب "إدارة الملفات" (كان mock بأزرار لا تعمل).
/// الآن الشاشة تحتوي فقط على التبويبات الوظيفية (3 تبويبات):
/// - Appwrite: إنشاء ورفع نسخة إدارية إلى الخادم المعتمد
/// - Cloudflare D1: رفع جداول النطاق الافتراضي للمزامنة (24 كياناً
///   + تجسيد blacklist الافتراضي) إلى D1 — لا يرفع قاعدة البيانات كاملة
/// - النسخ المحلية: للنسخ على الجهاز
///
/// كما تم:
/// - إزالة زر التحديث الذي كان يعرض snackbar كاذب دون فعل شيء
/// - إزالة عنصر "إعدادات النسخ الاحتياطي" من القائمة (كان لا يقوم بأي شيء)
/// - إبقاء "مساعدة" و"حول" فقط
class ComprehensiveBackupScreen extends ConsumerStatefulWidget {
  const ComprehensiveBackupScreen({super.key});

  @override
  ConsumerState<ComprehensiveBackupScreen> createState() =>
      _ComprehensiveBackupScreenState();
}

class _ComprehensiveBackupScreenState
    extends ConsumerState<ComprehensiveBackupScreen>
    with SingleTickerProviderStateMixin {
  late TabController _tabController;

  @override
  void initState() {
    super.initState();
    _tabController = TabController(length: 2, vsync: this);
  }

  @override
  void dispose() {
    _tabController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // بوابة مدير دفاعية كKotlin (adminOnly): حتى لو وُصلت الشاشة
    // من مسار آخر، النسخ/الاستعادة لا تُعرض لغير المدير.
    final isAdmin = ref.watch(authProvider).currentUser?.isAdmin ?? false;
    if (!isAdmin) {
      return const AppScaffold(
        title: 'النسخ الاحتياطي',
        body: Center(
          child: Padding(
            padding: EdgeInsets.all(24),
            child: Text(
              'النسخ الاحتياطي والاستعادة للمدير فقط',
              textAlign: TextAlign.center,
            ),
          ),
        ),
      );
    }
    return AppScaffold(
      title: 'النسخ الاحتياطي',
      actions: [
        IconButton(
          onPressed: _showHelpDialog,
          icon: const Icon(Icons.help_outline),
          tooltip: 'مساعدة',
        ),
      ],
      body: Column(
        children: [
          // Tab Bar
          ColoredBox(
            color: Colors.grey.shade100,
            child: TabBar(
              controller: _tabController,
              labelColor: UIConstants.backupColor,
              unselectedLabelColor: Colors.grey,
              indicatorColor: UIConstants.backupColor,
              tabs: const [
                Tab(icon: Icon(Icons.dns), text: 'Cloudflare D1'),
                Tab(icon: Icon(Icons.phone_android), text: 'النسخ المحلية'),
              ],
            ),
          ),

          // Tab Views
          Expanded(
            child: TabBarView(
              controller: _tabController,
              children: const [CloudflareD1Tab(), LocalBackupsTab()],
            ),
          ),
        ],
      ),
    );
  }

  void _showHelpDialog() {
    unawaited(
      showDialog<void>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('مساعدة'),
          content: const SingleChildScrollView(
            child: Text(
              'نظام النسخ الاحتياطي:\n\n'
              '• Cloudflare D1 (رفع إداري): رفع نسخة إدارية يدوياً\n'
              '  - ينشئ ملف JSON من البيانات المحلية\n'
              '  - يرفعه إلى Cloudflare بعد تأكيد صريح\n'
              '  - لا يُسمح به ما دام Outbox يحتوي تغييرات غير مُسلّمة\n\n'
              '• Cloudflare D1: رفع بيانات جداول المزامنة المطابقة '
              'لعقد المزامنة السحابي فقط\n'
              '  - المزامنة الآمنة عبر Worker باستخدام local_uuid\n'
              '  - اختيار الجداول وعرض التقدم والإيقاف\n\n'
              '• النسخ المحلية: نسخ على ذاكرة الجهاز\n'
              '  - إنشاء نسخة احتياطية محلية\n'
              '  - استعادة من نسخة محلية\n'
              '  - مشاركة أو حذف النسخ القديمة\n'
              '  - استيراد نسخة من ملف خارجي\n'
              '  - تصدير قاعدة البيانات كاملة إلى ملف Excel',
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('حسناً'),
            ),
          ],
        ),
      ),
    );
  }
}
