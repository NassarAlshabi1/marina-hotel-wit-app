import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../providers/cloudflare_providers.dart' as appwrite;
import '../../providers/auto_backup_provider.dart';
import '../../providers/backup_provider.dart';
import '../../services/cloudflare_sync_manager.dart';
import '../../utils/performance_monitor.dart';
import '../../utils/theme.dart';
import 'package:marina_hotel_mobile/utils/debug_log.dart';

class GoogleDriveLoginScreen extends ConsumerStatefulWidget {
  const GoogleDriveLoginScreen({super.key});

  @override
  ConsumerState<GoogleDriveLoginScreen> createState() =>
      _GoogleDriveLoginScreenState();
}

class _GoogleDriveLoginScreenState
    extends ConsumerState<GoogleDriveLoginScreen> {
  bool _isSigningIn = false;
  bool _isSkipping = false;
  bool _isCheckingSilent = true;
  String? _errorMessage;

  @override
  void initState() {
    super.initState();
    _trySilentSignIn();
  }

  /// محاولة تسجيل الدخول الصامت تلقائياً — إذا سبق تسجيل الدخول
  /// يتم الانتقال مباشرة بدون إظهار أي واجهة
  Future<void> _trySilentSignIn() async {
    try {
      await ref.read(backupStatusProvider.notifier).silentSignInToDrive();
      final state = ref.read(backupStatusProvider);
      if (state.isSignedIn && mounted) {
        // نجح تسجيل الدخول الصامت — الانتقال مباشرة
        try {
          await ref.read(autoBackupManagerProvider).setEnabled(true);
        } catch (e) {
          dlog(
            () => '⚠️ Failed to enable auto backup after silent sign-in: $e',
          );
        }
      }
    } catch (_) {
      // فشل الصامت — يظهر الواجهة العادية
    }
    if (mounted) {
      setState(() => _isCheckingSilent = false);
    }
  }

  Future<void> _handleSignIn() async {
    setState(() {
      _isSigningIn = true;
      _errorMessage = null;
    });

    try {
      await ref.read(backupStatusProvider.notifier).signInToDrive();
      final state = ref.read(backupStatusProvider);

      if (state.isSignedIn) {
        try {
          await ref.read(autoBackupManagerProvider).setEnabled(true);
          dlog('✅ تم تفعيل المزامنة التلقائية');
        } catch (e) {
          dlog(() => '⚠️ خطأ في تفعيل المزامنة التلقائية: $e');
        }
        if (mounted) {
          setState(() {
            _isSigningIn = false;
            _errorMessage = null;
          });
        }
      } else {
        if (mounted) {
          setState(() {
            _errorMessage = state.message ?? 'فشل تسجيل الدخول';
            _isSigningIn = false;
          });
        }
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _errorMessage = 'خطأ في تسجيل الدخول: $e';
          _isSigningIn = false;
        });
      }
    }
  }

  Future<void> _handleSkip() async {
    final messenger = ScaffoldMessenger.of(context);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => Directionality(
        textDirection: TextDirection.rtl,
        child: AlertDialog(
          title: const Row(
            children: [
              Icon(
                Icons.warning_amber,
                color: AppColors.warningColor,
                size: 28,
              ),
              SizedBox(width: 8),
              Text('تحذير'),
            ],
          ),
          content: const Text(
            'إذا تخطيت تسجيل الدخول إلى Google Drive:\n\n'
            '• لن تعمل المزامنة التلقائية والنسخ الاحتياطي عبر Google Drive\n'
            '• سيبدأ سحب بيانات Appwrite في الخلفية، ويمكنك تسجيل الدخول فوراً\n'
            '• قد تفقد بياناتك في حالة تلف الجهاز\n\n'
            'يمكنك تسجيل الدخول لاحقاً من الإعدادات.',
            style: TextStyle(fontSize: 15, height: 1.5),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: const Text('العودة لتسجيل الدخول'),
            ),
            ElevatedButton(
              onPressed: () => Navigator.of(context).pop(true),
              style: ElevatedButton.styleFrom(
                backgroundColor: AppColors.warningColor,
              ),
              child: const Text('المتابعة بدون مزامنة'),
            ),
          ],
        ),
      ),
    );

    if (!mounted) return;
    if (!(confirmed ?? false) || _isSkipping) return;

    setState(() {
      _isSkipping = true;
      _errorMessage = null;
    });
    try {
      final manager = ref.read(appwrite.appwriteSyncManagerProvider);
      _showAppwritePullSnackBar(
        messenger,
        message:
            'بدأ سحب جميع البيانات من Appwrite بالخلفية. يمكنك الدخول الآن.',
        loading: true,
      );
      // يبدأ السحب قبل تغيير المسار، لكنه لا يحجز شاشة الدخول حتى اكتماله.
      unawaited(_pullAppwriteInBackground(manager, messenger));
      await ref.read(backupStatusProvider.notifier).setSkippedDriveLogin(true);
    } catch (e) {
      dlog(() => '❌ Failed to start Appwrite pull after Drive skip: $e');
      if (mounted) {
        setState(() {
          _errorMessage = 'تعذر بدء سحب بيانات Appwrite. أعد المحاولة.';
        });
      }
    } finally {
      if (mounted) {
        setState(() => _isSkipping = false);
      }
    }
  }

  Future<void> _pullAppwriteInBackground(
    AppwriteSyncManager manager,
    ScaffoldMessengerState messenger,
  ) async {
    try {
      final completed = await manager.pullAllDataWithDisabledFK();
      if (!completed) {
        dlog(
          '⚠️ Appwrite background pull did not complete; '
          'the user can retry from Appwrite settings',
        );
        _showAppwritePullSnackBar(
          messenger,
          message: 'لم يكتمل سحب بيانات Appwrite. أعد المحاولة من الإعدادات.',
          backgroundColor: AppColors.warningColor,
        );
        return;
      }
      dlog('✅ Appwrite background pull completed after Drive skip');
      _showAppwritePullSnackBar(
        messenger,
        message: 'اكتمل سحب جميع البيانات من Appwrite بنجاح.',
        backgroundColor: AppColors.successColor,
      );
    } catch (e) {
      dlog(() => '❌ Appwrite auto pull after skip error: $e');
      _showAppwritePullSnackBar(
        messenger,
        message:
            'تعذّر سحب بيانات Appwrite. يمكنك إعادة المحاولة من الإعدادات.',
        backgroundColor: AppColors.dangerColor,
      );
    }
  }

  void _showAppwritePullSnackBar(
    ScaffoldMessengerState messenger, {
    required String message,
    Color? backgroundColor,
    bool loading = false,
  }) {
    if (!messenger.mounted) return;
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(
      SnackBar(
        content: Row(
          children: [
            if (loading) ...[
              const SizedBox(
                width: 18,
                height: 18,
                child: CircularProgressIndicator(
                  strokeWidth: 2,
                  color: Colors.white,
                ),
              ),
              const SizedBox(width: 12),
            ],
            Expanded(child: Text(message)),
          ],
        ),
        backgroundColor: backgroundColor,
        behavior: SnackBarBehavior.floating,
        duration: const Duration(seconds: 6),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    // أثناء فحص تسجيل الدخول الصامت — إظهار مؤشر تحميل
    if (_isCheckingSilent) {
      return const Scaffold(
        backgroundColor: AppColors.backgroundColor,
        body: Center(child: CircularProgressIndicator()),
      );
    }

    return PerformanceInspector(
      name: 'GoogleDriveLoginScreen',
      child: Directionality(
        textDirection: TextDirection.rtl,
        child: Scaffold(
          backgroundColor: AppColors.backgroundColor,
          body: Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(24),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 420),
                child: Card(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        const Icon(
                          Icons.cloud_outlined,
                          size: 80,
                          color: AppColors.primaryColor,
                        ),
                        const SizedBox(height: 24),
                        const Text(
                          'تسجيل الدخول إلى Google Drive',
                          style: TextStyle(
                            fontSize: 22,
                            fontWeight: FontWeight.bold,
                          ),
                          textAlign: TextAlign.center,
                        ),
                        const SizedBox(height: 16),
                        const Text(
                          'للحصول على أفضل تجربة والمزامنة التلقائية للبيانات بين أجهزتك، يرجى تسجيل الدخول إلى Google Drive',
                          style: TextStyle(
                            fontSize: 15,
                            color: AppColors.textSecondary,
                            height: 1.5,
                          ),
                          textAlign: TextAlign.center,
                        ),
                        const SizedBox(height: 24),
                        Container(
                          padding: const EdgeInsets.all(16),
                          decoration: BoxDecoration(
                            color: AppColors.infoColor.withValues(alpha: 0.1),
                            borderRadius: BorderRadius.circular(8),
                          ),
                          child: const Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                children: [
                                  Icon(
                                    Icons.check_circle,
                                    color: AppColors.successColor,
                                    size: 20,
                                  ),
                                  SizedBox(width: 8),
                                  Expanded(
                                    child: Text(
                                      'مزامنة تلقائية للبيانات',
                                      style: TextStyle(fontSize: 14),
                                    ),
                                  ),
                                ],
                              ),
                              SizedBox(height: 8),
                              Row(
                                children: [
                                  Icon(
                                    Icons.check_circle,
                                    color: AppColors.successColor,
                                    size: 20,
                                  ),
                                  SizedBox(width: 8),
                                  Expanded(
                                    child: Text(
                                      'نسخ احتياطي آمن في السحابة',
                                      style: TextStyle(fontSize: 14),
                                    ),
                                  ),
                                ],
                              ),
                              SizedBox(height: 8),
                              Row(
                                children: [
                                  Icon(
                                    Icons.check_circle,
                                    color: AppColors.successColor,
                                    size: 20,
                                  ),
                                  SizedBox(width: 8),
                                  Expanded(
                                    child: Text(
                                      'إمكانية الوصول من أي جهاز',
                                      style: TextStyle(fontSize: 14),
                                    ),
                                  ),
                                ],
                              ),
                            ],
                          ),
                        ),
                        if (_isSkipping) ...[
                          const SizedBox(height: 16),
                          const LinearProgressIndicator(),
                          const SizedBox(height: 8),
                          const Text(
                            'جارٍ سحب جميع البيانات من Appwrite. لا تغلق التطبيق...',
                            textAlign: TextAlign.center,
                            style: TextStyle(fontSize: 13),
                          ),
                        ],
                        if (_errorMessage != null) ...[
                          const SizedBox(height: 16),
                          Container(
                            padding: const EdgeInsets.all(12),
                            decoration: BoxDecoration(
                              color: AppColors.dangerColor.withValues(
                                alpha: 0.1,
                              ),
                              borderRadius: BorderRadius.circular(8),
                            ),
                            child: Row(
                              children: [
                                const Icon(
                                  Icons.error_outline,
                                  color: AppColors.dangerColor,
                                  size: 20,
                                ),
                                const SizedBox(width: 8),
                                Expanded(
                                  child: Text(
                                    _errorMessage!,
                                    style: const TextStyle(
                                      color: AppColors.dangerColor,
                                      fontSize: 13,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                        const SizedBox(height: 24),
                        ElevatedButton.icon(
                          onPressed: (_isSigningIn || _isSkipping)
                              ? null
                              : _handleSignIn,
                          icon: _isSigningIn
                              ? const SizedBox(
                                  height: 18,
                                  width: 18,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                    color: Colors.white,
                                  ),
                                )
                              : const Icon(Icons.login),
                          label: Text(
                            _isSigningIn
                                ? 'جارٍ تسجيل الدخول...'
                                : 'تسجيل الدخول بـ Google Drive',
                          ),
                          style: ElevatedButton.styleFrom(
                            padding: const EdgeInsets.symmetric(vertical: 14),
                          ),
                        ),
                        const SizedBox(height: 12),
                        TextButton(
                          onPressed: (_isSigningIn || _isSkipping)
                              ? null
                              : _handleSkip,
                          child: Text(
                            _isSkipping
                                ? 'جارٍ بدء سحب البيانات...'
                                : _errorMessage != null
                                ? 'إعادة محاولة السحب والمتابعة بدون Drive'
                                : 'تخطي',
                            style: const TextStyle(
                              color: AppColors.textSecondary,
                              fontSize: 15,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
