import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../desktop/platform.dart';
import '../../l10n/l10n.dart';
import '../../runtime/local_footprint.dart';
import '../../runtime/runtime_state.dart';
import '../../state/computers_state.dart';
import '../../state/connection_state.dart';
import '../../state/hosts_state.dart';
import '../../state/slim_mode_state.dart';
import '../common/app_sheet.dart';
import '../common/sheet_title_bar.dart';
import '../common/status_chip.dart';
import '../companion/companion_page.dart';
import '../hive/hive_entry.dart';
import '../onboarding/local_install.dart';
import '../settings/settings_widgets.dart';
import '../theme/app_icons.dart';
import '../theme/theme.dart';
import 'agent_backend_section.dart';
import 'host_key_dialog.dart';
import 'host_status.dart';
import 'remote_screen.dart';

/// Drawer-header chip: `● 本机 · 运行中 ⌄` / `● 电脑 · 已连接 ⌄`. Opens the
/// host sheet.
class HostChip extends ConsumerWidget {
  const HostChip({super.key, required this.onTap});

  final VoidCallback onTap;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final host = ref.watch(activeHostProvider);
    final name = ref.watch(hostNameProvider(host)) ?? (host.isLocal ? l10n.commonThisPhone : l10n.commonRemoteHost);
    final view = watchHostStatus(ref, host);
    return Semantics(
      button: true,
      onTap: onTap,
      label: l10n.remoteHostSwitcherSemantics(name, view.label),
      child: ExcludeSemantics(
        child: GlassSurface(
          tier: GlassTier.pill,
          stadium: true,
          onTap: onTap,
          padding: const EdgeInsets.fromLTRB(10, 6, 8, 6),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              AnimatedStatusDot(tone: view.tone, size: 7),
              const SizedBox(width: 7),
              Flexible(
                child: Text(
                  '$name · ${view.label}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: AppType.tabular(theme.textTheme.labelMedium!.copyWith(color: scheme.onSurfaceVariant)),
                ),
              ),
              const SizedBox(width: 2),
              Icon(AppIcons.dropdown, size: 16, color: DshColors.of(context).textTertiary),
            ],
          ),
        ),
      ),
    );
  }
}

/// The destination of a one-tap switch from the active host. Null means there
/// is only one usable host, so the title pill keeps its ordinary behaviour.
HostRef? hostHotSwitchDestination(WidgetRef ref) {
  final host = ref.watch(activeHostProvider);
  // Watch the inventories so a computer added, removed or signed out of while
  // the chat stays open updates the one-tap destination immediately.
  final localAvailable = ref.watch(localRuntimeProvider.select((s) => s.available));
  final localMissing = ref.watch(localRuntimeProvider.select((s) => s.status.runtimeMissing));
  final ssh = ref.watch(hostsProvider.select((s) => s.ssh));
  final computers = ref.watch(computersProvider.select((s) => s.computers));
  final onThisComputer = ref.watch(thisHostPlaceProvider) != null;
  final account = ref.watch(relayAccountProvider).value;
  final recent = ref.watch(recentRemoteHostProvider);
  final relayHosts = [if (account?.signedIn == true) ...account!.hosts];
  final remotes = <HostRef>[
    if (onThisComputer) HostRef.thisComputer,
    for (final c in computers) HostRef.computer(c.id),
    for (final h in ssh) HostRef.ssh(h.id),
    for (final h in relayHosts) HostRef.relay(h.id, name: h.name),
  ];

  HostRef? canonical(HostRef wanted) {
    for (final remote in remotes) {
      if (remote == wanted) return remote;
    }
    return null;
  }

  if (host.isLocal) {
    return (recent == null ? null : canonical(recent)) ?? remotes.firstOrNull;
  }
  if (localAvailable && !localMissing) return HostRef.local;
  for (final remote in remotes) {
    if (remote != host) return remote;
  }
  return null;
}

/// Opens the full host chooser. Used by the long press on the whole title pill.
void openHostSwitcherSheet(BuildContext context) {
  unawaited(
    showHostSheet(
      context,
      onManage: () =>
          unawaited(Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => const RemoteScreen()))),
    ),
  );
}

/// Keeps the computer connection warm. A non-autoDispose provider watches the
/// autoDispose remote connection, so it survives leaving that host. Only the
/// active computer, or the most recent one while on the phone, is pinned.
final residentRemoteConnectionTenderProvider = Provider<void>((ref) {
  final active = ref.watch(activeHostProvider);
  final recent = ref.watch(recentRemoteHostProvider);
  final computer = !active.isLocal ? active : recent;
  if (computer != null && !computer.isLocal) {
    ref.watch(remoteConnectionProvider(computer));
  }
});

