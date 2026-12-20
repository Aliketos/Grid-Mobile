import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:intl/intl.dart';
import 'package:maplibre_gl/maplibre_gl.dart' as ml;

import 'package:grid_frontend/l10n/l10n.dart';
import 'package:grid_frontend/repositories/trip_repository.dart';
import 'package:grid_frontend/screens/map/grid_map_style.dart';
import 'package:grid_frontend/screens/map/native_drive_trails.dart';
import 'package:grid_frontend/services/database_service.dart';
import 'package:grid_frontend/services/local_geocoder.dart';
import 'package:grid_frontend/services/trips/trip_math.dart';
import 'package:grid_frontend/services/trips/trip_models.dart';
import 'package:grid_frontend/services/units_controller.dart';
import 'package:grid_frontend/styles/grid_colors.dart';
import 'package:grid_frontend/styles/tokens.dart';
import 'package:grid_frontend/widgets/grid/grid_sheet.dart';

/// Driving report for one person (plan: "History" > Driving report):
/// weeks Monday to Sunday, newest first, labeled This week, Last week,
/// then date ranges. Each week shows Drives, Total mi and Top speed, then
/// its drives; tapping a drive shows its orange path on a map.
///
/// Built from the trips on this phone (28 days): your own recorded trips,
/// or the trips a family member's phone sent.
class DrivingReportModal extends StatefulWidget {
  const DrivingReportModal({
    super.key,
    required this.userId,
    required this.userName,
  });

  /// Matrix user id, or [selfTripUserId] for this phone's own drives.
  final String userId;
  final String userName;

  static Future<void> show(BuildContext context,
      {required String userId, required String userName}) {
    return showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (ctx) => ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.of(ctx).size.height * 0.85,
        ),
        child: DrivingReportModal(userId: userId, userName: userName),
      ),
    );
  }

  @override
  State<DrivingReportModal> createState() => _DrivingReportModalState();
}

class _DrivingReportModalState extends State<DrivingReportModal> {
  List<Trip>? _trips;
  StreamSubscription<String>? _changes;

  @override
  void initState() {
    super.initState();
    _load();
    _changes = TripRepository.changes.listen((user) {
      if (user == widget.userId) _load();
    });
  }

  @override
  void dispose() {
    _changes?.cancel();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final trips =
          await TripRepository(DatabaseService()).tripsFor(widget.userId);
      if (mounted) setState(() => _trips = trips);
    } catch (e) {
      if (mounted) setState(() => _trips = const []);
    }
  }

  @override
  Widget build(BuildContext context) {
    final trips = _trips;
    return GridSheetContainer(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          GridSheetHeader(
            title: context.l10n.drivesTitle,
            subtitle: widget.userName,
            onClose: () => Navigator.of(context).pop(),
          ),
          Flexible(
            child: trips == null
                ? const Padding(
                    padding: EdgeInsets.all(32),
                    child: Center(child: CircularProgressIndicator()),
                  )
                : _buildWeeks(trips),
          ),
        ],
      ),
    );
  }

  Widget _buildWeeks(List<Trip> trips) {
    final now = DateTime.now();
    final weeks = TripWeek.group(trips, now);
    return ListView(
      shrinkWrap: true,
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 24),
      children: [
        for (final w in weeks) _WeekCard(week: w, now: now),
        if (trips.isEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text(
              context.l10n.drivesEmpty,
              textAlign: TextAlign.center,
              style: _body(context, color: context.gridColors.text3),
            ),
          ),
      ],
    );
  }
}

class _WeekCard extends StatelessWidget {
  const _WeekCard({required this.week, required this.now});

  final TripWeek week;
  final DateTime now;

