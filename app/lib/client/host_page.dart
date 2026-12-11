import 'package:material_ui/material_ui.dart';

import '../api/stores.dart';
import '../models.dart';
import '../theme.dart';
import '../widgets/logo.dart';
import '../widgets/task_card.dart';

/// Display for a host machine: shows the tasks assigned to it by the server,
/// as reported by the local firefight-agent. The agent runs it and sets its port, so it
/// has no settings.
class HostPage extends StatefulWidget {
  const HostPage({super.key, required this.agentPort, this.onFiring});
  final int agentPort;

  /// Called when an assigned task set to focus on fire starts firing, e.g. to bring a
  /// tray-hidden window forward.
  final VoidCallback? onFiring;

  @override
  State<HostPage> createState() => _HostPageState();
}

/// Whether a run firing in [store] that is not among the [seen] runs belongs to a task set to
/// bring the display to the front.
@visibleForTesting
bool firingNeedsFocus(AgentStore store, Set<String> seen) {
  final focus = {
    for (final t in store.tasks)
      if (t.focusOnFire) t.id,
  };
  return store.runs.values.any(
    (r) => r.state == RunState.firing && !seen.contains(r.runId) && focus.contains(r.taskId),
  );
}

class _HostPageState extends State<HostPage> {
  late final store = AgentStore(port: widget.agentPort)
    ..addListener(_checkFiring)
    ..connect();

  /// Runs seen firing, so each run alerts once.
  final _firing = <String>{};

  void _checkFiring() {
    if (firingNeedsFocus(store, _firing)) widget.onFiring?.call();
    _firing
      ..clear()
      ..addAll([
        for (final r in store.runs.values)
          if (r.state == RunState.firing) r.runId,
      ]);
  }

  @override
  void dispose() {
    store.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: store,
      builder: (context, _) => Scaffold(
        body: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(28, 18, 20, 18),
              child: Row(
                children: [
                  const FirefightLogo(color: Palette.amber),
                  const SizedBox(width: 10),
                  Text(
                    store.name.isEmpty ? 'Firefight' : store.name,
                    style: const TextStyle(fontSize: 19, fontWeight: FontWeight.w600),
                  ),
                  const SizedBox(width: 16),
                  _StatusBadge(store: store),
                ],
              ),
            ),
            const Divider(height: 1),
            Expanded(child: _body()),
          ],
        ),
      ),
    );
  }

  Widget _body() {
    if (!store.connected) {
      return _Message(
        icon: Icons.link_off,
        title: 'firefight-agent is not running',
        detail: 'Start the agent on this machine (it listens on 127.0.0.1:${widget.agentPort}).',
      );
    }
    if (store.status == AgentStatus.pending) {
      return _Message(
        icon: Icons.hourglass_top,
        title: 'Waiting for approval',
        detail: 'Approve this machine in the control deck.\nHost id ${store.hostId?.substring(0, 8) ?? '…'}',
      );
    }
    if (store.tasks.isEmpty) {
      return const _Message(
        icon: Icons.inbox_outlined,
        title: 'No tasks assigned',
        detail: 'Drag a task onto this host in the control deck.',
      );
    }
    return LayoutBuilder(
      builder: (context, box) {
        // Fewer, bigger cards than the deck: this is meant to be read from a distance.
        final n = store.tasks.length;
        final columns = n == 1 ? 1 : (box.maxWidth / 520).floor().clamp(1, n);
        const gap = 24.0;
        final width = ((box.maxWidth - 56 - gap * (columns - 1)) / columns).clamp(300.0, 720.0);
        return SingleChildScrollView(
          padding: const EdgeInsets.all(28),
          child: Center(
            child: Wrap(
              spacing: gap,
              runSpacing: gap,
              alignment: WrapAlignment.center,
              children: [
                for (final def in store.tasks)
                  SizedBox(
                    width: width,
                    child: TaskCard(
                      def: def,
                      run: store.runs[def.id],
                      serverNow: store.clock.now,
                      ringSize: (width * 0.4).clamp(96.0, 240.0),
                    ),
                  ),
              ],
            ),
          ),
        );
      },
    );
  }
}

class _StatusBadge extends StatelessWidget {
  const _StatusBadge({required this.store});
  final AgentStore store;

  @override
  Widget build(BuildContext context) {
    final (color, text) = !store.connected
        ? (Palette.red, 'agent not running')
        : switch (store.status) {
            AgentStatus.approved => (Palette.green, 'connected'),
            AgentStatus.pending => (Palette.amber, 'pending approval'),
            AgentStatus.disconnected => (Palette.red, 'server unreachable'),
          };
    return Row(
      children: [
        Icon(Icons.circle, size: 9, color: color),
        const SizedBox(width: 6),
        Text(text, style: const TextStyle(color: Palette.muted, fontSize: 12)),
      ],
    );
  }
}

class _Message extends StatelessWidget {
  const _Message({required this.icon, required this.title, required this.detail});
  final IconData icon;
  final String title;
  final String detail;

  @override
  Widget build(BuildContext context) => Center(
    child: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, size: 40, color: Palette.muted),
        const SizedBox(height: 14),
        Text(title, style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w600)),
        const SizedBox(height: 6),
        Text(
          detail,
          textAlign: TextAlign.center,
          style: const TextStyle(color: Palette.muted),
        ),
      ],
    ),
  );
}
