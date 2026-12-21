import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:matrix/matrix.dart';

import '../../models/user_location.dart';
import '../../repositories/location_repository.dart';
import '../../repositories/user_repository.dart';
import '../../utilities/lat_lng_validation.dart';
import '../trips/trip_models.dart';
import '../user_device_status_cache.dart';
import 'live_lease_publisher.dart';
import 'live_messages.dart';

/// Which drivers to send a viewing lease to, and when (pure, tested).
///
/// While the app is in the foreground: a lease to each person whose car
/// badge is on, right away when the badge appears, then about every
/// minute. In the background: nothing, and the next foreground starts
/// over (leases go out at once).
class LiveLeasePlanner {
  final Map<String, DateTime> _sentAt = {};
  final Map<String, DateTime> _since = {};

  /// People to send a lease to at [now]. Marks them as sent.
  List<String> due({
    required bool foreground,
    required Iterable<String> driving,
    required DateTime now,
  }) {
    if (!foreground) {
      _sentAt.clear();
      _since.clear();
      return const [];
    }
    final set = driving.toSet();
    _sentAt.removeWhere((u, _) => !set.contains(u));
    _since.removeWhere((u, _) => !set.contains(u));
    final out = <String>[];
    for (final u in set) {
      final last = _sentAt[u];
      if (last == null ||
          now.isBefore(last) ||
          now.difference(last) >=
              LiveTiming.renewEvery - const Duration(seconds: 1)) {
        out.add(u);
        _sentAt[u] = now;
        _since.putIfAbsent(u, () => now);
      }
    }
    return out;
  }

  /// The lease for [user] couldn't be posted: try again in about 15 s
  /// instead of at the next minute's renewal.
  void retrySoon(String user, DateTime now) {
    if (!_sentAt.containsKey(user)) return;
    _sentAt[user] = now.subtract(LiveTiming.renewEvery - retryAfter);
  }

  static const retryAfter = Duration(seconds: 15);

  /// Whether we're asking [user] for live updates now.
  bool isLeasing(String user) => _sentAt.containsKey(user);

  /// When this run of asking [user] started (for "Can't get live updates").
  DateTime? leasingSince(String user) => _since[user];
}

/// One person being watched: their live trail and latest numbers.
class LiveViewEntry {
  LiveViewEntry(this.userId);

  final String userId;
  String? tripId;
  DateTime? lastPointAt;
  DateTime? lastReceivedAt;
  double? speed;
  double? peak;

  /// Drive-so-far parts by index, then live points.
  final Map<int, List<PathPoint>> _parts = {};
  final List<PathPoint> _live = [];

  /// The trail: the drive so far, then live points, in time order.
  List<PathPoint> get trail {
    final all = [
      for (final p in _parts.values) ...p,
      ..._live,
    ]..sort((a, b) => a.at.compareTo(b.at));
    return all;
  }

  void _resetFor(String? trip) {
    if (trip == tripId) return;
    tripId = trip;
    _parts.clear();
    _live.clear();
  }
}

/// Live viewing state on the viewer's phone, watched by the map (trail)
/// and the person's card (speed, peak, "Can't get live updates").
class LiveViewState extends ChangeNotifier {
  LiveViewState._();
  static final LiveViewState instance = LiveViewState._();

  /// A live trail stays on the map this long after the last point; after
  /// that the finished trip's trail (15 min) takes over.
  static const trailKeptFor = Duration(minutes: 2);

  final Map<String, LiveViewEntry> _byUser = {};
  final Map<String, DateTime> _leasingSince = {};

  LiveViewEntry? entryFor(String userId) => _byUser[userId];

  /// Called by [LiveViewer] as leasing starts and stops.
  void setLeasing(String userId, DateTime? since) {
    final before = _leasingSince[userId];
    if (since == null) {
      if (_leasingSince.remove(userId) != null) notifyListeners();
    } else if (before != since) {
      _leasingSince[userId] = since;
      notifyListeners();
    }
  }

  /// Live: a point arrived within the last [LiveTiming.unavailableAfter].
  bool isLive(String userId, DateTime now) {
    final at = _byUser[userId]?.lastReceivedAt;
    return at != null && now.difference(at) <= LiveTiming.unavailableAfter;
  }

  /// "Can't get live updates": we've been asking this person and nothing
  /// arrived within [LiveTiming.unavailableAfter] (of the start, or of the
  /// last point).
  bool isUnavailable(String userId, DateTime now) {
    final since = _leasingSince[userId];
    if (since == null) return false;
    final last = _byUser[userId]?.lastReceivedAt;
    final from = last != null && last.isAfter(since) ? last : since;
    return now.difference(from) > LiveTiming.unavailableAfter;
  }

  void addPoint(String userId, LivePoint p, DateTime receivedAt) {
    final e = _byUser.putIfAbsent(userId, () => LiveViewEntry(userId));
    if (p.tripId != null) e._resetFor(p.tripId);
    final last = e.lastPointAt;
    if (last != null && !p.at.isAfter(last)) return; // late or repeated
    e._live.add(PathPoint(p.lat, p.lng, p.at));
    e.lastPointAt = p.at;
    e.lastReceivedAt = receivedAt;
    e.speed = p.speed;
    e.peak = p.peak;
    notifyListeners();
  }

  void addPathPart(String userId, LivePathPart part) {
    final e = _byUser.putIfAbsent(userId, () => LiveViewEntry(userId));
    e._resetFor(part.tripId);
    e._parts[part.part] = part.path;
    notifyListeners();
  }