  @override
  Widget build(BuildContext context) {
    final colors = context.gridColors;
    final units = UnitsController.instance.speedUnit;
    final top = week.topSpeedMps;
    return Container(
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: colors.surface,
        borderRadius: BorderRadius.circular(GridTokens.rLg),
        border: Border.all(color: colors.hairline),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(weekLabel(context, week.start, now),
              style: _title(context)),
          const SizedBox(height: 10),
          Row(
            children: [
              _Stat(
                  label: context.l10n.drivesStatDrives,
                  value: '${week.drives}'),
              _Stat(
                label: units == SpeedUnit.mph
                    ? context.l10n.drivesStatTotalMi
                    : context.l10n.drivesStatTotalKm,
                value: distanceNumber(week.totalMeters, units),
              ),
              _Stat(
                label: context.l10n.drivesStatTopSpeed,
                value: top == null ? '–' : (formatSpeed(top, units) ?? '–'),
              ),
            ],
          ),
          if (week.trips.isEmpty) ...[
            const SizedBox(height: 10),
            Text(context.l10n.drivesNoneThisWeek,
                style: _body(context, color: colors.text3)),
          ],
          for (final t in week.trips) _TripRow(trip: t),
        ],
      ),
    );
  }

  /// "This week", "Last week", or "Dec 7 – 13" / "Nov 30 – Dec 6".
  static String weekLabel(BuildContext context, DateTime start, DateTime now) {
    final thisWeek = TripMath.weekStart(now);
    if (start == thisWeek) return context.l10n.drivesThisWeek;
    if (start == DateTime(thisWeek.year, thisWeek.month, thisWeek.day - 7)) {
      return context.l10n.drivesLastWeek;
    }
    final end = DateTime(start.year, start.month, start.day + 6);
    final locale = Localizations.localeOf(context).toLanguageTag();
    final first = DateFormat.MMMd(locale).format(start);
    final last = end.month == start.month
        ? DateFormat.d(locale).format(end)
        : DateFormat.MMMd(locale).format(end);
    return context.l10n.drivesWeekRange(first, last);
  }
}

class _Stat extends StatelessWidget {
  const _Stat({required this.label, required this.value});
  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    return Expanded(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(value,
              style: GoogleFonts.getFont('Geist',
                  fontSize: 20,
                  fontWeight: FontWeight.w600,
                  color: context.gridColors.text)),
          Text(label, style: _body(context, color: context.gridColors.text3)),
        ],
      ),
    );
  }
}

class _TripRow extends StatelessWidget {
  const _TripRow({required this.trip});
  final Trip trip;

  @override
  Widget build(BuildContext context) {
    final colors = context.gridColors;
    final units = UnitsController.instance.speedUnit;
    final locale = Localizations.localeOf(context).toLanguageTag();
    final when = DateFormat.MMMEd(locale).add_jm().format(trip.startedAt.toLocal());
    final top = trip.topSpeedMps == null
        ? null
        : formatSpeed(trip.topSpeedMps, units);
    final details = [
      distanceText(context, trip.distanceMeters, units),
      durationText(context, trip.duration),
      if (top != null) context.l10n.drivesTopSpeedShort(top),
    ].join(' · ');
    return InkWell(
      onTap: () => _TripMapSheet.show(context, trip),
      borderRadius: BorderRadius.circular(GridTokens.rMd),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 10),
        child: Row(
          children: [
            Icon(Icons.directions_car_rounded,
                size: 18, color: Color(0xFFFF8A1F)),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  FutureBuilder<String>(
                    future: fromTo(context, trip),
                    builder: (c, snap) => Text(
                      snap.data ?? when,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: _body(context, color: colors.text),
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text('$when · $details',
                      style: _small(context, color: colors.text3)),
                ],
              ),
            ),
            Icon(Icons.chevron_right_rounded, size: 18, color: colors.text4),
          ],
        ),
      ),
    );
  }
}

/// A drive's orange path on a map, with a dot at the start.
class _TripMapSheet extends StatefulWidget {
  const _TripMapSheet({required this.trip});
  final Trip trip;

  static Future<void> show(BuildContext context, Trip trip) {
    return showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (ctx) => SizedBox(
        height: MediaQuery.of(ctx).size.height * 0.75,
        child: _TripMapSheet(trip: trip),
      ),
    );
  }

  @override
  State<_TripMapSheet> createState() => _TripMapSheetState();
}

