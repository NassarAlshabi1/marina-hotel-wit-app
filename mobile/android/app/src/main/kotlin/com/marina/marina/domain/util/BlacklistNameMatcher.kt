package com.marina.marina.domain.util

/**
 * محرك مطابقة Blacklist — عقد نهائي موثّق (فحص Blacklist الاحترافي
 * 2026-12-18، بنود 3–8 و14). Dart يجب أن يطابق هذا العقد حرفيًا.
 *
 * ## مواصفة المالك الأساسية (لا تتغير)
 * الاسم أجزاء (أول، ثانٍ، ثالث، لقب) تُقارن مستقلة.
 * جزآن متطابقان = تنبيه مراجعة، 3 = مرتفع، 4 = مرتفع جدًا،
 * جزء واحد = مؤشر ضعيف فقط. أمثلة المالك الحرفية محفوظة:
 * (محمد أحمد صالح القحطاني × محمد أحمد علي العريقي) = مراجعة،
 * (علي عبدالله محمد القحطاني × خالد عبدالله صالح القحطاني) = مراجعة،
 * (أحمد سالم محمد العريقي × أحمد خالد محمد العريقي) = مرتفع.
 * التشابه ليس إثبات هوية ولا يمنع الحجز أبدًا.
 *
 * ## التطبيع والتقسيم
 * - تطبيع عربي: تشكيل/تطويل يُحذف، همزات الألف ← ا، ؤ←و، ئ/ى←ي،
 *   ة←ه (في الصورة القانونية)، ترقيم ← مسافة، لاتيني صغير.
 * - تُحذف «بن» و«ابن» أينما وقعتا.
 * - مركّبات تُلحم: عبد+X (عبد الله ← عبدالله)، أبو/ابو+X،
 *   وX+الدين (نور الدين ← نورالدين، صلاح الدين، سيف الدين).
 * - نقحرة لاتينية مقصودة بقاموس محدود (Mohammed/Muhammad ← محمد،
 *   Ahmed ← احمد، Abdullah ← عبدالله...): ما ليس في القاموس يطابق
 *   صورته اللاتينية التامة فقط، لا تقريب لاتيني.
 * - الأدوار: الأول=الموضع 0، الأخير (≥3 أجزاء)=لقب، الثاني=الموضع 1،
 *   الثالث=الموضع 2 وما زاد من أواسط. اسم من جزأين: الثاني لقبٌ إلا
 *   إن كان اسمًا شخصيًا معروفًا في القاموس فيكون «ثانيًا» (محمد أحمد
 *   ثانٍ، محمد القحطاني لقب). اسم 3 أجزاء: ثالثه لقبٌ دورًا لكنه
 *   يُحسب موضعيًا مقابل ثالث اسمٍ رباعي (نفس الفهرس) فلا يُظلم.
 * - «ال» تُسقط للّقب فقط وبشرط بقاء ≥3 أحرف، واستثناء ما «ال» فيه
 *   أصلية (إلياس لا يصير ياس، اليسع، آلاء). الأول/الثاني/الثالث
 *   لا تُسقط منه «ال» (الحسن ≠ حسن).
 *
 * ## تشابه الجزءين
 * - تام بعد التطبيع/النقحرة = متطابق.
 * - تقريب (مسافة تحرير) للثالث واللقب فقط، لا للأول والثاني أبدًا:
 *   الأول والثاني تامّان بعد التطبيع فقط. شروط التقريب مجتمعة:
 *   نفس الحرف الأول، أقصر طول ≥4، مسافة ≤1 (≤2 إن كان الأقصر ≥8)،
 *   وليسا اسمين معروفين مختلفين في القاموس (محمد/محمود، أحمد/محمد،
 *   حسن/حسين، عمر/عمرو، خالد/خالدة لا تُقرَّب أبدًا في أي موضع).
 *
 * ## عبر المواضع والترجيح
 * - المطابقة ثنائية قصوى (كل جزء مرة واحدة) تُفضّل: عددًا أكبر،
 *   ثم موضعية أكثر، ثم تامة أكثر، ثم وزنًا أعلى.
 * - موضعي = نفس الفهرس أو كلاهما الأخير. عبر المواضع يُحسب نصفًا
 *   في العدد الفعّال: فعّال ≥4 مرتفع جدًا، ≥3 مرتفع، ≥2 مراجعة،
 *   ≥1 ضعيف. (جزآن عبر المواضع وحدهما = ضعيف لا مراجعة.)
 * - أوزان الأدوار للترتيب والعرض: لقب 2.0 > ثالث 1.5 > ثانٍ 1.2 >
 *   أول 1.0؛ الجزء فائق الشيوع (محمد، أحمد، علي، عبدالله، حسن،
 *   حسين، خالد، عمر، صالح، سالم، سعيد، يوسف، إبراهيم، فاطمة،
 *   مريم، نورة، هدى) ×0.6، عبر المواضع ×0.7، التقريبي ×0.8.
 * - ندرة: مراجعةٌ من جزأين فائقي الشيوع لا أولَ موضعيًّا فيهما ولا
 *   لقب تنزل إلى ضعيف (محمد+أحمد في الثاني/الثالث وحدهما لا
 *   يُنبّهان)؛ لكن أول+ثانٍ موضعيان (مثال المالك) يبقيان مراجعة.
 * - اكتمال الاسم: تطابق كل أجزاء الاسمين (2/2) = مرتفع على الأقل
 *   (أقوى من مراجعة عادية لأنه الاسم كاملًا)، و3/3 فأكثر كاملًا =
 *   مرتفع جدًا. 2/2 معكوس الترتيب = مراجعة.
 *
 * ## هوية وهاتف (مستقلان عن الاسم)
 * - هوية مطابقة بعد التطبيع = مرتفع جدًا وحدها ولو بلا أي جزء اسم.
 * - هاتف مطابق بعد التطبيع = مرتفع على الأقل وحده؛ جزء اسم واحد +
 *   هاتف = مرتفع مفسَّر («جزء اسم + هاتف مطابق») لا «ضعيف» غامض؛
 *   جزآن فأكثر + هاتف يرفع المستوى درجة (سقف مرتفع جدًا).
 * - السبب يُذكر صراحة في الملخص دائمًا.
 */
