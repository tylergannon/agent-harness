//! A scripted Codex app-server daemon for tests, shared by the library,
//! the CLI and the downstream consumer. Never published.
//!
//! A shell `codex` reports a Unix socket served by an in-process WebSocket
//! responder that keeps per-thread history and subscriptions like the
//! 0.175.0 daemon. Tests drive it through barriers (`Fake::wait`) instead
//! of sleeps. Every process and socket belongs to the test.
#![cfg(unix)]

use std::collections::{HashMap, HashSet, VecDeque};
use std::fs;
use std::io;
use std::os::unix::fs::PermissionsExt;
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::PathBuf;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::mpsc::{Receiver, Sender, channel};
use std::sync::{Arc, Condvar, Mutex, MutexGuard};
use std::thread::JoinHandle;
use std::time::{Duration, Instant};

use serde_json::{Value, json};
use tungstenite::Message;

static SEQ: AtomicUsize = AtomicUsize::new(0);

/// A private directory removed on drop. Kept short for Unix socket paths.
pub struct Scratch(pub PathBuf, Option<(Sender<()>, JoinHandle<()>)>);

impl Default for Scratch {
    fn default() -> Self {
        Self::new()
    }
}

impl Scratch {
    pub fn new() -> Self {
        let dir = std::env::temp_dir().join(format!(
            "ahas{}-{}",
            std::process::id(),
            SEQ.fetch_add(1, Ordering::Relaxed)
        ));
        fs::create_dir_all(&dir).expect("scratch");
        Self(dir.canonicalize().expect("canonical scratch"), None)
    }
}

impl Drop for Scratch {
    fn drop(&mut self) {
        if let Some((stop, server)) = self.1.take() {
            let _ = stop.send(());
            let _ = UnixStream::connect(self.0.join("d.sock"));
            let _ = server.join();
        }
        let _ = fs::remove_dir_all(&self.0);
    }
}

#[derive(Debug, Clone)]
pub struct FTurn {
    pub id: String,
    pub status: String,
    pub items: Vec<Value>,
}

#[derive(Debug, Default)]
pub struct FThread {
    pub active: bool,
    pub turns: Vec<FTurn>,
}

/// How the responder treats the next `turn/start`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Start {
    /// Answer and complete.
    Answer,
    /// Answer and keep the turn running.
    Hold,
    /// Answer, then emit one protected tool event and hold the turn open.
    HoldWithTool,
    /// Run and complete the turn, then close without a reply.
    LoseReply,
    /// Admit without running it, close without a reply.
    LoseReplyIdle,
    /// Close after the request, with no materialized history.
    LoseReplyUnmaterialized,
    /// Reply, then close; the turn keeps running.
    CloseAfterReply,
    /// Reply, then send a server request on the thread.
    Request,
}

#[derive(Debug, Default)]
pub struct World {
    /// Every client message: connection, method (`<reply>` for replies to
    /// server requests, `<closed>` for a closed connection) and params.
    pub log: Vec<(usize, String, Value)>,
    pub threads: HashMap<String, FThread>,
    pub subs: HashMap<String, HashSet<usize>>,
    pub conns: HashMap<usize, Sender<Out>>,
    pub accepts: usize,
    pub next: u64,
    pub starts: VecDeque<Start>,
    pub answer: String,
    /// `turn/interrupt` is acknowledged without stopping the turn.
    pub ignore_interrupt: bool,
    /// Turns announced on a thread this client never owns.
    pub foreign: bool,
    /// `thread/unsubscribe` fails.
    pub fail_unsubscribe: bool,
    pub close_after_thread_start: bool,
    pub lose_fork_reply: bool,
    /// Messages sent before the next full history response.
    pub full_history_notices: Vec<Value>,
}

pub enum Out {
    Text(String),
    Close,
}

#[derive(Clone)]
pub struct Fake(Arc<(Mutex<World>, Condvar)>);

