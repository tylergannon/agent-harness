//! Bounded, correlated duplex stream-json for a single Claude turn.

use std::fs::File;
use std::io::{self, BufReader, PipeWriter, Write};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::{Duration, Instant};

use nix::poll::PollFlags;
use serde_json::{Value, json};

use super::{Checkpoint, Claude, completion, project, usage};
use crate::process::with_io_status;
use crate::process::{
    FrameError, POLL_MS, ProcessIo, capped, map_lease, output_pipes, poll_pipe, read_frame,
    set_nonblocking,
};
use crate::turn::{
    CancelToken, Event, OutputSchema, TurnError, TurnResult, validate_prepared_result,
};

const CONTROL_TIMEOUT: Duration = Duration::from_secs(5);
/// Go's SDK waits on initialization without its own bound. A cold native
/// start can be slow; cancellation still stops it at any time.
const INIT_TIMEOUT: Duration = Duration::from_secs(60);
const INIT: &str = "agent-initialize";
const INTERRUPT: &str = "agent-interrupt";

/// A turn's live input. Clone this before running an open session to steer
/// it from another thread. A successful write acknowledges local delivery
/// to native stdin. Claude may process the message at its next boundary.
///
/// Each accepted steer is recorded as a `claude.steer` event. Acceptance
/// ends when the turn's result is read. A steer that Claude reads after
/// writing that result starts native work of its own; the turn then projects
/// that work and reports uncertain delivery instead of a confirmed answer.
#[derive(Debug, Clone, Default)]
pub struct Steering(Arc<Mutex<Input>>);

#[derive(Debug, Default)]
struct Input {
    pipe: Option<PipeWriter>,
    live: bool,
    dispatched: bool,
    session: String,
    /// Accepted steers not yet recorded as events.
    unrecorded: Vec<String>,
    /// Whether any steer was accepted during this turn.
    steered: bool,
}

impl Steering {
    /// Sends a steer while the admitted native turn is active. Returns
    /// false when no live Claude input exists, including on direct Codex.
    pub fn steer(&self, message: &str) -> Result<bool, String> {
        let mut input = self.lock();
        if !input.live {
            return Ok(false);
        }
        let frame = prompt(message, &input.session);
        match input.send(&frame) {
            Ok(()) => {
                input.steered = true;
                input.unrecorded.push(message.to_owned());
                Ok(true)
            }
            Err(e) if e.kind() == io::ErrorKind::BrokenPipe => {
                input.close();
                Ok(false)
            }
            Err(e) => {
                input.close();
                Err(format!("claude: send steer: {e}"))
            }
        }
    }

    fn lock(&self) -> MutexGuard<'_, Input> {
        self.0.lock().unwrap_or_else(PoisonError::into_inner)
    }
}

impl Input {
    fn send(&mut self, frame: &Value) -> io::Result<()> {
        let pipe = self.pipe.as_mut().ok_or(io::ErrorKind::BrokenPipe)?;
        let mut line = serde_json::to_vec(frame)?;
        if line.len() > crate::process::MAX_EVENT_BYTES {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "oversized Claude input frame",
            ));
        }
        line.push(b'\n');
        let mut remaining = line.as_slice();
        let deadline = Instant::now() + CONTROL_TIMEOUT;
        while !remaining.is_empty() {
            if Instant::now() >= deadline {
                return Err(io::Error::new(
                    io::ErrorKind::TimedOut,
                    "Claude stdin did not accept the frame",
                ));
            }
            match pipe.write(remaining) {
                Ok(0) => return Err(io::ErrorKind::WriteZero.into()),
                Ok(n) => remaining = &remaining[n..],
                Err(e) if e.kind() == io::ErrorKind::Interrupted => {}
                Err(e) if e.kind() == io::ErrorKind::WouldBlock => {
                    poll_pipe(pipe, PollFlags::POLLOUT, POLL_MS)?;
                }
                Err(e) => return Err(e),
            }
        }
        Ok(())
    }

    fn close(&mut self) {
        self.live = false;
        self.dispatched = false;
        self.pipe.take();
    }
}

