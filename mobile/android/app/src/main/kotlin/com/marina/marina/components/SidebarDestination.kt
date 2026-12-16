package com.marina.marina.components

import androidx.compose.ui.graphics.vector.ImageVector

/**
 * One navigation entry in the side navigation.
 *
 * [permissionModule] غير الفارغ يعني أن المدخل لا يظهر إلا لمن يملك
 * دخول تلك الوحدة ([com.marina.marina.domain.model.AuthUser.canAccessModule])
 * — مستخدم حالياً للإعدادات فقط بطلب المالك؛ بقية المداخل ظاهرة كما
 * كانت حتى لا تُقفل الشاشات على حسابات Worker بلا مفاتيح صلاحيات.
 */
data class SidebarDestination(
    val label: String,
    val route: String,
    val icon: ImageVector,
    val permissionModule: String? = null
)
