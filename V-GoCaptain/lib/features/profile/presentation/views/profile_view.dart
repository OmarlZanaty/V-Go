import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';

import '../../../../core/cache/cache_helper.dart';
import '../../../../core/helpers/navigation_handler.dart';
import '../../../../core/routing/routes.dart';
import '../../../../core/theming/app_colors.dart';
import '../../../../core/theming/app_style.dart';
import '../../../../core/utils/app_constants.dart';
import '../../../admin_chat/presentation/admin_chat_bell.dart';
import '../../../home/presentation/logic/cubit/captain_home_cubit.dart';
import '../../../../core/branding/al_mobarmg_branding.dart';
import '../../../home/presentation/widgets/missing_photo_prompt.dart';
import '../../../verification/data/models/verification_models.dart';
import '../../../verification/presentation/cubit/verification_cubit.dart';

class ProfileView extends StatelessWidget {
  const ProfileView({super.key});

  Future<void> _logout(BuildContext context) async {
    try {
      await context.read<CaptainHomeCubit>().goOffline();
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

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        automaticallyImplyLeading: false,
        title: Text(
          'حسابي',
          style: AppStyle.title.copyWith(color: AppColors.black),
        ),
      ),
      body: ListView(
        padding: EdgeInsets.all(16.w),
        children: [
          const _ProfileHeader(),
          SizedBox(height: 24.h),
          _tile(
            Icons.lock_outline,
            'تغيير كلمة المرور',
            () => NavigationHandler.navigatorKey.currentState?.pushNamed(
              Routes.changePasswordViewRoute,
            ),
          ),
          _tile(
            Icons.two_wheeler_outlined,
            'بيانات السكوتر',
            () => NavigationHandler.navigatorKey.currentState?.pushNamed(
              Routes.scooterViewRoute,
            ),
          ),
          const _VerificationTile(),
          _tile(
            Icons.star_outline,
            'تقييماتي',
            () => NavigationHandler.navigatorKey.currentState?.pushNamed(
              Routes.ratingsViewRoute,
            ),
          ),
          _tile(
            Icons.settings_outlined,
            'الإعدادات',
            () => NavigationHandler.navigatorKey.currentState?.pushNamed(
              Routes.settingsViewRoute,
            ),
          ),
          Container(
            margin: EdgeInsets.only(bottom: 10.h),
            decoration: BoxDecoration(
              color: AppColors.darkGrey,
              borderRadius: BorderRadius.circular(14.r),
            ),
            child: ListTile(
              leading: const Icon(Icons.chat_outlined, color: AppColors.white),
              title: Text('مراسلة الإدارة', style: AppStyle.body),
              trailing: AdminChatUnreadBadge(
                fallback:
                    Icon(Icons.chevron_left, color: AppColors.grey, size: 22.r),
              ),
              onTap: () => NavigationHandler.navigatorKey.currentState
                  ?.pushNamed(Routes.adminChatViewRoute),
            ),
          ),
          _tile(
            Icons.support_agent_outlined,
            'الدعم الفني',
            () => NavigationHandler.navigatorKey.currentState?.pushNamed(
              Routes.supportViewRoute,
            ),
          ),
          _tile(
            Icons.privacy_tip_outlined,
            'الشروط والخصوصية',
            () => NavigationHandler.navigatorKey.currentState?.pushNamed(
              Routes.termsViewRoute,
            ),
          ),
          SizedBox(height: 8.h),
          _tile(
            Icons.logout,
            'تسجيل الخروج',
            () => _logout(context),
            color: AppColors.danger,
          ),
          SizedBox(height: 8.h),
          // Faint developer footer.
          const Opacity(opacity: 0.7, child: AlMobarmgBranding.compact()),
          SizedBox(height: 12.h),
        ],
      ),
    );
  }

  Widget _tile(
    IconData icon,
    String label,
    VoidCallback? onTap, {
    Color color = AppColors.white,
  }) {
    return Container(
      margin: EdgeInsets.only(bottom: 10.h),
      decoration: BoxDecoration(
        color: AppColors.darkGrey,
        borderRadius: BorderRadius.circular(14.r),
      ),
      child: ListTile(
        leading: Icon(icon, color: color),
        title: Text(label, style: AppStyle.body.copyWith(color: color)),
        trailing: onTap == null
            ? Text('قريباً', style: AppStyle.hint)
            : Icon(Icons.chevron_left, color: AppColors.grey, size: 22.r),
        onTap: onTap,
      ),
    );
  }
}

