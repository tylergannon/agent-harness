//! Codex sessions on the shared `codex app-server` daemon, ported from Go's
//! `codex` package.
//!
//! By default the daemon belongs to Codex and may have unrelated clients.
//! The adapter can start it for turn-capable operations but never stops it.
//! With the optional supervisor, each operation holds a separate permit
//! to a harness-owned server. One lazily dialed connection serves a
//! [`crate::session::Store`] and its clones while any operation holds a
//! lease; the last lease closes the socket and joins its driver. Idle
//! retained sessions and stale steering handles hold no connection.
//!
//! A turn persists the native thread identity as soon as it exists and the
//! admitted turn ID as soon as the daemon acknowledges it. A lost
//! connection is reconciled from native history with bounded attempts and
//! never replays the prompt. When reconciliation cannot settle the turn it
//! pauses; only an explicit `resume` steer may then start one same-thread
//! continuation, and only when the thread is conclusively idle.

mod daemon;
mod project;
mod rpc;
mod supervisor;
mod thread;
mod turn;

#[cfg(test)]
mod tests;

use std::ffi::OsString;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Condvar, Mutex, PoisonError};
use std::time::{Duration, Instant};

use serde::{Deserialize, Serialize};
use serde_json::{Map, Value, json};

use crate::selection::Access;
use crate::turn::{CancelToken, TurnError};
pub(crate) use daemon::ConnectError;
use rpc::{Connection, Limits};
pub use supervisor::supervise;
pub(crate) use thread::ThreadError;
pub(crate) use turn::{SteerSlot, Turn};

fn check_budget(deadline: Instant, cancel: &CancelToken) -> std::io::Result<()> {
    if cancel.is_cancelled() {
        return Err(std::io::Error::new(
            std::io::ErrorKind::Interrupted,
            "context canceled",
        ));
    }
    if Instant::now() >= deadline {
        return Err(std::io::Error::new(
            std::io::ErrorKind::TimedOut,
            "context deadline exceeded",
        ));
    }
    Ok(())
}

/// How to reach the native Codex CLI that reports and starts the shared
/// app-server daemon.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AppServerConfig {
    /// The `codex` executable.
    pub program: OsString,
    /// `CODEX_HOME` for the native CLI, selecting the daemon scope. `None`
    /// inherits the caller's.
    pub home: Option<PathBuf>,
    /// Further environment variables passed to the native CLI.
    pub pass_env: Vec<String>,
}

impl Default for AppServerConfig {
    fn default() -> Self {
        Self {
            program: OsString::from("codex"),
            home: None,
            pass_env: Vec::new(),
        }
    }
}

/// Adds the native approval and sandbox settings for `access`, if given,
/// to `thread/start`, `thread/resume` or `thread/fork` parameters.
fn insert_access(params: &mut Map<String, Value>, access: Option<Access>) {
    let Some(access) = access else {
        return;
    };
    let sandbox = match access {
        Access::ReadOnly => "read-only",
        Access::Workspace => "workspace-write",
        Access::Full => "danger-full-access",
    };
    params.insert("approvalPolicy".into(), "never".into());
    params.insert("sandbox".into(), sandbox.into());
}

/// The native checkpoint, Go's `savedSession`, with two optional fields Go
/// ignores: the daemon scope and the last admitted turn.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct Checkpoint {
    #[serde(rename = "ID")]
    pub(crate) id: String,
    #[serde(rename = "Model")]
    pub(crate) model: String,
    #[serde(rename = "Effort")]
    pub(crate) effort: String,
    #[serde(rename = "Workdir")]
    pub(crate) workdir: String,
    /// The daemon's `codexHome` when the thread was admitted.
    #[serde(
        rename = "CodexHome",
        default,
        skip_serializing_if = "String::is_empty"
    )]
    pub(crate) codex_home: String,
    /// The last turn this harness admitted on the thread. Only that turn
    /// may be interrupted before a later dispatch.
    #[serde(rename = "Turn", default, skip_serializing_if = "String::is_empty")]
    pub(crate) turn: String,
}

