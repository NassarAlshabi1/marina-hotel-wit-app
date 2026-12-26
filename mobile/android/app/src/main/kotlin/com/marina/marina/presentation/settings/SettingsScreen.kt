package com.marina.marina.presentation.settings

import androidx.compose.material.icons.automirrored.filled.ListAlt
import androidx.compose.material.icons.automirrored.filled.Assignment
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.ui.draw.clip
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.AdminPanelSettings
import androidx.compose.material.icons.filled.Apps
import androidx.compose.material.icons.filled.Build
import androidx.compose.material.icons.filled.Backup
import androidx.compose.material.icons.filled.CloudSync
import androidx.compose.material.icons.filled.Dashboard
import androidx.compose.material.icons.filled.DarkMode
import androidx.compose.material.icons.filled.ErrorOutline
import androidx.compose.material.icons.filled.Hotel
import androidx.compose.material.icons.filled.Info
import androidx.compose.material.icons.filled.Inventory2
import androidx.compose.material.icons.filled.ManageAccounts
import androidx.compose.material.icons.filled.NightlightRound
import androidx.compose.material.icons.filled.Notifications
import androidx.compose.material.icons.filled.Palette
import androidx.compose.material.icons.filled.Payment
import androidx.compose.material.icons.filled.People
import androidx.compose.material.icons.filled.Person
import androidx.compose.material.icons.filled.SmartToy
import androidx.compose.material.icons.filled.Sync
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Surface
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Scaffold
import com.marina.marina.presentation.common.rememberCurrentUser
import com.marina.marina.ui.components.MarinaSnackbarHost
import com.marina.marina.ui.components.MarinaSnackbarVisuals
import androidx.compose.material3.SnackbarHostState
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.runtime.Composable
import androidx.compose.runtime.Immutable
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.luminance
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.window.Dialog
import androidx.hilt.navigation.compose.hiltViewModel
import com.a.a.BuildConfig
import com.marina.marina.ui.theme.AppColors
import com.marina.marina.ui.theme.MarinaPalette
import com.marina.marina.ui.components.MarinaCard
import com.marina.marina.ui.components.MarinaCardVariant
import com.marina.marina.ui.components.MarinaSectionHeader
import com.marina.marina.ui.components.MarinaStatCard
import com.marina.marina.ui.components.MarinaStatusChip
import com.marina.marina.ui.components.MarinaTone
import com.marina.marina.ui.theme.MarinaTheme
import com.marina.marina.ui.theme.ThemePrefs
import com.marina.marina.util.PdfExporter
import com.marina.marina.components.SidebarMenuButton
import com.marina.marina.components.MarinaTopAppBar
import com.marina.marina.components.MarinaToolbarActionButton
import com.marina.marina.presentation.common.CollectUiEvents
import com.marina.marina.presentation.telegram.TelegramSetupDialog

