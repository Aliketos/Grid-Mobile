import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../location/location_update.dart';
import '../trips/trip_math.dart';
import '../trips/trip_models.dart';
import 'live_messages.dart';

/// The driver's open viewing leases, one per viewer.
///
/// A lease runs until its absolute `until`, but never longer than
/// [LiveTiming.honorAtMost] after it arrived (when it was published, or
/// first seen if that's unknown; a viewer's clock may be off). One already
/// expired is ignored. The lease state is read again on every check, so
/// the same lease gives the same expiry each time: re-reading never
/// extends it. Several viewers each get their own expiry; the phone
/// streams while any is active ("the latest expiry among them").
class LeaseBook {
  final Map<String, DateTime> _expiry = {};

  /// Records a lease from [viewer] that arrived at [arrivedAt], checked at
  /// [now]. Returns true if this starts a new viewing (no active lease from
  /// them before), so the drive so far is sent first. Returns false for an
  /// expired lease or one already known.
  bool add(String viewer, DateTime until, DateTime arrivedAt,
      {DateTime? now}) {
    final at = now ?? arrivedAt;
    // A server time ahead of this phone's clock counts as now.
    final arrived = arrivedAt.isAfter(at) ? at : arrivedAt;
    final cap = arrived.add(LiveTiming.honorAtMost);
    final expiry = until.isAfter(cap) ? cap : until;
    if (!expiry.isAfter(at)) return false;
    final wasActive = isActive(viewer, at);
    final current = _expiry[viewer];
    if (current == null || expiry.isAfter(current) || !wasActive) {
      _expiry[viewer] = expiry;
    }
    return !wasActive;
  }

  /// Whether a lease with [until] that arrived at [arrivedAt] still runs
  /// at [now].
  static bool wouldBeActive(DateTime until, DateTime arrivedAt, DateTime now) {
    final arrived = arrivedAt.isAfter(now) ? now : arrivedAt;
    final cap = arrived.add(LiveTiming.honorAtMost);
    final expiry = until.isAfter(cap) ? cap : until;
    return expiry.isAfter(now);
  }

  bool isActive(String viewer, DateTime now) {
    final e = _expiry[viewer];
    return e != null && e.isAfter(now);
  }

  /// Viewers with an active lease at [now].
  List<String> active(DateTime now) => [
        for (final e in _expiry.entries)
          if (e.value.isAfter(now)) e.key
      ];

  bool anyActive(DateTime now) => _expiry.values.any((e) => e.isAfter(now));

  /// The latest expiry among active leases, or null.
  DateTime? latestExpiry(DateTime now) {
    DateTime? latest;
    for (final e in _expiry.values) {
      if (e.isAfter(now) && (latest == null || e.isAfter(latest))) latest = e;
    }
    return latest;
  }

  /// Forgets expired leases. Returns true if any were removed.
  bool prune(DateTime now) {
    final before = _expiry.length;
    _expiry.removeWhere((_, e) => !e.isAfter(now));
    return _expiry.length != before;
  }

  Map<String, dynamic> toJson() =>
      {for (final e in _expiry.entries) e.key: e.value.millisecondsSinceEpoch};

  void loadJson(Map<String, dynamic> j) {
    _expiry.clear();
    j.forEach((k, v) {
      if (v is int) _expiry[k] = DateTime.fromMillisecondsSinceEpoch(v);
    });
  }
}

/// Peak speed since the last live send: the highest speed held for 5+ s,
/// from readings accurate to about 30 m, after dropping impossible jumps
/// (the same rule as a trip's top speed, [TripMath.topSpeedMps]). The last
/// reading of the previous window is kept so a short window can still
/// span 5 s.
class PeakSpeedTracker {
  final List<TripPoint> _window = [];

  void add(LocationUpdate fix) {
    if (!fix.latitude.isFinite || !fix.longitude.isFinite) return;
    _window.add(TripPoint(
      at: fix.timestamp,
      lat: fix.latitude,
      lng: fix.longitude,
      speed: fix.speed > 0 ? fix.speed : (fix.speed == 0 ? 0 : -1),
      accuracy: fix.accuracy,
      heading: fix.heading,
    ));
    // A window only needs ~15 s; cap memory if sends stall.
    if (_window.length > 600) _window.removeRange(0, _window.length - 600);
  }

