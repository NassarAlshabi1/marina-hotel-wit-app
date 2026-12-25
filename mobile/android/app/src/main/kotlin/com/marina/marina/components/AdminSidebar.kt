package com.marina.marina.components

import androidx.compose.material3.MaterialTheme

import androidx.compose.material.icons.automirrored.filled.Logout
import androidx.compose.material.icons.automirrored.filled.Note
import androidx.compose.material.icons.automirrored.filled.ReceiptLong
import androidx.compose.material.icons.automirrored.filled.Assignment
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.AccountBalance
import androidx.compose.material.icons.filled.AccountBalanceWallet
import androidx.compose.material.icons.filled.AttachMoney
import androidx.compose.material.icons.filled.Badge
import androidx.compose.material.icons.filled.BarChart
import androidx.compose.material.icons.filled.Bed
import androidx.compose.material.icons.filled.Dashboard
import androidx.compose.material.icons.filled.Gavel
import androidx.compose.material.icons.filled.Hotel
import androidx.compose.material.icons.filled.Inventory2
import androidx.compose.material.icons.filled.Person
import androidx.compose.material.icons.filled.Settings
import androidx.compose.material.icons.filled.SmartToy
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.draw.clip
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.marina.marina.domain.model.AuthUser
import com.marina.marina.navigation.Screen
import com.marina.marina.ui.components.MarinaCard
import com.marina.marina.ui.theme.ReferenceLayout
import com.marina.marina.ui.theme.MarinaPalette

/**
 * The sidebar's navigation entries — one per top-level screen, in the
 * Flutter/PHP order. Exposed for unit tests (uniqueness/completeness).
 *
 * الموظفون ليسوا هنا (توجيه المالك 2026-12-13): شاشة الموظفين تُفتح من
 * الإعدادات — بطاقة «إدارة الموظفين» في قسم إدارة البيانات — مطابق
 * لمرجع Dart (settings_screen.dart → SettingsEmployeesScreen)؛ القائمة
 * الجانبية لا تحتويها إطلاقاً لأي مستخدم (أكّد المالك 2026-12-21:
 * الإعدادات فقط، وأُلغي المدخل المشروط السابق).
 */
val SidebarDestinations = listOf(
    SidebarDestination("لوحة التحكم", Screen.Dashboard.route, Icons.Filled.Dashboard, permissionModule = "dashboard"),
    SidebarDestination("إدارة الغرف", Screen.Rooms.route, Icons.Filled.Bed, permissionModule = "rooms"),
    SidebarDestination("إدارة الحجوزات", Screen.Bookings.route, Icons.AutoMirrored.Filled.Assignment, permissionModule = "bookings"),
    SidebarDestination("إدارة المدفوعات", Screen.Payments.route, Icons.Filled.AttachMoney, permissionModule = "payments"),
    SidebarDestination("الديون", Screen.Debts.route, Icons.Filled.AccountBalance, permissionModule = "debts"),
    SidebarDestination("إدارة المصروفات", Screen.Expenses.route, Icons.AutoMirrored.Filled.ReceiptLong, permissionModule = "expenses"),
    SidebarDestination("المخزون", Screen.Inventory.route, Icons.Filled.Inventory2, permissionModule = "inventory"),
    SidebarDestination("الصندوق والمالية", Screen.Finance.route, Icons.Filled.AccountBalanceWallet, permissionModule = "finance"),
    SidebarDestination("التقارير", Screen.Reports.route, Icons.Filled.BarChart, permissionModule = "reports"),
    SidebarDestination("الملاحظات والتنبيهات", Screen.Notes.route, Icons.AutoMirrored.Filled.Note, permissionModule = "notes"),
    SidebarDestination("القائمة السوداء", Screen.Blacklist.route, Icons.Filled.Gavel, permissionModule = "settings"),
    SidebarDestination("سجل المعلومية", Screen.Information.route, Icons.Filled.Badge, permissionModule = "information"),
    SidebarDestination("المساعد الذكي", Screen.AIChat.route, Icons.Filled.SmartToy, permissionModule = "settings"),
    SidebarDestination("الإعدادات", Screen.Settings.route, Icons.Filled.Settings, permissionModule = "settings")
)

/**
 * مداخل الجانبية المرئية لمستخدم: كل مدخل مقيّد بوحدة صلاحياته
 * كما Dart فيختفي عمّن لا يملك دخولها؛ المدير/`all` يرى الكل،
 * وغياب الجلسة يُخفي كل المداخل المقيّدة (إغلاق آمن). الموظفون
 * ليسوا مدخلاً جانبياً لأحد — من بطاقة الإعدادات فقط.
 */
