import 'dart:async';
import 'dart:developer';

import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../cache/cache_helper.dart';
import '../helpers/navigation_handler.dart';
import '../routing/routes.dart';
import '../utils/app_constants.dart';
import '../../features/trip_chat/trip_chat_view.dart';
import 'trip_chat_service.dart';
import 'flutter_local_notification_service.dart';
import 'in_app_notification_banner.dart';
import '../../firebase_options.dart';

/// A service for handling Firebase Cloud Messaging (FCM) notifications.
class FirebaseNotificationService {
  static final FirebaseNotificationService _instance =
      FirebaseNotificationService._internal();

  factory FirebaseNotificationService() => _instance;

  FirebaseNotificationService._internal();

  final FirebaseMessaging _firebaseMessaging = FirebaseMessaging.instance;

  /// Initialize the notification service.
  Future<void> initialize() async {
    try {
      await _initializeFirebaseMessaging();

      final String? token = await _firebaseMessaging.getToken();
      if (token != null) {
        await CacheHelper.setData(key: AppConstants.fcmToken, value: token);
      } else {
        log('Failed to get FCM token');
      }

      log('NotificationService initialized successfully');
      await handleInitialMessage();
    } catch (e) {
      log('Error initializing NotificationService: $e');
    }
  }

  Future<void> handleInitialMessage() async {
    final RemoteMessage? initialMessage = await _firebaseMessaging
        .getInitialMessage();
    if (initialMessage != null) {
      log('Received initial message:-----------');
      _navigateToScreen(initialMessage);
    }
  }

  void _navigateToScreen(RemoteMessage message) {
    // Trip chat push (data: type=trip_chat, tripId): open that trip's chat.
    if (message.data['type'] == 'trip_chat') {
      final tripId = message.data['tripId']?.toString() ?? '';
      if (tripId.isNotEmpty) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          final nav = NavigationHandler.navigatorKey.currentState;
          if (nav == null || TripChatService.instance.openTripId == tripId) {
            return;
          }
          nav.push(
            MaterialPageRoute(builder: (_) => TripChatView(tripId: tripId)),
          );
        });
      }
      return;
    }
    if (message.data.isNotEmpty && message.data['DriverId'] != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        NavigationHandler.navigatorKey.currentState?.pushNamed(
          Routes.userDetailsViewRoute,
          arguments: {'userId': message.data['DriverId'], 'isDriver': true},
        );
      });
    }
  }

  /// Initialize Firebase Messaging.
  Future<void> _initializeFirebaseMessaging() async {
    FirebaseMessaging.onMessage.listen(_handleForegroundMessage);
    FirebaseMessaging.onMessageOpenedApp.listen(_handleBackgroundMessage);

    try {
      await _firebaseMessaging.setForegroundNotificationPresentationOptions(
        badge: true,
        sound: true,
      );
    } catch (e) {
      log('Error setting foreground notification presentation: $e');
    }

    try {
      await _firebaseMessaging.requestPermission();
    } catch (e) {
      log('Error requesting notification permission: $e');
    }
  }

  /// Fires on every push while the app is alive. Trip pushes (accepted,
  /// arrived, started, ended…) arrive even when the live socket silently died,
  /// so listeners use this to re-sync the current trip right away.
  static final StreamController<void> pushReceived =
      StreamController<void>.broadcast();

  /// Handle foreground messages.
  void _handleForegroundMessage(RemoteMessage message) {
    log('Message data: ${message.data}');
    pushReceived.add(null);

    if (message.data['type'] == 'trip_chat') {
      final tripId = message.data['tripId']?.toString() ?? '';
      // The chat screen being open already shows it; otherwise raise the dot.
      if (tripId.isNotEmpty && TripChatService.instance.openTripId != tripId) {
        TripChatService.instance.markUnread(tripId);
      }
    }

    final chatOpenForThis = message.data['type'] == 'trip_chat' &&
        TripChatService.instance.openTripId ==
            message.data['tripId']?.toString();
    if (!chatOpenForThis &&
        message.notification?.title != null &&
        message.notification?.title != 'رسالة جديدة') {
      final shown = InAppNotificationBanner.show(
        title: message.notification?.title ?? '',
        body: message.notification?.body ?? '',
      );
      // Keep Android sound/tray notifications without duplicating iOS banners.
      if (defaultTargetPlatform == TargetPlatform.android || !shown) {
        LocalNotificationService().showNotification(
          title: message.notification?.title ?? '',
          body: message.notification?.body ?? '',
        );
      }
    }
  }

  /// Handle background messages when the app is opened from a notification.
  void _handleBackgroundMessage(RemoteMessage message) {
    log('Received background message: ${message.notification?.title}');
    pushReceived.add(null);
    // Handle navigation or other actions based on the message data
    _navigateToScreen(message);
  }
}

/// Handle background messages when the app is not running.
@pragma('vm:entry-point')
Future<void> firebaseMessagingBackgroundHandler(RemoteMessage message) async {
  WidgetsFlutterBinding.ensureInitialized();
  try {
    if (Firebase.apps.isEmpty) {
      await Firebase.initializeApp(
        options: DefaultFirebaseOptions.currentPlatform,
      );
    }
  } catch (_) {
    // Best-effort init for background isolate; avoid crashing background handler.
  }

  log(
    "Handling a background message from terminated app: ${message.notification?.body}",
  );

  // Do not attempt navigation/UI work from background isolate on iOS.
  // Navigation is handled when the user taps the notification via
  // `onMessageOpenedApp` / `getInitialMessage`.
}
