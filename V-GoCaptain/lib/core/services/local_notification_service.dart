import 'package:flutter_local_notifications/flutter_local_notifications.dart';

/// Shows heads-up local notifications on a dedicated high-importance channel.
/// Used to surface FCM messages while the app is in the foreground.
class LocalNotificationService {
  LocalNotificationService._();
  static final LocalNotificationService _instance = LocalNotificationService._();
  factory LocalNotificationService() => _instance;

  static final FlutterLocalNotificationsPlugin _plugin =
      FlutterLocalNotificationsPlugin();

  /// New-trip offers only (data type "trip_offer"): rings with trip_ring.
  /// The backend sets this ChannelId on trip-offer pushes. Android can't change
  /// a channel's sound after creation, hence the new "_v2" id.
  static const AndroidNotificationChannel _offerChannel =
      AndroidNotificationChannel(
    'trip_offers_v2',
    'عروض الرحلات',
    description: 'رنة الرحلات الجديدة',
    importance: Importance.max,
    playSound: true,
    sound: RawResourceAndroidNotificationSound('trip_ring'),
    enableVibration: true,
  );

  /// Everything else (chat, status updates, collection reminders): default
  /// sound. Same id as the old channel so existing installs keep it, and it is
  /// the manifest's `default_notification_channel_id` for pushes that don't
  /// name a channel.
  static const AndroidNotificationChannel _generalChannel =
      AndroidNotificationChannel(
    'trip_offers',
    'الإشعارات',
    description: 'تحديثات الرحلات والرسائل والتنبيهات',
    importance: Importance.max,
    playSound: true,
    enableVibration: true,
  );

  Future<void> initialize() async {
    const android = AndroidInitializationSettings('@mipmap/ic_launcher');
    const ios = DarwinInitializationSettings();
    const settings = InitializationSettings(android: android, iOS: ios);
    await _plugin.initialize(
      settings,
      onDidReceiveNotificationResponse: (_) {},
    );

    final androidImpl =
        _plugin.resolvePlatformSpecificImplementation<
            AndroidFlutterLocalNotificationsPlugin>();
    await androidImpl?.createNotificationChannel(_generalChannel);
    await androidImpl?.createNotificationChannel(_offerChannel);
    // Android 13+ runtime permission.
    await androidImpl?.requestNotificationsPermission();
  }

  /// [tripOffer] picks the ringing offer channel; [silent] shows it without
  /// sound/vibration (used in the foreground, where the in-app loop rings).
  Future<void> showNotification({
    required String title,
    required String body,
    bool tripOffer = false,
    bool silent = false,
  }) async {
    final channel = tripOffer ? _offerChannel : _generalChannel;
    final androidDetails = AndroidNotificationDetails(
      channel.id,
      channel.name,
      channelDescription: channel.description,
      importance: Importance.max,
      priority: Priority.high,
      playSound: !silent,
      sound: tripOffer ? channel.sound : null,
      enableVibration: !silent,
      silent: silent,
      icon: '@mipmap/ic_launcher',
    );
    final iosDetails = DarwinNotificationDetails(
      presentSound: !silent,
      sound: tripOffer && !silent ? 'trip_ring.wav' : null,
    );
    final details = NotificationDetails(android: androidDetails, iOS: iosDetails);

    // Unique id so multiple alerts stack instead of replacing each other.
    final id = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    await _plugin.show(id, title, body, details);
  }
}
