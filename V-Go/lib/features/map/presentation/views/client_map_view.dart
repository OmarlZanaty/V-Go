import '../../../../core/utils/price_format.dart';
import 'dart:async';
import 'dart:developer';
import 'dart:io' show Platform;

import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';
import 'package:scooter_app/core/maps/csb_map.dart';
import 'package:hugeicons/hugeicons.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../../../core/helpers/extensions.dart';
import '../../../../core/helpers/geo_utils.dart';
import '../../../../core/helpers/spacing.dart';
import '../../../../core/routing/routes.dart';
import '../../../../core/theming/app_colors.dart';
import '../../../../core/theming/app_style.dart';
import '../../../../core/utils/app_constants.dart';
import '../../../../core/utils/logic/rating_cubit/rating_cubit.dart';
import '../../../../core/utils/model/current_trip_model.dart';
import '../../../../core/utils/model/location_model.dart';
import '../../../../core/utils/model/send_rating_model.dart';
import '../../../../core/utils/widgets/app_bar_leading.dart';
import '../../../../core/utils/widgets/custom_button.dart';
import '../../../../core/utils/widgets/custom_loading_widget.dart';
import '../../../../core/utils/widgets/custom_toastification.dart';
import '../widgets/outstanding_debt_dialog.dart';
import '../../../trips/data/model/trip_model.dart';
import '../../../trips/data/model/trip_request_model.dart';
import '../../../trips/presentation/logic/realtime_trip_cubit/realtime_trip_cubit.dart';
import '../../../trips/presentation/logic/realtime_trip_cubit/realtime_trip_extension.dart';
import '../../../trips/presentation/logic/trip_cubit/trip_cubit.dart';
import '../../../trips/presentation/widgets/rating_bar_section.dart';
import '../logic/map_bloc/map_bloc.dart';
import '../logic/map_bloc/map_event.dart';
import '../logic/map_bloc/map_state.dart';
import '../widgets/arrived_driver_section.dart';
import '../widgets/payment_options_section.dart';
import '../widgets/driver_data_widget.dart';
import '../widgets/live_eta_widget.dart';
import '../widgets/start_trip_section.dart';
import '../widgets/trip_duration_widget.dart';
import '../../../../core/helpers/location_helper.dart';
import 'where_to_view.dart';

// TEMP(debug): when true, the client map auto-runs a simulated live-tracking
// trip (Accepted → InProgress with a moving captain) so the camera-follow /
// route-flip can be verified without a second captain device. Set back to
// false (or delete) after verification.
const bool kDebugTrackingSim = false;

class ClientMapView extends StatefulWidget {
  const ClientMapView({this.currentTrip, super.key});
  final CurrentTripModel? currentTrip;

  @override
  State<ClientMapView> createState() => _ClientMapViewState();
}

/// What the rider picked when the pickup pin is far from their GPS.
enum _PickupChoice { keepPin, useGps }

class _ClientMapViewState extends State<ClientMapView> {
  /// A pin further than this from the rider's GPS triggers a confirmation.
  static const double _farPickupMeters = 150;

