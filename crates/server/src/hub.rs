//! In-memory coordinator: owns the store, task runs and live connections, and
//! fans state changes out to the control deck and to agents.

use std::collections::{HashMap, HashSet};

use anyhow::{Result, anyhow, bail};
use chrono::{DateTime, Local, Utc};
use firefight_core::model::{
    Action, ActionResult, HostId, HostOp, HostStatus, HostView, Repeat, RunId, ScreenState, TaskDef, TaskId, TaskKind,
};
use firefight_core::protocol::{AdminEvent, HostRun, ServerMsg};
use firefight_core::run::{RunState, TaskRun};
use firefight_core::schedule::next_occurrence;
use tokio::sync::{broadcast, mpsc};
use uuid::Uuid;

use crate::config::Resolved;
use crate::store::{HostRecord, Store, hash_token, new_token, token_matches, token_matches_plain};

pub type AgentTx = mpsc::UnboundedSender<ServerMsg>;

struct Conn {
    conn_id: Uuid,
    tx: AgentTx,
}

pub struct Hub {
    store: Store,
    /// Shared run of each task, followed by every assigned host without its own copy.
    runs: HashMap<TaskId, TaskRun>,
    /// Copies of a task's run that a host follows on its own, made when the tasks of one
    /// host are controlled from its card. Resetting from the deck drops them.
    detached: HashMap<(TaskId, HostId), TaskRun>,
    agents: HashMap<HostId, Conn>,
    /// The session on each connected agent's screen, for agents that report it.
    screens: HashMap<HostId, ScreenState>,
    last_results: HashMap<HostId, ActionResult>,
    /// Hosts that finished all actions of a run, keyed by task and the host whose copy it
    /// is (`None` for the shared run).
    completed: HashMap<(TaskId, Option<HostId>), (RunId, HashSet<HostId>)>,
    /// Shared key that auto-approves agents presenting it.
    enroll_key: Option<String>,
    admin_tx: broadcast::Sender<AdminEvent>,
}

/// Result of an agent's `Hello`.
pub enum HelloOutcome {
    Accepted { host_id: HostId, conn_id: Uuid, rx: mpsc::UnboundedReceiver<ServerMsg> },
    Rejected(String),
}

/// Duration a task resets to when idle.
fn base_total_ms(def: &TaskDef) -> u64 {
    match def.kind {
        TaskKind::Countdown { duration_secs } => duration_secs * 1000,
        TaskKind::AtTime { .. } => 0,
    }
}

fn next_at(def: &TaskDef, now: DateTime<Utc>) -> Option<DateTime<Utc>> {
    match &def.kind {
        TaskKind::AtTime { time, repeat } => {
            next_occurrence(*time, repeat, &now.with_timezone(&Local)).map(|t| t.with_timezone(&Utc))
        }
        TaskKind::Countdown { .. } => None,
    }
}

/// Longest time left that can be set on a run by hand (99:59:59).
const MAX_SET_SECS: u64 = 100 * 3600 - 1;

/// Longest host name or hostname kept, in characters.
pub const MAX_NAME_CHARS: usize = 64;

/// Most hosts awaiting approval at once. Anyone who can reach the agent endpoint can add one,
/// so new hosts without the enrollment key are refused past this.
const MAX_PENDING: usize = 32;

/// Pending hosts offline for longer than this are forgotten; their agents pair again.
const STALE_PENDING: chrono::TimeDelta = chrono::TimeDelta::hours(24);

/// Trim `s` and cut it to [`MAX_NAME_CHARS`], dropping control characters.
fn clean_name(s: &str) -> String {
    s.trim().chars().filter(|c| !c.is_control()).take(MAX_NAME_CHARS).collect()
}

/// Apply a control operation to one run of `def`.
fn apply(def: &TaskDef, run: &mut TaskRun, op: Control, now: DateTime<Utc>) -> Result<()> {
    let total = base_total_ms(def);
    let at_time = matches!(def.kind, TaskKind::AtTime { .. });
    match op {
        Control::Start if at_time => {
            if run.state != RunState::Idle {
                bail!("task is already {:?}", run.state);
            }
            let at = next_at(def, now).ok_or_else(|| anyhow!("task has no upcoming occurrence"))?;
            run.arm(at, now);
        }
        Control::Start => run.start(now)?,
        Control::Pause if at_time => bail!("scheduled tasks cannot be paused"),
        Control::Pause => run.pause(now)?,
        Control::Add { secs } => run.add(secs * 1000, now),
        Control::Subtract { .. } if at_time => bail!("scheduled tasks cannot be shortened"),
        Control::Subtract { secs } => run.subtract(secs.saturating_mul(1000), now)?,
        Control::Set { .. } if at_time => bail!("scheduled tasks fire at a fixed time"),
        Control::Set { secs } if secs == 0 || secs > MAX_SET_SECS => {
            bail!("time left must be between 1 second and {} hours", MAX_SET_SECS / 3600)
        }
        Control::Set { secs } => run.set_remaining(secs * 1000, now)?,
        Control::Reset if run.state != RunState::Firing => run.reset(total),
        // Resetting a firing run cuts it short, ending it the same way it ends on its own.
        Control::Reset | Control::Dismiss => {
            run.dismiss(total)?;
            // Repeating scheduled tasks re-arm for their next occurrence.
            if let TaskKind::AtTime { repeat, .. } = &def.kind
                && *repeat != Repeat::Once
                && let Some(at) = next_at(def, now)
            {
                run.arm(at, now);
            }
        }
    }
    Ok(())
}

impl Hub {
    pub fn new(store: Store, now: DateTime<Utc>) -> Self {
        let (admin_tx, _) = broadcast::channel(256);
        let mut hub = Self {
            store,
            runs: HashMap::new(),
            detached: HashMap::new(),
            agents: HashMap::new(),
            screens: HashMap::new(),
            last_results: HashMap::new(),
            completed: HashMap::new(),
            enroll_key: None,
            admin_tx,
        };
        let defs = hub.store.data.tasks.clone();
        for def in &defs {
            hub.runs.insert(def.id, hub.initial_run(def, now));
        }
        hub
    }

    /// Countdowns start idle; `AtTime` tasks are armed for their next occurrence.
    fn initial_run(&self, def: &TaskDef, now: DateTime<Utc>) -> TaskRun {
        let mut run = TaskRun::idle(def.id, base_total_ms(def));
        if let Some(at) = next_at(def, now) {
            run.arm(at, now);
        }
        run
    }

    pub fn subscribe_admin(&self) -> broadcast::Receiver<AdminEvent> {
        self.admin_tx.subscribe()
    }

    fn emit(&self, ev: AdminEvent) {
        let _ = self.admin_tx.send(ev);
    }

    pub fn snapshot(&self, now: DateTime<Utc>) -> AdminEvent {
        AdminEvent::Snapshot {
            tasks: self.store.data.tasks.clone(),
            runs: self.store.data.tasks.iter().filter_map(|t| self.runs.get(&t.id).cloned()).collect(),
            host_runs: self
                .detached
                .iter()
                .map(|((_, host_id), run)| HostRun { host_id: *host_id, run: run.clone() })
                .collect(),
            hosts: self.store.data.hosts.iter().map(|c| self.host_view(c)).collect(),
            server_now: now,
        }
    }

    fn host_view(&self, c: &HostRecord) -> HostView {
        HostView {
            id: c.id,
            name: c.name.clone(),
            hostname: c.hostname.clone(),
            status: c.status,
            online: self.agents.contains_key(&c.id),
            last_seen: c.last_seen,
            assigned_tasks: c.assigned_tasks.clone(),
            last_result: self.last_results.get(&c.id).cloned(),
            screen: self.screens.get(&c.id).cloned(),
        }
    }

    fn emit_host(&self, id: HostId) {
        if let Some(c) = self.store.host(id) {
            self.emit(AdminEvent::HostUpdated { host: self.host_view(c) });
        }
    }

    fn save(&self) {
        if let Err(e) = self.store.save() {
            tracing::error!("failed to save state: {e:#}");
        }
    }

    fn send_agent(&self, id: HostId, msg: ServerMsg) {
        if let Some(conn) = self.agents.get(&id) {
            let _ = conn.tx.send(msg);
        }
    }

    fn approved_hosts_with(&self, task_id: TaskId) -> impl Iterator<Item = &HostRecord> {
        self.store
            .data
            .hosts
            .iter()
            .filter(move |c| c.status == HostStatus::Approved && c.assigned_tasks.contains(&task_id))
    }

    /// Approved hosts with the task that follow its shared run.
    fn shared_hosts_with(&self, task_id: TaskId) -> impl Iterator<Item = &HostRecord> {
        self.approved_hosts_with(task_id).filter(move |c| !self.detached.contains_key(&(task_id, c.id)))
    }

    /// The run a host follows for a task: its own copy, else the shared run.
    fn run_for(&self, task_id: TaskId, host: HostId) -> Option<&TaskRun> {
        self.detached.get(&(task_id, host)).or_else(|| self.runs.get(&task_id))
    }

    /// Hosts following their own copy of a task's run.
    fn copies_of(&self, task_id: TaskId) -> Vec<HostId> {
        self.detached.keys().filter(|(t, _)| *t == task_id).map(|(_, c)| *c).collect()
    }

