import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:grid_frontend/services/linked_agent_service.dart';
import 'package:grid_frontend/services/live/live_driver.dart';
import 'package:grid_frontend/services/live/live_driver_state.dart';
import 'package:grid_frontend/services/live/live_messages.dart';
import 'package:grid_frontend/services/live/live_viewer.dart';
import 'package:grid_frontend/services/location/location_update.dart';
import 'package:grid_frontend/services/location/plan_heartbeat_cap.dart';
import 'package:grid_frontend/services/location/plan_reading_level.dart';
import 'package:grid_frontend/services/trips/trip_models.dart';
import 'package:grid_frontend/services/trips/trip_recorder.dart';
import 'package:grid_frontend/services/user_service.dart';
import 'package:libre_location/libre_location.dart' as libre;
import 'package:matrix/matrix.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _MockClient extends Mock implements Client {}

class _MockUsers extends Mock implements UserService {}

class _MockAgents extends Mock implements LinkedAgentService {}

class _MockTrips extends Mock implements TripStore {}

final _t0 = DateTime(2026, 1, 5, 14);
DateTime _at(int sec) => _t0.add(Duration(seconds: sec));
double _north(double m) => 40.75 + m / 111132.0;

LocationUpdate _fix(int sec, double meters,
        {double speed = 13, double acc = 5}) =>
    LocationUpdate(
      latitude: _north(meters),
      longitude: -73.98,
      accuracy: acc,
      speed: speed,
      heading: 0,
      altitude: 0,
      timestamp: _at(sec),
      isMoving: true,
    );

LivePoint _point(int sec, double meters, {String trip = 'T1', double? peak}) =>
    LivePoint(
      at: _at(sec),
      lat: _north(meters),
      lng: -73.98,
      accuracy: 5,
      speed: 13,
      peak: peak,
      tripId: trip,
    );

