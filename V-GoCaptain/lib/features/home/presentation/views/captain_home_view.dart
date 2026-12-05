import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';
import 'package:geolocator/geolocator.dart';
import 'package:v_go_captain/core/maps/csb_map.dart';
import 'package:toastification/toastification.dart';

import '../../../../core/api/dio_factory.dart';
import '../../../../core/api/end_points.dart';
import '../../../../core/routing/routes.dart';
import '../../../../core/theming/app_colors.dart';
import '../../../../core/theming/app_style.dart';
import '../../../../core/utils/app_constants.dart';
import '../../../admin_chat/presentation/admin_chat_bell.dart';
import '../../../navigation/services/routes_api_service.dart';
import '../../../verification/data/models/verification_models.dart';
import '../../../verification/presentation/cubit/verification_cubit.dart';
import '../logic/cubit/captain_home_cubit.dart';
import '../widgets/active_trip_panel.dart';
import '../widgets/location_disclosure_dialog.dart';
import '../widgets/incoming_trip_card.dart';
import '../widgets/missing_phone_prompt.dart';
import '../widgets/missing_photo_prompt.dart';

class CaptainHomeView extends StatefulWidget {
  const CaptainHomeView({super.key});

  @override
  State<CaptainHomeView> createState() => _CaptainHomeViewState();
}

class _CaptainHomeViewState extends State<CaptainHomeView> {
  @override
  void initState() {
    super.initState();
    // Center the map on the captain as soon as the screen opens (only prompts
    // for permission later, when they actually go online).
    context.read<CaptainHomeCubit>().initLocation();
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (mounted) await promptForMissingPhone(context);
      if (mounted) await promptForMissingPhoto(context);
    });
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        automaticallyImplyLeading: false,
        title: Text(
          'V-Go Captain',
          style: AppStyle.title.copyWith(color: AppColors.black),
        ),
        actions: const [AdminChatBell()],
      ),
      body: BlocConsumer<CaptainHomeCubit, CaptainHomeState>(
        listenWhen: (prev, curr) =>
            (curr.error != null && prev.error != curr.error) ||
            (curr.onlineBanner != null &&
                prev.onlineBanner != curr.onlineBanner),
        listener: (context, state) {
          if (state.onlineBanner != null) {
            toastification.show(
              context: context,
              type: ToastificationType.warning,
              style: ToastificationStyle.fillColored,
              title: Text(state.onlineBanner!, style: AppStyle.body),
              autoCloseDuration: const Duration(seconds: 5),
              alignment: Alignment.bottomCenter,
            );
            return;
          }
          toastification.show(
            context: context,
            type: ToastificationType.error,
            style: ToastificationStyle.fillColored,
            title: Text(state.error!, style: AppStyle.body),
            autoCloseDuration: const Duration(seconds: 4),
            alignment: Alignment.bottomCenter,
          );
        },
        builder: (context, state) {
          return Stack(
            children: [
              // Live map background, following the captain's location.
              Positioned.fill(child: _CaptainMap(state: state)),
              // Foreground: status card on top, trip/idle content at the bottom.
              Positioned.fill(child: _Foreground(state: state)),
            ],
          );
        },
      ),
    );
  }
}

class _Foreground extends StatelessWidget {
  const _Foreground({required this.state});
  final CaptainHomeState state;

  @override
  Widget build(BuildContext context) {
    final children = <Widget>[_StatusCard(state: state)];
    children.add(const _VerificationBanner());

    if (state.hasActiveTrip) {
      // Active trip needs the full height (its layout uses a Spacer).
      children
        ..add(SizedBox(height: 20.h))
        ..add(Expanded(child: ActiveTripPanel(state: state)));
    } else {
      // Idle / incoming offer float at the bottom so the map stays visible.
      children
        ..add(const Spacer())
        ..add(
          state.hasOffers
              ? ConstrainedBox(
                  constraints: BoxConstraints(
                    maxHeight: MediaQuery.sizeOf(context).height * 0.6,
                  ),
                  child: ListView.separated(
                    shrinkWrap: true,
                    padding: EdgeInsets.zero,
                    itemCount: state.offers.length,
                    separatorBuilder: (_, _) => SizedBox(height: 12.h),
                    itemBuilder: (context, index) => IncomingTripCard(
                      key: ValueKey(state.offers[index].tripId),
                      offer: state.offers[index],
                      isBusy: state.isBusy,
                    ),
                  ),
                )
              : _IdleHint(state: state),
        );
    }

    return Padding(
      padding: EdgeInsets.all(20.w),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: children,
      ),
    );
  }
}

