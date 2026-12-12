//! HTTP routes: admin REST + WebSocket for the control deck, WebSocket for agents.

use std::sync::{Arc, Mutex, MutexGuard};
use std::time::Duration;

use axum::extract::ws::{Message, WebSocket, WebSocketUpgrade};
use axum::extract::{Path, Query, Request, State};
use axum::http::{StatusCode, header};
use axum::middleware::{self, Next};
use axum::response::{IntoResponse, Response};
use axum::routing::{get, post, put};
use axum::{Json, Router};
use chrono::Utc;
use firefight_core::model::{Action, HostId, HostOp, HostView, TaskDef, TaskId, TaskKind, default_focus_on_fire};
use firefight_core::protocol::{AgentMsg, ServerMsg};
use firefight_core::run::TaskRun;
use serde::{Deserialize, Serialize};
use serde_json::json;
use tokio::sync::broadcast::error::RecvError;
use uuid::Uuid;

use crate::hub::{Bulk, Control, HelloOutcome, Hub};
use crate::store::token_matches_plain;

#[derive(Clone)]
pub struct AppState {
    pub hub: Arc<Mutex<Hub>>,
    pub admin_token: Arc<String>,
}

impl AppState {
    fn hub(&self) -> MutexGuard<'_, Hub> {
        self.hub.lock().expect("hub mutex poisoned")
    }
}

pub fn router(state: AppState) -> Router {
    let admin = Router::new()
        .route("/tasks", get(list_tasks).post(create_task))
        .route("/tasks/{id}", put(update_task).delete(delete_task))
        .route("/tasks/{id}/{op}", post(control_task))
        .route("/hosts", get(list_hosts))
        .route("/hosts/start", post(|s| bulk_all(s, Bulk::Start)))
        .route("/hosts/pause", post(|s| bulk_all(s, Bulk::Pause)))
        .route("/hosts/reset", post(|s| bulk_all(s, Bulk::Reset)))
        .route("/hosts/login", post(|s| host_op_all(s, HostOp::Login)))
        .route("/hosts/logout", post(|s| host_op_all(s, HostOp::Logout)))
        .route("/hosts/lock", post(|s| host_op_all(s, HostOp::Lock)))
        .route("/hosts/unlock", post(|s| host_op_all(s, HostOp::Unlock)))
        .route("/hosts/shutdown", post(|s| host_op_all(s, HostOp::Shutdown)))
        .route("/hosts/{id}", axum::routing::patch(rename_host).delete(delete_host))
        .route("/hosts/{id}/approve", post(approve_host))
        .route("/hosts/{id}/assignments", put(set_assignments))
        .route("/hosts/{id}/test", post(test_run))
        .route("/hosts/{id}/{op}", post(host_action))
        .route("/hosts/{id}/tasks/{task_id}/{op}", post(control_host_task))
        .route("/ws", get(admin_ws))
        .route_layer(middleware::from_fn_with_state(state.clone(), require_admin));

    Router::new()
        .route("/api/health", get(|| async { Json(json!({ "ok": true })) }))
        .route("/api/agent/ws", get(agent_ws))
        .nest("/api/admin", admin)
        .with_state(state)
}

// ---- errors & auth ----------------------------------------------------------

pub struct ApiError(StatusCode, String);

impl IntoResponse for ApiError {
    fn into_response(self) -> Response {
        (self.0, Json(json!({ "error": self.1 }))).into_response()
    }
}

impl From<anyhow::Error> for ApiError {
    fn from(e: anyhow::Error) -> Self {
        let msg = e.to_string();
        let code = if msg.starts_with("no such") { StatusCode::NOT_FOUND } else { StatusCode::BAD_REQUEST };
        ApiError(code, msg)
    }
}

type ApiResult<T> = Result<Json<T>, ApiError>;

