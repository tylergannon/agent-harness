//! One turn on the shared daemon: dispatch, the ordered reader, recovery
//! after a lost connection, scoped cancellation and steering. Ported from
//! Go's `RunTurn`, `readTurnFrom`, `recoverTurn`, `stopConfirmed` and
//! `Steer`, with these deliberate differences:
//!
//! - Before dispatch the reader waits, with a bound, for the thread to be
//!   idle, and interrupts prior work only when its turn ID is the last one
//!   this harness admitted. Go interrupts any running turn, which on a
//!   shared thread can be another caller's.
//! - The admitted turn ID is checkpointed as soon as the daemon returns it.
//! - A lost start acknowledgement is matched only against a complete
//!   history window newer than the pre-dispatch baseline.
//! - An observer failure after dispatch asks Codex to stop and leaves the
//!   outcome unresolved; Go returns the sink error alone.

use std::collections::HashMap;
use std::io;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Condvar, Mutex, MutexGuard, PoisonError};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use serde_json::{Map, Value, json};

use super::project::{Projector, child_threads, decode_item, project};
use super::rpc::{CallError, Connection, Lane, NextError};
use super::thread::{
    self, Baseline, ThreadError, input, native_answer, reconcile, resume_params, turn_id,
};
use super::{AppServer, Checkpoint, Lease, Live, Tuning};
use crate::turn::{
    CancelToken, Event, OutputSchema, TurnError, TurnResult, validate_prepared_result,
};

/// Go's `reconnectAttempts`.
const ATTEMPTS: u32 = 3;

/// Total input retained by one projection epoch, across parent and child
/// state. A fresh projection can follow an authoritative history read.
const PROJECTION_BYTES: usize = 32 << 20;

/// Go's continuation prompt after an operator confirms a paused recovery.
const CONTINUE: &str = "The connection was lost during this task. Inspect the existing edits and durable tool results first. Continue from the work already done; do not repeat completed operations. Finish the original task:\n\n";

/// What one turn needs from its session.
pub(crate) struct Turn<'a> {
    /// The prompt as sent, with any plan prefix.
    pub(crate) prompt: &'a str,
    pub(crate) schema: Option<&'a OutputSchema>,
    pub(crate) model: &'a str,
    pub(crate) effort: &'a str,
    pub(crate) workdir: &'a str,
    /// Persists the native checkpoint.
    pub(crate) save: &'a mut dyn FnMut(&Checkpoint) -> io::Result<()>,
    pub(crate) observe: &'a mut dyn FnMut(&Event) -> Result<(), String>,
    pub(crate) cancel: &'a CancelToken,
    pub(crate) steering: &'a SteerSlot,
}

/// The running turn as a steering handle sees it.
#[derive(Debug)]
struct Active {
    serial: u64,
    conn: Arc<Connection>,
    thread: String,
    turn: String,
    paused: bool,
    recovering: bool,
    interrupt_requested: bool,
    resume: bool,
    control: Duration,
}

#[derive(Debug, Default)]
struct Slot {
    active: Option<Active>,
    serial: u64,
}

/// Steering for one session's app-server turns. A handle holds a
/// connection only while a turn is running.
#[derive(Debug, Clone, Default)]
pub(crate) struct SteerSlot(Arc<(Mutex<Slot>, Condvar)>);

impl SteerSlot {
    fn lock(&self) -> MutexGuard<'_, Slot> {
        self.0.0.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Go's `Steer`. While recovery is paused only `resume` is accepted,
    /// once per pause.
    pub(crate) fn steer(&self, message: &str) -> Result<bool, String> {
        let mut slot = self.lock();
        let Some(active) = slot.active.as_mut() else {
            return Ok(false);
        };
        if active.paused {
            if active.resume {
                return Ok(false);
            }
            if message.trim() != "resume" {
                return Err("codex: turn recovery is paused; inspect the existing work, then send resume to reconcile and, if safe, start a same-thread follow-up, or cancel the run".to_owned());
            }
            active.resume = true;
            drop(slot);
            self.0.1.notify_all();
            return Ok(true);
        }
        if active.recovering || active.turn.is_empty() {
            // Not admitted yet: the caller retries.
            return Ok(false);
        }
        let (serial, conn, thread, turn, control) = (
            active.serial,
            Arc::clone(&active.conn),
            active.thread.clone(),
            active.turn.clone(),
            active.control,
        );
        drop(slot);
        let sent = conn.call(
            "turn/steer",
            json!({"threadId": thread, "expectedTurnId": turn, "input": input(message)}),
            Lane::Control,
            Instant::now() + control,
            None,
        );
        match sent {
            Ok(_) => Ok(true),
            // The turn ended first: the message is dropped.
            Err(_)
                if self
                    .lock()
                    .active
                    .as_ref()
                    .is_none_or(|a| a.serial != serial) =>
            {
                Ok(false)
            }
            Err(e) => Err(e.to_string()),
        }
    }

