import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:matrix/matrix.dart';

import '../linked_agent_service.dart' show isAgentRoom;
import 'lease_permission.dart';
import 'live_messages.dart';

/// What happened to one room in a pass.
enum LeaseGrantOutcome { granted, alreadyAllowed, skipped, failed }

class LeaseGrantResult {
  const LeaseGrantResult(this.roomId, this.outcome, [this.reason = '']);
  final String roomId;
  final LeaseGrantOutcome outcome;
  final String reason;

  @override
  String toString() => '$roomId ${outcome.name}${reason.isEmpty ? '' : ': $reason'}';
}

/// Live viewing: lets every member of our Grid rooms post their own viewing
/// lease (`m.grid.live_lease` state at power level 0). New rooms are created
/// that way; this updates older ones. Any member whose power level allows
/// changing power levels does it (normally the room's creator).
///
/// Runs once sync is ready, then on later syncs for any room that changed
/// (joined, new power levels) or whose retry is due. A failed room is
/// retried with backoff (30 s, 1, 2, 4, 8 min, then every 10 min) until it
/// succeeds. Every room checked is logged.
class LiveLeaseGrant {
  LiveLeaseGrant(
    this.client, {
    DateTime Function()? clock,
    bool Function(Room)? isAgent,
  })  : _clock = clock ?? DateTime.now,
        _isAgent = isAgent ?? isAgentRoom;

  final Client client;
  final DateTime Function() _clock;
  final bool Function(Room) _isAgent;

  static const firstRetry = Duration(seconds: 30);
  static const maxRetry = Duration(minutes: 10);

  // Room → what it looked like when last given a final answer, so it isn't
  // checked (or logged) again until it changes.
  final Map<String, String> _settled = {};
  // Room → (failures so far, next attempt).
  final Map<String, (int, DateTime)> _retry = {};

  StreamSubscription<SyncUpdate>? _syncSub;
  Timer? _timer;
  bool _running = false;
  bool _again = false;

  /// Delay before the next try after [failures] failures in a row.
  static Duration backoff(int failures) {
    final ms = firstRetry.inMilliseconds * math.pow(2, math.max(0, failures - 1));
    return Duration(milliseconds: math.min(ms.toInt(), maxRetry.inMilliseconds));
  }

  bool get hasPendingRetries => _retry.isNotEmpty;

  /// Call once sync is ready (rooms loaded). Safe to call again.
  void start() {
    _syncSub ??= client.onSync.stream.listen((_) => unawaited(runDue()));
    // Retries also happen without syncs (at most a minute late).
    _timer ??= Timer.periodic(const Duration(minutes: 1), (_) {
      if (hasPendingRetries) unawaited(runDue());
    });
    unawaited(runDue());
  }

  void stop() {
    _syncSub?.cancel();
    _syncSub = null;
    _timer?.cancel();
    _timer = null;
  }

  /// Checks every Grid room that is new, changed or due for a retry.
  Future<List<LeaseGrantResult>> runDue() async {
    if (_running) {
      _again = true;
      return const [];
    }
    _running = true;
    final results = <LeaseGrantResult>[];
    try {
      do {
        _again = false;
        final now = _clock();
        for (final room in client.rooms) {
          if (!_isGridRoom(room)) continue;
          final sig = _signature(room);
          final retry = _retry[room.id];
          if (retry != null) {
            if (now.isBefore(retry.$2)) continue;
          } else if (_settled[room.id] == sig) {
            continue;
          }
          final r = await _check(room);
          results.add(r);
          print('[Live] lease permission: ${_label(room)} ${r.outcome.name}'
              '${r.reason.isEmpty ? '' : ' (${r.reason})'}');
          if (r.outcome == LeaseGrantOutcome.failed) {
            final failures = (retry?.$1 ?? 0) + 1;
            final wait = backoff(failures);
            _retry[room.id] = (failures, _clock().add(wait));
            print('[Live] lease permission: retrying ${room.id} in '
                '${wait.inSeconds} s');
          } else {
            _retry.remove(room.id);
            // After a grant the new power levels arrive by sync; they then
            // match the signature and the room stays quiet.
            _settled[room.id] = _signature(room);
          }
        }
      } while (_again);
    } finally {
      _running = false;
    }
    return results;
  }

  static bool _isGridRoom(Room room) =>
      room.name.startsWith('Grid:Direct:') || room.name.startsWith('Grid:Group:');

  String _label(Room room) =>
      '${room.id} (${room.name.startsWith('Grid:Direct:') ? 'direct' : 'group'})';

  String _signature(Room room) {
    final pl = room.getState(EventTypes.RoomPowerLevels)?.content;
    return '${room.membership.name}|${pl == null ? '-' : jsonEncode(pl)}';
  }

  Future<LeaseGrantResult> _check(Room room) async {
    final id = room.id;
    try {
      if (room.membership != Membership.join) {
        return LeaseGrantResult(id, LeaseGrantOutcome.skipped,
            'not joined (${room.membership.name})');
      }
      if (_isAgent(room)) {
        return LeaseGrantResult(id, LeaseGrantOutcome.skipped, 'agent room');
      }
      final pl = await LeasePermission.currentPowerLevels(client, room);
      if (pl == null) {
        return LeaseGrantResult(id, LeaseGrantOutcome.failed, 'no power levels');
      }
      if (LeasePermission.everyoneCanPost(pl)) {
        return LeaseGrantResult(id, LeaseGrantOutcome.alreadyAllowed);
      }
      final me = client.userID;
      if (me == null) {
        return LeaseGrantResult(id, LeaseGrantOutcome.failed, 'not logged in');
      }
      if (!LeasePermission.canGrant(pl, me)) {
        return LeaseGrantResult(id, LeaseGrantOutcome.skipped,
            'my power level ${LeasePermission.levelOf(pl, me)}, changing power '
            'levels needs ${LeasePermission.neededFor(pl, EventTypes.RoomPowerLevels)}; '
            'another member grants it');
      }
      await client.setRoomStateWithKey(
          id, EventTypes.RoomPowerLevels, '', withLeaseAllowed(pl));
      return LeaseGrantResult(id, LeaseGrantOutcome.granted);
    } catch (e) {
      return LeaseGrantResult(id, LeaseGrantOutcome.failed, '$e');
    }
  }

  /// [pl] with `m.grid.live_lease` allowed at level 0; everything else kept.
  static Map<String, Object?> withLeaseAllowed(Map<String, Object?> pl) {
    final events = pl['events'];
    return {
      ...pl,
      'events': {
        if (events is Map) ...events,
        ViewLease.stateType: 0,
      },
    };
  }
}