fn control(id: &str, subtype: &str) -> Value {
    json!({"type":"control_request", "request_id":id, "request":{"subtype":subtype}})
}

fn prompt(message: &str, id: &str) -> Value {
    json!({"type":"user", "session_id":id, "parent_tool_use_id":null,
           "message":{"role":"user","content":[{"type":"text","text":message}]}})
}

pub(crate) struct Turn<'a> {
    pub(crate) prompt: &'a str,
    pub(crate) schema: Option<&'a OutputSchema>,
    pub(crate) checkpoint: &'a mut dyn FnMut(&Checkpoint) -> io::Result<()>,
    pub(crate) observe: &'a mut dyn FnMut(&Event) -> Result<(), String>,
    pub(crate) cancel: &'a CancelToken,
    pub(crate) lease: &'a File,
    pub(crate) steering: &'a Steering,
}

impl Claude {
    pub(crate) fn run(&self, s: &mut Checkpoint, turn: Turn<'_>) -> Result<TurnResult, TurnError> {
        let schema = turn
            .schema
            .map(|s| completion::schema(s.source()))
            .transpose()
            .map_err(|e| TurnError::Failed(format!("claude: compose completion schema: {e}")))?;
        let mut cmd = self.command(s, schema.as_ref());
        let start = |e| TurnError::Failed(format!("start Claude Code: {e}"));
        let (child_stdin, stdin) = io::pipe().map_err(start)?;
        set_nonblocking(&stdin).map_err(start)?;
        cmd.stdin(child_stdin);
        let (stdout, stderr) = output_pipes(&mut cmd).map_err(start)?;
        map_lease(&mut cmd, turn.lease).map_err(start)?;
        let child = turn
            .cancel
            .unless_cancelled(|| cmd.spawn())
            .ok_or_else(|| TurnError::Failed("context canceled before Claude dispatch".into()))?
            .map_err(start)?;
        drop(cmd);

        let process = ProcessIo::new(turn.cancel.clone(), Some(Instant::now() + INIT_TIMEOUT));
        let steering = turn.steering;
        {
            let mut input = steering.lock();
            input.pipe = Some(stdin);
            input.session = if s.parent.is_empty() && !s.fresh {
                s.id.clone()
            } else {
                String::new()
            };
        }
        let cancel = turn.cancel;
        let validator = turn.schema;
        let mut protocol = Protocol::new(turn, s);
        let (outcome, status, diagnostic) = std::thread::scope(|scope| {
            let supervisor = scope.spawn(|| {
                process.supervise_with(child, self.config.interrupt_grace, || {
                    let mut input = steering.lock();
                    let sent =
                        input.dispatched && input.send(&control(INTERRUPT, "interrupt")).is_ok();
                    input.close();
                    sent
                })
            });
            let stderr = scope.spawn(|| capped(process.output(stderr)));
            let mut reader = BufReader::with_capacity(64 << 10, process.output(stdout));
            let mut outcome = protocol.read(&mut reader, s, &process);
            // No steer is accepted from here on; one already accepted is
            // settled below.
            steering.lock().live = false;
            let mut after = Ok(());
            if outcome.is_ok() || !protocol.submitted {
                // A confirmed result, or no prompt was ever written: let
                // Claude finish on stdin EOF within the bounded exit delay,
                // and observe anything it still does.
                steering.lock().close();
                process.stdin_closed();
                if outcome.is_ok() {
                    after = protocol.after_result(&mut reader, s);
                }
            } else {
                // After submission, any error stops the owned process before
                // Claude can read further queued input.
                process.abort.cancel();
            }
            if let Err(e) = protocol.record_steers(s)
                && outcome.is_ok()
            {
                outcome = Err(e);
            }
            let drained = after.and_then(|()| io::copy(&mut reader, &mut io::sink()).map(|_| ()));
            let status = supervisor
                .join()
                .unwrap_or_else(|_| Err(io::Error::other("supervisor panicked")));
            let status = with_io_status(status, drained);
            steering.lock().close();
            let (diagnostic, _) = stderr.join().unwrap_or_else(|_| (Vec::new(), Ok(())));
            (outcome, status, diagnostic)
        });

        if let Some(reason) = startup_diagnostic(&diagnostic)
            && (!protocol.admitted || !protocol.submitted)
        {
            return Err(TurnError::Failed(reason));
        }
        if cancel.is_cancelled() && protocol.submitted {
            return Err(protocol.unresolved(s, "context canceled"));
        }
        if let Err(e) = &status
            && protocol.submitted
        {
            return Err(protocol.unresolved(s, format!("Claude Code cleanup: {e}")));
        }
        let result = match outcome {
            Ok(result) => result,
            Err(TurnError::Failed(reason)) if protocol.submitted => {
                return Err(protocol.settle_failure(s, reason));
            }
            Err(e) => return Err(e),
        };
        if protocol.continued {
            return Err(protocol.unresolved(
                s,
                "claude: native work continued after the result; an accepted steer started another native turn",
            ));
        }
        if let Ok(code) = &status
            && protocol.steered
            && !code.success()
        {
            // The exit delay may have stopped a steered turn before it
            // wrote anything.
            return Err(protocol.unresolved(
                s,
                format!(
                    "claude: an accepted steer was unsettled when Claude Code exited with {code}"
                ),
            ));
        }
        // The result is confirmed and the owned process group was reaped.
        // As in Go, the exit status of a slow shutdown does not undo it.
        validate_prepared_result(validator, &result)?;
        Ok(result)
    }
}

