package com.marina.marina.data.remote

import com.google.gson.JsonNull
import com.marina.marina.data.local.entity.OutboxEntity
import com.marina.marina.data.sync.SyncJsonValues
import java.security.MessageDigest

/**
 * ✅ (2026-09-24) عقد السلك لدفع الـ outbox — تكافؤ sync/payload_normalizer.dart
 * (buildPushOperation + PayloadNormalizer) في Flutter، مستخرج ككائن نقي
 * بلا اعتماديات ليكون قابلاً للاختبار المباشر.
 */
object PushWireContract {

    private const val MILLIS_EPOCH_THRESHOLD = 100_000_000_000L

    /** Outbox clientTs is stored in milliseconds; the Worker LWW contract is seconds. */
    private fun clientTimestampSeconds(value: Long): Long =
        if (value >= MILLIS_EPOCH_THRESHOLD) value / 1_000L else value

    /**
     * يبني عملية دفع واحدة من صف outbox:
     *  • data = الحمولة مطبَّعة (snake_case + bool→int) مع حقن local_uuid
     *    عند غيابه (الحمولات الرقيقة لـ soft-deletes — عقد requireEntityId).
     *  • vectorClock يُقرأ من الحمولة (صف الكيان يحمل vector_clock عبر
     *    BaseSyncEntity) وإلا '{}' — نفس ترتيب buildPushOperation.
     *  • operation: create|update|delete حصراً — "insert" المحلي → "create".
     *  • idempotencyKey لكل عملية/حمولة: المحفوظ العشوائي كما هو،
     *    والإرثي الثابت entity_op_localUuid يُستبدل ببصمة الحمولة.
     */
    /** مفتاح محجوز داخل حمولة outbox يحمل لقطة ما قبل التعديل (base). */
    const val BASE_PAYLOAD_KEY = "__base"

    /**
     * مفتاح محجوز: عملية bookings هذه ناشئة عن إنشاء/تعديل/إلغاء تعديل
     * سعر (أو تفاوض) فيُسمح لحقول الإجماليات المحسوبة بالسفر معها.
     * يُستهلك هنا ولا يصل السلك أبداً؛ بدونه تُشطب المحسوبة كالمعتاد
     * (توليد تلقائي/مزامنة عادية/تعديل حجز عادي).
     */
    const val UPLOAD_BOOKING_TOTALS_KEY = "__upload_booking_totals"

    /**
     * مفتاح محجوز داخل حمولة outbox يحمل منشئ العملية وقت الإدراج
     * `{appUserUuid, credentialsVersion}` (نسبة لمنشئها لا لمن
     * يرفعها لاحقاً — WorkManager بعد قطع الجلسة يرسل المنشئ
     * المحفوظ كما هو). يُستخرج هنا إلى حقل `actor` في العملية
     * ولا يسافر داخل `data` أبداً. غيابه = admin مدمج بلا
     * cloudUserId أو صف إرثي/مستعاد بلا منشئ معروف.
     */
    const val ACTOR_PAYLOAD_KEY = "__actor"

    /**
     * مفاتيح التحكم الداخلية المحجوزة داخل حمولة outbox: تُستهلك
     * محلياً ولا تسافر داخل `data` أبداً، فإسقاط الخادم لها (صف
     * تاريخي سافر قبل إصلاح التجريد، أو Worker أقدم) ليس فقدان
     * بيانات ولا يستحق تعارضاً مرئياً. أي حقل آخر يُسقطه الخادم
     * يبقى مرئياً — ومنه `clear_employee_link`، تعليمة سلك جوهرية
     * إسقاطها يعني أن فكّ الربط لم يحدث فعلاً.
     */
    val INTERNAL_CONTROL_KEYS: Set<String> = setOf(
        BASE_PAYLOAD_KEY, UPLOAD_BOOKING_TOTALS_KEY, ACTOR_PAYLOAD_KEY
    )

    /** حقول `dropped_fields` الجوهرية وحدها — الداخلية تُصفّى. */
    fun visibleDroppedFields(dropped: List<String>?): List<String> =
        dropped.orEmpty().filter { it !in INTERNAL_CONTROL_KEYS }

    /**
     * actor من هوية جلسة: uuid فارغ/غائب (admin المدمج) = لا
     * actor إطلاقاً — لا تُخترع هوية. النسخة تُرسل كما هي ولو 0
     * (حساب إرثي) ليقارنها الخادم بالحية عنده.
     */
    fun actorOf(appUserUuid: String?, credentialsVersion: Int): WorkerPushActor? =
        appUserUuid?.trim()?.takeIf { it.isNotEmpty() }
            ?.let { WorkerPushActor(it, credentialsVersion) }

