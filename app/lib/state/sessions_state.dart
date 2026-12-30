import 'dart:async';
import 'dart:collection';
import 'dart:convert';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter/widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../companion/companion_state.dart';
import '../runtime/runtime_state.dart';
import 'connection_state.dart';
import 'hosts_state.dart';
import '../runtime/local_paths.dart';
import 'read_list_cache.dart';
import 'read_list_identity.dart';
import 'reply_versions_state.dart';
import 'settings_state.dart';
import 'workspaces_state.dart';

/// Default working directory for sessions created on the phone.
String get localWorkspaceDir => LocalPaths.workspace;

class ArchiveCommitResult {
  const ArchiveCommitResult(this.archived, this.failed);
  final List<String> archived;
  final List<String> failed;
}

/// An archive waiting out its undo window: nothing reaches the Host before
/// the window ends. [undo] drops it; [commitNow] ends the window early.
class PendingSessionArchive {
  PendingSessionArchive(this.ids);
  final List<String> ids;
  final _window = Completer<void>();
  final _done = Completer<ArchiveCommitResult?>();
  Timer? _timer;
  bool _committing = false;
  bool _retired = false;
  bool _undone = false;

  /// Scheduling it ended an older waiting archive early.
  bool replacedPrevious = false;
  late bool Function() _owned;
  late bool Function() _cancel;
  late bool Function() _commitNow;
  late void Function() _release;
  bool get canUndo => !_window.isCompleted;
  bool get owned => !_retired && _owned();
  Future<void> get windowClosed => _window.future;

  /// The archive's outcome; null when nothing was archived because it was
  /// dropped before sending (撤销, a Host change, a reconnect).
  Future<ArchiveCommitResult?> get done => _done.future;

  /// Drops the plan if nothing has been sent yet.
  bool cancel() => _cancel();

  /// 撤销: [cancel], remembered as the user's choice.
  bool undo() {
    if (!canUndo || _committing) return false;
    _undone = true;
    if (_cancel()) return true;
    _undone = false;
    return false;
  }

  /// Archives now instead of when the window ends: the app is leaving the
  /// screen, or a newer undo notice takes this one's place.
  bool commitNow() => _commitNow();

  /// Dropped with 撤销.
  bool get undone => _undone;

  /// Archiving has started on the Host; it can no longer be taken back.
  bool get sent => _committing;
  void release() => _release();
  void _closeWindow() {
    _timer?.cancel();
    if (!_window.isCompleted) _window.complete();
  }
}

/// A title read through `session/projections` for a row `session/list`
/// served without one, as of the row's `updatedAt`.
typedef SessionTitleRead = ({DateTime updatedAt, String? title, bool? blank});

/// A title read that failed, as of the row's `updatedAt`: the [failures] in a
/// row, and when the row may be asked again.
typedef _TitleFailure = ({DateTime updatedAt, int failures, DateTime retryAt});

/// "Now" for the title reads' retries (tests move it).
final sessionTitleClockProvider = Provider<DateTime Function()>((ref) => DateTime.now);

/// Session list of the active host, newest first, refreshed on host events.
///
/// Titles: `session/list` serves a conversation the Host process isn't
/// holding (a cold one) with the title from its projection cache, which the
/// process reads once, when it starts (DSH 0.2.1-rc.4). A conversation
/// another DSH process on the same machine wrote since — the desktop app, the
/// TUI, a headless run, a second `dsh web`; on an SSH host the app's own
/// `dsh web` lives on between connections — comes with no title at all until
/// something opens it. Those rows get their title read
/// (`session/projections`, which doesn't open the conversation), a few at a
/// time, once per change of the row.
class SessionsController extends AsyncNotifier<List<SessionSummary>> {
  Timer? _debounce;
  final _archives = <PendingSessionArchive>{};
  final _archiveLeases = <PendingSessionArchive>{};
  final _deleting = <String>{};
  final _deleted = <String>{};
  static const archiveUndoWindow = Duration(seconds: 4);

  void _retireArchives() {
    for (final pending in _archiveLeases.toList()) {
      pending._retired = true;
      pending._closeWindow();
      if (!pending._done.isCompleted) pending._done.complete(null);
    }
    _archives.clear();
    _archiveLeases.clear();
  }

  int _archiveIntent = 0;
  int _archiveBatchDepth = 0;
  bool get _hasArchivePlans => _archives.isNotEmpty || _archiveLeases.isNotEmpty;

  /// While a list loads, it picks the waiting set up itself.
  void _showArchiveRows() {
    if (_archiveBatchDepth == 0 && ref.mounted && state.hasValue && !state.isLoading) state = AsyncData(_visible());
  }

  HostRef? _host;

  /// Bumped by every build and refresh: only the newest load may land.
  int _loadSeq = 0;
  int _appliedRefreshSeq = 0;
  List<SessionSummary> _all = const [];
  Set<String> _archived = const {};
  ReadListOrigin? _origin;
  Future<List<SessionSummary>>? _buildRead;

  /// Identity and in-memory host-cache bookkeeping for this controller.
  ReadListIdentity? _identity;
  ReadListIdentity? _snapshotIdentity;
  int _hostGeneration = 0;
  bool _archivedKnown = false;
  bool _hasSnapshot = false;

  /// The rows on screen came from [SessionsHostStore] and this connection has
  /// not confirmed them yet; they are shown read-only as a preview.
  bool _servingCached = false;

  /// When the active host's inventory was last confirmed by a full list.
  DateTime? _confirmedAt;

  /// A refresh asked for while the build's list was being read: it reads
  /// once more after that one ([refresh]).
  Future<void>? _afterBuild;

  /// A host event in the debounce window changed a conversation.
  bool _debouncedChange = false;

  /// Titles read for rows served without one, by session id (this host).
  final Map<String, SessionTitleRead> _titles = {};

  /// The title reads of the live connection ([_readTitles]): one queue that
  /// every list refills, read [titleReadsAtOnce] at a time across all of them.
  _TitleReads? _titleReads;

  /// Title reads still out, by client, whichever queue started them. A queue
  /// retired by the mux reconnecting doesn't end its reads: they are HTTP
  /// calls the client keeps (an SSH host's tunnel back on the same port and
  /// token keeps its client), each still folding a log on the Host. The next
  /// queue on that client counts them against its [titleReadsAtOnce] until
  /// they come back.
  final Map<DshClient, int> _titleCallsOut = Map.identity();

  /// Rows whose title read failed (the Host or a proxy erring just then), by
  /// session id. Only a read that came back is kept as the row's
  /// ([_titles]): a failed one is asked again by the next list, and failing
  /// again waits [titleRetryAfter], twice that the next time, up to
  /// [titleRetryMax]. A row that changed is asked at once.
  final Map<String, _TitleFailure> _titleFailures = {};

  /// The client that can't read titles this way (an older Host, the relay).
  Object? _titlesUnsupported;
  Timer? _titlesLanded;

  /// Rows read per list: the newest first, the rest on later lists.
  static const titleReadsPerList = 40;

  /// Reads at a time: each one folds a whole conversation log on the Host.
  static const titleReadsAtOnce = 2;

  static const titleRetryAfter = Duration(seconds: 15);
  static const titleRetryMax = Duration(minutes: 10);

