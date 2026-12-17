import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/demo/demo_mode.dart';
import '../../../core/network/api_exception.dart';
import '../../../core/providers.dart';
import '../../../core/storage/secure_storage.dart';
import '../data/auth_repository.dart';
import '../domain/auth_models.dart';

final Provider<AuthRepository> authRepositoryProvider =
    Provider<AuthRepository>((Ref ref) {
  return AuthRepository(
    ref.watch(apiClientProvider),
    ref.watch(secureStorageProvider),
  );
});

/// Where the app is in the sign-in lifecycle.
enum AuthStatus { unknown, unauthenticated, needsOnboarding, authenticated }

@immutable
class AuthState {
  const AuthState({
    this.status = AuthStatus.unknown,
    this.user,
    this.isBusy = false,
    this.errorMessage,
  });

  final AuthStatus status;
  final AuthUser? user;
  final bool isBusy;
  final String? errorMessage;

  bool get isSignedIn =>
      status == AuthStatus.authenticated ||
      status == AuthStatus.needsOnboarding;

  AuthState copyWith({
    AuthStatus? status,
    AuthUser? user,
    bool? isBusy,
    String? errorMessage,
    bool clearError = false,
    bool clearUser = false,
  }) =>
      AuthState(
        status: status ?? this.status,
        user: clearUser ? null : (user ?? this.user),
        isBusy: isBusy ?? this.isBusy,
        errorMessage: clearError ? null : (errorMessage ?? this.errorMessage),
      );
}

class AuthController extends StateNotifier<AuthState> {
  AuthController(this._ref) : super(const AuthState()) {
    _restoring = _restore();
  }

  final Ref _ref;
  late final Future<void> _restoring;

  Future<void> get restored => _restoring;

  AuthRepository get _repository => _ref.read(authRepositoryProvider);

  /// Resolve the startup state from whatever is stored on the device.
  ///
  /// A stored session with no connectivity still signs the user in: the app is
  /// offline-first, and the token is validated on the first successful call.
  Future<void> _restore() async {
    final SecureStorage storage = _ref.read(secureStorageProvider);
    final bool hasSession = await storage.hasSession;
    final bool isDemo = _ref.read(isDemoProvider);
    final String? token = hasSession ? await storage.readAccessToken() : null;
    final String? account = SecureStorage.accountId(token);
    await _ref.read(appDatabaseProvider).claimLegacyData(
          isDemo && token == 'demo-access-token' ? 'demo' : account,
        );
    if (!hasSession || (!isDemo && account == null)) {
      _signedOut();
      return;
    }
    _ref.read(localAccountProvider.notifier).state = isDemo ? 'demo' : account;

    try {
      final AuthUser user = await _repository.currentUser();
      if (mounted) _signedIn(user);
    } on ApiException catch (error) {
      if (error.isUnauthorized || error.isForbidden) {
        await storage.clear();
        if (mounted) _signedOut();
        return;
      }
      // A connection failure keeps the same account's local work available.
      if (mounted) state = const AuthState(status: AuthStatus.authenticated);
    }
  }

  Future<bool> signIn({required String email, required String password}) async {
    await _restoring;
    state = state.copyWith(isBusy: true, clearError: true);
    try {
      final AuthSession session =
          await _repository.login(email: email, password: password);
      _signedIn(session.user);
      return true;
    } on ApiException catch (error) {
      state = state.copyWith(isBusy: false, errorMessage: error.message);
      return false;
    }
  }

  Future<bool> register({
    required String email,
    required String password,
    required String fullName,
    String locale = 'en',
  }) async {
    await _restoring;
    state = state.copyWith(isBusy: true, clearError: true);
    try {
      final AuthSession session = await _repository.register(
        email: email,
        password: password,
        fullName: fullName,
        locale: locale,
      );
      _signedIn(session.user);
      return true;
    } on ApiException catch (error) {
      state = state.copyWith(isBusy: false, errorMessage: error.message);
      return false;
    }
  }

  Future<bool> completeOnboarding(OnboardingDraft draft) async {
    state = state.copyWith(isBusy: true, clearError: true);
    try {
      final AuthUser user = await _repository.completeOnboarding(draft);
      state = AuthState(status: AuthStatus.authenticated, user: user);
      return true;
    } on ApiException catch (error) {
      state = state.copyWith(isBusy: false, errorMessage: error.message);
      return false;
    }
  }

  Future<void> refreshUser() async {
    try {
      final AuthUser user = await _repository.currentUser();
      state = state.copyWith(status: _statusFor(user), user: user);
    } on ApiException {
      // Keep the cached user; a refresh failure is not a sign-out.
    }
  }

  Future<void> signOut() async {
    state = state.copyWith(isBusy: true);
    try {
      await _repository.logout();
    } on ApiException {
      // Tokens are cleared locally even when the server is unreachable.
    } finally {
      _signedOut();
    }
  }

  Future<bool> deleteAccount({String? password}) async {
    state = state.copyWith(isBusy: true, clearError: true);
    final String owner = _ref.read(localOwnerProvider);
    try {
      await _repository.deleteAccount(password: password);
      await _ref.read(appDatabaseProvider).clear(owner: owner);
      _signedOut();
      return true;
    } on ApiException catch (error) {
      state = state.copyWith(isBusy: false, errorMessage: error.message);
      return false;
    }
  }

  /// Called by the API client after definitive rejection of the refresh token.
  void handleSessionExpired() => _signedOut();

  void _signedOut() {
    state = const AuthState(status: AuthStatus.unauthenticated);
    _ref.read(localAccountProvider.notifier).state = null;
  }

  void _signedIn(AuthUser user) {
    _ref.read(localAccountProvider.notifier).state =
        _ref.read(isDemoProvider) ? 'demo' : user.id;
    state = AuthState(status: _statusFor(user), user: user);
  }

  void clearError() => state = state.copyWith(clearError: true);

  AuthStatus _statusFor(AuthUser user) => user.onboardingCompleted
      ? AuthStatus.authenticated
      : AuthStatus.needsOnboarding;
}

final StateNotifierProvider<AuthController, AuthState> authControllerProvider =
    StateNotifierProvider<AuthController, AuthState>(
  (Ref ref) => AuthController(ref),
);

/// The signed-in user, or `null`.
final Provider<AuthUser?> currentUserProvider = Provider<AuthUser?>(
  (Ref ref) => ref.watch(authControllerProvider).user,
);

final Provider<FitnessProfile?> currentProfileProvider =
    Provider<FitnessProfile?>(
  (Ref ref) => ref.watch(currentUserProvider)?.profile,
);
