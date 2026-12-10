//! Keeps the client display app running: for as long as the agent runs, or in system mode, for as
//! long as someone is logged in on the screen.

use std::io;
use std::os::unix::process::CommandExt;
use std::path::PathBuf;
use std::process::Command;
use std::time::{Duration, Instant};

use crate::session::{Session, Sessions};

/// Gives the desktop's tray host time to come up at login, or the tray icon is missed.
const START_DELAY: Duration = Duration::from_secs(5);
/// A display that ran this long was healthy, so the next restart is quick again.
const HEALTHY_RUN: Duration = Duration::from_secs(60);
const MAX_BACKOFF: Duration = Duration::from_secs(30);

/// The client display to launch: the `firefight` app and any extra arguments for it.
#[derive(Debug, Clone)]
pub struct Display {
    pub program: PathBuf,
    pub args: Vec<String>,
}

impl Display {
    fn args(&self, ui_port: u16) -> impl Iterator<Item = String> {
        self.args.iter().cloned().chain([String::from("--mode=client"), format!("--agent-port={ui_port}")])
    }

    fn command(&self, ui_port: u16) -> Command {
        let mut cmd = Command::new(&self.program);
        cmd.args(self.args(ui_port));
        // The display must not outlive the agent, however the agent ends.
        // SAFETY: prctl is async-signal-safe and touches no memory of the parent.
        unsafe {
            cmd.pre_exec(|| match libc::prctl(libc::PR_SET_PDEATHSIG, libc::SIGTERM) {
                -1 => Err(io::Error::last_os_error()),
                _ => Ok(()),
            });
        }
        cmd
    }
}

/// Launch the display and relaunch it whenever it exits. It is stopped when the agent exits.
pub fn supervise(display: Display, ui_port: u16) {
    // A dedicated thread that never ends: the parent-death signal fires when the thread that
    // spawned the child exits, so a short-lived thread would take the display down with it.
    std::thread::Builder::new()
        .name("firefight-display".into())
        .spawn(move || run(&display, ui_port))
        .expect("spawn display thread");
}

fn run(display: &Display, ui_port: u16) {
    std::thread::sleep(START_DELAY);
    let mut backoff = Duration::from_secs(1);
    // Named apart from `display`, which tracing's macros treat as their own helper.
    let program = display.program.display();
    loop {
        let started = Instant::now();
        tracing::info!("starting the client display {program}");
        match display.command(ui_port).status() {
            Ok(status) => tracing::warn!("client display exited ({status}); restarting it"),
            Err(e) => tracing::error!("failed to start the client display {program}: {e}"),
        }
        if started.elapsed() >= HEALTHY_RUN {
            backoff = Duration::from_secs(1);
        }
        std::thread::sleep(backoff);
        backoff = (backoff * 2).min(MAX_BACKOFF);
    }
}

/// System mode: run the display in the desktop session on the screen, as its user. It starts when
/// someone logs in, is relaunched whenever it exits and is stopped when they log out.
pub fn supervise_sessions(display: Display, ui_port: u16, mut sessions: Sessions) {
    tokio::spawn(async move {
        loop {
            let current = sessions.borrow_and_update().clone();
            if let Some(session) = current {
                tokio::select! {
                    _ = run_in_session(&display, ui_port, &session) => {}
                    _ = session_ends(&mut sessions, &session.id) => {}
                }
                // Dropping `run_in_session` killed the display, if it was running.
                tracing::info!("session {} ended, stopping its client display", session.id);
            } else if sessions.changed().await.is_err() {
                return;
            }
        }
    });
}

/// Wait until the session on the screen is no longer `id` (locking it doesn't count).
async fn session_ends(sessions: &mut Sessions, id: &str) {
    loop {
        if sessions.changed().await.is_err() {
            return std::future::pending().await;
        }
        if sessions.borrow().as_ref().is_none_or(|s| s.id != id) {
            return;
        }
    }
}

async fn run_in_session(display: &Display, ui_port: u16, session: &Session) {
    tokio::time::sleep(START_DELAY).await;
    let mut backoff = Duration::from_secs(1);
    let program = display.program.display();
    loop {
        let started = Instant::now();
        tracing::info!("starting the client display {program} for {}", session.user.name);
        let spawned = session
            .command(&display.program)
            .and_then(|mut cmd| cmd.args(display.args(ui_port)).kill_on_drop(true).spawn());
        match spawned {
            Ok(mut child) => match child.wait().await {
                Ok(status) => tracing::warn!("client display exited ({status}); restarting it"),
                Err(e) => tracing::error!("waiting for the client display failed: {e}"),
            },
            Err(e) => tracing::error!("failed to start the client display {program}: {e}"),
        }
        if started.elapsed() >= HEALTHY_RUN {
            backoff = Duration::from_secs(1);
        }
        tokio::time::sleep(backoff).await;
        backoff = (backoff * 2).min(MAX_BACKOFF);
    }
}
