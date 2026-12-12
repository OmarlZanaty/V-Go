import 'dart:async';

import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Plays the looping "new trip" ring + vibration while an offer is on screen.
/// Replace assets/sounds/trip_ring.wav to change the tone.
class TripRingService {
  TripRingService._();
  static final TripRingService instance = TripRingService._();

  static const Duration maxRing = Duration(seconds: 30);

  AudioPlayer? _player;
  Timer? _vibrateTimer;
  Timer? _stopTimer;
  bool _ringing = false;

  bool get isRinging => _ringing;

  Future<void> start() async {
    // Another offer while ringing: keep ringing for a full [maxRing] again.
    _stopTimer?.cancel();
    _stopTimer = Timer(maxRing, () => unawaited(stop()));
    if (_ringing) return;
    _ringing = true;
    _vibrateTimer = Timer.periodic(const Duration(milliseconds: 1200), (_) {
      HapticFeedback.heavyImpact();
    });
    HapticFeedback.heavyImpact();
    try {
      final player = _player ??= AudioPlayer();
      await player.setReleaseMode(ReleaseMode.loop);
      await player.setAudioContext(
        AudioContext(
          android: const AudioContextAndroid(
            usageType: AndroidUsageType.alarm,
            contentType: AndroidContentType.sonification,
            audioFocus: AndroidAudioFocus.gain,
          ),
          iOS: AudioContextIOS(category: AVAudioSessionCategory.playback),
        ),
      );
      if (!_ringing) return;
      await player.play(AssetSource('sounds/trip_ring.wav'));
    } catch (e) {
      debugPrint('Trip ring failed: $e');
    }
  }

  Future<void> stop() async {
    if (!_ringing) return;
    _ringing = false;
    _vibrateTimer?.cancel();
    _vibrateTimer = null;
    _stopTimer?.cancel();
    _stopTimer = null;
    try {
      await _player?.stop();
    } catch (_) {}
  }
}
