import 'package:flutter/material.dart';

import '../../kiosk/kiosk_link_launcher.dart';
import '../../kiosk/kiosk_media_state.dart';
import '../../kiosk/sonos_kiosk_service.dart';
import 'kiosk_media_controls.dart';
import '../../widgets/dashboard/dashboard_theme.dart';

const _sonosTint = Color(0xFFE0E0E0);

/// Sonos panel for the kiosk: one account per hub, groups/rooms with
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

  Future<void> _unlink() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text("Unlink this hub's Sonos?"),
        content: const Text(
          'This removes Sonos from this hub for every member. '
          'Any hub member can link an account again at any time.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Unlink'),
          ),
        ],
      ),
    );
    if (ok == true && mounted) await widget.service.unlink();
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
            'integration is registered. Any hub member will then be able '
            'to link a Sonos account for this hub.',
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
        if (link != null)
          Wrap(
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 4,
            children: [
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 12),
                child: Text(
                  link.accountLinked
                      ? 'Sonos: ${link.displayName == null || link.displayName!.isEmpty ? 'linked' : link.displayName}'
                      : 'Sonos: not linked',
                  key: const Key('kiosk-sonos-account'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: DashboardTheme.inkMuted,
                    fontSize: 12,
                  ),
                ),
              ),
              TextButton(
                key: const Key('kiosk-sonos-link'),
                onPressed: _linking ? null : _link,
                child: Text(
                  link.accountLinked
                      ? 'Change account'
                      : 'Link Sonos for this hub',
                ),
              ),
              if (link.accountLinked)
                TextButton(
                  key: const Key('kiosk-sonos-unlink'),
                  onPressed: _unlink,
                  child: const Text('Unlink'),
                ),
            ],
          ),
        if (!s.connected)
          Expanded(
            child: Center(
              child: Text(
                s.reason == 'reconnect' ? 'Sonos needs reconnecting.' : 'Link Sonos for this hub to control the speakers from here.',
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
        child: Text(
          'No Sonos speakers found.',
          style: TextStyle(color: DashboardTheme.inkMuted),
        ),
      );
    }
    final selected = s.groups.firstWhere(
      (g) => g.id == _selectedGroup,
      orElse: () =>
          s.groups.firstWhere((g) => g.isPlaying, orElse: () => s.groups.first),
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
          selected.track?.title.isNotEmpty == true
              ? selected.track!.title
              : 'Nothing playing',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(
            color: Colors.white,
            fontSize: 16,
            fontWeight: FontWeight.w700,
          ),
        ),
        if (selected.track != null)
          Text(
            selected.track!.artist,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
              color: DashboardTheme.inkMuted,
              fontSize: 13,
            ),
          ),
        Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            IconButton(
              key: const Key('kiosk-sonos-prev'),
              tooltip: 'Previous',
              onPressed: () => widget.service.previous(selected.id),
              icon: const Icon(
                Icons.skip_previous_rounded,
                color: Colors.white,
              ),
            ),
            IconButton(
              key: const Key('kiosk-sonos-play'),
              tooltip: selected.isPlaying ? 'Pause' : 'Play',
              onPressed: () => selected.isPlaying
                  ? widget.service.pause(selected.id)
                  : widget.service.play(selected.id),
              icon: Icon(
                selected.isPlaying
                    ? Icons.pause_circle_filled_rounded
                    : Icons.play_circle_fill_rounded,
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
            style: TextStyle(
              color: DashboardTheme.inkMuted,
              fontSize: 11,
              fontWeight: FontWeight.w800,
              letterSpacing: 1.2,
            ),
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
                  onPressed: () =>
                      widget.service.playFavorite(selected.id, f.id),
                ),
            ],
          ),
        ],
      ],
    );
  }
}
