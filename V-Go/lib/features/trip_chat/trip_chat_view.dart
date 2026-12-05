import 'dart:async';

import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

import '../../core/services/trip_chat_service.dart';
import '../../core/theming/app_colors.dart';

/// Rider <-> captain chat of one trip. Opens with the history (REST), then
/// stays live through the trip chat hub. Sending is disabled once the trip is
/// no longer active (server answers 409).
class TripChatView extends StatefulWidget {
  const TripChatView({
    super.key,
    required this.tripId,
    this.otherName,
  });

  final String tripId;
  final String? otherName;

  static Future<void> open(
    BuildContext context, {
    required String tripId,
    String? otherName,
  }) {
    return Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => TripChatView(tripId: tripId, otherName: otherName),
      ),
    );
  }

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
  bool _closed = false;

  static const _mine = Color(0xFF1E6FE8);
  static const _theirs = Color(0xFF2C2F36);

  @override
  void initState() {
    super.initState();
    _service.openTripId = widget.tripId;
    _service.clearUnread(widget.tripId);
    _sub = _service.messages.listen(_onIncoming);
    _service.join(widget.tripId);
    _load();
  }

  @override
  void dispose() {
    if (_service.openTripId == widget.tripId) _service.openTripId = null;
    _sub?.cancel();
    _input.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _onIncoming(TripChatMessage m) {
    if (m.tripId != widget.tripId || !mounted) return;
    if (m.id.isNotEmpty && _messages.any((e) => e.id == m.id)) return;
    setState(() => _messages.add(m));
    _service.clearUnread(widget.tripId);
    _toBottom();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _loadFailed = false;
    });
    try {
      final history = await _service.fetchMessages(widget.tripId);
      if (!mounted) return;
      setState(() {
        // Keep anything that arrived live while the request was in flight.
        final live = _messages
            .where((m) => !history.any((h) => h.id == m.id))
            .toList();
        _messages
          ..clear()
          ..addAll(history)
          ..addAll(live);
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
      final sent = await _service.send(widget.tripId, text);
      if (!mounted) return;
      _input.clear();
      setState(() {
        // The hub echo may have landed first.
        if (!_messages.any((e) => e.id == sent.id)) _messages.add(sent);
      });
      _toBottom();
    } on TripChatClosedException {
      if (mounted) setState(() => _closed = true);
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('تعذّر إرسال الرسالة، حاول مرة أخرى')),
        );
      }
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppColors.black,
      appBar: AppBar(
        title: Text(
          widget.otherName?.trim().isNotEmpty == true
              ? widget.otherName!
              : 'المحادثة',
        ),
      ),
      body: SafeArea(
        child: Column(
          children: [
            Expanded(child: _body()),
            if (_closed)
              Container(
                width: double.infinity,
                color: AppColors.darkGrey,
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 12,
                ),
                child: const Text(
                  TripChatService.closedMessage,
                  textAlign: TextAlign.center,
                  style: TextStyle(color: Colors.white70, fontSize: 13),
                ),
              )
            else
              _composer(),
          ],
        ),
      ),
    );
  }

  Widget _body() {
    if (_loading) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_loadFailed && _messages.isEmpty) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text(
              'تعذّر تحميل المحادثة',
              style: TextStyle(color: Colors.white70),
            ),
            const SizedBox(height: 8),
            TextButton(onPressed: _load, child: const Text('إعادة المحاولة')),
          ],
        ),
      );
    }
    if (_messages.isEmpty) {
      return const Center(
        child: Text(
          'ابدأ المحادثة مع الطرف الآخر',
          style: TextStyle(color: Colors.white54),
        ),
      );
    }
    return ListView.builder(
      controller: _scroll,
      padding: const EdgeInsets.all(12),
      itemCount: _messages.length,
      itemBuilder: (_, i) => _bubble(_messages[i]),
    );
  }

  Widget _bubble(TripChatMessage m) {
    final mine = m.isMine;
    return Align(
      // Physical sides on purpose: mine on the right, theirs on the left,
      // whatever the text direction.
      alignment: mine ? Alignment.centerRight : Alignment.centerLeft,
      child: Container(
        margin: const EdgeInsets.symmetric(vertical: 3),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        constraints: BoxConstraints(
          maxWidth: MediaQuery.of(context).size.width * 0.78,
        ),
        decoration: BoxDecoration(
          color: mine ? _mine : _theirs,
          borderRadius: BorderRadius.circular(14),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              m.content,
              style: const TextStyle(color: Colors.white, fontSize: 15),
            ),
            const SizedBox(height: 3),
            Text(
              DateFormat('hh:mm a', 'ar').format(m.sentAt),
              style: const TextStyle(color: Colors.white60, fontSize: 10),
            ),
          ],
        ),
      ),
    );
  }

  Widget _composer() {
    return Container(
      color: AppColors.darkGrey,
      padding: const EdgeInsets.fromLTRB(12, 8, 8, 8),
      child: Row(
        children: [
          Expanded(
            child: TextField(
              controller: _input,
              minLines: 1,
              maxLines: 4,
              maxLength: 1000,
              textInputAction: TextInputAction.send,
              onSubmitted: (_) => _send(),
              style: const TextStyle(color: Colors.white),
              decoration: InputDecoration(
                hintText: 'اكتب رسالة...',
                hintStyle: const TextStyle(color: Colors.white38),
                counterText: '',
                filled: true,
                fillColor: Colors.white10,
                contentPadding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 10,
                ),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(22),
                  borderSide: BorderSide.none,
                ),
              ),
            ),
          ),
          const SizedBox(width: 6),
          IconButton(
            style: IconButton.styleFrom(backgroundColor: _mine),
            onPressed: _sending ? null : _send,
            icon: _sending
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.send, color: Colors.white, size: 20),
          ),
        ],
      ),
    );
  }
}

/// Chat icon button for the trip cards, with an unread dot.
class TripChatButton extends StatefulWidget {
  const TripChatButton({super.key, required this.tripId, this.otherName});

  final String tripId;
  final String? otherName;

  @override
  State<TripChatButton> createState() => _TripChatButtonState();
}

class _TripChatButtonState extends State<TripChatButton> {
  @override
  void initState() {
    super.initState();
    // Stay joined while the trip card is visible, so a message that arrives
    // with the chat closed raises the dot.
    TripChatService.instance.join(widget.tripId);
  }

  @override
  void didUpdateWidget(covariant TripChatButton old) {
    super.didUpdateWidget(old);
    if (old.tripId != widget.tripId) {
      TripChatService.instance.join(widget.tripId);
    }
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<Set<String>>(
      valueListenable: TripChatService.instance.unread,
      builder: (context, unread, _) {
        final hasUnread = unread.contains(widget.tripId);
        return Stack(
          clipBehavior: Clip.none,
          children: [
            IconButton(
              tooltip: 'محادثة',
              style: IconButton.styleFrom(backgroundColor: AppColors.primary),
              icon: const Icon(
                Icons.chat_bubble_rounded,
                color: AppColors.black,
                size: 20,
              ),
              onPressed: () => TripChatView.open(
                context,
                tripId: widget.tripId,
                otherName: widget.otherName,
              ),
            ),
            if (hasUnread)
              Positioned(
                top: 4,
                right: 4,
                child: Container(
                  width: 11,
                  height: 11,
                  decoration: BoxDecoration(
                    color: Colors.red,
                    shape: BoxShape.circle,
                    border: Border.all(color: AppColors.black, width: 1.5),
                  ),
                ),
              ),
          ],
        );
      },
    );
  }
}
