import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../services/smart_sync_manager.dart' show SmartSyncManager;
import 'backup_provider.dart';

/// Provider لمدير المزامنة الذكية
final smartSyncManagerProvider = Provider<SmartSyncManager>((ref) {
  return SmartSyncManager.instance;
});

/// Provider لحالة المزامنة الذكية
final smartSyncStatusProvider =
    FutureProvider.autoDispose<Map<String, dynamic>>((ref) {
      final manager = ref.watch(smartSyncManagerProvider);

      // استمع لتغييرات حالة تسجيل الدخول في Google Drive
      ref.watch(smartSyncGoogleDriveSignInStatusProvider);

      return manager.getStatus();
    });

/// Provider لحالة تسجيل الدخول Google Drive (في smart_sync_provider)
final smartSyncGoogleDriveSignInStatusProvider = Provider<bool>((ref) {
  final backupState = ref.watch(backupStatusProvider);
  return backupState.signedInAccount != null;
});
