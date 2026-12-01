import 'appwrite_device_identity.dart';

/// حامل معرّف الجهاز الثابت (static) — مستقل عن [AppwriteSyncManager].
///
/// ✅ ملف leaf (لا يستورد أي خدمة) حتى تستورده الـ DAOs والمستودعات
/// مباشرة: كانت تستورد `AppwriteSyncManager` الضخم فقط لأجل هذا
/// المعرّف، ما كان يسبب حلقة استيراد دائرية بين طبقة الخدمات والـ DAOs
/// (appwrite_sync_manager → booking_derived_fields → outbox_dao →
/// appwrite_sync_manager).
class SyncDeviceIdHolder {
  SyncDeviceIdHolder._();

  static String? _deviceId;

  /// المعرّف الحالي للجهاز — يُستخدم من DAOs/Repositories لتعيين
  /// deviceId عند إنشاء سجلات جديدة محلياً.
  static String? get current => _deviceId;

  /// تحديث المعرّف — يُستدعى عند تسجيل الجهاز أو تهيئة المزامنة.
  static void update(String? id) {
    _deviceId = AppwriteDeviceIdentity.normalize(id);
  }
}