    fn begin(&self, conn: &Arc<Connection>, thread: &str, control: Duration) {
        let mut slot = self.lock();
        slot.serial += 1;
        slot.active = Some(Active {
            serial: slot.serial,
            conn: Arc::clone(conn),
            thread: thread.to_owned(),
            turn: String::new(),
            paused: false,
            recovering: false,
            interrupt_requested: false,
            resume: false,
            control,
        });
    }

    fn update(&self, f: impl FnOnce(&mut Active)) {
        if let Some(active) = self.lock().active.as_mut() {
            f(active);
        }
    }

    fn end(&self) {
        self.lock().active = None;
        self.0.1.notify_all();
    }

    fn interrupt(&self) {
        let mut slot = self.lock();
        let Some(active) = slot.active.as_mut() else {
            return;
        };
        if active.turn.is_empty() || active.interrupt_requested {
            return;
        }
        active.interrupt_requested = true;
        let (conn, thread, turn, timeout) = (
            Arc::clone(&active.conn),
            active.thread.clone(),
            active.turn.clone(),
            active.control,
        );
        drop(slot);
        interrupt(&conn, &thread, &turn, timeout);
    }

    /// Waits for the one-use confirmation; false on cancellation.
    fn wait_resume(&self, cancel: &CancelToken) -> bool {
        let mut slot = self.lock();
        loop {
            if let Some(a) = slot.active.as_mut()
                && a.resume
            {
                a.resume = false;
                a.paused = false;
                return true;
            }
            if cancel.is_cancelled() || slot.active.is_none() {
                return false;
            }
            slot = self
                .0
                .1
                .wait_timeout(slot, Duration::from_millis(50))
                .unwrap_or_else(PoisonError::into_inner)
                .0;
        }
    }
}

/// Why the reader stopped without an answer.
#[derive(Debug)]
enum Stop {
    /// The connection or route was lost: reconcile.
    Lost(String),
    Cancelled,
    /// Codex reported the turn interrupted.
    Interrupted,
    /// A definite native failure.
    Native(String),
    /// Persisting native admission or resetting a pending follow-up failed.
    Checkpoint(String),
    /// The observer failed.
    Sink(String),
    /// Codex asked for interaction, which was refused.
    Request(String),
}

#[derive(Clone, Copy)]
enum ReadUntil {
    Finished,
    Deadline(Instant),
    Recheck(Instant),
}

/// Whether native work stopped, and any completion that raced the stop.
enum Cessation {
    Completed(String),
    Stopped,
    Unknown,
}

fn output(text: String, schema: Option<&OutputSchema>) -> String {
    match schema {
        Some(_) => text,
        None => Value::from(text).to_string(),
    }
}

fn interrupt(conn: &Connection, thread: &str, turn: &str, timeout: Duration) {
    let _ = conn.call(
        "turn/interrupt",
        json!({"threadId": thread, "turnId": turn}),
        Lane::Control,
        Instant::now() + timeout,
        None,
    );
}

fn str_at<'a>(v: &'a Value, pointer: &str) -> &'a str {
    v.pointer(pointer).and_then(Value::as_str).unwrap_or("")
}

fn message_turn(params: &Value) -> &str {
    match str_at(params, "/turnId") {
        "" => str_at(params, "/turn/id"),
        id => id,
    }
}

/// Go's `matches`.
fn matches(params: &Value, thread: &str, turn: &str) -> bool {
    str_at(params, "/threadId") == thread && message_turn(params) == turn
}

/// Go's `errorNotification`.
fn error_notification(params: &Value) -> String {
    let message = str_at(params, "/message");
    if !message.is_empty() {
        return format!("codex: {message}");
    }
    let (message, details) = (
        str_at(params, "/error/message"),
        str_at(params, "/error/additionalDetails"),
    );
    match (message, details) {
        ("", _) => "codex: an empty error notification".to_owned(),
        (m, "") => format!("codex: {m}"),
        (m, d) => format!("codex: {m}: {d}"),
    }
}

/// One dispatched turn's state.
struct Run<'a> {
    app: &'a AppServer,
    lease: &'a Lease,
    tuning: Tuning,
    thread: String,
    prompt: String,
    model: String,
    live: Live,
    subscribed: bool,
    route: Option<u64>,
    turn: String,
    emit: Projector,
    projection_bytes: usize,
    notice_id: String,
    observe: &'a mut dyn FnMut(&Event) -> Result<(), String>,
    save: &'a mut dyn FnMut(&Checkpoint) -> io::Result<()>,
    checkpoint: Checkpoint,
    cancel: &'a CancelToken,
    slot: &'a SteerSlot,
}