/**
 * الإعدادات — مواءمة مرئية مرجعية لـ `settings_screen.dart` (فرع feat/cloudflare-sync-
 * execution، إلغاء الأقسام المخفية 2026-09-17):
 *  • بطاقة إحصائيات سريعة مُصغّرة (dashboard icon 18 + 4 عدادات بأيقونات).
 *  • أقسام مسطحة ظاهرة دائماً: SettingsSectionHeader (أيقونة 22 زرقاء +
 *    عنوان 16 bold + شارة عدّاد + سطر فرعي) فوق شبكة 3 أعمدة
 *    (بطاقة 130dp: أيقونة 20 + عنوان 12 bold + وصف 12 رمادي).
 *  • زر مزامنة في شريط العنوان (نظير SyncActionButton في AppScaffold).
 *  • حوارات: إقفال اليوم (عنوان بأيقونة قمر indigo) · إعدادات التطبيق
 *    (مفتاح الوضع الداكن) · معلومات التطبيق.
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun SettingsScreen(
    onNavigate: (String) -> Unit = {},
    viewModel: SettingsViewModel = hiltViewModel()
) {
    val state by viewModel.state.collectAsStateWithLifecycle()
    val context = LocalContext.current
    var showNightAudit by remember { mutableStateOf(false) }
    var showTelegramSetup by remember { mutableStateOf(false) }
    var showAppSettings by remember { mutableStateOf(false) }
    var showAbout by remember { mutableStateOf(false) }

    val snackbarHostState = remember { SnackbarHostState() }
    CollectUiEvents(
        state = viewModel.state,
        queue = { it.events },
        consume = viewModel::consumeEvent
    ) { event ->
        snackbarHostState.showSnackbar(MarinaSnackbarVisuals(
            message = event.text, type = null, floating = false,
            timeoutOverrideMillis = if (event.isError) 3_000L else 2_000L
        ))
    }

    // ─── عناصر الأقسام — نفس نصوص وألوان وأيقونات Dart ───
    // محفوظة بمفتاح السمة لأن DartColors تقرأها: لا إعادة بناء للقوائم
    // وعناصرها عند كل إعادة تركيب، وتُبنى من جديد عند تبدّل المظهر فقط.
    val colorScheme = MaterialTheme.colorScheme
    // ألوان DartColors/AppColors قراءات @Composable: تُلتقط هنا خارج
    // remember (لا تُستدعى داخل حسابه) وتدخل القوائم قيمًا جاهزة.
    val dartPurple = DartColors.purple
    val dartBlue = DartColors.blue
    val dartGreen = DartColors.green
    val dartBrown = DartColors.brown
    val dartIndigo = DartColors.indigo
    val dartTeal = DartColors.teal
    val dartAmber = DartColors.amber700
    val dartGrey = DartColors.grey
    val warningColor = AppColors.WarningColor
    val dangerColor = AppColors.DangerColor
    val dataItems = remember(colorScheme) { listOf(
        HubItem("المستخدمون والصلاحيات", "حسابات التطبيق وصلاحياتها — للمدير فقط", Icons.Default.AdminPanelSettings, dartPurple, route = "settings_users", adminOnly = true),
        HubItem("إدارة الموظفين", "إضافة وتعديل بيانات الموظفين", Icons.Default.People, dartBlue, route = "employees", module = "employees"),
        HubItem("إدارة الضيوف", "عرض تاريخ وإحصائيات الضيوف", Icons.Default.Person, dartGreen, route = "guests", module = "bookings"),
        HubItem("المخزون", "الأصناف والرصيد والوارد والصرف والجرد", Icons.Default.Inventory2, dartBrown, route = "inventory", module = "inventory"),
        HubItem("الاستحقاقات", "استحقاقات الرواتب للموظفين", Icons.Default.Payment, dartIndigo, route = "salary_entitlements", module = "employees"),
        HubItem("القوائم المنسدلة", "إدارة أنواع المصروفات والهوية والدفع", Icons.AutoMirrored.Filled.ListAlt, dartTeal, route = "custom_lists")
    ) }
    val syncItems = remember(colorScheme) { listOf(
        HubItem(
            "المزامنة السحابية بين الأجهزة",
            "رفع وسحب البيانات عبر Cloudflare D1 — الإعدادات والأداء والشبكة",
            Icons.Default.CloudSync, dartBlue, route = "cloudflare_sync_settings"
        ),
        // نظير بطاقة النسخ الاحتياطي في settings_screen.dart (نفس النصوص).
        HubItem(
            "النسخ الاحتياطي والاستعادة",
            "نسخ محلية آمنة ومزامنة Cloudflare D1",
            Icons.Default.Backup, warningColor, route = "backup", adminOnly = true
        ),
        HubItem(
            "حالة المزامنة", "صحة الطابور والتغييرات العالقة وسلامة العلاقات",
            Icons.Default.CloudSync, dartGreen, route = "sync_health"
        ),
        HubItem(
            "سجل أخطاء المزامنة",
            "تفاصيل أسباب فشل السحب والرفع المحفوظة على الجهاز",
            Icons.Default.ErrorOutline, dangerColor, route = "sync_diagnostics"
        )
    ) }
    val maintenanceItems = remember(colorScheme) { listOf(
        HubItem("النسخ الاحتياطي المحلي والاستعادة", "إنشاء واستيراد واستعادة نسخ الجهاز — للمدير فقط",
            Icons.Default.Backup, warningColor, route = "local_backup", adminOnly = true),
        HubItem("صيانة البيانات", "تشخيص وإصلاح آمن وتقارير — للمدير فقط",
            Icons.Default.Build, dartIndigo, route = "maintenance", adminOnly = true)
    ) }
    val whatsappItems = remember(colorScheme, state.telegramConfigured) { listOf(
        HubItem(
            "إقفال اليوم",
            if (state.telegramConfigured) {
                "تقرير حقيقي عبر Telegram أو WhatsApp/مشاركة"
            } else {
                "تقرير حقيقي عبر WhatsApp/مشاركة؛ Telegram اختياري"
            },
            Icons.Default.NightlightRound,
            dartIndigo,
            action = {
                showNightAudit = true
                viewModel.buildNightAuditReport()
            },
            managerialOnly = true
        ),
        HubItem(
            "إعدادات Telegram",
            if (state.telegramConfigured) {
                "مُعدّ ومحفوظ مشفرًا؛ اضغط للتحديث"
            } else {
                "اختياري للمدير: أدخل Bot Token وChat ID"
            },
            Icons.Default.Notifications,
            dartTeal,
            action = { showTelegramSetup = true },
            // بوابة Telegram الموحّدة: admin أو manager فقط.
            telegramManagerOnly = true
        ),
        HubItem("تذكير المتبقي", "تذكير واتساب بالمتأخر للحجوزات النشطة", Icons.Default.Payment, dartBlue, route = "bookings_reminder")
    ) }
    val appItems = remember(colorScheme) { listOf(
        HubItem("المظهر", "الوضع الليلي والألوان", Icons.Default.Palette, dartPurple, action = { showAppSettings = true }),
        HubItem("المساعد الذكي", "Cloudflare AI - تحكم ذكي بالبيانات", Icons.Default.SmartToy, dartAmber, route = "ai_chat"),
        HubItem("معلومات التطبيق", "الإصدار ومعلومات المطور", Icons.Default.Info, dartGrey, action = { showAbout = true })
    ) }

    // بوابات البطاقات: المدير فقط للنسخ الشامل/المحلي/الصيانة/
    // المستخدمين، ووحدة كل بطاقة لغيرها — فلا يرى صاحب settings.view
    // بطاقة تنتهي برفض، ولا يصل النسخ الشامل من هنا أصلاً.
    val currentUser = rememberCurrentUser()
    fun visibleItems(items: List<HubItem>): List<HubItem> = items.filter { item ->
        (!item.adminOnly || currentUser?.isAdmin == true) &&
            (!item.telegramManagerOnly ||
                currentUser?.canManageTelegramConfig == true) &&
            (!item.managerialOnly || currentUser?.canManageRecords == true) &&
            (item.module == null ||
                currentUser?.canAccessModule(item.module) == true ||
                // إدارة الضيوف تصلها صلاحية الخصم/الزيادة نفسها
                // (مدير كامل/صاحب مفتاح) ولو بلا وحدة حجوزات.
                (item.route == "guests" &&
                    currentUser?.canReachGuestManagement == true))
    }
    val visibleDataItems = visibleItems(dataItems)
    val visibleSyncItems = visibleItems(syncItems)
    val visibleMaintenanceItems = visibleItems(maintenanceItems)
    val visibleWhatsappItems = visibleItems(whatsappItems)
    val visibleAppItems = visibleItems(appItems)

    // معالج نقر واحد محفوظ للشبكات الخمس بدل lambda جديدة لكل شبكة،
    // فتبقى معاملات GridCard مستقرة وقابلة للتخطي.
    val onHubItemClick: (HubItem) -> Unit = remember(onNavigate) {
        { item -> item.route?.let(onNavigate) ?: item.action?.invoke() }
    }

    MarinaTheme {
        Scaffold(
            containerColor = AppColors.BackgroundColor,
            snackbarHost = { MarinaSnackbarHost(snackbarHostState) },
            topBar = {
                MarinaTopAppBar(
                    title = { Text("الإعدادات", style = MaterialTheme.typography.titleLarge) },
                    navigationIcon = { SidebarMenuButton() },
                    colors = TopAppBarDefaults.topAppBarColors(
                        containerColor = AppColors.SurfaceColor,
                        titleContentColor = AppColors.TextPrimary
                    ),
                    actions = {
                        // نظير SyncActionButton في AppScaffold (Dart).
                        if (state.isSyncing) {
                            MarinaToolbarActionButton(onClick = {}, enabled = false) {
                                CircularProgressIndicator(
                                    modifier = Modifier.size(20.dp),
                                    strokeWidth = 2.dp
                                )
                            }
                        } else {
                            MarinaToolbarActionButton(
                                onClick = viewModel::syncNow,
                            ) {
                                Icon(
                                    Icons.Default.Sync,
                                    contentDescription = "مزامنة مع Cloudflare",
                                    tint = if (state.isError) AppColors.DangerColor else MaterialTheme.colorScheme.onSurface
                                )
                            }
                        }
                    }
                )
            }
        ) { padding ->
            Column(
                modifier = Modifier
                    .fillMaxSize()
                    .padding(padding)
            ) {
                // ✅ بطاقة الإحصائيات السريعة (Dart _buildQuickStatsCard).
                QuickStatsCard(
                    rooms = state.roomsCount,
                    active = state.activeBookings,
                    employees = state.employeesCount,
                    users = state.usersCount
                )

                Column(
                    modifier = Modifier
                        .fillMaxSize()
                        .verticalScroll(rememberScrollState())
                        .padding(16.dp)
                ) {
                    if (visibleDataItems.isNotEmpty()) {
                        SectionHeader(title = "إدارة البيانات", icon = Icons.Default.ManageAccounts, count = visibleDataItems.size)
                        SettingsGrid(visibleDataItems, onHubItemClick)
                        Spacer(Modifier.height(20.dp))
                    }

                    if (visibleSyncItems.isNotEmpty()) {
                        SectionHeader(
                            title = "المزامنة والنسخ الاحتياطي",
                            icon = Icons.Default.Sync,
                            count = visibleSyncItems.size,
                            subtitle = "Cloudflare · حالة المزامنة · النسخ المحلي"
                        )
                        SettingsGrid(visibleSyncItems, onHubItemClick)
                        Spacer(Modifier.height(20.dp))
                    }

                    if (visibleMaintenanceItems.isNotEmpty()) {
                        SectionHeader(title = "الصيانة", icon = Icons.Default.Build,
                            count = visibleMaintenanceItems.size, subtitle = "تشخيص · معاينة · نسخة أمان · سجل نتائج")
                        SettingsGrid(visibleMaintenanceItems, onHubItemClick)
                        Spacer(Modifier.height(20.dp))
                    }

                    if (visibleWhatsappItems.isNotEmpty()) {
                        SectionHeader(
                            title = "الإشعارات والتقارير",
                            icon = Icons.Default.Notifications,
                            count = visibleWhatsappItems.size,
                            subtitle = "إقفال اليوم · Telegram اختياري · WhatsApp/مشاركة"
                        )
                        SettingsGrid(visibleWhatsappItems, onHubItemClick)
                        Spacer(Modifier.height(20.dp))
                    }

                    if (visibleAppItems.isNotEmpty()) {
                        SectionHeader(
                            title = "التطبيق والخدمات",
                            icon = Icons.Default.Apps,
                            count = visibleAppItems.size,
                            subtitle = "المظهر · المساعد الذكي · الأخطاء · Remote Config"
                        )
                        SettingsGrid(visibleAppItems, onHubItemClick)
                    }
                }
            }
        }
    }

    // ─── حوار إقفال اليوم: تقرير حقيقي من البيانات المحلية ───
    if (showNightAudit) {
        Dialog(onDismissRequest = { showNightAudit = false }) {
            Surface(
                shape = RoundedCornerShape(MarinaCardVariant.Section.cornerRadiusDp.dp),
                color = AppColors.SurfaceColor,
                contentColor = AppColors.TextPrimary,
                modifier = Modifier.fillMaxWidth()
            ) {
                Column(
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(20.dp)
                ) {
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        Icon(
                            Icons.Default.NightlightRound,
                            contentDescription = null,
                            tint = DartColors.indigo
                        )
                        Spacer(Modifier.width(8.dp))
                        Text(
                            "تقرير إقفال اليوم",
                            style = MaterialTheme.typography.titleLarge,
                            color = AppColors.TextPrimary
                        )
                    }
                    Spacer(Modifier.height(8.dp))
                    Text(
                        "يُبنى من بيانات الجهاز المحلية باليوم الفندقي، دون " +
                            "كتابة أو مزامنة قسرية؛ يعمل أوفلاين.",
                        style = MaterialTheme.typography.bodySmall,
                        color = AppColors.TextSecondary
                    )
                    Spacer(Modifier.height(12.dp))
                    when {
                        state.isBuildingNightAudit -> {
                            Row(verticalAlignment = Alignment.CenterVertically) {
                                CircularProgressIndicator(modifier = Modifier.size(20.dp))
                                Spacer(Modifier.width(8.dp))
                                Text("جارٍ تجميع بيانات اليوم...", color = AppColors.TextPrimary)
                            }
                        }
                        state.nightAuditReport != null -> {
                            SelectionContainer {
                                Text(
                                    text = state.nightAuditReport.orEmpty(),
                                    style = MaterialTheme.typography.bodySmall,
                                    color = AppColors.TextPrimary,
                                    modifier = Modifier
                                        .fillMaxWidth()
                                        .heightIn(max = 420.dp)
                                        .verticalScroll(rememberScrollState())
                                )
                            }
                        }
                        else -> {
                            Text(
                                "لم يُبنَ التقرير بعد.",
                                color = AppColors.TextPrimary
                            )
                        }
                    }
                    Spacer(Modifier.height(16.dp))
                    // الإرسال يستعمل الإعداد المجلوب تلقائيًا، أما
                    // فتح حقول الإعداد فللمدير فقط؛ غير المدير لا
                    // يرى زر إعداد ولا حوارًا عند غياب الإعداد.
                    if (state.telegramConfigured ||
                        currentUser?.canManageTelegramConfig == true
                    ) {
                        Button(
                            onClick = {
                                if (state.telegramConfigured) {
                                    viewModel.sendNightAuditToTelegram()
                                } else {
                                    showTelegramSetup = true
                                }
                            },
                            enabled = state.nightAuditReport != null &&
                                !state.isBuildingNightAudit &&
                                !state.isSendingTelegram,
                            modifier = Modifier.fillMaxWidth()
                        ) {
                            Text(
                                when {
                                    state.isSendingTelegram ->
                                        "جارٍ الإرسال إلى Telegram..."
                                    state.telegramConfigured ->
                                        "إرسال إلى Telegram"
                                    else -> "إعداد Telegram للإرسال"
                                }
                            )
                        }
                        Spacer(Modifier.height(8.dp))
                    }
                    OutlinedButton(
                        onClick = {
                            state.nightAuditReport?.let { report ->
                                PdfExporter.openWhatsAppText(
                                    context,
                                    "9677734587456",
                                    report
                                )
                            }
                        },
                        enabled = state.nightAuditReport != null &&
                            !state.isBuildingNightAudit,
                        modifier = Modifier.fillMaxWidth()
                    ) { Text("إرسال عبر WhatsApp") }
                    Spacer(Modifier.height(8.dp))
                    OutlinedButton(
                        onClick = {
                            state.nightAuditReport?.let { report ->
                                PdfExporter.shareText(
                                    context,
                                    report,
                                    "تقرير إقفال اليوم"
                                )
                            }
                        },
                        enabled = state.nightAuditReport != null &&
                            !state.isBuildingNightAudit,
                        modifier = Modifier.fillMaxWidth()
                    ) { Text("مشاركة التقرير") }
                    Row(
                        modifier = Modifier.fillMaxWidth(),
                        horizontalArrangement = Arrangement.SpaceBetween,
                        verticalAlignment = Alignment.CenterVertically
                    ) {
                        // الحذف admin/manager فقط مطابقة لعقد
                        // DELETE الخادمي؛ الموظف/المشرف لا يريانه.
                        if (state.telegramConfigured &&
                            currentUser?.canManageTelegramConfig == true
                        ) {
                            TextButton(onClick = viewModel::clearTelegramSettings) {
                                Text("حذف إعدادات Telegram")
                            }
                        } else {
                            Spacer(Modifier.width(1.dp))
                        }
                        TextButton(onClick = { showNightAudit = false }) {
                            Text("إغلاق")
                        }
                    }
                }
            }
        }
    }

    if (showTelegramSetup &&
        currentUser?.canManageTelegramConfig == true
    ) {
        TelegramSetupDialog(
            title = "إعدادات Telegram",
            description = "أدخل Bot Token وChat ID لإرسال تقرير إقفال اليوم. " +
                "الحقول فارغة دائمًا ولا تُعرض القيم المحفوظة؛ الحفظ يستبدل " +
                "الإعداد الحالي مشفرًا على هذا الجهاز ويرفعه للخادم المحمي " +
                "ليصل بقية الأجهزة تلقائيًا.",
            saveLabel = "حفظ Telegram",
            skipLabel = "إغلاق",
            onSave = { token, chatId ->
                val error = viewModel.saveTelegramSettings(token, chatId)
                if (error == null) showTelegramSetup = false
                error
            },
            onSkip = { showTelegramSetup = false }
        )
    }

    // ─── حوار إعدادات التطبيق (Dart _showAppSettingsDialog) ───
    if (showAppSettings) {
        val isDark by ThemePrefs.isDark.collectAsStateWithLifecycle()
        AlertDialog(
            onDismissRequest = { showAppSettings = false },
            title = { Text("إعدادات التطبيق") },
            text = {
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    verticalAlignment = Alignment.CenterVertically
                ) {
                    Icon(Icons.Default.DarkMode, contentDescription = null)
                    Spacer(Modifier.width(12.dp))
                    Text("المظهر الداكن", fontSize = 15.sp, modifier = Modifier.weight(1f))
                    Switch(
                        checked = isDark,
                        onCheckedChange = { viewModel.setDarkMode(context, it) }
                    )
                }
            },
            confirmButton = {
                TextButton(onClick = { showAppSettings = false }) { Text("إغلاق") }
            },
            shape = RoundedCornerShape(MarinaCardVariant.Section.cornerRadiusDp.dp),
            containerColor = AppColors.SurfaceColor,
            titleContentColor = AppColors.TextPrimary,
            textContentColor = AppColors.TextPrimary
        )
    }

    // ─── حوار معلومات التطبيق (Dart _showAboutDialog) ───
    if (showAbout) {
        AlertDialog(
            onDismissRequest = { showAbout = false },
            title = { Text("تطبيق إدارة فندق مارينا") },
            text = {
                Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
                    Text("الإصدار: ${BuildConfig.VERSION_NAME}", fontSize = 13.sp)
                    Text("تطبيق شامل لإدارة العمليات الفندقية", fontSize = 13.sp)
                    Text("تصميم Eng: Nassar Alshabi", style = MaterialTheme.typography.bodySmall, lineHeight = 16.sp, color = AppColors.TextSecondary)
                    Text("Phone: +967 734587456", style = MaterialTheme.typography.bodySmall, lineHeight = 16.sp, color = AppColors.TextSecondary)
                    Text("© 2026 Marina Hotel", fontSize = 11.sp, color = AppColors.TextSecondary)
                }
            },
            confirmButton = {
                TextButton(onClick = { showAbout = false }) { Text("إغلاق") }
            },
            shape = RoundedCornerShape(MarinaCardVariant.Section.cornerRadiusDp.dp),
            containerColor = AppColors.SurfaceColor,
            titleContentColor = AppColors.TextPrimary,
            textContentColor = AppColors.TextPrimary
        )
    }
}

// ═══════════════ مكونات مطابقة لعناصر Dart ═══════════════

/**
 * Section/icon accents, theme-aware: every value keeps >=4.5:1 as text on
 * the surface in BOTH themes (the old fixed Flutter palette failed one
 * theme or the other for every hue). Scheme roles cover most sections;
 * purple/brown/teal keep their identity via a light/dark pair each.
 */
