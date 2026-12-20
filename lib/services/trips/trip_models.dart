import 'dart:math' as math;

/// One recorded reading during a drive.
class TripPoint {
  const TripPoint({
    required this.at,
    required this.lat,
    required this.lng,
    this.speed = -1,
    this.accuracy = 0,
    this.heading = -1,
  });

  final DateTime at;
  final double lat;
  final double lng;

  /// GPS speed in m/s, or below 0 when the reading had none.
  final double speed;

  /// Accuracy radius in meters.
  final double accuracy;

  /// Heading in degrees, or below 0 when unknown.
  final double heading;

  bool get hasSpeed => speed >= 0;

  Map<String, dynamic> toJson() => {
        't': at.millisecondsSinceEpoch,
        'la': lat,
        'lo': lng,
        's': speed,
        'a': accuracy,
        'h': heading,
      };

  static TripPoint? fromJson(Map<String, dynamic> j) {
    final t = j['t'], la = j['la'], lo = j['lo'];
    if (t is! int || la is! num || lo is! num) return null;
    return TripPoint(
      at: DateTime.fromMillisecondsSinceEpoch(t),
      lat: la.toDouble(),
      lng: lo.toDouble(),
      speed: (j['s'] as num?)?.toDouble() ?? -1,
      accuracy: (j['a'] as num?)?.toDouble() ?? 0,
      heading: (j['h'] as num?)?.toDouble() ?? -1,
    );
  }
}

/// A point on a trip's simplified path (what other phones get).
class PathPoint {
  const PathPoint(this.lat, this.lng, this.at);
  final double lat;
  final double lng;
  final DateTime at;
}

/// A finished drive: summary plus its simplified path.
///
/// The same shape is kept for your own trips and for trips received from
/// family members (the `m.grid.trip` message, see [toMessageContent]).
class Trip {
  const Trip({
    required this.id,
    required this.userId,
    required this.startedAt,
    required this.endedAt,
    required this.distanceMeters,
    required this.topSpeedMps,
    required this.path,
  });

  /// Stays the same when a trip is merged with the next one (gas stop), so
  /// a re-upload replaces the earlier copy on other phones.
  final String id;
  final String userId;
  final DateTime startedAt;
  final DateTime endedAt;
  final double distanceMeters;

  /// Highest speed held for 5+ s across 2+ clean readings; null if the
  /// readings were too sparse to tell.
  final double? topSpeedMps;

  /// Simplified path, start to end. Never empty for a stored trip.
  final List<PathPoint> path;

  Duration get duration => endedAt.difference(startedAt);
  PathPoint get start => path.first;
  PathPoint get end => path.last;

  static const msgtype = 'm.grid.trip';

  /// Matrix message content. Coordinates are rounded to 5 decimals
  /// (about 1 m); path times are seconds after [startedAt].
  Map<String, dynamic> toMessageContent() => {
        'msgtype': msgtype,
        'body': 'Drive',
        'gridv': 1,
        'trip': {
          'id': id,
          'start': startedAt.toUtc().toIso8601String(),
          'end': endedAt.toUtc().toIso8601String(),
          'dist_m': distanceMeters.round(),
          if (topSpeedMps != null)
            'top_mps': (topSpeedMps! * 10).round() / 10,
          'path': [
            for (final p in path)
              [
                _round5(p.lat),
                _round5(p.lng),
                p.at.difference(startedAt).inSeconds,
              ],
          ],
        },
      };

  /// Parses a received message. Returns null for anything malformed, so a
  /// bad or hostile message can't break the app.
  static Trip? fromMessageContent(Map<String, dynamic> content,
      {required String userId}) {
    try {
      final t = content['trip'];
      if (t is! Map) return null;
      final id = t['id'];
      if (id is! String || id.isEmpty || id.length > 80) return null;
      final start = DateTime.tryParse('${t['start']}');
      final end = DateTime.tryParse('${t['end']}');
      if (start == null || end == null || end.isBefore(start)) return null;
      if (end.difference(start) > const Duration(days: 2)) return null;
      final dist = t['dist_m'];
      if (dist is! num || dist < 0 || dist > 5000000) return null;
      final top = t['top_mps'];
      final raw = t['path'];
      if (raw is! List || raw.isEmpty || raw.length > 5000) return null;
      final path = <PathPoint>[];
      for (final p in raw) {
        if (p is! List || p.length < 3) return null;
        final la = p[0], lo = p[1], s = p[2];
        if (la is! num || lo is! num || s is! num) return null;
        if (!la.isFinite || !lo.isFinite) return null;
        if (la.abs() > 90 || lo.abs() > 180) return null;
        path.add(PathPoint(la.toDouble(), lo.toDouble(),
            start.add(Duration(seconds: s.toInt()))));
      }
      return Trip(
        id: id,
        userId: userId,
        startedAt: start,
        endedAt: end,
        distanceMeters: dist.toDouble(),
        topSpeedMps:
            top is num && top.isFinite && top >= 0 && top < 150
                ? top.toDouble()
                : null,
        path: path,
      );
    } catch (_) {
      return null;
    }
  }

  /// Local storage form (same as the message, plus the owner).
  Map<String, dynamic> toStorageJson() =>
      {'user': userId, ...toMessageContent()};

  static Trip? fromStorageJson(Map<String, dynamic> j) {
    final user = j['user'];
    if (user is! String) return null;
    return fromMessageContent(j, userId: user);
  }

  static double _round5(double v) => (v * 100000).round() / 100000;
}

/// Distance in meters between two lat/lng points.
double haversineMeters(double lat1, double lon1, double lat2, double lon2) {
  const earthMeters = 6371000.0;
  double rad(double d) => d * math.pi / 180.0;
  final dLat = rad(lat2 - lat1);
  final dLon = rad(lon2 - lon1);
  final a = math.sin(dLat / 2) * math.sin(dLat / 2) +
      math.cos(rad(lat1)) *
          math.cos(rad(lat2)) *
          math.sin(dLon / 2) *
          math.sin(dLon / 2);
  return earthMeters * 2 * math.atan2(math.sqrt(a), math.sqrt(1 - a));
}
