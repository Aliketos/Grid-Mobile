import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:provider/provider.dart';

import 'package:grid_frontend/repositories/user_repository.dart';
import 'package:grid_frontend/styles/grid_colors.dart';
import 'package:grid_frontend/utilities/time_ago_formatter.dart';

import 'user_avatar_bloc.dart';

/// Map pin for a contact. Static — no pulse, no halo. Name pill shows
/// only when selected; the pin tail anchor dot sits at the lat/lng.
class UserMapMarker extends StatelessWidget {
  final String userId;
  final bool isSelected;
  final String? timestamp;

  /// When provided, used directly. Otherwise the marker fires a
  /// one-shot UserRepository lookup on init and caches the result.
  final String? displayName;

  /// Battery percent (0-100). Shows a small badge when set. Not sent by
  /// the location messages yet, so it's null until that's built.
  final int? batteryLevel;

  /// Shows a car badge when true. Wired up once driving detection exists.
  final bool isDriving;

  const UserMapMarker({
    Key? key,
    required this.userId,
    this.isSelected = false,
    this.timestamp,
    this.displayName,
    this.batteryLevel,
    this.isDriving = false,
  }) : super(key: key);

  @override
  Widget build(BuildContext context) {
    return _UserMapMarkerInner(
      key: ValueKey('marker_$userId'),
      userId: userId,
      isSelected: isSelected,
      timestamp: timestamp,
      displayName: displayName,
      batteryLevel: batteryLevel,
      isDriving: isDriving,
    );
  }
}

class _UserMapMarkerInner extends StatefulWidget {
  const _UserMapMarkerInner({
    Key? key,
    required this.userId,
    required this.isSelected,
    required this.timestamp,
    required this.displayName,
    required this.batteryLevel,
    required this.isDriving,
  }) : super(key: key);

  final String userId;
  final bool isSelected;
  final String? timestamp;
  final String? displayName;
  final int? batteryLevel;
  final bool isDriving;

  @override
  State<_UserMapMarkerInner> createState() => _UserMapMarkerInnerState();
}

class _UserMapMarkerInnerState extends State<_UserMapMarkerInner> {
  String? _displayName;

  @override
  void initState() {
    super.initState();
    _displayName = widget.displayName;
    if (_displayName == null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _loadDisplayName());
    }
  }

  Future<void> _loadDisplayName() async {
    if (!mounted) return;
    try {
      final repo = context.read<UserRepository>();
      final user = await repo.getUserById(widget.userId);
      if (!mounted) return;
      final n = user?.displayName?.trim();
      if (n != null && n.isNotEmpty) {
        setState(() => _displayName = n);
      }
    } catch (_) {
      // No repo available — fall back to the localpart below.
    }
  }

  @override
  void didUpdateWidget(_UserMapMarkerInner oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.displayName != null &&
        widget.displayName != oldWidget.displayName) {
      setState(() => _displayName = widget.displayName);
    }
  }

  /// Mirrors People list / profile modal: recent (<=10m) is live (mint),
  /// everything else is offline (text3). No amber for contacts.
  Color _statusColor(BuildContext context) {
    final ts = widget.timestamp;
    if (ts == null) return context.gridColors.text3;
    if (TimeAgoFormatter.isOffline(ts)) return context.gridColors.text3;
    final lastSeen = DateTime.tryParse(ts)?.toLocal();
    if (lastSeen == null) return context.gridColors.text3;
    final age = DateTime.now().difference(lastSeen);
    if (age.inMinutes <= 10) return context.gridColors.mint;
    return context.gridColors.text3;
  }

  @override
  Widget build(BuildContext context) {
    final localpart = widget.userId.split(':')[0].replaceFirst('@', '');
    final label = _displayName?.isNotEmpty == true ? _displayName! : localpart;
    final accent = _statusColor(context);

    return SizedBox(
      width: 140,
      height: 110,
      child: Stack(
        alignment: Alignment.bottomCenter,
        clipBehavior: Clip.none,
        children: [
          if (widget.isSelected)
            Positioned(
              top: 0,
              child: _NamePill(label: label, accent: accent),
            ),
          Positioned(
            bottom: 0,
            child: _PinBody(
              userId: widget.userId,
              accent: accent,
              selected: widget.isSelected,
              batteryLevel: widget.batteryLevel,
              isDriving: widget.isDriving,
            ),
          ),
        ],
      ),
    );
  }
}

class _NamePill extends StatelessWidget {
  const _NamePill({required this.label, required this.accent});
  final String label;
  final Color accent;

