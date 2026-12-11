//! Domain model shared by the server, the agent and (via JSON) the Flutter app.

use chrono::{NaiveTime, Weekday};
use serde::{Deserialize, Serialize};
use uuid::Uuid;

pub type TimerId = Uuid;
pub type ClientId = Uuid;
pub type ActionId = Uuid;
pub type RunId = Uuid;

/// A reusable timer definition configured from the control deck.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct TimerDef {
    pub id: TimerId,
    pub name: String,
    pub kind: TimerKind,
    /// Actions executed on every assigned client when the timer finishes.
    #[serde(default)]
    pub actions: Vec<Action>,
    /// Whether client displays bring their window to the front (out of the tray or from
    /// behind other windows) when the timer starts firing.
    #[serde(default = "default_focus_on_fire")]
    pub focus_on_fire: bool,
}

pub fn default_focus_on_fire() -> bool {
    true
}

impl TimerDef {
    /// Checks shared by the admin API and the server's declarative config.
    pub fn validate(&self) -> Result<(), String> {
        if self.name.trim().is_empty() {
            return Err("name is required".into());
        }
        if let TimerKind::Countdown { duration_secs: 0 } = self.kind {
            return Err("duration must be greater than zero".into());
        }
        Ok(())
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum TimerKind {
    /// Counts down a fixed duration once started.
    Countdown { duration_secs: u64 },
    /// Fires at a wall-clock time in the server's local timezone.
    AtTime {
        #[serde(with = "hhmm")]
        time: NaiveTime,
        repeat: Repeat,
    },
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum Repeat {
    /// Fire at the next occurrence of the time, then stop.
    Once,
    Daily,
    /// Monday through Friday.
    Weekdays,
    Days {
        days: Vec<Weekday>,
    },
}

impl Repeat {
    pub fn includes(&self, day: Weekday) -> bool {
        match self {
            Repeat::Once | Repeat::Daily => true,
            Repeat::Weekdays => !matches!(day, Weekday::Sat | Weekday::Sun),
            Repeat::Days { days } => days.contains(&day),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Action {
    pub id: ActionId,
    pub kind: ActionKind,
    #[serde(default)]
    pub mode: ActionMode,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum ActionKind {
    /// Play a bundled sound by name or an absolute file path on the client.
    Sound {
        sound: String,
        /// 0.0 - 1.0
        volume: f32,
        /// Repeat the sound for this many seconds, then stop. `None` plays it once.
        #[serde(default)]
        duration_secs: Option<u32>,
    },
    /// Run a shell command via `sh -c` on the client.
    Command { cmd: String },
    /// Log a user in at the client's screen with the login command configured on the client
    /// itself (system-mode agents only). Skipped if someone is already logged in.
    Login,
    /// Log out the session on the client's screen. Skipped if nobody is logged in.
    Logout,
    /// Lock the session on the client's screen. Skipped if nobody is logged in.
    Lock,
    /// Unlock every locked session on the client (`loginctl unlock-sessions`).
    Unlock,
    /// Shut the client down (`systemctl poweroff`).
    Shutdown,
}

/// How an action is sequenced relative to the one before it.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ActionMode {
    /// Start immediately alongside the previous action.
    #[default]
    Parallel,
    /// Wait for the previous action to finish (command exit) before starting.
    AfterPrevious,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ClientStatus {
    Pending,
    Approved,
}

/// A client as presented to the control deck (no secrets).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ClientView {
    pub id: ClientId,
    pub name: String,
    pub hostname: String,
    pub status: ClientStatus,
    pub online: bool,
    pub last_seen: Option<chrono::DateTime<chrono::Utc>>,
    pub assigned_timers: Vec<TimerId>,
    pub last_result: Option<ActionResult>,
    /// The session on the client's screen, as last reported by its agent. `None` while offline or
    /// when the agent is too old to report it (and so to take [`ClientOp`]s).
    #[serde(default)]
    pub screen: Option<ScreenState>,
}

/// What an agent reports about the desktop session on its machine's screen.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ScreenState {
    /// Whether anyone is logged in on the screen.
    pub logged_in: bool,
    /// Whether that session is locked, as the desktop's screen locker reports it to logind.
    pub locked: bool,
    /// Whether the agent can log a user in (system-mode agents with a login command).
    pub can_login: bool,
}

/// Something the control deck asks a client's machine to do, outside of any timer.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ClientOp {
    Login,
    Logout,
    Lock,
    Unlock,
    Shutdown,
}

impl ClientOp {
    pub const ALL: [ClientOp; 5] = [Self::Login, Self::Logout, Self::Lock, Self::Unlock, Self::Shutdown];

    pub fn parse(s: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|op| op.name() == s)
    }

    pub fn name(self) -> &'static str {
        match self {
            Self::Login => "login",
            Self::Logout => "logout",
            Self::Lock => "lock",
            Self::Unlock => "unlock",
            Self::Shutdown => "shutdown",
        }
    }

    /// Whether this would do anything on a client whose screen is in `screen`.
    pub fn applies(self, screen: &ScreenState) -> bool {
        match self {
            Self::Login => !screen.logged_in && screen.can_login,
            Self::Logout => screen.logged_in,
            Self::Lock => screen.logged_in && !screen.locked,
            Self::Unlock => screen.logged_in && screen.locked,
            Self::Shutdown => true,
        }
    }
}

/// Outcome of a single action executed on a client.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ActionResult {
    pub timer_id: Option<TimerId>,
    pub run_id: Option<RunId>,
    pub action_id: ActionId,
    pub ok: bool,
    pub exit_code: Option<i32>,
    pub message: String,
    pub at: chrono::DateTime<chrono::Utc>,
}

/// Serialize a `NaiveTime` as `HH:MM`.
mod hhmm {
    use chrono::NaiveTime;
    use serde::{Deserialize, Deserializer, Serializer, de::Error};