  @override
  FutureOr<List<SessionSummary>> build() {
    final r = ref;
    _listsOut = 0;
    _retireArchives();
    ref.listen(activeHostProvider, (previous, next) {
      if (previous != next && _hasArchivePlans) {
        _retireArchives();
        _showArchiveRows();
      }
    });
    ref.onDispose(_retireArchives);
    // Which conversation is the companion's is read from preferences after
    // launch: hide it from the drawer as soon as that's known.
    ref.listen(companionSessionFilterProvider, (_, _) {
      if (state.hasValue && !state.isLoading) state = AsyncData(_visible());
    });
    final seq = ++_loadSeq;
    final host = ref.watch(activeHostProvider);
    final store = r.read(sessionsHostStoreProvider);
    final hostChanged = host != _host;
    _hostGeneration = store.generationOf(host);
    if (hostChanged) {
      // Rows of the previous host never mix into this one's. What that host
      // last showed is already in [SessionsHostStore], to be restored at once
      // when the user returns to it.
      _host = host;
      _all = const [];
      _deleted.clear();
      _deleting.clear();
      _archived = const {};
      _archivedKnown = false;
      _origin = null;
      _identity = null;
      _snapshotIdentity = null;
      _titles.clear();
      _titleFailures.clear();
      _titlesUnsupported = null;
      _hasSnapshot = false;
      _servingCached = false;
      _confirmedAt = null;
      _retireTitleReads();
    }
    // Events an earlier build's debounce had gathered land nowhere.
    _debouncedChange = false;
    final conn = ref.watch(readListLiveConnectionProvider);
    // Title reads of a connection that went land nowhere, and what it had
    // queued isn't read; a rebuild on the same connection carries them on.
    if (conn == null || !conn.hasDsh || !identical(_titleReads?.client, conn.client)) _retireTitleReads();
    _titleReads?.ref = r;

    // Watched even while the connection is away, so another principal's rows
    // can never be served under this identity.
    final identity = r.watch(readListIdentityProvider);
    if (_identity != identity) {
      // Another principal's snapshot must never be shown under this identity.
      final staleSnapshot =
          _hasSnapshot && _snapshotIdentity != null && identity != null && _snapshotIdentity != identity;
      if ((_origin != null && _origin!.identity != identity) || staleSnapshot) {
        _all = const [];
        _archived = const {};
        _archivedKnown = false;
        _origin = null;
        _snapshotIdentity = null;
        _hasSnapshot = false;
        _servingCached = false;
        _confirmedAt = null;
        _deleted.clear();
        _titles.clear();
        _titleFailures.clear();
        _titlesUnsupported = null;
        _retireTitleReads();
      }
      _identity = identity;
    }

    if (!_hasSnapshot) {
      // Fresh mount, a host switch, or rows just dropped for another identity:
      // restore this host's last successful inventory. It stays display-only
      // (a preview origin) until a list for this host and identity confirms it.
      final entry = store.read(host);
      if (entry != null) {
        if (entry.identity == null || identity == null || entry.identity == identity) {
          _restoreFrom(entry);
        } else {
          // Saved under another principal: never show it here, and drop it.
          store.clearHost(host);
          _hostGeneration = store.generationOf(host);
        }
      }
    }

    if (conn == null || !conn.hasDsh) {
      store.noteServing(host, offline: true, fromCache: _servingCached);
      if (!_hasSnapshot) {
        _buildRead = null;
        store.cancelActive(host);
        return Future<List<SessionSummary>>.value(
          r.read(readListCacheProvider).stamp(<SessionSummary>[], null, Object()),
        );
      }
      // Keep showing this host's last inventory while the connection is away.
      // The pending refresh makes the drawer treat it as read-only; a live-list
      // origin keeps its confirmed provenance so existing validation still
      // falls back to [ReadListCache] for workspace/registry checks.
      _buildRead = null;
      store.cancelActive(host);
      r.read(readListCacheProvider).beginRefresh(ReadListKind.sessions, identity);
      return _visible();
    }

    // A live connection: tag restored rows as a preview bound to this client
    // so the drawer can show them read-only while a list confirms them.
    final cache = r.read(readListCacheProvider);
    if (_hasSnapshot && (_servingCached || _origin == null)) {
      cache.preview(_all, identity, conn.client);
      _origin = cache.origin(_all);
      _servingCached = true;
    }
    store.noteServing(host, offline: false, fromCache: _servingCached);

    // Only a waiting or sending archive has anything to retire; otherwise a
    // mux state change must not republish the list mid-load.
    final muxChanges = conn.client.mux.states.listen((_) {
      if (!_hasArchivePlans) return;
      _retireArchives();
      _showArchiveRows();
    });
    ref.onDispose(() => unawaited(muxChanges.cancel()));
    final sub = conn.client.hostEvents.listen((event) {
      if (event is SessionAddedEvent ||
          event is SessionRemovedEvent ||
          event is SessionStatusEvent ||
          event is HostReadyEvent) {
        if (_applyInPlace(event)) return;
        // Ready alone changes no conversation: it doesn't read the list a
        // second time behind the one a (re)connection is reading.
        final readyAt = event is HostReadyEvent ? _loadSeq : null;
        _debouncedChange |= event is! HostReadyEvent;
        _debounce?.cancel();
        _debounce = Timer(const Duration(milliseconds: 400), () {
          final change = _debouncedChange;
          _debouncedChange = false;
          // Only a successful request started after this ready covers it.
          // A pre-ready response, newer pending/failing read or later change
          // still needs the existing recovery path.
          if (!change && readyAt != null && _appliedRefreshSeq == _loadSeq && _appliedRefreshSeq > readyAt) return;
          unawaited(_refresh(afterBuild: change, view: change ? SessionArchiveFilter.active : null));
        });
      }
    });
    // Listening to hostEvents alone does not start the mux; ensure `$events`
    // opens even if workspacesProvider is overridden or not yet subscribed.
    unawaited(conn.client.mux.start().then<void>((_) {}, onError: (Object _) {}));
    // session/list includes archived sessions; workspacesProvider owns the
    // single workspace/follow stream and exposes archivedSessionIds.
    void syncArchived(List<String>? archived, {required bool emit}) {
      if (!r.mounted || archived == null) return;
      final next = archived.toSet();
      final learned = !_archivedKnown;
      _archivedKnown = true;
      final changed = next.length != _archived.length || !_archived.containsAll(next);
      if (changed) _archived = next;
      // While a list loads, it picks the new set up itself.
      if (emit && (changed || learned) && state.hasValue && !state.isLoading) state = AsyncData(_visible());
      // Before the first successful list there is no inventory to snapshot;
      // the load that lands takes this archive set with it.
      if ((changed || learned) && _hasSnapshot) _persistLive();
    }

    final archivedProvider = workspacesProvider.select((w) => w.ready ? w.archivedSessionIds : null);
    syncArchived(r.read(archivedProvider), emit: false);
    r.listen<List<String>?>(archivedProvider, (_, next) => syncArchived(next, emit: true));
    ref.onDispose(() {
      _debounce?.cancel();
      _titlesLanded?.cancel();
      _titlesLanded = null;
      unawaited(sub.cancel());
    });

    if (hostChanged && _hasSnapshot) {
      // Returning to a host whose inventory is known: show it now and refresh
      // behind it. A failure keeps these rows and surfaces through the status.
      _buildRead = null;
      final shown = _visible();
      unawaited(_refreshNow(identity: identity));
      return shown;
    }
    return _buildRead = _load(r, conn.client, seq, identity);
  }

  SessionListSnapshot _makeSnapshot() => SessionListSnapshot(
    rows: List<SessionSummary>.unmodifiable(_all),
    archived: Set<String>.unmodifiable(_archived),
    archivedKnown: _archivedKnown,
    titles: Map<String, SessionTitleRead>.unmodifiable(_titles),
    deleted: Set<String>.unmodifiable(_deleted),
    identity: _identity,
    updatedAt: _confirmedAt ?? DateTime.now(),
  );

