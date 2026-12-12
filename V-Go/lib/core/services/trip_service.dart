import 'dart:async';
import 'dart:developer';

import 'package:signalr_netcore/signalr_client.dart';

import '../../features/trips/data/model/trip_request_model.dart';
import '../config/app_config.dart';
import '../helpers/account_blocked.dart';
import '../utils/app_constants.dart';

/// RequestTrip was refused because the rider still owes an earlier trip they
/// refused to pay (server status 402).
class OutstandingDebtException implements Exception {
  const OutstandingDebtException(this.message);
  final String message;
}

/// An earlier refused trip the rider must pay before requesting a new one.
class OutstandingDebt {
  const OutstandingDebt({required this.tripId, required this.amount});
  final String tripId;
  final double amount;
}

class TripService {
  late final HubConnection _hubConnection;
  bool _isConnected = false;

  // Listeners
  Function(List<Object?>?)? tripApprovedForClient;
  Function(List<Object?>?)? newTripRequestedForDriver;
  Function(List<Object?>?)? tripStartedForClient;
  Function(List<Object?>?)? tripStartedForDriver;
  Function(List<Object?>?)? tripEndedForClient;
  Function(List<Object?>?)? tripEndedForDriver;
  Function(List<Object?>?)? clientArrivedTrip;
  Function(List<Object?>?)? driverArrivedTrip;
  Function(List<Object?>?)? tripCanceledByClient;
  Function(List<Object?>?)? tripCanceledForClient;
  Function(List<Object?>?)? tripCanceledForTripDriver;
  Function(List<Object?>?)? receivePendingTrips;
  Function(List<Object?>?)? receiveCurrentTrip;
  void Function(String message)? noCurrentTrip;
  Function(List<Object?>?)? receiveDriverLocation;
  Function(List<Object?>?)? tripTakenByAnotherDriver;
  Function(List<Object?>?)? tripPaymentUpdated;
  Function(List<Object?>?)? tripPaymentRefused;
  Function(List<Object?>?)? driverCancelledTrip;

  /// Fired after the socket transparently reconnects, so callers can re-sync the
  /// current trip (SignalR never replays messages missed while disconnected).
  void Function()? onReconnected;

  TripService() {
    _initializeHubConnection();
  }

  void _initializeHubConnection() {
    _hubConnection = HubConnectionBuilder()
        .withUrl(
          AppConfig.hubUrl('tripHub'),
          options: HttpConnectionOptions(
            requestTimeout: 60000,
            accessTokenFactory: () async => AppConstants.kToken,
          ),
        )
        .withAutomaticReconnect()
        .build();

    _initListeners();

    _hubConnection.onclose(({error}) {
      _isConnected = false;
      log(
        'TripHub connection closed: ${error?.toString()}',
        name: 'TripService',
      );
      // withAutomaticReconnect gives up after 4 quick tries (~42s) and then
      // closes for good — on a phone with a flaky network or a backgrounded
      // app that left the rider stuck on a stale trip screen (e.g. "captain on
      // the way" through the whole ride). Keep retrying until we're back.
      if (!_stopRequested) _scheduleReconnect();
    });

    _hubConnection.onreconnected(({connectionId}) {
      _isConnected = true;
      log('TripHub reconnected: $connectionId', name: 'TripService');
      // Pull the authoritative current trip — any events sent while we were
      // disconnected are gone, so this is how the UI recovers from "searching".
      onReconnected?.call();
    });
  }