  @override
  Widget build(BuildContext context) {
    return Container(
      constraints: const BoxConstraints(maxWidth: 132),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      decoration: BoxDecoration(
        color: context.gridColors.surface.withOpacity(0.95),
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: context.gridColors.hairlineStrong, width: 1),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withOpacity(0.28),
            blurRadius: 8,
            offset: const Offset(0, 3),
          ),
        ],
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 6,
            height: 6,
            decoration: BoxDecoration(
              color: accent,
              shape: BoxShape.circle,
            ),
          ),
          const SizedBox(width: 6),
          Flexible(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: GoogleFonts.getFont(
                'Geist',
                fontSize: 11.5,
                fontWeight: FontWeight.w600,
                letterSpacing: -0.005,
                color: context.gridColors.text,
                height: 1.1,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Pin body: a white teardrop map pin (round head, pointed tail) with
/// the avatar inside, ringed in the status color. The tail tip is the
/// bottom-center of this widget, which sits exactly on the lat/lng.
/// Optional badges: battery (bottom-right) and driving (top-left).
class _PinBody extends StatelessWidget {
  const _PinBody({
    required this.userId,
    required this.accent,
    required this.selected,
    required this.batteryLevel,
    required this.isDriving,
  });

  final String userId;
  final Color accent;
  final bool selected;
  final int? batteryLevel;
  final bool isDriving;

  static const double _width = 58; // pin head diameter
  static const double _height = 72; // head + tail
  static const double _avatarSize = 46;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final pinFill = isDark ? context.gridColors.surface : Colors.white;
    const head = _width / 2;

    return SizedBox(
      width: _width + 16, // room for badges that stick out
      height: _height,
      child: Stack(
        alignment: Alignment.topCenter,
        clipBehavior: Clip.none,
        children: [
          // Teardrop background with shadow.
          Positioned(
            top: 0,
            child: CustomPaint(
              size: const Size(_width, _height),
              painter: _TeardropPainter(
                fill: pinFill,
                stroke: selected ? accent : Colors.black.withOpacity(0.08),
                strokeWidth: selected ? 2.5 : 1,
                shadow: Colors.black.withOpacity(isDark ? 0.45 : 0.30),
              ),
            ),
          ),
          // Avatar with a status-colored ring.
          Positioned(
            top: head - _avatarSize / 2,
            child: Container(
              width: _avatarSize,
              height: _avatarSize,
              padding: const EdgeInsets.all(2),
              decoration: BoxDecoration(shape: BoxShape.circle, color: accent),
              child: ClipOval(
                child: UserAvatarBloc(
                  key: ValueKey('marker_avatar_$userId'),
                  userId: userId,
                  size: _avatarSize - 4,
                ),
              ),
            ),
          ),
          if (isDriving)
            Positioned(
              top: -2,
              left: 2,
              child: _Badge(
                background: context.gridColors.driving,
                border: pinFill,
                child: const Icon(Icons.directions_car, size: 12, color: Colors.white),
              ),
            ),
          if (batteryLevel != null)
            Positioned(
              top: head + 8,
              right: 0,
              child: _Badge(
                background: batteryLevel! <= 20
                    ? context.gridColors.danger
                    : (isDark ? context.gridColors.surface2 : Colors.white),
                border: pinFill,
                child: Text(
                  '${batteryLevel!.clamp(0, 100)}%',
                  style: GoogleFonts.getFont(
                    'Geist',
                    fontSize: 9,
                    fontWeight: FontWeight.w700,
                    height: 1.0,
                    color: batteryLevel! <= 20
                        ? Colors.white
                        : context.gridColors.text,
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// Small rounded badge used for battery and driving indicators.
class _Badge extends StatelessWidget {
  const _Badge({
    required this.background,
    required this.border,
    required this.child,
  });

  final Color background;
  final Color border;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Container(
      constraints: const BoxConstraints(minWidth: 20, minHeight: 20),
      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 3),
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: background,
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: border, width: 2),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withOpacity(0.25),
            blurRadius: 4,
            offset: const Offset(0, 1),
          ),
        ],
      ),
      child: child,
    );
  }
}

/// Paints a map-pin teardrop: a circle on top whose sides run straight
/// down (tangent to the circle) to a point at the bottom-center.
class _TeardropPainter extends CustomPainter {
  _TeardropPainter({
    required this.fill,
    required this.stroke,
    required this.strokeWidth,
    required this.shadow,
  });

  final Color fill;
  final Color stroke;
  final double strokeWidth;
  final Color shadow;

  Path _path(Size size) {
    final r = size.width / 2;
    final center = Offset(r, r);
    final tip = Offset(r, size.height);
    final d = tip.dy - center.dy; // center-to-tip distance
    final alpha = math.acos(r / d); // tangent angle from straight down
    final start = math.pi / 2 - alpha; // right tangent point
    final sweep = -(2 * math.pi - 2 * alpha); // over the top to the left point
    return Path()
      ..moveTo(tip.dx, tip.dy)
      ..lineTo(center.dx + r * math.sin(alpha), center.dy + r * math.cos(alpha))
      ..arcTo(Rect.fromCircle(center: center, radius: r), start, sweep, false)
      ..close();
  }

  @override
  void paint(Canvas canvas, Size size) {
    final path = _path(size);
    canvas.drawShadow(path, shadow, 4, false);
    canvas.drawPath(path, Paint()..color = fill);
    canvas.drawPath(
      path,
      Paint()
        ..color = stroke
        ..style = PaintingStyle.stroke
        ..strokeWidth = strokeWidth
        ..strokeJoin = StrokeJoin.round,
    );
  }

  @override
  bool shouldRepaint(covariant _TeardropPainter old) =>
      old.fill != fill ||
      old.stroke != stroke ||
      old.strokeWidth != strokeWidth ||
      old.shadow != shadow;
}