struct Protocol<'a> {
    turn: Turn<'a>,
    /// No earlier native work exists that Claude could replay or run
    /// ahead of this prompt.
    fresh: bool,
    submitted: bool,
    initialized: bool,
    admitted: bool,
    checkpointed: bool,
    /// A steer was accepted during this turn.
    steered: bool,
    /// Claude produced native output after the turn's result.
    continued: bool,
    usage: Option<std::collections::BTreeMap<String, crate::turn::Usage>>,
    projector: project::Projector,
}

impl<'a> Protocol<'a> {
    fn new(turn: Turn<'a>, s: &Checkpoint) -> Self {
        Self {
            turn,
            fresh: s.fresh && s.parent.is_empty(),
            submitted: false,
            initialized: false,
            admitted: false,
            checkpointed: false,
            steered: false,
            continued: false,
            usage: None,
            projector: project::Projector::default(),
        }
    }

    /// Classifies a definite native error that ended a submitted turn. The
    /// owned process was already stopped. An error before admission can be
    /// a replayed result from earlier work, with this prompt still queued
    /// behind it; only a fresh conversation rules that out, as in Go.
    fn settle_failure(&mut self, s: &Checkpoint, reason: String) -> TurnError {
        self.steered |= self.turn.steering.lock().steered;
        if !self.admitted && !self.fresh {
            return self.unresolved(
                s,
                format!(
                    "{reason}\nclaude: the error preceded admission; the queued prompt may have run"
                ),
            );
        }
        if self.steered {
            return self.unresolved(
                s,
                format!("{reason}\nclaude: an accepted steer may have started native work"),
            );
        }
        TurnError::Failed(reason)
    }

    /// Records accepted steers as durable events.
    fn record_steers(&mut self, s: &Checkpoint) -> Result<(), TurnError> {
        let accepted = std::mem::take(&mut self.turn.steering.lock().unrecorded);
        for message in accepted {
            self.emit(s, "claude.steer", &json!({ "message": message }))?;
        }
        Ok(())
    }

    /// Reads to EOF after a confirmed result. Claude only writes more when
    /// queued input, such as a steer that arrived after the result, started
    /// another native turn. That output is projected and marks the turn
    /// continued. Transport errors are cleanup failures.
    fn after_result(&mut self, reader: &mut impl io::BufRead, s: &Checkpoint) -> io::Result<()> {
        let mut line = Vec::new();
        loop {
            match read_frame(reader, &mut line) {
                Ok(true) => {}
                Ok(false) => return Ok(()),
                Err(FrameError::Io(e)) => return Err(e),
                Err(FrameError::Oversized | FrameError::Partial) => {
                    self.continued = true;
                    return Err(io::Error::other(
                        "claude: malformed output after the result",
                    ));
                }
            }
            let Ok(frame) = serde_json::from_slice::<Value>(&line) else {
                self.continued = true;
                continue;
            };
            if matches!(
                frame["type"].as_str(),
                Some("keep_alive" | "control_response" | "control_cancel_request")
            ) {
                continue;
            }
            self.continued = true;
            let own = frame["session_id"]
                .as_str()
                .is_none_or(|id| id.is_empty() || id == s.id);
            if own && frame["type"] != "control_request" {
                // Delivery is already unresolved; projection is best effort.
                let _ = self.projector.observe(s, &frame, self.turn.observe);
            }
        }
    }

