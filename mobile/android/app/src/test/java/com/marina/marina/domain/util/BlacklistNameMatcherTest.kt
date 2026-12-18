package com.marina.marina.domain.util

import com.marina.marina.domain.util.BlacklistNameMatcher.Level
import com.marina.marina.domain.util.BlacklistNameMatcher.Part
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class BlacklistNameMatcherTest {

    // أمثلة المالك الثلاثة حرفيًا
    @Test fun ownerExample1_firstAndSecond_review() {
        val r = BlacklistNameMatcher.match("محمد أحمد صالح القحطاني", "محمد أحمد علي العريقي")
        assertEquals(2, r.matchedCount)
        assertEquals(Level.REVIEW, r.level)
        assertTrue(r.shouldAlert)
        assertEquals(
            setOf(Part.FIRST, Part.SECOND),
            r.matchedParts.map { it.part }.toSet()
        )
    }

    @Test fun ownerExample2_secondAndSurname_review() {
        val r = BlacklistNameMatcher.match("علي عبدالله محمد القحطاني", "خالد عبدالله صالح القحطاني")
        assertEquals(2, r.matchedCount)
        assertEquals(Level.REVIEW, r.level)
        assertEquals(
            setOf(Part.SECOND, Part.SURNAME),
            r.matchedParts.map { it.part }.toSet()
        )
    }

    @Test fun ownerExample3_threeParts_high() {
        val r = BlacklistNameMatcher.match("أحمد سالم محمد العريقي", "أحمد خالد محمد العريقي")
        assertEquals(3, r.matchedCount)
        assertEquals(Level.HIGH, r.level)
    }

    @Test fun fourParts_veryHigh() {
        val r = BlacklistNameMatcher.match("محمد أحمد صالح القحطاني", "محمد احمد صالح القحطاني")
        assertEquals(4, r.matchedCount)
        assertEquals(Level.VERY_HIGH, r.level)
        assertTrue(r.differingParts.isEmpty())
    }

    @Test fun firstAndSurnameEnough() {
        val r = BlacklistNameMatcher.match("محمد أحمد صالح القحطاني", "محمد خالد علي القحطاني")
        assertEquals(2, r.matchedCount)
        assertTrue(r.shouldAlert)
    }

    @Test fun onePart_weakNoAlertUnlessAdditionalInfo() {
        val weak = BlacklistNameMatcher.match("محمد أحمد صالح القحطاني", "محمد خالد علي العريقي")
        assertEquals(1, weak.matchedCount)
        assertEquals(Level.WEAK, weak.level)
        assertFalse(weak.shouldAlert)
        // جزء واحد + هاتف مطابق = مرتفع مفسَّر لا «ضعيف» غامض (فحص #3).
        val boosted = BlacklistNameMatcher.match(
            "محمد أحمد صالح القحطاني", "محمد خالد علي العريقي",
            additionalInfoMatch = true
        )
        assertEquals(Level.HIGH, boosted.level)
        assertTrue(boosted.shouldAlert)
        assertTrue(boosted.summary().contains("جزء اسم واحد + هاتف مطابق"))
    }

    @Test fun arabicVariants_hamzaTaaMaqsuraTashkeel() {
        val r = BlacklistNameMatcher.match("أحمد فاطمة موسىٰ الحداد", "احمد فاطمه موسي الحداد")
        assertEquals(4, r.matchedCount)
    }

    @Test fun compoundAbdullahSpacing() {
        val r = BlacklistNameMatcher.match("علي عبد الله محمد القحطاني", "علي عبدالله صالح القحطاني")
        assertEquals(3, r.matchedCount)
        assertEquals(Level.HIGH, r.level)
    }

    @Test fun simpleSpellingDifference() {
        val r = BlacklistNameMatcher.match("محمد أحمد صالح القحطاني", "محمد أحمد صالح القحطانى")
        assertEquals(4, r.matchedCount)
        val typo = BlacklistNameMatcher.match("خالد سالم محمد العريقي", "خالد سالم محمد العريقى")
        assertEquals(4, typo.matchedCount)
    }

    @Test fun surnameWithoutAl() {
        val r = BlacklistNameMatcher.match("محمد أحمد صالح القحطاني", "محمد أحمد علي قحطاني")
        assertEquals(3, r.matchedCount)
    }

    @Test fun differentOrderCrossPositionDowngraded() {
        // فحص #6: جزآن عبر المواضع وحدهما ينزلان درجة إلى مؤشر ضعيف،
        // مع عرض موضع كل جزء صراحة.
        val r = BlacklistNameMatcher.match("محمد أحمد صالح القحطاني", "أحمد محمد علي العريقي")
        assertEquals(2, r.matchedCount)
        assertEquals(2, r.crossPositionCount)
        assertEquals(Level.WEAK, r.level)
        assertFalse(r.shouldAlert)
        assertTrue(r.summary().contains("الاسم الأول في القائمة = الاسم الثاني في الحجز"))
    }

    @Test fun repeatedTokenNotCountedTwice() {
        val r = BlacklistNameMatcher.match("محمد محمد محمد القحطاني", "محمد خالد علي العريقي")
        assertEquals(1, r.matchedCount)
        assertFalse(r.shouldAlert)
    }

    @Test fun noMatch() {
        val r = BlacklistNameMatcher.match("محمد أحمد صالح القحطاني", "خالد سالم علي العريقي")
        assertEquals(0, r.matchedCount)
        assertEquals(Level.NONE, r.level)
        assertFalse(r.shouldAlert)
    }

    @Test fun summaryShowsMatchedAndDifferingAndDisclaimer() {
        val r = BlacklistNameMatcher.match("محمد أحمد صالح القحطاني", "محمد أحمد علي العريقي")
        assertTrue(r.summary().contains("تنبيه للمراجعة"))
        assertTrue(r.summary().contains("الاسم الأول"))
        assertTrue(r.summary().contains("اللقب"))
        assertTrue(r.summary().contains("ليس إثباتًا للهوية"))
    }

    @Test fun dedupeKeyByUuid() {
        assertEquals(
            "blacklist-alert:booking-uuid:blacklist-uuid",
            BlacklistNameMatcher.dedupeKey("booking-uuid", "blacklist-uuid")
        )
    }
}

// CI rerun trigger: unrelated time-sensitive test flake.