object BlacklistNameMatcher {

    enum class Level(val label: String) {
        NONE("لا تطابق"),
        WEAK("مؤشر ضعيف"),
        REVIEW("تنبيه للمراجعة"),
        HIGH("تنبيه مرتفع"),
        VERY_HIGH("تنبيه مرتفع جدًا")
    }

    enum class Part(val label: String, val weight: Double) {
        FIRST("الاسم الأول", 1.0),
        SECOND("الاسم الثاني", 1.2),
        THIRD("الاسم الثالث", 1.5),
        SURNAME("اللقب", 2.0)
    }

    data class PartComparison(
        val part: Part,
        val blacklistPart: String?,
        val bookingPart: String?,
        val matched: Boolean,
        /** دور الجزء المقابل في اسم الحجز إن اختلف موضعه. */
        val bookingPartRole: Part? = null,
        val crossPosition: Boolean = false,
        /** تطابق تقريبي (مسافة تحرير) لا تام بعد التطبيع. */
        val fuzzy: Boolean = false
    ) {
        /** وصف موضعي صريح: «الاسم الأول في القائمة = الاسم الثاني في الحجز». */
        fun positionNote(): String? =
            if (matched && crossPosition && bookingPartRole != null) {
                "${part.label} في القائمة = ${bookingPartRole.label} في الحجز"
            } else {
                null
            }
    }

    data class Result(
        val blacklistName: String,
        val bookingName: String,
        val matchedCount: Int,
        val level: Level,
        val comparisons: List<PartComparison>,
        val identityMatch: Boolean = false,
        val phoneMatch: Boolean = false,
        val crossPositionCount: Int = 0,
        /** وزن ترجيحي للترتيب والعرض (ندرة/دور/موضع) — لا يصنع مستوى وحده. */
        val score: Double = 0.0,
        val blacklistPartCount: Int = 0,
        val bookingPartCount: Int = 0
    ) {
        val matchedParts: List<PartComparison> get() = comparisons.filter { it.matched }
        val differingParts: List<PartComparison> get() = comparisons.filter { !it.matched }

        /** توافق خلفي: معلومة إضافية مطابقة (هوية أو هاتف). */
        val additionalInfoMatch: Boolean get() = identityMatch || phoneMatch

        /** تنبيه أمني فعلي: مستوى مراجعة فأعلى. */
        val shouldAlert: Boolean get() = level >= Level.REVIEW

        fun summary(): String {
            val matched = matchedParts.joinToString("، ") { c ->
                c.positionNote() ?: c.part.label
            }
            val differing = differingParts.joinToString("، ") { it.part.label }
            val reasons = mutableListOf<String>()
            if (identityMatch) reasons += "رقم هوية مطابق"
            if (phoneMatch) {
                reasons += if (matchedCount == 1) {
                    "جزء اسم واحد + هاتف مطابق"
                } else {
                    "هاتف مطابق"
                }
            }
            if (crossPositionCount > 0) reasons += "تطابق عبر المواضع (مخفَّض الدرجة)"
            return "مستوى التنبيه: ${level.label} — أجزاء متطابقة: " +
                (matched.ifEmpty { "لا شيء" }) +
                " — أجزاء مختلفة: " + (differing.ifEmpty { "لا شيء" }) +
                (if (reasons.isEmpty()) "" else " — السبب: " + reasons.joinToString("، ")) +
                ". التشابه ليس إثباتًا للهوية."
        }
    }

