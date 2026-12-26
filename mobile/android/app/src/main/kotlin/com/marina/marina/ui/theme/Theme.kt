package com.marina.marina.ui.theme

import android.app.Activity
import android.content.Context
import android.content.ContextWrapper
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Shapes
import androidx.compose.material3.Typography
import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.runtime.SideEffect
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.luminance
import androidx.compose.ui.graphics.toArgb
import androidx.compose.ui.platform.LocalView
import androidx.core.view.WindowCompat
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.Font
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.a.a.R
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow

// ─────────────────────────────────────────────────────────────────────────────
// Legacy palette — kept for backward compatibility with the ported screens.
// New code should prefer MaterialTheme.colorScheme below.
// ─────────────────────────────────────────────────────────────────────────────

object MarinaPalette {
    // Reference: feat/cloudflare-sync-execution@78c17381 mobile/lib/utils/theme.dart.
    // Legacy names retained to avoid changing screen contracts; values follow MarketKy.
    val Ocean = Color(0xFF242476)
    val OceanDeep = Color(0xFF0A0E2F)
    val OceanNight = Color(0xFF0F172A)
    val OceanMid = Color(0xFF3D3D9E)
    val OceanSoft = Color(0xFFEAEAF2)
    val Brass = Color(0xFFFABA3E)
    val BrassSoft = Color(0xFFFFF3DC)
    val Canvas = Color(0xFFF8F8FC)
    val Paper = Color(0xFFFFFFFF)
    val Ink = Color(0xFF0A0E2F)
    // Darkened from #6C6F8F: secondary text must stay >=4.5:1 even on
    // surfaceVariant (#EAEAF2), where the old value gave only 4.07:1.
    val Muted = Color(0xFF5A5E7D)
    val Neutral = Color(0xFF596978) // WCAG: >=4.5:1 on white
    val NeutralSoft = Color(0xFFEAEAF2)
    val Line = Color(0xFFD3D3E4)
    val LineSoft = Color(0xFFEAEAF2)
    val Success = Color(0xFF256B4D) // WCAG: white text >=4.5:1
    val SuccessDeep = Color(0xFF1D5844)
    val SuccessSoft = Color(0xFFE1F1E8)
    val Warning = Color(0xFF875918)
    val WarningDeep = Color(0xFF704910)
    val WarningSoft = Color(0xFFFAEED8)
    val Danger = Color(0xFFAF3E49)
    val DangerDeep = Color(0xFF852C36)
    val DangerSoft = Color(0xFFFBE7E9)
    val Info = Color(0xFF242476)
    val InfoSoft = Color(0xFFEAEAF2)
    val Violet = Color(0xFF71617E)
    val VioletSoft = Color(0xFFEEEAF1)
    val Slate = Color(0xFF52686B)
    val Walnut = Color(0xFF705B43)
    val WhatsApp = Color(0xFF25D366)
    val WhatsAppDeep = Color(0xFF0E6B3B)
    // Sidebar navy/white overlays (formerly a separate SidebarColors layer).
    val SidebarHeader = Color(0xFF16213C)
    val SidebarCardOverlay = Color(0x14FFFFFF)
    val SidebarDivider = Color(0x1FFFFFFF)
    // نص القائمة الجانبية غير النشط أبيض ناصع (لا 72%): خلفيتها
    // داكنة في الوضعين، وتمييز النشط بخلفية التحديد والخط العريض.
    val SidebarInactive = Color.White
    val SidebarSelected = Color.White.copy(alpha = 0.12f)
    val SidebarLogout = Color(0xFFE4AAA5)
    val SidebarAvatarOverlay = Color(0x33FFFFFF)
    // Snackbar container fills: darker shades keep white-label contrast.
    val SnackbarSuccess = Color(0xFF2E7D32)
    val SnackbarError = Color(0xFFC62828)
    val SnackbarWarning = Color(0xFFAD4B00)
    val SnackbarInfo = Color(0xFF1565C0)
    // Dark-surface semantic text (domain renewal reminder).
    val DangerOnDark = Color(0xFFFFB4AA)
    val InfoOnDark = Color(0xFFBDBDFF)
    // Settings hub section hues, light/dark pairs with checked contrast.
    val SectionPurpleOnDark = Color(0xFFD0BCFF) // 10.63:1 on the dark surface
    val SectionBrownOnDark = Color(0xFFD8BFA3) // 10.27:1 on the dark surface
    val SectionTeal = Color(0xFF00695C) // 6.61:1 on white
    val SectionTealOnDark = Color(0xFF80CBC4) // 9.71:1 on the dark surface
}

