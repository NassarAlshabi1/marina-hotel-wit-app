import 'dart:ui' show Tristate;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:marina_hotel_mobile/components/widgets/empty_state.dart';
import 'package:marina_hotel_mobile/components/widgets/neu_card.dart';
import 'package:marina_hotel_mobile/components/widgets/payment_widgets.dart';
import 'package:marina_hotel_mobile/core/widgets/common_widgets.dart';
import 'package:marina_hotel_mobile/models/payment_models.dart';
import 'package:marina_hotel_mobile/utils/theme.dart';

Widget _host(Widget child, {bool dark = false}) {
  return MaterialApp(
    theme: dark ? buildDarkTheme() : buildTheme(),
    home: Scaffold(body: Center(child: child)),
  );
}

void main() {
  test('one touch-target token drives both themes', () {
    expect(MarinaTouchTarget.min, 44);
    for (final theme in [buildTheme(), buildDarkTheme()]) {
      final iconSize = theme.iconButtonTheme.style?.minimumSize?.resolve({});
      expect(iconSize, const Size(44, 44));
      final buttonSize = theme.elevatedButtonTheme.style?.minimumSize?.resolve(
        {},
      );
      expect(buttonSize?.height, 44);
    }
  });

  test('room-status colors stay exactly as the owner set them', () {
    expect(AppColors.roomVacant, const Color(0xFF43A047));
    expect(AppColors.roomOccupied, const Color(0xFFE53935));
    expect(AppColors.roomMaintenance, const Color(0xFFFB8C00));
    expect(AppColors.roomLate22, const Color(0xFFFF9800));
    expect(AppColors.roomOverdue, const Color(0xFFC62828));
    expect(AppColors.roomUnregistered, const Color(0xFFBDBDBD));
  });

  testWidgets('dark InfoRow/StatCard labels use the near-white role', (
    tester,
  ) async {
    await tester.pumpWidget(
      _host(
        const Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            InfoRow(label: 'الاسم', value: 'قيمة'),
            StatCard(
              title: 'الإجمالي',
              value: '100',
              icon: Icons.payments,
              color: Colors.teal,
              subtitle: 'اليوم',
            ),
          ],
        ),
        dark: true,
      ),
    );
    final scheme = buildDarkTheme().colorScheme;
    for (final text in ['الاسم', 'الإجمالي', 'اليوم']) {
      final widget = tester.widget<Text>(find.text(text));
      expect(widget.style?.color, scheme.onSurfaceVariant, reason: text);
      expect(widget.style?.color, isNot(Colors.grey.shade600));
    }
  });

  testWidgets('the one EmptyState component renders title and icon', (
    tester,
  ) async {
    await tester.pumpWidget(
      _host(const EmptyState(title: 'لا توجد سجلات', icon: Icons.description)),
    );
    expect(find.text('لا توجد سجلات'), findsOneWidget);
    expect(find.byIcon(Icons.description), findsOneWidget);
  });

  testWidgets('quick filter chip is a selected button, 44 tall', (
    tester,
  ) async {
    var taps = 0;
    await tester.pumpWidget(
      _host(
        NeuQuickFilterChip(
          label: 'الكل',
          selected: true,
          onTap: () => taps++,
        ),
      ),
    );
    final semantics = tester.getSemantics(find.byType(NeuQuickFilterChip));
    expect(semantics.label, 'الكل');
    expect(semantics.flagsCollection.isButton, isTrue);
    expect(semantics.flagsCollection.isSelected, Tristate.isTrue);
    expect(
      tester.getSize(find.byType(NeuQuickFilterChip)).height,
      greaterThanOrEqualTo(MarinaTouchTarget.min),
    );
    await tester.tap(find.byType(NeuQuickFilterChip));
    expect(taps, 1);
  });

  testWidgets('payment method chip is a selected button, 44 tall', (
    tester,
  ) async {
    var taps = 0;
    await tester.pumpWidget(
      _host(
        PaymentMethodChip(
          method: PaymentMethod.cash,
          isSelected: true,
          onTap: () => taps++,
        ),
      ),
    );
    final semantics = tester.getSemantics(find.byType(PaymentMethodChip));
    expect(semantics.label, PaymentMethod.cash.displayName);
    expect(semantics.flagsCollection.isButton, isTrue);
    expect(semantics.flagsCollection.isSelected, Tristate.isTrue);
    expect(
      tester.getSize(find.byType(PaymentMethodChip)).height,
      greaterThanOrEqualTo(MarinaTouchTarget.min),
    );
    await tester.tap(find.byType(PaymentMethodChip));
    expect(taps, 1);
  });
}
