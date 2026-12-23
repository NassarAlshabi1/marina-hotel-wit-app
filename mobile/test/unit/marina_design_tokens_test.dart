import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:marina_hotel_mobile/utils/theme.dart';

void main() {
  test('design tokens: 4px grid, radius capped at panel 16', () {
    expect(MarinaSpacing.xs, 4);
    expect(MarinaSpacing.sm, 8);
    expect(MarinaSpacing.md, 12);
    expect(MarinaSpacing.lg, 16);
    expect(MarinaSpacing.xl, 24);
    expect(MarinaRadius.control, 8);
    expect(MarinaRadius.card, 12);
    expect(MarinaRadius.panel, 16);
    // Semantic margins mirror Kotlin: content first, chrome last.
    expect(MarinaSpacing.screen, 16);
    expect(MarinaSpacing.section, 24);
    expect(MarinaSpacing.card, 12);
    expect(MarinaSpacing.listGap, 8);
    expect(MarinaSpacing.inlineGap, 4);
  });

  test('dialogs and sheets share the 16 panel radius in both themes', () {
    for (final theme in [buildTheme(), buildDarkTheme()]) {
      final dialogShape = theme.dialogTheme.shape! as RoundedRectangleBorder;
      expect(
        dialogShape.borderRadius,
        const BorderRadius.all(Radius.circular(16)),
      );
      final sheetShape =
          theme.bottomSheetTheme.shape! as RoundedRectangleBorder;
      expect(
        sheetShape.borderRadius,
        const BorderRadius.vertical(top: Radius.circular(16)),
      );
      expect(
        theme.dialogTheme.insetPadding,
        const EdgeInsets.symmetric(horizontal: 16, vertical: 24),
      );
      // Dense chrome: cards keep side margin, vertical margin halved.
      expect(
        theme.cardTheme.margin,
        const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      );
    }
  });

  test('dark theme text is bright white', () {
    final dark = buildDarkTheme();
    expect(dark.colorScheme.onSurface, Colors.white);
    expect(dark.inputDecorationTheme.labelStyle?.color, Colors.white);
    expect(dark.dataTableTheme.dataTextStyle?.color, Colors.white);
  });

  test('unified Arabic text scale matches Kotlin roles, dark stays white', () {
    for (final theme in [buildTheme(), buildDarkTheme()]) {
      final t = theme.textTheme;
      expect(t.titleLarge?.fontSize, 18);
      expect(t.titleMedium?.fontSize, 16);
      expect(t.bodyMedium?.fontSize, 14);
      expect(t.bodySmall?.fontSize, 12);
      expect(t.labelSmall?.fontSize, 11);
      expect(t.bodyMedium?.height, closeTo(22 / 14, 0.001));
      expect(t.bodyMedium?.letterSpacing, 0);
      expect(theme.dialogTheme.titleTextStyle?.fontSize, 18);
      expect(theme.dialogTheme.contentTextStyle?.fontSize, 14);
    }
    final dark = buildDarkTheme().textTheme;
    expect(dark.bodyMedium?.color, Colors.white);
    expect(dark.titleLarge?.color, Colors.white);
    expect(dark.bodySmall?.color, const Color(0xFFF5F5FA));
  });
}