class _TripMapSheetState extends State<_TripMapSheet> {
  ml.MapLibreMapController? _controller;

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final trip = widget.trip;
    final units = UnitsController.instance.speedUnit;
    // The camera is set once, from the path's bounds, at creation: no
    // camera moves later (see maplibre_camera_facade.dart for why).
    final camera = cameraFor(trip, MediaQuery.of(context).size.width);
    return GridSheetContainer(
      child: Column(
        children: [
          GridSheetHeader(
            title: [
              distanceText(context, trip.distanceMeters, units),
              durationText(context, trip.duration),
            ].join(' · '),
            subtitle: DateFormat.MMMEd(
                    Localizations.localeOf(context).toLanguageTag())
                .add_jm()
                .format(trip.startedAt.toLocal()),
            onClose: () => Navigator.of(context).pop(),
          ),
          Expanded(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
              child: ClipRRect(
                borderRadius: BorderRadius.circular(GridTokens.rLg),
                child: ml.MapLibreMap(
                  styleString: buildGridMapStyle(dark: dark),
                  initialCameraPosition: camera,
                  myLocationEnabled: false,
                  rotateGesturesEnabled: false,
                  tiltGesturesEnabled: false,
                  minMaxZoomPreference: const ml.MinMaxZoomPreference(2, 17),
                  attributionButtonPosition:
                      ml.AttributionButtonPosition.bottomLeft,
                  onMapCreated: (c) => _controller = c,
                  onStyleLoadedCallback: _drawPath,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _drawPath() async {
    final c = _controller;
    if (c == null || !mounted) return;
    // Same look as the live trail; shown regardless of age here.
    final trip = widget.trip;
    final shown = Trip(
      id: trip.id,
      userId: trip.userId,
      startedAt: trip.startedAt,
      endedAt: DateTime.now(),
      distanceMeters: trip.distanceMeters,
      topSpeedMps: trip.topSpeedMps,
      path: trip.path,
    );
    await NativeDriveTrails(c).show([shown]);
  }

  /// Center and zoom that fit the whole path.
  static ml.CameraPosition cameraFor(Trip trip, double widthPx) {
    var minLat = 90.0, maxLat = -90.0, minLng = 180.0, maxLng = -180.0;
    for (final p in trip.path) {
      minLat = math.min(minLat, p.lat);
      maxLat = math.max(maxLat, p.lat);
      minLng = math.min(minLng, p.lng);
      maxLng = math.max(maxLng, p.lng);
    }
    final center = ml.LatLng((minLat + maxLat) / 2, (minLng + maxLng) / 2);
    // Meters the path spans, plus margin; fit into ~80% of the width.
    final spanM = math.max(
      haversineMeters(minLat, minLng, maxLat, minLng),
      haversineMeters(minLat, minLng, minLat, maxLng),
    );
    final metersPerPx = math.max(spanM * 1.4, 300) / math.max(widthPx * 0.8, 1);
    final cosLat = math.cos(center.latitude * math.pi / 180).abs();
    // Web-mercator: 156543 m/px at zoom 0 on the equator.
    final zoom = math.log(156543.03 * cosLat / metersPerPx) / math.ln2;
    return ml.CameraPosition(target: center, zoom: zoom.clamp(3.0, 16.0));
  }
}

// ── Formatting ──────────────────────────────────────────────────────────

/// Distance number only, in miles (mph users) or km.
String distanceNumber(double meters, SpeedUnit units) {
  final value =
      units == SpeedUnit.mph ? meters / 1609.344 : meters / 1000.0;
  return NumberFormat(value < 10 ? '0.0' : '0').format(value);
}

String distanceText(BuildContext context, double meters, SpeedUnit units) {
  final n = distanceNumber(meters, units);
  return units == SpeedUnit.mph
      ? context.l10n.drivesMiles(n)
      : context.l10n.drivesKilometers(n);
}

String durationText(BuildContext context, Duration d) {
  final mins = math.max(1, (d.inSeconds / 60).round());
  if (mins < 60) return context.l10n.drivesMinutes(mins);
  return context.l10n.drivesHoursMinutes(mins ~/ 60, mins % 60);
}

/// "Springfield → Shelbyville" from the offline place list.
Future<String> fromTo(BuildContext context, Trip trip) async {
  final unknown = context.l10n.drivesUnknownPlace;
  final l10n = context.l10n;
  final from = await LocalGeocoder.instance.lookup(trip.start.lat, trip.start.lng);
  final to = await LocalGeocoder.instance.lookup(trip.end.lat, trip.end.lng);
  return l10n.drivesFromTo(from ?? unknown, to ?? unknown);
}

TextStyle _title(BuildContext context) => GoogleFonts.getFont('Geist',
    fontSize: 15, fontWeight: FontWeight.w600, color: context.gridColors.text);

TextStyle _body(BuildContext context, {required Color color}) =>
    GoogleFonts.getFont('Geist',
        fontSize: 13, fontWeight: FontWeight.w500, color: color);

TextStyle _small(BuildContext context, {required Color color}) =>
    GoogleFonts.getFont('Geist',
        fontSize: 11.5, fontWeight: FontWeight.w500, color: color);
