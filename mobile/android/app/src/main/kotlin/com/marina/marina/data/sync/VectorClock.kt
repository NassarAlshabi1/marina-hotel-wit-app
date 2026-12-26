package com.marina.marina.data.sync

import com.google.gson.JsonObject
import com.google.gson.JsonParser

/**
 * Vector clock for the push wire contract.
 *
 * Mirrors Flutter `sync/vector_clock.dart` (used by `cloudflare_sync_manager.dart`
 * before every push): the local device bumps its own counter so the Worker can
 * tell a concurrent edit (neither clock dominates) from a sequential one.
 *
 * Before this existed, Kotlin always sent `"{}"` — the Worker then had no way to
 * detect concurrent edits and fell back to blind last-write-wins, and
 * `sync_conflicts` was never written.
 *
 * Wire format: `{"deviceA":3,"deviceB":1}`. Malformed input degrades to `{}`
 * instead of throwing: a broken clock must never block a user's edit.
 */
object VectorClock {

    /** Empty clock. */
    const val EMPTY = "{}"

    /** True when [raw] carries no counters (absent/blank/`{}`/malformed). */
    fun isEmpty(raw: String?): Boolean = parse(raw).size() == 0

    /** Increments [deviceId]'s counter in [raw] and returns the new clock. */
    fun bump(raw: String?, deviceId: String): String {
        val id = deviceId.trim()
        if (id.isEmpty()) return normalized(raw)
        val current = parse(raw)
        current.addProperty(id, (current.get(id)?.takeIf { it.isJsonPrimitive }?.asLong ?: 0L) + 1L)
        return current.toString()
    }

    /** Merges two clocks by taking the max counter per device. */
    fun merge(a: String?, b: String?): String {
        val left = parse(a)
        val right = parse(b)
        for ((key, value) in right.entrySet()) {
            val incoming = value.takeIf { it.isJsonPrimitive }?.asLong ?: 0L
            val existing = left.get(key)?.takeIf { it.isJsonPrimitive }?.asLong ?: 0L
            if (incoming > existing) left.addProperty(key, incoming)
        }
        return left.toString()
    }

    /**
     * True when neither clock dominates the other — i.e. both devices edited
     * the row independently. The caller records the conflict and applies the
     * configured winner policy; this helper does not resolve or mutate data.
     */
    fun isConcurrent(a: String?, b: String?): Boolean {
        val left = parse(a)
        val right = parse(b)
        if (left.size() == 0 || right.size() == 0) return false
        var leftAhead = false
        var rightAhead = false
        val keys = left.keySet() + right.keySet()
        for (key in keys) {
            val l = left.get(key)?.takeIf { it.isJsonPrimitive }?.asLong ?: 0L
            val r = right.get(key)?.takeIf { it.isJsonPrimitive }?.asLong ?: 0L
            if (l > r) leftAhead = true
            if (r > l) rightAhead = true
        }
        return leftAhead && rightAhead
    }

    /**
     * ساعة محلية «مصفّرة»: عدّاد وحيد = 1 لا يتقاطع مفتاحه مع أي مفتاح
     * خادمي — أثر إعادة تهيئة/أول لمسة محلية على صفّ تاريخه الحقيقي عند
     * أجهزة أخرى (Dart)، لا تعديل مستقل منافس. [isConcurrent] تراها
     * تزامناً وهمياً (كل طرف متقدم على مفتاحه)، لذا تُعامل تاريخاً
     * مفقوداً: يُدمج العدّاد وتُعتمد نسخة الخادم دون تسجيل تعارض.
     * ساعة خادمية فارغة لا تاريخ فيها يُعتمد فلا تُعدّ مصفّرة.
     * وتاريخ خادمي بعدّاد وحيد = 1 متماثل مع المحلي ({devA:1} مقابل
     * {devB:1}) تزامن حقيقي لا يُميَّز عن المصفّرة، فيبقى تعارضاً
     * (MANUAL)؛ المصفّرة تشترط تاريخاً خادمياً أعمق من عدّاد واحد.
     */
    fun isZeroedLocalClock(local: String?, remote: String?): Boolean {
        val left = parse(local)
        if (left.size() != 1) return false
        val right = parse(remote)
        if (right.size() == 0) return false
        val (device, counter) = left.entrySet().single()
        val value = counter.takeIf { it.isJsonPrimitive }?.asLong ?: return false
        if (value != 1L || right.has(device)) return false
        val remoteHistory = right.entrySet().sumOf { (_, c) ->
            c.takeIf { it.isJsonPrimitive }?.asLong ?: 0L
        }
        return remoteHistory > 1L
    }

    /** True when [a] is strictly newer than [b], with no counter behind and at least one ahead. */
    fun dominates(a: String?, b: String?): Boolean {
        val left = parse(a)
        val right = parse(b)
        var leftAhead = false
        val keys = left.keySet() + right.keySet()
        for (key in keys) {
            val l = left.get(key)?.takeIf { it.isJsonPrimitive }?.asLong ?: 0L
            val r = right.get(key)?.takeIf { it.isJsonPrimitive }?.asLong ?: 0L
            if (l < r) return false
            if (l > r) leftAhead = true
        }
        return leftAhead
    }

    private fun normalized(raw: String?): String = parse(raw).toString()

    private fun parse(raw: String?): JsonObject {
        val text = raw?.trim().orEmpty()
        if (text.isEmpty() || text == EMPTY) return JsonObject()
        return try {
            val element = JsonParser.parseString(text)
            if (element.isJsonObject) element.asJsonObject else JsonObject()
        } catch (_: Exception) {
            JsonObject()
        }
    }
}