/** Dynamic compatibility aliases so legacy screens follow light and dark themes. */
object AppColors {
    /** Deep brand accents reserved for filled controls with white labels. */
    val PrimaryActionColor: Color = MarinaPalette.Ocean
    val SuccessActionColor: Color = MarinaPalette.Success
    val WarningActionColor: Color = MarinaPalette.Warning
    val DangerActionColor: Color = MarinaPalette.Danger

    val PrimaryColor: Color
        @Composable get() = MaterialTheme.colorScheme.primary
    val PrimaryDark: Color
        @Composable get() = MaterialTheme.colorScheme.primaryContainer
    val PrimaryLight: Color
        @Composable get() = MaterialTheme.colorScheme.primaryContainer
    val Secondary: Color
        @Composable get() = MaterialTheme.colorScheme.onSurface
    val AccentColor: Color = MarinaPalette.Brass
    val BackgroundColor: Color
        @Composable get() = MaterialTheme.colorScheme.background
    val SurfaceColor: Color
        @Composable get() = MaterialTheme.colorScheme.surface
    val SuccessColor: Color
        @Composable get() = MaterialTheme.colorScheme.tertiary
    val SuccessContainerColor: Color
        @Composable get() = MaterialTheme.colorScheme.tertiaryContainer
    val DangerContainerColor: Color
        @Composable get() = MaterialTheme.colorScheme.errorContainer
    val WarningContainerColor: Color
        @Composable get() = MaterialTheme.colorScheme.secondaryContainer
    val InfoContainerColor: Color
        @Composable get() = MaterialTheme.colorScheme.primaryContainer
    val DangerColor: Color
        @Composable get() = MaterialTheme.colorScheme.error
    val WarningColor: Color
        @Composable get() = if (MaterialTheme.colorScheme.background.luminance() > 0.5f) {
            MarinaPalette.Warning // Gold remains decorative; small warning text needs contrast.
        } else MaterialTheme.colorScheme.secondary
    val InfoColor: Color
        @Composable get() = MaterialTheme.colorScheme.primary
    val TextPrimary: Color
        @Composable get() = MaterialTheme.colorScheme.onSurface
    val TextSecondary: Color
        @Composable get() = MaterialTheme.colorScheme.onSurfaceVariant
    val LightGray: Color
        @Composable get() = MaterialTheme.colorScheme.surfaceVariant
    val MediumGray: Color
        @Composable get() = MaterialTheme.colorScheme.onSurfaceVariant
    val DarkGray: Color
        @Composable get() = MaterialTheme.colorScheme.onSurface
    val CardBackground: Color
        @Composable get() = MaterialTheme.colorScheme.surface
    val DividerColor: Color
        @Composable get() = MaterialTheme.colorScheme.outlineVariant
    val SidebarColor: Color
        @Composable get() = MaterialTheme.colorScheme.primaryContainer
    val SidebarAccent: Color
        @Composable get() = MaterialTheme.colorScheme.primary
    val AccentSoft: Color
        @Composable get() = MaterialTheme.colorScheme.secondaryContainer
}

// ─────────────────────────────────────────────────────────────────────────────
// MarketKy reference — indigo, soft lavender borders and navy surfaces.
// ─────────────────────────────────────────────────────────────────────────────

