import 'package:flutter/material.dart';

import '../../utils/theme.dart';

class NeuCard extends StatelessWidget {
  const NeuCard({
    required this.child,
    super.key,
    this.padding,
    this.margin,
    this.onTap,
    this.borderRadius = MarinaRadius.panel,
  });
  final Widget child;
  final EdgeInsetsGeometry? padding;
  final EdgeInsetsGeometry? margin;
  final VoidCallback? onTap;
  final double borderRadius;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final shadowDark = isDark ? Colors.black54 : const Color(0xFFBEC8D1);
    final shadowLight = isDark ? const Color(0xFF3D3D3D) : Colors.white;

    final card = AnimatedContainer(
      duration: const Duration(milliseconds: 150),
      margin: margin,
      padding: padding ?? const EdgeInsets.all(MarinaSpacing.lg),
      decoration: BoxDecoration(
        color: isDark ? const Color(0xFF1E1E1E) : const Color(0xFFF5F7F9),
        borderRadius: BorderRadius.circular(borderRadius),
        boxShadow: [
          BoxShadow(
            color: shadowDark.withValues(alpha: 0.3),
            offset: const Offset(4, 4),
            blurRadius: 4,
          ),
          BoxShadow(
            color: shadowLight.withValues(alpha: 0.8),
            offset: const Offset(-4, -4),
            blurRadius: 4,
          ),
        ],
      ),
      child: child,
    );

    if (onTap != null) {
      return Semantics(
        button: true,
        child: GestureDetector(onTap: onTap, child: card),
      );
    }
    return card;
  }
}

class NeuStatCard extends StatelessWidget {
  const NeuStatCard({
    required this.icon,
    required this.title,
    required this.value,
    super.key,
    this.iconColor,
    this.valueColor,
    this.emphasize = false,
  });
  final IconData icon;
  final String title;
  final String value;
  final Color? iconColor;
  final Color? valueColor;
  final bool emphasize;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final primaryColor = iconColor ?? scheme.primary;

    return NeuCard(
      padding: const EdgeInsets.all(MarinaSpacing.card),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            decoration: BoxDecoration(
              color: primaryColor.withValues(alpha: 0.12),
              borderRadius: BorderRadius.circular(MarinaRadius.control),
            ),
            padding: const EdgeInsets.all(MarinaSpacing.sm),
            child: Icon(icon, color: primaryColor, size: 18),
          ),
          const SizedBox(height: MarinaSpacing.sm),
          Text(
            title,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              color: scheme.onSurface.withValues(alpha: 0.75),
              fontSize: 11,
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: MarinaSpacing.xs),
          Text(
            value,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              color: valueColor ?? scheme.onSurface,
              fontSize: emphasize ? 16 : 12,
              fontWeight: FontWeight.w900,
            ),
          ),
        ],
      ),
    );
  }
}

class NeuDateButton extends StatelessWidget {
  const NeuDateButton({
    required this.icon,
    required this.label,
    required this.onTap,
    super.key,
  });
  final IconData icon;
  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;

    return NeuCard(
      onTap: onTap,
      padding: const EdgeInsets.symmetric(
        horizontal: MarinaSpacing.card,
        vertical: MarinaSpacing.sm,
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            decoration: BoxDecoration(
              color: scheme.primary.withValues(alpha: 0.12),
              borderRadius: BorderRadius.circular(MarinaRadius.control),
            ),
            padding: const EdgeInsets.all(6),
            child: Icon(icon, color: scheme.primary, size: 18),
          ),
          const SizedBox(width: MarinaSpacing.sm),
          Flexible(
            child: Text(
              label,
              style: TextStyle(
                color: scheme.onSurface,
                fontWeight: FontWeight.w700,
                fontSize: 11,
              ),
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ],
      ),
    );
  }
}

class NeuQuickFilterChip extends StatelessWidget {
  const NeuQuickFilterChip({
    required this.label,
    required this.selected,
    required this.onTap,
    super.key,
  });
  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;

    return Semantics(
      button: true,
      selected: selected,
      label: label,
      child: ExcludeSemantics(
        child: GestureDetector(
          onTap: onTap,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 200),
            // One touch-target token for every tappable role.
            constraints: const BoxConstraints(
              minHeight: MarinaTouchTarget.min,
            ),
            alignment: Alignment.center,
            padding: const EdgeInsets.symmetric(
              horizontal: MarinaSpacing.card,
              vertical: MarinaSpacing.sm,
            ),
            decoration: BoxDecoration(
              color: selected ? scheme.primary : scheme.surface,
              borderRadius: BorderRadius.circular(20),
              border: Border.all(
                color: selected
                    ? scheme.primary
                    : scheme.outline.withValues(alpha: 0.3),
              ),
              boxShadow: selected
                  ? [
                      BoxShadow(
                        color: scheme.primary.withValues(alpha: 0.3),
                        blurRadius: 4,
                        offset: const Offset(0, 2),
                      ),
                    ]
                  : null,
            ),
            child: Text(
              label,
              style: TextStyle(
                color: selected ? scheme.onPrimary : scheme.onSurface,
                fontWeight: FontWeight.w700,
                fontSize: 12,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class NeuSectionHeader extends StatelessWidget {
  const NeuSectionHeader({
    required this.icon,
    required this.title,
    super.key,
    this.trailing,
    this.iconColor,
  });
  final IconData icon;
  final String title;
  final String? trailing;
  final Color? iconColor;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final color = iconColor ?? scheme.primary;

    return NeuCard(
      padding: const EdgeInsets.symmetric(
        horizontal: MarinaSpacing.card,
        vertical: MarinaSpacing.card,
      ),
      child: Row(
        children: [
          Container(
            decoration: BoxDecoration(
              color: color.withValues(alpha: 0.12),
              borderRadius: BorderRadius.circular(MarinaRadius.control),
            ),
            padding: const EdgeInsets.all(MarinaSpacing.sm),
            child: Icon(icon, color: color, size: 20),
          ),
          const SizedBox(width: MarinaSpacing.sm),
          Expanded(
            child: Text(
              title,
              style: TextStyle(
                color: scheme.onSurface,
                fontSize: 16,
                fontWeight: FontWeight.w800,
              ),
            ),
          ),
          if (trailing != null)
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
              decoration: BoxDecoration(
                color: scheme.surface,
                borderRadius: BorderRadius.circular(20),
                border: Border.all(
                  color: scheme.outline.withValues(alpha: 0.3),
                ),
              ),
              child: Text(
                trailing!,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w700,
                  color: scheme.onSurface.withValues(alpha: 0.8),
                ),
              ),
            ),
        ],
      ),
    );
  }
}
