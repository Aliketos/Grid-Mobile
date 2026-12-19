import 'dart:convert';

import 'package:libre_location/libre_location.dart' as libre;
import 'package:shared_preferences/shared_preferences.dart';

/// Plan rules while the app is killed (Android).
///
/// The location library's foreground service keeps running after the app
/// is swiped away and hands every reading to a separate background engine
/// (android_background_task.dart). That engine also gets readings while
/// the app is open, so the two have to agree on who is in charge:
///
/// - The app stamps [mainAliveKey] every 30 s while plan rules are on.
///   While the stamp is fresh, the background engine sends nothing (the
///   app is already applying the rules; a second send would break them).
/// - When the stamp goes stale (app killed or frozen), the background
///   engine runs the same [PlanEngine] from the same saved state, and sets
///   the reading level itself.
///
/// While killed, the library reads GPS and cell/Wi-Fi together at the
/// service's heartbeat interval, so the reading level comes down to that
/// interval: [drivingHeartbeatSec] during a drive, [idleHeartbeatSec]
/// otherwise (so a drive start is noticed within about 5 minutes and the
/// 15-minute latest-location rule still holds).
class PlanHeadless {
  PlanHeadless._();

  static const mainAliveKey = 'plan_main_alive_at';
  static const appliedLevelKey = 'plan_headless_level';
  static const startConfigKey = 'plan_headless_start_config';

  /// The app counts as handling the rules if it stamped within this time.
  /// Three missed 30-second stamps.
  static const mainAliveWithin = Duration(seconds: 90);

  static const drivingHeartbeatSec = 15;

  /// While killed, a drive with no readings this long has ended (phone or
  /// location turned off): readings come every 15 s during a drive.
  static const silenceEndsDriveAfter = Duration(minutes: 10);
  static const idleHeartbeatSec = 300;

  static bool mainIsHandling(SharedPreferences prefs, DateTime now) {
    final at = prefs.getInt(mainAliveKey);
    if (at == null) return false;
    final age = now.difference(DateTime.fromMillisecondsSinceEpoch(at));
    return !age.isNegative && age < mainAliveWithin;
  }

  /// Called by the app. Also forgets the level the background engine set,
  /// because the app's own settings replace it while it's running.
  static Future<void> markMainAlive(SharedPreferences prefs, DateTime now) async {
    await prefs.setInt(mainAliveKey, now.millisecondsSinceEpoch);
    if (prefs.containsKey(appliedLevelKey)) await prefs.remove(appliedLevelKey);
  }

  /// Called by the app when plan rules turn off or tracking stops, so the
  /// background engine falls back to Grid's behavior immediately.
  static Future<void> clearMainAlive(SharedPreferences prefs) =>
      prefs.remove(mainAliveKey);

  /// Saves the settings tracking was started with (notification text and
  /// flags), so the background engine can rebuild a full config. It can't
  /// load translations itself.
  static Future<void> saveStartConfig(
      SharedPreferences prefs, libre.LocationConfig c) {
    return prefs.setString(
        startConfigKey,
        jsonEncode({
          'stopOnTerminate': c.stopOnTerminate,
          'startOnBoot': c.startOnBoot,
          'enableHeadless': c.enableHeadless,
          'title': c.notification?.title,
          'text': c.notification?.text,
        }));
  }

  /// The full config for [preset] while killed, or null if tracking was
  /// never started with plan support (nothing saved to rebuild from).
  static libre.NativeConfig? buildConfig(
      SharedPreferences prefs, libre.TrackingPreset preset) {
    final raw = prefs.getString(startConfigKey);
    if (raw == null) return null;
    Map<String, dynamic> j;
    try {
      j = Map<String, dynamic>.from(jsonDecode(raw) as Map);
    } catch (_) {
      return null;
    }
    final start = libre.LocationConfig(
      stopOnTerminate: j['stopOnTerminate'] == true,
      startOnBoot: j['startOnBoot'] != false,
      enableHeadless: j['enableHeadless'] != false,
      notification: libre.NotificationConfig(
        title: j['title'] as String?,
        text: j['text'] as String?,
        sticky: true,
        priority: libre.NotificationPriority.low,
      ),
    );
    final bg = libre.PresetConfig.backgroundOverrides(preset);
    final driving = preset == libre.TrackingPreset.high;
    return libre.PresetConfig.buildNativeConfig(preset, start).copyWith(
      distanceFilter: bg.distanceFilter,
      accuracy: bg.accuracy,
      intervalMs: bg.intervalMs,
      heartbeatInterval: driving ? drivingHeartbeatSec : idleHeartbeatSec,
    );
  }

  /// Switches the service to [preset] if it isn't already on it. Returns
  /// true if a change was sent.
  static Future<bool> applyLevel(
      SharedPreferences prefs, libre.TrackingPreset preset) async {
    if (prefs.getString(appliedLevelKey) == preset.name) return false;
    final config = buildConfig(prefs, preset);
    if (config == null) return false;
    try {
      await libre.LibreLocationPlatform.instance.setConfig(config);
      await prefs.setString(appliedLevelKey, preset.name);
      print('[Plan/headless] reading level -> ${preset.name}');
      return true;
    } catch (e) {
      print('[Plan/headless] could not set reading level: $e');
      return false;
    }
  }
}
