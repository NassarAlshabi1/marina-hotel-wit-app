import 'package:flutter/foundation.dart';
import 'package:marina_hotel_mobile/utils/debug_log.dart';

/// إعدادات Cloudflare المركزية — البديل المكافئ لـ AppwriteConfig
/// في طبقة الوصول للمستندات (REST الخاص بالـ Worker).
///
/// القيم السحابية هنا تخصّ Cloudflare Worker/D1 بدل Appwrite:
///  - endpoint  ← عنوان الـ Cloudflare Worker
///  - projectId ← اسم الـ Worker (الهوية المنطقية للمشروع على Cloudflare)
///  - databaseId← اسم قاعدة البيانات المنطقية للمشروع
class CloudflareAppConfig {
  // Cloudflare Worker Endpoint
  // غيّره عبر --dart-define=CLOUDFLARE_WORKER_URL=... للـ CI أو بيئات أخرى
  static const String endpoint = String.fromEnvironment(
    'CLOUDFLARE_WORKER_URL',
    defaultValue: 'https://marina-hotel-api.adenmarina2.workers.dev',
  );

  // الهوية المنطقية للمشروع — اسم الـ Worker المنشور على حساب
  // Cloudflare الخاص بالتطبيق.
  static const String projectId = 'marina-hotel-api';

  // اسم قاعدة البيانات المنطقية (D1) — يستخدمه مسار REST للمستندات
  // ويتطابق مع $databaseId في حمولات المزامنة.
  static const String databaseId = 'marina';

  // ═══════════════════════════════════════════════════════════════
  //  API Key اختياري — لا تضع مفتاحاً سرياً في تطبيق الهاتف
  // ═══════════════════════════════════════════════════════════════
  // مفاتيح --dart-define تُضمّن في APK ويمكن استخراجها؛ القيمة الافتراضية
  // فارغة. يدعم CloudflareConfigManager إعداداً يدوياً للتوافق.
  static const String defaultApiKey = String.fromEnvironment(
    'CLOUDFLARE_API_KEY',
  );

  // أسماء جداول D1 (المكافئة لمجموعات Appwrite سابقاً)
  static const String roomsCollectionId = 'rooms';
  static const String bookingsCollectionId = 'bookings';
  static const String paymentsCollectionId = 'payments';
  static const String expensesCollectionId = 'expenses';
  static const String employeesCollectionId = 'employees';
  static const String debtsCollectionId = 'debts';
  static const String devicesCollectionId = 'devices';
  static const String syncLogsCollectionId = 'sync_logs';

  // إضافات الجداول المتوفرة في local_db
  static const String bookingNotesCollectionId = 'booking_notes';
  static const String cashTransactionsCollectionId = 'cash_transactions';
  static const String bookingNightsCollectionId = 'booking_nights';
  // ❌ hotel_day_ledger — جدول محلي فقط، لا يتم مزامنته
  static const String salaryCyclesCollectionId = 'salary_cycles';
  static const String salaryPaymentsCollectionId = 'salary_payments';
  static const String shiftNotesCollectionId = 'shift_notes';
  static const String blacklistCollectionId = 'blacklist';

  // جداول التدقيق المالي والتعديلات
  static const String priceAdjustmentsCollectionId = 'price_adjustments';
  static const String bookingPriceAdjustmentsCollectionId =
      'booking_price_adjustments';
  static const String auditLogsCollectionId = 'audit_logs';
  static const String paymentVoidsCollectionId = 'payment_voids';

  // جدول معلومات النزلاء
  static const String guestInfosCollectionId = 'guest_infos';

  // جدول سحوبات الرواتب
  static const String salaryWithdrawalsCollectionId = 'salary_withdrawals';

  // جدول سجلات ترحيل الرواتب
  static const String salaryCarryOverLogsCollectionId =
      'salary_carry_over_logs';

  // جدول إعدادات التطبيق (واتساب، وغيرها)
  static const String appSettingsCollectionId = 'app_settings';
  static const String appUsersCollectionId = 'app_users';
  static const String inventoryItemsCollectionId = 'inventory_items';
  static const String inventoryTransactionsCollectionId =
      'inventory_transactions';

