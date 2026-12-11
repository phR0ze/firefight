//! Declarative server config (`--config`): tasks managed from outside the control deck, e.g. by
//! a NixOS module. Which hosts get them is still decided in the deck.
//!
//! Declared tasks are identified by a stable `key` rather than a UUID; the task id is derived
//! from it, so the same key always maps to the same task across restarts and machines.

use std::path::Path;

use anyhow::{Context, Result, bail};
use firefight_core::model::{Action, ActionKind, ActionMode, TaskDef, TaskId, TaskKind, default_focus_on_fire};
use serde::Deserialize;
use uuid::Uuid;

/// Namespace for deriving task ids from config keys. Fixed forever: changing it would orphan
/// every declared task.
const TASK_NAMESPACE: Uuid = Uuid::from_u128(0x6a1f_0c2e_93d4_4b8e_9f21_5c7a_d0e4_b3f6);

#[derive(Debug, Default, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct DeclaredConfig {
    #[serde(default, alias = "timers")]
    pub tasks: Vec<DeclaredTask>,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct DeclaredTask {
    pub key: String,
    pub name: String,
    pub kind: TaskKind,
    #[serde(default)]
    pub actions: Vec<DeclaredAction>,
    #[serde(default = "default_focus_on_fire")]
    pub focus_on_fire: bool,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct DeclaredAction {
    pub kind: ActionKind,
    #[serde(default)]
    pub mode: ActionMode,
}

/// The config resolved to concrete task definitions and ids.
#[derive(Debug, Default, Clone, PartialEq)]
pub struct Resolved {
    pub tasks: Vec<TaskDef>,
}

pub fn task_id(key: &str) -> TaskId {
    Uuid::new_v5(&TASK_NAMESPACE, key.as_bytes())
}

impl DeclaredConfig {
    pub fn load(path: &Path) -> Result<Self> {
        let bytes = std::fs::read(path).with_context(|| format!("reading {}", path.display()))?;
        serde_json::from_slice(&bytes).with_context(|| format!("parsing {}", path.display()))
    }

    /// Validate and turn keys into ids.
    pub fn resolve(self) -> Result<Resolved> {
        let mut tasks = Vec::with_capacity(self.tasks.len());
        for t in self.tasks {
            if t.key.trim().is_empty() {
                bail!("declared task has an empty key");
            }
            let id = task_id(&t.key);
            if tasks.iter().any(|d: &TaskDef| d.id == id) {
                bail!("task key {:?} is declared twice", t.key);
            }
            let def = TaskDef {
                id,
                name: t.name.trim().to_string(),
                kind: t.kind,
                actions: t
                    .actions
                    .into_iter()
                    .enumerate()
                    .map(|(i, a)| Action { id: Uuid::new_v5(&id, &i.to_le_bytes()), kind: a.kind, mode: a.mode })
                    .collect(),
                focus_on_fire: t.focus_on_fire,
            };
            def.validate().map_err(|e| anyhow::anyhow!("task {:?}: {e}", t.key))?;
            tasks.push(def);
        }
        Ok(Resolved { tasks })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn parse(json: &str) -> Result<Resolved> {
        serde_json::from_str::<DeclaredConfig>(json)?.resolve()
    }

    #[test]
    fn resolves_stable_ids_and_defaults() {
        let r = parse(
            r#"{"tasks":[{"key":"lab","name":"Lab closes","kind":{"type":"countdown","duration_secs":900},
                "actions":[{"kind":{"type":"command","cmd":"true"}}]}]}"#,
        )
        .unwrap();
        let t = &r.tasks[0];
        assert_eq!(t.id, task_id("lab"));
        assert_eq!(t.id, task_id("lab"), "deterministic");
        assert!(t.focus_on_fire);
        assert_eq!(t.actions[0].mode, ActionMode::Parallel);
        // Action ids are stable too.
        assert_eq!(
            parse(
                r#"{"tasks":[{"key":"lab","name":"x","kind":{"type":"countdown","duration_secs":1},
            "actions":[{"kind":{"type":"command","cmd":"y"}}]}]}"#
            )
            .unwrap()
            .tasks[0]
                .actions[0]
                .id,
            t.actions[0].id
        );
    }

    #[test]
    fn rejects_bad_config() {
        let dup = r#"{"tasks":[{"key":"a","name":"a","kind":{"type":"countdown","duration_secs":1}},
                                {"key":"a","name":"b","kind":{"type":"countdown","duration_secs":1}}]}"#;
        assert!(parse(dup).unwrap_err().to_string().contains("declared twice"));
        let zero = r#"{"tasks":[{"key":"a","name":"a","kind":{"type":"countdown","duration_secs":0}}]}"#;
        assert!(parse(zero).unwrap_err().to_string().contains("duration"));
        assert!(serde_json::from_str::<DeclaredConfig>(r#"{"taskz":[]}"#).is_err(), "typos are errors");
        // Assignments are made in the control deck, not in the config.
        assert!(serde_json::from_str::<DeclaredConfig>(r#"{"assignments":{}}"#).is_err());
    }
}
