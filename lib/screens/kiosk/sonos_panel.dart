import 'package:flutter/material.dart';

import '../../kiosk/kiosk_link_launcher.dart';
import '../../kiosk/kiosk_media_state.dart';
import '../../kiosk/sonos_kiosk_service.dart';
import 'kiosk_media_controls.dart';
import '../../widgets/dashboard/dashboard_theme.dart';

const _sonosTint = Color(0xFFE0E0E0);

/// Sonos panel for the kiosk: per-user linking, groups/rooms with
/// play/pause/skip/volume, and favourites. Shows a "not set up yet" state
/// until the Sonos developer credentials exist on the server.
class SonosPanel extends StatefulWidget {
  const SonosPanel({super.key, required this.service, required this.compact});

  final SonosKioskService service;
  final bool compact;

  @override
  State<SonosPanel> createState() => _SonosPanelState();
}

class _SonosPanelState extends State<SonosPanel> with WidgetsBindingObserver {
  String? _selectedGroup;
  bool _linking = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) widget.service.refresh();
  }

  Future<void> _link() async {
    setState(() => _linking = true);
    final url = await widget.service.startLink();
    if (!mounted) return;
    setState(() => _linking = false);
    if (url != null) openKioskLinkPage(url);
  }

  Future<void> _pickAccount(SonosLinkInfo link) async {
    final choice = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: DashboardTheme.surface,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Padding(
              padding: EdgeInsets.all(14),
              child: Text(
                'Which Sonos account should the kiosk use?',
                style: TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.w700),
              ),
            ),
            ListTile(
              leading: Icon(
                link.selectedUid == null ? Icons.radio_button_checked : Icons.radio_button_off,
                color: _sonosTint,
              ),
              title: const Text(
                'Whoever is signed in on the kiosk',
                style: TextStyle(color: Colors.white),
              ),
              onTap: () => Navigator.pop(ctx, ''),
            ),
            for (final m in link.members)
              ListTile(
                leading: Icon(
                  link.selectedUid == m.uid ? Icons.radio_button_checked : Icons.radio_button_off,
                  color: _sonosTint,
                ),
                title: Text(m.name, style: const TextStyle(color: Colors.white)),
                subtitle: Text(
                  m.linked ? 'Linked' : 'Not linked yet',
                  style: const TextStyle(color: DashboardTheme.inkMuted),
                ),
                onTap: () => Navigator.pop(ctx, m.uid),
              ),
          ],
        ),
      ),
    );
    if (choice == null) return;
    await widget.service.selectAccount(choice.isEmpty ? null : choice);
  }

  @override
  Widget build(BuildContext context) {
    return KioskControlErrorListener(
      errors: widget.service.controlErrors,
      child: StreamBuilder<SonosKioskState>(
        stream: widget.service.changes,
        initialData: widget.service.state,
        builder: (context, snap) {
          final s = snap.data ?? widget.service.state;
          return Container(
            padding: EdgeInsets.all(widget.compact ? 10 : 14),
            decoration: DashboardTheme.glassCard(tint: _sonosTint),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    const Icon(
                      Icons.speaker_rounded,
                      color: _sonosTint,
                      size: 18,
                    ),
                    const SizedBox(width: 6),
                    const Expanded(
                      child: Text(
                        'SONOS',
                        style: TextStyle(
                          color: _sonosTint,
                          fontSize: 13,
                          fontWeight: FontWeight.w800,
                          letterSpacing: 1.4,
                        ),
                      ),
                    ),
                    if (!s.configured)
                      Container(
                        key: const Key('kiosk-sonos-not-configured'),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 3,
                        ),
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(999),
                          border: Border.all(color: Colors.white24),
                        ),
                        child: const Text(
                          'NOT SET UP YET',
                          style: TextStyle(
                            color: Colors.white70,
                            fontSize: 9.5,
                            fontWeight: FontWeight.w800,
                          ),
                        ),
                      ),
                  ],
                ),
                const SizedBox(height: 8),
                Expanded(child: _body(s)),
              ],
            ),
          );
        },
      ),
    );
  }

  Widget _body(SonosKioskState s) {
    if (!s.configured) {
      return const Center(
        child: Padding(
          padding: EdgeInsets.all(12),
          child: Text(
            'Sonos control will appear here once the Sonos developer '
            'integration is registered. Each person will then be able to '
            'link their own Sonos account.',
            key: Key('kiosk-sonos-setup-message'),
            textAlign: TextAlign.center,
            style: TextStyle(color: DashboardTheme.inkMuted, fontSize: 13),
          ),
        ),
      );
    }
    final link = s.link;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                link == null
                    ? ''
                    : link.meLinked
                    ? 'Your Sonos: linked'
                    : 'Your Sonos: not linked',
                style: const TextStyle(color: DashboardTheme.inkMuted, fontSize: 12),
              ),
            ),
            if (link != null && !link.meLinked)
              TextButton(
                key: const Key('kiosk-sonos-link'),
                onPressed: _linking ? null : _link,
                child: const Text('Link my Sonos'),
              ),
            if (link != null && link.meLinked)
              TextButton(
                key: const Key('kiosk-sonos-unlink'),
                onPressed: widget.service.unlinkMine,
                child: const Text('Unlink'),
              ),
          ],
        ),
        if (link != null && link.members.isNotEmpty)
          TextButton.icon(
            key: const Key('kiosk-sonos-account-picker'),
            onPressed: () => _pickAccount(link),
            icon: const Icon(Icons.switch_account_rounded, size: 16),
            label: Text(
              link.selectedUid == null
                  ? 'Kiosk uses whoever is signed in'
                  : 'Kiosk uses ${link.accountName ?? 'a hub member'}',
            ),
          ),
        if (!s.connected)
          Expanded(
            child: Center(
              child: Text(
                s.reason == 'reconnect'
                    ? 'Sonos needs reconnecting.'
                    : link != null &&
                          !link.accountLinked &&
                          link.accountUid != null &&
                          link.accountUid != link.meUid
                    ? '${link.accountName ?? 'That person'} has not linked Sonos yet.'
                    : 'Link your Sonos to control the speakers from here.',
                textAlign: TextAlign.center,
                style: const TextStyle(color: Colors.white, fontSize: 14),
              ),
            ),
          )
        else
          Expanded(child: _groups(s)),
      ],
    );
  }

  Widget _groups(SonosKioskState s) {
    if (s.groups.isEmpty) {
      return const Center(
        child: Text('No Sonos speakers found.', style: TextStyle(color: DashboardTheme.inkMuted)),
      );
    }
    final selected = s.groups.firstWhere(
      (g) => g.id == _selectedGroup,
      orElse: () => s.groups.firstWhere((g) => g.isPlaying, orElse: () => s.groups.first),
    );
    return ListView(
      children: [
        Wrap(
          spacing: 6,
          runSpacing: 6,
          children: [
            for (final g in s.groups)
              ChoiceChip(
                key: Key('kiosk-sonos-group-${g.id}'),
                label: Text(g.name),
                selected: g.id == selected.id,
                onSelected: (_) => setState(() => _selectedGroup = g.id),
              ),
          ],
        ),
        const SizedBox(height: 8),
        Text(
          selected.track?.title.isNotEmpty == true ? selected.track!.title : 'Nothing playing',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.w700),
        ),
        if (selected.track != null)
          Text(
            selected.track!.artist,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(color: DashboardTheme.inkMuted, fontSize: 13),
          ),
        Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            IconButton(
              key: const Key('kiosk-sonos-prev'),
              tooltip: 'Previous',
              onPressed: () => widget.service.previous(selected.id),
              icon: const Icon(Icons.skip_previous_rounded, color: Colors.white),
            ),
            IconButton(
              key: const Key('kiosk-sonos-play'),
              tooltip: selected.isPlaying ? 'Pause' : 'Play',
              onPressed: () => selected.isPlaying
                  ? widget.service.pause(selected.id)
                  : widget.service.play(selected.id),
              icon: Icon(
                selected.isPlaying ? Icons.pause_circle_filled_rounded : Icons.play_circle_fill_rounded,
                color: Colors.white,
                size: 44,
              ),
            ),
            IconButton(
              key: const Key('kiosk-sonos-next'),
              tooltip: 'Next',
              onPressed: () => widget.service.next(selected.id),
              icon: const Icon(Icons.skip_next_rounded, color: Colors.white),
            ),
          ],
        ),
        KioskVolumeSlider(
          key: ValueKey(selected.id),
          sliderKey: const Key('kiosk-sonos-volume'),
          value: selected.volume ?? 0,
          enabled: selected.supportsVolume,
          disabledMessage: sonosVolumeDisabledMessage,
          onStart: () => widget.service.startVolumeDrag(selected.id),
          onPreview: (v) => widget.service.previewVolume(selected.id, v),
          onCommit: (v) => widget.service.setVolume(selected.id, v),
        ),
        if (s.favorites.isNotEmpty) ...[
          const SizedBox(height: 4),
          const Text(
            'FAVOURITES',
            style: TextStyle(color: DashboardTheme.inkMuted, fontSize: 11, fontWeight: FontWeight.w800, letterSpacing: 1.2),
          ),
          const SizedBox(height: 4),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              for (final f in s.favorites)
                ActionChip(
                  key: Key('kiosk-sonos-fav-${f.id}'),
                  avatar: const Icon(Icons.star_rounded, size: 16),
                  label: Text(f.name),
                  onPressed: () => widget.service.playFavorite(selected.id, f.id),
                ),
            ],
          ),
        ],
      ],
    );
  }
}
