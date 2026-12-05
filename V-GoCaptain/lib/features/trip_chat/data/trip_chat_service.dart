import 'dart:async';
import 'dart:developer';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:signalr_netcore/signalr_client.dart';

import '../../../core/api/api_service.dart';
import '../../../core/di/di.dart';
import '../../../core/api/end_points.dart';
import '../../../core/services/hub_factory.dart';

/// `TripChatMessageDto` (contract section 1).
class TripChatMessage {
  const TripChatMessage({
    required this.id,
    required this.tripId,
    required this.senderId,
    required this.senderRole,
    required this.content,
    required this.sentAt,
  });

  final String id;
  final String tripId;
  final String senderId;
  final String senderRole; // "Client" | "Driver"
  final String content;
  final DateTime sentAt;

  bool get isMine => senderRole == 'Driver';

  static TripChatMessage? tryParse(Object? raw) {
    if (raw is! Map) return null;
    Object? pick(String a) => raw[a] ?? raw[a[0].toUpperCase() + a.substring(1)];
    final id = pick('id')?.toString();
    final content = pick('content');
    if (id == null || id.isEmpty || content == null) return null;
    return TripChatMessage(
      id: id,
      tripId: pick('tripId')?.toString() ?? '',
      senderId: pick('senderId')?.toString() ?? '',
      senderRole: pick('senderRole')?.toString() ?? '',
      content: content.toString(),
      sentAt:
          DateTime.tryParse(pick('sentAt')?.toString() ?? '')?.toLocal() ??
          DateTime.now(),
    );
  }
}

/// The server refused a send (409: the trip isn't active any more, etc.).
class TripChatRejected implements Exception {
  const TripChatRejected(this.message, {this.closed = false});
  final String message;

  /// True for 409: the conversation is no longer open for sending.
  final bool closed;
  @override
  String toString() => message;
}

/// REST history/send plus the `/tripChatHub` realtime channel for the trip the
/// captain is currently serving. One instance (see [TripChatService.instance]).
class TripChatService {
  TripChatService._();
  static final TripChatService instance = TripChatService._();

  ApiServices get _api => getIt<ApiServices>();

  HubConnection? _hub;
  String? _joinedTrip;
  String? _openChatTrip;
  Future<void>? _startFuture;
  Timer? _retry;

  /// Widgets holding the trip's chat open (panel button + chat screen). The
  /// group is left only when the last one lets go, so a remount (new state's
  /// join runs before the old state's leave) never ends up un-joined.
  final Map<String, int> _holds = {};

  final _messages = StreamController<TripChatMessage>.broadcast();
  Stream<TripChatMessage> get messages => _messages.stream;

  /// Unread rider messages for the active trip (drives the dot on the icon).
  final ValueNotifier<int> unread = ValueNotifier<int>(0);

  /// The chat screen calls this so incoming messages don't count as unread.
  void setChatOpen(String? tripId) {
    _openChatTrip = tripId;
    if (tripId != null) unread.value = 0;
  }

  Future<List<TripChatMessage>> fetch(String tripId) async {
    final res = await _api.get(EndPoint.tripChatMessages(tripId));
    final list = res is List
        ? res
        : (res is Map ? (res['data'] ?? res['items'] ?? []) : const []);
    return (list as List)
        .map(TripChatMessage.tryParse)
        .whereType<TripChatMessage>()
        .toList();
  }

  Future<TripChatMessage> send(String tripId, String content) async {
    try {
      final res = await _api.post(
        EndPoint.tripChatMessages(tripId),
        data: {'content': content},
      );
      final msg = TripChatMessage.tryParse(res);
      if (msg == null) {
        throw const TripChatRejected('تعذّر إرسال الرسالة');
      }
      return msg;
    } on DioException catch (e) {
      final data = e.response?.data;
      final serverMsg = data is Map ? data['message']?.toString() : null;
      if (e.response?.statusCode == 409) {
        throw TripChatRejected(
          serverMsg ?? 'المحادثة متاحة أثناء الرحلة فقط',
          closed: true,
        );
      }
      throw TripChatRejected(serverMsg ?? 'تعذّر إرسال الرسالة، حاول مرة أخرى');
    }
  }

