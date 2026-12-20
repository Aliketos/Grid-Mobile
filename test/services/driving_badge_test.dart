import 'package:flutter_test/flutter_test.dart';
import 'package:grid_frontend/services/location/location_update.dart';
import 'package:grid_frontend/services/user_device_status_cache.dart';

void main() {
  final t0 = DateTime(2026, 1, 5, 14);
  final cache = UserDeviceStatusCache.instance;

  setUp(cache.clear);

  DeviceStatus status(bool? driving, DateTime sentAt) => DeviceStatus(
        driving: driving,
        sentAt: sentAt,
        updatedAt: sentAt,
      );

  group('Car badge', () {
    test('shows while the latest message says driving', () {
      cache.update('@a:x', status(true, t0));
      expect(cache.isDriving('@a:x', t0.add(const Duration(minutes: 1))),
          isTrue);
      cache.update('@a:x', status(false, t0.add(const Duration(minutes: 2))));
      expect(cache.isDriving('@a:x', t0.add(const Duration(minutes: 3))),
          isFalse);
    });

    test('goes after 20 min with no newer message (phone went quiet)', () {
      cache.update('@a:x', status(true, t0));
      expect(cache.isDriving('@a:x', t0.add(const Duration(minutes: 20))),
          isTrue);
      expect(
          cache.isDriving(
              '@a:x', t0.add(const Duration(minutes: 20, seconds: 1))),
          isFalse);
    });

    test('a driver sending every 15 min keeps the badge', () {
      for (var m = 0; m <= 60; m += 15) {
        final at = t0.add(Duration(minutes: m));
        cache.update('@a:x', status(true, at));
        expect(cache.isDriving('@a:x', at.add(const Duration(minutes: 14))),
            isTrue);
      }
    });

    test('old senders and unknown people show no badge', () {
      cache.update('@old:x', status(null, t0));
      expect(cache.isDriving('@old:x', t0), isFalse);
      expect(cache.isDriving('@nobody:x', t0), isFalse);
    });

    test('an older message processed late does not bring the badge back',
        () {
      cache.update('@a:x', status(false, t0.add(const Duration(minutes: 5))));
      cache.update('@a:x', status(true, t0)); // sync catching up
      expect(cache.isDriving('@a:x', t0.add(const Duration(minutes: 6))),
          isFalse);
    });

    test('a status with no send time falls back to when it arrived', () {
      cache.update('@a:x', DeviceStatus(driving: true, updatedAt: t0));
      expect(cache.isDriving('@a:x', t0.add(const Duration(minutes: 10))),
          isTrue);
      expect(cache.isDriving('@a:x', t0.add(const Duration(minutes: 21))),
          isFalse);
    });
  });

  test('LocationUpdate keeps the driving flag through save and copy', () {
    final fix = LocationUpdate(
      latitude: 40.75,
      longitude: -73.99,
      accuracy: 8,
      speed: 13,
      heading: 90,
      altitude: 0,
      timestamp: t0,
      isMoving: true,
      driving: true,
    );
    expect(LocationUpdate.fromMap(fix.toMap()).driving, isTrue);
    expect(fix.copyWith(speed: 0).driving, isTrue);
    expect(fix.copyWith(driving: false).driving, isFalse);
    final unknown = fix.copyWith(latitude: 1);
    expect(LocationUpdate.fromMap({
      ...unknown.toMap()..remove('driving'),
    }).driving, isNull);
  });
}
