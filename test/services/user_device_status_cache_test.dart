import 'package:flutter_test/flutter_test.dart';
import 'package:grid_frontend/services/user_device_status_cache.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _driver = '@tester:x';

void main() {
  final cache = UserDeviceStatusCache.instance;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    cache.clear();
  });

  // Simulates the app restarting: the in-memory cache is empty again and
  // only what was saved comes back.
  Future<void> restart() async {
    final saved = (await SharedPreferences.getInstance())
        .getString(UserDeviceStatusCache.prefsKey);
    cache.clear();
    SharedPreferences.setMockInitialValues(
        {if (saved != null) UserDeviceStatusCache.prefsKey: saved});
    await cache.restore(await SharedPreferences.getInstance());
  }

  test('the car badge comes back after the viewer restarts', () async {
    await cache.restore(await SharedPreferences.getInstance());
    final sent = DateTime.now().subtract(const Duration(minutes: 8));
    cache.update(_driver,
        DeviceStatus(driving: true, sentAt: sent, updatedAt: sent));
    expect(cache.isDriving(_driver, DateTime.now()), isTrue);

    await restart();
    expect(cache.isDriving(_driver, DateTime.now()), isTrue,
        reason: 'an 8-min-old driving message still counts');
    expect(cache.statusFor(_driver)!.sentAt!.millisecondsSinceEpoch,
        sent.millisecondsSinceEpoch);
    // ...but the 20-minute rule still applies to the restored flag.
    expect(
        cache.isDriving(_driver, DateTime.now().add(const Duration(minutes: 13))),
        isFalse);
  });

  test('an older message arriving after the restart does not undo it',
      () async {
    await cache.restore(await SharedPreferences.getInstance());
    final sent = DateTime.now().subtract(const Duration(minutes: 2));
    cache.update(_driver,
        DeviceStatus(driving: true, sentAt: sent, updatedAt: sent));
    await restart();
    final older = sent.subtract(const Duration(minutes: 5));
    cache.update(_driver,
        DeviceStatus(driving: false, sentAt: older, updatedAt: DateTime.now()));
    expect(cache.isDriving(_driver, DateTime.now()), isTrue);
  });

  test('the reason says why the badge is on or off', () async {
    final now = DateTime(2026, 1, 5, 12, 50);
    expect(cache.badgeReason(_driver, now), contains('no location message'));
    cache.update(
        _driver,
        DeviceStatus(
            driving: null,
            sentAt: now.subtract(const Duration(minutes: 8)),
            updatedAt: now));
    expect(cache.badgeReason(_driver, now), contains('no driving flag'));
    expect(cache.badgeReason(_driver, now), contains('8 min'));
    cache.update(
        _driver,
        DeviceStatus(
            driving: true,
            sentAt: now.subtract(const Duration(minutes: 1)),
            updatedAt: now));
    expect(cache.badgeReason(_driver, now), contains('says driving'));
    expect(
        cache.badgeReason(_driver, now.add(const Duration(minutes: 25))),
        contains('too old'));
  });
}
