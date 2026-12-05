import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';

import '../../../core/theming/app_colors.dart';
import '../../../core/theming/app_style.dart';
import '../../../core/utils/widgets/chat_widgets.dart';
import '../data/admin_chat_service.dart';

/// "مراسلة الإدارة": the captain's single support thread with the admins.
class AdminChatView extends StatefulWidget {
  const AdminChatView({super.key});

  @override
  State<AdminChatView> createState() => _AdminChatViewState();
}

class _AdminChatViewState extends State<AdminChatView> {
  final _service = AdminChatService.instance;
  final _input = TextEditingController();
  final _scroll = ScrollController();
  final List<AdminChatMessage> _messages = [];
  final List<StreamSubscription<dynamic>> _subs = [];
  bool _loading = true;
  bool _loadFailed = false;
  bool _sending = false;

  @override
  void initState() {
    super.initState();
    _service.setChatOpen(true);
    _service.start();
    _subs
      ..add(_service.incoming.listen(_onIncoming))
      ..add(_service.pollTicks.listen((_) => _load(silent: true)));
    _load();
  }

  @override
  void dispose() {
    _service.setChatOpen(false);
    for (final s in _subs) {
      s.cancel();
    }
    _input.dispose();
    _scroll.dispose();
    super.dispose();
  }

  Future<void> _load({bool silent = false}) async {
    if (!silent) {
      setState(() {
        _loading = true;
        _loadFailed = false;
      });
    }
    try {
      final list = await _service.fetch();
      if (!mounted) return;
      final before = _messages.length;
      setState(() {
        for (final m in list) {
          _merge(m);
        }
        _loading = false;
      });
      if (_messages.length != before) _toBottom();
    } catch (_) {
      if (!mounted || silent) return;
      setState(() {
        _loading = false;
        _loadFailed = true;
      });
    }
  }

  void _merge(AdminChatMessage m) {
    if (_messages.any((e) => e.id == m.id)) return;
    _messages.add(m);
    _messages.sort((a, b) {
      final c = a.sentAt.compareTo(b.sentAt);
      return c != 0 ? c : a.sentAt.compareTo(b.sentAt) == 0 ? a.id.compareTo(b.id) : 0;
    });
  }

  void _onIncoming(AdminChatMessage m) {
    if (!mounted) return;
    setState(() => _merge(m));
    _toBottom();
    // Viewing the chat counts as reading: the GET marks admin messages read.
    if (m.fromAdmin) unawaited(_service.fetch().catchError((_) => <AdminChatMessage>[]));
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
    if (text.isEmpty || _sending) return;
    setState(() => _sending = true);
    try {
      final msg = await _service.send(text);
      if (!mounted) return;
      _input.clear();
      setState(() => _merge(msg));
      _toBottom();
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(e.toString())),
      );
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(
          'مراسلة الإدارة',
          style: AppStyle.title.copyWith(color: AppColors.black),
        ),
      ),
      body: Column(
        children: [
          Expanded(child: _body()),
          ChatInputBar(controller: _input, onSend: _send, sending: _sending),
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
      return Center(
        child: Padding(
          padding: EdgeInsets.all(24.w),
          child: Text(
            'اكتب رسالتك وهترد عليك الإدارة في أقرب وقت',
            textAlign: TextAlign.center,
            style: AppStyle.hint,
          ),
        ),
      );
    }
    return ListView.builder(
      controller: _scroll,
      padding: EdgeInsets.all(12.w),
      itemCount: _messages.length,
      itemBuilder: (_, i) {
        final m = _messages[i];
        return ChatBubble(
          text: m.content,
          time: m.sentAt,
          mine: !m.fromAdmin,
          senderName: m.fromAdmin ? m.senderName : null,
        );
      },
    );
  }
}
