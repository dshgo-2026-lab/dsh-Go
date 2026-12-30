import 'dart:async';

import 'package:dsh_client/dsh_client.dart' show DshClient, SessionSummary;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../remote/link_status.dart' show Backoff;
import 'account_state.dart';
import 'computers_state.dart';
import 'connection_state.dart';
import 'hosts_state.dart';
import 'read_list_cache.dart';
import 'sessions_state.dart';

/// App-lifetime sessions warm-up, independent of which screen is visible.
///
/// * The active host, when it is remote, keeps [sessionsProvider] alive from
///   launch instead of waiting for the sessions drawer to watch it.
/// * The most recently configured remote host is prefetched in the background
///   through the connection the resident tender already maintains. Its list is
///   stored in [sessionsHostStoreProvider], so switching to it (or returning to
///   a previously visited host) shows rows at once and refreshes behind them.
///
/// Logout, account switches and host removals drop the corresponding entries
/// and display projections; refreshes that fail never remove an entry.
final sessionsPrefetchProvider = Provider<void>((ref) {
  final prefetcher = ref.watch(_sessionsPrefetcherProvider);
  final active = ref.watch(activeHostProvider);
  final recent = ref.watch(recentRemoteHostProvider);

  if (!active.isLocal) {
    // Listening (not watching the value) initializes the resident controller
    // without rebuilding this provider on every list change.
    ref.listen(sessionsProvider, (_, _) {});
  }
  if (recent != null && !recent.isLocal && recent != active) {
    final state = ref.watch(remoteConnectionProvider(recent));
    final connection = state.value;
    // Only a ready connection may prefetch. A retry in progress keeps the
    // previous value in Riverpod, but that client is not necessarily usable;
    // the next ready state calls prefetch again.
    if (!state.isLoading && !state.hasError && connection != null && connection.hasDsh) {
      prefetcher.prefetch(recent, connection.client);
    }
  }
});

final _sessionsPrefetcherProvider = Provider<SessionsPrefetcher>((ref) {
  final prefetcher = SessionsPrefetcher(ref);
  ref.onDispose(prefetcher.dispose);
  ref.listen<AsyncValue<RelayAccountState>>(relayAccountProvider, (previous, next) {
    prefetcher.onRelayAccount(previous?.value, next.value);
  });
  ref.listen<HostsState>(hostsProvider, (previous, next) => prefetcher.onSshHosts(previous, next));
  ref.listen<ComputersState>(computersProvider, (previous, next) => prefetcher.onComputers(previous, next));
  ref.listen<AccountState>(accountProvider, (previous, next) => prefetcher.onLocalAccount(previous, next));
  return prefetcher;
});

class SessionsPrefetcher {
  SessionsPrefetcher(this._ref);

  final Ref _ref;

  /// Background attempts per host. An entry lives for one client until it
  /// succeeds or is superseded; timers live on the entry so every drop path
  /// (account switch, host removal, dispose) cancels them with it.
  final _attempts = <HostRef, _PrefetchAttempt>{};
  bool _disposed = false;

  void prefetch(HostRef host, DshClient client) {
    if (_disposed || host.isLocal) return;
    final current = _attempts[host];
    if (current != null && identical(current.client, client)) {
      // One request at a time, and only one backoff timer per client. A ready
      // connection event after a retry was dropped for not being ready starts
      // the next attempt immediately.
      if (current.inFlight || current.succeeded || current.retryTimer != null) return;
      _start(host, current);
      return;
    }
    // A new client (reconnect or replaced connection) replaces the state; the
    // old in-flight request can no longer touch this entry or the store.
    current?.dispose();
    final attempt = _PrefetchAttempt(client);
    _attempts[host] = attempt;
    _start(host, attempt);
  }

  void _start(HostRef host, _PrefetchAttempt attempt) {
    if (_disposed || !identical(_attempts[host], attempt)) return;
    attempt.retryTimer?.cancel();
    attempt.retryTimer = null;
    attempt.inFlight = true;
    final store = _ref.read(sessionsHostStoreProvider);
    final token = store.beginPrefetch(host);
    unawaited(_run(host, attempt, token));
  }

  Future<void> _run(HostRef host, _PrefetchAttempt attempt, SessionsAttempt token) async {
    final store = _ref.read(sessionsHostStoreProvider);
    try {
      final rows = await attempt.client.listSessions();
      if (_disposed || !identical(_attempts[host], attempt)) return;
      attempt.inFlight = false;
      attempt.succeeded = true;
      // A full `session/list`; the archive projection arrives with the
      // workspace stream once this host becomes active.
      store.finishPrefetch(
        token,
        snapshot: SessionListSnapshot(
          rows: List<SessionSummary>.unmodifiable(rows),
          updatedAt: DateTime.now(),
        ),
      );
    } catch (error) {
      if (_disposed || !identical(_attempts[host], attempt)) return;
      attempt.inFlight = false;
      // Keeps any earlier snapshot; the failure is exposed through status.
      store.finishPrefetch(token, error: error);
      _scheduleRetry(host, attempt);
    }
  }