  /// The peak since the last call, then starts a new window. Null when
  /// no run of readings spans 5 s.
  double? take() {
    final sorted = List.of(_window)..sort((a, b) => a.at.compareTo(b.at));
    final peak = TripMath.topSpeedMps(TripMath.clean(sorted));
    final last = sorted.isEmpty ? null : sorted.last;
    _window
      ..clear()
      ..addAll([if (last != null) last]);
    return peak;
  }

  List<Map<String, dynamic>> toJson() => [for (final p in _window) p.toJson()];

  void loadJson(Object? j) {
    _window.clear();
    if (j is! List) return;
    for (final e in j) {
      if (e is Map) {
        final p = TripPoint.fromJson(Map<String, dynamic>.from(e));
        if (p != null) _window.add(p);
      }
    }
  }
}

/// Everything the driver side keeps between readings, in prefs, so the
/// app and the killed-app handler continue each other's leases.
class LiveDriverState {
  LiveDriverState();

  static const prefsKey = 'live_driver_state';

  final LeaseBook leases = LeaseBook();
  final PeakSpeedTracker peak = PeakSpeedTracker();
  DateTime? lastSentAt;
  DateTime? lastCheckAt;

  /// Viewers that still need the drive so far (catch-up) before live
  /// points.
  final Set<String> needCatchUp = {};

  // When each viewer's current lease (by its `until`) was first seen, for
  // leases whose publish time is unknown.
  final Map<String, (int, DateTime)> _arrivals = {};

  DateTime? arrivalOf(String viewer, DateTime until) {
    final a = _arrivals[viewer];
    return a != null && a.$1 == until.millisecondsSinceEpoch ? a.$2 : null;
  }

  void recordArrival(String viewer, DateTime until, DateTime at) =>
      _arrivals[viewer] = (until.millisecondsSinceEpoch, at);

  /// Due to send a live point at [now] (every 15 s; 1 s of slack so a
  /// reading landing at 14.5 s isn't pushed to the next one).
  bool sendDue(DateTime now) {
    final last = lastSentAt;
    return last == null ||
        now.isBefore(last) ||
        now.difference(last) >=
            LiveTiming.sendEvery - const Duration(seconds: 1);
  }

  /// Swiped-away driver: due to check the server for requests? Every 15 s
  /// while a lease is active, every 60 s otherwise.
  bool checkDue(DateTime now) {
    final last = lastCheckAt;
    if (last == null || now.isBefore(last)) return true;
    final every = leases.anyActive(now)
        ? LiveTiming.checkLeased
        : LiveTiming.checkIdle;
    return now.difference(last) >= every - const Duration(seconds: 1);
  }

  Map<String, dynamic> toJson() => {
        'leases': leases.toJson(),
        'peak': peak.toJson(),
        'sent': lastSentAt?.millisecondsSinceEpoch,
        'check': lastCheckAt?.millisecondsSinceEpoch,
        'catchUp': needCatchUp.toList(),
        'arrivals': {
          for (final e in _arrivals.entries)
            e.key: [e.value.$1, e.value.$2.millisecondsSinceEpoch]
        },
      };

  void loadJson(Map<String, dynamic> j) {
    final l = j['leases'];
    if (l is Map) leases.loadJson(Map<String, dynamic>.from(l));
    peak.loadJson(j['peak']);
    final s = j['sent'], c = j['check'];
    lastSentAt = s is int ? DateTime.fromMillisecondsSinceEpoch(s) : null;
    lastCheckAt = c is int ? DateTime.fromMillisecondsSinceEpoch(c) : null;
    needCatchUp
      ..clear()
      ..addAll([
        if (j['catchUp'] is List)
          for (final v in j['catchUp'] as List)
            if (v is String) v
      ]);
    _arrivals.clear();
    final arr = j['arrivals'];
    if (arr is Map) {
      arr.forEach((k, v) {
        if (k is String && v is List && v.length == 2 && v[0] is int &&
            v[1] is int) {
          _arrivals[k] =
              (v[0] as int, DateTime.fromMillisecondsSinceEpoch(v[1] as int));
        }
      });
    }
  }

  static Future<LiveDriverState> load(SharedPreferences prefs) async {
    await prefs.reload();
    final s = LiveDriverState();
    final raw = prefs.getString(prefsKey);
    if (raw == null) return s;
    try {
      s.loadJson(Map<String, dynamic>.from(jsonDecode(raw) as Map));
    } catch (_) {
      // Corrupt: start fresh.
    }
    return s;
  }

  Future<void> save(SharedPreferences prefs) =>
      prefs.setString(prefsKey, jsonEncode(toJson()));
}