  /// Returns [_PickupChoice.keepPin] straight away when the pin is near the
  /// rider; otherwise asks. Null means the rider dismissed the dialog.
  Future<_PickupChoice?> _confirmFarPickup(
    LocationModel pin,
    LocationModel gps,
  ) async {
    final meters = GeoUtils.haversine(
      LatLng(pin.latitude, pin.longitude),
      LatLng(gps.latitude, gps.longitude),
    );
    if (meters <= _farPickupMeters) return _PickupChoice.keepPin;

    return showDialog<_PickupChoice>(
      context: context,
      builder: (ctx) => Directionality(
        textDirection: TextDirection.rtl,
        child: AlertDialog(
          title: Text('نقطة الانطلاق بعيدة عنك', style: AppStyle.styleMedium18),
          content: Text(
            'نقطة الانطلاق على بعد ${meters.round()} متر من موقعك الحالي، '
            'والكابتن هيروح للنقطة دي. متأكد إنها المكان الصح؟',
            style: AppStyle.styleRegular14,
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, _PickupChoice.useGps),
              child: Text('استخدم موقعي الحالي', style: AppStyle.styleMedium14),
            ),
            TextButton(
              onPressed: () => Navigator.pop(ctx, _PickupChoice.keepPin),
              child: Text(
                'تأكيد النقطة',
                style: AppStyle.styleMedium14.copyWith(
                  color: AppColors.primaryOrange,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// Re-quotes the fare after the pickup moved to the rider's GPS. Returns
  /// true when the price is unchanged or the rider accepts the new one.
  Future<bool> _confirmRequote(
    LocationModel from,
    LocationModel to,
    double shownPrice,
  ) async {
    final tripCubit = context.read<TripCubit>();
    final newPrice = await tripCubit.getFareQuote(from: from, to: to);
    if (!mounted) return false;
    if (newPrice == null) {
      errorToast(context, 'خطأ', 'تعذر تحديد السعر، حاول مرة أخرى');
      return false;
    }
    if ((newPrice * 2).floor() == (shownPrice * 2).floor()) return true;

    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => Directionality(
        textDirection: TextDirection.rtl,
        child: AlertDialog(
          title: Text('تم تحديث السعر', style: AppStyle.styleMedium18),
          content: Text(
            'سعر الرحلة من موقعك الحالي ${formatEgp(newPrice)} ج.م',
            style: AppStyle.styleRegular14,
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: Text('إلغاء', style: AppStyle.styleMedium14),
            ),
            TextButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: Text(
                'تأكيد',
                style: AppStyle.styleMedium14.copyWith(
                  color: AppColors.primaryOrange,
                ),
              ),
            ),
          ],
        ),
      ),
    );
    return ok ?? false;
  }

  BitmapDescriptor? _customMarkerIcon;
  BitmapDescriptor? _fakeScooterIcon;
  Offset? _etaBubblePosition;
  Timer? _cameraMoveDebounce;
  CameraPosition initpos = const CameraPosition(
    target: LatLng(26.054134995477042, 32.78656324551554),
    zoom: 15,
  );

  static final LatLngBounds egyptBounds = LatLngBounds(
    southwest: const LatLng(22.0, 25.0), // جنوب غرب مصر
    northeast: const LatLng(31.7, 36.9), // شمال شرق مصر
  );

  final Completer<VgoMapController> completer = Completer();
  VgoMapController? controller;
  int status = 0;
  // Set when the rider cancels himself, so the server's echo isn't toasted.
  DateTime? _selfCancelAt;
  double rating = 0.0;
  // Payment method chosen on the confirm screen, before searching: 'Cash'/'Visa'.
  String _selectedPaymentMethod = 'Cash';
  // Map-pin picker: when set ('from'/'to') a fixed pin sits at the map centre and
  // a confirm bar replaces the search sheet. _cameraTarget tracks the live centre.
  String? _pinMode;
  LatLng? _cameraTarget;
  bool _isLocationPermissionChecking = true;
  bool _isLocationPermissionGranted = false;
  // Uber-style camera follow during an active trip. Auto-follow pauses for a few
  // seconds after the rider drags/zooms by hand; `_programmaticCameraMove` lets
  // us tell our own animations apart from those manual gestures.
  DateTime? _manualPanUntil;
  bool _programmaticCameraMove = false;

  // Captain marker glides between live updates instead of jumping. Only the
  // map listens to it, so the ~20 fps animation doesn't rebuild the sheet.
  final ValueNotifier<LatLng?> _captainShown = ValueNotifier(null);
  LatLng? _captainFrom;
  LatLng? _captainTo;
  DateTime _captainGlideStart = DateTime.now();
  Duration _captainGlideDuration = Duration.zero;
  DateTime? _lastCaptainFixAt;
  Timer? _captainGlideTimer;

  void _glideCaptainTo(LatLng to) {
    final now = DateTime.now();
    // Spread the move over roughly the gap between captain updates.
    final gap = _lastCaptainFixAt == null
        ? 0
        : now.difference(_lastCaptainFixAt!).inMilliseconds.clamp(500, 3000);
    _lastCaptainFixAt = now;
    _captainFrom = _captainShown.value ?? to;
    _captainTo = to;
    _captainGlideStart = now;
    _captainGlideDuration = Duration(milliseconds: gap);
    _captainGlideTimer ??= Timer.periodic(
      const Duration(milliseconds: 50),
      (_) => _captainGlideTick(),
    );
  }

  void _captainGlideTick() {
    final from = _captainFrom, to = _captainTo;
    if (!mounted || from == null || to == null) return;
    final total = _captainGlideDuration.inMilliseconds;
    final elapsed = DateTime.now()
        .difference(_captainGlideStart)
        .inMilliseconds;
    final t = total <= 0 ? 1.0 : (elapsed / total).clamp(0.0, 1.0);
    _captainShown.value = LatLng(
      from.latitude + (to.latitude - from.latitude) * t,
      from.longitude + (to.longitude - from.longitude) * t,
    );
    if (t >= 1) {
      _captainGlideTimer?.cancel();
      _captainGlideTimer = null;
    }
  }

  void _resetCaptainGlide() {
    _captainGlideTimer?.cancel();
    _captainGlideTimer = null;
    _lastCaptainFixAt = null;
    _captainShown.value = null;
  }

  @override
  void initState() {
    super.initState();

    if (widget.currentTrip != null) {
      context.read<RealTimeTripCubit>().updateTripStatus(
        widget.currentTrip!.tripStatus,
      );
      status = -1;
      context.read<MapBloc>().add(SetTripForClient(trip: widget.currentTrip!));

      if (widget.currentTrip?.tripStatus == 'Pending' && status != 0) {
        context.read<MapBloc>().add(GenerateFakeScooters());
      } else if (widget.currentTrip?.tripStatus == 'InProgress') {
        context.read<MapBloc>().add(ClearFakeScooters());
      }

      if (widget.currentTrip?.tripStatus == 'InProgress') {
        final mapBloc = context.read<MapBloc>();

        Future.delayed(const Duration(milliseconds: 500), () async {
          final dest = mapBloc.state.toLocation;
          final current = mapBloc.state.currentLocation;

          if (dest != null && current != null) {
            // 1️⃣ احسب ETA الحالي من السيرفر
            final eta = await mapBloc.mapRepo
                .getEstimatedTimeOfArrivalWithDistance(current, dest);

            if (eta != null) {
              mapBloc.add(UpdateRemainingTime(eta.eta)); // ⬅️ خزّن ETA
            }

            // 2️⃣ ابدأ تتبع الوقت ومكان السيارة
            mapBloc.startEtaTracking(dest);
          }
        });
      }
    }
    _loadCustomMarker();
    _loadFakeScooterMarker();
    _checkInitialLocation();
    if (kDebugTrackingSim) _scheduleTrackingSim();
  }

  // TEMP(debug): wait until we have a location + destination, then drive a fake
  // Accepted→InProgress trip with a moving captain to verify live tracking.
  void _scheduleTrackingSim() {
    int tries = 0;
    Timer.periodic(const Duration(milliseconds: 800), (t) {
      tries++;
      if (!mounted || tries > 30) {
        t.cancel();
        return;
      }
      final s = context.read<MapBloc>().state;
      if (s.currentLocation != null) {
        t.cancel();
        _runTrackingSim();
      }
    });
  }

  // TEMP(debug): scripted trip used only for on-device verification.
  Future<void> _runTrackingSim() async {
    final mapBloc = context.read<MapBloc>();
    final tripCubit = context.read<RealTimeTripCubit>();
    final from = mapBloc.state.fromLocation ?? mapBloc.state.currentLocation;
    if (from == null) return;
    var to = mapBloc.state.toLocation;
    if (to == null) {
      // No destination chosen → synthesize one ~4 km NE so the trip can run.
      to = LocationModel(
        latitude: from.latitude + 0.035,
        longitude: from.longitude + 0.025,
      );
      mapBloc.add(SelectLocationFromMap(location: to, isFrom: false));
    }
    setState(() => status = 2); // show the trip UI, not the search sheet

    // Phase 1 — Accepted: captain approaches the pickup from ~2 km away.
    tripCubit.updateTripStatus('Accepted');
    final startLat = from.latitude - 0.018;
    final startLng = from.longitude - 0.018;
    for (var i = 0; i <= 6; i++) {
      if (!mounted) return;
      final t = i / 6;
      tripCubit.debugInjectDriverLocation(
        startLat + (from.latitude - startLat) * t,
        startLng + (from.longitude - startLng) * t,
      );
      await Future.delayed(const Duration(milliseconds: 1600));
    }

    // Phase 2 — InProgress: captain drives from pickup to the destination.
    if (!mounted) return;
    tripCubit.updateTripStatus('InProgress');
    for (var i = 0; i <= 8; i++) {
      if (!mounted) return;
      final t = i / 8;
      tripCubit.debugInjectDriverLocation(
        from.latitude + (to.latitude - from.latitude) * t,
        from.longitude + (to.longitude - from.longitude) * t,
      );
      await Future.delayed(const Duration(milliseconds: 1600));
    }
  }

  Future<void> _checkInitialLocation() async {
    setState(() {
      _isLocationPermissionChecking = true;
    });

    final bool granted = await LocationHelper.checkLocationRequirements(
      context,
    );

    if (mounted) {
      setState(() {
        _isLocationPermissionGranted = granted;
        _isLocationPermissionChecking = false;
      });
    }
  }

  @override
  void dispose() {
    _cameraMoveDebounce?.cancel();
    _captainGlideTimer?.cancel();
    _captainShown.dispose();
    controller?.dispose();
    super.dispose();
  }

  Future<void> _loadCustomMarker() async {
    _customMarkerIcon = await BitmapDescriptor.asset(
      const ImageConfiguration(size: Size(45, 45)),
      'assets/images/scooter_marker.png',
    );
  }

  Future<void> _loadFakeScooterMarker() async {
    _fakeScooterIcon = await BitmapDescriptor.asset(
      const ImageConfiguration(size: Size(45, 45)),
      'assets/images/scooter_image.png',
    );
  }

  Future<void> _updateEtaBubblePosition(MapState state) async {
    if (!mounted) return;
    if (controller == null || state.routePoints.isEmpty) {
      if (_etaBubblePosition != null) {
        setState(() => _etaBubblePosition = null);
      }
      return;
    }

    try {
      final midpoint = _getMidpoint(state.routePoints);
      final screenPoint = await controller!.getScreenCoordinate(midpoint);

      // تحويل من physical pixels إلى logical pixels
      final dpr = MediaQuery.of(context).devicePixelRatio;
      final dx = screenPoint.x.toDouble() / dpr;
      final dy = screenPoint.y.toDouble() / dpr;

      // اضبط الإزاحة عشان تكون الفقاعة فوق الخط وبمنتصف العرض تقريبًا
      const bubbleWidth = 100.0; // عدّل لو بتغير تصميم الفقاعة
      const bubbleHeight = 44.0;
      final left = dx - bubbleWidth / 2;
      final top = dy - bubbleHeight - 10; // شوية مسافة فوق الخط

      setState(() {
        _etaBubblePosition = Offset(
          left.clamp(
            8.0,
            MediaQuery.of(context).size.width - 8.0 - bubbleWidth,
          ),
          top.clamp(
            8.0,
            MediaQuery.of(context).size.height - 8.0 - bubbleHeight,
          ),
        );
      });
    } catch (e) {
      log('updateEtaBubblePosition error: $e');
    }
  }

  Set<Marker> _buildMarkers(MapState state) {
    final markers = <Marker>{};
    final tripStatus = context.read<RealTimeTripCubit>().state.tripStatus;
    // Once the ride is in progress the rider is in the car, so the pickup pin is
    // just clutter — Uber shows only the moving car + the destination.
    if (state.fromLocation != null && tripStatus != 'InProgress') {
      markers.add(
        Marker(
          markerId: const MarkerId('from'),
          position: LatLng(
            state.fromLocation!.latitude,
            state.fromLocation!.longitude,
          ),
          infoWindow: InfoWindow(
            title: 'موقع الانطلاق',
            snippet: state.fromAddress,
          ),
          icon: BitmapDescriptor.defaultMarkerWithHue(
            BitmapDescriptor.hueGreen,
          ),
        ),
      );
    }

    if (state.currentLocation != null && status == 2) {
      markers.add(
        Marker(
          markerId: const MarkerId('current'),
          position: LatLng(
            state.currentLocation!.latitude,
            state.currentLocation!.longitude,
          ),
          infoWindow: InfoWindow(
            title: 'موقعك الحالي',
            snippet: state.currentAddress,
          ),
          icon: _customMarkerIcon!,
        ),
      );
    }

    if (state.toLocation != null) {
      markers.add(
        Marker(
          markerId: const MarkerId('to'),
          position: LatLng(
            state.toLocation!.latitude,
            state.toLocation!.longitude,
          ),
          infoWindow: InfoWindow(title: 'الوجهة', snippet: state.toAddress),
          icon: BitmapDescriptor.defaultMarkerWithHue(BitmapDescriptor.hueRed),
        ),
      );
    }

    // Live captain marker during an active trip.
    if (state.driverLocation != null) {
      markers.add(
        Marker(
          markerId: const MarkerId('captain'),
          position:
              _captainShown.value ??
              LatLng(
                state.driverLocation!.latitude,
                state.driverLocation!.longitude,
              ),
          infoWindow: const InfoWindow(title: 'الكابتن'),
          icon:
              _fakeScooterIcon ??
              BitmapDescriptor.defaultMarkerWithHue(BitmapDescriptor.hueAzure),
          anchor: const Offset(0.5, 0.5),
        ),
      );
    }

    if (status != 0 && status != 1 && tripStatus == 'Pending') {
      for (var i = 0; i < state.fakeScooterLocations.length; i++) {
        final loc = state.fakeScooterLocations[i];
        markers.add(
          Marker(
            markerId: MarkerId('fake_scooter_$i'),
            position: LatLng(loc.latitude, loc.longitude),
            icon: _fakeScooterIcon ?? BitmapDescriptor.defaultMarker,
            anchor: const Offset(0.5, 0.5),
          ),
        );
      }
    }

    return markers;
  }

  Set<Polyline> _buildPolylines(MapState state) {
    final Set<Polyline> set = {};

    // Show a single line. Prefer the live captain route (captain → pickup, then
    // captain → destination) once it exists; otherwise the planned trip route.
    // Drawing both at once made two overlapping lines appear on the map.
    if (state.routeDriverToPickup.isNotEmpty) {
      set.add(
        Polyline(
          polylineId: const PolylineId('driverRoute'),
          points: state.routeDriverToPickup,
          color: Colors.blueAccent,
          width: 5,
          startCap: Cap.roundCap,
          endCap: Cap.roundCap,
          zIndex: 3,
        ),
      );
    } else if (state.routePoints.isNotEmpty) {
      set.add(
        Polyline(
          polylineId: const PolylineId('route'),
          points: state.routePoints,
          color: AppColors.primary,
          width: 4,
          startCap: Cap.roundCap,
          endCap: Cap.roundCap,
          zIndex: 2,
        ),
      );
    }

    return set;
  }

  Future<void> _setPickupToCurrent() async {
    final mapBloc = context.read<MapBloc>();
    final current = mapBloc.state.currentLocation;

    if (current == null) {
      errorToast(context, 'خطأ', 'لم يتم تحديد موقعك الحالي.');
      return;
    }
    mapBloc.add(SelectLocationFromMap(location: current, isFrom: true));

    // انتظر (بـ timeout) لحد ما يتحدّث الـ fromLocation في الـ bloc.
    final updated = await mapBloc.stream
        .firstWhere((s) => s.fromLocation != null, orElse: () => mapBloc.state)
        .timeout(const Duration(seconds: 6), onTimeout: () => mapBloc.state);

    // استخدم from من الـ bloc لو متوفر، وإلا استعمل current كـ fallback
    final from = updated.fromLocation ?? current;

    // إذا في toLocation اطلب حساب المسار، وإلا حرك الكاميرا إلى from فقط
    final to = updated.toLocation;
    if (to != null) {
      // (اختياري) امسح المسار القديم لو أردت إظهار حالة التحميل في الواجهة
      // mapBloc.add(ClearRoute());

      // اطلب حساب المسار مرة واحدة
      mapBloc.add(CalculateRoute(fromLocation: from, toLocation: to));

      // انتظر وصول routePoints (مع timeout). إذا لم تأتي نعمل fallback لاستخدام from/to
      final stateWithRoute = await mapBloc.stream
          .firstWhere(
            (s) => s.routePoints.isNotEmpty,
            orElse: () => mapBloc.state,
          )
          .timeout(const Duration(seconds: 6), onTimeout: () => mapBloc.state);

      List<LatLng> points;
      if (stateWithRoute.routePoints.isNotEmpty) {
        points = List<LatLng>.from(stateWithRoute.routePoints);
      } else {
        // fallback: استخدم from & to لعمل bounds
        points = [
          LatLng(from.latitude, from.longitude),
          LatLng(to.latitude, to.longitude),
        ];
      }

      // احسب bounds
      final bounds = _computeBounds(points);

      if (mounted) {
        // padding احتياطي — عدّله أو مرر bottomSheetKey لو عندك لقياس الـ bottom sheet
        final padding = 24.0 + MediaQuery.of(context).size.height * 0.28;
        // حرك الكاميرا بأمان
        try {
          if (controller != null) {
            await controller!.animateCamera(
              CameraUpdate.newLatLngBounds(bounds, padding),
            );
          }
        } catch (e) {
          // fallback center + zoom
          log('newLatLngBounds failed: $e');
          final centerLat =
              points.map((p) => p.latitude).reduce((a, b) => a + b) /
              points.length;
          final centerLng =
              points.map((p) => p.longitude).reduce((a, b) => a + b) /
              points.length;
          try {
            if (controller != null) {
              await controller!.animateCamera(
                CameraUpdate.newLatLngZoom(LatLng(centerLat, centerLng), 13),
              );
            }
          } catch (e2) {
            log('fallback animateCamera failed: $e2');
          }
        }
      } else {
        // لا توجد وجهة بعد، فقط نحرك الكاميرا إلى الـ from
        try {
          if (controller != null) {
            await controller!.animateCamera(
              CameraUpdate.newLatLngZoom(
                LatLng(from.latitude, from.longitude),
                16,
              ),
            );
          }
        } catch (e) {
          log('animate to from failed: $e');
        }
      }
    }
  }

  LatLngBounds _computeBounds(List<LatLng> pts) {
    double minLat = pts.first.latitude;
    double maxLat = pts.first.latitude;
    double minLng = pts.first.longitude;
    double maxLng = pts.first.longitude;

    for (final p in pts) {
      if (p.latitude < minLat) minLat = p.latitude;
      if (p.latitude > maxLat) maxLat = p.latitude;
      if (p.longitude < minLng) minLng = p.longitude;
      if (p.longitude > maxLng) maxLng = p.longitude;
    }

    return LatLngBounds(
      southwest: LatLng(minLat, minLng),
      northeast: LatLng(maxLat, maxLng),
    );
  }

  LatLng _getMidpoint(List<LatLng> points) {
    if (points.isEmpty) return const LatLng(0, 0);
    final midIndex = (points.length / 2).floor();
    return points[midIndex];
  }

  // True while the rider is manually inspecting the map (recently panned/zoomed).
  bool get _autoFollowPaused =>
      _manualPanUntil != null && DateTime.now().isBefore(_manualPanUntil!);

  /// Keep the camera framed on what matters for the current ride stage, the way
  /// Uber does: captain → pickup while he's on the way, captain → destination
  /// once the ride is in progress. No-op outside an active ride, or (unless
  /// [force]d, e.g. on a status change) while the rider is panning by hand.
  Future<void> _followTripCamera(
    String tripStatus, {
    LocationModel? driverOverride,
    bool force = false,
  }) async {
    if (controller == null) return;
    if (!force && _autoFollowPaused) return;
    if (force) _manualPanUntil = null;

    final mapState = context.read<MapBloc>().state;
    final driver = driverOverride ?? mapState.driverLocation;
    final from = mapState.fromLocation;
    final to = mapState.toLocation;

    final List<LatLng> pts = [];
    void add(LocationModel? l) {
      if (l != null) pts.add(LatLng(l.latitude, l.longitude));
    }

    if (tripStatus == 'InProgress') {
      // Follow the captain (the car the rider is in) toward the destination.
      add(driver ?? mapState.currentLocation);
      add(to);
    } else if (tripStatus == 'Accepted' || tripStatus == 'Arrived') {
      // Captain heading to the pickup point.
      add(driver);
      add(from);
      // No captain fix yet → frame the planned pickup→destination route instead.
      if (driver == null) add(to);
    } else {
      return;
    }

    // Include the live route geometry (or the planned route) for tighter framing
    // so the whole path stays on screen, not just the two endpoints.
    final route = mapState.routeDriverToPickup.isNotEmpty
        ? mapState.routeDriverToPickup
        : mapState.routePoints;
    pts.addAll(route);

    if (pts.isEmpty) return;

    log(
      'followTripCamera: status=$tripStatus pts=${pts.length} '
      'driver=${driver != null} paused=$_autoFollowPaused force=$force',
    );
    _programmaticCameraMove = true;
    try {
      if (pts.length == 1) {
        await controller!.animateCamera(
          CameraUpdate.newLatLngZoom(pts.first, 16),
        );
      } else {
        // Leave room so the route isn't hidden behind the bottom sheet.
        final padding = MediaQuery.of(context).size.height * 0.20;
        await controller!.animateCamera(
          CameraUpdate.newLatLngBounds(_computeBounds(pts), padding),
        );
      }
    } catch (e) {
      log('followTripCamera failed: $e');
    } finally {
      _programmaticCameraMove = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      extendBodyBehindAppBar: true,
      appBar: appBarLeading(context),
      body: _isLocationPermissionChecking
          ? const CustomLoadingWidget()
          : !_isLocationPermissionGranted
          ? _buildPermissionDeniedState()
          : BlocBuilder<MapBloc, MapState>(
              builder: (context, state) {
                return state.currentLocation == null
                    ? const CustomLoadingWidget()
                    : Stack(
                        children: [
                          // Forward live captain location → MapBloc to move the
                          // marker + redraw the captain's route. Target is the
                          // destination once the ride is in progress, else pickup.
                          BlocListener<RealTimeTripCubit, RealTimeTripState>(
                            listenWhen: (p, c) =>
                                c.status.isDriverLocationReceived,
                            listener: (context, tripState) {
                              if (tripState.driverLat == null ||
                                  tripState.driverLng == null) {
                                return;
                              }
                              final mapBloc = context.read<MapBloc>();
                              final target =
                                  tripState.tripStatus == 'InProgress'
                                  ? mapBloc.state.toLocation
                                  : mapBloc.state.fromLocation;
                              final driverLoc = LocationModel(
                                latitude: tripState.driverLat!,
                                longitude: tripState.driverLng!,
                              );
                              mapBloc.add(
                                UpdateDriverLocation(
                                  driverLocation: driverLoc,
                                  target: target,
                                ),
                              );
                              _glideCaptainTo(
                                LatLng(driverLoc.latitude, driverLoc.longitude),
                              );
                              // Re-frame the camera so the moving captain (and the
                              // live route) stay on screen — the whole point of
                              // live tracking. Respects a manual pan.
                              _followTripCamera(
                                tripState.tripStatus,
                                driverOverride: driverLoc,
                              );
                            },
                            child: const SizedBox.shrink(),
                          ),
                          ValueListenableBuilder<LatLng?>(
                            valueListenable: _captainShown,
                            builder: (context, _, __) => VgoMap(
                              cameraTargetBounds: CameraTargetBounds(
                                egyptBounds,
                              ),
                              minMaxZoomPreference: const MinMaxZoomPreference(
                                6,
                                18,
                              ),
                              trafficEnabled: false,
                              myLocationEnabled: true,
                              padding: const EdgeInsets.only(top: 30),
                              myLocationButtonEnabled: false,
                              zoomControlsEnabled: false,
                              initialCameraPosition: initpos,
                              polylines: _buildPolylines(state),
                              markers: _buildMarkers(state),
                              onTap: (latLng) {
                                context.read<MapBloc>().add(
                                  SelectLocationFromMap(
                                    location: LocationModel(
                                      latitude: latLng.latitude,
                                      longitude: latLng.longitude,
                                    ),
                                    isFrom: state.isFromFieldFocused,
                                  ),
                                );
                              },
                              onCameraMoveStarted: () {
                                // A real drag/zoom (not one of our own animations)
                                // pauses auto-follow for a few seconds so the rider
                                // can look around without the camera yanking back.
                                if (!_programmaticCameraMove) {
                                  _manualPanUntil = DateTime.now().add(
                                    const Duration(seconds: 6),
                                  );
                                }
                              },
                              onCameraMove: (pos) {
                                // Track the live centre for the pin picker.
                                _cameraTarget = pos.target;
                                // نتجنّب عمل update في كل فريم — نستخدم debounce
                                _cameraMoveDebounce?.cancel();
                                _cameraMoveDebounce = Timer(
                                  const Duration(milliseconds: 250),
                                  () {
                                    _updateEtaBubblePosition(
                                      context.read<MapBloc>().state,
                                    );
                                  },
                                );
                              },
                              onCameraIdle: () {
                                _updateEtaBubblePosition(
                                  context.read<MapBloc>().state,
                                );
                              },
                              onMapCreated: (map) {
                                if (!completer.isCompleted)
                                  completer.complete(map);
                                controller = map;
                                if (context
                                        .read<MapBloc>()
                                        .state
                                        .currentLocation !=
                                    null) {
                                  final cur = context
                                      .read<MapBloc>()
                                      .state
                                      .currentLocation!;
                                  controller!.animateCamera(
                                    CameraUpdate.newLatLngZoom(
                                      LatLng(cur.latitude, cur.longitude),
                                      16,
                                    ),
                                  );
                                }
                              },
                            ),
                          ),

                          // App Review guideline 4: on iPhone the rider can always
                          // open the trip (or where they are) in Apple Maps.
                          if (_pinMode == null && Platform.isIOS)
                            Positioned(
                              top: MediaQuery.paddingOf(context).top +
                                  kToolbarHeight +
                                  8,
                              left: 12,
                              child: _appleMapsButton(state),
                            ),

                          // Centre pin overlay while picking a point on the map.
                          if (_pinMode != null)
                            IgnorePointer(
                              child: Align(
                                child: Padding(
                                  // Lift the icon so its tip marks the exact centre.
                                  padding: const EdgeInsets.only(bottom: 40),
                                  child: Icon(
                                    Icons.location_on,
                                    size: 48,
                                    color: _pinMode == 'from'
                                        ? Colors.green
                                        : Colors.red,
                                  ),
                                ),
                              ),
                            ),
                          if (_pinMode != null)
                            _pinConfirmBar(context, state)
                          else
                            clientMapBottomSheet(state, status),
                        ],
                      );
              },
            ),
    );
  }

  /// Opens the native Apple Maps app: directions from the pickup to the
  /// destination when both are set, otherwise the rider's own location.
  Widget _appleMapsButton(MapState state) {
    return Material(
      color: AppColors.darkGrey,
      borderRadius: BorderRadius.circular(24),
      elevation: 3,
      child: InkWell(
        borderRadius: BorderRadius.circular(24),
        onTap: () => _openInAppleMaps(state),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.map_outlined, color: AppColors.primary, size: 18),
              horizontalSpace(6),
              Text(
                'خرائط Apple',
                style: AppStyle.styleMedium12.copyWith(color: AppColors.white),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _openInAppleMaps(MapState state) async {
    String point(LocationModel l) => '${l.latitude},${l.longitude}';
    final from = state.fromLocation ?? state.currentLocation;
    final to = state.toLocation;
    final Uri uri;
    if (from != null && to != null) {
      uri = Uri.https('maps.apple.com', '/', {
        'saddr': point(from),
        'daddr': point(to),
        'dirflg': 'd',
      });
    } else if (from != null) {
      uri = Uri.https('maps.apple.com', '/', {'ll': point(from), 'q': 'موقعي'});
    } else {
      uri = Uri.https('maps.apple.com', '/');
    }
    final opened = await launchUrl(uri, mode: LaunchMode.externalApplication);
    if (!opened && mounted) {
      errorToast(context, 'تنبيه', 'مش قادرين نفتح خرائط Apple.');
    }
  }

  Widget _buildPermissionDeniedState() {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24.0),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            const Icon(
              Icons.location_off_outlined,
              size: 80,
              color: AppColors.primary,
            ),
            verticalSpace(20),
            Text(
              'الوصول للموقع مطلوب',
              style: AppStyle.styleBold20.copyWith(color: AppColors.white),
              textAlign: TextAlign.center,
            ),
            verticalSpace(10),
            Text(
              'لرؤية السائقين القريبين وتحديد نقطة الالتقاء، يرجى تفعيل إذن الوصول للموقع.',
              style: AppStyle.styleMedium14.copyWith(
                color: AppColors.lightGrey,
              ),
              textAlign: TextAlign.center,
            ),
            verticalSpace(30),
            CustomButton(
              text: 'تفعيل إذن الموقع',
              onPressed: _checkInitialLocation,
            ),
          ],
        ),
      ),
    );
  }

  Positioned clientMapBottomSheet(MapState state, int status) {
    var captainUnassigned = false;
    // Only react to the transition INTO these statuses: copyWith keeps
    // `status`, so later unrelated emits would otherwise re-show the dialog.
    var driverCancelledNow = false;
    var tripCanceledNow = false;
    return Positioned(
      bottom: 0,
      right: 0,
      left: 0,
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: BlocConsumer<RealTimeTripCubit, RealTimeTripState>(
          listenWhen: (previous, current) {
            captainUnassigned =
                (previous.tripStatus == 'Accepted' ||
                    previous.tripStatus == 'Arrived') &&
                current.tripStatus == 'Pending';
            driverCancelledNow =
                current.status.isDriverCancelledTripReceived &&
                !previous.status.isDriverCancelledTripReceived;
            tripCanceledNow =
                current.status.isTripCanceledReceived &&
                (!previous.status.isTripCanceledReceived ||
                    previous.tripStatus != current.tripStatus);
            return previous.tripStatus != current.tripStatus ||
                _buildAndLsitenWhen(current);
          },
          buildWhen: (previous, current) =>
              previous.tripStatus != current.tripStatus ||
              _buildAndLsitenWhen(current),
          listener: (context, tripState) {
            final mapBloc = context.read<MapBloc>();

            // Captain reported a refused Visa payment: the trip is closed on
            // the server, so leave the locked payment screen.
            if (tripState.status.isTripPaymentRefused) {
              mapBloc.stopEtaTracking();
              mapBloc.add(ClearDriverLocation());
              _resetCaptainGlide();
              warningToast(
                context,
                'لم يتم دفع الرحلة',
                tripState.errorMessage,
              );
              if (Navigator.of(context).canPop()) context.pop();
              return;
            }

            // The captain cancelled: the trip is back to searching. Clear the
            // captain from the map and tell the rider, no restart needed.
            if (tripState.status.isDriverCancelledTripReceived) {
              if (!driverCancelledNow) return;
              mapBloc.stopEtaTracking();
              mapBloc.add(ClearDriverLocation());
              _resetCaptainGlide();
              if (this.status == 0 || this.status == 1) {
                setState(() => this.status = -1);
              }
              showDialog<void>(
                context: context,
                builder: (ctx) => AlertDialog(
                  title: const Text('الكابتن ألغى الرحلة'),
                  content: Text(tripState.errorMessage),
                  actions: [
                    TextButton(
                      onPressed: () => Navigator.of(ctx).pop(),
                      child: const Text('حسنًا'),
                    ),
                  ],
                ),
              );
              return;
            }

            // The server cancelled the trip (admin, or no captain for 10 min):
            // leave the searching screen and show why.
            if (tripState.status.isTripCanceledReceived &&
                AppConstants.kRole != 'Driver') {
              if (!tripCanceledNow) return;
              mapBloc.stopEtaTracking();
              mapBloc.add(ClearDriverLocation());
              mapBloc.add(ClearFakeScooters());
              _resetCaptainGlide();
              final selfCancelled =
                  _selfCancelAt != null &&
                  DateTime.now().difference(_selfCancelAt!) <
                      const Duration(seconds: 10);
              if (!selfCancelled) {
                warningToast(context, 'تم إلغاء الرحلة', tripState.errorMessage);
              }
              context.read<RealTimeTripCubit>().updateTripStatus('Pending');
              setState(() => this.status = 0);
              return;
            }

            // Recover the trip screen after an app restart / leaving the map:
            // when the server re-sends our current trip, restore the route and
            // switch out of the search view so the user can continue/end/pay it.
            if (tripState.status.isCurrentTripReceived &&
                tripState.currentTrip != null) {
              final ct = tripState.currentTrip!;
              const active = [
                'Pending',
                'Accepted',
                'Arrived',
                'InProgress',
                'Completed',
              ];
              if (active.contains(ct.tripStatus)) {
                mapBloc.add(SetTripForClient(trip: ct));
                if (status != 2) setState(() => status = 2);
              }
            }

            // لما الرحلة تبدأ (InProgress) نبدأ تتبع ETA إذا في toLocation
            if (tripState.tripStatus == 'InProgress') {
              final dest = mapBloc.state.toLocation;
              if (dest != null && mapBloc.state.currentLocation != null) {
                mapBloc.startEtaTracking(dest);
              }
              // Flip the live route to the destination immediately (don't wait
              // for the next captain GPS tick) and re-frame on car→drop-off.
              final lastDriver = mapBloc.state.driverLocation;
              if (dest != null && lastDriver != null) {
                mapBloc.add(
                  UpdateDriverLocation(
                    driverLocation: lastDriver,
                    target: dest,
                  ),
                );
              }
              _followTripCamera('InProgress', force: true);
              setState(() => this.status = 2);
              return;
            }

            // لما الرحلة انتهت أو اتلغت، نوقف التتبع
            if (tripState.tripStatus == 'Completed' ||
                tripState.tripStatus == 'Canceled' ||
                captainUnassigned) {
              mapBloc.stopEtaTracking();
              mapBloc.add(ClearDriverLocation());
              _resetCaptainGlide();
            }
            log(
              'Generating fake scooters & status: $status --- ${tripState.tripStatus}',
            );
            if (tripState.tripStatus == 'Pending' && status != 0) {
              mapBloc.add(GenerateFakeScooters());
            } else {
              mapBloc.add(ClearFakeScooters());
            }

            // Captain assigned / arrived: frame the captain→pickup route (falls
            // back to the planned route until his first live GPS fix arrives).
            if (tripState.tripStatus == 'Accepted' ||
                tripState.tripStatus == 'Arrived') {
              _followTripCamera(tripState.tripStatus, force: true);
            }
            if (tripState.status.isTripStartedForClientReceived) {
              setState(() => this.status = 2);
            }
          },
          builder: (context, tripState) {
            if (status == 0) {
              return searchInputsSection(state, context);
            } else if (status == 1) {
              return showTripDetailsSection();
            } else if (tripState.tripStatus == 'Pending') {
              return waitingAssignDriverSection();
            } else if (tripState.tripStatus == 'Accepted') {
              final ct = tripState.currentTrip ?? widget.currentTrip;
              final isFreeRide = ct?.isFreeRide == true || tripState.isFreeRide;
              final isVisa =
                  !isFreeRide &&
                  (ct?.paymentMethod ?? 'Cash').toLowerCase() == 'visa';
              // Prompt visa riders to pay early (while the captain is en route).
              // Cash riders settle with the captain at the end — no early prompt.
              return isVisa
                  ? Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        paymentOptionsSection(
                          context,
                          tripState,
                          currentTrip: ct,
                          clientSelectedMethod: _selectedPaymentMethod,
                        ),
                        verticalSpace(10),
                        acceptedAssignDriverSection(context),
                      ],
                    )
                  : acceptedAssignDriverSection(context);
            } else if (tripState.tripStatus == 'Arrived') {
              return arrivedDriverSection(
                tripState,
                context,
                currentTrip: tripState.currentTrip ?? widget.currentTrip,
                paymentMethod: _tripPaymentMethod(tripState),
              );
            } else if (tripState.tripStatus == 'InProgress') {
              final remainingTime = context
                  .watch<MapBloc>()
                  .state
                  .remainingTime;
              log(
                'InProgress - remainingTime-----------------------------: $remainingTime',
              );
              return startTripSection(
                state,
                tripState,
                context,
                currentTrip: tripState.currentTrip ?? widget.currentTrip,
                paymentMethod: _tripPaymentMethod(tripState),
              );
            } else if (tripState.tripStatus == 'Completed') {
              return endTripWidgetSection(tripState, context);
            } else if (tripState.tripStatus == 'Canceled') {
              return showTripDetailsSection();
            } else {
              return const SizedBox.shrink();
            }
          },
        ),
      ),
    );
  }

  // Enter map-pin mode for the given field and centre the map on its current
  // point (if any) so the user starts from a sensible place.
  Future<void> _startPinMode(BuildContext context, bool isFrom) async {
    context.read<MapBloc>().add(ToggleFieldFocus(isFrom: isFrom));
    final mapState = context.read<MapBloc>().state;
    final existing = isFrom ? mapState.fromLocation : mapState.toLocation;
    final start = existing ?? mapState.currentLocation;
    if (start != null) {
      _cameraTarget = LatLng(start.latitude, start.longitude);
      if (controller != null) {
        await controller!.animateCamera(
          CameraUpdate.newLatLngZoom(_cameraTarget!, 16),
        );
      }
    }
    setState(() => _pinMode = isFrom ? 'from' : 'to');
  }

  // Bottom bar shown during map-pin mode: confirm the centred point or cancel.
  Widget _pinConfirmBar(BuildContext context, MapState state) {
    final isFrom = _pinMode == 'from';
    return Positioned(
      bottom: 0,
      right: 0,
      left: 0,
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Container(
          padding: const EdgeInsets.all(12),
          decoration: const BoxDecoration(
            color: AppColors.darkGrey,
            borderRadius: BorderRadius.all(Radius.circular(18)),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                isFrom
                    ? 'حرّك الخريطة لتحديد نقطة الانطلاق'
                    : 'حرّك الخريطة لتحديد نقطة الوصول',
                textAlign: TextAlign.center,
                style: AppStyle.styleMedium14.copyWith(color: AppColors.white),
              ),
              verticalSpace(12),
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton(
                      style: OutlinedButton.styleFrom(
                        side: const BorderSide(color: AppColors.primary),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(50),
                        ),
                        minimumSize: const Size(0, 48),
                      ),
                      onPressed: () => setState(() => _pinMode = null),
                      child: Text(
                        'إلغاء',
                        style: AppStyle.styleMedium14.copyWith(
                          color: AppColors.primary,
                        ),
                      ),
                    ),
                  ),
                  horizontalSpace(10),
                  Expanded(
                    child: CustomButton(
                      height: 48,
                      text: 'تأكيد الموقع',
                      onPressed: () {
                        final target =
                            _cameraTarget ??
                            (state.currentLocation != null
                                ? LatLng(
                                    state.currentLocation!.latitude,
                                    state.currentLocation!.longitude,
                                  )
                                : null);
                        if (target == null) return;
                        context.read<MapBloc>().add(
                          SelectLocationFromMap(
                            location: LocationModel(
                              latitude: target.latitude,
                              longitude: target.longitude,
                            ),
                            isFrom: isFrom,
                          ),
                        );
                        setState(() => _pinMode = null);
                      },
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget searchInputsSection(MapState state, BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(10),
      decoration: const BoxDecoration(
        color: AppColors.darkGrey,
        borderRadius: BorderRadius.all(Radius.circular(18)),
        boxShadow: [
          BoxShadow(
            color: Colors.black54,
            blurRadius: 12,
            offset: Offset(0, 2),
          ),
        ],
      ),
      child: Column(
        children: [
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 5),
            decoration: const BoxDecoration(
              color: AppColors.lightWhite,
              borderRadius: BorderRadius.all(Radius.circular(14)),
            ),
            child: Column(
              children: [
                Container(
                  decoration: BoxDecoration(
                    color: state.isFromFieldFocused
                        ? AppColors.primary.withValues(alpha: 0.1)
                        : null,
                    border: state.isFromFieldFocused
                        ? Border.all(color: AppColors.primary)
                        : null,
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: ListTile(
                    onTap: () {
                      context.read<MapBloc>().add(
                        ToggleFieldFocus(isFrom: true),
                      );
                    },

                    contentPadding: const EdgeInsets.symmetric(horizontal: 4),
                    horizontalTitleGap: 14,
                    leading: const Icon(
                      Icons.location_on_sharp,
                      color: Colors.green,
                    ),
                    title: Text(
                      "من",
                      style: AppStyle.styleMedium12.copyWith(
                        color: AppColors.lightGrey,
                      ),
                    ),
                    subtitle: Text(
                      state.fromAddress ?? 'جاري تحديد موقعك',
                      overflow: TextOverflow.ellipsis,
                      style: AppStyle.styleMedium14.copyWith(
                        color: AppColors.white,
                      ),
                    ),
                    trailing: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        IconButton(
                          tooltip: 'تحديد على الخريطة',
                          onPressed: () => _startPinMode(context, true),
                          icon: const Icon(
                            Icons.add_location_alt_outlined,
                            color: AppColors.primary,
                          ),
                        ),
                        IconButton(
                          onPressed: _setPickupToCurrent,
                          icon: const Icon(
                            Icons.my_location,
                            color: AppColors.primary,
                          ),
                        ),
                        IconButton(
                          onPressed: () async {
                            if (controller == null) return;
                            final pin = await changePickup(
                              context,
                              controller!,
                            );
                            if (pin && context.mounted) {
                              await _startPinMode(context, true);
                              return;
                            }
                            if (context.mounted) {
                              final updated = context.read<MapBloc>().state;
                              if (updated.fromLocation == null ||
                                  controller == null) {
                                // ممكن تعطي Toast هنا لو حابب
                                return;
                              }

                              // نفّذ التحريك خارج setState — await لضمان الانتهاء لو محتاج
                              await controller!.animateCamera(
                                CameraUpdate.newLatLngZoom(
                                  LatLng(
                                    updated.fromLocation!.latitude,
                                    updated.fromLocation!.longitude,
                                  ),
                                  16,
                                ),
                              );
                              setState(() {});
                            }
                          },
                          icon: const Icon(
                            HugeIcons.strokeRoundedSearch01,
                            color: AppColors.primary,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                const Divider(color: AppColors.primary, height: 10),
                Container(
                  decoration: BoxDecoration(
                    color: !state.isFromFieldFocused
                        ? AppColors.primary.withValues(alpha: 0.1)
                        : null,
                    border: !state.isFromFieldFocused
                        ? Border.all(color: AppColors.primary)
                        : null,
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: ListTile(
                    onTap: () {
                      context.read<MapBloc>().add(
                        ToggleFieldFocus(isFrom: false),
                      );
                    },
                    contentPadding: const EdgeInsets.symmetric(horizontal: 4),
                    horizontalTitleGap: 14,
                    leading: const Icon(
                      Icons.location_on_sharp,
                      color: Colors.red,
                    ),
                    title: Text(
                      "الى ",
                      style: AppStyle.styleMedium12.copyWith(
                        color: AppColors.lightGrey,
                      ),
                    ),
                    subtitle: Text(
                      state.toAddress ?? 'الي اين',
                      overflow: TextOverflow.ellipsis,
                      style: AppStyle.styleMedium14.copyWith(
                        color: AppColors.white,
                      ),
                    ),
                    trailing: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        IconButton(
                          tooltip: 'تحديد على الخريطة',
                          onPressed: () => _startPinMode(context, false),
                          icon: const Icon(
                            Icons.add_location_alt_outlined,
                            color: AppColors.primary,
                          ),
                        ),
                        IconButton(
                          onPressed: () async {
                            if (controller == null) return;
                            final pin = await goWhere(context, controller);
                            if (pin && context.mounted) {
                              await _startPinMode(context, false);
                            }
                          },
                          icon: const Icon(
                            HugeIcons.strokeRoundedSearch01,
                            color: AppColors.primary,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
          if (state.tripDuration != '') ...[
            verticalSpace(10),
            tripDurationWidget(state),
          ],

          verticalSpace(16),
          CustomButton(
            height: 50,
            text: 'طلب رحلة',
            onPressed: () {
              if (state.toLocation == null) {
                errorToast(context, 'خطأ', 'يجب تحديد نقطة الوصول');
                return;
              }
              status = 1;
              setState(() {});
            },
          ),
        ],
      ),
    );
  }

  Widget showTripDetailsSection() {
    return BlocBuilder<MapBloc, MapState>(
      builder: (context, state) {
        if (state.distanceKm == null) return const SizedBox.shrink();
        // The price always comes from the server; quote the route on screen.
        final quoteFrom = state.fromLocation ?? state.currentLocation;
        final quoteTo = state.toLocation;
        if (quoteFrom != null && quoteTo != null) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (!mounted) return;
            context.read<TripCubit>().getFareQuote(
              from: quoteFrom,
              to: quoteTo,
            );
          });
        }
        return Container(
          width: double.infinity,
          padding: const EdgeInsets.all(10),
          decoration: const BoxDecoration(
            color: AppColors.darkGrey,
            borderRadius: BorderRadius.all(Radius.circular(18)),
            boxShadow: [
              BoxShadow(
                color: Colors.black54,
                blurRadius: 12,
                offset: Offset(0, 2),
              ),
            ],
          ),
          child: Column(
            children: [
              Row(
                children: [
                  Expanded(
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: 12,
                      ),
                      decoration: const BoxDecoration(
                        color: AppColors.lightWhite,
                        borderRadius: BorderRadius.all(Radius.circular(14)),
                      ),
                      child: Column(
                        children: [
                          Text(
                            'مسافة الرحلة',
                            style: AppStyle.styleRegular14.copyWith(
                              color: AppColors.white,
                            ),
                          ),
                          verticalSpace(4),
                          Text(
                            '${state.distanceKm!.toStringAsFixed(2)} كم',
                            style: AppStyle.styleMedium16.copyWith(
                              color: AppColors.white,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                  horizontalSpace(10),
                  Expanded(
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: 12,
                      ),
                      decoration: const BoxDecoration(
                        color: AppColors.lightWhite,
                        borderRadius: BorderRadius.all(Radius.circular(14)),
                      ),
                      child: Column(
                        children: [
                          Text(
                            'مدة الرحلة',
                            style: AppStyle.styleRegular14.copyWith(
                              color: AppColors.white,
                            ),
                          ),
                          verticalSpace(4),
                          Text(
                            state.tripDuration,
                            style: AppStyle.styleMedium16.copyWith(
                              color: AppColors.white,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),

              verticalSpace(10),
              BlocConsumer<TripCubit, TripState>(
                listener: (context, tripState) {
                  if (tripState.status.isFareQuoteSuccess) {
                    final quote = tripState.fareQuote;
                    if (quote != null) {
                      context.read<RealTimeTripCubit>().setFareQuote(quote);
                    } else {
                      context.read<RealTimeTripCubit>().setTripPrice(
                        tripState.tripPrice,
                      );
                    }
                  }
                },
                builder: (context, tripState) {
                  if (tripState.status.isFareQuoteSuccess) {
                    return Column(
                      children: [
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 16,
                          ),
                          decoration: const BoxDecoration(
                            color: AppColors.lightWhite,
                            borderRadius: BorderRadius.all(Radius.circular(14)),
                          ),
                          child: Row(
                            children: [
                              Text(
                                'سعر الرحلة : ',
                                style: AppStyle.styleRegular14.copyWith(
                                  color: AppColors.white,
                                ),
                              ),
                              horizontalSpace(4),
                              if (tripState.fareQuote?.isFreeRide == true)
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Row(
                                        children: [
                                          Text(
                                            'مجانية 🎁',
                                            style: AppStyle.styleMedium16
                                                .copyWith(
                                              color: AppColors.primary,
                                            ),
                                          ),
                                          horizontalSpace(8),
                                          Text(
                                            '${formatEgp(tripState.fareQuote!.price)} ج.م',
                                            style: AppStyle.styleMedium14
                                                .copyWith(
                                              color: AppColors.lightGrey,
                                              decoration:
                                                  TextDecoration.lineThrough,
                                            ),
                                          ),
                                        ],
                                      ),
                                      verticalSpace(4),
                                      Text(
                                        'رحلة مجانية من V-Go — باقي لك ${tripState.fareQuote!.freeRidesLeft} رحلة مجانية',
                                        style: AppStyle.styleMedium12.copyWith(
                                          color: AppColors.white,
                                        ),
                                      ),
                                    ],
                                  ),
                                )
                              else if (tripState.fareQuote?.hasDiscount == true)
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Row(
                                        children: [
                                          Text(
                                            '${formatEgp(tripState.fareQuote!.riderPrice)} ج.م',
                                            style: AppStyle.styleMedium16
                                                .copyWith(
                                              color: AppColors.primary,
                                            ),
                                          ),
                                          horizontalSpace(8),
                                          Text(
                                            '${formatEgp(tripState.fareQuote!.price)} ج.م',
                                            style: AppStyle.styleMedium14
                                                .copyWith(
                                              color: AppColors.lightGrey,
                                              decoration:
                                                  TextDecoration.lineThrough,
                                            ),
                                          ),
                                        ],
                                      ),
                                      verticalSpace(4),
                                      Text(
                                        'خصم ${formatEgp(tripState.fareQuote!.discount)} ج.م 🎁 ${tripState.fareQuote!.promotionTitle ?? ''}',
                                        style: AppStyle.styleMedium12.copyWith(
                                          color: AppColors.white,
                                        ),
                                      ),
                                    ],
                                  ),
                                )
                              else
                              Text(
                                '${formatEgp(tripState.tripPrice)} ج.م',
                                style: AppStyle.styleMedium16.copyWith(
                                  color: AppColors.white,
                                ),
                              ),
                            ],
                          ),
                        ),

                        verticalSpace(16),
                        Text('وسيلة الدفع', style: AppStyle.styleMedium14),
                        verticalSpace(8),
                        Row(
                          children: [
                            Expanded(
                              child: _payMethodChip(
                                'Cash',
                                'نقدي',
                                Icons.payments_outlined,
                              ),
                            ),
                            horizontalSpace(8),
                            Expanded(
                              child: _payMethodChip(
                                'Visa',
                                'فيزا',
                                Icons.credit_card,
                              ),
                            ),
                          ],
                        ),
                        verticalSpace(14),
                        Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            BlocConsumer<RealTimeTripCubit, RealTimeTripState>(
                              buildWhen: (previous, current) =>
                                  requestTripBuildAndListenWhen(current),
                              listenWhen: (previous, current) =>
                                  requestTripBuildAndListenWhen(current),
                              listener: (context, realTimeState) {
                                if (realTimeState.status.isRequestTripFailure) {
                                  errorToast(
                                    context,
                                    'حدث خطا',
                                    realTimeState.errorMessage,
                                  );
                                } else if (realTimeState
                                    .status
                                    .isRequestTripDebtBlocked) {
                                  showOutstandingDebtDialog(
                                    context,
                                    realTimeState.errorMessage,
                                  );
                                } else if (realTimeState
                                    .status
                                    .isRequestTripSuccess) {
                                  setState(() {
                                    status = -1;
                                  });
                                }
                              },
                              builder: (context, realTimeState) {
                                return realTimeState.status.isRequestTripLoading
                                    ? const CustomLoadingWidget()
                                    : Expanded(
                                        child: CustomButton(
                                          text: 'موافق',
                                          onPressed: () async {
                                            if (tripState
                                                .status
                                                .isFareQuoteSuccess) {
                                              var from =
                                                  state.fromLocation ??
                                                  state.currentLocation;
                                              var fromAddress =
                                                  state.fromAddress ??
                                                  state.currentAddress;
                                              final to = state.toLocation;

                                              if (from == null || to == null) {
                                                errorToast(
                                                  context,
                                                  "خطأ",
                                                  "لازم تختار نقطة انطلاق ووجهة قبل تأكيد الرحلة",
                                                );
                                                return;
                                              }

                                              // Captains navigate to the pin, so
                                              // a pin far from the rider means a
                                              // captain who can't find them.
                                              final gps = state.currentLocation;
                                              if (gps != null) {
                                                final choice =
                                                    await _confirmFarPickup(
                                                      from,
                                                      gps,
                                                    );
                                                if (choice == null ||
                                                    !context.mounted) {
                                                  return;
                                                }
                                                if (choice ==
                                                    _PickupChoice.useGps) {
                                                  from = gps;
                                                  fromAddress =
                                                      state.currentAddress;
                                                  // New pickup → new server
                                                  // fare; the rider confirms it.
                                                  final ok =
                                                      await _confirmRequote(
                                                        from,
                                                        to,
                                                        tripState.tripPrice,
                                                      );
                                                  if (!ok || !context.mounted) {
                                                    return;
                                                  }
                                                }
                                              }

                                              final tripRequestModel =
                                                  TripRequestModel(
                                                    userId:
                                                        AppConstants.kUserId,
                                                    startLat: from.latitude,
                                                    startLng: from.longitude,
                                                    endLat: to.latitude,
                                                    endLng: to.longitude,
                                                    startAddress:
                                                        fromAddress ??
                                                        'غير محدد',
                                                    endAddress:
                                                        state.toAddress ??
                                                        'غير محدد',
                                                    distance:
                                                        state.distanceKm ?? 0.0,
                                                    paymentMethod:
                                                        tripState
                                                                    .fareQuote
                                                                    ?.isFreeRide ==
                                                                true
                                                            ? 'Cash'
                                                            : _selectedPaymentMethod,
                                                  );
                                              context
                                                  .read<RealTimeTripCubit>()
                                                  .requestTrip(
                                                    tripRequestModel,
                                                  );
                                            }
                                          },
                                          height: 50,
                                        ),
                                      );
                              },
                            ),
                            horizontalSpace(8),
                            Expanded(
                              child: CustomButton(
                                text: 'تغيير المسار',
                                textColor: AppColors.white,
                                onPressed: () {
                                  status = 0;
                                  context
                                      .read<RealTimeTripCubit>()
                                      .updateTripStatus('Pending');
                                  setState(() {});
                                },
                                color: AppColors.primaryOrange,
                                height: 50,
                              ),
                            ),
                          ],
                        ),
                      ],
                    );
                  } else if (tripState.status.isFareQuoteFailure) {
                    return Column(
                      children: [
                        Text(
                          'حدث خطا في تحديد السعر',
                          style: AppStyle.styleMedium14.copyWith(
                            color: Colors.red,
                          ),
                        ),
                        if (quoteFrom != null && quoteTo != null)
                          TextButton(
                            onPressed: () =>
                                context.read<TripCubit>().getFareQuote(
                                  from: quoteFrom,
                                  to: quoteTo,
                                  force: true,
                                ),
                            child: Text(
                              'إعادة المحاولة',
                              style: AppStyle.styleMedium14.copyWith(
                                color: AppColors.primary,
                              ),
                            ),
                          ),
                      ],
                    );
                  }
                  return Text(
                    'يتم تحديد السعر',
                    style: AppStyle.styleMedium14.copyWith(
                      color: AppColors.white,
                      height: 2,
                    ),
                  );
                },
              ),
            ],
          ),
        );
      },
    );
  }

  Widget waitingAssignDriverSection() {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(10),
      decoration: const BoxDecoration(
        color: AppColors.darkGrey,
        borderRadius: BorderRadius.all(Radius.circular(18)),
        boxShadow: [
          BoxShadow(
            color: Colors.black54,
            blurRadius: 12,
            offset: Offset(0, 2),
          ),
        ],
      ),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          const Padding(
            padding: EdgeInsets.only(top: 20, left: 16, right: 16, bottom: 25),
            child: LinearProgressIndicator(
              color: AppColors.primary,
              backgroundColor: AppColors.lightWhite,
              borderRadius: BorderRadius.all(Radius.circular(10)),
            ),
          ),
          Text(
            'جاري انتظار موافقة سائق...',
            style: AppStyle.styleMedium14.copyWith(color: AppColors.white),
          ),
          verticalSpace(5),
          Text(
            'سيتم إشعارك بمجرد قبول أحد السائقين.',
            style: AppStyle.styleMedium14.copyWith(color: AppColors.white),
          ),
          verticalSpace(20),
          cancelTripButton(),
          verticalSpace(8),
        ],
      ),
    );
  }

  Widget acceptedAssignDriverSection(BuildContext context) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.only(top: 12, left: 16, right: 16, bottom: 16),
      decoration: const BoxDecoration(
        color: AppColors.darkGrey,
        borderRadius: BorderRadius.all(Radius.circular(18)),
        boxShadow: [
          BoxShadow(
            color: Colors.black54,
            blurRadius: 12,
            offset: Offset(0, 2),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            padding: const EdgeInsets.only(
              top: 6,
              bottom: 4,
              left: 16,
              right: 16,
            ),
            decoration: const BoxDecoration(
              color: Colors.green,
              borderRadius: BorderRadius.all(Radius.circular(50)),
            ),
            child: Text(
              "تم قبول الرحلة والسائق في طريقه اليك",
              style: AppStyle.styleMedium12.copyWith(color: AppColors.white),
            ),
          ),
          verticalSpace(12),
          // Live countdown from the captain's position (the old distance line
          // used his location at acceptance, so it never changed).
          const LiveEtaWidget(toPickup: true),
          verticalSpace(10),
          driverDataWidget(
            currentTrip:
                context.read<RealTimeTripCubit>().state.currentTrip ??
                widget.currentTrip,
            context: context,
            paymentMethod: _tripPaymentMethod(
              context.read<RealTimeTripCubit>().state,
            ),
          ),
          verticalSpace(18),
          Align(child: cancelTripButton()),
        ],
      ),
    );
  }

  /// The trip's payment method: the server's record when we have the trip,
  /// otherwise what the rider picked on the confirm screen.
  String _tripPaymentMethod(RealTimeTripState tripState) {
    final trip = tripState.currentTrip ?? widget.currentTrip;
    if (trip?.isFreeRide == true || tripState.isFreeRide) return 'Cash';
    return trip?.paymentMethod ?? _selectedPaymentMethod;
  }

  Widget _payMethodChip(
    String value,
    String label,
    IconData icon, {
    bool enabled = true,
  }) {
    final selected = _selectedPaymentMethod == value;
    // Disabled methods (e.g. Visa, temporarily off) are dimmed and not tappable.
    return Opacity(
      opacity: enabled ? 1 : 0.45,
      child: InkWell(
        onTap: enabled
            ? () => setState(() => _selectedPaymentMethod = value)
            : null,
        borderRadius: BorderRadius.circular(12),
        child: Container(
          padding: const EdgeInsets.symmetric(vertical: 12, horizontal: 10),
          decoration: BoxDecoration(
            color: selected ? AppColors.primary : AppColors.darkGrey,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(
              color: selected ? AppColors.primary : AppColors.lightWhite,
            ),
          ),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(
                icon,
                size: 20,
                color: selected ? AppColors.black : AppColors.white,
              ),
              horizontalSpace(6),
              Flexible(
                child: Text(
                  label,
                  overflow: TextOverflow.ellipsis,
                  style: AppStyle.styleMedium14.copyWith(
                    color: selected ? AppColors.black : AppColors.white,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// Big, clear fare display shown when the trip ends, so the client sees
  /// exactly how much to pay.
  Widget _tripPriceBanner(RealTimeTripState tripState) {
    // The server's stored fare is what the captain collects — never show a
    // local re-estimate here (distanceKm keeps being recomputed after booking).
    final trip = tripState.currentTrip ?? widget.currentTrip;
    final isFreeRide = trip?.isFreeRide == true || tripState.isFreeRide;
    final serverPrice = trip?.price ?? 0;
    // An offer discount is paid by the company: the rider pays what's left.
    final discount = isFreeRide ? 0.0 : (trip?.discountAmount ?? 0);
    final price = isFreeRide
        ? 0.0
        : (serverPrice > 0 ? serverPrice - discount : tripState.tripPrice);
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(vertical: 14, horizontal: 16),
      decoration: BoxDecoration(
        color: AppColors.primary.withValues(alpha: 0.15),
        borderRadius: const BorderRadius.all(Radius.circular(16)),
        border: Border.all(color: AppColors.primary, width: 1.5),
      ),
      child: Column(
        children: [
          Text(
            'إجمالي الرحلة',
            style: AppStyle.styleMedium12.copyWith(color: AppColors.white),
          ),
          verticalSpace(4),
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            crossAxisAlignment: CrossAxisAlignment.baseline,
            textBaseline: TextBaseline.alphabetic,
            children: [
              Text(
                '${formatEgp(price)}',
                style: AppStyle.styleBold38.copyWith(color: AppColors.primary),
              ),
              horizontalSpace(6),
              Text(
                'ج.م',
                style: AppStyle.styleBold20.copyWith(color: AppColors.primary),
              ),
            ],
          ),
          if (isFreeRide) ...[
            verticalSpace(4),
            Text(
              'رحلة مجانية من V-Go 🎁',
              style: AppStyle.styleMedium14.copyWith(color: AppColors.white),
            ),
          ] else if (discount > 0) ...[
            verticalSpace(4),
            Text(
              'بدل ${formatEgp(serverPrice)} ج.م — خصم ${formatEgp(discount)} ج.م من V-Go 🎁',
              style: AppStyle.styleMedium14.copyWith(color: AppColors.white),
            ),
          ],
        ],
      ),
    );
  }

  Widget endTripWidgetSection(
    RealTimeTripState tripState,
    BuildContext context,
  ) {
    // The trip can't be finished (rated/closed) until payment is settled —
    // cash is confirmed by the captain, visa via the online checkout.
    final isPaid = tripState.paymentStatusModel?.paymentStatus == 'Paid';
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(10),
      decoration: const BoxDecoration(
        color: AppColors.darkGrey,
        borderRadius: BorderRadius.all(Radius.circular(18)),
        boxShadow: [
          BoxShadow(
            color: Colors.black54,
            blurRadius: 12,
            offset: Offset(0, 2),
          ),
        ],
      ),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            padding: const EdgeInsets.only(
              top: 6,
              bottom: 4,
              left: 16,
              right: 16,
            ),
            decoration: const BoxDecoration(
              color: Colors.green,
              borderRadius: BorderRadius.all(Radius.circular(50)),
            ),
            child: Text(
              'تمت الرحلة! شكرًا لاختيارك لنا!',
              style: AppStyle.styleMedium12.copyWith(color: AppColors.white),
            ),
          ),
          verticalSpace(12),
          _tripPriceBanner(tripState),
          verticalSpace(12),
          driverDataWidget(
            currentTrip: tripState.currentTrip ?? widget.currentTrip,
            context: context,
            paymentMethod: _tripPaymentMethod(tripState),
          ),
          // If the ride completed before the client paid, this is the only place
          // left to settle it — otherwise the trip stays "awaiting payment"
          // forever. Auto-hides once paymentStatus == 'Paid'.
          // Payment area — shows until paid, then auto-hides.
          paymentOptionsSection(
            context,
            tripState,
            currentTrip: tripState.currentTrip ?? widget.currentTrip,
            clientSelectedMethod: _selectedPaymentMethod,
          ),
          if (!isPaid) ...[
            verticalSpace(10),
            Text(
              'لا يمكن إنهاء الرحلة قبل إتمام الدفع.\nالدفع نقداً يؤكده السائق.',
              textAlign: TextAlign.center,
              style: AppStyle.styleMedium12.copyWith(color: AppColors.primary),
            ),
            verticalSpace(5),
          ] else ...[
            verticalSpace(10),
            Align(
              child: RatingBarSection(
                isDriver: false,
                onRatingUpdate: (value) {
                  setState(() {
                    rating = value;
                  });
                },
              ),
            ),
            verticalSpace(14),
            Align(
              child: BlocConsumer<RatingCubit, RatingState>(
                listener: (context, ratingState) {
                  if (ratingState.status.isSendRatingSuccess) {
                    successToast(
                      context,
                      'عملية ناجحة',
                      'تم ارسال التقييم بنجاح',
                    );
                    context.read<RealTimeTripCubit>().clearFinishedTrip();
                    context.pop();
                  } else if (ratingState.status.isSendRatingFailure) {
                    errorToast(context, 'حدث خطا', ratingState.errMessage);
                  }
                },
                builder: (context, ratingState) {
                  return ratingState.status.isSendRatingLoading
                      ? const CustomLoadingWidget()
                      : CustomButton(
                          text: 'ارسال التقييم',
                          height: 50,
                          width: 0.45.sw,
                          onPressed: () {
                            context.read<RatingCubit>().sendRating(
                              SendRatingModel(
                                score: rating.ceil(),
                                // A rider who recovered this trip via resync
                                // never got TripApproved, so don't rely on it.
                                tripId:
                                    tripState.currentTrip?.tripId ??
                                    widget.currentTrip?.tripId ??
                                    tripState.tripApprovedForClient?.tripId ??
                                    tripState.tripId,
                                fromUserId: AppConstants.kUserId,
                                toUserId:
                                    tripState.currentTrip?.driverId ??
                                    widget.currentTrip?.driverId ??
                                    tripState.tripApprovedForClient?.driverId ??
                                    '',
                              ),
                            );
                          },
                        );
                },
              ),
            ),
            verticalSpace(5),
          ],
        ],
      ),
    );
  }

  bool requestTripBuildAndListenWhen(RealTimeTripState state) {
    return state.status.isRequestTripFailure ||
        state.status.isRequestTripDebtBlocked ||
        state.status.isRequestTripLoading ||
        state.status.isRequestTripSuccess;
  }

  // Returns the chosen reason, '' for "no reason", or null if dismissed.
  Future<String?> _pickCancelReason(BuildContext context) {
    const reasons = [
      'تأخر السائق',
      'غيّرت رأيي',
      'طلبت بالخطأ',
      'وجدت وسيلة أخرى',
      'سبب آخر',
    ];
    return showModalBottomSheet<String>(
      context: context,
      backgroundColor: AppColors.darkGrey,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
      ),
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: const EdgeInsets.all(16),
              child: Text(
                'سبب الإلغاء',
                style: AppStyle.styleMedium14.copyWith(color: AppColors.white),
              ),
            ),
            for (final r in reasons)
              ListTile(
                title: Text(
                  r,
                  style: AppStyle.styleMedium14.copyWith(
                    color: AppColors.white,
                  ),
                ),
                onTap: () => Navigator.pop(ctx, r),
              ),
            TextButton(
              onPressed: () => Navigator.pop(ctx, ''),
              child: const Text('إلغاء بدون تحديد سبب'),
            ),
            verticalSpace(8),
          ],
        ),
      ),
    );
  }

  Widget cancelTripButton() {
    return BlocConsumer<RealTimeTripCubit, RealTimeTripState>(
      listener: (context, state) {
        if (state.status.isCancelTripFailure) {
          errorToast(context, 'حدث خطا', state.errorMessage);
        } else if (state.status.isCancelTripSuccess) {
          successToast(context, 'تم الغاء الرحلة', state.successMessage);
          context.read<RealTimeTripCubit>().updateTripStatus('Pending');
          setState(() {
            status = 0;
          });
        }
      },
      builder: (context, state) {
        return state.status.isCancelTripLoading
            ? const CustomLoadingWidget()
            : ElevatedButton.icon(
                onPressed: () async {
                  final reason = await _pickCancelReason(context);
                  if (reason == null) return; // dismissed the sheet
                  if (!context.mounted) return;
                  context.read<MapBloc>().add(ClearFakeScooters());
                  _selfCancelAt = DateTime.now();
                  await context.read<RealTimeTripCubit>().cancelTrip(
                    tripId: widget.currentTrip?.tripId,
                    reason: reason.isEmpty ? null : reason,
                  );
                },
                label: Text(
                  'إلغاء الطلب',
                  style: AppStyle.styleMedium14.copyWith(color: Colors.white),
                ),
                icon: const Icon(Icons.cancel, color: Colors.white, size: 28),

                style: ElevatedButton.styleFrom(
                  iconAlignment: IconAlignment.end,
                  backgroundColor: Colors.red,
                  padding: EdgeInsets.zero,
                  minimumSize: Size(1.sw * 0.42, 50),

                  shape: const RoundedRectangleBorder(
                    borderRadius: BorderRadius.all(Radius.circular(50)),
                  ),
                ),
              );
      },
    );
  }

  bool _buildAndLsitenWhen(RealTimeTripState state) {
    return state.tripStatus == 'Pending' ||
        state.status.isDriverCancelledTripReceived ||
        state.status.isTripCanceledReceived ||
        state.status.isTripStartedForClientReceived ||
        state.status.isTripApprovedForClientReceived ||
        state.status.isTripEndedForClientReceived ||
        state.status.isClientArrivedTripReceived ||
        // Rebuild the completion screen when payment settles so the lock lifts,
        // and on re-sync so a recovered trip renders correctly.
        state.status.isTripPaymentUpdated ||
        state.status.isTripPaymentRefused ||
        state.status.isCurrentTripReceived;
  }
}

