package com.marina.marina.domain.util

import com.marina.marina.domain.model.BlacklistAcknowledgement
import com.marina.marina.domain.model.BlacklistEntry
import com.marina.marina.domain.util.BlacklistNameMatcher.Level
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * عقد محرك Blacklist بعد فحص 2026-12-18 (بنود 3–8 و13 و14):
 * أزواج سلبية، هوية/هاتف وحدهما وصيغهما، 2/3/5 أجزاء، بن،
 * مركّبات الدين، لاتيني/نقحرة، إسقاط «ال»، ندرة، عبر المواضع،
 * إقرار ومنع تكرار، وإخفاء عن غير المدير/المشرف.
 */
class BlacklistEngineContractTest {

    // ─── بند 4: أزواج سلبية لا تُقرَّب أبدًا ──────────────────────────

    @Test fun negativePairsNeverFuzzy() {
        assertFalse(BlacklistNameMatcher.similar("محمد", "محمود"))
        assertFalse(BlacklistNameMatcher.similar("أحمد", "محمد"))
        assertFalse(BlacklistNameMatcher.similar("حسن", "حسين"))
        assertFalse(BlacklistNameMatcher.similar("عمر", "عمرو"))
        assertFalse(BlacklistNameMatcher.similar("خالد", "خالدة"))
    }

    @Test fun negativePairsInThirdSlotDoNotMatch() {
        val r = BlacklistNameMatcher.match(
            "خالد سالم محمد العريقي", "خالد سالم محمود العريقي"
        )
        assertEquals(3, r.matchedCount)
        assertTrue(r.differingParts.any { it.blacklistPart == "محمد" })
    }

    @Test fun firstAndSecondExactOnlyNoFuzzy() {
        val r = BlacklistNameMatcher.match(
            "محمذ سالم علي القحطاني", "محمد سالم علي القحطاني"
        )
        assertEquals(3, r.matchedCount)
        assertFalse(r.matchedParts.any { it.part == BlacklistNameMatcher.Part.FIRST })
    }

    @Test fun surnameFuzzyAllowedWithGuards() {
        val r = BlacklistNameMatcher.match(
            "خالد سالم علي الشمري", "خالد سالم علي الشميري"
        )
        assertEquals(4, r.matchedCount)
        assertTrue(r.matchedParts.any { it.fuzzy })
    }

    // ─── بند 3: هوية/هاتف مستقلان ────────────────────────────────────

    @Test fun identityAloneVeryHigh() {
        val r = BlacklistNameMatcher.match(
            "محمد أحمد صالح القحطاني", "خالد سالم علي العريقي",
            identityMatch = true
        )
        assertEquals(0, r.matchedCount)
        assertEquals(Level.VERY_HIGH, r.level)
        assertTrue(r.shouldAlert)
        assertTrue(r.summary().contains("رقم هوية مطابق"))
    }

    @Test fun phoneAloneHighAndRaisesNameMatch() {
        val alone = BlacklistNameMatcher.match(
            "محمد أحمد صالح القحطاني", "خالد سالم علي العريقي",
            phoneMatch = true
        )
        assertEquals(Level.HIGH, alone.level)
        assertTrue(alone.shouldAlert)

        val twoParts = BlacklistNameMatcher.match(
            "محمد أحمد صالح القحطاني", "محمد أحمد علي العريقي",
            phoneMatch = true
        )
        assertEquals(Level.HIGH, twoParts.level)

        val threeParts = BlacklistNameMatcher.match(
            "أحمد سالم محمد العريقي", "أحمد خالد محمد العريقي",
            phoneMatch = true
        )
        assertEquals(Level.VERY_HIGH, threeParts.level)
    }

    // ─── بند 10: تطبيع هاتف/هوية ─────────────────────────────────────

    @Test fun phoneNormalizationForms() {
        assertTrue(
            BlacklistContactNormalizer.phonesMatch("+967 777 123 456", "0777123456")
        )
        assertTrue(
            BlacklistContactNormalizer.phonesMatch("00967777123456", "777123456")
        )
        assertTrue(
            BlacklistContactNormalizer.phonesMatch("٧٧٧١٢٣٤٥٦", "777123456")
        )
        assertFalse(BlacklistContactNormalizer.phonesMatch("12345", "12345"))
        assertFalse(
            BlacklistContactNormalizer.phonesMatch("777123456", "777123457")
        )
    }

    @Test fun nationalIdNormalizationForms() {
        assertTrue(
            BlacklistContactNormalizer.nationalIdsMatch("12-34 56", "١٢٣٤٥٦")
        )
        assertFalse(BlacklistContactNormalizer.nationalIdsMatch("123", "123"))
        assertFalse(
            BlacklistContactNormalizer.nationalIdsMatch("123456", "123457")
        )
    }

    // ─── بند 8: 2/3/5 أجزاء وبن ومركّبات الدين ───────────────────────

    @Test fun twoPartsFullMatchHigh() {
        val r = BlacklistNameMatcher.match("محمد القحطاني", "محمد القحطاني")
        assertEquals(2, r.matchedCount)
        assertEquals(Level.HIGH, r.level)
    }

