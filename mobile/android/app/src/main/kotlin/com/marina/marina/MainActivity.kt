package com.marina.marina

import android.Manifest
import android.content.pm.PackageManager
import android.os.Build
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.LaunchedEffect
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalLayoutDirection
import androidx.compose.ui.unit.LayoutDirection
import androidx.core.content.ContextCompat
import androidx.hilt.navigation.compose.hiltViewModel
import androidx.navigation.compose.rememberNavController
import com.marina.marina.data.telegram.TelegramConfigFetchOutcome
import com.marina.marina.data.telegram.TelegramConfigSyncCoordinator
import com.marina.marina.data.telegram.TelegramSettingsStore
import com.marina.marina.data.telegram.telegramAccountId
import com.marina.marina.data.telegram.userMessage
import com.marina.marina.domain.repository.SyncRepository
import com.marina.marina.components.initialRouteFor
import com.marina.marina.navigation.MarinaNavGraph
import com.marina.marina.navigation.Screen
import com.marina.marina.presentation.auth.AuthViewModel
import com.marina.marina.presentation.telegram.TelegramSetupDialog
import com.marina.marina.ui.theme.MarinaTheme
import dagger.hilt.android.AndroidEntryPoint

@AndroidEntryPoint
class MainActivity : ComponentActivity() {
    @javax.inject.Inject lateinit var autoSyncEngine: com.marina.marina.data.sync.AutoSyncEngine
    @javax.inject.Inject lateinit var telegramSettingsStore: TelegramSettingsStore
    @javax.inject.Inject lateinit var telegramConfigSync: TelegramConfigSyncCoordinator
    @javax.inject.Inject lateinit var syncRepository: SyncRepository
    @javax.inject.Inject lateinit var hotelDayClock: com.marina.marina.domain.util.HotelDayClock

    override fun onStart() {
        super.onStart()
        autoSyncEngine.onForeground()
    }

    override fun onResume() {
        super.onResume()
        // عودة من الخلفية عبر حدّ 14:01: إعادة قراءة اليوم الفندقي
        // فوراً فتتحدث كل الأسطح والحوارات المفتوحة باليوم الجديد.
        hotelDayClock.refresh()
    }

