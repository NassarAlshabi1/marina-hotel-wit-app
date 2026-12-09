import 'package:material_ui/material_ui.dart';

import '../services/screen_sync_controller.dart';

mixin SyncOnExitMixin<T extends StatefulWidget> on State<T> {
  late final ScreenSyncController _syncController;

  String get screenId;

  Duration get debounceDelay => const Duration(seconds: 15);

  @override
  void initState() {
    super.initState();
    _syncController = ScreenSyncController(
      screenId: screenId,
      debounceDelay: debounceDelay,
    );
  }

  @override
  void dispose() {
    _syncController.dispose();
    super.dispose();
  }

  void markDataChanged() {
    _syncController.markChanged();
  }

  bool get hasUnsyncedChanges => _syncController.hasChanges;

  Future<bool> syncNow() => _syncController.syncNow();

  /// إعادة ضبط علم التغييرات بعد الحفظ الناجح محلياً
  void markSaved() => _syncController.markSaved();

  Stream<SyncStatus> get syncStatusStream => _syncController.syncStatusStream;

  Widget wrapWithSyncOnExit({required Widget child}) {
    return PopScope(
      onPopInvokedWithResult: (didPop, result) async {
        if (!didPop) {
          await _syncController.syncOnExit();
        }
      },
      child: child,
    );
  }
}
