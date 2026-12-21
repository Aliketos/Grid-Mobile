import 'package:libre_location/libre_location.dart' as libre;

import 'plan_reading_level.dart';

/// Backup timer while the app is alive with plan rules on.
///
/// The location service keeps running after the app is killed, with the
/// last settings it was given. The library's AutoAdapter stretches the
/// service heartbeat to as much as 30 min when the app goes to the
/// background or the activity changes. If the app is killed then, the
/// killed-app handler (android_background_task.dart) could wait up to
/// 30 min for its first reading, and only then take over and set its own
/// timing ([PlanHeadless]: 15 s driving, 5 min otherwise).
///
/// While the app is alive the handler ignores the readings it gets, so
/// the heartbeat is only a backup: held at no more than 15 min, it
/// guarantees the handler takes over within 15 min of the app being
/// killed. The app gets its own readings from the preset as before.
///
/// The library can't be edited, but every config change it makes (the
/// AutoAdapter included) goes through [libre.LibreLocationPlatform.instance].
/// [install] puts a thin wrapper there that passes everything through
/// and only shortens a heartbeat over 15 min, so the cap is re-applied at
/// the moment of every change (background, foreground, activity, preset).
///
/// Main app only: the killed-app handler runs in its own isolate and sets
/// its timing itself.
class PlanHeartbeatCap {
  PlanHeartbeatCap._();

  /// Longest service heartbeat while the app is alive with plan rules on.
  static const aliveMaxHeartbeatSec = 900;

  /// Plan rules are on exactly when the plan picks the preset.
  static bool get active => PlanReadingLevel.override != null;

  /// [sec] held to at most 15 min while [active]. 0 or less is left
  /// alone (the library treats it as "no heartbeat set"; AutoAdapter
  /// always sets one).
  static int capSeconds(int sec) =>
      active && sec > aliveMaxHeartbeatSec ? aliveMaxHeartbeatSec : sec;

  /// Someone is watching this phone's drive (live viewing): GPS about
  /// every second, for an accurate peak speed (plan: "Driving, someone
  /// viewing: best GPS, about every 1 s"). Set by the app's live driver;
  /// re-apply the preset after changing it.
  static bool liveBoost = false;

  static libre.NativeConfig apply(libre.NativeConfig c) {
    var out = c;
    final capped = capSeconds(c.heartbeatInterval);
    if (capped != c.heartbeatInterval) {
      out = out.copyWith(heartbeatInterval: capped);
    }
    if (active && liveBoost) {
      out = out.copyWith(
        intervalMs: 1000,
        distanceFilter: 0,
        accuracy: libre.Accuracy.high,
      );
    }
    return out;
  }

  /// Wraps the current platform once. Safe to call again.
  static void install() {
    final current = libre.LibreLocationPlatform.instance;
    if (current is PlanHeartbeatCapPlatform) return;
    libre.LibreLocationPlatform.instance = PlanHeartbeatCapPlatform(current);
  }
}

/// Passes every call to [inner]; config changes get [PlanHeartbeatCap.apply].
class PlanHeartbeatCapPlatform extends libre.LibreLocationPlatform {
  PlanHeartbeatCapPlatform(this.inner);

  final libre.LibreLocationPlatform inner;

  @override
  Future<void> startTracking(libre.NativeConfig config) {
    final c = PlanHeartbeatCap.apply(config);
    _log(config, c);
    return inner.startTracking(c);
  }

  @override
  Future<void> setConfig(libre.NativeConfig config) {
    final c = PlanHeartbeatCap.apply(config);
    _log(config, c);
    return inner.setConfig(c);
  }

  static void _log(libre.NativeConfig asked, libre.NativeConfig sent) {
    if (asked.heartbeatInterval != sent.heartbeatInterval) {
      print('[Plan] service heartbeat ${asked.heartbeatInterval}s -> '
          '${sent.heartbeatInterval}s (killed-app backup)');
    }
  }

  // Everything below passes straight through.

  @override
  Future<void> stopTracking() => inner.stopTracking();

  @override
  Future<libre.Position> getCurrentPosition({
    libre.Accuracy accuracy = libre.Accuracy.high,
    int samples = 3,
    int timeout = 30,
    int maximumAge = 0,
    bool persist = true,
  }) =>
      inner.getCurrentPosition(
        accuracy: accuracy,
        samples: samples,
        timeout: timeout,
        maximumAge: maximumAge,
        persist: persist,
      );

  @override
  Stream<libre.Position> get positionStream => inner.positionStream;

  @override
  Stream<libre.Position> get motionChangeStream => inner.motionChangeStream;

  @override
  Stream<libre.ActivityEvent> get activityChangeStream =>
      inner.activityChangeStream;

  @override
  Stream<libre.ProviderEvent> get providerChangeStream =>
      inner.providerChangeStream;

  @override
  Stream<libre.HeartbeatEvent> get heartbeatStream => inner.heartbeatStream;

  @override
  Future<bool> get isTracking => inner.isTracking;

  @override
  Future<void> addGeofence(libre.Geofence geofence) =>
      inner.addGeofence(geofence);

  @override
  Future<void> removeGeofence(String id) => inner.removeGeofence(id);

  @override
  Future<List<libre.Geofence>> getGeofences() => inner.getGeofences();

  @override
  Stream<libre.GeofenceEvent> get geofenceStream => inner.geofenceStream;

  @override
  Future<libre.LocationPermission> checkPermission() => inner.checkPermission();

  @override
  Future<libre.LocationPermission> requestPermission() =>
      inner.requestPermission();

  @override
  Future<libre.LocationPermission> requestAlwaysPermission() =>
      inner.requestAlwaysPermission();

  @override
  Future<bool> openAppSettings() => inner.openAppSettings();

  @override
  Future<bool> openLocationSettings() => inner.openLocationSettings();

  @override
  Stream<libre.LocationPermission> get permissionChangeStream =>
      inner.permissionChangeStream;

  @override
  Future<bool> shouldShowRequestRationale() =>
      inner.shouldShowRequestRationale();

  @override
  Future<bool> isLocationServiceEnabled() => inner.isLocationServiceEnabled();

  @override
  Future<void> registerHeadlessDispatcher(
    void Function() dispatcherCallback,
    void Function(Map<String, dynamic>) userCallback,
  ) =>
      inner.registerHeadlessDispatcher(dispatcherCallback, userCallback);

  @override
  Future<bool> checkBatteryOptimization() => inner.checkBatteryOptimization();

  @override
  Future<bool> requestBatteryOptimizationExemption() =>
      inner.requestBatteryOptimizationExemption();

  @override
  Future<Map<String, dynamic>> isAutoStartEnabled() =>
      inner.isAutoStartEnabled();

  @override
  Future<bool> openPowerManagerSettings() => inner.openPowerManagerSettings();

  @override
  Stream<bool> get powerSaveChangeStream => inner.powerSaveChangeStream;

  @override
  Future<int> requestTemporaryFullAccuracy({required String purposeKey}) =>
      inner.requestTemporaryFullAccuracy(purposeKey: purposeKey);

  @override
  Future<void> setMoving(bool isMoving) => inner.setMoving(isMoving);

  @override
  Future<List<Map<String, dynamic>>> getLog() => inner.getLog();

  @override
  Future<bool> checkNotificationPermission() =>
      inner.checkNotificationPermission();

  @override
  Future<bool> requestNotificationPermission() =>
      inner.requestNotificationPermission();
}
