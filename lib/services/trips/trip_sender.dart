import 'package:matrix/matrix.dart';

import '../linked_agent_service.dart';
import '../location/location_sharing_guard.dart';
import '../location/location_update.dart';
import '../user_service.dart';
import 'trip_models.dart';

/// Sends a finished trip (summary + simplified path) to every family room
/// this phone is sharing location with right now, as one encrypted
/// `m.grid.trip` message per room. Used by the app and the killed-app
/// handler.
///
/// Same gate as a location update ([canSendLocationToRoom]): sharing
/// windows, pause, incognito, expired groups and the at-home pause (judged
/// at the trip's end point). Linked agents don't get trips.
/// Returns how many rooms it went to.
Future<int> sendTripToRooms({
  required Client client,
  required UserService users,
  required LinkedAgentService agents,
  required Trip trip,
  bool Function()? isPaused,
}) async {
  final end = LocationUpdate(
    latitude: trip.end.lat,
    longitude: trip.end.lng,
    accuracy: 0,
    speed: 0,
    heading: 0,
    altitude: 0,
    timestamp: trip.endedAt,
    isMoving: false,
  );
  final content = trip.toMessageContent();
  var sent = 0;
  for (final room in client.rooms) {
    try {
      if (room.membership != Membership.join) continue;
      if (isAgentRoom(room)) continue;
      if (!room.name.startsWith('Grid:Direct:') &&
          !room.name.startsWith('Grid:Group:')) {
        continue;
      }
      final ok = await canSendLocationToRoom(room, users, agents,
          paused: isPaused?.call() ?? false,
          canShareLocation: () =>
              LocationSharingGuard.instance.allows(end, observe: false));
      if (!ok) continue;
      await room.sendEvent(content);
      sent++;
    } catch (e) {
      print('[Trip] send to ${room.id} failed: $e');
    }
  }
  print('[Trip] ${trip.id} sent to $sent room(s)');
  return sent;
}
