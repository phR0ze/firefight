import 'package:flutter/gestures.dart' show kTouchSlop;
import 'package:material_ui/material_ui.dart';

import '../api/admin_api.dart';
import '../api/stores.dart';
import '../models.dart';
import '../theme.dart';
import '../widgets/task_card.dart';
import 'adjust_panel.dart';
import 'deck_page.dart';

extension BulkOpIcon on BulkOp {
  IconData get icon => switch (this) {
    BulkOp.start => Icons.play_arrow_rounded,
    BulkOp.pause => Icons.pause_rounded,
    BulkOp.reset => Icons.restart_alt_rounded,
  };
}

/// Icon for an operation as an action, e.g. in the deck's all-hosts menu. Host card buttons
/// show state instead: see [_StateLook].
extension HostOpIcon on HostOp {
  IconData get icon => switch (this) {
    HostOp.login => Icons.login_rounded,
    HostOp.logout => Icons.logout_rounded,
    HostOp.lock => Icons.lock_rounded,
    HostOp.unlock => Icons.lock_open_rounded,
    HostOp.shutdown => Icons.power_settings_new_rounded,
  };
}

/// How a host card's session or screen button looks. Its icon and colour show the host's
/// current state, not the action a tap takes; the tooltip adds that.
typedef _StateLook = ({IconData icon, Color color, String state});

_StateLook _sessionLook(ScreenState? screen) => screen?.loggedIn ?? false
    ? (icon: Icons.person_rounded, color: Palette.green, state: 'Logged in')
    : (icon: Icons.person_off_rounded, color: Palette.muted, state: 'Logged out');

_StateLook _screenLook(ScreenState? screen) => switch (screen) {
  ScreenState(loggedIn: true, locked: true) => (icon: Icons.lock_rounded, color: Palette.amber, state: 'Locked'),
  ScreenState(loggedIn: true) => (icon: Icons.lock_open_rounded, color: Palette.green, state: 'Unlocked'),
  _ => (icon: Icons.no_encryption_rounded, color: Palette.muted, state: 'Nobody logged in'),
};

/// Sizes on the hosts panel. `slot` is the square each card button sits in, so the card's two
/// rows of buttons line up in columns. Touch screens get bigger text, more room and Material's
/// 48dp minimum touch target.
typedef _Metrics = ({double icon, double slot, double title, double text, double label, double padding, double gap});

_Metrics _metrics(BuildContext context) => switch (Theme.of(context).platform) {
  TargetPlatform.android ||
  TargetPlatform.iOS => (icon: 26, slot: 48, title: 18, text: 15, label: 13, padding: 18, gap: 16),
  _ => (icon: 23, slot: 34, title: 14, text: 12, label: 11, padding: 14, gap: 12),
};

class _CardButton extends StatelessWidget {
  const _CardButton({required this.icon, required this.tooltip, required this.color, required this.onPressed});
  final IconData icon;
  final String tooltip;
  final Color color;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    final size = _metrics(context);
    return IconButton(
      tooltip: tooltip,
      onPressed: onPressed,
      icon: Icon(icon),
      iconSize: size.icon,
      color: color,
      padding: EdgeInsets.zero,
      constraints: BoxConstraints.tightFor(width: size.slot, height: size.slot),
      style: IconButton.styleFrom(tapTargetSize: MaterialTapTargetSize.shrinkWrap),
    );
  }
}

/// How long the shutdown button has to be held.
const holdToShutDown = Duration(seconds: 1);

/// A card button that fires only once held for [holdToShutDown], filling a ring around its icon
/// meanwhile, so a stray tap can't trigger it. A short tap just shows its tooltip, which says to
/// hold it. Pointer events are read directly, so the tooltip's own long press doesn't cancel the hold.
class _HoldButton extends StatefulWidget {
  const _HoldButton({required this.icon, required this.label, required this.color, required this.onHeld});
  final IconData icon;

  /// What the button does, e.g. "Shut down".
  final String label;
  final Color color;
  final VoidCallback? onHeld;

  @override
  State<_HoldButton> createState() => _HoldButtonState();
}