/// Bounds and pacing; tests shorten them.
#[derive(Debug, Clone, Copy)]
pub(crate) struct Tuning {
    pub(crate) limits: Limits,
    pub(crate) request: Duration,
    pub(crate) control: Duration,
    pub(crate) recovery_delay: Duration,
    pub(crate) recovery_batch: Duration,
    pub(crate) recovery_attempt: Duration,
    pub(crate) busy_poll: Duration,
    pub(crate) busy_wait: Duration,
    pub(crate) detach: Duration,
}

impl Default for Tuning {
    fn default() -> Self {
        Self {
            limits: Limits::default(),
            request: daemon::REQUEST_TIMEOUT,
            control: Duration::from_secs(5),
            recovery_delay: Duration::from_secs(10),
            recovery_batch: Duration::from_secs(60),
            recovery_attempt: Duration::from_secs(10),
            busy_poll: Duration::from_secs(1),
            busy_wait: Duration::from_secs(60),
            detach: Duration::from_secs(20),
        }
    }
}

/// A thread re-subscribed when a replacement connection is dialed.
#[derive(Debug, Clone)]
struct Owned {
    workdir: String,
}

#[derive(Debug, Default)]
struct Pool {
    endpoint: Option<PathBuf>,
    conn: Option<Arc<Connection>>,
    connecting: bool,
    codex_home: String,
    users: usize,
    generation: u64,
}

/// The connection pool shared by a store and its clones.
#[derive(Debug)]
pub(crate) struct Client {
    supervisor: Option<PathBuf>,
    config: AppServerConfig,
    tuning: Tuning,
    pool: Mutex<Pool>,
    changed: Condvar,
}

/// A live, initialized connection.
#[derive(Debug, Clone)]
pub(crate) struct Live {
    pub(crate) conn: Arc<Connection>,
    pub(crate) codex_home: String,
    pub(crate) generation: u64,
}

/// One operation's hold on the pooled connection.
#[derive(Debug)]
pub(crate) struct Lease(Arc<Client>, Mutex<Option<supervisor::Permit>>);

impl Drop for Lease {
    fn drop(&mut self) {
        let conn = {
            let mut pool = self.0.pool();
            pool.users -= 1;
            if pool.users == 0 {
                pool.conn.take()
            } else {
                None
            }
        };
        if let Some(conn) = conn {
            conn.shutdown("codex: adapter has no owned sessions");
        }
    }
}

impl Client {
    pub(crate) fn new(config: AppServerConfig) -> Arc<Self> {
        Self::tuned(config, Tuning::default())
    }

    pub(crate) fn tuned(config: AppServerConfig, tuning: Tuning) -> Arc<Self> {
        Self::configured(config, tuning, None)
    }

    pub(crate) fn local() -> Arc<Self> {
        Self::configured(
            AppServerConfig::default(),
            Tuning::default(),
            supervisor::installed(),
        )
    }

    fn configured(
        config: AppServerConfig,
        tuning: Tuning,
        supervisor: Option<PathBuf>,
    ) -> Arc<Self> {
        Arc::new(Self {
            supervisor,
            config,
            tuning,
            pool: Mutex::new(Pool::default()),
            changed: Condvar::new(),
        })
    }

    fn pool(&self) -> std::sync::MutexGuard<'_, Pool> {
        self.pool.lock().unwrap_or_else(PoisonError::into_inner)
    }

    pub(crate) fn lease(self: &Arc<Self>) -> Lease {
        self.pool().users += 1;
        Lease(Arc::clone(self), Mutex::new(None))
    }

    /// Whether this client holds a connection, for tests.
    #[cfg(test)]
    pub(crate) fn connected(&self) -> bool {
        self.pool().conn.is_some()
    }
}

impl Lease {
    pub(crate) fn tuning(&self) -> Tuning {
        self.0.tuning
    }

