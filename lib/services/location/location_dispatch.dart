import 'dart:async';
import 'dart:math' as math;

import 'package:libre_location/libre_location.dart' as libre;
import 'package:shared_preferences/shared_preferences.dart';

import '../../utilities/lat_lng_validation.dart';
import '../sharing_state_notifier.dart';
import 'location_service_config.dart';
import 'location_update.dart';
import 'plan_reading_level.dart';
import 'plan_send_policy.dart';

/// User-facing "Sharing mode" — maps to a `libre_location` preset plus a
/// throttling profile inside [LocationDispatch].
enum SharingMode { light, balanced, live }

extension SharingModePref on SharingMode {
  String get prefValue => switch (this) {
        SharingMode.light => 'light',
        SharingMode.balanced => 'balanced',
        SharingMode.live => 'live',
      };

  libre.TrackingPreset get preset => switch (this) {
        SharingMode.light => libre.TrackingPreset.low,
        SharingMode.balanced => libre.TrackingPreset.balanced,
        SharingMode.live => libre.TrackingPreset.high,
      };

  /// The service-layer tier LocationManager pushes for this mode. Kept
  /// beside [preset] so the two mappings cannot drift apart.
  TrackingMode get trackingMode => switch (this) {
        SharingMode.light => TrackingMode.batterySaver,
        SharingMode.balanced => TrackingMode.normal,
        SharingMode.live => TrackingMode.live,
      };

  static SharingMode fromPrefValue(String? raw) => switch (raw) {
        'light' => SharingMode.light,
        'live' => SharingMode.live,
        _ => SharingMode.balanced,
      };
}

/// Coarse activity bucket derived from `libre_location.onActivityChange`.
enum LocationActivity { still, walking, inVehicle, unknown }

/// Decides which raw GPS fixes become Matrix posts.
///
/// Sits between `LocationManager.locationStream` and
/// `RoomService.updateRooms`. Maintains a small state machine driven by
/// the plugin's motion + activity streams; throttles posting per state +
/// per current [SharingMode]; respects [SharingStateNotifier.isPaused]
/// (the single chokepoint that closes both the mid-session-incognito
/// bug and the auto-pause-at-home flow).
///
/// `start()` is idempotent — safe to call once at app boot.
class LocationDispatch {
  LocationDispatch(this._sharingState);

  final SharingStateNotifier _sharingState;

  SharingMode _mode = SharingMode.balanced;
  LocationActivity _activity = LocationActivity.unknown;
  DateTime? _lastPostAt;
  LocationUpdate? _lastPostedLocation;

  /// True after a STILL transition until the next post drains it. Forces
  /// one "final" post when the user stops moving so contacts see the
  /// resting position immediately.
  bool _justEnteredStill = false;

  // Cruise-mode detection (sustained high-speed driving). Lets the
  // throttle relax once we're confident the user is on the highway —
  // posting every 250m/30s on I-95 for 2 hours is the case that wrecks
  // the battery if we don't back off.
  DateTime? _highSpeedSince;
  bool _isCruising = false;

  StreamSubscription<libre.Position>? _motionSub;
  StreamSubscription<libre.ActivityEvent>? _activitySub;

  bool _started = false;

  // New sending rules from the "Location sending and GPS plan" doc.
  // Off by default for now so Grid's modes stay the baseline for battery
  // comparisons; switched in Developer settings (pref 'plan_rules_enabled').
  // Listed in DEV_NOTES.md until it becomes the default.
  final PlanSendPolicy _plan = PlanSendPolicy();
  final PlanDriveDetector _planDrive = PlanDriveDetector();
  PlanActivity _planReported = PlanActivity.unknown;
  DateTime? _planReportedAt;
  LocationUpdate? _planPrevFix;
  Timer? _planDriveTimer;
  bool _planRules = false;

