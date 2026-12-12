//! System mode: tracks the desktop session on the machine's screen (via logind) and starts
//! processes inside it, as its user and with its environment.

use std::collections::HashMap;
use std::ffi::{CStr, CString, OsStr, OsString};
use std::io;
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::MetadataExt;
use std::path::PathBuf;
use std::process::Stdio;
use std::sync::Arc;
use std::time::{Duration, Instant};

use tokio::process::Command;
use tokio::sync::watch;

/// How often logind is asked which session is on the screen.
const POLL: Duration = Duration::from_secs(2);
const SEAT: &str = "seat0";

/// Screensavers that lock the screen without telling logind (no `LockedHint`), such as
/// xfce4-screensaver, asked over the session's D-Bus instead. Desktop-specific ones go first: some
/// desktops own the freedesktop name only to take inhibit requests.
const SCREENSAVERS: &[&str] =
    &["org.xfce.ScreenSaver", "org.mate.ScreenSaver", "org.cinnamon.ScreenSaver", "org.freedesktop.ScreenSaver"];
/// How long to wait before asking every screensaver again when none answered (it may start late).
const REPROBE: Duration = Duration::from_secs(30);

/// A graphical user session on the machine's screen.
#[derive(Debug, PartialEq, Eq)]
pub struct Session {
    /// logind's session id.
    pub id: String,
    pub user: User,
    /// Whether the desktop's screen locker reports the session locked (logind's `LockedHint`).
    pub locked: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct User {
    pub uid: u32,
    pub gid: u32,
    pub name: String,
    pub home: PathBuf,
    pub shell: PathBuf,
    /// Supplementary groups (e.g. `audio`).
    pub groups: Vec<libc::gid_t>,
}

pub type Sessions = watch::Receiver<Option<Arc<Session>>>;
type Env = Vec<(OsString, OsString)>;

/// Poll logind in the background and publish the session on the screen whenever it, or whether it
/// is locked, changes.
pub fn watch() -> Sessions {
    let (tx, rx) = watch::channel::<Option<Arc<Session>>>(None);
    tokio::spawn(async move {
        let mut tick = tokio::time::interval(POLL);
        let mut saver = Saver::default();
        loop {
            tick.tick().await;
            let tracked = tx.borrow().as_ref().map(|s| s.id.clone());
            let polled = tokio::task::spawn_blocking(move || {
                let next = screen_session(tracked.as_deref()).map(|next| {
                    next.map(|mut s| {
                        s.locked = s.locked || saver.active(&s);
                        s
                    })
                });
                (next, saver)
            })
            .await;
            let next = match polled {
                Ok((Ok(next), s)) => {
                    saver = s;
                    next
                }
                Ok((Err(e), s)) => {
                    saver = s;
                    tracing::debug!("asking logind for the active session failed: {e:#}");
                    continue;
                }
                Err(_) => {
                    saver = Saver::default();
                    continue;
                }
            };
            tx.send_if_modified(|cur| {
                let key = |s: Option<&Session>| s.map(|s| (s.id.clone(), s.locked));
                let (was, now) = (key(cur.as_deref()), key(next.as_ref()));
                if was == now {
                    return false;
                }
                match &next {
                    Some(s) if was.is_some_and(|(id, _)| id == s.id) => {
                        tracing::info!(session = %s.id, "screen {}", if s.locked { "locked" } else { "unlocked" })
                    }
                    Some(s) => tracing::info!(session = %s.id, user = %s.user.name, "desktop session on the screen"),
                    None => tracing::info!("nobody is logged in on the screen"),
                }
                *cur = next.map(Arc::new);
                true
            });
            if tx.is_closed() {
                return;
            }
        }
    });
    rx
}

/// Which of [`SCREENSAVERS`] answers in the session on the screen, found by asking each in turn.
#[derive(Default)]
struct Saver {
    session: Option<String>,
    service: Option<&'static str>,
    probed: Option<Instant>,
}

impl Saver {
    /// Whether the screensaver in `session` is active, and so (on these desktops) locked.
    fn active(&mut self, session: &Session) -> bool {
        if self.session.as_deref() != Some(session.id.as_str()) {
            *self = Saver { session: Some(session.id.clone()), ..Saver::default() };
        }
        if let Some(service) = self.service {
            match session.screensaver_active(service) {
                Some(active) => return active,
                None => self.service = None,
            }
        }
        if self.probed.is_some_and(|at| at.elapsed() < REPROBE) {
            return false;
        }
        self.probed = Some(Instant::now());
        for &service in SCREENSAVERS {
            if let Some(active) = session.screensaver_active(service) {
                tracing::debug!(session = %session.id, "{service} reports the screensaver state");
                self.service = Some(service);
                return active;
            }
        }
        false
    }
}

/// D-Bus object path of a screensaver service: `org.xfce.ScreenSaver` -> `/org/xfce/ScreenSaver`.
fn screensaver_path(service: &str) -> String {
    format!("/{}", service.replace('.', "/"))
}

/// The graphical user session on the screen. When the screen shows something else (a greeter-based
/// lock screen, a text console), the session tracked so far stays as long as it is still open.
fn screen_session(tracked: Option<&str>) -> anyhow::Result<Option<Session>> {
    let active = loginctl(&["show-seat", SEAT, "-p", "ActiveSession", "--value"])?;
    let active = active.trim();
    if !active.is_empty()
        && let Some(s) = graphical_session(active)?
    {
        return Ok(Some(s));
    }
    match tracked {
        Some(id) => graphical_session(id),
        None => Ok(None),
    }
}

/// The session `id` if it's an open graphical session of a regular user.
fn graphical_session(id: &str) -> anyhow::Result<Option<Session>> {
    let Ok(out) = loginctl(&[
        "show-session",
        id,
        "-p",
        "User",
        "-p",
        "Class",
        "-p",
        "Type",
        "-p",
        "State",
        "-p",
        "Remote",
        "-p",
        "LockedHint",
    ]) else {
        // Gone already.
        return Ok(None);
    };
    let props = parse_props(&out);
    let get = |k: &str| props.get(k).map(String::as_str).unwrap_or_default();
    let graphical = matches!(get("Type"), "x11" | "wayland");
    if get("Class") != "user" || !graphical || get("Remote") == "yes" || get("State") == "closing" {
        return Ok(None);
    }
    let uid: u32 = get("User").parse().map_err(|_| anyhow::anyhow!("session {id} has no user"))?;
    Ok(Some(Session { id: id.to_string(), user: User::lookup(uid)?, locked: get("LockedHint") == "yes" }))
}

fn loginctl(args: &[&str]) -> anyhow::Result<String> {
    let out = std::process::Command::new("loginctl").args(args).output()?;
    if !out.status.success() {
        anyhow::bail!("loginctl {}: {}", args.join(" "), String::from_utf8_lossy(&out.stderr).trim());
    }
    Ok(String::from_utf8_lossy(&out.stdout).into_owned())
}

fn parse_props(out: &str) -> HashMap<String, String> {
    out.lines().filter_map(|l| l.split_once('=')).map(|(k, v)| (k.to_string(), v.to_string())).collect()
}

impl User {
    pub fn lookup(uid: u32) -> anyhow::Result<Self> {
        let mut buf = vec![0u8; 16 * 1024];
        // SAFETY: passwd is plain data; getpwuid_r fills it with pointers into `buf`, which outlives
        // every read below.
        let mut pw: libc::passwd = unsafe { std::mem::zeroed() };
        let mut found = std::ptr::null_mut();
        let rc = unsafe { libc::getpwuid_r(uid, &mut pw, buf.as_mut_ptr().cast(), buf.len(), &mut found) };
        if rc != 0 || found.is_null() {
            anyhow::bail!("no user with uid {uid}");
        }
        let text = |p: *const libc::c_char| unsafe { CStr::from_ptr(p) }.to_bytes().to_vec();
        let name = CString::new(text(pw.pw_name))?;
        let home = PathBuf::from(OsStr::from_bytes(&text(pw.pw_dir)));
        let shell = PathBuf::from(OsStr::from_bytes(&text(pw.pw_shell)));
        let gid = pw.pw_gid;

        let mut groups = vec![0 as libc::gid_t; 64];
        loop {
            let mut n = groups.len() as libc::c_int;
            // SAFETY: `groups` holds `n` entries; getgrouplist reports how many it needs when short.
            let rc = unsafe { libc::getgrouplist(name.as_ptr(), gid, groups.as_mut_ptr(), &mut n) };
            if rc >= 0 {
                groups.truncate(n as usize);
                break;
            }
            groups.resize((n as usize).max(groups.len() * 2), 0);
        }
        Ok(Self { uid, gid, name: name.into_string()?, home, shell, groups })
    }
}

impl Session {
    /// A command that runs as the session's user, with the session's environment, so it can reach
    /// the user's display, D-Bus session bus and audio server.
    pub fn command(&self, program: impl AsRef<OsStr>) -> io::Result<Command> {
        let user = self.user.clone();
        // SAFETY: geteuid has no preconditions.
        let euid = unsafe { libc::geteuid() };
        if euid != 0 && euid != user.uid {
            return Err(io::Error::new(
                io::ErrorKind::PermissionDenied,
                format!("the agent needs root to run things in {}'s session", user.name),
            ));
        }
        let mut cmd = Command::new(program);
        cmd.env_clear().envs(self.env()).current_dir(&user.home);
        if euid == 0 && user.uid != 0 {
            // SAFETY: setgroups/setgid/setuid are async-signal-safe and only read `user`, which was
            // fully built before the fork. Groups go first, while the child still has root.
            unsafe {
                cmd.pre_exec(move || {
                    if libc::setgroups(user.groups.len(), user.groups.as_ptr()) != 0
                        || libc::setgid(user.gid) != 0
                        || libc::setuid(user.uid) != 0
                    {
                        return Err(io::Error::last_os_error());
                    }
                    Ok(())
                });
            }
        }
        Ok(cmd)
    }

