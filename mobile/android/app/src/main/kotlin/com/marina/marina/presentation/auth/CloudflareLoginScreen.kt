package com.marina.marina.presentation.auth

import androidx.compose.material.icons.automirrored.filled.Login
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.CloudDone
import androidx.compose.material.icons.filled.CloudOff
import androidx.compose.material.icons.filled.Dns
import androidx.compose.material.icons.filled.Info
import androidx.compose.material.icons.filled.Key
import androidx.compose.material.icons.filled.PersonOutline
import androidx.compose.material.icons.filled.RestartAlt
import androidx.compose.material.icons.filled.Sync
import androidx.compose.material.icons.filled.Visibility
import androidx.compose.material.icons.filled.VisibilityOff
import androidx.compose.material.icons.filled.WifiTethering
import androidx.compose.material.icons.outlined.Cloud
import androidx.compose.material.icons.outlined.Lock
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import com.marina.marina.presentation.common.MarinaOutlinedTextField
import com.marina.marina.presentation.common.InputDigitPolicy
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.compose.runtime.getValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.text.input.VisualTransformation
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.hilt.navigation.compose.hiltViewModel
import com.marina.marina.presentation.auth.CloudflareConnectionViewModel.CfSyncStatus
import com.marina.marina.presentation.auth.CloudflareConnectionViewModel.MessageKind
import com.marina.marina.ui.components.MarinaCard
import com.marina.marina.ui.components.MarinaCardVariant
import com.marina.marina.ui.theme.AppColors
import com.marina.marina.components.MarinaBackButton
import com.marina.marina.components.MarinaTopAppBar