class _HoldButtonState extends State<_HoldButton> with SingleTickerProviderStateMixin {
  late final _hold = AnimationController(vsync: this, duration: holdToShutDown)..addStatusListener(_done);
  final _tooltip = GlobalKey<TooltipState>();
  Offset? _down;

  @override
  void dispose() {
    _hold.dispose();
    super.dispose();
  }

  void _done(AnimationStatus status) {
    if (status != AnimationStatus.completed) return;
    _down = null;
    _hold.reset();
    widget.onHeld?.call();
  }

  void _start(PointerDownEvent e) {
    if (widget.onHeld == null) return;
    _down = e.localPosition;
    _hold.forward(from: 0);
  }

  /// Let go early, or moved off (e.g. scrolling the list): no shutdown.
  void _cancel({bool hint = false}) {
    if (_down == null) return;
    _down = null;
    _hold.reset();
    if (hint) _tooltip.currentState?.ensureTooltipVisible();
  }

  @override
  Widget build(BuildContext context) {
    final m = _metrics(context);
    final enabled = widget.onHeld != null;
    final color = enabled ? widget.color : Theme.of(context).disabledColor;
    return Tooltip(
      key: _tooltip,
      message: enabled ? 'Hold to ${widget.label.toLowerCase()}' : widget.label,
      child: Listener(
        onPointerDown: _start,
        onPointerMove: (e) {
          if (_down case final down? when (e.localPosition - down).distance > kTouchSlop) _cancel();
        },
        onPointerUp: (_) => _cancel(hint: true),
        onPointerCancel: (_) => _cancel(),
        child: MouseRegion(
          cursor: enabled ? SystemMouseCursors.click : MouseCursor.defer,
          child: SizedBox.square(
            dimension: m.slot,
            child: Stack(
              alignment: Alignment.center,
              children: [
                AnimatedBuilder(
                  animation: _hold,
                  builder: (_, _) => _hold.value == 0
                      ? const SizedBox.shrink()
                      : SizedBox.square(
                          dimension: m.slot - 8,
                          child: CircularProgressIndicator(
                            value: _hold.value,
                            strokeWidth: 3,
                            color: widget.color,
                            backgroundColor: widget.color.withValues(alpha: 0.2),
                          ),
                        ),
                ),
                Icon(widget.icon, size: m.icon, color: color),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Side panel listing hosts: pending ones to approve, approved ones as drop targets.
class HostsPanel extends StatelessWidget {
  const HostsPanel({super.key, required this.store, required this.api});
  final DeckStore store;
  final AdminApi api;

  @override
  Widget build(BuildContext context) {
    final pending = store.hosts.values.where((c) => c.status == HostStatus.pending).toList();
    final approved = store.hosts.values.where((c) => c.status == HostStatus.approved).toList()
      ..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
    final m = _metrics(context);
    return ColoredBox(
      color: Palette.panel,
      child: ListView(
        padding: const EdgeInsets.all(20),
        children: [
          const _SectionTitle('HOSTS', hint: 'Drag a task onto a host to assign it'),
          if (approved.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 12),
              child: Text(
                'No hosts yet. Start firefight-agent on a machine and approve it here.',
                style: TextStyle(color: Palette.muted, fontSize: m.text + 1),
              ),
            ),
          for (final c in approved) HostCard(host: c, store: store, api: api),
          if (pending.isNotEmpty) ...[
            const SizedBox(height: 12),
            const _SectionTitle('AWAITING APPROVAL', hint: 'Approve only machines you recognise'),
            for (final c in pending) _PendingCard(host: c, api: api),
          ],
        ],
      ),
    );
  }
}

class _SectionTitle extends StatelessWidget {
  const _SectionTitle(this.text, {required this.hint});
  final String text;
  final String hint;

  @override
  Widget build(BuildContext context) {
    final m = _metrics(context);
    return Padding(
      padding: EdgeInsets.only(bottom: m.gap),
      child: Tooltip(
        message: hint,
        child: Text(
          text,
          style: TextStyle(color: Palette.muted, fontSize: m.label, letterSpacing: 1),
        ),
      ),
    );
  }
}

class _OnlineDot extends StatelessWidget {
  const _OnlineDot(this.online);
  final bool online;

  @override
  Widget build(BuildContext context) => Tooltip(
    message: online ? 'online' : 'offline',
    child: Icon(Icons.circle, size: 9, color: online ? Palette.green : Palette.slate),
  );
}

class _PendingCard extends StatelessWidget {
  const _PendingCard({required this.host, required this.api});
  final HostView host;
  final AdminApi api;

  @override
  Widget build(BuildContext context) {
    final m = _metrics(context);
    return Container(
      margin: EdgeInsets.only(bottom: m.gap),
      padding: EdgeInsets.all(m.padding),
      decoration: BoxDecoration(
        color: Palette.card,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: Palette.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              _OnlineDot(host.online),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  host.name,
                  style: TextStyle(fontSize: m.title, fontWeight: FontWeight.w600),
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            '${host.hostname} · ${host.id.substring(0, 8)}',
            style: TextStyle(color: Palette.muted, fontSize: m.text),
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(
                child: FilledButton(
                  onPressed: () => guard(context, () => api.approveHost(host.id)),
                  child: const Text('Approve'),
                ),
              ),
              const SizedBox(width: 8),
              OutlinedButton(
                onPressed: () => guard(context, () => api.removeHost(host.id)),
                child: const Text('Reject'),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class HostCard extends StatelessWidget {
  const HostCard({super.key, required this.host, required this.store, required this.api});
  final HostView host;
  final DeckStore store;
  final AdminApi api;

  Future<void> _rename(BuildContext context) async {
    final ctrl = TextEditingController(text: host.name);
    final name = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Rename host'),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          // The server's limit on host names.
          maxLength: 64,
          onSubmitted: (v) => Navigator.pop(ctx, v),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(ctx, ctrl.text), child: const Text('Save')),
        ],
      ),
    );
    if (name != null && name.trim().isNotEmpty && context.mounted) {
      await guard(context, () => api.renameHost(host.id, name.trim()));
    }
  }

  /// Checklist of every task, for assigning without drag-and-drop (phones).
  Future<void> _assign(BuildContext context) async {
    final ids = await showModalBottomSheet<List<String>>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (_) => AssignSheet(host: host, tasks: store.tasks.values.toList()),
    );
    if (ids != null && context.mounted) await guard(context, () => api.setAssignments(host.id, ids));
  }

  Future<void> _remove(BuildContext context) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('Remove "${host.name}"?'),
        content: const Text('Its credentials are revoked. If the agent keeps running it will ask to pair again.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Palette.red),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Remove'),
          ),
        ],
      ),
    );
    if (ok == true && context.mounted) await guard(context, () => api.removeHost(host.id));
  }

  Widget _taskButton(BuildContext context, BulkOp op) => _CardButton(
    icon: op.icon,
    tooltip: "${op.label} this host's tasks",
    color: op == BulkOp.start ? Palette.amber : Palette.text,
    onPressed: op.appliesToAny(host.assignedTasks, store.tasks, (id) => store.runFor(host.id, id))
        ? () => guard(context, () => api.bulkHost(host.id, op))
        : null,
  );

  VoidCallback? _send(BuildContext context, HostOp op) =>
      host.canDo(op) ? () => guard(context, () => api.hostOp(host.id, op)) : null;

  /// A button showing the host's state as [look], which runs [op] when tapped.
  Widget _stateButton(BuildContext context, HostOp op, _StateLook look) {
    final send = _send(context, op);
    return _CardButton(
      icon: look.icon,
      tooltip: send == null ? look.state : '${look.state} — ${op.label.toLowerCase()}',
      color: look.color,
      onPressed: send,
    );
  }

  @override
  Widget build(BuildContext context) {
    final screen = host.screen;
    final m = _metrics(context);
    final running = BulkOp.pause.appliesToAny(host.assignedTasks, store.tasks, (id) => store.runFor(host.id, id));
    return DragTarget<String>(
      onWillAcceptWithDetails: (d) => !host.assignedTasks.contains(d.data),
      onAcceptWithDetails: (d) => guard(context, () => api.setAssignments(host.id, [...host.assignedTasks, d.data])),
      builder: (context, candidates, _) {
        final hovering = candidates.isNotEmpty;
        return AnimatedContainer(
          duration: const Duration(milliseconds: 120),
          margin: EdgeInsets.only(bottom: m.gap),
          padding: EdgeInsets.all(m.padding),
          decoration: BoxDecoration(
            color: hovering ? const Color(0xFF2A2412) : Palette.card,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: hovering ? Palette.amber : Palette.border),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  _OnlineDot(host.online),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      host.name,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: m.title, fontWeight: FontWeight.w600),
                    ),
                  ),
                  // Pause while any of the host's tasks run, otherwise start.
                  _taskButton(context, running ? BulkOp.pause : BulkOp.start),
                  _taskButton(context, BulkOp.reset),
                  PopupMenuButton<String>(
                    tooltip: 'More',
                    padding: EdgeInsets.zero,
                    iconSize: m.icon - 3,
                    style: IconButton.styleFrom(
                      fixedSize: Size.square(m.slot),
                      minimumSize: Size.square(m.slot),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    icon: const Icon(Icons.more_vert, color: Palette.muted),
                    onSelected: (v) => switch (v) {
                      'assign' => _assign(context),
                      'rename' => _rename(context),
                      _ => _remove(context),
                    },
                    itemBuilder: (_) => const [
                      PopupMenuItem(value: 'assign', child: Text('Assign tasks…')),
                      PopupMenuItem(value: 'rename', child: Text('Rename')),
                      PopupMenuItem(value: 'remove', child: Text('Remove')),
                    ],
                  ),
                ],
              ),
              Row(
                children: [
                  Expanded(
                    child: Text(
                      host.hostname,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(color: Palette.muted, fontSize: m.text),
                    ),
                  ),
                  _stateButton(context, screen?.loggedIn ?? false ? HostOp.logout : HostOp.login, _sessionLook(screen)),
                  _stateButton(context, screen?.locked ?? false ? HostOp.unlock : HostOp.lock, _screenLook(screen)),
                  _HoldButton(
                    icon: HostOp.shutdown.icon,
                    label: HostOp.shutdown.label,
                    color: Palette.red,
                    onHeld: _send(context, HostOp.shutdown),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              if (host.assignedTasks.isEmpty)
                Text(
                  hovering ? 'Drop to assign' : 'No tasks assigned',
                  style: TextStyle(color: Palette.muted, fontSize: m.text),
                ),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  for (final id in host.assignedTasks) _TaskChip(host: host, taskId: id, store: store, api: api),
                ],
              ),
              if (host.lastResult case final r?) _LastResult(result: r, taskName: store.tasks[r.taskId]?.name),
            ],
          ),
        );
      },
    );
  }
}

