package com.marina.marina.presentation.aichat

import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import com.marina.marina.domain.model.ChatMessage
import com.marina.marina.domain.session.UserSessionManager
import com.marina.marina.domain.usecase.ai.ChatWithAssistantUseCase
import com.marina.marina.domain.usecase.ai.ConfirmAiPlanUseCase
import dagger.hilt.android.lifecycle.HiltViewModel
import javax.inject.Inject
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch

data class AiChatUiState(
    val messages: List<ChatMessage> = emptyList(),
    val isThinking: Boolean = false,
    /** تأكيد كتابات المساعد للمدير (admin/manager) فقط. */
    val canConfirmWrites: Boolean = false,
    val error: String? = null
) {
    val suggestions: List<String> = listOf(
        "ما هي الغرف الشاغرة؟",
        "من النزلاء الموجودون حالياً؟",
        "ما نسبة الإشغال الحالية؟",
        "هل توجد حجوزات متأخرة؟"
    )
}

/**
 * محادثة مساعد Cloudflare AI (نظير `ai_chat_screen.dart`):
 * الاستعلامات تقرأ D1 عبر الـWorker، وأي كتابة تعود خطة معلّقة
 * في رسالتها ولا تنفذ إلا بزر «تأكيد التنفيذ» — ولحساب
 * admin/manager فقط ([canConfirmWrites]، والخادم بوابة ثانية).
 * بلا مفتاح API على الجهاز.
 */
@HiltViewModel
class AIChatViewModel @Inject constructor(
    private val chatWithAssistant: ChatWithAssistantUseCase,
    private val confirmAiPlan: ConfirmAiPlanUseCase,
    sessionManager: UserSessionManager
) : ViewModel() {

    private val _state = MutableStateFlow(
        AiChatUiState(
            messages = listOf(welcomeMessage()),
            canConfirmWrites = sessionManager.currentUser.value?.canConfirmAiWrites == true
        )
    )
    val state: StateFlow<AiChatUiState> = _state.asStateFlow()

    init {
        // صلاحية التأكيد تتبع جلسة حيّة: إلغاء/منح أثناء فتح
        // الشاشة يسري فوراً (حارس الجلسة يحدّث currentUser).
        viewModelScope.launch {
            sessionManager.currentUser.collect { user ->
                _state.value = _state.value.copy(
                    canConfirmWrites = user?.canConfirmAiWrites == true
                )
            }
        }
    }

    fun send(text: String) {
        val trimmed = text.trim()
        if (trimmed.isBlank() || _state.value.isThinking) return
        appendMessage(ChatMessage(text = trimmed, isFromUser = true))
        _state.value = _state.value.copy(isThinking = true, error = null)
        viewModelScope.launch {
            chatWithAssistant(trimmed).fold(
                onSuccess = { result ->
                    appendMessage(
                        ChatMessage(
                            text = result.answer,
                            isFromUser = false,
                            // الخطة تبقى معلّقة فقط عند طلب التأكيد؛
                            // غير ذلك لا أزرار تنفيذ (نظير Dart).
                            planJson = if (result.requiresConfirmation) {
                                result.planJson
                            } else {
                                null
                            }
                        )
                    )
                    _state.value = _state.value.copy(isThinking = false)
                },
                onFailure = { e ->
                    appendMessage(
                        ChatMessage(
                            text = "تعذر الاتصال بمساعد Cloudflare.\n${e.message}",
                            isFromUser = false
                        )
                    )
                    _state.value = _state.value.copy(
                        isThinking = false,
                        error = e.message
                    )
                }
            )
        }
    }

    /**
     * تنفيذ خطة معلّقة. الحارس هنا قبل أي شبكة: بلا صلاحية
     * admin/manager أو أثناء طلب جارٍ أو بعد تنفيذ/إلغاء لا يُرسل
     * شيء — فلا تنفيذ مزدوج ولا تنفيذ بحساب موظف.
     */
    fun confirmPlan(messageId: Long) {
        val message = _state.value.messages.firstOrNull { it.id == messageId } ?: return
        val planJson = message.planJson ?: return
        if (_state.value.isThinking || message.executed) return
        if (!_state.value.canConfirmWrites) {
            updateMessage(messageId) {
                it.copy(text = it.text + "\n\nصلاحية المدير مطلوبة لتنفيذ هذه العملية.")
            }
            return
        }
        _state.value = _state.value.copy(isThinking = true, error = null)
        updateMessage(messageId) { it.copy(text = it.text + "\n\n⏳ جاري التنفيذ...") }
        viewModelScope.launch {
            confirmAiPlan(planJson).fold(
                onSuccess = { result ->
                    updateMessage(messageId) {
                        it.copy(
                            text = it.text + "\n\n✅ " + result.answer,
                            planJson = null,
                            executed = true
                        )
                    }
                },
                onFailure = { e ->
                    // الخطة تبقى معلّقة عند الفشل ليُعاد التأكيد بعد
                    // إصلاح السبب (شبكة/صلاحية خادمية) — نظير Dart.
                    updateMessage(messageId) {
                        it.copy(text = it.text + "\n\n❌ ${e.message}")
                    }
                }
            )
            _state.value = _state.value.copy(isThinking = false)
        }
    }

    fun cancelPlan(messageId: Long) {
        if (_state.value.isThinking) return
        updateMessage(messageId) { message ->
            if (message.planJson == null) {
                message
            } else {
                message.copy(
                    text = message.text + "\n\n❌ تم الإلغاء.",
                    planJson = null
                )
            }
        }
    }

    fun clearChat() {
        if (_state.value.isThinking) return
        _state.value = _state.value.copy(
            messages = listOf(
                ChatMessage(
                    id = nextId(),
                    text = "بدأت محادثة جديدة. كيف أساعدك؟",
                    isFromUser = false
                )
            ),
            error = null
        )
    }

    private fun welcomeMessage() = ChatMessage(
        text = "مرحباً، أنا مساعد Marina عبر Cloudflare Workers AI.\n\n" +
            "جرّب:\n" +
            "• ما هي الغرف الشاغرة؟\n" +
            "• من النزلاء الموجودون حالياً؟\n" +
            "• ما نسبة الإشغال الحالية؟\n" +
            "• سجل دفعة 50 ألف للغرفة 101\n" +
            "• حط الغرفة 102 صيانة\n\n" +
            "سأعرض أي عملية كتابة للمراجعة قبل تنفيذها.",
        isFromUser = false
    )

    /** معرّف متزايد فريد داخل المحادثة (تأكيد/إلغاء بالمعرّف). */
    private fun nextId(): Long =
        (_state.value.messages.maxOfOrNull { it.id } ?: 0L) + 1L

    private fun appendMessage(message: ChatMessage) {
        _state.value = _state.value.copy(
            messages = _state.value.messages + message.copy(id = nextId())
        )
    }

    private fun updateMessage(messageId: Long, transform: (ChatMessage) -> ChatMessage) {
        _state.value = _state.value.copy(
            messages = _state.value.messages.map { message ->
                if (message.id == messageId) transform(message) else message
            }
        )
    }
}