    /** صيغة تخزين actor داخل حمولة outbox تحت [ACTOR_PAYLOAD_KEY]. */
    fun actorPayloadValue(actor: WorkerPushActor): Map<String, Any> = mapOf(
        "appUserUuid" to actor.appUserUuid,
        "credentialsVersion" to actor.credentialsVersion
    )

    /** قراءة actor المحفوظ؛ شكل ناقص/تالف = غائب (لا اختراع). */
    internal fun parseStoredActor(value: Any?): WorkerPushActor? {
        val map = value as? Map<*, *> ?: return null
        val uuid = (map["appUserUuid"] as? String)?.trim()
            ?.takeIf { it.isNotEmpty() } ?: return null
        val version = (map["credentialsVersion"] as? Number)?.toInt() ?: return null
        return WorkerPushActor(uuid, version)
    }

    /**
     * actor العملية هو منشئها المحفوظ وقت الإدراج وحده: صف بلا
     * منشئ محفوظ (إرثي/مستعاد/admin مدمج) يُرسل بلا actor، ولا
     * تُخترع له نسبة من جلسة الإرسال الحالية — ذلك غسل لنسبة
     * عملية قد تكون لمن سُحبت صلاحيته.
     */
    fun buildOperation(
        row: OutboxEntity,
        deviceId: String
    ): WorkerPushOperation {
        val entity = canonicalEntity(row.entity)
        val operation = mapOperation(row.op)
        // ✅ الدمج الثلاثي: لقطة base تُستخرج من الحمولة المخزنة ولا
        // تسافر داخل data أبداً — حقلها على السلك `base` في العملية،
        // وللتحديث فقط (الإنشاء/الحذف بلا أساس يقارن به الخادم).
        val rawPayload = decodePayload(row.payload).toMutableMap()
        // التجريد غير مشروط قبل حساب السماح (نظير Dart
        // payload_normalizer.dart): الليالي المسموحة تحمل العلامة
        // في حمولتها المخزنة، وقصر دائرة `&&` كان يمنع تنفيذ
        // remove لغير bookings فتسافر العلامة مع كل ليلة ويرجعها
        // Worker في dropped_fields تعارضاً مرئياً لكل ليلة.
        val uploadTotalsMarker = rawPayload.remove(UPLOAD_BOOKING_TOTALS_KEY)
        val uploadBookingTotals = entity == "bookings" &&
            isTruthyMarker(uploadTotalsMarker)
        val rawBase = rawPayload.remove(BASE_PAYLOAD_KEY) as? Map<*, *>
        val actor = parseStoredActor(rawPayload.remove(ACTOR_PAYLOAD_KEY))
        val base = if (operation == "update" && rawBase != null) {
            normalizeBase(entity, rawBase)
        } else {
            null
        }
        // الحقول المحسوبة للحجز لا تُرفع إلى D1 عادةً — تُحذف من الحمولة
        // بعد تطبيع السلك وقبل بناء العملية. الاستثناء الوحيد بقرار
        // المالك: عملية تحمل علامة تعديل السعر أعلاه، فتسافر إجمالياتها
        // المعاد بناؤها مع الليالي المرفوعة في الحدث نفسه.
        val data = normalizeForWire(rawPayload)
            .let { payload ->
                if (entity == "bookings" && !uploadBookingTotals) {
                    com.marina.marina.domain.util.HotelTimeEngine.stripComputedFields(payload)
                } else {
                    payload
                }
            }
            .toMutableMap()
        normalizeEntityFieldAliases(entity, data)
        if (entity == "salary_withdrawals") normalizeWithdrawDate(data)
        // هوية المزامنة UUID حصراً (مبدأ المالك): id الرقمي المحلي و
        // server_id ظلّ تشخيصي لا يسافران على السلك فيُفسَّرا هويةً أو
        // رابطاً على جهاز آخر.
        data.remove("id")
        data.remove("server_id")
        // ✅ (فجوة #10) مسح null الصريح: الحقول الممسوحة تصل هنا JsonNull
        // (انظر normalizeForWire). تُبقى **عند التحديث فقط** وللحقول
        // القابلة للمسح — عند الإنشاء الغياب يعني الافتراضي الخادمي
        // (null صريح لعمود NOT NULL يفشل الإدراج)، وعند الحذف الحمولة
        // tombstone لا لقطة قيم. الـWorker يطبّق المفاتيح الحاضرة شاملة
        // null الصريح فيصل المسح D1 بدل عودة القيمة القديمة عند السحب.
        // JsonNull (لا null خام) وحدود التسلسل مهيأة serializeNulls
        // (OutboxRepository وRetrofit في AppModule) — Gson الافتراضي
        // يحذف null حتى بصيغة JsonNull فيضيع قصد المسح.
        val clearable = com.marina.marina.data.sync.SyncWireFields
        if (operation == "update") {
            // مرايا أسماء السلك (current_quantity→quantity …): مسح المحلي
            // يجب أن يمسح عمود السلك أيضاً وإلا بقيت القيمة الخادمية.
            clearable.wireMirrors[entity]?.forEach { (local, wire) ->
                if (data[local] is JsonNull && wire !in data) data[wire] = JsonNull.INSTANCE
            }
            data.keys.removeAll { key ->
                data[key] is JsonNull && !clearable.isClearableOnUpdate(entity, key)
            }
        } else {
            data.keys.removeAll { key -> data[key] is JsonNull }
        }
        val localUuid = (data["local_uuid"] as? String)?.takeIf { it.isNotBlank() } ?: row.localUuid
        data["local_uuid"] = localUuid

        // Empty employee_uuid is emitted only by the explicit UI unlink path
        // (salary expense converted to a non-employee expense). Make that
        // intent explicit; ordinary NULL/absent UUIDs must never clear D1 links.
        if (
            entity == "expenses" && operation == "update" &&
            (data["employee_uuid"] as? String)?.isBlank() == true
        ) {
            data.remove("employee_uuid")
            data["clear_employee_link"] = 1
        }

        // الساعة تُرفع مرة واحدة عند الإدراج وتُحفظ في الكيان؛
        // البناء يحملها حرفياً فلا درجة وهمية ولا اختلاف جهاز/خادم.
        // الرفع هنا لصف إرثي بلا ساعة فقط، وبهوية جهاز حقيقية لا
        // مفتاح unknown-origin المشترك بين كل فاقدي الهوية.
        val storedClock = data["vector_clock"] as? String
        val vectorClock = if (
            com.marina.marina.data.sync.VectorClock.isEmpty(storedClock) &&
            deviceId.isNotBlank() && deviceId != "unknown-origin"
        ) {
            com.marina.marina.data.sync.VectorClock.bump(storedClock, deviceId)
        } else {
            storedClock?.takeIf { it.isNotBlank() } ?: "{}"
        }
        data["vector_clock"] = vectorClock
        return WorkerPushOperation(
            idempotencyKey = idempotencyKeyFor(row),
            entity = entity,
            operation = operation,
            data = data,
            // اسم خاصية Kotlin يبقى vectorClock — اسم حقل JSON على السلك
            // يحدده @SerializedName("vectorClock") في WorkerPushOperation،
            // وworker (sync.ts validatePushOperation l.103) يشترط vectorClock
            // حرفياً؛ vector_clock هو عمود D1 الداخلي فقط (database.ts l.20)
            // ويُشتق من الحقل الوارد، فأي اسم آخر على السلك يُرفض كل الرفع.
            vectorClock = vectorClock,
            updatedAt = clientTimestampSeconds(row.clientTs),
            deviceId = deviceId.ifBlank { "unknown-origin" },
            base = base,
            actor = actor
        )
    }

