import 'dart:async';
import 'dart:developer';

import 'package:dio/dio.dart';
import 'package:equatable/equatable.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:geolocator/geolocator.dart';

import '../../../../../core/api/api_service.dart';
import '../../../../../core/api/end_points.dart';
import '../../../../../core/di/di.dart';
import '../../../../../core/errors/exception.dart';
import '../../../../../core/helpers/extensions.dart';
import '../../../../../core/helpers/play_notification_sound.dart';
import '../../../../../core/services/firebase_notification_service.dart';
import '../../../../../core/services/trip_service.dart';
import '../../../../../core/utils/app_constants.dart';
import '../../../../../core/utils/model/current_trip_model.dart';
import '../../../data/model/fare_quote_model.dart';
import '../../../data/model/new_trip_requested_for_driver_model.dart';
import '../../../data/model/payment_status_model.dart';
import '../../../data/model/trip_approved_for_client_model.dart';
import '../../../data/model/trip_request_model.dart';

part 'realtime_trip_state.dart';

class RealTimeTripCubit extends Cubit<RealTimeTripState>
    with WidgetsBindingObserver {
  final TripService _tripService;
  bool _lifecycleObserved = false;

  /// The completed trip the rider already rated. The server keeps returning a
  /// completed-unrated trip as "current" for a short while, so a late socket
  /// push or poll for it must not bring the home "current trip" card back.
  String? _dismissedTripId;

  RealTimeTripCubit(this._tripService) : super(const RealTimeTripState());

  /// When the app returns to the foreground, re-pull the current trip — covers
  /// the case where events were missed while backgrounded but the socket never
  /// fully dropped (so onreconnected wouldn't fire).
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(_pollCurrentTrip());
    }
  }

  // ---- Missed-event safety net ---------------------------------------------
  // SignalR never replays events sent while the socket was down, so during an
  // active trip we periodically ask for the authoritative current trip. Polls
  // that bring nothing new are dropped (see _listenForReceiveCurrentTrip) so
  // they don't redraw the map or recompute routes.

  StreamSubscription<void>? _pushSub;
  Timer? _syncTimer;
  bool _pollInFlight = false;
  bool _syncInFlight = false;

  static const _syncedStatuses = {
    'Pending',
    'Accepted',
    'Arrived',
    'InProgress',
    'Completed',
  };

  void _updateSyncTimer(RealTimeTripState s) {
    final needsSync =
        s.tripId.isNotEmpty && _syncedStatuses.contains(s.tripStatus) &&
        !(s.tripStatus == 'Completed' &&
            s.paymentStatusModel?.paymentStatus == 'Paid');
    if (needsSync && _syncTimer == null) {
      _syncTimer = Timer.periodic(
        const Duration(seconds: 15),
        (_) => _pollCurrentTrip(),
      );
    } else if (!needsSync && _syncTimer != null) {
      _syncTimer!.cancel();
      _syncTimer = null;
    }
  }

  Future<void> _pollCurrentTrip() async {
    if (isClosed || _syncInFlight) return;
    _syncInFlight = true;
    final tripId = state.tripId;
    final tripStatus = state.tripStatus;
    try {
      final api = getIt<ApiServices>();
      dynamic data;
      try {
        data = await api.get('Trip/currentTrip', queryParameters: {
          'userId': AppConstants.kUserId,
          'role': AppConstants.kRole == 'Driver' ? 'Driver' : 'Client',
        });
      } on DioException catch (e) {
        if (e.response?.statusCode != 404 || tripId.isEmpty) rethrow;
        // Cancelled and settled trips can disappear from currentTrip. Only an
        // explicit terminal status for this ID may end the local ride.
        data = await api.get(EndPoint.getTripById(tripId));
      }
      if (isClosed || state.tripId != tripId ||
          state.tripStatus != tripStatus) return;
      final payload = Map<String, dynamic>.from(data as Map);
      if (tripId.isNotEmpty && payload['tripId'] != tripId) return;
      final status = payload['status'] as String?;
      if (status == 'Canceled' || status == 'Cancelled' ||
          (status == 'Completed' && tripStatus != 'Completed')) {
        _emitTripEndedForClient(status!);
        return;
      }
      _pollInFlight = true;
      _tripService.receiveCurrentTrip?.call([payload]);
    } catch (_) {
      // A failed request is not evidence that the trip ended. Retry next tick.
    } finally {
      _pollInFlight = false;
      _syncInFlight = false;
    }
  }

  Future<void> connect() async {
    emit(state.copyWith(status: RealTimeTripStatus.connecting));
    try {
      await _tripService.connect();
      emit(state.copyWith(status: RealTimeTripStatus.connected));
      _initTripListeners();
      // Recover trip state on every (re)connect so the UI never gets stuck on a
      // stale "searching" screen after missing a live event while disconnected.
      _tripService.onReconnected = () => unawaited(_pollCurrentTrip());
      unawaited(_pollCurrentTrip());
      if (!_lifecycleObserved) {
        WidgetsBinding.instance.addObserver(this);
        _lifecycleObserved = true;
      }
      // A trip push means the trip changed — re-sync now in case the live
      // event was lost with a dead socket.
      _pushSub ??= FirebaseNotificationService.pushReceived.stream.listen(
        (_) => _pollCurrentTrip(),
      );
    } catch (e) {
      if (isClosed) return;
      emit(
        state.copyWith(
          status: RealTimeTripStatus.error,
          errorMessage: 'حدث خطأ ما , يرجى المحاولة مجددا',
        ),
      );
    }
  }

  Future<void> requestTrip(TripRequestModel tripRequest) async {
    emit(state.copyWith(status: RealTimeTripStatus.requestTripLoading));
    try {
      final tripId = await _tripService.requestTrip(tripRequest);
      emit(
        state.copyWith(
          status: RealTimeTripStatus.requestTripSuccess,
          tripId: tripId,
        ),
      );
    } on OutstandingDebtException catch (e) {
      if (isClosed) return;
      emit(
        state.copyWith(
          status: RealTimeTripStatus.requestTripDebtBlocked,
          errorMessage: e.message,
        ),
      );
    } catch (e) {
      if (isClosed) return;
      emit(
        state.copyWith(
          status: RealTimeTripStatus.requestTripFailure,
          errorMessage: ServerFailure.fromError(e).errMessage,
        ),
      );
    }
  }

  /// The rider's unpaid refused trip (null if none or on error).
  Future<OutstandingDebt?> getOutstandingDebt() async {
    try {
      return await _tripService.getOutstandingDebt();
    } catch (_) {
      return null;
    }
  }

  Future<void> approveAndAssignDriverToTrip(
    String tripId,
    String driverLat,
    String driverLng,
  ) async {
    emit(state.copyWith(status: RealTimeTripStatus.tripApproveLoading));
    try {
      await _tripService.approveAndAssignDriverToTrip(
        tripId,
        driverLat,
        driverLng,
      );
      emit(
        state.copyWith(
          status: RealTimeTripStatus.tripApproveSuccess,
          successMessage: 'تم قبول الطلب بنجاح',
        ),
      );
    } catch (e) {
      if (isClosed) return;
      emit(
        state.copyWith(
          status: RealTimeTripStatus.tripApproveFailure,
          errorMessage: ServerFailure.fromError(e).errMessage,
        ),
      );
    }
  }

  Future<void> arrivedDriverToClient(String tripId) async {
    emit(
      state.copyWith(status: RealTimeTripStatus.arrivedDriverToClientLoading),
    );
    try {
      await _tripService.arrivedDriverToClient(tripId);
      emit(
        state.copyWith(status: RealTimeTripStatus.arrivedDriverToClientSuccess),
      );
    } catch (e) {
      if (isClosed) return;
      emit(
        state.copyWith(
          status: RealTimeTripStatus.arrivedDriverToClientFailure,
          errorMessage: ServerFailure.fromError(e).errMessage,
        ),
      );
    }
  }

  Future<void> startTrip(String tripId) async {
    emit(state.copyWith(status: RealTimeTripStatus.startTripLoading));
    try {
      await _tripService.startTrip(tripId);
      emit(state.copyWith(status: RealTimeTripStatus.startTripSuccess));
    } catch (e) {
      if (isClosed) return;
      emit(
        state.copyWith(
          status: RealTimeTripStatus.startTripFailure,
          errorMessage: ServerFailure.fromError(e).errMessage,
        ),
      );
    }
  }

  Future<void> endTrip(String tripId) async {
    emit(state.copyWith(status: RealTimeTripStatus.endTripLoading));
    try {
      await _tripService.endTrip(tripId);
      emit(
        state.copyWith(
          status: RealTimeTripStatus.endTripSuccess,
          successMessage: 'تم انهاء الرحلة بنجاح',
        ),
      );
    } catch (e) {
      if (isClosed) return;
      emit(
        state.copyWith(
          status: RealTimeTripStatus.endTripFailure,
          errorMessage: ServerFailure.fromError(e).errMessage,
        ),
      );
    }
  }

  Future<void> cancelTrip({String? tripId, String? reason}) async {
    emit(state.copyWith(status: RealTimeTripStatus.cancelTripLoading));
    try {
      await _tripService.cancelTrip(
        tripId ?? state.tripId,
        AppConstants.kUserId,
        reason: reason,
      );
      emit(
        state.copyWith(
          status: RealTimeTripStatus.cancelTripSuccess,
          resetCurrentTrip: true,
          successMessage: 'تم إلغاء الرحلة بنجاح',
        ),
      );
    } catch (e) {
      if (isClosed) return;
      emit(
        state.copyWith(
          status: RealTimeTripStatus.cancelTripFailure,
          errorMessage: ServerFailure.fromError(e).errMessage,
        ),
      );
      // The screen may be behind the server (e.g. a missed "accepted" event
      // left it on "waiting for a captain"): ask for the real trip state.
      _tripService.requestCurrentTrip().catchError((Object _) {});
    }
  }

  Future<void> disconnect() async {
    emit(state.copyWith(status: RealTimeTripStatus.disconnected));
    try {
      await _tripService.disconnect();
      emit(state.copyWith(status: RealTimeTripStatus.disconnected));
    } catch (e) {
      emit(
        state.copyWith(
          status: RealTimeTripStatus.error,
          errorMessage: 'حدث خطأ ما , يرجى المحاولة مجددا',
        ),
      );
    }
  }

  Future<void> payTripInCash(String tripId, String driverId) async {
    emit(state.copyWith(status: RealTimeTripStatus.payTripInCashLoading));
    try {
      await _tripService.payTripInCash(tripId, driverId);
      emit(
        state.copyWith(
          status: RealTimeTripStatus.payTripInCashSuccess,
          successMessage: 'تم دفع الرحلة بنجاح',
        ),
      );
    } catch (e) {
      if (isClosed) return;
      emit(
        state.copyWith(
          status: RealTimeTripStatus.payTripInCashFailure,
          errorMessage: ServerFailure.fromError(e).errMessage,
        ),
      );
    }
  }

  void _initTripListeners() {
    _listenForTripApprovedForClient();
    _listenForTripStartedForClient();
    _listenForTripEndedForClient();
    _listenForClientArrivedTrip();
    _listenForNewTripRequestedForDriver();
    _listenForTripStartedForDriver();
    _listenForTripEndedForDriver();
    _listenForDriverArrivedTrip();
    _listenForTripCancelledByClient();
    _listenForReceivedPendingTrips();
    _listenForReceiveCurrentTrip();
    _listenForTripCancelledForTripDriver();
    _listenForTripTakenByAnotherDriver();
    _listenForTripPaymentUpdated();
    _listenForTripPaymentRefused();
    _listenForTripCancelledForClient();
    _listenForDriverCancelledTrip();
    _listenForReceiveDriverLocation();
    _listenForNoCurrentTrip();
  }

  void _listenForReceiveDriverLocation() {
    _tripService.receiveDriverLocation = (data) {
      if (data.isNullOrEmpty()) return;
      final map = data![0] as Map<String, dynamic>;
      final lat = (map['lat'] ?? map['Lat']) as num?;
      final lng = (map['lng'] ?? map['Lng']) as num?;
      if (lat == null || lng == null) return;
      emit(
        state.copyWith(
          status: RealTimeTripStatus.driverLocationReceived,
          driverLat: lat.toDouble(),
          driverLng: lng.toDouble(),
        ),
      );
    };
  }

  void _listenForTripApprovedForClient() {
    _tripService.tripApprovedForClient = (data) {
      if (data.isNullOrEmpty()) return;
      final trip = TripApprovedForClientModel.fromJson(
        data![0] as Map<String, dynamic>,
      );
      emit(
        state.copyWith(
          status: RealTimeTripStatus.tripApprovedForClientReceived,
          tripApprovedForClient: trip,
          tripId: trip.tripId,
          tripStatus: trip.status,
        ),
      );
      playNotificationSound(SoundType.accept);
    };
  }

  void _listenForNewTripRequestedForDriver() {
    _tripService.newTripRequestedForDriver = (data) {
      if (data.isNullOrEmpty()) return;

      final newTrip = NewTripRequestedForDriverModel.fromJson(
        data![0] as Map<String, dynamic>,
      );
      final updatedList = List<NewTripRequestedForDriverModel>.from(
        state.tripRequestedListForDriver,
      )..add(newTrip);
      emit(
        state.copyWith(
          status: RealTimeTripStatus.newRequestedTripsForDriver,
          tripRequestedListForDriver: updatedList,
        ),
      );
      playNotificationSound(SoundType.free);
    };
  }

  void _listenForReceivedPendingTrips() {
    _tripService.receivePendingTrips = (data) {
      if (data.isNullOrEmpty()) return;
      final receivedPendingTrips = (data as List<dynamic>)
          .map(
            (item) => NewTripRequestedForDriverModel.fromJson(
              item as Map<String, dynamic>,
            ),
          )
          .toList();

      final updatedList = List<NewTripRequestedForDriverModel>.from(
        state.tripRequestedListForDriver,
      )..addAll(receivedPendingTrips);

      emit(
        state.copyWith(
          status: RealTimeTripStatus.newRequestedTripsForDriver,
          tripRequestedListForDriver: updatedList,
        ),
      );
    };
  }

  void _listenForReceiveCurrentTrip() {
    _tripService.receiveCurrentTrip = (data) {
      if (data.isNullOrEmpty()) return;
      final currentTrip = CurrentTripModel.fromJson(
        data![0] as Map<String, dynamic>,
      );
      final wasPoll = _pollInFlight;
      _pollInFlight = false;
      if (_dismissedTripId != null) {
        if (currentTrip.tripId == _dismissedTripId &&
            currentTrip.tripStatus == 'Completed') {
          return;
        }
        _dismissedTripId = null;
      }
      final unchanged =
          state.currentTrip?.tripId == currentTrip.tripId &&
          state.tripStatus == currentTrip.tripStatus &&
          (state.paymentStatusModel?.paymentStatus == 'Paid') ==
              currentTrip.isPaid;
      if (wasPoll && unchanged) return;
      emit(
        state.copyWith(
          status: RealTimeTripStatus.currentTripReceived,
          currentTrip: currentTrip,
          // Keep state.tripId in sync with the recovered trip so cancel/pay
          // target the right trip after a reconnect/resume (otherwise a
          // recovered pending ride cancels with an empty id → 404 → stuck).
          tripId: currentTrip.tripId,
          tripStatus: currentTrip.tripStatus,
          tripPrice: currentTrip.riderPrice,
          isFreeRide: currentTrip.isFreeRide,
          paymentStatusModel: PaymentStatusModel(
            paymentMessage: '',
            paymentStatus:
                currentTrip.isPaid || currentTrip.isFreeRide ? 'Paid' : 'Pending',
          ),
        ),
      );
    };
  }

  /// The rider rated the finished trip: drop it so the home screen stops
  /// showing it as the current trip, and stop the REST resync.
  void clearFinishedTrip() {
    final finishedId = state.currentTrip?.tripId ?? state.tripId;
    if (finishedId.isNotEmpty) _dismissedTripId = finishedId;
    emit(
      state.copyWith(
        status: RealTimeTripStatus.initial,
        resetCurrentTrip: true,
        tripId: '',
        tripStatus: 'Pending',
        tripPrice: 0.0,
        isFreeRide: false,
        paymentStatusModel: PaymentStatusModel(
          paymentMessage: '',
          paymentStatus: 'Pending',
        ),
      ),
    );
  }

  void _listenForTripStartedForClient() {
    _tripService.tripStartedForClient = (data) {
      if (data.isNullOrEmpty()) return;
      final tripStatus = (data![0] as Map<String, dynamic>)['status'] as String;
      emit(
        state.copyWith(
          status: RealTimeTripStatus.tripStartedForClientReceived,
          tripStatus: tripStatus,
        ),
      );
      playNotificationSound(SoundType.begin);
    };
  }

  void _listenForTripStartedForDriver() {
    _tripService.tripStartedForDriver = (data) {
      if (data.isNullOrEmpty()) return;
      final tripStatus = (data![0] as Map<String, dynamic>)['status'] as String;
      emit(
        state.copyWith(
          status: RealTimeTripStatus.tripStartedForDriverReceived,
          tripStatus: tripStatus,
        ),
      );
    };
  }

  void _listenForTripEndedForClient() {
    _tripService.tripEndedForClient = (data) {
      if (data.isNullOrEmpty()) return;
      final tripStatus = (data![0] as Map<String, dynamic>)['status'] as String;
      _emitTripEndedForClient(tripStatus);
    };
  }

  void _emitTripEndedForClient(String tripStatus) {
    if (isClosed || state.tripStatus == tripStatus) return;
    emit(state.copyWith(
      status: RealTimeTripStatus.tripEndedForClientReceived,
      tripStatus: tripStatus,
      resetCurrentTrip: true,
    ));
    playNotificationSound(SoundType.accept);
  }

  void _listenForTripEndedForDriver() {
    _tripService.tripEndedForDriver = (data) {
      if (data.isNullOrEmpty()) return;
      final tripStatus = (data![0] as Map<String, dynamic>)['status'] as String;
      emit(
        state.copyWith(
          status: RealTimeTripStatus.tripEndedForDriverReceived,
          tripStatus: tripStatus,
          resetCurrentTrip: true,
        ),
      );
      removeTripFromList((data[0] as Map<String, dynamic>)['tripId']);
    };
  }

  void _listenForClientArrivedTrip() {
    _tripService.clientArrivedTrip = (data) {
      if (data.isNullOrEmpty()) return;
      final tripStatus = (data![0] as Map<String, dynamic>)['status'] as String;
      emit(
        state.copyWith(
          status: RealTimeTripStatus.clientArrivedTripReceived,
          tripStatus: tripStatus,
        ),
      );
      playNotificationSound(SoundType.bell);
    };
  }

  void _listenForDriverArrivedTrip() {
    _tripService.driverArrivedTrip = (data) {
      if (data.isNullOrEmpty()) return;
      final tripStatus = (data![0] as Map<String, dynamic>)['status'] as String;
      emit(
        state.copyWith(
          status: RealTimeTripStatus.driverArrivedTripReceived,
          tripStatus: tripStatus,
        ),
      );
    };
  }

  void _listenForTripCancelledByClient() {
    _tripService.tripCanceledByClient = (data) {
      if (data.isNullOrEmpty()) return;
      final tripStatus = (data![0] as Map<String, dynamic>)['status'] as String;
      emit(
        state.copyWith(
          status: RealTimeTripStatus.tripCanceledReceived,
          resetCurrentTrip: true,
          tripStatus: tripStatus,
        ),
      );
      removeTripFromList((data[0] as Map<String, dynamic>)['tripId']);
    };
  }

  /// The server says we have no current trip. If a poll gets this while the
  /// screen still shows an active ride, the trip ended without us hearing
  /// (cancelled / rejected while the socket was down) — reset like a cancel
  /// instead of leaving the rider on a stale "captain on the way".
  void _listenForNoCurrentTrip() {
    _tripService.noCurrentTrip = (message) {
      final wasPoll = _pollInFlight;
      _pollInFlight = false;
      if (!wasPoll || AppConstants.kRole == 'Driver') return;
      // Only the definite "no trip" answer — not a transient server error.
      if (!message.contains('لا توجد رحلة حالية')) return;
      if (state.tripStatus == 'Completed' &&
          state.paymentStatusModel?.paymentStatus != 'Paid') {
        _emitPaymentRefused('تم إغلاق الرحلة من قبل الكابتن');
        return;
      }
      const stale = {'Pending', 'Accepted', 'Arrived', 'InProgress'};
      if (!stale.contains(state.tripStatus)) return;
      emit(
        state.copyWith(
          status: RealTimeTripStatus.tripCanceledReceived,
          resetCurrentTrip: true,
          tripStatus: 'Canceled',
          errorMessage: 'تم إلغاء الرحلة',
        ),
      );
    };
  }

  void _listenForTripCancelledForClient() {
    _tripService.tripCanceledForClient = (data) {
      if (data.isNullOrEmpty() || data![0] is! Map) return;
      final map = Map<String, dynamic>.from(data[0] as Map);
      // Ignore a cancel for a different trip than the one on screen.
      final tripId = (map['tripId'] ?? map['TripId'])?.toString() ?? '';
      final activeId = state.currentTrip?.tripId ?? state.tripId;
      if (tripId.isNotEmpty && activeId.isNotEmpty && tripId != activeId) {
        return;
      }
      final tripStatus =
          (map['status'] ?? map['Status'])?.toString() ?? 'Canceled';
      final reason =
          (map['cancelReason'] ??
                  map['CancelReason'] ??
                  map['reason'] ??
                  map['Reason'] ??
                  map['message'] ??
                  map['Message'])
              ?.toString() ??
          '';
      final String message;
      if (reason.contains('لم يتم العثور على كابتن')) {
        message = 'مفيش كابتن متاح دلوقتي، جرّب تاني';
      } else if (reason.trim().isNotEmpty) {
        message = reason;
      } else {
        message = 'تم إلغاء الرحلة';
      }
      emit(
        state.copyWith(
          status: RealTimeTripStatus.tripCanceledReceived,
          resetCurrentTrip: true,
          tripStatus: tripStatus,
          errorMessage: message,
        ),
      );
    };
  }

  /// The captain cancelled an accepted trip: the server put it back to
  /// searching. Clear the captain's data and go back to "searching".
  void _listenForDriverCancelledTrip() {
    _tripService.driverCancelledTrip = (data) {
      if (AppConstants.kRole == 'Driver') return;
      final payload = data.isNullOrEmpty() || data![0] is! Map
          ? const <String, dynamic>{}
          : Map<String, dynamic>.from(data[0] as Map);
      final tripId = (payload['tripId'] ?? payload['TripId'])?.toString();
      final activeId = state.currentTrip?.tripId ?? state.tripId;
      if (tripId != null &&
          tripId.isNotEmpty &&
          activeId.isNotEmpty &&
          tripId != activeId) {
        return;
      }
      final rawMessage = (payload['message'] ?? payload['Message'])
          ?.toString()
          .trim();
      final message = (rawMessage == null || rawMessage.isEmpty)
          ? 'الكابتن ألغى الرحلة، بندورلك على كابتن تاني'
          : rawMessage;
      emit(
        state.copyWith(
          status: RealTimeTripStatus.driverCancelledTripReceived,
          tripStatus: 'Pending',
          resetCurrentTrip: true,
          errorMessage: message,
        ),
      );
    };
  }

  void _listenForTripCancelledForTripDriver() {
    _tripService.tripCanceledForTripDriver = (data) {
      if (data.isNullOrEmpty()) return;
      final tripStatus = (data![0] as Map<String, dynamic>)['status'] as String;
      emit(
        state.copyWith(
          status: RealTimeTripStatus.tripCanceledReceived,
          resetCurrentTrip: true,
          tripStatus: tripStatus,
        ),
      );
      removeTripFromList((data[0] as Map<String, dynamic>)['tripId']);
      playNotificationSound(SoundType.cancel);
    };
  }

  void _listenForTripTakenByAnotherDriver() {
    _tripService.tripTakenByAnotherDriver = (data) {
      if (data.isNullOrEmpty()) return;
      final tripId = (data![0] as Map<String, dynamic>)['tripId'] as String;
      emit(
        state.copyWith(
          status: RealTimeTripStatus.tripCanceledReceived,
          tripStatus: 'Canceled',
        ),
      );
      removeTripFromList((tripId));
    };
  }

  void _listenForTripPaymentUpdated() {
    _tripService.tripPaymentUpdated = (data) {
      log('payment data : $data');
      if (data.isNullOrEmpty()) return;
      final paymentModel = PaymentStatusModel.fromJson(
        data![0] as Map<String, dynamic>,
      );
      emit(
        state.copyWith(
          status: RealTimeTripStatus.tripPaymentUpdatedReceived,
          paymentStatusModel: paymentModel,
        ),
      );
    };
  }

  /// Captain reported that we refused to pay this Visa trip. The server has
  /// closed it for us, so leave the locked payment screen instead of waiting
  /// for a payment that will never be confirmed.
  void _listenForTripPaymentRefused() {
    _tripService.tripPaymentRefused = (data) {
      if (AppConstants.kRole == 'Driver') return;
      final payload = data.isNullOrEmpty()
          ? const <String, dynamic>{}
          : data![0] as Map<String, dynamic>;
      final tripId = (payload['tripId'] ?? payload['TripId']) as String?;
      final activeId = state.currentTrip?.tripId ?? state.tripId;
      if (tripId != null && activeId.isNotEmpty && tripId != activeId) return;
      _emitPaymentRefused(
        (payload['message'] ?? payload['Message']) as String? ??
            'أبلغ الكابتن أنك رفضت دفع الرحلة',
      );
    };
  }

  void _emitPaymentRefused(String message) {
    emit(
      state.copyWith(
        status: RealTimeTripStatus.tripPaymentRefusedReceived,
        errorMessage: message,
        resetCurrentTrip: true,
        tripStatus: 'Canceled',
      ),
    );
  }

  // used in 2 cancel trip and completed trips
  void removeTripFromList(String tripId) {
    final updatedList = state.tripRequestedListForDriver
        .where((element) => element.tripId != tripId)
        .toList();
    emit(
      state.copyWith(
        status: RealTimeTripStatus.newRequestedTripsForDriver,
        tripRequestedListForDriver: updatedList,
      ),
    );
  }

  void updateTripStatus(String status) {
    emit(
      state.copyWith(
        tripStatus: status,
        status: RealTimeTripStatus.tripApprovedForClientReceived,
      ),
    );
  }

  // Payment UI checks isFreeRide itself, so the payment status is left alone.
  void setFareQuote(FareQuoteModel quote) {
    emit(
      state.copyWith(
        tripPrice: quote.riderPrice,
        isFreeRide: quote.isFreeRide,
        freeRidesLeft: quote.freeRidesLeft,
      ),
    );
  }

  void setTripPrice(double price) {
    emit(state.copyWith(tripPrice: price, isFreeRide: false));
  }

  // TEMP(debug): inject a simulated live captain location, exactly as if it had
  // arrived from the server via ReceiveDriverLocation. Used to verify client
  // live-tracking without a second (captain) device. Remove after verification.
  void debugInjectDriverLocation(double lat, double lng) {
    emit(state.copyWith(
      status: RealTimeTripStatus.driverLocationReceived,
      driverLat: lat,
      driverLng: lng,
    ));
  }

  // ---- Share the rider's live location with the captain -------------------
  // While the captain is heading to the pickup (Accepted/Arrived) the rider's
  // GPS is streamed to the server, which relays it to the captain. The pickup
  // pin alone isn't enough: riders often drop it away from where they stand.

  bool _sharing = false;
  StreamSubscription<Position>? _shareSub;
  Timer? _shareTimer;
  Position? _lastSharedFix;

  @override
  void onChange(Change<RealTimeTripState> change) {
    super.onChange(change);
    _updateSyncTimer(change.nextState);
    if (AppConstants.kRole == 'Driver') return;
    final s = change.nextState.tripStatus;
    final waitingForCaptain = s == 'Accepted' || s == 'Arrived';
    if (waitingForCaptain && !_sharing) {
      _sharing = true;
      unawaited(_startSharingLocation());
    } else if (!waitingForCaptain && _sharing) {
      _stopSharingLocation();
    }
  }

  Future<void> _startSharingLocation() async {
    final perm = await Geolocator.checkPermission();
    if (perm == LocationPermission.denied ||
        perm == LocationPermission.deniedForever) {
      _sharing = false;
      return;
    }
    // Trip moved on (or cubit closed) while we awaited the permission check.
    if (!_sharing || isClosed || _shareSub != null) return;
    _shareSub = Geolocator.getPositionStream(
      locationSettings: const LocationSettings(
        accuracy: LocationAccuracy.high,
        distanceFilter: 5,
      ),
    ).listen((pos) {
      _lastSharedFix = pos;
      unawaited(_tripService.updateClientLocation(pos.latitude, pos.longitude));
    }, onError: (_) {});
    // A rider standing still produces no stream events; resend the last fix so
    // a captain who opens the map late (or reconnects) still sees them.
    _shareTimer = Timer.periodic(const Duration(seconds: 10), (_) {
      final p = _lastSharedFix;
      if (p != null) {
        unawaited(_tripService.updateClientLocation(p.latitude, p.longitude));
      }
    });
  }

  void _stopSharingLocation() {
    _sharing = false;
    _shareSub?.cancel();
    _shareSub = null;
    _shareTimer?.cancel();
    _shareTimer = null;
    _lastSharedFix = null;
  }

  @override
  Future<void> close() {
    _stopSharingLocation();
    _syncTimer?.cancel();
    _pushSub?.cancel();
    if (_lifecycleObserved) WidgetsBinding.instance.removeObserver(this);
    _tripService.dispose();
    return super.close();
  }
}
