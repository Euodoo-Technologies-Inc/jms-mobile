import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:http/retry.dart';
import 'package:latlong2/latlong.dart' as ll;
import 'package:fms/core/models/geo.dart';
import 'package:fms/core/theme/motion.dart';

/// Breathing room (logical px) kept between framed content and the edges of
/// the *visible* map area when fitting to [FlutterMapWidget.fitBounds].
const double _kFitPadding = 40;

/// OpenStreetMap tiles, cached on the device by flutter_map's built-in disk
/// cache so they survive app restarts, and aborted when pruned mid-flight.
///
/// OSM sends `max-age` of about a day; a cached tile stays fresh for 7 days
/// (OSM's own `stale-while-revalidate` window), then is revalidated by ETag.
/// The cache is trimmed to 200 MB on each app start. At most 2 connections to
/// the tile server at once, per OSM's tile usage policy — queued by
/// [TileQueueClient], with `maxConnectionsPerHost` as the hard backstop.
@visibleForTesting
NetworkTileProvider osmTileProvider({
  http.Client? httpClient,
  String? cacheDirectory,
}) => NetworkTileProvider(
  httpClient: httpClient ?? osmTileClient(),
  cachingProvider: BuiltInMapCachingProvider.getOrCreateInstance(
    cacheDirectory: cacheDirectory,
    maxCacheSize: 200 * 1024 * 1024,
    overrideFreshAge: const Duration(days: 7),
  ),
);

/// The client [osmTileProvider] downloads with. Whoever creates one closes
/// it: flutter_map only closes a client it made itself. The connect timeout
/// matters with 2 connections: without one, two requests stuck connecting
/// (a phone moving between cells) hold both for minutes and the map stays
/// blank behind them.
http.Client osmTileClient() => TileQueueClient(
  RetryClient(
    IOClient(
      HttpClient()
        ..maxConnectionsPerHost = 2
        ..connectionTimeout = const Duration(seconds: 10),
    ),
  ),
);

/// Runs at most [slots] tile downloads at once and holds the rest here, not
/// inside dart:io. `HttpClient` queues inside `openUrl`, where an abort can't
/// reach a request until it has won a connection, so a tile pruned during the
/// fit-to-bounds glide still waited 8–21 s for a slot before failing, and the
/// final view's tiles sat behind it (#70). Here a request whose
/// `abortTrigger` fires before it starts is dropped on the spot, and the
/// coarsest tiles (lowest `{z}` — the preview layer, two zooms out) go first.
@visibleForTesting
class TileQueueClient extends http.BaseClient {
  TileQueueClient(this._inner, {this.slots = 2});

  final http.Client _inner;
  final int slots;
  int _active = 0;
  final _waiting = <_QueuedTile>[];

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    final entry = _QueuedTile(request);
    _waiting.add(entry);
    if (request case http.Abortable(:final abortTrigger?)) {
      abortTrigger.whenComplete(() {
        if (_waiting.remove(entry)) {
          entry.done.completeError(http.RequestAbortedException(request.url));
        }
      });
    }
    _pump();
    return entry.done.future;
  }

  void _pump() {
    while (_active < slots && _waiting.isNotEmpty) {
      // Lowest zoom wins; `reduce` keeps the earlier entry on a tie (FIFO).
      final next = _waiting.reduce((a, b) => b.z < a.z ? b : a);
      _waiting.remove(next);
      _active++;
      // ponytail: the slot frees on headers, not on the last body byte; a
      // tile body is a few KB and `maxConnectionsPerHost` still caps at 2.
      _inner
          .send(next.request)
          .then(next.done.complete, onError: next.done.completeError)
          .whenComplete(() {
            _active--;
            _pump();
          });
    }
  }

  /// Fails whatever is still queued (it would otherwise wait forever) and
  /// closes the client underneath.
  @override
  void close() {
    for (final entry in _waiting) {
      entry.done.completeError(
        http.ClientException('Tile client closed', entry.request.url),
      );
    }
    _waiting.clear();
    _inner.close();
  }
}

class _QueuedTile {
  _QueuedTile(this.request)
    : z = int.tryParse(request.url.pathSegments.firstOrNull ?? '') ?? 0;

  final http.BaseRequest request;

  /// The `{z}` of the OSM tile URL; non-tile URLs sort first.
  final int z;
  final done = Completer<http.StreamedResponse>();
}