    /**
     * تطبيع لقطة base بنفس خط الحمولة (snake_case + bool→int + مرايا
     * الأسماء + حذف المحسوبة والهوية الرقمية) حتى يقارن الخادم قيماً
     * بصيغة السلك نفسها على الطرفين. فارغة بعد التطبيع = لا أساس.
     */
    private fun normalizeBase(entity: String, rawBase: Map<*, *>): Map<String, Any>? {
        @Suppress("UNCHECKED_CAST")
        // null داخل base = قيمة غائبة عند الخادم (تكافؤ الدمج) — تُسقط.
        val baseMap = rawBase.entries
            .filter { it.key is String && it.value != null && it.value !is JsonNull }
            .associate { (it.key as String) to (it.value as Any) }
        val normalized = normalizeForWire(baseMap)
            .let { payload ->
                if (entity == "bookings") com.marina.marina.domain.util.HotelTimeEngine.stripComputedFields(payload) else payload
            }
            .toMutableMap()
        normalizeEntityFieldAliases(entity, normalized)
        if (entity == "salary_withdrawals") normalizeWithdrawDate(normalized)
        normalized.remove("id")
        normalized.remove("server_id")
        normalized.remove(BASE_PAYLOAD_KEY)
        normalized.remove(UPLOAD_BOOKING_TOTALS_KEY)
        normalized.remove(ACTOR_PAYLOAD_KEY)
        return normalized.takeIf { it.isNotEmpty() }
    }

