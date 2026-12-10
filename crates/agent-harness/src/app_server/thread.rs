//! Native thread calls and bounded history reads, ported from Go's
//! `callThread`, `setCodingConfig`, `readThread` and the recovery helpers.

use std::collections::HashSet;
use std::time::Instant;

use serde_json::{Map, Value, json};

use super::rpc::{CallError, Lane};
use super::{Live, Owned};
use crate::turn::CancelToken;

/// Go's `errThreadArchived`.
const THREAD_ARCHIVED: &str = "codex: the thread is archived and cannot be used again through this adapter: on codex-cli 0.153.4 every unarchive, over the API or the CLI, leaves a ghost thread loaded in the shared daemon until it restarts";

/// Turns read per metadata page.
const META_PAGE: u32 = 50;
/// Metadata pages read before a history window is declared incomplete.
const MAX_META_PAGES: usize = 20;
/// Turns whose full items one reconciliation may read.
const MAX_ITEM_TURNS: usize = 50;
const MAX_ID_BYTES: usize = 256;
const MAX_CURSOR_BYTES: usize = 4096;

/// The text input of one prompt.
pub(crate) fn input(text: &str) -> Value {
    json!([{"type": "text", "text": text, "text_elements": []}])
}

pub(crate) fn thread_id(reply: &Value) -> Result<String, String> {
    match reply.pointer("/thread/id") {
        Some(Value::String(id)) if !id.trim().is_empty() && id.len() <= MAX_ID_BYTES => {
            Ok(id.clone())
        }
        Some(Value::String(_)) | None => Err("codex: the response has no thread.id".to_owned()),
        Some(_) => Err("codex: decode thread: thread.id is not a string".to_owned()),
    }
}

pub(crate) fn turn_id(reply: &Value) -> Result<String, String> {
    match reply.pointer("/turn/id") {
        Some(Value::String(id)) if !id.trim().is_empty() && id.len() <= MAX_ID_BYTES => {
            Ok(id.clone())
        }
        Some(Value::String(_)) | None => Err("codex: the response has no turn.id".to_owned()),
        Some(_) => Err("codex: decode turn: turn.id is not a string".to_owned()),
    }
}

/// Go's `setCodingConfig`.
pub(crate) fn coding_config(
    live: &Live,
    params: &mut Map<String, Value>,
    deadline: Instant,
    cancel: &CancelToken,
) -> Result<(), String> {
    let cwd = params.get("cwd").cloned().unwrap_or(Value::Null);
    let effective = live
        .conn
        .call(
            "config/read",
            json!({"cwd": cwd}),
            Lane::Normal,
            deadline,
            Some(cancel),
        )
        .map_err(|e| format!("codex: read coding configuration: {e}"))?;
    let names = |key: &str| -> Result<Vec<String>, String> {
        match effective.pointer(&format!("/config/{key}")) {
            None | Some(Value::Null) => Ok(Vec::new()),
            Some(Value::Object(m)) => Ok(m.keys().cloned().collect()),
            Some(_) => Err(format!(
                "codex: decode coding configuration: config.{key} is not an object"
            )),
        }
    };
    let servers: Map<String, Value> = names("mcp_servers")?
        .into_iter()
        // Configuration validation requires a transport even when
        // disabled. The placeholder copies no command or credential.
        .map(|n| (n, json!({"command": "false", "enabled": false})))
        .collect();
    let plugins: Map<String, Value> = names("plugins")?
        .into_iter()
        .map(|n| (n, json!({"enabled": false})))
        .collect();
    params.insert(
        "config".into(),
        json!({
            "agents.enabled": false,
            "features.hooks": false,
            "features.apps": false,
            "features.plugins": false,
            "features.browser_use": false,
            "features.browser_use_external": false,
            "features.in_app_browser": false,
            "features.image_generation": false,
            "features.multi_agent": false,
            "features.multi_agent_v2": false,
            "features.shell_tool": true,
            "features.skill_mcp_dependency_install": false,
            "web_search": "disabled",
            "mcp_servers": servers,
            "plugins": plugins,
        }),
    );
    Ok(())
}

/// Why a thread call failed: before the daemon could have acted on it, or
/// possibly after.
#[derive(Debug)]
pub(crate) enum ThreadError {
    /// No request reached the daemon, or it rejected the call.
    Definite(String),
    /// The call may have been applied without an answer.
    Uncertain(String),
}

impl std::fmt::Display for ThreadError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Definite(e) | Self::Uncertain(e) => f.write_str(e),
        }
    }
}

fn classify(e: &CallError) -> ThreadError {
    if e.rpc().is_none() && e.maybe_sent() {
        ThreadError::Uncertain(e.to_string())
    } else {
        ThreadError::Definite(e.to_string())
    }
}

