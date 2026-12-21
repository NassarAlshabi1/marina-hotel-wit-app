import 'package:flutter/material.dart';

/// تذكير تجديد نطاق adenmarina.dpdns.org — مطابقة Kotlin 1.0.0.253:
/// يبدأ عند فتح التجديد المجاني قبل 120 يومًا من انتهاء 2027-09-28،
/// ويتصاعد، ويوجّه لإنشاء بديل قبل الانتهاء إن تعذّر التجديد.
class DomainRenewalReminder extends StatelessWidget {
  const DomainRenewalReminder({super.key, this.now});

  final DateTime? now;

  static final DateTime expiry = DateTime(2027, 9, 28);

  static int daysLeft(DateTime at) =>
      expiry.difference(DateTime(at.year, at.month, at.day)).inDays;

  static bool visible(DateTime at) => daysLeft(at) <= 120;

  @override
  Widget build(BuildContext context) {
    final at = now ?? DateTime.now();
    if (!visible(at)) return const SizedBox.shrink();
    final left = daysLeft(at);
    final critical = left <= 7;
    final urgent = left <= 30;
    final color = critical || urgent ? Colors.red : Colors.orange;
    final text = left < 0
        ? 'انتهى نطاق adenmarina.dpdns.org — أنشئ بديلًا واربطه الآن، والتطبيق يعمل عبر workers.dev احتياطيًا'
        : 'تجديد نطاق adenmarina.dpdns.org: تبقّى $left يومًا (ينتهي 2027-09-28) — جدّده مجانًا عند DigitalPlat أو أنشئ بديلًا واربطه قبل الانتهاء';
    return Container(
      margin: const EdgeInsets.only(bottom: 16),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        border: Border.all(color: color),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        children: [
          Icon(Icons.warning_amber, color: color),
          const SizedBox(width: 8),
          Expanded(child: Text(text, style: const TextStyle(fontSize: 13))),
        ],
      ),
    );
  }
}
