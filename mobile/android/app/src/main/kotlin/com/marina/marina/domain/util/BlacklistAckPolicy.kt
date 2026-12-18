package com.marina.marina.domain.util

import com.marina.marina.domain.model.BlacklistAcknowledgement
import com.marina.marina.domain.model.BlacklistEntry

/**
 * سياسة منع تكرار تنبيه Blacklist بعد إقرار موثّق (فحصا #1 و#13):
 * دالة نقية قابلة للاختبار، تُستخدم في مسار الحجز وخدمة التنبيهات.
 *
 * يُكتم التنبيه فقط إن وُجد إقرار لنفس bookingUuid × blacklistUuid
 * وبنفس اسم النزيل المطبّع، وبمستوى ≥ المستوى الحالي، ودون مطابقة
 * هوية/هاتف لم تكن في الإقرار. تغيّر الاسم أو ارتفاع المستوى أو
 * سجل جديد أو دليل هوية/هاتف جديد = تنبيه جديد.
 */
object BlacklistAckPolicy {

    fun isAcknowledged(
        entry: BlacklistEntry,
        result: BlacklistNameMatcher.Result,
        guestNameNormalized: String,
        acknowledgements: List<BlacklistAcknowledgement>
    ): Boolean {
        if (entry.localUuid.isBlank()) return false
        return acknowledgements.any { ack ->
            ack.blacklistUuid == entry.localUuid &&
                ack.guestNameNormalized == guestNameNormalized &&
                ack.level >= result.level &&
                (!result.identityMatch || ack.identityMatch) &&
                (!result.phoneMatch || ack.phoneMatch)
        }
    }

    /** التطابقات المنبِّهة غير المُقرّ بها بعد، مرتبة بالمستوى ثم الوزن. */
    fun unacknowledgedAlerts(
        matches: List<Pair<BlacklistEntry, BlacklistNameMatcher.Result>>,
        guestNameNormalized: String,
        acknowledgements: List<BlacklistAcknowledgement>
    ): List<Pair<BlacklistEntry, BlacklistNameMatcher.Result>> =
        matches
            .filter { it.second.shouldAlert }
            .filterNot { (entry, result) ->
                isAcknowledged(entry, result, guestNameNormalized, acknowledgements)
            }
            .sortedWith(
                compareByDescending<Pair<BlacklistEntry, BlacklistNameMatcher.Result>> {
                    it.second.level.ordinal
                }.thenByDescending { it.second.score }
            )
}
