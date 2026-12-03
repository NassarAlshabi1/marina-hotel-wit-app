// ignore_for_file: use_build_context_synchronously
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../components/app_scaffold.dart';
import '../../providers/appwrite_providers.dart';
import '../../providers/repository_providers.dart';
import '../../services/repositories/blacklist_repository.dart';
import '../../services/sync_service.dart';
import '../../utils/english_digits_input_formatter.dart';
import 'widgets/blacklist_body.dart';

class BlacklistScreen extends ConsumerStatefulWidget {
  const BlacklistScreen({super.key});

  @override
  ConsumerState<BlacklistScreen> createState() => _BlacklistScreenState();
}

class _BlacklistScreenState extends ConsumerState<BlacklistScreen> {
  bool _isSyncing = false;
  String _filterText = '';

  @override
  Widget build(BuildContext context) {
    final repo = ref.watch(blacklistRepoProvider);
    final syncService = ref.watch(syncServiceProvider);

    return AppScaffold(
      title: 'القائمة السوداء',
      actions: [
        IconButton(
          icon: const Icon(Icons.search),
          onPressed: () => _showSearchDialog(context),
          tooltip: 'بحث',
        ),
        IconButton(
          icon: _isSyncing
              ? const SizedBox(
                  width: 20,
                  height: 20,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Icon(Icons.sync),
          onPressed: _isSyncing ? null : () => _performSync(syncService),
          tooltip: 'مزامنة',
        ),
      ],
      body: RepaintBoundary(
        child: StreamBuilder<List<BlacklistEntry>>(
          stream: repo.watchAll(),
          builder: (context, snapshot) => BlacklistBody(
            snapshot: snapshot,
            filterText: _filterText,
            onRetry: () => setState(() {}),
            onClearFilter: () => setState(() => _filterText = ''),
            onAdd: () => _openEntryDialog(context, repo),
            onRefresh: () => _performSync(ref.read(syncServiceProvider)),
            onEditEntry: (entry) =>
                _openEntryDialog(context, repo, entry: entry),
            onToggleEntry: (entry) => _toggleActive(repo, entry),
            onDeleteEntry: (entry) => _deleteEntry(repo, entry),
          ),
        ),
      ), // RepaintBoundary
      fab: FloatingActionButton(
        onPressed: () => _openEntryDialog(context, repo),
        tooltip: 'إضافة شخص للقائمة السوداء',
        child: const Icon(Icons.person_add_disabled),
      ),
    );
  }

  /// تفعيل/تعطيل عنصر مع إشعار النتيجة.
  Future<void> _toggleActive(
    BlacklistRepository repo,
    BlacklistEntry entry,
  ) async {
    try {
      await repo.updateActive(entry.id, !entry.active);
      if (!mounted) {
        return;
      }
      _showSnackBar(
        entry.active ? 'تم تعطيل: ${entry.name}' : 'تم تفعيل: ${entry.name}',
        entry.active ? Colors.orange : Colors.green,
      );
    } catch (err) {
      if (!mounted) {
        return;
      }
      _showSnackBar('فشل تحديث الحالة: $err', Colors.red.shade900);
    }
  }

  /// تأكيد حذف عنصر ثم تنفيذه ورفعه للسحابة.
  Future<void> _deleteEntry(
    BlacklistRepository repo,
    BlacklistEntry entry,
  ) async {
    final confirmed = await _showDeleteConfirmDialog(context, entry.name);
    if (confirmed != true) {
      return;
    }
    try {
      await repo.delete(entry.id);
      // ✅ رفع فوري لحذف عنصر من القائمة السوداء.
      unawaited(ref.read(appwriteSyncManagerProvider).pushLocalChanges());
      if (!mounted) {
        return;
      }
      _showSnackBar('تم حذف: ${entry.name}', Colors.red);
    } catch (err) {
      if (!mounted) {
        return;
      }
      _showSnackBar('فشل الحذف: $err', Colors.red.shade900);
    }
  }

  /// إظهار رسالة سفلية موحّدة.
  void _showSnackBar(String message, Color background) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message), backgroundColor: background),
    );
  }

  Future<void> _performSync(SyncService syncService) async {
    setState(() => _isSyncing = true);
    try {
      await syncService.runSync();
      if (!mounted) {
        return;
      }
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('تمت المزامنة بنجاح'),
          backgroundColor: Colors.green,
        ),
      );
    } catch (e) {
      if (!mounted) {
        return;
      }
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('فشلت المزامنة: $e'),
          backgroundColor: Colors.red,
        ),
      );
    } finally {
      if (mounted) {
        setState(() => _isSyncing = false);
      }
    }
  }

  void _showSearchDialog(BuildContext context) {
    final controller = TextEditingController(text: _filterText);
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('بحث في القائمة السوداء'),
        content: TextField(
          controller: controller,
          autofocus: true,
          decoration: const InputDecoration(
            labelText: 'اسم، هوية، هاتف، أو جنسية',
            prefixIcon: Icon(Icons.search),
          ),
          onSubmitted: (value) {
            setState(() => _filterText = value);
            Navigator.pop(ctx);
          },
        ),
        actions: [
          if (_filterText.isNotEmpty)
            TextButton(
              onPressed: () {
                setState(() => _filterText = '');
                Navigator.pop(ctx);
              },
              child: const Text('مسح البحث'),
            ),
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('إلغاء'),
          ),
          ElevatedButton(
            onPressed: () {
              setState(() => _filterText = controller.text);
              Navigator.pop(ctx);
            },
            child: const Text('بحث'),
          ),
        ],
      ),
    ).then((_) {
      controller.dispose();
    });
  }

  Future<bool?> _showDeleteConfirmDialog(BuildContext context, String name) {
    return showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        icon: const Icon(Icons.warning_amber, color: Colors.red, size: 48),
        title: const Text('تأكيد الحذف'),
        content: Text('هل أنت متأكد من حذف "$name" من القائمة السوداء؟'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('إلغاء'),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(backgroundColor: Colors.red),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('حذف', style: TextStyle(color: Colors.white)),
          ),
        ],
      ),
    );
  }

  void _openEntryDialog(
    BuildContext context,
    BlacklistRepository repo, {
    BlacklistEntry? entry,
  }) {
    final isEdit = entry != null;
    final nameCtrl = TextEditingController(text: isEdit ? entry.name : '');
    final nationalityCtrl = TextEditingController(
      text: isEdit ? (entry.nationality ?? '') : '',
    );
    final nationalIdCtrl = TextEditingController(
      text: isEdit ? (entry.nationalId ?? '') : '',
    );
    final phoneCtrl = TextEditingController(
      text: isEdit ? (entry.phone ?? '') : '',
    );
    final reasonCtrl = TextEditingController(
      text: isEdit ? (entry.reason ?? '') : '',
    );
    final notesCtrl = TextEditingController(
      text: isEdit ? (entry.notes ?? '') : '',
    );
    final formKey = GlobalKey<FormState>();

    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(
          isEdit ? 'تعديل بيانات الشخص' : 'إضافة إلى القائمة السوداء',
        ),
        content: Form(
          key: formKey,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextFormField(
                  controller: nameCtrl,
                  decoration: const InputDecoration(
                    labelText: 'الاسم الكامل *',
                    prefixIcon: Icon(Icons.person),
                    border: OutlineInputBorder(),
                  ),
                  validator: (v) =>
                      v == null || v.trim().isEmpty ? 'مطلوب' : null,
                ),
                const SizedBox(height: 12),
                TextFormField(
                  controller: nationalityCtrl,
                  decoration: const InputDecoration(
                    labelText: 'الجنسية',
                    prefixIcon: Icon(Icons.flag),
                    border: OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 12),
                TextFormField(
                  controller: nationalIdCtrl,
                  decoration: const InputDecoration(
                    labelText: 'رقم الهوية',
                    prefixIcon: Icon(Icons.badge),
                    border: OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 12),
                TextFormField(
                  controller: phoneCtrl,
                  decoration: const InputDecoration(
                    labelText: 'رقم الهاتف',
                    prefixIcon: Icon(Icons.phone),
                    border: OutlineInputBorder(),
                  ),
                  keyboardType: TextInputType.phone,
                  inputFormatters: const [englishIntegerInputFormatter],
                ),
                const SizedBox(height: 12),
                TextFormField(
                  controller: reasonCtrl,
                  decoration: const InputDecoration(
                    labelText: 'السبب',
                    prefixIcon: Icon(Icons.warning),
                    border: OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 12),
                TextFormField(
                  controller: notesCtrl,
                  decoration: const InputDecoration(
                    labelText: 'ملاحظات',
                    prefixIcon: Icon(Icons.notes),
                    border: OutlineInputBorder(),
                    alignLabelWithHint: true,
                  ),
                  maxLines: 2,
                ),
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('إلغاء'),
          ),
          FilledButton.icon(
            onPressed: () async {
              if (!formKey.currentState!.validate()) {
                return;
              }
              final navigator = Navigator.of(ctx);
              try {
                if (isEdit) {
                  await repo.updateEntry(
                    id: entry.id,
                    name: nameCtrl.text,
                    nationality: nationalityCtrl.text,
                    nationalId: nationalIdCtrl.text,
                    phone: phoneCtrl.text,
                    reason: reasonCtrl.text,
                    notes: notesCtrl.text,
                  );
                } else {
                  await repo.addEntry(
                    name: nameCtrl.text,
                    nationality: nationalityCtrl.text,
                    nationalId: nationalIdCtrl.text,
                    phone: phoneCtrl.text,
                    reason: reasonCtrl.text,
                    notes: notesCtrl.text,
                  );
                }
                navigator.pop();
                if (!mounted) {
                  return;
                }
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(
                    content: Text(
                      isEdit
                          ? 'تم تعديل: ${nameCtrl.text}'
                          : 'تمت الإضافة: ${nameCtrl.text}',
                    ),
                    backgroundColor: isEdit ? Colors.blue : Colors.green,
                  ),
                );
              } catch (e) {
                if (!mounted) {
                  return;
                }
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(
                    content: Text('خطأ: $e'),
                    backgroundColor: Colors.red,
                  ),
                );
              }
            },
            icon: Icon(isEdit ? Icons.save : Icons.person_add),
            label: Text(isEdit ? 'حفظ التعديلات' : 'إضافة'),
          ),
        ],
      ),
    ).then((_) {
      nameCtrl.dispose();
      nationalityCtrl.dispose();
      nationalIdCtrl.dispose();
      phoneCtrl.dispose();
      reasonCtrl.dispose();
      notesCtrl.dispose();
    });
  }
}
