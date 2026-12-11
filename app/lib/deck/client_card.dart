import 'package:flutter/gestures.dart' show kTouchSlop;
import 'package:material_ui/material_ui.dart';

import '../api/admin_api.dart';
import '../api/stores.dart';
import '../models.dart';
import '../theme.dart';
import '../widgets/timer_card.dart';
import 'adjust_panel.dart';
import 'deck_page.dart';

extension BulkOpIcon on BulkOp {
  IconData get icon => switch (this) {
    BulkOp.start => Icons.play_arrow_rounded,
    BulkOp.pause => Icons.pause_rounded,
    BulkOp.reset => Icons.restart_alt_rounded,
  };
}

extension ClientOpIcon on ClientOp {
  IconData get icon => switch (this) {
    ClientOp.login => Icons.login_rounded,
    ClientOp.logout => Icons.logout_rounded,
    ClientOp.lock => Icons.lock_rounded,
    ClientOp.unlock => Icons.lock_open_rounded,
    ClientOp.shutdown => Icons.power_settings_new_rounded,
  };

  /// Colour of this operation's button on a client card.
  Color get color => switch (this) {
    ClientOp.login => Palette.blue,
    ClientOp.lock => Palette.amber,
    ClientOp.shutdown => Palette.red,
    ClientOp.logout || ClientOp.unlock => Palette.text,
  };
}

/// Sizes on the clients panel. `slot` is the square each card button sits in, so the card's two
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

/// Side panel listing clients: pending ones to approve, approved ones as drop targets.
class ClientsPanel extends StatelessWidget {
  const ClientsPanel({super.key, required this.store, required this.api});
  final DeckStore store;
  final AdminApi api;

  @override
  Widget build(BuildContext context) {
    final pending = store.clients.values.where((c) => c.status == ClientStatus.pending).toList();
    final approved = store.clients.values.where((c) => c.status == ClientStatus.approved).toList()
      ..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
    final m = _metrics(context);
    return ColoredBox(
      color: Palette.panel,
      child: ListView(
        padding: const EdgeInsets.all(20),
        children: [
          const _SectionTitle('CLIENTS', hint: 'Drag a timer onto a client to assign it'),
          if (approved.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 12),
              child: Text(
                'No clients yet. Start firefight-agent on a machine and approve it here.',
                style: TextStyle(color: Palette.muted, fontSize: m.text + 1),
              ),
            ),
          for (final c in approved) ClientCard(client: c, store: store, api: api),
          if (pending.isNotEmpty) ...[
            const SizedBox(height: 12),
            const _SectionTitle('AWAITING APPROVAL', hint: 'Approve only machines you recognise'),
            for (final c in pending) _PendingCard(client: c, api: api),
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
  const _PendingCard({required this.client, required this.api});
  final ClientView client;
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
              _OnlineDot(client.online),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  client.name,
                  style: TextStyle(fontSize: m.title, fontWeight: FontWeight.w600),
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            '${client.hostname} · ${client.id.substring(0, 8)}',
            style: TextStyle(color: Palette.muted, fontSize: m.text),
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(
                child: FilledButton(
                  onPressed: () => guard(context, () => api.approveClient(client.id)),
                  child: const Text('Approve'),
                ),
              ),
              const SizedBox(width: 8),
              OutlinedButton(
                onPressed: () => guard(context, () => api.removeClient(client.id)),
                child: const Text('Reject'),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class ClientCard extends StatelessWidget {
  const ClientCard({super.key, required this.client, required this.store, required this.api});
  final ClientView client;
  final DeckStore store;
  final AdminApi api;

  Future<void> _rename(BuildContext context) async {
    final ctrl = TextEditingController(text: client.name);
    final name = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Rename client'),
        content: TextField(controller: ctrl, autofocus: true, onSubmitted: (v) => Navigator.pop(ctx, v)),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(ctx, ctrl.text), child: const Text('Save')),
        ],
      ),
    );
    if (name != null && name.trim().isNotEmpty && context.mounted) {
      await guard(context, () => api.renameClient(client.id, name.trim()));
    }
  }

  /// Checklist of every timer, for assigning without drag-and-drop (phones).
  Future<void> _assign(BuildContext context) async {
    final ids = await showModalBottomSheet<List<String>>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (_) => AssignSheet(client: client, timers: store.timers.values.toList()),
    );
    if (ids != null && context.mounted) await guard(context, () => api.setAssignments(client.id, ids));
  }

  Future<void> _remove(BuildContext context) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('Remove "${client.name}"?'),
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
    if (ok == true && context.mounted) await guard(context, () => api.removeClient(client.id));
  }

  Widget _timerButton(BuildContext context, BulkOp op) => _CardButton(
    icon: op.icon,
    tooltip: "${op.label} this client's timers",
    color: op == BulkOp.start ? Palette.amber : Palette.text,
    onPressed: op.appliesToAny(client.assignedTimers, store.timers, (id) => store.runFor(client.id, id))
        ? () => guard(context, () => api.bulkClient(client.id, op))
        : null,
  );

  Widget _opButton(BuildContext context, ClientOp op) {
    final send = client.canDo(op) ? () => guard(context, () => api.clientOp(client.id, op)) : null;
    if (op == ClientOp.shutdown) {
      return _HoldButton(icon: op.icon, label: op.label, color: op.color, onHeld: send);
    }
    return _CardButton(
      icon: op.icon,
      tooltip: switch (op) {
        ClientOp.lock || ClientOp.unlock => '${op.label} the screen',
        _ => op.label,
      },
      color: op.color,
      onPressed: send,
    );
  }