    /** جزء اسم بعد التقسيم واللحم، بصورته القانونية ودوره. */
    data class NamePart(
        val raw: String,
        val canonical: String,
        val role: Part,
        val index: Int
    )

    /** تقسيم الاسم لأجزاء موقّعة بالأدوار (بن/ابن محذوفة، مركّبات ملحومة). */
    fun nameParts(name: String): List<NamePart> {
        val tokens = mergeCompounds(
            ArabicNameMatcher.tokens(name).filter { it != "بن" && it != "ابن" }
        )
        return tokens.mapIndexed { index, token ->
            val role = roleOf(tokens, index)
            NamePart(token, canonical(token, role), role, index)
        }
    }

    /** توافق خلفي: أربعة مواضع (أول، ثانٍ، ثالث، لقب) أو null. */
    fun parts(name: String): List<String?> {
        val parts = nameParts(name)
        fun raw(role: Part): String? =
            parts.firstOrNull { it.role == role }?.raw
        val third = parts.filter { it.role == Part.THIRD }
            .joinToString(" ") { it.raw }.ifEmpty { null }
        return listOf(raw(Part.FIRST), raw(Part.SECOND), third, raw(Part.SURNAME))
    }

    private fun roleOf(tokens: List<String>, index: Int): Part = when {
        index == 0 -> Part.FIRST
        tokens.size == 2 ->
            if (canonicalLoose(tokens[index]) in KNOWN_GIVEN_NAMES) Part.SECOND
            else Part.SURNAME
        index == tokens.lastIndex -> Part.SURNAME
        index == 1 -> Part.SECOND
        else -> Part.THIRD
    }

    fun match(
        blacklistName: String,
        bookingName: String,
        identityMatch: Boolean = false,
        phoneMatch: Boolean = false
    ): Result {
        val a = nameParts(blacklistName)
        val b = nameParts(bookingName)
        val pairs = maximumMatching(a, b)
        val byBlacklistIndex = pairs.associateBy { it.first.index }
        val comparisons = a.map { partA ->
            val pair = byBlacklistIndex[partA.index]
            if (pair == null) {
                PartComparison(
                    part = partA.role,
                    blacklistPart = partA.raw,
                    bookingPart = b.getOrNull(partA.index)?.raw,
                    matched = false
                )
            } else {
                PartComparison(
                    part = partA.role,
                    blacklistPart = partA.raw,
                    bookingPart = pair.second.raw,
                    matched = true,
                    bookingPartRole = pair.second.role,
                    crossPosition = pair.crossPosition,
                    fuzzy = pair.fuzzy
                )
            }
        }
        val count = pairs.size
        val cross = pairs.count { it.crossPosition }
        val positional = count - cross
        val score = pairs.sumOf { pairScore(it) }
        val level = levelFor(
            pairs = pairs,
            blacklistSize = a.size,
            bookingSize = b.size,
            identityMatch = identityMatch,
            phoneMatch = phoneMatch
        )
        return Result(
            blacklistName = blacklistName,
            bookingName = bookingName,
            matchedCount = count,
            level = level,
            comparisons = comparisons,
            identityMatch = identityMatch,
            phoneMatch = phoneMatch,
            crossPositionCount = cross,
            score = score,
            blacklistPartCount = a.size,
            bookingPartCount = b.size
        )
    }

    /** توافق خلفي بتوقيع المعلومة الإضافية الواحدة (تُعامل كهاتف/هوية مدمجة). */
    fun match(
        blacklistName: String,
        bookingName: String,
        additionalInfoMatch: Boolean
    ): Result = match(
        blacklistName, bookingName,
        identityMatch = false, phoneMatch = additionalInfoMatch
    )