    /** قيمة علامة محجوزة كما قد تُخزَّن في JSON: 1 / true / "1". */
    internal fun isTruthyMarker(value: Any?): Boolean = when (value) {
        is Boolean -> value
        is Number -> value.toLong() != 0L
        is String -> value.trim() in setOf("1", "true")
        else -> false
    }

    /** Worker contract uses `blacklist`; normalize old local outbox aliases. */
    fun canonicalEntity(entity: String): String =
        com.marina.marina.data.sync.SyncWireFields.canonicalEntity(entity)

    /** Map Android legacy column names to the canonical D1 columns before push. */
    private fun normalizeEntityFieldAliases(entity: String, data: MutableMap<String, Any>) {
        val aliases = when (entity) {
            // Android persists current_quantity locally; D1 calls the same field quantity.
            "inventory_items" -> listOf("current_quantity" to "quantity")
            // Android persists transaction_type locally; D1 calls it movement_type.
            "inventory_transactions" -> listOf("transaction_type" to "movement_type")
            else -> emptyList()
        }
        aliases.forEach { (legacyName, canonicalName) ->
            if (!data.containsKey(canonicalName) && data.containsKey(legacyName)) {
                // JsonNull قصد مسح صريح (#10) ينتقل لاسم السلك أيضاً.
                data[canonicalName] = data[legacyName] ?: JsonNull.INSTANCE
            }
            data.remove(legacyName)
        }
    }

    /**
     * ✅ عقد #22 طرفياً: `withdraw_date` على السلك `yyyy-MM-dd` بتوقيت
     * الفندق (Asia/Aden) — المحلي Long بالميلي. التحويل هنا عند حد
     * الدفع فيشمل حمولات outbox القديمة أيضاً؛ الخادم يقبل الإرثي
     * دفاعياً. التاريخ تقويمي لا مفتاح يوم فندقي (لا إزاحة 14:01 —
     * `hotel_day_key` حقل مستقل يحمل دلالة اليوم الفندقي).
     */
    private fun normalizeWithdrawDate(data: MutableMap<String, Any>) {
        val raw = data["withdraw_date"] ?: return
        val millis = when (raw) {
            is Number -> raw.toLong().takeIf { it > 0 }?.let {
                if (it >= MILLIS_EPOCH_THRESHOLD) it else it * 1_000L
            }
            is String -> {
                val value = raw.trim()
                when {
                    Regex("""\d{4}-\d{2}-\d{2}""").matches(value) -> return
                    value.toLongOrNull() != null -> value.toLong().takeIf { it > 0 }?.let {
                        if (it >= MILLIS_EPOCH_THRESHOLD) it else it * 1_000L
                    }
                    // ISO بلا منطقة: تاريخه الحرفي (نظير الخادم)؛ بمنطقة:
                    // يُحوَّل لتاريخ عدن عبر parseDate.
                    Regex("""\d{4}-\d{2}-\d{2}[T ].*""").matches(value) &&
                        !value.endsWith("Z", ignoreCase = true) &&
                        !Regex(""".*[+-]\d{2}:?\d{2}$""").matches(value) -> {
                        data["withdraw_date"] = value.take(10)
                        return
                    }
                    else -> com.marina.marina.domain.util.HotelTimeEngine.parseDate(value)
                }
            }
            else -> null
        } ?: return
        data["withdraw_date"] =
            com.marina.marina.domain.util.HotelTimeEngine.formatIso(millis).take(10)
    }

    /** "insert" → "create"؛ الخادم يقبل create|update|delete حصراً. */
    fun mapOperation(op: String): String = when (op.trim().lowercase()) {
        "insert", "create", "upsert" -> "create"
        "update", "edit" -> "update"
        "delete", "soft_delete", "softdelete" -> "delete"
        else -> op.trim().lowercase()
    }

