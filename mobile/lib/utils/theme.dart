import 'package:flutter/material.dart';

// ═══════════════════════════════════════════════════════════════════════════
// MarketKy Theme — مستوحى من https://github.com/mrezkys/marketky
// ═══════════════════════════════════════════════════════════════════════════
//
// لوحة الألوان:
//   Primary     : #242476 (Indigo عميق — اللون الأساسي)
//   PrimarySoft : #EAEAF2 (لافندر فاتح — خلفيات ناعمة)
//   Secondary   : #0A0E2F (كحلي داكن — نص/أسطح داكنة)
//   Accent      : #FABA3E (ذهبي — إبرازات)
//   Border      : #D3D3E4 (رمادي لافندر — فواصل)
//
// الخطوط: Nunito (body) + Poppins (headings) — نُبقي Tajawal للعربية
// ═══════════════════════════════════════════════════════════════════════════

class AppColors {
  // ─── Primary: MarketKy Indigo #242476 ────────────────────────────────
  static const Color primaryColor = Color(0xFF242476); // MarketKy primary
  static const Color primaryDark = Color(0xFF3D3D9E); // أخف للوضع الداكن
  static const Color primaryLight = Color(0xFFEAEAF2); // MarketKy primarySoft

  // ─── Background colors ───────────────────────────────────────────────
  static const Color backgroundColor = Color(0xFFF8F8FC); // أبيض مائل لللافندر
  static const Color surfaceColor = Color(0xFFFFFFFF);

  // ─── Text colors ─────────────────────────────────────────────────────
  static const Color textPrimary = Color(0xFF0A0E2F); // MarketKy secondary
  static const Color textSecondary = Color(
    0xFF5A5E7D,
  ); // = Kotlin Muted, >=4.5:1

  // ─── Status colors ───────────────────────────────────────────────────
  static const Color successColor = Color(0xFF2E7D5B);
  static const Color dangerColor = Color(0xFFE5484D);
  static const Color warningColor = Color(0xFFFABA3E); // MarketKy accent
  static const Color infoColor = Color(0xFF242476); // نفس primary

  // ─── Gray colors ─────────────────────────────────────────────────────
  static const Color lightGray = Color(0xFFEAEAF2); // primarySoft
  static const Color mediumGray = Color(0xFF5A5E7D); // = textSecondary
  static const Color darkGray = Color(0xFF0A0E2F); // secondary

  // ─── Card and component colors ───────────────────────────────────────
  static const Color cardBackground = Colors.white;
  static const Color dividerColor = Color(0xFFD3D3E4); // MarketKy border

  // ─── Admin sidebar colors ────────────────────────────────────────────
  static const Color sidebarColor = Color(0xFF0A0E2F); // MarketKy secondary
  static const Color sidebarAccent = Color(0xFF242476); // MarketKy primary

  // ─── MarketKy accent (جديد) ──────────────────────────────────────────
  static const Color accentColor = Color(0xFFFABA3E); // MarketKy accent
  static const Color accentSoft = Color(0xFFFFF3DC); // accent فاتح

  // ─── Room status (owner constants, never change) ─────────────────────
  // Single registry mirroring Kotlin RoomWithPaymentStatus; screens and
  // widgets import these instead of generic Colors.green/red/orange.
  static const Color roomVacant = Color(0xFF43A047);
  static const Color roomOccupied = Color(0xFFE53935);
  static const Color roomMaintenance = Color(0xFFFB8C00);
  static const Color roomLate22 = Color(0xFFFF9800);
  static const Color roomOverdue = Color(0xFFC62828);
  static const Color roomUnregistered = Color(0xFFBDBDBD);
}

/// Design tokens (Agentman App Styleguide principles, adapted to Marina):
/// one token system, one primitive per role, dense information-first layout,
/// restraint over decoration. 4px spacing grid; radius capped at 16 so
/// dialogs/sheets/cards share one calm corner language (no over-rounding).
/// Room-status colors are NOT tokens here and stay exactly as the owner set.
class MarinaSpacing {
  static const double xs = 4;
  static const double sm = 8;
  static const double md = 12;
  static const double lg = 16;
  static const double xl = 24;

