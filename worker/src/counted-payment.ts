// ═══════════════════════════════════════════════════════════════
//  counted-payment.ts — تعريف «الدفعة المحسوبة» الموحّد خادمياً
//
//  المصدر الواحد الذي تطابق به كل أسطح Worker تعريف Android
//  (Payment.kt: CountedPaymentPredicate):
//
//    دفعة محسوبة = غير محذوفة ناعمياً
//                 ∧ غير مبطلة بأي علامة (is_voided أو voided_at > 0
//                   أو void_reason غير فارغ)
//                 ∧ غير معلّقة (is_pending_balance)
//                 ∧ ليست ردّ مغادرة (reference_number يبدأ بـ
//                   CHECKOUT_REFUND بعد trim) لحجز ما زال بلا
//                   actual_checkout (حجز «نشط» بهذا المعنى وحده،
//                   لا يعتمد على status).
//
//  قبل هذا التوحيد كانت finance والتقرير اليومي وai وإعادة حساب
//  total_paid_cached تفحص is_voided/is_pending_balance فقط، فدفعة
//  مبطلة بعلامة voided_at/void_reason وحدها — أو رد مغادرة لحجز
//  لم يغادر بعد — تُحسب إيراداً خادمياً وتُستبعد على الجهاز، فيتباعد
//  الرقمان بصمت. كل سطح يستعمل هذه المسندات الآن فلا نسخة ثانية
//  تتباعد.
//
//  ربط الحجز يطابق Android: booking_uuid_cache أولاً، والمعرّف
//  المحلي (booking_local_id) فقط عند غياب UUID الدفعة. حجز غير قابل
//  للحل لا يثبت النشاط فلا يُستبعد الردّ بهذا السبب وحده.
// ═══════════════════════════════════════════════════════════════

/** علامة إبطال بأي حقل — alias لجدول payments في الاستعلام. */
export function voidMarkedExpr(alias: string): string {
  return (
    `(COALESCE(${alias}.is_voided, 0) != 0` +
    ` OR COALESCE(${alias}.voided_at, 0) > 0` +
    ` OR TRIM(COALESCE(${alias}.void_reason, '')) != '')`
  );
}

/** ردّ مغادرة: مرجع يبدأ بـ CHECKOUT_REFUND بعد trim (كما Android). */
export function checkoutRefundExpr(alias: string): string {
  return `TRIM(COALESCE(${alias}.reference_number, '')) LIKE 'CHECKOUT_REFUND%'`;
}

/**
 * ردّ مغادرة لحجز بلا مغادرة فعلية: يُستبعد من المحسوب لأن الحجز
 * ما زال نشطاً فالردّ لم يستحق بعد. EXISTS على bookings غير
 * المحذوفة وactual_checkout فارغ/null.
 */
export function activeBookingRefundExpr(alias: string): string {
  return (
    `(${checkoutRefundExpr(alias)} AND EXISTS (` +
    `SELECT 1 FROM bookings cb WHERE cb.deleted_at IS NULL` +
    ` AND TRIM(COALESCE(cb.actual_checkout, '')) = ''` +
    ` AND ((TRIM(COALESCE(${alias}.booking_uuid_cache, '')) != ''` +
    ` AND cb.local_uuid = ${alias}.booking_uuid_cache)` +
    ` OR (TRIM(COALESCE(${alias}.booking_uuid_cache, '')) = ''` +
    ` AND ${alias}.booking_local_id IS NOT NULL AND cb.id = ${alias}.booking_local_id))))`
  );
}

/** مسند الدفعة المحسوبة الكامل (بلا شرط نافذة زمنية). */
export function countedPaymentExpr(alias: string): string {
  return (
    `(${alias}.deleted_at IS NULL` +
    ` AND NOT ${voidMarkedExpr(alias)}` +
    ` AND COALESCE(${alias}.is_pending_balance, 0) = 0` +
    ` AND NOT ${activeBookingRefundExpr(alias)})`
  );
}
