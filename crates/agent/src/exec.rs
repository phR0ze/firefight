//! Executes a timer's actions on this machine and reports the results.

use std::process::Stdio;
use std::sync::Arc;
use std::time::Duration;

use chrono::Utc;
use firefight_core::model::{Action, ActionKind, ActionMode, ActionResult, ClientOp, RunId, ScreenState, TimerId};
use tokio::io::{AsyncBufReadExt, BufReader};
use tokio::process::Command;
use tokio::sync::mpsc;
use tokio::task::{AbortHandle, JoinHandle};
use uuid::Uuid;

use crate::session::Sessions;
use crate::sound::SoundPlayer;

/// Commands still running after this long are killed.
const COMMAND_TIMEOUT: Duration = Duration::from_secs(10 * 60);
const MAX_MESSAGE: usize = 200;
/// What the `play-sound` helper prints once its sound is playing.
pub const SOUND_STARTED: &str = "playing";

/// Where and as whom actions run.
#[derive(Clone)]
pub enum Runner {
    /// The agent runs inside the user's desktop session, so everything runs as the agent itself.
    /// `sessions` is only used to report the screen and to log out, lock and unlock it.
    User { sound: SoundPlayer, sessions: Sessions },
    /// The agent is a system service. Commands and sounds run as the user logged in on the screen
    /// (skipped if nobody is); the built-in session and power actions run as the agent itself.
    System {
        sessions: Sessions,
        /// Set on this machine, never by the server.
        login_command: Option<Arc<str>>,
    },
}

impl Runner {
    pub fn sessions(&self) -> &Sessions {
        match self {
            Runner::User { sessions, .. } | Runner::System { sessions, .. } => sessions,
        }
    }

    /// The session on the screen, as reported to the control deck.
    pub fn screen(&self) -> ScreenState {
        let session = self.sessions().borrow().clone();
        ScreenState {
            logged_in: session.is_some(),
            locked: session.is_some_and(|s| s.locked),
            can_login: matches!(self, Runner::System { login_command: Some(_), .. }),
        }
    }

    /// Silence the sounds started for `timer_id`. In system mode they play in a helper process,
    /// which dies with its aborted action.
    pub fn stop(&self, timer_id: TimerId) {
        if let Runner::User { sound, .. } = self {
            sound.stop(timer_id);
        }
    }

    /// A command for `program` in the user's desktop session, or why it can't run now.
    fn in_session(&self, program: impl AsRef<std::ffi::OsStr>) -> Result<Command, String> {
        match self {
            Runner::User { .. } => Ok(Command::new(program)),
            Runner::System { sessions, .. } => {
                let session = sessions.borrow().clone().ok_or("skipped: nobody is logged in")?;
                session.command(program).map_err(|e| e.to_string())
            }
        }
    }
}

pub struct Ctx {
    pub timer_id: Option<TimerId>,
    pub run_id: Option<RunId>,
    pub runner: Runner,
    pub results: mpsc::UnboundedSender<ActionResult>,
}

/// Aborts the spawned actions when dropped, so aborting [`execute`] stops them too.
struct AbortOnDrop(Vec<AbortHandle>);

impl Drop for AbortOnDrop {
    fn drop(&mut self) {
        for h in &self.0 {
            h.abort();
        }
    }
}

/// Run actions in order. `AfterPrevious` actions wait for the action before
/// them to finish; `Parallel` actions start immediately.
pub async fn execute(actions: Vec<Action>, ctx: Ctx) {
    let ctx = std::sync::Arc::new(ctx);
    let mut spawned = AbortOnDrop(vec![]);
    let mut prev: Option<JoinHandle<()>> = None;
    let mut all = vec![];
    for action in actions {
        if action.mode == ActionMode::AfterPrevious
            && let Some(h) = prev.take()
        {
            let _ = h.await;
        }
        let ctx = ctx.clone();
        let h = tokio::spawn(async move { run_action(action, &ctx).await });
        spawned.0.push(h.abort_handle());
        if let Some(p) = prev.replace(h) {
            all.push(p);
        }
    }
    all.extend(prev);
    for h in all {
        let _ = h.await;
    }
}

