import 'package:flutter/services.dart';

/// تحويل رموز خطأ Google Sign-In إلى رسائل عربية واضحة.
///
/// ملف مستقل حتى تبقى [GoogleDriveBackupService] خالية من الاستيراد
/// المباشر لحزم Flutter (PlatformException هي الاعتمادية الوحيدة).
String googleSignInArabicErrorMessage(Object error) {
  if (error is PlatformException) {
    switch (error.code) {
      case 'sign_in_failed':
        if (error.message?.contains('10') ?? false) {
          return 'خطأ في إعدادات التطبيق. تم إصلاح هذا الخطأ في التحديث الجديد.';
        }
        return 'فشل في تسجيل الدخول. تأكد من اتصال الإنترنت وأعد المحاولة.';
      case 'network_error':
        return 'خطأ في الشبكة. تحقق من اتصال الإنترنت وأعد المحاولة.';
      case 'sign_in_canceled':
        return 'تم إلغاء تسجيل الدخول من قبل المستخدم.';
      case 'sign_in_required':
        return 'مطلوب تسجيل الدخول للوصول إلى هذه الميزة.';
      default:
        return 'خطأ في تسجيل الدخول: ${error.code}';
    }
  }
  return 'خطأ غير متوقع في تسجيل الدخول: $error';
}