/// One of a host's tasks on its card. Tapping it opens a panel to adjust the task for
/// this host only; the delete button unassigns it.
class _TaskChip extends StatelessWidget {
  const _TaskChip({required this.host, required this.taskId, required this.store, required this.api});
  final HostView host;
  final String taskId;
  final DeckStore store;
  final AdminApi api;

  void _adjust(BuildContext context) {
    final box = context.findRenderObject()! as RenderBox;
    final overlay = Navigator.of(context, rootNavigator: true).overlay!.context.findRenderObject()! as RenderBox;
    final anchor = box.localToGlobal(Offset.zero, ancestor: overlay) & box.size;
    showAdjustPanel(context, anchor: anchor, store: store, api: api, hostId: host.id, taskId: taskId);
  }

  @override
  Widget build(BuildContext context) {
    final def = store.tasks[taskId];
    final run = store.runFor(host.id, taskId);
    final state = run?.state ?? RunState.idle;
    final firing = state == RunState.firing;
    final separate = store.hostRuns[host.id]?.containsKey(taskId) ?? false;
    return InputChip(
      label: _ChipLabel(
        name: def?.name ?? 'unknown',
        kind: def?.kind,
        run: run,
        separate: separate,
        serverNow: store.clock.now,
      ),
      tooltip: def == null ? null : 'Adjust this task on this host',
      onPressed: def == null ? null : () => _adjust(context),
      visualDensity: VisualDensity.compact,
      backgroundColor: const Color(0xFF20242C),
      side: BorderSide(color: firing ? Palette.amber : Palette.border),
      deleteButtonTooltipMessage: 'Unassign',
      onDeleted: () =>
          guard(context, () => api.setAssignments(host.id, host.assignedTasks.where((t) => t != taskId).toList())),
    );
  }
}