private object DartColors {
    val blue: Color
        @Composable get() = MaterialTheme.colorScheme.primary
    val green: Color
        @Composable get() = MaterialTheme.colorScheme.tertiary
    val purple: Color
        @Composable get() = if (MaterialTheme.colorScheme.background.luminance() > 0.5f) {
            MarinaPalette.Violet // 5.66:1 on white
        } else MarinaPalette.SectionPurpleOnDark
    val indigo: Color
        @Composable get() = MaterialTheme.colorScheme.onPrimaryContainer
    val brown: Color
        @Composable get() = if (MaterialTheme.colorScheme.background.luminance() > 0.5f) {
            MarinaPalette.Walnut // 6.43:1 on white
        } else MarinaPalette.SectionBrownOnDark
    val teal: Color
        @Composable get() = if (MaterialTheme.colorScheme.background.luminance() > 0.5f) {
            MarinaPalette.SectionTeal
        } else MarinaPalette.SectionTealOnDark
    val amber700: Color
        @Composable get() = AppColors.WarningColor
    val grey: Color
        @Composable get() = MaterialTheme.colorScheme.onSurfaceVariant
}

/** عنصر شبكة الإعدادات — نظير _SettingsItem في Dart. */
@Immutable
private data class HubItem(
    val title: String,
    val subtitle: String,
    val icon: ImageVector,
    val color: Color,
    val route: String? = null,
    val action: (() -> Unit)? = null,
    /** وحدة الصلاحيات اللازمة لظهور البطاقة (null = كل من دخل الإعدادات). */
    val module: String? = null,
    /** بطاقة مدير فقط (نسخ شامل/محلي/صيانة/مستخدمون) — لا تظهر لغيره. */
    val adminOnly: Boolean = false,
    /** بطاقة أدوار إدارية فقط (تقرير مالي) — لا تظهر لموظف عادي. */
    val managerialOnly: Boolean = false,
    /** بطاقة إعداد Telegram: admin/manager فقط (بوابة موحّدة). */
    val telegramManagerOnly: Boolean = false
)