impl Run<'_> {
    fn flush(&mut self, events: Vec<Event>) -> Result<(), Stop> {
        for event in events {
            (self.observe)(&event).map_err(Stop::Sink)?;
        }
        Ok(())
    }

    fn admit(&mut self, turn: &str) -> Result<(), Stop> {
        turn.clone_into(&mut self.turn);
        turn.clone_into(&mut self.emit.turn_id);
        self.slot.update(|a| {
            if a.turn != turn {
                a.interrupt_requested = false;
                turn.clone_into(&mut a.turn);
            }
        });
        turn.clone_into(&mut self.checkpoint.turn);
        self.save_checkpoint()
    }

    fn save_checkpoint(&mut self) -> Result<(), Stop> {
        (self.save)(&self.checkpoint)
            .map_err(|e| Stop::Checkpoint(format!("save Codex app-server checkpoint: {e}")))
    }

    fn meter_projection(&mut self, bytes: usize) -> Result<(), Stop> {
        self.projection_bytes += bytes;
        if self.projection_bytes <= PROJECTION_BYTES {
            return Ok(());
        }
        self.projection_bytes = 0;
        self.emit = Projector::new(&self.thread, &self.turn, &self.model);
        Err(Stop::Lost(
            "codex: event projection exhausted its budget; reconcile native history".to_owned(),
        ))
    }

    fn connection_event(&mut self, data: Map<String, Value>, native: Value) -> Result<(), Stop> {
        self.emit.event("session.connection", data, Some(native));
        let events = self.emit.take();
        self.flush(events)
    }

    fn report_drops(&mut self, route: u64, total: &mut u64) -> Result<(), Stop> {
        let dropped = self.live.conn.take_dropped(route);
        if dropped == 0 {
            return Ok(());
        }
        *total += dropped;
        let data = json!({
            "assistantMessageID": format!("connection.gap.{}", self.turn), "state": "gap", "dropped": *total,
            "message": format!("Codex discarded {} queued display notifications. Tool and usage details may be incomplete; the native turn result remains authoritative.", *total),
        });
        let native = json!({"provider": "codex", "sessionID": self.thread, "turnID": self.turn});
        self.connection_event(data.as_object().cloned().unwrap_or_default(), native)
    }

    /// Go's `notice`.
    fn notice(&mut self, state: &str, attempt: u32, err: Option<&str>) -> Result<(), Stop> {
        let mut message = format!("Codex connection {state}");
        let dropped = self.route.map_or(0, |r| self.live.conn.take_dropped(r));
        if dropped > 0 {
            message.push_str(&format!("; {dropped} queued display notifications discarded; tool and usage details may be incomplete"));
        }
        if let Some(err) = err {
            message.push_str(": ");
            message.push_str(err);
        }
        let data = json!({
            "assistantMessageID": self.notice_id, "attempt": attempt, "maxAttempts": ATTEMPTS,
            "state": state, "message": message, "dropped": dropped,
        });
        let native = json!({"provider": "codex", "sessionID": self.thread, "turnID": self.emit.turn_id, "messageID": self.notice_id});
        self.connection_event(data.as_object().cloned().unwrap_or_default(), native)
    }

    fn register(&mut self) -> Result<u64, Stop> {
        let route = self
            .live
            .conn
            .register(&self.thread)
            .map_err(|e| Stop::Lost(format!("codex: app-server connection closed: {e}")))?;
        self.route = Some(route);
        Ok(route)
    }

    /// Go's `readTurnFrom`: consumes the routed stream until the turn ends.
    fn read(
        &mut self,
        route: u64,
        seed: (String, bool),
        cancel: Option<&CancelToken>,
        until: ReadUntil,
    ) -> Result<String, Stop> {
        let conn = Arc::clone(&self.live.conn);
        let mut children: HashMap<String, String> = HashMap::new();
        let result = self.read_routed(&conn, route, seed, cancel, until, &mut children);
        for child in children.keys() {
            conn.unregister_alias(child, route);
        }
        result
    }

    fn read_routed(
        &mut self,
        conn: &Connection,
        route: u64,
        (mut final_text, mut final_phase): (String, bool),
        cancel: Option<&CancelToken>,
        mut until: ReadUntil,
        children: &mut HashMap<String, String>,
    ) -> Result<String, Stop> {
        let mut text_order: HashMap<String, usize> = HashMap::new();
        let mut final_order = 0usize;
        let mut drops = 0u64;
        let mut child_projectors: HashMap<String, Projector> = HashMap::new();
        loop {
            let deadline = match until {
                ReadUntil::Finished => None,
                ReadUntil::Deadline(at) | ReadUntil::Recheck(at) => Some(at),
            };
            let message = match conn.next(route, deadline, cancel) {
                Ok(m) => m,
                Err(NextError::Cancelled) => return Err(Stop::Cancelled),
                Err(NextError::Timeout) => {
                    if matches!(until, ReadUntil::Recheck(_)) {
                        let end = Instant::now() + self.tuning.recovery_attempt;
                        let history = reconcile(
                            &self.live,
                            &self.thread,
                            &Baseline::default(),
                            &self.turn,
                            end,
                            cancel,
                        )
                        .map_err(Stop::Lost)?;
                        if let Some(target) = history.target {
                            match target.status.as_str() {
                                "completed" => {
                                    let (answer, _) = native_answer(&target);
                                    if !answer.trim().is_empty() {
                                        return Ok(answer);
                                    }
                                }
                                "failed" => {
                                    return Err(Stop::Native(format!("codex: {}", target.error)));
                                }
                                "interrupted" => return Err(Stop::Interrupted),
                                "inProgress" if history.status == "active" => {
                                    until = ReadUntil::Recheck(
                                        Instant::now() + self.tuning.recovery_attempt,
                                    );
                                    continue;
                                }
                                _ => {}
                            }
                        }
                    }
                    return Err(Stop::Lost("context deadline exceeded".to_owned()));
                }
                Err(e @ NextError::Transport(_)) => return Err(Stop::Lost(e.to_string())),
            };
            self.report_drops(route, &mut drops)?;
            let params = &message.params;
            let message_thread = str_at(params, "/threadId");
            if message_thread != self.thread
                && let Some(parent_tool) = children.get(message_thread).cloned()
            {
                self.meter_projection(message.size)?;
                let child_turn = message_turn(params).to_owned();
                let key = format!("{message_thread}\0{child_turn}");
                let child = child_projectors
                    .entry(key)
                    .or_insert_with(|| Projector::new(message_thread, &child_turn, &self.model));
                let refused = message.refused.map(|decision| {
                    let id = child.approval_requested(&message.method, params);
                    child.approval_replied(&id, decision, params);
                });
                if refused.is_none() {
                    // Display shape errors are diagnostics, never failures.
                    let _ = project(child, &message.method, params);
                }
                for event in child.take() {
                    let _ = self.emit.nested_event(&parent_tool, &event);
                }
                let events = self.emit.take();
                self.flush(events)?;
                if refused.is_some() {
                    return Err(Stop::Request(format!(
                        "codex: unexpected interactive request {}",
                        crate::go_quote(&message.method)
                    )));
                }
                continue;
            }
            if let Some(decision) = message.refused {
                let id = self.emit.approval_requested(&message.method, params);
                self.emit.approval_replied(&id, decision, params);
                let events = self.emit.take();
                self.flush(events)?;
                return Err(Stop::Request(format!(
                    "codex: unexpected interactive request {}",
                    crate::go_quote(&message.method)
                )));
            }
            if message_thread == self.thread
                && (message.method == "thread/closed"
                    || (message.method == "thread/status/changed"
                        && str_at(params, "/status/type") == "systemError"))
            {
                self.subscribed = false;
                conn.unregister(&self.thread);
                return Err(Stop::Lost(format!(
                    "codex: native thread reported {}",
                    message.method
                )));
            }
            if !matches(params, &self.thread, &self.turn) {
                continue;
            }
            self.meter_projection(message.size)?;
            let item = matches!(message.method.as_str(), "item/started" | "item/completed")
                .then(|| decode_item(params))
                .flatten();
            if let Some(item) = &item
                && item.kind == "agentMessage"
            {
                let next = text_order.len() + 1;
                text_order.entry(item.id.clone()).or_insert(next);
            }
            let _ = project(&mut self.emit, &message.method, params);
            let events = self.emit.take();
            self.flush(events)?;
            match message.method.as_str() {
                "item/started" | "item/completed" => {
                    if let Some((parent, ids)) = child_threads(params) {
                        for child in ids {
                            if let std::collections::hash_map::Entry::Vacant(entry) =
                                children.entry(child)
                                && conn.alias(entry.key(), route)
                            {
                                entry.insert(parent.clone());
                            }
                        }
                    }
                    if message.method == "item/completed"
                        && let Some(item) = item
                        && item.kind == "agentMessage"
                    {
                        let is_final =
                            item.value.get("phase").and_then(Value::as_str) == Some("final_answer");
                        let order = text_order.get(&item.id).copied().unwrap_or(0);
                        if (is_final && !final_phase)
                            || (is_final == final_phase && order >= final_order)
                        {
                            item.value
                                .get("text")
                                .and_then(Value::as_str)
                                .unwrap_or("")
                                .clone_into(&mut final_text);
                            final_order = order;
                            final_phase = is_final;
                        }
                    }
                }
                "turn/completed" => {
                    return match str_at(params, "/turn/status") {
                        "completed" if final_text.trim().is_empty() => Err(Stop::Native(
                            "codex: the turn completed without a final message".to_owned(),
                        )),
                        "completed" => Ok(final_text),
                        "interrupted" => Err(Stop::Interrupted),
                        "failed" => Err(Stop::Native(format!(
                            "codex: {}",
                            match str_at(params, "/turn/error/message") {
                                "" => "the turn failed",
                                m => m,
                            }
                        ))),
                        other => Err(Stop::Native(format!(
                            "codex: the turn ended with status {}",
                            crate::go_quote(other)
                        ))),
                    };
                }
                "error"
                    if !params
                        .get("willRetry")
                        .and_then(Value::as_bool)
                        .unwrap_or(false) =>
                {
                    return Err(Stop::Lost(error_notification(params)));
                }
                _ => {}
            }
        }
    }

    /// Go's `stopConfirmed`: interrupt the admitted turn and confirm a
    /// terminal outcome by notification or native history.
    fn stop_confirmed(&mut self) -> Cessation {
        let conn = Arc::clone(&self.live.conn);
        self.slot.interrupt();
        let deadline = Instant::now() + self.tuning.control;
        if conn.dead().is_some() {
            return Cessation::Unknown;
        }
        if let Ok(route) = self.register() {
            match self.read(
                route,
                (String::new(), false),
                None,
                ReadUntil::Deadline(deadline.min(Instant::now() + self.tuning.control / 2)),
            ) {
                Ok(answer) => return Cessation::Completed(answer),
                Err(Stop::Interrupted) => return Cessation::Stopped,
                _ => {}
            }
        }
        let Ok(history) = reconcile(
            &self.live,
            &self.thread,
            &Baseline::default(),
            &self.turn,
            deadline,
            None,
        ) else {
            return Cessation::Unknown;
        };
        let Some(target) = history.target else {
            return Cessation::Unknown;
        };
        match target.status.as_str() {
            "completed" => {
                let (answer, _) = native_answer(&target);
                if answer.trim().is_empty() {
                    Cessation::Stopped
                } else {
                    Cessation::Completed(answer)
                }
            }
            "interrupted" | "failed" => Cessation::Stopped,
            _ => Cessation::Unknown,
        }
    }

    fn start_params(&self, prompt: &str, schema: Option<&OutputSchema>, effort: &str) -> Value {
        let mut params = json!({
            "threadId": self.thread,
            "input": input(prompt),
            "model": self.model,
            "cwd": self.checkpoint.workdir,
            "approvalPolicy": "never",
            "sandboxPolicy": self.app.sandbox.policy(&self.checkpoint.workdir),
        });
        if !effort.is_empty() {
            params["effort"] = effort.into();
        }
        if let Some(schema) = schema
            && let Ok(schema) = serde_json::from_str::<Value>(schema.source())
        {
            params["outputSchema"] = schema;
        }
        params
    }

    /// Go's `recoverTurn`, iterative. Automatic attempts never start a turn.
    fn recover(
        &mut self,
        mut cause: String,
        mut before: Baseline,
        mut params: Value,
    ) -> Result<String, Stop> {
        let mut original = cause.clone();
        let mut confirmed = false;
        'batches: loop {
            self.slot.update(|a| a.recovering = true);
            let batch_end = Instant::now() + self.tuning.recovery_batch;
            for attempt in 1..=ATTEMPTS {
                if Instant::now() >= batch_end {
                    break;
                }
                self.notice("recovering", attempt, Some(&cause))?;
                if attempt > 1 {
                    let delay = (self.tuning.recovery_delay * (attempt - 1))
                        .min(batch_end.saturating_duration_since(Instant::now()));
                    if self.cancel.wait_timeout(delay) {
                        return Err(Stop::Cancelled);
                    }
                }
                if Instant::now() >= batch_end {
                    break;
                }
                let attempt_end = (Instant::now() + self.tuning.recovery_attempt).min(batch_end);
                let read = self
                    .lease
                    .connect(true, attempt_end, self.cancel)
                    .map_err(|e| e.to_string())
                    .and_then(|live| {
                        AppServer::same_scope(&self.checkpoint, &live)?;
                        let needs_subscription =
                            !self.subscribed || self.live.generation != live.generation;
                        self.live = live;
                        if needs_subscription {
                            let owned = self.app.owned(&self.checkpoint.workdir);
                            // An archived or closed thread can still have a
                            // conclusive terminal history even if resume fails.
                            self.subscribed = thread::resubscribe(
                                &self.live,
                                &self.thread,
                                &owned,
                                attempt_end,
                                self.cancel,
                            )
                            .is_ok();
                        }
                        self.slot.update(|a| a.conn = Arc::clone(&self.live.conn));
                        let route = self.live.conn.register(&self.thread)?;
                        self.route = Some(route);
                        reconcile(
                            &self.live,
                            &self.thread,
                            &before,
                            &self.turn,
                            attempt_end,
                            Some(self.cancel),
                        )
                        .map(|history| (history, route))
                    });
                if self.cancel.is_cancelled() {
                    return Err(Stop::Cancelled);
                }
                let (mut history, route) = match read {
                    Ok(read) => read,
                    Err(e) => {
                        cause = e;
                        continue;
                    }
                };
                if self.turn.is_empty() && history.complete {
                    // A start may have reached the daemon despite its lost
                    // acknowledgement. Accept only one new turn with the
                    // exact prompt against a complete window.
                    let prompt = str_at(&params, "/input/0/text");
                    if let Some(only) = thread::matching_turn(history.new_turns, prompt) {
                        self.admit(&only.id)?;
                        history.target = Some(only);
                    }
                }
                let target = history.target;
                let found = target.is_some();
                let status = target.as_ref().map_or("", |t| t.status.as_str()).to_owned();
                match (found, status.as_str()) {
                    (true, "completed") => {
                        let (answer, _) = target.as_ref().map(native_answer).unwrap_or_default();
                        if answer.trim().is_empty() {
                            cause =
                                "codex: recovered completed turn has no final answer".to_owned();
                            continue;
                        }
                        self.notice("recovered", attempt, None)?;
                        return Ok(answer);
                    }
                    (true, "failed") => {
                        let failure = target
                            .map(|t| t.error)
                            .filter(|e| !e.is_empty())
                            .unwrap_or_else(|| "recovered native turn failed".to_owned());
                        return Err(Stop::Native(format!("codex: {failure}")));
                    }
                    (true, "inProgress") if history.status == "active" && self.subscribed => {
                        self.notice("recovered", attempt, None)?;
                        // History can hold the final item while completion
                        // is pending. Seed from it without replaying events.
                        let seed = target.as_ref().map(native_answer).unwrap_or_default();
                        let recheck =
                            ReadUntil::Recheck(Instant::now() + self.tuning.recovery_attempt);
                        self.slot.update(|a| a.recovering = false);
                        match self.read(route, seed, Some(self.cancel), recheck) {
                            Err(Stop::Lost(e)) => {
                                cause = e;
                                self.slot.update(|a| a.recovering = true);
                            }
                            other => return other,
                        }
                    }
                    _ if confirmed
                        && self.subscribed
                        && history.status == "idle"
                        && ((!found && self.turn.is_empty() && history.complete)
                            || (found
                                && matches!(status.as_str(), "interrupted" | "inProgress"))) =>
                    {
                        // Consume this confirmation even if the fresh
                        // baseline can no longer establish idle.
                        confirmed = false;
                        let deadline = Instant::now() + self.tuning.request;
                        before = match thread::baseline(
                            &self.live,
                            &self.thread,
                            deadline,
                            Some(self.cancel),
                        ) {
                            Ok(b) if b.idle => b,
                            Ok(_) => {
                                cause = "codex: the native thread is no longer idle".to_owned();
                                continue;
                            }
                            Err(e) => {
                                cause = e;
                                continue;
                            }
                        };
                        self.slot.update(|a| a.turn.clear());
                        let prior = std::mem::take(&mut self.checkpoint.turn);
                        if let Err(e) = self.save_checkpoint() {
                            self.checkpoint.turn = prior;
                            return Err(e);
                        }
                        self.turn.clear();
                        params["input"] = input(&format!("{CONTINUE}{}", self.prompt));
                        self.emit = Projector::new(&self.thread, "", &self.model);
                        self.projection_bytes = 0;
                        let started =
                            self.live
                                .conn
                                .start_turn(params.clone(), deadline, self.cancel);
                        let admitted = match started {
                            Ok(reply) => turn_id(&reply).map_err(Stop::Lost),
                            Err(CallError::Cancelled) => return Err(Stop::Cancelled),
                            Err(e) if e.rpc().is_some() => return Err(Stop::Native(e.to_string())),
                            Err(e) if !e.maybe_sent() => return Err(Stop::Lost(e.to_string())),
                            Err(e) => Err(Stop::Lost(e.to_string())),
                        };
                        let follow_up = admitted.and_then(|turn| {
                            self.admit(&turn)?;
                            self.slot.update(|a| a.recovering = false);
                            self.read(
                                route,
                                (String::new(), false),
                                Some(self.cancel),
                                ReadUntil::Finished,
                            )
                        });
                        match follow_up {
                            Err(Stop::Lost(e)) => {
                                cause = e;
                                original.clone_from(&cause);
                                continue 'batches;
                            }
                            other => return other,
                        }
                    }
                    _ => {
                        cause = format!(
                            "codex: cannot safely continue thread {} turn {} (thread {}, turn {status}); inspect partial work and confirm all prior operations have ceased before resuming",
                            self.thread, self.turn, history.status
                        );
                    }
                }
            }
            if self.cancel.is_cancelled() {
                return Err(Stop::Cancelled);
            }
            self.slot.update(|a| a.paused = true);
            let explanation = format!(
                "{original}; recovery paused after at most {ATTEMPTS} attempts: {cause}. The native turn is retained. Inspect the existing work, then call Steer with the message resume to reconcile and, if safe, start a same-thread follow-up, or cancel the turn context"
            );
            self.notice("paused", ATTEMPTS, Some(&explanation))?;
            if !self.slot.wait_resume(self.cancel) {
                return Err(Stop::Cancelled);
            }
            confirmed = true;
        }
    }
}

