import 'package:flutter_test/flutter_test.dart';
import 'package:grid_frontend/services/live/lease_permission.dart';
import 'package:grid_frontend/services/live/live_lease_grant.dart';
import 'package:grid_frontend/services/live/live_lease_publisher.dart';
import 'package:grid_frontend/services/live/live_messages.dart';
import 'package:grid_frontend/services/live/live_viewer.dart';
import 'package:matrix/matrix.dart';
import 'package:mocktail/mocktail.dart';

class _MockClient extends Mock implements Client {}

class _MockRoom extends Mock implements Room {}

const _viewer = '@tester2:x';
const _driver = '@tester:x';

// A private_chat direct room created by the viewer before the grant:
// the driver (invitee) is at 0, state needs 50.
Map<String, Object?> _before() => {
      'users': {_viewer: 100},
      'users_default': 0,
      'state_default': 50,
      'events': {'m.room.power_levels': 100},
    };

Map<String, Object?> _after() => LiveLeaseGrant.withLeaseAllowed(_before());

void main() {
  late _MockClient client;
  late _MockRoom room;
  late Map<String, Object?>? local; // the app's in-memory copy
  late Map<String, Object?> server;
  late List<List<Object?>> posted;

  setUp(() {
    client = _MockClient();
    room = _MockRoom();
    posted = [];
    when(() => client.userID).thenReturn(_driver);
    when(() => client.rooms).thenReturn([room]);
    when(() => room.id).thenReturn('!VLQH:x');
    when(() => room.name).thenReturn('Grid:Direct:$_viewer:$_driver');
    when(() => room.membership).thenReturn(Membership.join);
    when(() => room.postLoad()).thenAnswer((_) async {});
    when(() => room.getState(any(), any())).thenAnswer((inv) {
      if (inv.positionalArguments[0] != EventTypes.RoomPowerLevels) {
        return null;
      }
      final pl = local;
      return pl == null
          ? null
          : StrippedStateEvent(
              type: EventTypes.RoomPowerLevels,
              content: pl,
              senderId: _viewer,
              stateKey: '');
    });
    when(() => client.getRoomStateWithKey(
        '!VLQH:x', EventTypes.RoomPowerLevels, '')).thenAnswer((_) async => server);
    when(() => client.setRoomStateWithKey(any(), any(), any(), any()))
        .thenAnswer((inv) async {
      posted.add(inv.positionalArguments);
      return '\$ev';
    });
  });

  LeasePublisher publisher() =>
      LeasePublisher(client, isAgent: (_) => false);

  test('permission granted after a failed attempt: the next renewal posts',
      () async {
    // Here the driver's phone is the viewer: it's the invitee of a direct
    // room that doesn't allow leases yet.
    local = _before();
    server = _before();
    final planner = LiveLeasePlanner();
    var now = DateTime(2026, 1, 5, 12, 24);
    final lease = ViewLease(now.add(LiveTiming.leaseLength));

    expect(planner.due(foreground: true, driving: [_viewer], now: now),
        [_viewer]);
    expect(await publisher().publish(_viewer, lease), isFalse);
    expect(posted, isEmpty);
    planner.retrySoon(_viewer, now);

    // The room's creator grants it; our in-memory copy hasn't caught up.
    server = _after();
    now = now.add(const Duration(seconds: 10));
    expect(planner.due(foreground: true, driving: [_viewer], now: now), isEmpty);
    now = now.add(const Duration(seconds: 5));
    expect(planner.due(foreground: true, driving: [_viewer], now: now),
        [_viewer], reason: 'tried again 15 s later, not a minute later');
    expect(await publisher().publish(_viewer, lease), isTrue);
    expect(posted.single[0], '!VLQH:x');
    expect(posted.single[1], ViewLease.stateType);
    expect(posted.single[2], _driver, reason: 'state key = our own ID');
    expect(posted.single[3], lease.toContent());
  });

  test('power levels not in memory (only loaded on demand): still found',
      () async {
    local = null;
    server = _after();
    expect(
        await publisher().publish(_viewer, ViewLease(DateTime(2026, 1, 5, 13))),
        isTrue);
  });

  test('loaded room state that allows it is used without asking the server',
      () async {
    local = _after();
    server = _before();
    expect(
        await publisher().publish(_viewer, ViewLease(DateTime(2026, 1, 5, 13))),
        isTrue);
    verifyNever(() => client.getRoomStateWithKey(any(), any(), any()));
  });

  test('a direct room with someone else is not used', () async {
    local = _after();
    server = _after();
    expect(
        await publisher()
            .publish('@someone:x', ViewLease(DateTime(2026, 1, 5, 13))),
        isFalse);
    expect(posted, isEmpty);
  });

  group('One permission check for viewer and updater', () {
    test('after the grant everyone may post; before it only level 50+', () {
      expect(LeasePermission.canPost(_before(), _driver), isFalse);
      expect(LeasePermission.canPost(_before(), _viewer), isTrue);
      expect(LeasePermission.everyoneCanPost(_before()), isFalse);
      expect(LeasePermission.canPost(_after(), _driver), isTrue);
      expect(LeasePermission.everyoneCanPost(_after()), isTrue);
    });

    test('state_default missing means 50; users_default counts', () {
      expect(LeasePermission.neededToPost({}), 50);
      expect(LeasePermission.canPost({'users_default': 50}, _driver), isTrue);
      expect(LeasePermission.canGrant(_before(), _viewer), isTrue);
      expect(LeasePermission.canGrant(_before(), _driver), isFalse);
    });
  });
}
