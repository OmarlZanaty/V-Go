import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:url_launcher/url_launcher.dart';

import '../api/end_points.dart';
import '../branding/al_mobarmg_branding.dart';
import '../helpers/navigation_handler.dart';
import '../theming/app_colors.dart';

/// Server answer of `GET /api/AppVersion` (contract section 3).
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

  static AppVersionInfo? tryParse(Object? raw) {
    if (raw is! Map) return null;
    String s(String k) =>
        (raw[k] ?? raw[k[0].toUpperCase() + k.substring(1)])?.toString() ?? '';
    return AppVersionInfo(
      minVersion: s('minVersion'),
      latestVersion: s('latestVersion'),
      updateUrl: s('updateUrl'),
      message: s('message'),
    );
  }
}

/// Numeric, part-by-part version comparison ("1.0.12" vs "1.0.9"). Missing
/// parts count as 0; an empty/unparsable string compares as "0".
int compareVersions(String a, String b) {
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
    if (x != y) return x < y ? -1 : 1;
  }
  return 0;
}

/// Wraps the whole app. On start and on resume (at most every 10 minutes) it
/// asks the server for the minimum / latest version:
/// - installed < minVersion  -> full-screen blocking page, no way around it;
/// - installed < latestVersion -> dismissible banner, once per launch;
/// - any network/parse error -> never blocks.
class AppUpdateGate extends StatefulWidget {
  const AppUpdateGate({super.key, required this.child});
  final Widget child;

  @override
  State<AppUpdateGate> createState() => _AppUpdateGateState();
}

class _AppUpdateGateState extends State<AppUpdateGate>
    with WidgetsBindingObserver {
  static const _throttle = Duration(minutes: 10);

  final Dio _dio = Dio(
    BaseOptions(
      baseUrl: EndPoint.baseUrl,
      connectTimeout: const Duration(seconds: 8),
      receiveTimeout: const Duration(seconds: 8),
      headers: {'Accept': 'application/json'},
    ),
  );

  DateTime? _lastCheck;
  bool _checking = false;
  AppVersionInfo? _blocking;
  AppVersionInfo? _banner;
  bool _bannerDismissed = false; // once per launch
  Route<void>? _swallowBackRoute;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(_check());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _dio.close();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) return;
    if (_blocking != null) _syncBackBlocker();
    final last = _lastCheck;
    if (last == null || DateTime.now().difference(last) >= _throttle) {
      unawaited(_check());
    }
  }

  Future<void> _check() async {
    if (_checking) return;
    _checking = true;
    try {
      final platform = defaultTargetPlatform == TargetPlatform.iOS
          ? 'ios'
          : 'android';
      final res = await _dio.get(
        EndPoint.appVersion,
        queryParameters: {'app': 'captain', 'platform': platform},
      );
      final info = AppVersionInfo.tryParse(res.data);
      if (info == null) return;
      _lastCheck = DateTime.now();
      final installed = (await PackageInfo.fromPlatform()).version;
      if (!mounted) return;

      final hasMin = info.minVersion.isNotEmpty &&
          compareVersions(info.minVersion, '0.0.0') > 0;
      final mustUpdate = hasMin && compareVersions(installed, info.minVersion) < 0;
      final canUpdate = info.latestVersion.isNotEmpty &&
          compareVersions(installed, info.latestVersion) < 0;

      setState(() {
        _blocking = mustUpdate ? info : null;
        _banner = (!mustUpdate && canUpdate) ? info : null;
      });
      _syncBackBlocker();
    } catch (e) {
      // Network or server trouble must never lock the captain out.
      debugPrint('app version check failed: $e');
    } finally {
      _checking = false;
    }
  }

  /// The blocking page is drawn above the Navigator, so Android's back button
  /// would still pop the screens under it. While blocked, keep a transparent
  /// route with `PopScope(canPop: false)` on top to swallow it.
  void _syncBackBlocker() {
    final nav = NavigationHandler.navigatorKey.currentState;
    if (nav == null) return;
    // Re-push if other navigation (pushReplacement / removeUntil) dropped it.
    if (_blocking != null && !(_swallowBackRoute?.isActive ?? false)) {
      final route = PageRouteBuilder<void>(
        opaque: false,
        pageBuilder: (_, _, _) =>
            const PopScope(canPop: false, child: SizedBox.shrink()),
      );
      _swallowBackRoute = route;
      nav.push(route);
    } else if (_blocking == null && _swallowBackRoute != null) {
      final route = _swallowBackRoute!;
      _swallowBackRoute = null;
      if (route.isActive) nav.removeRoute(route);
    }
  }

  Future<void> _openStore(AppVersionInfo info) async {
    final uri = Uri.tryParse(info.updateUrl);
    if (uri == null) return;
    try {
      await launchUrl(uri, mode: LaunchMode.externalApplication);
    } catch (e) {
      debugPrint('opening update url failed: $e');
    }
  }

  @override
  Widget build(BuildContext context) {
    final blocking = _blocking;
    final banner = _banner;
    return Stack(
      fit: StackFit.expand,
      children: [
        widget.child,
        if (banner != null && !_bannerDismissed && blocking == null)
          PositionedDirectional(
            top: 0,
            start: 0,
            end: 0,
            child: _UpdateBanner(
              info: banner,
              onUpdate: () => _openStore(banner),
              onDismiss: () => setState(() => _bannerDismissed = true),
            ),
          ),
        if (blocking != null)
          Positioned.fill(
            child: _ForceUpdatePage(
              info: blocking,
              onUpdate: () => _openStore(blocking),
            ),
          ),
      ],
    );
  }
}