    private fun levelFor(
        pairs: List<PairMatch>,
        blacklistSize: Int,
        bookingSize: Int,
        identityMatch: Boolean,
        phoneMatch: Boolean
    ): Level {
        if (identityMatch) return Level.VERY_HIGH
        val count = pairs.size
        val cross = pairs.count { it.crossPosition }
        val effective = (count - cross) + 0.5 * cross
        var level = when {
            effective >= 4.0 -> Level.VERY_HIGH
            effective >= 3.0 -> Level.HIGH
            effective >= 2.0 -> Level.REVIEW
            count >= 1 -> Level.WEAK
            else -> Level.NONE
        }
        // ندرة: جزآن فائقا الشيوع بلا أول موضعي ولا لقب لا يصنعان مراجعة.
        if (level == Level.REVIEW && count == 2 &&
            pairs.all { it.first.canonical in ULTRA_COMMON } &&
            pairs.none { it.first.role == Part.SURNAME || it.second.role == Part.SURNAME } &&
            pairs.none {
                !it.crossPosition &&
                    (it.first.role == Part.FIRST || it.second.role == Part.FIRST)
            }
        ) {
            level = Level.WEAK
        }
        // اكتمال الاسم: كل أجزاء الطرفين متطابقة.
        val minSize = minOf(blacklistSize, bookingSize)
        if (count == minSize && blacklistSize == bookingSize && minSize >= 2) {
            level = when {
                cross == 0 && minSize >= 3 -> maxLevel(level, Level.VERY_HIGH)
                cross == 0 -> maxLevel(level, Level.HIGH)
                minSize == 2 -> maxLevel(level, Level.REVIEW)
                else -> level
            }
        }
        if (phoneMatch) {
            level = when {
                count >= 2 -> raise(level)
                else -> maxLevel(level, Level.HIGH)
            }
        }
        return level
    }

    private fun maxLevel(a: Level, b: Level): Level = if (a >= b) a else b

    private fun raise(level: Level): Level =
        Level.entries[minOf(level.ordinal + 1, Level.VERY_HIGH.ordinal)]

    private fun pairScore(pair: PairMatch): Double {
        var weight = maxOf(pair.first.role.weight, pair.second.role.weight)
        if (pair.first.canonical in ULTRA_COMMON) weight *= 0.6
        if (pair.crossPosition) weight *= 0.7
        if (pair.fuzzy) weight *= 0.8
        return weight
    }

    private data class PairMatch(
        val first: NamePart,
        val second: NamePart,
        val crossPosition: Boolean,
        val fuzzy: Boolean
    )

    /**
     * مطابقة ثنائية قصوى ببحث شامل صغير (الأسماء ≤ أجزاء معدودة):
     * تُفضّل عددًا ثم موضعية ثم تامّة ثم وزنًا، وكل جزء مرة واحدة.
     */
    private fun maximumMatching(a: List<NamePart>, b: List<NamePart>): List<PairMatch> {
        if (a.isEmpty() || b.isEmpty()) return emptyList()
        var best: List<PairMatch> = emptyList()
        fun rank(pairs: List<PairMatch>): List<Double> = listOf(
            pairs.size.toDouble(),
            pairs.count { !it.crossPosition }.toDouble(),
            pairs.count { !it.fuzzy }.toDouble(),
            pairs.sumOf { pairScore(it) }
        )
        fun better(candidate: List<PairMatch>, current: List<PairMatch>): Boolean {
            val rc = rank(candidate)
            val ru = rank(current)
            for (i in rc.indices) {
                if (rc[i] != ru[i]) return rc[i] > ru[i]
            }
            return false
        }
        fun search(i: Int, usedB: BooleanArray, current: MutableList<PairMatch>) {
            if (i >= a.size) {
                if (better(current, best)) best = current.toList()
                return
            }
            // تخطي جزء القائمة الحالي.
            search(i + 1, usedB, current)
            for (j in b.indices) {
                if (usedB[j]) continue
                val fuzzy = fuzzyMatch(a[i], b[j]) ?: continue
                usedB[j] = true
                current += PairMatch(
                    first = a[i],
                    second = b[j],
                    crossPosition = !isPositional(a[i], a.size, b[j], b.size),
                    fuzzy = fuzzy
                )
                search(i + 1, usedB, current)
                current.removeAt(current.lastIndex)
                usedB[j] = false
            }
        }
        search(0, BooleanArray(b.size), mutableListOf())
        return best
    }