  // Semantic margins (priority: content first, chrome last), mirroring
  // Kotlin: screens breathe at lg, sections separate at xl, dense
  // lists/cards at md, related rows at sm.
  static const double screen = lg;
  static const double section = xl;
  static const double card = md;
  static const double listGap = sm;
  static const double inlineGap = xs;
}

class MarinaRadius {
  static const double control = 8;
  static const double card = 12;
  static const double panel = 16;
}

/// One minimum touch target for every interactive role (buttons, icon
/// buttons, chips, tappable cards): 44 logical px, applied from the theme
/// so screens never invent their own smaller target.
class MarinaTouchTarget {
  static const double min = 44;
}

/// Unified Arabic text scale (Agentman styleguide: one type system, clear
/// hierarchy, dense but readable). Sizes mirror the Kotlin Material roles
/// (title 18/16/14, body 16/14/12, label 14/12/11) so both clients order
/// text the same way; line heights give Arabic ascenders/descenders room
/// without loosening dense lists. Dark text stays bright white per owner.
TextTheme _marinaTextTheme(Color primary, Color secondary) {
  TextStyle style(
    double size,
    double height,
    FontWeight weight, [
    Color? color,
  ]) => TextStyle(
    fontFamily: 'Tajawal',
    fontSize: size,
    height: height,
    fontWeight: weight,
    color: color ?? primary,
    letterSpacing: 0,
  );
  return TextTheme(
    displayLarge: style(57, 64 / 57, FontWeight.w400),
    displayMedium: style(45, 52 / 45, FontWeight.w400),
    displaySmall: style(36, 44 / 36, FontWeight.w400),
    headlineLarge: style(32, 40 / 32, FontWeight.w700),
    headlineMedium: style(28, 36 / 28, FontWeight.w700),
    headlineSmall: style(24, 32 / 24, FontWeight.w700),
    titleLarge: style(18, 26 / 18, FontWeight.w700),
    titleMedium: style(16, 24 / 16, FontWeight.w600),
    titleSmall: style(14, 22 / 14, FontWeight.w700),
    bodyLarge: style(16, 24 / 16, FontWeight.w400),
    bodyMedium: style(14, 22 / 14, FontWeight.w400),
    bodySmall: style(12, 18 / 12, FontWeight.w400, secondary),
    labelLarge: style(14, 20 / 14, FontWeight.w700),
    labelMedium: style(12, 18 / 12, FontWeight.w500, secondary),
    labelSmall: style(11, 16 / 11, FontWeight.w500, secondary),
  );
}