/**
 * ✅ (2026-09-24) شاشة «تسجيل الدخول إلى Cloudflare» — نقل 1:1 لـ
 * cloudflare_login_screen.dart (فرع feat/cloudflare-sync-execution):
 *
 *  • بطاقة الحالة العلوية: أيقونة/لون/نص حسب حالة المزامنة + صفّا
 *    «الخادم» (النقطة الفعّالة) و«الحساب» (بخط monospace).
 *  • بانر خطأ التهيئة (initError) إن وُجد.
 *  • بطاقة الاعتمادات: عنوان بأيقونة مفتاح + ملاحظة الإبقاء على كلمة
 *    المرور + حقلان مع أيقونات بادئة + زر دخول بمؤشر تحميل + فحص
 *    الاتصال + زر الاعتمادات المدمجة (عند وجود overrides).
 *  • بانرا الرسالة وفحص الصحة + حاوية الشرح المختصر.
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun CloudflareLoginScreen(
    onBack: () -> Unit = {},
    viewModel: CloudflareConnectionViewModel = hiltViewModel()
) {
    val state by viewModel.state.collectAsStateWithLifecycle()

    // دخول تلقائي واحد عند فتح الشاشة (نظير addPostFrameCallback في Dart).
    LaunchedEffect(Unit) { viewModel.autoLoginIfNeeded() }

    Scaffold(
        containerColor = AppColors.BackgroundColor,
        topBar = {
            MarinaTopAppBar(
                title = { Text("تسجيل الدخول إلى Cloudflare") },
                navigationIcon = {
                    MarinaBackButton(onClick = onBack)
                },
                colors = TopAppBarDefaults.topAppBarColors(
                    containerColor = AppColors.PrimaryActionColor,
                    titleContentColor = Color.White,
                    navigationIconContentColor = Color.White
                )
            )
        }
    ) { padding ->
        Column(
            modifier = Modifier
                .fillMaxSize()
                .padding(padding)
                .verticalScroll(rememberScrollState())
                .padding(16.dp)
        ) {
            // ─── بطاقة الحالة الحالية (_StatusCard) ───
            StatusCard(
                status = state.status,
                workerUrl = state.workerUrl,
                account = state.account
            )
            Spacer(Modifier.height(16.dp))

            // ─── بانر آخر خطأ تهيئة (_buildInitErrorBanner) ───
            state.initError?.let { initError ->
                Banner(text = initError, color = AppColors.DangerColor)
                Spacer(Modifier.height(16.dp))
            }

            // ─── بطاقة الاعتمادات ───
            MarinaCard(
                variant = MarinaCardVariant.Section,
                containerColor = AppColors.SurfaceColor,
                modifier = Modifier.fillMaxWidth()
            ) {
                Column(modifier = Modifier.padding(16.dp)) {
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        Icon(Icons.Default.Key, contentDescription = null, tint = AppColors.PrimaryColor, modifier = Modifier.size(20.dp))
                        Spacer(Modifier.width(8.dp))
                        Text("اعتمادات حساب المزامنة", style = MaterialTheme.typography.bodyLarge, fontWeight = FontWeight.Bold)
                    }
                    Spacer(Modifier.height(4.dp))
                    Text(
                        "اترك كلمة المرور فارغة للإبقاء على الحالية.",
                        style = MaterialTheme.typography.bodySmall,
                        color = AppColors.TextSecondary
                    )
                    Spacer(Modifier.height(12.dp))
                    MarinaOutlinedTextField(
                        value = state.usernameField,
                        onValueChange = viewModel::onUsernameChange,
                        digitPolicy = InputDigitPolicy.Raw,
                        label = { Text("اسم المستخدم") },
                        leadingIcon = { Icon(Icons.Default.PersonOutline, contentDescription = null) },
                        singleLine = true,
                        shape = RoundedCornerShape(12.dp),
                        enabled = !state.isLoggingIn,
                        keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Text),
                        modifier = Modifier.fillMaxWidth()
                    )
                    
                    Spacer(Modifier.height(12.dp))
                    MarinaOutlinedTextField(
                        value = state.passwordField,
                        onValueChange = viewModel::onPasswordChange,
                        digitPolicy = InputDigitPolicy.Raw,
                        label = { Text("كلمة المرور") },
                        leadingIcon = { Icon(Icons.Outlined.Lock, contentDescription = null) },
                        singleLine = true,
                        shape = RoundedCornerShape(12.dp),
                        enabled = !state.isLoggingIn,
                        visualTransformation = if (state.obscurePassword) {
                            PasswordVisualTransformation()
                        } else {
                            VisualTransformation.None
                        },
                        trailingIcon = {
                            IconButton(onClick = viewModel::toggleObscurePassword) {
                                Icon(
                                    if (state.obscurePassword) Icons.Default.Visibility else Icons.Default.VisibilityOff,
                                    contentDescription = null
                                )
                            }
                        },
                        keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Password),
                        modifier = Modifier.fillMaxWidth()
                    )
                    
                    Spacer(Modifier.height(16.dp))
                    androidx.compose.material3.Button(
                        onClick = viewModel::login,
                        enabled = !state.isLoggingIn,
                        colors = androidx.compose.material3.ButtonDefaults.buttonColors(
                            containerColor = AppColors.PrimaryActionColor,
                            contentColor = Color.White
                        ),
                        modifier = Modifier.fillMaxWidth()
                    ) {
                        if (state.isLoggingIn) {
                            CircularProgressIndicator(
                                modifier = Modifier.size(18.dp),
                                strokeWidth = 2.dp,
                                color = Color.White
                            )
                            Spacer(Modifier.width(8.dp))
                            Text("جارٍ تسجيل الدخول...")
                        } else {
                            Icon(Icons.AutoMirrored.Filled.Login, contentDescription = null, modifier = Modifier.size(18.dp))
                            Spacer(Modifier.width(8.dp))
                            Text("تسجيل الدخول")
                        }
                    }
                    Spacer(Modifier.height(8.dp))
                    Row(
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(8.dp)
                    ) {
                        OutlinedButton(
                            onClick = viewModel::checkHealth,
                            enabled = !state.isCheckingHealth,
                            modifier = Modifier.weight(1f)
                        ) {
                            if (state.isCheckingHealth) {
                                CircularProgressIndicator(modifier = Modifier.size(16.dp), strokeWidth = 2.dp)
                            } else {
                                Icon(Icons.Default.WifiTethering, contentDescription = null, modifier = Modifier.size(18.dp))
                                Spacer(Modifier.width(6.dp))
                                Text("فحص الاتصال")
                            }
                        }
                        if (state.hasCredentialOverrides) {
                            TextButton(
                                onClick = viewModel::resetOverrides,
                                enabled = !state.isLoggingIn && !state.isCheckingHealth
                            ) {
                                Icon(Icons.Default.RestartAlt, contentDescription = null, modifier = Modifier.size(18.dp))
                                Spacer(Modifier.width(4.dp))
                                Text("الاعتمادات المدمجة")
                            }
                        }
                    }
                }
            }

            // ─── بانر الرسالة (_message) ───
            state.message?.let { message ->
                Spacer(Modifier.height(12.dp))
                Banner(
                    text = message.text,
                    color = when (message.kind) {
                        MessageKind.SUCCESS -> AppColors.SuccessColor
                        MessageKind.DANGER -> AppColors.DangerColor
                        MessageKind.INFO -> AppColors.InfoColor
                    }
                )
            }

            // ─── بانر نتيجة فحص الاتصال (_healthResult) ───
            state.healthResult?.let { health ->
                Spacer(Modifier.height(8.dp))
                Banner(
                    text = health.text,
                    color = if (health.kind == MessageKind.SUCCESS) AppColors.SuccessColor else AppColors.DangerColor
                )
            }

            Spacer(Modifier.height(16.dp))

            // ─── شرح مختصر (Container infoColor 8% في Dart) ───
            MarinaCard(
                variant = MarinaCardVariant.Cell,
                containerColor = AppColors.InfoContainerColor,
                modifier = Modifier.fillMaxWidth()
            ) {
                Text(
                    modifier = Modifier.padding(12.dp),
                    text = "تُحفظ الاعتمادات على هذا الجهاز فقط وتُستخدم مع كل عمليات " +
                        "المزامنة (دفع/سحب). إذا كان workers.dev محجوباً في شبكتك " +
                        "أضف نطاقاً مخصّصاً من إعدادات المزامنة أولاً.",
                    style = MaterialTheme.typography.bodySmall,
                    lineHeight = 19.sp
                )
            }
        }
    }
}

// ═══════════════ مكونات مطابقة لعناصر Dart ═══════════════

/** ألوان حالات SyncStatus دلاليًا؛ الفشل Danger لا ذهبي تحذير. */
private object StatusColors {
    val blue: Color
        @Composable get() = MaterialTheme.colorScheme.primary
    val green: Color
        @Composable get() = MaterialTheme.colorScheme.tertiary
    val red: Color
        @Composable get() = MaterialTheme.colorScheme.error
    val grey: Color
        @Composable get() = MaterialTheme.colorScheme.onSurfaceVariant
}