fn failed(e: impl ToString) -> TurnError {
    TurnError::Failed(e.to_string())
}

/// Allocates or subscribes the thread, then runs the turn and releases
/// this client's subscription.
pub(crate) fn run(
    app: &AppServer,
    native: &mut Option<Checkpoint>,
    mut t: Turn<'_>,
) -> (Result<TurnResult, TurnError>, String) {
    if t.cancel.is_cancelled() {
        return (
            Err(failed("context canceled before Codex app-server dispatch")),
            String::new(),
        );
    }
    let lease = app.client.lease();
    let tuning = lease.tuning();
    let live = match lease.connect(true, Instant::now() + tuning.request, t.cancel) {
        Ok(live) => live,
        Err(e) => return (Err(failed(e)), String::new()),
    };
    let checkpoint = match attach(app, &live, native, &mut t) {
        Ok(cp) => cp,
        Err(e) => return (Err(e), String::new()),
    };
    let id = checkpoint.id.clone();
    let done = AtomicBool::new(false);
    let result = std::thread::scope(|scope| {
        // Cancellation interrupts the admitted turn even while the reader
        // is blocked in the observer.
        scope.spawn(|| {
            while !done.load(Ordering::Acquire) {
                if t.cancel.wait_timeout(Duration::from_millis(50)) {
                    t.steering.interrupt();
                    return;
                }
            }
        });
        let mut run = Run {
            app,
            lease: &lease,
            tuning,
            thread: id.clone(),
            prompt: t.prompt.to_owned(),
            model: t.model.to_owned(),
            live: live.clone(),
            subscribed: true,
            route: None,
            turn: String::new(),
            emit: Projector::new(&id, "", t.model),
            projection_bytes: 0,
            notice_id: format!(
                "connection.{}",
                SystemTime::now()
                    .duration_since(UNIX_EPOCH)
                    .map_or(0, |d| d.as_nanos())
            ),
            observe: t.observe,
            save: t.save,
            checkpoint,
            cancel: t.cancel,
            slot: t.steering,
        };
        let result = dispatch(&mut run, t.schema, t.effort);
        t.steering.end();
        done.store(true, Ordering::Release);
        *native = Some(run.checkpoint.clone());
        (result, run.live)
    });
    let (result, live) = result;
    let result = result.and_then(|output| {
        let result = TurnResult {
            output,
            usage: None,
        };
        validate_prepared_result(t.schema, &result).map(|()| result)
    });
    // Release this client's subscription; a closed connection already
    // released it.
    let detach = if live.conn.dead().is_none() {
        thread::release(&live, &id, "thread/unsubscribe", tuning.detach)
            .err()
            .unwrap_or_default()
    } else {
        String::new()
    };
    live.conn.unregister(&id);
    (result, detach)
}

