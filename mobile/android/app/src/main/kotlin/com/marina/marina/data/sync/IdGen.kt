package com.marina.marina.data.sync

import java.nio.ByteBuffer
import java.security.MessageDigest
import java.util.UUID

/**
 * معرّفات حتمية تطابق `IdGen` في الفرع المرجعي Dart
 * (`mobile/lib/utils/id.dart`).
 *
 * [bookingNightUuid] هو المهم هنا: هوية الليلة تُشتق من هوية الحجز ومفتاح
 * اليوم الفندقي، فيولّد أي جهازين نفس `local_uuid` لنفس الليلة. بدونها
 * يولّد كل جهاز هوية مختلفة فتصبح الليلة الواحدة صفين عند السحب (انظر
 * `docs/drafts/nights-rebuild-after-pull.md` القرار D5).
 */
object IdGen {

    /** `Namespace.url` — نفس القيمة التي يستعملها `uuid.v5` في Dart. */
    private val NAMESPACE_URL: UUID = UUID.fromString("6ba7b811-9dad-11d1-80b4-00c04fd430c8")

    /**
     * UUIDv5 لليلة حجز — نظير `IdGen.bookingNightUuid`
     * (`utils/id.dart:13`): تطبيع هوية الحجز (trim + lowercase + بلا شرطات)
     * ثم الاسم `marina:booking_night:<uuid>:<hotelDayKey>`.
     */
    fun bookingNightUuid(bookingLocalUuid: String, hotelDayKey: String): String {
        val normalizedBookingUuid = bookingLocalUuid.trim().lowercase().replace("-", "")
        val normalizedDayKey = hotelDayKey.trim()
        return uuidV5(NAMESPACE_URL, "marina:booking_night:$normalizedBookingUuid:$normalizedDayKey")
    }

    /** UUIDv5 (SHA-1) وفق RFC 4122 — مطابق لنتائج `uuid` في Dart و`uuid5` في Python. */
    internal fun uuidV5(namespace: UUID, name: String): String {
        val digest = MessageDigest.getInstance("SHA-1")
        digest.update(
            ByteBuffer.allocate(16)
                .putLong(namespace.mostSignificantBits)
                .putLong(namespace.leastSignificantBits)
                .array()
        )
        val hash = digest.digest(name.toByteArray(Charsets.UTF_8)).copyOf(16)
        // version = 5
        hash[6] = ((hash[6].toInt() and 0x0F) or 0x50).toByte()
        // variant = RFC 4122
        hash[8] = ((hash[8].toInt() and 0x3F) or 0x80).toByte()
        val buffer = ByteBuffer.wrap(hash)
        return UUID(buffer.long, buffer.long).toString()
    }
}
