import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// In-memory snapshot of a contact's last-known device-side context
/// (speed/heading/accuracy + battery). Lives separately from the
/// encrypted lat/lng row in `LocationRepository` because:
///
///   1. The UI only ever wants the *latest* value — we don't need to
///      query historical battery readings.
///   2. Avoiding a database migration on every additive field keeps
///      this surface flexible (gridv 3 can add altitude/accelerometer
///      whatever without touching SQLite).
///
/// `ChangeNotifier` so widgets can `Provider.of` and watch a single
/// user's status without polling. Notifies on every update; callers
/// that only care about a single user should select with
/// `context.select<UserDeviceStatusCache, DeviceStatus?>(...)` to avoid
/// unnecessary rebuilds.
class UserDeviceStatusCache extends ChangeNotifier {
  static final UserDeviceStatusCache instance =
      UserDeviceStatusCache._internal();
  UserDeviceStatusCache._internal();

  final Map<String, DeviceStatus> _byUser = {};

  DeviceStatus? statusFor(String userId) => _byUser[userId];

  /// Everyone with a status.
  Iterable<String> get userIds => _byUser.keys;

  /// Where the car-badge part (driving flag + send time) is saved, so the
  /// badge comes back after this app restarts. Sync doesn't deliver
  /// already-seen location messages again, so without this the badge would
  /// stay off until the driver's next send (up to 15 min).
  static const prefsKey = 'device_status_driving_v1';
  SharedPreferences? _prefs;

  /// Brings back saved driving flags (the 20-minute rule still applies).
  /// Never replaces a status already received this session.
  Future<void> restore(SharedPreferences prefs) async {
    _prefs = prefs;
    final raw = prefs.getString(prefsKey);
    if (raw == null) return;
    var n = 0;
    try {
      final j = jsonDecode(raw);
      if (j is! Map) return;
      j.forEach((k, v) {
        if (k is! String || v is! Map || _byUser.containsKey(k)) return;
        final d = v['d'], s = v['s'], u = v['u'];
        if (u is! int) return;
        _byUser[k] = DeviceStatus(
          driving: d is bool ? d : null,
          sentAt: s is int ? DateTime.fromMillisecondsSinceEpoch(s) : null,
          updatedAt: DateTime.fromMillisecondsSinceEpoch(u),
        );
        n++;
      });
    } catch (e) {
      print('[Live] saved driving flags unreadable: $e');
      return;
    }
    print('[Live] restored saved driving flags for $n person(s)');
    if (n > 0) notifyListeners();
  }

  void _save() {
    final prefs = _prefs;
    if (prefs == null) return;
    final j = {
      for (final e in _byUser.entries)
        e.key: {
          if (e.value.driving != null) 'd': e.value.driving,
          if (e.value.sentAt != null) 's': e.value.sentAt!.millisecondsSinceEpoch,
          'u': e.value.updatedAt.millisecondsSinceEpoch,
        }
    };
    unawaited(prefs.setString(prefsKey, jsonEncode(j)));
  }

  /// Why [userId]'s car badge is on or off at [now], for logs.
  String badgeReason(String userId, DateTime now) {
    final s = _byUser[userId];
    if (s == null) return 'no location message from them yet';
    final sent = s.sentAt ?? s.updatedAt;
    final age = now.difference(sent);
    final when = 'sent ${age.inMinutes} min ${age.inSeconds % 60} s ago';
    switch (s.driving) {
      case true:
        return s.isDrivingAt(now)
            ? 'latest message says driving ($when)'
            : 'latest driving message is too old ($when; limit '
                '${DeviceStatus.drivingFreshFor.inMinutes} min)';
      case false:
        return 'latest message says not driving ($when)';
      default:
        return 'latest message has no driving flag ($when)';
    }
  }

  void update(String userId, DeviceStatus status) {
    // Messages can be processed out of order (sync catching up): never let
    // an older message replace a newer one.
    final current = _byUser[userId];
    final sentNew = status.sentAt, sentOld = current?.sentAt;
    if (sentNew != null && sentOld != null && sentNew.isBefore(sentOld)) {
      return;
    }
    _byUser[userId] = status;
    _save();
    notifyListeners();
  }

  /// Whether to show the car badge on [userId]'s pin at [now].
  bool isDriving(String userId, DateTime now) =>
      _byUser[userId]?.isDrivingAt(now) ?? false;

  void clear() {
    _byUser.clear();
    _prefs?.remove(prefsKey);
    notifyListeners();
  }
}

class DeviceStatus {
  const DeviceStatus({
    this.speed,
    this.heading,
    this.accuracy,
    this.batteryLevel,
    this.isCharging,
    this.driving,
    this.sentAt,
    required this.updatedAt,
  });

  /// A "driving" message stops counting after this long with no newer
  /// message: a driver sends at least every 15 minutes for the whole drive
  /// (moving or not), and
  /// the drive end goes out right away, so an older one means the phone
  /// went quiet (dead battery, no signal) and the badge would mislead.
  static const drivingFreshFor = Duration(minutes: 20);

  /// Speed in meters per second. Null when not known.
  final double? speed;

  /// Bearing in degrees [0, 360). Null when not known.
  final double? heading;

  /// Accuracy radius in meters. Null when not known.
  final double? accuracy;

  /// Battery level 0.0–1.0. Null when the sender's plugin couldn't
  /// read it or when the sender is on an old (pre-gridv2) build.
  final double? batteryLevel;

  /// True if the sender's device was plugged in at the time of the fix.
  /// Null when unknown.
  final bool? isCharging;

  /// Sender was on a drive (plan rules). Null when the sender didn't say.
  final bool? driving;

  /// When the message was sent (server time). Null when unknown.
  final DateTime? sentAt;

  /// Show the car badge: the latest message says driving and is recent.
  bool isDrivingAt(DateTime now) =>
      driving == true &&
      now.difference(sentAt ?? updatedAt) <= drivingFreshFor;

  /// Server-decided time at which we received this status. Used by the
  /// UI to decide whether to show the value or grey it out.
  final DateTime updatedAt;
}
