package com.marina.marina.ui.theme

import androidx.compose.material3.ColorScheme
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.luminance
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/**
 * ✅ (2026-12-18) فحص تباين آلي لشاشة الإعدادات بالوضعين الفاتح والداكن.
 *
 * لماذا حسابي لا `enableAccessibilityChecks()`: تلك الواجهة تعمل في
 * اختبارات واجهة مُجهّزة (androidTest) على محاكي/جهاز، وCI المشروع
 * يشغّل `testDebugUnitTest` فقط — فاختبار مُجهّز لن يُشغَّل أبداً.
 * هذا الاختبار يفحص أزواج الألوان الفعلية التي ترسمها الشاشة
 * (SettingsScreen + MarinaStatCard/MarinaStatusChip/MarinaSectionHeader)
 * بنسب WCAG: نص صغير ≥4.5:1، أيقونات (غير نص) ≥3:1. الفرق عن فحص
 * ATF الحقيقي: لا يرى التخطيط الفعلي ولا أحجام اللمس ولا ترتيب
 * التركيز — يثبت التباين وحده، وهو المطلوب هنا.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class SettingsContrastTest {

    private fun contrast(a: Color, b: Color): Double {
        val light = maxOf(a.luminance(), b.luminance()).toDouble()
        val dark = minOf(a.luminance(), b.luminance()).toDouble()
        return (light + 0.05) / (dark + 0.05)
    }

    /** حاوية الأيقونة في GridCard: لون العنصر بشفافية 0.12 فوق البطاقة. */
    private fun tintedCircle(icon: Color, surface: Color): Color = Color(
        red = icon.red * 0.12f + surface.red * 0.88f,
        green = icon.green * 0.12f + surface.green * 0.88f,
        blue = icon.blue * 0.12f + surface.blue * 0.88f
    )

    private fun assertPairs(
        theme: String,
        textPairs: List<Pair<String, Pair<Color, Color>>>,
        iconPairs: List<Pair<String, Pair<Color, Color>>>
    ) {
        textPairs.forEach { (name, pair) ->
            val ratio = contrast(pair.first, pair.second)
            assertTrue(
                "$theme settings text '$name' contrast is $ratio, expected at least 4.5:1",
                ratio >= 4.5
            )
        }
        iconPairs.forEach { (name, pair) ->
            val ratio = contrast(pair.first, pair.second)
            assertTrue(
                "$theme settings icon '$name' contrast is $ratio, expected at least 3:1",
                ratio >= 3.0
            )
        }
    }

    private fun checkTheme(
        theme: String,
        scheme: ColorScheme,
        // DartColors في SettingsScreen (خاصة وقراءاتها @Composable):
        // أزواجها الفاتحة/الداكنة منسوخة هنا حرفياً — حدّثها معها.
        purple: Color,
        brown: Color,
        teal: Color,
        warning: Color
    ) {
        val textPairs = listOf(
            // عناوين البطاقات والأقسام والحوارات (TextPrimary على surface)
            "title" to (scheme.onSurface to scheme.surface),
            "title on background" to (scheme.onSurface to scheme.background),
            // أوصاف البطاقات والأقسام ونصوص الحوار الثانوية (TextSecondary)
            "subtitle" to (scheme.onSurfaceVariant to scheme.surface),
            "subtitle on background" to (scheme.onSurfaceVariant to scheme.background),
            // قيم بطاقات الإحصاء (MarinaTone.strong على surface)
            "stat primary" to (scheme.primary to scheme.surface),
            "stat success" to (scheme.tertiary to scheme.surface),
            "stat warning" to (warning to scheme.surface),
            "stat neutral" to (scheme.onSurfaceVariant to scheme.surface),
            // شارة عدّاد القسم (MarinaStatusChip بنغمة Primary)
            "count chip" to (scheme.onPrimaryContainer to scheme.primaryContainer)
        )
        val iconColors = listOf(
            "blue" to scheme.primary,
            "green" to scheme.tertiary,
            "indigo" to scheme.onPrimaryContainer,
            "amber/warning" to warning,
            "grey" to scheme.onSurfaceVariant,
            "danger" to scheme.error,
            "purple" to purple,
            "brown" to brown,
            "teal" to teal
        )
        val iconPairs = iconColors.flatMap { (name, color) ->
            listOf(
                "$name on tinted circle" to (color to tintedCircle(color, scheme.surface)),
                "$name on surface" to (color to scheme.surface)
            )
        }
        assertPairs(theme, textPairs, iconPairs)
    }

    @Test
    fun settingsScreenContrastInLightTheme() {
        checkTheme(
            theme = "light",
            scheme = MarinaLightColorScheme,
            purple = Color(0xFF71617E),
            brown = Color(0xFF705B43),
            teal = Color(0xFF00695C),
            // AppColors.WarningColor فاتحاً = MarinaPalette.Warning
            warning = MarinaPalette.Warning
        )
    }

    @Test
    fun settingsScreenContrastInDarkTheme() {
        checkTheme(
            theme = "dark",
            scheme = MarinaDarkColorScheme,
            purple = Color(0xFFD0BCFF),
            brown = Color(0xFFD8BFA3),
            teal = Color(0xFF80CBC4),
            // AppColors.WarningColor داكناً = secondary (Brass)
            warning = MarinaDarkColorScheme.secondary
        )
    }
}
