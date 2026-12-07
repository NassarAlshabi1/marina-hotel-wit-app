part of 'dashboard_sync_button.dart';

import 'package:flutter/material.dart';

/// Responsibility extracted from _DashboardSyncButtonState (class-metrics).
/// No `on` constraint because `mixin M on C` with `class C with M` is invalid in Dart;
/// required members are declared abstract here and provided by the class.
mixin DashboardSyncButtonActions {
  // ── State (abstract, provided by _DashboardSyncButtonState) ─────────────
  bool get _isPulling;
  set _isPulling(bool v);

  bool get _isPushing;
  set _isPushing(bool v);

  bool get _waitingToPush;
  set _waitingToPush(bool v);

  bool get _appwriteEnabled;
  set _appwriteEnabled(bool v);

  Timer? get _pendingChangesTimer;
  set _pendingChangesTimer(Timer? v);

  Timer? get _autoPushTimer;
  set _autoPushTimer(Timer? v);

  StreamSubscription<int>? get _pendingChangesSubscription;
  set _pendingChangesSubscription(StreamSubscription<int>? v);

  AnimationController get _pullAnimationController;

  AnimationController get _pushAnimationController;

  int get _pendingChangesCount;
  set _pendingChangesCount(int v);

  bool get _autoPushAttempted;
  set _autoPushAttempted(bool v);

  // ── Helpers ──────────────────────────────────────────────────────────────
  void _safeStopAnimation(AnimationController controller);

  String _formatLastSyncTime(DateTime? lastSync);

  String? _getDeviceId();

  // ── Public operations ────────────────────────────────────────────────────
  Future<void> _loadPendingChangesCount();

  void _watchPendingChangesCount();

  void _scheduleAutoPush();

  Future<void> _autoPushPendingChanges();

  Future<bool> _isAppwriteSyncEnabled();

  Future<void> _loadAppwriteEnabled();

  Future<void> _pullChanges(BuildContext context);

  Future<void> _pullChangesInner(BuildContext context);

  Future<void> _pushChanges(BuildContext context);

  Future<void> _pushChangesInner(BuildContext context);

  // ── Builders ─────────────────────────────────────────────────────────────
  Widget _buildPullButton(
    bool hasRemoteChanges,
    int pendingCount,
    bool gateBusy,
    String buttonText,
  );

  Widget _buildPushButton(bool hasChanges);
}