class _VerificationBanner extends StatelessWidget {
  const _VerificationBanner();

  @override
  Widget build(BuildContext context) {
    return BlocBuilder<VerificationCubit, VerificationState>(
      builder: (context, state) {
        final verification = state.verification;
        if (verification == null) return const SizedBox.shrink();

        String? message;
        Color color = AppColors.primaryOrange;
        final open = verification.status != VerificationStatus.underReview;
        if (verification.status == VerificationStatus.pendingDocuments ||
            verification.status == VerificationStatus.rejected) {
          message = 'كمّل توثيق حسابك علشان تقدر تشتغل';
          color = verification.status == VerificationStatus.rejected
              ? AppColors.danger
              : AppColors.primaryOrange;
        } else if (verification.status == VerificationStatus.underReview) {
          message = 'مستنداتك قيد المراجعة';
        } else if (verification.status == VerificationStatus.approved &&
            verification.missingTypes.isNotEmpty &&
            verification.documentsDeadline != null) {
          message =
              'ارفع مستنداتك قبل ${_date(verification.documentsDeadline!)} علشان تفضل شغّال';
          color = AppColors.primaryOrange;
        }
        if (message == null) return const SizedBox.shrink();
        return Padding(
          padding: EdgeInsets.only(top: 12.h),
          child: InkWell(
            borderRadius: BorderRadius.circular(14.r),
            onTap: open
                ? () => Navigator.of(
                    context,
                  ).pushNamed(Routes.verificationViewRoute)
                : null,
            child: Container(
              padding: EdgeInsets.symmetric(horizontal: 14.w, vertical: 12.h),
              decoration: BoxDecoration(
                color: color.withValues(alpha: 0.16),
                borderRadius: BorderRadius.circular(14.r),
                border: Border.all(color: color.withValues(alpha: 0.45)),
              ),
              child: Row(
                children: [
                  Icon(Icons.verified_user_outlined, color: color, size: 22.r),
                  SizedBox(width: 10.w),
                  Expanded(
                    child: Text(
                      message,
                      style: AppStyle.body.copyWith(color: color),
                    ),
                  ),
                  if (open) Icon(Icons.chevron_left, color: color, size: 22.r),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  String _date(DateTime date) {
    String two(int value) => value.toString().padLeft(2, '0');
    return '${date.year}/${two(date.month)}/${two(date.day)}';
  }
}

/// Google map filling the screen, centered on (and following) the captain.
class _CaptainMap extends StatefulWidget {
  const _CaptainMap({required this.state});
  final CaptainHomeState state;

  @override
  State<_CaptainMap> createState() => _CaptainMapState();
}

class _CaptainMapState extends State<_CaptainMap> {
  final Completer<VgoMapController> _controller = Completer();

  // Default center until the first GPS fix arrives.
  static const LatLng _fallback = LatLng(30.0444, 31.2357); // Cairo

  LatLng? get _latLng {
    final p = widget.state.position;
    return p == null ? null : LatLng(p.latitude, p.longitude);
  }

  Future<void> _animateTo(LatLng target) async {
    if (!_controller.isCompleted) return;
    final controller = await _controller.future;
    controller.animateCamera(CameraUpdate.newLatLng(target));
  }

  /// While serving a trip, the captain heads to the pickup first, then to the
  /// destination once the ride is in progress.
  LatLng? get _target {
    final trip = widget.state.activeTrip;
    if (trip == null) return null;
    if (widget.state.stage == TripStage.inProgress) {
      return LatLng(trip.end.lat, trip.end.lng);
    }
    // Before pickup, lead to where the rider actually is when we know it.
    if (widget.state.hasClientLocation) {
      return LatLng(widget.state.clientLat!, widget.state.clientLng!);
    }
    return LatLng(trip.start.lat, trip.start.lng);
  }

  Set<Marker> _markers() {
    final trip = widget.state.activeTrip;
    if (trip == null) return const {};
    // One rider pin: their live position while we get it (before pickup),
    // else the pickup point they requested from.
    final showClientLive = widget.state.hasClientLocation;
    return {
      if (!showClientLive)
        Marker(
          markerId: const MarkerId('pickup'),
          position: LatLng(trip.start.lat, trip.start.lng),
          infoWindow: const InfoWindow(title: 'موقع العميل'),
          icon: BitmapDescriptor.defaultMarkerWithHue(
            BitmapDescriptor.hueGreen,
          ),
        ),
      Marker(
        markerId: const MarkerId('destination'),
        position: LatLng(trip.end.lat, trip.end.lng),
        infoWindow: const InfoWindow(title: 'الوجهة'),
        icon: BitmapDescriptor.defaultMarkerWithHue(BitmapDescriptor.hueOrange),
      ),
      if (showClientLive)
        Marker(
          markerId: const MarkerId('client-live'),
          position: LatLng(widget.state.clientLat!, widget.state.clientLng!),
          infoWindow: const InfoWindow(title: 'موقع العميل الحالي'),
          icon: BitmapDescriptor.defaultMarkerWithHue(
            BitmapDescriptor.hueAzure,
          ),
        ),
    };
  }

  // Road route to the current target (Google, else OSRM). Until it arrives —
  // or if no router answers — a straight guide line is drawn instead.
  final RoutesApiService _routes = RoutesApiService();
  List<LatLng> _roadRoute = const [];
  LatLng? _routedTarget;
  LatLng? _routedFrom;
  DateTime _lastRouteAt = DateTime.fromMillisecondsSinceEpoch(0);
  bool _routing = false;

  // Busy pickup areas (last 7 days), shown while online without a trip.
  List<_Hotspot> _hotspots = const [];
  bool _showHotspots = true;
  Timer? _hotspotTimer;

  Set<Polyline> _polylines() {
    final from = _latLng;
    final to = _target;
    if (from == null || to == null) return const {};
    final points = _roadRoute.length >= 2 && _routedTarget == to
        ? [from, ..._roadRoute]
        : [from, to];
    return {
      Polyline(
        polylineId: const PolylineId('route'),
        points: points,
        color: AppColors.primary,
        width: 6,
      ),
    };
  }

  /// Re-route when the target changes, or every 30 s once the captain has
  /// moved more than ~150 m from where the current route starts.
  Future<void> _maybeRoute() async {
    final from = _latLng;
    final to = _target;
    if (from == null || to == null) {
      if (_roadRoute.isNotEmpty) setState(() => _roadRoute = const []);
      _routedTarget = null;
      return;
    }
    if (_routing) return;
    final targetChanged = _routedTarget != to;
    final moved = _routedFrom == null ||
        Geolocator.distanceBetween(from.latitude, from.longitude,
                _routedFrom!.latitude, _routedFrom!.longitude) >
            150;
    final stale =
        DateTime.now().difference(_lastRouteAt) > const Duration(seconds: 30);
    if (!targetChanged && !(moved && stale)) return;

    _routing = true;
    _lastRouteAt = DateTime.now();
    try {
      final r = await _routes.computeRoute(origin: from, destination: to);
      if (!mounted || _target != to) return;
      setState(() {
        _roadRoute = r.polyline;
        _routedTarget = to;
        _routedFrom = from;
      });
    } catch (_) {
      // Keep the straight line.
    } finally {
      _routing = false;
    }
  }

  void _syncHotspots() {
    final wanted = widget.state.isOnline && !widget.state.hasActiveTrip;
    if (wanted && _hotspotTimer == null) {
      _loadHotspots();
      _hotspotTimer = Timer.periodic(
        const Duration(minutes: 10),
        (_) => _loadHotspots(),
      );
    } else if (!wanted && _hotspotTimer != null) {
      _hotspotTimer?.cancel();
      _hotspotTimer = null;
    }
  }

  Future<void> _loadHotspots() async {
    try {
      final res = await DioFactory.getDio().get(
        EndPoint.tripHotspots,
        queryParameters: {'days': 7},
      );
      final raw = res.data is Map ? (res.data['data'] ?? res.data['Data']) : res.data;
      if (raw is! List || !mounted) return;
      setState(() {
        _hotspots = raw
            .whereType<Map>()
            .map(_Hotspot.fromJson)
            .whereType<_Hotspot>()
            .toList();
      });
    } catch (_) {
      // Optional overlay: ignore failures.
    }
  }

  Set<Circle> _circles() {
    if (!_showHotspots ||
        !widget.state.isOnline ||
        widget.state.hasActiveTrip) {
      return const {};
    }
    const colors = {
      1: Color(0xFFFFB74D),
      2: Color(0xFFFF7A00),
      3: Color(0xFFE53935),
    };
    return {
      for (var i = 0; i < _hotspots.length; i++)
        Circle(
          circleId: CircleId('hot$i'),
          center: _hotspots[i].center,
          radius: 350,
          strokeWidth: 2,
          strokeColor: colors[_hotspots[i].level] ?? colors[2]!,
          fillColor: (colors[_hotspots[i].level] ?? colors[2]!)
              .withValues(alpha: 0.28),
        ),
    };
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _syncHotspots();
      _maybeRoute();
    });
  }

  @override
  void dispose() {
    _hotspotTimer?.cancel();
    _routes.dispose();
    super.dispose();
  }

  @override
  void didUpdateWidget(covariant _CaptainMap old) {
    super.didUpdateWidget(old);
    _maybeFollow(old);
    _maybeFrameTrip(old);
    _syncHotspots();
    _maybeRoute();
  }

  void _maybeFollow(_CaptainMap old) {
    // Don't yank the camera back to the captain while a trip is on screen — the
    // trip framing (below) owns the camera then.
    if (widget.state.hasActiveTrip) return;
    final pos = widget.state.position;
    final oldPos = old.state.position;
    final moved =
        pos != null &&
        (oldPos == null ||
            oldPos.latitude != pos.latitude ||
            oldPos.longitude != pos.longitude);
    if (moved) _animateTo(LatLng(pos.latitude, pos.longitude));
  }

  /// When a trip starts or advances to a new target, frame the captain and the
  /// target together so the route is visible at a glance.
  void _maybeFrameTrip(_CaptainMap old) {
    final target = _target;
    final from = _latLng;
    if (target == null || from == null) return;
    final stageChanged = old.state.stage != widget.state.stage;
    final tripChanged =
        old.state.activeTrip?.tripId != widget.state.activeTrip?.tripId;
    if (!stageChanged && !tripChanged) return;
    _frameBounds(from, target);
  }

  Future<void> _frameBounds(LatLng a, LatLng b) async {
    if (!_controller.isCompleted) return;
    final controller = await _controller.future;
    final bounds = LatLngBounds(
      southwest: LatLng(
        a.latitude < b.latitude ? a.latitude : b.latitude,
        a.longitude < b.longitude ? a.longitude : b.longitude,
      ),
      northeast: LatLng(
        a.latitude > b.latitude ? a.latitude : b.latitude,
        a.longitude > b.longitude ? a.longitude : b.longitude,
      ),
    );
    controller.animateCamera(CameraUpdate.newLatLngBounds(bounds, 80));
  }

  @override
  Widget build(BuildContext context) {
    final hasFix = _latLng != null;
    final hotspotsVisible = widget.state.isOnline &&
        !widget.state.hasActiveTrip &&
        _hotspots.isNotEmpty;
    return Stack(
      children: [
        VgoMap(
          initialCameraPosition: CameraPosition(
            target: _latLng ?? _fallback,
            zoom: hasFix ? 15.5 : 12,
          ),
          markers: _markers(),
          polylines: _polylines(),
          circles: _circles(),
          // Blue dot only once we have a fix (which means permission is granted).
          myLocationEnabled: hasFix,
          myLocationButtonEnabled: false,
          zoomControlsEnabled: false,
          mapToolbarEnabled: false,
          compassEnabled: false,
          onMapCreated: (c) {
            if (!_controller.isCompleted) _controller.complete(c);
          },
        ),
        if (hotspotsVisible)
          PositionedDirectional(
            start: 12.w,
            bottom: 230.h,
            child: FilterChip(
              avatar: Icon(
                Icons.local_fire_department,
                size: 18.r,
                color: _showHotspots ? Colors.white : const Color(0xFFFF7A00),
              ),
              label: const Text('أماكن الطلب'),
              selected: _showHotspots,
              showCheckmark: false,
              selectedColor: const Color(0xFFFF7A00),
              labelStyle: TextStyle(
                color: _showHotspots ? Colors.white : Colors.black87,
                fontWeight: FontWeight.w600,
              ),
              onSelected: (v) => setState(() => _showHotspots = v),
            ),
          ),
      ],
    );
  }
}

/// A grid cell with many recent pickups (from `Trip/hotspots`).
class _Hotspot {
  const _Hotspot(this.center, this.level);
  final LatLng center;
  final int level;

  static _Hotspot? fromJson(Map j) {
    final lat = (j['lat'] ?? j['Lat']) as num?;
    final lng = (j['lng'] ?? j['Lng']) as num?;
    if (lat == null || lng == null) return null;
    final level = ((j['level'] ?? j['Level']) as num?)?.toInt() ?? 2;
    return _Hotspot(LatLng(lat.toDouble(), lng.toDouble()), level.clamp(1, 3));
  }
}

class _StatusCard extends StatelessWidget {
  const _StatusCard({required this.state});
  final CaptainHomeState state;

  @override
  Widget build(BuildContext context) {
    final cubit = context.read<CaptainHomeCubit>();
    final connecting = state.connection == CaptainConnection.connecting;
    return Container(
      padding: EdgeInsets.all(18.w),
      decoration: BoxDecoration(
        color: AppColors.darkGrey,
        borderRadius: BorderRadius.circular(18.r),
      ),
      child: Row(
        children: [
          Container(
            width: 14.r,
            height: 14.r,
            decoration: BoxDecoration(
              color: state.isOnline ? AppColors.success : AppColors.grey,
              shape: BoxShape.circle,
            ),
          ),
          SizedBox(width: 12.w),
          Expanded(
            child: Text(
              connecting
                  ? 'جارٍ الاتصال...'
                  : state.isOnline
                  ? 'أنت متاح لاستقبال الرحلات'
                  : 'أنت غير متصل',
              style: AppStyle.body,
            ),
          ),
          if (connecting)
            SizedBox(
              width: 24.r,
              height: 24.r,
              child: const CircularProgressIndicator(
                strokeWidth: 2,
                color: AppColors.primary,
              ),
            )
          else
            Switch(
              value: state.isOnline,
              activeThumbColor: AppColors.primary,
              onChanged: (v) async {
                if (!v) return cubit.goOffline();
                if (await confirmLocationDisclosure(context)) cubit.goOnline();
              },
            ),
        ],
      ),
    );
  }
}

/// Compact bottom banner shown when idle, so the map remains the focus.
class _IdleHint extends StatelessWidget {
  const _IdleHint({required this.state});
  final CaptainHomeState state;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: EdgeInsets.symmetric(horizontal: 18.w, vertical: 16.h),
      decoration: BoxDecoration(
        color: AppColors.darkGrey,
        borderRadius: BorderRadius.circular(18.r),
      ),
      child: Row(
        children: [
          if (state.isOnline)
            SizedBox(
              width: 22.r,
              height: 22.r,
              child: const CircularProgressIndicator(
                strokeWidth: 2,
                color: AppColors.primary,
              ),
            )
          else
            Icon(Icons.nightlight_round, size: 24.r, color: AppColors.grey),
          SizedBox(width: 14.w),
          Expanded(
            child: Text(
              state.isOnline
                  ? 'جارٍ البحث عن رحلات قريبة...'
                  : 'فعّل الاتصال لبدء استقبال الرحلات',
              style: AppStyle.body,
            ),
          ),
        ],
      ),
    );
  }
}
