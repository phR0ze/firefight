import 'dart:io' show Platform;

import 'package:material_ui/material_ui.dart';

import '../api/admin_api.dart';
import '../api/server_url.dart';
import '../api/stores.dart';
import '../models.dart';
import '../theme.dart';
import '../widgets/logo.dart';
import '../widgets/task_card.dart';
import 'host_card.dart';
import 'task_editor.dart';

/// Run an API call, surfacing failures as a snackbar.
Future<void> guard(BuildContext context, Future<void> Function() call) async {
  try {
    await call();
  } on Object catch (e) {
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('$e'), backgroundColor: Palette.red));
    }
  }
}

class DeckPage extends StatefulWidget {
  const DeckPage({super.key, required this.server, required this.token, required this.onSettings});
  final String server;
  final String token;
  final VoidCallback onSettings;

  @override
  State<DeckPage> createState() => _DeckPageState();
}

class _DeckPageState extends State<DeckPage> with WidgetsBindingObserver {
  late final store = DeckStore(server: widget.server, token: widget.token)..connect();
  late final api = AdminApi(server: widget.server, token: widget.token);
  late final _exposed = ServerUrl.tryParse(widget.server)?.exposed ?? false;

  /// Selected tab in the compact (phone) layout: 0 tasks, 1 hosts.
  // Compact layout tabs: hosts first (the default), tasks second.
  static const _hostsTab = 0;
  static const _tasksTab = 1;
  int _tab = _hostsTab;

  /// Set once the app leaves the foreground, e.g. Android suspending it.
  bool _backgrounded = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    switch (state) {
      case AppLifecycleState.hidden || AppLifecycleState.paused:
        _backgrounded = true;
      case AppLifecycleState.resumed when _backgrounded:
        // The socket likely died while suspended; don't wait for the ping or retry task to notice.
        _backgrounded = false;
        store.reconnect();
      default:
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    store.dispose();
    super.dispose();
  }

  Future<void> _edit([TaskDef? def]) async {
    final saved = await showDialog<TaskDef>(
      context: context,
      builder: (_) => TaskEditor(
        initial: def,
        hosts: store.hosts.values.where((c) => c.online && c.status == HostStatus.approved).toList(),
        onTestRun: (hostId, actions) => api.testRun(hostId, actions),
      ),
    );
    if (saved == null || !mounted) return;
    await guard(context, () => def == null ? api.createTask(saved) : api.updateTask(saved));
  }

  Future<void> _delete(TaskDef def) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('Delete "${def.name}"?'),
        content: const Text('It will be unassigned from every host.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Palette.red),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (ok == true && mounted) await guard(context, () => api.deleteTask(def.id));
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: store,
      builder: (context, _) => LayoutBuilder(
        builder: (context, box) {
          final compact = box.maxWidth < compactBreakpoint;
          final grid = _TaskGrid(store: store, api: api, onEdit: _edit, onDelete: _delete, compact: compact);
          final hosts = HostsPanel(store: store, api: api);
          final Widget body;
          if (compact) {
            body = _tab == _tasksTab ? grid : hosts;
          } else if (box.maxWidth >= 1100) {
            body = Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Expanded(child: grid),
                const VerticalDivider(width: 1),
                SizedBox(width: 340, child: hosts),
              ],
            );
          } else {
            body = Column(
              children: [
                Expanded(flex: 3, child: grid),
                const Divider(height: 1),
                Expanded(flex: 2, child: hosts),
              ],
            );
          }
          final pending = store.hosts.values.where((c) => c.status == HostStatus.pending).length;
          return Scaffold(
            body: SafeArea(
              child: Column(
                children: [
                  _Header(
                    compact: compact,
                    connected: store.connected,
                    error: store.error,
                    exposed: _exposed,
                    onNew: store.connected ? () => _edit() : null,
                    onBulk: (op) =>
                        store.connected && _anyApplies(store, op) ? () => guard(context, () => api.bulkAll(op)) : null,
                    onHostOp: (op) => store.connected && store.hosts.values.any((c) => c.canDo(op))
                        ? () => guard(context, () => api.hostOpAll(op))
                        : null,
                    onSettings: widget.onSettings,
                  ),
                  const Divider(height: 1),
                  if (!store.connected && store.error != null)
                    _ConnectionBanner(server: widget.server, error: store.error!, onSettings: widget.onSettings),
                  Expanded(child: body),
                ],
              ),
            ),
            floatingActionButton: compact && _tab == _tasksTab && store.connected
                ? FloatingActionButton(onPressed: () => _edit(), tooltip: 'New task', child: const Icon(Icons.add))
                : null,
            bottomNavigationBar: compact
                ? NavigationBar(
                    selectedIndex: _tab,
                    onDestinationSelected: (i) => setState(() => _tab = i),
                    destinations: [
                      NavigationDestination(
                        icon: Badge(
                          isLabelVisible: pending > 0,
                          label: Text('$pending'),
                          child: const Icon(Icons.devices_outlined),
                        ),
                        label: 'Hosts',
                      ),
                      const NavigationDestination(icon: Icon(Icons.checklist_rounded), label: 'Tasks'),
                    ],
                  )
                : null,
          );
        },
      ),
    );
  }
}

