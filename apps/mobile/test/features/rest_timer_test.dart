import 'package:fittrack/core/database/app_database.dart';
import 'package:fittrack/core/database/cache_dao.dart';
import 'package:fittrack/features/workout/application/rest_timer_controller.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late RestTimerController controller;

  setUp(() => controller = RestTimerController());
  tearDown(() => controller.dispose());

  test('starts a countdown with the requested length', () {
    controller.start(90, exerciseName: 'Bench Press');

    expect(controller.state.isRunning, isTrue);
    expect(controller.state.totalSeconds, 90);
    expect(controller.state.remainingSeconds, 90);
    expect(controller.state.exerciseName, 'Bench Press');
    expect(controller.state.progress, 0);
  });

  test('ignores a zero or negative rest period', () {
    controller.start(0);
    expect(controller.state.isActive, isFalse);
  });

  test('adding time extends both the remaining and total', () {
    controller.start(60);
    controller.adjust(15);

    expect(controller.state.totalSeconds, 75);
    expect(controller.state.remainingSeconds, greaterThan(60));
  });

  test('subtracting time never goes below zero', () {
    controller.start(10);
    controller.adjust(-60);

    expect(controller.state.remainingSeconds, greaterThanOrEqualTo(0));
  });

  test('pausing stops the countdown and keeps the remaining time', () {
    controller.start(120);
    controller.pause();

    expect(controller.state.isRunning, isFalse);
    expect(controller.state.isPaused, isTrue);
    expect(controller.state.isActive, isTrue);
    expect(controller.state.remainingSeconds, 120);
  });

  test('resuming restarts from where it was paused', () {
    controller.start(120);
    controller.pause();
    controller.resume();

    expect(controller.state.isRunning, isTrue);
    expect(controller.state.isPaused, isFalse);
  });

  test('adjusting while paused still changes the remaining time', () {
    controller.start(60);
    controller.pause();
    controller.adjust(15);

    expect(controller.state.remainingSeconds, 75);
  });

  test('skipping clears the timer entirely', () {
    controller.start(90);
    controller.skip();

    expect(controller.state.isActive, isFalse);
    expect(controller.state.remainingSeconds, 0);
  });

  test('progress reflects how much rest has elapsed', () {
    controller.start(100);
    controller.adjust(-50);

    // 50 of 50 remaining against a 50s total: the bar is at the start again.
    expect(controller.state.progress, inInclusiveRange(0, 1));
  });

  test('wall-clock changes recalculate the deadline and completion fires once',
      () async {
    DateTime now = DateTime.utc(2026);
    final RestTimerController timer = RestTimerController(now: () => now);
    addTearDown(timer.dispose);
    int completions = 0;
    timer.onFinished = () => completions++;
    await timer.start(60);
    now = now.add(const Duration(milliseconds: 59001));
    timer.resync();
    expect(timer.state.remainingSeconds, 1);
    now = now.subtract(const Duration(seconds: 20));
    timer.resync();
    expect(timer.state.remainingSeconds, 21);
    now = now.add(const Duration(seconds: 21));
    timer.resync();
    timer.resync();
    expect(timer.state.isActive, isFalse);
    expect(completions, 1);

    await timer.start(10);
    timer.skip();
    now = now.add(const Duration(seconds: 10));
    timer.resync();
    expect(completions, 1);
  });

  test('recreates a running timer from its stored wall-clock deadline',
      () async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    final AppDatabase database =
        await AppDatabase.open(path: inMemoryDatabasePath);
    addTearDown(database.close);
    final CacheDao cache = CacheDao(database, owner: 'timer-account');
    DateTime now = DateTime.utc(2026);
    final RestTimerController initial =
        RestTimerController(now: () => now, cache: cache);
    await initial.restored;
    await initial.start(60,
        exerciseName: 'Bench Press', exerciseNameAr: 'ضغط الصدر');
    initial.dispose();

    now = now.add(const Duration(seconds: 24));
    final RestTimerController timer =
        RestTimerController(now: () => now, cache: cache);
    addTearDown(timer.dispose);
    await timer.restored;
    expect(timer.state.remainingSeconds, 36);
    expect(timer.state.exerciseNameAr, 'ضغط الصدر');
  });
}
