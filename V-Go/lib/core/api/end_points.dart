import '../config/app_config.dart';

abstract class EndPoint {
  // Base URL
  static String get baseUrl => AppConfig.apiBaseUrl;

  // Auth Endpoints
  // Home carousel ad slots (no login needed).
  static const String activeBanners = 'HomeBanners/active';
  static String bannerClick(int id) => 'HomeBanners/$id/click';

  // Offers (free rides, discounts, promo codes).
  static const String myPromotions = 'Promotions/mine';
  static const String redeemPromotion = 'Promotions/redeem';

  static const String setGender = 'User/gender';

  // Google Places proxy (server key; the app key can't call Google directly).
  static const String placesAutocomplete = 'Places/autocomplete';
  static String placeLocation(String placeId) => 'Places/$placeId/location';
  static const String login = 'Auth/login';
  static const String phoneLogin = 'Auth/phone-login'; // phone + password
  static const String phoneRegister = 'Auth/phone-register'; // phone + password
  static const String phoneExists =
      'Auth/phone-exists'; // new-vs-returning check
  static const String phoneResetRequest = 'Auth/phone-reset/request';
  static const String phoneResetVerify = 'Auth/phone-reset/verify';
  static const String phoneResetPassword =
      'Auth/phone-reset-password'; // forgot password (OTP)
  static const String register = 'Auth/register';
  static const String logout = 'Auth/logout';
  static const String deleteMyAccount = 'User/me';
  static const String confirmOtp = 'Auth/confirmOtp';
  static const String resendOtp = 'Auth/resendotp';
  static const String newRefreshToken = 'Auth/newrefreshtoken';
  static const String forgotPassword = 'Auth/forgotPassword';
  static const String resetPassword = 'Auth/resetPassword';
  static const String changePassword = 'Auth/changePassword';
  static const String googleLogin = 'Auth/mobile/google-login';
  static String checkState(String state) => 'Auth/mobile/check-auth/$state';
  static const String googleLoginToken = 'Auth/google-login-token';
  static const String appleLoginToken = 'Auth/apple-login-token';

  // Notification Endpoints
  static const String registerDevice = 'Notification/RegisterDevice';

  // User Endpoints
  static const String allUsers = 'User/allUsers';
  static const String deleteUser = 'User/remove';
  static const String blockUser = 'User/block';
  static const String unBlockUser = 'User/unblock';
  static String getUserById(String userId) => 'User/user/$userId';
  static String updateUser(String userId) => 'User/updateUserForAdmin/$userId';

  // Driver Endpoints
  static const String availableDrivers = 'Driver/availableDriversFromCache';
  static String getDriverById(String userId) => 'Driver/driver/$userId';

  // Trip Endpoints
  static const String allTrips = 'Trip/GetAllTripsByStatus';
  static const String allPendingTrips = 'Trip/GetAllPendingTrips';
  static const String getCurrentTrips = 'Trip/currentTrips';
  static String getTripsByUserId(String userId) => 'Trip/tripByUserId/$userId';
  static String getTripById(String tripId) => 'Trip/GetTripById/$tripId';
  static const String tripQuote = 'Trip/quote';

  // Pricing Endpoints
  static const String pricingRule = 'PricingRule';
  static const String driverCommission = 'PricingRule/setDriverCommission';

  // Statistics Endpoints
  static const String numbersStatistics = 'Statistics/numbersStatistics';
  static const String accountantStatistics =
      'Statistics/GetAccountantStatistics';

  // Notification Endpoints
  static const String getNotifications = 'Notification/GetAll';

  // Chat & Message Endpoints
  static const String getChatMessages = 'Message/supportChatMessages';
  static const String getDispatcherChats = 'Chat/allDispatcherSupportChats';

  // Expense Endpoints
  static const String addExpense = 'Expense/AddExpens';
  static String deleteExpense(String expenseId) =>
      'Expense/DeleteExpense/$expenseId';
  static String allExpenses = 'Expense/GetAllExpenses';

  // Payment Endpoints
  static const String createPaymentIntent = 'Payment/createIntent';
  // Visa pre-authorization (Auth & Capture): creates a hold instead of an immediate
  // sale. Returns the same unified-checkout payload as createIntent. Capture/void
  // happen server-side on ride completion/cancellation.
  static const String initiatePreAuth = 'Payment/initiate-preauth';
  // Fetching status also triggers a server-side reconcile with Paymob, settling a
  // card payment whose webhook was missed and notifying the captain.
  static String paymentStatus(String tripId) => 'Payment/status/$tripId';
  // Relay Paymob's signed redirect callback so the backend settles the payment.
  static const String confirmCallback = 'Payment/confirm-callback';
  // Saved cards (card-on-file)
  static const String savedCards = 'Payment/saved-cards';
  static String deleteSavedCard(int id) => 'Payment/saved-cards/$id';
  static const String addCard = 'Payment/add-card';
}