    fn unresolved(&self, s: &Checkpoint, reason: impl Into<String>) -> TurnError {
        TurnError::DeliveryUncertain {
            request_id: s.id.clone(),
            accepted: self.admitted,
            reason: reason.into(),
        }
    }

    fn failure(&self, s: &Checkpoint, reason: impl Into<String>) -> TurnError {
        let reason = reason.into();
        if self.submitted {
            self.unresolved(s, reason)
        } else {
            TurnError::Failed(reason)
        }
    }

    fn send(&self, s: &Checkpoint, frame: &Value) -> Result<(), TurnError> {
        self.turn
            .steering
            .lock()
            .send(frame)
            .map_err(|e| self.failure(s, format!("claude: write stream-json: {e}")))
    }

    fn read(
        &mut self,
        reader: &mut impl io::BufRead,
        s: &mut Checkpoint,
        process: &ProcessIo,
    ) -> Result<TurnResult, TurnError> {
        self.send(s, &control(INIT, "initialize"))?;
        let mut line = Vec::new();
        loop {
            match read_frame(reader, &mut line) {
                Ok(true) => {}
                Ok(false) => {
                    let reason = if self.turn.cancel.is_cancelled() {
                        "context canceled"
                    } else {
                        "claude: the stream ended without a completed result"
                    };
                    return Err(self.failure(s, reason));
                }
                Err(e) => {
                    let reason = match e {
                        FrameError::Io(e) => format!("claude: read stream-json: {e}"),
                        FrameError::Oversized => "claude: oversized stream-json frame".into(),
                        FrameError::Partial => "claude: partial stream-json frame".into(),
                    };
                    return Err(self.failure(s, reason));
                }
            }
            let frame: Value = serde_json::from_slice(&line)
                .map_err(|e| self.failure(s, format!("claude: decode stream-json: {e}")))?;
            if let Some(result) = self.frame(s, &frame, &line, process)? {
                return Ok(result);
            }
        }
    }