    /// Send a host the full set of its assigned tasks and their runs.
    fn push_assigned(&self, id: HostId, now: DateTime<Utc>) {
        let Some(c) = self.store.host(id) else { return };
        if c.status != HostStatus::Approved {
            return;
        }
        let tasks: Vec<_> = c.assigned_tasks.iter().filter_map(|t| self.store.task(*t).cloned()).collect();
        let runs = tasks.iter().filter_map(|t| self.run_for(t.id, id).cloned()).collect();
        self.send_agent(id, ServerMsg::Assigned { tasks, runs, server_now: now });
    }

    fn push_assigned_for_task(&self, task_id: TaskId, now: DateTime<Utc>) {
        let ids: Vec<_> = self.approved_hosts_with(task_id).map(|c| c.id).collect();
        for id in ids {
            self.push_assigned(id, now);
        }
    }

    fn broadcast_run(&self, task_id: TaskId, now: DateTime<Utc>) {
        let Some(run) = self.runs.get(&task_id) else { return };
        self.emit(AdminEvent::RunUpdate { run: run.clone(), server_now: now });
        for c in self.shared_hosts_with(task_id) {
            self.send_agent(c.id, ServerMsg::RunUpdate { run: run.clone(), server_now: now });
        }
    }

    fn broadcast_detached(&self, task_id: TaskId, host_id: HostId, now: DateTime<Utc>) {
        let Some(run) = self.detached.get(&(task_id, host_id)) else { return };
        self.emit(AdminEvent::HostRunUpdate { host_id, run: run.clone(), server_now: now });
        self.send_agent(host_id, ServerMsg::RunUpdate { run: run.clone(), server_now: now });
    }

    /// Put a host back on a task's shared run. Returns whether it had its own copy.
    fn drop_detached(&mut self, task_id: TaskId, host_id: HostId, now: DateTime<Utc>) -> bool {
        if self.detached.remove(&(task_id, host_id)).is_none() {
            return false;
        }
        self.emit(AdminEvent::HostRunRemoved { host_id, task_id });
        if let Some(run) = self.runs.get(&task_id) {
            self.send_agent(host_id, ServerMsg::RunUpdate { run: run.clone(), server_now: now });
        }
        true
    }

    /// A host's copy that is idle while the shared run is idle too is no longer needed, unless
    /// `keep_changed` and its time was changed to differ from the shared run's.
    fn maybe_rejoin(&mut self, task_id: TaskId, host_id: HostId, keep_changed: bool, now: DateTime<Utc>) {
        let (Some(copy), Some(shared)) = (self.detached.get(&(task_id, host_id)), self.runs.get(&task_id)) else {
            return;
        };
        let idle = copy.state == RunState::Idle && shared.state == RunState::Idle;
        if idle && !(keep_changed && copy.remaining_ms != shared.remaining_ms) {
            self.drop_detached(task_id, host_id, now);
        }
    }

    // ---- tasks -------------------------------------------------------------

    pub fn tasks(&self) -> &[TaskDef] {
        &self.store.data.tasks
    }

    /// Create or replace a task definition. Its run is reset.
    pub fn upsert_task(&mut self, def: TaskDef, now: DateTime<Utc>) -> TaskDef {
        match self.store.data.tasks.iter_mut().find(|t| t.id == def.id) {
            Some(existing) => *existing = def.clone(),
            None => self.store.data.tasks.push(def.clone()),
        }
        self.save();
        let run = self.initial_run(&def, now);
        self.runs.insert(def.id, run.clone());
        for c in self.copies_of(def.id) {
            self.drop_detached(def.id, c, now);
        }
        self.emit(AdminEvent::TaskUpdated { task: def.clone(), run });
        self.push_assigned_for_task(def.id, now);
        def
    }

    pub fn delete_task(&mut self, id: TaskId, now: DateTime<Utc>) -> Result<()> {
        let before = self.store.data.tasks.len();
        self.store.data.tasks.retain(|t| t.id != id);
        if self.store.data.tasks.len() == before {
            bail!("no such task");
        }
        let affected: Vec<_> = self.approved_hosts_with(id).map(|c| c.id).collect();
        for c in self.copies_of(id) {
            self.drop_detached(id, c, now);
        }
        for c in &mut self.store.data.hosts {
            c.assigned_tasks.retain(|t| *t != id);
        }
        self.save();
        self.runs.remove(&id);
        self.emit(AdminEvent::TaskDeleted { id });
        for c in affected {
            self.push_assigned(c, now);
            self.emit_host(c);
        }
        Ok(())
    }

    /// Apply a control operation from the deck to every host with the task. Resetting puts
    /// hosts following their own copy back on the shared run; starting, pausing and dismissing
    /// apply to those copies in place.
    pub fn control(&mut self, id: TaskId, op: Control, now: DateTime<Utc>) -> Result<TaskRun> {
        let def = self.store.task(id).cloned().ok_or_else(|| anyhow!("no such task"))?;
        let copies = self.copies_of(id);
        let shared = self.control_shared(id, op, now);
        let mut copies_done = false;
        for c in copies {
            copies_done |= match op {
                Control::Reset => self.drop_detached(id, c, now),
                Control::Start | Control::Pause | Control::Dismiss => self.control_detached(&def, c, op, now).is_ok(),
                Control::Add { .. } | Control::Subtract { .. } | Control::Set { .. } => false,
            };
        }
        if let Err(e) = shared
            && !copies_done
        {
            return Err(e);
        }
        Ok(self.runs[&id].clone())
    }

    /// Apply a control operation to a task's shared run and broadcast the result.
    fn control_shared(&mut self, id: TaskId, op: Control, now: DateTime<Utc>) -> Result<()> {
        let def = self.store.task(id).cloned().ok_or_else(|| anyhow!("no such task"))?;
        let run = self.runs.get_mut(&id).ok_or_else(|| anyhow!("no such task"))?;
        let run_id = run.run_id;
        apply(&def, run, op, now)?;
        if let Control::Reset | Control::Dismiss = op {
            for c in self.shared_hosts_with(id) {
                self.send_agent(c.id, ServerMsg::Dismissed { task_id: id, run_id });
            }
        }
        self.broadcast_run(id, now);
        // Hosts waiting on an idle copy rejoin once the shared run is idle too.
        for c in self.copies_of(id) {
            self.maybe_rejoin(id, c, true, now);
        }
        Ok(())
    }

    /// Apply a control operation to one host's copy of a task's run.
    fn control_detached(&mut self, def: &TaskDef, host: HostId, op: Control, now: DateTime<Utc>) -> Result<()> {
        let run = self.detached.get_mut(&(def.id, host)).ok_or_else(|| anyhow!("no such run"))?;
        let run_id = run.run_id;
        apply(def, run, op, now)?;
        if let Control::Reset | Control::Dismiss = op {
            self.send_agent(host, ServerMsg::Dismissed { task_id: def.id, run_id });
        }
        self.broadcast_detached(def.id, host, now);
        let keep_changed = !matches!(op, Control::Reset | Control::Dismiss);
        self.maybe_rejoin(def.id, host, keep_changed, now);
        Ok(())
    }

    /// Move every due run to `Firing`. Called periodically by the engine.
    pub fn tick(&mut self, now: DateTime<Utc>) {
        let due: Vec<_> = self.runs.values().filter(|r| r.is_due(now)).map(|r| r.task_id).collect();
        for id in due {
            if let Some(run) = self.runs.get_mut(&id) {
                let _ = run.fire();
                tracing::info!(task = %id, run = %run.run_id, "task fired");
            }
            self.broadcast_run(id, now);
        }
        let due: Vec<_> = self.detached.iter().filter(|(_, r)| r.is_due(now)).map(|(k, _)| *k).collect();
        for (id, host) in due {
            if let Some(run) = self.detached.get_mut(&(id, host)) {
                let _ = run.fire();
                tracing::info!(task = %id, %host, run = %run.run_id, "host's task fired");
            }
            self.broadcast_detached(id, host, now);
        }
        // Also catches hosts that disconnected or were unassigned mid-run.
        self.auto_complete_all(now);
    }

    /// A firing task returns to idle on its own once every online host
    /// following the run has finished its actions. `host` picks that host's
    /// copy of the run instead of the shared one.
    fn auto_complete(&mut self, task_id: TaskId, host: Option<HostId>, now: DateTime<Utc>) {
        let Some(def) = self.store.task(task_id).cloned() else { return };
        let run = match host {
            Some(c) => self.detached.get(&(task_id, c)),
            None => self.runs.get(&task_id),
        };
        let Some(run) = run.filter(|r| r.state == RunState::Firing) else { return };
        let done = self.completed.get(&(task_id, host)).filter(|(run_id, _)| *run_id == run.run_id).map(|(_, set)| set);
        let is_done = |c: HostId| !self.agents.contains_key(&c) || done.is_some_and(|set| set.contains(&c));
        let finished = match host {
            Some(c) => is_done(c),
            None => self.shared_hosts_with(task_id).all(|c| is_done(c.id)),
        };
        if finished {
            tracing::info!(task = %task_id, run = %run.run_id, "all hosts finished; returning to idle");
            self.completed.remove(&(task_id, host));
            let res = match host {
                Some(c) => self.control_detached(&def, c, Control::Dismiss, now),
                None => self.control_shared(task_id, Control::Dismiss, now),
            };
            if let Err(e) = res {
                tracing::warn!("auto complete failed: {e}");
            }
        }
    }

