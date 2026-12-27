package com.marina.marina.domain.util

import org.junit.Assert.assertEquals
import org.junit.Test

/**
 * عقد بحث LIKE (تدقيق 2026-12-27): محارف `%` و`_` و`\` في نص
 * المستخدم حروف حرفية لا wildcards — البحث عن «%» في القائمة
 * السوداء/الضيوف كان يرجع كل الصفوف قبل التهريب مع ESCAPE '\'
 * في استعلامات DAO.
 */
class ArabicQueryLikeEscapeTest {

    @Test
    fun `percent and underscore are escaped as literals`() {
        assertEquals("\\%", ArabicQuery.escapeLike("%"))
        assertEquals("\\_", ArabicQuery.escapeLike("_"))
        assertEquals("100\\%", ArabicQuery.escapeLike("100%"))
        assertEquals("a\\_b", ArabicQuery.escapeLike("a_b"))
    }

    @Test
    fun `backslash itself is escaped first`() {
        assertEquals("\\\\", ArabicQuery.escapeLike("\\"))
        assertEquals("\\\\\\%", ArabicQuery.escapeLike("\\%"))
    }

    @Test
    fun `plain arabic text passes through unchanged`() {
        assertEquals("أحمد محمد", ArabicQuery.escapeLike("أحمد محمد"))
        assertEquals("", ArabicQuery.escapeLike(""))
    }
}
