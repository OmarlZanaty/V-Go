import 'dart:async';

import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_crashlytics/firebase_crashlytics.dart';
import 'package:flutter/foundation.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';
import 'package:intl/date_symbol_data_local.dart';

import 'core/cache/cache_helper.dart';
import 'core/di/di.dart';
import 'core/services/device_token_sync.dart';
import 'core/services/firebase_notification_service.dart';
import 'core/services/flutter_local_notification_service.dart';
import 'core/services/hive_service.dart';
import 'core/utils/app_constants.dart';
import 'firebase_options.dart';
import 'my_app.dart';

bool _firebaseReady = false;

void main() {
  runZonedGuarded(_bootstrap, _recordError);
}

void _recordError(Object error, StackTrace stack) {
  debugPrint('Uncaught error: $error');
  if (!_firebaseReady) return;
  try {
    FirebaseCrashlytics.instance.recordError(error, stack, fatal: false);
  } catch (_) {}
}

/// Runs one startup step; a failure is logged and never stops the app.
Future<void> _guard(String name, FutureOr<void> Function() step) async {
  try {
    await step();
  } catch (e, st) {
    debugPrint('Startup step "$name" failed: $e');
    if (_firebaseReady) {
      try {
        FirebaseCrashlytics.instance.recordError(e, st, reason: 'startup:$name');
      } catch (_) {}
    }
  }
}

Future<void> _bootstrap() async {
  WidgetsFlutterBinding.ensureInitialized();

  await _guard('dateFormatting', () => initializeDateFormatting('ar'));
  await _guard('getIt', setupGetIt);
  //Bloc.observer = MyBlocObserver();
  await _guard('cache', CacheHelper.init);
  await _guard('screenUtil', ScreenUtil.ensureScreenSize);
  await _guard('orientation', _systemChromeConfig);

  try {
    if (Firebase.apps.isEmpty) {
      await Firebase.initializeApp(
        options: DefaultFirebaseOptions.currentPlatform,
      );
    }
    _firebaseReady = true;
    _initCrashReporting();
  } catch (e) {
    debugPrint("Firebase initialization failed: $e");
  }

  if (_firebaseReady) {
    await _guard(
      'backgroundMessages',
      () => FirebaseMessaging.onBackgroundMessage(
        firebaseMessagingBackgroundHandler,
      ),
    );
  }

  // Each step is guarded on its own so one failure can't skip the others.
  await Future.wait(<Future<void>>[
    _guard('userData', _initUserData),
    _guard('firebaseNotifications', FirebaseNotificationService().initialize),
    _guard('localNotifications', LocalNotificationService().initialize),
    _guard('hive', HiveService.initHive),
  ]);

  await _guard('crashlyticsUser', () {
    if (_firebaseReady && AppConstants.kUserId.isNotEmpty) {
      return FirebaseCrashlytics.instance.setUserIdentifier(
        AppConstants.kUserId,
      );
    }
  });

  // After both the JWT and the FCM token are loaded: re-register this phone
  // for push if signed in, and keep doing so when Firebase rotates the token.
  await _guard('deviceTokenSync', DeviceTokenSync.start);

  runApp(const MyApp());
}

/// Send uncaught Flutter and async errors to Crashlytics (release builds only).
void _initCrashReporting() {
  try {
    FirebaseCrashlytics.instance.setCrashlyticsCollectionEnabled(!kDebugMode);
    FlutterError.onError = FirebaseCrashlytics.instance.recordFlutterFatalError;
    PlatformDispatcher.instance.onError = (error, stack) {
      FirebaseCrashlytics.instance.recordError(error, stack, fatal: true);
      return true;
    };
  } catch (e) {
    debugPrint('Crash reporting init failed: $e');
  }
}

Future<void> _initUserData() async {
  try {
    AppConstants.kUserId = await CacheHelper.getSecuredString(
      AppConstants.userId,
    );
    AppConstants.kToken = await CacheHelper.getSecuredString(
      AppConstants.token,
    );
  } catch (e) {
    // Corrupt/unreadable secure storage (e.g. after a restore or key change):
    // wipe it and continue logged out instead of crashing on launch.
    debugPrint('Secure storage read failed, clearing: $e');
    AppConstants.kUserId = '';
    AppConstants.kToken = '';
    AppConstants.kRole = '';
    try {
      await CacheHelper.clearAllSecuredData();
    } catch (_) {}
    try {
      await CacheHelper.removeData(key: AppConstants.role);
    } catch (_) {}
    return;
  }
  try {
    AppConstants.kRole = CacheHelper.getString(AppConstants.role);
  } catch (e) {
    debugPrint('Role read failed: $e');
    AppConstants.kRole = '';
  }
}

// to make sure that the device orientation is set to portrait
Future<void> _systemChromeConfig() {
  return SystemChrome.setPreferredOrientations([
    DeviceOrientation.portraitUp,
    DeviceOrientation.portraitDown,
  ]);
}
