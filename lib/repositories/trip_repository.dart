import 'dart:async';
import 'dart:convert';

import 'package:encrypt/encrypt.dart' as encrypt;
import 'package:sqflite/sqflite.dart';

import 'package:grid_frontend/services/database_service.dart';
import 'package:grid_frontend/services/trips/trip_models.dart';
import 'package:grid_frontend/services/trips/trip_recorder.dart';
import 'package:grid_frontend/utilities/encryption_utils.dart';

/// Trips on this phone: your own (owner [selfTripUserId], with their
/// full-detail points) and the ones family members sent (simplified paths
/// only). Encrypted at rest like the other location tables; only times
/// are stored in the clear, for sorting and the 28-day cleanup.
class TripRepository implements TripStore {
  TripRepository(this._db);

  final DatabaseService _db;

  /// Phones keep 28 days of trips and paths.
  static const keepFor = Duration(days: 28);

  /// Fires (in this isolate) when a trip is saved or removed.
  static final StreamController<String> _changes =
      StreamController<String>.broadcast();
  static Stream<String> get changes => _changes.stream;

  static Future<void> createTables(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS Trips (
        userId TEXT NOT NULL,
        tripId TEXT NOT NULL,
        startedAt INTEGER NOT NULL,
        endedAt INTEGER NOT NULL,
        data TEXT NOT NULL,
        iv TEXT NOT NULL,
        PRIMARY KEY (userId, tripId)
      );
    ''');
    await db.execute(
        'CREATE INDEX IF NOT EXISTS idx_trips_user_end ON Trips(userId, endedAt);');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS TripPoints (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        tripId TEXT NOT NULL,
        at INTEGER NOT NULL,
        data TEXT NOT NULL,
        iv TEXT NOT NULL
      );
    ''');
    await db.execute(
        'CREATE INDEX IF NOT EXISTS idx_trip_points_trip ON TripPoints(tripId, at);');
  }

  Future<String> _encrypt(String text, encrypt.IV iv) async =>
      encryptText(text, await _db.getEncryptionKey(), iv);

  Future<String?> _decrypt(String data, String iv) async {
    try {
      return decryptText(data, await _db.getEncryptionKey(), iv);
    } catch (_) {
      return null;
    }
  }

  @override
  Future<void> addPoint(String tripId, TripPoint p) async {
    final db = await _db.database;
    final iv = encrypt.IV.fromSecureRandom(16);
    await db.insert('TripPoints', {
      'tripId': tripId,
      'at': p.at.millisecondsSinceEpoch,
      'data': await _encrypt(jsonEncode(p.toJson()), iv),
      'iv': iv.base64,
    });
  }

  @override
  Future<List<TripPoint>> points(String tripId) async {
    final db = await _db.database;
    final rows = await db.query('TripPoints',
        where: 'tripId = ?', whereArgs: [tripId], orderBy: 'at ASC');
    final out = <TripPoint>[];
    for (final r in rows) {
      final text = await _decrypt(r['data'] as String, r['iv'] as String);
      if (text == null) continue;
      try {
        final p = TripPoint.fromJson(
            Map<String, dynamic>.from(jsonDecode(text) as Map));
        if (p != null) out.add(p);
      } catch (_) {}
    }
    return out;
  }

  @override
  Future<void> deletePoints(String tripId) async {
    final db = await _db.database;
    await db.delete('TripPoints', where: 'tripId = ?', whereArgs: [tripId]);
  }

  @override
  Future<void> saveTrip(Trip trip) async {
    final db = await _db.database;
    final iv = encrypt.IV.fromSecureRandom(16);
    await db.insert(
      'Trips',
      {
        'userId': trip.userId,
        'tripId': trip.id,
        'startedAt': trip.startedAt.millisecondsSinceEpoch,
        'endedAt': trip.endedAt.millisecondsSinceEpoch,
        'data': await _encrypt(jsonEncode(trip.toStorageJson()), iv),
        'iv': iv.base64,
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    _changes.add(trip.userId);
    await prune();
  }

  @override
  Future<void> deleteTrip(String userId, String tripId) async {
    final db = await _db.database;
    await db.delete('Trips',
        where: 'userId = ? AND tripId = ?', whereArgs: [userId, tripId]);
    _changes.add(userId);
  }

  @override
  Future<Trip?> latestTrip(String userId) async {
    final list = await tripsFor(userId, limit: 1);
    return list.isEmpty ? null : list.first;
  }

  /// Trips for [userId], newest first.
  Future<List<Trip>> tripsFor(String userId, {int? limit}) async {
    final db = await _db.database;
    final rows = await db.query('Trips',
        where: 'userId = ?',
        whereArgs: [userId],
        orderBy: 'startedAt DESC',
        limit: limit);
    return _decode(rows);
  }

  /// Everyone else's trips that ended at or after [since] (map trails).
  Future<List<Trip>> othersEndedSince(DateTime since) async {
    final db = await _db.database;
    final rows = await db.query('Trips',
        where: 'userId != ? AND endedAt >= ?',
        whereArgs: [selfTripUserId, since.millisecondsSinceEpoch]);
    return _decode(rows);
  }

  /// A trip a family member sent. Ignored if it's older than we keep.
  Future<void> saveReceived(Trip trip) async {
    if (DateTime.now().difference(trip.endedAt) > keepFor) return;
    await saveTrip(trip);
  }

  /// Removes everything about [userId] (contact removed).
  Future<void> deleteUser(String userId) async {
    final db = await _db.database;
    await db.delete('Trips', where: 'userId = ?', whereArgs: [userId]);
    _changes.add(userId);
  }

  /// Drops trips and points older than 28 days.
  Future<void> prune() async {
    final db = await _db.database;
    final cutoff =
        DateTime.now().subtract(keepFor).millisecondsSinceEpoch;
    await db.delete('Trips', where: 'endedAt < ?', whereArgs: [cutoff]);
    await db.delete('TripPoints', where: 'at < ?', whereArgs: [cutoff]);
  }

  Future<List<Trip>> _decode(List<Map<String, Object?>> rows) async {
    final out = <Trip>[];
    for (final r in rows) {
      final text = await _decrypt(r['data'] as String, r['iv'] as String);
      if (text == null) continue;
      try {
        final t = Trip.fromStorageJson(
            Map<String, dynamic>.from(jsonDecode(text) as Map));
        if (t != null) out.add(t);
      } catch (_) {}
    }
    return out;
  }
}
