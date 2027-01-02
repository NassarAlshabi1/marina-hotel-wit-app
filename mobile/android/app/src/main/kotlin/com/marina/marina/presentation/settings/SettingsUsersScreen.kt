package com.marina.marina.presentation.settings

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.AccountCircle
import androidx.compose.material.icons.filled.Block
import androidx.compose.material.icons.filled.CheckCircle
import androidx.compose.material.icons.filled.Clear
import androidx.compose.material.icons.filled.Cloud
import androidx.compose.material.icons.filled.Delete
import androidx.compose.material.icons.filled.Edit
import androidx.compose.material.icons.filled.Lock
import androidx.compose.material.icons.filled.Person
import androidx.compose.material.icons.filled.PersonAdd
import androidx.compose.material.icons.filled.PowerSettingsNew
import androidx.compose.material.icons.filled.WarningAmber
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.ExposedDropdownMenuBox
import androidx.compose.material3.ExposedDropdownMenuDefaults
import androidx.compose.material3.FilterChip
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.MenuAnchorType
import androidx.compose.material3.OutlinedButton
import com.marina.marina.presentation.common.MarinaOutlinedTextField
import com.marina.marina.presentation.common.InputDigitPolicy
import androidx.compose.material3.Scaffold
import androidx.compose.material3.SnackbarHostState
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.hilt.navigation.compose.hiltViewModel
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.marina.marina.domain.util.CurrencyFormatter
import com.marina.marina.components.MarinaBackButton
import com.marina.marina.components.MarinaTopAppBar
import com.marina.marina.domain.model.AppUserAccount
import com.marina.marina.domain.model.AppUserTypes
import com.marina.marina.domain.model.PermissionCatalog
import com.marina.marina.domain.util.HotelTimeEngine
import com.marina.marina.ui.components.MarinaCard
import com.marina.marina.ui.components.MarinaCardVariant
import com.marina.marina.ui.components.MarinaSnackbarHost
import com.marina.marina.ui.components.MarinaSnackbarType
import com.marina.marina.ui.components.MarinaSnackbarVisuals
import com.marina.marina.ui.components.MarinaStatusChip
import com.marina.marina.ui.components.MarinaTone
import com.marina.marina.ui.components.MarinaSearchTextField
import com.marina.marina.ui.theme.AppColors
import com.marina.marina.ui.theme.MarinaTheme
import com.marina.marina.presentation.common.CollectUiEvents