val MarinaLightColorScheme = lightColorScheme(
    primary = MarinaPalette.Ocean,
    onPrimary = Color(0xFFFFFFFF),
    primaryContainer = MarinaPalette.OceanSoft,
    onPrimaryContainer = MarinaPalette.OceanDeep,
    secondary = MarinaPalette.Brass,
    onSecondary = MarinaPalette.Ink,
    secondaryContainer = MarinaPalette.BrassSoft,
    onSecondaryContainer = Color(0xFF45351A),
    tertiary = MarinaPalette.Success,
    onTertiary = Color(0xFFFFFFFF),
    tertiaryContainer = MarinaPalette.SuccessSoft,
    onTertiaryContainer = Color(0xFF183F31),
    surface = MarinaPalette.Paper,
    onSurface = MarinaPalette.Ink,
    surfaceVariant = MarinaPalette.LineSoft,
    onSurfaceVariant = MarinaPalette.Muted,
    surfaceTint = MarinaPalette.Ocean,
    inverseSurface = MarinaPalette.Ink,
    inverseOnSurface = MarinaPalette.Canvas,
    inversePrimary = Color(0xFFBDBDFF),
    outline = Color(0xFF666680), // WCAG: >=4.5:1 on white
    outlineVariant = MarinaPalette.Line,
    background = MarinaPalette.Canvas,
    onBackground = MarinaPalette.Ink,
    error = MarinaPalette.Danger,
    onError = Color(0xFFFFFFFF),
    errorContainer = MarinaPalette.DangerSoft,
    onErrorContainer = Color(0xFF5C2522),
    scrim = Color(0xFF000000)
)

val MarinaDarkColorScheme = darkColorScheme(
    primary = Color(0xFFBDBDFF),
    onPrimary = MarinaPalette.OceanDeep,
    primaryContainer = Color(0xFF29295C),
    // Owner directive: night-mode text is bright pure white. Every dark
    // container below is dark enough for white at >=8.5:1 (see contrast test).
    onPrimaryContainer = Color(0xFFFFFFFF),
    secondary = MarinaPalette.Brass,
    onSecondary = Color(0xFF32250D),
    secondaryContainer = Color(0xFF5A4727),
    onSecondaryContainer = Color(0xFFFFFFFF),
    tertiary = Color(0xFF9BD0B1),
    onTertiary = Color(0xFF15392D),
    tertiaryContainer = Color(0xFF204B3B),
    onTertiaryContainer = Color(0xFFFFFFFF),
    surface = Color(0xFF11142B),
    onSurface = Color(0xFFFFFFFF),
    surfaceVariant = Color(0xFF20233C),
    // Near-pure white: a whisper of hierarchy below primary text, still 14:1+.
    onSurfaceVariant = Color(0xFFF5F5FA),
    surfaceTint = Color(0xFFBDBDFF),
    inverseSurface = Color(0xFFFFFFFF),
    inverseOnSurface = Color(0xFF20233C),
    inversePrimary = MarinaPalette.Ocean,
    outline = Color(0xFF8A8AA8),
    outlineVariant = Color(0xFF2A2D4A),
    background = Color(0xFF0A0E2F),
    onBackground = Color(0xFFFFFFFF),
    error = Color(0xFFFFB4AA),
    onError = Color(0xFF5C2522),
    errorContainer = Color(0xFF7A3935),
    onErrorContainer = Color(0xFFFFFFFF),
    scrim = Color(0xFF000000)
)

// ─────────────────────────────────────────────────────────────────────────────
// Typography — bundled Cairo for every Material role; Arabic tracking stays natural,
// body text keeps a comfortable 24sp line height for Arabic readability.
// ─────────────────────────────────────────────────────────────────────────────

// Owner directive (2026-12-22): screen font is Cairo. Static instances
// (400/500/600/700, slnt=0) generated from the official Google Fonts variable
// font Cairo[slnt,wght].ttf v3.130 (SIL OFL 1.1); PDF export keeps its
// Dart-parity Noto Naskh Arabic and is unaffected.
/** Bundled Cairo: regular, medium, semibold, bold; version chips use monospace. */
val CairoFamily = FontFamily(
    Font(R.font.cairo_regular, FontWeight.Normal),
    Font(R.font.cairo_medium, FontWeight.Medium),
    Font(R.font.cairo_semibold, FontWeight.SemiBold),
    Font(R.font.cairo_bold, FontWeight.Bold)
)

