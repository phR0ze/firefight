import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';

import '../api/admin_api.dart';
import '../api/stores.dart';
import '../models.dart';
import '../theme.dart';
import '../widgets/timer_card.dart';

/// Open the panel for adjusting one of a client's timers, for that client only, just below
/// [anchor] (global coordinates), or above it when there is no room below. It keeps clear of
/// the on-screen keyboard.
Future<void> showAdjustPanel(
  BuildContext context, {
  required Rect anchor,
  required DeckStore store,
  required AdminApi api,
  required String clientId,
  required String timerId,
}) => showGeneralDialog(
  context: context,
  barrierDismissible: true,
  barrierLabel: 'Close',
  barrierColor: Colors.black26,
  transitionDuration: const Duration(milliseconds: 120),
  pageBuilder: (context, _, _) => CustomSingleChildLayout(
    delegate: NextToAnchor(anchor, keyboard: MediaQuery.viewInsetsOf(context).bottom),
    child: AdjustPanel(store: store, api: api, clientId: clientId, timerId: timerId),
  ),
  transitionBuilder: (_, animation, _, child) => FadeTransition(opacity: animation, child: child),
);

/// Places a popup below [anchor], else above it, else as low as it fits, all within the space
/// the on-screen [keyboard] (its height) leaves free.
@visibleForTesting
class NextToAnchor extends SingleChildLayoutDelegate {
  NextToAnchor(this.anchor, {this.keyboard = 0});
  final Rect anchor;
  final double keyboard;
  static const _gap = 6.0;
  static const _margin = 8.0;

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) =>
      BoxConstraints.loose(constraints.biggest)
          .deflate(const EdgeInsets.all(_margin) + EdgeInsets.only(bottom: keyboard));

  @override
  Offset getPositionForChild(Size size, Size childSize) {
    final x = anchor.left.clamp(_margin, math.max(_margin, size.width - childSize.width - _margin)).toDouble();
    final bottom = size.height - keyboard - _margin;
    final below = anchor.bottom + _gap;
    final above = anchor.top - _gap - childSize.height;
    if (below + childSize.height <= bottom) return Offset(x, below);
    if (above >= _margin) return Offset(x, above);
    // Neither fits, e.g. with the keyboard up: cover the chip rather than hide behind the keyboard.
    return Offset(x, math.max(_margin, bottom - childSize.height));
  }

  @override
  bool shouldRelayout(NextToAnchor old) => old.anchor != anchor || old.keyboard != keyboard;
}

/// Steps, exact time, start/pause and reset for one client's run of a timer. Follows the store,
/// so it stays live, and closes itself if the timer or client goes away.
class AdjustPanel extends StatefulWidget {
  const AdjustPanel({super.key, required this.store, required this.api, required this.clientId, required this.timerId});
  final DeckStore store;
  final AdminApi api;
  final String clientId;
  final String timerId;

  @override
  State<AdjustPanel> createState() => _AdjustPanelState();
}

class _AdjustPanelState extends State<AdjustPanel> {
  final _field = TextEditingController();
  bool _editing = false;
  bool _busy = false;
  bool _closing = false;
  String? _error;

  @override
  void dispose() {
    _field.dispose();
    super.dispose();
  }

