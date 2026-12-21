import 'package:matrix/matrix.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../linked_agent_service.dart';
import '../location/location_sharing_guard.dart';
import '../location/location_update.dart';
import '../trips/trip_recorder.dart';
import '../user_service.dart';
import 'live_driver_state.dart';
import 'live_messages.dart';

/// Driver side of live viewing, shared by the app and the killed-app
/// handler (all state in prefs, [LiveDriverState]).
///
/// - Takes viewing leases ([ViewLease], room state events) from people this
///   phone is sharing location with right now (same checks as a location
///   update: sharing windows, pause, incognito, expired groups, at-home).
/// - During a drive with an active lease, sends a [LivePoint] to each
///   viewer every 15 s, with the peak speed since the last one. A new
///   viewer first gets the drive so far ([LivePathPart]).
class LiveDriver {
  LiveDriver({
    required this.client,
    required this.users,
    required this.agents,
    required this.trips,
    required this.prefs,
    this.isPaused,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  final Client client;
  final UserService users;
  final LinkedAgentService agents;
  final TripStore trips;
  final SharedPreferences prefs;
  final bool Function()? isPaused;
  final DateTime Function() _clock;

  // Viewers refused recently (not sharing with them now), so the checks
  // aren't repeated on every reading.
  final Map<String, DateTime> _refusedUntil = {};

  /// Takes the leases seen in room state ([leasesInLocalState] for the
  /// open app, [leasesFromServer] for a swiped-away phone). A lease that
  /// would start a viewing is only taken from someone this phone is sharing
  /// location with right now ([at] is judged for the at-home pause).
  Future<void> applyLeases(List<LeaseSighting> sightings,
      {LocationUpdate? at}) async {
    if (sightings.isEmpty) return;
    final s = await LiveDriverState.load(prefs);
    final now = _clock();
    var changed = false;
    for (final l in sightings) {
      if (l.viewer == client.userID) continue;
      final known = s.arrivalOf(l.viewer, l.until);
      final arrived = l.sentAt ?? known ?? now;
      if (known == null) {
        s.recordArrival(l.viewer, l.until, arrived);
        changed = true;
      }
      if (s.leases.isActive(l.viewer, now)) {
        // A renewal: the viewer is already being served.
        if (s.leases.add(l.viewer, l.until, arrived, now: now)) {
          s.needCatchUp.add(l.viewer);
        }
        changed = true;
        continue;
      }
      if (!LeaseBook.wouldBeActive(l.until, arrived, now)) continue;
      final refused = _refusedUntil[l.viewer];
      if (refused != null && now.isBefore(refused)) continue;
      if (!await canShareWith(l.viewer, at)) {
        _refusedUntil[l.viewer] = now.add(const Duration(seconds: 60));
        print('[Live] lease from ${l.viewer} refused: not sharing with them '
            'now');
        continue;
      }
      if (s.leases.add(l.viewer, l.until, arrived, now: now)) {
        s.needCatchUp.add(l.viewer);
        print('[Live] lease from ${l.viewer} started');
      }
      changed = true;
    }
    if (changed) await s.save(prefs);
  }

  /// Leases in the app's synced room state: one `m.grid.live_lease` state
  /// event per viewer (state_key = their user ID) in Grid rooms.
  static List<LeaseSighting> leasesInLocalState(Client client) {
    final out = <LeaseSighting>[];
    for (final room in _leaseRooms(client)) {
      final events = room.states[ViewLease.stateType];
      if (events == null) continue;
      for (final e in events.entries) {
        final lease = ViewLease.fromContent(e.value.content);
        if (lease == null) continue;
        final ev = e.value;
        out.add(LeaseSighting(
          viewer: e.key,
          until: lease.until,
          sentAt: ev is Event ? ev.originServerTs : null,
        ));
      }
    }
    return out;
  }

  /// Swiped-away phone: reads the lease state with a direct state request
  /// per Grid room (no sync, so the app's sync position isn't touched).
  static Future<List<LeaseSighting>> leasesFromServer(Client client) async {
    final out = <LeaseSighting>[];
    for (final room in _leaseRooms(client)) {
      try {
        final events = await client.getRoomState(room.id);
        for (final e in events) {
          if (e.type != ViewLease.stateType) continue;
          final viewer = e.stateKey;
          final lease = ViewLease.fromContent(e.content);
          if (viewer == null || lease == null) continue;
          out.add(LeaseSighting(
              viewer: viewer, until: lease.until, sentAt: e.originServerTs));
        }
      } catch (e) {
        print('[Live] reading lease state of ${room.id} failed: $e');
      }
    }
    return out;
  }

  static Iterable<Room> _leaseRooms(Client client) => client.rooms.where((r) =>
      r.membership == Membership.join &&
      !isAgentRoom(r) &&
      (r.name.startsWith('Grid:Direct:') || r.name.startsWith('Grid:Group:')));

  /// Every reading. While [driving] with an active lease, records the
  /// peak speed and sends a live point when one is due. Returns true while
  /// someone is watching (the caller reads GPS every second then).
  Future<bool> onReading(LocationUpdate fix, {required bool driving}) async {
    final s = await LiveDriverState.load(prefs);
    final now = _clock();
    final pruned = s.leases.prune(now);
    if (!driving || !s.leases.anyActive(now)) {
      // Nobody watching: only write when something changed.
      if (pruned) await s.save(prefs);
      return false;
    }
    s.peak.add(fix);
    if (!s.sendDue(now)) {
      await s.save(prefs);
      return true;
    }
    final peak = s.peak.take();
    s.lastSentAt = now;
    // Saved before sending, so an overlapping call doesn't send twice.
    await s.save(prefs);

    final tripId = TripRecorder(trips, prefs).activeTripId;
    final point = LivePoint(
      at: fix.timestamp,
      lat: fix.latitude,
      lng: fix.longitude,
      accuracy: fix.accuracy,
      speed: fix.speed >= 0 ? fix.speed : null,
      peak: peak,
      heading: fix.heading >= 0 ? fix.heading : null,
      battery: fix.batteryLevel,
      charging: fix.isCharging,
      tripId: tripId,
    );
    final caughtUp = <String>{};
    for (final viewer in s.leases.active(now)) {
      try {
        if (!await canShareWith(viewer, fix)) continue;
        if (s.needCatchUp.contains(viewer)) {
          if (tripId != null) {
            final parts = LivePathPart.build(tripId, await trips.points(tripId));
            for (final p in parts) {
              await sendTo(viewer, LivePathPart.type, p.toContent());
            }
            print('[Live] drive so far to $viewer: ${parts.length} part(s)');
          }
          caughtUp.add(viewer);
        }
        await sendTo(viewer, LivePoint.type, point.toContent());
      } catch (e) {
        print('[Live] send to $viewer failed: $e');
      }
    }
    if (caughtUp.isNotEmpty) {
      final latest = await LiveDriverState.load(prefs);
      latest.needCatchUp.removeAll(caughtUp);
      await latest.save(prefs);
    }
    print('[Live] point sent (speed ${point.speed?.toStringAsFixed(1)}, '
        'peak ${peak?.toStringAsFixed(1)})');
    return true;
  }

  /// Whether this phone may send live location to [viewer] now: some room
  /// with them passes the same checks as a location update. [at] is judged
  /// for the at-home pause.
  Future<bool> canShareWith(String viewer, LocationUpdate? at) async {
    for (final room in client.rooms) {
      try {
        if (room.membership != Membership.join || isAgentRoom(room)) continue;
        if (!room.name.startsWith('Grid:Direct:') &&
            !room.name.startsWith('Grid:Group:')) {
          continue;
        }
        final members = await room.requestParticipants();
        if (!members.any(
            (m) => m.id == viewer && m.membership == Membership.join)) {
          continue;
        }
        final ok = await canSendLocationToRoom(room, users, agents,
            paused: isPaused?.call() ?? false,
            canShareLocation: at == null
                ? null
                : () => LocationSharingGuard.instance
                    .allows(at, observe: false));
        if (ok) return true;
      } catch (_) {
        // Try the next room.
      }
    }
    return false;
  }

  /// Encrypted to-device message to all of [user]'s devices.
  Future<void> sendTo(
      String user, String type, Map<String, dynamic> content) async {
    await sendToUserDevices(client, user, type, content);
  }
}

/// A viewing lease seen in room state.
class LeaseSighting {
  const LeaseSighting({required this.viewer, required this.until, this.sentAt});
  final String viewer;
  final DateTime until;

  /// When the server got it (origin_server_ts), if known.
  final DateTime? sentAt;
}

/// Encrypted to-device message to all of [user]'s (unblocked) devices.
Future<void> sendToUserDevices(Client client, String user, String type,
    Map<String, dynamic> content) async {
  List<DeviceKeys> devices() =>
      client.userDeviceKeys[user]?.deviceKeys.values.toList() ?? [];
  var list = devices();
  if (list.isEmpty) {
    await client.updateUserDeviceKeys(additionalUsers: {user});
    list = devices();
  }
  if (list.isEmpty) {
    print('[Live] no devices known for $user');
    return;
  }
  await client.sendToDeviceEncrypted(list, type, content);
}
