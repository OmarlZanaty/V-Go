import 'dart:async';
import 'dart:developer';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:signalr_netcore/signalr_client.dart';

import '../../../core/api/api_service.dart';
import '../../../core/api/end_points.dart';
import '../../../core/di/di.dart';
import '../../../core/services/hub_factory.dart';
import '../../../core/utils/app_constants.dart';

/// `DriverAdminMessageDto` (contract section 2).
class AdminChatMessage {
  const AdminChatMessage({
    required this.id,
    required this.fromAdmin,
    required this.senderName,
    required this.content,
    required this.sentAt,
    required this.read,
  });

  final String id;
  final bool fromAdmin;
  final String senderName;
  final String content;
  final DateTime sentAt;
  final bool read;

  static AdminChatMessage? tryParse(Object? raw) {
    if (raw is! Map) return null;
    Object? pick(String a) => raw[a] ?? raw[a[0].toUpperCase() + a.substring(1)];
    final id = pick('id')?.toString();
    final content = pick('content');
    if (id == null || id.isEmpty || content == null) return null;
    return AdminChatMessage(
      id: id,
      fromAdmin: pick('fromAdmin') == true,
      senderName: pick('senderName')?.toString() ?? '',
      content: content.toString(),
      sentAt:
          DateTime.tryParse(pick('sentAt')?.toString() ?? '')?.toLocal() ??
          DateTime.now(),
      read: pick('read') == true,
    );
  }
}

/// Captain <-> admin support thread: REST history/send/unread plus the
/// `/supportChatHub` realtime event `DriverAdminMessage`. If the hub can't
/// connect, a 10 s poll takes over until it does.
class AdminChatService {
  AdminChatService._();
  static final AdminChatService instance = AdminChatService._();

  ApiServices get _api => getIt<ApiServices>();

  HubConnection? _hub;
  Timer? _poll;
  bool _connecting = false;
  bool _chatOpen = false;
  bool _started = false;

  /// Admin messages the captain hasn't read (bell / profile badge).
  final ValueNotifier<int> unread = ValueNotifier<int>(0);

  final _incoming = StreamController<AdminChatMessage>.broadcast();
  Stream<AdminChatMessage> get incoming => _incoming.stream;

  /// Fires every 10 s while the hub is down, so an open chat re-fetches.
  final _pollTicks = StreamController<void>.broadcast();
  Stream<void> get pollTicks => _pollTicks.stream;

  bool get hubConnected => _hub?.state == HubConnectionState.Connected;

  /// The chat screen is open (foreground pushes then skip the banner).
  bool get chatOpen => _chatOpen;

  /// Call once the captain is signed in (idempotent).
  void start() {
    if (_started || AppConstants.kToken.isEmpty) return;
    _started = true;
    unawaited(refreshUnread());
    unawaited(_connectHub());
    _poll = Timer.periodic(const Duration(seconds: 10), (_) => _onPoll());
  }

  Future<void> stop() async {
    _started = false;
    _poll?.cancel();
    _poll = null;
    _chatOpen = false;
    unread.value = 0;
    final hub = _hub;
    _hub = null;
    try {
      await hub?.stop();
    } catch (_) {}
  }

  void setChatOpen(bool open) {
    _chatOpen = open;
    if (open) unread.value = 0;
  }

  Future<void> refreshUnread() async {
    if (AppConstants.kToken.isEmpty) return;
    try {
      final res = await _api.get(EndPoint.driverChatUnread);
      final n = res is Map ? (res['count'] ?? res['Count']) : res;
      if (n is num && !_chatOpen) unread.value = n.toInt();
    } catch (_) {}
  }

  Future<List<AdminChatMessage>> fetch() async {
    final res = await _api.get(EndPoint.driverChatMessages);
    final list = res is List
        ? res
        : (res is Map ? (res['data'] ?? res['items'] ?? []) : const []);
    return (list as List)
        .map(AdminChatMessage.tryParse)
        .whereType<AdminChatMessage>()
        .toList();
  }

  Future<AdminChatMessage> send(String content) async {
    try {
      final res = await _api.post(
        EndPoint.driverChatMessages,
        data: {'content': content},
      );
      final msg = AdminChatMessage.tryParse(res);
      if (msg == null) throw 'تعذّر إرسال الرسالة';
      return msg;
    } on DioException catch (e) {
      final data = e.response?.data;
      throw (data is Map ? data['message']?.toString() : null) ??
          'تعذّر إرسال الرسالة، حاول مرة أخرى';
    }
  }

  void _onPoll() {
    if (!_started) return;
    if (hubConnected) return;
    unawaited(_connectHub());
    if (_chatOpen) {
      _pollTicks.add(null);
    } else {
      unawaited(refreshUnread());
    }
  }

  Future<void> _connectHub() async {
    if (_connecting || hubConnected || !_started) return;
    if (_hub?.state == HubConnectionState.Reconnecting ||
        _hub?.state == HubConnectionState.Connecting) {
      return;
    }
    _connecting = true;
    try {
      final hub = buildAuthedHub('supportChatHub');
      hub.on('DriverAdminMessage', _onMessage);
      hub.onreconnected(({connectionId}) {
        unawaited(refreshUnread());
        // Catch up on anything sent while the link was down.
        if (_chatOpen) _pollTicks.add(null);
      });
      _hub = hub;
      await hub.start();
    } catch (e) {
      log('supportChatHub start failed (polling instead): $e',
          name: 'AdminChatService');
      try {
        await _hub?.stop();
      } catch (_) {}
      _hub = null;
    } finally {
      _connecting = false;
    }
  }

  void _onMessage(List<Object?>? args) {
    final msg = AdminChatMessage.tryParse(
      (args != null && args.isNotEmpty) ? args.first : null,
    );
    if (msg == null) return;
    _incoming.add(msg);
    if (msg.fromAdmin && !_chatOpen) unread.value++;
  }
}
