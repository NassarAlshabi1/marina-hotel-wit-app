import 'package:uuid/uuid.dart';

class IdGen {
  static const _uuid = Uuid();
  static String uuid() => _uuid.v4();

  /// UUID حتمي لاسم ثابت، لاستخدامه في السجلات المشتقة عبر الأجهزة.
  static String stableUuid(String name) => _uuid.v5(Namespace.url.value, name);

  static String bookingNightUuid({
    required String bookingUuid,
    required String hotelDayKey,
  }) {
    final bookingIdentity = bookingUuid.trim().toLowerCase().replaceAll(
      '-',
      '',
    );
    return stableUuid(
      'marina-hotel:booking-night:v1:$bookingIdentity:$hotelDayKey',
    );
  }

  /// تطبيع UUID للمقارنة: بلا شرطات، حروف صغيرة.
  static String normalizeUuid(String? value) =>
      (value ?? '').trim().toLowerCase().replaceAll('-', '');

  /// معرّف حتمي لحركة ردّ الرصيد الدائن عند مغادرة حجز — مشتق من
  /// UUID الحجز وحده فيستحيل ردّان لنفس المغادرة على أي جهاز؛
  /// [generation] يزيد فقط إن أُلغي الرد السابق فعاد الرصيد دائناً.
  static String checkoutRefundUuid(
    String bookingLocalUuid, {
    int generation = 0,
  }) {
    return stableUuid(
      'marina:checkout_refund:${normalizeUuid(bookingLocalUuid)}:$generation',
    );
  }

  /// معرّف قصير (8 أحرف) قابل للقراءة — يُستخدم في أسماء الأجهزة
  static String shortId() => _uuid.v4().substring(0, 8);
}