    /// The pooled connection, dialing a replacement when there is none or
    /// the last one failed. Owning runs restore their own subscriptions on
    /// a new generation, within their own recovery budgets.
    pub(crate) fn connect(
        &self,
        start: bool,
        deadline: Instant,
        cancel: &CancelToken,
    ) -> Result<Live, ConnectError> {
        let client = &self.0;
        // Admission precedes pool lookup, even on a warm cloned Store.
        // Recovery keeps the same permit while this generation is alive.
        let endpoint = if let Some(dir) = &client.supervisor {
            let mut permit = self.1.lock().unwrap_or_else(PoisonError::into_inner);
            if let Some(current) = permit.as_mut().filter(|p| p.alive()) {
                Some(current.socket.clone())
            } else {
                let grant = supervisor::acquire(dir, start, deadline, cancel)?;
                let socket = grant.socket.clone();
                *permit = Some(grant);
                Some(socket)
            }
        } else {
            None
        };
        let mut pool = client.pool();
        loop {
            check_budget(deadline, cancel).map_err(|e| ConnectError::Failed(e.to_string()))?;
            if let Some(conn) = &pool.conn
                && pool.endpoint == endpoint
                && conn.dead().is_none()
            {
                return Ok(Live {
                    conn: Arc::clone(conn),
                    codex_home: pool.codex_home.clone(),
                    generation: pool.generation,
                });
            }
            if !pool.connecting {
                pool.connecting = true;
                break;
            }
            let wait = deadline
                .saturating_duration_since(Instant::now())
                .min(Duration::from_millis(20));
            pool = client
                .changed
                .wait_timeout(pool, wait)
                .unwrap_or_else(PoisonError::into_inner)
                .0;
        }
        let old = pool.conn.take();
        drop(pool);
        if let Some(old) = old {
            old.shutdown("replaced");
        }
        let connected = if let Some(socket) = &endpoint {
            daemon::dial(socket, client.tuning.limits, deadline, cancel, None)
        } else {
            daemon::connect(
                &client.config,
                start,
                client.tuning.limits,
                deadline,
                cancel,
            )
        };
        let mut pool = client.pool();
        pool.connecting = false;
        client.changed.notify_all();
        let connected = connected?;
        let live = Live {
            conn: connected.conn,
            codex_home: connected.codex_home,
            generation: pool.generation + 1,
        };
        pool.endpoint = endpoint;
        pool.conn = Some(Arc::clone(&live.conn));
        pool.codex_home.clone_from(&live.codex_home);
        pool.generation = live.generation;
        Ok(live)
    }
}

/// The app-server route for one session.
#[derive(Debug)]
pub(crate) struct AppServer {
    client: Arc<Client>,
    /// Keeps the shared connection while this open handle lives.
    _scope: Lease,
    /// The access for this invocation's thread. Resumed and forked threads
    /// without it keep whatever Codex holds for them.
    access: Option<Access>,
}

impl AppServer {
    pub(crate) fn new(client: Arc<Client>, access: Option<Access>) -> Self {
        Self {
            _scope: client.lease(),
            client,
            access,
        }
    }

    fn owned(&self, workdir: &str) -> Owned {
        Owned {
            workdir: workdir.to_owned(),
        }
    }

    /// Go's `LoadSession` identity checks.
    pub(crate) fn validate(saved: &Checkpoint) -> Result<(), String> {
        if saved.id.trim().is_empty() {
            return Err("codex: resume session id is blank".to_owned());
        }
        if !Path::new(&saved.workdir).is_absolute() {
            return Err("codex: checkpoint workspace is not absolute".to_owned());
        }
        Ok(())
    }

    fn checkpoint(&self, id: String, model: &str, effort: &str, workdir: &str) -> Checkpoint {
        Checkpoint {
            id,
            model: model.to_owned(),
            effort: effort.to_owned(),
            workdir: workdir.to_owned(),
            codex_home: String::new(),
            turn: String::new(),
        }
    }

    /// Checks the daemon scope recorded with a checkpoint.
    fn same_scope(saved: &Checkpoint, live: &Live) -> Result<(), String> {
        if !saved.codex_home.is_empty() && saved.codex_home != live.codex_home {
            return Err(format!(
                "codex: thread {} belongs to Codex home {}, but the daemon serves {}",
                saved.id, saved.codex_home, live.codex_home
            ));
        }
        Ok(())
    }

