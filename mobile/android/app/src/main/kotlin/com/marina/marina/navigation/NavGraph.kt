package com.marina.marina.navigation

import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.compose.runtime.getValue
import androidx.navigation.compose.currentBackStackEntryAsState
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import androidx.navigation.NavGraphBuilder
import androidx.navigation.NavHostController
import androidx.navigation.NavType
import androidx.navigation.compose.NavHost
import androidx.navigation.compose.composable
import androidx.navigation.navArgument
import com.marina.marina.components.AdminScaffold
import com.marina.marina.components.SidebarDestinations
import com.marina.marina.components.deniedBackTarget
import com.marina.marina.components.initialRouteFor
import com.marina.marina.domain.model.AuthUser
import com.marina.marina.presentation.aichat.AIChatScreen
import com.marina.marina.presentation.blacklist.BlacklistScreen
import com.marina.marina.presentation.debts.CreateDebtFromBookingScreen
import com.marina.marina.presentation.employees.SalaryEntitlementsScreen
import com.marina.marina.presentation.auth.CloudflareLoginScreen
import com.marina.marina.presentation.payments.BookingCheckoutScreen
import com.marina.marina.presentation.payments.PaymentHistoryScreen
import com.marina.marina.presentation.auth.AuthViewModel
import com.marina.marina.presentation.bookings.BookingEditScreen
import com.marina.marina.presentation.bookings.BookingsListScreen
import com.marina.marina.presentation.dashboard.DashboardScreen
import com.marina.marina.presentation.debts.DebtsListScreen
import com.marina.marina.presentation.employees.EmployeesListScreen
import com.marina.marina.presentation.expenses.ExpensesListScreen
import com.marina.marina.presentation.finance.FinanceScreen
import com.marina.marina.presentation.guests.GuestsScreen
import com.marina.marina.presentation.information.InformationScreen
import com.marina.marina.presentation.inventory.InventoryScreen
import com.marina.marina.presentation.login.LoginScreen
import com.marina.marina.presentation.notes.NotesScreen
import com.marina.marina.presentation.payments.BookingPaymentScreen
import com.marina.marina.presentation.payments.PaymentsMainScreen
import com.marina.marina.presentation.reports.DebtsReportScreen
import com.marina.marina.presentation.reports.ExpensesReportScreen
import com.marina.marina.presentation.reports.GuestDetailReportScreen
import com.marina.marina.presentation.reports.IncomeExpenseReportScreen
import com.marina.marina.presentation.reports.InventoryReportScreen
import com.marina.marina.presentation.reports.PaymentsReportScreen
import com.marina.marina.presentation.reports.ReportsScreen
import com.marina.marina.presentation.reports.SalaryWithdrawalsReportScreen
import com.marina.marina.presentation.search.GlobalSearchScreen
import com.marina.marina.presentation.rooms.RoomsListScreen
import com.marina.marina.presentation.settings.BookingsReminderScreen
import com.marina.marina.presentation.settings.CloudflareSyncSettingsScreen
import com.marina.marina.presentation.settings.MaintenanceScreen
import com.marina.marina.presentation.settings.SettingsCustomListsScreen
import com.marina.marina.presentation.settings.SettingsScreen
import com.marina.marina.presentation.settings.SettingsUsersScreen
import com.marina.marina.presentation.settings.SyncHealthScreen
import com.marina.marina.presentation.settings.SyncDiagnosticsScreen
import com.marina.marina.presentation.settings.ConflictResolutionScreen
import com.marina.marina.presentation.settings.backup.LocalBackupScreen
import com.marina.marina.presentation.settings.backup.ComprehensiveBackupScreen
import com.marina.marina.ui.theme.AppColors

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

/**
 * حسم تنقل جانبي من مسارات المكدس الحالية (من الجذر إلى القمة):
 *
 *  - الجذر (anchor) هو لوحة التحكم إن وُجدت، وإلا أول مدخل في
 *    المكدس (مستخدم بلا صلاحية لوحة يبدأ من أول قسم مسموح) — فلا
 *    `popUpTo` لوجهة غائبة ولا رجوع لشاشة محجوبة.
 *  - وجهة موجودة في المكدس يُرجع إليها بـ`popBackStack` فتزول
 *    الشاشات الفرعية فوقها (إعدادات←موظفون ثم «الإعدادات» تهبط
 *    الإعدادات نفسها) دون نسخة ثانية.
 *  - لا `saveState`/`restoreState`: حفظ المكدس المزال كان يعيد
 *    إحياء الشاشة الفرعية فوق قسمها عند اختيار القسم لاحقاً
 *    (إعدادات←موظفون←لوحة←إعدادات تهبط الموظفين لا الإعدادات).
 */
