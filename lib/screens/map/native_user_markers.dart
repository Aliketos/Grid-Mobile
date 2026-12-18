import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:maplibre_gl/maplibre_gl.dart' as ml;

import 'package:grid_frontend/models/user_location.dart';

/// Contact pins drawn INSIDE the map (as MapLibre symbols), not as Flutter
/// widgets floating over it. The map engine moves them in the same frame
/// as the map tiles, so they stay locked in place while panning and
/// zooming, the same way the "my location" dot does.
///
/// Each pin is painted once into a PNG and handed to the map as an image.
/// It is only repainted when something visible changes (selection, status
/// color, avatar, name, theme, battery, driving).

/// Everything that decides how one user's pin looks.
class UserPinSpec {
  const UserPinSpec({
    required this.userId,
    required this.label,
    required this.selected,
    required this.statusColor,
    required this.dark,
    this.avatarBytes,
    this.avatarVersion = 0,
    this.batteryLevel,
    this.isDriving = false,
  });

  final String userId;
  final String label;
  final bool selected;
  final Color statusColor;
  final bool dark;
  final Uint8List? avatarBytes;

  /// Changes whenever the avatar bytes change (e.g. last-updated millis).
  final int avatarVersion;

  /// Battery percent, or null to hide the badge. Not sent by location
  /// messages yet.
  final int? batteryLevel;

  /// Shows a car badge. Wired up once driving detection exists.
  final bool isDriving;

  /// Two specs with the same key draw identical pins.
  String get cacheKey => [
        label,
        selected,
        statusColor.value,
        dark,
        avatarBytes?.length ?? 0,
        avatarVersion,
        batteryLevel,
        isDriving,
      ].join('|');
}

/// Theme colors the pin needs.
class PinPalette {
  const PinPalette({
    required this.pinFill,
    required this.pillFill,
    required this.pillBorder,
    required this.text,
    required this.danger,
    required this.driving,
    required this.badgeFill,
  });

  final Color pinFill;
  final Color pillFill;
  final Color pillBorder;
  final Color text;
  final Color danger;
  final Color driving;
  final Color badgeFill;
}

/// Paints a pin to PNG bytes. Sizes are logical pixels; the image is drawn
/// at [dpr] so it's sharp on the device. The bottom-center of the image is
/// the pin's tip, so the symbol uses iconAnchor 'bottom'.
class UserPinRenderer {
  static const double pinWidth = 58; // head diameter
  static const double pinHeight = 72; // head + tail
  static const double avatarSize = 46; // including the 2px status ring
  static const double sideRoom = 10; // space for badges beside the head
  static const double pillHeight = 24;
  static const double pillGap = 6;
  static const double pillMaxWidth = 132;

  static const _fallbackPalettes = <List<Color>>[
    [Color(0xFF00DBA4), Color(0xFF0F7B5E)],
    [Color(0xFF6DD3F5), Color(0xFF1F6E8F)],
    [Color(0xFFB79EFF), Color(0xFF5B4690)],
    [Color(0xFFF5B947), Color(0xFF8A5E15)],
    [Color(0xFFFF8E72), Color(0xFF8A3F2A)],
    [Color(0xFF7DD181), Color(0xFF2F6B33)],
    [Color(0xFFE879C1), Color(0xFF7B2E60)],
    [Color(0xFF9DC3FF), Color(0xFF34619D)],
  ];

  static Future<Uint8List> render(
    UserPinSpec spec,
    PinPalette palette,
    double dpr,
  ) async {
    // Layout.
    TextPainter? labelPainter;
    double width = pinWidth + sideRoom * 2;
    double top = 0;
    double pillWidth = 0;
    if (spec.selected) {
      labelPainter = TextPainter(
        text: TextSpan(
          text: spec.label,
          style: GoogleFonts.getFont(
            'Geist',
            fontSize: 11.5,
            fontWeight: FontWeight.w600,
            color: palette.text,
            height: 1.1,
          ),
        ),
        maxLines: 1,
        ellipsis: '…',
        textDirection: TextDirection.ltr,
      )..layout(maxWidth: pillMaxWidth - 32);
      pillWidth = labelPainter.width + 32; // 10 pad + dot + 6 gap + 10 pad
      width = math.max(width, pillWidth + 8);
      top = pillHeight + pillGap;
    }
    final height = top + pinHeight;

    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder);
    canvas.scale(dpr);

