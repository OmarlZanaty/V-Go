// V-Go's map facade over Google Maps (google_maps_flutter).
//
// The screens talk to `VgoMap` / `VgoMapController` plus the Google-shaped
// overlay types re-exported below, so the rest of the app never imports the
// map plugin directly and the engine can change in one file. The look comes
// from the bundled light JSON style (assets/map/vgo-google-style.json).
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:google_maps_flutter/google_maps_flutter.dart' as gm;
import 'package:google_maps_flutter/google_maps_flutter.dart'
    show CameraPosition, CameraTargetBounds, LatLng, LatLngBounds;

export 'package:google_maps_flutter/google_maps_flutter.dart'
    show
        BitmapDescriptor,
        CameraPosition,
        CameraTargetBounds,
        CameraUpdate,
        Cap,
        Circle,
        CircleId,
        InfoWindow,
        JointType,
        LatLng,
        LatLngBounds,
        MapType,
        Marker,
        MarkerId,
        MinMaxZoomPreference,
        PatternItem,
        Polyline,
        PolylineId;

/// Path of the bundled light Google map style.
const String vgoMapStyleAsset = 'assets/map/vgo-google-style.json';

class VgoMapController {
  VgoMapController._(this._gm, this._devicePixelRatio);
  final gm.GoogleMapController _gm;
  final double Function() _devicePixelRatio;
  bool _disposed = false;

  /// Screen position of [point] in physical pixels (the rider positions its
  /// ETA bubble from physical pixels; iOS reports logical points).
  Future<math.Point<double>> getScreenCoordinate(LatLng point) async {
    final screen = await _gm.getScreenCoordinate(point);
    final scale = !kIsWeb && defaultTargetPlatform == TargetPlatform.iOS
        ? _devicePixelRatio()
        : 1.0;
    return math.Point(screen.x * scale, screen.y * scale);
  }

  Future<void> animateCamera(gm.CameraUpdate update) async {
    if (_disposed) return;
    await _gm.animateCamera(update);
  }

  Future<void> moveCamera(gm.CameraUpdate update) async {
    if (_disposed) return;
    await _gm.moveCamera(update);
  }

  Future<LatLngBounds> getVisibleRegion() => _gm.getVisibleRegion();

  Future<double> getZoomLevel() => _gm.getZoomLevel();

  /// Screens dispose their controller in State.dispose; the map widget owns
  /// the native view.
  void dispose() {
    _disposed = true;
  }
}

class VgoMap extends StatefulWidget {
  const VgoMap({
    super.key,
    required this.initialCameraPosition,
    this.cameraTargetBounds = CameraTargetBounds.unbounded,
    this.myLocationEnabled = false,
    this.myLocationButtonEnabled = true,
    this.zoomControlsEnabled = true,
    this.compassEnabled = true,
    this.mapToolbarEnabled = true,
    this.rotateGesturesEnabled = true,
    this.tiltGesturesEnabled = true,
    this.scrollGesturesEnabled = true,
    this.zoomGesturesEnabled = true,
    this.gestureRecognizers = const <Factory<OneSequenceGestureRecognizer>>{},
    this.minMaxZoomPreference = gm.MinMaxZoomPreference.unbounded,
    this.buildingsEnabled = false,
    this.trafficEnabled = false,
    this.mapType = gm.MapType.normal,
    this.markers = const <gm.Marker>{},
    this.polylines = const <gm.Polyline>{},
    this.circles = const <gm.Circle>{},
    this.padding = EdgeInsets.zero,
    this.onMapCreated,
    this.onTap,
    this.onLongPress,
    this.onCameraMoveStarted,
    this.onCameraMove,
    this.onCameraIdle,
  });

  final CameraPosition initialCameraPosition;
  final CameraTargetBounds cameraTargetBounds;

  final bool myLocationEnabled;
  final bool myLocationButtonEnabled;
  final bool zoomControlsEnabled;
  final bool compassEnabled;
  final bool mapToolbarEnabled;
  final bool rotateGesturesEnabled;
  final bool tiltGesturesEnabled;
  final bool scrollGesturesEnabled;
  final bool zoomGesturesEnabled;
  final Set<Factory<OneSequenceGestureRecognizer>> gestureRecognizers;
  final gm.MinMaxZoomPreference minMaxZoomPreference;
  final bool buildingsEnabled;
  final bool trafficEnabled;
  final gm.MapType mapType;
  final Set<gm.Marker> markers;
  final Set<gm.Polyline> polylines;
  final Set<gm.Circle> circles;
  final EdgeInsets padding;
  final void Function(VgoMapController controller)? onMapCreated;
  final void Function(LatLng point)? onTap;
  final void Function(LatLng point)? onLongPress;
  final VoidCallback? onCameraMoveStarted;
  final void Function(CameraPosition position)? onCameraMove;
  final VoidCallback? onCameraIdle;

  @override
  State<VgoMap> createState() => _VgoMapState();
}

class _VgoMapState extends State<VgoMap> {
  // The style is read once per process; every map after the first builds
  // synchronously. A failed read falls back to Google's default look.
  static String? _style;
  static bool _styleLoaded = false;
  static Future<void>? _styleLoad;

  // Cached in build: the controller may outlive this State, and reading
  // `context` after unmount throws.
  double _dpr = 2;

  @override
  void initState() {
    super.initState();
    if (!_styleLoaded) {
      _styleLoad ??= rootBundle
          .loadString(vgoMapStyleAsset)
          .then<void>((s) => _style = s)
          .catchError((Object e) {
            debugPrint('vgo_map: style load failed: $e');
          })
          .whenComplete(() => _styleLoaded = true);
      _styleLoad!.then((_) {
        if (mounted) setState(() {});
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    _dpr = MediaQuery.maybeDevicePixelRatioOf(context) ?? _dpr;
    if (!_styleLoaded) return const ColoredBox(color: Color(0xFFF5F6F7));
    return gm.GoogleMap(
      style: _style,
      initialCameraPosition: widget.initialCameraPosition,
      cameraTargetBounds: widget.cameraTargetBounds,
      mapType: widget.mapType,
      myLocationEnabled: widget.myLocationEnabled,
      myLocationButtonEnabled: widget.myLocationButtonEnabled,
      zoomControlsEnabled: widget.zoomControlsEnabled,
      compassEnabled: widget.compassEnabled,
      mapToolbarEnabled: widget.mapToolbarEnabled,
      rotateGesturesEnabled: widget.rotateGesturesEnabled,
      tiltGesturesEnabled: widget.tiltGesturesEnabled,
      scrollGesturesEnabled: widget.scrollGesturesEnabled,
      zoomGesturesEnabled: widget.zoomGesturesEnabled,
      gestureRecognizers: widget.gestureRecognizers,
      minMaxZoomPreference: widget.minMaxZoomPreference,
      buildingsEnabled: widget.buildingsEnabled,
      trafficEnabled: widget.trafficEnabled,
      markers: widget.markers,
      polylines: widget.polylines,
      circles: widget.circles,
      padding: widget.padding,
      onMapCreated: (c) =>
          widget.onMapCreated?.call(VgoMapController._(c, () => _dpr)),
      onTap: widget.onTap,
      onLongPress: widget.onLongPress,
      onCameraMoveStarted: widget.onCameraMoveStarted,
      onCameraMove: widget.onCameraMove,
      onCameraIdle: widget.onCameraIdle,
    );
  }
}
