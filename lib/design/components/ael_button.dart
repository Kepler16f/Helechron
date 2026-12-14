import 'package:flutter/widgets.dart';
import 'package:flutter_miuix/miuix.dart'
    show MiuixContentColor, MiuixPressFeedbackType;

import 'package:celechron/design/components/ael_pressable.dart';
import 'package:celechron/design/components/ael_shapes.dart';
import 'package:celechron/design/theme/ael_theme.dart';
import 'package:celechron/design/tokens/ael_tokens.dart';

enum AelButtonVariant { primary, tonal, destructive }

/// 统一 Miuix 超椭圆按钮门面（支持主色、tonal 次级与危险操作）。
class AelButton extends StatelessWidget {
  const AelButton({
    super.key,
    required this.label,
    required this.onPressed,
    this.icon,
    this.variant = AelButtonVariant.primary,
    this.cornerRadius = AelRadius.button,
    this.expanded = false,
  });

  final String label;
  final VoidCallback? onPressed;
  final IconData? icon;
  final AelButtonVariant variant;
  final double cornerRadius;
  final bool expanded;

  @override
  Widget build(BuildContext context) {
    final theme = AelTheme.of(context);
    final colors = theme.colors;
    final miuixColors = theme.miuixColors;
    final enabled = onPressed != null;
    final (Color bgColor, Color fgColor) = switch (variant) {
      AelButtonVariant.primary => (
        enabled ? miuixColors.primary : miuixColors.disabledPrimaryButton,
        enabled ? miuixColors.onPrimary : miuixColors.disabledOnPrimaryButton,
      ),
      AelButtonVariant.tonal => (
        enabled ? colors.tonalTileBg : colors.neutralChipBg,
        enabled ? colors.textPrimary : colors.textTertiary,
      ),
      AelButtonVariant.destructive => (
        enabled ? colors.errorContainer : colors.neutralChipBg,
        enabled ? colors.onErrorContainer : colors.textTertiary,
      ),
    };

    final child = Row(
      mainAxisSize: expanded ? MainAxisSize.max : MainAxisSize.min,
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        if (icon != null) ...[Icon(icon, size: 17), const SizedBox(width: 6)],
        Flexible(
          child: Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
          ),
        ),
      ],
    );

    final shape = AelShapes.squircle(cornerRadius);
    final btn = AelPressable(
      onPressed: onPressed,
      enabled: enabled,
      feedbackType: MiuixPressFeedbackType.sink,
      shape: shape,
      child: ConstrainedBox(
        constraints: const BoxConstraints(minWidth: 58, minHeight: 40),
        child: DecoratedBox(
          decoration: ShapeDecoration(color: bgColor, shape: shape),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 12),
            child: MiuixContentColor(
              color: fgColor,
              child: IconTheme.merge(
                data: IconThemeData(color: fgColor),
                child: DefaultTextStyle.merge(
                  style: TextStyle(color: fgColor),
                  child: Center(widthFactor: 1, heightFactor: 1, child: child),
                ),
              ),
            ),
          ),
        ),
      ),
    );

    if (!expanded) return btn;
    return SizedBox(width: double.infinity, child: btn);
  }
}
