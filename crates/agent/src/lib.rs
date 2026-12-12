//! firefight agent: runs on each host machine, mirrors its assigned tasks
//! from the server and executes their actions locally when they finish.

pub mod config;
pub mod display;
pub mod exec;
pub mod session;
pub mod sound;
pub mod state;

use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::{Duration, Instant};

use anyhow::{Context, Result};
use chrono::Utc;
use firefight_core::model::{ActionResult, HostStatus, TaskId};
use firefight_core::protocol::{AgentMsg, AgentStatus, ServerMsg};
use futures_util::{SinkExt, StreamExt};
use tokio::net::TcpListener;
use tokio::sync::{mpsc, watch};
use tokio::task::AbortHandle;
use tokio_tungstenite::tungstenite::Message;

use crate::config::AgentConfig;
use crate::exec::{Ctx, Runner};
use crate::sound::SoundPlayer;
use crate::state::{AgentState, Fire};

#[derive(Clone)]
struct Agent {
    state: Arc<Mutex<AgentState>>,
    config: Arc<Mutex<AgentConfig>>,
    config_path: Option<PathBuf>,
    /// Bumped whenever the UI-visible state changes.
    changed: watch::Sender<u64>,
    runner: Runner,
    /// The tokio job executing each task's latest fired run.
    jobs: Arc<Mutex<HashMap<TaskId, AbortHandle>>>,
    results: mpsc::UnboundedSender<ActionResult>,
    outbox: mpsc::UnboundedSender<AgentMsg>,
}

impl Agent {
    fn state(&self) -> MutexGuard<'_, AgentState> {
        self.state.lock().expect("state mutex poisoned")
    }

    fn notify(&self) {
        self.changed.send_modify(|v| *v += 1);
    }

    fn save_config(&self) {
        let Some(path) = &self.config_path else { return };
        let cfg = self.config.lock().expect("config mutex poisoned").clone();
        if let Err(e) = cfg.save(path) {
            tracing::error!("failed to save {}: {e:#}", path.display());
        }
    }

    fn fire(&self, fire: Fire) {
        tracing::info!(task = %fire.task_id, run = %fire.run_id, "task finished, running actions");
        let ctx = Ctx {
            task_id: Some(fire.task_id),
            run_id: Some(fire.run_id),
            runner: self.runner.clone(),
            results: self.results.clone(),
        };
        let outbox = self.outbox.clone();
        let job = tokio::spawn(async move {
            exec::execute(fire.actions, ctx).await;
            let _ = outbox.send(AgentMsg::RunComplete { task_id: fire.task_id, run_id: fire.run_id });
        });
        self.jobs.lock().expect("jobs mutex poisoned").insert(fire.task_id, job.abort_handle());
    }

    /// Stop a task's run immediately: abort its remaining actions (killing running
    /// commands) and silence its sounds. It then never reports completion.
    fn stop_run(&self, task_id: TaskId) {
        if let Some(job) = self.jobs.lock().expect("jobs mutex poisoned").remove(&task_id)
            && !job.is_finished()
        {
            tracing::info!(task = %task_id, "run ended by the server, stopping its actions");
            job.abort();
        }
        self.runner.stop(task_id);
    }
}

/// Run the agent in the user's desktop session until the process exits. `ui_listener` serves
/// the local client display; `config_path` (if any) is where credentials are persisted.
pub async fn run(config: AgentConfig, config_path: Option<PathBuf>, ui_listener: TcpListener) -> Result<()> {
    let runner = Runner::User { sound: SoundPlayer::spawn(), sessions: session::watch() };
    run_with(config, config_path, ui_listener, runner).await
}