    fn auto_complete_all(&mut self, now: DateTime<Utc>) {
        let firing = |r: &TaskRun| r.state == RunState::Firing;
        let mut runs: Vec<_> = self.runs.values().filter(|r| firing(r)).map(|r| (r.task_id, None)).collect();
        runs.extend(self.detached.iter().filter(|(_, r)| firing(r)).map(|((t, c), _)| (*t, Some(*c))));
        for (id, host) in runs {
            self.auto_complete(id, host, now);
        }
    }

    // ---- hosts ------------------------------------------------------------

    pub fn hosts(&self) -> Vec<HostView> {
        self.store.data.hosts.iter().map(|c| self.host_view(c)).collect()
    }

    pub fn approve_host(&mut self, id: HostId, now: DateTime<Utc>) -> Result<HostView> {
        let c = self.store.host_mut(id).ok_or_else(|| anyhow!("no such host"))?;
        if c.status == HostStatus::Approved {
            bail!("host is already approved");
        }
        c.status = HostStatus::Approved;
        self.save();
        if self.agents.contains_key(&id) {
            self.issue_token(id);
            self.push_assigned(id, now);
        }
        self.emit_host(id);
        Ok(self.host_view(self.store.host(id).expect("exists")))
    }

    /// Generate and send a fresh token to a connected, approved host.
    fn issue_token(&mut self, id: HostId) {
        let token = new_token();
        if let Some(c) = self.store.host_mut(id) {
            c.token_hash = Some(hash_token(&token));
        }
        self.save();
        self.send_agent(id, ServerMsg::Welcome { host_id: id, status: HostStatus::Approved, token: Some(token) });
    }

    /// Reject a pending host or remove an approved one. A connected agent is told and dropped.
    pub fn remove_host(&mut self, id: HostId, reason: &str) -> Result<()> {
        let before = self.store.data.hosts.len();
        self.store.data.hosts.retain(|c| c.id != id);
        if self.store.data.hosts.len() == before {
            bail!("no such host");
        }
        self.save();
        if let Some(conn) = self.agents.remove(&id) {
            let _ = conn.tx.send(ServerMsg::Rejected { reason: reason.into() });
        }
        self.last_results.remove(&id);
        self.detached.retain(|(_, c), _| *c != id);
        self.emit(AdminEvent::HostDeleted { id });
        Ok(())
    }

    pub fn rename_host(&mut self, id: HostId, name: String) -> Result<HostView> {
        if name.trim().chars().count() > MAX_NAME_CHARS {
            bail!("name must be at most {MAX_NAME_CHARS} characters");
        }
        let name = clean_name(&name);
        if name.is_empty() {
            bail!("name is required");
        }
        self.store.host_mut(id).ok_or_else(|| anyhow!("no such host"))?.name = name;
        self.save();
        self.emit_host(id);
        Ok(self.host_view(self.store.host(id).expect("exists")))
    }

    pub fn set_assignments(&mut self, id: HostId, mut tasks: Vec<TaskId>, now: DateTime<Utc>) -> Result<HostView> {
        if let Some(bad) = tasks.iter().find(|t| self.store.task(**t).is_none()) {
            bail!("no such task {bad}");
        }
        tasks.dedup();
        let host = self.store.host_mut(id).ok_or_else(|| anyhow!("no such host"))?;
        let unassigned: Vec<_> = host.assigned_tasks.iter().filter(|t| !tasks.contains(t)).copied().collect();
        host.assigned_tasks = tasks;
        self.save();
        for t in unassigned {
            self.drop_detached(t, id, now);
        }
        self.push_assigned(id, now);
        self.emit_host(id);
        Ok(self.host_view(self.store.host(id).expect("exists")))
    }

    /// Apply `op` to every task assigned to a host, all at the same instant,
    /// for that host only: it follows its own copy of each run it changes,
    /// leaving other hosts with the same task untouched. Tasks the
    /// operation does not apply to are skipped, and one failing does not block
    /// the rest.
    pub fn bulk_host(&mut self, id: HostId, op: Bulk, now: DateTime<Utc>) -> Result<Vec<TaskRun>> {
        let c = self.store.host(id).ok_or_else(|| anyhow!("no such host"))?;
        let ids = c.assigned_tasks.clone();
        let mut done = vec![];
        for t in ids {
            let (Some(def), Some(run)) = (self.store.task(t).cloned(), self.run_for(t, id).cloned()) else {
                continue;
            };
            if !op.applies(&def, &run) {
                continue;
            }
            match self.control_own(&def, id, op.control(), now) {
                Ok(run) => done.push(run),
                Err(e) => tracing::warn!(task = %t, host = %id, "{op:?} failed: {e}"),
            }
        }
        if done.is_empty() {
            bail!("{}", op.nothing_to_do());
        }
        Ok(done)
    }

    /// Apply a control operation from a host's card to one of its tasks, for that host
    /// only (see [`Hub::bulk_host`]).
    pub fn control_host(&mut self, id: HostId, task_id: TaskId, op: Control, now: DateTime<Utc>) -> Result<TaskRun> {
        let c = self.store.host(id).ok_or_else(|| anyhow!("no such host"))?;
        if c.status != HostStatus::Approved {
            bail!("host is not approved");
        }
        if !c.assigned_tasks.contains(&task_id) {
            bail!("task is not assigned to this host");
        }
        let def = self.store.task(task_id).cloned().ok_or_else(|| anyhow!("no such task"))?;
        let firing = self.run_for(task_id, id).is_some_and(|r| r.state == RunState::Firing);
        if let Control::Add { .. } = op
            && matches!(def.kind, TaskKind::AtTime { .. })
            && !firing
        {
            bail!("scheduled tasks can only be snoozed while firing");
        }
        self.control_own(&def, id, op, now)
    }

    /// Apply `op` to the run a host follows for `def`, first giving the host its own copy of
    /// the shared run if it has none. Returns the run the host follows afterwards.
    fn control_own(&mut self, def: &TaskDef, id: HostId, op: Control, now: DateTime<Utc>) -> Result<TaskRun> {
        let copied = !self.detached.contains_key(&(def.id, id));
        if copied {
            let run = self.runs.get(&def.id).ok_or_else(|| anyhow!("no such task"))?;
            // A new run id keeps the copy's firing and completion apart from the shared run's.
            self.detached.insert((def.id, id), TaskRun { run_id: Uuid::new_v4(), ..run.clone() });
        }
        if let Err(e) = self.control_detached(def, id, op, now) {
            if copied {
                self.detached.remove(&(def.id, id));
            }
            return Err(e);
        }
        Ok(self.run_for(def.id, id).cloned().expect("task exists"))
    }

    /// Apply `op` to every task assigned to at least one approved host, all
    /// at the same instant, for every host with it (see [`Hub::control`]).
    /// Each task is touched once, however many hosts share it. Tasks the
    /// operation does not apply to are skipped, and one task failing (e.g. a
    /// scheduled task with no upcoming occurrence) does not block the rest.
    pub fn bulk_all(&mut self, op: Bulk, now: DateTime<Utc>) -> Result<Vec<TaskRun>> {
        let mut seen = HashSet::new();
        let ids: Vec<_> = self
            .store
            .data
            .hosts
            .iter()
            .filter(|c| c.status == HostStatus::Approved)
            .flat_map(|c| c.assigned_tasks.iter().copied())
            .filter(|t| seen.insert(*t))
            .collect();
        let ids: Vec<_> = ids
            .into_iter()
            .filter(|t| match (self.store.task(*t), self.runs.get(t)) {
                (Some(def), Some(run)) => {
                    op.applies(def, run)
                        || self.detached.iter().any(|((dt, _), copy)| {
                            // Resetting also brings hosts back onto the shared run.
                            dt == t && (op == Bulk::Reset || op.applies(def, copy))
                        })
                }
                _ => false,
            })
            .collect();
        let done: Vec<_> = ids
            .into_iter()
            .filter_map(|t| {
                self.control(t, op.control(), now).inspect_err(|e| tracing::warn!(task = %t, "{op:?} failed: {e}")).ok()
            })
            .collect();
        if done.is_empty() {
            bail!("{}", op.nothing_to_do());
        }
        Ok(done)
    }

    /// Ask a host's machine to log in, log out, lock, unlock or shut down.
    pub fn host_op(&self, id: HostId, op: HostOp) -> Result<()> {
        let c = self.store.host(id).ok_or_else(|| anyhow!("no such host"))?;
        if c.status != HostStatus::Approved || !self.agents.contains_key(&id) {
            bail!("host is not online and approved");
        }
        let screen = self.screens.get(&id).ok_or_else(|| anyhow!("the host's agent is too old for this"))?;
        if !op.applies(screen) {
            bail!("can't {}: {}", verb(op), why_not(op));
        }
        self.send_agent(id, ServerMsg::HostOp { op });
        Ok(())
    }

    /// [`Hub::host_op`] on every online approved host it applies to; returns those hosts.
    pub fn host_op_all(&self, op: HostOp) -> Result<Vec<HostId>> {
        let ids: Vec<_> = self
            .store
            .data
            .hosts
            .iter()
            .filter(|c| c.status == HostStatus::Approved && self.agents.contains_key(&c.id))
            .filter(|c| self.screens.get(&c.id).is_some_and(|s| op.applies(s)))
            .map(|c| c.id)
            .collect();
        if ids.is_empty() {
            bail!("no online hosts to {}", verb(op));
        }
        for &id in &ids {
            self.send_agent(id, ServerMsg::HostOp { op });
        }
        Ok(ids)
    }