  void _restoreFrom(SessionListSnapshot entry) {
    // A prefetch may have refreshed rows while a locally confirmed deletion
    // fence still applies; the fence wins until the next full list.
    _all = entry.rows.where((s) => !entry.deleted.contains(s.sessionId)).toList();
    _archived = Set<String>.of(entry.archived);
    _archivedKnown = entry.archivedKnown;
    _titles
      ..clear()
      ..addAll(entry.titles);
    _deleted
      ..clear()
      ..addAll(entry.deleted);
    _origin = null;
    _snapshotIdentity = entry.identity;
    _hasSnapshot = true;
    _servingCached = true;
    _confirmedAt = entry.updatedAt;
  }

  /// Saves what the active host has shown so far, so a later switch back to it
  /// (or a fresh controller on the same store) shows it at once.
  void _persistLive() {
    final host = _host;
    if (host == null || !ref.mounted) return;
    final store = ref.read(sessionsHostStoreProvider);
    if (_hostGeneration != store.generationOf(host)) return;
    if (host != ref.read(activeHostProvider)) return;
    store.saveActive(host, _makeSnapshot());
  }

  Future<List<SessionSummary>> _load(
    Ref r,
    DshClient client,
    int seq,
    ReadListIdentity? identity, {
    SessionArchiveFilter? view,
  }) async {
    // A filtered read only updates a partition of this connection's full
    // inventory. The workspace stream owns the partition boundary.
    final generation = client.mux.generation;
    final canFilter =
        view != null &&
        generation != null &&
        identical(_origin?.client, client) &&
        client.carrier is SessionListCarrier &&
        client.carrier.peerCapabilities?.contains(SessionArchiveFilter.capability) == true &&
        r.read(workspacesProvider).ready;
    final filter = canFilter ? view : null;
    final archived = _archived;
    final store = r.read(sessionsHostStoreProvider);
    final loadHost = _host;
    final attempt = loadHost == null ? null : store.beginActiveLoad(loadHost);
    var finished = false;
    void finish({SessionListSnapshot? snapshot, bool confirmed = false, Object? error}) {
      // A superseded load must not clear the newer load's loading state.
      if (finished || attempt == null || seq != _loadSeq) return;
      finished = true;
      store.finishActiveLoad(attempt, snapshot: snapshot, confirmed: confirmed, error: error);
    }

    final List<SessionSummary> sessions;
    _listsOut++;
    try {
      sessions = filter == null ? await client.listSessions() : await client.listSessionsFor(filter);
    } catch (error) {
      finish(error: error);
      rethrow;
    } finally {
      if (r.mounted) _listsOut--;
    }
    if (!r.mounted) {
      finish();
      return const [];
    }
    if (generation != null && !identical(client.mux.generation, generation)) {
      finish();
      return _visible();
    }
    // An archive or restore may have moved a row across the boundary mid-read.
    if (filter != null && !identical(archived, _archived)) {
      finish();
      return _visible();
    }
    if (seq == _loadSeq) {
      // A list already in flight when deletion completed may still contain
      // the old row. Only a server-confirmed deletion adds this host's fence.
      final rows = filter == null ? sessions : _mergePartition(sessions, filter);
      _all = rows.where((s) => !_deleted.contains(s.sessionId)).toList();
      _hasSnapshot = true;
      _identity = identity;
      if (filter != SessionArchiveFilter.archived) {
        final cache = r.read(readListCacheProvider);
        cache.stamp(_all, identity, client);
        _origin = cache.origin(_all);
        _snapshotIdentity = identity;
        _servingCached = false;
        _confirmedAt = DateTime.now();
        _readTitles(r, client);
        finish(snapshot: _makeSnapshot(), confirmed: true);
      } else {
        // An archived partition reply refreshes those rows; only a full list
        // confirms the whole inventory and clears the cached-preview state.
        finish(snapshot: _makeSnapshot());
      }
    }
    return _visible();
  }

  Iterable<SessionSummary> _mergePartition(List<SessionSummary> incoming, SessionArchiveFilter filter) {
    if (filter == SessionArchiveFilter.active && _archived.isEmpty) return incoming;
    if (filter == SessionArchiveFilter.archived) {
      // The Host caps archived roots and omits their subagent trees. Absence
      // here is not a deletion; the workspace registry still decides visibility.
      final archived = {
        for (final s in incoming)
          if (_archived.contains(s.sessionId)) s.sessionId: s,
      };
      return archived.values.followedBy(_all.where((s) => !archived.containsKey(s.sessionId)));
    }
    // Active excludes subagent descendants of archived roots, but not
    // independent forks. Keep exactly that omitted branch for allSessions.
    final ids = incoming.map((s) => s.sessionId).toSet();
    final children = <String?, List<String>>{};
    for (final row in _all) {
      if (row.isSubagent) (children[row.parentSessionId] ??= []).add(row.sessionId);
    }
    final keep = {..._archived};
    final pending = keep.toList();
    while (pending.isNotEmpty) {
      final nested = children[pending.removeLast()];
      if (nested != null) pending.addAll(nested.where(keep.add));
    }
    return incoming.followedBy(_all.where((s) => keep.contains(s.sessionId) && !ids.contains(s.sessionId)));
  }

  /// Lists being read. An edge landing meanwhile reads the list once more
  /// instead of being applied in place: the read out may predate it.
  int _listsOut = 0;

  /// Applies a `$events` edge to the rows when the edge says all that
  /// changed, instead of reading every conversation again (`session/list`
  /// has no paging: a remote Host sends all of them, projections and all,
  /// through the Relay on each read). That covers a conversation added or
  /// re-announced (the edge carries its row), a listed conversation starting
  /// a turn, and any edge of a subagent child (hidden here, kept for the
  /// lineage). A turn ending, a removal and a conversation not listed yet
  /// still read the list.
  bool _applyInPlace(HostEvent event) {
    if (_listsOut > 0 || !state.hasValue || state.isLoading) return false;
    final SessionSummary row;
    switch (event) {
      case SessionAddedEvent(:final summary) when summary.sessionId.isNotEmpty:
        row = summary;
      case SessionStatusEvent(:final sessionId, :final running):
        final listed = _all.where((s) => s.sessionId == sessionId).firstOrNull;
        if (listed == null || !(listed.isSubagent || running && !listed.blank)) return false;
        row = listed.copyWith(running: running);
      default:
        return false;
    }
    if (_deleted.contains(row.sessionId)) return true;
    final at = _all.indexWhere((s) => s.sessionId == row.sessionId);
    _all = at < 0 ? [..._all, row] : (List.of(_all)..[at] = row);
    state = AsyncData(_visible());
    _persistLive();
    return true;
  }

  List<SessionSummary> _visible() {
    final pendingIds = {for (final pending in _archives) ...pending.ids};
    // Her conversation lives in 伙伴小屋, not the drawer.
    final companion = ref.read(companionSessionFilterProvider);
    final host = ref.read(activeHostProvider);
    return ref
        .read(readListCacheProvider)
        .derive(
          _rows()
              .where(
                (s) =>
                    !s.blank &&
                    !s.isSubagent &&
                    !_archived.contains(s.sessionId) &&
                    !pendingIds.contains(s.sessionId) &&
                    !companion(host, s.sessionId),
              )
              .toList()
            ..sort((a, b) => b.updatedAt.compareTo(a.updatedAt)),
          _origin,
        );
  }

  /// The last `session/list`, with the titles read since ([_readTitles]).
  List<SessionSummary> _rows() => _titles.isEmpty ? _all : [for (final s in _all) _withTitle(s)];