  void _scheduleRetry(HostRef host, _PrefetchAttempt attempt) {
    if (_disposed || !identical(_attempts[host], attempt)) return;
    if (attempt.retryTimer != null) return;
    final backoff = attempt.backoff ??= Backoff(
      initial: const Duration(seconds: 2),
      max: const Duration(seconds: 30),
      maxAttempts: null,
    );
    attempt.retryTimer = Timer(backoff.next(), () {
      attempt.retryTimer = null;
      if (_disposed || !identical(_attempts[host], attempt)) return;
      if (attempt.inFlight || attempt.succeeded) return;
      // Only keep trying for a host that is still the background-prefetch
      // target. Selecting it makes the active list responsible for refreshing;
      // if it becomes recent again, prefetch starts another attempt.
      if (!_stillRelevant(host)) return;
      final state = _ref.read(remoteConnectionProvider(host));
      final connection = state.value;
      if (state.isLoading || state.hasError || connection == null || !connection.hasDsh) {
        // Not ready: do not spin. The provider watches this connection, so the
        // next ready state calls prefetch again with the live client.
        return;
      }
      // A different client is handled by its own ready-state call, never by
      // sending this attempt's request through a connection that replaced it.
      if (!identical(connection.client, attempt.client)) return;
      _start(host, attempt);
    });
  }

  bool _stillRelevant(HostRef host) {
    if (_ref.read(recentRemoteHostProvider) != host) return false;
    if (_ref.read(activeHostProvider) == host) return false;
    switch (host.kind) {
      case HostKind.local:
        return false;
      case HostKind.ssh:
        return _ref.read(hostsProvider).sshById(host.id) != null;
      case HostKind.computer:
        return _ref.read(computersProvider).byId(host.id) != null;
      case HostKind.relay:
        final account = _ref.read(relayAccountProvider).value;
        return account != null && account.hostById(host.id) != null;
    }
  }

  void onRelayAccount(RelayAccountState? previous, RelayAccountState? next) {
    if (previous == null || next == null) return;
    final prevUser = previous.user;
    final nextUser = next.user;
    final switched =
        previous.server != next.server ||
        (prevUser == null) != (nextUser == null) ||
        (prevUser != null && nextUser != null && (prevUser.id != nextUser.id || prevUser.provider != nextUser.provider));
    if (switched) {
      // Sign-out, sign-in or a different account/server: no relay host's rows
      // may survive it.
      _dropWhere((host) => host.kind == HostKind.relay);
      _ref.read(sessionsHostStoreProvider).clearWhere((host) => host.kind == HostKind.relay);
      _invalidateSessionsProjection();
      // An active relay inventory belonged to the previous principal (or to
      // the signed-out session): rebuild it instead of showing it until the
      // next event.
      _ref.invalidate(sessionsProvider);
      return;
    }
    if (next.hostsFailed || nextUser == null) return;
    // A successful host list: drop relay hosts the account no longer has.
    final known = {for (final host in next.hosts) host.id};
    for (final host in previous.hosts) {
      if (!known.contains(host.id)) _forget(HostRef.relay(host.id));
    }
  }

  void onSshHosts(HostsState? previous, HostsState? next) {
    final before = previous;
    final after = next;
    if (before == null || after == null || !before.loaded || !after.loaded) return;
    final known = {for (final host in after.ssh) host.id};
    for (final host in before.ssh) {
      if (!known.contains(host.id)) _forget(HostRef.ssh(host.id));
    }
  }

  void onComputers(ComputersState? previous, ComputersState? next) {
    final before = previous;
    final after = next;
    if (before == null || after == null || !before.loaded || !after.loaded) return;
    final known = {for (final computer in after.computers) computer.id};
    for (final computer in before.computers) {
      if (!known.contains(computer.id)) _forget(HostRef.computer(computer.id));
    }
  }

  void onLocalAccount(AccountState? previous, AccountState? next) {
    if (previous == null || next == null) return;
    // The first snapshot after the engine connects resolves the account; it
    // is not a sign-out. Only a transition between known phases is a change.
    if (previous.phase == AccountPhase.unknown) return;
    if (previous.signedIn != next.signedIn) {
      _clearLocal();
      return;
    }
    if (!next.signedIn) return;
    final before = previous.profile?.id;
    final after = next.profile?.id;
    if (before != null && after != null && before != after) _clearLocal();
  }

  void _clearLocal() {
    _dropWhere((host) => host.kind == HostKind.local);
    _ref.read(sessionsHostStoreProvider).clearWhere((host) => host.kind == HostKind.local);
    _invalidateSessionsProjection();
    // The local list is account-scoped; drop what is on screen too.
    _ref.invalidate(sessionsProvider);
  }

  void _forget(HostRef host) {
    _attempts.remove(host)?.dispose();
    _ref.read(sessionsHostStoreProvider).clearHost(host);
    _invalidateSessionsProjection();
  }

  void _dropWhere(bool Function(HostRef host) test) {
    final dropped = [for (final host in _attempts.keys) if (test(host)) host];
    for (final host in dropped) {
      _attempts.remove(host)?.dispose();
    }
  }

  void _invalidateSessionsProjection() {
    _ref.read(readListCacheProvider).invalidateKindEverywhere(ReadListKind.sessions);
  }

  void dispose() {
    _disposed = true;
    for (final attempt in _attempts.values) {
      attempt.dispose();
    }
    _attempts.clear();
  }
}

class _PrefetchAttempt {
  _PrefetchAttempt(this.client);

  final DshClient client;
  bool inFlight = false;
  bool succeeded = false;
  Timer? retryTimer;
  Backoff? backoff;

  void dispose() {
    retryTimer?.cancel();
    retryTimer = null;
  }
}