    final cx = width / 2;
    final pinLeft = cx - pinWidth / 2;
    final head = Offset(cx, top + pinWidth / 2);

    // Name pill (selected only).
    if (labelPainter != null) {
      final pill = RRect.fromRectAndRadius(
        Rect.fromLTWH(cx - pillWidth / 2, 2, pillWidth, pillHeight - 4),
        const Radius.circular(999),
      );
      canvas.drawShadow(
          Path()..addRRect(pill), Colors.black.withOpacity(0.35), 3, false);
      canvas.drawRRect(pill, Paint()..color = palette.pillFill);
      canvas.drawRRect(
        pill,
        Paint()
          ..color = palette.pillBorder
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1,
      );
      final rowLeft = cx - pillWidth / 2 + 10;
      canvas.drawCircle(
        Offset(rowLeft + 3, pill.center.dy),
        3,
        Paint()..color = spec.statusColor,
      );
      labelPainter.paint(
        canvas,
        Offset(rowLeft + 12, pill.center.dy - labelPainter.height / 2),
      );
    }

    // Teardrop.
    final drop = _teardrop(pinLeft, top);
    canvas.drawShadow(
      drop,
      Colors.black.withOpacity(spec.dark ? 0.45 : 0.30),
      4,
      false,
    );
    canvas.drawPath(drop, Paint()..color = palette.pinFill);
    canvas.drawPath(
      drop,
      Paint()
        ..color = spec.selected
            ? spec.statusColor
            : Colors.black.withOpacity(0.08)
        ..style = PaintingStyle.stroke
        ..strokeWidth = spec.selected ? 2.5 : 1
        ..strokeJoin = StrokeJoin.round,
    );

    // Status ring + avatar.
    canvas.drawCircle(head, avatarSize / 2, Paint()..color = spec.statusColor);
    final avatarRadius = avatarSize / 2 - 2;
    final avatarRect = Rect.fromCircle(center: head, radius: avatarRadius);
    final avatar = await _decodeAvatar(spec.avatarBytes, avatarRadius * 2 * dpr);
    canvas.save();
    canvas.clipPath(Path()..addOval(avatarRect));
    if (avatar != null) {
      canvas.drawImageRect(
        avatar,
        _coverSrc(avatar),
        avatarRect,
        Paint()..filterQuality = FilterQuality.medium,
      );
    } else {
      _drawFallbackAvatar(canvas, avatarRect, spec);
    }
    canvas.restore();
    avatar?.dispose();

    // Driving badge (top-left of the head).
    if (spec.isDriving) {
      final c = Offset(pinLeft + 4, top + 10);
      _badgeCircle(canvas, c, 10, palette.driving, palette.pinFill);
      _drawIcon(canvas, Icons.directions_car, c, 12, Colors.white);
    }

    // Battery badge (right of the head).
    if (spec.batteryLevel != null) {
      final level = spec.batteryLevel!.clamp(0, 100);
      final low = level <= 20;
      final tp = TextPainter(
        text: TextSpan(
          text: '$level%',
          style: GoogleFonts.getFont(
            'Geist',
            fontSize: 9,
            fontWeight: FontWeight.w700,
            height: 1.0,
            color: low ? Colors.white : palette.text,
          ),
        ),
        textDirection: TextDirection.ltr,
      )..layout();
      final w = math.max(20.0, tp.width + 10);
      final rect = RRect.fromRectAndRadius(
        Rect.fromLTWH(width - w - 1, head.dy + 6, w, 16),
        const Radius.circular(999),
      );
      canvas.drawShadow(
          Path()..addRRect(rect), Colors.black.withOpacity(0.3), 2, false);
      canvas.drawRRect(rect, Paint()..color = palette.pinFill);
      canvas.drawRRect(
        rect.deflate(2),
        Paint()..color = low ? palette.danger : palette.badgeFill,
      );
      tp.paint(
        canvas,
        Offset(rect.center.dx - tp.width / 2, rect.center.dy - tp.height / 2),
      );
    }