/// The host line under the chat title. The surrounding title pill owns the
/// tap and long-press gestures, so the whole oval is one switch target rather
/// than only the small status row / swap icon. It keeps the ordinary host
/// label and status visible, so switching never hides which machine the
/// conversation runs on.
class HostHotSwitch extends ConsumerWidget {
  const HostHotSwitch({super.key, required this.tone, required this.statusLabel, this.style});

  final StatusTone tone;
  final String statusLabel;
  final TextStyle? style;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.l10n;
    final scheme = Theme.of(context).colorScheme;
    final colors = DshColors.of(context);
    final host = ref.watch(activeHostProvider);
    final name = ref.watch(hostNameProvider(host)) ?? (host.isLocal ? l10n.commonThisPhone : l10n.commonRemoteHost);
    final view = watchHostStatus(ref, host);
    final destination = hostHotSwitchDestination(ref);

    // Keep the connection status the header has always shown, also while it
    // is healthy: the host name is added in front of it, never instead of it.
    final color = switch (tone) {
      StatusTone.ok || StatusTone.idle => scheme.onSurfaceVariant,
      StatusTone.busy => scheme.primary,
      StatusTone.warn => colors.warning,
      StatusTone.error => colors.danger,
    };
    // A single-host setup has nothing to switch to. Leave the header exactly
    // as it was then: no added host name, icon, arrow or hit target.
    if (destination == null) {
      return Semantics(
        container: true,
        liveRegion: true,
        label: statusLabel,
        excludeSemantics: true,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            AnimatedStatusDot(tone: tone, size: 6),
            const SizedBox(width: 5),
            Flexible(
              child: Text(
                statusLabel,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: style?.copyWith(color: color),
              ),
            ),
          ],
        ),
      );
    }
    return Semantics(
      container: true,
      label: l10n.remoteHostSwitcherSemantics(name, view.label),
      child: ExcludeSemantics(
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
              AnimatedStatusDot(tone: tone, size: 6),
              const SizedBox(width: 5),
              Icon(hostKindIcon(host.kind), size: 13, color: color),
              const SizedBox(width: 4),
              Flexible(
                child: Text(
                  statusLabel.isEmpty ? name : '$name · $statusLabel',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: style?.copyWith(color: color, fontWeight: FontWeight.w500),
                ),
              ),
              const SizedBox(width: 4),
              Icon(AppIcons.swap, size: 14, color: scheme.primary),
          ],
        ),
      ),
    );
  }
}

/// "切换主机": 本机, saved SSH hosts and the DSH Remote account's hosts, each
/// with its state; picking one makes it active. [onManage] opens the remote
/// page.
Future<void> showHostSheet(BuildContext context, {required VoidCallback onManage}) {
  unawaited(ProviderScope.containerOf(context, listen: false).read(hostsProvider.notifier).ready);
  return showAppSheet<void>(context, isScrollControlled: true, builder: (sheet) => HostSheet(onManage: onManage));
}

class HostSheet extends ConsumerWidget {
  const HostSheet({super.key, required this.onManage});

  final VoidCallback onManage;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.l10n;
    final active = ref.watch(activeHostProvider);
    final ssh = ref.watch(hostsProvider.select((s) => s.ssh));
    final computers = ref.watch(computersProvider.select((s) => s.computers));
    final onThisComputer = ref.watch(thisHostPlaceProvider) != null;
    final account = ref.watch(relayAccountProvider).value;
    final relayHosts = account?.signedIn == true ? account!.hosts : const <RelayHost>[];
    final companion = ref.watch(slimModeProvider.select((s) => s.shows(SlimFeature.companion)));

    Future<void> pick(HostRef host) async {
      if (host == active) {
        Navigator.of(context).pop();
        return;
      }
      final navigator = Navigator.of(context);
      final ok = await activateHost(context, ref, host);
      if (ok && navigator.mounted) navigator.pop();
    }

    // 本机 without its runtime: the row installs it, and switches to it once
    // installed (leaving the install page keeps the current host). A build
    // without the runtime has no 本机 row at all.
    final localMissing = ref.watch(localRuntimeProvider.select((s) => s.status.runtimeMissing));
    final localAvailable = ref.watch(localRuntimeProvider.select((s) => s.available));
    void installLocal() {
      final navigator = Navigator.of(context);
      navigator.pop();
      unawaited(navigator.push(MaterialPageRoute<void>(builder: (_) => const LocalInstallPage(useWhenDone: true))));
    }

