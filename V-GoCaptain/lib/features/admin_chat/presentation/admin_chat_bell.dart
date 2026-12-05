import 'package:flutter/material.dart';

import '../../../core/routing/routes.dart';
import '../../../core/theming/app_colors.dart';
import '../data/admin_chat_service.dart';

/// App-bar icon opening the admin chat, with an unread-count badge.
class AdminChatBell extends StatelessWidget {
  const AdminChatBell({super.key});

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<int>(
      valueListenable: AdminChatService.instance.unread,
      builder: (context, unread, _) {
        return IconButton(
          tooltip: 'مراسلة الإدارة',
          onPressed: () =>
              Navigator.of(context).pushNamed(Routes.adminChatViewRoute),
          icon: Badge(
            isLabelVisible: unread > 0,
            label: Text(unread > 99 ? '99+' : '$unread'),
            backgroundColor: AppColors.danger,
            textColor: AppColors.white,
            child: const Icon(Icons.chat_outlined, color: AppColors.black),
          ),
        );
      },
    );
  }
}

/// Unread badge for list rows (profile / settings); empty when there is none.
class AdminChatUnreadBadge extends StatelessWidget {
  const AdminChatUnreadBadge({super.key, this.fallback});

  /// Shown when nothing is unread (e.g. the usual chevron).
  final Widget? fallback;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<int>(
      valueListenable: AdminChatService.instance.unread,
      builder: (context, unread, _) {
        if (unread <= 0) return fallback ?? const SizedBox.shrink();
        return Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
          decoration: BoxDecoration(
            color: AppColors.danger,
            borderRadius: BorderRadius.circular(12),
          ),
          child: Text(
            unread > 99 ? '99+' : '$unread',
            style: const TextStyle(
              color: AppColors.white,
              fontSize: 12,
              fontWeight: FontWeight.bold,
            ),
          ),
        );
      },
    );
  }
}
