import 'package:maplibre_gl/maplibre_gl.dart' as ml;

import 'package:grid_frontend/services/trips/trip_models.dart';

/// Orange drive trails drawn INSIDE the map (a native line layer, like the
/// pins), so they never drift while panning.
///
/// Plan ("Drive trails"): a family member's drive shows as an orange line
/// from its start point (a dot) to where the car stopped, for 15 minutes
/// after the drive ends. The live trail while a drive is in progress comes
/// with the driver live stream (not built yet).
class NativeDriveTrails {
  NativeDriveTrails(this._controller);

  final ml.MapLibreMapController _controller;

  static const sourceId = 'grid-drive-trails';
  static const lineLayerId = 'grid-drive-trail-line';
  static const startLayerId = 'grid-drive-trail-start';
  static const color = '#FF8A1F';

  /// How long a finished drive stays on the live map.
  static const showFor = Duration(minutes: 15);

  bool _installed = false;
  bool _busy = false;
  List<Trip>? _pending;
  DateTime Function() now = DateTime.now;

  /// The map wipes sources and layers when its style (re)loads. Call from
  /// onStyleLoadedCallback, then [show] again.
  void reset() => _installed = false;

  /// Draws [trips] that ended within the last 15 minutes. Calls made while
  /// one is running are merged.
  Future<void> show(List<Trip> trips) async {
    _pending = trips;
    if (_busy) return;
    _busy = true;
    try {
      while (_pending != null) {
        final next = _pending!;
        _pending = null;
        await _apply(geoJsonFor(next, now()));
      }
    } finally {
      _busy = false;
    }
  }

  Future<void> _apply(Map<String, dynamic> data) async {
    try {
      if (_installed) {
        await _controller.setGeoJsonSource(sourceId, data);
        return;
      }
      await _controller.addGeoJsonSource(sourceId, data);
      // Under the contact pins, so a pin is never hidden by its trail.
      final pins = _controller.symbolManager?.layerIds;
      final below = (pins == null || pins.isEmpty) ? null : pins.first;
      await _controller.addLineLayer(
        sourceId,
        lineLayerId,
        const ml.LineLayerProperties(
          lineColor: color,
          lineWidth: 4.0,
          lineOpacity: 0.9,
          lineCap: 'round',
          lineJoin: 'round',
        ),
        belowLayerId: below,
        filter: ['==', '\$type', 'LineString'],
      );
      await _controller.addCircleLayer(
        sourceId,
        startLayerId,
        const ml.CircleLayerProperties(
          circleColor: color,
          circleRadius: 5.0,
          circleStrokeColor: '#FFFFFF',
          circleStrokeWidth: 2.0,
        ),
        belowLayerId: below,
        filter: ['==', '\$type', 'Point'],
      );
      _installed = true;
    } catch (e) {
      // Style not ready or reloading; the next refresh tries again.
      _installed = false;
      print('[Trail] could not draw drive trails: $e');
    }
  }

  /// GeoJSON for the trails to show at [now]: one line per recent trip and
  /// a dot at its start. Pure, so it's unit-tested.
  static Map<String, dynamic> geoJsonFor(List<Trip> trips, DateTime now) {
    final features = <Map<String, dynamic>>[];
    for (final t in trips) {
      final age = now.difference(t.endedAt);
      if (age > showFor || age < const Duration(minutes: -5)) continue;
      if (t.path.length < 2) continue;
      features.add({
        'type': 'Feature',
        'id': '${t.userId}|${t.id}',
        'properties': {'user': t.userId, 'trip': t.id},
        'geometry': {
          'type': 'LineString',
          // GeoJSON order is [lng, lat].
          'coordinates': [
            for (final p in t.path) [p.lng, p.lat]
          ],
        },
      });
      features.add({
        'type': 'Feature',
        'id': '${t.userId}|${t.id}|start',
        'properties': {'user': t.userId, 'trip': t.id},
        'geometry': {
          'type': 'Point',
          'coordinates': [t.start.lng, t.start.lat],
        },
      });
    }
    return {'type': 'FeatureCollection', 'features': features};
  }
}