  /// [s] with what was read for it: its title where the list had none (an
  /// older read beats 「未命名」 until the newer one lands), and blank only
  /// while the row is as it was read.
  SessionSummary _withTitle(SessionSummary s) {
    final read = _titles[s.sessionId];
    // A conversation the Host holds is served first-hand.
    if (read == null || s.projectionsKind == 'sequenced') return s;
    final title = read.title?.trim();
    final fill = (s.title?.trim().isEmpty ?? true) && title != null && title.isNotEmpty;
    final blank = read.blank == true && read.updatedAt == s.updatedAt;
    if (!fill && !blank) return s;
    return s.copyWith(
      blank: blank ? true : null,
      projections: fill ? SessionProjections(s.projections.asOfSeq, {...s.projections.values, 'title': title}) : null,
    );
  }

  bool _needsTitle(SessionSummary s, DateTime now) =>
      !s.isSubagent &&
      !s.blank &&
      s.projectionsKind != 'sequenced' &&
      (s.title?.trim().isEmpty ?? true) &&
      !_archived.contains(s.sessionId) &&
      !(_titleReads?.running.contains(s.sessionId) ?? false) &&
      _titles[s.sessionId]?.updatedAt != s.updatedAt &&
      !_waitingToRetry(s, now);

  bool _waitingToRetry(SessionSummary s, DateTime now) {
    final failed = _titleFailures[s.sessionId];
    return failed != null && failed.updatedAt == s.updatedAt && now.isBefore(failed.retryAt);
  }

  /// Queues the titles the list came without, newest first, at most
  /// [titleReadsPerList] (in place of what an earlier list queued); each row
  /// read once until it changes ([_titleFailures]: one that failed again
  /// later). What lands re-emits [state].
  void _readTitles(Ref r, DshClient client) {
    if (identical(_titlesUnsupported, client)) return;
    var reads = _titleReads;
    if (reads == null || !identical(reads.client, client)) {
      reads?.retired = true;
      reads = _titleReads = _TitleReads(client, r, r.read(sessionTitleClockProvider));
    }
    final now = reads.now();
    final queue = _all.where((s) => _needsTitle(s, now)).toList()..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    if (queue.length > titleReadsPerList) queue.length = titleReadsPerList;
    reads.queue
      ..clear()
      ..addAll(queue);
    _nextTitles(reads);
  }

  /// Starts queued reads while fewer than [titleReadsAtOnce] are out on the
  /// client, a retired queue's included ([_titleCallsOut]).
  void _nextTitles(_TitleReads reads) {
    final client = reads.client;
    while (!reads.retired &&
        reads.ref.mounted &&
        (_titleCallsOut[client] ?? 0) < titleReadsAtOnce &&
        reads.queue.isNotEmpty) {
      final row = reads.queue.removeFirst();
      reads.running.add(row.sessionId);
      _titleCallsOut[client] = (_titleCallsOut[client] ?? 0) + 1;
      unawaited(_readTitle(reads, row));
    }
  }

  Future<void> _readTitle(_TitleReads reads, SessionSummary row) async {
    final client = reads.client;
    SessionTitleRead? read;
    var failed = false;
    // The Host can't read titles this way: what [_titlesUnsupported] says
    // once this read turns out to be the current queue's.
    var unsupported = false;
    try {
      final projections = await client.projections(row.sessionId);
      read = (updatedAt: row.updatedAt, title: projections?.title, blank: projections?.blank);
    } on DshRemoteException catch (error) {
      if (error.code == 'METHOD_NOT_ALLOWED' || error.code.endsWith('method-not-found')) {
        unsupported = true;
      } else {
        // `gateway/internal` (the Host couldn't read the log just then) and
        // the like: not the row's answer.
        failed = true;
      }
    } on DshHttpException catch (error) {
      if (error.statusCode == 403 || error.statusCode == 404) {
        unsupported = true;
      } else {
        // A tunnel's or proxy's 5xx.
        failed = true;
      }
    } catch (_) {
      // The connection went: a later list asks again.
    }
    reads.running.remove(row.sessionId);
    final out = (_titleCallsOut[client] ?? 1) - 1;
    if (out > 0) {
      _titleCallsOut[client] = out;
    } else {
      _titleCallsOut.remove(client);
    }
    if (reads.retired) {
      // What it read lands nowhere, a "can't read titles" included (what
      // the queue reading now is answered decides that); its slot goes to
      // that queue if it's on the same client.
      final current = _titleReads;
      if (current != null && identical(current.client, client)) _nextTitles(current);
      return;
    }
    if (unsupported) _titlesUnsupported = client;
    if (failed) _titleFailed(row, reads.now());
    if (read != null) {
      _titleFailures.remove(row.sessionId);
      final before = _titles[row.sessionId];
      _titles[row.sessionId] = read;
      if (read.title != before?.title || read.blank != before?.blank) _titlesChanged(reads.ref);
    }
    if (identical(_titlesUnsupported, client)) {
      reads.queue.clear();
      return;
    }
    _nextTitles(reads);
  }

  /// [row]'s read failed: the first time the next list asks again, after
  /// that it waits longer each time. What was read before stays.
  void _titleFailed(SessionSummary row, DateTime now) {
    final before = _titleFailures[row.sessionId];
    final failures = before != null && before.updatedAt == row.updatedAt ? before.failures + 1 : 1;
    var wait = failures == 1 ? Duration.zero : titleRetryAfter * (1 << (failures - 2).clamp(0, 10));
    if (wait > titleRetryMax) wait = titleRetryMax;
    _titleFailures[row.sessionId] = (updatedAt: row.updatedAt, failures: failures, retryAt: now.add(wait));
  }

  void _retireTitleReads() {
    _titleReads?.retired = true;
    _titleReads = null;
  }

  /// Titles landed: one re-emit for those landing together. A list being
  /// loaded picks them up itself.
  void _titlesChanged(Ref r) {
    _titlesLanded ??= Timer(Duration.zero, () {
      _titlesLanded = null;
      if (!r.mounted) return;
      if (state.hasValue && !state.isLoading) state = AsyncData(_visible());
      _persistLive();
    });
  }

  /// Archived sessions of the active host, newest first (session search lists
  /// them so they can be found and restored). Changes to the archived set
  /// re-emit [state], so watchers of [sessionsProvider] see them.
  List<SessionSummary> get archivedSessions {
    if (_archived.isEmpty) return [];
    return _rows().where((s) => !s.blank && !s.isSubagent && _archived.contains(s.sessionId)).toList()
      ..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
  }

  /// Every row of the last `session/list`, subagent children included (the
  /// lineage in agents_state.dart is built from it). Re-read on [state].
  List<SessionSummary> get allSessions => _rows();

  /// Reads the list again. Asked for while a (re)connection's first list is
  /// being read, it waits for that one and then reads once more: that list
  /// was asked for before the change that wants this refresh (a conversation
  /// added or started meanwhile), which would otherwise wait for the next
  /// event — a new conversation untitled, or missing, until its turn ends.
  Future<void> refresh() => _refresh(afterBuild: true);

  /// A poll never competes with an initial load, a user refresh or a slow poll.
  Future<void> refreshVisible(SessionArchiveFilter? view) async {
    if (_listsOut > 0 || state.isLoading) return;
    await _refreshNow(view: view, silent: true);
  }

  /// [refresh]; without [afterBuild] only the list being read lands (a host
  /// event that changed no conversation).
  Future<void> _refresh({required bool afterBuild, SessionArchiveFilter? view}) async {
    final r = ref;
    final conn = r.read(readListLiveConnectionProvider);
    if (conn == null || !conn.hasDsh) return;
    if (state.isLoading && _buildRead != null) {
      try {
        await _buildRead;
      } catch (_) {
        // build owns the AsyncError. Background refreshes (including the
        // HostReady timer) retain the existing non-throwing refresh contract.
        return;
      }
      if (!afterBuild || !r.mounted) return;
      // Refreshes asked for meanwhile share the one read.
      return _afterBuild ??= _refreshNow().whenComplete(() => _afterBuild = null);
    }
    return _refreshNow(view: view);
  }