/** بطاقة الحالة العلوية — لحظية (نظير _StatusCard في Dart). */
@Composable
private fun StatusCard(status: CfSyncStatus, workerUrl: String, account: String) {
    val (icon, color, label) = when (status) {
        CfSyncStatus.SYNCING -> Triple(Icons.Default.Sync, StatusColors.blue, "جاري المزامنة الآن...")
        CfSyncStatus.SUCCESS -> Triple(Icons.Default.CloudDone, StatusColors.green, "متصل — آخر مزامنة نجحت")
        CfSyncStatus.FAILED -> Triple(Icons.Default.CloudOff, StatusColors.red, "آخر مزامنة فشلت — جرّب تسجيل الدخول أدناه")
        CfSyncStatus.IDLE -> Triple(Icons.Outlined.Cloud, StatusColors.grey, "جاهز — لا مزامنة جارية")
    }

    MarinaCard(
        variant = MarinaCardVariant.Section,
        containerColor = AppColors.SurfaceColor,
        modifier = Modifier.fillMaxWidth()
    ) {
        Column(modifier = Modifier.padding(16.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Icon(icon, contentDescription = null, tint = color, modifier = Modifier.size(28.dp))
                Spacer(Modifier.width(12.dp))
                Text(
                    label,
                    fontSize = 15.sp,
                    fontWeight = FontWeight.Bold,
                    modifier = Modifier.weight(1f)
                )
            }
            Spacer(Modifier.height(12.dp))
            StatusRow(Icons.Default.Dns, "الخادم", workerUrl)
            Spacer(Modifier.height(6.dp))
            StatusRow(Icons.Default.Key, "الحساب", account)
        }
    }
}

/** صف معلومة — أيقونة 16 + تسمية 13 + قيمة 13 w600 monospace (Dart). */
@Composable
private fun StatusRow(icon: androidx.compose.ui.graphics.vector.ImageVector, label: String, value: String) {
    Row(verticalAlignment = Alignment.CenterVertically) {
        Icon(icon, contentDescription = null, tint = AppColors.TextSecondary, modifier = Modifier.size(16.dp))
        Spacer(Modifier.width(8.dp))
        Text("$label: ", fontSize = 13.sp)
        Text(
            value,
            fontSize = 13.sp,
            fontWeight = FontWeight.SemiBold,
            fontFamily = FontFamily.Monospace,
            maxLines = 1,
            overflow = TextOverflow.Ellipsis,
            modifier = Modifier.weight(1f)
        )
    }
}

/** بانر ملوّن — خلفية 10% + حدود 40% + أيقونة معلومات (نظير _buildBanner). */
@Composable
private fun Banner(text: String, color: Color) {
    MarinaCard(
        variant = MarinaCardVariant.Cell,
        containerColor = color.copy(alpha = 0.1f),
        borderColor = color.copy(alpha = 0.4f),
        modifier = Modifier.fillMaxWidth()
    ) {
        Row(
            modifier = Modifier.padding(12.dp),
            verticalAlignment = Alignment.Top
        ) {
            Icon(Icons.Default.Info, contentDescription = null, tint = color, modifier = Modifier.size(20.dp))
            Spacer(Modifier.width(8.dp))
            Text(text, color = color, fontSize = 13.sp, lineHeight = 19.sp)
        }
    }
}
