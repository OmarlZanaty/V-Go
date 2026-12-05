import 'package:signalr_netcore/signalr_client.dart';

import '../api/dio_factory.dart';
import '../config/app_config.dart';
import '../utils/app_constants.dart';

/// Builds a SignalR connection to [hubPath] using the same JWT pattern as the
/// rest of the app (fresh access token on every negotiate / reconnect).
HubConnection buildAuthedHub(String hubPath) {
  return HubConnectionBuilder()
      .withUrl(
        AppConfig.hubUrl(hubPath),
        options: HttpConnectionOptions(
          requestTimeout: 60000,
          accessTokenFactory: () async {
            final token = await TokenService().getFreshAccessToken();
            return token.isNotEmpty ? token : AppConstants.kToken;
          },
        ),
      )
      .withAutomaticReconnect()
      .build();
}
