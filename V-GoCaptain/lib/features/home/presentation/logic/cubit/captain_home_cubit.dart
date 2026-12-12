import 'dart:async';
import 'dart:developer';

import 'package:dio/dio.dart';
import 'package:equatable/equatable.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:geolocator/geolocator.dart';

import '../../../../../core/api/api_envelope.dart';
import '../../../../../core/api/api_service.dart';
import '../../../../../core/api/end_points.dart';
import '../../../../../core/di/di.dart';
import '../../../../../core/services/firebase_notification_service.dart';
import '../../../../../core/services/location_service.dart';
import '../../../../../core/services/realtime_service.dart';
import '../../../../../core/services/trip_ring_service.dart';
import '../../../../../core/utils/app_constants.dart';
import '../../../../finance/data/repo/finance_repo.dart';
import '../../../../trips/data/models/trip_model.dart';
import '../../../../trips/data/repo/trip_repo.dart';
import '../../../data/models/trip_offer_model.dart';

part 'captain_home_state.dart';

class CaptainHomeCubit extends Cubit<CaptainHomeState>
    with WidgetsBindingObserver {
  final RealtimeService _realtime;
  final LocationService _location;
  final TripRepo _tripRepo;
  final FinanceRepo _financeRepo;

  StreamSubscription<Position>? _positionSub;
  StreamSubscription<DriverOnlineBlock>? _onlineBlockedSub;
  Timer? _syncTimer;
  Timer? _locationTimer;
  final Set<String> _ringedOfferIds = {};
  // Offers the captain rejected: a later pending-trips refresh must not bring
  // them back (and ring again).
  final Set<String> _rejectedOfferIds = {};
  StreamSubscription<String>? _offerPushSub;
  bool _syncInFlight = false;
  bool _closing = false;
  Position? _lastPosition;
  DriverOnlineBlock? _offlineAfterTripBlock;

  /// Set by the shell to refresh the trips/earnings list after a completed trip.
  void Function()? onTripCompleted;

  CaptainHomeCubit(
    this._realtime,
    this._location,
    this._tripRepo,
    this._financeRepo,
  ) : super(const CaptainHomeState()) {
    _realtime.onTripOffer = _handleOffer;
    _realtime.onTripTaken = _handleTripTaken;
    _realtime.onTripCancelled = _handleTripCancelled;
    _realtime.onConnectionLost = _handleConnectionLost;
    _realtime.onReconnected = _handleReconnected;
    _realtime.onPaymentUpdated = _handlePaymentUpdated;
    _realtime.onClientLocation = _handleClientLocation;
    _onlineBlockedSub = _realtime.onlineBlockedStream.listen(
      (block) => unawaited(_handleOnlineBlocked(block)),
    );
    // A foreground "trip_offer" push: if the socket missed that offer, fetch
    // it so the card shows and the in-app ring (the only ring source in the
    // foreground) starts.
    _offerPushSub = FirebaseNotificationService.tripOfferPushes.listen(
      _handleOfferPush,
    );
    WidgetsBinding.instance.addObserver(this);
  }

  void _handleOfferPush(String tripId) {
    if (isClosed || _closing || !state.isOnline || state.hasActiveTrip) return;
    if (tripId.isNotEmpty &&
        (state.offers.any((o) => o.tripId == tripId) ||
            _rejectedOfferIds.contains(tripId))) {
      return;
    }
    unawaited(_loadPendingOffer());
  }

  /// Rider's live GPS — only useful until pickup; ignored once the ride starts.
  void _handleClientLocation(double lat, double lng) {
    if (isClosed || !state.hasActiveTrip) return;
    if (state.stage != TripStage.accepted && state.stage != TripStage.arrived) {
      return;
    }
    emit(state.copyWith(clientLat: lat, clientLng: lng));
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState lifecycle) {
    // Recover trip completion as well as payment when returning to the app.
    // — re-check payment in case we missed the live event while backgrounded.
    if (lifecycle == AppLifecycleState.resumed) {
      unawaited(_resyncActiveTrip());
    } else if (lifecycle == AppLifecycleState.paused ||
        lifecycle == AppLifecycleState.hidden ||
        lifecycle == AppLifecycleState.detached) {
      // In the background the FCM notification (trip_offers_v2 channel) is
      // the ring; the in-app loop would ring on top of it.
      unawaited(TripRingService.instance.stop());
    }
  }

  static bool get _appInForeground {
    final s = WidgetsBinding.instance.lifecycleState;
    return s == null || s == AppLifecycleState.resumed;
  }

  @override
  void emit(CaptainHomeState nextState) {
    super.emit(nextState);
    _syncRing(nextState);
    if (!_closing && nextState.hasActiveTrip) {
      _syncTimer ??= Timer.periodic(
        const Duration(seconds: 15),
        (_) => unawaited(_pollCurrentTrip()),
      );
    } else {
      _syncTimer?.cancel();
      _syncTimer = null;
    }
  }

  /// Ring (sound + vibration) while at least one new offer is waiting; stop as
  /// soon as the list is empty (accepted / rejected / taken / cancelled / expired).
  void _syncRing(CaptainHomeState next) {
    if (next.offers.isEmpty ||
        next.hasActiveTrip ||
        next.connection == CaptainConnection.offline) {
      // Cheap: stop() is a no-op when not ringing (this runs on every emit).
      _ringedOfferIds.clear();
      unawaited(TripRingService.instance.stop());
      return;
    }
    var hasNew = false;
    for (final o in next.offers) {
      if (_ringedOfferIds.add(o.tripId)) hasNew = true;
    }
    _ringedOfferIds.removeWhere((id) => !next.offers.any((o) => o.tripId == id));
    // Foreground only: in the background (the location foreground service
    // keeps the socket alive) the system notification already rings.
    if (hasNew && _appInForeground) {
      unawaited(TripRingService.instance.start());
    }
  }

  Future<void> _resyncActiveTrip() async {
    await _pollCurrentTrip();
    if (!isClosed && !_closing) await recheckActivePayment();
  }

  Future<void> _pollCurrentTrip() async {
    final trip = state.activeTrip;
    if (isClosed || _closing || _syncInFlight || state.isBusy || trip == null) {
      return;
    }
    _syncInFlight = true;
    final stage = state.stage;
    try {
      final api = getIt<ApiServices>();
      dynamic data;
      try {
        data = ApiEnvelope.data(await api.get(
          'Trip/currentTrip',
          queryParameters: {'userId': AppConstants.kUserId, 'role': 'Driver'},
        ));
      } on DioException catch (e) {
        if (e.response?.statusCode != 404) rethrow;
        // Terminal trips can disappear from currentTrip. A 404 alone must
        // never end the local ride; verify its status by ID instead.
      }
      if (data == null) {
        data = ApiEnvelope.data(await api.get(EndPoint.getTripById(trip.tripId)));
      }
      if (isClosed || _closing || state.isBusy ||
          state.activeTrip?.tripId != trip.tripId || state.stage != stage) {
        return;
      }
      if (data is! Map || data['tripId'] != trip.tripId) return;
      final status = data['status'];
      if (status == 'Canceled' || status == 'Cancelled') {
        _handleTripCancelled(trip.tripId);
      } else if (status == 'Completed') {
        _completeActiveTrip(paid: data['isPaid'] == true);
      }
    } catch (_) {
      // Network errors and malformed responses are not evidence of completion.
    } finally {
      _syncInFlight = false;
    }
  }

  // Shared by the end-trip action and REST recovery. Preserve the existing
  // payment step for unpaid trips and refresh earnings as soon as the ride ends.
  void _completeActiveTrip({bool paid = false}) {
    final trip = state.activeTrip;
    if (isClosed || _closing || trip == null) return;
    final wasCompleted = state.stage == TripStage.completed;
    final isPaid = paid || trip.isFreeRide || state.activeTripPaid;
    emit(state.copyWith(
      stage: TripStage.completed,
      isBusy: false,
      activeTripPaid: isPaid,
      clearClientLocation: true,
    ));
    if (isPaid) {
      _finishTrip();
    } else if (!wasCompleted) {
      onTripCompleted?.call();
    }
  }

  /// Re-fetch the active trip's payment status and settle if it's already paid.
  /// Recovers from a missed TripPaymentUpdated event (backgrounded socket).
  Future<void> recheckActivePayment({bool showFeedback = false}) async {
    final trip = state.activeTrip;
    if (trip == null || state.activeTripPaid || trip.isFreeRide) return;
    if (showFeedback) emit(state.copyWith(isBusy: true, clearError: true));
    try {
      // Trigger a server-side reconcile with Paymob first, so a card payment whose
      // webhook never arrived gets settled before we read the trip list.
      await _tripRepo.syncPayment(trip.tripId);
      if (isClosed) return;
      final trips = await _tripRepo.getMyTrips();
      final match = trips.where((t) => t.tripId == trip.tripId).toList();
      final paid = match.isNotEmpty && match.first.isPaid;
      if (isClosed || _closing || state.activeTrip?.tripId != trip.tripId) return;
      if (paid) {
        if (state.stage == TripStage.completed) {
          _finishTrip();
        } else {
          emit(state.copyWith(activeTripPaid: true, isBusy: false));
        }
      } else if (showFeedback) {
        emit(
          state.copyWith(
            isBusy: false,
            error: 'لم يكتمل دفع العميل بعد، يرجى المحاولة بعد إتمامه.',
          ),
        );
      }
    } catch (_) {
      if (!isClosed && showFeedback) {
        emit(state.copyWith(isBusy: false, error: 'تعذّر التحقق من الدفع'));
      }
    }
  }

  /// Center the home map on the captain as soon as the screen opens — but only
  /// if permission is already granted, so we don't prompt before they go online.
  Future<void> initLocation() async {
    if (state.position != null) return;
    try {
      if (!await _location.hasPermission()) return;
      final pos = await _location.currentPosition();
      _lastPosition = pos;
      if (!isClosed) emit(state.copyWith(position: pos));
    } catch (_) {
      // Best-effort: a missing fix just leaves the map on its default center.
    }
  }

  Future<void> goOnline() async {
    // Only start from a clean offline state (prevents double-connect on rapid taps).
    if (state.connection != CaptainConnection.offline) return;
    emit(
      state.copyWith(
        connection: CaptainConnection.connecting,
        clearError: true,
        clearOnlineBlock: true,
        clearOnlineBanner: true,
      ),
    );

    try {
      final eligibility = await _financeRepo.getEligibility();
      if (!eligibility.canGoOnline) {
        emit(
          state.copyWith(
            connection: CaptainConnection.offline,
            clearOffers: true,
            onlineBlock: DriverOnlineBlock(
              canGoOnline: eligibility.canGoOnline,
              code: eligibility.code,
              message: eligibility.message,
            ),
          ),
        );
        return;
      }
    } catch (_) {
      // Can't reach the check (network blip): carry on — the server refuses an
      // ineligible captain on the hub anyway and pushes DriverOnlineBlocked.
    }

    final granted = await _location.ensurePermission();
    if (!granted) {
      emit(
        state.copyWith(
          connection: CaptainConnection.offline,
          error:
              'لازم تفعّل خدمة الموقع (GPS) وإذن الموقع للتطبيق عشان تستقبل رحلات',
        ),
      );
      return;
    }

    try {
      // Socket + GPS fix in parallel — each can take seconds on mobile. A missing
      // fix must not block going online; the position stream fills it in.
      final positionFuture = _location.currentPosition().then<Position?>(
        (p) => p,
        onError: (_) => _lastPosition,
      );
      await _realtime.connect();
      _lastPosition = await positionFuture;
      if (_lastPosition == null) {
        await _realtime.disconnect();
        emit(
          state.copyWith(
            connection: CaptainConnection.offline,
            error:
                'مش قادرين نحدد موقعك. اتأكد إن الـ GPS شغال وحاول تاني في مكان مفتوح',
          ),
        );
        return;
      }
      await _realtime.updateDriverStatus(
        isAvailable: true,
        lat: _lastPosition?.latitude,
        lng: _lastPosition?.longitude,
      );
      _startLocationStream();
      _startLocationHeartbeat();
      emit(
        state.copyWith(
          connection: CaptainConnection.online,
          position: _lastPosition,
        ),
      );
      // Restore an in-progress trip first (so closing/reopening the app doesn't
      // strand a ride that can't be ended), then surface any waiting offer.
      await _restoreActiveTrip();
      unawaited(_loadPendingOffer());
    } catch (e) {
      log('goOnline failed: $e', name: 'CaptainHomeCubit');
      _locationTimer?.cancel();
      _locationTimer = null;
      await _positionSub?.cancel();
      _positionSub = null;
      await _realtime.disconnect();
      emit(
        state.copyWith(
          connection: CaptainConnection.offline,
          error: 'تعذّر الاتصال بالخادم، حاول مرة أخرى',
        ),
      );
    }
  }

  /// Restore a trip the captain is already serving (Accepted/Arrived/InProgress)
  /// after an app restart, so it's never stranded with no way to advance/end it.
  Future<void> _restoreActiveTrip() async {
    if (state.hasActiveTrip) return;
    try {
      final trips = await _tripRepo.getMyTrips();
      final active = trips.where((t) => t.isActive).toList();
      if (active.isEmpty || isClosed || state.hasActiveTrip) return;
      final t = active.first;
      final stage = switch (t.status) {
        'Arrived' => TripStage.arrived,
        'InProgress' => TripStage.inProgress,
        _ => TripStage.accepted,
      };
      emit(
        state.copyWith(
          clearOffers: true,
          activeTrip: _toOffer(t),
          stage: stage,
          activeTripPaid: t.isPaid,
        ),
      );
    } catch (_) {
      // Best-effort: failing to restore must not block going online.
    }
  }

  Future<void> _loadPendingOffer() async {
    if (state.hasActiveTrip) return;
    try {
      // The server only returns trips inside the dispatch radius of lat/lng.
      final pending = await _tripRepo.getPendingTrips(
        lat: _lastPosition?.latitude,
        lng: _lastPosition?.longitude,
      );
      if (isClosed || !state.isOnline) return;
      if (state.hasActiveTrip || pending.isEmpty) return;
      final offers = [...state.offers];
      final tripIds = {
        ...offers.map((offer) => offer.tripId),
        ..._rejectedOfferIds,
      };
      for (final offer in pending.map(_toOffer)) {
        if (offer.tripId.isNotEmpty && tripIds.add(offer.tripId)) {
          offers.add(offer);
        }
      }
      emit(state.copyWith(offers: offers));
    } catch (_) {
      // Best-effort: a failed pending fetch must not affect going online.
    }
  }

  TripOfferModel _toOffer(TripModel t) => TripOfferModel(
    tripId: t.tripId,
    price: t.price,
    start: TripPoint(
      lat: t.from.lat,
      lng: t.from.lng,
      address: t.from.address ?? '',
    ),
    end: TripPoint(lat: t.to.lat, lng: t.to.lng, address: t.to.address ?? ''),
    client: TripClient(
      clientId: '',
      fullName: t.clientName,
      phoneNumber: t.clientPhone,
      profileImageUrl: t.clientImage,
      rating: 0,
    ),
    paymentMethod: t.paymentMethod,
    isFreeRide: t.isFreeRide,
    discountAmount: t.discountAmount,
  );

  Future<void> goOffline() async {
    await _positionSub?.cancel();
    _positionSub = null;
    _locationTimer?.cancel();
    _locationTimer = null;
    try {
      await _realtime.updateDriverStatus(isAvailable: false);
      await _realtime.disconnect();
    } catch (_) {}
    emit(
      state.copyWith(connection: CaptainConnection.offline, clearOffers: true),
    );
  }

  Future<void> _handleOnlineBlocked(DriverOnlineBlock block) async {
    if (isClosed || block.canGoOnline) return;
    if (state.hasActiveTrip) {
      _offlineAfterTripBlock = block;
      emit(
        state.copyWith(
          clearOffers: true,
          onlineBanner:
              block.message ?? 'لازم تراجع حالة حسابك قبل استقبال رحلات جديدة.',
        ),
      );
      return;
    }
    await _goOfflineBecauseBlocked(block);
  }

  Future<void> _goOfflineBecauseBlocked(DriverOnlineBlock block) async {
    await _positionSub?.cancel();
    _positionSub = null;
    _locationTimer?.cancel();
    _locationTimer = null;
    try {
      await _realtime.updateDriverStatus(isAvailable: false);
      await _realtime.disconnect();
    } catch (_) {}
    if (!isClosed) {
      emit(
        state.copyWith(
          connection: CaptainConnection.offline,
          clearOffers: true,
          onlineBlock: block,
        ),
      );
    }
  }

  DateTime? _lastPushAt;

  /// Re-sends the last known location every 20 s while online so a parked
  /// captain still has a fresh location on the server (dispatch radius check).
  void _startLocationHeartbeat() {
    _locationTimer?.cancel();
    _locationTimer = Timer.periodic(const Duration(seconds: 20), (_) async {
      if (isClosed || !state.isOnline) return;
      var pos = _lastPosition;
      if (pos == null) {
        try {
          pos = await _location.currentPosition(
            timeLimit: const Duration(seconds: 5),
          );
          _lastPosition = pos;
        } catch (_) {
          return;
        }
      }
      final last = _lastPushAt;
      if (last != null &&
          DateTime.now().difference(last) < const Duration(seconds: 15)) {
        return;
      }
      _lastPushAt = DateTime.now();
      unawaited(
        _realtime
            .updateDriverStatus(
              isAvailable: !state.hasActiveTrip,
              lat: pos.latitude,
              lng: pos.longitude,
            )
            .catchError((_) {}),
      );
    });
  }

  void _startLocationStream() {
    _positionSub?.cancel();
    // Fast fixes so the rider sees the captain move smoothly during a trip;
    // pushes are throttled below so idle captains don't flood the server.
    _positionSub = _location
        .positionStream(
          distanceFilter: 3,
          interval: const Duration(seconds: 1),
          keepAliveInBackground: true,
        )
        .listen((pos) {
          _lastPosition = pos;
          if (!isClosed)
            emit(state.copyWith(position: pos)); // keep the map following
          final now = DateTime.now();
          final minGap = state.hasActiveTrip
              ? const Duration(milliseconds: 1500)
              : const Duration(seconds: 10);
          final last = _lastPushAt;
          if (last != null && now.difference(last) < minGap) return;
          _lastPushAt = now;
          // Fire-and-forget but never let a failed push crash the stream.
          unawaited(
            _realtime
                .updateDriverStatus(
                  isAvailable: !state.hasActiveTrip,
                  lat: pos.latitude,
                  lng: pos.longitude,
                )
                .catchError((_) {}),
          );
        });
  }

  /// Immediately push the captain's current location for the active trip so the
  /// rider's map updates without waiting for the movement-filtered stream. Safe
  /// to fire-and-forget; failures never disrupt the trip flow.
  Future<void> _pushActiveTripLocation() async {
    if (!state.hasActiveTrip) return;
    try {
      final pos = _lastPosition ?? await _location.currentPosition();
      _lastPosition = pos;
      await _realtime.updateDriverStatus(
        isAvailable: false,
        lat: pos.latitude,
        lng: pos.longitude,
      );
    } catch (_) {
      // Best-effort seed; the position stream will follow up on movement.
    }
  }

  void _handleOffer(Map<dynamic, dynamic> raw) {
    if (state.hasActiveTrip) return; // already serving a trip
    final offer = TripOfferModel.fromMap(raw);
    if (offer.tripId.isEmpty ||
        state.offers.any((existing) => existing.tripId == offer.tripId)) return;
    emit(state.copyWith(offers: [...state.offers, offer]));
  }

  void _handleTripTaken(String tripId) {
    if (state.offers.any((offer) => offer.tripId == tripId)) {
      emit(
        state.copyWith(
          offers: state.offers.where((offer) => offer.tripId != tripId).toList(),
          error: 'تم قبول الرحلة من كابتن آخر',
        ),
      );
    }
  }

  // Client cancelled the trip — clear whichever we hold for it (offer if not yet
  // accepted, or the active ride if already accepted) so it doesn't "ghost".
  void _handleTripCancelled(String tripId) {
    if (isClosed) return;
    if (state.offers.any((offer) => offer.tripId == tripId)) {
      emit(
        state.copyWith(
          offers: state.offers.where((offer) => offer.tripId != tripId).toList(),
          error: 'تم إلغاء الرحلة من قِبل العميل',
        ),
      );
      return;
    }
    if (state.activeTrip?.tripId == tripId) {
      emit(state.copyWith(error: 'تم إلغاء الرحلة من قِبل العميل'));
      _finishTrip();
    }
  }

  void _handleConnectionLost() {
    if (isClosed) return;
    if (state.connection == CaptainConnection.online) {
      emit(state.copyWith(connection: CaptainConnection.connecting));
    }
  }

  /// After an auto-reconnect, restore availability and the online UI.
  void _handleReconnected() {
    if (isClosed || state.connection == CaptainConnection.offline) return;
    unawaited(
      _realtime
          .updateDriverStatus(
            isAvailable: !state.hasActiveTrip,
            lat: _lastPosition?.latitude,
            lng: _lastPosition?.longitude,
          )
          .catchError((_) {}),
    );
    emit(state.copyWith(connection: CaptainConnection.online));
    // We may have missed a payment event while disconnected — re-check.
    unawaited(_resyncActiveTrip());
  }

  Future<void> acceptOffer(String tripId) async {
    if (state.hasActiveTrip || state.isBusy) return;
    final matches = state.offers.where((offer) => offer.tripId == tripId);
    if (matches.isEmpty) return;
    final offer = matches.first;
    emit(state.copyWith(isBusy: true, clearError: true));
    try {
      // Fresh fix for the dispatch-radius check. The online stream normally
      // has one from the last few seconds: use it so Accept isn't delayed.
      Position pos;
      final recent = _lastPosition;
      try {
        if (recent != null &&
            DateTime.now().difference(recent.timestamp).abs() <
                const Duration(seconds: 20)) {
          pos = recent;
        } else {
          pos = await _location.currentPosition(
            timeLimit: const Duration(seconds: 4),
          );
        }
      } catch (_) {
        final last = _lastPosition;
        if (last == null) {
          emit(state.copyWith(
            isBusy: false,
            error: 'مش قادرين نحدد موقعك. اتأكد إن الـ GPS شغال وحاول تاني',
          ));
          return;
        }
        pos = last;
      }
      _lastPosition = pos;
      await _realtime.acceptTrip(
        tripId: offer.tripId,
        lat: pos.latitude,
        lng: pos.longitude,
      );
      emit(
        state.copyWith(
          activeTrip: offer,
          stage: TripStage.accepted,
          isBusy: false,
          clearOffers: true,
        ),
      );
      // Seed the rider's live tracking immediately. The position stream only
      // emits after 15m of movement (distanceFilter), so without this push the
      // captain marker wouldn't appear on the client until the captain moved.
      // isAvailable:false makes the backend forward this to the trip's client.
      unawaited(_pushActiveTripLocation());
    } on HubCallRejected catch (e) {
      // Cancelled by the client or taken by another captain: drop the offer.
      emit(
        state.copyWith(
          isBusy: false,
          offers: state.offers.where((offer) => offer.tripId != tripId).toList(),
          error: (e.message != null && e.message!.trim().isNotEmpty)
              ? e.message
              : 'الرحلة لم تعد متاحة',
        ),
      );
    } catch (_) {
      emit(state.copyWith(isBusy: false, error: 'تعذّر قبول الرحلة'));
    }
  }

  Future<void> rejectOffer(String tripId) async {
    if (state.isBusy) return;
    _rejectedOfferIds.add(tripId);
    emit(state.copyWith(
      offers: state.offers.where((offer) => offer.tripId != tripId).toList(),
    ));
  }

  Future<void> cancelActiveTrip() async {
    final trip = state.activeTrip;
    if (trip == null || state.isBusy ||
        (state.stage != TripStage.accepted && state.stage != TripStage.arrived)) {
      return;
    }
    emit(state.copyWith(isBusy: true, clearError: true));
    try {
      await _realtime.cancelAcceptedTrip(trip.tripId);
      if (isClosed) return;
      _finishTrip(notifyCompleted: false);
    } on HubCallRejected catch (e) {
      if (isClosed) return;
      emit(state.copyWith(
        isBusy: false,
        error: e.message ?? 'تعذّر إلغاء الرحلة',
      ));
    } catch (_) {
      if (isClosed) return;
      emit(state.copyWith(isBusy: false, error: 'تعذّر إلغاء الرحلة'));
    }
  }

  Future<void> advanceStage() async {
    final trip = state.activeTrip;
    if (trip == null || state.isBusy) return;
    emit(state.copyWith(isBusy: true, clearError: true));
    try {
      switch (state.stage) {
        case TripStage.accepted:
          await _realtime.arrived(trip.tripId);
          emit(state.copyWith(stage: TripStage.arrived, isBusy: false));
          unawaited(_pushActiveTripLocation());
        case TripStage.arrived:
          await _realtime.startTrip(trip.tripId);
          emit(
            state.copyWith(
              stage: TripStage.inProgress,
              isBusy: false,
              clearClientLocation: true,
            ),
          );
          // Trip just started → target flips to the destination; seed a location
          // so the client's route/marker updates right away.
          unawaited(_pushActiveTripLocation());
        case TripStage.inProgress:
          await _realtime.endTrip(trip.tripId);
          if (state.activeTrip?.tripId == trip.tripId) {
            _completeActiveTrip();
          }
        case TripStage.completed:
          emit(state.copyWith(isBusy: false));
      }
    } on HubCallRejected catch (e) {
      emit(
        state.copyWith(
          isBusy: false,
          error: e.message ?? 'تعذّر تحديث حالة الرحلة',
        ),
      );
    } catch (_) {
      emit(state.copyWith(isBusy: false, error: 'تعذّر تحديث حالة الرحلة'));
    }
  }

  /// Captain pressed "payment received" on a cash trip. Marks it paid on the
  /// server (which unlocks the rider) and then finishes up.
  Future<void> confirmCashPayment() async {
    final trip = state.activeTrip;
    if (trip == null || state.isBusy) return;
    emit(state.copyWith(isBusy: true, clearError: true));
    try {
      await _realtime.confirmCashPayment(trip.tripId);
      _finishTrip();
    } catch (_) {
      emit(
        state.copyWith(isBusy: false, error: 'تعذّر تأكيد الدفع، حاول مجددا'),
      );
    }
  }

  /// Dismiss the completed panel once payment is already settled (e.g. the rider
  /// paid online).
  void finishTrip() => _finishTrip();

  /// Visa escape hatch: the client refused / failed to pay by card. Report it
  /// to the server (which releases the rider's app from its payment screen),
  /// then close out the trip. The trip stays unpaid (no Paid record).
  Future<void> markVisaRefusedAndFinish() async {
    final trip = state.activeTrip;
    if (trip == null || state.isBusy) return;
    emit(state.copyWith(isBusy: true, clearError: true));
    try {
      await _realtime.reportPaymentRefused(trip.tripId);
      _finishTrip();
    } catch (_) {
      emit(
        state.copyWith(
          isBusy: false,
          error: 'تعذّر تسجيل رفض الدفع، حاول مجددا',
        ),
      );
    }
  }

  /// Clear the served trip, go available again, and refresh history/earnings.
  void _finishTrip({bool notifyCompleted = true}) {
    if (!state.hasActiveTrip) return;
    emit(state.copyWith(isBusy: false, clearActiveTrip: true));
    final block = _offlineAfterTripBlock;
    if (block != null) {
      _offlineAfterTripBlock = null;
      unawaited(_goOfflineBecauseBlocked(block));
      if (notifyCompleted) onTripCompleted?.call();
      return;
    }
    unawaited(
      _realtime
          .updateDriverStatus(
            isAvailable: true,
            lat: _lastPosition?.latitude,
            lng: _lastPosition?.longitude,
          )
          .catchError((_) {}),
    );
    if (notifyCompleted) onTripCompleted?.call();
  }

  /// Backend says the active trip's payment is settled. If the ride is already
  /// completed, finish; otherwise remember it so the completed-stage button
  /// shows "done" instead of "confirm cash".
  void _handlePaymentUpdated() {
    if (isClosed || !state.hasActiveTrip) return;
    if (state.stage == TripStage.completed) {
      _finishTrip();
    } else {
      emit(state.copyWith(activeTripPaid: true));
    }
  }

  @override
  Future<void> close() async {
    _closing = true;
    _syncTimer?.cancel();
    _syncTimer = null;
    _locationTimer?.cancel();
    _locationTimer = null;
    unawaited(TripRingService.instance.stop());
    WidgetsBinding.instance.removeObserver(this);
    await _offerPushSub?.cancel();
    await _positionSub?.cancel();
    await _onlineBlockedSub?.cancel();
    await _realtime.disconnect();
    return super.close();
  }
}