/// Returns true when the rider asked to pin the destination on the map instead.
Future<bool> goWhere(
  BuildContext context,
  VgoMapController? controller, {
  GlobalKey? bottomSheetKey,
  double extraPadding = 24.0,
}) async {
  final result = await context.pushNamed(
    Routes.whereToViewRoute,
    arguments: false,
  );

  if (result is PickOnMapResult) return true;
  if ((result == null || result is! TripLocationModel)) {
    return false;
  }

  final mapBloc = context.read<MapBloc>();

  // 2) خزن قيمة to الحالية لتمييز التغيير لاحقاً
  final previousTo = mapBloc.state.toLocation;

  // 3) أخبر الـ bloc بالمكان المختار (isFrom = false)
  mapBloc.add(SelectPlace(result, isFrom: false));

  // 4) انتظر حتى يتضمن الـ state toLocation جديد مختلف عن السابق (أو timeout)
  final stateAfterSelect = await mapBloc.stream
      .firstWhere((s) {
        final to = s.toLocation;
        if (to == null) return false;
        if (previousTo == null) return true; // أصبح موجودًا
        // قارن الإحداثيات للتأكد من أن الـ to تغيرت فعلاً
        return (to.latitude != previousTo.latitude) ||
            (to.longitude != previousTo.longitude);
      })
      .timeout(const Duration(seconds: 6), onTimeout: () => mapBloc.state);

  // 5) اقرأ القيم الآمنة
  final to = stateAfterSelect.toLocation;
  final from =
      stateAfterSelect.fromLocation ?? stateAfterSelect.currentLocation;

  if (to == null && context.mounted) {
    // لم يتم تحديث to (ربما timeout) — نوقف أو نعرض رسالة
    errorToast(context, 'خطأ', 'لم يتم تحديث الوجهة، حاول ثانية.');
    return false;
  }
  if (from == null && context.mounted) {
    errorToast(context, 'خطأ', 'لم يتم تحديد نقطة الانطلاق بعد.');
    return false;
  }

  // 6) امسح المسار القديم (اختياري لكن مفيد) ثم اطلب حساب المسار

  mapBloc.add(CalculateRoute(fromLocation: from!, toLocation: to!));

  // 7) انتظر وصول routePoints (أفضل) أو timeout
  final stateWithRoute = await mapBloc.stream
      .firstWhere((s) => s.routePoints.isNotEmpty)
      .timeout(const Duration(seconds: 6), onTimeout: () => mapBloc.state);

  // 8) جهّز قائمة النقاط لبناء bounds (أولوية لِـ routePoints)
  List<LatLng> points;
  if (stateWithRoute.routePoints.isNotEmpty) {
    points = List<LatLng>.from(stateWithRoute.routePoints);
  } else {
    points = [
      LatLng(from.latitude, from.longitude),
      LatLng(to.latitude, to.longitude),
    ];
  }

  if (points.isEmpty && context.mounted) {
    errorToast(context, 'خطأ', 'لم نحصل على نقاط كافية للعرض.');
    return false;
  }

  // 9) حساب LatLngBounds
  LatLngBounds computeBounds(List<LatLng> pts) {
    double minLat = pts.first.latitude;
    double maxLat = pts.first.latitude;
    double minLng = pts.first.longitude;
    double maxLng = pts.first.longitude;
    for (final p in pts) {
      if (p.latitude < minLat) minLat = p.latitude;
      if (p.latitude > maxLat) maxLat = p.latitude;
      if (p.longitude < minLng) minLng = p.longitude;
      if (p.longitude > maxLng) maxLng = p.longitude;
    }
    return LatLngBounds(
      southwest: LatLng(minLat, minLng),
      northeast: LatLng(maxLat, maxLng),
    );
  }

  final bounds = computeBounds(points);

  // 10) قياس ارتفاع bottom sheet لحساب padding (إن وُفر المفتاح)
  double bottomHeight = 0;
  try {
    if (bottomSheetKey != null) {
      final box =
          bottomSheetKey.currentContext?.findRenderObject() as RenderBox?;
      if (box != null && box.hasSize) bottomHeight = box.size.height;
    }
  } catch (e) {
    log('Failed to read bottomSheet height: $e');
  }
  if (bottomHeight <= 0 && context.mounted) {
    bottomHeight = MediaQuery.of(context).size.height * 0.28; // fallback
  }
  final padding = extraPadding + bottomHeight + 12.0;

  // 11) استخدم newLatLngBounds مع padding، وإلا fallback
  try {
    if (controller != null) {
      await controller.animateCamera(
        CameraUpdate.newLatLngBounds(bounds, padding),
      );
    }
  } catch (e) {
    log('newLatLngBounds failed: $e — fallback to center+zoom');
    final centerLat =
        points.map((p) => p.latitude).reduce((a, b) => a + b) / points.length;
    final centerLng =
        points.map((p) => p.longitude).reduce((a, b) => a + b) / points.length;
    try {
      if (controller != null) {
        await controller.animateCamera(
          CameraUpdate.newLatLngZoom(LatLng(centerLat, centerLng), 13),
        );
      }
    } catch (e2) {
      log('fallback animateCamera failed: $e2');
    }
  }
  return false;
}

/// Returns true when the rider asked to pin the pickup on the map instead.
Future<bool> changePickup(
  BuildContext context,
  VgoMapController controller,
) async {
  // افتح صفحة البحث
  final result = await context.pushNamed(
    Routes.whereToViewRoute,
    arguments: true,
  );
  if (result is PickOnMapResult) return true;

  if (result != null && result is TripLocationModel && context.mounted) {
    // أرسل النتيجة للـ Bloc لكن دي المرة isFrom = true
    context.read<MapBloc>().add(SelectPlace(result, isFrom: true));
    // استنى لحد ما يبقى عندنا from + to
    final updated = await context
        .read<MapBloc>()
        .stream
        .firstWhere((s) => s.fromLocation != null)
        .timeout(
          const Duration(seconds: 6),
          onTimeout: () => context.read<MapBloc>().state,
        );

    // احسب الـ route من جديد
    if (updated.toLocation != null && context.mounted) {
      context.read<MapBloc>().add(
        CalculateRoute(
          fromLocation: updated.fromLocation!,
          toLocation: updated.toLocation!,
        ),
      );
    }
  }
  return false;
}