/**
 * إحصائيات سريعة — صف بطاقات MarinaStatCard الموحدة (نفس بطاقات
 * بقية الشاشات) بدل أعمدة مرسومة يدوياً داخل بطاقة قسم.
 */
@Composable
private fun QuickStatsCard(
    rooms: Int,
    active: Int,
    employees: Int,
    users: Int,
    modifier: Modifier = Modifier
) {
    Column(
        modifier = modifier
            .fillMaxWidth()
            .padding(horizontal = 16.dp, vertical = 8.dp)
    ) {
        Row(verticalAlignment = Alignment.CenterVertically) {
            Icon(Icons.Default.Dashboard, contentDescription = null, tint = DartColors.blue, modifier = Modifier.size(18.dp))
            Spacer(Modifier.width(6.dp))
            Text(
                "إحصائيات سريعة",
                style = MaterialTheme.typography.titleSmall,
                fontWeight = FontWeight.Bold,
                color = AppColors.TextPrimary
            )
        }
        Spacer(Modifier.height(8.dp))
        Row(
            modifier = Modifier.fillMaxWidth(),
            horizontalArrangement = Arrangement.spacedBy(8.dp)
        ) {
            MarinaStatCard("الغرف", "$rooms", Modifier.weight(1f), MarinaTone.Primary, Icons.Default.Hotel)
            MarinaStatCard("النشطة", "$active", Modifier.weight(1f), MarinaTone.Success, Icons.AutoMirrored.Filled.Assignment)
            MarinaStatCard("الموظفين", "$employees", Modifier.weight(1f), MarinaTone.Warning, Icons.Default.People)
            MarinaStatCard("المستخدمين", "$users", Modifier.weight(1f), MarinaTone.Neutral, Icons.Default.AdminPanelSettings)
        }
    }
}