    pub fn serialize<S: Serializer>(t: &NaiveTime, s: S) -> Result<S::Ok, S::Error> {
        s.serialize_str(&t.format("%H:%M").to_string())
    }

    pub fn deserialize<'de, D: Deserializer<'de>>(d: D) -> Result<NaiveTime, D::Error> {
        let s = String::deserialize(d)?;
        NaiveTime::parse_from_str(&s, "%H:%M").map_err(D::Error::custom)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn timer_def_json_round_trip() {
        let def = TimerDef {
            id: Uuid::new_v4(),
            name: "Stand-up".into(),
            kind: TimerKind::AtTime { time: NaiveTime::from_hms_opt(9, 45, 0).unwrap(), repeat: Repeat::Weekdays },
            actions: vec![
                Action {
                    id: Uuid::new_v4(),
                    kind: ActionKind::Sound { sound: "gong".into(), volume: 0.8, duration_secs: Some(10) },
                    mode: ActionMode::Parallel,
                },
                Action {
                    id: Uuid::new_v4(),
                    kind: ActionKind::Command { cmd: "loginctl lock-session".into() },
                    mode: ActionMode::AfterPrevious,
                },
            ],
            focus_on_fire: false,
        };
        let json = serde_json::to_string(&def).unwrap();
        assert!(json.contains(r#""time":"09:45""#));
        assert!(json.contains(r#""type":"at_time""#));
        assert_eq!(serde_json::from_str::<TimerDef>(&json).unwrap(), def);
    }

    #[test]
    fn timer_def_defaults_to_focus() {
        let json =
            r#"{"id":"00000000-0000-0000-0000-000000000000","name":"t","kind":{"type":"countdown","duration_secs":5}}"#;
        let def = serde_json::from_str::<TimerDef>(json).unwrap();
        assert!(def.focus_on_fire);
    }

    #[test]
    fn built_in_actions_are_bare_tags() {
        assert_eq!(serde_json::to_string(&ActionKind::Login).unwrap(), r#"{"type":"login"}"#);
        assert_eq!(serde_json::from_str::<ActionKind>(r#"{"type":"unlock"}"#).unwrap(), ActionKind::Unlock);
        for (json, kind) in
            [("lock", ActionKind::Lock), ("logout", ActionKind::Logout), ("shutdown", ActionKind::Shutdown)]
        {
            assert_eq!(serde_json::from_str::<ActionKind>(&format!(r#"{{"type":"{json}"}}"#)).unwrap(), kind);
        }
    }

    #[test]
    fn client_ops_follow_the_screen() {
        let screen = |logged_in, locked, can_login| ScreenState { logged_in, locked, can_login };
        let applies = |s: &ScreenState| ClientOp::ALL.into_iter().filter(|op| op.applies(s)).collect::<Vec<_>>();
        use ClientOp::*;
        assert_eq!(applies(&screen(false, false, true)), [Login, Shutdown]);
        assert_eq!(applies(&screen(false, false, false)), [Shutdown], "agent can't log in");
        assert_eq!(applies(&screen(true, false, true)), [Logout, Lock, Shutdown]);
        assert_eq!(applies(&screen(true, true, true)), [Logout, Unlock, Shutdown]);
        assert!(ClientOp::ALL.into_iter().all(|op| ClientOp::parse(op.name()) == Some(op)));
        assert_eq!(serde_json::to_string(&Shutdown).unwrap(), r#""shutdown""#);
    }

    #[test]
    fn weekdays_excludes_weekend() {
        assert!(Repeat::Weekdays.includes(Weekday::Fri));
        assert!(!Repeat::Weekdays.includes(Weekday::Sat));
        assert!(Repeat::Days { days: vec![Weekday::Sat] }.includes(Weekday::Sat));
    }
}