  void _initListeners() {
    //! TripApproved Listeners
    _hubConnection.on('TripApprovedForClient', (args) {
      tripApprovedForClient?.call(args);
      log('TripApproved received in Client: $args', name: 'TripService');
    });

    //! receivePendingTrips Listeners
    _hubConnection.on('RecievePendingTrips', (args) {
      receivePendingTrips?.call(args);
      log('PendingTrips received in Driver: $args', name: 'TripService');
    });

    //! live driver location during a trip
    _hubConnection.on('ReceiveDriverLocation', (args) {
      receiveDriverLocation?.call(args);
      log('ReceiveDriverLocation received in Client: $args', name: 'TripService');
    });

    // Server answer to SendCurrentTrip when the caller has no current trip.
    _hubConnection.on('ReceiveCurrentTripError', (args) {
      final msg = (args != null && args.isNotEmpty) ? args.first : null;
      noCurrentTrip?.call(msg?.toString() ?? '');
    });

    //! receiveCurrentTrip Listeners
    _hubConnection.on('ReceiveCurrentTrip', (args) {
      receiveCurrentTrip?.call(args);
      log(
        'CurrentTrip received in Driver and client: $args',
        name: 'TripService',
      );
    });

    //! NewTripRequested Listeners
    _hubConnection.on('ReceiveNewTrip', (args) {
      newTripRequestedForDriver?.call(args);
      log('NewTrip requested for Driver: $args', name: 'TripService');
    });

    //! start Trip listeners
    _hubConnection.on('TripStartedForDriver', (args) {
      tripStartedForDriver?.call(args);
      log('TripStarted received in Driver: $args', name: 'TripService');
    });

    _hubConnection.on('TripStartedForClient', (args) {
      tripStartedForClient?.call(args);
      log('TripStarted received in Client: $args', name: 'TripService');
    });

    //! TripArrived Listeners
    _hubConnection.on('DriverArrivedTrip', (args) {
      driverArrivedTrip?.call(args);
      log('TripArrived received in Driver: $args', name: 'TripService');
    });

    _hubConnection.on('ClientArrivedTrip', (args) {
      clientArrivedTrip?.call(args);
      log('TripArrived received in Client: $args', name: 'TripService');
    });

    //! TripEnded Listeners
    _hubConnection.on('TripEndedForDriver', (args) {
      tripEndedForDriver?.call(args);
      log('TripEnded received in Driver: $args', name: 'TripService');
    });

    _hubConnection.on('TripEndedForClient', (args) {
      tripEndedForClient?.call(args);
      log('TripEnded received in Client: $args', name: 'TripService');
    });

    //! TripCanceled Listeners
    _hubConnection.on('TripCancelledByClient', (args) {
      tripCanceledByClient?.call(args);
      log('TripCancelled received to driver: $args', name: 'TripService');
    });
    _hubConnection.on('TripCancelledForClient', (args) {
      tripCanceledForClient?.call(args);
      log('TripCancelled received to Client: $args', name: 'TripService');
    });

    _hubConnection.on('TripCancelledForTripDriver', (args) {
      tripCanceledForTripDriver?.call(args);
      log('TripCancelled received to driver: $args', name: 'TripService');
    });

    //! TripTakenByDriver Listeners
    _hubConnection.on('TripTakenByAnotherDriver', (args) {
      tripTakenByAnotherDriver?.call(args);
      log('TripTakenByDriver received in Drivers: $args', name: 'TripService');
    });

    // Captain reported the rider refused to pay a completed Visa trip.
    _hubConnection.on('TripPaymentRefused', (args) {
      tripPaymentRefused?.call(args);
      log('TripPaymentRefused received in Client: $args', name: 'TripService');
    });

    // The captain cancelled an accepted trip: it went back to searching.
    _hubConnection.on('DriverCancelledTrip', (args) {
      driverCancelledTrip?.call(args);
      log('DriverCancelledTrip received in Client: $args', name: 'TripService');
    });

    // Admin blocked this account while signed in.
    _hubConnection.on('AccountBlocked', (args) {
      final data = (args != null && args.isNotEmpty) ? args.first : null;
      final message = data is Map
          ? (data['message'] ?? data['Message'])?.toString()
          : null;
      AccountBlocked.signOut(message);
    });

    //! TripPaymentUpdated Listeners
    _hubConnection.on('TripPaymentUpdated', (args) {
      tripPaymentUpdated?.call(args);
      log(
        'TripPaymentUpdated received in Client and Drivers: $args',
        name: 'TripService',
      );
    });
  }