/// Shown across the deck while the server cannot be reached, since the cards
/// below then show the last known state and actions on them will fail.
class _ConnectionBanner extends StatelessWidget {
  const _ConnectionBanner({required this.server, required this.error, required this.onSettings});
  final String server;
  final String error;
  final VoidCallback onSettings;

  @override
  Widget build(BuildContext context) {
    final badToken = error == 'invalid admin token';
    return Container(
      width: double.infinity,
      color: const Color(0xFF3A1E1E),
      padding: const EdgeInsets.fromLTRB(16, 8, 8, 8),
      child: Row(
        children: [
          const Icon(Icons.cloud_off_outlined, size: 20, color: Palette.red),
          const SizedBox(width: 12),
          Expanded(
            child: Text(
              badToken
                  ? 'The server at $server rejected the admin token.'
                  : "Can't reach the server at $server ($error). Retrying… Changes made now will fail.",
              style: const TextStyle(fontSize: 13),
            ),
          ),
          const SizedBox(width: 8),
          TextButton(onPressed: onSettings, child: const Text('Settings')),
        ],
      ),
    );
  }
}

/// Whether [op] would change any task assigned to an approved host.
bool _anyApplies(DeckStore store, BulkOp op) {
  final approved = store.hosts.values.where((c) => c.status == HostStatus.approved);
  final copies = approved.expand((c) => store.hostRuns[c.id]?.values ?? const <TaskRun>[]);
  // Resetting all also brings hosts following their own copy back in step.
  if (op == BulkOp.reset && copies.isNotEmpty) return true;
  return op.appliesToAny(approved.expand((c) => c.assignedTasks), store.tasks, (id) => store.runs[id]) ||
      copies.any((r) => store.tasks[r.taskId] != null && op.appliesTo(store.tasks[r.taskId]!, r));
}

class _Header extends StatelessWidget {
  const _Header({
    required this.compact,
    required this.connected,
    required this.error,
    required this.exposed,
    required this.onNew,
    required this.onBulk,
    required this.onHostOp,
    required this.onSettings,
  });

  /// Phone layout: bulk operations and settings move into an overflow menu.
  final bool compact;
  final bool connected;
  final String? error;

  /// Plain HTTP to another machine: shows a "not encrypted" warning.
  final bool exposed;
  final VoidCallback? onNew;

  /// Handler for a bulk button, or null to disable it.
  final VoidCallback? Function(BulkOp) onBulk;

  /// Handler for a host operation on every host, or null to disable it.
  final VoidCallback? Function(HostOp) onHostOp;
  final VoidCallback onSettings;

  /// Host operations in menu order, grouped by the dividers between them.
  static const _hostOpGroups = [
    [HostOp.login, HostOp.logout],
    [HostOp.lock, HostOp.unlock],
    [HostOp.shutdown],
  ];

