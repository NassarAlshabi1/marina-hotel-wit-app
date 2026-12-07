/// هوية الجهاز الحالية.
///
/// معرّفة في ملف محايد (لا يستورد أي DAO أو Repository) حتى تستطيع طبقة
/// الوصول للبيانات قراءة معرّف الجهاز دون استيراد AppwriteSyncManager,
/// وهو ما كان ينشئ دورة استيراد بين الـ DAOs ومدير المزامنة.
class DeviceIdentity {
  DeviceIdentity._();

  /// النسخة الوحيدة المستخدمة في التطبيق.
  static final DeviceIdentity instance = DeviceIdentity._();

  /// معرّف الجهاز المسجَّل، أو null قبل التسجيل.
  String? currentDeviceId;
}