  /// Activity reports older than this count as unknown: the library only
  /// reports changes, so an old "driving" may no longer be true.
  static const _planReportFreshFor = Duration(minutes: 2);

  /// A saved drive is resumed after an app restart if its last driving
  /// evidence is this recent.
  static const _planDriveResumeWithin = Duration(minutes: 10);

  /// Whether the plan's sending rules are active instead of Grid's.
  bool get planRulesEnabled => _planRules;

  /// Turns the plan's sending rules on or off, and remembers the choice.
  Future<void> setPlanRules(bool enabled) async {
    _planRules = enabled;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('plan_rules_enabled', enabled);
    if (enabled) {
      _startPlanDriveTimer();
      await _applyPlanPreset(
          PlanReadingLevel.presetFor(driving: _planDrive.isDriving));
    } else {
      _planDriveTimer?.cancel();
      _planDriveTimer = null;
      // Hand the preset back to the Sharing mode.
      PlanReadingLevel.override = null;
      await _setPresetIfTracking(_mode.preset);
    }
  }

  /// Hook for activity sources. Today: the location library (wired in
  /// start()). Planned: Google's activity recognition on Android, which
  /// detects driving far better than accelerometer heuristics. Any source
  /// can call this; newer reports replace older ones.
  void reportPlanActivity(PlanActivity activity, {DateTime? at}) {
    _planReported = activity;
    _planReportedAt = at ?? DateTime.now();
  }

  PlanActivity _freshPlanReport(DateTime now) {
    final at = _planReportedAt;
    if (at == null || now.difference(at) > _planReportFreshFor) {
      return PlanActivity.unknown;
    }
    return _planReported;
  }

  /// Checks every 30 s whether a parked drive has ended, because a parked
  /// phone may send no readings at all (GPS pauses when still).
  void _startPlanDriveTimer() {
    _planDriveTimer?.cancel();
    _planDriveTimer = Timer.periodic(const Duration(seconds: 30), (_) {
      if (!_planRules) return;
      _onPlanDriveEvent(_planDrive.tick(DateTime.now()));
      // Keep the saved drive fresh so a restart mid-drive resumes GPS.
      if (_planDrive.isDriving) unawaited(_savePlanDrive());
    });
  }

  void _onPlanDriveEvent(PlanDriveEvent? event) {
    if (event != null) {
      print('[Plan] drive ${event.name}');
      unawaited(_savePlanDrive());
    }
    final preset = PlanReadingLevel.presetFor(driving: _planDrive.isDriving);
    if (preset != PlanReadingLevel.override) {
      unawaited(_applyPlanPreset(preset));
    }
  }

  Future<void> _savePlanDrive() async {
    final prefs = await SharedPreferences.getInstance();
    final since = _planDrive.drivingSince;
    final evidence = _planDrive.lastEvidenceAt;
    if (_planDrive.isDriving && since != null && evidence != null) {
      await prefs.setInt('plan_drive_since', since.millisecondsSinceEpoch);
      await prefs.setInt(
          'plan_drive_evidence', evidence.millisecondsSinceEpoch);
    } else {
      await prefs.remove('plan_drive_since');
      await prefs.remove('plan_drive_evidence');
    }
  }

  void _restorePlanDrive(SharedPreferences prefs) {
    final since = prefs.getInt('plan_drive_since');
    final evidence = prefs.getInt('plan_drive_evidence');
    if (since == null || evidence == null) return;
    final evidenceAt = DateTime.fromMillisecondsSinceEpoch(evidence);
    if (DateTime.now().difference(evidenceAt) > _planDriveResumeWithin) return;
    _planDrive.restore(
      since: DateTime.fromMillisecondsSinceEpoch(since),
      lastEvidenceAt: evidenceAt,
    );
  }