internal fun topLevelNavAction(
    backStackRoutes: List<String>,
    targetRoute: String
): TopLevelNavAction {
    if (backStackRoutes.lastOrNull() == targetRoute &&
        backStackRoutes.count { it == targetRoute } == 1
    ) {
        return TopLevelNavAction.NoOp
    }
    if (targetRoute in backStackRoutes && backStackRoutes.lastOrNull() != targetRoute) {
        return TopLevelNavAction.PopTo(targetRoute)
    }
    val anchor = when {
        Screen.Dashboard.route in backStackRoutes -> Screen.Dashboard.route
        else -> backStackRoutes.firstOrNull()
    }
    // نسختان من الجذر نفسه في مكدس مستعاد قديم: popUpTo الجذر لا
    // يزيل النسخة العليا، فالمسح الكامل وحده يعيد نسخة وحيدة.
    if (targetRoute == anchor && backStackRoutes.count { it == targetRoute } > 1) {
        return TopLevelNavAction.Navigate(targetRoute, null, clearStack = true)
    }
    return TopLevelNavAction.Navigate(targetRoute, anchor)
}

/**
 * تنقل من بطاقة/مركز (لوحة، إعدادات): وجهة جانبية عليا تمر بمنطق
 * الأقسام فلا تتكدس فوق مركزها ولا تعود إليه بالرجوع، وشاشة
 * فرعية تُدفع عادياً فيرجع منها لمركزها.
 */
private fun NavHostController.navigateFromHub(route: String) {
    if (SidebarDestinations.any { it.route == route }) {
        navigateTopLevel(route)
    } else {
        navigate(route)
    }
}

/** تنفيذ [topLevelNavAction] على المتحكم — كل مداخل الأقسام العليا تمر هنا. */
internal fun NavHostController.navigateTopLevel(route: String) {
    val routes = currentBackStack.value.mapNotNull { it.destination.route }
    when (val action = topLevelNavAction(routes, route)) {
        TopLevelNavAction.NoOp -> Unit
        is TopLevelNavAction.PopTo -> popBackStack(action.route, false)
        is TopLevelNavAction.Navigate -> navigate(action.route) {
            if (action.clearStack) {
                popUpTo(0) { inclusive = true }
            } else {
                action.popUpToAnchor?.let { anchor -> popUpTo(anchor) }
            }
            launchSingleTop = true
        }
    }
}

/**
 * Registers a top-level destination wrapped in [AdminScaffold] so it gets
 * the side navigation (permanent on wide screens, drawer on phones).
 * Selecting another module switches it without piling up the back stack.
 */
private fun NavGraphBuilder.adminScreen(
    navController: NavHostController,
    authViewModel: AuthViewModel,
    route: String,
    module: String? = null,
    adminOnly: Boolean = false,
    allowPriceAdjustmentHolder: Boolean = false,
    deniedMessage: String = "هذه الشاشة غير متاحة لحسابك — راجع مدير النظام",
    content: @Composable () -> Unit
) {
    composable(route) { entry ->
        val authState by authViewModel.authState.collectAsStateWithLifecycle()
        AdminScaffold(
            currentRoute = entry.destination.route,
            currentUser = authState.currentUser,
            onRouteSelected = { target -> navController.navigateTopLevel(target) },
            onLogout = {
                authViewModel.logout()
                navController.navigate(Screen.Login.route) {
                    popUpTo(0) { inclusive = true }
                }
            }
        ) {
            // بوابة المسار بوحدة الصلاحيات كما Dart: إخفاء المدخل
            // الجانبي وحده لا يكفي، فالمسار المباشر/المحفوظ يُحجب هنا،
            // وإلغاء الصلاحية أثناء الاستخدام يبدّل المحتوى فوراً.
            if (routeAllowed(
                    authState.currentUser, module, adminOnly,
                    allowPriceAdjustmentHolder = allowPriceAdjustmentHolder
                )
            ) {
                content()
            } else {
                PermissionDenied(deniedMessage) {
                    deniedBack(navController, authState.currentUser)
                }
            }
        }
    }
}

