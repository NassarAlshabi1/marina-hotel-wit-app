package com.marina.marina.navigation

/** إجراء تنقل لوجهة جانبية عليا — منطق نقي قابل لاختبار الوحدة. */
internal sealed interface TopLevelNavAction {
    /** الوجهة هي الحالية ووحيدة في المكدس: لا شيء (حفظ حالتها). */
    data object NoOp : TopLevelNavAction

    /** الوجهة موجودة تحت شاشات فرعية: الرجوع إليها يزيل ما فوقها. */
    data class PopTo(val route: String) : TopLevelNavAction

    /** وجهة جديدة فوق الجذر فقط، بلا تكديس أقسام فوق بعضها. */
    data class Navigate(
        val route: String,
        val popUpToAnchor: String?,
        val clearStack: Boolean = false
    ) : TopLevelNavAction
}