/// Accepts only `Authorization: Bearer <token>`, so the token never lands in URLs or proxy logs.
async fn require_admin(State(state): State<AppState>, req: Request, next: Next) -> Result<Response, ApiError> {
    let bearer = req
        .headers()
        .get(header::AUTHORIZATION)
        .and_then(|v| v.to_str().ok())
        .and_then(|v| v.strip_prefix("Bearer "))
        .map(str::to_owned);
    match bearer {
        Some(t) if token_matches_plain(&t, &state.admin_token) => Ok(next.run(req).await),
        _ => Err(ApiError(StatusCode::UNAUTHORIZED, "invalid admin token".into())),
    }
}

// ---- tasks -----------------------------------------------------------------

/// Task fields editable from the deck; the id comes from the path or is generated.
#[derive(Deserialize)]
struct TaskDraft {
    name: String,
    kind: TaskKind,
    #[serde(default)]
    actions: Vec<Action>,
    #[serde(default = "default_focus_on_fire")]
    focus_on_fire: bool,
}

impl TaskDraft {
    fn into_def(self, id: TaskId) -> Result<TaskDef, ApiError> {
        let def = TaskDef {
            id,
            name: self.name.trim().to_string(),
            kind: self.kind,
            actions: self.actions,
            focus_on_fire: self.focus_on_fire,
        };
        def.validate().map_err(|e| ApiError(StatusCode::BAD_REQUEST, e))?;
        Ok(def)
    }
}

async fn list_tasks(State(s): State<AppState>) -> Json<Vec<TaskDef>> {
    Json(s.hub().tasks().to_vec())
}

async fn create_task(State(s): State<AppState>, Json(draft): Json<TaskDraft>) -> ApiResult<TaskDef> {
    let def = draft.into_def(Uuid::new_v4())?;
    Ok(Json(s.hub().upsert_task(def, Utc::now())))
}

async fn update_task(
    State(s): State<AppState>,
    Path(id): Path<TaskId>,
    Json(draft): Json<TaskDraft>,
) -> ApiResult<TaskDef> {
    let def = draft.into_def(id)?;
    let mut hub = s.hub();
    if !hub.tasks().iter().any(|t| t.id == id) {
        return Err(ApiError(StatusCode::NOT_FOUND, "no such task".into()));
    }
    Ok(Json(hub.upsert_task(def, Utc::now())))
}

async fn delete_task(State(s): State<AppState>, Path(id): Path<TaskId>) -> Result<StatusCode, ApiError> {
    s.hub().delete_task(id, Utc::now())?;
    Ok(StatusCode::NO_CONTENT)
}

#[derive(Deserialize)]
struct SecsQuery {
    secs: Option<u64>,
}

async fn control_task(
    State(s): State<AppState>,
    Path((id, op)): Path<(TaskId, String)>,
    Query(q): Query<SecsQuery>,
) -> ApiResult<TaskRun> {
    let op = match op.as_str() {
        "start" | "resume" => Control::Start,
        "pause" => Control::Pause,
        "reset" => Control::Reset,
        "dismiss" => Control::Dismiss,
        "add" => Control::Add { secs: q.secs.unwrap_or(60) },
        "subtract" => Control::Subtract { secs: q.secs.unwrap_or(60) },
        _ => return Err(ApiError(StatusCode::NOT_FOUND, format!("unknown operation {op}"))),
    };
    Ok(Json(s.hub().control(id, op, Utc::now())?))
}

// ---- hosts ----------------------------------------------------------------

async fn list_hosts(State(s): State<AppState>) -> Json<Vec<HostView>> {
    Json(s.hub().hosts())
}

async fn approve_host(State(s): State<AppState>, Path(id): Path<HostId>) -> ApiResult<HostView> {
    Ok(Json(s.hub().approve_host(id, Utc::now())?))
}

async fn delete_host(State(s): State<AppState>, Path(id): Path<HostId>) -> Result<StatusCode, ApiError> {
    s.hub().remove_host(id, "removed by administrator")?;
    Ok(StatusCode::NO_CONTENT)
}

#[derive(Deserialize)]
struct Rename {
    name: String,
}

async fn rename_host(
    State(s): State<AppState>,
    Path(id): Path<HostId>,
    Json(body): Json<Rename>,
) -> ApiResult<HostView> {
    Ok(Json(s.hub().rename_host(id, body.name)?))
}

