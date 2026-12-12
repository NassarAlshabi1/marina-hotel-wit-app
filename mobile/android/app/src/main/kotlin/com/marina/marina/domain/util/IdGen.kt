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

    /**
     * UUID v5 لليلة الحجز: SHA-1 على (بايتات الـnamespace + الاسم)،
     * الاسم `marina:booking_night:<uuid-بلا-شرطات-صغير>:<مفتاح اليوم>`.
     */
    fun bookingNightUuid(bookingLocalUuid: String, hotelDayKey: String): String {
        val normalizedBookingUuid = bookingLocalUuid
            .trim()
            .lowercase(Locale.US)
            .replace("-", "")
        val normalizedDayKey = hotelDayKey.trim()
        return uuidV5(
            URL_NAMESPACE,
            "marina:booking_night:$normalizedBookingUuid:$normalizedDayKey"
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
    fun hotelDayLedgerUuid(hotelDayKey: String): String =
        uuidV5(URL_NAMESPACE, "marina:hotel_day_ledger:${hotelDayKey.trim()}")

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