/// [`run`], with actions run by `runner`.
pub async fn run_with(
    config: AgentConfig,
    config_path: Option<PathBuf>,
    ui_listener: TcpListener,
    runner: Runner,
) -> Result<()> {
    // `wss://` uses aws-lc-rs, which offers X25519MLKEM768 first. A later install is a no-op.
    let _ = rustls::crypto::aws_lc_rs::default_provider().install_default();
    let (changed, _) = watch::channel(0);
    let (results, mut results_rx) = mpsc::unbounded_channel();
    let (outbox, outbox_rx) = mpsc::unbounded_channel();
    let agent = Agent {
        state: Arc::new(Mutex::new(AgentState::new(config.name.clone(), config.host_id))),
        config: Arc::new(Mutex::new(config)),
        config_path,
        changed,
        runner,
        jobs: Arc::default(),
        results,
        outbox,
    };

    // Forward action results to the server (queued while disconnected).
    let fwd = agent.outbox.clone();
    tokio::spawn(async move {
        while let Some(result) = results_rx.recv().await {
            let _ = fwd.send(AgentMsg::ActionResult { result });
        }
    });

    // Local scheduler: fire runs at their deadline even if the server is unreachable.
    let sched = agent.clone();
    tokio::spawn(async move {
        let mut tick = tokio::time::interval(Duration::from_millis(100));
        loop {
            tick.tick().await;
            let fires = sched.state().due(Utc::now());
            for f in fires {
                sched.fire(f);
            }
        }
    });

    tokio::spawn(serve_ui(agent.clone(), ui_listener));
    connection_loop(agent, outbox_rx).await
}

enum SessionEnd {
    Closed,
    Rejected(String),
}

async fn connection_loop(agent: Agent, mut outbox: mpsc::UnboundedReceiver<AgentMsg>) -> Result<()> {
    let mut backoff = Duration::from_secs(1);
    loop {
        let started = Instant::now();
        let end = session(&agent, &mut outbox).await;
        agent.state().status = AgentStatus::Disconnected;
        agent.notify();
        match end {
            Ok(SessionEnd::Rejected(reason)) => {
                tracing::warn!("server rejected this agent ({reason}); pairing again");
                {
                    let mut cfg = agent.config.lock().expect("config mutex poisoned");
                    cfg.host_id = None;
                    cfg.token = None;
                }
                agent.state().host_id = None;
                agent.save_config();
                backoff = Duration::from_secs(10);
            }
            Ok(SessionEnd::Closed) => tracing::warn!("disconnected from server"),
            Err(e) => tracing::warn!("connection failed: {e:#}"),
        }
        if started.elapsed() > Duration::from_secs(30) {
            backoff = Duration::from_secs(1);
        }
        tokio::time::sleep(backoff).await;
        backoff = (backoff * 2).min(Duration::from_secs(30));
    }
}

async fn session(agent: &Agent, outbox: &mut mpsc::UnboundedReceiver<AgentMsg>) -> Result<SessionEnd> {
    let (url, hello) = {
        let cfg = agent.config.lock().expect("config mutex poisoned");
        let hello = AgentMsg::Hello {
            host_id: cfg.host_id,
            token: cfg.token.clone(),
            hostname: config::hostname(),
            name: cfg.name.clone(),
            enroll_key: cfg.enroll_key.clone(),
        };
        (cfg.agent_ws_url(), hello)
    };
    let (mut ws, _) = tokio_tungstenite::connect_async(&url).await.with_context(|| format!("connecting to {url}"))?;
    ws.send(Message::text(serde_json::to_string(&hello)?)).await?;
    tracing::info!("connected to {url}");

    // Report the session on the screen now and whenever it changes.
    let mut sessions = agent.runner.sessions().clone();
    sessions.mark_unchanged();
    let mut watching = true;
    let screen = AgentMsg::Screen { screen: agent.runner.screen() };
    ws.send(Message::text(serde_json::to_string(&screen)?)).await?;

    loop {
        tokio::select! {
            incoming = ws.next() => {
                let text = match incoming {
                    Some(Ok(Message::Text(t))) => t,
                    Some(Ok(Message::Close(_))) | None => return Ok(SessionEnd::Closed),
                    Some(Ok(_)) => continue,
                    Some(Err(e)) => return Err(e.into()),
                };
                let msg = match serde_json::from_str::<ServerMsg>(&text) {
                    Ok(m) => m,
                    Err(e) => {
                        tracing::debug!("bad server message: {e}");
                        continue;
                    }
                };
                if let ServerMsg::Rejected { reason } = msg {
                    return Ok(SessionEnd::Rejected(reason));
                }
                handle_server_msg(agent, msg);
            }
            out = outbox.recv() => {
                let Some(msg) = out else { return Ok(SessionEnd::Closed) };
                ws.send(Message::text(serde_json::to_string(&msg)?)).await?;
            }
            changed = sessions.changed(), if watching => {
                if changed.is_err() {
                    watching = false;
                    continue;
                }
                sessions.mark_unchanged();
                let screen = AgentMsg::Screen { screen: agent.runner.screen() };
                ws.send(Message::text(serde_json::to_string(&screen)?)).await?;
            }
        }
    }
}