  static Widget _opIcon(HostOp op, {required bool enabled}) =>
      Icon(op.icon, color: op == HostOp.shutdown && enabled ? Palette.red : null);

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: compact ? const EdgeInsets.fromLTRB(16, 8, 4, 8) : const EdgeInsets.fromLTRB(28, 18, 28, 18),
      child: Row(
        children: [
          const FirefightLogo(color: Palette.amber),
          const SizedBox(width: 10),
          const Text('Firefight', style: TextStyle(fontSize: 19, fontWeight: FontWeight.w600)),
          const SizedBox(width: 16),
          Tooltip(
            message: connected ? 'connected' : (error ?? 'connecting…'),
            child: Row(
              children: [
                Icon(Icons.circle, size: 9, color: connected ? Palette.green : Palette.red),
                const SizedBox(width: 6),
                if (!connected && !compact)
                  Text(error ?? 'connecting…', style: const TextStyle(color: Palette.muted, fontSize: 12)),
              ],
            ),
          ),
          if (exposed) ...[
            const SizedBox(width: 12),
            Tooltip(
              message:
                  'Not encrypted: the admin token and task commands cross the network in clear text. '
                  'Put the server behind a TLS proxy and use an https:// address.',
              child: Row(
                children: [
                  const Icon(Icons.lock_open, size: 16, color: Palette.amber),
                  if (!compact) ...[
                    const SizedBox(width: 4),
                    const Text('Not encrypted', style: TextStyle(color: Palette.amber, fontSize: 12)),
                  ],
                ],
              ),
            ),
          ],
          const Spacer(),
          if (compact)
            PopupMenuButton<VoidCallback>(
              tooltip: 'More',
              icon: const Icon(Icons.more_vert),
              onSelected: (action) => action(),
              itemBuilder: (_) => [
                _MenuHeading('TASKS'),
                for (final op in BulkOp.values)
                  PopupMenuItem(
                    value: onBulk(op),
                    enabled: onBulk(op) != null,
                    child: ListTile(leading: Icon(op.icon), title: Text('${op.label} all'), dense: true),
                  ),
                const PopupMenuDivider(),
                _MenuHeading('HOSTS'),
                for (final op in HostOp.values)
                  PopupMenuItem(
                    value: onHostOp(op),
                    enabled: onHostOp(op) != null,
                    child: ListTile(
                      leading: _opIcon(op, enabled: onHostOp(op) != null),
                      title: Text('${op.label} all'),
                      dense: true,
                    ),
                  ),
                const PopupMenuDivider(),
                PopupMenuItem(
                  value: onSettings,
                  child: const ListTile(
                    leading: Icon(Icons.settings_outlined),
                    title: Text('Connection settings'),
                    dense: true,
                  ),
                ),
              ],
            )
          else ...[
            IconButton(
              onPressed: onSettings,
              icon: const Icon(Icons.settings_outlined),
              tooltip: 'Connection settings',
            ),
            const SizedBox(width: 8),
            for (final op in BulkOp.values) ...[
              Tooltip(
                message: op == BulkOp.reset
                    ? 'Reset every task assigned to a host, in step on every host'
                    : '${op.label} every task assigned to a host',
                child: OutlinedButton.icon(
                  onPressed: onBulk(op),
                  icon: Icon(op.icon, size: 20),
                  label: Text('${op.label} all'),
                ),
              ),
              const SizedBox(width: 8),
            ],
            MenuAnchor(
              builder: (context, menu, _) => Tooltip(
                message: 'Log in, lock or shut down every host at once',
                child: OutlinedButton.icon(
                  onPressed: () => menu.isOpen ? menu.close() : menu.open(),
                  icon: const Icon(Icons.devices_outlined, size: 20),
                  label: const Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [Text('Hosts'), Icon(Icons.arrow_drop_down, size: 20)],
                  ),
                ),
              ),
              menuChildren: [
                for (final (i, group) in _hostOpGroups.indexed) ...[
                  if (i > 0) const Divider(),
                  for (final op in group)
                    MenuItemButton(
                      leadingIcon: _opIcon(op, enabled: onHostOp(op) != null),
                      onPressed: onHostOp(op),
                      child: Text('${op.label} all'),
                    ),
                ],
              ],
            ),
            const SizedBox(width: 8),
            FilledButton(onPressed: onNew, child: const Text('+ New task')),
          ],
        ],
      ),
    );
  }
}

/// A small section title in a popup menu.
class _MenuHeading extends PopupMenuItem<VoidCallback> {
  _MenuHeading(String text)
    : super(
        enabled: false,
        height: 28,
        child: Text(text, style: const TextStyle(color: Palette.muted, fontSize: 11, letterSpacing: 1)),
      );
}

class _TaskGrid extends StatelessWidget {
  const _TaskGrid({
    required this.store,
    required this.api,
    required this.onEdit,
    required this.onDelete,
    required this.compact,
  });
  final DeckStore store;
  final AdminApi api;
  final void Function(TaskDef) onEdit;
  final void Function(TaskDef) onDelete;

  /// Phone layout: tighter padding, and no dragging since hosts are on another tab.
  final bool compact;

  @override
  Widget build(BuildContext context) {
    if (store.tasks.isEmpty) {
      return Center(
        child: Text(
          store.connected
              ? 'No tasks yet. Create one with ${compact ? 'the + button' : '"+ New task"'}.'
              : 'Waiting for the server…',
          style: const TextStyle(color: Palette.muted),
        ),
      );
    }
    return SingleChildScrollView(
      padding: EdgeInsets.all(compact ? 16 : 28),
      child: LayoutBuilder(
        builder: (context, box) {
          const gap = 20.0;
          final columns = (box.maxWidth / 360).floor().clamp(1, 6);
          final width = (box.maxWidth - gap * (columns - 1)) / columns;
          return Wrap(
            spacing: gap,
            runSpacing: gap,
            children: [
              for (final def in store.tasks.values)
                SizedBox(
                  width: width,
                  child: _DeckTaskCard(
                    def: def,
                    run: store.runs[def.id],
                    store: store,
                    api: api,
                    onEdit: () => onEdit(def),
                    onDelete: () => onDelete(def),
                    draggable: !compact,
                  ),
                ),
            ],
          );
        },
      ),
    );
  }
}

