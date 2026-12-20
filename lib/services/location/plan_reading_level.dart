import 'dart:math' as math;

import 'package:libre_location/libre_location.dart' as libre;

import 'plan_send_policy.dart';

/// Which location-library preset the plan wants right now.
///
/// null = plan rules are off; Grid's Sharing mode picks the preset.
/// [LibreLocationService] checks this whenever it (re)applies a preset, so
/// Grid's normal preset pushes (app start, foreground/background changes)
/// can't undo the plan's choice.
class PlanReadingLevel {
  PlanReadingLevel._();
  static libre.TrackingPreset? override;

  /// Plan doc: real GPS for the whole drive, cell/Wi-Fi otherwise.
  static libre.TrackingPreset presetFor({required bool driving}) =>
      driving ? libre.TrackingPreset.high : libre.TrackingPreset.low;
}

enum PlanDriveEvent { started, ended }

/// Decides when a drive starts and ends. GPS (the `high` preset) stays on
/// for the whole drive; trip recording will use the same events.
///
/// Starts on driving evidence: a FRESH activity report of driving (the
/// caller passes `unknown` for reports older than ~2 minutes, because the
/// library only reports changes), or GPS speed of about 15 mph or more
/// that the position confirms ([speedConfirmed]). Evidence also keeps a
/// drive alive (it resets the parked and walk-away clocks).
///
/// A speed alone is never trusted: phones can report a stale speed while
/// standing still (seen on the emulator: ~30 mph forever), which would
/// start a drive and keep it alive for good.
///
/// Ends only on real evidence the drive is over:
/// - parked: motion sensors say not moving for [parkedAfter] (10 min), or
/// - walked away: walking reported AND a known speed under
///   [walkingMaxSpeedMps] (about 5 mph) for [walkAwayAfter] (2 min).
///
/// - (killed app only) no readings at all for a while, see [endIfSilent].
///
/// The end is noticed after these waits, but the car stopped earlier:
/// [stoppedAt] says when, so a trip's end isn't padded by the wait.
///
/// Slow speed alone (traffic, red lights, parking lots) never ends a drive.
/// A reading without a speed can't confirm walking.
class PlanDriveDetector {
  PlanDriveDetector({
    this.parkedAfter = const Duration(minutes: 10),
    this.walkAwayAfter = const Duration(minutes: 2),
    this.walkingMaxSpeedMps = 2.2,
    this.drivingSpeedMps = 6.7, // about 15 mph
  });

  final Duration parkedAfter;
  final double drivingSpeedMps;
  final Duration walkAwayAfter;
  final double walkingMaxSpeedMps;

  /// A previous reading older than this can't confirm a speed; the next
  /// reading has to. Before a drive readings come minutes apart, so this
  /// is generous; the "moved at least half of speed x time" check is what
  /// rejects stuck speeds.
  static const speedConfirmWithin = Duration(minutes: 10);

  /// The last speed check, for the debug log: speed, meters moved from the
  /// previous reading, seconds since it (null without one), confirmed.
  ({double? speed, double? moved, double? seconds, bool confirmed})
      lastCheck = (speed: null, moved: null, seconds: null, confirmed: false);

  /// The last reading had driving speed that couldn't be confirmed yet
  /// (not driving). The caller can take one quick GPS reading to confirm.
  bool get unconfirmedDrivingSpeed =>
      !_driving &&
      !lastCheck.confirmed &&
      (lastCheck.speed ?? 0) >= drivingSpeedMps;

  bool _driving = false;
  // Previous reading's position, for confirming speeds.
  double? _prevLat, _prevLng, _prevAcc;
  DateTime? _prevAt;
  DateTime? _drivingSince;
  DateTime? _lastEvidenceAt;
  DateTime? _stillSince;
  DateTime? _walkingSince;
  DateTime? _lastFixAt;
  DateTime? _stoppedAt;

  bool get isDriving => _driving;