async fn run_action(action: Action, ctx: &Ctx) {
    let report = |ok: bool, exit_code: Option<i32>, message: String| {
        let _ = ctx.results.send(ActionResult {
            timer_id: ctx.timer_id,
            run_id: ctx.run_id,
            action_id: action.id,
            ok,
            exit_code,
            message: truncate(message),
            at: Utc::now(),
        });
    };
    match &action.kind {
        ActionKind::Command { cmd } => {
            tracing::info!("running command: {cmd}");
            let mut sh = match ctx.runner.in_session("sh") {
                Ok(sh) => sh,
                Err(e) => return report(false, None, e),
            };
            sh.arg("-c").arg(cmd);
            match run_command(sh).await {
                Ok((code, msg)) => report(code == Some(0), code, msg),
                Err(e) => report(false, None, e),
            }
        }
        ActionKind::Sound { sound, volume, duration_secs } => match &ctx.runner {
            Runner::User { sound: player, .. } => {
                let duration = duration_secs.map(|s| Duration::from_secs(s.into()));
                match player.play(ctx.timer_id, sound.clone(), *volume, duration).await {
                    Ok(done) => {
                        report(true, None, format!("playing {sound}"));
                        let _ = done.await;
                    }
                    Err(e) => report(false, None, e),
                }
            }
            Runner::System { .. } => {
                // Played by a helper in the user's session, where their audio server is reachable.
                let exe = match std::env::current_exe() {
                    Ok(exe) => exe,
                    Err(e) => return report(false, None, format!("can't find the agent binary: {e}")),
                };
                let mut helper = match ctx.runner.in_session(&exe) {
                    Ok(c) => c,
                    Err(e) => return report(false, None, e),
                };
                helper.arg("play-sound").arg(sound).arg(volume.to_string());
                if let Some(secs) = duration_secs {
                    helper.arg(secs.to_string());
                }
                match play_helper(helper, || report(true, None, format!("playing {sound}"))).await {
                    Ok(()) => {}
                    Err((code, msg)) => report(false, code, msg),
                }
            }
        },
        ActionKind::Login => {
            let (ok, code, msg) = login(&ctx.runner).await;
            report(ok, code, msg)
        }
        ActionKind::Logout | ActionKind::Lock | ActionKind::Shutdown => {
            let op = match action.kind {
                ActionKind::Logout => ClientOp::Logout,
                ActionKind::Lock => ClientOp::Lock,
                _ => ClientOp::Shutdown,
            };
            let (ok, code, msg) = run_op(op, &ctx.runner).await;
            report(ok, code, msg)
        }
        ActionKind::Unlock => {
            tracing::info!("unlocking all sessions");
            let mut cmd = Command::new("loginctl");
            cmd.arg("unlock-sessions");
            match run_command(cmd).await {
                Ok((code, msg)) => report(code == Some(0), code, msg),
                Err(e) => report(false, None, e),
            }
        }
    }
}

/// How an action or client operation went: whether it worked, the exit code, and a message.
type Outcome = (bool, Option<i32>, String);

fn outcome(ran: Result<(Option<i32>, String), String>) -> Outcome {
    match ran {
        Ok((code, msg)) => (code == Some(0), code, msg),
        Err(e) => (false, None, e),
    }
}

async fn login(runner: &Runner) -> Outcome {
    let Runner::System { sessions, login_command } = runner else {
        return (false, None, "logging in needs the agent to run as a system service".into());
    };
    if let Some(s) = sessions.borrow().clone() {
        return (true, None, format!("{} is already logged in", s.user.name));
    }
    let Some(login) = login_command else {
        return (false, None, "no login command is set on this machine".into());
    };
    tracing::info!("logging in with: {login}");
    let mut sh = Command::new("sh");
    sh.arg("-c").arg(&**login);
    outcome(run_command(sh).await)
}

