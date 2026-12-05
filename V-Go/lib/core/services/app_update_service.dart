import 'dart:async';
import 'dart:developer';
import 'dart:io' show Platform;

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:package_info_plus/package_info_plus.dart';

import '../api/end_points.dart';
import '../helpers/navigation_handler.dart';
import '../../features/app_update/force_update_view.dart';

/// `GET /api/AppVersion?app=rider&platform=android|ios` answer.
class AppVersionInfo {
  const AppVersionInfo({
    required this.minVersion,
    required this.latestVersion,
    required this.updateUrl,
    required this.message,
  });

  final String minVersion;
  final String latestVersion;
  final String updateUrl;
  final String message;

  factory AppVersionInfo.fromJson(Map<dynamic, dynamic> j) => AppVersionInfo(
    minVersion: (j['minVersion'] ?? '').toString(),
    latestVersion: (j['latestVersion'] ?? '').toString(),
    updateUrl: (j['updateUrl'] ?? '').toString(),
    message: (j['message'] ?? '').toString(),
  );
}

/// Forced / suggested app update. A version below `minVersion` puts a
/// blocking page over the whole app; below `latestVersion` only a dismissible
/// SnackBar once per launch. Network or parsing errors never block.
class AppUpdateService {
  AppUpdateService._();

  static const _app = 'rider';
  static const _minGap = Duration(minutes: 10);
  static const _fallbackMessage =
      'يوجد تحديث جديد للتطبيق، من فضلك حدّث التطبيق للاستمرار';

  static DateTime? _lastCheck;
  static bool _checking = false;
  static bool _softShown = false;
  static AppVersionInfo? _forced;
  static Route<void>? _route;

  /// Compare dotted version names numerically, part by part. Returns <0 when
  /// [a] is older than [b]. Missing parts count as 0; junk parts as 0.
  @visibleForTesting
  static int compareVersions(String a, String b) {
    List<int> parts(String v) => v
        .split('+')
        .first
        .trim()
        .split('.')
        .map((p) => int.tryParse(p.trim()) ?? 0)
        .toList();
    final pa = parts(a), pb = parts(b);
    final n = pa.length > pb.length ? pa.length : pb.length;
    for (var i = 0; i < n; i++) {
      final x = i < pa.length ? pa[i] : 0;
      final y = i < pb.length ? pb[i] : 0;
      if (x != y) return x.compareTo(y);
    }
    return 0;
  }

  static bool _gateOff(String v) {
    final t = v.trim();
    return t.isEmpty || compareVersions(t, '0.0.0') == 0;
  }

  /// Call on app start and on every resume; resumes are throttled to one
  /// request per 10 minutes. [force] skips the throttle.
  static Future<void> check({bool force = false}) async {
    if (kIsWeb || _checking) return;
    final now = DateTime.now();
    if (!force && _lastCheck != null && now.difference(_lastCheck!) < _minGap) {
      return;
    }
    _checking = true;
    _lastCheck = now;
    try {
      final platform = Platform.isIOS ? 'ios' : 'android';
      // Plain client: no auth header, short timeouts, no retry loop.
      final dio = Dio(
        BaseOptions(
          baseUrl: EndPoint.baseUrl,
          connectTimeout: const Duration(seconds: 8),
          receiveTimeout: const Duration(seconds: 8),
          sendTimeout: const Duration(seconds: 8),
          headers: {'Accept': 'application/json'},
        ),
      );
      final res = await dio.get(
        'AppVersion',
        queryParameters: {'app': _app, 'platform': platform},
      );
      if (res.data is! Map) return;
      final info = AppVersionInfo.fromJson(res.data as Map);
      final installed = (await PackageInfo.fromPlatform()).version;

      if (!_gateOff(info.minVersion) &&
          compareVersions(installed, info.minVersion) < 0) {
        _forced = info;
        _ensureShown();
        return;
      }
      if (_forced != null) {
        // Gate was lifted (e.g. admin lowered it): let the user back in.
        _forced = null;
        final r = _route;
        _route = null;
        if (r != null && r.isActive) {
          NavigationHandler.navigatorKey.currentState?.removeRoute(r);
        }
      }
      if (!_softShown &&
          info.latestVersion.trim().isNotEmpty &&
          compareVersions(installed, info.latestVersion) < 0) {
        _softShown = true;
        _showSoft(info);
      }
    } catch (e) {
      // Offline / server down: never block the app.
      log('App version check skipped: $e', name: 'AppUpdate');
    } finally {
      _checking = false;
    }
  }

  /// Called by the navigator observer whenever routes change: while an update
  /// is forced the blocking page must stay on top (a login redirect or a
  /// notification-opened screen would otherwise cover or remove it).
  static void ensureShownIfForced() {
    if (_forced != null) _ensureShown();
  }

  static void _ensureShown() {
    final info = _forced;
    if (info == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final nav = NavigationHandler.navigatorKey.currentState;
      if (nav == null || _forced == null) return;
      Route<dynamic>? top;
      nav.popUntil((r) {
        top = r;
        return true;
      });
      if (_route != null && identical(top, _route)) return;
      final route = MaterialPageRoute<void>(
        settings: const RouteSettings(name: '/forceUpdate'),
        builder: (_) => ForceUpdateView(
          message: info.message.trim().isEmpty
              ? _fallbackMessage
              : info.message.trim(),
          updateUrl: info.updateUrl,
        ),
      );
      _route = route;
      nav.push(route);
    });
  }

  static void _showSoft(AppVersionInfo info) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final ctx = NavigationHandler.navigatorKey.currentContext;
      if (ctx == null) return;
      final messenger = ScaffoldMessenger.maybeOf(ctx);
      messenger?.showSnackBar(
        SnackBar(
          duration: const Duration(seconds: 10),
          showCloseIcon: true,
          content: const Text('يتوفر إصدار أحدث من التطبيق'),
          action: info.updateUrl.isEmpty
              ? null
              : SnackBarAction(
                  label: 'تحديث',
                  onPressed: () => ForceUpdateView.openUpdateUrl(info.updateUrl),
                ),
        ),
      );
    });
  }
}

/// Keeps the blocking update page on top of every route change.
class ForceUpdateObserver extends NavigatorObserver {
  void _kick() => AppUpdateService.ensureShownIfForced();

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) => _kick();
  @override
  void didRemove(Route<dynamic> route, Route<dynamic>? previousRoute) =>
      _kick();
  @override
  void didReplace({Route<dynamic>? newRoute, Route<dynamic>? oldRoute}) =>
      _kick();
  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) => _kick();
}