  /// When the car stopped, for the drive that just ended: the start of the
  /// still period (parked), the start of the walking (walked away), or the
  /// last reading (killed app gone silent). Read it right after an
  /// [PlanDriveEvent.ended]; it is not saved.
  DateTime? get stoppedAt => _stoppedAt;
  DateTime? get drivingSince => _drivingSince;

  /// Last time there was driving evidence (for restoring after a restart).
  DateTime? get lastEvidenceAt => _lastEvidenceAt;

  /// Resume a drive that was in progress before the app restarted.
  void restore({required DateTime since, required DateTime lastEvidenceAt}) {
    _driving = true;
    _drivingSince = since;
    _lastEvidenceAt = lastEvidenceAt;
    _lastFixAt = lastEvidenceAt;
    _stillSince = null;
    _walkingSince = null;
  }

  /// True if [speedMps] is driving speed AND the move from the previous
  /// reading matches it: the previous reading is under [speedConfirmWithin]
  /// old, and the distance is at least half of speed x time and more than
  /// both readings' accuracy combined. Without a position it can't be
  /// confirmed.
  bool speedConfirmed({
    required double? speedMps,
    required DateTime now,
    double? lat,
    double? lng,
    double? accuracy,
  }) {
    double? meters, seconds;
    final pLat = _prevLat, pLng = _prevLng, pAt = _prevAt;
    if (lat != null && lng != null && pLat != null && pLng != null &&
        pAt != null) {
      meters = PlanSendPolicy.haversineMeters(pLat, pLng, lat, lng);
      seconds = now.difference(pAt).inMilliseconds / 1000.0;
    }
    var ok = false;
    if (speedMps != null &&
        speedMps >= drivingSpeedMps &&
        meters != null &&
        seconds != null &&
        seconds > 0 &&
        seconds <= speedConfirmWithin.inSeconds) {
      final accuracies =
          math.max(0.0, accuracy ?? 0) + math.max(0.0, _prevAcc ?? 0);
      ok = meters >= 0.5 * speedMps * seconds && meters > accuracies;
    }
    lastCheck =
        (speed: speedMps, moved: meters, seconds: seconds, confirmed: ok);
    return ok;
  }

  /// Call for every location reading. Returns an event if the state changed.
  /// Pass the reading's position ([lat], [lng], [accuracy]) so a driving
  /// speed can be checked against the move ([speedConfirmed]).
  PlanDriveEvent? onFix({
    required PlanActivity reported,
    required DateTime now,
    double? speedMps,
    bool? isMoving,
    double? lat,
    double? lng,
    double? accuracy,
  }) {
    // Only fresh reports and confirmed speed count. No "last known
    // activity" memory here: a stale "driving" could otherwise keep a
    // parked drive alive.
    _lastFixAt = now;
    final fastEnough = speedConfirmed(
        speedMps: speedMps,
        now: now,
        lat: lat,
        lng: lng,
        accuracy: accuracy);
    if (lat != null && lng != null && lat.isFinite && lng.isFinite) {
      _prevLat = lat;
      _prevLng = lng;
      _prevAcc = accuracy;
      _prevAt = now;
    }
    final evidence = reported == PlanActivity.driving || fastEnough;

    if (!_driving) {
      if (!evidence) return null;
      _driving = true;
      _drivingSince = now;
      _lastEvidenceAt = now;
      _lastFixAt = now;
      _stillSince = null;
      _walkingSince = null;
      return PlanDriveEvent.started;
    }

    if (evidence) {
      _lastEvidenceAt = now;
      _stillSince = null;
      _walkingSince = null;
      return null;
    }

    // Parked check: motion sensors say not moving.
    if (isMoving == false) {
      _stillSince ??= now;
    } else if (isMoving == true) {
      _stillSince = null;
    }

    // Walked away: walking AND a known, walking-pace speed.
    final walkingNow = reported == PlanActivity.walking &&
        isMoving != false &&
        speedMps != null &&
        speedMps < walkingMaxSpeedMps;
    if (walkingNow) {
      _walkingSince ??= now;
    } else {
      _walkingSince = null;
    }

    return _checkEnd(now);
  }

