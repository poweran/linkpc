import 'package:flutter/material.dart';
import '../../core/constants/app_colors.dart';

/// Compact cyber-styled toggle switch used in log toolbars to enable or
/// disable grouping and lossless compaction modes.
class LogToggleSwitch extends StatelessWidget {
  const LogToggleSwitch({
    super.key,
    required this.label,
    required this.value,
    required this.activeColor,
    required this.onChanged,
    this.compact = false,
    this.enabled = true,
  });

  final String label;
  final bool value;
  final Color activeColor;
  final ValueChanged<bool> onChanged;
  final bool compact;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final horizontalPad = compact ? 6.0 : 8.0;
    final verticalPad = compact ? 2.5 : 4.0;
    final fontSize = compact ? 9.0 : 10.0;

    return Opacity(
      opacity: enabled ? 1.0 : 0.42,
      child: InkWell(
        onTap: enabled ? () => onChanged(!value) : null,
        borderRadius: BorderRadius.circular(4),
        child: Container(
          padding: EdgeInsets.symmetric(horizontal: horizontalPad, vertical: verticalPad),
          decoration: BoxDecoration(
            color: value ? activeColor.withOpacity(0.14) : AppColors.voidBlack,
            borderRadius: BorderRadius.circular(4),
            border: Border.all(
              color: value ? activeColor : AppColors.border,
              width: 1,
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                label,
                style: TextStyle(
                  fontFamily: 'monospace',
                  fontSize: fontSize,
                  fontWeight: value ? FontWeight.bold : FontWeight.normal,
                  color: value ? activeColor : AppColors.textMuted,
                ),
              ),
              SizedBox(width: compact ? 5 : 6),
              AnimatedContainer(
                duration: const Duration(milliseconds: 160),
                width: compact ? 22 : 26,
                height: compact ? 12 : 14,
                padding: const EdgeInsets.all(2),
                decoration: BoxDecoration(
                  color: value ? activeColor.withOpacity(0.32) : AppColors.surface,
                  borderRadius: BorderRadius.circular(7),
                  border: Border.all(
                    color: value ? activeColor : AppColors.borderSubtle,
                    width: 0.9,
                  ),
                ),
                child: AnimatedAlign(
                  duration: const Duration(milliseconds: 160),
                  curve: Curves.easeOutCubic,
                  alignment: value ? Alignment.centerRight : Alignment.centerLeft,
                  child: Container(
                    width: compact ? 6 : 8,
                    height: compact ? 6 : 8,
                    decoration: BoxDecoration(
                      color: value ? activeColor : AppColors.textMuted,
                      shape: BoxShape.circle,
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