void main() {
  group('Messages', () {
    test('a lease carries an absolute expiry', () {
      final l = ViewLease(_at(180));
      final back = ViewLease.fromContent(l.toContent())!;
      expect(back.until, _at(180));
      expect(ViewLease.fromContent({'until': 'soon'}), isNull);
      expect(ViewLease.fromContent({}), isNull);
    });

    test('a live point round-trips and bad values are dropped', () {
      final p = LivePoint(
        at: _at(15),
        lat: 40.7512345,
        lng: -73.9812345,
        accuracy: 4.6,
        speed: 13.44,
        peak: 15.06,
        heading: 91.4,
        battery: 0.734,
        charging: false,
        tripId: 'T1',
      );
      final back = LivePoint.fromContent(
          jsonDecode(jsonEncode(p.toContent())) as Map<String, dynamic>)!;
      expect(back.at, _at(15));
      expect(back.lat, closeTo(40.7512345, 1e-6));
      expect(back.speed, 13.4);
      expect(back.peak, 15.1);
      expect(back.battery, 0.73);
      expect(back.charging, isFalse);
      expect(back.tripId, 'T1');

      expect(LivePoint.fromContent({'t': 1, 'la': 91, 'lo': 0}), isNull);
      final silly = LivePoint.fromContent(
          {'t': 1, 'la': 1, 'lo': 1, 's': 400, 'pk': -3, 'b': 7})!;
      expect(silly.speed, isNull);
      expect(silly.peak, isNull);
      expect(silly.battery, isNull);
    });

    test('the drive so far is split into parts of at most 500 points', () {
      // A long drive on a jagged road (a point every 10 s, each up to
      // 300 m off the straight line): plenty of shape to keep.
      final rnd = math.Random(7);
      final pts = [
        for (var i = 0; i < 2400; i++)
          TripPoint(
            at: _at(i * 10),
            lat: _north(i * 130.0),
            lng: -73.98 + rnd.nextDouble() * 300 / 84400,
            speed: 13,
            accuracy: 5,
          ),
      ];
      final parts = LivePathPart.build('T1', pts);
      expect(parts.length, greaterThan(1));
      final total = parts.fold<int>(0, (n, p) => n + p.path.length);
      expect(total, lessThanOrEqualTo(1500), reason: 'trip simplification');
      for (final p in parts) {
        expect(p.path.length, lessThanOrEqualTo(500));
        expect(p.parts, parts.length);
        final bytes = utf8.encode(jsonEncode(p.toContent())).length;
        expect(bytes, lessThan(20000), reason: 'well under 64 KB');
        final back = LivePathPart.fromContent(
            jsonDecode(jsonEncode(p.toContent())) as Map<String, dynamic>)!;
        expect(back.path.length, p.path.length);
        expect(back.part, p.part);
      }
      // In order, start to finish.
      expect(parts.first.path.first.at, _at(0));
      expect(parts.last.path.last.at, _at(23990));
    });

    test('a short drive is one part; nothing to draw is no parts', () {
      final pts = [
        for (var i = 0; i < 60; i++)
          TripPoint(at: _at(i), lat: _north(i * 13.0), lng: -73.98,
              speed: 13, accuracy: 5),
      ];
      expect(LivePathPart.build('T1', pts), hasLength(1));
      expect(LivePathPart.build('T1', pts.take(1).toList()), isEmpty);
    });

    test('a received part over 500 points is refused', () {
      final big = {
        'trip': 'T1',
        'start': 0,
        'part': 0,
        'parts': 1,
        'path': [for (var i = 0; i < 501; i++) [40.0, -73.0, i]],
      };
      expect(LivePathPart.fromContent(big), isNull);
    });
  });

  group('Leases (driver)', () {
    test('an expired lease is ignored', () {
      final b = LeaseBook();
      // Sent with "until 14:03" but delivered at 14:04.
      expect(b.add('@v:x', _at(180), _at(240)), isFalse);
      expect(b.anyActive(_at(240)), isFalse);
    });

    test('never honored more than 3 min after it arrives', () {
      final b = LeaseBook();
      // A wrong clock (or a hostile viewer) asks for an hour.
      expect(b.add('@v:x', _at(3600), _at(0)), isTrue);
      expect(b.isActive('@v:x', _at(179)), isTrue);
      expect(b.isActive('@v:x', _at(180)), isFalse);
    });

    test('a late-delivered lease only runs for what is left of it', () {
      final b = LeaseBook();
      // Sent at 0 for 3 min, delivered 2 min late.
      b.add('@v:x', _at(180), _at(120));
      expect(b.isActive('@v:x', _at(179)), isTrue);
      expect(b.isActive('@v:x', _at(181)), isFalse);
    });

    test('renewals extend; an older one arriving late does not shorten', () {
      final b = LeaseBook();
      expect(b.add('@v:x', _at(180), _at(0)), isTrue, reason: 'new viewer');
      expect(b.add('@v:x', _at(240), _at(60)), isFalse, reason: 'renewal');
      expect(b.add('@v:x', _at(200), _at(70)), isFalse);
      expect(b.isActive('@v:x', _at(239)), isTrue);
      expect(b.isActive('@v:x', _at(240)), isFalse);
    });

    test('several viewers: each their own expiry, streaming while any', () {
      final b = LeaseBook();
      b.add('@a:x', _at(180), _at(0));
      b.add('@b:x', _at(300), _at(120));
      expect(b.active(_at(150)), unorderedEquals(['@a:x', '@b:x']));
      expect(b.active(_at(200)), ['@b:x']);
      expect(b.latestExpiry(_at(0)), _at(300));
      expect(b.anyActive(_at(299)), isTrue);
      expect(b.anyActive(_at(300)), isFalse);
    });

    test('watching again after a lease ran out counts as new (catch-up)', () {
      final b = LeaseBook();
      b.add('@v:x', _at(180), _at(0));
      expect(b.add('@v:x', _at(600), _at(420)), isTrue);
    });

    test('re-reading the same lease later does not extend it', () {
      final b = LeaseBook();
      // Room state is read again on every check; the arrival time stays
      // the first one.
      expect(b.add('@v:x', _at(3600), _at(0), now: _at(10)), isTrue);
      expect(b.add('@v:x', _at(3600), _at(0), now: _at(170)), isFalse);
      expect(b.isActive('@v:x', _at(179)), isTrue);
      expect(b.isActive('@v:x', _at(180)), isFalse);
      expect(b.add('@v:x', _at(3600), _at(0), now: _at(200)), isFalse);
      expect(b.isActive('@v:x', _at(200)), isFalse);
    });

    test('a lease is never dated after it was read', () {
      final b = LeaseBook();
      // A server time ahead of ours can't push the 3-minute cap later.
      b.add('@v:x', _at(3600), _at(500), now: _at(0));
      expect(b.isActive('@v:x', _at(179)), isTrue);
      expect(b.isActive('@v:x', _at(180)), isFalse);
      expect(LeaseBook.wouldBeActive(_at(3600), _at(0), _at(179)), isTrue);
      expect(LeaseBook.wouldBeActive(_at(3600), _at(0), _at(180)), isFalse);
      expect(LeaseBook.wouldBeActive(_at(60), _at(0), _at(61)), isFalse);
    });

    test('survives save and load (app and killed handler share it)',
        () async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final s = LiveDriverState();
      s.leases.add('@v:x', _at(180), _at(0));
      s.needCatchUp.add('@v:x');
      s.lastSentAt = _at(10);
      s.lastCheckAt = _at(5);
      s.peak.add(_fix(0, 0));
      await s.save(prefs);
      final back = await LiveDriverState.load(prefs);
      expect(back.leases.isActive('@v:x', _at(100)), isTrue);
      expect(back.needCatchUp, {'@v:x'});
      expect(back.lastSentAt, _at(10));
      expect(back.lastCheckAt, _at(5));
    });

    test('first-seen times are kept per lease', () async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final s = LiveDriverState();
      s.recordArrival('@v:x', _at(180), _at(3));
      await s.save(prefs);
      final back = await LiveDriverState.load(prefs);
      expect(back.arrivalOf('@v:x', _at(180)), _at(3));
      expect(back.arrivalOf('@v:x', _at(240)), isNull,
          reason: 'a renewed lease is a new sighting');
      expect(back.arrivalOf('@w:x', _at(180)), isNull);
    });
  });

  group('Leases from room state (driver)', () {
    late SharedPreferences prefs;
    late _MockClient client;
    var now = _at(0);

    LiveDriver driver() => LiveDriver(
          client: client,
          users: _MockUsers(),
          agents: _MockAgents(),
          trips: _MockTrips(),
          prefs: prefs,
          clock: () => now,
        );

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      prefs = await SharedPreferences.getInstance();
      client = _MockClient();
      when(() => client.userID).thenReturn('@me:x');
      // No shared rooms: nobody new can be taken.
      when(() => client.rooms).thenReturn(<Room>[]);
      now = _at(0);
    });

    test('our own lease and leases from people we do not share with are '
        'ignored', () async {
      await driver().applyLeases([
        LeaseSighting(viewer: '@me:x', until: _at(180), sentAt: _at(0)),
        LeaseSighting(viewer: '@v:x', until: _at(180), sentAt: _at(0)),
      ]);
      final s = await LiveDriverState.load(prefs);
      expect(s.leases.anyActive(now), isFalse);
      expect(s.needCatchUp, isEmpty);
    });

    test('a renewal from a current viewer is taken', () async {
      final s = LiveDriverState();
      s.leases.add('@v:x', _at(180), _at(0));
      await s.save(prefs);
      now = _at(60);
      await driver().applyLeases(
          [LeaseSighting(viewer: '@v:x', until: _at(240), sentAt: _at(60))]);
      final back = await LiveDriverState.load(prefs);
      expect(back.leases.isActive('@v:x', _at(239)), isTrue);
      expect(back.leases.isActive('@v:x', _at(240)), isFalse);
    });

    test('without a server time, the first time it was seen counts', () async {
      final s = LiveDriverState();
      s.leases.add('@v:x', _at(3600), _at(0));
      await s.save(prefs);
      // Seen with no server time at 0, then read again at 170 and 200.
      final d = driver();
      final lease = LeaseSighting(viewer: '@v:x', until: _at(3600));
      await d.applyLeases([lease]);
      now = _at(170);
      await d.applyLeases([lease]);
      expect((await LiveDriverState.load(prefs)).leases.isActive('@v:x', _at(179)),
          isTrue);
      now = _at(200);
      await d.applyLeases([lease]);
      final back = await LiveDriverState.load(prefs);
      expect(back.leases.isActive('@v:x', _at(200)), isFalse,
          reason: 'still capped at 3 min after it was first seen');
    });
  });

  group('Peak speed since the last send', () {
    test('the highest speed held for 5+ seconds', () {
      final p = PeakSpeedTracker();
      final speeds = [13, 13, 20, 21, 22, 21, 20, 20, 14, 13, 13, 13, 13, 13,
          13];
      var m = 0.0;
      for (var i = 0; i < speeds.length; i++) {
        m += speeds[i];
        p.add(_fix(i, m, speed: speeds[i].toDouble()));
      }
      expect(p.take(), 20);
    });

    test('a single spike does not count', () {
      final p = PeakSpeedTracker();
      var m = 0.0;
      for (var i = 0; i < 15; i++) {
        final s = i == 7 ? 45.0 : 13.0;
        m += 13;
        p.add(_fix(i, m, speed: s));
      }
      expect(p.take(), 13);
    });

    test('inaccurate readings are left out', () {
      final p = PeakSpeedTracker();
      var m = 0.0;
      for (var i = 0; i < 15; i++) {
        m += 13;
        p.add(_fix(i, m, speed: i < 8 ? 30 : 13, acc: i < 8 ? 80 : 5));
      }
      expect(p.take(), 13);
    });

    test('each send starts a new window', () {
      final p = PeakSpeedTracker();
      var m = 0.0;
      for (var i = 0; i < 15; i++) {
        m += 25;
        p.add(_fix(i, m, speed: 25));
      }
      expect(p.take(), 25);
      for (var i = 15; i < 30; i++) {
        m += 13;
        p.add(_fix(i, m, speed: 13));
      }
      expect(p.take(), 13);
    });

    test('nothing spanning 5 s: no peak', () {
      final p = PeakSpeedTracker();
      p.add(_fix(0, 0));
      p.add(_fix(2, 26));
      expect(p.take(), isNull);
    });
  });

  group('Driver timing', () {
    test('a live point every 15 s', () {
      final s = LiveDriverState();
      expect(s.sendDue(_at(0)), isTrue);
      s.lastSentAt = _at(0);
      expect(s.sendDue(_at(13)), isFalse);
      expect(s.sendDue(_at(14)), isTrue, reason: '1 s slack');
    });

    test('swiped away: checks every 60 s idle, every 15 s while leased',
        () {
      final s = LiveDriverState();
      expect(s.checkDue(_at(0)), isTrue);
      s.lastCheckAt = _at(0);
      expect(s.checkDue(_at(30)), isFalse);
      expect(s.checkDue(_at(59)), isTrue);
      s.leases.add('@v:x', _at(200), _at(10));
      s.lastCheckAt = _at(20);
      expect(s.checkDue(_at(30)), isFalse);
      expect(s.checkDue(_at(34)), isTrue);
      // Lease over: back to 60 s.
      s.lastCheckAt = _at(300);
      expect(s.checkDue(_at(320)), isFalse);
    });
  });

  group('Viewer: when to ask for live updates', () {
    test('a badge appearing while the app is open: ask right away', () {
      final p = LiveLeasePlanner();
      expect(p.due(foreground: true, driving: [], now: _at(0)), isEmpty);
      expect(p.due(foreground: true, driving: ['@d:x'], now: _at(5)),
          ['@d:x']);
      expect(p.isLeasing('@d:x'), isTrue);
      expect(p.leasingSince('@d:x'), _at(5));
    });

    test('renewed about every minute, not more often', () {
      final p = LiveLeasePlanner();
      p.due(foreground: true, driving: ['@d:x'], now: _at(0));
      expect(p.due(foreground: true, driving: ['@d:x'], now: _at(30)),
          isEmpty);
      expect(p.due(foreground: true, driving: ['@d:x'], now: _at(59)),
          ['@d:x']);
      expect(p.leasingSince('@d:x'), _at(0), reason: 'same run');
    });

    test('in the background: nothing; back in front: ask right away', () {
      final p = LiveLeasePlanner();
      p.due(foreground: true, driving: ['@d:x'], now: _at(0));
      expect(p.due(foreground: false, driving: ['@d:x'], now: _at(10)),
          isEmpty);
      expect(p.isLeasing('@d:x'), isFalse);
      expect(p.due(foreground: true, driving: ['@d:x'], now: _at(20)),
          ['@d:x']);
    });

    test('badge gone (drive over): stop asking', () {
      final p = LiveLeasePlanner();
      p.due(foreground: true, driving: ['@d:x', '@e:x'], now: _at(0));
      expect(p.due(foreground: true, driving: ['@e:x'], now: _at(60)),
          ['@e:x']);
      expect(p.isLeasing('@d:x'), isFalse);
    });
  });

  group('Viewer: live state and trail', () {
    final st = LiveViewState.instance;
    setUp(st.clear);

    test('"Can\'t get live updates" after 30 s with nothing', () {
      st.setLeasing('@d:x', _at(0));
      expect(st.isUnavailable('@d:x', _at(30)), isFalse);
      expect(st.isUnavailable('@d:x', _at(31)), isTrue);
      st.addPoint('@d:x', _point(25, 0), _at(32));
      expect(st.isUnavailable('@d:x', _at(40)), isFalse);
      expect(st.isLive('@d:x', _at(40)), isTrue);
      // The stream stops.
      expect(st.isUnavailable('@d:x', _at(63)), isTrue);
      expect(st.isLive('@d:x', _at(63)), isFalse);
      // Not asking any more: no warning.
      st.setLeasing('@d:x', null);
      expect(st.isUnavailable('@d:x', _at(63)), isFalse);
    });

    test('the trail: drive so far, then live points, in order', () {
      final parts = LivePathPart.build('T1', [
        for (var i = 0; i < 300; i++)
          TripPoint(
              at: _at(i),
              lat: _north(i * 13.0),
              lng: -73.98 + 0.001 * math.sin(i / 5),
              speed: 13,
              accuracy: 5),
      ]);
      st.addPoint('@d:x', _point(315, 4095, peak: 14), _at(316));
      for (final p in parts.reversed) {
        st.addPathPart('@d:x', p);
      }
      st.addPoint('@d:x', _point(330, 4290), _at(331));
      final trail = st.entryFor('@d:x')!.trail;
      expect(trail.first.at, _at(0));
      expect(trail.last.at, _at(330));
      for (var i = 1; i < trail.length; i++) {
        expect(trail[i].at.isBefore(trail[i - 1].at), isFalse);
      }
      final live = st.liveTrails(_at(332));
      expect(live, hasLength(1));
      expect(live.single.path.length, trail.length);
      expect(st.entryFor('@d:x')!.peak, isNull, reason: 'latest point');
    });

    test('a late or repeated point is ignored', () {
      st.addPoint('@d:x', _point(30, 390), _at(31));
      st.addPoint('@d:x', _point(15, 195), _at(32));
      st.addPoint('@d:x', _point(30, 390), _at(33));
      expect(st.entryFor('@d:x')!.trail, hasLength(1));
    });

    test('a new drive starts a new trail', () {
      st.addPoint('@d:x', _point(0, 0, trip: 'T1'), _at(1));
      st.addPoint('@d:x', _point(15, 195, trip: 'T1'), _at(16));
      st.addPoint('@d:x', _point(900, 0, trip: 'T2'), _at(901));
      expect(st.entryFor('@d:x')!.trail, hasLength(1));
      expect(st.entryFor('@d:x')!.tripId, 'T2');
    });

    test('the live trail leaves the map 2 min after the last point', () {
      st.addPoint('@d:x', _point(0, 0), _at(0));
      st.addPoint('@d:x', _point(15, 195), _at(15));
      expect(st.liveTrails(_at(135)), hasLength(1));
      expect(st.liveTrails(_at(136)), isEmpty);
    });
  });

  group('GPS every second while watched', () {
    tearDown(() {
      PlanReadingLevel.override = null;
      PlanHeartbeatCap.liveBoost = false;
    });

    const base = libre.NativeConfig(
      intervalMs: 15000,
      distanceFilter: 50,
      heartbeatInterval: 90,
    );

    test('plan rules on and watched: 1 s, no distance filter', () {
      PlanReadingLevel.override = libre.TrackingPreset.high;
      PlanHeartbeatCap.liveBoost = true;
      final c = PlanHeartbeatCap.apply(base);
      expect(c.intervalMs, 1000);
      expect(c.distanceFilter, 0);
      expect(c.accuracy, libre.Accuracy.high);
    });

    test('not watched, or plan rules off: unchanged', () {
      PlanReadingLevel.override = libre.TrackingPreset.high;
      expect(PlanHeartbeatCap.apply(base).intervalMs, 15000);
      PlanReadingLevel.override = null;
      PlanHeartbeatCap.liveBoost = true;
      expect(PlanHeartbeatCap.apply(base).intervalMs, 15000);
    });
  });
}