  Future<void> connect() async {
    _stopRequested = false;
    if (_isConnected) return;

    try {
      await _hubConnection.start();
      _isConnected = true;
      log('Connected to TripHub', name: 'TripService');
    } catch (e) {
      log('Error connecting to TripHub: $e', name: 'TripService');
      throw 'حدث خطاء اثناء الاتصال , حاول مره اخرى';
    }
  }

  // Set by disconnect() so a deliberate stop isn't undone by the retry loop.
  bool _stopRequested = false;
  Timer? _reconnectTimer;
  int _reconnectAttempt = 0;
  static const List<int> _reconnectBackoffSeconds = [2, 5, 10, 15, 30];

  void _scheduleReconnect() {
    if (_reconnectTimer?.isActive ?? false) return;
    final delay = _reconnectBackoffSeconds[_reconnectAttempt.clamp(
      0,
      _reconnectBackoffSeconds.length - 1,
    )];
    _reconnectAttempt++;
    _reconnectTimer = Timer(Duration(seconds: delay), () async {
      if (_stopRequested || _isConnected) return;
      try {
        await _hubConnection.start();
        _isConnected = true;
        _reconnectAttempt = 0;
        log('TripHub re-established after close', name: 'TripService');
        onReconnected?.call();
      } catch (e) {
        log('TripHub reconnect failed: $e', name: 'TripService');
        _scheduleReconnect();
      }
    });
  }

  /// Reconnect now if the socket is down (e.g. app resumed, push received)
  /// instead of waiting for the next retry. Never throws.
  Future<void> ensureConnected() async {
    if (_isConnected || _stopRequested) return;
    _reconnectTimer?.cancel();
    try {
      await _hubConnection.start();
      _isConnected = true;
      _reconnectAttempt = 0;
      onReconnected?.call();
    } catch (e) {
      log('ensureConnected failed: $e', name: 'TripService');
      _scheduleReconnect();
    }
  }

  /// Ask the server to (re)push the caller's current trip (ReceiveCurrentTrip).
  /// Called on connect/reconnect/resume so the UI recovers after any missed
  /// events instead of being stuck on the last state it saw.
  Future<void> requestCurrentTrip() async {
    if (!_isConnected) {
      // A successful reconnect fires onReconnected, which re-requests.
      await ensureConnected();
      return;
    }
    // Backend UserTripRole enum: Client = 1, Driver = 2.
    final role = AppConstants.kRole == 'Driver' ? 2 : 1;
    try {
      await _hubConnection.invoke(
        'SendCurrentTrip',
        args: [AppConstants.kUserId, role],
      );
      log('Requested current-trip re-sync (role=$role)', name: 'TripService');
    } catch (e) {
      log('requestCurrentTrip failed: $e', name: 'TripService');
    }
  }

  Future<String> requestTrip(TripRequestModel tripRequest) async {
    // A momentarily-down or not-yet-started socket (e.g. mid auto-reconnect, or
    // right after login) shouldn't fail the request outright — (re)connect first.
    // connect() is a no-op if already connected, and only throws the connection
    // error if the server is genuinely unreachable.
    if (!_isConnected) {
      log('Request: socket down, (re)connecting first…', name: 'TripService');
      await connect();
    }

    try {
      final response =
          await _hubConnection.invoke(
                'RequestTrip',
                args: [tripRequest.toJson()],
              )
              as Map<String, dynamic>;
      final isSuccess = response['isSuccess'] as bool;
      if (!isSuccess) {
        final message =
            '${response['message'] ?? 'حدث خطاء اثناء طلب الرحلة , حاول مره اخرى'}';
        if (response['statusCode'] == 402) {
          throw OutstandingDebtException(message);
        }
        throw message;
      }
      final data = response['data'] as Map<String, dynamic>;
      final tripId = data['id'] as String;
      log(
        'Trip requested from client: ${tripRequest.toJson()}, tripId: $tripId',
        name: 'TripService',
      );
      return tripId;
    } catch (e) {
      log('Error requesting trip: $e', name: 'TripService');
      // Surface the server's business message (e.g. "you already have an active
      // trip") instead of masking it; only generic-fallback for transport errors.
      if (e is String || e is OutstandingDebtException) rethrow;
      throw 'حدث خطاء اثناء طلب الرحلة , حاول مره اخرى';
    }
  }

