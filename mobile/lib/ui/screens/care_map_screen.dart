import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:geolocator/geolocator.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../core/theme.dart';
import '../../data/api_client.dart' show friendlyError, haversineMeters;
import '../../data/models.dart';
import '../../state/providers.dart';
import '../widgets/common.dart';
import '../widgets/map_gesture_layer.dart';
import '../widgets/map_tile_image.dart';
import 'video_call_screen.dart';

/// Nearby Emergency Hospitals, TomTom Live Traffic ETA & Telemedicine Routing.
class CareMapScreen extends ConsumerStatefulWidget {
  const CareMapScreen({super.key});

  @override
  ConsumerState<CareMapScreen> createState() => _CareMapScreenState();
}

class _CareMapScreenState extends ConsumerState<CareMapScreen> {
  static const double _defaultLat = 12.9716;
  static const double _defaultLon = 77.5946;

  double _lat = _defaultLat;
  double _lon = _defaultLon;
  double _mapCenterLat = _defaultLat;
  double _mapCenterLon = _defaultLon;
  bool _mapWasMoved = false;
  bool _usingFallbackGps = false;

  int _radius = 7000;
  bool _loadingFacilities = true;
  String? _error;
  List<CareFacility> _facilities = const [];

  CareFacility? _selected;
  EmergencyRouteInfo? _route;
  bool _loadingRoute = false;
  String _travelMode = 'driving';
  int _mapZoom = 13;
  String? _weatherTileUrl;
  String _weatherSource = '';

  /// Bumped whenever the selected facility / route changes so an open details
  /// sheet rebuilds with the live ETA.
  final ValueNotifier<int> _detailsTick = ValueNotifier<int>(0);

  @override
  void dispose() {
    _detailsTick.dispose();
    super.dispose();
  }

  @override
  void initState() {
    super.initState();
    _initLocationAndLoad();
  }

  Future<void> _initLocationAndLoad() async {
    if (!mounted) return;
    setState(() {
      _loadingFacilities = true;
      _error = null;
    });
    try {
      final last = await Geolocator.getLastKnownPosition();
      if (last != null) {
        _lat = last.latitude;
        _lon = last.longitude;
        if (!_mapWasMoved) {
          _mapCenterLat = _lat;
          _mapCenterLon = _lon;
        }
        _usingFallbackGps = false;
      } else {
        _usingFallbackGps = true;
      }
    } catch (_) {
      _usingFallbackGps = true;
    }
    if (!mounted) return;
    unawaited(_loadWeatherLayer());
    unawaited(_refineLocation());
    await _loadFacilities();
  }

  Future<void> _refineLocation() async {
    try {
      var permission = await Geolocator.checkPermission();
      if (permission == LocationPermission.denied)
        permission = await Geolocator.requestPermission();
      if (permission == LocationPermission.denied ||
          permission == LocationPermission.deniedForever) return;
      final position = await Geolocator.getCurrentPosition(
        locationSettings: const LocationSettings(
            accuracy: LocationAccuracy.high, timeLimit: Duration(seconds: 3)),
      );
      if (!mounted ||
          Geolocator.distanceBetween(
                  _lat, _lon, position.latitude, position.longitude) <
              150) return;
      setState(() {
        _lat = position.latitude;
        _lon = position.longitude;
        if (!_mapWasMoved) {
          _mapCenterLat = _lat;
          _mapCenterLon = _lon;
        }
        _usingFallbackGps = false;
      });
      unawaited(_loadWeatherLayer());
      unawaited(_loadFacilities());
    } catch (_) {
      // Cached or default coordinates keep the map usable when GPS is slow.
    }
  }

  Future<void> _loadFacilities() async {
    if (!mounted) return;
    setState(() {
      _loadingFacilities = true;
      _error = null;
    });
    final api = ref.read(apiProvider);
    List<CareFacility> list = const [];
    Object? failure;
    try {
      list = await api.nearbyFacilities(_lat, _lon, radius: _radius);
    } catch (e) {
      failure = e;
    }
    if (list.isEmpty) {
      // Backend unavailable or empty: ask OpenStreetMap straight from the phone.
      try {
        list = await api.nearbyFacilitiesDirect(_lat, _lon, radius: _radius);
        failure = null;
      } catch (e) {
        failure ??= e;
      }
    }
    if (!mounted) return;
    if (list.isEmpty && failure != null) {
      setState(() {
        _error = friendlyError(failure!);
        _loadingFacilities = false;
      });
      return;
    }
    setState(() {
      _facilities = list;
      _loadingFacilities = false;
    });
    if (list.isNotEmpty) {
      final keep = _selected != null
          ? list.where((f) => f.id == _selected!.id).firstOrNull
          : null;
      await _selectFacility(keep ?? list.first);
    } else {
      setState(() {
        _selected = null;
        _route = null;
      });
    }
  }