/// A map widget implementation using `flutter_map` (OpenStreetMap).
class FlutterMapWidget extends StatefulWidget {
  final GeoPoint center;
  final double zoom;
  final List<MapMarkerModel> markers;
  final List<MapZoneModel> zones;
  final void Function(MapMarkerModel marker)? onMarkerTap;
  final int recenterTick;

  /// When non-null the camera frames this box instead of [center]/[zoom].
  final GeoBounds? fitBounds;

  /// Logical pixels obscured at the bottom of the map by the job panel.
  final double bottomInset;

  /// Logical pixels at the top of the map kept clear of framed content — the
  /// status bar / notch / Dynamic Island region, now that the map is
  /// full-bleed and no AppBar guards the top edge.
  final double topInset;

  /// Extra flutter_map layers drawn above [markers]. Hand in long-lived
  /// widget instances (fields, not fresh closures): a camera change here then
  /// leaves them untouched, and each rebuilds only when its own state does.
  /// Build them with [markerLayer] / [polylineLayer] / [polygonLayer].
  final List<Widget> layers;

  /// Tile source override for tests, so the network can be faked. Defaults to
  /// [osmTileProvider].
  @visibleForTesting
  final NetworkTileProvider? tileProvider;

  const FlutterMapWidget({
    super.key,
    required this.center,
    this.zoom = 4,
    this.markers = const [],
    this.zones = const [],
    this.onMarkerTap,
    this.recenterTick = 0,
    this.fitBounds,
    this.bottomInset = 0,
    this.topInset = 0,
    this.layers = const [],
    this.tileProvider,
  });

  /// The pin layer for [markers]; also what [FlutterMapWidget.markers] draws.
  static Widget markerLayer(
    List<MapMarkerModel> markers, {
    void Function(MapMarkerModel marker)? onMarkerTap,
  }) {
    return MarkerLayer(
      markers: markers.map((m) {
        // The rider marker carries a heading arrow, so it needs a larger
        // box than a job pin — the arrow must not clip when rotated.
        final isRider = m.kind == MapMarkerKind.rider;
        return Marker(
          point: ll.LatLng(m.position.lat, m.position.lng),
          width: isRider ? 54 : 36,
          height: isRider ? 54 : 36,
          rotate: true, // Keep upright as the map itself rotates.
          child: GestureDetector(
            behavior: HitTestBehavior.translucent,
            onTap: onMarkerTap != null ? () => onMarkerTap(m) : null,
            child: _buildMarkerIcon(m),
          ),
        );
      }).toList(),
    );
  }

  /// The polygon zones of [zones], as one layer.
  static Widget polygonLayer(List<MapZoneModel> zones) {
    return PolygonLayer(
      polygons: zones.where((z) => z.type == MapZoneType.polygon).map((
        zone,
      ) {
        final fillColor =
            _parseColor(
              zone.style?.fillColorHex,
              zone.style?.fillOpacity,
            ) ??
            Colors.blue.withValues(alpha: 0.2);
        final borderColor =
            _parseColor(
              zone.style?.strokeColorHex,
              zone.style?.strokeOpacity,
            ) ??
            Colors.blue;
        return Polygon(
          points: zone.points
              .map((p) => ll.LatLng(p.lat, p.lng))
              .toList(),
          color: fillColor,
          borderColor: borderColor,
          borderStrokeWidth: (zone.style?.strokeWidth ?? 2).toDouble(),
        );
      }).toList(),
    );
  }

  /// The polyline zones of [zones], as one layer.
  static Widget polylineLayer(List<MapZoneModel> zones) {
    return PolylineLayer(
      polylines: zones.where((z) => z.type == MapZoneType.polyline).map(
        (zone) {
          final strokeColor =
              _parseColor(
                zone.style?.strokeColorHex,
                zone.style?.strokeOpacity,
              ) ??
              Colors.blue;
          return Polyline(
            points: zone.points
                .map((p) => ll.LatLng(p.lat, p.lng))
                .toList(),
            color: strokeColor,
            strokeWidth: (zone.style?.strokeWidth ?? 2).toDouble(),
          );
        },
      ).toList(),
    );
  }

  @override
  State<FlutterMapWidget> createState() => _FlutterMapWidgetState();
}