/** هل يملك المستخدم دخول مسار بوحدته (أو المدير فقط)؟ غياب الجلسة = لا. */
private fun routeAllowed(
    user: AuthUser?,
    module: String?,
    adminOnly: Boolean,
    managerialOnly: Boolean = false,
    allowPriceAdjustmentHolder: Boolean = false
): Boolean = when {
    adminOnly -> user?.isAdmin == true
    // إعدادات المزامنة تحوّل الخادم وترسل اعتمادات: مدير/مشرف/مدير
    // نظام فقط — أي مفتاح settings.* وحده لا يكفي (بند 17).
    managerialOnly -> user?.canManageRecords == true
    // إدارة الضيوف: صلاحية الخصم/الزيادة (مدير كامل/مفتاح صريح)
    // تفتح المسار لقسم تعديلات السعر ولو بلا وحدة حجوزات.
    allowPriceAdjustmentHolder -> user?.canReachGuestManagement == true
    module != null -> user?.canAccessModule(module) == true
    else -> user != null
}

/**
 * رجوع من شاشة محجوبة/جذرية: خطوة للخلف إن وُجدت، وإلا أول وجهة
 * جانبية مسموحة غير الحالية جذراً جديداً، وإلا البقاء (لا دورة
 * دخول تلقائي ولا إعادة فتح الشاشة نفسها — [deniedBackTarget]).
 */
private fun deniedBack(navController: NavHostController, user: AuthUser?) {
    if (navController.popBackStack()) return
    val target = deniedBackTarget(user, navController.currentDestination?.route)
        ?: return
    navController.navigate(target) {
        popUpTo(0) { inclusive = true }
        launchSingleTop = true
    }
}

/**
 * بوابة صلاحية على مستوى المسار: شاشة «غير متاح» بنص أبيض ناصع في
 * الوضع الليلي ([AppColors.TextPrimary]) وزر رجوع — تُستخدم للإعدادات
 * وعائلتها (صلاحية `settings`) ولأقسام المدير فقط القائمة.
 */
@Composable
private fun PermissionDenied(message: String, onBack: () -> Unit) {
    Column(modifier = Modifier.padding(16.dp)) {
        Text(message, color = AppColors.TextPrimary)
        TextButton(onClick = onBack) {
            Text("رجوع", color = AppColors.TextPrimary)
        }
    }
}

/**
 * بوابة مسار فرعي (بلا هيكل جانبي) بوحدة صلاحيات أو للمدير فقط —
 * النسخ الشامل وتوكن D1 والرفع المباشر واعتمادات خدمة المزامنة
 * للمدير فقط، فلا يفتحها أي مفتاح `settings.*` وحده.
 */
@Composable
private fun ModuleGatedScreen(
    authViewModel: AuthViewModel,
    navController: NavHostController,
    module: String? = null,
    adminOnly: Boolean = false,
    managerialOnly: Boolean = false,
    deniedMessage: String = "هذه الشاشة غير متاحة لحسابك — راجع مدير النظام",
    content: @Composable () -> Unit
) {
    val authState by authViewModel.authState.collectAsStateWithLifecycle()
    if (routeAllowed(authState.currentUser, module, adminOnly, managerialOnly)) {
        content()
    } else {
        PermissionDenied(deniedMessage) {
            deniedBack(navController, authState.currentUser)
        }
    }
}

@Composable
private fun SettingsGatedScreen(
    authViewModel: AuthViewModel,
    navController: NavHostController,
    content: @Composable () -> Unit
) = ModuleGatedScreen(
    authViewModel, navController, module = "settings",
    deniedMessage = "الإعدادات غير متاحة لحسابك — راجع مدير النظام",
    content = content
)