/// Carry out a client operation from the control deck. How it went is reported as an action
/// result with no timer and a nil action id, with a message that says what was done.
pub async fn client_op(op: ClientOp, runner: Runner, results: mpsc::UnboundedSender<ActionResult>) {
    tracing::info!("{} requested from the control deck", op.name());
    let (ok, exit_code, message) = run_op(op, &runner).await;
    let message = if ok { message } else { format!("{} failed: {message}", op.name()) };
    let _ = results.send(ActionResult {
        timer_id: None,
        run_id: None,
        action_id: Uuid::nil(),
        ok,
        exit_code,
        message: truncate(message),
        at: Utc::now(),
    });
}

/// Log in, log out, lock, unlock or shut down, for the deck's buttons and the matching timer
/// actions. Session operations act on the session on the screen.
async fn run_op(op: ClientOp, runner: &Runner) -> Outcome {
    let session = runner.sessions().borrow().clone();
    match (op, session) {
        (ClientOp::Login, _) => match login(runner).await {
            // Ran the login command, rather than finding someone already logged in.
            (true, Some(code), _) => (true, Some(code), "logged in".into()),
            other => other,
        },
        (ClientOp::Shutdown, _) => {
            let mut cmd = Command::new("systemctl");
            cmd.arg("poweroff");
            done(outcome(run_command(cmd).await), "shutting down")
        }
        (ClientOp::Logout | ClientOp::Lock | ClientOp::Unlock, None) => (false, None, "nobody is logged in".into()),
        (ClientOp::Logout | ClientOp::Lock | ClientOp::Unlock, Some(s)) => {
            let (verb, did) = match op {
                ClientOp::Logout => ("terminate-session", "logged out"),
                ClientOp::Lock => ("lock-session", "locked the screen"),
                _ => ("unlock-session", "unlocked the screen"),
            };
            let mut cmd = Command::new("loginctl");
            cmd.arg(verb).arg(&s.id);
            done(outcome(run_command(cmd).await), did)
        }
    }
}

/// `outcome` with its message replaced by `did` when it worked.
fn done(outcome: Outcome, did: &str) -> Outcome {
    match outcome {
        (true, code, _) => (true, code, did.into()),
        failed => failed,
    }
}

/// Kills a command's process group when dropped before the command exits (timeout or
/// abort), so whatever `sh -c` started dies with it.
struct KillGroup(Option<u32>);

impl Drop for KillGroup {
    fn drop(&mut self) {
        if let Some(pgid) = self.0 {
            // SAFETY: killpg only sends a signal; the group was created for this command.
            unsafe { libc::killpg(pgid as libc::pid_t, libc::SIGKILL) };
        }
    }
}

async fn run_command(mut cmd: Command) -> Result<(Option<i32>, String), String> {
    let child = cmd
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::piped())
        .process_group(0)
        .kill_on_drop(true)
        .spawn()
        .map_err(|e| format!("failed to start: {e}"))?;
    let mut group = KillGroup(child.id());
    let out = tokio::time::timeout(COMMAND_TIMEOUT, child.wait_with_output())
        .await
        .map_err(|_| format!("timed out after {}s", COMMAND_TIMEOUT.as_secs()))?
        .map_err(|e| e.to_string())?;
    // Exited normally: leave anything it backgrounded running, as before.
    group.0 = None;
    let code = out.status.code();
    Ok((code, last_line(&out.stderr, code)))
}

/// Run the `play-sound` helper: `started` is called once it reports its sound playing, and this
/// returns when the sound ends. Fails with the helper's exit code and error if it never started.
async fn play_helper(mut cmd: Command, started: impl FnOnce()) -> Result<(), (Option<i32>, String)> {
    let mut child = cmd
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .process_group(0)
        .kill_on_drop(true)
        .spawn()
        .map_err(|e| (None, format!("failed to start: {e}")))?;
    let mut group = KillGroup(child.id());
    let stdout = child.stdout.take().expect("piped");
    let playing = matches!(BufReader::new(stdout).lines().next_line().await, Ok(Some(l)) if l == SOUND_STARTED);
    if playing {
        started();
    }
    let out = child.wait_with_output().await.map_err(|e| (None, e.to_string()))?;
    group.0 = None;
    if playing {
        return Ok(());
    }
    let code = out.status.code();
    Err((code, last_line(&out.stderr, code)))
}