impl Fake {
    pub fn world(&self) -> MutexGuard<'_, World> {
        self.0.0.lock().expect("world")
    }

    pub fn changed(&self) {
        self.0.1.notify_all();
    }

    /// Waits for a condition on the responder's state.
    pub fn wait(&self, what: &str, f: impl Fn(&World) -> bool) {
        let deadline = Instant::now() + Duration::from_secs(10);
        let mut w = self.world();
        while !f(&w) {
            let left = deadline.saturating_duration_since(Instant::now());
            assert!(
                !left.is_zero(),
                "timed out waiting for {what}: {:#?}",
                w.log
            );
            w = self.0.1.wait_timeout(w, left).expect("wait").0;
        }
    }

    pub fn count(&self, method: &str) -> usize {
        self.world()
            .log
            .iter()
            .filter(|(_, m, _)| m == method)
            .count()
    }

    pub fn calls(&self, method: &str) -> Vec<Value> {
        self.world()
            .log
            .iter()
            .filter(|(_, m, _)| m == method)
            .map(|(_, _, p)| p.clone())
            .collect()
    }

    pub fn send(w: &World, conn: usize, v: &Value) {
        if let Some(tx) = w.conns.get(&conn) {
            let _ = tx.send(Out::Text(v.to_string()));
        }
    }

    pub fn notify(w: &World, thread: &str, method: &str, params: Value) {
        for conn in w.subs.get(thread).into_iter().flatten() {
            Self::send(w, *conn, &json!({"method": method, "params": params}));
        }
    }

    pub fn close(w: &World, conn: usize) {
        if let Some(tx) = w.conns.get(&conn) {
            let _ = tx.send(Out::Close);
        }
    }

    /// Completes a running turn with an answer, as the daemon announces it.
    pub fn complete(&self, thread: &str, turn: &str, text: &str) {
        let mut w = self.world();
        let item = json!({"type": "agentMessage", "id": format!("m-{turn}"), "text": text, "phase": "final_answer"});
        let at = json!({"threadId": thread, "turnId": turn});
        let with = |extra: Value| {
            let mut v = at.clone();
            v.as_object_mut()
                .expect("object")
                .extend(extra.as_object().expect("object").clone());
            v
        };
        Self::notify(
            &w,
            thread,
            "item/started",
            with(json!({"item": {"type": "agentMessage", "id": format!("m-{turn}"), "text": ""}})),
        );
        Self::notify(
            &w,
            thread,
            "item/agentMessage/delta",
            with(json!({"itemId": format!("m-{turn}"), "delta": text})),
        );
        Self::notify(&w, thread, "item/completed", with(json!({"item": item})));
        Self::notify(
            &w,
            thread,
            "turn/completed",
            json!({"threadId": thread, "turn": {"id": turn, "status": "completed"}}),
        );
        let t = w.threads.get_mut(thread).expect("thread");
        t.active = false;
        let rec = t.turns.iter_mut().find(|t| t.id == turn).expect("turn");
        rec.status = "completed".into();
        rec.items.push(item);
        drop(w);
        self.changed();
    }

    pub fn finish(&self, thread: &str, turn: &str, status: &str) {
        let mut w = self.world();
        Self::notify(
            &w,
            thread,
            "turn/completed",
            json!({"threadId": thread, "turn": {"id": turn, "status": status}}),
        );
        let t = w.threads.get_mut(thread).expect("thread");
        t.active = false;
        if let Some(rec) = t.turns.iter_mut().find(|t| t.id == turn) {
            rec.status = status.into();
        }
        drop(w);
        self.changed();
    }

    fn handle(&self, conn: usize, text: &str) {
        let v: Value = serde_json::from_str(text).expect("client JSON");
        let method = v
            .get("method")
            .and_then(Value::as_str)
            .unwrap_or("<reply>")
            .to_owned();
        let params = v.get("params").cloned().unwrap_or_else(|| v.clone());
        let id = v.get("id").cloned();
        let mut w = self.world();
        w.log.push((conn, method.clone(), params.clone()));
        let thread = params
            .get("threadId")
            .and_then(Value::as_str)
            .unwrap_or("")
            .to_owned();
        let reply = |w: &World, result: Value| {
            if let Some(id) = &id {
                Self::send(w, conn, &json!({"id": id, "result": result}));
            }
        };
        let error = |w: &World, code: i64, message: String| {
            if let Some(id) = &id {
                Self::send(
                    w,
                    conn,
                    &json!({"id": id, "error": {"code": code, "message": message}}),
                );
            }
        };
        let missing = |id: &str| format!("no rollout found for thread id {id}");
        match method.as_str() {
            "initialize" => reply(
                &w,
                json!({"codexHome": "/fake/codex-home", "userAgent": "agent-harness/0.177.4 (fixture)"}),
            ),
            "config/read" => reply(
                &w,
                json!({"config": {"mcp_servers": {"private": {"command": "secret"}}, "plugins": null}}),
            ),
            "thread/start" => {
                w.next += 1;
                let id = format!("thread-{}", w.next);
                w.threads.insert(id.clone(), FThread::default());
                w.subs.entry(id.clone()).or_default().insert(conn);
                reply(&w, json!({"thread": {"id": id}}));
                if w.close_after_thread_start {
                    Self::close(&w, conn);
                }
            }
            "thread/fork" => {
                w.next += 1;
                let id = format!("thread-{}", w.next);
                let turns = w
                    .threads
                    .get(&thread)
                    .map(|t| t.turns.clone())
                    .unwrap_or_default();
                w.threads.insert(
                    id.clone(),
                    FThread {
                        active: false,
                        turns,
                    },
                );
                w.subs.entry(id.clone()).or_default().insert(conn);
                if w.lose_fork_reply {
                    Self::close(&w, conn);
                } else {
                    reply(&w, json!({"thread": {"id": id}}));
                }
            }
            "thread/resume" => {
                if w.threads.contains_key(&thread) {
                    w.subs.entry(thread.clone()).or_default().insert(conn);
                    reply(&w, json!({"thread": {"id": thread}}));
                } else {
                    error(&w, -32600, missing(&thread));
                }
            }
            "thread/unsubscribe" if w.fail_unsubscribe => {
                error(&w, -32603, "unsubscribe refused".to_owned());
            }
            "thread/unsubscribe" => {
                if let Some(s) = w.subs.get_mut(&thread) {
                    s.remove(&conn);
                }
                reply(&w, json!({}));
            }
            "thread/archive" => {
                if w.threads.remove(&thread).is_some() {
                    reply(&w, json!({}));
                } else {
                    error(&w, -32600, missing(&thread));
                }
            }
            "thread/read" => match w.threads.get(&thread) {
                Some(t) => {
                    let status = if t.active { "active" } else { "idle" };
                    reply(
                        &w,
                        json!({"thread": {"id": thread, "path": format!("/fake/sessions/{thread}.jsonl"), "status": {"type": status}}}),
                    );
                }
                None => error(&w, -32600, missing(&thread)),
            },
            "thread/turns/list" => {
                let full = params["itemsView"] == "full";
                if full {
                    for notice in std::mem::take(&mut w.full_history_notices) {
                        Self::send(&w, conn, &notice);
                    }
                }
                match w.threads.get(&thread) {
                    Some(t) if t.turns.is_empty() => {
                        error(
                            &w,
                            -32600,
                            format!("thread {thread} is not materialized yet"),
                        );
                    }
                    Some(t) => {
                        let limit = params["limit"].as_u64().unwrap_or(50) as usize;
                        let skip: usize = params["cursor"]
                            .as_str()
                            .map_or(0, |c| c.parse().expect("cursor"));
                        let data: Vec<Value> = t
                        .turns
                        .iter()
                        .rev()
                        .skip(skip)
                        .take(limit)
                        .map(|t| json!({"id": t.id, "status": t.status, "items": if full { t.items.clone() } else { Vec::new() }}))
                        .collect();
                        let next =
                            (skip + limit < t.turns.len()).then(|| (skip + limit).to_string());
                        reply(&w, json!({"data": data, "nextCursor": next}));
                    }
                    None => error(&w, -32600, missing(&thread)),
                }
            }
            "turn/start" => {
                let mode = w.starts.pop_front().unwrap_or(Start::Answer);
                if mode == Start::LoseReplyUnmaterialized {
                    Self::close(&w, conn);
                    self.changed();
                    return;
                }
                w.next += 1;
                let turn = format!("turn-{}", w.next);
                let prompt = params
                    .pointer("/input/0/text")
                    .and_then(Value::as_str)
                    .unwrap_or("")
                    .to_owned();
                let t = w.threads.get_mut(&thread).expect("started thread");
                t.active = true;
                t.turns.push(FTurn {
                    id: turn.clone(),
                    status: "inProgress".into(),
                    items: vec![json!({"type": "userMessage", "id": format!("u-{turn}"), "content": [{"type": "text", "text": prompt}]})],
                });
                if w.foreign {
                    w.subs.entry("foreign".into()).or_default().insert(conn);
                    Self::notify(
                        &w,
                        "foreign",
                        "turn/completed",
                        json!({"threadId": "foreign", "turn": {"id": turn, "status": "failed", "error": {"message": "not yours"}}}),
                    );
                    Self::notify(
                        &w,
                        "foreign",
                        "item/agentMessage/delta",
                        json!({"threadId": "foreign", "turnId": turn, "itemId": "x", "delta": "foreign"}),
                    );
                }
                let answer = w.answer.clone();
                match mode {
                    Start::LoseReply | Start::LoseReplyIdle => {
                        Self::close(&w, conn);
                        drop(w);
                        if mode == Start::LoseReply {
                            self.complete(&thread, &turn, &answer);
                        } else {
                            self.finish(&thread, &turn, "interrupted");
                        }
                        return;
                    }
                    _ => reply(&w, json!({"turn": {"id": turn, "status": "inProgress"}})),
                }
                match mode {
                    Start::Answer => {
                        drop(w);
                        self.complete(&thread, &turn, &answer);
                        return;
                    }
                    Start::CloseAfterReply => Self::close(&w, conn),
                    Start::HoldWithTool => Self::notify(
                        &w,
                        &thread,
                        "item/started",
                        json!({
                            "threadId": thread, "turnId": turn,
                            "item": {"type": "commandExecution", "id": "tool", "command": "test"}
                        }),
                    ),
                    Start::Request => Self::send(
                        &w,
                        conn,
                        &json!({"id": 900, "method": "item/commandExecution/requestApproval", "params": {"threadId": thread, "turnId": turn, "itemId": "c1", "command": "rm -rf /"}}),
                    ),
                    _ => {}
                }
            }
            "turn/interrupt" => {
                reply(&w, json!({}));
                if !w.ignore_interrupt {
                    let turn = params["turnId"].as_str().unwrap_or("").to_owned();
                    drop(w);
                    self.finish(&thread, &turn, "interrupted");
                    return;
                }
            }
            "turn/steer" => reply(&w, json!({"turnId": params["expectedTurnId"]})),
            _ => {}
        }
        drop(w);
        self.changed();
    }

    fn serve(&self, listener: UnixListener, stop: &Receiver<()>) {
        for stream in listener.incoming() {
            let Ok(stream) = stream else { return };
            if stop.try_recv().is_ok() {
                for conn in self.world().conns.values() {
                    let _ = conn.send(Out::Close);
                }
                return;
            }
            let fake = self.clone();
            std::thread::spawn(move || fake.connection(stream));
        }
    }

    fn connection(&self, stream: UnixStream) {
        let Ok(mut ws) = tungstenite::accept(stream) else {
            return;
        };
        let _ = ws
            .get_ref()
            .set_read_timeout(Some(Duration::from_millis(5)));
        let (tx, rx): (Sender<Out>, Receiver<Out>) = channel();
        let conn = {
            let mut w = self.world();
            w.accepts += 1;
            let conn = w.accepts;
            w.conns.insert(conn, tx);
            conn
        };
        self.changed();
        'serve: loop {
            while let Ok(out) = rx.try_recv() {
                match out {
                    Out::Text(text) => {
                        if ws.send(Message::text(text)).is_err() {
                            break 'serve;
                        }
                    }
                    Out::Close => break 'serve,
                }
            }
            match ws.read() {
                Ok(Message::Text(text)) => self.handle(conn, text.as_str()),
                Ok(Message::Close(_)) => break,
                Ok(_) => {}
                Err(tungstenite::Error::Io(e))
                    if matches!(
                        e.kind(),
                        io::ErrorKind::WouldBlock | io::ErrorKind::TimedOut
                    ) => {}
                Err(_) => break,
            }
        }
        let _ = ws.get_ref().shutdown(std::net::Shutdown::Both);
        let mut w = self.world();
        w.conns.remove(&conn);
        for subs in w.subs.values_mut() {
            subs.remove(&conn);
        }
        w.log.push((conn, "<closed>".into(), Value::Null));
        drop(w);
        self.changed();
    }
}