  /// Plan rules: update the drive state from this fix and switch the
  /// reading level when it changes (GPS for the whole drive).
  void _updatePlanPreset(LocationUpdate fix, DateTime now) {
    final prev = _planPrevFix;
    _planPrevFix = fix;
    _onPlanDriveEvent(_planDrive.onFix(
      reported: _freshPlanReport(now),
      now: now,
      speedMps: _planSpeed(prev, fix),
      isMoving: fix.isMoving,
    ));
  }

  /// GPS speed when the fix has one; otherwise the speed implied by the
  /// last two fixes. Cell/Wi-Fi fixes rarely carry a speed, and their
  /// error can fake one, so the implied speed only counts when the move
  /// is bigger than both fixes' accuracy combined.
  static double? _planSpeed(LocationUpdate? prev, LocationUpdate fix) {
    if (fix.speed > 0) return fix.speed;
    if (prev == null) return null;
    final seconds =
        fix.timestamp.difference(prev.timestamp).inMilliseconds / 1000.0;
    if (seconds < 20 || seconds > 600) return null;
    final meters = _haversineMeters(
        prev.latitude, prev.longitude, fix.latitude, fix.longitude);
    if (meters <= prev.accuracy + fix.accuracy) return null;
    return meters / seconds;
  }

  Future<void> _applyPlanPreset(libre.TrackingPreset preset) async {
    print('[Plan] reading level -> ${preset.name}');
    PlanReadingLevel.override = preset;
    await _setPresetIfTracking(preset);
  }

  /// setPreset starts tracking if it isn't running, so only call it while
  /// tracking is already on (never before permission or while stopped).
  static Future<void> _setPresetIfTracking(libre.TrackingPreset preset) async {
    try {
      if (await libre.LibreLocation.isTracking) {
        await libre.LibreLocation.setPreset(preset);
      }
    } catch (_) {
      // Plugin not ready; the override is applied when tracking starts.
    }
  }

  // Fires once per successful post to rooms. UI (the sharing pill) listens
  // to animate a "just broadcast" cue. Never emits while sharing is paused.
  final _broadcastController = StreamController<void>.broadcast();

  /// Broadcast tick — one event per successful location post to rooms.
  Stream<void> get onBroadcast => _broadcastController.stream;

  /// Mirrors [SharingStateNotifier.isPaused] for callers that only hold a
  /// dispatch reference (e.g. the sharing pill cue).
  bool get isPaused => _sharingState.isPaused;

  /// Called by [RoomService] after a successful post. Suppressed while
  /// paused/incognito so the cue never fires when we aren't really sharing.
  void notifyBroadcast() {
    if (_sharingState.isPaused) return;
    if (_broadcastController.isClosed) return;
    _broadcastController.add(null);
  }

  Future<void> start() async {
    if (_started) return;
    _started = true;

    // Hydrate the user-chosen mode without blocking the start path.
    final prefs = await SharedPreferences.getInstance();
    _mode = SharingModePref.fromPrefValue(prefs.getString('sharing_mode'));
    _planRules = prefs.getBool('plan_rules_enabled') ?? false;
    if (_planRules) {
      _restorePlanDrive(prefs);
      _startPlanDriveTimer();
      // Takes effect when tracking starts (LibreLocationService reads it).
      PlanReadingLevel.override =
          PlanReadingLevel.presetFor(driving: _planDrive.isDriving);
    }

    _motionSub = libre.LibreLocation.onMotionChange.listen((p) {
      _plan.onMotionChanged(p.isMoving);
      if (_planRules) {
        _onPlanDriveEvent(
            _planDrive.onMotion(isMoving: p.isMoving, now: DateTime.now()));
      }
      if (!p.isMoving) {
        _justEnteredStill = true;
      }
    });
    _activitySub = libre.LibreLocation.onActivityChange.listen((e) {
      _activity = _mapActivity(e.activity);
      reportPlanActivity(PlanDriveDetector.mapLibraryActivity(e.activity));
    });
  }