/**
 * قسم «المستخدمون والصلاحيات» في الإعدادات — نظير
 * `settings_users.dart` وأفضل منه: بطاقة المستخدم الحالي، بوابة
 * «للمسؤول فقط»، بطاقة الحساب المدمج الثابت مقفلة، حسابات
 * `app_users` المتزامنة (شارة سحابي/حالة/نوع/ملخص صلاحيات عربي/
 * آخر دخول)، مصفوفة 13×4 حية الحفظ، إضافة/تعديل/حذف بتأكيد
 * مرحلتين/تعطيل-تفعيل بتأكيد، وبحث وتصفية (تحسين عن Dart).
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun SettingsUsersScreen(
    onBack: () -> Unit = {},
    viewModel: SettingsUsersViewModel = hiltViewModel()
) {
    val state by viewModel.state.collectAsStateWithLifecycle()
    val snackbarHostState = remember { SnackbarHostState() }
    var showAddDialog by remember { mutableStateOf(false) }
    var editingAccount by remember { mutableStateOf<AppUserAccount?>(null) }
    var deactivatingAccount by remember { mutableStateOf<AppUserAccount?>(null) }
    var query by remember { mutableStateOf("") }
    var statusFilter by remember { mutableStateOf<String?>(null) } // null=الكل

    CollectUiEvents(
        state = viewModel.state,
        queue = { it.events },
        consume = viewModel::consumeEvent
    ) { event ->
        snackbarHostState.showSnackbar(
            MarinaSnackbarVisuals(
                message = event.text,
                type = if (event.isError) MarinaSnackbarType.ERROR
                    else MarinaSnackbarType.SUCCESS
            )
        )
    }

    // بند 18: فلترة الحسابات محفوظة بمفاتيح مدخلاتها.
    val filtered = remember(state.accounts, query, statusFilter) {
        state.accounts.filter { account ->
            val matchesQuery = query.isBlank() ||
                account.displayName.contains(query.trim(), ignoreCase = true) ||
                account.username.contains(query.trim(), ignoreCase = true) ||
                account.typeLabel.contains(query.trim())
            val matchesStatus = when (statusFilter) {
                "active" -> account.active
                "inactive" -> !account.active
                "admin" -> account.isAdminAccount
                else -> true
            }
            matchesQuery && matchesStatus
        }
    }

    MarinaTheme {
        Scaffold(
            containerColor = AppColors.BackgroundColor,
            snackbarHost = { MarinaSnackbarHost(snackbarHostState) },
            topBar = {
                MarinaTopAppBar(
                    title = {
                        Text(
                            "إدارة المستخدمين والصلاحيات",
                            style = MaterialTheme.typography.titleLarge
                        )
                    },
                    navigationIcon = { MarinaBackButton(onClick = onBack) },
                    colors = TopAppBarDefaults.topAppBarColors(
                        containerColor = AppColors.SurfaceColor,
                        titleContentColor = AppColors.TextPrimary
                    )
                )
            }
        ) { padding ->
            LazyColumn(
                modifier = Modifier.fillMaxSize().padding(padding).padding(16.dp),
                verticalArrangement = Arrangement.spacedBy(12.dp)
            ) {
                item { CurrentUserCard(state) }

                if (!state.isAdmin) {
                    item { AdminOnlyGate() }
                } else {
                    item {
                        Row(
                            modifier = Modifier.fillMaxWidth(),
                            verticalAlignment = Alignment.CenterVertically
                        ) {
                            Text(
                                "صلاحيات المستخدمين",
                                style = MaterialTheme.typography.bodyMedium,
                                fontWeight = FontWeight.Bold,
                                modifier = Modifier.weight(1f)
                            )
                            Button(onClick = { showAddDialog = true }) {
                                Icon(
                                    Icons.Default.PersonAdd,
                                    contentDescription = null,
                                    modifier = Modifier.size(18.dp)
                                )
                                Spacer(Modifier.width(6.dp))
                                Text("إضافة مستخدم")
                            }
                        }
                    }
                    item {
                        Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                            MarinaSearchTextField(
                                value = query,
                                onValueChange = { query = CurrencyFormatter.normalizeDigits(it) },
                                placeholder = "بحث بالاسم أو اسم المستخدم أو النوع..."
                            )
                            Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                                listOf(
                                    null to "الكل",
                                    "active" to "نشط",
                                    "inactive" to "معطل",
                                    "admin" to "مديرون"
                                ).forEach { (value, label) ->
                                    FilterChip(
                                        selected = statusFilter == value,
                                        onClick = { statusFilter = value },
                                        label = { Text(label, style = MaterialTheme.typography.bodySmall) }
                                    )
                                }
                            }
                        }
                    }

                    item {
                        UserAccountCard(
                            account = AppUserAccount.fixedAdmin(),
                            busy = false,
                            onEdit = {},
                            onTogglePermission = { _, _ -> },
                            onSelectAllPermissions = {},
                            onClearPermissions = {},
                            onSetActive = {}
                        )
                    }

                    if (state.isLoading) {
                        item {
                            Box(
                                modifier = Modifier.fillMaxWidth().padding(16.dp),
                                contentAlignment = Alignment.Center
                            ) { CircularProgressIndicator() }
                        }
                    } else if (state.error != null) {
                        item {
                            Text(
                                state.error.orEmpty(),
                                color = AppColors.DangerColor,
                                modifier = Modifier.padding(8.dp)
                            )
                        }
                    } else if (state.accounts.isEmpty()) {
                        item {
                            Text(
                                "لا يوجد مستخدمون مسجلون — أضف أول مستخدم بزر «إضافة مستخدم»",
                                color = AppColors.TextSecondary,
                                modifier = Modifier.padding(8.dp)
                            )
                        }
                    } else if (filtered.isEmpty()) {
                        item {
                            Text(
                                "لا نتائج مطابقة للبحث/التصفية",
                                color = AppColors.TextSecondary,
                                modifier = Modifier.padding(8.dp)
                            )
                        }
                    }

                    items(filtered, key = { it.localUuid.ifBlank { it.username } }) { account ->
                        UserAccountCard(
                            account = account,
                            busy = state.busyUuid == account.localUuid,
                            onEdit = { editingAccount = account },
                            onTogglePermission = { key, value ->
                                viewModel.togglePermission(account, key, value)
                            },
                            onClearPermissions = { viewModel.clearPermissions(account) },
                            onSelectAllPermissions = { viewModel.selectAllPermissions(account) },
                            onSetActive = { active ->
                                if (active) viewModel.setActive(account, true)
                                else deactivatingAccount = account
                            }
                        )
                    }
                }
            }
        }
    }

    if (showAddDialog) {
        AddUserDialog(
            onDismiss = { showAddDialog = false },
            onSave = { fullName, username, password, confirm, type, perms, onResult ->
                viewModel.addUser(fullName, username, password, confirm, type, perms) { ok, err ->
                    if (ok) showAddDialog = false
                    onResult(ok, err)
                }
            }
        )
    }

    editingAccount?.let { account ->
        EditUserDialog(
            account = account,
            onDismiss = { editingAccount = null },
            onSave = { fullName, type, perms, password, confirm, onResult ->
                viewModel.updateUser(account, fullName, type, perms, password, confirm) { ok, err ->
                    if (ok) editingAccount = null
                    onResult(ok, err)
                }
            },
            onDelete = { onResult ->
                viewModel.deleteUser(account) { ok, err ->
                    if (ok) editingAccount = null
                    onResult(ok, err)
                }
            }
        )
    }

    deactivatingAccount?.let { account ->
        AlertDialog(
            onDismissRequest = { deactivatingAccount = null },
            title = { Text("تعطيل المستخدم ${account.username}؟") },
            text = {
                Text(
                    "لن يستطيع ${account.displayName} تسجيل الدخول حتى يُعاد تفعيله، " +
                        "وسيُقطع دخوله على الأجهزة الأخرى عند وصول التغيير إليها."
                )
            },
            confirmButton = {
                Button(
                    onClick = {
                        deactivatingAccount = null
                        viewModel.setActive(account, false)
                    },
                    colors = ButtonDefaults.buttonColors(
                        containerColor = MaterialTheme.colorScheme.error
                    )
                ) { Text("تعطيل") }
            },
            dismissButton = {
                TextButton(onClick = { deactivatingAccount = null }) { Text("إلغاء") }
            }
        )
    }
}

@Composable
private fun CurrentUserCard(state: SettingsUsersViewModel.UiState) {
    MarinaCard(variant = MarinaCardVariant.Section, modifier = Modifier.fillMaxWidth()) {
        Row(
            modifier = Modifier.fillMaxWidth().padding(16.dp),
            verticalAlignment = Alignment.CenterVertically
        ) {
            Icon(
                Icons.Default.AccountCircle,
                contentDescription = null,
                tint = MaterialTheme.colorScheme.primary,
                modifier = Modifier.size(32.dp)
            )
            Spacer(Modifier.width(12.dp))
            Column {
                Text(
                    state.currentUser?.name ?: "غير معروف",
                    style = MaterialTheme.typography.bodySmall,
                    fontWeight = FontWeight.Bold
                )
                Text(
                    when {
                        state.currentUser == null -> ""
                        state.isAdmin -> "مدير النظام"
                        else -> AppUserTypes.label(state.currentUser.userType)
                    },
                    color = AppColors.TextSecondary,
                    fontSize = 13.sp
                )
                state.currentUser?.username?.takeIf { it.isNotBlank() }?.let {
                    Text("@$it", color = AppColors.TextSecondary, fontSize = 11.sp)
                }
            }
        }
    }
}

@Composable
private fun AdminOnlyGate() {
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .clip(RoundedCornerShape(8.dp))
            .background(MarinaTone.Warning.container)
            .padding(12.dp),
        verticalAlignment = Alignment.CenterVertically
    ) {
        Icon(
            Icons.Default.Lock,
            contentDescription = null,
            tint = MarinaTone.Warning.onContainer
        )
        Spacer(Modifier.width(8.dp))
        Text(
            "هذه الصفحة مخصصة للمسؤول فقط",
            color = MarinaTone.Warning.onContainer,
            fontWeight = FontWeight.Bold
        )
    }
}

@Composable
private fun UserAccountCard(
    account: AppUserAccount,
    busy: Boolean,
    onEdit: () -> Unit,
    onTogglePermission: (String, Boolean) -> Unit,
    onClearPermissions: () -> Unit,
    onSelectAllPermissions: () -> Unit,
    onSetActive: (Boolean) -> Unit
) {
    val isAdminUser = account.isAdminAccount
    MarinaCard(variant = MarinaCardVariant.List, modifier = Modifier.fillMaxWidth()) {
        Column(modifier = Modifier.fillMaxWidth().padding(12.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Icon(Icons.Default.Person, contentDescription = null)
                Spacer(Modifier.width(8.dp))
                Column(modifier = Modifier.weight(1f)) {
                    Text(account.displayName, fontWeight = FontWeight.Bold, style = MaterialTheme.typography.bodySmall)
                    Text(
                        "@${account.username}",
                        fontSize = 11.sp,
                        color = AppColors.TextSecondary
                    )
                }
                if (account.isFixed) {
                    MarinaStatusChip(text = "ثابت", tone = MarinaTone.Neutral, icon = Icons.Default.Lock)
                } else {
                    MarinaStatusChip(text = "سحابي", tone = MarinaTone.Primary, icon = Icons.Default.Cloud)
                }
                Spacer(Modifier.width(6.dp))
                MarinaStatusChip(
                    text = if (account.active) "نشط" else "معطل",
                    tone = if (account.active) MarinaTone.Success else MarinaTone.Danger,
                    icon = if (account.active) Icons.Default.CheckCircle else Icons.Default.Block
                )
                Spacer(Modifier.width(6.dp))
                MarinaStatusChip(text = account.typeLabel, tone = MarinaTone.Neutral)
                if (!account.isFixed) {
                    IconButton(onClick = onEdit, enabled = !busy) {
                        Icon(Icons.Default.Edit, contentDescription = "تعديل", modifier = Modifier.size(20.dp))
                    }
                }
            }

            Spacer(Modifier.height(6.dp))
            Text(
                PermissionCatalog.summaryLine(
                    if (isAdminUser) setOf("all") else account.permissions
                ),
                style = MaterialTheme.typography.bodySmall,
                color = AppColors.TextSecondary
            )
            account.lastLogin?.let { lastLogin ->
                Text(
                    "آخر دخول: ${HotelTimeEngine.formatDisplayDateOnly(lastLogin * 1000)}",
                    fontSize = 11.sp,
                    color = AppColors.TextSecondary
                )
            }
            Spacer(Modifier.height(8.dp))

            if (busy) {
                Row(verticalAlignment = Alignment.CenterVertically) {
                    CircularProgressIndicator(modifier = Modifier.size(18.dp), strokeWidth = 2.dp)
                    Spacer(Modifier.width(8.dp))
                    Text("جارٍ الحفظ…", style = MaterialTheme.typography.bodySmall, color = AppColors.TextSecondary)
                }
                Spacer(Modifier.height(8.dp))
            }

            PermissionMatrixEditor(
                selected = if (isAdminUser) PermissionCatalog.editorKeys.toSet()
                    else account.permissions,
                enabled = !isAdminUser && !account.isFixed && !busy,
                onToggle = onTogglePermission,
                onSelectAll = onSelectAllPermissions
            )

            if (!account.isFixed) {
                Spacer(Modifier.height(4.dp))
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    verticalAlignment = Alignment.CenterVertically
                ) {
                    if (!isAdminUser) {
                        TextButton(onClick = onClearPermissions, enabled = !busy) {
                            Icon(Icons.Default.Clear, contentDescription = null, modifier = Modifier.size(16.dp))
                            Spacer(Modifier.width(4.dp))
                            Text("إزالة جميع الصلاحيات")
                        }
                    }
                    Spacer(Modifier.weight(1f))
                    OutlinedButton(
                        onClick = { onSetActive(!account.active) },
                        enabled = !busy
                    ) {
                        Icon(
                            Icons.Default.PowerSettingsNew,
                            contentDescription = null,
                            modifier = Modifier.size(16.dp)
                        )
                        Spacer(Modifier.width(4.dp))
                        Text(if (account.active) "تعطيل" else "تفعيل")
                    }
                }
            }
        }
    }
}

/** حوار إضافة مستخدم — نفس حقول وقواعد Dart. */
@Composable
private fun AddUserDialog(
    onDismiss: () -> Unit,
    onSave: (
        fullName: String, username: String, password: String, confirm: String,
        userType: String, permissions: Set<String>,
        onResult: (Boolean, String?) -> Unit
    ) -> Unit
) {
    var fullName by remember { mutableStateOf("") }
    var username by remember { mutableStateOf("") }
    var password by remember { mutableStateOf("") }
    var confirm by remember { mutableStateOf("") }
    var userType by remember { mutableStateOf(AppUserTypes.EMPLOYEE) }
    var selectedPerms by remember { mutableStateOf(setOf("dashboard")) }
    var localError by remember { mutableStateOf<String?>(null) }
    var saving by remember { mutableStateOf(false) }

    AlertDialog(
        onDismissRequest = { if (!saving) onDismiss() },
        title = { Text("إضافة مستخدم جديد") },
        text = {
            Column(
                modifier = Modifier.verticalScroll(rememberScrollState()),
                verticalArrangement = Arrangement.spacedBy(12.dp)
            ) {
                MarinaOutlinedTextField(
                    value = fullName, onValueChange = { fullName = it },
                    label = { Text("الاسم الكامل") }, singleLine = true,
                    modifier = Modifier.fillMaxWidth()
                )
                MarinaOutlinedTextField(
                    value = username, onValueChange = { username = it }, digitPolicy = InputDigitPolicy.Raw,
                    label = { Text("اسم المستخدم") }, singleLine = true,
                    modifier = Modifier.fillMaxWidth()
                )
                
                MarinaOutlinedTextField(
                    value = password, onValueChange = { password = it }, digitPolicy = InputDigitPolicy.Raw,
                    label = { Text("كلمة المرور") }, singleLine = true,
                    visualTransformation = PasswordVisualTransformation(),
                    modifier = Modifier.fillMaxWidth()
                )
                
                MarinaOutlinedTextField(
                    value = confirm, onValueChange = { confirm = it }, digitPolicy = InputDigitPolicy.Raw,
                    label = { Text("تأكيد كلمة المرور") }, singleLine = true,
                    visualTransformation = PasswordVisualTransformation(),
                    modifier = Modifier.fillMaxWidth()
                )
                
                UserTypeDropdown(
                    types = AppUserTypes.addable,
                    selected = userType,
                    labelFor = { type ->
                        // تسميات حوار الإضافة في Dart (manager = مدير هنا).
                        if (type == AppUserTypes.MANAGER) "مدير" else AppUserTypes.label(type)
                    },
                    onSelect = { userType = it }
                )
                Text("الصلاحيات", style = MaterialTheme.typography.titleMedium)
                PermissionMatrixEditor(
                    selected = selectedPerms,
                    onToggle = { key, value ->
                        selectedPerms = when {
                            value -> selectedPerms + key
                            selectedPerms.size > 1 -> selectedPerms - key
                            else -> selectedPerms
                        }
                    },
                    onSelectAll = {
                        selectedPerms = PermissionCatalog.editorKeys.toSet()
                    }
                )
                localError?.let {
                    Text(it, color = MaterialTheme.colorScheme.error, fontSize = 13.sp)
                }
            }
        },
        confirmButton = {
            Button(
                enabled = !saving,
                onClick = {
                    localError = when {
                        fullName.isBlank() -> "الاسم مطلوب"
                        username.isBlank() -> "اسم المستخدم مطلوب"
                        password.length < 4 -> "أدخل 4 أرقام/رموز على الأقل"
                        password != confirm -> "كلمتا المرور غير متطابقتين"
                        selectedPerms.isEmpty() -> "اختر صلاحية واحدة على الأقل"
                        else -> null
                    }
                    if (localError == null) {
                        saving = true
                        onSave(fullName, username, password, confirm, userType, selectedPerms) { ok, err ->
                            saving = false
                            if (!ok) localError = err
                        }
                    }
                }
            ) {
                if (saving) {
                    CircularProgressIndicator(modifier = Modifier.size(18.dp), strokeWidth = 2.dp)
                } else Text("حفظ")
            }
        },
        dismissButton = {
            TextButton(onClick = onDismiss, enabled = !saving) { Text("إلغاء") }
        }
    )
}