const String _defaultMessage =
    'يوجد تحديث جديد للتطبيق، من فضلك حدّث التطبيق للاستمرار';

/// Full-screen, non-dismissible "update now" page.
class _ForceUpdatePage extends StatelessWidget {
  const _ForceUpdatePage({required this.info, required this.onUpdate});
  final AppVersionInfo info;
  final VoidCallback onUpdate;

  @override
  Widget build(BuildContext context) {
    final message = info.message.trim().isEmpty ? _defaultMessage : info.message;
    return PopScope(
      canPop: false,
      child: Scaffold(
        backgroundColor: AppColors.black,
        body: SafeArea(
          child: Padding(
            padding: const EdgeInsets.all(28),
            child: Column(
              children: [
                const Spacer(),
                const Icon(
                  Icons.system_update_rounded,
                  size: 84,
                  color: AppColors.primary,
                ),
                const SizedBox(height: 24),
                const Text(
                  'تحديث مطلوب',
                  style: TextStyle(
                    color: AppColors.white,
                    fontSize: 22,
                    fontWeight: FontWeight.bold,
                  ),
                ),
                const SizedBox(height: 12),
                Text(
                  message,
                  textAlign: TextAlign.center,
                  style: const TextStyle(
                    color: AppColors.white,
                    fontSize: 15,
                    height: 1.6,
                  ),
                ),
                const SizedBox(height: 32),
                SizedBox(
                  width: double.infinity,
                  height: 52,
                  child: ElevatedButton(
                    style: ElevatedButton.styleFrom(
                      backgroundColor: AppColors.primary,
                      foregroundColor: AppColors.black,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(14),
                      ),
                    ),
                    onPressed: onUpdate,
                    child: const Text(
                      'تحديث الآن',
                      style: TextStyle(
                        fontSize: 17,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
                ),
                const Spacer(),
                const _DeveloperLogo(),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// «Developed by AL MOBARMG», clickable, using the canonical logo asset.
class _DeveloperLogo extends StatelessWidget {
  const _DeveloperLogo();

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: () => AlMobarmgBranding.openWebsite(context),
      borderRadius: BorderRadius.circular(10),
      child: Padding(
        padding: const EdgeInsets.all(6),
        child: Image.asset(
          'assets/dev/al_mobarmg_dark.png',
          height: 56,
          semanticLabel: 'Developed by AL MOBARMG',
        ),
      ),
    );
  }
}

class _UpdateBanner extends StatelessWidget {
  const _UpdateBanner({
    required this.info,
    required this.onUpdate,
    required this.onDismiss,
  });
  final AppVersionInfo info;
  final VoidCallback onUpdate;
  final VoidCallback onDismiss;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: AppColors.primary,
      elevation: 4,
      child: SafeArea(
        bottom: false,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
          child: Row(
            children: [
              const Icon(Icons.system_update_rounded, color: AppColors.black),
              const SizedBox(width: 8),
              const Expanded(
                child: Text(
                  'يوجد إصدار جديد من التطبيق',
                  style: TextStyle(
                    color: AppColors.black,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              TextButton(
                onPressed: onUpdate,
                child: const Text(
                  'تحديث',
                  style: TextStyle(
                    color: AppColors.black,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
              IconButton(
                onPressed: onDismiss,
                icon: const Icon(Icons.close, color: AppColors.black),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
