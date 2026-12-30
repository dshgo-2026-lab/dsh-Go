import 'dart:async';

import 'package:dsh_client/dsh_client.dart' show DshClient, SessionSummary;
import 'package:flutter_riverpod/flutter_riverpod.dart';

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
    final connection = ref.watch(remoteConnectionProvider(recent)).value;
    if (connection != null && connection.hasDsh) prefetcher.prefetch(recent, connection.client);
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

  /// The connection tried last for a host. A new client (reconnect or replaced
  /// connection) prefetches again; the same client is not retried in a loop.
  final _lastClient = <HostRef, DshClient>{};
  bool _disposed = false;

  void prefetch(HostRef host, DshClient client) {
    if (_disposed || host.isLocal) return;
    if (identical(_lastClient[host], client)) return;
    _lastClient[host] = client;
    final store = _ref.read(sessionsHostStoreProvider);
    final token = store.beginPrefetch(host);
    unawaited(_run(host, client, token));
  }

  Future<void> _run(HostRef host, DshClient client, SessionsAttempt token) async {
    final store = _ref.read(sessionsHostStoreProvider);
    try {
      final rows = await client.listSessions();
      if (_disposed) return;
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
      if (_disposed) return;
      // Keeps any earlier snapshot; the failure is exposed through status.
      store.finishPrefetch(token, error: error);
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
      _ref.read(sessionsHostStoreProvider).clearWhere((host) => host.kind == HostKind.relay);
      _lastClient.removeWhere((host, _) => host.kind == HostKind.relay);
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
    _ref.read(sessionsHostStoreProvider).clearWhere((host) => host.kind == HostKind.local);
    _lastClient.remove(HostRef.local);
    _invalidateSessionsProjection();
    // The local list is account-scoped; drop what is on screen too.
    _ref.invalidate(sessionsProvider);
  }

  void _forget(HostRef host) {
    _ref.read(sessionsHostStoreProvider).clearHost(host);
    _lastClient.remove(host);
    _invalidateSessionsProjection();
  }

  void _invalidateSessionsProjection() {
    _ref.read(readListCacheProvider).invalidateKindEverywhere(ReadListKind.sessions);
  }

  void dispose() {
    _disposed = true;
    _lastClient.clear();
  }
}
