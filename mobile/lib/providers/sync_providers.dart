// lib/providers/sync_providers.dart
// مزودات Riverpod لخدمات المزامنة العامة

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../services/sync/sync_gate.dart';

/// مزود بوابة المزامنة العامة (Singleton)
final syncGateProvider = Provider<SyncGate>((ref) {
  return SyncGate.instance;
});

/// مزود ما إذا كانت المزامنة مشغولة
final syncIsBusyProvider = Provider<bool>((ref) {
  final gate = ref.watch(syncGateProvider);
  return gate.isBusy;
});