    /// Forks a settled thread into a new retained thread and releases this
    /// client's subscription to it.
    pub(crate) fn fork(
        &self,
        parent: &Checkpoint,
        save: &mut dyn FnMut(&Checkpoint) -> std::io::Result<()>,
    ) -> Result<Checkpoint, ThreadError> {
        let cancel = CancelToken::new();
        let lease = self.client.lease();
        let deadline = Instant::now() + self.client.tuning.request;
        let live = lease
            .connect(true, deadline, &cancel)
            .map_err(|e| ThreadError::Definite(e.to_string()))?;
        Self::same_scope(parent, &live).map_err(ThreadError::Definite)?;
        let status = thread::read_status(&live, &parent.id, deadline, Some(&cancel))
            .map_err(ThreadError::Definite)?;
        if !matches!(status.status.as_str(), "idle" | "notLoaded") {
            return Err(ThreadError::Definite(format!(
                "codex: cannot fork thread {} in status {}",
                parent.id, status.status
            )));
        }
        let mut params = Map::new();
        params.insert("threadId".into(), parent.id.clone().into());
        params.insert("cwd".into(), parent.workdir.clone().into());
        params.insert("experimentalRawEvents".into(), true.into());
        insert_access(&mut params, self.access);
        let reply = thread::call_thread(&live, "thread/fork", params, deadline, &cancel)?;
        let id = thread::thread_id(&reply).map_err(ThreadError::Uncertain)?;
        if id == parent.id {
            return Err(ThreadError::Uncertain(
                "codex: thread/fork did not return an independent native identity".to_owned(),
            ));
        }
        let mut native = self.checkpoint(id, &parent.model, &parent.effort, &parent.workdir);
        native.codex_home.clone_from(&live.codex_home);
        if let Err(e) = save(&native) {
            let error = format!("save Codex app-server checkpoint: {e}");
            // Archive only the exact child just allocated.
            return Err(
                match thread::release(
                    &live,
                    &native.id,
                    "thread/archive",
                    self.client.tuning.detach,
                ) {
                    Ok(()) => ThreadError::Definite(error),
                    Err(cleanup) => {
                        let _ = thread::release(
                            &live,
                            &native.id,
                            "thread/unsubscribe",
                            self.client.tuning.detach,
                        );
                        ThreadError::Uncertain(format!("{error}\n{cleanup}"))
                    }
                },
            );
        }
        thread::release(
            &live,
            &native.id,
            "thread/unsubscribe",
            self.client.tuning.detach,
        )
        .map_err(ThreadError::Uncertain)?;
        Ok(native)
    }

    /// Go's restored `Close`: confirm the thread is idle with no implicit
    /// resume, then archive exactly that thread. The daemon is never
    /// started for a close.
    pub(crate) fn archive(&self, saved: &Checkpoint, timeout: Duration) -> Result<(), String> {
        let cancel = CancelToken::new();
        let lease = self.client.lease();
        let unconfirmed = |e: &dyn std::fmt::Display| {
            format!(
                "codex: thread/archive {} unconfirmed; local scope released: {e}",
                saved.id
            )
        };
        let deadline = Instant::now() + timeout.min(self.client.tuning.request);
        let live = lease
            .connect(false, deadline, &cancel)
            .map_err(|e| unconfirmed(&e))?;
        Self::same_scope(saved, &live)?;
        match thread::read_status(&live, &saved.id, deadline, None) {
            Ok(status) if matches!(status.status.as_str(), "idle" | "notLoaded") => {}
            Ok(status) if status.status == "active" => {
                return Err(format!(
                    "codex: native thread {} has an active operation; wait for it to finish",
                    saved.id
                ));
            }
            Ok(status) => {
                return Err(unconfirmed(&format!(
                    "native thread status is {}",
                    status.status
                )));
            }
            Err(e) if e.contains("no rollout found") => {}
            Err(e) => return Err(unconfirmed(&e)),
        }
        match live.conn.call(
            "thread/archive",
            json!({"threadId": saved.id}),
            rpc::Lane::Normal,
            deadline,
            None,
        ) {
            Ok(_) => Ok(()),
            Err(e) if e.to_string().contains("no rollout found") => Ok(()),
            Err(e) => Err(unconfirmed(&e)),
        }
    }

    /// Runs one turn, allocating the thread first when `native` is empty.
    /// Returns the outcome and any failure to release the subscription.
    pub(crate) fn run(
        &self,
        native: &mut Option<Checkpoint>,
        turn: Turn<'_>,
    ) -> (Result<crate::turn::TurnResult, TurnError>, String) {
        turn::run(self, native, turn)
    }
}
