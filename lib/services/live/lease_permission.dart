import 'package:matrix/matrix.dart';

import 'live_messages.dart';

/// The one place that decides, from a room's power levels, who may post a
/// viewing lease (`m.grid.live_lease`) and who may change power levels.
/// Used by both the viewer (choosing a room to post in) and
/// [LiveLeaseGrant] (allowing it in older rooms), so they never disagree.
class LeasePermission {
  /// A user's power level (users map, else users_default, else 0).
  static int levelOf(Map<String, Object?> pl, String user) {
    final users = pl['users'];
    final v = users is Map ? users[user] : null;
    if (v is int) return v;
    final d = pl['users_default'];
    return d is int ? d : 0;
  }

  /// Level needed to post state of [stateType] (events map, else
  /// state_default, else 50).
  static int neededFor(Map<String, Object?> pl, String stateType) {
    final events = pl['events'];
    final v = events is Map ? events[stateType] : null;
    if (v is int) return v;
    final d = pl['state_default'];
    return d is int ? d : 50;
  }

  static int neededToPost(Map<String, Object?> pl) =>
      neededFor(pl, ViewLease.stateType);

  /// Whether [user] may post their lease.
  static bool canPost(Map<String, Object?> pl, String user) =>
      levelOf(pl, user) >= neededToPost(pl);

  /// Whether every member may post their lease (nothing left to grant).
  static bool everyoneCanPost(Map<String, Object?> pl) => neededToPost(pl) <= 0;

  /// Whether [user] may change the power levels (to grant it).
  static bool canGrant(Map<String, Object?> pl, String user) =>
      levelOf(pl, user) >= neededFor(pl, EventTypes.RoomPowerLevels);

  /// Why [user] can't post, for logs.
  static String whyNot(Map<String, Object?> pl, String user) =>
      'my power level ${levelOf(pl, user)}, posting a lease needs '
      '${neededToPost(pl)}';

  /// [room]'s current power levels. The library keeps only a few state
  /// events in memory at startup (not power levels), so the room's full
  /// stored state is loaded first; if they're still missing, or
  /// [fromServer] is set, they are read from the server.
  static Future<Map<String, Object?>?> currentPowerLevels(
      Client client, Room room,
      {bool fromServer = false}) async {
    if (!fromServer) {
      try {
        await room.postLoad();
      } catch (_) {}
      final local = room.getState(EventTypes.RoomPowerLevels)?.content;
      if (local != null) return local;
    }
    return client.getRoomStateWithKey(room.id, EventTypes.RoomPowerLevels, '');
  }
}
