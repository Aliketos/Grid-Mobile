import 'dart:math' as math;

import 'location_update.dart';

/// A plan upload uses its reading as-is when it's at least this accurate;
/// otherwise the app tries a quick GPS snapshot first.
const double planSnapshotAccuracyMeters = 20.0;

/// Sending rules from the "Location sending and GPS plan" doc
/// (nobody-viewing case). Pure Dart with an injected clock, so every rule
/// is unit-tested without a phone or emulator.
///
/// Rules implemented here:
/// - First valid fix of a session is always sent.
/// - Final update when the person stops moving (an "important moment").
/// - Otherwise a "latest location" goes out at most every 15 minutes, and
///   only if the phone [actuallyMoved]. The 15 minutes has [latestSlack]
///   (1 min) of give: readings don't land on exact minutes, and one arriving
///   at 14:58 must not push the send to the next reading, 15 min later.
/// - Nothing is ever sent just because time passed while still
///   (no "still here" heartbeat).
///
/// Drive start and end are important moments too, but they're decided by
/// the drive detector, so [PlanEngine] sends them with [recordSent].
///
/// Not here yet (later steps): place arrive/leave, battery moments, viewing leases and Locate.
class PlanSendPolicy {
  PlanSendPolicy({
    this.latestInterval = const Duration(minutes: 15),
    this.latestSlack = const Duration(minutes: 1),
    this.minMoveMeters = 20.0,
  });

  /// Target gap between "latest location" uploads while moving.
  final Duration latestInterval;

  /// A latest location may go out this much before [latestInterval]
  /// (so at 14 min or later), so reading timing can't turn 15 min into 30.
  final Duration latestSlack;

  /// Smallest real move that counts, before accuracy is considered.
  final double minMoveMeters;

  LocationUpdate? _lastSent;
  DateTime? _lastSentAt;
  bool _justStopped = false;

  /// Feed motion changes from the location library. A switch to "not
  /// moving" arms one final "arrived here" update.
  void onMotionChanged(bool isMoving) {
    if (!isMoving && _lastSent != null) _justStopped = true;
  }

  /// actuallyMoved = motion sensors say moving AND the fix is farther from
  /// the last SENT location than max(20 m, the fix's accuracy).
  bool actuallyMoved(LocationUpdate fix) {
    final last = _lastSent;
    if (last == null) return true;
    if (!fix.isMoving) return false;
    final threshold = math.max(minMoveMeters, fix.accuracy);
    return haversineMeters(
          last.latitude, last.longitude, fix.latitude, fix.longitude) >
        threshold;
  }

  /// True if [fix] should be uploaded now. Records it when true.
  /// The caller has already rejected paused sharing and invalid coordinates.
  ///
  /// [driving]: on a drive, the 15-minute latest location goes out even
  /// without a real move (a long standstill in traffic), so viewers' car
  /// badge (which drops after 20 min with no message) stays on mid-drive.
  bool shouldPost(LocationUpdate fix, DateTime now, {bool driving = false}) {
    lastPostImportant = false;
    // First fix of the session.
    if (_lastSent == null || _lastSentAt == null) {
      _record(fix, now);
      return true;
    }

    // Final update on stop, so others see where the person arrived.
    if (_justStopped) {
      _justStopped = false;
      _record(fix, now);
      lastPostImportant = true;
      return true;
    }

    // Latest location: every 15 min (14 with the slack), only after a real
    // move; during a drive, even without one.
    if (now.difference(_lastSentAt!) >= latestInterval - latestSlack) {
      final moved = actuallyMoved(fix);
      if (driving || moved) {
        // Mid-drive without a real move: the keep-alive for the car badge,
        // which must go out even though the position barely changed.
        lastPostImportant = !moved;
        _record(fix, now);
        return true;
      }
    }

    return false;
  }

  /// Whether the last [shouldPost] that returned true was an important
  /// moment (the stop update, or a drive keep-alive without a move).
  bool lastPostImportant = false;

  /// Records a send decided outside these rules (an important moment such
  /// as a drive start or end), so the 15-minute timer and the "moved" check
  /// count from it.
  void recordSent(LocationUpdate fix, DateTime now) => _record(fix, now);

  void _record(LocationUpdate fix, DateTime at) {
    _lastSent = fix;
    _lastSentAt = at;
  }

  /// Saved state, so the rules survive the app being killed.
  Map<String, dynamic> toJson() => {
        'lat': _lastSent?.latitude,
        'lng': _lastSent?.longitude,
        'acc': _lastSent?.accuracy,
        'at': _lastSentAt?.millisecondsSinceEpoch,
        'stopped': _justStopped,
      };

  void loadJson(Map<String, dynamic> j) {
    final lat = (j['lat'] as num?)?.toDouble();
    final lng = (j['lng'] as num?)?.toDouble();
    final at = j['at'];
    if (lat != null && lng != null && at is int) {
      final when = DateTime.fromMillisecondsSinceEpoch(at);
      _lastSent = LocationUpdate(
        latitude: lat,
        longitude: lng,
        accuracy: (j['acc'] as num?)?.toDouble() ?? 0,
        speed: 0,
        heading: 0,
        altitude: 0,
        timestamp: when,
        isMoving: false,
      );
      _lastSentAt = when;
    } else {
      _lastSent = null;
      _lastSentAt = null;
    }
    _justStopped = j['stopped'] == true;
  }

  /// Distance in meters between two lat/lng points.
  static double haversineMeters(
      double lat1, double lon1, double lat2, double lon2) {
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
}

/// Activity buckets used by the plan.
enum PlanActivity { still, walking, driving, unknown }

/// The plan's unknown-activity rule:
/// 1. Use the last known activity if it is from the past few minutes.
/// 2. No recent history: use GPS speed (about 15 mph or faster = driving).
/// 3. Nothing to go on: walking if moving, still if not.
///
/// Used later for GPS reading levels and viewing; not by [PlanSendPolicy].
class PlanActivityResolver {
  PlanActivityResolver({
    this.memory = const Duration(minutes: 5),
    this.drivingSpeedMps = 6.7, // about 15 mph
  });

  final Duration memory;
  final double drivingSpeedMps;

  PlanActivity? _last;
  DateTime? _lastAt;

  PlanActivity resolve({
    required PlanActivity reported,
    required DateTime now,
    double? speedMps,
    bool? isMoving,
  }) {
    if (reported != PlanActivity.unknown) {
      _last = reported;
      _lastAt = now;
      return reported;
    }
    final last = _last;
    final lastAt = _lastAt;
    if (last != null && lastAt != null && now.difference(lastAt) <= memory) {
      return last;
    }
    if (speedMps != null && speedMps >= drivingSpeedMps) {
      return PlanActivity.driving;
    }
    if (isMoving == false) return PlanActivity.still;
    return PlanActivity.walking;
  }
}