  /// Selects a facility and loads its route. When [showDetails] is true (user
  /// tapped a map dot or list row) the full details sheet opens immediately.
  Future<void> _selectFacility(CareFacility facility,
      {bool showDetails = false}) async {
    setState(() {
      _selected = facility;
      _route = null;
      _loadingRoute = true;
    });
    _detailsTick.value++;
    if (showDetails) _showFacilityDetails(facility);
    try {
      final route = await ref.read(apiProvider).emergencyRoute(
            originLat: _lat,
            originLon: _lon,
            destLat: facility.lat,
            destLon: facility.lon,
          );
      if (!mounted || _selected?.id != facility.id) return;
      setState(() {
        _route = route;
        _loadingRoute = false;
      });
    } catch (_) {
      if (!mounted || _selected?.id != facility.id) return;
      // Offline / server error: show a straight-line estimate instead of nothing.
      final straight = haversineMeters(_lat, _lon, facility.lat, facility.lon);
      final road = (straight * 1.3).round();
      setState(() {
        _route = EmergencyRouteInfo(
          source: 'estimated',
          distanceMeters: road,
          travelTimeSeconds: math.max(60, road ~/ 10),
          points: [
            (lat: _lat, lon: _lon),
            (lat: facility.lat, lon: facility.lon),
          ],
        );
        _loadingRoute = false;
      });
    }
    _detailsTick.value++;
  }