ThemeData buildTheme() {
  final base = ThemeData(
    useMaterial3: false, // Use Material 2 for better Bootstrap compatibility
    brightness: Brightness.light,
    primarySwatch: _createMaterialColor(AppColors.primaryColor),
    fontFamily: 'Tajawal',
    scaffoldBackgroundColor: AppColors.backgroundColor,
  );

  return base.copyWith(
    primaryColor: AppColors.primaryColor,
    textTheme: _marinaTextTheme(AppColors.textPrimary, const Color(0xFF5A5E7D)),
    colorScheme: const ColorScheme.light(
      primary: AppColors.primaryColor,
      secondary: AppColors.accentColor,
      error: AppColors.dangerColor,
      // مطابق للقيمة الافتراضية، لكن نُبقيه صراحةً للقراءة (نص أبيض على اللون الأساسي).
      onPrimary: Colors.white, // ignore: avoid_redundant_argument_values
      onSecondary: Color(0xFF0A0E2F),
      onSurface: AppColors.textPrimary,
      surfaceContainerHighest: Color(0xFFEAEAF2), // = Kotlin LineSoft
      onSurfaceVariant: Color(0xFF5A5E7D), // = Kotlin Muted
      outline: Color(0xFF666680), // = Kotlin outline
      outlineVariant: AppColors.dividerColor,
      // مطابق للقيمة الافتراضية حاليًا (أبيض)، لكن نُبقي الإشارة إلى
      // AppColors.surfaceColor لضمان تبعية الثيم لأي تغيير مستقبلي على هذا الثابت الدلالي.
      surface:
          AppColors.surfaceColor, // ignore: avoid_redundant_argument_values
    ),

    // AppBar theme — MarketKy style: خلفية بيضاء + نص كحلي
    appBarTheme: const AppBarTheme(
      backgroundColor: Colors.white,
      foregroundColor: AppColors.textPrimary,
      elevation: 0,
      centerTitle: false,
      titleTextStyle: TextStyle(
        fontSize: 18,
        fontWeight: FontWeight.w700,
        color: AppColors.textPrimary,
        fontFamily: 'Tajawal',
      ),
      iconTheme: IconThemeData(color: AppColors.primaryColor),
    ),

    // Card theme — MarketKy style: حواف 12 + حدود لافندر
    cardTheme: const CardThemeData(
      color: AppColors.cardBackground,
      elevation: 0,
      margin: EdgeInsets.symmetric(
        horizontal: MarinaSpacing.sm,
        vertical: MarinaSpacing.xs,
      ),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.all(Radius.circular(MarinaRadius.card)),
        side: BorderSide(color: AppColors.dividerColor),
      ),
    ),

    // Button themes — MarketKy style
    elevatedButtonTheme: ElevatedButtonThemeData(
      style: ElevatedButton.styleFrom(
        backgroundColor: AppColors.primaryColor,
        foregroundColor: Colors.white,
        elevation: 0,
        padding: const EdgeInsets.symmetric(
          horizontal: MarinaSpacing.lg,
          vertical: MarinaSpacing.md,
        ),
        minimumSize: const Size(64, MarinaTouchTarget.min),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(MarinaRadius.control),
        ),
        textStyle: const TextStyle(
          fontWeight: FontWeight.w700,
          fontSize: 14,
          fontFamily: 'Tajawal',
        ),
      ),
    ),

    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
        foregroundColor: AppColors.primaryColor,
        side: const BorderSide(color: AppColors.primaryColor),
        padding: const EdgeInsets.symmetric(
          horizontal: MarinaSpacing.lg,
          vertical: MarinaSpacing.md,
        ),
        minimumSize: const Size(64, MarinaTouchTarget.min),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(MarinaRadius.control),
        ),
        textStyle: const TextStyle(
          fontWeight: FontWeight.w700,
          fontSize: 14,
          fontFamily: 'Tajawal',
        ),
      ),
    ),

    // Input theme — MarketKy border
    inputDecorationTheme: const InputDecorationTheme(
      border: OutlineInputBorder(
        borderRadius: BorderRadius.all(Radius.circular(MarinaRadius.control)),
        borderSide: BorderSide(color: AppColors.dividerColor),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.all(Radius.circular(MarinaRadius.control)),
        borderSide: BorderSide(color: AppColors.dividerColor),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.all(Radius.circular(MarinaRadius.control)),
        borderSide: BorderSide(color: AppColors.primaryColor, width: 2),
      ),
      contentPadding: EdgeInsets.symmetric(
        horizontal: MarinaSpacing.md,
        vertical: MarinaSpacing.md,
      ),
      labelStyle: TextStyle(color: AppColors.textSecondary),
      hintStyle: TextStyle(color: AppColors.textSecondary),
    ),

    // Table theme
    dataTableTheme: const DataTableThemeData(
      headingRowColor: WidgetStatePropertyAll(AppColors.primaryColor),
      headingTextStyle: TextStyle(
        color: Colors.white,
        fontWeight: FontWeight.w700,
        fontSize: 14,
        fontFamily: 'Tajawal',
      ),
      dataTextStyle: TextStyle(
        color: AppColors.textPrimary,
        fontSize: 14,
        fontFamily: 'Tajawal',
      ),
      columnSpacing: 24,
      horizontalMargin: MarinaSpacing.screen,
      dataRowMinHeight: 48,
    ),

    // List tile theme
    listTileTheme: const ListTileThemeData(
      contentPadding: EdgeInsets.symmetric(
        horizontal: MarinaSpacing.screen,
        vertical: MarinaSpacing.xs,
      ),
      dense: true,
      iconColor: AppColors.primaryColor,
      textColor: AppColors.textPrimary,
    ),

    // Divider color — MarketKy border
    dividerColor: AppColors.dividerColor,

    // سطح المكتب: حوارات وSheets بعرض مقروء لا تتمدد على كامل
    // نافذة Windows، وأزرار نصية/ممتلئة بنفس حد اللمس والمؤشر.
    dialogTheme: const DialogThemeData(
      titleTextStyle: TextStyle(
        fontFamily: 'Tajawal',
        fontSize: 18,
        height: 26 / 18,
        fontWeight: FontWeight.w700,
        color: AppColors.textPrimary,
      ),
      contentTextStyle: TextStyle(
        fontFamily: 'Tajawal',
        fontSize: 14,
        height: 22 / 14,
        color: AppColors.textPrimary,
      ),
      constraints: BoxConstraints(maxWidth: 640),
      insetPadding: EdgeInsets.symmetric(
        horizontal: MarinaSpacing.screen,
        vertical: MarinaSpacing.section,
      ),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.all(Radius.circular(MarinaRadius.panel)),
      ),
    ),
    bottomSheetTheme: const BottomSheetThemeData(
      constraints: BoxConstraints(maxWidth: 760),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(
          top: Radius.circular(MarinaRadius.panel),
        ),
      ),
    ),
    scrollbarTheme: const ScrollbarThemeData(
      interactive: true,
      thickness: WidgetStatePropertyAll(10),
      radius: Radius.circular(MarinaRadius.control),
      mainAxisMargin: 4,
      crossAxisMargin: 4,
    ),
    textButtonTheme: TextButtonThemeData(
      style: TextButton.styleFrom(
        minimumSize: const Size(64, MarinaTouchTarget.min),
        textStyle: const TextStyle(
          fontWeight: FontWeight.w700,
          fontSize: 14,
          fontFamily: 'Tajawal',
        ),
      ),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        minimumSize: const Size(64, MarinaTouchTarget.min),
        textStyle: const TextStyle(
          fontWeight: FontWeight.w700,
          fontSize: 14,
          fontFamily: 'Tajawal',
        ),
      ),
    ),
    iconButtonTheme: IconButtonThemeData(
      style: IconButton.styleFrom(
        minimumSize: const Size(MarinaTouchTarget.min, MarinaTouchTarget.min),
      ),
    ),

    visualDensity: VisualDensity.adaptivePlatformDensity,
  );
}