  /// The rider's unpaid refused trip, or null when there is none.
  Future<OutstandingDebt?> getOutstandingDebt() async {
    if (!_isConnected) await connect();
    final response =
        await _hubConnection.invoke('GetOutstandingDebt')
            as Map<String, dynamic>;
    if (response['isSuccess'] != true) return null;
    final data = response['data'] as Map<String, dynamic>;
    return OutstandingDebt(
      tripId: data['tripId'] as String,
      amount: (data['amount'] as num).toDouble(),
    );
  }

  Future<void> approveAndAssignDriverToTrip(
    String tripId,
    String driverLat,
    String driverLng,
  ) async {
    if (!_isConnected) {
      log('Cannot approve trip: Not connected to TripHub', name: 'TripService');
      throw 'حدث خطاء اثناء الاتصال , حاول مره اخرى';
    }

    try {
      await _hubConnection.invoke(
        'ApproveAndAssignDriverToTrip',
        args: [tripId, AppConstants.kUserId, driverLat, driverLng],
      );
      log(
        'Trip $tripId approved and assigned to driver ${AppConstants.kUserId}',
        name: 'TripService',
      );
    } catch (e) {
      log('Error approving trip: $e', name: 'TripService');
      throw 'حدث خطاء اثناء الموافقة على الرحلة , حاول مره اخرى';
    }
  }

  Future<void> startTrip(String tripId) async {
    if (!_isConnected) {
      log('Cannot start trip: Not connected to TripHub', name: 'TripService');
      throw 'حدث خطاء اثناء الاتصال , حاول مره اخرى';
    }

    try {
      await _hubConnection.invoke(
        'StartTrip',
        args: [tripId, AppConstants.kUserId],
      );
      log('Trip $tripId Started', name: 'TripService');
    } catch (e) {
      log('Error starting trip: $e', name: 'TripService');
      throw 'حدث خطاء اثناء بدء الرحلة , حاول مره اخرى';
    }
  }

  /// Rider's live GPS while waiting for the captain; the server relays it to
  /// the trip's captain. Best-effort — a dropped tick is simply skipped.
  Future<void> updateClientLocation(double lat, double lng) async {
    if (!_isConnected) return;
    try {
      await _hubConnection.invoke('UpdateClientLocation', args: [lat, lng]);
    } catch (e) {
      log('updateClientLocation failed: $e', name: 'TripService');
    }
  }

  Future<void> endTrip(String tripId) async {
    if (!_isConnected) {
      log('Cannot end trip: Not connected to TripHub', name: 'TripService');
      throw 'حدث خطاء اثناء الاتصال , حاول مره اخرى';
    }

    try {
      await _hubConnection.invoke(
        'EndTrip',
        args: [tripId, AppConstants.kUserId],
      );
      log('Trip $tripId Ended', name: 'TripService');
    } catch (e) {
      log('Error Ending trip: $e', name: 'TripService');
      throw 'حدث خطاء اثناء انهاء الرحلة , حاول مره اخرى';
    }
  }

  Future<void> arrivedDriverToClient(String tripId) async {
    if (!_isConnected) {
      log('Cannot arrived trip: Not connected to TripHub', name: 'TripService');
      throw 'حدث خطاء اثناء الاتصال , حاول مره اخرى';
    }
    try {
      await _hubConnection.invoke(
        'Arrived',
        args: [tripId, AppConstants.kUserId],
      );
      log('Trip $tripId Arrived', name: 'TripService');
    } catch (e) {
      log('Error arrived trip: $e', name: 'TripService');
      throw 'حدث خطاء اثناء وصول السائق , حاول مره اخرى';
    }
  }