    pub fn test_run(&self, id: HostId, actions: Vec<Action>) -> Result<()> {
        let c = self.store.host(id).ok_or_else(|| anyhow!("no such host"))?;
        if c.status != HostStatus::Approved || !self.agents.contains_key(&id) {
            bail!("host is not online and approved");
        }
        self.send_agent(id, ServerMsg::TestRun { actions });
        Ok(())
    }

    // ---- agent connections --------------------------------------------------

    pub fn agent_hello(
        &mut self,
        host_id: Option<HostId>,
        token: Option<String>,
        hostname: String,
        name: String,
        enroll_key: Option<String>,
        now: DateTime<Utc>,
    ) -> HelloOutcome {
        let (hostname, name) = (clean_name(&hostname), clean_name(&name));
        let enrolled = match (&self.enroll_key, &enroll_key) {
            (Some(expected), Some(presented)) => token_matches_plain(presented, expected),
            _ => false,
        };
        let id = match host_id {
            Some(id) => {
                let Some(c) = self.store.host(id) else {
                    return HelloOutcome::Rejected("unknown host".into());
                };
                let ok = match (&c.token_hash, &token) {
                    (Some(hash), Some(t)) => token_matches(t, hash),
                    // A token was issued but none presented: someone else may be using this id.
                    (Some(_), None) => false,
                    // Not yet issued; the agent must not claim to have one.
                    (None, t) => t.is_none(),
                };
                if !ok {
                    return HelloOutcome::Rejected("invalid credentials".into());
                }
                if enrolled && c.status == HostStatus::Pending {
                    tracing::info!(host = %id, "pending host approved by enrollment key");
                    self.store.host_mut(id).expect("exists").status = HostStatus::Approved;
                }
                id
            }
            None => {
                if !enrolled {
                    self.forget_stale_pending(now);
                    let pending = self.store.data.hosts.iter().filter(|c| c.status == HostStatus::Pending).count();
                    if pending >= MAX_PENDING {
                        return HelloOutcome::Rejected("too many hosts awaiting approval".into());
                    }
                }
                let id = Uuid::new_v4();
                self.store.data.hosts.push(HostRecord {
                    id,
                    name: name.clone(),
                    hostname: hostname.clone(),
                    status: if enrolled { HostStatus::Approved } else { HostStatus::Pending },
                    token_hash: None,
                    assigned_tasks: vec![],
                    last_seen: None,
                });
                if enrolled {
                    tracing::info!(host = %id, %hostname, "new host approved by enrollment key");
                } else {
                    tracing::info!(host = %id, %hostname, "new host awaiting approval");
                }
                id
            }
        };

        let c = self.store.host_mut(id).expect("exists");
        c.hostname = hostname;
        c.last_seen = Some(now);
        let status = c.status;
        let needs_token = status == HostStatus::Approved && c.token_hash.is_none();
        self.save();

        let (tx, rx) = mpsc::unbounded_channel();
        let conn_id = Uuid::new_v4();
        // Dropping a previous connection's sender ends that session.
        self.agents.insert(id, Conn { conn_id, tx });
        if needs_token {
            self.issue_token(id);
        } else {
            self.send_agent(id, ServerMsg::Welcome { host_id: id, status, token: None });
        }
        self.push_assigned(id, now);
        self.emit_host(id);
        HelloOutcome::Accepted { host_id: id, conn_id, rx }
    }

    /// Forget pending hosts that have been offline for longer than [`STALE_PENDING`].
    fn forget_stale_pending(&mut self, now: DateTime<Utc>) {
        let stale: Vec<_> = self
            .store
            .data
            .hosts
            .iter()
            .filter(|c| {
                c.status == HostStatus::Pending
                    && !self.agents.contains_key(&c.id)
                    && c.last_seen.is_none_or(|t| now - t > STALE_PENDING)
            })
            .map(|c| c.id)
            .collect();
        for id in stale {
            tracing::info!(host = %id, "forgetting pending host that stayed offline");
            let _ = self.remove_host(id, "pending too long");
        }
    }

    // ---- declarative config -------------------------------------------------

    pub fn set_enroll_key(&mut self, key: Option<String>) {
        self.enroll_key = key;
    }

    /// Apply the declarative config: declared tasks are created or overwritten, and tasks an
    /// earlier config declared but this one doesn't are deleted. Which hosts get a task is left
    /// to the control deck; tasks created in the deck are untouched.
    pub fn apply_config(&mut self, config: Resolved, now: DateTime<Utc>) {
        let declared: Vec<_> = config.tasks.iter().map(|t| t.id).collect();
        for def in config.tasks {
            self.upsert_task(def, now);
        }
        let stale: Vec<_> = self.store.data.managed_tasks.iter().filter(|id| !declared.contains(id)).copied().collect();
        for id in stale {
            tracing::info!(task = %id, "removing task no longer in the config");
            let _ = self.delete_task(id, now);
        }
        self.store.data.managed_tasks = declared;
        self.save();
    }

    pub fn agent_disconnected(&mut self, id: HostId, conn_id: Uuid, now: DateTime<Utc>) {
        if self.agents.get(&id).is_some_and(|c| c.conn_id == conn_id) {
            self.agents.remove(&id);
            self.screens.remove(&id);
            if let Some(c) = self.store.host_mut(id) {
                c.last_seen = Some(now);
                self.save();
            }
            self.emit_host(id);
        }
    }

    pub fn agent_screen(&mut self, id: HostId, screen: ScreenState) {
        if self.screens.get(&id) != Some(&screen) {
            self.screens.insert(id, screen);
            self.emit_host(id);
        }
    }

    pub fn agent_result(&mut self, id: HostId, result: ActionResult) {
        tracing::info!(host = %id, ok = result.ok, code = ?result.exit_code, "action result: {}", result.message);
        self.last_results.insert(id, result);
        self.emit_host(id);
    }

    /// An agent finished every action of a run. Recorded even if the server has
    /// not moved the run to `Firing` yet, since the agent may fire first.
    pub fn agent_run_complete(&mut self, id: HostId, task_id: TaskId, run_id: RunId, now: DateTime<Utc>) {
        if self.run_for(task_id, id).is_none_or(|r| r.run_id != run_id) {
            return;
        }
        let copy = self.detached.contains_key(&(task_id, id)).then_some(id);
        let entry = self.completed.entry((task_id, copy)).or_insert_with(|| (run_id, HashSet::new()));
        if entry.0 != run_id {
            *entry = (run_id, HashSet::new());
        }
        entry.1.insert(id);
        self.auto_complete(task_id, copy, now);
    }

    pub fn is_approved(&self, id: HostId) -> bool {
        self.store.host(id).is_some_and(|c| c.status == HostStatus::Approved)
    }
}

fn verb(op: HostOp) -> &'static str {
    match op {
        HostOp::Login => "log in",
        HostOp::Logout => "log out",
        HostOp::Lock => "lock",
        HostOp::Unlock => "unlock",
        HostOp::Shutdown => "shut down",
    }
}

/// Why `op` doesn't apply to a host's screen.
fn why_not(op: HostOp) -> &'static str {
    match op {
        HostOp::Login => "someone is logged in, or the agent has no login command",
        HostOp::Logout => "nobody is logged in",
        HostOp::Lock => "nobody is logged in, or the screen is locked already",
        HostOp::Unlock => "the screen isn't locked",
        HostOp::Shutdown => "it always applies",
    }
}

#[derive(Debug, Clone, Copy)]
pub enum Control {
    Start,
    Pause,
    Add { secs: u64 },
    Subtract { secs: u64 },
    Set { secs: u64 },
    Reset,
    Dismiss,
}

/// An operation applied to many tasks at once from the control deck.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Bulk {
    /// Start idle tasks and resume paused ones.
    Start,
    /// Pause running countdowns (scheduled tasks cannot be paused).
    Pause,
    /// Return every task not already at its starting state to idle.
    Reset,
}

impl Bulk {
    fn applies(self, def: &TaskDef, run: &TaskRun) -> bool {
        match self {
            Bulk::Start => matches!(run.state, RunState::Idle | RunState::Paused),
            Bulk::Pause => run.state == RunState::Running && matches!(def.kind, TaskKind::Countdown { .. }),
            Bulk::Reset => !(run.state == RunState::Idle && run.remaining_ms == base_total_ms(def)),
        }
    }

    fn control(self) -> Control {
        match self {
            Bulk::Start => Control::Start,
            Bulk::Pause => Control::Pause,
            Bulk::Reset => Control::Reset,
        }
    }