/** حوار تعديل مستخدم — اسم/نوع شامل admin/كلمة مرور اختيارية/صلاحيات/حذف مرحلتين. */
@Composable
private fun EditUserDialog(
    account: AppUserAccount,
    onDismiss: () -> Unit,
    onSave: (
        fullName: String, userType: String, permissions: Set<String>,
        newPassword: String, confirm: String,
        onResult: (Boolean, String?) -> Unit
    ) -> Unit,
    onDelete: (onResult: (Boolean, String?) -> Unit) -> Unit
) {
    var fullName by remember(account.localUuid) { mutableStateOf(account.displayName) }
    var password by remember(account.localUuid) { mutableStateOf("") }
    var confirm by remember(account.localUuid) { mutableStateOf("") }
    var userType by remember(account.localUuid) {
        mutableStateOf(
            if ("all" in account.permissions) AppUserTypes.ADMIN
            else AppUserTypes.normalize(account.userType)
        )
    }
    var selectedPerms by remember(account.localUuid) {
        mutableStateOf(PermissionCatalog.sanitize(account.permissions - "all"))
    }
    var localError by remember { mutableStateOf<String?>(null) }
    var saving by remember { mutableStateOf(false) }
    var deleteRequested by remember { mutableStateOf(false) }

    AlertDialog(
        onDismissRequest = { if (!saving) onDismiss() },
        title = { Text("تعديل مستخدم: ${account.username}") },
        text = {
            Column(
                modifier = Modifier.verticalScroll(rememberScrollState()),
                verticalArrangement = Arrangement.spacedBy(12.dp)
            ) {
                Text("المعلومات الأساسية", fontWeight = FontWeight.Bold, style = MaterialTheme.typography.bodyMedium)
                MarinaOutlinedTextField(
                    value = fullName, onValueChange = { fullName = it },
                    label = { Text("الاسم الكامل") }, singleLine = true,
                    leadingIcon = { Icon(Icons.Default.Person, contentDescription = null) },
                    modifier = Modifier.fillMaxWidth()
                )
                UserTypeDropdown(
                    types = AppUserTypes.editable,
                    selected = userType,
                    labelFor = { type ->
                        if (type == AppUserTypes.ADMIN) "مدير (كل الصلاحيات)"
                        else AppUserTypes.label(type)
                    },
                    onSelect = { type ->
                        userType = type
                        selectedPerms = when {
                            type == AppUserTypes.ADMIN ->
                                PermissionCatalog.moduleKeys.toSet()
                            selectedPerms.isEmpty() -> setOf("dashboard")
                            else -> selectedPerms
                        }
                    }
                )

                Text("تغيير كلمة المرور (اختياري)", fontWeight = FontWeight.Bold, style = MaterialTheme.typography.bodyMedium)
                MarinaOutlinedTextField(
                    value = password, onValueChange = { password = it }, digitPolicy = InputDigitPolicy.Raw,
                    label = { Text("كلمة المرور الجديدة") }, singleLine = true,
                    placeholder = { Text("اتركه فارغاً لعدم التغيير") },
                    leadingIcon = { Icon(Icons.Default.Lock, contentDescription = null) },
                    visualTransformation = PasswordVisualTransformation(),
                    modifier = Modifier.fillMaxWidth()
                )
                
                MarinaOutlinedTextField(
                    value = confirm, onValueChange = { confirm = it },
                    digitPolicy = InputDigitPolicy.Raw,
                    label = { Text("تأكيد كلمة المرور") }, singleLine = true,
                    visualTransformation = PasswordVisualTransformation(),
                    modifier = Modifier.fillMaxWidth()
                )

                if (userType != AppUserTypes.ADMIN) {
                    Text("الصلاحيات", fontWeight = FontWeight.Bold, style = MaterialTheme.typography.bodyMedium)
                    PermissionMatrixEditor(
                        selected = selectedPerms,
                        onToggle = { key, value ->
                            selectedPerms = when {
                                value -> selectedPerms + key
                                selectedPerms.size > 1 -> selectedPerms - key
                                else -> selectedPerms
                            }
                        },
                        onSelectAll = {
                            selectedPerms = PermissionCatalog.editorKeys.toSet()
                        }
                    )
                }

                if (password.isNotEmpty()) {
                    Row(
                        modifier = Modifier
                            .fillMaxWidth()
                            .clip(RoundedCornerShape(8.dp))
                            .background(MarinaTone.Warning.container)
                            .padding(8.dp),
                        verticalAlignment = Alignment.CenterVertically
                    ) {
                        Icon(
                            Icons.Default.WarningAmber,
                            contentDescription = null,
                            tint = MarinaTone.Warning.onContainer,
                            modifier = Modifier.size(16.dp)
                        )
                        Spacer(Modifier.width(6.dp))
                        Text(
                            "سيتم قطع الجلسة على الأجهزة الأخرى عند حفظ كلمة المرور",
                            color = MarinaTone.Warning.onContainer,
                            style = MaterialTheme.typography.bodySmall
                        )
                    }
                }
                localError?.let {
                    Text(it, color = MaterialTheme.colorScheme.error, fontSize = 13.sp)
                }
            }
        },
        confirmButton = {
            if (deleteRequested) {
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    TextButton(
                        onClick = { deleteRequested = false },
                        enabled = !saving
                    ) { Text("إلغاء الحذف") }
                    Button(
                        enabled = !saving,
                        colors = ButtonDefaults.buttonColors(
                            containerColor = MaterialTheme.colorScheme.error
                        ),
                        onClick = {
                            saving = true
                            onDelete { ok, err ->
                                saving = false
                                if (!ok) {
                                    deleteRequested = false
                                    localError = err
                                }
                            }
                        }
                    ) {
                        if (saving) {
                            CircularProgressIndicator(
                                modifier = Modifier.size(16.dp), strokeWidth = 2.dp
                            )
                        } else Text("تأكيد الحذف")
                    }
                }
            } else {
                Button(
                    enabled = !saving,
                    onClick = {
                        localError = when {
                            fullName.isBlank() -> "مطلوب"
                            password.isNotEmpty() && password.length < 4 ->
                                "أدخل 4 أرقام/رموز على الأقل"
                            password.isNotEmpty() && password != confirm ->
                                "كلمتا المرور غير متطابقتين"
                            userType != AppUserTypes.ADMIN && selectedPerms.isEmpty() ->
                                "اختر صلاحية واحدة على الأقل"
                            else -> null
                        }
                        if (localError == null) {
                            saving = true
                            onSave(
                                fullName, userType,
                                if (userType == AppUserTypes.ADMIN)
                                    PermissionCatalog.moduleKeys.toSet()
                                else selectedPerms,
                                password, confirm
                            ) { ok, err ->
                                saving = false
                                if (!ok) localError = err
                            }
                        }
                    }
                ) {
                    if (saving) {
                        CircularProgressIndicator(modifier = Modifier.size(18.dp), strokeWidth = 2.dp)
                    } else Text("حفظ التغييرات")
                }
            }
        },
        dismissButton = {
            if (!deleteRequested) {
                Row(horizontalArrangement = Arrangement.spacedBy(4.dp)) {
                    TextButton(
                        onClick = { deleteRequested = true },
                        enabled = !saving
                    ) {
                        Icon(
                            Icons.Default.Delete,
                            contentDescription = null,
                            tint = MaterialTheme.colorScheme.error,
                            modifier = Modifier.size(18.dp)
                        )
                        Spacer(Modifier.width(4.dp))
                        Text("حذف", color = MaterialTheme.colorScheme.error)
                    }
                    TextButton(onClick = onDismiss, enabled = !saving) { Text("إلغاء") }
                }
            }
        }
    )
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun UserTypeDropdown(
    types: List<String>,
    selected: String,
    labelFor: (String) -> String,
    onSelect: (String) -> Unit
) {
    var expanded by remember { mutableStateOf(false) }
    ExposedDropdownMenuBox(
        expanded = expanded,
        onExpandedChange = { expanded = it }
    ) {
        MarinaOutlinedTextField(
            value = labelFor(selected),
            onValueChange = {},
            readOnly = true,
            label = { Text("نوع المستخدم") },
            trailingIcon = { ExposedDropdownMenuDefaults.TrailingIcon(expanded = expanded) },
            modifier = Modifier.fillMaxWidth().menuAnchor(MenuAnchorType.PrimaryNotEditable),
            singleLine = true
        )
        ExposedDropdownMenu(
            expanded = expanded,
            onDismissRequest = { expanded = false }
        ) {
            types.forEach { type ->
                DropdownMenuItem(
                    text = { Text(labelFor(type)) },
                    onClick = {
                        onSelect(type)
                        expanded = false
                    }
                )
            }
        }
    }
}