/// Starts a fresh thread and checkpoints it, or subscribes to a retained
/// one with the current policy.
fn attach(
    app: &AppServer,
    live: &Live,
    native: &mut Option<Checkpoint>,
    t: &mut Turn<'_>,
) -> Result<Checkpoint, TurnError> {
    let tuning = app.client.tuning;
    let deadline = Instant::now() + tuning.request;
    if let Some(saved) = native.as_ref() {
        AppServer::same_scope(saved, live).map_err(failed)?;
        // Route before notifications can be consumed.
        live.conn.register(&saved.id).map_err(failed)?;
        let mut params = resume_params(&saved.id, &saved.workdir, app.sandbox);
        // No prompt has been submitted. Release the local route if
        // configuring or resuming the retained thread failed.
        let resume = app
            .coding_config(live, &mut params, deadline, t.cancel)
            .map_err(ThreadError::Definite)
            .and_then(|()| thread::resume(live, &saved.id, params, deadline, t.cancel));
        if let Err(e) = resume {
            if matches!(e, ThreadError::Uncertain(_)) && live.conn.dead().is_none() {
                let _ = thread::release(live, &saved.id, "thread/unsubscribe", tuning.detach);
            }
            live.conn.unregister(&saved.id);
            return Err(failed(e));
        }
        let mut saved = saved.clone();
        if saved.codex_home.is_empty() {
            saved.codex_home.clone_from(&live.codex_home);
        }
        return Ok(saved);
    }
    let mut params = Map::new();
    params.insert("model".into(), t.model.into());
    params.insert("cwd".into(), t.workdir.into());
    params.insert("approvalPolicy".into(), "never".into());
    params.insert("sandbox".into(), app.sandbox.native().into());
    params.insert("serviceName".into(), "agent-harness".into());
    params.insert("experimentalRawEvents".into(), true.into());
    app.coding_config(live, &mut params, deadline, t.cancel)
        .map_err(failed)?;
    let uncertain = |reason| TurnError::DeliveryUncertain {
        request_id: String::new(),
        accepted: false,
        reason,
    };
    let allocation_unknown = |e| {
        uncertain(format!(
            "{e}\nthread/start may have allocated a native thread; no prompt was submitted"
        ))
    };
    let reply = thread::call_thread(live, "thread/start", params, deadline, t.cancel).map_err(
        |e| match e {
            ThreadError::Definite(e) => failed(e),
            ThreadError::Uncertain(e) => allocation_unknown(e),
        },
    )?;
    let id = thread::thread_id(&reply).map_err(allocation_unknown)?;
    let mut cp = app.checkpoint(id, t.model, t.effort, t.workdir);
    cp.codex_home.clone_from(&live.codex_home);
    if let Err(e) = (t.save)(&cp) {
        // Clean up exactly the thread just allocated.
        let cleanup = thread::release(live, &cp.id, "thread/archive", tuning.request);
        live.conn.unregister(&cp.id);
        return Err(match cleanup {
            Ok(()) => failed(format!("save Codex app-server checkpoint: {e}")),
            // The allocated thread may survive: keep the session pending.
            Err(c) => {
                *native = Some(cp);
                uncertain(format!(
                    "save Codex app-server checkpoint: {e}\n{c}\nno prompt was submitted"
                ))
            }
        });
    }
    *native = Some(cp.clone());
    live.conn.register(&cp.id).map_err(|e| {
        uncertain(format!("codex: thread {} was retained before the connection closed: {e}\nno prompt was submitted", cp.id))
    })?;
    Ok(cp)
}