    @Test fun twoPartsSwappedReview() {
        val r = BlacklistNameMatcher.match("أحمد محمد", "محمد أحمد")
        assertEquals(2, r.matchedCount)
        assertEquals(Level.REVIEW, r.level)
    }

    @Test fun twoPartsAgainstFourPositional() {
        val surname = BlacklistNameMatcher.match(
            "محمد القحطاني", "محمد أحمد صالح القحطاني"
        )
        assertEquals(2, surname.matchedCount)
        assertEquals(0, surname.crossPositionCount)
        assertEquals(Level.REVIEW, surname.level)

        val second = BlacklistNameMatcher.match(
            "محمد أحمد", "محمد أحمد صالح القحطاني"
        )
        assertEquals(2, second.matchedCount)
        assertEquals(Level.REVIEW, second.level)
    }

    @Test fun threePartsFullVeryHighAndAgainstFourHigh() {
        val full = BlacklistNameMatcher.match(
            "محمد أحمد القحطاني", "محمد أحمد القحطاني"
        )
        assertEquals(Level.VERY_HIGH, full.level)

        val againstFour = BlacklistNameMatcher.match(
            "محمد أحمد صالح", "محمد أحمد صالح القحطاني"
        )
        assertEquals(3, againstFour.matchedCount)
        assertEquals(0, againstFour.crossPositionCount)
        assertEquals(Level.HIGH, againstFour.level)
    }

    @Test fun fiveParts() {
        assertEquals(
            5,
            BlacklistNameMatcher.nameParts("محمد أحمد صالح علي القحطاني").size
        )
        val r = BlacklistNameMatcher.match(
            "محمد أحمد صالح علي القحطاني", "محمد أحمد صالح خالد القحطاني"
        )
        assertEquals(4, r.matchedCount)
        assertEquals(Level.VERY_HIGH, r.level)
    }

    @Test fun binAndIbnDropped() {
        val bin = BlacklistNameMatcher.match(
            "محمد بن أحمد صالح القحطاني", "محمد أحمد صالح القحطاني"
        )
        assertEquals(4, bin.matchedCount)
        val ibn = BlacklistNameMatcher.match(
            "محمد ابن أحمد صالح القحطاني", "محمد أحمد صالح القحطاني"
        )
        assertEquals(4, ibn.matchedCount)
    }

    @Test fun deenCompoundsMerged() {
        val r = BlacklistNameMatcher.match(
            "نور الدين محمد صالح القحطاني", "نورالدين محمد علي القحطاني"
        )
        assertEquals(3, r.matchedCount)
        assertEquals(Level.HIGH, r.level)
        assertEquals(
            "صلاحالدين",
            BlacklistNameMatcher.nameParts("صلاح الدين محمد").first().canonical
        )
        assertEquals(
            "سيفالدين",
            BlacklistNameMatcher.nameParts("سيف الدين محمد").first().canonical
        )
    }

    // ─── بند 14: «ال» للّقب فقط واستثناء الأصلية ─────────────────────

    @Test fun alStrippedForSurnameOnlyWithExceptions() {
        val ilyas = BlacklistNameMatcher.match(
            "محمد أحمد صالح إلياس", "محمد أحمد صالح ياس"
        )
        assertEquals(3, ilyas.matchedCount)
        assertFalse(
            ilyas.matchedParts.any {
                it.part == BlacklistNameMatcher.Part.SURNAME
            }
        )
        val first = BlacklistNameMatcher.match(
            "الحسن محمد صالح القحطاني", "حسن محمد صالح القحطاني"
        )
        assertEquals(3, first.matchedCount)
        assertFalse(
            first.matchedParts.any {
                it.part == BlacklistNameMatcher.Part.FIRST
            }
        )
    }

    // ─── بندا 5 و6: ندرة وعبر المواضع ────────────────────────────────

    @Test fun ultraCommonSecondThirdAloneWeak() {
        val r = BlacklistNameMatcher.match(
            "خالد محمد أحمد العريقي", "سالم محمد أحمد القحطاني"
        )
        assertEquals(2, r.matchedCount)
        assertEquals(Level.WEAK, r.level)
        assertFalse(r.shouldAlert)
    }

    @Test fun rarityWeightsSurnameAboveCommonPair() {
        val commonPair = BlacklistNameMatcher.match(
            "محمد أحمد صالح القحطاني", "محمد أحمد علي العريقي"
        )
        val surnamePair = BlacklistNameMatcher.match(
            "علي عبدالله محمد القحطاني", "خالد عبدالله صالح القحطاني"
        )
        assertEquals(Level.REVIEW, commonPair.level)
        assertTrue(surnamePair.score > commonPair.score)
    }

    @Test fun crossPositionDowngradesThreeOfFour() {
        val r = BlacklistNameMatcher.match(
            "محمد أحمد صالح القحطاني", "أحمد محمد صالح القحطاني"
        )
        assertEquals(4, r.matchedCount)
        assertEquals(2, r.crossPositionCount)
        assertEquals(Level.HIGH, r.level)
    }

    // ─── بند 13: لاتيني ونقحرة مقصودة ────────────────────────────────

