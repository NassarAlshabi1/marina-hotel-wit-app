import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../services/smart_sync_manager.dart' show SmartSyncManager;

/// Provider لمدير المزامنة الذكية.
///
/// منفصل عن [smart_sync_provider] حتى لا يضطر [backup_provider] إلى
/// استيراد ملف يعتمد عليه بدوره (دورة استيراد).
final smartSyncManagerProvider = Provider<SmartSyncManager>((ref) {
  return SmartSyncManager.instance;
});