fun visibleSidebarDestinations(currentUser: AuthUser?): List<SidebarDestination> =
    SidebarDestinations.filter { destination ->
        destination.permissionModule?.let { currentUser?.canAccessModule(it) == true } ?: true
    }

/**
 * أول وجهة بعد الدخول/استعادة الجلسة: لوحة التحكم لمن يملكها (هي
 * الأولى)، وإلا أول مدخل جانبي مسموح — فلا يهبط مستخدم بلا صلاحية
 * `dashboard` على شاشة محجوبة يعود إليها بزر الرجوع من كل قسم.
 * من لا يملك أي مدخل يبقى على لوحة محجوبة فيها تسجيل الخروج.
 */
fun initialRouteFor(currentUser: AuthUser?): String =
    visibleSidebarDestinations(currentUser).firstOrNull()?.route
        ?: Screen.Dashboard.route

/**
 * وجهة الرجوع من شاشة محجوبة/جذرية بلا مكدس تحتها: أول مدخل مسموح
 * غير الشاشة الحالية نفسها، وإلا لا وجهة (`null` = البقاء؛ التنقل
 * للدخول أثناء جلسة حية يعيد الدخول التلقائي فيدور، وإعادة فتح
 * الشاشة نفسها حلقة صامتة).
 */
fun deniedBackTarget(currentUser: AuthUser?, currentRoute: String?): String? =
    visibleSidebarDestinations(currentUser)
        .firstOrNull { it.route != currentRoute }?.route

/**
 * المدخل الجانبي المميَّز بصرياً لشاشة فرعية ذات هيكل جانبي:
 * أقسام الإعدادات الفرعية تُبرز «الإعدادات» والبحث الشامل يُبرز
 * «التقارير» (مدخله الوحيد)، بدل غياب أي تمييز. الوجهات الجانبية
 * نفسها تُبرز ذاتها.
 */
fun sidebarHighlightRoute(currentRoute: String?): String? = when (currentRoute) {
    Screen.Employees.route, Screen.Guests.route,
    Screen.SettingsUsers.route, Screen.Maintenance.route -> Screen.Settings.route
    Screen.GlobalSearch.route -> Screen.Reports.route
    else -> currentRoute
}

/**
 * The app's side navigation — a port of the Flutter AdminSidebar
 * (mobile/lib/components/admin_sidebar.dart, itself mirroring the PHP admin):
 *
 *  - dark navy rail (0xFF0F172A) with a branded header (0xFF16213C),
 *  - a logged-in user card (name + role),
 *  - one entry per top-level screen,
 *  - logout pinned at the bottom.
 *
 * Readability fix (user request): COMPACT entries — 20dp icons and 14sp
 * labels on 44dp rows with tight 2dp spacing, so the full menu fits without
 * oversized items.
 *
 * It is rendered permanently beside the content on wide screens (>= 768dp)
 * and inside a modal drawer on phones — see [AdminScaffold].
 */
@Composable
fun AdminSidebar(
    currentRoute: String?,
    onRouteSelected: (String) -> Unit,
    onLogout: () -> Unit,
    currentUser: AuthUser?,
    modifier: Modifier = Modifier
) {
    Surface(color = MarinaPalette.OceanNight, modifier = modifier) {
        Column(
            modifier = Modifier
                .fillMaxHeight()
                .width(ReferenceLayout.SidebarWidth)
                .statusBarsPadding()
        ) {
            SidebarHeader(currentUser)

            Column(
                modifier = Modifier
                    .weight(1f)
                    .verticalScroll(rememberScrollState())
                    .padding(vertical = 6.dp),
                verticalArrangement = Arrangement.spacedBy(2.dp)
            ) {
                visibleSidebarDestinations(currentUser).forEach { destination ->
                    SidebarEntry(
                        label = destination.label,
                        route = destination.route,
                        icon = destination.icon,
                        currentRoute = currentRoute,
                        onRouteSelected = onRouteSelected
                    )
                }
            }

            // Logout pinned at the bottom (Flutter: Padding + logout item).
            HorizontalDivider(color = MarinaPalette.SidebarDivider, modifier = Modifier.padding(horizontal = 16.dp))
            SidebarEntry(
                label = "تسجيل الخروج",
                route = "",
                icon = Icons.AutoMirrored.Filled.Logout,
                currentRoute = currentRoute,
                onRouteSelected = { onLogout() },
                isLogout = true
            )
        }
    }
}

