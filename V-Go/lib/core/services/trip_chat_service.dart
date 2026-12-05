import 'dart:async';
import 'dart:developer';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:signalr_netcore/signalr_client.dart';

import '../api/dio_factory.dart';
import '../config/app_config.dart';
import '../utils/app_constants.dart';

/// One message of the rider <-> captain chat of a trip (`TripChatMessageDto`).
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

  bool get isMine =>
      AppConstants.kUserId.isNotEmpty && senderId == AppConstants.kUserId;

  factory TripChatMessage.fromJson(Map<dynamic, dynamic> json) {
    return TripChatMessage(
      id: (json['id'] ?? '').toString(),
      tripId: (json['tripId'] ?? '').toString(),
      senderId: (json['senderId'] ?? '').toString(),
      senderRole: (json['senderRole'] ?? '').toString(),
      content: (json['content'] ?? '').toString(),
      sentAt:
          DateTime.tryParse((json['sentAt'] ?? '').toString())?.toLocal() ??
          DateTime.now(),
    );
  }
}

/// The trip is not active any more (server 409): reading is allowed, sending
/// is not.
class TripChatClosedException implements Exception {
  const TripChatClosedException(this.message);
  final String message;
}

/// REST + SignalR (`/tripChatHub`) client for the trip chat. One shared
/// instance keeps the hub joined for the current trip so a message that
/// arrives while the chat screen is closed can raise the unread dot.
class TripChatService {
  TripChatService._() {
    _build();
  }
  static final TripChatService instance = TripChatService._();

  static const String closedMessage = 'المحادثة متاحة أثناء الرحلة فقط';

  late final HubConnection _hub;
  bool _connected = false;
  Future<void>? _connecting;
  String _userId = '';
  final Set<String> _joined = {};

  final StreamController<TripChatMessage> _messages =
      StreamController<TripChatMessage>.broadcast();
  Stream<TripChatMessage> get messages => _messages.stream;

  /// Trip ids with a message the user has not opened yet.
  final ValueNotifier<Set<String>> unread = ValueNotifier(<String>{});

  /// Trip whose chat screen is on screen right now (no unread dot for it).
  String? openTripId;

  void _build() {
    _hub = HubConnectionBuilder()
        .withUrl(
          AppConfig.hubUrl('tripChatHub'),
          options: HttpConnectionOptions(
            requestTimeout: 60000,
            accessTokenFactory: () async => AppConstants.kToken,
          ),
        )
        .withAutomaticReconnect()
        .build();

    _hub.on('TripChatMessage', (args) {
      final raw = (args != null && args.isNotEmpty) ? args.first : null;
      if (raw is! Map) return;
      final message = TripChatMessage.fromJson(raw);
      _messages.add(message);
      if (!message.isMine && message.tripId != openTripId) {
        markUnread(message.tripId);
      }
    });
    _hub.onclose(({error}) {
      _connected = false;
      _joined.clear();
      log('TripChatHub closed: $error', name: 'TripChat');
    });
    _hub.onreconnected(({connectionId}) async {
      _connected = true;
      final trips = _joined.toList();
      _joined.clear();
      for (final t in trips) {
        await join(t);
      }
    });
  }

  void markUnread(String tripId) {
    if (unread.value.contains(tripId)) return;
    unread.value = {...unread.value, tripId};
  }

  void clearUnread(String tripId) {
    if (!unread.value.contains(tripId)) return;
    unread.value = {...unread.value}..remove(tripId);
  }

  Future<void> _ensureConnected() async {
    if (_connected && _userId != AppConstants.kUserId) {
      // Another account signed in: drop the previous identity's connection
      // (its groups and token) before joining as the new user.
      try {
        await _hub.stop();
      } catch (_) {}
      _connected = false;
      _joined.clear();
      unread.value = <String>{};
    }
    if (_connected) return;
    await (_connecting ??= () async {
      try {
        await _hub.start();
        _connected = true;
        _userId = AppConstants.kUserId;
      } finally {
        _connecting = null;
      }
    }());
  }

  /// Join the trip's group (idempotent). Failures are logged, never thrown:
  /// the REST history still works and the screen can retry.
  Future<void> join(String tripId) async {
    if (AppConstants.kToken.isEmpty || tripId.isEmpty) return;
    try {
      await _ensureConnected();
      if (_joined.contains(tripId)) return;
      await _hub.invoke('JoinTrip', args: [tripId]);
      _joined.add(tripId);
    } catch (e) {
      log('JoinTrip failed: $e', name: 'TripChat');
    }
  }

  Future<void> leave(String tripId) async {
    if (!_connected || !_joined.remove(tripId)) return;
    try {
      await _hub.invoke('LeaveTrip', args: [tripId]);
    } catch (e) {
      log('LeaveTrip failed: $e', name: 'TripChat');
    }
  }

  Future<List<TripChatMessage>> fetchMessages(String tripId) async {
    final res = await DioFactory.getDio().get('TripChat/$tripId/messages');
    final data = res.data;
    if (data is! List) return const [];
    return data
        .whereType<Map>()
        .map(TripChatMessage.fromJson)
        .toList(growable: false);
  }

  /// Throws [TripChatClosedException] on 409.
  Future<TripChatMessage> send(String tripId, String content) async {
    try {
      final res = await DioFactory.getDio().post(
        'TripChat/$tripId/messages',
        data: {'content': content},
      );
      return TripChatMessage.fromJson(res.data as Map);
    } on DioException catch (e) {
      if (e.response?.statusCode == 409) {
        final data = e.response?.data;
        throw TripChatClosedException(
          data is Map && data['message'] != null
              ? data['message'].toString()
              : closedMessage,
        );
      }
      rethrow;
    }
  }
}
