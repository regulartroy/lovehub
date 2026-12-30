import 'package:flutter/material.dart';

import '../kiosk/kiosk_route.dart';
import '../screens/dashboard_screen.dart';

enum DashboardChoice { dashboard, kiosk }

/// A bottom sheet on phones and a menu anchored to the button on wide screens.
Future<DashboardChoice?> pickDashboardChoice(BuildContext context) {
  final navigator = Navigator.of(context);
  if (MediaQuery.sizeOf(context).width < 700) {
    return showModalBottomSheet<DashboardChoice>(
      context: context,
      useSafeArea: true,
      showDragHandle: true,
      isScrollControlled: true,
      backgroundColor: Colors.white,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      builder: (sheetContext) => SafeArea(
        top: false,
        child: SingleChildScrollView(
          key: const Key('dashboard-chooser-sheet'),
          padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                child: Text(
                  'Choose a display',
                  style: Theme.of(sheetContext).textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              for (final choice in DashboardChoice.values)
                Material(
                  type: MaterialType.transparency,
                  child: _ChoiceContent(
                    key: ValueKey('dashboard-choice-${choice.name}'),
                    choice: choice,
                    onTap: () => Navigator.of(sheetContext).pop(choice),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  final overlay = navigator.overlay!.context.findRenderObject()! as RenderBox;
  final box = context.findRenderObject() as RenderBox?;
  final rect = box != null && box.hasSize
      ? Rect.fromPoints(
          box.localToGlobal(Offset.zero, ancestor: overlay),
          box.localToGlobal(
            box.size.bottomRight(Offset.zero),
            ancestor: overlay,
          ),
        )
      : Rect.fromCenter(
          center: overlay.size.center(Offset.zero),
          width: 0,
          height: 0,
        );

  return showGeneralDialog<DashboardChoice>(
    context: context,
    barrierDismissible: true,
    barrierLabel: MaterialLocalizations.of(context).modalBarrierDismissLabel,
    barrierColor: Colors.black12,
    transitionDuration: const Duration(milliseconds: 120),
    pageBuilder: (menuContext, animation, secondaryAnimation) {
      return CustomSingleChildLayout(
        key: const Key('dashboard-chooser-menu'),
        delegate: _ChooserMenuLayout(rect),
        child: Material(
          color: Colors.white,
          elevation: 6,
          borderRadius: BorderRadius.circular(16),
          clipBehavior: Clip.antiAlias,
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(6),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (final choice in DashboardChoice.values)
                  _ChoiceContent(
                    key: ValueKey('dashboard-choice-${choice.name}'),
                    choice: choice,
                    onTap: () => Navigator.of(menuContext).pop(choice),
                  ),
              ],
            ),
          ),
        ),
      );
    },
    transitionBuilder: (context, animation, secondaryAnimation, child) =>
        FadeTransition(opacity: animation, child: child),
  );
}

class _ChooserMenuLayout extends SingleChildLayoutDelegate {
  const _ChooserMenuLayout(this.anchor);

  final Rect anchor;

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) {
    return BoxConstraints(
      maxWidth: (constraints.maxWidth - 16).clamp(0.0, double.infinity),
      maxHeight: (constraints.maxHeight - 16).clamp(0.0, double.infinity),
    ).tighten(width: (constraints.maxWidth - 16).clamp(0.0, 320.0));
  }

  @override
  Offset getPositionForChild(Size size, Size childSize) {
    final top = anchor.center.dy > size.height / 2
        ? anchor.top - childSize.height - 8
        : anchor.bottom + 8;
    final left = anchor.center.dx > size.width / 2
        ? anchor.right - childSize.width
        : anchor.left;
    return Offset(
      left.clamp(
        8.0,
        (size.width - childSize.width - 8).clamp(8.0, double.infinity),
      ),
      top.clamp(
        8.0,
        (size.height - childSize.height - 8).clamp(8.0, double.infinity),
      ),
    );
  }

  @override
  bool shouldRelayout(_ChooserMenuLayout oldDelegate) =>
      oldDelegate.anchor != anchor;
}

Future<void> showDashboardChooser(
  BuildContext context, {
  required List<MapEntry<String, dynamic>> visibleHubs,
  bool closeDrawer = false,
  @visibleForTesting WidgetBuilder? dashboardBuilder,
}) async {
  final navigator = Navigator.of(context);
  final scaffold = closeDrawer ? Scaffold.maybeOf(context) : null;
  final choice = await pickDashboardChoice(context);
  if (choice == null || !navigator.mounted) return;

  if (scaffold != null && scaffold.mounted) {
    if (scaffold.isEndDrawerOpen) scaffold.closeEndDrawer();
    if (scaffold.isDrawerOpen) scaffold.closeDrawer();
  }

  if (choice == DashboardChoice.kiosk) {
    await navigator.pushNamed(kKioskRouteName, arguments: kKioskFromApp);
  } else {
    await navigator.push(
      MaterialPageRoute<void>(
        builder:
            dashboardBuilder ??
            (_) => DashboardScreen(visibleHubs: visibleHubs),
      ),
    );
  }
}

/// Dashboard shortcut on the Home feed.
class DashboardChooserButton extends StatelessWidget {
  const DashboardChooserButton({
    super.key,
    required this.visibleHubs,
    this.dashboardBuilder,
  });

  final List<MapEntry<String, dynamic>> visibleHubs;
  final WidgetBuilder? dashboardBuilder;

  @override
  Widget build(BuildContext context) {
    return FloatingActionButton(
      backgroundColor: Colors.black,
      foregroundColor: Colors.white,
      elevation: 4,
      tooltip: 'Open Dashboard',
      onPressed: () => showDashboardChooser(
        context,
        visibleHubs: visibleHubs,
        dashboardBuilder: dashboardBuilder,
      ),
      child: const Icon(Icons.tv),
    );
  }
}

class _ChoiceContent extends StatelessWidget {
  const _ChoiceContent({super.key, required this.choice, this.onTap});

  final DashboardChoice choice;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final dashboard = choice == DashboardChoice.dashboard;
    final color = dashboard ? Colors.purple : Colors.teal;
    return ListTile(
      onTap: onTap,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      minTileHeight: 68,
      leading: CircleAvatar(
        backgroundColor: color.withValues(alpha: 0.12),
        foregroundColor: color,
        child: Icon(dashboard ? Icons.tv : Icons.tablet_mac_rounded),
      ),
      title: Text(
        dashboard ? 'Dashboard' : 'Kiosk',
        style: const TextStyle(
          color: Colors.black87,
          fontWeight: FontWeight.w700,
        ),
      ),
      subtitle: Text(
        dashboard
            ? 'Schedule, photos and more'
            : 'Agenda, weather and music',
        style: const TextStyle(color: Colors.black54),
      ),
      trailing: const Icon(Icons.chevron_right, color: Colors.black45),
    );
  }
}