  Future<void> _refreshNow({SessionArchiveFilter? view, bool silent = false, ReadListIdentity? identity}) async {
    final r = ref;
    final conn = r.read(readListLiveConnectionProvider);
    if (conn == null || !conn.hasDsh) return;
    final seq = ++_loadSeq;
    final currentIdentity = identity ?? r.read(readListIdentityProvider);
    final cache = r.read(readListCacheProvider);
    // An opportunistic read must not switch the drawer to read-only every 8s.
    final activity = silent ? null : cache.beginRefresh(ReadListKind.sessions, currentIdentity);
    try {
      final sessions = await _load(r, conn.client, seq, currentIdentity, view: view);
      if (r.mounted && seq == _loadSeq) {
        state = AsyncData(sessions);
        if (activity != null) cache.finishRefresh(ReadListKind.sessions, activity);
        if (view != SessionArchiveFilter.archived) _appliedRefreshSeq = seq;
      }
    } catch (error, stack) {
      // A failed background refresh keeps the list it had.
      if (r.mounted && seq == _loadSeq) {
        if (activity != null) cache.finishRefresh(ReadListKind.sessions, activity, failed: true);
        if (!state.hasValue) state = AsyncError(error, stack);
      }
    }
  }

  /// A send right after connecting can beat the lists the fallback reads. Give
  /// them a moment; a host that never answers still gets to start the chat.
  Future<void> _listsForNewChat() async {
    ProviderSubscription<WorkspacesState>? listening;
    final registry = Completer<void>();
    void check(WorkspacesState workspaces) {
      if (workspaces.status != WorkspacesStatus.loading && !registry.isCompleted) registry.complete();
    }

    try {
      check(ref.read(workspacesProvider));
      if (!registry.isCompleted) listening = ref.listen(workspacesProvider, (_, next) => check(next));
      await Future.wait([future, registry.future]).timeout(const Duration(seconds: 3));
    } catch (_) {
      // Too slow or failed: nothing to pick from, so the host picks.
    } finally {
      listening?.close();
    }
  }

  /// Creates a session in the workspace the drawer shows (else the default
  /// directory) and returns its id. [autoApprove] false keeps the host's
  /// permission preset even when 自动批准命令 is on (the companion's).
  /// [agentPreset] (null: the Host's default) and [onPresetFallback]: see
  /// createSessionInWorkspace.
  Future<String> create({bool autoApprove = true, String? agentPreset, PresetFallback? onPresetFallback}) async {
    final conn = ref.read(activeConnectionProvider).value;
    if (conn == null) throw StateError('not connected');
    return createForConnection(
      conn,
      autoApprove: autoApprove,
      isCurrent: () => true,
      agentPreset: agentPreset,
      onPresetFallback: onPresetFallback,
    );
  }

  /// Creates for a captured connection. The caller retires its intent through
  /// [isCurrent]; waits and workspace fallback must not start a later write.
  Future<String> createForConnection(
    HostConnection conn, {
    required bool Function() isCurrent,
    bool autoApprove = true,
    String? agentPreset,
    PresetFallback? onPresetFallback,
  }) async {
    final owner = ref;
    void checkCurrent() {
      if (!owner.mounted || !isCurrent()) throw const DshClosedException('session creation superseded');
    }

    checkCurrent();
    // Remote hosts: the working directory configured for that host, else the
    // workspace used last (as the official client does), else the remote DSH's
    // own default.
    var workspaceId = await workspaceForNewSession(ref);
    checkCurrent();
    if (workspaceId == null && _hostPicksNewChatDirectory(conn)) {
      await _listsForNewChat();
      checkCurrent();
      final sameHost = identical(ref.read(activeConnectionProvider).value?.client, conn.client);
      if (sameHost) workspaceId = _recentForNewChat(conn, ref.read(workspacesProvider), state.value)?.workspaceId;
    }
    final created = await createSessionInWorkspace(
      conn.client,
      workspaceId,
      cwd: conn.isLocal ? localWorkspaceDir : conn.workingDirectory,
      agentPreset: agentPreset,
      checkCurrent: checkCurrent,
      onPresetFallback: onPresetFallback,
    );
    checkCurrent();
    // Safe mode keeps the default preset: the agent there repairs the engine
    // with a full shell already, and every command should still be asked.
    final safeMode = ref.read(localRuntimeProvider).status.inSafeMode;
    if (autoApprove && conn.isLocal && !safeMode && ref.read(settingsProvider).autoApproveCommands) {
      try {
        await conn.client.setPermissionPreset(created.sessionId, 'danger-full-access');
      } catch (_) {
        // Keep the default preset if the command is unavailable.
      }
    }
    checkCurrent();
    unawaited(refresh());
    return created.sessionId;
  }