  /// Join the trip's chat group and start receiving messages. Every call
  /// must be balanced by one [leave].
  Future<void> join(String tripId) async {
    _holds[tripId] = (_holds[tripId] ?? 0) + 1;
    if (_joinedTrip != tripId) {
      if (_joinedTrip != null) unread.value = 0;
      _joinedTrip = tripId;
    }
    await _ensureHub();
    await _invokeJoin();
  }

  Future<void> leave(String tripId) async {
    final n = (_holds[tripId] ?? 0) - 1;
    if (n > 0) {
      _holds[tripId] = n;
      return;
    }
    _holds.remove(tripId);
    if (_joinedTrip != tripId) return;
    _joinedTrip = null;
    unread.value = 0;
    // No trip chat on screen any more: drop the connection entirely.
    if (_holds.isEmpty) {
      await _stopHub();
    } else {
      final hub = _hub;
      if (hub?.state == HubConnectionState.Connected) {
        try {
          await hub!.invoke('LeaveTrip', args: [tripId]);
        } catch (_) {}
      }
    }
  }

  Future<void> _invokeJoin() async {
    final hub = _hub;
    final trip = _joinedTrip;
    if (hub == null || trip == null) return;
    if (hub.state != HubConnectionState.Connected) return;
    try {
      await hub.invoke('JoinTrip', args: [trip]);
    } catch (e) {
      log('JoinTrip failed: $e', name: 'TripChatService');
    }
  }

  /// Starts the hub unless one is already up or starting; callers awaiting
  /// this always see the outcome of the start in progress.
  Future<void> _ensureHub() {
    final pending = _startFuture;
    if (pending != null) return pending;
    final hub = _hub;
    if (hub != null && hub.state != HubConnectionState.Disconnected) {
      return Future.value();
    }
    final f = _startHub();
    _startFuture = f;
    return f.whenComplete(() {
      if (identical(_startFuture, f)) _startFuture = null;
    });
  }

  Future<void> _startHub() async {
    _retry?.cancel();
    final hub = buildAuthedHub('tripChatHub');
    _hub = hub;
    hub.on('TripChatMessage', _onMessage);
    hub.onreconnected(({connectionId}) => _invokeJoin());
    // Automatic reconnect gave up (or the server closed): try again later
    // while a trip chat is still on screen.
    hub.onclose(({error}) {
      if (!identical(_hub, hub)) return; // stopped on purpose
      _hub = null;
      _scheduleRetry();
    });
    try {
      await hub.start();
    } catch (e) {
      // Chat still works over REST (history + send); realtime retries.
      log('tripChatHub start failed: $e', name: 'TripChatService');
      if (identical(_hub, hub)) _hub = null;
      try {
        await hub.stop();
      } catch (_) {}
      _scheduleRetry();
    }
  }

  void _scheduleRetry() {
    _retry?.cancel();
    if (_joinedTrip == null) return;
    _retry = Timer(const Duration(seconds: 10), () {
      if (_joinedTrip == null) return;
      _ensureHub().then((_) => _invokeJoin());
    });
  }

  Future<void> _stopHub() async {
    _retry?.cancel();
    _retry = null;
    final hub = _hub;
    _hub = null;
    try {
      await hub?.stop();
    } catch (_) {}
  }

  /// A `trip_chat` push arrived in the foreground. Returns true when that
  /// trip's chat is already open (the caller then skips the banner).
  bool onPush(String tripId) {
    if (tripId.isNotEmpty && tripId == _openChatTrip) return true;
    // Realtime down: still light the dot from the push.
    if (_hub?.state != HubConnectionState.Connected &&
        tripId.isNotEmpty &&
        tripId == _joinedTrip &&
        unread.value == 0) {
      unread.value = 1;
    }
    return false;
  }

  void _onMessage(List<Object?>? args) {
    final msg = TripChatMessage.tryParse(
      (args != null && args.isNotEmpty) ? args.first : null,
    );
    if (msg == null) return;
    if (_joinedTrip != null && msg.tripId != _joinedTrip) return;
    _messages.add(msg);
    if (!msg.isMine && _openChatTrip != msg.tripId) unread.value++;
  }

  Future<void> disconnect() async {
    _joinedTrip = null;
    _openChatTrip = null;
    _holds.clear();
    unread.value = 0;
    await _stopHub();
  }
}
