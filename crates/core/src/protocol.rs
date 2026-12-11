//! WebSocket messages. All are JSON objects tagged by `"type"`.

use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};

use crate::model::{Action, ActionResult, HostId, HostOp, HostStatus, HostView, RunId, ScreenState, TaskDef, TaskId};
use crate::run::TaskRun;

/// Agent -> server.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum AgentMsg {
    /// First message on every connection. `host_id`/`token` are absent until paired.
    Hello {
        host_id: Option<HostId>,
        token: Option<String>,
        hostname: String,
        name: String,
        /// Shared enrollment key; when it matches the server's, the host is approved
        /// without a manual step in the control deck.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        enroll_key: Option<String>,
    },
    ActionResult {
        result: ActionResult,
    },
    /// Every action of a fired run has finished on this agent.
    RunComplete {
        task_id: TaskId,
        run_id: RunId,
    },
    /// The session on the screen, sent after `Hello` and whenever it changes. Agents that send it
    /// accept `ServerMsg::HostOp`.
    Screen {
        screen: ScreenState,
    },
}

/// Server -> agent.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum ServerMsg {
    /// Connection accepted. `token` is set only when a new token was just issued
    /// (on approval) and must be persisted by the agent.
    Welcome {
        host_id: HostId,
        status: HostStatus,
        token: Option<String>,
    },
    /// Hello was refused (bad token or rejected host). The agent should forget
    /// its credentials and pair again.
    Rejected {
        reason: String,
    },
    /// Full replacement of the tasks assigned to this host, with their runs.
    Assigned {
        tasks: Vec<TaskDef>,
        runs: Vec<TaskRun>,
        server_now: DateTime<Utc>,
    },
    RunUpdate {
        run: TaskRun,
        server_now: DateTime<Utc>,
    },
    /// Execute actions immediately (the editor's "Test run").
    TestRun {
        actions: Vec<Action>,
    },
    /// The run was reset or dismissed: stop its actions and sounds if still going.
    Dismissed {
        task_id: TaskId,
        run_id: RunId,
    },
    /// Log in, log out, lock, unlock or shut down the machine. The outcome comes back as an
    /// `ActionResult` with no task and a nil action id.
    HostOp {
        op: HostOp,
    },
}

/// Server -> control deck.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum AdminEvent {
    Snapshot {
        tasks: Vec<TaskDef>,
        /// Shared runs, followed by every host without its own copy.
        runs: Vec<TaskRun>,
        /// Copies of a run that individual hosts follow instead of the shared one.
        host_runs: Vec<HostRun>,
        hosts: Vec<HostView>,
        server_now: DateTime<Utc>,
    },
    TaskUpdated {
        task: TaskDef,
        run: TaskRun,
    },
    TaskDeleted {
        id: TaskId,
    },
    RunUpdate {
        run: TaskRun,
        server_now: DateTime<Utc>,
    },
    /// A host's own copy of a task's run changed.
    HostRunUpdate {
        host_id: HostId,
        run: TaskRun,
        server_now: DateTime<Utc>,
    },
    /// A host dropped its own copy and follows the shared run again.
    HostRunRemoved {
        host_id: HostId,
        task_id: TaskId,
    },
    HostUpdated {
        host: HostView,
    },
    HostDeleted {
        id: HostId,
    },
}

/// A run followed by one host only, started from its card in the control deck.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct HostRun {
    pub host_id: HostId,
    pub run: TaskRun,
}

/// Connection state of the agent as shown on the client display.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum AgentStatus {
    Disconnected,
    Pending,
    Approved,
}

/// Agent -> local Flutter client display.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum UiEvent {
    State {
        status: AgentStatus,
        host_id: Option<HostId>,
        name: String,
        tasks: Vec<TaskDef>,
        runs: Vec<TaskRun>,
        /// Server clock (as estimated by the agent) at the time of sending. The UI
        /// compares it to its own clock on receipt to correct `ends_at` for skew.
        server_now: DateTime<Utc>,
    },
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn hello_enroll_key_is_optional_on_the_wire() {
        // Agents without the field still parse, and it's omitted when unset.
        let old = r#"{"type":"hello","host_id":null,"token":null,"hostname":"h","name":"n"}"#;
        let AgentMsg::Hello { enroll_key, .. } = serde_json::from_str(old).unwrap() else { panic!() };
        assert_eq!(enroll_key, None);
        let hello = |enroll_key| AgentMsg::Hello {
            host_id: None,
            token: None,
            hostname: "h".into(),
            name: "n".into(),
            enroll_key,
        };
        assert!(!serde_json::to_string(&hello(None)).unwrap().contains("enroll_key"));
        assert!(serde_json::to_string(&hello(Some("k".into()))).unwrap().contains(r#""enroll_key":"k""#));
    }
}