  Future<void> stop() async {
    await _motionSub?.cancel();
    _motionSub = null;
    await _activitySub?.cancel();
    _activitySub = null;
    _planDriveTimer?.cancel();
    _planDriveTimer = null;
    _started = false;
  }

  void dispose() {
    _broadcastController.close();
  }

  SharingMode get mode => _mode;

  /// Switches the user-facing mode. Persists the choice, swaps the
  /// underlying `libre_location` preset, and rewires the throttle on
  /// the next fix.
  Future<void> setMode(SharingMode mode) async {
    if (_mode == mode) return;
    _mode = mode;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('sharing_mode', mode.prefValue);
    // Plan rules pick the preset themselves; the mode is kept for later.
    if (_planRules) return;
    try {
      await libre.LibreLocation.setPreset(mode.preset);
    } catch (_) {
      // Plugin may not be tracking yet (e.g. user hasn't granted
      // location permission). The chosen mode is persisted; when
      // tracking starts the chosen preset will be applied via
      // libre's normal start path.
    }
  }

  /// Returns true if [fix] should be posted to Matrix. Records the post
  /// for distance/interval bookkeeping when true.
  bool shouldPost(LocationUpdate fix) {
    if (_sharingState.isPaused) return false;

    // Reject a NaN/Inf/out-of-range fix at the throttle chokepoint. Left
    // through, an invalid fix gets recorded as `_lastPostedLocation`, and the
    // next haversine distance against it is NaN — which never clears the
    // distance threshold, silently wedging distance-based posting until a
    // timed heartbeat bails us out. Dropping it here keeps the bookkeeping
    // anchored to the last *real* position (complements the send-path guard).
    if (!isFiniteLatLng(fix.latitude, fix.longitude)) return false;

    if (_planRules) {
      final now = DateTime.now();
      _updatePlanPreset(fix, now);
      return _plan.shouldPost(fix, now);
    }

    final now = DateTime.now();
    final last = _lastPostAt;
    final prev = _lastPostedLocation;

    // First fix in this session → always send.
    if (last == null || prev == null) {
      _record(fix, now);
      return true;
    }

    // Final-post-on-stop: one decisive update when the user transitions
    // to STILL, so contacts see "arrived" promptly. Then suppression
    // kicks in until motion resumes.
    if (_justEnteredStill) {
      _justEnteredStill = false;
      _record(fix, now);
      return true;
    }

    _updateCruiseState(fix, now);

    final elapsed = now.difference(last);
    final distance = _haversineMeters(
      prev.latitude,
      prev.longitude,
      fix.latitude,
      fix.longitude,
    );
    final t = _thresholdsFor(_activity, _mode, cruising: _isCruising);

    if (distance >= t.distanceM || elapsed >= t.interval) {
      _record(fix, now);
      return true;
    }

    // Stationary heartbeat — even when locked still, post once every
    // heartbeat window so the "Bing - 2m ago" timestamp doesn't slowly
    // creep up to "an hour ago" on idle phones.
    if (_activity == LocationActivity.still && elapsed >= t.heartbeat) {
      _record(fix, now);
      return true;
    }

    return false;
  }

  void _record(LocationUpdate fix, DateTime at) {
    _lastPostedLocation = fix;
    _lastPostAt = at;
  }

  void _updateCruiseState(LocationUpdate fix, DateTime now) {
    if (_activity != LocationActivity.inVehicle) {
      _isCruising = false;
      _highSpeedSince = null;
      return;
    }
    // 13.9 m/s = 50 km/h ≈ 31 mph. Sustained for 2 min ⇒ highway-y.
    if (fix.speed >= 13.9) {
      _highSpeedSince ??= now;
      if (now.difference(_highSpeedSince!).inMinutes >= 2) {
        _isCruising = true;
      }
    } else {
      _highSpeedSince = null;
      _isCruising = false;
    }
  }