    @Test fun latinTransliterationIntentional() {
        val r = BlacklistNameMatcher.match(
            "Mohammed Ahmed Saleh Alqahtani", "محمد أحمد صالح القحطاني"
        )
        assertEquals(4, r.matchedCount)
        assertEquals(Level.VERY_HIGH, r.level)
        val muhammad = BlacklistNameMatcher.match(
            "Muhammad Abdullah", "محمد عبدالله"
        )
        assertEquals(2, muhammad.matchedCount)
        // النقحرة لا تقرّب محمد من محمود.
        val notMahmoud = BlacklistNameMatcher.match(
            "Mohammed سالم علي القحطاني", "محمود سالم علي القحطاني"
        )
        assertEquals(3, notMahmoud.matchedCount)
    }

    // ─── بندا 1 و13: إقرار ومنع تكرار وعرض كل التطابقات ──────────────

    @Test fun acknowledgementSuppressesSameLevelSameNameOnly() {
        val entry = BlacklistEntry(name = "محمد أحمد صالح القحطاني", localUuid = "bl-1")
        val review = BlacklistNameMatcher.match(
            entry.name, "محمد أحمد علي العريقي"
        )
        val ack = BlacklistAcknowledgement(
            bookingUuid = "bk-1",
            blacklistUuid = "bl-1",
            level = Level.REVIEW,
            summary = review.summary(),
            guestNameNormalized =
                ArabicNameMatcher.normalize("محمد أحمد علي العريقي"),
            performedBy = "manager",
            timestampMillis = 1_000L
        )
        assertTrue(
            BlacklistAckPolicy.isAcknowledged(
                entry, review, ack.guestNameNormalized, listOf(ack)
            )
        )
        // ارتفاع المستوى يعيد التنبيه.
        val high = BlacklistNameMatcher.match(
            entry.name, "محمد أحمد صالح العريقي"
        )
        assertEquals(Level.HIGH, high.level)
        assertFalse(
            BlacklistAckPolicy.isAcknowledged(
                entry, high, ack.guestNameNormalized, listOf(ack)
            )
        )
        // تغيّر الاسم يعيد التنبيه.
        assertFalse(
            BlacklistAckPolicy.isAcknowledged(
                entry, review,
                ArabicNameMatcher.normalize("محمد أحمد علي الحداد"),
                listOf(ack)
            )
        )
        // دليل هوية جديد يعيد التنبيه ولو بقي الاسم.
        val identity = BlacklistNameMatcher.match(
            entry.name, "محمد أحمد علي العريقي", identityMatch = true
        )
        assertFalse(
            BlacklistAckPolicy.isAcknowledged(
                entry, identity, ack.guestNameNormalized, listOf(ack)
            )
        )
    }

    @Test fun unacknowledgedAlertsAllSortedByLevel() {
        val reviewEntry =
            BlacklistEntry(name = "محمد أحمد صالح القحطاني", localUuid = "bl-1")
        val highEntry =
            BlacklistEntry(name = "محمد أحمد علي العريقي", localUuid = "bl-2")
        val matches = listOf(
            reviewEntry to BlacklistNameMatcher.match(
                reviewEntry.name, "محمد أحمد خالد الحداد"
            ),
            highEntry to BlacklistNameMatcher.match(
                highEntry.name, "محمد أحمد خالد العريقي"
            )
        )
        val alerts = BlacklistAckPolicy.unacknowledgedAlerts(
            matches,
            ArabicNameMatcher.normalize("محمد أحمد خالد الحداد"),
            emptyList()
        )
        assertEquals(2, alerts.size)
        assertEquals("bl-2", alerts.first().first.localUuid)
        assertEquals(Level.HIGH, alerts.first().second.level)
        assertEquals(Level.REVIEW, alerts.last().second.level)
    }

    // ─── بندا 7 و13: إخفاء عن غير المدير/المشرف ──────────────────────

    @Test fun privacyMasking() {
        assertEquals("123456789", BlacklistPrivacy.maskNationalId("123456789", true))
        val maskedId = BlacklistPrivacy.maskNationalId("123456789", false)!!
        assertTrue(maskedId.endsWith("89"))
        assertFalse(maskedId.contains("1234567"))
        val maskedPhone = BlacklistPrivacy.maskPhone("777123456", false)!!
        assertTrue(maskedPhone.endsWith("56"))
        assertFalse(maskedPhone.contains("7771234"))
        assertEquals(
            "سبب محجوب — يظهر للمدير/المشرف",
            BlacklistPrivacy.maskReason("سبب سري", false)
        )
        assertEquals("سبب سري", BlacklistPrivacy.maskReason("سبب سري", true))
        // الملاحظات حساسة كالسبب.
        assertEquals(
            "ملاحظات محجوبة — تظهر للمدير/المشرف",
            BlacklistPrivacy.maskNotes("ملاحظة سرية", false)
        )
        assertEquals("ملاحظة سرية", BlacklistPrivacy.maskNotes("ملاحظة سرية", true))
        assertEquals(null, BlacklistPrivacy.maskNotes("  ", true))
    }
}