class _VerificationTile extends StatelessWidget {
  const _VerificationTile();

  @override
  Widget build(BuildContext context) {
    return BlocBuilder<VerificationCubit, VerificationState>(
      builder: (context, state) {
        final label = state.verification?.status.label ?? '';
        return Container(
          margin: EdgeInsets.only(bottom: 10.h),
          decoration: BoxDecoration(
            color: AppColors.darkGrey,
            borderRadius: BorderRadius.circular(14.r),
          ),
          child: ListTile(
            leading: const Icon(
              Icons.verified_user_outlined,
              color: AppColors.white,
            ),
            title: Text('توثيق الحساب', style: AppStyle.body),
            subtitle: label.isEmpty ? null : Text(label, style: AppStyle.hint),
            trailing: Icon(
              Icons.chevron_left,
              color: AppColors.grey,
              size: 22.r,
            ),
            onTap: () => NavigationHandler.navigatorKey.currentState?.pushNamed(
              Routes.verificationViewRoute,
            ),
          ),
        );
      },
    );
  }
}

/// Name + photo. Tapping the photo uploads a new one (riders see it).
class _ProfileHeader extends StatefulWidget {
  const _ProfileHeader();

  @override
  State<_ProfileHeader> createState() => _ProfileHeaderState();
}

class _ProfileHeaderState extends State<_ProfileHeader> {
  bool _uploading = false;

  Future<void> _changePhoto() async {
    setState(() => _uploading = true);
    await pickAndUploadProfilePhoto(context);
    if (mounted) setState(() => _uploading = false);
  }

  @override
  Widget build(BuildContext context) {
    final image = AppConstants.kProfileImage;
    return Container(
      padding: EdgeInsets.all(20.w),
      decoration: BoxDecoration(
        color: AppColors.darkGrey,
        borderRadius: BorderRadius.circular(18.r),
      ),
      child: Row(
        children: [
          GestureDetector(
            onTap: _uploading ? null : _changePhoto,
            child: Stack(
              clipBehavior: Clip.none,
              children: [
                CircleAvatar(
                  radius: 32.r,
                  backgroundColor: AppColors.primary,
                  backgroundImage: image.isNotEmpty
                      ? NetworkImage(image)
                      : null,
                  child: _uploading
                      ? const CircularProgressIndicator(
                          strokeWidth: 2,
                          color: AppColors.black,
                        )
                      : image.isEmpty
                      ? Icon(Icons.person, color: AppColors.black, size: 34.r)
                      : null,
                ),
                PositionedDirectional(
                  bottom: -2,
                  end: -2,
                  child: CircleAvatar(
                    radius: 12.r,
                    backgroundColor: AppColors.white,
                    child: Icon(
                      Icons.camera_alt,
                      size: 14.r,
                      color: AppColors.black,
                    ),
                  ),
                ),
              ],
            ),
          ),
          SizedBox(width: 16.w),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  AppConstants.kUserName.isNotEmpty
                      ? AppConstants.kUserName
                      : 'كابتن V-Go',
                  style: AppStyle.title,
                ),
                SizedBox(height: 4.h),
                Text(
                  image.isEmpty ? 'اضغط على الصورة لإضافة صورتك' : 'سائق',
                  style: AppStyle.hint,
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
