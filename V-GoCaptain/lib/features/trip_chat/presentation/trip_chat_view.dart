import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';

import '../../../core/theming/app_colors.dart';
import '../../../core/theming/app_style.dart';
import '../../../core/utils/widgets/chat_widgets.dart';
import '../data/trip_chat_service.dart';

/// Chat with the rider of the trip being served.
class TripChatView extends StatefulWidget {
  const TripChatView({super.key, required this.tripId, this.clientName});

  final String tripId;
  final String? clientName;

  @override
  State<TripChatView> createState() => _TripChatViewState();
}

class _TripChatViewState extends State<TripChatView> {
  final _service = TripChatService.instance;
  final _input = TextEditingController();
  final _scroll = ScrollController();
  final List<TripChatMessage> _messages = [];
  StreamSubscription<TripChatMessage>? _sub;
  bool _loading = true;
  bool _loadFailed = false;
  bool _sending = false;
  bool _closed = false; // 409: chat only open while the trip is active
  String? _closedMessage;

  @override
  void initState() {
    super.initState();
    _service.setChatOpen(widget.tripId);
    _sub = _service.messages.listen(_onIncoming);
    unawaited(_service.join(widget.tripId));
    _load();
  }

  @override
  void dispose() {
    _service.setChatOpen(null);
    unawaited(_service.leave(widget.tripId));
    _sub?.cancel();
    _input.dispose();
    _scroll.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _loadFailed = false;
    });
    try {
      final list = await _service.fetch(widget.tripId);
      if (!mounted) return;
      setState(() {
        // Keep anything pushed while the history request was in flight.
        for (final m in list) {
          _merge(m);
        }
        _loading = false;
      });
      _toBottom();
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _loadFailed = true;
      });
    }
  }

  void _merge(TripChatMessage m) {
    if (m.tripId.isNotEmpty && m.tripId != widget.tripId) return;
    if (_messages.any((e) => e.id == m.id)) return;
    _messages.add(m);
    _messages.sort((a, b) {
      final c = a.sentAt.compareTo(b.sentAt);
      return c != 0 ? c : a.sentAt.compareTo(b.sentAt) == 0 ? a.id.compareTo(b.id) : 0;
    });
  }

  void _onIncoming(TripChatMessage m) {
    if (!mounted) return;
    setState(() => _merge(m));
    _toBottom();
  }

  void _toBottom() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_scroll.hasClients) return;
      _scroll.animateTo(
        _scroll.position.maxScrollExtent,
        duration: const Duration(milliseconds: 200),
        curve: Curves.easeOut,
      );
    });
  }

  Future<void> _send() async {
    final text = _input.text.trim();
    if (text.isEmpty || _sending || _closed) return;
    setState(() => _sending = true);
    try {
      final msg = await _service.send(widget.tripId, text);
      if (!mounted) return;
      _input.clear();
      setState(() => _merge(msg));
      _toBottom();
    } on TripChatRejected catch (e) {
      if (!mounted) return;
      setState(() {
        if (e.closed) {
          _closed = true;
          _closedMessage = e.message;
        }
      });
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(e.message)),
      );
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final name = widget.clientName?.trim() ?? '';
    return Scaffold(
      appBar: AppBar(
        title: Text(
          name.isEmpty ? 'محادثة العميل' : 'محادثة $name',
          style: AppStyle.title.copyWith(color: AppColors.black),
        ),
      ),
      body: Column(
        children: [
          Expanded(child: _body()),
          if (_closed)
            Container(
              width: double.infinity,
              color: AppColors.darkGrey,
              padding: EdgeInsets.symmetric(vertical: 6.h, horizontal: 12.w),
              child: Text(
                _closedMessage ?? 'المحادثة متاحة أثناء الرحلة فقط',
                textAlign: TextAlign.center,
                style: AppStyle.hint,
              ),
            ),
          ChatInputBar(
            controller: _input,
            onSend: _send,
            sending: _sending,
            enabled: !_closed,
            disabledHint: 'المحادثة متاحة أثناء الرحلة فقط',
          ),
        ],
      ),
    );
  }

  Widget _body() {
    if (_loading && _messages.isEmpty) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_loadFailed && _messages.isEmpty) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text('تعذّر تحميل المحادثة', style: AppStyle.hint),
            TextButton(onPressed: _load, child: const Text('إعادة المحاولة')),
          ],
        ),
      );
    }
    if (_messages.isEmpty) {
      return Center(child: Text('ابدأ المحادثة مع العميل', style: AppStyle.hint));
    }
    return ListView.builder(
      controller: _scroll,
      padding: EdgeInsets.all(12.w),
      itemCount: _messages.length,
      itemBuilder: (_, i) {
        final m = _messages[i];
        return ChatBubble(text: m.content, time: m.sentAt, mine: m.isMine);
      },
    );
  }
}
