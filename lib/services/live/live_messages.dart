import 'dart:math' as math;

import '../trips/trip_math.dart';
import '../trips/trip_models.dart';

/// Live viewing messages (docs/PLAN.md, "When someone opens the app").
///
/// - [ViewLease] (`m.grid.live_lease`), viewer -> driver: "send to me
///   until X". An unencrypted room state event in the direct room with the
///   driver (or a shared group room if there's none), state_key = the
///   viewer's user ID. The driver reads it from room state: the open app
///   from its sync, a swiped-away phone with a direct state request (no
///   sync), so both use one path.
/// - [LivePoint] (`m.grid.live`), driver -> viewer: every 15 s while a
///   lease is active. Encrypted to-device message to the viewer only.
/// - [LivePathPart] (`m.grid.live.path`), driver -> viewer: the drive so
///   far, once when a viewer starts watching, split into parts. Encrypted
///   to-device, like live points.
class LiveTiming {
  LiveTiming._();

  /// A lease asks for this much time ("until now + 3 min").
  static const leaseLength = Duration(minutes: 3);

  /// The viewer renews about every minute while its app is open.
  static const renewEvery = Duration(minutes: 1);

  /// The driver never honors a lease for longer than this after it
  /// arrives: to-device messages can be delivered late.
  static const honorAtMost = Duration(minutes: 3);

  /// The driver sends a live point this often while any lease is active.
  static const sendEvery = Duration(seconds: 15);

  /// No live point this long after the viewer started asking (or since the
  /// last one): "Can't get live updates".
  static const unavailableAfter = Duration(seconds: 30);

  /// Swiped-away driver: how often to read the lease state from the
  /// server.
  static const checkIdle = Duration(seconds: 60);
  static const checkLeased = Duration(seconds: 15);
}

/// Viewer -> driver: "send live updates to me until [until]".
/// [until] is an absolute time, so an old one can be recognized.
class ViewLease {
  const ViewLease(this.until);

  /// Room state event type; the state_key is the viewer's user ID.
  static const stateType = 'm.grid.live_lease';

  final DateTime until;

  Map<String, dynamic> toContent() => {'until': until.millisecondsSinceEpoch};

  static ViewLease? fromContent(Map<String, dynamic> c) {
    final u = c['until'];
    if (u is! int || u <= 0) return null;
    return ViewLease(DateTime.fromMillisecondsSinceEpoch(u));
  }
}

/// Driver -> viewer: one live reading.
class LivePoint {
  const LivePoint({
    required this.at,
    required this.lat,
    required this.lng,
    required this.accuracy,
    this.speed,
    this.peak,
    this.heading,
    this.battery,
    this.charging,
    this.tripId,
  });

  static const type = 'm.grid.live';

  final DateTime at;
  final double lat;
  final double lng;
  final double accuracy;

  /// Current speed, m/s.
  final double? speed;

  /// Peak speed since the last live point (held 5+ s, filtered), m/s.
  final double? peak;
  final double? heading;

  /// Battery 0.0-1.0.
  final double? battery;
  final bool? charging;

  /// The drive this point belongs to, to join it to the catch-up path.
  final String? tripId;

  Map<String, dynamic> toContent() => {
        'v': 1,
        't': at.millisecondsSinceEpoch,
        'la': _round6(lat),
        'lo': _round6(lng),
        'a': accuracy.round(),
        if (speed != null) 's': _round1(speed!),
        if (peak != null) 'pk': _round1(peak!),
        if (heading != null) 'h': heading!.round(),
        if (battery != null) 'b': _round2(battery!),
        if (charging != null) 'c': charging,
        if (tripId != null) 'trip': tripId,
      };