fn handle_server_msg(agent: &Agent, msg: ServerMsg) {
    let now = Utc::now();
    match msg {
        ServerMsg::Welcome { host_id, status, token } => {
            {
                let mut st = agent.state();
                st.host_id = Some(host_id);
                st.status = match status {
                    HostStatus::Pending => AgentStatus::Pending,
                    HostStatus::Approved => AgentStatus::Approved,
                };
            }
            let mut cfg = agent.config.lock().expect("config mutex poisoned");
            let changed = cfg.host_id != Some(host_id) || token.is_some();
            cfg.host_id = Some(host_id);
            if token.is_some() {
                tracing::info!("approved by server; token stored");
                cfg.token = token;
            }
            drop(cfg);
            if changed {
                agent.save_config();
            }
            if status == HostStatus::Pending {
                tracing::info!(host = %host_id, "waiting for approval in the control deck");
            }
        }
        ServerMsg::Assigned { tasks, runs, server_now } => {
            let ended = {
                let mut st = agent.state();
                st.observe_clock(server_now, now);
                st.apply_assigned(tasks, runs)
            };
            for task_id in ended {
                agent.stop_run(task_id);
            }
        }
        ServerMsg::RunUpdate { run, server_now } => {
            let task_id = run.task_id;
            let (fire, stopped) = {
                let mut st = agent.state();
                st.observe_clock(server_now, now);
                st.apply_run(run)
            };
            if stopped {
                agent.stop_run(task_id);
            }
            if let Some(f) = fire {
                agent.fire(f);
            }
        }
        ServerMsg::TestRun { actions } => {
            tracing::info!("test run requested");
            let ctx = Ctx { task_id: None, run_id: None, runner: agent.runner.clone(), results: agent.results.clone() };
            tokio::spawn(exec::execute(actions, ctx));
        }
        ServerMsg::Dismissed { task_id, run_id } => {
            let ours = agent.state().take_stopped(task_id, run_id);
            if ours {
                agent.stop_run(task_id);
            }
        }
        ServerMsg::HostOp { op } => {
            tokio::spawn(exec::host_op(op, agent.runner.clone(), agent.results.clone()));
        }
        ServerMsg::Rejected { .. } => {}
    }
    agent.notify();
}

/// Serve the local client display over WebSocket (loopback only).
async fn serve_ui(agent: Agent, listener: TcpListener) {
    loop {
        let Ok((stream, _)) = listener.accept().await else { continue };
        let agent = agent.clone();
        tokio::spawn(async move {
            let Ok(mut ws) = tokio_tungstenite::accept_async(stream).await else { return };
            let mut changed = agent.changed.subscribe();
            let mut heartbeat = tokio::time::interval(Duration::from_secs(5));
            loop {
                tokio::select! {
                    // Periodic resend keeps the display's clock reference fresh.
                    _ = heartbeat.tick() => {}
                    r = changed.changed() => if r.is_err() { return },
                    incoming = ws.next() => {
                        match incoming {
                            // The display only listens; this arm just notices it going away.
                            Some(Ok(Message::Close(_))) | None | Some(Err(_)) => return,
                            Some(Ok(_)) => {}
                        }
                        continue;
                    }
                }
                let ev = agent.state().ui_event(Utc::now());
                let json = serde_json::to_string(&ev).expect("serializable");
                if ws.send(Message::text(json)).await.is_err() {
                    return;
                }
            }
        });
    }
}
