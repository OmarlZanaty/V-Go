import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';

import '../../features/auth/data/repo/auth_repo.dart';
import '../../features/auth/presentation/logic/cubit/auth_cubit.dart';
import '../../features/auth/presentation/logic/phone_auth_cubit/phone_auth_cubit.dart';
import '../../features/auth/presentation/views/change_password_view.dart';
import '../../features/auth/presentation/views/login_view.dart';
import '../../features/auth/presentation/views/phone_driver_signup_view.dart';
import '../../features/auth/presentation/views/phone_login_view.dart';
import '../../features/auth/presentation/views/new_password_view.dart';
import '../../features/auth/presentation/views/otp_view.dart';
import '../../features/auth/presentation/views/register_view.dart';
import '../../features/auth/presentation/views/reset_password_view.dart';
import '../../features/admin_chat/presentation/admin_chat_view.dart';
import '../../features/collection/data/repo/collection_repo.dart';
import '../../features/collection/presentation/cubit/collection_cubit.dart';
import '../../features/collection/presentation/views/collection_view.dart';
import '../../features/profile/data/repo/profile_repo.dart';
import '../../features/profile/presentation/cubit/ratings_cubit.dart';
import '../../features/profile/presentation/cubit/scooter_cubit.dart';
import '../../features/profile/presentation/cubit/support_cubit.dart';
import '../../features/profile/presentation/views/legal_document_view.dart';
import '../../features/profile/presentation/views/ratings_view.dart';
import '../../features/profile/presentation/views/scooter_view.dart';
import '../../features/profile/presentation/views/settings_view.dart';
import '../../features/profile/presentation/views/support_view.dart';
import '../../features/profile/presentation/views/terms_view.dart';
import '../../features/shell/presentation/views/captain_shell_view.dart';
import '../../features/verification/data/repo/verification_repo.dart';
import '../../features/verification/presentation/cubit/verification_cubit.dart';
import '../../features/verification/presentation/views/verification_view.dart';
import '../../features/auth/presentation/views/gender_gate_view.dart';
import '../api/dio_factory.dart';
import '../cache/cache_helper.dart';
import '../di/di.dart';
import '../services/realtime_service.dart';
import '../utils/app_constants.dart';
import 'routes.dart';

class AppRouter {
  AppRouter._();

  /// Decide the first screen: home if a token is already cached, else login.
  static String initialRoute() {
    // Stale prefs without a token (e.g. restored backup): clear and go to login.
    if (AppConstants.kToken.isEmpty && AppConstants.kRole.isNotEmpty) {
      AppConstants.kRole = '';
      TokenService().clearTokens();
    }
    return AppConstants.kToken.isNotEmpty
        ? Routes.captainHomeViewRoute
        : Routes.phoneLoginViewRoute;
  }

  /// Wraps an auth screen with a fresh AuthCubit.
  static Widget _auth(Widget child) =>
      BlocProvider(create: (_) => AuthCubit(getIt<AuthRepo>()), child: child);

  /// Wraps a phone-auth screen with a fresh PhoneAuthCubit.
  static Widget _phoneAuth(Widget child) => BlocProvider(
    create: (_) => PhoneAuthCubit(getIt<AuthRepo>()),
    child: child,
  );

  static Route<dynamic> generateRoute(RouteSettings settings) {
    // Some routes pass a plain String (e.g. 'reset'), so only treat Maps as args.
    final rawArgs = settings.arguments;
    final args = rawArgs is Map<String, dynamic> ? rawArgs : null;

    switch (settings.name) {
      case Routes.loginViewRoute:
        return _page(_auth(const LoginView()));

      case Routes.phoneLoginViewRoute:
        return _page(_phoneAuth(
          PhoneLoginView(resetMode: settings.arguments == 'reset'),
        ));

      case Routes.phoneDriverSignupViewRoute:
        final signupView = PhoneDriverSignupView(
          phone: args?['phone'] as String? ?? '',
        );
        final existingCubit = args?['cubit'] as PhoneAuthCubit?;
        // Reuse the source screen's cubit so the phone number and (for Google
        // sign-up) the Google ID token stored in state are preserved.
        return _page(
          existingCubit != null
              ? BlocProvider.value(value: existingCubit, child: signupView)
              : _phoneAuth(signupView),
        );

      case Routes.registerViewRoute:
        return _page(_auth(const RegisterView()));

      case Routes.otpViewRoute:
        return _page(
          _auth(
            OtpView(
              email: args?['email'] as String? ?? '',
              type: args?['type'] as String? ?? 'Register',
            ),
          ),
        );

      case Routes.resetPasswordViewRoute:
        return _page(_auth(const ResetPasswordView()));

      case Routes.newPasswordViewRoute:
        return _page(
          _auth(NewPasswordView(email: args?['email'] as String? ?? '')),
        );

      case Routes.changePasswordViewRoute:
        return _page(_auth(const ChangePasswordView()));

      case Routes.captainHomeViewRoute:
        final openVerification =
            args?['openVerificationOnStart'] as bool? ?? false;
        // Existing captains must confirm their gender before reaching home.
        if (!CacheHelper.getBool(AppConstants.genderConfirmed)) {
          return _page(
            GenderGateView(openVerificationOnStart: openVerification),
          );
        }
        return _page(
          CaptainShellView(openVerificationOnStart: openVerification),
        );

      case Routes.scooterViewRoute:
        return _page(
          BlocProvider(
            create: (_) => ScooterCubit(getIt<ProfileRepo>())..load(),
            child: const ScooterView(),
          ),
        );

      case Routes.ratingsViewRoute:
        return _page(
          BlocProvider(
            create: (_) => RatingsCubit(getIt<ProfileRepo>())..load(),
            child: const RatingsView(),
          ),
        );

      case Routes.supportViewRoute:
        return _page(
          BlocProvider(
            create: (_) => SupportCubit(getIt<ProfileRepo>()),
            child: const SupportView(),
          ),
        );

      case Routes.adminChatViewRoute:
        return _page(const AdminChatView());

      case Routes.settingsViewRoute:
        return _page(const SettingsView());

      case Routes.termsViewRoute:
        return _page(const TermsView());

      case Routes.pdfViewRoute:
        return _page(
          LegalDocumentView(
            document: LegalDocumentView.fromAsset(
              args?['assetPath'] as String?,
            ),
          ),
        );

      case Routes.verificationViewRoute:
        return _page(
          BlocProvider(
            create: (_) => VerificationCubit(getIt<VerificationRepo>())..load(),
            child: const VerificationView(),
          ),
        );

      case Routes.collectionViewRoute:
        return _page(
          BlocProvider(
            create: (_) =>
                CollectionCubit(getIt<CollectionRepo>(), getIt<RealtimeService>())
                  ..load(),
            child: const CollectionView(),
          ),
        );

      default:
        return _page(
          const Scaffold(body: Center(child: Text('No route defined'))),
        );
    }
  }

  static MaterialPageRoute<dynamic> _page(Widget child) =>
      MaterialPageRoute(builder: (_) => child);
}