    private fun isPositional(a: NamePart, aSize: Int, b: NamePart, bSize: Int): Boolean =
        a.index == b.index ||
            (a.index == aSize - 1 && b.index == bSize - 1)

    /** null = لا تشابه؛ false = تام؛ true = تقريبي. */
    private fun fuzzyMatch(a: NamePart, b: NamePart): Boolean? {
        if (a.canonical == b.canonical) return false
        // الأول والثاني: تام بعد التطبيع فقط، لا تقريب.
        val fuzzyRoles = setOf(Part.THIRD, Part.SURNAME)
        if (a.role !in fuzzyRoles || b.role !in fuzzyRoles) return null
        if (isGuardedFuzzy(a.canonical, b.canonical)) return true
        return null
    }

    private fun isGuardedFuzzy(x: String, y: String): Boolean {
        if (x.isEmpty() || y.isEmpty() || x.first() != y.first()) return false
        // اسمان معروفان مختلفان لا يُقرَّبان أبدًا (محمد/محمود...).
        if (x in KNOWN_GIVEN_NAMES && y in KNOWN_GIVEN_NAMES) return false
        val minLen = minOf(x.length, y.length)
        if (minLen < 4) return false
        val allowed = if (minLen >= 8) 2 else 1
        return editDistance(x, y) <= allowed
    }

    /**
     * تشابه جزءين منفردين بلا سياق دور (توافق خلفي): تام بعد التطبيع،
     * أو تقريب محروس. لا إسقاط «ال» هنا — الإسقاط للّقب داخل [match] فقط.
     */
    fun similar(x: String?, y: String?): Boolean {
        if (x.isNullOrBlank() || y.isNullOrBlank()) return false
        val a = canonicalLoose(x)
        val b = canonicalLoose(y)
        if (a == b) return true
        return isGuardedFuzzy(a, b)
    }

    /** صورة قانونية لجزء بدوره: نقحرة، ة←ه، وإسقاط «ال» للّقب فقط. */
    fun canonical(token: String, role: Part): String {
        var s = canonicalLoose(token)
        if (role == Part.SURNAME && s.startsWith("ال") &&
            s.length - 2 >= 3 && s !in AL_ORIGINAL
        ) {
            s = s.removePrefix("ال")
        }
        return s
    }

    /** صورة قانونية بلا إسقاط «ال» (تطبيع + نقحرة + ة←ه). */
    fun canonicalLoose(token: String): String {
        val normalized = ArabicNameMatcher.normalize(token).replace(" ", "")
        val transliterated = TRANSLITERATION[normalized] ?: normalized
        return transliterated.replace("ة", "ه")
    }