    fn nothing_to_do(self) -> &'static str {
        match self {
            Bulk::Start => "no idle or paused tasks to start",
            Bulk::Pause => "no running countdowns to pause",
            Bulk::Reset => "no tasks to reset",
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use firefight_core::model::{ActionKind, ActionMode};

    fn hub() -> Hub {
        let dir = std::env::temp_dir().join(format!("firefight-test-{}", Uuid::new_v4()));
        Hub::new(Store::open(&dir).unwrap(), Utc::now())
    }

    fn hello(hub: &mut Hub, id: Option<HostId>, token: Option<String>) -> Result<(HostId, Vec<ServerMsg>), String> {
        match hub.agent_hello(id, token, "host".into(), "agent".into(), None, Utc::now()) {
            HelloOutcome::Accepted { host_id, mut rx, .. } => {
                let mut msgs = vec![];
                while let Ok(m) = rx.try_recv() {
                    msgs.push(m);
                }
                Ok((host_id, msgs))
            }
            HelloOutcome::Rejected(r) => Err(r),
        }
    }

    fn issued_token(msgs: &[ServerMsg]) -> Option<String> {
        msgs.iter().find_map(|m| match m {
            ServerMsg::Welcome { token, .. } => token.clone(),
            _ => None,
        })
    }

    fn countdown(secs: u64) -> TaskDef {
        TaskDef {
            id: Uuid::new_v4(),
            name: "t".into(),
            kind: TaskKind::Countdown { duration_secs: secs },
            actions: vec![Action {
                id: Uuid::new_v4(),
                kind: ActionKind::Command { cmd: "true".into() },
                mode: ActionMode::Parallel,
            }],
            focus_on_fire: true,
        }
    }

    #[test]
    fn pairing_issues_token_on_reconnect_after_offline_approval() {
        let mut hub = hub();
        let (id, msgs) = hello(&mut hub, None, None).unwrap();
        assert!(matches!(msgs[0], ServerMsg::Welcome { status: HostStatus::Pending, token: None, .. }));
        hub.agent_disconnected(id, hub.agents[&id].conn_id, Utc::now());

        hub.approve_host(id, Utc::now()).unwrap();
        let (_, msgs) = hello(&mut hub, Some(id), None).unwrap();
        let token = issued_token(&msgs).expect("token issued on first approved connect");

        // Token is now required.
        assert!(hello(&mut hub, Some(id), None).is_err());
        assert!(hello(&mut hub, Some(id), Some("wrong".into())).is_err());
        let (_, msgs) = hello(&mut hub, Some(id), Some(token)).unwrap();
        assert!(issued_token(&msgs).is_none());
    }

    #[test]
    fn unknown_or_removed_hosts_are_rejected() {
        let mut hub = hub();
        assert!(hello(&mut hub, Some(Uuid::new_v4()), None).is_err());
        let (id, _) = hello(&mut hub, None, None).unwrap();
        hub.remove_host(id, "no").unwrap();
        assert!(hello(&mut hub, Some(id), None).is_err());
    }

    #[test]
    fn only_assigned_approved_hosts_get_runs() {
        let mut hub = hub();
        let now = Utc::now();
        let def = hub.upsert_task(countdown(60), now);
        let (a, _) = hello(&mut hub, None, None).unwrap();
        let (b, _) = hello(&mut hub, None, None).unwrap();
        hub.approve_host(a, now).unwrap();
        hub.approve_host(b, now).unwrap();
        hub.set_assignments(a, vec![def.id], now).unwrap();

        // Swap in receivers we can inspect.
        let (tx_a, mut rx_a) = mpsc::unbounded_channel();
        let (tx_b, mut rx_b) = mpsc::unbounded_channel();
        hub.agents.insert(a, Conn { conn_id: Uuid::new_v4(), tx: tx_a });
        hub.agents.insert(b, Conn { conn_id: Uuid::new_v4(), tx: tx_b });

        hub.control(def.id, Control::Start, now).unwrap();
        assert!(matches!(rx_a.try_recv(), Ok(ServerMsg::RunUpdate { .. })));
        assert!(rx_b.try_recv().is_err());
    }

    #[test]
    fn deck_reset_stops_actions_on_hosts() {
        let mut hub = hub();
        let now = Utc::now();
        let def = hub.upsert_task(countdown(60), now);
        let (a, _) = hello(&mut hub, None, None).unwrap();
        hub.approve_host(a, now).unwrap();
        hub.set_assignments(a, vec![def.id], now).unwrap();
        let (tx, mut rx) = mpsc::unbounded_channel();
        hub.agents.insert(a, Conn { conn_id: Uuid::new_v4(), tx });

        hub.control(def.id, Control::Start, now).unwrap();
        hub.tick(now + chrono::Duration::seconds(61));
        assert_eq!(hub.runs[&def.id].state, RunState::Firing);
        let run_id = hub.runs[&def.id].run_id;
        drain(&mut rx);
        hub.control(def.id, Control::Reset, now).unwrap();
        assert_eq!(hub.runs[&def.id].state, RunState::Idle);
        assert!(drain(&mut rx).iter().any(|m| matches!(m, ServerMsg::Dismissed { run_id: r, .. } if *r == run_id)));
    }

    #[test]
    fn reset_of_firing_scheduled_task_rearms_it() {
        let mut hub = hub();
        let now = Utc::now();
        let time = (now + chrono::Duration::minutes(5)).with_timezone(&Local).time();
        let def = TaskDef { kind: TaskKind::AtTime { time, repeat: Repeat::Daily }, ..countdown(60) };
        let def = hub.upsert_task(def, now);
        // A connected host still running the actions keeps the task firing.
        let (a, _) = hello(&mut hub, None, None).unwrap();
        hub.approve_host(a, now).unwrap();
        hub.set_assignments(a, vec![def.id], now).unwrap();
        let fired_at = hub.runs[&def.id].ends_at.unwrap();
        hub.tick(fired_at);
        assert_eq!(hub.runs[&def.id].state, RunState::Firing);
        hub.control(def.id, Control::Reset, fired_at).unwrap();
        assert_eq!(hub.runs[&def.id].state, RunState::Running, "armed for tomorrow");
    }

    #[test]
    fn task_idles_after_all_hosts_complete() {
        let mut hub = hub();
        let now = Utc::now();
        let def = hub.upsert_task(countdown(60), now);
        let (a, _) = hello(&mut hub, None, None).unwrap();
        let (b, _) = hello(&mut hub, None, None).unwrap();
        for c in [a, b] {
            hub.approve_host(c, now).unwrap();
            hub.set_assignments(c, vec![def.id], now).unwrap();
        }
        hub.control(def.id, Control::Start, now).unwrap();
        let run_id = hub.runs[&def.id].run_id;

        // Agent a finishes before the server's own tick marks the run as firing.
        hub.agent_run_complete(a, def.id, run_id, now);
        hub.tick(now + chrono::Duration::seconds(61));
        assert_eq!(hub.runs[&def.id].state, RunState::Firing, "still waiting on b");

        // A stale completion for another run is ignored.
        hub.agent_run_complete(b, def.id, Uuid::new_v4(), now);
        assert_eq!(hub.runs[&def.id].state, RunState::Firing);

        hub.agent_run_complete(b, def.id, run_id, now);
        assert_eq!(hub.runs[&def.id].state, RunState::Idle);
    }

    #[test]
    fn start_host_tasks_starts_idle_and_paused_only() {
        let mut hub = hub();
        let now = Utc::now();
        let idle = hub.upsert_task(countdown(60), now);
        let paused = hub.upsert_task(countdown(60), now);
        let running = hub.upsert_task(countdown(60), now);
        let other = hub.upsert_task(countdown(60), now);
        let (a, _) = hello(&mut hub, None, None).unwrap();
        hub.approve_host(a, now).unwrap();
        hub.set_assignments(a, vec![idle.id, paused.id, running.id], now).unwrap();
        hub.control(paused.id, Control::Start, now).unwrap();
        hub.control(paused.id, Control::Pause, now).unwrap();
        hub.control(running.id, Control::Start, now).unwrap();
        let running_end = hub.runs[&running.id].ends_at;

        let later = now + chrono::Duration::seconds(5);
        let started = hub.bulk_host(a, Bulk::Start, later).unwrap();
        assert_eq!(started.len(), 2);
        assert_eq!(hub.run_for(idle.id, a).unwrap().state, RunState::Running);
        assert_eq!(hub.run_for(paused.id, a).unwrap().state, RunState::Running);
        assert_eq!(hub.run_for(running.id, a).unwrap().ends_at, running_end, "running task untouched");
        assert!(!hub.detached.contains_key(&(running.id, a)), "running task stays shared");
        assert_eq!(hub.runs[&other.id].state, RunState::Idle, "unassigned task untouched");

        assert!(hub.bulk_host(a, Bulk::Start, later).is_err(), "nothing left to start");
    }

    #[test]
    fn host_ops_go_to_online_hosts_they_apply_to() {
        let mut hub = hub();
        let (_, [(a, mut rx_a), (b, mut rx_b)]) = two_hosts_one_task(&mut hub, countdown(60));
        let sent = |rx: &mut mpsc::UnboundedReceiver<ServerMsg>| {
            drain(rx).into_iter().filter(|m| matches!(m, ServerMsg::HostOp { .. })).collect::<Vec<_>>()
        };
        assert!(hub.host_op(a, HostOp::Shutdown).is_err(), "agent hasn't reported its screen");

        let screen = |logged_in, locked| ScreenState { logged_in, locked, can_login: true };
        hub.agent_screen(a, screen(true, false));
        hub.agent_screen(b, screen(false, false));
        assert_eq!(hub.hosts().iter().find(|c| c.id == a).unwrap().screen, Some(screen(true, false)));

        hub.host_op(a, HostOp::Lock).unwrap();
        assert_eq!(sent(&mut rx_a), [ServerMsg::HostOp { op: HostOp::Lock }]);
        assert!(hub.host_op(b, HostOp::Lock).is_err(), "nobody to lock on b");
        assert!(hub.host_op(a, HostOp::Login).is_err(), "someone is logged in on a");

        assert_eq!(hub.host_op_all(HostOp::Login).unwrap(), [b]);
        assert_eq!(sent(&mut rx_b), [ServerMsg::HostOp { op: HostOp::Login }]);
        assert!(hub.host_op_all(HostOp::Unlock).is_err(), "no locked screens");
        assert_eq!(hub.host_op_all(HostOp::Shutdown).unwrap().len(), 2);

        let conn = hub.agents[&a].conn_id;
        hub.agent_disconnected(a, conn, Utc::now());
        assert_eq!(hub.hosts().iter().find(|c| c.id == a).unwrap().screen, None, "forgotten when offline");
    }

    /// Two approved hosts sharing one countdown, each with an inspectable receiver.
    fn two_hosts_one_task(hub: &mut Hub, def: TaskDef) -> (TaskDef, [(HostId, mpsc::UnboundedReceiver<ServerMsg>); 2]) {
        let now = Utc::now();
        let def = hub.upsert_task(def, now);
        let hosts = [(), ()].map(|_| {
            let (c, _) = hello(hub, None, None).unwrap();
            hub.approve_host(c, now).unwrap();
            hub.set_assignments(c, vec![def.id], now).unwrap();
            let (tx, rx) = mpsc::unbounded_channel();
            hub.agents.insert(c, Conn { conn_id: Uuid::new_v4(), tx });
            (c, rx)
        });
        (def, hosts)
    }

    fn drain(rx: &mut mpsc::UnboundedReceiver<ServerMsg>) -> Vec<ServerMsg> {
        std::iter::from_fn(|| rx.try_recv().ok()).collect()
    }

    #[test]
    fn host_start_only_affects_that_host() {
        let mut hub = hub();
        let now = Utc::now();
        let (def, [(a, mut rx_a), (b, mut rx_b)]) = two_hosts_one_task(&mut hub, countdown(60));

        hub.bulk_host(a, Bulk::Start, now).unwrap();
        assert_eq!(hub.run_for(def.id, a).unwrap().state, RunState::Running);
        assert_eq!(hub.run_for(def.id, b).unwrap().state, RunState::Idle);
        assert_eq!(hub.runs[&def.id].state, RunState::Idle, "shared run untouched");
        assert!(matches!(&drain(&mut rx_a)[..], [ServerMsg::RunUpdate { run, .. }] if run.state == RunState::Running));
        assert!(drain(&mut rx_b).is_empty(), "b is not told about a's run");

        // b starts later, separately.
        let later = now + chrono::Duration::seconds(10);
        hub.bulk_host(b, Bulk::Start, later).unwrap();
        let (ra, rb) = (hub.run_for(def.id, a).unwrap(), hub.run_for(def.id, b).unwrap());
        assert_ne!(ra.run_id, rb.run_id);
        assert_ne!(ra.ends_at, rb.ends_at);

        // a's copy fires on its own; b keeps counting.
        hub.tick(now + chrono::Duration::seconds(61));
        assert_eq!(hub.run_for(def.id, a).unwrap().state, RunState::Firing);
        assert_eq!(hub.run_for(def.id, b).unwrap().state, RunState::Running);
    }

    #[test]
    fn start_all_resumes_host_copies_where_they_are() {
        let mut hub = hub();
        let now = Utc::now();
        let (def, [(a, mut rx_a), (b, _)]) = two_hosts_one_task(&mut hub, countdown(60));
        hub.bulk_host(a, Bulk::Start, now).unwrap();
        let later = now + chrono::Duration::seconds(10);
        hub.bulk_host(a, Bulk::Pause, later).unwrap();
        let copy = hub.run_for(def.id, a).unwrap().clone();
        assert_eq!(copy.remaining_ms, 50_000);
        drain(&mut rx_a);

        // a resumes its own copy with the 50s it had left; b starts the shared run from the top.
        let resume = later + chrono::Duration::seconds(30);
        hub.bulk_all(Bulk::Start, resume).unwrap();
        let ra = hub.run_for(def.id, a).unwrap().clone();
        assert!(hub.detached.contains_key(&(def.id, a)), "a keeps its own copy");
        assert_eq!(ra.run_id, copy.run_id, "resumed, not restarted");
        assert_eq!(ra.ends_at, Some(resume + chrono::Duration::seconds(50)));
        assert_eq!(hub.run_for(def.id, b), hub.runs.get(&def.id));
        assert_eq!(hub.runs[&def.id].ends_at, Some(resume + chrono::Duration::seconds(60)));
        assert!(
            drain(&mut rx_a).iter().all(|m| !matches!(m, ServerMsg::RunUpdate { run, .. } if run.run_id != ra.run_id)),
            "a is never sent the shared run"
        );

        // Everything is running: nothing left to start.
        assert!(hub.bulk_all(Bulk::Start, resume).is_err());

        // Only a reset brings a back onto the shared run.
        hub.bulk_all(Bulk::Reset, resume).unwrap();
        assert!(hub.detached.is_empty());
    }

    #[test]
    fn task_card_start_and_pause_keep_copies_but_reset_resyncs() {
        let mut hub = hub();
        let now = Utc::now();
        let (def, [(a, _), (b, _)]) = two_hosts_one_task(&mut hub, countdown(60));
        hub.bulk_host(a, Bulk::Start, now).unwrap();
        hub.bulk_host(a, Bulk::Pause, now).unwrap();

        hub.control(def.id, Control::Start, now).unwrap();
        assert_eq!(hub.runs[&def.id].state, RunState::Running);
        assert_eq!(hub.run_for(def.id, a).unwrap().state, RunState::Running);
        assert!(hub.detached.contains_key(&(def.id, a)), "a keeps its own copy");

        hub.bulk_host(b, Bulk::Pause, now).unwrap();
        hub.control(def.id, Control::Pause, now).unwrap();
        assert_eq!(hub.runs[&def.id].state, RunState::Paused);
        assert_eq!(hub.run_for(def.id, a).unwrap().state, RunState::Paused);
        assert!(hub.detached.contains_key(&(def.id, b)), "b keeps its own paused copy");

        hub.control(def.id, Control::Reset, now).unwrap();
        assert!(hub.detached.is_empty());
        assert_eq!(hub.runs[&def.id].state, RunState::Idle);
    }

    #[test]
    fn host_reset_rejoins_idle_shared_run() {
        let mut hub = hub();
        let now = Utc::now();
        let (def, [(a, _), _]) = two_hosts_one_task(&mut hub, countdown(60));
        hub.bulk_host(a, Bulk::Start, now).unwrap();
        hub.bulk_host(a, Bulk::Reset, now).unwrap();
        assert!(hub.detached.is_empty());

        // While the shared run is going, a reset copy stays idle on its own.
        hub.control(def.id, Control::Start, now).unwrap();
        hub.bulk_host(a, Bulk::Reset, now).unwrap();
        assert_eq!(hub.run_for(def.id, a).unwrap().state, RunState::Idle);
        assert_eq!(hub.runs[&def.id].state, RunState::Running);
    }

    #[test]
    fn host_reset_of_own_copy_leaves_others_firing() {
        let mut hub = hub();
        let now = Utc::now();
        let (def, [(a, _), (b, _)]) = two_hosts_one_task(&mut hub, countdown(60));
        hub.bulk_host(a, Bulk::Start, now).unwrap();
        hub.bulk_host(b, Bulk::Start, now).unwrap();
        hub.tick(now + chrono::Duration::seconds(61));

        hub.control_host(a, def.id, Control::Reset, now).unwrap();
        assert_eq!(hub.run_for(def.id, a).unwrap().state, RunState::Idle);
        assert!(!hub.detached.contains_key(&(def.id, a)), "a rejoins the idle shared run");
        assert_eq!(hub.run_for(def.id, b).unwrap().state, RunState::Firing);
    }

    #[test]
    fn copy_idles_when_its_host_completes() {
        let mut hub = hub();
        let now = Utc::now();
        let (def, [(a, _), (b, _)]) = two_hosts_one_task(&mut hub, countdown(60));
        hub.bulk_host(a, Bulk::Start, now).unwrap();
        hub.bulk_host(b, Bulk::Start, now).unwrap();
        hub.tick(now + chrono::Duration::seconds(61));

        let run_a = hub.run_for(def.id, a).unwrap().run_id;
        hub.agent_run_complete(a, def.id, run_a, now);
        assert!(!hub.detached.contains_key(&(def.id, a)));
        assert_eq!(hub.run_for(def.id, b).unwrap().state, RunState::Firing, "still waiting on b");
    }

    #[test]
    fn host_dismiss_from_deck_leaves_shared_run_firing_for_others() {
        let mut hub = hub();
        let now = Utc::now();
        let (def, [(a, mut rx_a), (b, mut rx_b)]) = two_hosts_one_task(&mut hub, countdown(60));
        hub.control(def.id, Control::Start, now).unwrap();
        hub.tick(now + chrono::Duration::seconds(61));
        drain(&mut rx_a);
        drain(&mut rx_b);

        let run = hub.control_host(a, def.id, Control::Dismiss, now).unwrap();
        assert_eq!(run.state, RunState::Idle);
        assert!(hub.detached.contains_key(&(def.id, a)), "a waits on its own idle copy");
        assert_eq!(hub.run_for(def.id, b).unwrap().state, RunState::Firing);
        assert_eq!(hub.runs[&def.id].state, RunState::Firing);
        assert!(
            drain(&mut rx_a)
                .iter()
                .any(|m| matches!(m, ServerMsg::RunUpdate { run, .. } if run.state == RunState::Idle))
        );
        assert!(drain(&mut rx_b).is_empty(), "b is not told about a's dismissal");

        // Nothing to dismiss now.
        assert!(hub.control_host(a, def.id, Control::Dismiss, now).is_err());
        // Once the shared run is dismissed too, a rejoins it.
        hub.control(def.id, Control::Dismiss, now).unwrap();
        assert!(hub.detached.is_empty());
    }

    #[test]
    fn host_add_extends_only_that_host() {
        let mut hub = hub();
        let now = Utc::now();
        let (def, [(a, _), (b, _)]) = two_hosts_one_task(&mut hub, countdown(60));
        hub.control(def.id, Control::Start, now).unwrap();
        let shared_end = hub.runs[&def.id].ends_at;

        hub.control_host(a, def.id, Control::Add { secs: 60 }, now).unwrap();
        assert_eq!(hub.run_for(def.id, a).unwrap().ends_at, Some(now + chrono::Duration::seconds(120)));
        assert_eq!(hub.run_for(def.id, b).unwrap().ends_at, shared_end);

        // Adding again extends a's existing copy.
        hub.control_host(a, def.id, Control::Add { secs: 60 }, now).unwrap();
        assert_eq!(hub.run_for(def.id, a).unwrap().ends_at, Some(now + chrono::Duration::seconds(180)));
    }

    #[test]
    fn host_subtract_shortens_only_that_host() {
        let mut hub = hub();
        let now = Utc::now();
        let (def, [(a, _), (b, _)]) = two_hosts_one_task(&mut hub, countdown(180));
        hub.control(def.id, Control::Start, now).unwrap();
        let shared_end = hub.runs[&def.id].ends_at;

        hub.control_host(a, def.id, Control::Subtract { secs: 60 }, now).unwrap();
        assert_eq!(hub.run_for(def.id, a).unwrap().ends_at, Some(now + chrono::Duration::seconds(120)));
        assert_eq!(hub.run_for(def.id, b).unwrap().ends_at, shared_end);

        // b asking for too much leaves it on the shared run.
        assert!(hub.control_host(b, def.id, Control::Subtract { secs: 180 }, now).is_err());
        assert!(!hub.detached.contains_key(&(def.id, b)), "failed op leaves no copy");
    }

    #[test]
    fn host_set_and_pause_change_only_that_host() {
        let mut hub = hub();
        let now = Utc::now();
        let (def, [(a, _), (b, _)]) = two_hosts_one_task(&mut hub, countdown(900));
        hub.control(def.id, Control::Start, now).unwrap();
        let shared_end = hub.runs[&def.id].ends_at;

        let run = hub.control_host(a, def.id, Control::Set { secs: 1200 }, now).unwrap();
        assert_eq!(run.ends_at, Some(now + chrono::Duration::seconds(1200)));
        let run = hub.control_host(a, def.id, Control::Pause, now).unwrap();
        assert_eq!((run.state, run.remaining_ms), (RunState::Paused, 1_200_000));
        assert_eq!(hub.run_for(def.id, b).unwrap().ends_at, shared_end);

        let run = hub.control_host(a, def.id, Control::Start, now).unwrap();
        assert_eq!(run.state, RunState::Running);

        assert!(hub.control_host(b, def.id, Control::Set { secs: 0 }, now).is_err());
        assert!(hub.control_host(b, def.id, Control::Set { secs: MAX_SET_SECS + 1 }, now).is_err());
        assert!(!hub.detached.contains_key(&(def.id, b)), "failed op leaves no copy");
    }

    #[test]
    fn host_time_changes_stick_on_idle_tasks() {
        let mut hub = hub();
        let now = Utc::now();
        let (def, [(a, _), (b, _)]) = two_hosts_one_task(&mut hub, countdown(180));

        hub.control_host(a, def.id, Control::Subtract { secs: 60 }, now).unwrap();
        hub.control_host(b, def.id, Control::Add { secs: 60 }, now).unwrap();
        let remaining = |hub: &Hub, c| hub.run_for(def.id, c).unwrap().remaining_ms;
        assert_eq!((remaining(&hub, a), remaining(&hub, b)), (120_000, 240_000));
        assert_eq!(hub.runs[&def.id].remaining_ms, 180_000);

        // Undoing the change, or resetting, brings a host back in step.
        hub.control_host(a, def.id, Control::Add { secs: 60 }, now).unwrap();
        hub.control_host(b, def.id, Control::Reset, now).unwrap();
        assert!(hub.detached.is_empty());
    }

    #[test]
    fn subtract_shortens_shared_run_but_not_scheduled_tasks() {
        let mut hub = hub();
        let now = Utc::now();
        let def = hub.upsert_task(countdown(180), now);
        let run = hub.control(def.id, Control::Subtract { secs: 60 }, now).unwrap();
        assert_eq!(run.remaining_ms, 120_000);
        assert!(hub.control(def.id, Control::Subtract { secs: u64::MAX }, now).is_err());

        let scheduled = TaskDef {
            kind: TaskKind::AtTime { time: chrono::NaiveTime::from_hms_opt(9, 0, 0).unwrap(), repeat: Repeat::Daily },
            ..countdown(1)
        };
        let def = hub.upsert_task(scheduled, now);
        let before = hub.runs[&def.id].clone();
        assert!(hub.control(def.id, Control::Subtract { secs: 1 }, now).is_err());
        assert_eq!(hub.runs[&def.id], before);
    }

    #[test]
    fn host_control_rejects_scheduled_add_unless_firing_and_unknown_targets() {
        let mut hub = hub();
        let now = Utc::now();
        let scheduled = TaskDef {
            kind: TaskKind::AtTime { time: chrono::NaiveTime::from_hms_opt(9, 0, 0).unwrap(), repeat: Repeat::Daily },
            ..countdown(1)
        };
        let (def, [(a, _), (b, _)]) = two_hosts_one_task(&mut hub, scheduled);
        assert!(hub.control_host(a, def.id, Control::Add { secs: 60 }, now).is_err());
        assert!(hub.detached.is_empty(), "failed op leaves no copy");

        let other = hub.upsert_task(countdown(60), now);
        assert!(hub.control_host(a, other.id, Control::Dismiss, now).is_err(), "not assigned");
        assert!(hub.control_host(Uuid::new_v4(), def.id, Control::Dismiss, now).is_err(), "unknown host");
        assert!(hub.control_host(b, Uuid::new_v4(), Control::Dismiss, now).is_err(), "unknown task");
    }

    #[test]
    fn unassigning_or_removing_drops_host_copies() {
        let mut hub = hub();
        let now = Utc::now();
        let (def, [(a, _), (b, _)]) = two_hosts_one_task(&mut hub, countdown(60));
        hub.bulk_host(a, Bulk::Start, now).unwrap();
        hub.bulk_host(b, Bulk::Start, now).unwrap();

        hub.set_assignments(a, vec![], now).unwrap();
        assert!(!hub.detached.contains_key(&(def.id, a)));
        hub.remove_host(b, "gone").unwrap();
        assert!(hub.detached.is_empty());
    }

    #[test]
    fn start_all_host_tasks_covers_every_approved_host_once() {
        let mut hub = hub();
        let now = Utc::now();
        let shared = hub.upsert_task(countdown(60), now);
        let only_b = hub.upsert_task(countdown(60), now);
        let pending_only = hub.upsert_task(countdown(60), now);
        let unassigned = hub.upsert_task(countdown(60), now);
        let (a, _) = hello(&mut hub, None, None).unwrap();
        let (b, _) = hello(&mut hub, None, None).unwrap();
        let (p, _) = hello(&mut hub, None, None).unwrap();
        hub.approve_host(a, now).unwrap();
        hub.approve_host(b, now).unwrap();
        hub.set_assignments(a, vec![shared.id], now).unwrap();
        hub.set_assignments(b, vec![shared.id, only_b.id], now).unwrap();
        hub.set_assignments(p, vec![pending_only.id], now).unwrap();

        let started = hub.bulk_all(Bulk::Start, now).unwrap();
        assert_eq!(started.len(), 2, "shared task started once");
        assert_eq!(hub.runs[&shared.id].state, RunState::Running);
        assert_eq!(hub.runs[&only_b.id].state, RunState::Running);
        assert_eq!(hub.runs[&pending_only.id].state, RunState::Idle, "pending host ignored");
        assert_eq!(hub.runs[&unassigned.id].state, RunState::Idle);
        assert!(hub.bulk_all(Bulk::Start, now).is_err(), "nothing left to start");
    }

    #[test]
    fn bulk_pause_and_reset() {
        let mut hub = hub();
        let now = Utc::now();
        let a_task = hub.upsert_task(countdown(60), now);
        let b_task = hub.upsert_task(countdown(60), now);
        let scheduled = hub.upsert_task(
            TaskDef {
                kind: TaskKind::AtTime {
                    time: chrono::NaiveTime::from_hms_opt(9, 0, 0).unwrap(),
                    repeat: Repeat::Daily,
                },
                ..countdown(1)
            },
            now,
        );
        let (a, _) = hello(&mut hub, None, None).unwrap();
        let (b, _) = hello(&mut hub, None, None).unwrap();
        hub.approve_host(a, now).unwrap();
        hub.approve_host(b, now).unwrap();
        hub.set_assignments(a, vec![a_task.id, scheduled.id], now).unwrap();
        hub.set_assignments(b, vec![b_task.id], now).unwrap();
        hub.bulk_all(Bulk::Start, now).unwrap();

        // Per host: only that host's countdowns; the scheduled task keeps running.
        let paused = hub.bulk_host(a, Bulk::Pause, now).unwrap();
        assert_eq!(paused.len(), 1);
        assert_eq!(hub.run_for(a_task.id, a).unwrap().state, RunState::Paused);
        assert_eq!(hub.run_for(scheduled.id, a).unwrap().state, RunState::Running);
        assert_eq!(hub.run_for(b_task.id, b).unwrap().state, RunState::Running);
        assert!(hub.bulk_host(a, Bulk::Pause, now).is_err(), "nothing left to pause");

        hub.bulk_all(Bulk::Pause, now).unwrap();
        assert_eq!(hub.runs[&b_task.id].state, RunState::Paused);
        assert_eq!(hub.run_for(a_task.id, a).unwrap().state, RunState::Paused);

        let reset = hub.bulk_all(Bulk::Reset, now).unwrap();
        assert_eq!(reset.len(), 3);
        assert!(hub.detached.is_empty());
        for t in [a_task.id, b_task.id, scheduled.id] {
            assert_eq!(hub.runs[&t].state, RunState::Idle);
        }
        assert!(hub.bulk_all(Bulk::Reset, now).is_err(), "nothing left to reset");
    }

    #[test]
    fn state_persists_across_restart() {
        let dir = std::env::temp_dir().join(format!("firefight-test-{}", Uuid::new_v4()));
        let def = {
            let mut hub = Hub::new(Store::open(&dir).unwrap(), Utc::now());
            hub.upsert_task(countdown(30), Utc::now())
        };
        let hub = Hub::new(Store::open(&dir).unwrap(), Utc::now());
        assert_eq!(hub.tasks(), &[def]);
    }

    fn hello_as(hub: &mut Hub, name: &str, enroll_key: Option<&str>) -> (HostId, Vec<ServerMsg>) {
        match hub.agent_hello(None, None, "host".into(), name.into(), enroll_key.map(Into::into), Utc::now()) {
            HelloOutcome::Accepted { host_id, mut rx, .. } => {
                let mut msgs = vec![];
                while let Ok(m) = rx.try_recv() {
                    msgs.push(m);
                }
                (host_id, msgs)
            }
            HelloOutcome::Rejected(r) => panic!("rejected: {r}"),
        }
    }

    fn declared(json: &str) -> Resolved {
        serde_json::from_str::<crate::config::DeclaredConfig>(json).unwrap().resolve().unwrap()
    }

    #[test]
    fn enrollment_key_approves_and_issues_token() {
        let mut hub = hub();
        hub.set_enroll_key(Some("sekrit".into()));

        let (good, msgs) = hello_as(&mut hub, "a", Some("sekrit"));
        assert_eq!(hub.store.host(good).unwrap().status, HostStatus::Approved);
        assert!(
            msgs.iter().any(|m| matches!(m, ServerMsg::Welcome { status: HostStatus::Approved, token: Some(_), .. })),
            "token issued without a manual approval"
        );

        let (bad, _) = hello_as(&mut hub, "b", Some("wrong"));
        assert_eq!(hub.store.host(bad).unwrap().status, HostStatus::Pending);
        let (none, _) = hello_as(&mut hub, "c", None);
        assert_eq!(hub.store.host(none).unwrap().status, HostStatus::Pending);

        // A pending host reconnecting with the key is promoted.
        let HelloOutcome::Accepted { .. } =
            hub.agent_hello(Some(none), None, "host".into(), "c".into(), Some("sekrit".into()), Utc::now())
        else {
            panic!("rejected")
        };
        assert_eq!(hub.store.host(none).unwrap().status, HostStatus::Approved);
    }

    #[test]
    fn pending_hosts_are_capped_and_stale_ones_forgotten() {
        let mut hub = hub();
        hub.set_enroll_key(Some("k".into()));
        let now = Utc::now();
        let hello = |hub: &mut Hub, key: Option<&str>, at| {
            hub.agent_hello(None, None, "h".into(), "n".into(), key.map(Into::into), at)
        };
        let mut first = None;
        for _ in 0..MAX_PENDING {
            let HelloOutcome::Accepted { host_id, conn_id, .. } = hello(&mut hub, None, now) else { panic!() };
            hub.agent_disconnected(host_id, conn_id, now);
            first.get_or_insert(host_id);
        }
        assert!(matches!(hello(&mut hub, None, now), HelloOutcome::Rejected(_)), "cap reached");
        assert!(matches!(hello(&mut hub, Some("k"), now), HelloOutcome::Accepted { .. }), "enrolled hosts bypass it");

        // A day later the offline pending hosts are forgotten and new ones are let in.
        let later = now + STALE_PENDING + chrono::TimeDelta::seconds(1);
        assert!(matches!(hello(&mut hub, None, later), HelloOutcome::Accepted { .. }));
        assert!(hub.store.host(first.unwrap()).is_none());
        let pending = hub.store.data.hosts.iter().filter(|c| c.status == HostStatus::Pending).count();
        assert_eq!(pending, 1);
    }

    #[test]
    fn names_are_cleaned_and_bounded() {
        let mut hub = hub();
        let long = "x".repeat(MAX_NAME_CHARS * 4);
        let HelloOutcome::Accepted { host_id, .. } =
            hub.agent_hello(None, None, long.clone(), " a\u{7}b ".into(), None, Utc::now())
        else {
            panic!()
        };
        let c = hub.store.host(host_id).unwrap();
        assert_eq!(c.hostname.chars().count(), MAX_NAME_CHARS);
        assert_eq!(c.name, "ab");
        assert!(hub.rename_host(host_id, long).is_err());
        assert!(hub.rename_host(host_id, "  ".into()).is_err());
        assert_eq!(hub.rename_host(host_id, " Desk ".into()).unwrap().name, "Desk");
    }

    #[test]
    fn enrollment_disabled_without_server_key() {
        let mut hub = hub();
        let (id, _) = hello_as(&mut hub, "a", Some("anything"));
        assert_eq!(hub.store.host(id).unwrap().status, HostStatus::Pending);
    }

    #[test]
    fn config_manages_tasks_but_not_assignments() {
        let mut hub = hub();
        let now = Utc::now();
        hub.set_enroll_key(Some("k".into()));
        let (desk, msgs) = hello_as(&mut hub, "Front desk", Some("k"));
        let token = msgs
            .iter()
            .find_map(|m| match m {
                ServerMsg::Welcome { token: Some(t), .. } => Some(t.clone()),
                _ => None,
            })
            .unwrap();
        let deck_task = hub.upsert_task(countdown(30), now);

        hub.apply_config(
            declared(
                r#"{"tasks":[
                    {"key":"lab","name":"Lab","kind":{"type":"countdown","duration_secs":60}},
                    {"key":"old","name":"Old","kind":{"type":"countdown","duration_secs":60}}]}"#,
            ),
            now,
        );
        let lab = crate::config::task_id("lab");
        let old = crate::config::task_id("old");
        assert!(hub.store.host(desk).unwrap().assigned_tasks.is_empty(), "config assigns nothing");

