import 'dart:async';

import 'package:meta/meta.dart';

/// An Exception that should be thrown in [FreshMixin.performTokenRefresh] if
/// the refresh fails and should result in a force-logout.
class RevokeTokenException implements Exception {}

/// Enum representing the current authentication status of the application.
enum AuthenticationStatus {
  /// The status before the true [AuthenticationStatus] has been determined.
  initial,

  /// The status when the application is not authenticated.
  unauthenticated,

  /// The status when the application is authenticated.
  authenticated
}

/// An interface which must be implemented to
/// read, write, and delete the `Token`.
abstract class TokenStorage<T> {
  /// Returns the stored token asynchronously.
  Future<T?> read();

  /// Saves the provided [token] asynchronously.
  Future<void> write(T token);

  /// Deletes the stored token asynchronously.
  Future<void> delete();
}

/// Function responsible for building the token header(s) give a [token].
typedef TokenHeaderBuilder<T> = Map<String, String> Function(
  T token,
);

/// A [TokenStorage] implementation that keeps the token in memory.
class InMemoryTokenStorage<T> implements TokenStorage<T> {
  T? _token;

  @override
  Future<void> delete() async {
    _token = null;
  }

  @override
  Future<T?> read() async {
    return _token;
  }

  @override
  Future<void> write(T token) async {
    _token = token;
  }
}