/// Waits for the thread to be idle, dispatches the turn and settles it.
fn dispatch(
    run: &mut Run<'_>,
    schema: Option<&OutputSchema>,
    effort: &str,
) -> Result<String, TurnError> {
    let route = run
        .register()
        .map_err(|_| failed("codex: app-server connection closed"))?;
    let deadline = || Instant::now() + run.tuning.request;
    let mut before =
        thread::baseline(&run.live, &run.thread, deadline(), Some(run.cancel)).map_err(failed)?;
    if !before.idle {
        // Only a turn this harness admitted may be stopped.
        if let Some(busy) = &before.busy
            && busy == &run.checkpoint.turn
        {
            interrupt(&run.live.conn, &run.thread, busy, run.tuning.control);
        }
        let until = Instant::now() + run.tuning.busy_wait;
        while !before.idle {
            let busy = || {
                failed(format!(
                    "codex: native thread {} is still running turn {}; no prompt was submitted",
                    run.thread,
                    before.busy.as_deref().unwrap_or("(unknown)")
                ))
            };
            let left = until.saturating_duration_since(Instant::now());
            if left.is_zero() {
                return Err(busy());
            }
            if run.cancel.wait_timeout(run.tuning.busy_poll.min(left)) {
                return Err(failed("context canceled before Codex app-server dispatch"));
            }
            before = thread::baseline(
                &run.live,
                &run.thread,
                deadline().min(until),
                Some(run.cancel),
            )
            .map_err(|e| {
                if Instant::now() >= until {
                    busy()
                } else {
                    failed(e)
                }
            })?;
        }
    }
    if run.cancel.is_cancelled() {
        return Err(failed("context canceled before Codex app-server dispatch"));
    }
    let prompt = run.prompt.clone();
    let params = run.start_params(&prompt, schema, effort);
    run.slot
        .begin(&run.live.conn, &run.thread, run.tuning.control);
    // The acknowledgement is awaited even when cancelled, so cancellation
    // can target the admitted turn.
    let started = run
        .live
        .conn
        .start_turn(params.clone(), deadline(), run.cancel);
    let mut outcome = match started {
        Ok(reply) => match turn_id(&reply) {
            Ok(turn) => run.admit(&turn).and_then(|()| {
                run.read(
                    route,
                    (String::new(), false),
                    Some(run.cancel),
                    ReadUntil::Finished,
                )
            }),
            Err(e) => Err(Stop::Lost(e)),
        },
        Err(e @ CallError::Rpc { .. }) => return Err(failed(e)),
        Err(e) if !e.maybe_sent() => return Err(failed(e)),
        Err(e) => Err(Stop::Lost(e.to_string())),
    };
    if !run.cancel.is_cancelled()
        && let Err(Stop::Lost(cause)) = outcome
    {
        outcome = run.recover(cause, before, params);
    }
    let uncertain = |run: &Run<'_>, reason: String| TurnError::DeliveryUncertain {
        request_id: run.turn.clone(),
        accepted: !run.turn.is_empty(),
        reason,
    };
    let stop = match outcome {
        // A completed native turn is authoritative even if cancellation
        // raced it.
        Ok(text) => return Ok(output(text, schema)),
        Err(stop) => stop,
    };
    if let Stop::Checkpoint(e) = stop {
        run.slot.interrupt();
        return Err(uncertain(run, e));
    }
    if run.cancel.is_cancelled() {
        return match stop {
            Stop::Interrupted => Err(failed("context canceled")),
            _ if run.turn.is_empty() => Err(uncertain(run, "context canceled; native admission is unresolved".to_owned())),
            _ => match run.stop_confirmed() {
                Cessation::Completed(answer) => Ok(output(answer, schema)),
                Cessation::Stopped => Err(failed("context canceled")),
                Cessation::Unknown => Err(uncertain(run,
                    "context canceled\ncodex has not confirmed the stop; the native turn may still be running".to_owned())),
            },
        };
    }
    Err(match stop {
        Stop::Interrupted => failed("codex: the turn was interrupted"),
        Stop::Native(e) => failed(e),
        Stop::Request(e) => match run.stop_confirmed() {
            Cessation::Completed(answer) => return Ok(output(answer, schema)),
            Cessation::Stopped => failed(e),
            Cessation::Unknown => uncertain(
                run,
                format!(
                    "{e}\ncodex has not confirmed the stop; the native turn may still be running"
                ),
            ),
        },
        Stop::Sink(e) => {
            run.slot.interrupt();
            uncertain(
                run,
                format!("{e}\ncodex was asked to stop the turn; its outcome is unresolved"),
            )
        }
        Stop::Lost(e) | Stop::Checkpoint(e) => uncertain(run, e),
        Stop::Cancelled => uncertain(run, "context canceled".to_owned()),
    })
}
