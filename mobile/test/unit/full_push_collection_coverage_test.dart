import 'package:flutter_test/flutter_test.dart';
import 'package:marina_hotel_mobile/services/appwrite_sync_manager.dart';
import 'package:marina_hotel_mobile/services/sync_pull_scope.dart';

/// ✅ تدقيق اكتمال الكولكشنز (2026-12): «رفع جميع البيانات» من شاشة إعدادات
/// Appwrite (قسم النسخ الاحتياطي) يجب أن يغطي كل كولكشن أعمال يدخل كتالوج
/// السحب — لا كولكشن مفقود ولا زائد.
void main() {
  group('Full push collection coverage', () {
    test(
      'push-all covers every pull-scope business collection exactly',
      () {
        final pushSet = AppwriteSyncManager.fullPushCollections.toSet();

        // إعدادات التطبيق محلية فقط (appSettingsSyncEnabled=false) ولا تدخل
        // دورة Appwrite؛ الصفّي عنها هنا يحمي الاختبار إذا فُعّلت مستقبلاً.
        final pullBusinessCollections = SyncPullScope.catalogNames
            .where((name) => name != 'app_settings')
            .toSet();

        expect(pushSet, pullBusinessCollections);
      },
    );

    test('push-all collection list has no duplicates', () {
      expect(
        AppwriteSyncManager.fullPushCollections.toSet().length,
        AppwriteSyncManager.fullPushCollections.length,
      );
    });

    test('push-all list keeps parent collections before their children', () {
      // قيود FK: الأب قبل الابن في ترتيب الرفع الشامل.
      const ordered = AppwriteSyncManager.fullPushCollections;
      expect(ordered.indexOf('rooms'), lessThan(ordered.indexOf('bookings')));
      expect(
        ordered.indexOf('bookings'),
        lessThan(ordered.indexOf('booking_notes')),
      );
      expect(
        ordered.indexOf('bookings'),
        lessThan(ordered.indexOf('booking_nights')),
      );
      expect(
        ordered.indexOf('bookings'),
        lessThan(ordered.indexOf('booking_price_adjustments')),
      );
      expect(
        ordered.indexOf('employees'),
        lessThan(ordered.indexOf('salary_cycles')),
      );
      expect(
        ordered.indexOf('salary_cycles'),
        lessThan(ordered.indexOf('salary_payments')),
      );
      expect(
        ordered.indexOf('employees'),
        lessThan(ordered.indexOf('salary_withdrawals')),
      );
      expect(
        ordered.indexOf('employees'),
        lessThan(ordered.indexOf('salary_carry_over_logs')),
      );
      expect(
        ordered.indexOf('inventory_items'),
        lessThan(ordered.indexOf('inventory_transactions')),
      );
      // الأصول المالية قبل ما يشير إليها: payments قبل payment_voids.
      expect(
        ordered.indexOf('payments'),
        lessThan(ordered.indexOf('payment_voids')),
      );
    });
  });
}