  /// خرائط أسماء الكيانات إلى أسماء جداول D1.
  /// تستخدم لتحويل اسم الكيان في outbox (مثل 'bookings') إلى اسم الجدول
  /// في Cloudflare D1. الاسم واحد، لكن هذه الخريطة تسمح بتغيير الأسماء
  /// مستقبلاً دون تعديل كل الاستدعاءات.
  static const Map<String, String> _entityToCollection = {
    'rooms': roomsCollectionId,
    'bookings': bookingsCollectionId,
    'payments': paymentsCollectionId,
    'expenses': expensesCollectionId,
    'employees': employeesCollectionId,
    'debts': debtsCollectionId,
    'booking_notes': bookingNotesCollectionId,
    'shift_notes': shiftNotesCollectionId,
    'cash_transactions': cashTransactionsCollectionId,
    'booking_nights': bookingNightsCollectionId,
    'salary_cycles': salaryCyclesCollectionId,
    'salary_payments': salaryPaymentsCollectionId,
    'salary_withdrawals': salaryWithdrawalsCollectionId,
    'salary_carry_over_logs': salaryCarryOverLogsCollectionId,
    'blacklist': blacklistCollectionId,
    'price_adjustments': priceAdjustmentsCollectionId,
    'booking_price_adjustments': bookingPriceAdjustmentsCollectionId,
    'audit_logs': auditLogsCollectionId,
    'payment_voids': paymentVoidsCollectionId,
    'guest_infos': guestInfosCollectionId,
    'app_settings': appSettingsCollectionId,
    'app_users': appUsersCollectionId,
    'inventory_items': inventoryItemsCollectionId,
    'inventory_transactions': inventoryTransactionsCollectionId,
  };

  /// يحوّل اسم الكيان إلى اسم جدول في Cloudflare D1.
  /// يُرجع null إذا لم يكن الكيان معروفاً (مثل 'hotel_day_ledger' المحلي فقط).
  static String? collectionIdFor(String entity) {
    return _entityToCollection[entity];
  }

  /// العكس: اسم الجدول → اسم الكيان — يغذّي المسار السريع على مستوى
  /// السجل من أحداث المزامنة. يُرجع null للجداول غير المُخزَّنة محلياً
  /// كصفوف مزامنة (devices, sync_logs).
  static String? entityForCollectionId(String collectionId) {
    for (final entry in _entityToCollection.entries) {
      if (entry.value == collectionId) return entry.key;
    }
    return null;
  }

  // إعدادات المزامنة
  static const Duration syncInterval = Duration(minutes: 15);
  static const Duration cacheExpiry = Duration(hours: 6);
  static const int maxCacheSizeMB = 20;
  static const int maxRetries = 3;
  static const Duration initialRetryDelay = Duration(seconds: 2);
  static const double retryBackoffMultiplier =
      2.0; // Exponential backoff multiplier

  // إعدادات Timeout
  static const Duration defaultTimeout = Duration(seconds: 30);
  static const Duration longTimeout = Duration(minutes: 2); // للعمليات الكبيرة

  // إعدادات Pagination
  static const int defaultPageSize = 25; // عدد السجلات في كل صفحة
  static const int maxPageSize = 100; // الحد الأقصى للسجلات
  static const int batchSize = 50; // عدد السجلات في كل دفعة

  /// طباعة الإعدادات (للتشخيص)
  static void printConfig() {
    if (kDebugMode) {
      dlog('═══════════════════════════════════════');
      dlog('🔧 Cloudflare Configuration');
      dlog('═══════════════════════════════════════');
      dlog(() => 'Endpoint: $endpoint');
      dlog(() => 'Project ID: $projectId');
      dlog(() => 'Database ID: $databaseId');
      dlog(() => 'Sync Interval: ${syncInterval.inMinutes} minutes');
      dlog(() => 'Cache Expiry: ${cacheExpiry.inHours} hours');
      dlog(() => 'Max Cache Size: $maxCacheSizeMB MB');
      dlog(() => 'Default Page Size: $defaultPageSize');
      dlog(() => 'Max Page Size: $maxPageSize');
      dlog(() => 'Batch Size: $batchSize');
      dlog(() => 'Max Retries: $maxRetries');
      dlog(() => 'Default Timeout: ${defaultTimeout.inSeconds}s');
      dlog(() => 'Long Timeout: ${longTimeout.inSeconds}s');
      dlog('═══════════════════════════════════════');
    }
  }

  /// التحقق من صحة الإعدادات
  static bool validateConfig() {
    if (projectId == 'YOUR_PROJECT_ID_HERE') {
      dlog('❌ Error: Please set your Cloudflare Project ID');
      return false;
    }
    return true;
  }
}
