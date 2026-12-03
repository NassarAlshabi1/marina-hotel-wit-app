import 'package:flutter/material.dart';

import '../../../services/repositories/blacklist_repository.dart';
import 'blacklist_entry_card.dart';

/// بناء جسم شاشة القائمة السوداء من حالة الـ stream الحالية.
///
/// استُخرج من `build()` لتقليل عدد الفروع فيه. يعيد الودجت المناسبة
/// لكل حالة: خطأ، تحميل، قائمة فارغة، أو قائمة عناصر.
class BlacklistBody extends StatelessWidget {
  const BlacklistBody({
    super.key,
    required this.snapshot,
    required this.filterText,
    required this.onRetry,
    required this.onClearFilter,
    required this.onAdd,
    required this.onRefresh,
    required this.onEditEntry,
    required this.onToggleEntry,
    required this.onDeleteEntry,
  });

  final AsyncSnapshot<List<BlacklistEntry>> snapshot;
  final String filterText;
  final VoidCallback onRetry;
  final VoidCallback onClearFilter;
  final VoidCallback onAdd;
  final VoidCallback onRefresh;
  final void Function(BlacklistEntry entry) onEditEntry;
  final void Function(BlacklistEntry entry) onToggleEntry;
  final void Function(BlacklistEntry entry) onDeleteEntry;

  @override
  Widget build(BuildContext context) {
    if (snapshot.hasError) {
      return _ErrorState(message: '${snapshot.error}', onRetry: onRetry);
    }
    if (!snapshot.hasData) {
      return const Center(child: CircularProgressIndicator());
    }

    final entries = _filter(snapshot.data!);
    if (entries.isEmpty) {
      return _EmptyState(isFiltered: filterText.isNotEmpty, onAdd: onAdd);
    }

    return Column(
      children: [
        if (filterText.isNotEmpty)
          _FilterBanner(count: entries.length, onClear: onClearFilter),
        Expanded(
          child: RefreshIndicator(
            onRefresh: () async => onRefresh(),
            child: ListView.builder(
              padding: const EdgeInsets.all(12),
              itemCount: entries.length,
              itemBuilder: (context, index) {
                final entry = entries[index];
                return BlacklistEntryCard(
                  entry: entry,
                  onEdit: () => onEditEntry(entry),
                  onToggleActive: () => onToggleEntry(entry),
                  onDelete: () => onDeleteEntry(entry),
                );
              },
            ),
          ),
        ),
      ],
    );
  }

  /// تطبيق فلتر البحث النصي على القائمة.
  List<BlacklistEntry> _filter(List<BlacklistEntry> entries) {
    final query = filterText.trim().toLowerCase();
    if (query.isEmpty) {
      return entries;
    }
    return entries.where((entry) => _matches(entry, query)).toList();
  }

  /// هل يطابق العنصر نص البحث (اسم/هوية/هاتف/جنسية)؟
  bool _matches(BlacklistEntry entry, String query) {
    bool hit(String? field) => field?.toLowerCase().contains(query) ?? false;
    return hit(entry.name) ||
        hit(entry.nationalId) ||
        hit(entry.phone) ||
        hit(entry.nationality);
  }
}

/// شريط "نتائج البحث: N" مع زر مسح الفلتر.
class _FilterBanner extends StatelessWidget {
  const _FilterBanner({required this.count, required this.onClear});

  final int count;
  final VoidCallback onClear;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
      child: Row(
        children: [
          Text(
            'نتائج البحث: $count',
            style: const TextStyle(
              fontSize: 13,
              color: Colors.grey,
              fontStyle: FontStyle.italic,
            ),
          ),
          const Spacer(),
          InkWell(
            onTap: onClear,
            child: const Text(
              'مسح الفلتر',
              style: TextStyle(
                fontSize: 13,
                color: Colors.blue,
                decoration: TextDecoration.underline,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// حالة خطأ تحميل القائمة.
class _ErrorState extends StatelessWidget {
  const _ErrorState({required this.message, required this.onRetry});

  final String message;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          const Icon(Icons.error_outline, size: 64, color: Colors.red),
          const SizedBox(height: 16),
          Text('خطأ في تحميل البيانات: $message'),
          const SizedBox(height: 16),
          ElevatedButton.icon(
            onPressed: onRetry,
            icon: const Icon(Icons.refresh),
            label: const Text('إعادة المحاولة'),
          ),
        ],
      ),
    );
  }
}

/// حالة القائمة الفارغة (بلا بيانات أو بلا نتائج بحث).
class _EmptyState extends StatelessWidget {
  const _EmptyState({required this.onAdd, required this.isFiltered});

  final VoidCallback onAdd;
  final bool isFiltered;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(
            isFiltered ? Icons.search_off : Icons.person_off,
            size: 64,
            color: Colors.grey,
          ),
          const SizedBox(height: 12),
          Text(
            isFiltered ? 'لا توجد نتائج مطابقة للبحث' : 'القائمة السوداء فارغة',
            style: const TextStyle(fontSize: 16, color: Colors.grey),
          ),
          const SizedBox(height: 16),
          if (!isFiltered)
            ElevatedButton.icon(
              onPressed: onAdd,
              icon: const Icon(Icons.person_add_disabled),
              label: const Text('إضافة شخص'),
            ),
        ],
      ),
    );
  }
}