val AppTypography = Typography(
    displayLarge = TextStyle(
        fontFamily = CairoFamily,
        fontWeight = FontWeight.Normal,
        fontSize = 57.sp,
        lineHeight = 64.sp,
        letterSpacing = 0.sp, // Arabic: never tighten tracking
        color = Color.Unspecified
    ),
    displayMedium = TextStyle(fontFamily = CairoFamily, fontSize = 45.sp, lineHeight = 52.sp),
    displaySmall = TextStyle(fontFamily = CairoFamily, fontSize = 36.sp, lineHeight = 44.sp),
    headlineLarge = TextStyle(
        fontFamily = CairoFamily,
        fontWeight = FontWeight.W700,
        fontSize = 32.sp,
        lineHeight = 40.sp,
        color = Color.Unspecified
    ),
    headlineMedium = TextStyle(
        fontFamily = CairoFamily,
        fontWeight = FontWeight.W700,
        fontSize = 28.sp,
        lineHeight = 36.sp,
        color = Color.Unspecified
    ),
    headlineSmall = TextStyle(
        fontFamily = CairoFamily,
        fontWeight = FontWeight.W700,
        fontSize = 24.sp,
        lineHeight = 32.sp,
        color = Color.Unspecified
    ),
    titleLarge = TextStyle(
        fontFamily = CairoFamily,
        fontWeight = FontWeight.W700,
        fontSize = 18.sp,
        lineHeight = 26.sp,
        color = Color.Unspecified
    ),
    titleMedium = TextStyle(
        fontFamily = CairoFamily,
        fontWeight = FontWeight.SemiBold,
        fontSize = 16.sp,
        lineHeight = 24.sp,
        color = Color.Unspecified
    ),
    titleSmall = TextStyle(
        fontFamily = CairoFamily,
        fontWeight = FontWeight.Bold,
        fontSize = 14.sp,
        lineHeight = 22.sp,
        color = Color.Unspecified
    ),
    bodyLarge = TextStyle(
        fontFamily = CairoFamily,
        fontWeight = FontWeight.Normal,
        fontSize = 16.sp,
        lineHeight = 24.sp,
        letterSpacing = 0.sp,
        color = Color.Unspecified
    ),
    bodyMedium = TextStyle(
        fontFamily = CairoFamily,
        fontWeight = FontWeight.Normal,
        fontSize = 14.sp,
        lineHeight = 22.sp,
        color = Color.Unspecified
    ),
    bodySmall = TextStyle(
        fontFamily = CairoFamily,
        fontWeight = FontWeight.Normal,
        fontSize = 12.sp,
        lineHeight = 18.sp,
        color = Color.Unspecified
    ),
    labelLarge = TextStyle(
        fontFamily = CairoFamily,
        fontWeight = FontWeight.Bold,
        fontSize = 14.sp,
        lineHeight = 20.sp,
        color = Color.Unspecified
    ),
    labelMedium = TextStyle(
        fontFamily = CairoFamily,
        fontWeight = FontWeight.Medium,
        fontSize = 12.sp,
        lineHeight = 18.sp,
        color = Color.Unspecified
    ),
    labelSmall = TextStyle(
        fontFamily = CairoFamily,
        fontWeight = FontWeight.Medium,
        fontSize = 11.sp,
        lineHeight = 16.sp,
        letterSpacing = 0.sp,
        color = Color.Unspecified
    )
)

// ─────────────────────────────────────────────────────────────────────────────
// Design tokens (Agentman App Styleguide principles, adapted to Marina):
// one token system, one primitive per role, dense information-first layout,
// restraint over decoration. 4dp spacing grid; radius capped at 16dp so
// dialogs/sheets/cards share one calm corner language (no over-rounding).
// Room-status colors are NOT tokens here and stay exactly as the owner set.
// ─────────────────────────────────────────────────────────────────────────────

/** 4dp spacing grid: xs 4, sm 8, md 12, lg 16, xl 24. */
object MarinaSpacing {
    val xs = 4.dp
    val sm = 8.dp
    val md = 12.dp
    val lg = 16.dp
    val xl = 24.dp

    // Semantic margins (priority: content first, chrome last): screens
    // breathe at lg, sections separate at xl, dense lists/cards at md,
    // related rows at sm. One name per role so margins stop drifting.
    val screen = lg
    val section = xl
    val card = md
    val listGap = sm
    val inlineGap = xs
}

/** Radius scale: controls 8dp, cards 12dp, panels/dialogs/sheets 16dp. */
object MarinaRadius {
    val control = 8.dp
    val card = 12.dp
    val panel = 16.dp
}