class _FlutterMapWidgetState extends State<FlutterMapWidget>
    with TickerProviderStateMixin {
  final MapController _mapController = MapController();
  AnimationController? _camAnim;

  /// The download client, when this map made its own provider; closed in
  /// [dispose], since nothing else will.
  http.Client? _ownClient;

  /// One provider for the map's lifetime, shared by both tile layers (each
  /// disposes it; harmless, the client is ours).
  late final NetworkTileProvider _tileProvider = widget.tileProvider ??
      osmTileProvider(httpClient: _ownClient = osmTileClient());

  /// A glide was replaced before it landed. Tile loads wait for the landing
  /// ([_whenSettled]); a parent that moves the camera more often than a glide
  /// lasts would never get one, so each replacement lets one update through.
  bool _glideReplaced = false;

  /// Built once (lazily, at first build, so context is valid): a reduced-
  /// motion toggle mid-session applies after the map remounts.
  late final TileDisplay _tileDisplay = Motion.reduced(context)
      ? const TileDisplay.instantaneous()
      : const TileDisplay.fadeIn();

  /// No tile loads while [_animateTo] is gliding: each intermediate frame
  /// would request a screenful at its own zoom, and with 2 connections those
  /// queued ahead of the final view's tiles and left the map grey (#70).
  /// Tiles already held keep drawing. The landing move comes after
  /// [_camAnim] is released, so it loads and prunes as usual.
  late final TileUpdateTransformer _whenSettled =
      TileUpdateTransformer.fromHandlers(
        handleData: (event, sink) {
          if (event.wasTriggeredByTap()) return;
          if (_camAnim != null) {
            if (!_glideReplaced) return;
            _glideReplaced = false;
          }
          sink.add(event);
        },
      );

  /// Soft preview under [_tileLayer]: tiles two zoom levels out, each drawn
  /// over 4×4 sharp tiles, so a fresh screen shows a blurry map after 2–4
  /// downloads instead of 20–40, and the sharp tiles fade in over it. Hidden
  /// below camera zoom 5 (OSM zoom 3), where it adds nothing. No pan buffer,
  /// so it never fetches beyond the view.
  late final Widget _previewLayer = TileLayer(
    urlTemplate: 'https://tile.openstreetmap.org/{z}/{x}/{y}.png',
    userAgentPackageName: 'com.querta.fms',
    tileDimension: 1024,
    zoomOffset: -2,
    minZoom: 5,
    maxZoom: 15,
    panBuffer: 0,
    tileProvider: _tileProvider,
    tileDisplay: _tileDisplay,
    tileUpdateTransformer: _whenSettled,
  );

  /// flutter_map's camera has no valid size until the map is laid out — guards
  /// the [CameraFit] math, which divides by the viewport size.
  bool _mapReady = false;

  /// Latest measured height of the map area (logical px), from [LayoutBuilder].
  double _mapHeight = 0;

  /// Built once: nothing in it depends on this widget's props, so a camera or
  /// layer change must not hand flutter_map a fresh TileLayer to diff.
  late final Widget _tileLayer = TileLayer(
    urlTemplate: 'https://tile.openstreetmap.org/{z}/{x}/{y}.png',
    userAgentPackageName: 'com.querta.fms',
    maxZoom: 15,
    // Cancels in-flight requests for tiles pruned during the
    // fit-to-bounds camera animation, instead of letting them tie up
    // OSM's per-IP connection limit and starve the tiles actually in
    // view.
    tileProvider: _tileProvider,
    tileDisplay: _tileDisplay,
    tileUpdateTransformer: _whenSettled,
  );

  @override
  void didUpdateWidget(FlutterMapWidget old) {
    super.didUpdateWidget(old);

    // Fit mode: frame the route. Re-fit when the box moves, when the obscuring
    // panel resizes (so the route re-centres into the new visible area), or on
    // an explicit recenter request.
    if (widget.fitBounds != null) {
      final boundsChanged = widget.fitBounds != old.fitBounds;
      final insetChanged = widget.bottomInset != old.bottomInset;
      final recenterRequested = widget.recenterTick != old.recenterTick;
      if (boundsChanged || insetChanged || recenterRequested) {
        if (recenterRequested) _mapController.rotate(0);
        _fitToBounds();
      }
      return;
    }

    final centerChanged = old.center.lat != widget.center.lat ||
        old.center.lng != widget.center.lng;
    final zoomChanged = old.zoom != widget.zoom;
    final recenterRequested = old.recenterTick != widget.recenterTick;
    if (centerChanged || zoomChanged || recenterRequested) {
      // An explicit recenter also re-orients the map to north-up.
      if (recenterRequested) _mapController.rotate(0);
      _animateTo(widget.center.lat, widget.center.lng, widget.zoom);
    }
  }

  /// Frames [FlutterMapWidget.fitBounds] into the map area *above* the job
  /// panel. flutter_map has no camera-padding property, so we let [CameraFit]
  /// solve the centre/zoom against an asymmetric inset, then tween to it with
  /// the existing [_animateTo] so the move glides like the other transitions.
  void _fitToBounds() {
    final b = widget.fitBounds;
    if (b == null || !_mapReady) return;
    // Never let the panel claim the whole map — keep at least 20% usable.
    final maxInset = _mapHeight > 0 ? _mapHeight * 0.8 : widget.bottomInset;
    final inset = widget.bottomInset.clamp(0.0, maxInset);
    final fitted = CameraFit.bounds(
      bounds: LatLngBounds(
        ll.LatLng(b.southWest.lat, b.southWest.lng),
        ll.LatLng(b.northEast.lat, b.northEast.lng),
      ),
      padding: EdgeInsets.fromLTRB(
        _kFitPadding,
        // Keep framed content below the status bar / notch.
        _kFitPadding + widget.topInset,
        _kFitPadding,
        inset + _kFitPadding,
      ),
    ).fit(_mapController.camera);
    _animateTo(fitted.center.latitude, fitted.center.longitude, fitted.zoom);
  }

  /// flutter_map's MapController.move() is instant. Tween it ourselves so the
  /// camera glides between overview/focused selections instead of teleporting.
  void _animateTo(double lat, double lng, double zoom) {
    if (_camAnim != null) _glideReplaced = true;
    _camAnim?.dispose();
    final cam = _mapController.camera;
    final startLat = cam.center.latitude;
    final startLng = cam.center.longitude;
    final startZoom = cam.zoom;
    final ctrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 600),
    );
    final curve = CurvedAnimation(parent: ctrl, curve: Curves.easeInOutCubic);
    void tick() {
      final t = curve.value;
      // The landing is done below, once the controller is gone: a tick can
      // already sit at 1.0 while the controller still counts as running.
      if (t >= 1) return;
      _mapController.move(
        ll.LatLng(
          startLat + (lat - startLat) * t,
          startLng + (lng - startLng) * t,
        ),
        startZoom + (zoom - startZoom) * t,
      );
    }
    curve.addListener(tick);
    ctrl.addStatusListener((s) {
      if (s == AnimationStatus.completed || s == AnimationStatus.dismissed) {
        ctrl.dispose();
        if (identical(_camAnim, ctrl)) _camAnim = null;
        // Land with no glide running, so this move's tiles get loaded.
        _mapController.move(ll.LatLng(lat, lng), zoom);
      }
    });
    _camAnim = ctrl;
    ctrl.forward();
  }

  @override
  void dispose() {
    _camAnim?.dispose();
    _camAnim = null;
    _ownClient?.close();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final worldBounds = LatLngBounds(
      ll.LatLng(-85.0511, -180.0),
      ll.LatLng(85.0511, 180.0),
    );
    final markers = widget.markers;
    final zones = widget.zones;
    final onMarkerTap = widget.onMarkerTap;
    return LayoutBuilder(
      builder: (context, constraints) {
        if (constraints.maxHeight.isFinite) {
          _mapHeight = constraints.maxHeight;
        }
        return FlutterMap(
      mapController: _mapController,
        options: MapOptions(
          initialCenter: ll.LatLng(widget.center.lat, widget.center.lng),
          initialZoom: widget.zoom,
          cameraConstraint: CameraConstraint.contain(bounds: worldBounds),
          maxZoom: 15,
          // Camera size is valid only once laid out — run the first fit here
          // so a job selected before the map mounted still frames correctly.
          onMapReady: () {
            _mapReady = true;
            if (widget.fitBounds != null) _fitToBounds();
          },
        ),
        children: [
          // Preview first: it mounts and subscribes to camera events before
          // the sharp layer, so its tiles are requested first.
          _previewLayer,
          _tileLayer,
          if (zones.any((z) => z.type == MapZoneType.polygon))
            FlutterMapWidget.polygonLayer(zones),
          if (zones.any((z) => z.type == MapZoneType.polyline))
            FlutterMapWidget.polylineLayer(zones),
          if (markers.isNotEmpty)
            FlutterMapWidget.markerLayer(markers, onMarkerTap: onMarkerTap),
          ...widget.layers,
        ],
        );
      },
    );
  }

  // ignore: unused_element
  String _buildTooltipMessage(MapMarkerModel marker) {
    final parts = <String>[];
    if (marker.title != null && marker.title!.isNotEmpty) {
      parts.add(marker.title!);
    }
    if (marker.subtitle != null && marker.subtitle!.isNotEmpty) {
      parts.add(marker.subtitle!);
    }
    return parts.join('\n');
  }
}