/**
 * رأس قسم — MarinaSectionHeader الموحد (عنوان/فرعي بألوان النص
 * الأساسية: بيضاء ناصعة ليلاً) مع أيقونة القسم وشارة العدّاد.
 */
@Composable
private fun SectionHeader(title: String, icon: ImageVector, count: Int, subtitle: String? = null) {
    Row(
        modifier = Modifier.padding(bottom = 8.dp),
        verticalAlignment = Alignment.CenterVertically
    ) {
        Icon(icon, contentDescription = null, tint = DartColors.blue, modifier = Modifier.size(22.dp))
        Spacer(Modifier.width(8.dp))
        MarinaSectionHeader(
            title = title,
            subtitle = subtitle,
            modifier = Modifier.weight(1f),
            action = { MarinaStatusChip(text = "$count", tone = MarinaTone.Primary) }
        )
    }
}

/** شبكة 3 أعمدة — نظير _buildSettingsGrid: بطاقات 130dp ارتفاعاً. */
@Composable
private fun SettingsGrid(items: List<HubItem>, onClick: (HubItem) -> Unit) {
    Column(verticalArrangement = Arrangement.spacedBy(12.dp)) {
        items.chunked(3).forEach { rowItems ->
            Row(horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                rowItems.forEach { item ->
                    GridCard(item, onClick, Modifier.weight(1f))
                }
                // تعبئة الصف غير المكتمل للحفاظ على عرض الأعمدة.
                repeat(3 - rowItems.size) { Spacer(modifier = Modifier.weight(1f)) }
            }
        }
    }
}