    private fun mergeCompounds(tokens: List<String>): List<String> {
        val out = mutableListOf<String>()
        var i = 0
        while (i < tokens.size) {
            val t = tokens[i]
            when {
                (t == "عبد" || t == "ابو" || t == "أبو") && i + 1 < tokens.size -> {
                    out += t + tokens[i + 1]
                    i += 2
                }
                t != "الدين" && i + 1 < tokens.size && tokens[i + 1] == "الدين" -> {
                    out += t + "الدين"
                    i += 2
                }
                else -> {
                    out += t
                    i++
                }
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

    /** مفتاح منع تكرار التنبيه: حجز واحد × سجل Blacklist واحد، بالUUID حصرًا. */
    fun dedupeKey(bookingUuid: String, blacklistUuid: String): String =
        "blacklist-alert:$bookingUuid:$blacklistUuid"

    /** «ال» أصلية لا تُسقط حتى في اللقب (بصورتها القانونية). */
    private val AL_ORIGINAL = setOf("الياس", "اليسع", "الياسين", "الاء", "الله")

    /** أسماء شخصية معروفة بصورتها القانونية: لا تقريب بين مختلفين منها. */
    val KNOWN_GIVEN_NAMES: Set<String> = setOf(
        "محمد", "محمود", "احمد", "حسن", "حسين", "عمر", "عمرو", "خالد", "خالده",
        "علي", "عبدالله", "سالم", "صالح", "سعيد", "يوسف", "ابراهيم", "اسماعيل",
        "عثمان", "طارق", "وليد", "نبيل", "كريم", "ماجد", "هاني", "سامي",
        "رامي", "فادي", "زياد", "بلال", "حمزه", "اسامه", "انس", "معاذ",
        "مصطفي", "عبدالرحمن", "عبدالعزيز", "عبدالكريم", "عبدالمجيد",
        "ابوبكر", "ابوعلي", "نورالدين", "صلاحالدين", "سيفالدين", "علاءالدين",
        "فاطمه", "مريم", "عايشه", "نوره", "هدي", "ساره", "ريم", "دينا",
        "لينا", "مني", "سلمي", "امل", "ايمان", "خديجه", "زينب", "رقيه",
        "حفصه", "اسماء", "الاء", "اسيل", "رنا", "هبه", "دعاء", "وفاء",
        "صفاء", "سناء", "هناء", "رجاء", "نجلاء", "شيماء", "علياء", "مها",
        "رانيا", "عبير", "غاده", "منال", "سعاد", "لطيفه", "حليمه", "امينه",
        "جميله", "كريمه", "سليمه", "رحمه", "نعمه", "بسمه", "وسام", "هيثم",
        "اشرف", "ايمن", "تامر", "حاتم", "رائد", "ساهر", "عادل", "فارس",
        "قاسم", "مازن", "ناصر", "وسيم", "ياسر", "ياسين", "يحيي", "زكريا",
        "ايوب", "شعيب", "هود", "صالحه", "امنه", "خوله", "اروي", "بلقيس"
    )

    /** أجزاء فائقة الشيوع بصورتها القانونية (وزن ×0.6 وقاعدة الندرة). */
    val ULTRA_COMMON: Set<String> = setOf(
        "محمد", "احمد", "علي", "عبدالله", "حسن", "حسين", "خالد", "عمر",
        "صالح", "سالم", "سعيد", "يوسف", "ابراهيم", "فاطمه", "مريم",
        "نوره", "هدي"
    )

    /**
     * نقحرة لاتينية مقصودة ومحدودة القاموس: اللاتيني المعروف يُقابل
     * صورته العربية القانونية، وغير المعروف يبقى لاتينيًا يطابق نفسه فقط.
     */
    private val TRANSLITERATION: Map<String, String> = mapOf(
        "mohammed" to "محمد", "muhammad" to "محمد", "mohamed" to "محمد",
        "mohammad" to "محمد", "mohamad" to "محمد", "muhammed" to "محمد",
        "ahmed" to "احمد", "ahmad" to "احمد",
        "ali" to "علي",
        "abdullah" to "عبدالله", "abdulla" to "عبدالله", "abdallah" to "عبدالله",
        "khaled" to "خالد", "khalid" to "خالد",
        "salem" to "سالم", "salim" to "سالم",
        "saleh" to "صالح", "salih" to "صالح",
        "omar" to "عمر", "umar" to "عمر", "omer" to "عمر",
        "hassan" to "حسن", "hasan" to "حسن",
        "hussein" to "حسين", "hussain" to "حسين", "husain" to "حسين",
        "yousef" to "يوسف", "yusuf" to "يوسف", "youssef" to "يوسف",
        "ibrahim" to "ابراهيم", "ibraheem" to "ابراهيم",
        "ismail" to "اسماعيل", "ismaeel" to "اسماعيل",
        "othman" to "عثمان", "osman" to "عثمان", "uthman" to "عثمان",
        "saeed" to "سعيد",
        "mahmoud" to "محمود", "mahmud" to "محمود",
        "mustafa" to "مصطفي", "mostafa" to "مصطفي",
        "tarek" to "طارق", "tariq" to "طارق",
        "walid" to "وليد", "waleed" to "وليد",
        "karim" to "كريم", "kareem" to "كريم",
        "nabil" to "نبيل", "nabeel" to "نبيل",
        "fatima" to "فاطمه", "fatimah" to "فاطمه",
        "mariam" to "مريم", "maryam" to "مريم",
        "aisha" to "عايشه", "aishah" to "عايشه",
        "noura" to "نوره", "nora" to "نوره",
        "huda" to "هدي", "sara" to "ساره", "sarah" to "ساره",
        "maha" to "مها", "rania" to "رانيا",
        "alqahtani" to "قحطاني", "qahtani" to "قحطاني",
        "alariqi" to "عريقي", "ariqi" to "عريقي",
        "alhaddad" to "حداد", "haddad" to "حداد"
    )
}