Widget _buildMarkerIcon(MapMarkerModel marker) {
  if (marker.iconUrl != null && marker.iconUrl!.isNotEmpty) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(6),
      child: Image.network(
        marker.iconUrl!,
        width: 24,
        height: 24,
        fit: BoxFit.cover,
        errorBuilder: (_, _, _) =>
            const Icon(Icons.location_pin, color: Colors.red, size: 24),
      ),
    );
  }
  if (marker.kind == MapMarkerKind.rider) {
    return _buildRiderMarker(marker.rotation);
  }
  return _buildJobMarker(marker.label);
}

/// A job stop marker: an amber/orange disc carrying the stop number, so the
/// running order is readable straight off the map.
Widget _buildJobMarker(String? label) {
  return Center(
    child: Container(
      width: 30,
      height: 30,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: const Color(0xFFF59E0B),
        shape: BoxShape.circle,
        border: Border.all(color: Colors.white, width: 2.5),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.3),
            blurRadius: 3,
            offset: const Offset(0, 1),
          ),
        ],
      ),
      child: Text(
        label ?? '',
        style: const TextStyle(
          color: Color(0xFF1F2937),
          fontWeight: FontWeight.w800,
          fontSize: 13,
          height: 1,
        ),
      ),
    ),
  );
}

/// The rider's own marker: a Google-Maps-style blue location dot. When a
/// heading is known it also fans a translucent "view cone" in that
/// direction; with no heading yet it stays a plain dot.
Widget _buildRiderMarker(double? heading) {
  return Transform.rotate(
    // Heading is degrees clockwise from north; the cone is painted pointing
    // up, so rotating by the heading orients it. Rotating the dot too is
    // harmless — it is radially symmetric.
    angle: (heading ?? 0) * (3.14159265359 / 180.0),
    child: CustomPaint(
      size: const Size(54, 54),
      painter: _RiderMarkerPainter(showCone: heading != null),
    ),
  );
}