class _DeckTaskCard extends StatelessWidget {
  const _DeckTaskCard({
    required this.def,
    required this.run,
    required this.store,
    required this.api,
    required this.onEdit,
    required this.onDelete,
    required this.draggable,
  });
  final TaskDef def;
  final TaskRun? run;
  final DeckStore store;
  final AdminApi api;
  final VoidCallback onEdit;
  final VoidCallback onDelete;

  /// Whether the card can be dragged onto a host card.
  final bool draggable;

  @override
  Widget build(BuildContext context) {
    final state = run?.state ?? RunState.idle;
    final isAtTime = def.kind is AtTime;
    final separate = store.separateCount(def.id);
    void op(String name, {int? secs}) => guard(context, () => api.control(def.id, name, secs: secs));

    final (label, action, primary) = switch (state) {
      // Stops the hosts' actions and sounds and returns the task to its start.
      RunState.firing => ('Reset', () => op('reset'), true),
      RunState.running when isAtTime => ('Disarm', () => op('reset'), false),
      RunState.running => ('Pause', () => op('pause'), false),
      RunState.paused => ('Resume', () => op('start'), false),
      RunState.idle => (isAtTime ? 'Arm' : 'Start', () => op('start'), false),
    };

    final card = TaskCard(
      def: def,
      run: run,
      serverNow: store.clock.now,
      trailing: PopupMenuButton<String>(
        tooltip: 'More',
        padding: EdgeInsets.zero,
        icon: const Icon(Icons.more_vert, size: 18, color: Palette.muted),
        onSelected: (v) => v == 'edit' ? onEdit() : onDelete(),
        itemBuilder: (_) => const [
          PopupMenuItem(value: 'edit', child: Text('Edit')),
          PopupMenuItem(value: 'delete', child: Text('Delete')),
        ],
      ),
      footer: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (separate > 0)
            Padding(
              padding: const EdgeInsets.only(bottom: 10),
              child: Tooltip(
                message: 'Started from a host card. Reset here to bring them back in step.',
                child: Text(
                  '$separate host${separate == 1 ? '' : 's'} running separately',
                  style: const TextStyle(color: Palette.muted, fontSize: 12),
                ),
              ),
            ),
          Row(
            children: [
              Expanded(
                child: FilledButton(style: primary ? null : neutralButton(), onPressed: action, child: Text(label)),
              ),
              const SizedBox(width: 8),
              Tooltip(
                message: 'Subtract 1 minute',
                // Ticks so it disables itself once a minute or less is left.
                child: Ticking(
                  active: state == RunState.running && !isAtTime,
                  builder: (_) => OutlinedButton(
                    onPressed: !isAtTime && (run?.canSubtract(const Duration(minutes: 1), store.clock.now()) ?? false)
                        ? () => op('subtract', secs: 60)
                        : null,
                    style: OutlinedButton.styleFrom(padding: EdgeInsets.zero),
                    child: const Text('-1m'),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Tooltip(
                message: state == RunState.firing ? 'Snooze 1 minute' : 'Add 1 minute',
                child: OutlinedButton(
                  onPressed: isAtTime && state != RunState.firing ? null : () => op('add', secs: 60),
                  style: OutlinedButton.styleFrom(padding: EdgeInsets.zero),
                  child: const Text('+1m'),
                ),
              ),
              const SizedBox(width: 8),
              Tooltip(
                message: 'Reset',
                child: OutlinedButton(
                  onPressed: () => op('reset'),
                  style: OutlinedButton.styleFrom(padding: EdgeInsets.zero),
                  child: const Icon(Icons.replay, size: 18),
                ),
              ),
            ],
          ),
        ],
      ),
    );

    if (!draggable) return card;

    // Drag a card onto a host to assign it.
    final feedback = Material(
      color: Colors.transparent,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        decoration: BoxDecoration(
          color: Palette.card,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: Palette.amber),
          boxShadow: const [BoxShadow(blurRadius: 16, color: Colors.black54)],
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            const FirefightLogo(size: 16, color: Palette.amber),
            const SizedBox(width: 8),
            Text(def.name, style: const TextStyle(color: Palette.text, fontSize: 14)),
          ],
        ),
      ),
    );
    // On touch screens a plain Draggable would capture scroll gestures, so drag
    // only after a long press there.
    if (Platform.isAndroid) {
      return LongPressDraggable<String>(
        data: def.id,
        feedback: feedback,
        childWhenDragging: Opacity(opacity: 0.5, child: card),
        child: card,
      );
    }
    return Draggable<String>(
      data: def.id,
      feedback: feedback,
      childWhenDragging: Opacity(opacity: 0.5, child: card),
      child: MouseRegion(cursor: SystemMouseCursors.grab, child: card),
    );
  }
}
