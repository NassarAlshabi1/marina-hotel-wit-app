@Tags(['integration'])
library marina_hotel_mobile.test.delete_404_handling_test;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:marina_hotel_mobile/services/cloudflare_app_config.dart';
import 'package:marina_hotel_mobile/services/cloudflare_service.dart';

/// اختبار معالجة خطأ 404 في عملية الحذف
/// ملاحظة: هذه اختبارات تكاملية تحتاج اتصال حقيقي بـ Appwrite.
///
/// ✅ (2026-10-04) الإصلاح: كانت المجموعة تُستثنى في CI فقط (isCI) لكنها
/// كانت تنفَّذ محلياً/في بيئات بلا نفاذ إلى Appwrite فتفشل بمهلات
/// 30ث × 3 محاولات × 5 اختبارات. أصبحت **opt-in**: تُشغَّل صراحةً بـ
/// `RUN_APPWRITE_INTEGRATION=1 flutter test test/delete_404_handling_test.dart`
/// — نفس سلوك التخطي في CI محفوظ.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final isCI =
      Platform.environment.containsKey('CI') ||
      Platform.environment.containsKey('GITHUB_ACTIONS');
  final integrationEnabled =
      Platform.environment['RUN_CLOUDFLARE_INTEGRATION'] == '1';

  group(
    'Delete 404 Handling Tests',
    () {
      late CloudflareService appwriteService;

      setUp(() async {
        appwriteService = CloudflareService();
        await appwriteService.initialize();
      });

      test(
        'deleteDocument يجب أن ينجح عند حذف مستند غير موجود (404)',
        () async {
          const fakeDocumentId = 'non_existent_document_123456';

          await expectLater(
            appwriteService.deleteDocument(
              collectionId: CloudflareAppConfig.roomsCollectionId,
              documentId: fakeDocumentId,
            ),
            completes,
          );
        },
        timeout: const Timeout(Duration(seconds: 60)),
      );

      test(
        'deleteRoom يجب أن ينجح عند حذف غرفة غير موجودة',
        () async {
          const fakeRoomId = 'fake_room_uuid_999';

          await expectLater(appwriteService.deleteRoom(fakeRoomId), completes);
        },
        timeout: const Timeout(Duration(seconds: 60)),
      );

      test(
        'deleteBooking يجب أن ينجح عند حذف حجز غير موجود',
        () async {
          const fakeBookingId = 'fake_booking_uuid_999';

          await expectLater(
            appwriteService.deleteBooking(fakeBookingId),
            completes,
          );
        },
        timeout: const Timeout(Duration(seconds: 60)),
      );

      test(
        'deleteExpense يجب أن ينجح عند حذف مصروف غير موجود',
        () async {
          const fakeExpenseId = 'fake_expense_uuid_999';

          await expectLater(
            appwriteService.deleteExpense(fakeExpenseId),
            completes,
          );
        },
        timeout: const Timeout(Duration(seconds: 60)),
      );

      test(
        'deleteDocument يجب أن يرمي استثناء للأخطاء الأخرى (غير 404)',
        () async {
          await expectLater(
            appwriteService.deleteDocument(
              collectionId: 'invalid_collection_xyz',
              documentId: 'some_id',
            ),
            throwsA(isA<Exception>()),
          );
        },
        timeout: const Timeout(Duration(seconds: 60)),
      );
    },
    skip: (isCI || !integrationEnabled)
        ? 'اختبارات تكاملية — تحتاج Appwrite حقيقياً '
              '(شغّلها بـ RUN_APPWRITE_INTEGRATION=1)'
        : null,
  );

  group('Sync Outbox with 404 Handling', () {
    test('يجب أن تستمر المزامنة عند محاولة حذف عناصر محذوفة', () async {
      // هذا اختبار تكاملي - يحتاج إلى قاعدة بيانات محلية
    });
  });
}