ThemeData buildDarkTheme() {
  // ✅ MarketKy dark mode: كحلي داكن (#0A0E2F) + indigo أخف
  const darkPrimary = AppColors.primaryDark; // #3D3D9E
  const darkSurface = Color(0xFF11142B); // كحلي داكن للأسطح
  const darkBackground = Color(0xFF0A0E2F); // خلفية كحلي
  const darkInputBorder = Color(0xFF2A2D4A); // حدود داكنة
  const darkAccent = AppColors.accentColor; // #FABA3E

  final base = ThemeData(
    useMaterial3: false,
    brightness: Brightness.dark,
    primarySwatch: _createMaterialColor(darkPrimary),
    fontFamily: 'Tajawal',
    scaffoldBackgroundColor: darkBackground,
  );

  return base.copyWith(
    primaryColor: darkPrimary,
    // أبيض ناصع ليلًا، والثانوي قريب منه بهرمية خفيفة فقط.
    textTheme: _marinaTextTheme(Colors.white, const Color(0xFFF5F5FA)),
    colorScheme: const ColorScheme.dark(
      primary: darkPrimary,
      secondary: darkAccent,
      surface: darkSurface,
      error: Color(0xFFF25555),
      onPrimary: Colors.white,
      onSecondary: Color(0xFF0A0E2F),
      // نص ليلي أبيض ناصع بأمر المالك، صراحةً لا اعتمادًا على الافتراضي.
      onSurface: Colors.white, // ignore: avoid_redundant_argument_values
      surfaceContainerHighest: Color(
        0xFF20233C,
      ), // = Kotlin dark surfaceVariant
      // Near-pure white secondary text at night (owner: bright white).
      onSurfaceVariant: Color(0xFFF5F5FA),
      outline: Color(0xFF8A8AA8), // = Kotlin dark outline
      outlineVariant: Color(0xFF2A2D4A),
      onError: Colors.white,
    ),

    // Dark AppBar — MarketKy style: خلفية كحلي + نص فاتح
    appBarTheme: const AppBarTheme(
      backgroundColor: darkBackground,
      foregroundColor: Colors.white,
      elevation: 0,
      centerTitle: false,
      titleTextStyle: TextStyle(
        fontSize: 18,
        fontWeight: FontWeight.w700,
        color: Colors.white,
        fontFamily: 'Tajawal',
      ),
      iconTheme: IconThemeData(color: darkAccent),
    ),

    // Dark cards — MarketKy style: حواف 12 + حدود داكنة
    cardTheme: const CardThemeData(
      color: darkSurface,
      elevation: 0,
      margin: EdgeInsets.symmetric(
        horizontal: MarinaSpacing.sm,
        vertical: MarinaSpacing.xs,
      ),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.all(Radius.circular(MarinaRadius.card)),
        side: BorderSide(color: darkInputBorder),
      ),
    ),

    // Dark elevated buttons
    elevatedButtonTheme: ElevatedButtonThemeData(
      style: ElevatedButton.styleFrom(
        backgroundColor: darkPrimary,
        foregroundColor: Colors.white,
        elevation: 0,
        padding: const EdgeInsets.symmetric(
          horizontal: MarinaSpacing.lg,
          vertical: MarinaSpacing.md,
        ),
        minimumSize: const Size(64, MarinaTouchTarget.min),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(MarinaRadius.control),
        ),
        textStyle: const TextStyle(
          fontWeight: FontWeight.w700,
          fontSize: 14,
          fontFamily: 'Tajawal',
        ),
      ),
    ),

    // Dark outlined buttons
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
        foregroundColor: darkPrimary,
        side: const BorderSide(color: darkPrimary),
        padding: const EdgeInsets.symmetric(
          horizontal: MarinaSpacing.lg,
          vertical: MarinaSpacing.md,
        ),
        minimumSize: const Size(64, MarinaTouchTarget.min),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(MarinaRadius.control),
        ),
        textStyle: const TextStyle(
          fontWeight: FontWeight.w700,
          fontSize: 14,
          fontFamily: 'Tajawal',
        ),
      ),
    ),

    // Dark inputs
    inputDecorationTheme: const InputDecorationTheme(
      border: OutlineInputBorder(
        borderRadius: BorderRadius.all(Radius.circular(MarinaRadius.control)),
        borderSide: BorderSide(color: darkInputBorder),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.all(Radius.circular(MarinaRadius.control)),
        borderSide: BorderSide(color: darkInputBorder),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.all(Radius.circular(MarinaRadius.control)),
        borderSide: BorderSide(color: darkPrimary, width: 2),
      ),
      contentPadding: EdgeInsets.symmetric(
        horizontal: MarinaSpacing.md,
        vertical: MarinaSpacing.md,
      ),
      labelStyle: TextStyle(color: Colors.white),
      hintStyle: TextStyle(color: Color(0xFFF5F5FA)),
    ),

    // Dark table
    dataTableTheme: const DataTableThemeData(
      headingRowColor: WidgetStatePropertyAll(darkPrimary),
      headingTextStyle: TextStyle(
        color: Colors.white,
        fontWeight: FontWeight.w700,
        fontSize: 14,
        fontFamily: 'Tajawal',
      ),
      dataTextStyle: TextStyle(
        color: Colors.white,
        fontSize: 14,
        fontFamily: 'Tajawal',
      ),
      columnSpacing: 24,
      horizontalMargin: MarinaSpacing.screen,
      dataRowMinHeight: 48,
    ),

    listTileTheme: const ListTileThemeData(
      contentPadding: EdgeInsets.symmetric(
        horizontal: MarinaSpacing.screen,
        vertical: MarinaSpacing.xs,
      ),
      dense: true,
      iconColor: darkAccent,
      textColor: Colors.white,
    ),

    // Dark divider
    dividerColor: darkInputBorder,

    // سطح المكتب: حوارات وSheets بعرض مقروء لا تتمدد على كامل
    // نافذة Windows، وأزرار نصية/ممتلئة بنفس حد اللمس والمؤشر.
    dialogTheme: const DialogThemeData(
      titleTextStyle: TextStyle(
        fontFamily: 'Tajawal',
        fontSize: 18,
        height: 26 / 18,
        fontWeight: FontWeight.w700,
        color: Colors.white,
      ),
      contentTextStyle: TextStyle(
        fontFamily: 'Tajawal',
        fontSize: 14,
        height: 22 / 14,
        color: Colors.white,
      ),
      constraints: BoxConstraints(maxWidth: 640),
      insetPadding: EdgeInsets.symmetric(
        horizontal: MarinaSpacing.screen,
        vertical: MarinaSpacing.section,
      ),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.all(Radius.circular(MarinaRadius.panel)),
      ),
    ),
    bottomSheetTheme: const BottomSheetThemeData(
      constraints: BoxConstraints(maxWidth: 760),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(
          top: Radius.circular(MarinaRadius.panel),
        ),
      ),
    ),
    scrollbarTheme: const ScrollbarThemeData(
      interactive: true,
      thickness: WidgetStatePropertyAll(10),
      radius: Radius.circular(MarinaRadius.control),
      mainAxisMargin: 4,
      crossAxisMargin: 4,
    ),
    textButtonTheme: TextButtonThemeData(
      style: TextButton.styleFrom(
        minimumSize: const Size(64, MarinaTouchTarget.min),
        textStyle: const TextStyle(
          fontWeight: FontWeight.w700,
          fontSize: 14,
          fontFamily: 'Tajawal',
        ),
      ),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        minimumSize: const Size(64, MarinaTouchTarget.min),
        textStyle: const TextStyle(
          fontWeight: FontWeight.w700,
          fontSize: 14,
          fontFamily: 'Tajawal',
        ),
      ),
    ),
    iconButtonTheme: IconButtonThemeData(
      style: IconButton.styleFrom(
        minimumSize: const Size(MarinaTouchTarget.min, MarinaTouchTarget.min),
      ),
    ),

    visualDensity: VisualDensity.adaptivePlatformDensity,
  );
}

// Helper function to create MaterialColor from Color
MaterialColor _createMaterialColor(Color color) {
  final strengths = <double>[.05];
  final Map<int, Color> swatch = <int, Color>{};
  final int r = (color.r * 255.0).round().clamp(0, 255);
  final int g = (color.g * 255.0).round().clamp(0, 255);
  final int b = (color.b * 255.0).round().clamp(0, 255);

  for (int i = 1; i < 10; i++) {
    strengths.add(0.1 * i);
  }
  for (final strength in strengths) {
    final double ds = 0.5 - strength;
    swatch[(strength * 1000).round()] = Color.fromRGBO(
      r + ((ds < 0 ? r : (255 - r)) * ds).round(),
      g + ((ds < 0 ? g : (255 - g)) * ds).round(),
      b + ((ds < 0 ? b : (255 - b)) * ds).round(),
      1,
    );
  }
  return MaterialColor(color.toARGB32(), swatch);
}
