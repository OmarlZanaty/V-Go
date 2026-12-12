import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_crashlytics/firebase_crashlytics.dart';

/// Tags Crashlytics reports with the signed-in user id (no-op if Firebase is down).
void setCrashlyticsUser(String userId) {
  if (userId.isEmpty) return;
  try {
    if (Firebase.apps.isEmpty) return;
    FirebaseCrashlytics.instance.setUserIdentifier(userId);
  } catch (_) {}
}