  LocationActivity _mapActivity(String? activity) {
    switch (activity) {
      case 'still':
        return LocationActivity.still;
      case 'walking':
      case 'on_foot':
      case 'running':
      case 'on_bicycle':
        return LocationActivity.walking;
      case 'in_vehicle':
        return LocationActivity.inVehicle;
      default:
        return LocationActivity.unknown;
    }
  }

  _Thresholds _thresholdsFor(
    LocationActivity activity,
    SharingMode mode, {
    required bool cruising,
  }) {
    // Light mode: state-transition pings + 15-min heartbeat, regardless
    // of activity. This is the "I just want my friends to know roughly
    // where I am" tier.
    if (mode == SharingMode.light) {
      return const _Thresholds(
        distanceM: 1000,
        interval: Duration(minutes: 5),
        heartbeat: Duration(minutes: 15),
      );
    }

    // Cruise overrides the in-vehicle defaults for sustained highway
    // driving. Same in Balanced and Live — the user already chose a
    // tier; cruise just relaxes the worst case (long monotonous drives).
    if (cruising) {
      return const _Thresholds(
        distanceM: 750,
        interval: Duration(seconds: 90),
        heartbeat: Duration(minutes: 5),
      );
    }

    switch (activity) {
      case LocationActivity.inVehicle:
        return mode == SharingMode.live
            ? const _Thresholds(
                distanceM: 100,
                interval: Duration(seconds: 15),
                heartbeat: Duration(minutes: 5),
              )
            : const _Thresholds(
                distanceM: 250,
                interval: Duration(seconds: 30),
                heartbeat: Duration(minutes: 5),
              );
      case LocationActivity.walking:
        return mode == SharingMode.live
            ? const _Thresholds(
                distanceM: 25,
                interval: Duration(seconds: 30),
                heartbeat: Duration(minutes: 10),
              )
            : const _Thresholds(
                distanceM: 100,
                interval: Duration(seconds: 60),
                heartbeat: Duration(minutes: 10),
              );
      case LocationActivity.still:
        // Stationary heartbeat is mode-aware: Live keeps contacts fresh even
        // when not moving (the point of live sharing); Light sips battery.
        switch (mode) {
          case SharingMode.live:
            return const _Thresholds(
              distanceM: 999999,
              interval: Duration(minutes: 5),
              heartbeat: Duration(seconds: 45),
            );
          case SharingMode.balanced:
            return const _Thresholds(
              distanceM: 999999,
              interval: Duration(minutes: 10),
              heartbeat: Duration(minutes: 5),
            );
          case SharingMode.light:
            return const _Thresholds(
              distanceM: 999999, // effectively never on distance alone
              interval: Duration(minutes: 30),
              heartbeat: Duration(minutes: 15),
            );
        }
      case LocationActivity.unknown:
        // Before the activity classifier has weighed in. Be conservative —
        // every 60s or 100m. This is the bootup state.
        return const _Thresholds(
          distanceM: 100,
          interval: Duration(seconds: 60),
          heartbeat: Duration(minutes: 15),
        );
    }
  }

  // Haversine distance in meters between two lat/lng pairs.
  static double _haversineMeters(
    double lat1,
    double lng1,
    double lat2,
    double lng2,
  ) {
    const earthMeters = 6371000.0;
    final dLat = (lat2 - lat1) * math.pi / 180;
    final dLng = (lng2 - lng1) * math.pi / 180;
    final a = math.sin(dLat / 2) * math.sin(dLat / 2) +
        math.cos(lat1 * math.pi / 180) *
            math.cos(lat2 * math.pi / 180) *
            math.sin(dLng / 2) *
            math.sin(dLng / 2);
    final c = 2 * math.atan2(math.sqrt(a), math.sqrt(1 - a));
    return earthMeters * c;
  }
}

class _Thresholds {
  const _Thresholds({
    required this.distanceM,
    required this.interval,
    required this.heartbeat,
  });
  final double distanceM;
  final Duration interval;
  final Duration heartbeat;
}