#[derive(Serialize, Deserialize)]
struct Assignments {
    tasks: Vec<TaskId>,
}

async fn set_assignments(
    State(s): State<AppState>,
    Path(id): Path<HostId>,
    Json(body): Json<Assignments>,
) -> ApiResult<HostView> {
    Ok(Json(s.hub().set_assignments(id, body.tasks, Utc::now())?))
}

fn parse_bulk(op: &str) -> Result<Bulk, ApiError> {
    match op {
        "start" => Ok(Bulk::Start),
        "pause" => Ok(Bulk::Pause),
        "reset" => Ok(Bulk::Reset),
        _ => Err(ApiError(StatusCode::NOT_FOUND, format!("unknown operation {op}"))),
    }
}

/// Start, pause or reset every task assigned to a host, for that host only; or log in, log
/// out, lock, unlock or shut down the host's machine.
async fn host_action(State(s): State<AppState>, Path((id, op)): Path<(HostId, String)>) -> Result<Response, ApiError> {
    if let Some(op) = HostOp::parse(&op) {
        s.hub().host_op(id, op)?;
        return Ok(StatusCode::ACCEPTED.into_response());
    }
    let op = parse_bulk(&op)?;
    Ok(Json(s.hub().bulk_host(id, op, Utc::now())?).into_response())
}

/// Log in, log out, lock, unlock or shut down every online host it applies to.
async fn host_op_all(State(s): State<AppState>, op: HostOp) -> ApiResult<Vec<HostId>> {
    Ok(Json(s.hub().host_op_all(op)?))
}

/// Start, pause, reset or dismiss one of a host's tasks, or change its time left, for that
/// host only.
async fn control_host_task(
    State(s): State<AppState>,
    Path((id, task_id, op)): Path<(HostId, TaskId, String)>,
    Query(q): Query<SecsQuery>,
) -> ApiResult<TaskRun> {
    let op = match op.as_str() {
        "start" | "resume" => Control::Start,
        "pause" => Control::Pause,
        "set" => match q.secs {
            Some(secs) => Control::Set { secs },
            None => return Err(ApiError(StatusCode::BAD_REQUEST, "set needs secs".into())),
        },
        "reset" => Control::Reset,
        "dismiss" => Control::Dismiss,
        "add" => Control::Add { secs: q.secs.unwrap_or(60) },
        "subtract" => Control::Subtract { secs: q.secs.unwrap_or(60) },
        _ => return Err(ApiError(StatusCode::NOT_FOUND, format!("unknown operation {op}"))),
    };
    Ok(Json(s.hub().control_host(id, task_id, op, Utc::now())?))
}

/// Start, pause or reset every task assigned to any approved host, for every host with it.
/// Hosts following their own copy of a run are started and paused where they are; resetting
/// brings them back in step on each task's shared run.
async fn bulk_all(State(s): State<AppState>, op: Bulk) -> ApiResult<Vec<TaskRun>> {
    Ok(Json(s.hub().bulk_all(op, Utc::now())?))
}

#[derive(Deserialize)]
struct TestRun {
    actions: Vec<Action>,
}

async fn test_run(
    State(s): State<AppState>,
    Path(id): Path<HostId>,
    Json(body): Json<TestRun>,
) -> Result<StatusCode, ApiError> {
    s.hub().test_run(id, body.actions)?;
    Ok(StatusCode::ACCEPTED)
}

// ---- websockets -------------------------------------------------------------

fn to_msg<T: Serialize>(v: &T) -> Message {
    Message::Text(serde_json::to_string(v).expect("serializable").into())
}

/// Largest message accepted from the control deck, which sends nothing but closes.
const MAX_ADMIN_MSG: usize = 4 * 1024;

/// Largest message accepted from an agent. The endpoint takes connections before any
/// credentials are checked, so it is kept far below the 64 MiB default.
const MAX_AGENT_MSG: usize = 64 * 1024;

async fn admin_ws(State(s): State<AppState>, ws: WebSocketUpgrade) -> Response {
    ws.max_message_size(MAX_ADMIN_MSG).max_frame_size(MAX_ADMIN_MSG).on_upgrade(move |socket| admin_session(s, socket))
}

