package com.marina.marina.components

import androidx.compose.ui.graphics.vector.ImageVector

/**
 * One navigation entry in the side navigation.
 *
 * [permissionModule] غير الفارغ يعني أن المدخل لا يظهر إلا لمن يملك
 * دخول تلك الوحدة ([com.marina.marina.domain.model.AuthUser.canAccessModule])
 * — كل مدخل مربوط بوحدته كما في Dart `admin_sidebar.dart`
 * (القائمة السوداء والمساعد الذكي بوحدة `settings` هناك، والمخزون
 * بوحدة `inventory` من كتالوج الصلاحيات). غياب الجلسة يخفي الكل.
 */
data class SidebarDestination(
    val label: String,
    val route: String,
    val icon: ImageVector,
    val permissionModule: String? = null
)
