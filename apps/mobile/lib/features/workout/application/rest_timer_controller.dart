import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/database/cache_dao.dart';
import '../../../core/providers.dart';

/// Rest timer state.
///
/// The countdown is derived from wall-clock deadlines rather than a tick
/// counter, so it stays correct when the app is backgrounded, the device
/// sleeps, or the OS throttles timers — the ticker only drives repaints.
@immutable
class RestTimerState {
  const RestTimerState({
    this.isRunning = false,
    this.totalSeconds = 0,
    this.remainingSeconds = 0,
    this.exerciseName,
    this.exerciseNameAr,
    this.isPaused = false,
  });

  final bool isRunning;
  final int totalSeconds;
  final int remainingSeconds;
  final String? exerciseName;

  /// The Arabic name, when the exercise has one.
  ///
  /// Both names are carried rather than one resolved string: the controller
  /// that starts the timer has no locale, and the bar that shows it does, so
  /// the choice is made there and follows a language change.
  final String? exerciseNameAr;

  final bool isPaused;

  bool get isActive => isRunning || isPaused;

  bool get isFinished => isActive && remainingSeconds <= 0;

  double get progress => totalSeconds == 0
      ? 0
      : (1 - remainingSeconds / totalSeconds).clamp(0.0, 1.0);

  RestTimerState copyWith({
    bool? isRunning,
    int? totalSeconds,
    int? remainingSeconds,
    String? exerciseName,
    String? exerciseNameAr,
    bool? isPaused,
  }) =>
      RestTimerState(
        isRunning: isRunning ?? this.isRunning,
        totalSeconds: totalSeconds ?? this.totalSeconds,
        remainingSeconds: remainingSeconds ?? this.remainingSeconds,
        exerciseName: exerciseName ?? this.exerciseName,
        exerciseNameAr: exerciseNameAr ?? this.exerciseNameAr,
        isPaused: isPaused ?? this.isPaused,
      );
}

class RestTimerController extends StateNotifier<RestTimerState> {
  RestTimerController({DateTime Function()? now, CacheDao? cache})
      : _now = now ?? DateTime.now,
        _cache = cache,
        super(const RestTimerState()) {
    restored = _restore();
  }

  static const String _cacheKey = 'workout.rest-timer';

  final DateTime Function() _now;
  final CacheDao? _cache;
  late final Future<void> restored;
  Timer? _ticker;
  DateTime? _endsAt;
  int _pausedRemaining = 0;
  bool _changed = false;

  /// Fires once when the countdown reaches zero while the app is running.
  VoidCallback? onFinished;

  Future<void> start(int seconds,
      {String? exerciseName, String? exerciseNameAr}) async {
    if (seconds <= 0) return;
    _endsAt = _now().add(Duration(seconds: seconds));
    state = RestTimerState(
      isRunning: true,
      totalSeconds: seconds,
      remainingSeconds: seconds,
      exerciseName: exerciseName,
      exerciseNameAr: exerciseNameAr,
    );
    _startTicker();
    await _save();
  }

  Future<void> _restore() async {
    final CacheDao? cache = _cache;
    if (cache == null) return;
    final CachedDocument? saved = await cache.read(_cacheKey);
    if (saved == null || !mounted || _changed) return;
    final Map<String, dynamic> data = saved.asMap;
    _endsAt = DateTime.tryParse('${data['ends_at']}');
    _pausedRemaining = data['paused_remaining'] as int? ?? 0;
    final bool paused = data['paused'] == true;
    final int remaining = paused ? _pausedRemaining : _remaining;
    if (remaining <= 0) {
      _endsAt = null;
      await _save();
      return;
    }
    state = RestTimerState(
      isRunning: !paused,
      isPaused: paused,
      totalSeconds: data['total_seconds'] as int,
      remainingSeconds: remaining,
      exerciseName: data['exercise_name'] as String?,
      exerciseNameAr: data['exercise_name_ar'] as String?,
    );
    if (!paused) _startTicker();
  }

  Future<void> _save() async {
    _changed = true;
    final CacheDao? cache = _cache;
    if (cache == null) return;
    if (!state.isActive) {
      await cache.delete(_cacheKey);
      return;
    }
    await cache.write(_cacheKey, <String, dynamic>{
      'ends_at': _endsAt?.toUtc().toIso8601String(),
      'paused': state.isPaused,
      'paused_remaining': _pausedRemaining,
      'total_seconds': state.totalSeconds,
      'exercise_name': state.exerciseName,
      'exercise_name_ar': state.exerciseNameAr,
    });
  }

  int get _remaining {
    final int micros = _endsAt?.difference(_now()).inMicroseconds ?? 0;
    return micros <= 0 ? 0 : (micros + 999999) ~/ 1000000;
  }

  void _startTicker() {
    _ticker?.cancel();
    _ticker = Timer.periodic(const Duration(seconds: 1), (_) => _tick());
  }

  void _tick() {
    if (!state.isRunning) return;
    final int remaining = _remaining;
    if (remaining <= 0) {
      _ticker?.cancel();
      _endsAt = null;
      state = state.copyWith(remainingSeconds: 0, isRunning: false);
      unawaited(_save());
      unawaited(HapticFeedback.mediumImpact());
      onFinished?.call();
      return;
    }
    state = state.copyWith(remainingSeconds: remaining);
  }

  void pause() {
    if (!state.isRunning) return;
    _ticker?.cancel();
    _pausedRemaining = _remaining;
    if (_pausedRemaining == 0) {
      _tick();
      return;
    }
    _endsAt = null;
    state = state.copyWith(
        isRunning: false, isPaused: true, remainingSeconds: _pausedRemaining);
    unawaited(_save());
  }

  void resume() {
    if (!state.isPaused) return;
    _endsAt = _now().add(Duration(seconds: _pausedRemaining));
    state = state.copyWith(isRunning: true, isPaused: false);
    _startTicker();
    _tick();
    unawaited(_save());
  }

  void adjust(int deltaSeconds) {
    if (!state.isActive) return;
    if (state.isPaused) {
      _pausedRemaining = (_pausedRemaining + deltaSeconds).clamp(0, 3600);
      state = state.copyWith(
        remainingSeconds: _pausedRemaining,
        totalSeconds: (state.totalSeconds + deltaSeconds).clamp(1, 3600),
      );
      unawaited(_save());
      return;
    }
    final DateTime base = _endsAt ?? _now();
    _endsAt = base.add(Duration(seconds: deltaSeconds));
    state = state.copyWith(
      totalSeconds: (state.totalSeconds + deltaSeconds).clamp(1, 3600),
    );
    _tick();
    unawaited(_save());
  }

  void skip() {
    _ticker?.cancel();
    _endsAt = null;
    state = const RestTimerState();
    unawaited(_save());
  }

  /// Recompute after the app returns from the background.
  void resync() {
    if (!state.isRunning) return;
    _tick();
  }

  @override
  void dispose() {
    _ticker?.cancel();
    super.dispose();
  }
}

final StateNotifierProvider<RestTimerController, RestTimerState>
    restTimerProvider =
    StateNotifierProvider<RestTimerController, RestTimerState>(
  (Ref ref) => RestTimerController(
    cache: ref.watch(localAccountProvider) == null
        ? null
        : ref.watch(cacheDaoProvider),
  ),
);