  /// Call when the motion sensors change state. Stopping starts the parked
  /// clock even though no more readings may arrive (GPS pauses when still).
  PlanDriveEvent? onMotion({required bool isMoving, required DateTime now}) {
    if (!_driving) return null;
    if (isMoving) {
      _stillSince = null;
      return null;
    }
    _stillSince ??= now;
    return _checkEnd(now);
  }

  /// Call periodically (e.g. every 30 s) while driving, so a parked phone
  /// that sends no readings still ends the drive on time.
  PlanDriveEvent? tick(DateTime now) => _driving ? _checkEnd(now) : null;

  PlanDriveEvent? _checkEnd(DateTime now) {
    final still = _stillSince;
    final walking = _walkingSince;
    final parked = still != null && now.difference(still) >= parkedAfter;
    final walkedAway =
        walking != null && now.difference(walking) >= walkAwayAfter;
    if (!parked && !walkedAway) return null;
    // The car stopped at whichever came first: going still or walking
    // (a phone that went still and then walked away stopped when still).
    final DateTime stopped;
    if (still != null && walking != null) {
      stopped = still.isBefore(walking) ? still : walking;
    } else {
      stopped = still ?? walking!;
    }
    return _end(stopped);
  }

  /// Ends the drive if no reading arrived for [after]. Only for the killed
  /// app, where the service reads every 15 s during a drive no matter what,
  /// so silence means the phone or location was turned off. The open app
  /// can go quiet normally (stopped in traffic, GPS waiting for movement).
  PlanDriveEvent? endIfSilent(DateTime now, Duration after) {
    final lastFix = _lastFixAt;
    if (!_driving || lastFix == null) return null;
    if (now.difference(lastFix) < after) return null;
    return _end(lastFix);
  }

  PlanDriveEvent _end(DateTime stoppedAt) {
    _stoppedAt = stoppedAt;
    _driving = false;
    _drivingSince = null;
    _stillSince = null;
    _walkingSince = null;
    return PlanDriveEvent.ended;
  }

  /// Saved state, so the drive survives the app being killed (the
  /// background handler loads and saves it on every reading).
  Map<String, dynamic> toJson() => {
        'driving': _driving,
        'since': _drivingSince?.millisecondsSinceEpoch,
        'evidence': _lastEvidenceAt?.millisecondsSinceEpoch,
        'still': _stillSince?.millisecondsSinceEpoch,
        'walking': _walkingSince?.millisecondsSinceEpoch,
        'lastFix': _lastFixAt?.millisecondsSinceEpoch,
        'prevLat': _prevLat,
        'prevLng': _prevLng,
        'prevAcc': _prevAcc,
        'prevAt': _prevAt?.millisecondsSinceEpoch,
      };

  void loadJson(Map<String, dynamic> j) {
    DateTime? t(String k) => j[k] is int
        ? DateTime.fromMillisecondsSinceEpoch(j[k] as int)
        : null;
    _driving = j['driving'] == true;
    _drivingSince = t('since');
    _lastEvidenceAt = t('evidence');
    _stillSince = t('still');
    _walkingSince = t('walking');
    _lastFixAt = t('lastFix');
    _prevLat = (j['prevLat'] as num?)?.toDouble();
    _prevLng = (j['prevLng'] as num?)?.toDouble();
    _prevAcc = (j['prevAcc'] as num?)?.toDouble();
    _prevAt = t('prevAt');
  }

  /// Maps the location library's activity names onto the plan's buckets.
  static PlanActivity mapLibraryActivity(String? activity) {
    switch (activity) {
      case 'still':
        return PlanActivity.still;
      case 'walking':
      case 'on_foot':
      case 'running':
        return PlanActivity.walking;
      case 'in_vehicle':
      case 'on_bicycle': // the plan treats cycling like driving
        return PlanActivity.driving;
      default:
        return PlanActivity.unknown;
    }
  }
}
