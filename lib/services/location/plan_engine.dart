import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show kDebugMode;
import 'package:libre_location/libre_location.dart' as libre;
import 'package:shared_preferences/shared_preferences.dart';

import 'location_update.dart';
import 'plan_reading_level.dart';
import 'plan_send_policy.dart';

/// What the plan decided for one reading.
class PlanDecision {
  const PlanDecision({
    required this.post,
    required this.preset,
    this.driveEvent,
    this.stoppedAt,
    this.confirmSpeed = false,
    this.important = false,
  });

  /// Upload this reading now.
  final bool post;

  /// Reading level the phone should be on now.
  final libre.TrackingPreset preset;

  /// Set when a drive started or ended on this reading. On a reading
  /// ([PlanEngine.onFix]) that reading is always sent ([post]). From
  /// [PlanEngine.onMotion] or [PlanEngine.tick] there is no reading, so the
  /// app fetches one and sends it (see [LocationDispatch.driveMoments]).
  final PlanDriveEvent? driveEvent;

  /// With [PlanDriveEvent.ended]: when the car actually stopped (the end is
  /// noticed minutes later). Trips end here, not at the detection.
  final DateTime? stoppedAt;

  /// This reading showed driving speed that couldn't be confirmed yet: take
  /// one quick GPS reading now and feed it to [PlanEngine.onFix], so a drive
  /// starts within ~15-20 s instead of at the next reading (minutes away
  /// before a drive). At most once per [PlanEngine.confirmCooldown].
  final bool confirmSpeed;

  /// [post] is an important moment (stopped, drive start/end, the drive's
  /// 15-minute keep-alive): it goes out even if the phone barely moved.
  final bool important;
}

/// All plan rules for one phone, in one place, with saved state.
///
/// The same engine runs in the normal app ([LocationDispatch]) and in the
/// Android background handler that runs while the app is killed, so
/// location behaves the same whether the app is open, in the background,
/// or closed. State is saved to SharedPreferences after every decision.
class PlanEngine {
  PlanEngine({PlanSendPolicy? policy, PlanDriveDetector? drive})
      : policy = policy ?? PlanSendPolicy(),
        drive = drive ?? PlanDriveDetector();

  static const prefsKey = 'plan_engine_state';

  /// Activity reports older than this count as unknown: the library only
  /// reports changes, so an old "driving" may no longer be true.
  static const reportFreshFor = Duration(minutes: 2);

  final PlanSendPolicy policy;
  final PlanDriveDetector drive;

  /// A phone stuck reporting a speed while still would otherwise ask for a
  /// GPS reading on every reading.
  static const confirmCooldown = Duration(minutes: 5);
  DateTime? _confirmAskedAt;

  PlanActivity _reported = PlanActivity.unknown;
  DateTime? _reportedAt;

  // Last reading, for working out speed when a reading has none.
  double? _prevLat, _prevLng, _prevAcc;
  DateTime? _prevAt;

  libre.TrackingPreset get preset =>
      PlanReadingLevel.presetFor(driving: drive.isDriving);

  /// Any activity source (the location library today, Google's activity
  /// recognition on Android later) reports here.
  void reportActivity(PlanActivity activity, DateTime at) {
    _reported = activity;
    _reportedAt = at;
  }

  PlanActivity freshReport(DateTime now) {
    final at = _reportedAt;
    if (at == null || now.difference(at) > reportFreshFor) {
      return PlanActivity.unknown;
    }
    return _reported;
  }

  /// [endDriveAfterSilence]: killed app only, see
  /// [PlanDriveDetector.endIfSilent].
  PlanDecision onFix(LocationUpdate fix, DateTime now,
      {Duration? endDriveAfterSilence}) {
    // Check the time since the last reading first, then this reading.
    final silenceEvent = endDriveAfterSilence == null
        ? drive.tick(now)
        : (drive.endIfSilent(now, endDriveAfterSilence) ?? drive.tick(now));
    final speed = _speedFor(fix);
    _prevLat = fix.latitude;
    _prevLng = fix.longitude;
    _prevAcc = fix.accuracy;
    _prevAt = fix.timestamp;
    final event = drive.onFix(
          reported: freshReport(now),
          now: now,
          speedMps: speed,
          isMoving: fix.isMoving,
          lat: fix.latitude,
          lng: fix.longitude,
          accuracy: fix.accuracy,
        ) ??
        silenceEvent;
    // Drive start and end are important moments: send right away, so
    // viewers see the car badge appear and go (the message carries
    // `driving`).
    final bool post;
    final bool important;
    if (event != null) {
      policy.recordSent(fix, now);
      post = true;
      important = true;
    } else {
      var p = policy.shouldPost(fix, now, driving: drive.isDriving);
      var imp = p && policy.lastPostImportant;
      if (_announceRestoredDrive && drive.isDriving && !p) {
        // A drive picked up from saved state (app restarted mid-drive) had
        // no "drive started" send this session: send one now so viewers
        // get the car badge without waiting up to 15 min.
        policy.recordSent(fix, now);
        p = true;
        imp = true;
        print('[Plan] drive restored at startup: sending driving=true now');
      }
      post = p;
      important = imp;
    }
    _announceRestoredDrive = false;
    var confirm = false;
    if (drive.unconfirmedDrivingSpeed) {
      final asked = _confirmAskedAt;
      if (asked == null ||
          now.difference(asked) >= confirmCooldown ||
          now.isBefore(asked)) {
        confirm = true;
        _confirmAskedAt = now;
      }
    }
    if (kDebugMode) print(readingLog(drive));
    return _decision(post, event, confirmSpeed: confirm, important: important);
  }

