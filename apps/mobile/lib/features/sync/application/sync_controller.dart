import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/database/cache_dao.dart';
import '../../../core/database/outbox_dao.dart';
import '../../../core/demo/demo_mode.dart';
import '../../../core/network/api_client.dart';
import '../../../core/network/api_exception.dart';
import '../../../core/providers.dart';
import '../../auth/application/auth_controller.dart';

/// What the sync indicator is showing.
///
/// [disabled] is demo mode: there is no server to reach, so the app says so
/// rather than showing a reassuring "up to date".
enum SyncStatus { idle, syncing, offline, failed, disabled }

@immutable
class SyncState {
  const SyncState({
    this.status = SyncStatus.idle,
    this.pendingCount = 0,
    this.failedCount = 0,
    this.lastSyncedAt,
    this.lastError,
  });

  final SyncStatus status;
  final int pendingCount;
  final int failedCount;
  final DateTime? lastSyncedAt;
  final String? lastError;

  bool get hasPendingWork => pendingCount > 0 || failedCount > 0;

  SyncState copyWith({
    SyncStatus? status,
    int? pendingCount,
    int? failedCount,
    DateTime? lastSyncedAt,
    String? lastError,
    bool clearError = false,
  }) =>
      SyncState(
        status: status ?? this.status,
        pendingCount: pendingCount ?? this.pendingCount,
        failedCount: failedCount ?? this.failedCount,
        lastSyncedAt: lastSyncedAt ?? this.lastSyncedAt,
        lastError: clearError ? null : (lastError ?? this.lastError),
      );
}

/// Drains the offline outbox.
///
/// Runs when connectivity returns, when the app resumes, and on demand. Each
/// operation carries the `client_uuid` the server uses as an idempotency key,
/// so replaying a batch after a half-failed push is safe by construction.
class SyncController extends StateNotifier<SyncState> {
  SyncController(this._ref, this._outbox, this._client, this._cache)
      : super(const SyncState()) {
    unawaited(refreshCounts());
    _ref.listen<bool>(isOnlineProvider, (bool? previous, bool online) {
      if (online && previous == false) {
        unawaited(sync());
      } else if (!online) {
        state = state.copyWith(status: SyncStatus.offline);
      }
    });
  }

  final Ref _ref;
  final OutboxDao _outbox;
  final ApiClient _client;
  final CacheDao _cache;
  Future<void>? _syncing;

  static const int batchSize = 50;

  Future<void> refreshCounts() async {
    final int pending = await _outbox.pendingCount();
    final int failed = await _outbox.failedCount();
    if (mounted)
      state = state.copyWith(pendingCount: pending, failedCount: failed);
  }

  Future<void> sync() => _syncing ??= _drain().whenComplete(() {
        _syncing = null;
      });

  Future<void> _drain() async {
    if (_ref.read(isDemoProvider)) {
      state = state.copyWith(status: SyncStatus.disabled, clearError: true);
      return;
    }
    if (!_ref.read(authControllerProvider).isSignedIn ||
        _ref.read(localAccountProvider) == null) return;
    if (!_ref.read(isOnlineProvider)) {
      state = state.copyWith(status: SyncStatus.offline);
      await refreshCounts();
      return;
    }

    int afterId = 0;
    try {
      while (mounted) {
        if (!_ref.read(isOnlineProvider)) {
          state = state.copyWith(status: SyncStatus.offline);
          return;
        }
        final List<OutboxEntry> pending =
            await _outbox.pending(limit: batchSize, afterId: afterId);
        if (!mounted || pending.isEmpty) break;

        state = state.copyWith(status: SyncStatus.syncing, clearError: true);
        final Map<String, dynamic> body =
            await _client.post<Map<String, dynamic>>(
          '/api/v1/sync/push',
          data: <String, dynamic>{
            'operations': pending
                .map((OutboxEntry entry) => entry.toSyncOperation())
                .toList(),
          },
        );
        final List<OutboxEntry> acknowledged =
            await _outbox.applyResults(pending, body['results']);
        if (!mounted) return;
        if (acknowledged.isNotEmpty) {
          state = state.copyWith(lastSyncedAt: DateTime.now());
        }
        if (acknowledged
            .any((OutboxEntry entry) => entry.entity == 'workout_session')) {
          await _cache.delete(CacheDao.workoutHistoryKey);
          await _cache.delete(CacheDao.dashboardKey);
          await _cache.delete(CacheDao.recordsKey);
          if (!mounted) return;
          _ref.read(workoutSyncRevisionProvider.notifier).state++;
        }
        // Each entry gets at most one attempt per pass. A partial response
        // leaves its missing entries queued without blocking later batches.
        afterId = pending.last.id;
      }

      await refreshCounts();
      if (mounted) {
        state = state.copyWith(
          status: state.hasPendingWork ? SyncStatus.failed : SyncStatus.idle,
          clearError: true,
        );
      }
    } on ApiException catch (error) {
      await refreshCounts();
      if (mounted) {
        state = state.copyWith(
          status: error.isConnectivity ? SyncStatus.offline : SyncStatus.failed,
          lastError: error.message,
        );
      }
    }
  }

  /// Re-queue everything that was parked after repeated failures.
  Future<void> retryFailed() async {
    await _syncing;
    if (!mounted) return;
    await _outbox.retryFailed();
    await refreshCounts();
    if (mounted) await sync();
  }
}

final StateNotifierProvider<SyncController, SyncState> syncProvider =
    StateNotifierProvider<SyncController, SyncState>(
  (Ref ref) => SyncController(
    ref,
    ref.watch(outboxDaoProvider),
    ref.watch(apiClientProvider),
    ref.watch(cacheDaoProvider),
  ),
);