  Future<void> _op(String op, {int? secs}) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.api.controlClient(widget.clientId, widget.timerId, op, secs: secs);
    } on Object catch (e) {
      if (mounted) setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _startEditing(Duration left) {
    _field.text = formatClock(_roundUp(left));
    _field.selection = TextSelection(baseOffset: 0, extentOffset: _field.text.length);
    setState(() {
      _editing = true;
      _error = null;
    });
  }

  void _submit() {
    final d = parseTimeLeft(_field.text);
    if (d == null) {
      setState(() => _error = 'Type minutes, m:ss, h:mm:ss or e.g. 1h30m');
    } else if (d > maxTimeLeft) {
      setState(() => _error = 'At most ${formatClock(maxTimeLeft)}');
    } else {
      setState(() => _editing = false);
      _op('set', secs: d.inSeconds);
    }
  }

  void _close() {
    if (_closing) return;
    _closing = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) Navigator.of(context).maybePop();
    });
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: widget.store,
      builder: (context, _) {
        final store = widget.store;
        final def = store.timers[widget.timerId];
        final client = store.clients[widget.clientId];
        if (def == null || client == null || !client.assignedTimers.contains(widget.timerId)) {
          _close();
          return const SizedBox.shrink();
        }
        final run = store.runFor(widget.clientId, widget.timerId);
        final state = run?.state ?? RunState.idle;
        return Ticking(
          // Keep the countdown and the steps' limits current without retyping a time.
          active: state == RunState.running && !_editing,
          builder: (_) => _body(def, client, run, state, store.clock.now()),
        );
      },
    );
  }

  Widget _body(TimerDef def, ClientView client, TimerRun? run, RunState state, DateTime now) {
    final countdown = def.kind is Countdown;
    final firing = state == RunState.firing;
    final separate = widget.store.clientRuns[widget.clientId]?.containsKey(widget.timerId) ?? false;
    final left = run?.remainingAt(now) ?? Duration.zero;
    final canSet = countdown && !firing && !_busy;

    VoidCallback? step(int minutes) {
      final d = Duration(minutes: minutes.abs());
      final ok = minutes > 0 ? firing || countdown : countdown && (run?.canSubtract(d, now) ?? false);
      if (!ok || _busy) return null;
      return () => _op(minutes > 0 ? 'add' : 'subtract', secs: d.inSeconds);
    }

    return Material(
      color: Palette.panel,
      elevation: 12,
      shadowColor: Colors.black,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: const BorderSide(color: Palette.border),
      ),
      child: SizedBox(
        width: 264,
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          def.name,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 14),
                        ),
                        Text(
                          'on ${client.name} · ${separate ? 'separate' : 'in step'}',
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(color: Palette.muted, fontSize: 11),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 8),
                  StatusPill(state),
                ],
              ),
              const SizedBox(height: 10),
              _editing ? _timeField() : _timeDisplay(def, state, left, canSet),
              const SizedBox(height: 8),
              ClipRRect(
                borderRadius: BorderRadius.circular(2),
                child: LinearProgressIndicator(
                  value: run?.fractionAt(now) ?? 0,
                  minHeight: 4,
                  color: ringColor(state),
                  backgroundColor: Palette.track,
                ),
              ),
              const SizedBox(height: 10),
              if (firing)
                const Padding(
                  padding: EdgeInsets.only(bottom: 6),
                  child: Text('Snooze', style: TextStyle(color: Palette.muted, fontSize: 11)),
                ),
              Row(
                spacing: 6,
                children: [
                  for (final m in const [-5, -1, 1, 5])
                    Expanded(
                      child: _StepButton(label: '${m < 0 ? '−' : '+'}${m.abs()}m', onPressed: step(m)),
                    ),
                ],
              ),
              const Padding(padding: EdgeInsets.symmetric(vertical: 12), child: Divider()),
              Row(
                children: [
                  if (firing) ...[
                    const Spacer(),
                    FilledButton(onPressed: _busy ? null : () => _op('dismiss'), child: const Text('Dismiss')),
                  ] else ...[
                    Expanded(
                      child: _TextAction(
                        icon: Icons.restart_alt_rounded,
                        label: 'Reset',
                        tooltip: separate ? 'Back in step with other clients' : 'Back to the full time',
                        // An idle copy, e.g. with its time changed, can be put back in step.
                        onPressed: !_busy && (separate || state != RunState.idle) ? () => _op('reset') : null,
                      ),
                    ),
                    if (switch (state) {
                          RunState.idle => (Icons.play_arrow_rounded, countdown ? 'Start' : 'Arm', 'start'),
                          RunState.running when countdown => (Icons.pause_rounded, 'Pause', 'pause'),
                          RunState.paused => (Icons.play_arrow_rounded, 'Resume', 'resume'),
                          _ => null,
                        }
                        case (final icon, final label, final op)) ...[
                      const SizedBox(width: 6),
                      Expanded(
                        child: _TextAction(icon: icon, label: label, onPressed: _busy ? null : () => _op(op)),
                      ),
                    ],
                  ],
                ],
              ),
              if (_error case final e?)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text(e, style: const TextStyle(color: Palette.red, fontSize: 12)),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _timeDisplay(TimerDef def, RunState state, Duration left, bool canSet) {
    final text = switch ((state, def.kind)) {
      (RunState.firing, _) => 'FIRING',
      (RunState.idle, AtTime(:final time)) => formatHm(time),
      _ => formatClock(_roundUp(left)),
    };
    final box = Container(
      padding: const EdgeInsets.symmetric(vertical: 8),
      decoration: BoxDecoration(
        color: Palette.field,
        border: Border.all(color: Palette.border),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Text(
        text,
        textAlign: TextAlign.center,
        style: TextStyle(
          fontFamily: monoFamily,
          fontSize: 30,
          fontWeight: FontWeight.w700,
          color: state == RunState.firing ? Palette.amber : Palette.text,
        ),
      ),
    );
    if (!canSet) return box;
    return Tooltip(
      message: 'Click to type the time left',
      child: InkWell(
        key: const ValueKey('adjust-time'),
        borderRadius: BorderRadius.circular(10),
        onTap: () => _startEditing(left),
        child: box,
      ),
    );
  }

  void _cancelEditing() => setState(() {
    _editing = false;
    _error = null;
  });

  Widget _timeField() {
    final touch = switch (Theme.of(context).platform) {
      TargetPlatform.android || TargetPlatform.iOS => true,
      _ => false,
    };
    return CallbackShortcuts(
      // Escape backs out of typing rather than closing the panel.
      bindings: {const SingleActivator(LogicalKeyboardKey.escape): _cancelEditing},
      child: TextField(
        controller: _field,
        autofocus: true,
        textAlign: TextAlign.center,
        keyboardType: TextInputType.datetime,
        textInputAction: TextInputAction.done,
        style: const TextStyle(fontFamily: monoFamily, fontSize: 30, fontWeight: FontWeight.w700),
        decoration: InputDecoration(
          contentPadding: const EdgeInsets.symmetric(vertical: 8),
          hintText: 'mm:ss',
          // A phone's number pad has no letters, so units like 1h30m are desktop only.
          helperText: touch ? 'Minutes or m:ss, then ✓' : 'Enter to set, Esc to cancel',
          helperStyle: const TextStyle(color: Palette.muted, fontSize: 11),
          prefixIcon: IconButton(
            tooltip: 'Cancel',
            icon: const Icon(Icons.close_rounded, color: Palette.muted),
            onPressed: _cancelEditing,
          ),
          suffixIcon: IconButton(
            tooltip: 'Set time left',
            icon: const Icon(Icons.check_rounded, color: Palette.amber),
            onPressed: _submit,
          ),
        ),
        onSubmitted: (_) => _submit(),
      ),
    );
  }
}

/// Round up so the panel never shows 00:00 before the timer fires.
Duration _roundUp(Duration d) => Duration(seconds: (d.inMilliseconds / 1000).ceil());

class _StepButton extends StatelessWidget {
  const _StepButton({required this.label, required this.onPressed});
  final String label;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) => OutlinedButton(
    onPressed: onPressed,
    style: OutlinedButton.styleFrom(
      minimumSize: const Size(0, 36),
      padding: EdgeInsets.zero,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
    ),
    child: Text(
      label,
      style: const TextStyle(fontFamily: monoFamily, fontWeight: FontWeight.w600),
    ),
  );
}

class _TextAction extends StatelessWidget {
  const _TextAction({required this.icon, required this.label, required this.onPressed, this.tooltip});
  final IconData icon;
  final String label;
  final String? tooltip;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    final button = OutlinedButton.icon(
      onPressed: onPressed,
      icon: Icon(icon, size: 18),
      label: Text(label),
      style: OutlinedButton.styleFrom(
        minimumSize: const Size(0, 36),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
      ),
    );
    return tooltip == null ? button : Tooltip(message: tooltip, child: button);
  }
}
