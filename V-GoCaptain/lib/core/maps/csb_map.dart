// V-Go's map facade over google_maps_flutter. Screens keep using VgoMap /
// VgoMapController and the Google types re-exported below, so they don't
// import the plugin directly. The API key comes from the AndroidManifest
// (MAPS_API_KEY placeholder) / iOS Info.plist (GMSApiKey).
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:google_maps_flutter/google_maps_flutter.dart' as gm;
import 'package:google_maps_flutter/google_maps_flutter.dart'
    show
        CameraPosition,
        CameraUpdate,
        Circle,
        LatLng,
        LatLngBounds,
        Marker,
        MinMaxZoomPreference,
        Polyline;

export 'package:google_maps_flutter/google_maps_flutter.dart'
    show
        BitmapDescriptor,
        Cap,
        CameraPosition,
        CameraUpdate,
        Circle,
        CircleId,
        InfoWindow,
        JointType,
        LatLng,
        LatLngBounds,
        Marker,
        MarkerId,
        MinMaxZoomPreference,
        PatternItem,
        Polyline,
        PolylineId;

/// Thin wrapper so screens never hold the plugin controller directly.
class VgoMapController {
  VgoMapController._(this._gm);
  final gm.GoogleMapController _gm;
  bool _disposed = false;

  Future<void> animateCamera(CameraUpdate update) async {
    if (_disposed) return;
    try {
      await _gm.animateCamera(update);
    } catch (e) {
      debugPrint('vgo_map: animateCamera failed: $e');
    }
  }

  Future<void> moveCamera(CameraUpdate update) async {
    if (_disposed) return;
    try {
      await _gm.moveCamera(update);
    } catch (e) {
      debugPrint('vgo_map: moveCamera failed: $e');
    }
  }

  Future<LatLngBounds> getVisibleRegion() => _gm.getVisibleRegion();

  Future<double> getZoomLevel() => _gm.getZoomLevel();

  /// Screens dispose their controller in State.dispose; the GoogleMap widget
  /// owns the native view, so this only stops further camera calls.
  void dispose() {
    _disposed = true;
  }
}

class VgoMap extends StatefulWidget {
  const VgoMap({
    super.key,
    required this.initialCameraPosition,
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
    this.minMaxZoomPreference = MinMaxZoomPreference.unbounded,
    this.buildingsEnabled = true,
    this.trafficEnabled = false,
    this.markers = const <Marker>{},
    this.polylines = const <Polyline>{},
    this.circles = const <Circle>{},
    this.padding = EdgeInsets.zero,
    this.onMapCreated,
    this.onTap,
    this.onLongPress,
    this.onCameraMoveStarted,
    this.onCameraMove,
    this.onCameraIdle,
  });

  final CameraPosition initialCameraPosition;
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
  final MinMaxZoomPreference minMaxZoomPreference;
  final bool buildingsEnabled;
  final bool trafficEnabled;
  final Set<Marker> markers;
  final Set<Polyline> polylines;
  final Set<Circle> circles;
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
  VgoMapController? _controller;

  @override
  void dispose() {
    _controller?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return gm.GoogleMap(
      initialCameraPosition: widget.initialCameraPosition,
      style: vgoMapStyle,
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
      onMapCreated: (c) {
        final ctl = VgoMapController._(c);
        _controller = ctl;
        widget.onMapCreated?.call(ctl);
      },
      onTap: widget.onTap,
      onLongPress: widget.onLongPress,
      onCameraMoveStarted: widget.onCameraMoveStarted,
      onCameraMove: widget.onCameraMove,
      onCameraIdle: widget.onCameraIdle,
    );
  }
}

/// Light, clean Google map style: calm colours, no business POIs or transit
/// clutter, so the route and pins stand out.
const String vgoMapStyle = '''
[
  {"elementType":"geometry","stylers":[{"color":"#f5f5f5"}]},
  {"elementType":"labels.icon","stylers":[{"visibility":"off"}]},
  {"elementType":"labels.text.fill","stylers":[{"color":"#616161"}]},
  {"elementType":"labels.text.stroke","stylers":[{"color":"#f5f5f5"}]},
  {"featureType":"administrative.land_parcel","elementType":"labels.text.fill","stylers":[{"color":"#bdbdbd"}]},
  {"featureType":"poi","stylers":[{"visibility":"off"}]},
  {"featureType":"poi.park","elementType":"geometry","stylers":[{"visibility":"on"},{"color":"#e5f0e0"}]},
  {"featureType":"poi.park","elementType":"labels.text.fill","stylers":[{"color":"#9e9e9e"}]},
  {"featureType":"road","elementType":"geometry","stylers":[{"color":"#ffffff"}]},
  {"featureType":"road.arterial","elementType":"labels.text.fill","stylers":[{"color":"#757575"}]},
  {"featureType":"road.highway","elementType":"geometry","stylers":[{"color":"#fde9c9"}]},
  {"featureType":"road.highway","elementType":"labels.text.fill","stylers":[{"color":"#616161"}]},
  {"featureType":"road.local","elementType":"labels.text.fill","stylers":[{"color":"#9e9e9e"}]},
  {"featureType":"transit","stylers":[{"visibility":"off"}]},
  {"featureType":"water","elementType":"geometry","stylers":[{"color":"#c9dff2"}]},
  {"featureType":"water","elementType":"labels.text.fill","stylers":[{"color":"#9e9e9e"}]}
]
''';