  static LivePoint? fromContent(Map<String, dynamic> c) {
    final t = c['t'], la = c['la'], lo = c['lo'], a = c['a'];
    if (t is! int || la is! num || lo is! num) return null;
    final lat = la.toDouble(), lng = lo.toDouble();
    if (!lat.isFinite || !lng.isFinite || lat.abs() > 90 || lng.abs() > 180) {
      return null;
    }
    double? speedOf(Object? v) {
      if (v is! num) return null;
      final d = v.toDouble();
      // Over ~335 mph is not a car.
      return d.isFinite && d >= 0 && d < 150 ? d : null;
    }

    final b = c['b'];
    final h = c['h'];
    final trip = c['trip'];
    return LivePoint(
      at: DateTime.fromMillisecondsSinceEpoch(t),
      lat: lat,
      lng: lng,
      accuracy: a is num && a.isFinite && a >= 0 ? a.toDouble() : 0,
      speed: speedOf(c['s']),
      peak: speedOf(c['pk']),
      heading: h is num && h.isFinite ? h.toDouble() : null,
      battery: b is num && b >= 0 && b <= 1 ? b.toDouble() : null,
      charging: c['c'] is bool ? c['c'] as bool : null,
      tripId: trip is String && trip.length <= 80 ? trip : null,
    );
  }

  static double _round6(double v) => (v * 1e6).round() / 1e6;
  static double _round2(double v) => (v * 100).round() / 100;
  static double _round1(double v) => (v * 10).round() / 10;
}

/// Driver -> viewer: part [part] of [parts] of the drive so far, so the
/// trail starts at the trip's start point.
class LivePathPart {
  const LivePathPart({
    required this.tripId,
    required this.startedAt,
    required this.part,
    required this.parts,
    required this.path,
  });

  static const type = 'm.grid.live.path';

  /// Points per message. A point is about 30 bytes of JSON, so 500 is
  /// ~15 KB before encryption: well under the server's 64 KB limit.
  static const maxPointsPerPart = 500;

  final String tripId;
  final DateTime startedAt;
  final int part;
  final int parts;
  final List<PathPoint> path;

  Map<String, dynamic> toContent() => {
        'v': 1,
        'trip': tripId,
        'start': startedAt.millisecondsSinceEpoch,
        'part': part,
        'parts': parts,
        'path': [
          for (final p in path)
            [
              _round5(p.lat),
              _round5(p.lng),
              p.at.difference(startedAt).inSeconds,
            ],
        ],
      };

  static LivePathPart? fromContent(Map<String, dynamic> c) {
    final trip = c['trip'], start = c['start'];
    final part = c['part'], parts = c['parts'], raw = c['path'];
    if (trip is! String || trip.isEmpty || trip.length > 80) return null;
    if (start is! int || part is! int || parts is! int || raw is! List) {
      return null;
    }
    if (parts < 1 || parts > 10 || part < 0 || part >= parts) return null;
    if (raw.length > maxPointsPerPart) return null;
    final startedAt = DateTime.fromMillisecondsSinceEpoch(start);
    final path = <PathPoint>[];
    for (final p in raw) {
      if (p is! List || p.length < 3) return null;
      final la = p[0], lo = p[1], s = p[2];
      if (la is! num || lo is! num || s is! int) return null;
      if (la.abs() > 90 || lo.abs() > 180 || s < 0) return null;
      path.add(PathPoint(la.toDouble(), lo.toDouble(),
          startedAt.add(Duration(seconds: s))));
    }
    return LivePathPart(
        tripId: trip,
        startedAt: startedAt,
        part: part,
        parts: parts,
        path: path);
  }

  /// The drive so far, from its recorded points: cleaned and simplified like
  /// a trip's shared path (at most 1,500 points), then split into parts of
  /// at most [maxPointsPerPart]. Empty when there's nothing to draw.
  static List<LivePathPart> build(String tripId, List<TripPoint> recorded) {
    final sorted = List.of(recorded)..sort((a, b) => a.at.compareTo(b.at));
    final clean = TripMath.clean(sorted);
    if (clean.length < 2) return const [];
    final shared = TripMath.sharedPath(clean);
    final parts = (shared.length / maxPointsPerPart).ceil();
    final startedAt = shared.first.at;
    return [
      for (var i = 0; i < parts; i++)
        LivePathPart(
          tripId: tripId,
          startedAt: startedAt,
          part: i,
          parts: parts,
          path: [
            for (final p in shared.sublist(i * maxPointsPerPart,
                math.min(shared.length, (i + 1) * maxPointsPerPart)))
              PathPoint(p.lat, p.lng, p.at),
          ],
        ),
    ];
  }

  static double _round5(double v) => (v * 100000).round() / 100000;
}