  /// Live trails for the map, as trips ending now (the map's trail layer
  /// shows trips that ended in the last 15 min).
  List<Trip> liveTrails(DateTime now) => [
        for (final e in _byUser.values)
          if (e.lastReceivedAt != null &&
              now.difference(e.lastReceivedAt!) <= trailKeptFor)
            if (e.trail case final path when path.length >= 2)
              Trip(
                id: 'live:${e.userId}:${e.tripId ?? ''}',
                userId: e.userId,
                startedAt: path.first.at,
                endedAt: now,
                distanceMeters: 0,
                topSpeedMps: null,
                path: path,
              ),
      ];

  /// Repaints watchers as time passes ("Can't get live updates").
  void tick() => notifyListeners();

  /// Forgets a person (contact removed).
  void forget(String userId) {
    _byUser.remove(userId);
    _leasingSince.remove(userId);
    notifyListeners();
  }

  @visibleForTesting
  void clear() {
    _byUser.clear();
    _leasingSince.clear();
  }
}

/// Viewer side of live viewing, in the app: sends leases to drivers while
/// the app is open and takes in their live points.
class LiveViewer with WidgetsBindingObserver {
  LiveViewer({
    required this.client,
    required this.locationRepository,
    required this.userRepository,
  });

  final Client client;
  final LocationRepository locationRepository;
  final UserRepository userRepository;

  final LiveLeasePlanner _planner = LiveLeasePlanner();
  final _statuses = UserDeviceStatusCache.instance;
  final _state = LiveViewState.instance;
  StreamSubscription<ToDeviceEvent>? _toDeviceSub;
  Timer? _timer;
  bool _foreground = true;
  bool _started = false;

  void start() {
    if (_started) return;
    _started = true;
    final phase = WidgetsBinding.instance.lifecycleState;
    _foreground = phase == null || phase == AppLifecycleState.resumed;
    WidgetsBinding.instance.addObserver(this);
    _statuses.addListener(_evaluate); // a car badge appearing: lease now
    _toDeviceSub = client.onToDeviceEvent.stream.listen(_onToDevice);
    _timer = Timer.periodic(const Duration(seconds: 10), (_) => _evaluate());
    _evaluate();
  }

  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _statuses.removeListener(_evaluate);
    _toDeviceSub?.cancel();
    _timer?.cancel();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _foreground = state == AppLifecycleState.resumed;
    _evaluate();
  }

  // Car badge per person as last logged.
  final Map<String, bool> _badge = {};

  void _evaluate() {
    final now = DateTime.now();
    final driving = <String>[];
    for (final u in _statuses.userIds) {
      if (u == client.userID) continue;
      final on = _statuses.isDriving(u, now);
      if (on) driving.add(u);
      if (_badge[u] != on) {
        _badge[u] = on;
        print('[Live] badge ${on ? 'on' : 'off'} for $u: '
            '${_statuses.badgeReason(u, now)}');
      }
    }
    final due = _planner.due(
        foreground: _foreground, driving: driving, now: now);
    for (final u in {...driving, ..._knownLeasing}) {
      _state.setLeasing(u, _planner.leasingSince(u));
    }
    _knownLeasing
      ..clear()
      ..addAll(driving.where(_planner.isLeasing));
    for (final u in due) {
      unawaited(_publishLease(u, ViewLease(now.add(LiveTiming.leaseLength))));
    }
    // Repaint "Can't get live updates" as time passes.
    if (_knownLeasing.isNotEmpty) _state.tick();
  }

  final Set<String> _knownLeasing = {};

  late final LeasePublisher _publisher = LeasePublisher(client);

  Future<void> _publishLease(String driver, ViewLease lease) async {
    if (!await _publisher.publish(driver, lease)) {
      _planner.retrySoon(driver, DateTime.now());
    }
  }

  Future<void> _onToDevice(ToDeviceEvent e) async {
    final sender = e.sender;
    if (e.type == EventTypes.Encrypted && _planner.isLeasing(sender)) {
      // The library hands back the still-encrypted event when it can't
      // decrypt it.
      print('[Live] could not decrypt a message from $sender');
      return;
    }
    if (e.type != LivePoint.type && e.type != LivePathPart.type) return;
    if (e.encryptedContent == null || sender == client.userID) return;
    // Only from people we're asking right now, and only contacts.
    if (!_planner.isLeasing(sender)) return;
    if (await userRepository.getUserById(sender) == null) return;
    final now = DateTime.now();
    if (e.type == LivePathPart.type) {
      final part = LivePathPart.fromContent(e.content);
      if (part != null) _state.addPathPart(sender, part);
      return;
    }
    final p = LivePoint.fromContent(e.content);
    if (p == null || !isFiniteLatLng(p.lat, p.lng)) return;
    // Never trust a point from the future (clock skew): treat as now.
    final at = p.at.isAfter(now) ? now : p.at;
    _state.addPoint(sender, p, now);
    _statuses.update(
      sender,
      DeviceStatus(
        speed: p.speed,
        heading: p.heading,
        accuracy: p.accuracy,
        batteryLevel: p.battery,
        isCharging: p.charging,
        driving: true,
        sentAt: at,
        updatedAt: now,
      ),
    );
    // Moves the pin (the map watches the location store).
    await locationRepository.insertLocation(UserLocation(
      userId: sender,
      latitude: p.lat,
      longitude: p.lng,
      timestamp: at.toIso8601String(),
      iv: '',
    ));
  }
}