val MarinaShapes = Shapes(
    extraSmall = RoundedCornerShape(MarinaSpacing.xs),
    small = RoundedCornerShape(MarinaRadius.control),
    medium = RoundedCornerShape(MarinaRadius.card),
    large = RoundedCornerShape(MarinaRadius.panel),
    // Material3 dialogs/sheets read extraLarge: 16dp, not the 24dp default,
    // so every AlertDialog in the app tightens without touching call sites.
    extraLarge = RoundedCornerShape(MarinaRadius.panel)
)

val AppShapes = MarinaShapes.medium

// ─────────────────────────────────────────────────────────────────────────────
// Theme entry point
// ─────────────────────────────────────────────────────────────────────────────

/**
 * ✅ (2026-09-24) تفضيل الوضع الداكن — نظير themeSettingsProvider في Dart
 * (settings_screen.dart): مفتاح 'المظهر الداكن' في حوار إعدادات التطبيق
 * يتحكم بثيم كل الشاشات عبر [MarinaTheme] الافتراضي.
 */
object ThemePrefs {
    private const val PREFS_NAME = "marina_theme_prefs"
    private const val KEY_DARK_MODE = "dark_mode"

    private val _isDark = MutableStateFlow(false)

    /** الوضع الداكن الحالي (يُحمّل من التفضيلات عند أول استخدام). */
    val isDark: StateFlow<Boolean> = _isDark.asStateFlow()

    /** قراءة القيمة المحفوظة وتحديث الحالة — تُستدعى عند أول تركيب. */
    fun load(context: Context, systemDark: Boolean): Boolean {
        val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        val value = if (prefs.contains(KEY_DARK_MODE)) {
            prefs.getBoolean(KEY_DARK_MODE, systemDark)
        } else {
            systemDark
        }
        _isDark.value = value
        return value
    }

    /** حفظ القيمة وبثّها فوراً لكل الشاشات. */
    fun setDark(context: Context, dark: Boolean) {
        context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            .edit().putBoolean(KEY_DARK_MODE, dark).apply()
        _isDark.value = dark
    }
}

/** Resolve the hosting Activity through Compose's possible context wrappers. */
private tailrec fun Context.findActivity(): Activity? = when (this) {
    is Activity -> this
    is ContextWrapper -> baseContext.findActivity()
    else -> null
}

/** مصدر الوضع: تفضيل المستخدم إن وُجد وإلا إعداد النظام (نفس Dart). */
@Composable
private fun rememberThemeSetting(): Boolean {
    val context = LocalContext.current
    val systemDark = isSystemInDarkTheme()
    // Load synchronously on first composition: seeding from the system
    // setting and correcting in an effect flashed the wrong theme.
    var dark by remember(context) { mutableStateOf(ThemePrefs.load(context, systemDark)) }
    LaunchedEffect(context) {
        ThemePrefs.isDark.collect { dark = it }
    }
    return dark
}

@Composable
// التلوين الصريح لشريطي النظام مقصود (سلوك Dart المرجعي)؛ واجهات API 35
// تُبقيهما فعّالَين مع targetSdk 35، والبديل الحديث (edge-to-edge +
// WindowInsets) يغيّر سلوك الواجهة ويُعالج في مهمة مستقلة — نكتم تحذير
// الإهمال بوعي هنا فقط.
@Suppress("DEPRECATION")
fun MarinaTheme(
    darkTheme: Boolean = rememberThemeSetting(),
    content: @Composable () -> Unit
) {
    val colorScheme = if (darkTheme) MarinaDarkColorScheme else MarinaLightColorScheme
    val view = LocalView.current

    SideEffect {
        val window = view.context.findActivity()?.window
        if (window != null) {
            val systemBarColor = colorScheme.background.toArgb()
            window.statusBarColor = systemBarColor
            window.navigationBarColor = systemBarColor
            val insetsController = WindowCompat.getInsetsController(window, view)
            insetsController.isAppearanceLightStatusBars = !darkTheme
            insetsController.isAppearanceLightNavigationBars = !darkTheme
        }
    }

    MaterialTheme(
        colorScheme = colorScheme,
        typography = AppTypography,
        shapes = MarinaShapes,
        content = content
    )
}

// CI rerun marker 2026-12-23
