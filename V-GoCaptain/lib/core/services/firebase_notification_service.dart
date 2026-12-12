import 'dart:async';
import 'dart:developer';

import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

import '../../firebase_options.dart';
import '../../features/admin_chat/data/admin_chat_service.dart';
import '../../features/trip_chat/data/trip_chat_service.dart';
import '../cache/cache_helper.dart';
import '../helpers/navigation_handler.dart';
import '../routing/routes.dart';
import '../utils/app_constants.dart';
import 'in_app_notification_banner.dart';
import 'local_notification_service.dart';

/// Handles Firebase Cloud Messaging for the captain app: permission, token
/// registration/refresh, and foreground/background/terminated message handling.
class FirebaseNotificationService {
  FirebaseNotificationService._();
  static final FirebaseNotificationService _instance =
      FirebaseNotificationService._();
  factory FirebaseNotificationService() => _instance;

  final FirebaseMessaging _messaging = FirebaseMessaging.instance;

  /// Data["type"] of a new-trip offer push (backend contract).
  static const String tripOfferType = 'trip_offer';

  /// Trip ids of "trip_offer" pushes received while the app is in the
  /// foreground. The home cubit listens and fetches the offer if the socket
  /// missed it; the in-app ring is the only ring source in the foreground.
  static final StreamController<String> _tripOfferPushes =
      StreamController<String>.broadcast();
  static Stream<String> get tripOfferPushes => _tripOfferPushes.stream;

  Future<void> initialize() async {
    FirebaseMessaging.onMessage.listen(_onForegroundMessage);
    FirebaseMessaging.onMessageOpenedApp.listen(_onMessageOpened);

    try {
      // sound: false — on iOS a foreground trip offer would otherwise play the
      // APNs trip_ring on top of the in-app ring loop (double ringing).
      await _messaging.setForegroundNotificationPresentationOptions(
        alert: false,
        badge: true,
        sound: false,
      );
    } catch (e) {
      log('FCM foreground presentation setup failed: $e');
    }

    try {
      await _messaging.requestPermission();
    } catch (e) {
      log('FCM permission request failed: $e');
    }

    try {
      // Register the device token (the existing login flow sends it to the
      // backend; it's stored in secure storage where the login reads it).
      final token = await _messaging.getToken();
      if (token != null) {
        await CacheHelper.setSecuredString(AppConstants.fcmToken, token);
        log('FCM token registered');
      }
      _messaging.onTokenRefresh.listen((t) {
        CacheHelper.setSecuredString(AppConstants.fcmToken, t);
      });

      // App opened from a terminated state by tapping a notification.
      final initial = await _messaging.getInitialMessage();
      if (initial != null) _onMessageOpened(initial);
    } catch (e) {
      log('FirebaseNotificationService init failed: $e');
    }
  }

  void _onForegroundMessage(RemoteMessage message) {
    final type = message.data['type']?.toString() ?? '';
    if (type == 'admin_chat') {
      AdminChatService.instance.refreshUnread();
      // Already reading the admin chat: the message is on screen.
      if (AdminChatService.instance.chatOpen) return;
    } else if (type == 'trip_chat') {
      final tripId = message.data['tripId']?.toString() ?? '';
      if (TripChatService.instance.onPush(tripId)) return;
    }
    final isTripOffer = type == tripOfferType;
    if (isTripOffer) {
      _tripOfferPushes.add(message.data['tripId']?.toString() ?? '');
    }
    final n = message.notification;
    if (n != null) {
      final shown = InAppNotificationBanner.show(
        title: n.title ?? 'رحلة جديدة',
        body: n.body ?? '',
      );
      if (defaultTargetPlatform == TargetPlatform.android || !shown) {
        // Trip offers are silent here: the in-app loop does the ringing.
        LocalNotificationService().showNotification(
          title: n.title ?? 'رحلة جديدة',
          body: n.body ?? '',
          tripOffer: isTripOffer,
          silent: isTripOffer,
        );
      }
    }
  }

  void _onMessageOpened(RemoteMessage message) {
    _openHome();
    // Collection reminders / lock / confirmation open the transfer screen.
    final type = message.data['type']?.toString() ?? '';
    if (type == 'admin_chat') {
      // Admin message: home first (so back works), then the chat on top.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        NavigationHandler.navigatorKey.currentState?.pushNamed(
          Routes.adminChatViewRoute,
        );
      });
      return;
    }
    if (type.startsWith('driver_collection_')) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        NavigationHandler.navigatorKey.currentState?.pushNamed(
          Routes.collectionViewRoute,
        );
      });
    }
  }

  /// New-trip alerts are served on the home shell (the live offer card), so a
  /// tap simply brings the captain there.
  void _openHome() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      NavigationHandler.navigatorKey.currentState?.pushNamedAndRemoveUntil(
        Routes.captainHomeViewRoute,
        (route) => false,
      );
    });
  }
}

/// Background/terminated message handler (top-level entry point). FCM renders
/// the notification automatically via the manifest's default channel, so we
/// only need to make sure Firebase is initialized in this isolate.
@pragma('vm:entry-point')
Future<void> firebaseMessagingBackgroundHandler(RemoteMessage message) async {
  WidgetsFlutterBinding.ensureInitialized();
  try {
    if (Firebase.apps.isEmpty) {
      await Firebase.initializeApp(options: CaptainFirebaseOptions.currentPlatform);
    }
  } catch (_) {
    // Best-effort: never crash the background isolate.
  }
}