async fn admin_session(s: AppState, mut socket: WebSocket) {
    // Subscribe and snapshot under one lock so no event is missed in between.
    let (mut rx, snapshot) = {
        let hub = s.hub();
        (hub.subscribe_admin(), hub.snapshot(Utc::now()))
    };
    if socket.send(to_msg(&snapshot)).await.is_err() {
        return;
    }
    loop {
        tokio::select! {
            ev = rx.recv() => {
                let msg = match ev {
                    Ok(ev) => to_msg(&ev),
                    Err(RecvError::Lagged(_)) => to_msg(&s.hub().snapshot(Utc::now())),
                    Err(RecvError::Closed) => break,
                };
                if socket.send(msg).await.is_err() {
                    break;
                }
            }
            incoming = socket.recv() => match incoming {
                Some(Ok(Message::Close(_))) | None | Some(Err(_)) => break,
                Some(Ok(_)) => {}
            },
        }
    }
}

async fn agent_ws(State(s): State<AppState>, ws: WebSocketUpgrade) -> Response {
    ws.max_message_size(MAX_AGENT_MSG).max_frame_size(MAX_AGENT_MSG).on_upgrade(move |socket| agent_session(s, socket))
}

async fn agent_session(s: AppState, mut socket: WebSocket) {
    let hello = match tokio::time::timeout(Duration::from_secs(10), socket.recv()).await {
        Ok(Some(Ok(Message::Text(t)))) => serde_json::from_str::<AgentMsg>(&t).ok(),
        _ => None,
    };
    let Some(AgentMsg::Hello { host_id, token, hostname, name, enroll_key }) = hello else {
        let _ = socket.send(to_msg(&ServerMsg::Rejected { reason: "expected hello".into() })).await;
        return;
    };

    let outcome = s.hub().agent_hello(host_id, token, hostname, name, enroll_key, Utc::now());
    let (id, conn_id, mut rx) = match outcome {
        HelloOutcome::Accepted { host_id, conn_id, rx } => (host_id, conn_id, rx),
        HelloOutcome::Rejected(reason) => {
            tracing::warn!("agent rejected: {reason}");
            let _ = socket.send(to_msg(&ServerMsg::Rejected { reason })).await;
            return;
        }
    };

    let mut ping = tokio::time::interval(Duration::from_secs(20));
    loop {
        tokio::select! {
            out = rx.recv() => {
                let Some(msg) = out else { break };
                let closing = matches!(msg, ServerMsg::Rejected { .. });
                if socket.send(to_msg(&msg)).await.is_err() || closing {
                    break;
                }
            }
            incoming = socket.recv() => match incoming {
                Some(Ok(Message::Text(t))) => match serde_json::from_str::<AgentMsg>(&t) {
                    Ok(msg) => handle_agent_msg(&s, id, msg),
                    Err(e) => tracing::debug!(host = %id, "bad agent message: {e}"),
                },
                Some(Ok(Message::Close(_))) | None | Some(Err(_)) => break,
                Some(Ok(_)) => {}
            },
            _ = ping.tick() => {
                if socket.send(Message::Ping(Default::default())).await.is_err() {
                    break;
                }
            }
        }
    }
    s.hub().agent_disconnected(id, conn_id, Utc::now());
}

fn handle_agent_msg(s: &AppState, id: HostId, msg: AgentMsg) {
    let mut hub = s.hub();
    // Kept while pending too: the agent reports its screen once per connection, and approval
    // doesn't reconnect it.
    if let AgentMsg::Screen { screen } = msg {
        return hub.agent_screen(id, screen);
    }
    if !hub.is_approved(id) {
        return;
    }
    match msg {
        AgentMsg::ActionResult { result } => hub.agent_result(id, result),
        AgentMsg::RunComplete { task_id, run_id } => hub.agent_run_complete(id, task_id, run_id, Utc::now()),
        AgentMsg::Screen { .. } | AgentMsg::Hello { .. } => {}
    }
}
