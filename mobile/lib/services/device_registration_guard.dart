import 'dart:io' show Platform;

import 'package:flutter/foundation.dart';

/// منع كتابة CI/الاختبارات في مجموعة `devices` الإنتاجية.
///
/// تشغيل التطبيق الحقيقي في محاكي CI (Launch Probe/Patrol/أداء)
/// كان يسجّل جهازاً وهمياً في Appwrite الإنتاجي ويترك توكن FCM
/// ميتاً هدفاً للإرسال. الحارس يعمل بثلاث طبقات:
/// - `--dart-define=MARINA_DISABLE_DEVICE_REGISTRATION=true` في
///   بناءات CI/المحاكي (مضاف في workflows).
/// - بيئة flutter test (`FLUTTER_TEST=true`).
/// - وضع debug لا يكفي وحده (تطوير المالك على جهاز حقيقي يحتاج
///   التسجيل)، لذا لا يُستخدم.
abstract final class DeviceRegistrationGuard {
  static const bool _disabledByDefine = bool.fromEnvironment(
    'MARINA_DISABLE_DEVICE_REGISTRATION',
  );

  static bool get isDisabled {
    if (_disabledByDefine) return true;
    if (kIsWeb) return false;
    try {
      return Platform.environment['FLUTTER_TEST'] == 'true';
    } catch (_) {
      return false;
    }
  }
}