    final picture = recorder.endRecording();
    final image = await picture.toImage(
      (width * dpr).ceil(),
      (height * dpr).ceil(),
    );
    picture.dispose();
    final data = await image.toByteData(format: ui.ImageByteFormat.png);
    image.dispose();
    return data!.buffer.asUint8List();
  }

  /// Round head on top, sides running straight (tangent to the circle)
  /// down to a point at the bottom-center.
  static Path _teardrop(double left, double top) {
    const r = pinWidth / 2;
    final center = Offset(left + r, top + r);
    final tip = Offset(left + r, top + pinHeight);
    final d = tip.dy - center.dy;
    final alpha = math.acos(r / d);
    return Path()
      ..moveTo(tip.dx, tip.dy)
      ..lineTo(center.dx + r * math.sin(alpha), center.dy + r * math.cos(alpha))
      ..arcTo(
        Rect.fromCircle(center: center, radius: r),
        math.pi / 2 - alpha,
        -(2 * math.pi - 2 * alpha),
        false,
      )
      ..close();
  }

  static Future<ui.Image?> _decodeAvatar(Uint8List? bytes, double px) async {
    if (bytes == null || bytes.isEmpty) return null;
    try {
      final codec = await ui.instantiateImageCodec(
        bytes,
        targetWidth: px.ceil(),
      );
      final frame = await codec.getNextFrame();
      codec.dispose();
      return frame.image;
    } catch (_) {
      return null; // Broken image: fall back to initials.
    }
  }

  /// Centered square crop, like BoxFit.cover for a circle.
  static Rect _coverSrc(ui.Image img) {
    final w = img.width.toDouble();
    final h = img.height.toDouble();
    final s = math.min(w, h);
    return Rect.fromLTWH((w - s) / 2, (h - s) / 2, s, s);
  }

  /// Same gradient + initial as GridAvatarFallback, so pins match the
  /// contact list.
  static void _drawFallbackAvatar(Canvas canvas, Rect rect, UserPinSpec spec) {
    final name = spec.label.trim().replaceFirst(RegExp(r'^@'), '');
    var h = 5381;
    for (final code in spec.label.codeUnits) {
      h = ((h << 5) + h + code) & 0x7fffffff;
    }
    final colors = _fallbackPalettes[h % _fallbackPalettes.length];
    canvas.drawRect(
      rect,
      Paint()
        ..shader = RadialGradient(
          center: const Alignment(-0.4, -0.5),
          radius: 0.95,
          colors: colors,
        ).createShader(rect),
    );
    final tp = TextPainter(
      text: TextSpan(
        text: name.isEmpty ? '·' : name.substring(0, 1).toUpperCase(),
        style: GoogleFonts.getFont(
          'Geist',
          fontSize: rect.width * 0.42,
          fontWeight: FontWeight.w700,
          color: Colors.white,
          height: 1.0,
        ),
      ),
      textDirection: TextDirection.ltr,
    )..layout();
    tp.paint(
      canvas,
      Offset(rect.center.dx - tp.width / 2, rect.center.dy - tp.height / 2),
    );
  }

  static void _badgeCircle(
      Canvas canvas, Offset c, double r, Color fill, Color border) {
    canvas.drawShadow(
      Path()..addOval(Rect.fromCircle(center: c, radius: r)),
      Colors.black.withOpacity(0.3),
      2,
      false,
    );
    canvas.drawCircle(c, r, Paint()..color = border);
    canvas.drawCircle(c, r - 2, Paint()..color = fill);
  }

  static void _drawIcon(
      Canvas canvas, IconData icon, Offset c, double size, Color color) {
    final tp = TextPainter(
      text: TextSpan(
        text: String.fromCharCode(icon.codePoint),
        style: TextStyle(
          fontFamily: icon.fontFamily,
          package: icon.fontPackage,
          fontSize: size,
          color: color,
          height: 1.0,
        ),
      ),
      textDirection: TextDirection.ltr,
    )..layout();
    tp.paint(canvas, Offset(c.dx - tp.width / 2, c.dy - tp.height / 2));
  }
}