    return SafeArea(
      top: false,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * 0.8),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SheetTitleBar(l10n.remoteSwitchHost),
              SheetGroup(
                margin: const EdgeInsets.fromLTRB(SheetTitleBar.inset, 0, SheetTitleBar.inset, 12),
                children: [
                  if (localAvailable)
                    _HostRow(
                      host: HostRef.local,
                      title: l10n.commonThisPhone,
                      subtitle: l10n.remoteThisPhoneDsh,
                      active: active.isLocal,
                      onTap: localMissing ? installLocal : () => pick(HostRef.local),
                    ),
                  if (onThisComputer)
                    _HostRow(
                      host: HostRef.thisComputer,
                      title: l10n.computerThisComputer,
                      subtitle: '',
                      active: active.isThisComputer,
                      onTap: () => pick(HostRef.thisComputer),
                    ),
                  for (final c in computers)
                    _HostRow(
                      host: HostRef.computer(c.id),
                      title: c.name,
                      subtitle: c.addresses.firstOrNull ?? '',
                      active: active == HostRef.computer(c.id),
                      onTap: () => pick(HostRef.computer(c.id)),
                    ),
                  for (final h in ssh)
                    _HostRow(
                      host: HostRef.ssh(h.id),
                      title: h.name,
                      subtitle: 'SSH · ${h.address}',
                      active: active == HostRef.ssh(h.id),
                      onTap: () => pick(HostRef.ssh(h.id)),
                    ),
                  for (final h in relayHosts)
                    _HostRow(
                      host: HostRef.relay(h.id, name: h.name),
                      title: h.name,
                      subtitle: h.platform == null
                          ? l10n.remoteRemoteLabel
                          : l10n.remoteRemotePlatform(RelayHost.platformLabel(h.platform!)),
                      active: active == HostRef.relay(h.id),
                      relay: h,
                      onTap: () => pick(HostRef.relay(h.id, name: h.name)),
                    ),
                ],
              ),
              if (relayHosts.length > 1)
                Padding(
                  padding: const EdgeInsets.fromLTRB(SheetTitleBar.inset + 8, 0, SheetTitleBar.inset + 8, 12),
                  child: Text(
                    l10n.remoteRelaySwitchWarning,
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(color: DshColors.of(context).textTertiary),
                  ),
                ),
              const AgentBackendSection(),
              SheetGroup(
                margin: const EdgeInsets.fromLTRB(SheetTitleBar.inset, 0, SheetTitleBar.inset, 12),
                children: [
                  // The hive is a tap from the drawer: all the agents of all Hosts, and their rooms.
                  if (!isDesktop) const HiveEntryTile(),
                  if (companion)
                    SettingsTile(
                      icon: AppIcons.pet,
                      tinted: false,
                      title: l10n.companionTitle,
                      subtitle: l10n.companionEntrySubtitle,
                      onTap: () {
                        final navigator = Navigator.of(context);
                        navigator.pop();
                        unawaited(
                          navigator.push(MaterialPageRoute<void>(builder: (_) => const CompanionPage(sections: true))),
                        );
                      },
                    ),
                  SettingsTile(
                    icon: ssh.isEmpty && relayHosts.isEmpty && computers.isEmpty ? AppIcons.add : AppIcons.configure,
                    tinted: false,
                    title: ssh.isEmpty && relayHosts.isEmpty && computers.isEmpty
                        ? l10n.remoteConnectComputer
                        : l10n.remoteManageHosts,
                    subtitle: ssh.isEmpty && relayHosts.isEmpty && computers.isEmpty
                        ? l10n.remoteConnectionMethods
                        : null,
                    onTap: () {
                      Navigator.of(context).pop();
                      onManage();
                    },
                  ),
                ],
              ),
              const SizedBox(height: 4),
            ],
          ),
        ),
      ),
    );
  }
}

class _HostRow extends ConsumerWidget {
  const _HostRow({
    required this.host,
    required this.title,
    required this.subtitle,
    required this.active,
    required this.onTap,
    this.relay,
  });

  final HostRef host;
  final String title;
  final String subtitle;
  final bool active;
  final VoidCallback onTap;
  final RelayHost? relay;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final scheme = Theme.of(context).colorScheme;
    // Live state for 本机 and the active remote host; presence for relay
    // hosts; nothing for idle SSH hosts (connecting just to show a dot
    // would cost a login).
    final HostStatusView? view = host.isLocal || active
        ? watchHostStatus(ref, host)
        : relay != null
        ? HostStatusView.ofRelayHost(relay!)
        : null;
    return Semantics(
      key: ValueKey('host-row-${host.kind.name}-${host.id}'),
      selected: active,
      inMutuallyExclusiveGroup: true,
      child: SettingsTile(
        icon: hostKindIcon(host.kind),
        tinted: false,
        title: title,
        subtitle: subtitle,
        onTap: onTap,
        value: view == null
            ? null
            : Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  AnimatedStatusDot(tone: view.tone, size: 7),
                  const SizedBox(width: 6),
                  Text(view.label),
                ],
              ),
        trailing: active ? Icon(AppIcons.selected, size: 20, color: scheme.primary) : const SizedBox(width: 20),
      ),
    );
  }
}
