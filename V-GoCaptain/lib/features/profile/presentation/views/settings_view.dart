import 'package:app_settings/app_settings.dart';
import 'package:flutter/material.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../../../core/api/api_service.dart';
import '../../../../core/api/end_points.dart';
import '../../../../core/cache/cache_helper.dart';
import '../../../../core/errors/exception.dart';
import '../../../../core/utils/widgets/custom_toastification.dart';
import '../../../../core/di/di.dart';
import '../../../../core/helpers/navigation_handler.dart';
import '../../../../core/routing/routes.dart';
import '../../../../core/services/realtime_service.dart';
import '../../../../core/theming/app_colors.dart';
import '../../../../core/theming/app_style.dart';
import '../../../../core/utils/app_constants.dart';
import '../../../admin_chat/presentation/admin_chat_bell.dart';
import '../widgets/emergency_alert_item.dart';
import '../widgets/settings_item.dart';
import '../../../../core/branding/al_mobarmg_branding.dart';

class SettingsView extends StatelessWidget {
  const SettingsView({super.key});

  void _openPdf(BuildContext context, String asset, String title) {
    Navigator.of(context).pushNamed(
      Routes.pdfViewRoute,
      arguments: {'assetPath': asset, 'title': title},
    );
  }

  Future<void> _logout() async {
    // Best-effort: drop the realtime connection (marks the driver offline).
    try {
      await getIt<RealtimeService>().disconnect();
    } catch (_) {}
    await CacheHelper.clearAllSecuredData();
    await CacheHelper.removeData(key: AppConstants.role);
    await CacheHelper.removeData(key: AppConstants.genderConfirmed);
    await CacheHelper.removeData(key: AppConstants.userName);
    await CacheHelper.removeData(key: AppConstants.profileImage);
    AppConstants.kToken = '';
    AppConstants.kUserId = '';
    AppConstants.kRole = '';
    AppConstants.kUserName = '';
    AppConstants.kProfileImage = '';
    NavigationHandler.instance.goToLoginView();
  }

  // Permanently deletes the account (App Store / Google Play requirement), then
  // signs out.
  Future<void> _deleteAccount(BuildContext context) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        backgroundColor: AppColors.darkGrey,
        title: Text('حذف الحساب نهائياً', style: AppStyle.title),
        content: Text(
          'حسابك وبياناتك الشخصية هيتحذفوا ومش هتقدر ترجعهم. لو عليك مستحقات للشركة هتفضل مسجّلة عليك. متأكد؟',
          style: AppStyle.body,
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text('إلغاء', style: AppStyle.body),
          ),
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(
              'احذف حسابي',
              style: AppStyle.body.copyWith(color: AppColors.danger),
            ),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    try {
      await getIt<ApiServices>().delete(EndPoint.deleteMyAccount);
      await _logout();
    } catch (e) {
      if (context.mounted) {
        errorToast(context, 'حدث خطأ', ServerFailure.fromError(e).errMessage);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text('الإعدادات',
            style: AppStyle.title.copyWith(color: AppColors.black)),
      ),
      body: ListView(
        padding: EdgeInsets.symmetric(horizontal: 16.w),
        children: [
          // ---------- General ----------
          const SettingsSectionHeader(title: 'الإعدادات العامة'),
          SettingsItem(
            title: 'الإشعارات',
            icon: Icons.notifications_none_rounded,
            onTap: () =>
                AppSettings.openAppSettings(type: AppSettingsType.notification),
          ),
          SettingsItem(
            title: 'الموقع الجغرافي',
            icon: Icons.location_on_outlined,
            onTap: () =>
                AppSettings.openAppSettings(type: AppSettingsType.location),
          ),

          // ---------- Policies & support ----------
          const SettingsSectionHeader(title: 'السياسات والدعم'),
          SettingsItem(
            title: 'سياسة الخصوصية',
            icon: Icons.privacy_tip_outlined,
            onTap: () =>
                _openPdf(context, 'assets/files/policy.pdf', 'سياسة الخصوصية'),
          ),
          SettingsItem(
            title: 'سياسة التسعير',
            icon: Icons.sell_outlined,
            onTap: () => _openPdf(
                context, 'assets/files/pricingPolicy.pdf', 'سياسة التسعير'),
          ),
          SettingsItem(
            title: 'سياسة الإسترجاع',
            icon: Icons.replay_outlined,
            onTap: () => _openPdf(
                context, 'assets/files/refundPolicy.pdf', 'سياسة الإسترجاع'),
          ),
          SettingsItem(
            title: 'تواصل معنا',
            icon: Icons.mail_outline_rounded,
            onTap: () =>
                _openPdf(context, 'assets/files/contactUs.pdf', 'تواصل معنا'),
          ),
          SettingsItem(
            title: 'مراسلة الإدارة',
            icon: Icons.chat_outlined,
            trailing: const AdminChatUnreadBadge(
              fallback: Icon(Icons.chevron_left, color: AppColors.grey),
            ),
            onTap: () =>
                Navigator.of(context).pushNamed(Routes.adminChatViewRoute),
          ),
          SettingsItem(
            title: 'الدعم الفني',
            icon: Icons.support_agent_outlined,
            onTap: () => Navigator.of(context).pushNamed(Routes.supportViewRoute),
          ),
          SettingsItem(
            title: 'إنستجرام',
            icon: Icons.camera_alt_outlined,
            onTap: () => launchUrl(
              Uri.parse(AppConstants.kInstagramUrl),
              mode: LaunchMode.externalApplication,
            ),
          ),

          // ---------- Account ----------
          const SettingsSectionHeader(title: 'الحساب'),
          SettingsItem(
            title: 'تغيير كلمة المرور',
            icon: Icons.lock_outline_rounded,
            onTap: () => Navigator.of(context)
                .pushNamed(Routes.changePasswordViewRoute),
          ),
          SettingsItem(
            title: 'إصدار التطبيق',
            icon: Icons.info_outline_rounded,
            onTap: null,
            trailing: FutureBuilder<PackageInfo>(
              future: PackageInfo.fromPlatform(),
              builder: (context, snap) => Text(
                snap.hasData ? snap.data!.version : '...',
                style: AppStyle.hint,
              ),
            ),
          ),
          SettingsItem(
            title: 'تسجيل الخروج',
            icon: Icons.logout_rounded,
            color: AppColors.danger,
            trailing: const SizedBox.shrink(),
            onTap: _logout,
          ),
          SettingsItem(
            title: 'حذف الحساب',
            icon: Icons.delete_forever_outlined,
            color: AppColors.danger,
            trailing: const SizedBox.shrink(),
            onTap: () => _deleteAccount(context),
          ),

          // ---------- Captain-only ----------
          const SettingsSectionHeader(title: 'الطوارئ'),
          const EmergencyAlertItem(),

          // ---------- About ----------
          const SettingsSectionHeader(title: 'عن التطبيق'),
          const AlMobarmgBranding.full(),
          SizedBox(height: 20.h),
        ],
      ),
    );
  }
}