/// Go's `callThread`: refuses an archived thread after a read-only check,
/// because an unarchive leaves a ghost thread in the daemon.
pub(crate) fn call_thread(
    live: &Live,
    method: &str,
    params: Map<String, Value>,
    deadline: Instant,
    cancel: &CancelToken,
) -> Result<Value, ThreadError> {
    let id = params
        .get("threadId")
        .and_then(Value::as_str)
        .unwrap_or("")
        .to_owned();
    if !id.is_empty() {
        let read = live
            .conn
            .call(
                "thread/read",
                json!({"threadId": id}),
                Lane::Normal,
                deadline,
                Some(cancel),
            )
            .map_err(|e| ThreadError::Definite(format!("codex: read thread {id}: {e}")))?;
        let path = read
            .pointer("/thread/path")
            .and_then(Value::as_str)
            .unwrap_or("");
        if path.contains("/archived_sessions/") {
            return Err(ThreadError::Definite(format!(
                "{method} {id}: {THREAD_ARCHIVED}"
            )));
        }
    }
    live.conn
        .call(
            method,
            Value::Object(params),
            Lane::Normal,
            deadline,
            Some(cancel),
        )
        .map_err(|e| classify(&e))
}

/// Subscribes a replacement connection to an owned thread, Go's
/// `resumeThreads`.
pub(crate) fn resubscribe(
    live: &Live,
    id: &str,
    owned: &Owned,
    deadline: Instant,
    cancel: &CancelToken,
) -> Result<(), String> {
    live.conn.register(id)?;
    let mut params = resume_params(id, &owned.workdir, owned.sandbox);
    params.insert("excludeTurns".into(), true.into());
    if owned.common {
        coding_config(live, &mut params, deadline, cancel)?;
    }
    resume(live, id, params, deadline, cancel).map_err(|e| e.to_string())
}

pub(crate) fn resume_params(
    id: &str,
    workdir: &str,
    sandbox: super::Sandbox,
) -> Map<String, Value> {
    let mut params = Map::new();
    params.insert("threadId".into(), id.into());
    params.insert("cwd".into(), workdir.into());
    params.insert("approvalPolicy".into(), "never".into());
    params.insert("sandbox".into(), sandbox.native().into());
    params.insert("experimentalRawEvents".into(), true.into());
    params
}

/// `thread/resume` with Go's identity check.
pub(crate) fn resume(
    live: &Live,
    id: &str,
    params: Map<String, Value>,
    deadline: Instant,
    cancel: &CancelToken,
) -> Result<(), ThreadError> {
    let wrap = |e: String| format!("codex: resume thread {id}: {e}");
    let reply =
        call_thread(live, "thread/resume", params, deadline, cancel).map_err(|e| match e {
            ThreadError::Definite(e) => ThreadError::Definite(wrap(e)),
            ThreadError::Uncertain(e) => ThreadError::Uncertain(wrap(e)),
        })?;
    let resumed = thread_id(&reply).map_err(|e| ThreadError::Definite(wrap(e)))?;
    if resumed != id {
        return Err(ThreadError::Definite(format!(
            "codex: resume thread {id}: daemon returned a different thread id {resumed}"
        )));
    }
    Ok(())
}

/// Unsubscribes from or archives one thread.
pub(crate) fn release(
    live: &Live,
    id: &str,
    method: &str,
    timeout: std::time::Duration,
) -> Result<(), String> {
    match live.conn.call(
        method,
        json!({"threadId": id}),
        Lane::Normal,
        Instant::now() + timeout,
        None,
    ) {
        Ok(_) => Ok(()),
        Err(e) if e.to_string().contains("no rollout found") => Ok(()),
        Err(e) => Err(format!(
            "codex: {method} {id} unconfirmed; local scope released: {e}"
        )),
    }
}

/// A thread's status without its turns.
#[derive(Debug, Clone)]
pub(crate) struct Status {
    /// `idle`, `active`, `notLoaded` or `systemError`.
    pub(crate) status: String,
}

pub(crate) fn read_status(
    live: &Live,
    id: &str,
    deadline: Instant,
    cancel: Option<&CancelToken>,
) -> Result<Status, String> {
    let reply = live
        .conn
        .call(
            "thread/read",
            json!({"threadId": id, "includeTurns": false}),
            Lane::Normal,
            deadline,
            cancel,
        )
        .map_err(|e| e.to_string())?;
    let got = reply
        .pointer("/thread/id")
        .and_then(Value::as_str)
        .unwrap_or("");
    if got != id {
        return Err(format!(
            "codex: recovery read returned thread {}, want {}",
            crate::go_quote(got),
            crate::go_quote(id)
        ));
    }
    Ok(Status {
        status: reply
            .pointer("/thread/status/type")
            .and_then(Value::as_str)
            .unwrap_or("")
            .to_owned(),
    })
}