  Future<void> cancelTrip(String tripId, String userId, {String? reason}) async {
    // Cancelling only works over the socket. If the connection dropped (e.g.
    // after a network error) a pending trip would be impossible to cancel and
    // the user gets stuck on the "searching" screen — so reconnect and retry
    // instead of giving up on the first failure.
    if (!_isConnected) {
      log('Cancel: socket down, reconnecting first…', name: 'TripService');
      try {
        await connect().timeout(const Duration(seconds: 10));
      } catch (e) {
        log('Cancel: reconnect attempt failed: $e', name: 'TripService');
      }
    }

    for (var attempt = 1; attempt <= 2; attempt++) {
      Object? result;
      try {
        // A half-dead mobile socket never answers; without a timeout the
        // cancel button spun forever.
        result = await _hubConnection
            .invoke('CancelTripRequest', args: [tripId, userId, reason ?? ''])
            .timeout(const Duration(seconds: 12));
      } catch (e) {
        log('Error canceling trip (attempt $attempt): $e', name: 'TripService');
        if (attempt == 2) {
          throw 'تعذر الاتصال بالخادم لإلغاء الرحلة، تأكد من الإنترنت وحاول مرة أخرى';
        }
        // The connection likely died mid-invoke; force a fresh reconnect.
        _isConnected = false;
        try {
          await connect().timeout(const Duration(seconds: 10));
        } catch (e2) {
          log('Cancel: reconnect before retry failed: $e2', name: 'TripService');
        }
        continue;
      }
      // The hub answers with a Response (PascalCase over SignalR); a refusal
      // used to be shown as "cancelled" while the trip went on.
      if (result is Map) {
        final ok = result['IsSuccess'] ?? result['isSuccess'];
        if (ok == false) {
          final msg = result['Message'] ?? result['message'];
          throw msg is String && msg.isNotEmpty
              ? msg
              : 'حدث خطاء اثناء الغاء الرحلة , حاول مره اخرى';
        }
      }
      log('Trip $tripId Canceled (attempt $attempt)', name: 'TripService');
      return;
    }
  }

  Future<void> payTripInCash(String tripId, String driverId) async {
    // Same resilience as cancelTrip: a dropped socket must not leave a trip
    // stuck on "awaiting payment" — reconnect and retry instead of failing.
    if (!_isConnected) {
      log('PayCash: socket down, reconnecting first…', name: 'TripService');
      try {
        await connect();
      } catch (e) {
        log('PayCash: reconnect attempt failed: $e', name: 'TripService');
      }
    }

    for (var attempt = 1; attempt <= 2; attempt++) {
      try {
        await _hubConnection.invoke('PayTripInCash', args: [tripId, driverId]);
        log('Trip $tripId Paid (attempt $attempt)', name: 'TripService');
        return;
      } catch (e) {
        log('Error paying trip (attempt $attempt): $e', name: 'TripService');
        if (attempt == 2) {
          throw 'حدث خطاء اثناء دفع الرحلة , حاول مره اخرى';
        }
        _isConnected = false;
        try {
          await connect();
        } catch (e2) {
          log('PayCash: reconnect before retry failed: $e2', name: 'TripService');
        }
      }
    }
  }

  Future<void> disconnect() async {
    _stopRequested = true;
    _reconnectTimer?.cancel();
    if (!_isConnected) return;

    try {
      await _hubConnection.stop();
      _isConnected = false;
      log('Disconnected from TripHub', name: 'TripService');
    } catch (e) {
      log('Error disconnecting from TripHub: $e', name: 'TripService');
      rethrow;
    }
  }

  void dispose() => disconnect();
}
