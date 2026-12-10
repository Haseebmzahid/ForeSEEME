import 'dart:math' as math;
import 'dart:ui' show ImageFilter;

import 'package:flutter/material.dart';

import 'package:fyp_foreseeme/core/theme/foreseeme_theme.dart';

/// Floating navigation with a translucent crystal surface over the shell body.
class AppBottomNavBar extends StatelessWidget {
  final int currentIndex;
  final ValueChanged<int> onTabSelected;

  const AppBottomNavBar({
    super.key,
    required this.currentIndex,
    required this.onTabSelected,
  });

  static const _radius = BorderRadius.all(Radius.circular(32));
  static final _blur = ImageFilter.blur(sigmaX: 8, sigmaY: 8);

  @override
  Widget build(BuildContext context) {
    final palette = context.fsmPalette;
    final safeInsets = MediaQuery.paddingOf(context);
    final insets = EdgeInsets.fromLTRB(
      math.max(20, safeInsets.left),
      8,
      math.max(20, safeInsets.right),
      math.max(24, safeInsets.bottom + 8),
    );
    final shadow = palette.shadow.withValues(
      alpha: palette.isDark ? 0.64 : 0.26,
    );

    return Container(
      color: Colors.transparent,
      child: CustomPaint(
        painter: _CapsuleShadow(shadow, _radius, insets),
        child: Padding(
          padding: insets,
          child: ClipRRect(
            borderRadius: _radius,
            child: BackdropFilter(
              filter: _blur,
              child: CustomPaint(
                painter: _CrystalSurface(
                  surface: palette.surface,
                  shadow: palette.shadow,
                  isDark: palette.isDark,
                  radius: _radius,
                ),
                child: SizedBox(
                  height: 68,
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                    children: [
                      _item(0, Icons.grid_view_rounded, 'Home'),
                      _item(1, Icons.check_circle_outline_rounded, 'Check-In'),
                      _item(2, Icons.medication_outlined, 'Meds'),
                      _item(3, Icons.menu_book_rounded, 'Learn'),
                      _item(4, Icons.person_outline_rounded, 'Profile'),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _item(int index, IconData icon, String label) {
    final isSelected = index == currentIndex;
    final item = _NavBarItem(
      icon: icon,
      label: label,
      isSelected: isSelected,
      onTap: () => onTabSelected(index),
    );
    return Flexible(flex: isSelected ? 1 : 0, child: item);
  }
}

class _CapsuleShadow extends CustomPainter {
  const _CapsuleShadow(this.color, this.radius, this.insets);

  final Color color;
  final BorderRadius radius;
  final EdgeInsets insets;

  @override
  void paint(Canvas canvas, Size size) {
    final bounds = Offset.zero & size;
    final rim = radius.toRRect(insets.deflateRect(bounds));
    final capsule = Path()..addRRect(rim);
    // Keep the shadow outside the glass so it cannot muddy the backdrop.
    final exterior = Path()
      ..fillType = PathFillType.evenOdd
      ..addRect(bounds)
      ..addRRect(rim);
    canvas.save();
    canvas.clipPath(exterior);
    canvas.drawShadow(capsule, color, 7, false);
    canvas.restore();
  }

  @override
  bool shouldRepaint(_CapsuleShadow oldDelegate) =>
      color != oldDelegate.color ||
      radius != oldDelegate.radius ||
      insets != oldDelegate.insets;
}

class _CrystalSurface extends CustomPainter {
  const _CrystalSurface({
    required this.surface,
    required this.shadow,
    required this.isDark,
    required this.radius,
  });

  final Color surface;
  final Color shadow;
  final bool isDark;
  final BorderRadius radius;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final bounds = Offset.zero & size;
    const light = Colors.white;

    // Most of the light in the center still comes from the scrolling content.
    canvas.drawRect(
      bounds,
      Paint()
        ..shader = LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [
            surface.withValues(alpha: isDark ? 0.43 : 0.39),
            surface.withValues(alpha: isDark ? 0.24 : 0.23),
            surface.withValues(alpha: isDark ? 0.37 : 0.34),
          ],
          stops: const [0, 0.53, 1],
        ).createShader(bounds),
    );

    // Stretch a radial highlight horizontally along the face of the capsule.
    final reflectionBounds = Offset.zero & Size.square(size.height);
    canvas.save();
    canvas.scale(size.width / size.height, 1);
    canvas.drawRect(
      reflectionBounds,
      Paint()
        ..shader = RadialGradient(
          center: const Alignment(-0.40, -1.35),
          radius: 0.90,
          colors: [
            light.withValues(alpha: isDark ? 0.20 : 0.48),
            light.withValues(alpha: isDark ? 0.04 : 0.09),
            light.withValues(alpha: 0),
          ],
          stops: const [0, 0.58, 1],
        ).createShader(reflectionBounds),
    );
    canvas.restore();

    final rim = radius.toRRect(bounds);
    final stroke = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1;
    canvas.drawRRect(
      rim.deflate(0.5),
      stroke
        ..shader = LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [
            light.withValues(alpha: isDark ? 0.48 : 0.93),
            light.withValues(alpha: isDark ? 0.13 : 0.43),
            isDark
                ? light.withValues(alpha: 0.31)
                : shadow.withValues(alpha: 0.20),
          ],
          stops: const [0, 0.45, 1],
        ).createShader(bounds),
    );

    canvas.drawRRect(
      rim.deflate(1.8),
      stroke
        ..strokeWidth = 1.2
        ..shader = LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [
            light.withValues(alpha: isDark ? 0.32 : 0.78),
            light.withValues(alpha: 0),
            light.withValues(alpha: 0),
            light.withValues(alpha: isDark ? 0.15 : 0.63),
          ],
          stops: const [0, 0.37, 0.68, 1],
        ).createShader(bounds),
    );
  }

  @override
  bool shouldRepaint(_CrystalSurface oldDelegate) =>
      surface != oldDelegate.surface ||
      shadow != oldDelegate.shadow ||
      isDark != oldDelegate.isDark ||
      radius != oldDelegate.radius;
}

class _NavBarItem extends StatelessWidget {
  final IconData icon;
  final String label;
  final bool isSelected;
  final VoidCallback onTap;

  const _NavBarItem({
    required this.icon,
    required this.label,
    required this.isSelected,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final palette = context.fsmPalette;
    final accent = palette.primary;
    final isDark = palette.isDark;
    final contrast = isDark ? palette.scrim : Colors.white;
    final labelColor = isDark
        ? accent
        : Color.lerp(accent, palette.onPrimaryContainer, 0.32)!;
    final duration = MediaQuery.disableAnimationsOf(context)
        ? Duration.zero
        : const Duration(milliseconds: 260);

    return GestureDetector(
      onTap: onTap,
      behavior: HitTestBehavior.opaque,
      child: ConstrainedBox(
        constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
        child: TweenAnimationBuilder<double>(
          tween: Tween(end: isSelected ? 1.0 : 0.0),
          duration: duration,
          curve: Curves.easeOutCubic,
          builder: (context, selection, _) {
            return DecoratedBox(
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(23),
                gradient: LinearGradient(
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                  colors: [
                    palette.primaryContainer.withValues(
                      alpha: selection * (isDark ? 0.30 : 0.50),
                    ),
                    accent.withValues(alpha: selection * 0.08),
                  ],
                ),
                border: Border.all(
                  color: accent.withValues(alpha: selection * 0.29),
                ),
              ),
              child: Padding(
                padding: EdgeInsets.symmetric(
                  horizontal: isSelected ? 9 : 0,
                  vertical: 5,
                ),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      icon,
                      size: 24,
                      color: Color.lerp(
                        palette.textSecondary,
                        accent,
                        selection,
                      ),
                      shadows: [
                        Shadow(
                          color: contrast.withValues(alpha: 0.62),
                          blurRadius: 3,
                        ),
                        Shadow(
                          color: accent.withValues(alpha: selection * 0.31),
                          blurRadius: 9,
                        ),
                      ],
                    ),
                    if (isSelected) ...[
                      const SizedBox(width: 5),
                      Flexible(
                        child: FittedBox(
                          alignment: AlignmentDirectional.centerStart,
                          fit: BoxFit.scaleDown,
                          child: Text(
                            label,
                            maxLines: 1,
                            style: context.fsmText.labelMedium?.copyWith(
                              color: labelColor,
                              fontWeight: FontWeight.w700,
                              shadows: [
                                Shadow(
                                  color: contrast.withValues(alpha: 0.62),
                                  blurRadius: 3,
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            );
          },
        ),
      ),
    );
  }
}
