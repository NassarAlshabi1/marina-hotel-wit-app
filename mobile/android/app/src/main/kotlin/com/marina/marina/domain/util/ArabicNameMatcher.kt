package com.marina.marina.domain.util

/**
 * Arabic fuzzy name matching, ported from lib/services/repositories/blacklist_repository.dart.
 *
 * إصلاح أداء (فحص Blacklist #9): كل الـRegex ثوابت تُبنى مرة واحدة،
 * لا Regex جديد في كل استدعاء.
 */
object ArabicNameMatcher {

    private val DIACRITICS =
        Regex("[\u0617-\u061A\u064B-\u0652\u0670\u0653-\u065F\u06D6-\u06ED]")
    private val HAMZA_FORMS = Regex("[إأٱآ]")
    private val NON_NAME_CHARS = Regex("[^\u0621-\u064Aa-zA-Z0-9 ]+")
    private val MULTI_SPACE = Regex(" +")
    private val WHITESPACE = Regex("\\s+")

    fun normalize(input: String): String {
        var s = input.trim()
        s = s.replace(DIACRITICS, "")
        s = s.replace("\u0640", "")
        s = s.replace(HAMZA_FORMS, "ا")
        s = s.replace("ؤ", "و").replace("ئ", "ي").replace("ى", "ي")
        s = s.replace(NON_NAME_CHARS, " ")
        return s.replace(MULTI_SPACE, " ").trim().lowercase()
    }

    fun tokens(name: String): List<String> =
        normalize(name).split(WHITESPACE).filter { it.isNotEmpty() }

    /** True when the first three name tokens are identical (Flutter `_tripleMatch`). */
    fun tripleMatch(a: String, b: String): Boolean {
        val ta = tokens(a)
        val tb = tokens(b)
        if (ta.size < 3 || tb.size < 3) return false
        return ta[0] == tb[0] && ta[1] == tb[1] && ta[2] == tb[2]
    }
}