/// One native turn from history.
#[derive(Debug, Default)]
pub(crate) struct NativeTurn {
    pub(crate) id: String,
    pub(crate) status: String,
    pub(crate) error: String,
    pub(crate) items: Vec<Value>,
}

fn native_turn(mut value: Value) -> Result<NativeTurn, String> {
    let text = |p: &str| {
        value
            .pointer(p)
            .and_then(Value::as_str)
            .unwrap_or("")
            .to_owned()
    };
    let id = text("/id");
    let status = text("/status");
    if id.is_empty() || id.len() > MAX_ID_BYTES || status.is_empty() || status.len() > 64 {
        return Err("codex: native turn history is missing an ID or status".to_owned());
    }
    let error = text("/error/message");
    let items = match value.get_mut("items").map(Value::take) {
        Some(Value::Array(items)) => items,
        _ => Vec::new(),
    };
    Ok(NativeTurn {
        id,
        status,
        error,
        items,
    })
}

/// The native turns before a dispatch: the newest window of turn IDs and
/// the turn then in progress, if any.
#[derive(Debug, Clone, Default)]
pub(crate) struct Baseline {
    pub(crate) ids: HashSet<String>,
    pub(crate) busy: Option<String>,
    pub(crate) idle: bool,
}

/// One page of turns, newest first.
#[derive(Debug)]
struct Page {
    turns: Vec<NativeTurn>,
    next: Option<String>,
}

fn page(
    live: &Live,
    id: &str,
    view: &str,
    limit: u32,
    cursor: Option<&str>,
    deadline: Instant,
    cancel: Option<&CancelToken>,
) -> Result<Option<Page>, String> {
    let mut params =
        json!({"threadId": id, "limit": limit, "itemsView": view, "sortDirection": "desc"});
    if let Some(cursor) = cursor {
        params["cursor"] = cursor.into();
    }
    match live
        .conn
        .call("thread/turns/list", params, Lane::Normal, deadline, cancel)
    {
        Ok(mut reply) => {
            let data = reply.get_mut("data").map(Value::take);
            let Some(Value::Array(data)) = data else {
                return Err("codex: native turn history has no data array".to_owned());
            };
            if data.len() > limit as usize {
                return Err(
                    "codex: native turn history exceeded the requested page size".to_owned(),
                );
            }
            let next = match reply.get("nextCursor") {
                Some(Value::String(next)) if !next.is_empty() && next.len() <= MAX_CURSOR_BYTES => {
                    Some(next.clone())
                }
                None | Some(Value::Null) => None,
                _ => return Err("codex: native turn history has an invalid next cursor".to_owned()),
            };
            if next.is_some() && (next.as_deref() == cursor || data.is_empty()) {
                return Err("codex: native turn history cursor did not advance".to_owned());
            }
            let turns = data
                .into_iter()
                .map(native_turn)
                .collect::<Result<_, _>>()?;
            Ok(Some(Page { turns, next }))
        }
        Err(CallError::Rpc {
            code: -32600,
            message,
            ..
        }) if message.contains("not materialized yet") => Ok(None),
        Err(e) => Err(e.to_string()),
    }
}

/// Reads the pre-dispatch baseline.
pub(crate) fn baseline(
    live: &Live,
    id: &str,
    deadline: Instant,
    cancel: Option<&CancelToken>,
) -> Result<Baseline, String> {
    let status = read_status(live, id, deadline, cancel)?.status;
    // A new, not-yet-materialized native thread can be idle for dispatch.
    let mut base = Baseline {
        idle: matches!(status.as_str(), "idle" | "notLoaded"),
        ..Baseline::default()
    };
    let mut cursor = None;
    for _ in 0..MAX_META_PAGES {
        let Some(Page { turns, next }) = page(
            live,
            id,
            "notLoaded",
            META_PAGE,
            cursor.as_deref(),
            deadline,
            cancel,
        )?
        else {
            if cursor.is_some() {
                return Err("codex: baseline history disappeared during pagination".to_owned());
            }
            break;
        };
        for t in turns {
            if t.status == "inProgress" && base.busy.is_none() {
                base.busy = Some(t.id.clone());
            }
            base.ids.insert(t.id);
        }
        match next {
            Some(next) => cursor = Some(next),
            None => break,
        }
    }
    base.idle &= base.busy.is_none();
    Ok(base)
}