  /// Hides [sessionIds] now and archives them (archive(stopActivity: true))
  /// when the undo window ends, or as soon as the app leaves the screen or a
  /// newer undo notice replaces this one. Undo sends nothing.
  PendingSessionArchive scheduleArchive(Iterable<String> sessionIds) {
    final lifecycleState = WidgetsBinding.instance.lifecycleState;
    if (lifecycleState == AppLifecycleState.hidden ||
        lifecycleState == AppLifecycleState.paused ||
        lifecycleState == AppLifecycleState.detached) {
      throw const DshClosedException('app is not visible');
    }
    final conn = ref.read(activeConnectionProvider).value;
    final host = ref.read(activeHostProvider);
    final idsSet = sessionIds.toSet();
    final ids = idsSet.toList();
    if (conn == null ||
        !identical(ref.read(readListLiveConnectionProvider), conn) ||
        ids.isEmpty ||
        state.isLoading ||
        ids.any((id) => _archived.contains(id) || _deleting.contains(id))) {
      throw const DshClosedException('session owner or inventory changed');
    }
    final remaining = Set<String>.of(idsSet);
    for (final row in _all) {
      if (!row.blank && !row.isSubagent) remaining.remove(row.sessionId);
      if (remaining.isEmpty) break;
    }
    if (remaining.isNotEmpty) {
      throw const DshClosedException('session owner or inventory changed');
    }
    for (final existing in _archives) {
      if (existing.ids.any(idsSet.contains)) {
        if (existing._committing) throw StateError('archive already committing');
        if (existing.ids.length == ids.length && existing.ids.every(idsSet.contains)) return existing;
      }
    }
    final generation = conn.client.mux.generation;
    final readyGeneration = conn.client.mux.lastReadyGenerationNumber;
    final pending = PendingSessionArchive(List.unmodifiable(ids));
    pending._owned = () =>
        ref.mounted &&
        identical(ref.read(activeConnectionProvider).value, conn) &&
        ref.read(activeHostProvider) == host &&
        identical(conn.client.mux.generation, generation) &&
        conn.client.mux.lastReadyGenerationNumber == readyGeneration;
    String? restoreSelection;
    int? restoreRevision;
    void restoreCurrent() {
      if (restoreSelection != null &&
          pending.owned &&
          ref.read(currentSessionProvider.notifier).selectionRevision == restoreRevision &&
          ref.read(currentSessionProvider) == null) {
        ref.read(currentSessionProvider.notifier).select(restoreSelection);
      }
    }

    pending._cancel = () {
      if (!_archives.contains(pending) || !pending.canUndo || pending._committing) return false;
      _archives.remove(pending);
      pending._closeWindow();
      restoreCurrent();
      if (!pending._done.isCompleted) pending._done.complete(null);
      _showArchiveRows();
      return true;
    };
    // A synchronous selection listener can obtain this plan after it is
    // published below. Its rejection path must already be able to release it,
    // and a newer plan it schedules must be able to send it.
    var released = false;
    pending._release = () {
      if (released) return;
      released = true;
      _archiveLeases.remove(pending);
    };
    Future<void> commit() async {
      if (!pending.owned || !_archives.contains(pending)) {
        pending.cancel();
        return;
      }
      pending._committing = true;
      pending._closeWindow();
      final archived = <String>[];
      final failed = <String>[];
      for (final id in ids) {
        if (!pending.owned) break;
        try {
          final current = await conn.client.listSessions();
          if (!pending.owned) break;
          if (!current.any((row) => row.sessionId == id && !row.blank && !row.isSubagent)) {
            failed.add(id);
            continue;
          }
          if (_archived.contains(id)) {
            archived.add(id);
            continue;
          }
          final result = await conn.client.archiveSession(id, stopActivity: true);
          archived.add(id);
          if (pending.owned) {
            _archived = result.toSet();
            _archivedKnown = true;
            _persistLive();
          }
        } catch (_) {
          failed.add(id);
        }
      }
      _archives.remove(pending);
      if (pending.owned) {
        if (restoreSelection != null && failed.contains(restoreSelection)) restoreCurrent();
        _showArchiveRows();
        unawaited(refresh());
      }
      if (!pending._done.isCompleted) {
        pending._done.complete(pending.owned ? ArchiveCommitResult(archived, failed) : null);
      }
    }

    pending._commitNow = () {
      if (!_archives.contains(pending) || !pending.canUndo || pending._committing) return false;
      unawaited(commit());
      return true;
    };
    // Validate the new plan before ending any valid older waiting plan. Its
    // notice is about to be replaced, so it is sent now rather than dropped.
    final intent = ++_archiveIntent;
    _archiveBatchDepth++;
    try {
      for (final previous in _archives.toList()) {
        if (previous.canUndo && previous.commitNow()) pending.replacedPrevious = true;
      }
    } finally {
      _archiveBatchDepth--;
      if (_archiveBatchDepth == 0) _showArchiveRows();
    }
    if (intent != _archiveIntent) throw StateError('archive request superseded');
    if (!pending.owned) throw const DshClosedException('session owner changed');
    _archives.add(pending);
    _archiveLeases.add(pending);
    final selected = ref.read(currentSessionProvider);
    if (ids.contains(selected)) {
      restoreSelection = selected;
      final current = ref.read(currentSessionProvider.notifier);
      // Predict only our own select. A synchronous listener may make another
      // choice before select returns; never adopt that newer revision as ours.
      restoreRevision = current.selectionRevision + 1;
      current.select(null);
    }
    if (!pending.owned || !pending.canUndo || !_archives.contains(pending)) {
      pending.cancel();
      return pending;
    }
    // Leaving the screen (Home, recents, another app on top; the process may be
    // killed from there) sends the archive at once: the notice said 已归档,
    // and the undo it offered is gone with the screen.
    final lifecycle = AppLifecycleListener(
      onStateChange: (state) {
        if (state != AppLifecycleState.resumed) pending.commitNow();
      },
    );
    unawaited(pending.windowClosed.then((_) => lifecycle.dispose()));
    pending._timer = Timer(archiveUndoWindow, () => unawaited(commit()));
    _showArchiveRows();
    return pending;
  }

  /// Reserves a live row for a confirmed destructive request. The Host remains
  /// authoritative about jobs, descendants and other writers.
  String? beginDeletion(String sessionId) {
    if (state.isLoading || !state.hasValue || _host != ref.read(activeHostProvider)) return 'inventory-changed';
    final row = _all.where((s) => s.sessionId == sessionId && !s.blank && !s.isSubagent).firstOrNull;
    if (row == null || _deleted.contains(sessionId)) return 'inventory-changed';
    if (row.running) return 'session-active';
    if (_archiveLeases.any((p) => p.ids.contains(sessionId))) return 'archive-pending';
    if (!_deleting.add(sessionId)) return 'busy';
    return null;
  }

  void endDeletion(String sessionId) => _deleting.remove(sessionId);

  /// Called only for a matching successful Host response, never optimistically.
  void confirmDeleted(String sessionId) {
    _deleted.add(sessionId);
    _deleting.remove(sessionId);
    _all = _all.where((s) => s.sessionId != sessionId).toList();
    _archived = {..._archived}..remove(sessionId);
    _titles.remove(sessionId);
    _titleFailures.remove(sessionId);
    _titleReads?.queue.removeWhere((s) => s.sessionId == sessionId);
    if (state.hasValue && !state.isLoading) state = AsyncData(_visible());
    _persistLive();
  }

  Future<void> archive(String sessionId) async {
    if (_deleting.contains(sessionId) || _deleted.contains(sessionId)) {
      throw const DshClosedException('session is being deleted');
    }
    final conn = ref.read(activeConnectionProvider).value;
    if (conn == null) throw const DshClosedException('not connected');
    await conn.client.archiveSession(sessionId, stopActivity: true);
    await refresh();
  }

  Future<void> unarchive(String sessionId) async {
    final conn = ref.read(activeConnectionProvider).value;
    if (conn == null) throw const DshClosedException('not connected');
    await conn.client.unarchiveSession(sessionId);
    await refresh();
  }

  Future<void> rename(String sessionId, String title) async {
    final conn = ref.read(activeConnectionProvider).value;
    if (conn == null) return;
    await conn.client.renameSession(sessionId, title);
    await refresh();
  }
}

final sessionsProvider = AsyncNotifierProvider<SessionsController, List<SessionSummary>>(SessionsController.new);

/// A remote host with no working directory of its own: without a workspace, a
/// new conversation would land wherever its `dsh web` happened to start.
bool _hostPicksNewChatDirectory(HostConnection? conn) => conn != null && !conn.isLocal && conn.workingDirectory == null;

Workspace? _recentForNewChat(HostConnection? conn, WorkspacesState registry, List<SessionSummary>? sessions) {
  if (!_hostPicksNewChatDirectory(conn) || !registry.ready || sessions == null) return null;
  return recentWorkspace(registry.workspaces, sessions);
}

/// Where a new conversation falls back to when the drawer selects no workspace;
/// null while the lists load, on hosts with a directory of their own, or when
/// the host has no workspace yet.
final recentWorkspaceForNewChatProvider = Provider<Workspace?>((ref) {
  final conn = ref.watch(activeConnectionProvider).value;
  // Elsewhere the chat screen must not start the lists just to learn this.
  if (!_hostPicksNewChatDirectory(conn)) return null;
  return _recentForNewChat(conn, ref.watch(workspacesProvider), ref.watch(sessionsProvider).value);
});

/// Whether a new conversation will run in the host's own default directory,
/// because the host has no workspace to fall back to.
final newChatInHostDefaultProvider = Provider<bool>((ref) {
  if (!_hostPicksNewChatDirectory(ref.watch(activeConnectionProvider).value)) return false;
  final registry = ref.watch(workspacesProvider);
  return registry.ready && registry.workspaces.isEmpty;
});

/// The title reads of one connection ([SessionsController._readTitles]).
class _TitleReads {
  _TitleReads(this.client, this.ref, this.now);

  final DshClient client;
  final DateTime Function() now;

  /// The build reads land in: a rebuild on the same connection takes them over.
  Ref ref;

  /// Rows to read next, newest first.
  final queue = ListQueue<SessionSummary>();

  /// Rows being read now.
  final running = <String>{};

  /// The connection went (or the host changed): nothing more starts, and
  /// nothing that comes back lands.
  bool retired = false;
}

