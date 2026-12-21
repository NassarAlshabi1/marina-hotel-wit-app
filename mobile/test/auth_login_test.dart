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
    // حساب محلي مخصص بصلاحية all — كلمة مرور admin الحقيقية
    // (مطابقة Kotlin) ليست في الاختبارات ولا تُخمَّن.
    SharedPreferences.setMockInitialValues({
      'custom_accounts': jsonEncode({
        'manager': {
          'password': PasswordHasher.hash('manager-pass'),
          'full_name': 'مدير اختبار',
          'user_type': 'admin',
          'id': 2,
        },
      }),
      'user_permissions': jsonEncode({
        'manager': ['all'],
      }),
    });

    // Mock path_provider لتجنب MissingPluginException من appwrite client
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io.path_provider'),
          (MethodCall methodCall) async {
            if (methodCall.method == 'getApplicationDocumentsDirectory') {
              return Directory.systemTemp.path;
            }
            return null;
          },
        );
  });

  test(
    'نجاح تسجيل الدخول المحلي دون انتظار الشبكة',
    () async {
      final notifier = AuthNotifier(restoreSessionOnCreate: false);
      addTearDown(notifier.dispose);
      await notifier.login('manager', 'manager-pass');
      expect(notifier.state.isAuthenticated, true);
      expect(notifier.state.currentUser?.username, 'manager');
      expect(notifier.state.currentUser?.permissions.contains('all'), true);
    },
    timeout: const Timeout(Duration(seconds: 5)),
  );

  test('رفض كلمة المرور الافتراضية القديمة للحساب الثابت admin', () async {
    final notifier = AuthNotifier(restoreSessionOnCreate: false);
    addTearDown(notifier.dispose);
    await notifier.login('admin', 'admin');
    expect(notifier.state.isAuthenticated, false);
    expect(notifier.state.error, isNotNull);
  });

  test('فشل تسجيل الدخول لبيانات خاطئة', () async {
    final notifier = AuthNotifier(restoreSessionOnCreate: false);
    addTearDown(notifier.dispose);
    await notifier.login('manager', 'wrong');
    expect(notifier.state.isAuthenticated, false);
    expect(notifier.state.error, isNotNull);
  });
}
