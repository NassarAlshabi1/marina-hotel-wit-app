package com.marina.marina.domain.util

import java.nio.ByteBuffer
import java.security.MessageDigest
import java.util.Locale
import java.util.UUID

/**
 * مولد المعرّفات — نظير `IdGen` في Dart (`lib/utils/id.dart`).
 *
 * الأهم هنا [bookingNightUuid]: معرّف UUID حتمي (Deterministic v5) لليلة
 * الحجز مشتق من (bookingLocalUuid, hotelDayKey). يضمن أن أي جهازين
 * (Flutter/Android) يولّدان نفس الليلة لنفس الحجز ينتجان نفس `localUuid`
 * تماماً، فلا تتكرر مستندات `booking_nights` على السحابة أو محلياً أبداً
 * — نفس خوارزمية `Uuid.v5(Namespace.url, ...)` في Dart.
 */
object IdGen {

    /** RFC 4122 «URL» namespace — نفس قيمة `Namespace.url.value` في Dart. */
    private val URL_NAMESPACE: UUID = UUID.fromString("6ba7b811-9dad-11d1-80b4-00c04fd430c8")

    /** تطبيع UUID كما في Dart: قصّ، حروف صغيرة، وبلا شرطات. */
    fun normalizeUuid(value: String?): String =
        (value ?: "").trim().lowercase(Locale.US).replace("-", "")

    /**
     * UUID v5 لليلة **جديدة** بصيغة Dart حرفياً
     * (`IdGen.bookingNightUuid` في `lib/utils/id.dart`):
     * `marina-hotel:booking-night:v1:<uuid-بلا-شرطات-صغير>:<مفتاح اليوم>`.
     *
     * لا تُعاد كتابة هوية ليلة قائمة بهذه الدالة: مسارات إعادة البناء
     * والإحياء تحتفظ بـ`localUuid` الصف الموجود وتستدعيها فقط عند
     * غياب صف/هوية، فلا تتغير هوية تاريخية ولا تُستبدل.
     */
    fun bookingNightUuid(bookingLocalUuid: String, hotelDayKey: String): String {
        val normalizedBookingUuid = normalizeUuid(bookingLocalUuid)
        // UUID حجز فارغ يولّد هوية ليلة واحدة لكل الحجوزات الفارغة
        // فيسرق الثاني ليلة الأول؛ الرفض صريح ولا بديل local-<id>.
        require(normalizedBookingUuid.isNotEmpty()) {
            "لا هوية ليلة حتمية بلا UUID حجز"
        }
        val normalizedDayKey = hotelDayKey.trim()
        require(normalizedDayKey.isNotEmpty()) { "مفتاح اليوم الفندقي فارغ" }
        return uuidV5(
            URL_NAMESPACE,
            "marina-hotel:booking-night:v1:$normalizedBookingUuid:$normalizedDayKey"
        )
    }

    /**
     * UUID v5 لردّ مغادرة **جديد** بصيغة Dart حرفياً
     * (`IdGen.checkoutRefundUuid`): الجيل يبدأ من 0، ولا يتقدم إلا
     * إذا كانت هوية الجيل الحالي موجودة أصلاً (ملغاة/محذوفة)؛ الرد
     * القائم بهوية قديمة لا يُمسّ ولا يُعاد توليده.
     */
    fun checkoutRefundUuid(bookingLocalUuid: String, generation: Int = 0): String {
        require(generation >= 0) { "جيل رد المغادرة لا يكون سالباً" }
        require(normalizeUuid(bookingLocalUuid).isNotEmpty()) {
            "لا هوية رد مغادرة حتمية بلا UUID حجز"
        }
        return uuidV5(
            URL_NAMESPACE,
            "marina:checkout_refund:${normalizeUuid(bookingLocalUuid)}:$generation"
        )
    }

    /**
     * ✅ (2026-12-13) UUID v5 حتمي لسجل اليوم الفندقي ([HotelDayLedger])
     * مشتق من مفتاح اليوم وحده — مفتاح اليوم الفندقي فريد عالمياً بطبيعته
     * (فريد في D1 بقيود UNIQUE و محلياً بـidx_ledger_day)، فأي جهازين يحسبان
     * ملخص اليوم نفسه ينتجان نفس `localUuid` فتتقارب النسخ على صفّ واحد
     * لكل يوم بدل تكرار صفوف بمعرّفات عشوائية متفرقة. (توجيه المالك
     * 2026-12-13: سجل اليوم الفندقي يدخل نطاق المزامنة — إلغاء خطة D8).
     */
    fun hotelDayLedgerUuid(hotelDayKey: String): String {
        require(hotelDayKey.isNotBlank()) { "مفتاح اليوم الفندقي فارغ" }
        return uuidV5(URL_NAMESPACE, "marina:hotel_day_ledger:${hotelDayKey.trim()}")
    }

    /**
     * ملكية صف حتمي قبل تبنيه: الرقمي المحلي مطابق، أو ذاكرة UUID
     * مطابقة بعد التطبيع. صف حجز آخر بهوية حتمية مصادفة/إرثية لا
     * يُتبنى ولا يُعاد ربطه ولا يُسعَّر بسعر هذا الحجز.
     */
    fun ownsDeterministicRow(
        rowBookingLocalId: Long?,
        rowBookingUuidCache: String?,
        bookingLocalId: Long,
        bookingLocalUuid: String
    ): Boolean {
        if (rowBookingLocalId != null && rowBookingLocalId == bookingLocalId) return true
        val rowUuid = normalizeUuid(rowBookingUuidCache)
        val bookingUuid = normalizeUuid(bookingLocalUuid)
        return rowUuid.isNotEmpty() && bookingUuid.isNotEmpty() && rowUuid == bookingUuid
    }

    /**
     * هوية ليلة جديدة: حتمية من UUID حجز مثبت، وإلا عشوائية فريدة
     * لهذا الصف وحده — لا هوية مشتركة بين حجوزات فارغة الهوية.
     */
    fun bookingNightUuidOrRandom(bookingLocalUuid: String, hotelDayKey: String): String =
        if (normalizeUuid(bookingLocalUuid).isEmpty()) UUID.randomUUID().toString()
        else bookingNightUuid(bookingLocalUuid, hotelDayKey)

    /** UUID v5 (name-based, SHA-1) — RFC 4122 §4.3. */
    fun uuidV5(namespace: UUID, name: String): String {
        val nsBytes = ByteBuffer.allocate(16).apply {
            putLong(namespace.mostSignificantBits)
            putLong(namespace.leastSignificantBits)
        }.array()
        val digest = MessageDigest.getInstance("SHA-1")
        val hash = digest.digest(nsBytes + name.toByteArray(Charsets.UTF_8)).copyOf(16)
        // إصدار 5 + متغير RFC — نفس تعديل مكتبة Dart.
        hash[6] = ((hash[6].toInt() and 0x0F) or 0x50).toByte()
        hash[8] = ((hash[8].toInt() and 0x3F) or 0x80).toByte()
        val buffer = ByteBuffer.wrap(hash)
        return UUID(buffer.long, buffer.long).toString()
    }
}