    override fun onStop() {
        if (!isChangingConfigurations) autoSyncEngine.onBackground()
        super.onStop()
    }


    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        setContent {
            MarinaTheme {
                Surface(
                    modifier = Modifier.fillMaxSize(),
                    color = MaterialTheme.colorScheme.background,
                    contentColor = MaterialTheme.colorScheme.onBackground
                ) {
                    // Force RTL for the fully Arabic application so the sidebar
                    // remains on the right edge on every device locale.
                    CompositionLocalProvider(LocalLayoutDirection provides LayoutDirection.Rtl) {
                        val authViewModel: AuthViewModel = hiltViewModel()
                        val authState by authViewModel.authState.collectAsStateWithLifecycle()
                        val navController = rememberNavController()
                        // شاشة الانتظار لاستعادة الجلسة الأولى فقط:
                        // isRestoring يعود true أثناء محاولة الدخول،
                        // واستبدال الشجرة عندها كان يمسح نموذج
                        // الدخول (الاسم/كلمة المرور) عند الفشل.
                        var sessionResolved by remember { mutableStateOf(false) }
                        var showTelegramFirstRun by remember { mutableStateOf(false) }
                        var telegramSyncTrigger by remember { mutableStateOf(0) }
                        val syncState by syncRepository.syncState
                            .collectAsStateWithLifecycle()
                        LaunchedEffect(authState.isRestoring) {
                            if (!authState.isRestoring) sessionResolved = true
                        }
                        // جلب إعداد Telegram مرة واحدة لكل تثبيت/حساب
                        // لجميع المستخدمين بعد الدخول، ويُعاد بعد كل
                        // مزامنة ناجحة منشورة إن فشلت المحاولة الأولى.
                        // يُحفظ مشفرًا ويعمل تلقائيًا؛ حوار الإدخال
                        // للمدير فقط وفقط عند configured=false خادميًا.
                        // فشل الشبكة/503 لا يمنع الأوفلاين ولا يعلّم
                        // الإتمام، ويُعاد بتراجع متصاعد أثناء الجلسة.
                        val currentUser = authState.currentUser
                        val telegramAccountKey = currentUser?.let {
                            telegramAccountId(it.cloudUserId, it.username)
                        }
                        LaunchedEffect(
                            sessionResolved,
                            authState.isAuthenticated,
                            telegramAccountKey,
                            currentUser?.canManageTelegramConfig,
                            syncState.lastSyncAt,
                            telegramSyncTrigger
                        ) {
                            if (!sessionResolved ||
                                !authState.isAuthenticated ||
                                telegramAccountKey == null ||
                                currentUser == null
                            ) {
                                showTelegramFirstRun = false
                                return@LaunchedEffect
                            }
                            var retryDelayMs = 60_000L
                            while (true) {
                                // جلسة مدير تُكمل أيضًا أي حذف
                                // خادمي معلّق قبل أي جلب؛ جلسة
                                // موظف لا تجلب فوق حذف معلّق.
                                val outcome = telegramConfigSync.ensureFetchedOnce(
                                    accountId = telegramAccountKey,
                                    canManageConfig =
                                        currentUser.canManageTelegramConfig
                                )
                                showTelegramFirstRun =
                                    telegramSettingsStore.shouldPromptOnFirstRun(
                                        accountId = telegramAccountKey,
                                        canManageTelegram =
                                            currentUser.canManageTelegramConfig
                                    )
                                if (outcome !=
                                    TelegramConfigFetchOutcome.UNAVAILABLE &&
                                    outcome !=
                                    TelegramConfigFetchOutcome.RETRYABLE_FAILURE
                                ) {
                                    break
                                }
                                kotlinx.coroutines.delay(retryDelayMs)
                                retryDelayMs =
                                    (retryDelayMs * 2).coerceAtMost(15 * 60_000L)
                            }
                        }
                        // POST_NOTIFICATIONS يُطلب بعد الدخول لا عند
                        // الفتح (تدقيق بند 24): حوار الإذن فوق شاشة
                        // الدخول يسرق الواجهة ويكسر فحص الإطلاق،
                        // والرفض لا يعطّل شيئًا.
                        LaunchedEffect(authState.isAuthenticated) {
                            if (authState.isAuthenticated &&
                                Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
                                ContextCompat.checkSelfPermission(
                                    this@MainActivity,
                                    Manifest.permission.POST_NOTIFICATIONS
                                ) != PackageManager.PERMISSION_GRANTED
                            ) {
                                requestPermissions(
                                    arrayOf(Manifest.permission.POST_NOTIFICATIONS),
                                    1001
                                )
                            }
                        }

                        // Resolve the saved session before choosing the start route.
                        if (authState.isRestoring && !sessionResolved) {
                            Box(
                                modifier = Modifier.fillMaxSize(),
                                contentAlignment = Alignment.Center
                            ) {
                                CircularProgressIndicator()
                            }
                        } else {
                            MarinaNavGraph(
                                navController = navController,
                                authViewModel = authViewModel,
                                // جلسة مستعادة: أول قسم مسموح
                                // جذراً (اللوحة لمن يملكها) لا لوحة
                                // محجوبة يعود إليها الرجوع.
                                startDestination = if (authState.isAuthenticated) {
                                    initialRouteFor(authState.currentUser)
                                } else {
                                    Screen.Login.route
                                }
                            )
                            // تنبيه انحراف ساعة الجهاز عن وقت الخادم
                            // (من server_time في ردود المزامنة): اليوم
                            // الفندقي يُحسب بساعة الجهاز بتوقيت عدن،
                            // فانحراف كبير يبدّل يوم العمليات. تنبيه
                            // فقط — لا يوقف العمل ولا المزامنة.
                            val driftWarning =
                                com.marina.marina.presentation.common
                                    .rememberClockDriftWarningMillis()
                            var driftDismissedFor by remember {
                                mutableStateOf<Long?>(null)
                            }
                            if (driftWarning != null &&
                                driftDismissedFor != driftWarning
                            ) {
                                val driftMinutes =
                                    kotlin.math.abs(driftWarning) / 60_000L
                                androidx.compose.material3.AlertDialog(
                                    onDismissRequest = {
                                        driftDismissedFor = driftWarning
                                    },
                                    title = {
                                        androidx.compose.material3.Text(
                                            "ساعة الجهاز غير مضبوطة"
                                        )
                                    },
                                    text = {
                                        androidx.compose.material3.Text(
                                            "ساعة هذا الجهاز تختلف عن وقت " +
                                                "الخادم بنحو $driftMinutes " +
                                                "دقيقة. اليوم الفندقي " +
                                                "(حدّ 14:01 عدن) يُحسب " +
                                                "بساعة الجهاز، فصحّحها " +
                                                "حتى لا تُسجّل العمليات " +
                                                "في يوم فندقي خاطئ."
                                        )
                                    },
                                    confirmButton = {
                                        androidx.compose.material3.TextButton(
                                            onClick = {
                                                driftDismissedFor =
                                                    driftWarning
                                            }
                                        ) {
                                            androidx.compose.material3.Text(
                                                "فهمت"
                                            )
                                        }
                                    }
                                )
                            }
                            if (showTelegramFirstRun &&
                                authState.isAuthenticated &&
                                authState.currentUser
                                    ?.canManageTelegramConfig == true &&
                                telegramAccountKey != null
                            ) {
                                TelegramSetupDialog(
                                    title = "إعداد Telegram (اختياري)",
                                    description = "لا يوجد إعداد Telegram على الخادم بعد. " +
                                        "لإرسال تقرير إقفال اليوم، أدخل Bot Token " +
                                        "وChat ID؛ يُحفظان مشفرين على هذا الجهاز " +
                                        "ويُرفعان للخادم المحمي ليصلا بقية الأجهزة " +
                                        "تلقائيًا. يمكنك التخطي ومتابعة العمل أوفلاين، " +
                                        "ولن يظهر هذا الطلب تلقائيًا بعد الحفظ أو " +
                                        "التخطي؛ يبقى الإعداد متاحًا للمدير من الإعدادات.",
                                    saveLabel = "حفظ ومتابعة",
                                    skipLabel = "تخطي الآن",
                                    onSave = { token, chatId ->
                                        val admin = authState.currentUser
                                        val saveResult = admin?.let {
                                            telegramConfigSync.saveLocalAsManager(
                                                accountId = telegramAccountKey,
                                                canManageConfig =
                                                    it.canManageTelegramConfig,
                                                botToken = token,
                                                chatId = chatId
                                            )
                                        }
                                        val error = saveResult?.userMessage
                                            ?: if (saveResult == null) {
                                                "إعدادات Telegram متاحة لمدير النظام فقط"
                                            } else {
                                                null
                                            }
                                        if (error == null) {
                                            showTelegramFirstRun = false
                                            // PUT فوري؛ فشله يبقي علم المعلّق
                                            // ويعيد المحفّز المحاولة بتراجع.
                                            telegramSyncTrigger++
                                        }
                                        error
                                    },
                                    onSkip = {
                                        telegramSettingsStore.dismissFirstRunPrompt()
                                        showTelegramFirstRun = false
                                    }
                                )
                            }
                        }
                    }
                }
            }
        }
    }
}
