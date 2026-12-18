package com.marina.marina.domain.util

/**
 * محرك مطابقة أسماء Blacklist بمواصفة المالك:
 * الاسم أربعة أجزاء (أول، ثانٍ، ثالث، لقب) تُقارن مستقلة موضعيًا،
 * مع تطابق جزئي موثوق عبر المواضع عند اختلاف الترتيب.
 * جزآن = تنبيه مراجعة، 3 = مرتفع، 4 = مرتفع جدًا،
 * جزء واحد = مؤشر ضعيف فقط ولا تنبيه أمني تلقائي.
 * التشابه ليس إثبات هوية ولا يمنع الحجز.
 */
object BlacklistNameMatcher {

    enum class Level(val label: String) {
        NONE("لا تطابق"),
        WEAK("مؤشر ضعيف"),
        REVIEW("تنبيه للمراجعة"),
        HIGH("تنبيه مرتفع"),
        VERY_HIGH("تنبيه مرتفع جدًا")
    }

    enum class Part(val label: String) {
        FIRST("الاسم الأول"), SECOND("الاسم الثاني"),
        THIRD("الاسم الثالث"), SURNAME("اللقب")
    }

    data class PartComparison(
        val part: Part,
        val blacklistPart: String?,
        val bookingPart: String?,
        val matched: Boolean
    )

    data class Result(
        val blacklistName: String,
        val bookingName: String,
        val matchedCount: Int,
        val level: Level,
        val comparisons: List<PartComparison>,
        val additionalInfoMatch: Boolean = false
    ) {
        val matchedParts: List<PartComparison> get() = comparisons.filter { it.matched }
        val differingParts: List<PartComparison> get() = comparisons.filter { !it.matched }
        /** تنبيه أمني فعلي: جزآن فأكثر، أو جزء واحد مع معلومة إضافية مطابقة. */
        val shouldAlert: Boolean
            get() = matchedCount >= 2 || (matchedCount == 1 && additionalInfoMatch)

        fun summary(): String {
            val matched = matchedParts.joinToString("، ") { it.part.label }
            val differing = differingParts.joinToString("، ") { it.part.label }
            return "مستوى التنبيه: ${level.label} — أجزاء متطابقة: " +
                (matched.ifEmpty { "لا شيء" }) +
                " — أجزاء مختلفة: " + (differing.ifEmpty { "لا شيء" }) +
                ". التشابه ليس إثباتًا للهوية."
        }
    }

    /** تقسيم الاسم لأربعة أجزاء بعد دمج المركّبات (عبد الله ← عبدالله). */
    fun parts(name: String): List<String?> {
        val tokens = mergeCompounds(ArabicNameMatcher.tokens(name))
        return when {
            tokens.isEmpty() -> listOf(null, null, null, null)
            tokens.size == 1 -> listOf(tokens[0], null, null, null)
            tokens.size == 2 -> listOf(tokens[0], tokens[1], null, null)
            tokens.size == 3 -> listOf(tokens[0], tokens[1], null, tokens[2])
            tokens.size == 4 -> tokens
            else -> listOf(
                tokens[0], tokens[1],
                tokens.subList(2, tokens.size - 1).joinToString(" "),
                tokens.last()
            )
        }
    }

    fun match(
        blacklistName: String,
        bookingName: String,
        additionalInfoMatch: Boolean = false
    ): Result {
        val a = parts(blacklistName)
        val b = parts(bookingName)
        // مطابقة ثنائية قصوى بين الأجزاء: موضعية أولًا ثم عبر المواضع،
        // وكل جزء يُستخدم مرة واحدة فلا يُحتسب التكرار مرتين.
        val pairs = maximumMatching(a, b)
        val matchedBlacklist = pairs.map { it.first }.toSet()
        val comparisons = Part.entries.mapIndexed { index, part ->
            val pair = pairs.firstOrNull { it.first == index }
            PartComparison(
                part = part,
                blacklistPart = a[index],
                bookingPart = pair?.let { b[it.second] } ?: b[index],
                matched = index in matchedBlacklist
            )
        }
        val count = pairs.size
        val level = when {
            count >= 4 -> Level.VERY_HIGH
            count == 3 -> Level.HIGH
            count == 2 -> Level.REVIEW
            count == 1 -> Level.WEAK
            else -> Level.NONE
        }
        return Result(blacklistName, bookingName, count, level, comparisons, additionalInfoMatch)
    }

    private fun maximumMatching(a: List<String?>, b: List<String?>): List<Pair<Int, Int>> {
        // ترتيب المحاولات: الموضع نفسه أولًا ثم بقية المواضع.
        val order = (0..3).flatMap { i -> listOf(i) + (0..3).filter { it != i } }
        val matchB = IntArray(4) { -1 }
        fun tryAssign(i: Int, seen: BooleanArray): Boolean {
            for (j in order.filter { it / 4 == i }.map { it % 4 }) {
                if (seen[j] || !similar(a[i], b[j])) continue
                seen[j] = true
                if (matchB[j] == -1 || tryAssign(matchB[j], seen)) {
                    matchB[j] = i
                    return true
                }
            }
            return false
        }
        for (i in 0..3) tryAssign(i, BooleanArray(4))
        val pairs = mutableListOf<Pair<Int, Int>>()
        for (j in matchB.indices) {
            val i = matchB[j]
            if (i >= 0) pairs.add(i to j)
        }
        return pairs
    }

    /** تشابه جزءين: تطبيع عربي + إسقاط «ال» + اختلاف إملائي بسيط. */
    fun similar(x: String?, y: String?): Boolean {
        if (x.isNullOrBlank() || y.isNullOrBlank()) return false
        val a = canonical(x)
        val b = canonical(y)
        if (a == b) return true
        val minLen = minOf(a.length, b.length)
        if (minLen < 4) return false
        val allowed = if (minLen >= 7) 2 else 1
        return editDistance(a, b) <= allowed
    }

    private fun canonical(part: String): String {
        var s = ArabicNameMatcher.normalize(part).replace(" ", "")
        s = s.replace("ة", "ه")
        if (s.startsWith("ال") && s.length > 4) s = s.removePrefix("ال")
        return s
    }

    private fun mergeCompounds(tokens: List<String>): List<String> {
        val out = mutableListOf<String>()
        var i = 0
        while (i < tokens.size) {
            val t = tokens[i]
            if ((t == "عبد" || t == "ابو" || t == "أبو") && i + 1 < tokens.size) {
                out += t + tokens[i + 1]
                i += 2
            } else {
                out += t
                i++
            }
        }
        return out
    }

    private fun editDistance(a: String, b: String): Int {
        var prev = IntArray(b.length + 1) { it }
        for (i in 1..a.length) {
            val cur = IntArray(b.length + 1)
            cur[0] = i
            for (j in 1..b.length) {
                cur[j] = minOf(
                    prev[j] + 1,
                    cur[j - 1] + 1,
                    prev[j - 1] + if (a[i - 1] == b[j - 1]) 0 else 1
                )
            }
            prev = cur
        }
        return prev[b.length]
    }

    /** مفتاح منع تكرار التنبيه: حجز واحد × سجل Blacklist واحد، بالUUID. */
    fun dedupeKey(bookingUuid: String, blacklistUuid: String): String =
        "blacklist-alert:$bookingUuid:$blacklistUuid"
}