/// What native history establishes about a turn after a lost connection.
#[derive(Debug, Default)]
pub(crate) struct Reconciled {
    pub(crate) status: String,
    /// Turns absent from the baseline, newest first, with their items.
    pub(crate) new_turns: Vec<NativeTurn>,
    /// The sought turn, with its items, when found.
    pub(crate) target: Option<NativeTurn>,
    /// Whether the window reached the baseline or the start of history, so
    /// absence is meaningful.
    pub(crate) complete: bool,
}

/// Reads the history window newer than `before`, and the turn `turn` when
/// known. Metadata is paged first; full items are read only for that
/// window, within page, byte and time limits.
pub(crate) fn reconcile(
    live: &Live,
    id: &str,
    before: &Baseline,
    turn: &str,
    deadline: Instant,
    cancel: Option<&CancelToken>,
) -> Result<Reconciled, String> {
    let status = read_status(live, id, deadline, cancel)?.status;
    let mut out = Reconciled {
        status,
        ..Reconciled::default()
    };
    let mut candidates = Vec::new();
    let mut cursor = None;
    for _ in 0..MAX_META_PAGES {
        let Some(Page { turns, next }) = page(
            live,
            id,
            "notLoaded",
            META_PAGE,
            cursor.as_deref(),
            deadline,
            cancel,
        )?
        else {
            // After dispatch an unmaterialized rollout is unknown, even
            // if thread/read reported idle.
            return Ok(out);
        };
        for (index, meta) in turns.into_iter().enumerate() {
            if !turn.is_empty() {
                if meta.id != turn {
                    continue;
                }
                if matches!(meta.status.as_str(), "completed" | "inProgress") {
                    // Advance the opaque cursor using metadata alone,
                    // then fetch only the exact admitted turn's items.
                    let mut cursor = cursor;
                    if index > 0 {
                        let limit = u32::try_from(index).map_err(|e| e.to_string())?;
                        cursor = page(
                            live,
                            id,
                            "notLoaded",
                            limit,
                            cursor.as_deref(),
                            deadline,
                            cancel,
                        )?
                        .and_then(|prefix| prefix.next);
                        if cursor.is_none() {
                            return Ok(out);
                        }
                    }
                    let target = page(live, id, "full", 1, cursor.as_deref(), deadline, cancel)?
                        .and_then(|full| full.turns.into_iter().next());
                    out.target = target.filter(|candidate| candidate.id == turn);
                } else {
                    out.target = Some(meta);
                }
                out.complete = out.target.is_some();
                return Ok(out);
            }
            if before.ids.contains(&meta.id) {
                out.complete = true;
                break;
            }
            candidates.push(meta.id);
            if candidates.len() > MAX_ITEM_TURNS {
                return Ok(out);
            }
        }
        if out.complete || next.is_none() {
            out.complete = true;
            break;
        }
        cursor = next;
    }
    if !out.complete || candidates.is_empty() {
        return Ok(out);
    }
    let limit = u32::try_from(candidates.len()).map_err(|e| e.to_string())?;
    let full = page(live, id, "full", limit, None, deadline, cancel)?;
    if let Some(full) = full
        && full.turns.iter().map(|t| &t.id).eq(candidates.iter())
    {
        out.new_turns = full.turns;
    } else {
        // The window moved between reads. No candidate can be assigned.
        out.complete = false;
    }
    Ok(out)
}

/// Go's `newTurns`: new turns whose user message is exactly `prompt`.
pub(crate) fn matching_turn(turns: Vec<NativeTurn>, prompt: &str) -> Option<NativeTurn> {
    let mut matches = turns.into_iter().filter(|t| {
        t.items.iter().any(|item| {
            item.get("type").and_then(Value::as_str) == Some("userMessage")
                && item
                    .get("content")
                    .and_then(Value::as_array)
                    .is_some_and(|content| {
                        content.len() == 1
                            && content[0].get("type").and_then(Value::as_str) == Some("text")
                            && content[0].get("text").and_then(Value::as_str) == Some(prompt)
                    })
        })
    });
    let only = matches.next()?;
    matches.next().is_none().then_some(only)
}

/// Go's `nativeAnswer`: the last agent message, preferring the final
/// answer phase.
pub(crate) fn native_answer(turn: &NativeTurn) -> (String, bool) {
    let mut answer = String::new();
    let mut final_phase = false;
    for item in &turn.items {
        if item.get("type").and_then(Value::as_str) != Some("agentMessage") {
            continue;
        }
        let phase = item.get("phase").and_then(Value::as_str) == Some("final_answer");
        if phase || !final_phase {
            item.get("text")
                .and_then(Value::as_str)
                .unwrap_or("")
                .clone_into(&mut answer);
            final_phase = phase;
        }
    }
    (answer, final_phase)
}
