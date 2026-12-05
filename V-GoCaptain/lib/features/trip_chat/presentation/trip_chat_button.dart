import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';

import '../../../core/theming/app_colors.dart';
import '../../../core/theming/app_style.dart';
import '../data/trip_chat_service.dart';
import 'trip_chat_view.dart';

/// Chat icon button for the active-trip panel, with an unread dot. Joins the
/// trip's chat group while it is on screen so the dot works before the chat is
/// ever opened.
class TripChatButton extends StatefulWidget {
  const TripChatButton({super.key, required this.tripId, this.clientName});

  /// Trip id (GUID string) from the trip model.
  final String tripId;
  final String? clientName;

  @override
  State<TripChatButton> createState() => _TripChatButtonState();
}

class _TripChatButtonState extends State<TripChatButton> {
  final _service = TripChatService.instance;
  String? get _id => widget.tripId.trim().isEmpty ? null : widget.tripId;

  @override
  void initState() {
    super.initState();
    final id = _id;
    if (id != null) unawaited(_service.join(id));
  }

  @override
  void didUpdateWidget(covariant TripChatButton old) {
    super.didUpdateWidget(old);
    if (old.tripId != widget.tripId) {
      if (old.tripId.isNotEmpty) unawaited(_service.leave(old.tripId));
      final id = _id;
      if (id != null) unawaited(_service.join(id));
    }
  }

  @override
  void dispose() {
    final id = _id;
    if (id != null) unawaited(_service.leave(id));
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final id = _id;
    if (id == null) return const SizedBox.shrink();
    return ValueListenableBuilder<int>(
      valueListenable: _service.unread,
      builder: (context, unread, _) {
        return Padding(
          padding: EdgeInsetsDirectional.only(end: 8.w),
          child: SizedBox(
            height: 36.h,
            child: Stack(
              clipBehavior: Clip.none,
              children: [
                ElevatedButton.icon(
                  style: ElevatedButton.styleFrom(
                    backgroundColor: AppColors.primary,
                    foregroundColor: AppColors.black,
                    padding: EdgeInsets.symmetric(horizontal: 12.w),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(12.r),
                    ),
                  ),
                  onPressed: () => Navigator.of(context).push(
                    MaterialPageRoute(
                      builder: (_) => TripChatView(
                        tripId: id,
                        clientName: widget.clientName,
                      ),
                    ),
                  ),
                  icon: Icon(Icons.chat_bubble_outline, size: 18.r),
                  label: Text(
                    'محادثة',
                    style: AppStyle.body.copyWith(color: AppColors.black),
                  ),
                ),
                if (unread > 0)
                  PositionedDirectional(
                    top: -2.h,
                    end: -2.w,
                    child: Container(
                      width: 12.r,
                      height: 12.r,
                      decoration: BoxDecoration(
                        color: AppColors.danger,
                        shape: BoxShape.circle,
                        border: Border.all(color: AppColors.darkGrey, width: 2),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        );
      },
    );
  }
}