/// A responder with its socket and the scripted `codex` that reports it.
pub struct Daemon {
    pub fake: Fake,
    pub scratch: Scratch,
    /// The scripted `codex`, alone in its directory for `PATH`.
    pub program: PathBuf,
}

impl Daemon {
    /// A running daemon, or with `down`, one the scripted `codex` starts.
    pub fn new(down: bool) -> Self {
        let mut scratch = Scratch::new();
        let socket = scratch.0.join("d.sock");
        let fake = Fake(Arc::new((
            Mutex::new(World {
                answer: "hello <world>".into(),
                ..World::default()
            }),
            Condvar::new(),
        )));
        let listener = UnixListener::bind(&socket).expect("bind");
        let serving = fake.clone();
        let (stop, stopped) = channel();
        let server = std::thread::spawn(move || serving.serve(listener, &stopped));
        scratch.1 = Some((stop, server));
        let dir = scratch.0.display().to_string();
        let script = format!(
            r#"#!/bin/sh
case "$1 $2 $3" in
"app-server daemon version")
  if [ -e '{dir}/stall-version' ]; then
    trap '' INT
    printf '%s\n' "$$" > '{dir}/version-pid'
    exec /bin/sleep 120
  fi
  if [ -e '{dir}/down' ]; then
    printf 'Error: failed to connect to %s\nCaused by:\n    No such file or directory (os error 2)\n' '{sock}' >&2
    exit 1
  fi
  printf '{{"socketPath":"%s","status":"running"}}\n' '{sock}';;
"app-server daemon start")
  echo start >> '{dir}/starts'
  /bin/sleep 0.2
  /bin/rm -f '{dir}/down';;
*) exit 2;;
esac
"#,
            sock = socket.display()
        );
        let bin = scratch.0.join("bin");
        fs::create_dir(&bin).expect("bin");
        let program = bin.join("codex");
        fs::write(&program, script).expect("script");
        fs::set_permissions(&program, fs::Permissions::from_mode(0o700)).expect("chmod");
        if down {
            fs::write(scratch.0.join("down"), "").expect("down");
        }
        Self {
            fake,
            scratch,
            program,
        }
    }

    /// Makes the daemon unreachable to new status checks.
    pub fn stop_reporting(&self) {
        fs::write(self.scratch.0.join("down"), "").expect("down");
    }

    /// How many times the scripted `codex` started the daemon.
    pub fn starts(&self) -> usize {
        fs::read_to_string(self.scratch.0.join("starts")).map_or(0, |s| s.lines().count())
    }
}
