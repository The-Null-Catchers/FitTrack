// Run against an isolated, seeded FitTrack API with LIVE_API=true.
// The transport sends real HTTP. Its interceptor controls disconnection and
// lost/partial responses so the assertions are reproducible on a Linux runner.
@Timeout(Duration(minutes: 3))
library;

import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:fittrack/core/database/app_database.dart';
import 'package:fittrack/core/database/outbox_dao.dart';
import 'package:fittrack/core/models/paged_result.dart';
import 'package:fittrack/core/network/api_client.dart';
import 'package:fittrack/core/providers.dart';
import 'package:fittrack/core/storage/app_preferences.dart';
import 'package:fittrack/features/auth/application/auth_controller.dart';
import 'package:fittrack/features/programs/domain/program.dart';
import 'package:fittrack/features/sync/application/sync_controller.dart';
import 'package:fittrack/features/workout/application/rest_timer_controller.dart';
import 'package:fittrack/features/workout/application/workout_controller.dart';
import 'package:fittrack/features/workout/domain/workout_models.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

final StateProvider<bool> _network = StateProvider<bool>((Ref ref) => true);

void main() {
  final bool live = const bool.fromEnvironment('LIVE_API');

  test(
      'offline workout survives restart, lost response and partial acknowledgment',
      () async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    FlutterSecureStorage.setMockInitialValues(<String, String>{});
    SharedPreferences.setMockInitialValues(<String, Object>{});

    final Directory scratch =
        await Directory.systemTemp.createTemp('fittrack_sync_test');
    addTearDown(() => scratch.delete(recursive: true));
    final AppPreferences preferences = await AppPreferences.create();
    final String path = '${scratch.path}/fittrack.sqlite3';
    final String suffix = DateTime.now().microsecondsSinceEpoch.toString();
    final String email = 'offline-$suffix@example.com';
    const String password = 'SyntheticTestPass123!';
    int pushes = 0;
    Map<String, dynamic>? originalPush;
    final List<List<String>> serverStatuses = <List<String>>[];

    ProviderContainer open(AppDatabase database, {required bool online}) {
      final ProviderContainer container = ProviderContainer(
        overrides: <Override>[
          appDatabaseProvider.overrideWithValue(database),
          appPreferencesProvider.overrideWithValue(preferences),
          _network.overrideWith((Ref ref) => online),
          isOnlineProvider.overrideWith((Ref ref) => ref.watch(_network)),
          apiClientProvider.overrideWith((Ref ref) {
            final Dio dio = Dio();
            final ApiClient client = ApiClient(
              storage: ref.read(secureStorageProvider),
              dio: dio,
              onSessionExpired: () => ref
                  .read(authControllerProvider.notifier)
                  .handleSessionExpired(),
            );
            dio.interceptors.add(
              InterceptorsWrapper(
                onRequest: (RequestOptions options,
                    RequestInterceptorHandler handler) {
                  if (ref.read(_network)) {
                    handler.next(options);
                  } else {
                    handler.reject(DioException(
                      requestOptions: options,
                      type: DioExceptionType.connectionError,
                    ));
                  }
                },
                onResponse: (Response<dynamic> response,
                    ResponseInterceptorHandler handler) {
                  if (response.requestOptions.path != '/api/v1/sync/push') {
                    handler.next(response);
                    return;
                  }
                  final Map<String, dynamic> data =
                      response.data as Map<String, dynamic>;
                  final List<dynamic> results =
                      data['results'] as List<dynamic>;
                  serverStatuses.add(results
                      .map((dynamic item) => item['status'] as String)
                      .toList());
                  pushes++;
                  if (pushes == 1) {
                    originalPush =
                        response.requestOptions.data as Map<String, dynamic>;
                    handler.reject(DioException(
                      requestOptions: response.requestOptions,
                      type: DioExceptionType.receiveTimeout,
                    ));
                    return;
                  }
                  if (pushes == 2) {
                    results.removeWhere(
                        (dynamic item) => item['entity'] == 'water_log');
                  }
                  handler.next(response);
                },
              ),
            );
            ref.onDispose(client.close);
            return client;
          }),
        ],
      );
      return container;
    }

    AppDatabase database = await AppDatabase.open(path: path);
    ProviderContainer container = open(database, online: true);
    addTearDown(() async {
      container.dispose();
      await database.close();
    });
    AuthController auth = container.read(authControllerProvider.notifier);
    expect(
        await auth.register(
            email: email, password: password, fullName: 'Offline Test'),
        isTrue);
    final ApiClient initialClient = container.read(apiClientProvider);
    final List<dynamic> templates =
        await initialClient.get<List<dynamic>>('/api/v1/programs/templates');
    final String templateId = templates.first['id'] as String;
    final Program program = Program.fromJson(
      await initialClient.post<Map<String, dynamic>>(
        '/api/v1/programs/$templateId/duplicate',
        data: <String, dynamic>{},
      ),
    );
    final ProgramDay day =
        program.days.firstWhere((ProgramDay item) => item.exercises.isNotEmpty);
    ActiveWorkoutController workout =
        container.read(activeWorkoutProvider.notifier);
    final WorkoutSession started =
        (await workout.start(program: program, day: day))!;
    final OutboxDao originalOutbox = container.read(outboxDaoProvider);
    final SessionExercise movement = started.exercises.firstWhere(
      (SessionExercise item) =>
          item.sets.length >= 2 && item.trackingType == 'weight_reps',
    );
    container.read(_network.notifier).state = false;
    await workout.completeSet(movement.localId, movement.sets[0].localId,
        weightKg: 42.5, reps: 8);
    final Map<String, dynamic> firstDraft =
        (await container.read(activeSessionDaoProvider).read())!;
    expect(WorkoutSession.fromJson(firstDraft).completedSetCount, 1);
    await workout.completeSet(movement.localId, movement.sets[1].localId,
        weightKg: 45, reps: 6);
    expect(
        WorkoutSession.fromJson(
                (await container.read(activeSessionDaoProvider).read())!)
            .completedSetCount,
        2);
    expect(await originalOutbox.pendingCount(), 0);

    container.dispose();
    await database.close();
    database = await AppDatabase.open(path: path);
    container = open(database, online: false);
    auth = container.read(authControllerProvider.notifier);
    await auth.restored;
    expect(container.read(authControllerProvider).isSignedIn, isTrue);
    workout = container.read(activeWorkoutProvider.notifier);
    await workout.restored;
    final RestTimerController timer =
        container.read(restTimerProvider.notifier);
    await timer.restored;
    expect(timer.state.isActive, isTrue);
    final WorkoutSession restored =
        container.read(activeWorkoutProvider).session!;
    expect(restored.localId, started.localId);
    expect(restored.completedSetCount, 2);
    await workout.updateSet(movement.localId, movement.sets[0].localId,
        weightKg: 47.5, reps: 7);
    expect(
        await workout.finish(notes: 'Synthetic offline rehearsal'), isNotNull);
    expect(await container.read(activeSessionDaoProvider).read(), isNull);

    final OutboxDao outbox = container.read(outboxDaoProvider);
    expect((await outbox.pending()).single.clientUuid, started.localId);
    await outbox.enqueue(
      clientUuid: 'water-$suffix',
      entity: 'water_log',
      payload: <String, dynamic>{
        'logged_on': DateTime.now().toIso8601String().split('T').first,
        'amount_ml': 250,
      },
    );
    await auth.signOut();
    container.read(_network.notifier).state = true;
    expect(
        await auth.register(
          email: 'other-$suffix@example.com',
          password: password,
          fullName: 'Second Synthetic Account',
        ),
        isTrue);
    expect(await container.read(outboxDaoProvider).pendingCount(), 0);
    await container.read(syncProvider.notifier).sync();
    expect(pushes, 0,
        reason: 'the second account cannot send the first account’s queue');
    await auth.signOut();
    expect(await auth.signIn(email: email, password: password), isTrue);
    expect(await container.read(outboxDaoProvider).pendingCount(), 2);
    await container.read(apiClientProvider).post<Map<String, dynamic>>(
      '/api/v1/auth/logout',
      data: <String, dynamic>{'all_devices': true},
    );
    await container.read(syncProvider.notifier).sync();
    expect(container.read(authControllerProvider).isSignedIn, isFalse);
    expect(await outbox.pendingCount(), 2,
        reason: 'session expiry keeps the scoped queue');
    expect(await auth.signIn(email: email, password: password), isTrue);
    container.read(_network.notifier).state = false;
    final SyncController sync = container.read(syncProvider.notifier);
    final Completer<void> observedTimeout = Completer<void>();
    final ProviderSubscription<SyncState> subscription = container.listen(
      syncProvider,
      (SyncState? previous, SyncState next) {
        if (next.status == SyncStatus.offline &&
            pushes == 1 &&
            !observedTimeout.isCompleted) {
          observedTimeout.complete();
        }
      },
    );
    container.read(_network.notifier).state = true;
    await observedTimeout.future.timeout(const Duration(seconds: 20));
    subscription.close();
    await Future<void>.delayed(Duration.zero);
    expect(await outbox.pendingCount(), 2,
        reason: 'the first reply was lost after commit');
    expect(serverStatuses.first, <String>['applied', 'applied']);
    await sync.sync();
    expect((await outbox.pending()).single.entity, 'water_log');
    expect(serverStatuses[1], <String>['duplicate', 'duplicate']);
    await sync.retryFailed();
    expect(await outbox.pendingCount(), 0);
    expect(await outbox.failedCount(), 0);

    final ApiClient client = container.read(apiClientProvider);
    final Map<String, dynamic> replay = await client.post<Map<String, dynamic>>(
      '/api/v1/sync/push',
      data: originalPush,
    );
    expect(replay['duplicates'], 2);
    final WorkoutSession saved = await container
        .read(workoutRepositoryProvider)
        .sessionDetail(started.id!);
    expect(saved.completedSetCount, 2);
    final SessionExercise savedMovement = saved.exercises.firstWhere(
      (SessionExercise item) => item.exercise.id == movement.exercise.id,
    );
    expect(savedMovement.sets[0].weightKg, 47.5);
    expect(savedMovement.sets[0].reps, 7);
    expect(savedMovement.sets[1].weightKg, 45);
    expect(savedMovement.sets[1].reps, 6);
    expect(saved.totalVolumeKg, 602.5);
    final PagedResult<WorkoutSession> history =
        await container.read(workoutRepositoryProvider).history();
    expect(history.items.single.id, saved.id);
    final List<dynamic> trained =
        await client.get<List<dynamic>>('/api/v1/progress/exercises');
    expect(
        trained
            .any((dynamic exercise) => exercise['id'] == movement.exercise.id),
        isTrue);
    final Map<String, dynamic> progress =
        await client.get<Map<String, dynamic>>(
      '/api/v1/progress/exercises/${movement.exercise.id}',
    );
    expect(progress['points'], isNotEmpty);
  }, skip: live ? null : 'requires an isolated live FitTrack API');
}