/// {@template fresh_mixin}
/// A mixin which handles core token refresh functionality.
/// {@endtemplate}
mixin FreshMixin<T> {
  AuthenticationStatus _authenticationStatus = AuthenticationStatus.initial;

  late TokenStorage<T> _tokenStorage;

  T? _token;

  /// In-flight refresh future for single-flight coordination.
  /// When a refresh is in progress, this holds the future that all
  /// concurrent refresh requests will await.
  Future<T>? _refreshFuture;

  int _tokenSession = 0;

  /// Identifies the session the current token belongs to.
  ///
  /// The value changes whenever the token is replaced through [setToken],
  /// [clearToken] or [revokeToken], and stays the same when the token is
  /// refreshed. Work that started under one value must not continue with
  /// the token of another.
  @protected
  int get tokenSession => _tokenSession;

  final StreamController<AuthenticationStatus> _controller =
      StreamController<AuthenticationStatus>.broadcast()
        ..add(AuthenticationStatus.initial);

  /// Setter for the [TokenStorage] instance.
  set tokenStorage(TokenStorage<T> tokenStorage) {
    _tokenStorage = tokenStorage;
    tokenStorage.read().then((token) {
      // Only apply the initial read if no explicit setToken/clearToken/
      // revokeToken has moved the status past initial.
      if (_authenticationStatus == AuthenticationStatus.initial) {
        _updateStatus(token);
      }
    });
  }

  /// Returns the current token.
  ///
  /// If the authentication status has already been determined, the token is
  /// returned synchronously (no microtask gap). Otherwise, waits for the
  /// initial storage read to complete.
  Future<T?> get token => Future.sync(() {
        if (_authenticationStatus != AuthenticationStatus.initial) {
          return _token;
        }
        return authenticationStatus
            .firstWhere((status) => status != AuthenticationStatus.initial)
            .then((_) => _token);
      });

  /// Returns a [Stream<AuthenticationStatus>] which can be used to get notified
  /// of changes to the authentication state based on the presence/absence of a token.
  ///
  /// Status changes are emitted eagerly, before the token is persisted to
  /// [TokenStorage]. This means listeners are notified immediately when
  /// [setToken], [clearToken], or [revokeToken] is called, even if the
  /// storage write has not yet completed.
  Stream<AuthenticationStatus> get authenticationStatus async* {
    yield _authenticationStatus;
    yield* _controller.stream;
  }

  /// Sets the internal [token] to the provided [token]
  /// and updates the [AuthenticationStatus] accordingly.
  ///
  /// The in-memory token and authentication status are updated immediately
  /// so that concurrent access via the [token] getter returns the latest value.
  ///
  /// If the provided token is null, the [AuthenticationStatus] will be updated
  /// to `unauthenticated` and the token will be removed from storage, otherwise
  /// it will be updated to `authenticated` and save to storage.
  ///
  /// A refresh that is still in flight belongs to the previous session and
  /// will not overwrite or clear [token] when it completes.
  Future<void> setToken(T? token) async {
    if (token == null) return clearToken();
    _startSession();
    await _write(token);
  }

  /// Delete the stored [token]. and emit the
  /// `AuthenticationStatus.unauthenticated` if authenticationStatus
  /// not is `AuthenticationStatus.unauthenticated`
  /// This method should be called when the token is no longer valid.
  Future<void> revokeToken() async {
    _startSession();
    _token = null;
    if (_authenticationStatus != AuthenticationStatus.unauthenticated) {
      _authenticationStatus = AuthenticationStatus.unauthenticated;
      if (!_controller.isClosed) _controller.add(_authenticationStatus);
    }
    await _tokenStorage.delete();
  }

  /// Clears token storage and updates the [AuthenticationStatus]
  /// to [AuthenticationStatus.unauthenticated].
  ///
  /// The in-memory token and authentication status are updated immediately
  /// so that concurrent access via the [token] getter returns null.
  ///
  /// A refresh that is still in flight belongs to the previous session and
  /// will not restore a token when it completes.
  Future<void> clearToken() async {
    _startSession();
    await _clear();
  }

  void _startSession() {
    _tokenSession++;
    _refreshFuture = null;
  }

  Future<void> _write(T token) async {
    _updateStatus(token);
    await _tokenStorage.write(token);
  }

  Future<void> _clear() async {
    _updateStatus(null);
    await _tokenStorage.delete();
  }

  /// Closes Fresh StreamController.
  ///
  /// [setToken] and [clearToken] must not be called after this method.
  ///
  /// Calling this method more than once is allowed, but does nothing.
  Future<void> close() => _controller.close();

  /// Performs the token refresh operation.
  ///
  /// Implementers should provide only the raw token refresh mechanism.
  /// Refresh coordination and token lifecycle are handled by [refreshToken].
  @visibleForOverriding
  Future<T> performTokenRefresh(T? token);

  /// Performs a coordinated token refresh.
  ///
  /// If a refresh is already in progress, this will return the same future
  /// that the in-flight refresh will complete with. This ensures that
  /// concurrent refresh requests result in only one actual refresh operation.
  ///
  /// Additionally, if the token has already been refreshed by a previous
  /// request (detected by comparing with [tokenUsedForRequest]), this will
  /// return the current token without triggering a new refresh.
  ///
  /// The [tokenUsedForRequest] parameter should be the token value that was
  /// used when the request that triggered this refresh was made. This allows
  /// detection of cases where another request has already refreshed the token.
  ///
  /// If the refresh succeeds, the new token is automatically saved and
  /// returned.
  ///
  /// If the refresh fails:
  /// - If a [RevokeTokenException] is thrown, the token is cleared
  ///   and the exception is rethrown.
  /// - For any other exception, the exception is rethrown without
  ///   clearing the token.
  ///
  /// If [setToken], [clearToken] or [revokeToken] is called while the
  /// refresh is in flight, its outcome belongs to the previous session: the
  /// refreshed token is returned without being saved, and a
  /// [RevokeTokenException] is rethrown without clearing the new token.
  ///
  /// In all cases (success or failure), the in-flight refresh state is
  /// cleared in a `finally` block, ensuring no deadlocks.
  Future<T> refreshToken({
    T? tokenUsedForRequest,
  }) async {
    // Check if we already have a different token than what was used for the
    // request. This means another request already refreshed the token.
    if (_token != tokenUsedForRequest) {
      // Token has already been refreshed, return the current token
      if (_token != null) {
        return _token as T;
      }
    }

    // If a refresh is already in progress, await it
    final existingFuture = _refreshFuture;
    if (existingFuture != null) {
      return existingFuture;
    }

    // Start a new refresh - create and store the future immediately
    // before any await to prevent race conditions
    final future = _doRefresh();
    _refreshFuture = future;
    return future;
  }

  Future<T> _doRefresh() async {
    final session = _tokenSession;
    try {
      // `Future.sync` also delays synchronous errors. Otherwise `finally` would
      // run before `refreshToken` has stored the in-flight future.
      final refreshedToken =
          await Future.sync(() => performTokenRefresh(_token));
      if (session == _tokenSession) await _write(refreshedToken);
      return refreshedToken;
    } on RevokeTokenException {
      if (session == _tokenSession) await _clear();
      rethrow;
    } finally {
      if (session == _tokenSession) _refreshFuture = null;
    }
  }

  /// Update the internal [token] and updates the
  /// [AuthenticationStatus] accordingly.
  ///
  /// If the provided token is null, the [AuthenticationStatus] will
  /// be updated to `AuthenticationStatus.unauthenticated` otherwise it
  /// will be updated to `AuthenticationStatus.authenticated`.
  void _updateStatus(T? token) {
    _authenticationStatus = token != null
        ? AuthenticationStatus.authenticated
        : AuthenticationStatus.unauthenticated;
    _token = token;
    if (!_controller.isClosed) _controller.add(_authenticationStatus);
  }
}
