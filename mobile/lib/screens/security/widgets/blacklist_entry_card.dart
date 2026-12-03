import 'package:flutter/material.dart';

import '../../../services/repositories/blacklist_repository.dart';

/// بطاقة عنصر واحد في القائمة السوداء.
///
/// استُخرجت من `build()` في شاشة القائمة السوداء لتقليل عدد الفروع
/// (كل القرارات البصرية محصورة هنا)، وتستقبل كل السلوك عبر ردود نداء
/// حتى تبقى الشاشة مسؤولة وحدها عن الـ repo والـ SnackBars.
class BlacklistEntryCard extends StatelessWidget {
  const BlacklistEntryCard({
    super.key,
    required this.entry,
    required this.onEdit,
    required this.onToggleActive,
    required this.onDelete,
  });

  final BlacklistEntry entry;
  final VoidCallback onEdit;
  final VoidCallback onToggleActive;
  final VoidCallback onDelete;

  @override
  Widget build(BuildContext context) {
    final isActive = entry.active;
    return Card(
      elevation: 2,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(
          color: isActive
              ? Colors.red.withValues(alpha: 0.3)
              : Colors.grey.withValues(alpha: 0.3),
        ),
      ),
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: onEdit,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
          child: ListTile(
            leading: CircleAvatar(
              backgroundColor: isActive
                  ? Colors.red.shade100
                  : Colors.grey.shade300,
              child: Icon(
                Icons.gavel,
                color: isActive ? Colors.red : Colors.grey,
              ),
            ),
            title: Row(
              children: [
                Expanded(
                  child: Text(
                    entry.name,
                    style: TextStyle(
                      fontWeight: FontWeight.bold,
                      decoration: isActive
                          ? TextDecoration.none
                          : TextDecoration.lineThrough,
                      color: isActive ? null : Colors.grey,
                    ),
                  ),
                ),
                _statusChip(isActive),
              ],
            ),
            subtitle: _subtitleLines(),
            trailing: PopupMenuButton<_EntryAction>(
              onSelected: _handleAction,
              itemBuilder: (context) => [
                const PopupMenuItem(
                  value: _EntryAction.edit,
                  child: _MenuRow(
                    icon: Icons.edit,
                    color: Colors.blue,
                    label: 'تعديل',
                  ),
                ),
                PopupMenuItem(
                  value: _EntryAction.toggle,
                  child: _MenuRow(
                    icon: isActive ? Icons.visibility_off : Icons.visibility,
                    color: isActive ? Colors.orange : Colors.green,
                    label: isActive ? 'تعطيل' : 'تفعيل',
                  ),
                ),
                const PopupMenuItem(
                  value: _EntryAction.delete,
                  child: _MenuRow(
                    icon: Icons.delete,
                    color: Colors.red,
                    label: 'حذف',
                    labelColor: Colors.red,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  void _handleAction(_EntryAction action) {
    switch (action) {
      case _EntryAction.edit:
        onEdit();
      case _EntryAction.toggle:
        onToggleActive();
      case _EntryAction.delete:
        onDelete();
    }
  }

  Widget _statusChip(bool isActive) {
    if (isActive) {
      return Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
        decoration: BoxDecoration(
          color: Colors.red.shade50,
          borderRadius: BorderRadius.circular(10),
        ),
        child: const Text(
          'نشط',
          style: TextStyle(
            fontSize: 11,
            color: Colors.red,
            fontWeight: FontWeight.w600,
          ),
        ),
      );
    }
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      decoration: BoxDecoration(
        color: Colors.grey.shade200,
        borderRadius: BorderRadius.circular(10),
      ),
      child: const Text(
        'معطّل',
        style: TextStyle(fontSize: 11, color: Colors.grey),
      ),
    );
  }

  Widget _subtitleLines() {
    final rows = <Widget?>[
      _labelled('الجنسية', entry.nationality),
      _labelled('الهوية', entry.nationalId),
      _labelled('الهاتف', entry.phone),
      _labelled('السبب', entry.reason),
    ].whereType<Widget>().toList();

    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: rows);
  }

  /// سطر "العنوان: القيمة" — يُرجع `null` إن كانت القيمة فارغة.
  Widget? _labelled(String label, String? fieldValue) {
    if (fieldValue == null || fieldValue.isEmpty) {
      return null;
    }
    return Text('$label: $fieldValue', style: const TextStyle(fontSize: 13));
  }
}

/// إجراءات قائمة العنصر.
enum _EntryAction { edit, toggle, delete }

/// صف أيقونة + نص داخل قوائم العنصر.
class _MenuRow extends StatelessWidget {
  const _MenuRow({
    required this.icon,
    required this.color,
    required this.label,
    this.labelColor,
  });

  final IconData icon;
  final Color color;
  final String label;
  final Color? labelColor;

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        Icon(icon, size: 18, color: color),
        const SizedBox(width: 8),
        Text(label, style: TextStyle(color: labelColor)),
      ],
    );
  }
}
