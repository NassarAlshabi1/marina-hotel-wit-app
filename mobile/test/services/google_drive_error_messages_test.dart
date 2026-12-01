import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:marina_hotel_mobile/services/google_drive_error_messages.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('googleSignInArabicErrorMessage', () {
    test('الاستثناءات غير المتوقعة تعيد رسالة خطأ عامة', () {
      final message = googleSignInArabicErrorMessage(
        Exception('boom'),
      );
      expect(message, contains('خطأ غير متوقع'));
      expect(message, contains('boom'));
    });

    test('sign_in_canceled تعيد رسالة الإلغاء', () {
      final error = PlatformException(code: 'sign_in_canceled');
      expect(
        googleSignInArabicErrorMessage(error),
        contains('إلغاء تسجيل الدخول'),
      );
    });

    test('network_error تعيد رسالة الشبكة', () {
      final error = PlatformException(code: 'network_error');
      expect(
        googleSignInArabicErrorMessage(error),
        contains('اتصال الإنترنت'),
      );
    });

    test('sign_in_required تعيد رسالة الطلب', () {
      final error = PlatformException(code: 'sign_in_required');
      expect(
        googleSignInArabicErrorMessage(error),
        contains('مطلوب تسجيل الدخول'),
      );
    });

    test('sign_in_failed مع كود 10 تعيد رسالة إعدادات التطبيق', () {
      final error = PlatformException(code: 'sign_in_failed', message: '10');
      expect(
        googleSignInArabicErrorMessage(error),
        contains('إعدادات التطبيق'),
      );
    });

    test('sign_in_failed بدون 10 تعيد رسالة فشل عامة', () {
      final error = PlatformException(code: 'sign_in_failed');
      expect(
        googleSignInArabicErrorMessage(error),
        contains('فشل في تسجيل الدخول'),
      );
    });

    test('رمز غير معروف يعيد رسالة تحتوي الرمز', () {
      final error = PlatformException(code: 'weird_code');
      expect(
        googleSignInArabicErrorMessage(error),
        contains('weird_code'),
      );
    });
  });
}