/// Folder chosen for the unsent new-chat draft, scoped to the active host.
/// This is a local drawer folder, not the engine's working directory.
class PendingSessionFolderController extends Notifier<String?> {
  @override
  String? build() {
    ref.watch(activeHostProvider);
    return null;
  }

  void select(String? folderId) => state = folderId;
}

final pendingSessionFolderProvider = NotifierProvider<PendingSessionFolderController, String?>(
  PendingSessionFolderController.new,
);

/// The session shown in the chat screen; null means "new chat".
class CurrentSessionController extends Notifier<String?> {
  static const _key = 'last_session_id';
  static const _selectionKey = 'last_session_selection';
  static const _byHostKey = 'last_session_selection_by_host';

  static String _hostKey(HostRef host) => '${host.kind.name}:${host.id}';

  /// Every explicit choice counts, including selecting the already-null new chat.
  int _selectionRevision = 0;
  int get selectionRevision => _selectionRevision;

  /// Something was chosen before the last conversation was read back (新对话
  /// from a share or a launcher shortcut on a cold start): that choice stands.
  bool _touched = false;

  /// Writes are chained so a host switch always lands after the choices made
  /// before it, including quick back-and-forth switches.
  Future<void> _pendingWrite = Future<void>.value();

  /// The live per-host positions. [state] is only the position of the active
  /// host; a switch reads its target from here synchronously. Keeping this in
  /// memory (instead of waiting for the queued preference write) is what
  /// makes several quick switches lossless: each one saves the conversation
  /// it is leaving before moving the view.
  final Map<String, String?> _byHost = {};

  @override
  String? build() {
    _restore();
    return null;
  }

  /// Reopens the conversation that was open when the app was last closed.
  Future<void> _restore() async {
    final owner = ref;
    try {
      final prefs = await SharedPreferences.getInstance();
      if (!owner.mounted || _touched || state != null) return;
      final raw = prefs.getString(_selectionKey);
      final legacy = prefs.getString(_key);
      final byHost = _readByHost(prefs.getString(_byHostKey));
      if (raw == null && legacy == null && byHost.isEmpty) return;

      await owner.read(activeHostProvider.notifier).ready;
      if (!owner.mounted || _touched || state != null) return;
      final host = owner.read(activeHostProvider);
      final hostKey = _hostKey(host);
      _byHost.addAll(byHost);
      if (byHost.containsKey(hostKey)) {
        state = byHost[hostKey];
        return;
      }
      if (raw != null) {
        final saved = jsonDecode(raw);
        if (saved is! Map || saved['host'] != hostKey) return;
        final id = saved['sessionId'];
        if (id is String) {
          state = id;
          _byHost[hostKey] = id;
        }
      } else {
        // Old IDs have no host binding. Keep their existing compatibility
        // only when startup actually chose the saved host; a skipped remote
        // must not turn its unbound ID into a local conversation.
        if (HostRef.decode(prefs.getString(ActiveHostController.prefsKey)) == host) {
          state = legacy;
          if (legacy != null) _byHost[hostKey] = legacy;
        }
      }
    } catch (_) {
      // No preferences backend (tests) or unreadable store: start with a new chat.
    }
  }

  void select(String? sessionId) {
    _selectionRevision++;
    _touched = true;
    final host = ref.read(activeHostProvider);
    ref.read(pendingSessionFolderProvider.notifier).select(null);
    state = sessionId;
    if (sessionId != null) unawaited(ref.read(replyVersionsProvider.notifier).select(host, sessionId));
    _byHost[_hostKey(host)] = sessionId;
    _enqueueWrite(_persistSelection);
  }

  /// Moves the visible conversation from [from] to [to] without erasing the
  /// place each host was left at. The caller has already made [to] active.
  void switchHost(HostRef from, HostRef to) {
    _selectionRevision++;
    _touched = true;
    final leaving = state;
    final fromKey = _hostKey(from);
    final toKey = _hostKey(to);
    _byHost[fromKey] = leaving;
    state = _byHost[toKey];
    _enqueueWrite(_persistSelection);
  }

  /// Persists the latest in-memory positions, preserving entries this run has
  /// not touched yet. Runs only from [_pendingWrite], so every later snapshot
  /// (including a rapid switch) lands after the earlier ones.
  Future<void> _persistSelection() async {
    final prefs = await SharedPreferences.getInstance();
    final stored = _readByHost(prefs.getString(_byHostKey));
    stored.addAll(_byHost);
    await prefs.setString(_byHostKey, jsonEncode(stored));
    // The per-host map owns the choice now, including an explicit new chat.
    await prefs.remove(_key);
    await prefs.remove(_selectionKey);
  }

  void _enqueueWrite(Future<void> Function() write) {
    _pendingWrite = _pendingWrite.then((_) async {
      try {
        await write();
      } catch (_) {
        // No preferences backend (tests) or unreadable store: keep the
        // in-memory conversation position working.
      }
    });
  }

  static Map<String, String?> _readByHost(String? raw) {
    final result = <String, String?>{};
    if (raw == null) return result;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map) {
        for (final entry in decoded.entries) {
          final value = entry.value;
          if (entry.key is String && (value == null || value is String)) {
            result[entry.key as String] = value as String?;
          }
        }
      }
    } catch (_) {
      // An unreadable map is treated as empty; the legacy keys still apply.
    }
    return result;
  }
}

final currentSessionProvider = NotifierProvider<CurrentSessionController, String?>(CurrentSessionController.new);

/// What the app remembers of one host's last successful session inventory:
/// raw `session/list` rows, the archive projection, titles read for them and
/// the deletion fence. Process-local only, keyed by canonical [HostRef].
class SessionListSnapshot {
  const SessionListSnapshot({
    required this.rows,
    this.archived = const {},
    this.archivedKnown = false,
    this.titles = const {},
    this.deleted = const {},
    this.identity,
    this.updatedAt,
  });

  final List<SessionSummary> rows;
  final Set<String> archived;
  final bool archivedKnown;
  final Map<String, SessionTitleRead> titles;
  final Set<String> deleted;
  final ReadListIdentity? identity;
  final DateTime? updatedAt;
}

/// A load or prefetch started against [SessionsHostStore]; only the latest
/// attempt of a host (and a generation that was not cleared meanwhile) may
/// finish it.
class SessionsAttempt {
  const SessionsAttempt._(this.host, this.generation, this.version, this.attempt);
  final HostRef host;
  final int generation;
  final int version;
  final int attempt;
}

enum SessionsSyncPhase { idle, loading, ready, failed, offline }

/// Observable state of a host's cached inventory and the latest attempt.
class SessionsSyncStatus {
  const SessionsSyncStatus({
    required this.host,
    this.hasSnapshot = false,
    this.archivedKnown = false,
    this.loading = false,
    this.prefetching = false,
    this.failed = false,
    this.error,
    this.offline = false,
    this.servedFromCache = false,
    this.lastSuccessAt,
    this.lastAttemptAt,
  });

  final HostRef host;
  final bool hasSnapshot;
  final bool archivedKnown;
  final bool loading;
  final bool prefetching;
  final bool failed;
  final Object? error;
  final bool offline;
  final bool servedFromCache;
  final DateTime? lastSuccessAt;
  final DateTime? lastAttemptAt;

  SessionsSyncPhase get phase {
    if (loading) return SessionsSyncPhase.loading;
    if (failed) return SessionsSyncPhase.failed;
    if (offline) return SessionsSyncPhase.offline;
    if (hasSnapshot) return SessionsSyncPhase.ready;
    return SessionsSyncPhase.idle;
  }

  /// Rows exist but are not (or no longer) confirmed by the live connection.
  bool get stale => hasSnapshot && (loading || failed || offline || servedFromCache);
}