/// One sync request: who to show and how each pin should look.
class _SyncJob {
  _SyncJob(this.locations, this.specFor, this.palette, this.dpr);
  final List<UserLocation> locations;
  final UserPinSpec Function(UserLocation) specFor;
  final PinPalette palette;
  final double dpr;
}

/// Keeps one map symbol per contact in step with the latest locations.
class NativeUserMarkers {
  NativeUserMarkers(this._controller, {required this.onTap}) {
    _controller.onSymbolTapped.add(_handleTap);
  }

  final ml.MapLibreMapController _controller;
  final void Function(String userId) onTap;

  final Map<String, ml.Symbol> _symbols = {};
  final Map<String, String> _keys = {};
  _SyncJob? _pending;
  bool _running = false;
  bool _disposed = false;

  void _handleTap(ml.Symbol symbol) {
    final id = symbol.data?['userId'];
    if (id is String) onTap(id);
  }

  /// The map wipes all symbols and images when its style (re)loads, e.g.
  /// switching light/dark. Call this from onStyleLoadedCallback, then sync.
  void reset() {
    _symbols.clear();
    _keys.clear();
  }

  /// Request an update. Calls made while one is running are merged: only
  /// the newest request runs next.
  void sync(
    List<UserLocation> locations,
    UserPinSpec Function(UserLocation) specFor,
    PinPalette palette,
    double dpr,
  ) {
    if (_disposed) return;
    _pending = _SyncJob(locations, specFor, palette, dpr);
    if (!_running) _drain();
  }

  Future<void> _drain() async {
    _running = true;
    try {
      while (_pending != null && !_disposed) {
        final job = _pending!;
        _pending = null;
        await _apply(job);
      }
    } catch (e) {
      debugPrint('[NativeUserMarkers] sync failed: $e');
    } finally {
      _running = false;
    }
  }

  Future<void> _apply(_SyncJob job) async {
    final seen = <String>{};
    for (final loc in job.locations) {
      if (!loc.latitude.isFinite || !loc.longitude.isFinite) continue;
      final id = loc.userId;
      seen.add(id);
      final spec = job.specFor(loc);
      final imageName = 'user-pin-$id';
      final geometry = ml.LatLng(loc.latitude, loc.longitude);

      final imageChanged = _keys[id] != spec.cacheKey;
      if (imageChanged) {
        final bytes = await UserPinRenderer.render(spec, job.palette, job.dpr);
        if (_disposed) return;
        // Same name replaces the old image in the map style.
        await _controller.addImage(imageName, bytes);
        _keys[id] = spec.cacheKey;
      }

      final options = ml.SymbolOptions(
        geometry: geometry,
        iconImage: imageName,
        iconAnchor: 'bottom',
        iconSize: 1.0,
      );
      final existing = _symbols[id];
      if (existing == null) {
        _symbols[id] = await _controller.addSymbol(options, {'userId': id});
      } else if (imageChanged || existing.options.geometry != geometry) {
        await _controller.updateSymbol(existing, options);
      }
      if (_disposed) return;
    }

    for (final id in _symbols.keys.toList()) {
      if (seen.contains(id)) continue;
      final symbol = _symbols.remove(id)!;
      _keys.remove(id);
      await _controller.removeSymbol(symbol);
    }
  }

  void dispose() {
    _disposed = true;
    _pending = null;
    _controller.onSymbolTapped.remove(_handleTap);
  }
}
