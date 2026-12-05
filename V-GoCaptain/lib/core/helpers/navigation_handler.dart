import 'package:flutter/material.dart';

import '../../features/admin_chat/data/admin_chat_service.dart';
import '../../features/trip_chat/data/trip_chat_service.dart';
import '../routing/routes.dart';

class NavigationHandler {
  NavigationHandler._();

  static final NavigationHandler _instance = NavigationHandler._();
  static NavigationHandler get instance => _instance;

  static final GlobalKey<NavigatorState> navigatorKey =
      GlobalKey<NavigatorState>();

  BuildContext? get context => navigatorKey.currentContext;

  void goToLoginView() {
    // Drop the chat connections of the signed-out captain.
    AdminChatService.instance.stop();
    TripChatService.instance.disconnect();
    navigatorKey.currentState?.pushNamedAndRemoveUntil(
      Routes.phoneLoginViewRoute,
      (route) => false,
    );
  }

  void goToHome() {
    navigatorKey.currentState?.pushNamedAndRemoveUntil(
      Routes.captainHomeViewRoute,
      (route) => false,
    );
  }
}