Color? _parseColor(String? hex, double? opacity) {
  if (hex == null || hex.isEmpty) {
    return null;
  }
  var formatted = hex.replaceAll('#', '');
  if (formatted.length == 3) {
    formatted = formatted.split('').map((c) => '$c$c').join();
  }
  if (formatted.length == 6) {
    formatted = 'FF$formatted';
  }
  if (formatted.length != 8) {
    return null;
  }
  final value = int.tryParse(formatted, radix: 16);
  if (value == null) {
    return null;
  }
  final color = Color(value);
  if (opacity != null) {
    return color.withValues(alpha: opacity.clamp(0, 1));
  }
  return color;
}

/// Paints the rider's location marker — a blue dot, plus a translucent
/// direction cone fanning "up" from it when [showCone] is set. The marker is
/// rotated by its parent [Transform.rotate] to orient the cone.
class _RiderMarkerPainter extends CustomPainter {
  const _RiderMarkerPainter({required this.showCone});

  final bool showCone;

  static const Color _blue = Color(0xFF1976D2);
  static const double _deg2rad = 3.14159265359 / 180.0;

  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width / 2, size.height / 2);

    if (showCone) {
      final radius = size.width / 2;
      const halfSpread = 32 * _deg2rad; // 32° to each side of "up"
      const up = -90 * _deg2rad; // straight up in canvas coords
      final cone = Path()
        ..moveTo(center.dx, center.dy)
        ..arcTo(
          Rect.fromCircle(center: center, radius: radius),
          up - halfSpread,
          halfSpread * 2,
          false,
        )
        ..close();
      canvas.drawPath(
        cone,
        Paint()
          ..shader = RadialGradient(
            colors: [
              _blue.withValues(alpha: 0.50),
              _blue.withValues(alpha: 0.0),
            ],
          ).createShader(Rect.fromCircle(center: center, radius: radius)),
      );
    }

    // Drop shadow, white ring, blue core — the plain location dot.
    canvas.drawCircle(
      center.translate(0, 1),
      8.5,
      Paint()..color = Colors.black.withValues(alpha: 0.30),
    );
    canvas.drawCircle(center, 8, Paint()..color = Colors.white);
    canvas.drawCircle(center, 6, Paint()..color = _blue);
  }

  @override
  bool shouldRepaint(_RiderMarkerPainter old) => old.showCone != showCone;
}