        // Assignments are made in the deck, declared tasks included.
        hub.set_assignments(desk, vec![deck_task.id, lab, old], now).unwrap();

        // Re-applying overwrites deck edits to a declared task and deletes ones no longer declared
        // (which also drops them from hosts), but leaves the rest of the assignments alone.
        hub.upsert_task(TaskDef { name: "Edited in deck".into(), ..hub.store.task(lab).unwrap().clone() }, now);
        hub.apply_config(
            declared(r#"{"tasks":[{"key":"lab","name":"Lab","kind":{"type":"countdown","duration_secs":60}}]}"#),
            now,
        );
        assert_eq!(hub.store.task(lab).unwrap().name, "Lab");
        assert!(hub.store.task(old).is_none());
        assert!(hub.store.task(deck_task.id).is_some());
        assert_eq!(hub.store.host(desk).unwrap().assigned_tasks, vec![deck_task.id, lab]);

        // Unassigning a declared task in the deck sticks across reconnects and re-applies.
        hub.set_assignments(desk, vec![deck_task.id], now).unwrap();
        let HelloOutcome::Accepted { .. } =
            hub.agent_hello(Some(desk), Some(token), "host".into(), "Front desk".into(), None, now)
        else {
            panic!("reconnect rejected")
        };
        hub.apply_config(
            declared(r#"{"tasks":[{"key":"lab","name":"Lab","kind":{"type":"countdown","duration_secs":60}}]}"#),
            now,
        );
        assert_eq!(hub.store.host(desk).unwrap().assigned_tasks, vec![deck_task.id]);
    }
}