/// The last non-empty line of stderr, or how the process ended.
fn last_line(stderr: &[u8], code: Option<i32>) -> String {
    let stderr = String::from_utf8_lossy(stderr);
    match stderr.lines().rev().find(|l| !l.trim().is_empty()) {
        Some(line) => line.trim().to_string(),
        None => match code {
            Some(c) => format!("exit {c}"),
            None => "killed by signal".into(),
        },
    }
}

fn truncate(mut s: String) -> String {
    if s.len() > MAX_MESSAGE {
        let mut end = MAX_MESSAGE;
        while !s.is_char_boundary(end) {
            end -= 1;
        }
        s.truncate(end);
        s.push('…');
    }
    s
}

#[cfg(test)]
mod tests {
    use super::*;
    use uuid::Uuid;

    fn cmd(c: &str, mode: ActionMode) -> Action {
        Action { id: Uuid::new_v4(), kind: ActionKind::Command { cmd: c.into() }, mode }
    }

    fn user_runner() -> Runner {
        let (_, sessions) = tokio::sync::watch::channel(None);
        Runner::User { sound: SoundPlayer::spawn(), sessions }
    }

    async fn run(actions: Vec<Action>) -> Vec<ActionResult> {
        let (tx, mut rx) = mpsc::unbounded_channel();
        let ctx = Ctx { timer_id: None, run_id: None, runner: user_runner(), results: tx };
        execute(actions, ctx).await;
        let mut out = vec![];
        while let Ok(r) = rx.try_recv() {
            out.push(r);
        }
        out
    }

    #[tokio::test]
    async fn reports_exit_codes_and_stderr() {
        let results =
            run(vec![cmd("true", ActionMode::Parallel), cmd("echo boom >&2; exit 3", ActionMode::Parallel)]).await;
        assert_eq!(results.len(), 2);
        let failed = results.iter().find(|r| !r.ok).unwrap();
        assert_eq!((failed.exit_code, failed.message.as_str()), (Some(3), "boom"));
    }

    #[tokio::test]
    async fn after_previous_waits_for_exit() {
        let dir = std::env::temp_dir().join(format!("firefight-exec-{}", Uuid::new_v4()));
        std::fs::create_dir_all(&dir).unwrap();
        let f = dir.join("seq");
        let results = run(vec![
            cmd(&format!("sleep 0.3; echo a >> {}", f.display()), ActionMode::Parallel),
            cmd(&format!("echo b >> {}", f.display()), ActionMode::AfterPrevious),
        ])
        .await;
        assert!(results.iter().all(|r| r.ok));
        assert_eq!(std::fs::read_to_string(&f).unwrap(), "a\nb\n");
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn aborting_stops_commands_and_their_children() {
        let dir = std::env::temp_dir().join(format!("firefight-exec-{}", Uuid::new_v4()));
        std::fs::create_dir_all(&dir).unwrap();
        let (bg, next) = (dir.join("bg"), dir.join("next"));
        let task = tokio::spawn(run(vec![
            // The subshell outlives `sh` unless its whole process group is killed.
            cmd(&format!("(sleep 0.3; touch {}) & wait", bg.display()), ActionMode::Parallel),
            cmd(&format!("touch {}", next.display()), ActionMode::AfterPrevious),
        ]));
        tokio::time::sleep(Duration::from_millis(100)).await;
        task.abort();
        tokio::time::sleep(Duration::from_millis(500)).await;
        assert!(!bg.exists(), "running command killed");
        assert!(!next.exists(), "later actions never start");
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn unknown_sound_is_reported() {
        let a = Action {
            id: Uuid::new_v4(),
            kind: ActionKind::Sound { sound: "nope".into(), volume: 1.0, duration_secs: None },
            mode: ActionMode::Parallel,
        };
        let results = run(vec![a]).await;
        assert!(!results[0].ok);
    }

    #[test]
    fn truncates_on_char_boundary() {
        let s = truncate("é".repeat(150));
        assert!(s.ends_with('…'));
        assert!(s.len() <= MAX_MESSAGE + '…'.len_utf8());
    }
}
