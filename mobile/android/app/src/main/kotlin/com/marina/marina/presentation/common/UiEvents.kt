package com.marina.marina.presentation.common

import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.update

/**
 * حدث واجهة عابر بهوية متزايدة داخل حالة ViewModel.
 *
 * النص وحده ليس هوية: رسالتان متطابقتان حدثان مختلفان، واستهلاك إحداهما
 * لا يمس الأخرى. الهوية محلية لعمر ViewModel فقط؛ ليست UUID مزامنة ولا
 * تُحفظ في قاعدة البيانات أو Outbox.
 */
data class UiEvent<T>(
    val id: Long,
    val payload: T
)

/**
 * طابور أحداث ما بعد الحفظ/الرسائل والتنقل.
 *
 * [nextId] يبقى بعد استهلاك كل الأحداث حتى لا تُعاد الهوية نفسها لحدث
 * لاحق في عمر ViewModel نفسه. الاستهلاك بالهوية يزيل ذلك الحدث فقط،
 * فلا يمسح حدثًا أحدث وصل أثناء عرض Snackbar الحالي.
 */
data class UiEventQueue<T>(
    val pending: List<UiEvent<T>> = emptyList(),
    val nextId: Long = 1L
) {
    val head: UiEvent<T>? get() = pending.firstOrNull()

    fun enqueue(payload: T): UiEventQueue<T> {
        val id = nextId.coerceAtLeast(1L)
        return copy(
            pending = pending + UiEvent(id, payload),
            nextId = if (id == Long.MAX_VALUE) 1L else id + 1L
        )
    }

    fun enqueueAll(payloads: Iterable<T>): UiEventQueue<T> =
        payloads.fold(this) { queue, payload -> queue.enqueue(payload) }

    /** يزيل الحدث صاحب [id] فقط؛ غيابه يعني أنه استُهلك سابقًا. */
    fun consume(id: Long): UiEventQueue<T> =
        if (pending.any { it.id == id }) {
            copy(pending = pending.filterNot { it.id == id })
        } else {
            this
        }
}

/**
 * رسالة Snackbar عابرة موحّدة للشاشات التي لا تحمل لونًا/نوعًا خاصًا.
 * خطأ التحميل الدائم المعروض في جسم الشاشة ليس حدثًا: يبقى حقل حالة
 * مستقلًا، والعابر وحده (نجاح/فشل عملية) يدخل الطابور بهوية.
 */
data class UiMessage(
    val text: String,
    val isError: Boolean = false
)

/** إدراج ذرّي في طابور حالة [S] — رسالتان متطابقتان حدثان بهويتين. */
fun <S, T> MutableStateFlow<S>.enqueueUiEvent(
    queue: (S) -> UiEventQueue<T>,
    replace: (S, UiEventQueue<T>) -> S,
    payload: T
) {
    update { current -> replace(current, queue(current).enqueue(payload)) }
}

/**
 * استهلاك ذرّي بالهوية: يعيد true لمن فاز بالاستهلاك وحده، فلا يعرض
 * مجمّعان (تدوير/تركيب مزدوج) الحدث نفسه مرتين، ولا يمسح حدثًا أحدث.
 */
fun <S, T> MutableStateFlow<S>.consumeUiEvent(
    queue: (S) -> UiEventQueue<T>,
    replace: (S, UiEventQueue<T>) -> S,
    id: Long
): Boolean {
    var consumed = false
    update { current ->
        if (queue(current).pending.any { it.id == id }) {
            consumed = true
            replace(current, queue(current).consume(id))
        } else {
            consumed = false
            current
        }
    }
    return consumed
}

/**
 * يعالج رأس الطابور تسلسليًا ويستهلكه قبل بدء المعالجة.
 *
 * لا يُستخدم رأس الطابور مفتاحًا لـLaunchedEffect: الاستهلاك عند البدء
 * سيغيّر الرأس ويلغي عرض Snackbar الجاري. هذه الحلقة الواحدة تبقى حية
 * أثناء العرض، وStateFlow يحتفظ بأحدث حالة فيها الأحداث التالية، فتُعالج
 * بعد انتهاء الحالي. عند التدوير لا يُعاد الحدث المستهلَك؛ أما ما لم يبدأ
 * بعد فيبقى في الطابور ويُعالج مرة واحدة في التركيب الجديد.
 */
@Composable
fun <S, T> CollectUiEvents(
    state: StateFlow<S>,
    queue: (S) -> UiEventQueue<T>,
    consume: (Long) -> Boolean,
    handle: suspend (T) -> Unit
) {
    LaunchedEffect(state) {
        state.collect { current ->
            val event = queue(current).head ?: return@collect
            if (consume(event.id)) {
                handle(event.payload)
            }
        }
    }
}