    fn frame(
        &mut self,
        s: &mut Checkpoint,
        frame: &Value,
        raw: &[u8],
        process: &ProcessIo,
    ) -> Result<Option<TurnResult>, TurnError> {
        let kind = frame["type"]
            .as_str()
            .ok_or_else(|| self.failure(s, "claude: frame has no type"))?;
        let subtype = frame["subtype"].as_str().unwrap_or_default();
        if self.submitted {
            self.record_steers(s)?;
        }
        match kind {
            "control_response" => {
                let response = &frame["response"];
                if response["request_id"] == INIT && !self.submitted {
                    if response["subtype"] != "success" {
                        return Err(TurnError::Failed(format!(
                            "claude: initialize: {}",
                            response["error"]
                                .as_str()
                                .unwrap_or("native control rejected")
                        )));
                    }
                    if self.turn.cancel.is_cancelled() {
                        return Err(TurnError::Failed(
                            "context canceled before Claude dispatch".into(),
                        ));
                    }
                    process.set_deadline(None);
                    // A failed write can follow a partial prompt; conservatively
                    // keep its outcome pending until native admission is known.
                    self.submitted = true;
                    let id = {
                        let mut input = self.turn.steering.lock();
                        input.dispatched = true;
                        input.session.clone()
                    };
                    self.send(s, &prompt(self.turn.prompt, &id))?;
                } else if response["request_id"] == INTERRUPT {
                    self.emit(s, "claude.interrupt", response)?;
                }
                return Ok(None);
            }
            "control_request" => {
                let id = frame["request_id"]
                    .as_str()
                    .ok_or_else(|| self.failure(s, "claude: control request has no ID"))?;
                self.send(s, &json!({"type":"control_response", "response":{
                    "subtype":"error", "request_id":id, "error":"Agent Harness does not handle this Claude control request"
                }}))?;
                return Ok(None);
            }
            "keep_alive" | "control_cancel_request" => return Ok(None),
            _ => {}
        }

        if let Some(id) = frame["session_id"].as_str().filter(|id| !id.is_empty())
            && id != s.id
        {
            return Err(self.failure(s, format!("claude: got session {id}, want {}", s.id)));
        }
        if !self.submitted {
            return Ok(None);
        }
        if kind == "system" && subtype == "init" {
            self.initialized = true;
            self.emit(s, "claude.init", frame)?;
        }
        if self.initialized
            && kind == "system"
            && subtype == "status"
            && frame["status"] == "requesting"
        {
            self.admitted = true;
            self.turn.steering.lock().live = !self.turn.cancel.is_cancelled();
        }
        if self.admitted && !self.checkpointed && frame["session_id"] == s.id {
            s.fresh = false;
            s.parent.clear();
            (self.turn.checkpoint)(s)
                .map_err(|e| self.unresolved(s, format!("save Claude checkpoint: {e}")))?;
            self.checkpointed = true;
        }
        if self.admitted || (kind == "result" && subtype != "success") {
            self.projector
                .observe(s, frame, self.turn.observe)
                .map_err(|e| self.failure(s, e))?;
        }
        if kind == "assistant"
            && let Some(code) = frame["error"].as_str().filter(|s| !s.is_empty())
        {
            let explanation = frame["message"]["content"]
                .as_array()
                .into_iter()
                .flatten()
                .filter_map(|block| block["text"].as_str())
                .flat_map(str::split_whitespace)
                .collect::<Vec<_>>()
                .join(" ");
            return Err(TurnError::Failed(format!(
                "claude: assistant error: {code}: {explanation}"
            )));
        }
        if kind != "result" {
            return Ok(None);
        }
        if self.turn.cancel.is_cancelled() {
            // The interrupt receipt may follow a final result.
            return Ok(None);
        }
        if (subtype != "success" && frame["status"] != "success") || frame["is_error"] == true {
            let mut parts: Vec<_> = frame["errors"]
                .as_array()
                .into_iter()
                .flatten()
                .filter_map(Value::as_str)
                .collect();
            parts.extend(frame["terminal_reason"].as_str());
            if parts.is_empty() {
                parts.push(subtype);
            }
            return Err(TurnError::Failed(format!(
                "claude: the turn failed: {}",
                parts.join("; ")
            )));
        }
        if !self.admitted {
            return Ok(None);
        }
        if let Some(report) = usage(frame, &s.model) {
            // Go reports the latest non-empty usage of the turn.
            self.usage = Some(report);
        }
        let Some(output) = completion::output(frame, raw, self.turn.schema.is_some()) else {
            return Ok(None);
        };
        {
            // Settle acceptance with the result. A steer written before this
            // is counted; any later one is refused.
            let mut input = self.turn.steering.lock();
            input.live = false;
            self.steered = input.steered;
        }
        self.record_steers(s)?;
        if !self.checkpointed {
            return Err(self.unresolved(s, "claude: no retained native identity was observed"));
        }
        Ok(Some(TurnResult {
            output,
            usage: self.usage.clone(),
        }))
    }

    fn emit(&mut self, s: &Checkpoint, kind: &str, data: &Value) -> Result<(), TurnError> {
        let event = project::event(
            kind,
            data.clone(),
            Some(json!({"provider":"claude","sessionID":s.id})),
        )
        .map_err(|e| self.failure(s, e))?;
        (self.turn.observe)(&event).map_err(|e| self.failure(s, e))
    }
}

fn startup_diagnostic(bytes: &[u8]) -> Option<String> {
    let data = String::from_utf8_lossy(bytes);
    let line = data.lines().find(|line| {
        let lower = line.to_ascii_lowercase();
        ["no conversation found", "invalid model", "unknown model"]
            .iter()
            .any(|marker| lower.contains(marker))
    })?;
    Some(format!("claude: {}", line.trim()))
}