  @override
  Widget build(BuildContext context) {
    final screen = client.screen;
    final m = _metrics(context);
    final running = BulkOp.pause.appliesToAny(client.assignedTimers, store.timers, (id) => store.runFor(client.id, id));
    return DragTarget<String>(
      onWillAcceptWithDetails: (d) => !client.assignedTimers.contains(d.data),
      onAcceptWithDetails: (d) =>
          guard(context, () => api.setAssignments(client.id, [...client.assignedTimers, d.data])),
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
                  _OnlineDot(client.online),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      client.name,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: m.title, fontWeight: FontWeight.w600),
                    ),
                  ),
                  // Pause while any of the client's timers run, otherwise start.
                  _timerButton(context, running ? BulkOp.pause : BulkOp.start),
                  _timerButton(context, BulkOp.reset),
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
                      PopupMenuItem(value: 'assign', child: Text('Assign timers…')),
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
                      client.hostname,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(color: Palette.muted, fontSize: m.text),
                    ),
                  ),
                  _opButton(context, screen?.loggedIn ?? false ? ClientOp.logout : ClientOp.login),
                  _opButton(context, screen?.locked ?? false ? ClientOp.unlock : ClientOp.lock),
                  _opButton(context, ClientOp.shutdown),
                ],
              ),
              const SizedBox(height: 8),
              if (client.assignedTimers.isEmpty)
                Text(
                  hovering ? 'Drop to assign' : 'No timers assigned',
                  style: TextStyle(color: Palette.muted, fontSize: m.text),
                ),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  for (final id in client.assignedTimers)
                    _TimerChip(client: client, timerId: id, store: store, api: api),
                ],
              ),
              if (client.lastResult case final r?) _LastResult(result: r, timerName: store.timers[r.timerId]?.name),
            ],
          ),
        );
      },
    );
  }
}

/// One of a client's timers on its card. Tapping it opens a panel to adjust the timer for
/// this client only; the delete button unassigns it.
class _TimerChip extends StatelessWidget {
  const _TimerChip({required this.client, required this.timerId, required this.store, required this.api});
  final ClientView client;
  final String timerId;
  final DeckStore store;
  final AdminApi api;

  void _adjust(BuildContext context) {
    final box = context.findRenderObject()! as RenderBox;
    final overlay = Navigator.of(context, rootNavigator: true).overlay!.context.findRenderObject()! as RenderBox;
    final anchor = box.localToGlobal(Offset.zero, ancestor: overlay) & box.size;
    showAdjustPanel(context, anchor: anchor, store: store, api: api, clientId: client.id, timerId: timerId);
  }

  @override
  Widget build(BuildContext context) {
    final def = store.timers[timerId];
    final run = store.runFor(client.id, timerId);
    final state = run?.state ?? RunState.idle;
    final firing = state == RunState.firing;
    final separate = store.clientRuns[client.id]?.containsKey(timerId) ?? false;
    return InputChip(
      label: _ChipLabel(
        name: def?.name ?? 'unknown',
        kind: def?.kind,
        run: run,
        separate: separate,
        serverNow: store.clock.now,
      ),
      tooltip: def == null ? null : 'Adjust this timer on this client',
      onPressed: def == null ? null : () => _adjust(context),
      visualDensity: VisualDensity.compact,
      backgroundColor: const Color(0xFF20242C),
      side: BorderSide(color: firing ? Palette.amber : Palette.border),
      deleteButtonTooltipMessage: 'Unassign',
      onDeleted: () => guard(
        context,
        () => api.setAssignments(client.id, client.assignedTimers.where((t) => t != timerId).toList()),
      ),
    );
  }
}

/// A timer's name on a client card, plus the state and time left of the run the
/// client follows, whether its own copy or the shared one.
class _ChipLabel extends StatelessWidget {
  const _ChipLabel({
    required this.name,
    required this.kind,
    required this.run,
    required this.separate,
    required this.serverNow,
  });
  final String name;
  final TimerKind? kind;
  final TimerRun? run;

  /// Whether the client follows its own copy of the run rather than the shared one.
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
          ? 'Running separately from other clients (${run.state.name})'
          : 'In step with other clients (${run.state.name})',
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

/// Bottom sheet listing every timer with a checkbox; pops the chosen timer ids
/// (in deck order) on Save.
class AssignSheet extends StatefulWidget {
  const AssignSheet({super.key, required this.client, required this.timers});
  final ClientView client;
  final List<TimerDef> timers;

  @override
  State<AssignSheet> createState() => _AssignSheetState();
}

class _AssignSheetState extends State<AssignSheet> {
  late final Set<String> _selected = {...widget.client.assignedTimers};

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
                'Timers for ${widget.client.name}',
                style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w600),
              ),
            ),
            if (widget.timers.isEmpty)
              const Padding(
                padding: EdgeInsets.all(20),
                child: Text('No timers yet.', style: TextStyle(color: Palette.muted)),
              ),
            Flexible(
              child: ListView(
                shrinkWrap: true,
                children: [
                  for (final t in widget.timers)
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
                      for (final t in widget.timers)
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
  const _LastResult({required this.result, required this.timerName});
  final ActionResult result;
  final String? timerName;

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
                result.fromClientOp ? '$time ${result.message}' : '$time ${timerName ?? 'test run'}: ${result.message}',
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
