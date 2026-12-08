import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:pretty_dio_logger/pretty_dio_logger.dart';

import '../cache/cache_helper.dart';
import '../helpers/account_blocked.dart';
import '../helpers/navigation_handler.dart';
import '../utils/app_constants.dart';
import 'end_points.dart';
import 'retry_interceptor.dart';

class DioFactory {
  DioFactory._();

  static Dio? dio;
  static final _tokenService = TokenService();

  static Dio getDio() {
    if (dio == null) {
      dio = Dio();
      dio!
        ..options.baseUrl = EndPoint.baseUrl
        ..options.connectTimeout = const Duration(seconds: 90)
        ..options.receiveTimeout = const Duration(minutes: 5);
      addDioHeaders();
      addDioInterceptor();
      return dio!;
    } else {
      return dio!;
    }
  }

  static Future<void> addDioHeaders() async {
    final userToken = await CacheHelper.getSecuredString(AppConstants.token);
    dio?.options.headers = {
      'Accept': 'application/json',
      'Content-Type': 'application/json',
      'Authorization': 'Bearer $userToken',
    };
  }

  static Future<void> setTokenIntoHeaderAfterLogin(String token) async {
    TokenService._signedOut = false;
    dio?.options.headers = {
      'Authorization': 'Bearer $token',
      'Content-Type': 'application/json',
      'Accept': 'application/json',
    };
  }

  static void addDioInterceptor() {
    final interceptors = <Interceptor>[
      if (kDebugMode)
        PrettyDioLogger(
          requestBody: true,
          requestHeader: true,
          responseHeader: true,
        ),
      RetryInterceptor(dio!),
      _createAuthInterceptor(),
    ];
    dio?.interceptors.addAll(interceptors);
  }

  static Interceptor _createAuthInterceptor() {
    return InterceptorsWrapper(
      onRequest: (options, handler) async {
        final accessToken = await _tokenService.getAccessToken();
        options.headers['Authorization'] = 'Bearer $accessToken';
        return handler.next(options);
      },
      onError: (DioException error, handler) async {
        if (AccountBlocked.isBlockedResponse(error.response)) {
          final data = error.response!.data as Map;
          await AccountBlocked.signOut(data['message']?.toString());
          return handler.next(error);
        }
        if (error.requestOptions.path.contains(EndPoint.newRefreshToken)) {
          return handler.next(error);
        }
        final is401 = error.response?.statusCode == 401;
        // Per-request guard: prevents an infinite refresh loop for a single
        // request while still allowing a fresh refresh on every future expiry.
        // (Previously a single static `retryCount` was incremented once and
        // never reset, so auto-refresh worked only once per app lifetime.)
        final alreadyRetried = error.requestOptions.extra['retried'] == true;
        final hasRefreshToken = await _tokenService.getRefreshToken() != '';

        if (is401 && !alreadyRetried && hasRefreshToken) {
          try {
            await _tokenService.refreshToken();
            final accessToken = await _tokenService.getAccessToken();
            error.requestOptions.headers['Authorization'] =
                'Bearer $accessToken';
            error.requestOptions.extra['retried'] = true;
            final clonedRequest = await dio!.fetch(error.requestOptions);
            return handler.resolve(clonedRequest);
          } catch (e) {
            return handler.next(error);
          }
        }

        // A 401 that we already retried with a fresh token (or can't refresh)
        // means the session is dead — redirect to login instead of failing silently.
        if (is401 && alreadyRetried) {
          await _tokenService.signOutOnce();
        }
        // 401 with no refresh token: the session is dead (e.g. secure storage
        // came back empty). Only sign out if a session was supposed to exist
        // (role or token set); pre-login 401s (wrong password) have neither,
        // so they never trigger navigation.
        if (is401 &&
            !alreadyRetried &&
            !hasRefreshToken &&
            (AppConstants.kRole.isNotEmpty ||
                AppConstants.kToken.isNotEmpty)) {
          await _tokenService.signOutOnce();
        }
        return handler.next(error);
      },
    );
  }
}

class TokenService {
  static Future<void>? _refreshing;
  static bool _signedOut = false;
  static final _refreshDio = Dio(BaseOptions(
    baseUrl: EndPoint.baseUrl,
    headers: {
      'Accept': 'application/json',
      'Content-Type': 'application/json',
    },
    connectTimeout: const Duration(seconds: 30),
    sendTimeout: const Duration(seconds: 30),
    receiveTimeout: const Duration(seconds: 30),
  ));

  Future<String> getAccessToken() async {
    return await CacheHelper.getSecuredString(AppConstants.token);
  }

  Future<String> getRefreshToken() async {
    return await CacheHelper.getSecuredString(AppConstants.refreshToken);
  }

  Future<void> setTokens(String accessToken, String refreshToken) async {
    await CacheHelper.setSecuredString(AppConstants.token, accessToken);
    await CacheHelper.setSecuredString(AppConstants.refreshToken, refreshToken);
    // SignalR hubs read kToken — keep it in sync after a refresh, otherwise
    // they keep negotiating with the expired token and get 401s.
    AppConstants.kToken = accessToken;
    _signedOut = false;
  }

  Future<void> clearTokens() async {
    await Future.wait(<Future<void>>[
      CacheHelper.clearAllSecuredData(),
      CacheHelper.removeData(key: AppConstants.role),
      CacheHelper.removeData(key: AppConstants.gender),
      CacheHelper.removeData(key: AppConstants.genderConfirmed),
    ]);
    AppConstants.kUserId = '';
    AppConstants.kRole = '';
    AppConstants.kToken = '';
  }

  Future<void> signOutOnce() async {
    if (_signedOut) return;
    _signedOut = true;
    try {
      await clearTokens();
    } finally {
      NavigationHandler.instance.goToLoginView();
    }
  }

  Future<void> refreshToken() {
    return _refreshing ??=
        _refreshToken().whenComplete(() => _refreshing = null);
  }

  Future<void> _refreshToken() async {
    try {
      final refreshToken = await getRefreshToken();
      if (_signedOut || refreshToken.isEmpty) return;
      final response = await _refreshDio.post(
        EndPoint.newRefreshToken,
        queryParameters: {'token': refreshToken},
      );
      await setTokens(response.data['token'], response.data['refreshToken']);
      await DioFactory.setTokenIntoHeaderAfterLogin(response.data['token']);
    } catch (e) {
      if (e is DioException &&
          (e.response?.statusCode == 400 ||
              e.response?.statusCode == 401 ||
              e.response?.statusCode == 403)) {
        await signOutOnce();
      }
      rethrow;
    }
  }
}

class DioUtil {
  static Dio? _dio;

  static Dio get instance {
    _dio ??= Dio()
      ..interceptors.addAll([
        if (kDebugMode)
          PrettyDioLogger(
            requestHeader: true,
            requestBody: true,
            responseHeader: true,
          ),
      ]);
    return _dio!;
  }
}
