part of 'base_repository.dart';

/// Responsibility extracted from BaseRepository (class-metrics).
/// No `on` constraint because `mixin M on C` with `class C with M` is invalid in Dart;
/// required members are declared abstract here and provided by the class.
mixin BaseRepositoryCoreActions<D extends DataClass, C extends UpdateCompanion<D>> {
  // ── Dependencies (abstract, provided by BaseRepository) ─────────────────
  AppDatabase get db;
  TableInfo<Table, D> get table;
  EntityAdapter<D, C> get adapter;
  Map<String, int>? get _batchUuidCache;
  set _batchUuidCache(Map<String, int>? v);
  Map<String, List<List<Column>>> get _conflictTargetCache;

  // ── Helpers ──────────────────────────────────────────────────────────────
  Map<String, dynamic> toJsonForSource(D row, {required Source src});

  Future<int?> _findByLocalUuid(String localUuid);

  String? _normalizeStableUuid(String? value);

  Future<List<List<Column>>> _resolveRemoteConflictTargets();

  Future<List<List<Column>>> _resolveConflictTargets();

  List<List<Column>> _dedupeTargets(List<List<Column>> targets);

  bool _isUniqueConstraintError(Object error);

  String _targetLabel(List<Column> target);

  Future<Map<String, int>> _batchFindByLocalUuid(List<String> uuids);

  // ── Public operations ────────────────────────────────────────────────────
  Future<int> upsertFromJson(
    Map<String, dynamic> json, {
    required Source src,
  });

  Future<Map<String, int>> batchFindByLocalUuids(List<String> uuids);

  Future<({int inserted, int skipped})> batchUpsertFromJson(
    List<Map<String, dynamic>> jsons, {
    required Source src,
  });

  void setBatchUuidCache(Map<String, int> cache);

  void clearBatchUuidCache();
}