  /// Debug log line for one reading, e.g.
  /// `[Plan] reading speed=13.4 m/s moved=180 m in 15 s, confirmed=yes,
  /// driving=no`.
  static String readingLog(PlanDriveDetector d) {
    final c = d.lastCheck;
    final speed = c.speed == null ? '?' : c.speed!.toStringAsFixed(1);
    final moved = c.moved == null || c.seconds == null
        ? 'moved=? (no previous reading)'
        : 'moved=${c.moved!.round()} m in ${c.seconds!.round()} s';
    return '[Plan] reading speed=$speed m/s $moved, '
        'confirmed=${c.confirmed ? 'yes' : 'no'}, '
        'driving=${d.isDriving ? 'yes' : 'no'}';
  }

  PlanDecision _decision(bool post, PlanDriveEvent? event,
          {bool confirmSpeed = false, bool important = false}) =>
      PlanDecision(
        important: important,
        post: post,
        preset: preset,
        driveEvent: event,
        stoppedAt: event == PlanDriveEvent.ended ? drive.stoppedAt : null,
        confirmSpeed: confirmSpeed,
      );

  /// Whether this phone is on a drive now (sent as `driving`).
  bool get isDriving => drive.isDriving;

  /// A send made outside [onFix] (the drive-moment send after [onMotion] or
  /// [tick] changed the drive with no reading in hand).
  void recordSent(LocationUpdate fix, DateTime now) =>
      policy.recordSent(fix, now);

  bool _announceRestoredDrive = false;

  /// Call after loading saved state at app start: if a drive is in
  /// progress, the next reading is sent (driving=true) as an important
  /// moment. Returns whether a drive was restored.
  bool announceRestoredDrive() {
    _announceRestoredDrive = drive.isDriving;
    return _announceRestoredDrive;
  }

  PlanDecision onMotion(bool isMoving, DateTime now) {
    policy.onMotionChanged(isMoving);
    final event = drive.onMotion(isMoving: isMoving, now: now);
    return _decision(false, event);
  }

  PlanDecision tick(DateTime now) => _decision(false, drive.tick(now));

  /// GPS speed when the reading has one; otherwise the speed implied by the
  /// last two readings. Cell/Wi-Fi readings rarely carry a speed, and their
  /// error can fake one, so the implied speed only counts when the move is
  /// bigger than both readings' accuracy combined.
  double? _speedFor(LocationUpdate fix) {
    if (fix.speed > 0) return fix.speed;
    final lat = _prevLat, lng = _prevLng, acc = _prevAcc, at = _prevAt;
    if (lat == null || lng == null || acc == null || at == null) return null;
    final seconds = fix.timestamp.difference(at).inMilliseconds / 1000.0;
    if (seconds < 20 || seconds > 600) return null;
    final meters = PlanSendPolicy.haversineMeters(
        lat, lng, fix.latitude, fix.longitude);
    if (meters <= math.max(0, acc) + math.max(0, fix.accuracy)) return null;
    return meters / seconds;
  }

  Map<String, dynamic> toJson() => {
        'v': 1,
        'policy': policy.toJson(),
        'drive': drive.toJson(),
        'reported': _reported.name,
        'reportedAt': _reportedAt?.millisecondsSinceEpoch,
        'prevLat': _prevLat,
        'prevLng': _prevLng,
        'prevAcc': _prevAcc,
        'prevAt': _prevAt?.millisecondsSinceEpoch,
        'confirmAskedAt': _confirmAskedAt?.millisecondsSinceEpoch,
      };

  void loadJson(Map<String, dynamic> j) {
    if (j['policy'] is Map) {
      policy.loadJson(Map<String, dynamic>.from(j['policy'] as Map));
    }
    if (j['drive'] is Map) {
      drive.loadJson(Map<String, dynamic>.from(j['drive'] as Map));
    }
    _reported = PlanActivity.values.firstWhere(
      (a) => a.name == j['reported'],
      orElse: () => PlanActivity.unknown,
    );
    final ra = j['reportedAt'];
    _reportedAt = ra is int ? DateTime.fromMillisecondsSinceEpoch(ra) : null;
    _prevLat = (j['prevLat'] as num?)?.toDouble();
    _prevLng = (j['prevLng'] as num?)?.toDouble();
    _prevAcc = (j['prevAcc'] as num?)?.toDouble();
    final pa = j['prevAt'];
    _prevAt = pa is int ? DateTime.fromMillisecondsSinceEpoch(pa) : null;
    final ca = j['confirmAskedAt'];
    _confirmAskedAt =
        ca is int ? DateTime.fromMillisecondsSinceEpoch(ca) : null;
  }

  /// Loads the saved engine, or a fresh one if nothing valid is saved.
  static PlanEngine load(SharedPreferences prefs) {
    final engine = PlanEngine();
    final raw = prefs.getString(prefsKey);
    if (raw == null) return engine;
    try {
      engine.loadJson(Map<String, dynamic>.from(jsonDecode(raw) as Map));
    } catch (_) {
      // Corrupt or older format: start fresh rather than crash.
    }
    return engine;
  }

  Future<void> save(SharedPreferences prefs) =>
      prefs.setString(prefsKey, jsonEncode(toJson()));
}
