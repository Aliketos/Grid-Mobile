import 'package:flutter_test/flutter_test.dart';
import 'package:grid_frontend/services/live/live_lease_grant.dart';
import 'package:grid_frontend/services/live/live_messages.dart';
import 'package:http/http.dart' as http;
import 'package:matrix/matrix.dart';
import 'package:mocktail/mocktail.dart';

class _MockClient extends Mock implements Client {}

class _MockRoom extends Mock implements Room {}

const _me = '@tester:x';
const _other = '@tester2:x';

// What the server gives a private_chat (direct) room: creator 100, the
// invitee 0, state needs 50.
Map<String, Object?> _directLevels(String creator) => {
      'users': {creator: 100},
      'users_default': 0,
      'state_default': 50,
      'events': {'m.room.power_levels': 100, 'm.room.name': 50},
    };

_MockRoom _room(String id, String name, Map<String, Object?>? levels,
    {Membership membership = Membership.join}) {
  final r = _MockRoom();
  when(() => r.id).thenReturn(id);
  when(() => r.name).thenReturn(name);
  when(() => r.membership).thenReturn(membership);
  when(() => r.postLoad()).thenAnswer((_) async {});
  when(() => r.getState(any(), any())).thenAnswer((inv) {
    if (inv.positionalArguments[0] != EventTypes.RoomPowerLevels) return null;
    final pl = levels;
    if (pl == null) return null;
    return StrippedStateEvent(
        type: EventTypes.RoomPowerLevels,
        content: pl,
        senderId: _me,
        stateKey: '');
  });
  return r;
}

void main() {
  late _MockClient client;
  late DateTime now;
  late List<Map<String, Object?>> sent;
  var failNext = 0;

  LiveLeaseGrant grant() =>
      LiveLeaseGrant(client, clock: () => now, isAgent: (_) => false);

  setUp(() {
    client = _MockClient();
    now = DateTime(2026, 1, 5, 14);
    sent = [];
    failNext = 0;
    when(() => client.userID).thenReturn(_me);
    when(() => client.setRoomStateWithKey(any(), any(), any(), any()))
        .thenAnswer((inv) async {
      if (failNext > 0) {
        failNext--;
        throw http.ClientException('Connection reset by peer');
      }
      sent.add(inv.positionalArguments[3] as Map<String, Object?>);
      return '\$ev';
    });
  });

  test('a failed update is retried with backoff until it succeeds', () async {
    final group = _room('!g:x', 'Grid:Group:0:Family:$_me', {
      'users': {_me: 100},
      'state_default': 50,
      'events': {'m.room.power_levels': 100},
    });
    when(() => client.rooms).thenReturn([group]);
    failNext = 2;
    final g = grant();

    var r = await g.runDue();
    expect(r.single.outcome, LeaseGrantOutcome.failed);
    expect(r.single.reason, contains('Connection reset'));
    expect(g.hasPendingRetries, isTrue);

    // Not yet due: nothing tried on the next sync.
    now = now.add(const Duration(seconds: 20));
    expect(await g.runDue(), isEmpty);

    now = now.add(const Duration(seconds: 11)); // 31 s after the failure
    r = await g.runDue();
    expect(r.single.outcome, LeaseGrantOutcome.failed);

    now = now.add(const Duration(seconds: 59));
    expect(await g.runDue(), isEmpty, reason: 'second wait is 1 min');
    now = now.add(const Duration(seconds: 2));
    r = await g.runDue();
    expect(r.single.outcome, LeaseGrantOutcome.granted);
    expect(g.hasPendingRetries, isFalse);
    final events = sent.single['events'] as Map;
    expect(events[ViewLease.stateType], 0);
    expect(events['m.room.power_levels'], 100, reason: 'rest kept');
    expect((sent.single['users'] as Map)[_me], 100);

    // Done: later syncs leave the room alone.
    now = now.add(const Duration(hours: 1));
    expect(await g.runDue(), isEmpty);
  });

  test('retries get no further apart than 10 min', () {
    expect(LiveLeaseGrant.backoff(1), const Duration(seconds: 30));
    expect(LiveLeaseGrant.backoff(2), const Duration(minutes: 1));
    expect(LiveLeaseGrant.backoff(5), const Duration(minutes: 8));
    expect(LiveLeaseGrant.backoff(6), const Duration(minutes: 10));
    expect(LiveLeaseGrant.backoff(40), const Duration(minutes: 10));
  });

  test('direct room: the creator grants it, the invitee skips and says why',
      () async {
    final mine = _room('!d1:x', 'Grid:Direct:$_me:$_other', _directLevels(_me));
    final theirs =
        _room('!d2:x', 'Grid:Direct:$_other:$_me', _directLevels(_other));
    when(() => client.rooms).thenReturn([mine, theirs]);

    final r = await grant().runDue();
    final byRoom = {for (final x in r) x.roomId: x};
    expect(byRoom['!d1:x']!.outcome, LeaseGrantOutcome.granted);
    expect(byRoom['!d2:x']!.outcome, LeaseGrantOutcome.skipped);
    expect(byRoom['!d2:x']!.reason, contains('my power level 0'));
    expect(sent, hasLength(1));
    expect((sent.single['events'] as Map)[ViewLease.stateType], 0);
  });

  test('any member allowed to change power levels grants, not only the '
      'creator', () async {
    final room = _room('!d:x', 'Grid:Direct:$_other:$_me', {
      'users': {_other: 100, _me: 100},
      'state_default': 50,
      'events': {'m.room.power_levels': 100},
    });
    when(() => client.rooms).thenReturn([room]);
    final r = await grant().runDue();
    expect(r.single.outcome, LeaseGrantOutcome.granted);
  });

  test('power levels not loaded yet: read from the server, then granted',
      () async {
    final room = _room('!d:x', 'Grid:Direct:$_me:$_other', null);
    when(() => client.rooms).thenReturn([room]);
    when(() => client.getRoomStateWithKey(
            '!d:x', EventTypes.RoomPowerLevels, ''))
        .thenAnswer((_) async => _directLevels(_me));
    final r = await grant().runDue();
    expect(r.single.outcome, LeaseGrantOutcome.granted);
    expect(sent, hasLength(1));
  });

  test('already allowed rooms are not changed; non-Grid rooms not checked',
      () async {
    final ok = _room('!d:x', 'Grid:Direct:$_me:$_other', {
      ..._directLevels(_me),
      'events': {ViewLease.stateType: 0},
    });
    final other = _room('!o:x', 'Some chat', _directLevels(_me));
    when(() => client.rooms).thenReturn([ok, other]);
    final r = await grant().runDue();
    expect(r.single.roomId, '!d:x');
    expect(r.single.outcome, LeaseGrantOutcome.alreadyAllowed);
    expect(sent, isEmpty);
  });

  test('an invited room is checked again once joined', () async {
    var membership = Membership.invite;
    final room = _room('!d:x', 'Grid:Direct:$_me:$_other', _directLevels(_me));
    when(() => room.membership).thenAnswer((_) => membership);
    when(() => client.rooms).thenReturn([room]);
    final g = grant();
    expect((await g.runDue()).single.outcome, LeaseGrantOutcome.skipped);
    expect(await g.runDue(), isEmpty, reason: 'unchanged: not logged again');
    membership = Membership.join;
    expect((await g.runDue()).single.outcome, LeaseGrantOutcome.granted);
  });
}
