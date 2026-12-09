import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:marina_hotel_mobile/providers/auth_provider.dart';
import 'package:marina_hotel_mobile/services/password_hasher.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    // ✅ حساب محلي مخصص بكلمة مرور معروفة (PBKDF2) — الحساب الثابت admin
    // بات بكلمة مرور سرية مشفّرة (v2 من فرع الأداء — «admin» الصريحة
    // أُبطلت) فلا يمكن اختباره بنص معروف؛ نثبت نفس عقد الدخول المحلي
    // (بلا شبكة) عبر حساب مخصص محفوظ في SharedPreferences.
    SharedPreferences.setMockInitialValues({
      'custom_accounts': jsonEncode({
        'frontdesk': {
          'password': PasswordHasher.hash('local-pass'),
          'user_type': 'employee',
          'full_name': 'موظف الاستقبال',
          'id': 12,
        },
      }),
      'user_permissions': jsonEncode({
        'frontdesk': ['dashboard', 'bookings'],
      }),
    });

    // Mock path_provider لتجنب MissingPluginException من appwrite client
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (MethodCall methodCall) async {
            if (methodCall.method == 'getApplicationDocumentsDirectory') {
              return Directory.systemTemp.path;
            }
            return null;
          },
        );
  });

  test(
    'نجاح تسجيل الدخول لحساب محلي مخصص دون انتظار الشبكة',
    () async {
      final notifier = AuthNotifier();
      await notifier.login('frontdesk', 'local-pass');
      expect(notifier.state.isAuthenticated, true);
      expect(notifier.state.currentUser?.username, 'frontdesk');
      expect(
        notifier.state.currentUser?.permissions.contains('dashboard'),
        true,
      );
    },
    timeout: const Timeout(Duration(seconds: 5)),
  );

  test(
    'كلمة مرور المدير الافتراضية admin/admin مُبطلة (الحساب الثابت مشفّر PBKDF2)',
    () async {
      final notifier = AuthNotifier();
      await notifier.login('admin', 'admin');
      expect(notifier.state.isAuthenticated, false);
      expect(notifier.state.error, isNotNull);
    },
    timeout: const Timeout(Duration(seconds: 5)),
  );

  test('فشل تسجيل الدخول لبيانات خاطئة', () async {
    final notifier = AuthNotifier();
    await notifier.login('frontdesk', 'wrong');
    expect(notifier.state.isAuthenticated, false);
    expect(notifier.state.error, isNotNull);
  });
}