@Composable
fun MarinaNavGraph(
    navController: NavHostController,
    authViewModel: AuthViewModel,
    startDestination: String = Screen.Login.route
) {
    // إلغاء الجلسة/تعطيل الحساب أثناء الاستخدام: أي مسار غير الدخول
    // يُعاد توجيهه للدخول فوراً ويمسح المكدس، فلا تبقى شاشة عاملة
    // بجلسة ميتة. الخروج اليدوي يمر من هنا أيضاً بلا ضرر (المسار
    // يصبح الدخول فلا يتكرر التوجيه).
    val authState by authViewModel.authState.collectAsStateWithLifecycle()
    val currentEntry by navController.currentBackStackEntryAsState()
    val currentRoute = currentEntry?.destination?.route
    LaunchedEffect(authState.isAuthenticated, authState.isRestoring, currentRoute) {
        if (!authState.isRestoring && !authState.isAuthenticated &&
            currentRoute != null && currentRoute != Screen.Login.route
        ) {
            navController.navigate(Screen.Login.route) {
                popUpTo(0) { inclusive = true }
                launchSingleTop = true
            }
        }
    }

    NavHost(
        navController = navController,
        startDestination = startDestination
    ) {
        composable(Screen.Login.route) {
            LoginScreen(
                viewModel = authViewModel,
                onLoginSuccess = {
                    // أول قسم مسموح جذراً (اللوحة لمن يملكها) فلا
                    // يرجع مستخدم بلا صلاحية لوحة إليها محجوبة.
                    navController.navigate(
                        initialRouteFor(authViewModel.authState.value.currentUser)
                    ) {
                        popUpTo(Screen.Login.route) { inclusive = true }
                        launchSingleTop = true
                    }
                }
            )
        }

        adminScreen(navController, authViewModel, Screen.Dashboard.route, module = "dashboard") {
            DashboardScreen(
                onNavigate = { route -> navController.navigateFromHub(route) }
            )
        }

        adminScreen(navController, authViewModel, Screen.Rooms.route, module = "rooms") {
            RoomsListScreen(
                onNewBooking = { roomNumber ->
                    // Dart rooms_dashboard l.159-202 — an available room opens
                    // the booking editor with the room pre-selected.
                    navController.navigate(Screen.BookingEdit.createRoute(0L, roomNumber))
                },
                onOpenBookingPayment = { bookingId ->
                    navController.navigate(Screen.BookingPayment.createRoute(bookingId))
                }
            )
        }

        adminScreen(navController, authViewModel, Screen.Bookings.route, module = "bookings") {
            BookingsListScreen(
                onBookingClick = { bookingId ->
                    navController.navigate(Screen.BookingPayment.createRoute(bookingId))
                },
                onAddBooking = {
                    navController.navigate(Screen.BookingEdit.createRoute(0L))
                },
                onEditBooking = { bookingId ->
                    navController.navigate(Screen.BookingEdit.createRoute(bookingId))
                },
                onOpenPayments = { navController.navigateTopLevel(Screen.Payments.route) }
            )
        }

        composable(
            route = Screen.BookingEdit.route,
            arguments = listOf(
                navArgument(Screen.BookingEdit.ARG_BOOKING_ID) {
                    type = NavType.LongType
                    defaultValue = 0L
                },
                navArgument(Screen.BookingEdit.ARG_ROOM_NUMBER) {
                    type = NavType.StringType
                    defaultValue = ""
                }
            )
        ) {
            ModuleGatedScreen(authViewModel, navController, module = "bookings") {
                BookingEditScreen(
                    onBack = { navController.popBackStack() },
                    onSaved = { navController.popBackStack() }
                )
            }
        }

        composable(
            route = Screen.BookingPayment.route,
            arguments = listOf(navArgument(Screen.BookingPayment.ARG_BOOKING_ID) {
                type = NavType.LongType
            })
        ) { entry ->
            // بوابات المدفوعات من جلسة المستخدم الفعلية (لا قيم ثابتة):
            // الخصم بمفتاح payments.discount أو المدير، الإلغاء بمفتاح
            // payments.void أو الدور الإداري، والإضافة بـ payments.create،
            // والمغادرة بـ bookings.checkout/bookings.update، وإنشاء الدين
            // بـ debts.create. غياب الجلسة = إغلاق آمن (كان isAdmin true).
            val authState by authViewModel.authState.collectAsStateWithLifecycle()
            val paymentUser = authState.currentUser
            if (paymentUser?.canAccessModule("payments") != true &&
                paymentUser?.canAccessModule("bookings") != true
            ) {
                PermissionDenied("المدفوعات غير متاحة لحسابك — راجع مدير النظام") {
                    deniedBack(navController, paymentUser)
                }
                return@composable
            }
            BookingPaymentScreen(
                onBack = { navController.popBackStack() },
                onOpenPaymentHistory = {
                    val bookingId = entry.arguments?.getLong(Screen.BookingPayment.ARG_BOOKING_ID) ?: 0L
                    navController.navigate(Screen.PaymentHistory.createRoute(bookingId))
                },
                // قسم عليا لا يُكدَّس فوق شاشة دفع فرعية: الرجوع
                // من الديون للوحة لا لحلقة دفع↔ديون.
                onOpenDebts = { navController.navigateTopLevel(Screen.Debts.route) },
                isAdmin = authState.currentUser?.isAdmin ?: false,
                canVoidPayments = authState.currentUser?.canVoidPayments ?: false,
                canDiscountPayments = authState.currentUser?.canDiscountPayments ?: false,
                canViewPriceAdjustments = authState.currentUser?.canViewPriceAdjustments ?: false,
                canCreatePayment = authState.currentUser?.canPerform("payments", "create") ?: false,
                canCheckoutBookings = authState.currentUser?.canCheckoutBookings ?: false,
                canCreateDebt = authState.currentUser?.canPerform("debts", "create") ?: false
            )
        }

        adminScreen(navController, authViewModel, Screen.Payments.route, module = "payments") {
            PaymentsMainScreen(
                onOpenBookingCheckout = { bookingId ->
                    navController.navigate(Screen.BookingCheckout.createRoute(bookingId))
                }
            )
        }

        adminScreen(navController, authViewModel, Screen.Debts.route, module = "debts") {
            DebtsListScreen(
                // Dart debts_list l.750-791 — the quick-add "from booking" entry.
                onCreateFromBooking = {
                    navController.navigate(Screen.CreateDebt.createRoute(0L))
                }
            )
        }

        // الموظفون بوحدة employees (مدخل جانبي مشروط أو بطاقة
        // الإعدادات لمن يملك الوحدتين) — لا دخول بمفتاح settings وحده.
        adminScreen(navController, authViewModel, Screen.Employees.route, module = "employees") {
            EmployeesListScreen()
        }

        adminScreen(navController, authViewModel, Screen.Expenses.route, module = "expenses") {
            ExpensesListScreen()
        }

        adminScreen(navController, authViewModel, Screen.Notes.route, module = "notes") {
            NotesScreen()
        }

        // الدخول إلى الإعدادات بصلاحية settings (أو المدير/all) —
        // المدخل مخفي في الجانبية لغيرهم، وبوابة المسار في adminScreen.
        adminScreen(navController, authViewModel, Screen.Settings.route, module = "settings") {
            SettingsScreen(
                onNavigate = { route -> navController.navigateFromHub(route) }
            )
        }

        // المستخدمون والصلاحيات — الشاشة نفسها تفرض بوابة المدير فقط
        // (بطاقة الحالي + «هذه الصفحة مخصصة للمسؤول فقط» لغير المدير).
        adminScreen(navController, authViewModel, Screen.SettingsUsers.route, adminOnly = true,
            deniedMessage = "المستخدمون والصلاحيات للمدير فقط") {
            SettingsUsersScreen(onBack = { deniedBack(navController, authState.currentUser) })
        }

        adminScreen(navController, authViewModel, Screen.Maintenance.route, adminOnly = true,
            deniedMessage = "قسم الصيانة متاح لمدير النظام فقط") {
            MaintenanceScreen(
                onBack = { deniedBack(navController, authState.currentUser) },
                onOpenSyncHealth = { navController.navigate(Screen.SyncHealth.route) },
                onOpenDiagnostics = { navController.navigate(Screen.SyncDiagnostics.route) },
                onOpenConflicts = { navController.navigate(Screen.ConflictResolution.route) },
                onOpenBackup = { navController.navigate(Screen.LocalBackup.route) }
            )
        }

        adminScreen(navController, authViewModel, Screen.Reports.route, module = "reports") {
            ReportsScreen(
                onOpenReport = { route -> navController.navigate(route) },
                // ✅ زر البحث في ترويسة التقارير — نقطة الدخول الطبيعية للبحث الشامل.
                onOpenSearch = { navController.navigate(Screen.GlobalSearch.route) }
            )
        }

        adminScreen(navController, authViewModel, Screen.GlobalSearch.route) {
            GlobalSearchScreen(onBack = { deniedBack(navController, authState.currentUser) })
        }

        adminScreen(navController, authViewModel, Screen.Finance.route, module = "finance") {
            // No pay button on the finance screen (owner directive
            // 2026-12-13): active bookings are display-only there.
            FinanceScreen()
        }

        // إدارة الضيوف (settings_guests.dart): بيانات حجوزات، فوحدتها
        // bookings وأفعالها bookings.update/delete داخل الشاشة — لا
        // سجل المعلومية. تُفتح من بطاقة الإعدادات.
        adminScreen(
            navController, authViewModel, Screen.Guests.route,
            module = "bookings", allowPriceAdjustmentHolder = true
        ) {
            GuestsScreen(
                onEditBooking = { bookingId ->
                    navController.navigate(Screen.BookingEdit.createRoute(bookingId))
                }
            )
        }

        adminScreen(navController, authViewModel, Screen.Information.route, module = "information") {
            InformationScreen(
                onBack = { deniedBack(navController, authState.currentUser) }
            )
        }

        adminScreen(navController, authViewModel, Screen.Inventory.route, module = "inventory") {
            InventoryScreen()
        }

        adminScreen(navController, authViewModel, Screen.AIChat.route, module = "settings") {
            AIChatScreen()
        }

        adminScreen(navController, authViewModel, Screen.Blacklist.route, module = "settings") {
            BlacklistScreen()
        }

        composable(
            route = Screen.PaymentHistory.route,
            arguments = listOf(navArgument(Screen.PaymentHistory.ARG_BOOKING_ID) {
                type = NavType.LongType
                defaultValue = 0L
            })
        ) { entry ->
            val bookingId = entry.arguments?.getLong(Screen.PaymentHistory.ARG_BOOKING_ID) ?: 0L
            ModuleGatedScreen(authViewModel, navController, module = "payments") {
                PaymentHistoryScreen(
                    bookingId = if (bookingId > 0) bookingId else null,
                    onBack = { navController.popBackStack() }
                )
            }
        }

        composable(Screen.SalaryEntitlements.route) {
            ModuleGatedScreen(authViewModel, navController, module = "employees") {
                SalaryEntitlementsScreen(onBack = { navController.popBackStack() })
            }
        }

        composable(Screen.CloudflareLogin.route) {
            // اعتمادات خدمة المزامنة للمدير فقط — لا يكفي مفتاح settings.
            ModuleGatedScreen(
                authViewModel, navController, adminOnly = true,
                deniedMessage = "اتصال خدمة المزامنة متاح لمدير النظام فقط"
            ) {
                CloudflareLoginScreen(
                    onBack = { navController.popBackStack() }
                )
            }
        }

        // ✅ (2026-09-24) إعدادات المزامنة الموحدة — نظير UnifiedSyncSettingsScreen.
        composable(Screen.CloudflareSyncSettings.route) {
            ModuleGatedScreen(
                authViewModel, navController, managerialOnly = true,
                deniedMessage = "إعدادات المزامنة متاحة للمدير فقط"
            ) {
                CloudflareSyncSettingsScreen(
                    onBack = { navController.popBackStack() },
                    onOpenCloudflareLogin = {
                        navController.navigate(Screen.CloudflareLogin.route)
                    },
                    onOpenDiagnostics = {
                        navController.navigate(Screen.SyncDiagnostics.route)
                    }
                )
            }
        }

        composable(Screen.SyncHealth.route) {
            ModuleGatedScreen(
                authViewModel, navController, managerialOnly = true,
                deniedMessage = "إعدادات المزامنة متاحة للمدير فقط"
            ) {
                SyncHealthScreen(
                    onBack = { navController.popBackStack() },
                    onOpenDiagnostics = { navController.navigate(Screen.SyncDiagnostics.route) },
                    onOpenSettings = { navController.navigate(Screen.CloudflareSyncSettings.route) }
                )
            }
        }

        composable(Screen.SyncDiagnostics.route) {
            ModuleGatedScreen(
                authViewModel, navController, managerialOnly = true,
                deniedMessage = "إعدادات المزامنة متاحة للمدير فقط"
            ) {
                SyncDiagnosticsScreen(onBack = { navController.popBackStack() })
            }
        }

        // معالجة التعارضات تكتب بيانات (اعتماد محلي/خادم) فهي للمدير
        // فقط — لا يكفي مفتاح settings وحده.
        composable(Screen.ConflictResolution.route) {
            ModuleGatedScreen(
                authViewModel, navController, adminOnly = true,
                deniedMessage = "معالجة التعارضات متاحة لمدير النظام فقط"
            ) {
                ConflictResolutionScreen(onBack = { navController.popBackStack() })
            }
        }

        composable(
            route = Screen.BookingCheckout.route,
            arguments = listOf(navArgument(Screen.BookingCheckout.ARG_BOOKING_ID) {
                type = NavType.LongType
                defaultValue = 0L
            })
        ) {
            ModuleGatedScreen(authViewModel, navController, module = "bookings") {
                BookingCheckoutScreen(
                    onBack = { navController.popBackStack() },
                    onCheckedOut = { navController.popBackStack() }
                )
            }
        }

        composable(
            route = Screen.CreateDebt.route,
            arguments = listOf(navArgument(Screen.CreateDebt.ARG_BOOKING_ID) {
                type = NavType.LongType
                defaultValue = 0L
            })
        ) { backStackEntry ->
            ModuleGatedScreen(authViewModel, navController, module = "debts") {
                CreateDebtFromBookingScreen(
                    bookingId = backStackEntry.arguments?.getLong(Screen.CreateDebt.ARG_BOOKING_ID) ?: 0L,
                    onBack = { navController.popBackStack() },
                    onSaved = { navController.popBackStack() }
                )
            }
        }

        // -------------------------------------------------------------------
        // Report sub-screens (Dart reports module — plain depth pages).
        // -------------------------------------------------------------------
        composable(Screen.PaymentsReport.route) {
            ModuleGatedScreen(authViewModel, navController, module = "reports") {
                PaymentsReportScreen(onBack = { navController.popBackStack() })
            }
        }
        composable(Screen.ExpensesReport.route) {
            ModuleGatedScreen(authViewModel, navController, module = "reports") {
                ExpensesReportScreen(onBack = { navController.popBackStack() })
            }
        }
        composable(Screen.IncomeExpenseReport.route) {
            ModuleGatedScreen(authViewModel, navController, module = "reports") {
                IncomeExpenseReportScreen(onBack = { navController.popBackStack() })
            }
        }
        composable(Screen.DebtsReport.route) {
            ModuleGatedScreen(authViewModel, navController, module = "reports") {
                DebtsReportScreen(onBack = { navController.popBackStack() })
            }
        }
        composable(Screen.InventoryReport.route) {
            ModuleGatedScreen(authViewModel, navController, module = "reports") {
                InventoryReportScreen(onBack = { navController.popBackStack() })
            }
        }
        composable(Screen.SalaryReport.route) {
            ModuleGatedScreen(authViewModel, navController, module = "reports") {
                SalaryWithdrawalsReportScreen(onBack = { navController.popBackStack() })
            }
        }
        composable(Screen.GuestDetailReport.route) {
            ModuleGatedScreen(authViewModel, navController, module = "reports") {
                GuestDetailReportScreen(onBack = { navController.popBackStack() })
            }
        }
        composable(Screen.BookingsReminder.route) {
            SettingsGatedScreen(authViewModel, navController) {
                BookingsReminderScreen(onBack = { navController.popBackStack() })
            }
        }
        composable(Screen.CustomLists.route) {
            SettingsGatedScreen(authViewModel, navController) {
                SettingsCustomListsScreen(
                    onBack = { navController.popBackStack() }
                )
            }
        }
        composable(Screen.LocalBackup.route) {
            ModuleGatedScreen(
                authViewModel, navController, adminOnly = true,
                deniedMessage = "النسخ الاحتياطي والاستعادة متاحان لمدير النظام فقط"
            ) {
                LocalBackupScreen(onBack = { navController.popBackStack() })
            }
        }
        composable(Screen.Backup.route) {
            // النسخ الشامل (استعادة/مشاركة/استيراد + توكن D1 + رفع
            // مباشر) للمدير فقط — كان أي مفتاح settings.* يفتحه.
            ModuleGatedScreen(
                authViewModel, navController, adminOnly = true,
                deniedMessage = "النسخ الاحتياطي الشامل متاح لمدير النظام فقط"
            ) {
                ComprehensiveBackupScreen(onBack = { navController.popBackStack() })
            }
        }
    }
}