/// A task's name on a host card, plus the state and time left of the run the
/// host follows, whether its own copy or the shared one.
class _ChipLabel extends StatelessWidget {
  const _ChipLabel({
    required this.name,
    required this.kind,
    required this.run,
    required this.separate,
    required this.serverNow,
  });
  final String name;
  final TaskKind? kind;
  final TaskRun? run;

  /// Whether the host follows its own copy of the run rather than the shared one.
  final bool separate;
  final DateTime Function() serverNow;

  @override
  Widget build(BuildContext context) {
    final run = this.run;
    final m = _metrics(context);
    if (run == null) return Text(name, style: TextStyle(fontSize: m.text));
    final c = pillColors(run.state);
    return Tooltip(
      message: separate
          ? 'Running separately from other hosts (${run.state.name})'
          : 'In step with other hosts (${run.state.name})',
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(name, style: TextStyle(fontSize: m.text)),
          const SizedBox(width: 6),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
            decoration: BoxDecoration(color: c.bg, borderRadius: BorderRadius.circular(4)),
            child: Ticking(
              active: run.state == RunState.running,
              builder: (_) => Text(switch ((run.state, kind)) {
                (RunState.firing, _) => 'FIRING',
                (RunState.idle, AtTime(:final time)) => formatHm(time),
                _ => formatRemaining(run.remainingAt(serverNow())),
              }, style: TextStyle(color: c.fg, fontSize: m.label, fontFamily: monoFamily, fontWeight: FontWeight.w700)),
            ),
          ),
        ],
      ),
    );
  }
}