    /**
     * تطبيع الحمولة للسلك (PayloadNormalizer.normalize): **المستوى الأعلى
     * فقط** — camelCase → snake_case للمفاتيح و bool → int للقيم (D1/SQLite
     * INTEGER affinity — Workers D1 يرفض القيم المنطقية).
     *
     * القيم المتداخلة تمر كما هي: JSON strings والقوائم والخرائط المتداخلة
     * **بيانات** (مثل applied_adjustments_json) مفاتيحها الداخلية تُحفظ
     * — تُطبَّع أسماء الأعمدة فقط (نفس تعليق Flutter حرفياً).
     */
    fun normalizeForWire(payload: Map<String, Any>): Map<String, Any> {
        val out = LinkedHashMap<String, Any>(payload.size)
        payload.forEach { (key, value) ->
            // ✅ (فجوة #10) null الصريح في الحمولة المخزنة (مفتاح حاضر
            // بقيمة null/JsonNull من enqueueObject) يُحفظ JsonNull كي لا
            // يضيع قصد المسح قبل قرار buildOperation.
            @Suppress("SENSELESS_COMPARISON")
            out[toSnakeCase(key)] = when {
                value == null || value is JsonNull -> JsonNull.INSTANCE
                value is Boolean -> if (value) 1 else 0
                else -> value
            }
        }
        // ✅ (2026-10-06) وحدة الطوابع: الـ Worker ينسخ `last_modified` الوارد من
        // العميل حرفياً (`createRecord`: `if (!record.last_modified) … = now`)
        // ويقارنه عنده وعند بقية الأجهزة (Flutter) بثوانيها. طابع ميلي قادم
        // منّا كان يُخزَّن في D1 كما هو فيربح «آخر كتابة تفوز» على كل جهاز
        // بلا أي سبب زمني حقيقي — يُطبَّع هنا قبل الإرسال.
        com.marina.marina.data.sync.SyncEpochs.normalizeOutgoingEpochFields(out)
        return out
    }

    /**
     * camelCase → snake_case idempotent — الحد يوضع بين صغير/رقم وكبير
     * فقط (نفس RegExp([a-z0-9])([A-Z]) في Flutter): employeeId →
     * employee_id (وليس employee_i_d) و localUUID → local_uuid.
     * المفاتيح snake_case أصلاً تمر كما هي (لا uppercase).
     */
    fun toSnakeCase(key: String): String {
        if (key.none { it.isUpperCase() }) return key
        val builder = StringBuilder(key.length + 4)
        key.forEachIndexed { index, ch ->
            val prev = if (index > 0) key[index - 1] else null
            // الحد فقط بين صغير/رقم وكبير — نفس ([a-z0-9])([A-Z]) في Flutter.
            if (ch.isUpperCase() && prev != null && (prev.isLowerCase() || prev.isDigit())) {
                builder.append('_').append(ch.lowercaseChar())
            } else if (ch.isUpperCase()) {
                builder.append(ch.lowercaseChar())
            } else {
                builder.append(ch)
            }
        }
        return builder.toString()
    }

    /**
     * مفتاح idempotency لكل عملية/حمولة (بند 7): المفتاح العشوائي
     * المحفوظ عند الـenqueue يبقى كما هو (إعادة الإرسال بنفس الصف
     * لا تزدوج)، أما الإرثي الثابت `entity_op_localUuid` — أو غيابه —
     * فكان يبتلع ثاني تحديث إرثي على الخادم كأنه إعادة تشغيل للأول.
     * البديل بصمة حتمية من (كيان/عملية/UUID/طابع إنشاء الصف/الحمولة):
     * إعادة إرسال الصف نفسه بنفس الحمولة تعطي المفتاح نفسه، وأي
     * تعديل لاحق بحمولة أو طابع مختلف يعطي مفتاحاً جديداً.
     */
    internal fun idempotencyKeyFor(row: OutboxEntity): String {
        val legacy = "${row.entity}_${row.op}_${row.localUuid}"
        val stored = row.idempotencyKey?.takeIf { it.isNotBlank() }
        if (stored != null && stored != legacy) return stored
        val material = listOf(
            canonicalEntity(row.entity), mapOperation(row.op), row.localUuid,
            row.clientTs.toString(), row.payload
        ).joinToString("\u0000")
        val digest = MessageDigest.getInstance("SHA-256")
            .digest(material.toByteArray(Charsets.UTF_8))
            .joinToString("") { "%02x".format(it) }
        return "${legacy}_${digest.take(32)}"
    }

    /**
     * فك حمولة outbox بلا فقدان وبلا صمت (بند 14): null الصريح يبقى
     * JsonNull (قصد مسح #10) والأرقام Long/BigDecimal (لا Double)،
     * والحمولة التالفة/الفارغة/غير الكائن ترمي
     * [SyncJsonValues.PayloadCorruptException] — كانت تتحول عملية
     * شبه فارغة تُرسل أصفاراً. المستدعي يدفنها موثّقة بتعارض مرئي.
     */
    internal fun decodePayload(json: String): Map<String, Any> {
        val decoded = SyncJsonValues.parseObjectStrict(json)
        return if ((decoded["vector_clock"] as? String).isNullOrBlank()) {
            decoded + ("vector_clock" to com.marina.marina.data.sync.VectorClock.EMPTY)
        } else {
            decoded
        }
    }
}