/** بطاقة عنصر شبكة — MarinaCard + أيقونة داخل حاوية ملوّنة ناعمة. */
@Composable
private fun GridCard(item: HubItem, onClick: (HubItem) -> Unit, modifier: Modifier = Modifier) {
    MarinaCard(
        variant = MarinaCardVariant.List,
        onClick = { onClick(item) },
        modifier = modifier
            .height(130.dp * maxOf(1f, LocalDensity.current.fontScale))
    ) {
        Column(
            modifier = Modifier
                .fillMaxSize()
                .padding(12.dp),
            horizontalAlignment = Alignment.CenterHorizontally,
            verticalArrangement = Arrangement.Center
        ) {
            Box(
                modifier = Modifier
                    .size(40.dp)
                    .clip(CircleShape)
                    .background(item.color.copy(alpha = 0.12f)),
                contentAlignment = Alignment.Center
            ) {
                Icon(item.icon, contentDescription = null, tint = item.color, modifier = Modifier.size(20.dp))
            }
            Spacer(Modifier.height(8.dp))
            Text(
                item.title,
                // Owner 2026-12-22: smaller section-button texts.
                style = MaterialTheme.typography.titleSmall,
                fontSize = 12.sp,
                lineHeight = 16.sp,
                fontWeight = FontWeight.Bold,
                color = AppColors.TextPrimary,
                textAlign = TextAlign.Center,
                maxLines = 2,
                overflow = TextOverflow.Ellipsis
            )
            Spacer(Modifier.height(4.dp))
            Text(
                item.subtitle,
                style = MaterialTheme.typography.bodySmall,
                fontSize = 11.sp,
                lineHeight = 15.sp,
                color = AppColors.TextSecondary,
                textAlign = TextAlign.Center,
                maxLines = 2,
                overflow = TextOverflow.Ellipsis
            )
        }
    }
}