    /// Ask `service` whether its screensaver is active, as the session's user over its D-Bus. `None`
    /// if nothing by that name answers.
    fn screensaver_active(&self, service: &str) -> Option<bool> {
        // Never D-Bus activate the screensaver: started that way it runs outside the desktop
        // session, so it ignores logind's lock requests (`loginctl lock-session`).
        let mut cmd = self.command("busctl").ok()?;
        cmd.args(["--user", "--auto-start=no", "--timeout=1", "call", service])
            .arg(screensaver_path(service))
            .args([service, "GetActive"]);
        let out = cmd.as_std_mut().stdin(Stdio::null()).stderr(Stdio::null()).output().ok()?;
        if !out.status.success() {
            return None;
        }
        Some(String::from_utf8_lossy(&out.stdout).trim() == "b true")
    }

    /// The environment of the session's desktop: taken from one of the user's processes in the
    /// session, with the basics filled in if the desktop hasn't started yet.
    fn env(&self) -> Env {
        let mut env = desktop_env(&self.id, self.user.uid).unwrap_or_default();
        let runtime = format!("/run/user/{}", self.user.uid);
        let defaults = [
            ("HOME", self.user.home.as_os_str().to_owned()),
            ("USER", self.user.name.clone().into()),
            ("LOGNAME", self.user.name.clone().into()),
            ("SHELL", self.user.shell.as_os_str().to_owned()),
            ("PATH", std::env::var_os("PATH").unwrap_or_else(|| "/usr/bin:/bin".into())),
            ("XDG_RUNTIME_DIR", runtime.clone().into()),
            ("DBUS_SESSION_BUS_ADDRESS", format!("unix:path={runtime}/bus").into()),
            ("XDG_SESSION_ID", self.id.clone().into()),
        ];
        for (k, v) in defaults {
            if !env.iter().any(|(ek, _)| ek == k) {
                env.push((k.into(), v));
            }
        }
        env
    }
}

/// Variables a desktop process has once the session is up; the process with the most of them wins.
const DESKTOP_VARS: &[&str] =
    &["DISPLAY", "WAYLAND_DISPLAY", "XAUTHORITY", "DBUS_SESSION_BUS_ADDRESS", "XDG_RUNTIME_DIR"];

fn desktop_env(session: &str, uid: u32) -> Option<Env> {
    let scope = format!("/session-{session}.scope");
    let mut best: Option<(usize, u32, Env)> = None;
    for entry in std::fs::read_dir("/proc").ok()?.flatten() {
        let Some(pid) = entry.file_name().to_str().and_then(|s| s.parse::<u32>().ok()) else { continue };
        let dir = entry.path();
        if dir.metadata().ok().map(|m| m.uid()) != Some(uid) {
            continue;
        }
        let in_session = std::fs::read_to_string(dir.join("cgroup"))
            .is_ok_and(|cg| cg.lines().any(|l| l.trim_end().ends_with(&scope)));
        if !in_session {
            continue;
        }
        let Ok(raw) = std::fs::read(dir.join("environ")) else { continue };
        let env = parse_environ(&raw);
        let has_display = env.iter().any(|(k, _)| k == "DISPLAY" || k == "WAYLAND_DISPLAY");
        if !has_display {
            continue;
        }
        let score = env.iter().filter(|(k, _)| DESKTOP_VARS.iter().any(|v| k == v)).count();
        // Lowest pid on a tie: the session's first desktop process rather than one of its children.
        if best.as_ref().is_none_or(|(s, p, _)| score > *s || (score == *s && pid < *p)) {
            best = Some((score, pid, env));
        }
    }
    best.map(|(_, _, env)| env)
}

fn parse_environ(raw: &[u8]) -> Env {
    raw.split(|b| *b == 0)
        .filter_map(|kv| {
            let eq = kv.iter().position(|b| *b == b'=')?;
            (eq > 0).then(|| (OsStr::from_bytes(&kv[..eq]).to_owned(), OsStr::from_bytes(&kv[eq + 1..]).to_owned()))
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_loginctl_properties() {
        let p = parse_props("User=1000\nClass=user\nType=x11\nState=active\n");
        assert_eq!((p["User"].as_str(), p["Type"].as_str()), ("1000", "x11"));
    }

    #[test]
    fn parses_environ_blocks() {
        let env = parse_environ(b"DISPLAY=:0\0EMPTY=\0A=b=c\0junk\0");
        let pairs: Vec<_> =
            env.iter().map(|(k, v)| (k.to_str().unwrap().to_string(), v.to_str().unwrap().to_string())).collect();
        assert_eq!(pairs, [("DISPLAY", ":0"), ("EMPTY", ""), ("A", "b=c")].map(|(k, v)| (k.into(), v.into())));
    }

    #[test]
    fn looks_up_the_current_user() {
        // SAFETY: getuid has no preconditions.
        let uid = unsafe { libc::getuid() };
        let user = User::lookup(uid).unwrap();
        assert_eq!(user.uid, uid);
        assert!(!user.name.is_empty());
    }
}