/// Bottom sheet listing every task with a checkbox; pops the chosen task ids
/// (in deck order) on Save.
class AssignSheet extends StatefulWidget {
  const AssignSheet({super.key, required this.host, required this.tasks});
  final HostView host;
  final List<TaskDef> tasks;

  @override
  State<AssignSheet> createState() => _AssignSheetState();
}

class _AssignSheetState extends State<AssignSheet> {
  late final Set<String> _selected = {...widget.host.assignedTasks};

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * 0.8),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
              child: Text(
                'Tasks for ${widget.host.name}',
                style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w600),
              ),
            ),
            if (widget.tasks.isEmpty)
              const Padding(
                padding: EdgeInsets.all(20),
                child: Text('No tasks yet.', style: TextStyle(color: Palette.muted)),
              ),
            Flexible(
              child: ListView(
                shrinkWrap: true,
                children: [
                  for (final t in widget.tasks)
                    CheckboxListTile(
                      value: _selected.contains(t.id),
                      onChanged: (on) => setState(() => on! ? _selected.add(t.id) : _selected.remove(t.id)),
                      title: Text(t.name),
                      subtitle: Text(t.subtitle, style: const TextStyle(color: Palette.muted, fontSize: 12)),
                      controlAffinity: ListTileControlAffinity.leading,
                    ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.all(16),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  OutlinedButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
                  const SizedBox(width: 10),
                  FilledButton(
                    onPressed: () => Navigator.pop(context, [
                      for (final t in widget.tasks)
                        if (_selected.contains(t.id)) t.id,
                    ]),
                    child: const Text('Save'),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _LastResult extends StatelessWidget {
  const _LastResult({required this.result, required this.taskName});
  final ActionResult result;
  final String? taskName;

  @override
  Widget build(BuildContext context) {
    final t = result.at.toLocal();
    final time = '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';
    final m = _metrics(context);
    return Padding(
      padding: const EdgeInsets.only(top: 10),
      child: Tooltip(
        message: result.message,
        child: Row(
          children: [
            Icon(
              result.ok ? Icons.check_circle_outline : Icons.error_outline,
              size: m.text + 2,
              color: result.ok ? Palette.green : Palette.red,
            ),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                result.fromHostOp ? '$time ${result.message}' : '$time ${taskName ?? 'test run'}: ${result.message}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(color: Palette.muted, fontSize: m.text),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
