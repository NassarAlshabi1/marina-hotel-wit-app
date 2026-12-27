import 'package:flutter/material.dart';

import '../utils/hotel_day_ticker.dart';

/// بانر عبور اليوم الفندقي داخل حوار مالي مفتوح: التأكيد معطّل
/// حتى يضغط المستخدم إعادة المعاينة لليوم الجديد (إدخاله محفوظ،
/// والافتراضي غير الملموس يُحدَّث، واليدوي يبقى مع تحذير رجعي).
class HotelDayCrossingBanner extends StatelessWidget {
  const HotelDayCrossingBanner({
    required this.previewHotelDayKey,
    required this.onRepreview,
    super.key,
  });

  final String previewHotelDayKey;
  final VoidCallback onRepreview;

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<String>(
      stream: HotelDayTicker.instance.dayChanges,
      initialData: HotelDayTicker.instance.currentDayKey,
      builder: (context, snapshot) {
        final current = snapshot.data ?? previewHotelDayKey;
        if (current == previewHotelDayKey) {
          return const SizedBox.shrink();
        }
        final scheme = Theme.of(context).colorScheme;
        return Container(
          margin: const EdgeInsets.only(bottom: 12),
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: scheme.errorContainer,
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: scheme.error),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                'تغيّر اليوم الفندقي أثناء فتح الحوار '
                '($previewHotelDayKey ← $current). التأكيد معطّل '
                'حتى إعادة المعاينة لليوم الحالي — إدخالك محفوظ، '
                'وأي تاريخ اخترته يدوياً يبقى كما هو مع تحذيره.',
                style: TextStyle(
                  color: scheme.onErrorContainer,
                  fontWeight: FontWeight.bold,
                  fontSize: 12,
                ),
              ),
              const SizedBox(height: 8),
              FilledButton.icon(
                onPressed: onRepreview,
                icon: const Icon(Icons.refresh, size: 18),
                label: const Text('إعادة المعاينة لليوم الجديد'),
              ),
            ],
          ),
        );
      },
    );
  }
}

/// هل يوم المعاينة قديم الآن؟ لتعطيل زر التأكيد في الحوارات.
bool hotelPreviewIsStale(String previewHotelDayKey) =>
    HotelDayTicker.instance.isPreviewStale(previewHotelDayKey);
