import 'package:uuid/uuid.dart';

class IdGen {
  static const _uuid = Uuid();
  static String uuid() => _uuid.v4();

  /// معرّف قصير (8 أحرف) قابل للقراءة — يُستخدم في أسماء الأجهزة
  static String shortId() => _uuid.v4().substring(0, 8);

  /// معرّف UUID حتمي (Deterministic v5) لليلة الحجز مشتق من (bookingLocalUuid, hotelDayKey).
  /// يضمن أن أي جهازين يولّدان نفس الليلة لنفس الحجز ينتجان نفس الـ localUuid تماماً،
  /// فلا تتكرر مستندات booking_nights على Appwrite Cloud أو محلياً أبداً.
  static String bookingNightUuid(String bookingLocalUuid, String hotelDayKey) {
    final normalizedBookingUuid = normalizeUuid(bookingLocalUuid);
    final normalizedDayKey = hotelDayKey.trim();
    return _uuid.v5(
      Namespace.url.value,
      'marina:booking_night:$normalizedBookingUuid:$normalizedDayKey',
    );
  }

  /// تطبيع UUID للمقارنة: بلا شرطات، حروف صغيرة، بلا مسافات طرفية.
  /// المزامنة قد تخزّن الصيغة المضغوطة (32 حرفاً) بينما الحجز يحمل
  /// الصيغة المشروطة — وهما نفس الهوية.
  static String normalizeUuid(String? value) =>
      (value ?? '').trim().toLowerCase().replaceAll('-', '');

  /// هل يمثلان نفس الـ UUID بصرف النظر عن الشرطات/الحالة؟
  /// القيم الفارغة لا تتطابق أبداً.
  static bool sameUuid(String? a, String? b) {
    final na = normalizeUuid(a);
    return na.isNotEmpty && na == normalizeUuid(b);
  }

  /// صيغتا UUID كما قد تُخزّنان (مشروطة ومضغوطة بلا شرطات) لاستعلامات
  /// `isIn` — حتى يلتقط المحرك السجلات أياً كان تنسيق أي الطرفين.
  static List<String> uuidVariants(String? rawUuid) {
    final trimmed = (rawUuid ?? '').trim();
    if (trimmed.isEmpty) return const [];
    final compact = trimmed.replaceAll('-', '');
    return <String>{
      trimmed,
      if (compact.isNotEmpty) compact,
      // الصيغة المشروطة المُعاد بناؤها إن كان المدخل مضغوطاً.
      if (compact.length == 32)
        '${compact.substring(0, 8)}-${compact.substring(8, 12)}-'
            '${compact.substring(12, 16)}-${compact.substring(16, 20)}-'
            '${compact.substring(20)}',
    }.toList(growable: false);
  }

  /// معرّف حتمي لحركة ردّ الرصيد الدائن عند مغادرة حجز.
  /// مشتق من UUID الحجز وحده (جيل 0) فيستحيل إنشاء ردّين لنفس المغادرة
  /// على أي جهاز؛ [generation] يزيد فقط إن أُلغي الرد السابق فعاد الرصيد
  /// الدائن ويحتاج رداً جديداً بهوية مختلفة.
  static String checkoutRefundUuid(
    String bookingLocalUuid, {
    int generation = 0,
  }) {
    return _uuid.v5(
      Namespace.url.value,
      'marina:checkout_refund:${normalizeUuid(bookingLocalUuid)}:$generation',
    );
  }
}