  /// Bottom sheet with every detail we have for the tapped facility.
  void _showFacilityDetails(CareFacility facility) {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: Palette.bg,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      builder: (sheetContext) => DraggableScrollableSheet(
        expand: false,
        initialChildSize: 0.72,
        minChildSize: 0.4,
        maxChildSize: 0.95,
        builder: (_, controller) => ValueListenableBuilder<int>(
          valueListenable: _detailsTick,
          builder: (_, __, ___) {
            final f = _selected ?? facility;
            return ListView(
              controller: controller,
              padding: const EdgeInsets.fromLTRB(16, 10, 16, 24),
              children: [
                Center(
                  child: Container(
                    width: 42,
                    height: 4,
                    margin: const EdgeInsets.only(bottom: 12),
                    decoration: BoxDecoration(
                      color: Palette.outline,
                      borderRadius: BorderRadius.circular(99),
                    ),
                  ),
                ),
                _buildSelectedRouteCard(f),
                const SizedBox(height: 12),
                _buildFacilityInfoCard(f),
              ],
            );
          },
        ),
      ),
    );
  }

  Widget _buildFacilityInfoCard(CareFacility f) {
    Widget row(IconData icon, String label, String value, {Color? color}) {
      if (value.trim().isEmpty) return const SizedBox.shrink();
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 6),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(icon, size: 18, color: color ?? Palette.teal),
            const SizedBox(width: 10),
            SizedBox(
              width: 82,
              child: Text(label,
                  style: const TextStyle(
                      color: Palette.textDim,
                      fontSize: 12,
                      fontWeight: FontWeight.w700)),
            ),
            Expanded(
              child: Text(value,
                  style: const TextStyle(
                      color: Palette.text,
                      fontSize: 13.5,
                      fontWeight: FontWeight.w600)),
            ),
          ],
        ),
      );
    }

    final typeLabel = f.type.isEmpty
        ? 'Hospital'
        : f.type[0].toUpperCase() + f.type.substring(1);
    final km = f.distanceMeters != null
        ? '${(f.distanceMeters! / 1000).toStringAsFixed(1)} km straight-line'
        : '';
    return GlassCard(
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 10),
      color: Palette.surface,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Padding(
            padding: EdgeInsets.only(top: 4, bottom: 4),
            child: Text('FACILITY DETAILS',
                style: TextStyle(
                    color: Palette.teal,
                    fontSize: 11,
                    fontWeight: FontWeight.w800,
                    letterSpacing: 0.8)),
          ),
          row(Icons.local_hospital_rounded, 'Type', typeLabel),
          row(Icons.emergency_rounded, 'Emergency',
              f.emergency ? 'ER / trauma care available' : 'Not listed as ER',
              color: f.emergency ? Palette.red : Palette.textDim),
          row(Icons.schedule_rounded, 'Hours',
              f.open24x7 ? 'Open 24 × 7' : 'Hours not listed'),
          row(Icons.place_rounded, 'Address',
              f.address.isNotEmpty ? f.address : 'Address not listed'),
          row(Icons.call_rounded, 'Phone',
              f.phone.isNotEmpty ? f.phone : 'No number listed (use 108)',
              color: Palette.green),
          row(Icons.straighten_rounded, 'Distance', km),
          row(Icons.my_location_rounded, 'Coordinates',
              '${f.lat.toStringAsFixed(5)}, ${f.lon.toStringAsFixed(5)}'),
          row(Icons.storage_rounded, 'Data source',
              f.source.isEmpty ? '' : f.source.toUpperCase(),
              color: Palette.blue),
        ],
      ),
    );
  }

  Future<void> _loadWeatherLayer() async {
    try {
      final result =
          await ref.read(apiProvider).weatherRadar(lat: _lat, lon: _lon);
      if (!mounted) return;
      setState(() {
        _weatherTileUrl = result['tileUrl']?.toString();
        final source = result['source']?.toString() ?? '';
        _weatherSource = source.toLowerCase().contains('openweather')
            ? 'OpenWeatherMap radar'
            : source;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _weatherTileUrl = null;
        _weatherSource = '';
      });
    }
  }

  double _worldX(double lon) => (lon + 180) / 360 * (1 << _mapZoom) * 256;

  double _worldY(double lat) {
    final radians = lat * math.pi / 180;
    return (1 - math.log(math.tan(radians) + 1 / math.cos(radians)) / math.pi) /
        2 *
        (1 << _mapZoom) *
        256;
  }

  Offset _mapOffset(double lat, double lon, double centerX, double centerY) =>
      Offset(centerX + _worldX(lon) - _worldX(_mapCenterLon),
          centerY + _worldY(lat) - _worldY(_mapCenterLat));

  void _changeMapZoom(int delta) {
    setState(() => _mapZoom = (_mapZoom + delta).clamp(4, 19));
  }

  void _panMap(Offset delta) {
    if (delta.distance < 0.5) return;
    final worldSize = (1 << _mapZoom) * 256.0;
    final worldX = _worldX(_mapCenterLon) - delta.dx;
    final worldY = (_worldY(_mapCenterLat) - delta.dy).clamp(0.0, worldSize);
    final longitude = worldX / worldSize * 360 - 180;
    final n = math.pi * (1 - 2 * worldY / worldSize);
    final latitude =
        math.atan((math.exp(n) - math.exp(-n)) / 2) * 180 / math.pi;
    setState(() {
      _mapCenterLat = latitude;
      _mapCenterLon = longitude;
      _mapWasMoved = true;
    });
  }

  Widget _buildGeographicMap() {
    const height = 250.0;
    return SizedBox(
      height: height,
      width: double.infinity,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final width = constraints.maxWidth;
          final centerX = width / 2;
          final centerY = height / 2;
          final worldX = _worldX(_mapCenterLon);
          final worldY = _worldY(_mapCenterLat);
          final centerTileX = (worldX / 256).floor();
          final centerTileY = (worldY / 256).floor();
          final fracX = worldX - centerTileX * 256;
          final fracY = worldY - centerTileY * 256;
          final n = 1 << _mapZoom;
          final horizontalTileRadius = (width / 512).ceil();
          final verticalTileRadius = (height / 512).ceil();
          final tiles = <Widget>[];

          for (var dx = -horizontalTileRadius;
              dx <= horizontalTileRadius;
              dx++) {
            for (var dy = -verticalTileRadius; dy <= verticalTileRadius; dy++) {
              final x = (centerTileX + dx) % n;
              final y = centerTileY + dy;
              if (y < 0 || y >= n) continue;
              final left = centerX + dx * 256 - fracX;
              final top = centerY + dy * 256 - fracY;
              final weatherUrl = _weatherTileUrl
                  ?.replaceAll('{z}', '$_mapZoom')
                  .replaceAll('{x}', '$x')
                  .replaceAll('{y}', '$y');
              tiles.add(Positioned(
                left: left,
                top: top,
                width: 256,
                height: 256,
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    MapTileImage(zoom: _mapZoom, x: x, y: y),
                    if (weatherUrl != null)
                      Opacity(
                        opacity: 0.48,
                        child: Image.network(weatherUrl,
                            fit: BoxFit.cover,
                            errorBuilder: (_, __, ___) =>
                                const SizedBox.shrink()),
                      ),
                  ],
                ),
              ));
            }
          }

          final routePoints =
              (_route?.points ?? const <({double lat, double lon})>[])
                  .map((p) => _mapOffset(p.lat, p.lon, centerX, centerY))
                  .toList();
          final userPoint = _mapOffset(_lat, _lon, centerX, centerY);
          return ClipRRect(
            borderRadius: BorderRadius.circular(14),
            child: MapGestureLayer(
              onPan: _panMap,
              onZoom: _changeMapZoom,
              child: Stack(
                clipBehavior: Clip.hardEdge,
                children: [
                  const Positioned.fill(
                      child: ColoredBox(color: Color(0xFFE8EDF0))),
                  ...tiles,
                  if (routePoints.length > 1)
                    Positioned.fill(
                        child: CustomPaint(
                            painter: _GeographicRoutePainter(routePoints))),
                  ...([
                    ..._facilities.where((f) => f.id != _selected?.id),
                    ..._facilities.where((f) => f.id == _selected?.id),
                  ]).map((facility) {
                    final point = _mapOffset(
                        facility.lat, facility.lon, centerX, centerY);
                    if (point.dx < -22 ||
                        point.dy < -30 ||
                        point.dx > width + 22 ||
                        point.dy > height + 22) {
                      return const SizedBox.shrink();
                    }
                    final isSel = facility.id == _selected?.id;
                    final dot = isSel ? 20.0 : 15.0;
                    return Positioned(
                      left: point.dx - 22,
                      top: point.dy - 22,
                      width: 44,
                      height: 44,
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: () =>
                            _selectFacility(facility, showDetails: true),
                        child: Center(
                          child: Container(
                            width: dot,
                            height: dot,
                            decoration: BoxDecoration(
                              color: isSel
                                  ? Palette.amber
                                  : (facility.emergency
                                      ? Palette.red
                                      : Palette.teal),
                              shape: BoxShape.circle,
                              border: Border.all(color: Colors.white, width: 2),
                              boxShadow: const [
                                BoxShadow(color: Colors.black38, blurRadius: 4),
                              ],
                            ),
                          ),
                        ),
                      ),
                    );
                  }),
                  Positioned(
                    left: userPoint.dx - 8,
                    top: userPoint.dy - 8,
                    child: Container(
                      width: 16,
                      height: 16,
                      decoration: BoxDecoration(
                          color: Palette.blue,
                          shape: BoxShape.circle,
                          border: Border.all(color: Colors.white, width: 2),
                          boxShadow: const [
                            BoxShadow(color: Colors.black26, blurRadius: 5)
                          ]),
                    ),
                  ),
                  Positioned(
                    right: 8,
                    top: 8,
                    child: Column(
                      children: [
                        _MapControl(
                            icon: Icons.add_rounded,
                            onTap: () => _changeMapZoom(1)),
                        const SizedBox(height: 5),
                        _MapControl(
                            icon: Icons.remove_rounded,
                            onTap: () => _changeMapZoom(-1)),
                      ],
                    ),
                  ),
                  Positioned(
                    left: 8,
                    right: 8,
                    bottom: 7,
                    child: Align(
                      alignment: Alignment.bottomLeft,
                      child: Tooltip(
                        message:
                            'Map: OpenStreetMap contributors. TomTom is the keyed fallback.',
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 7, vertical: 4),
                          decoration: BoxDecoration(
                              color: Colors.white.withValues(alpha: 0.88),
                              borderRadius: BorderRadius.circular(6)),
                          child: Text(
                            _weatherTileUrl != null
                                ? '${_weatherSource.isEmpty ? 'Weather radar' : _weatherSource} • © OpenStreetMap contributors • TomTom backup'
                                : '© OpenStreetMap contributors • TomTom backup',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                                color: Colors.black87,
                                fontSize: 9,
                                fontWeight: FontWeight.w700),
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  Future<void> _openNavigation(CareFacility f) async {
    final uri = Uri.parse(
      'https://www.google.com/maps/dir/?api=1&destination=${f.lat},${f.lon}&travelmode=driving',
    );
    if (!await launchUrl(uri, mode: LaunchMode.externalApplication)) {
      if (mounted)
        showSnack(context, 'Could not launch turn-by-turn navigation.',
            error: true);
    }
  }

  Future<void> _callHospital(String phone) async {
    final cleaned = phone.trim();
    if (cleaned.isEmpty) {
      showSnack(context, 'No direct phone listed; dialing emergency 108.',
          error: false);
    }
    final uri = Uri.parse('tel:${cleaned.isEmpty ? '108' : cleaned}');
    if (!await launchUrl(uri)) {
      if (mounted)
        showSnack(context, 'Could not open phone dialer.', error: true);
    }
  }

  void _openTelemedicine(CareFacility f) {
    final slug = f.id.replaceAll(RegExp(r'[^a-zA-Z0-9_-]'), '');
    final channelId =
        'consult-${slug.isEmpty ? 'er' : (slug.length > 16 ? slug.substring(0, 16) : slug)}';
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => VideoCallScreen(
          channelId: channelId,
          title: f.name,
        ),
      ),
    );
  }

  void _handleRadarTap(Offset localPos, Size size) {
    if (_facilities.isEmpty) return;
    final maxDist = _computeMaxRadiusMeters();
    CareFacility? hit;
    double bestDist = 28.0;
    for (final f in _facilities) {
      final pt = _projectPoint(
        lat: f.lat,
        lon: f.lon,
        originLat: _lat,
        originLon: _lon,
        maxDistMeters: maxDist,
        size: size,
      );
      final d = (pt - localPos).distance;
      if (d < bestDist) {
        bestDist = d;
        hit = f;
      }
    }
    if (hit != null) {
      _selectFacility(hit);
    }
  }

  double _computeMaxRadiusMeters() {
    double maxD = _radius.toDouble();
    for (final f in _facilities) {
      final d = (f.distanceMeters ?? 0).toDouble();
      if (d > maxD) maxD = d;
    }
    return maxD * 1.12;
  }

  @override
  Widget build(BuildContext context) {
    final canPop = Navigator.of(context).canPop();

    return Scaffold(
      appBar: canPop
          ? AppBar(
              leading: IconButton(
                icon: const Icon(Icons.arrow_back_rounded, color: Palette.text),
                onPressed: () => Navigator.of(context).maybePop(),
              ),
              title: const Text('🗺️ Emergency Route & TomTom Traffic'),
              actions: [
                IconButton(
                  tooltip: 'Refresh GPS & Hospitals',
                  onPressed: _loadingFacilities ? null : _initLocationAndLoad,
                  icon: const Icon(Icons.my_location_rounded,
                      color: Palette.teal),
                ),
                const SizedBox(width: 6),
              ],
            )
          : null,
      body: RefreshIndicator(
        color: Palette.teal,
        onRefresh: _initLocationAndLoad,
        child: ListView(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 100),
          children: [
            if (!canPop) ...[
              Row(
                children: [
                  Container(
                    width: 44,
                    height: 44,
                    decoration: BoxDecoration(
                      color: Palette.redLight,
                      borderRadius: BorderRadius.circular(13),
                    ),
                    alignment: Alignment.center,
                    child: const Text('🗺️', style: TextStyle(fontSize: 22)),
                  ),
                  const SizedBox(width: 12),
                  const Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'Emergency Route',
                          style: TextStyle(
                            color: Palette.text,
                            fontSize: 22,
                            fontWeight: FontWeight.w900,
                          ),
                        ),
                        Text(
                          'TomTom Live Traffic ETA & Hospital Routing',
                          style:
                              TextStyle(color: Palette.textDim, fontSize: 12.5),
                        ),
                      ],
                    ),
                  ),
                  IconButton(
                    tooltip: 'Refresh GPS & Hospitals',
                    onPressed: _loadingFacilities ? null : _initLocationAndLoad,
                    icon: const Icon(Icons.my_location_rounded,
                        color: Palette.teal),
                  ),
                ],
              ),
              const SizedBox(height: 14),
            ],
            // ── Travel Mode Switcher (Vertical Wrap — Zero Horizontal Scroll) ──
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final m in const [
                  (id: 'driving', label: '🚗 Driving'),
                  (id: 'biking', label: '🚲 Two-Wheeler'),
                  (id: 'walking', label: '🚶 Walking'),
                ])
                  ChoiceChip(
                    selected: _travelMode == m.id,
                    showCheckmark: false,
                    selectedColor: Palette.redLight,
                    backgroundColor: Palette.surface,
                    side: BorderSide(
                      color:
                          _travelMode == m.id ? Palette.red : Palette.outline,
                    ),
                    label: Text(
                      m.label,
                      style: TextStyle(
                        color: _travelMode == m.id ? Palette.red : Palette.text,
                        fontWeight: FontWeight.w800,
                        fontSize: 12.5,
                      ),
                    ),
                    onSelected: (_) {
                      setState(() => _travelMode = m.id);
                      if (_selected != null) _selectFacility(_selected!);
                    },
                  ),
              ],
            ),
            const SizedBox(height: 10),
            // ── Location & Radius Selector (Wrap — Never Overflows) ──
            Wrap(
              spacing: 8,
              runSpacing: 8,
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                  decoration: BoxDecoration(
                    color: Palette.teal.withValues(alpha: 0.12),
                    borderRadius: BorderRadius.circular(999),
                    border:
                        Border.all(color: Palette.teal.withValues(alpha: 0.35)),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        _usingFallbackGps
                            ? Icons.location_searching_rounded
                            : Icons.gps_fixed_rounded,
                        color: Palette.teal,
                        size: 14,
                      ),
                      const SizedBox(width: 6),
                      Text(
                        '${_lat.toStringAsFixed(4)}, ${_lon.toStringAsFixed(4)}',
                        style: const TextStyle(
                          color: Palette.teal,
                          fontSize: 12,
                          fontWeight: FontWeight.w700,
                          fontFeatures: kTabular,
                        ),
                      ),
                    ],
                  ),
                ),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    for (final r in const [
                      (label: '3 km', meters: 3000),
                      (label: '7 km', meters: 7000),
                      (label: '15 km', meters: 15000),
                    ])
                      ChoiceChip(
                        showCheckmark: false,
                        label: Text(
                          r.label,
                          style: TextStyle(
                            color: _radius == r.meters
                                ? Palette.teal
                                : Palette.textDim,
                            fontSize: 12,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        selected: _radius == r.meters,
                        selectedColor: Palette.teal.withValues(alpha: 0.16),
                        backgroundColor: Palette.surface,
                        side: BorderSide(
                          color: _radius == r.meters
                              ? Palette.teal
                              : Palette.outline,
                        ),
                        onSelected: (sel) {
                          if (!sel || _radius == r.meters) return;
                          setState(() => _radius = r.meters);
                          _loadFacilities();
                        },
                      ),
                  ],
                ),
              ],
            ),

            const SizedBox(height: 12),

            // ── Geographic map with weather layer and facility pins ────────────
            GlassCard(
              padding: const EdgeInsets.all(14),
              color: const Color(0xFF0D1729),
              borderColor: Palette.teal.withValues(alpha: 0.35),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      const Icon(Icons.map_rounded,
                          color: Palette.teal, size: 18),
                      const SizedBox(width: 8),
                      const Expanded(
                        child: Text(
                          'EMERGENCY MAP & LIVE ROUTE',
                          style: TextStyle(
                            color: Palette.teal,
                            fontSize: 11,
                            fontWeight: FontWeight.w800,
                            letterSpacing: 0.8,
                          ),
                        ),
                      ),
                      Text(
                        '${_facilities.length} found',
                        style: const TextStyle(
                          color: Palette.textDim,
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          fontFeatures: kTabular,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  _buildGeographicMap(),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 12,
                    runSpacing: 6,
                    children: [
                      _LegendDot(color: Palette.red, label: '24×7 Emergency'),
                      _LegendDot(
                          color: Palette.teal, label: 'Hospital / Clinic'),
                      _LegendDot(color: Palette.blue, label: 'Route'),
                    ],
                  ),
                ],
              ),
            ),

            const SizedBox(height: 14),

            // ── Selected Facility Live Traffic Route Card ────────────────────────
            if (_selected != null) ...[
              _buildSelectedRouteCard(_selected!),
              const SizedBox(height: 18),
            ],

            // ── Nearby Facilities List ───────────────────────────────────────────
            SectionHeader(
              'Nearby Medical Facilities',
              action: _loadingFacilities
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(
                          strokeWidth: 2, color: Palette.teal),
                    )
                  : null,
            ),

            if (_error != null)
              EmptyState(
                Icons.cloud_off_rounded,
                'Could Not Load Nearby Hospitals',
                _error!,
                action: FilledButton.icon(
                  onPressed: _loadFacilities,
                  icon: const Icon(Icons.refresh_rounded),
                  label: const Text('Retry'),
                ),
              )
            else if (!_loadingFacilities && _facilities.isEmpty)
              EmptyState(
                Icons.local_hospital_outlined,
                'No Facilities in ${(_radius / 1000).round()} km Radius',
                'Try expanding the search radius to 15 km.',
                action: FilledButton.icon(
                  onPressed: () {
                    setState(() => _radius = 15000);
                    _loadFacilities();
                  },
                  icon: const Icon(Icons.zoom_out_map_rounded),
                  label: const Text('Search 15 km Radius'),
                ),
              )
            else
              for (final f in _facilities)
                Padding(
                  padding: const EdgeInsets.only(bottom: 10),
                  child: _buildFacilityTile(f),
                ),
          ],
        ),
      ),
    );
  }

  Widget _buildSelectedRouteCard(CareFacility f) {
    final r = _route;
    final distKm = ((r?.distanceMeters ?? f.distanceMeters ?? 0) / 1000.0)
        .toStringAsFixed(1);
    final etaMin =
        r != null ? math.max(1, (r.travelTimeSeconds / 60).round()) : null;
    final delaySec = r?.trafficDelaySeconds ?? 0;
    final delayMin = (delaySec / 60).round();

    final Color delayColor = delayMin >= 5
        ? Palette.red
        : delayMin >= 1
            ? Palette.amber
            : Palette.green;
    final String delayLabel =
        delayMin >= 1 ? '+$delayMin min traffic' : 'Clear traffic';

    return GlassCard(
      padding: const EdgeInsets.all(16),
      color: Palette.surfaceHi,
      borderColor: Palette.teal.withValues(alpha: 0.55),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Container(
                width: 44,
                height: 44,
                decoration: BoxDecoration(
                  color: (f.emergency ? Palette.red : Palette.teal)
                      .withValues(alpha: 0.15),
                  borderRadius: BorderRadius.circular(14),
                ),
                child: Icon(
                  f.emergency
                      ? Icons.emergency_rounded
                      : Icons.local_hospital_rounded,
                  color: f.emergency ? Palette.red : Palette.teal,
                  size: 24,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      f.name,
                      style: const TextStyle(
                        color: Palette.text,
                        fontSize: 16,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                    const SizedBox(height: 3),
                    Text(
                      f.address.isNotEmpty
                          ? f.address
                          : '${f.lat.toStringAsFixed(4)}, ${f.lon.toStringAsFixed(4)}',
                      style:
                          const TextStyle(color: Palette.textDim, fontSize: 12),
                    ),
                  ],
                ),
              ),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                decoration: BoxDecoration(
                  color: Palette.blue.withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(999),
                  border:
                      Border.all(color: Palette.blue.withValues(alpha: 0.4)),
                ),
                child: Text(
                  (r?.source ?? f.source).toUpperCase(),
                  style: const TextStyle(
                    color: Palette.blue,
                    fontSize: 10,
                    fontWeight: FontWeight.w800,
                    letterSpacing: 0.6,
                  ),
                ),
              ),
            ],
          ),

          const SizedBox(height: 14),

          // Live ETA & Traffic metrics bar
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
            decoration: BoxDecoration(
              color: Palette.surface,
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: Palette.outline),
            ),
            child: Row(
              children: [
                const Icon(Icons.route_rounded, color: Palette.teal, size: 18),
                const SizedBox(width: 8),
                Text(
                  '$distKm km',
                  style: const TextStyle(
                    color: Palette.text,
                    fontSize: 15,
                    fontWeight: FontWeight.w800,
                    fontFeatures: kTabular,
                  ),
                ),
                const SizedBox(width: 14),
                const Icon(Icons.schedule_rounded,
                    color: Palette.blue, size: 18),
                const SizedBox(width: 6),
                if (_loadingRoute)
                  const SizedBox(
                    width: 14,
                    height: 14,
                    child: CircularProgressIndicator(
                        strokeWidth: 2, color: Palette.teal),
                  )
                else
                  Text(
                    etaMin != null ? '$etaMin min ETA' : '-- min ETA',
                    style: const TextStyle(
                      color: Palette.text,
                      fontSize: 15,
                      fontWeight: FontWeight.w800,
                      fontFeatures: kTabular,
                    ),
                  ),
                const Spacer(),
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
                  decoration: BoxDecoration(
                    color: delayColor.withValues(alpha: 0.15),
                    borderRadius: BorderRadius.circular(999),
                    border:
                        Border.all(color: delayColor.withValues(alpha: 0.4)),
                  ),
                  child: Text(
                    delayLabel,
                    style: TextStyle(
                      color: delayColor,
                      fontSize: 11,
                      fontWeight: FontWeight.w700,
                      fontFeatures: kTabular,
                    ),
                  ),
                ),
              ],
            ),
          ),

          const SizedBox(height: 12),

          // Action buttons: Turn-by-Turn Navigation + Call Hospital
          Row(
            children: [
              Expanded(
                child: FilledButton.icon(
                  style: FilledButton.styleFrom(
                    minimumSize: const Size(0, 46),
                    backgroundColor: Palette.teal,
                    foregroundColor: Colors.white,
                    shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(14)),
                  ),
                  onPressed: () => _openNavigation(f),
                  icon: const Icon(Icons.navigation_rounded, size: 18),
                  label: const Text('Start Turn-by-Turn'),
                ),
              ),
              const SizedBox(width: 10),
              OutlinedButton.icon(
                style: OutlinedButton.styleFrom(
                  foregroundColor: Palette.text,
                  side: const BorderSide(color: Palette.outline),
                  padding:
                      const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                  shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(14)),
                ),
                onPressed: () => _callHospital(f.phone),
                icon: const Icon(Icons.call_rounded,
                    size: 18, color: Palette.green),
                label: Text(f.phone.isNotEmpty ? 'Call' : '108'),
              ),
            ],
          ),

          const SizedBox(height: 8),

          // Agora Telemedicine Consult button
          SizedBox(
            width: double.infinity,
            child: OutlinedButton.icon(
              style: OutlinedButton.styleFrom(
                foregroundColor: Palette.blue,
                side: BorderSide(color: Palette.blue.withValues(alpha: 0.45)),
                padding: const EdgeInsets.symmetric(vertical: 11),
                shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(14)),
              ),
              onPressed: () => _openTelemedicine(f),
              icon: const Icon(Icons.videocam_rounded,
                  size: 18, color: Palette.blue),
              label: const Text('Start Agora Telemedicine Consult'),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildFacilityTile(CareFacility f) {
    final isSelected = _selected?.id == f.id;
    final distKm = f.distanceMeters != null
        ? '${(f.distanceMeters! / 1000).toStringAsFixed(1)} km'
        : '';

    return GlassCard(
      padding: const EdgeInsets.all(14),
      color: isSelected ? Palette.surfaceHi : Palette.surface,
      borderColor: isSelected ? Palette.teal : Palette.outline,
      onTap: () => _selectFacility(f, showDetails: true),
      child: Row(
        children: [
          Container(
            width: 40,
            height: 40,
            decoration: BoxDecoration(
              color: (f.emergency ? Palette.red : Palette.teal)
                  .withValues(alpha: 0.14),
              borderRadius: BorderRadius.circular(12),
            ),
            child: Icon(
              f.emergency
                  ? Icons.local_hospital_rounded
                  : Icons.medical_services_outlined,
              color: f.emergency ? Palette.red : Palette.teal,
              size: 20,
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  f.name,
                  style: const TextStyle(
                    color: Palette.text,
                    fontSize: 15,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 3),
                Wrap(
                  spacing: 6,
                  runSpacing: 4,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    if (f.emergency)
                      const Text(
                        'ER / TRAUMA',
                        style: TextStyle(
                          color: Palette.red,
                          fontSize: 10,
                          fontWeight: FontWeight.w800,
                          letterSpacing: 0.5,
                        ),
                      ),
                    if (f.open24x7)
                      const Text(
                        '24×7 OPEN',
                        style: TextStyle(
                          color: Palette.green,
                          fontSize: 10,
                          fontWeight: FontWeight.w800,
                          letterSpacing: 0.5,
                        ),
                      ),
                    if (f.address.isNotEmpty)
                      Text(
                        f.address,
                        style: const TextStyle(
                            color: Palette.textDim, fontSize: 12),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                  ],
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          Column(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              if (distKm.isNotEmpty)
                Text(
                  distKm,
                  style: const TextStyle(
                    color: Palette.teal,
                    fontSize: 13,
                    fontWeight: FontWeight.w800,
                    fontFeatures: kTabular,
                  ),
                ),
              const SizedBox(height: 4),
              Icon(
                isSelected
                    ? Icons.radio_button_checked_rounded
                    : Icons.chevron_right_rounded,
                color: isSelected ? Palette.teal : Palette.textDim,
                size: 18,
              ),
            ],
          ),
        ],
      ),
    );
  }
}

Offset _projectPoint({
  required double lat,
  required double lon,
  required double originLat,
  required double originLon,
  required double maxDistMeters,
  required Size size,
}) {
  final center = Offset(size.width / 2, size.height / 2);
  final radiusPx = math.min(size.width, size.height) * 0.44;
  final cosLat = math.cos(originLat * math.pi / 180.0);
  final dxMeters = (lon - originLon) * 111320.0 * cosLat;
  final dyMeters = -(lat - originLat) * 111320.0;
  final scale = radiusPx / (maxDistMeters <= 0 ? 1.0 : maxDistMeters);
  final px = (center.dx + dxMeters * scale).clamp(12.0, size.width - 12.0);
  final py = (center.dy + dyMeters * scale).clamp(12.0, size.height - 12.0);
  return Offset(px, py);
}

class _TomTomRadarPainter extends CustomPainter {
  _TomTomRadarPainter({
    required this.originLat,
    required this.originLon,
    required this.maxDistMeters,
    required this.facilities,
    required this.selected,
    required this.route,
  });

  final double originLat;
  final double originLon;
  final double maxDistMeters;
  final List<CareFacility> facilities;
  final CareFacility? selected;
  final EmergencyRouteInfo? route;

  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width / 2, size.height / 2);
    final maxR = math.min(size.width, size.height) * 0.44;

    // Radar rings
    final ringPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.0
      ..color = Palette.outline.withValues(alpha: 0.75);

    for (final frac in const [0.33, 0.66, 1.0]) {
      canvas.drawCircle(center, maxR * frac, ringPaint);
    }

    // Crosshairs
    final axisPaint = Paint()
      ..strokeWidth = 0.8
      ..color = Palette.outline.withValues(alpha: 0.5);
    canvas.drawLine(Offset(center.dx - maxR, center.dy),
        Offset(center.dx + maxR, center.dy), axisPaint);
    canvas.drawLine(Offset(center.dx, center.dy - maxR),
        Offset(center.dx, center.dy + maxR), axisPaint);

    // Active route polyline
    if (selected != null) {
      final routePaint = Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 3.0
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round
        ..color = Palette.blue;

      final glowPaint = Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 7.0
        ..strokeCap = StrokeCap.round
        ..color = Palette.blue.withValues(alpha: 0.22);

      final path = Path();
      final pts = route?.points ?? const [];
      if (pts.length >= 2) {
        for (var i = 0; i < pts.length; i++) {
          final p = _projectPoint(
            lat: pts[i].lat,
            lon: pts[i].lon,
            originLat: originLat,
            originLon: originLon,
            maxDistMeters: maxDistMeters,
            size: size,
          );
          if (i == 0) {
            path.moveTo(p.dx, p.dy);
          } else {
            path.lineTo(p.dx, p.dy);
          }
        }
      } else {
        final destPt = _projectPoint(
          lat: selected!.lat,
          lon: selected!.lon,
          originLat: originLat,
          originLon: originLon,
          maxDistMeters: maxDistMeters,
          size: size,
        );
        path
          ..moveTo(center.dx, center.dy)
          ..lineTo(destPt.dx, destPt.dy);
      }
      canvas.drawPath(path, glowPaint);
      canvas.drawPath(path, routePaint);
    }

    // Facility pins
    for (final f in facilities) {
      final isSel = selected?.id == f.id;
      final pt = _projectPoint(
        lat: f.lat,
        lon: f.lon,
        originLat: originLat,
        originLon: originLon,
        maxDistMeters: maxDistMeters,
        size: size,
      );
      final pinColor = f.emergency ? Palette.red : Palette.teal;
      if (isSel) {
        canvas.drawCircle(
          pt,
          13,
          Paint()..color = pinColor.withValues(alpha: 0.28),
        );
        canvas.drawCircle(
          pt,
          9,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = 2.0
            ..color = Colors.white,
        );
      }
      canvas.drawCircle(pt, isSel ? 7.0 : 5.5, Paint()..color = pinColor);
    }

    // User location marker at center
    canvas.drawCircle(
        center, 11, Paint()..color = Palette.teal.withValues(alpha: 0.25));
    canvas.drawCircle(center, 6, Paint()..color = Colors.white);
    canvas.drawCircle(center, 4, Paint()..color = Palette.teal);
  }

  @override
  bool shouldRepaint(covariant _TomTomRadarPainter oldDelegate) =>
      oldDelegate.originLat != originLat ||
      oldDelegate.originLon != originLon ||
      oldDelegate.maxDistMeters != maxDistMeters ||
      oldDelegate.facilities != facilities ||
      oldDelegate.selected != selected ||
      oldDelegate.route != route;
}

