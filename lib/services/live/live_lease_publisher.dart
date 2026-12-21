import 'package:matrix/matrix.dart';

import '../linked_agent_service.dart' show isAgentRoom;
import 'lease_permission.dart';
import 'live_messages.dart';

/// Viewer side: posts our viewing lease (`m.grid.live_lease` state,
/// state_key = our user ID) in the direct room with the driver, else a
/// shared group room. Whether we may post is decided by [LeasePermission]
/// from the room's current power levels (the same check the permission
/// updater uses).
class LeasePublisher {
  LeasePublisher(this.client, {bool Function(Room)? isAgent, DateTime Function()? clock})
      : _isAgent = isAgent ?? isAgentRoom,
        _clock = clock ?? DateTime.now;

  final Client client;
  final bool Function(Room) _isAgent;
  final DateTime Function() _clock;

  /// Posts [lease] for [driver]. Returns whether it was posted; when not,
  /// logs each room tried and why.
  Future<bool> publish(String driver, ViewLease lease) async {
    final me = client.userID;
    if (me == null) return false;
    final reasons = <String>[];
    for (final room in await _sharedRooms(driver)) {
      Map<String, Object?>? pl;
      try {
        pl = await LeasePermission.currentPowerLevels(client, room);
        if (pl == null || !LeasePermission.canPost(pl, me)) {
          // Our copy may predate a just-granted permission: ask the server.
          pl = await LeasePermission.currentPowerLevels(client, room,
              fromServer: true);
        }
      } catch (e) {
        reasons.add('${room.id}: power levels unavailable ($e)');
        continue;
      }
      if (pl == null || !LeasePermission.canPost(pl, me)) {
        reasons.add('${room.id}: '
            '${pl == null ? 'no power levels' : LeasePermission.whyNot(pl, me)}');
        continue;
      }
      try {
        await client.setRoomStateWithKey(
            room.id, ViewLease.stateType, me, lease.toContent());
        print('[Live] lease published for $driver in ${room.id}');
        return true;
      } catch (e) {
        reasons.add('${room.id}: failed ($e)');
      }
    }
    print('[Live] no room to ask $driver for live updates in'
        '${reasons.isEmpty ? ' (no shared Grid room)' : ': ${reasons.join('; ')}'}');
    return false;
  }

  /// Joined Grid rooms shared with [driver]: direct rooms first, then
  /// groups that haven't expired.
  Future<List<Room>> _sharedRooms(String driver) async {
    final direct = <Room>[];
    final groups = <Room>[];
    final nowSec = _clock().millisecondsSinceEpoch ~/ 1000;
    for (final room in client.rooms) {
      if (room.membership != Membership.join) continue;
      final name = room.name;
      final isDirect = name.startsWith('Grid:Direct:');
      if (!isDirect && !name.startsWith('Grid:Group:')) continue;
      try {
        if (_isAgent(room)) continue;
        if (isDirect) {
          // Both people are in the room's name; only a known "left" counts
          // against it (member events may not be loaded).
          if (!name.contains(driver)) continue;
          final m = room.getState(EventTypes.RoomMember, driver);
          final ms = m?.content['membership'];
          if (ms == 'leave' || ms == 'ban') continue;
          direct.add(room);
        } else {
          final exp = int.tryParse(name.split(':').elementAtOrNull(2) ?? '');
          if (exp != null && exp != 0 && exp < nowSec) continue;
          final members = await room.requestParticipants();
          if (!members
              .any((u) => u.id == driver && u.membership == Membership.join)) {
            continue;
          }
          groups.add(room);
        }
      } catch (e) {
        print('[Live] checking ${room.id} for $driver failed: $e');
      }
    }
    return [...direct, ...groups];
  }
}
