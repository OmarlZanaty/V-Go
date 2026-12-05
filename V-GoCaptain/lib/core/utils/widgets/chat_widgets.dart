import 'package:flutter/material.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';

import '../../theming/app_colors.dart';
import '../../theming/app_style.dart';

/// One chat message bubble. [mine] bubbles sit at the start (right in RTL) in
/// the brand colour; the other side is dark grey.
class ChatBubble extends StatelessWidget {
  const ChatBubble({
    super.key,
    required this.text,
    required this.time,
    required this.mine,
    this.senderName,
  });

  final String text;
  final DateTime time;
  final bool mine;
  final String? senderName;

  @override
  Widget build(BuildContext context) {
    final bg = mine ? AppColors.primary : AppColors.darkGrey;
    final fg = mine ? AppColors.black : AppColors.white;
    final hh = time.hour.toString().padLeft(2, '0');
    final mm = time.minute.toString().padLeft(2, '0');
    return Align(
      alignment: mine ? AlignmentDirectional.centerStart : AlignmentDirectional.centerEnd,
      child: Container(
        constraints: BoxConstraints(maxWidth: MediaQuery.sizeOf(context).width * 0.78),
        margin: EdgeInsets.symmetric(vertical: 4.h),
        padding: EdgeInsets.symmetric(horizontal: 12.w, vertical: 8.h),
        decoration: BoxDecoration(
          color: bg,
          borderRadius: BorderRadius.circular(14.r),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            if (senderName != null && senderName!.isNotEmpty)
              Padding(
                padding: EdgeInsets.only(bottom: 2.h),
                child: Text(
                  senderName!,
                  style: AppStyle.hint.copyWith(
                    fontSize: 11.sp,
                    color: fg.withValues(alpha: 0.7),
                  ),
                ),
              ),
            Text(text, style: AppStyle.body.copyWith(color: fg)),
            SizedBox(height: 2.h),
            Text(
              '$hh:$mm',
              style: AppStyle.hint.copyWith(
                fontSize: 10.sp,
                color: fg.withValues(alpha: 0.6),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Text field + send button. When [enabled] is false the field is locked and
/// shows [disabledHint] instead.
class ChatInputBar extends StatelessWidget {
  const ChatInputBar({
    super.key,
    required this.controller,
    required this.onSend,
    this.enabled = true,
    this.sending = false,
    this.disabledHint,
  });

  final TextEditingController controller;
  final VoidCallback onSend;
  final bool enabled;
  final bool sending;
  final String? disabledHint;

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      top: false,
      child: Container(
        padding: EdgeInsets.fromLTRB(12.w, 8.h, 12.w, 8.h),
        color: AppColors.darkGrey,
        child: Row(
          children: [
            Expanded(
              child: TextField(
                controller: controller,
                enabled: enabled,
                maxLength: 1000,
                minLines: 1,
                maxLines: 4,
                textInputAction: TextInputAction.newline,
                style: AppStyle.body,
                decoration: InputDecoration(
                  counterText: '',
                  hintText: enabled ? 'اكتب رسالتك...' : (disabledHint ?? ''),
                  hintStyle: AppStyle.hint,
                  filled: true,
                  fillColor: AppColors.black,
                  contentPadding: EdgeInsets.symmetric(
                    horizontal: 14.w,
                    vertical: 10.h,
                  ),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(22.r),
                    borderSide: BorderSide.none,
                  ),
                ),
              ),
            ),
            SizedBox(width: 8.w),
            SizedBox(
              width: 44.r,
              height: 44.r,
              child: IconButton.filled(
                style: IconButton.styleFrom(
                  backgroundColor: AppColors.primary,
                  foregroundColor: AppColors.black,
                  disabledBackgroundColor: AppColors.grey.withValues(alpha: 0.3),
                ),
                onPressed: enabled && !sending ? onSend : null,
                icon: sending
                    ? SizedBox(
                        width: 18.r,
                        height: 18.r,
                        child: const CircularProgressIndicator(strokeWidth: 2),
                      )
                    // Icons.send mirrors itself in RTL.
                    : const Icon(Icons.send_rounded),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