class _LegendDot extends StatelessWidget {
  const _LegendDot({required this.color, required this.label});
  final Color color;
  final String label;

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: 8,
          height: 8,
          decoration: BoxDecoration(color: color, shape: BoxShape.circle),
        ),
        const SizedBox(width: 5),
        Text(
          label,
          style: const TextStyle(
              color: Palette.textDim,
              fontSize: 11,
              fontWeight: FontWeight.w600),
        ),
      ],
    );
  }
}

class _MapControl extends StatelessWidget {
  const _MapControl({required this.icon, required this.onTap});

  final IconData icon;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Material(
        color: Colors.white.withValues(alpha: 0.92),
        borderRadius: BorderRadius.circular(8),
        child: InkWell(
          borderRadius: BorderRadius.circular(8),
          onTap: onTap,
          child: SizedBox(
              width: 34,
              height: 34,
              child: Icon(icon, color: Palette.text, size: 20)),
        ),
      );
}

class _GeographicRoutePainter extends CustomPainter {
  const _GeographicRoutePainter(this.points);

  final List<Offset> points;

  @override
  void paint(Canvas canvas, Size size) {
    if (points.length < 2) return;
    final path = Path()..moveTo(points.first.dx, points.first.dy);
    for (final point in points.skip(1)) {
      path.lineTo(point.dx, point.dy);
    }
    canvas.drawPath(
      path,
      Paint()
        ..color = Palette.blue.withValues(alpha: 0.35)
        ..strokeWidth = 8
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round
        ..style = PaintingStyle.stroke,
    );
    canvas.drawPath(
      path,
      Paint()
        ..color = Palette.blue
        ..strokeWidth = 4
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round
        ..style = PaintingStyle.stroke,
    );
  }

  @override
  bool shouldRepaint(covariant _GeographicRoutePainter oldDelegate) =>
      oldDelegate.points != points;
}
// Jeevan sync: 2026-11-13