class _HostSync {
  bool loading = false;
  bool prefetching = false;
  bool failed = false;
  bool offline = false;
  bool servedFromCache = false;
  Object? error;
  DateTime? lastAttemptAt;
  DateTime? lastSuccessAt;
  int activeAttempt = 0;
  int prefetchAttempt = 0;
}

/// Process-local, bounded-by-hosts store of each host's last successful
/// session inventory. A refresh failure never removes an entry; logout, host
/// removal and account switches call [clearWhere].
class SessionsHostStore {
  final _entries = <HostRef, SessionListSnapshot>{};
  final _versions = <HostRef, int>{};
  final _generations = <HostRef, int>{};
  final _sync = <HostRef, _HostSync>{};
  final _changes = StreamController<void>.broadcast();
  bool _closed = false;

  Stream<void> get changes => _changes.stream;

  SessionListSnapshot? read(HostRef host) => _entries[host];

  int generationOf(HostRef host) => _generations[host] ?? 0;

  int versionOf(HostRef host) => _versions[host] ?? 0;

  _HostSync _syncFor(HostRef host) => _sync.putIfAbsent(host, _HostSync.new);

  SessionsSyncStatus status(HostRef host) {
    final entry = _entries[host];
    final sync = _sync[host];
    return SessionsSyncStatus(
      host: host,
      hasSnapshot: entry != null,
      archivedKnown: entry?.archivedKnown ?? false,
      loading: sync?.loading ?? false,
      prefetching: sync?.prefetching ?? false,
      failed: sync?.failed ?? false,
      error: sync?.error,
      offline: sync?.offline ?? false,
      servedFromCache: sync?.servedFromCache ?? false,
      lastSuccessAt: sync?.lastSuccessAt ?? entry?.updatedAt,
      lastAttemptAt: sync?.lastAttemptAt,
    );
  }

  SessionsAttempt beginActiveLoad(HostRef host) {
    final sync = _syncFor(host);
    sync
      ..activeAttempt += 1
      ..loading = true
      ..lastAttemptAt = DateTime.now();
    _notify();
    return SessionsAttempt._(host, generationOf(host), versionOf(host), sync.activeAttempt);
  }

  bool finishActiveLoad(
    SessionsAttempt token, {
    SessionListSnapshot? snapshot,
    bool confirmed = false,
    Object? error,
  }) {
    if (_closed || token.generation != generationOf(token.host)) return false;
    final sync = _syncFor(token.host);
    if (sync.activeAttempt != token.attempt) return false;
    sync.loading = false;
    if (error != null) {
      // Keep the previous snapshot and say why the refresh failed.
      sync
        ..failed = true
        ..error = error;
      _notify();
      return false;
    }
    sync
      ..failed = false
      ..error = null;
    if (confirmed) {
      sync
        ..servedFromCache = false
        ..offline = false
        ..lastSuccessAt = DateTime.now();
    }
    if (snapshot != null) _save(token.host, snapshot);
    _notify();
    return true;
  }

  /// A build that shows rows without starting a read retires any older
  /// attempt, so its late reply or failure cannot flip this state.
  void cancelActive(HostRef host) {
    final sync = _sync[host];
    if (sync == null) return;
    sync.activeAttempt += 1;
    if (sync.loading) {
      sync.loading = false;
      _notify();
    }
  }

  SessionsAttempt beginPrefetch(HostRef host) {
    final sync = _syncFor(host);
    sync
      ..prefetchAttempt += 1
      ..prefetching = true
      ..lastAttemptAt = DateTime.now();
    _notify();
    return SessionsAttempt._(host, generationOf(host), versionOf(host), sync.prefetchAttempt);
  }

  bool finishPrefetch(SessionsAttempt token, {SessionListSnapshot? snapshot, Object? error}) {
    if (_closed || token.generation != generationOf(token.host)) return false;
    final sync = _syncFor(token.host);
    if (sync.prefetchAttempt != token.attempt) return false;
    sync.prefetching = false;
    if (token.version != versionOf(token.host)) {
      // A confirmed list landed meanwhile (or the entries were replaced); its
      // snapshot is newer than this prefetch. Keep the old entry on failure.
      _notify();
      return false;
    }
    if (error != null) {
      sync
        ..failed = true
        ..error = error;
      _notify();
      return false;
    }
    if (snapshot != null) {
      // A prefetch only refreshes the rows. Archive membership, titles,
      // deletion fences and the principal the entry was confirmed under come
      // from the host's workspace stream / last active load, never from a bare
      // `session/list`; replacing them here would make archived rows look
      // active for a host that was visited before.
      final existing = _entries[token.host];
      _save(
        token.host,
        SessionListSnapshot(
          rows: List<SessionSummary>.unmodifiable(snapshot.rows),
          archived: existing?.archived ?? const {},
          archivedKnown: existing?.archivedKnown ?? false,
          titles: existing?.titles ?? const {},
          deleted: existing?.deleted ?? const {},
          identity: existing?.identity,
          updatedAt: snapshot.updatedAt,
        ),
      );
      sync
        ..failed = false
        ..error = null
        ..lastSuccessAt = DateTime.now();
    }
    _notify();
    return true;
  }

  void saveActive(HostRef host, SessionListSnapshot snapshot) {
    if (_closed) return;
    _save(host, snapshot);
    _notify();
  }

  void noteServing(HostRef host, {required bool offline, required bool fromCache}) {
    final sync = _syncFor(host);
    if (sync.offline == offline && sync.servedFromCache == fromCache) return;
    sync
      ..offline = offline
      ..servedFromCache = fromCache;
    _notify();
  }

  void clearHost(HostRef host) => clearWhere((h) => h == host);

  /// Drops entries and in-flight attempts for matching hosts and bumps their
  /// generation so a late reply from before the clear lands nowhere.
  void clearWhere(bool Function(HostRef host) test) {
    final hosts = <HostRef>{
      ..._entries.keys.where(test),
      ..._sync.keys.where(test),
      ..._generations.keys.where(test),
    };
    if (hosts.isEmpty) return;
    for (final host in hosts) {
      _entries.remove(host);
      _sync.remove(host);
      _generations[host] = generationOf(host) + 1;
      _versions.remove(host);
    }
    _notify();
  }

  void clearAll() => clearWhere((_) => true);

  void _save(HostRef host, SessionListSnapshot snapshot) {
    _entries[host] = snapshot;
    _versions[host] = versionOf(host) + 1;
  }

  void _notify() {
    if (!_closed) _changes.add(null);
  }

  void dispose() {
    if (_closed) return;
    _closed = true;
    unawaited(_changes.close());
  }
}

final sessionsHostStoreProvider = Provider<SessionsHostStore>((ref) {
  final store = SessionsHostStore();
  ref.onDispose(store.dispose);
  return store;
});

/// Latest cached-inventory status of [host] (snapshot presence, background
/// refresh, failure, offline, prefetch). Survives connection and screen changes.
final sessionsHostStatusProvider = StreamProvider.family<SessionsSyncStatus, HostRef>((ref, host) {
  final store = ref.watch(sessionsHostStoreProvider);
  StreamController<SessionsSyncStatus>? controller;
  StreamSubscription<void>? sub;
  void emit() {
    final c = controller;
    if (c != null && !c.isClosed) c.add(store.status(host));
  }

  controller = StreamController<SessionsSyncStatus>(
    onListen: () {
      emit();
      sub = store.changes.listen((_) => emit());
    },
    onCancel: () async {
      await sub?.cancel();
      sub = null;
    },
  );
  ref.onDispose(() {
    unawaited(sub?.cancel());
    sub = null;
    final c = controller;
    if (c != null && !c.isClosed) unawaited(c.close());
  });
  return controller!.stream;
});