/** Branded header + logged-in user card, identical layout to the Flutter sidebar. */
@Composable
private fun SidebarHeader(currentUser: AuthUser?) {
    Column(
        modifier = Modifier
            .fillMaxWidth()
            .background(MarinaPalette.SidebarHeader)
            .padding(24.dp)
    ) {
        Row(verticalAlignment = Alignment.CenterVertically) {
            Surface(
                color = MarinaPalette.SidebarCardOverlay,
                shape = RoundedCornerShape(12.dp),
                modifier = Modifier.size(56.dp)
            ) {
                Icon(
                    imageVector = Icons.Filled.Hotel,
                    contentDescription = null,
                    tint = Color.White,
                    modifier = Modifier.size(32.dp)
                )
            }
            Spacer(modifier = Modifier.width(12.dp))
            Text(
                text = "فندق مارينا",
                style = MaterialTheme.typography.titleLarge,
                color = Color.White,
                fontWeight = FontWeight.Bold
            )
        }

        Spacer(modifier = Modifier.height(20.dp))

        MarinaCard(
            containerColor = MarinaPalette.SidebarCardOverlay,
            borderColor = MarinaPalette.SidebarDivider,
            modifier = Modifier.fillMaxWidth()
        ) {
            Row(
                verticalAlignment = Alignment.CenterVertically,
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(12.dp)
            ) {
                Surface(
                    color = MarinaPalette.SidebarAvatarOverlay,
                    shape = RoundedCornerShape(50),
                    modifier = Modifier.size(32.dp)
                ) {
                    Icon(
                        imageVector = Icons.Filled.Person,
                        contentDescription = null,
                        tint = Color.White,
                        modifier = Modifier.size(18.dp)
                    )
                }
                Spacer(modifier = Modifier.width(10.dp))
                Column(modifier = Modifier.weight(1f)) {
                    Text(
                        text = currentUser?.name?.ifEmpty { "مستخدم" } ?: "مستخدم",
                        style = MaterialTheme.typography.bodyMedium,
                        color = Color.White,
                        fontWeight = FontWeight.SemiBold,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis
                    )
                    Text(
                        text = if (currentUser?.isAdmin == true) "مدير النظام" else "موظف",
                        fontSize = 11.sp,
                        color = MarinaPalette.SidebarInactive
                    )
                }
            }
        }
    }
    HorizontalDivider(color = MarinaPalette.SidebarDivider)
}

@Composable
private fun SidebarEntry(
    label: String,
    route: String,
    icon: ImageVector,
    currentRoute: String?,
    onRouteSelected: (String) -> Unit,
    isLogout: Boolean = false
) {
    val isSelected = !isLogout && sidebarHighlightRoute(currentRoute) == route
    val contentColor = when {
        isSelected -> Color.White
        isLogout -> MarinaPalette.SidebarLogout
        else -> MarinaPalette.SidebarInactive
    }
    // Reference selection is a white 12% overlay, without a decorative outline or rail.
    Row(
        verticalAlignment = Alignment.CenterVertically,
        modifier = Modifier
            .fillMaxWidth()
            .padding(horizontal = 10.dp)
            .height(48.dp)
            .clip(RoundedCornerShape(8.dp))
            .background(
                if (isSelected) MarinaPalette.SidebarSelected else Color.Transparent,
                RoundedCornerShape(8.dp)
            )
            .clickable { onRouteSelected(route) }
            // التمييز البصري وحده لا يصل قارئ الشاشة: العنصر الحالي
            // (أو قسمه الأب لشاشة فرعية) معلَّم مختاراً دلالياً أيضاً.
            .semantics { this.selected = isSelected }
            .padding(horizontal = 16.dp)
    ) {
        Icon(
            imageVector = icon,
            contentDescription = null,
            tint = contentColor,
            modifier = Modifier.size(20.dp)
        )
        Spacer(modifier = Modifier.width(12.dp))
        Text(
            text = label,
            style = MaterialTheme.typography.bodyMedium,
            fontWeight = if (isSelected) FontWeight.SemiBold else FontWeight.Normal,
            color = contentColor,
            maxLines = 1,
            overflow = TextOverflow.Ellipsis
        )
    }
}
