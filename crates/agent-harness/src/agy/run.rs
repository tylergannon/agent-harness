//! One logical Antigravity turn: its native invocations, interrupt-and-
//! resume steering, and result selection.

use std::fs::File;
use std::io::{self, BufReader};
use std::process::{ExitStatus, Stdio};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::Instant;

use serde_json::{Value, json};

use super::project::{self, Envelope, NativeResult, Projector};
use super::{Agy, Checkpoint, Invocation};
use crate::process::{
    FrameError, ProcessIo, capped, is_native_id, map_lease, output_pipes, read_frame,
};
use crate::turn::{
    CancelToken, Event, OutputSchema, TurnError, TurnResult, validate_prepared_result,
};

/// The most steers one turn queues before refusing more.
const MAX_PENDING: usize = 8;

/// A turn's steering handle. Clone it before running an open session to
/// steer from another thread.
///
/// A steer is accepted only while the turn's native conversation is
/// verified and saved and the turn has not settled its final result. An
/// accepted steer is queued and interrupts the active invocation once that
/// invocation shows its own prompt; the turn then resumes the same
/// conversation with the queued messages before it returns, recording each
/// as an `agy.steer` event. Queued messages a turn could not deliver are
/// recorded as `agy.steer.discarded` when it ends.
#[derive(Debug, Clone, Default)]
pub struct Steering(Arc<Mutex<State>>);

#[derive(Debug, Default)]
struct State {
    live: bool,
    pending: Vec<String>,
    /// The active invocation's interrupt, once it can no longer lose its
    /// own prompt to one.
    interrupt: Option<CancelToken>,
}

impl Steering {
    /// Queues a steer for the active turn. Returns false when no turn can
    /// receive one: before the native conversation is verified, after the
    /// final result, or with no turn running.
    pub fn steer(&self, message: &str) -> Result<bool, String> {
        let mut state = self.lock();
        if !state.live {
            return Ok(false);
        }
        if state.pending.len() >= MAX_PENDING {
            return Err(format!("agy: {MAX_PENDING} steers are already queued"));
        }
        state.pending.push(message.to_owned());
        if let Some(interrupt) = &state.interrupt {
            interrupt.cancel();
        }
        Ok(true)
    }

    fn lock(&self) -> MutexGuard<'_, State> {
        self.0.lock().unwrap_or_else(PoisonError::into_inner)
    }
}

pub(crate) struct Turn<'a> {
    pub(crate) prompt: &'a str,
    pub(crate) schema: Option<&'a OutputSchema>,
    pub(crate) deadline: Option<Instant>,
    pub(crate) checkpoint: &'a mut dyn FnMut(&Checkpoint) -> io::Result<()>,
    pub(crate) observe: &'a mut dyn FnMut(&Event) -> Result<(), String>,
    pub(crate) cancel: &'a CancelToken,
    pub(crate) lease: &'a File,
    pub(crate) steering: &'a Steering,
}

/// What one native invocation decided.
enum Next {
    Done(Result<TurnResult, TurnError>),
    Steer(Vec<String>),
}

/// What the stream of one invocation showed.
#[derive(Default)]
struct Stream {
    init: String,
    result: Option<NativeResult>,
    protocol: Option<String>,
    /// A steer requested interruption before any result was read.
    interrupted: bool,
    /// A steer was queued when the result was read.
    steered_at_result: bool,
}

/// The stream and cleanup observations for one invocation.
struct Ended {
    stream: Stream,
    status: io::Result<ExitStatus>,
    diagnostic: Vec<u8>,
    signalled: bool,
}

impl Agy {
    pub(crate) fn run(
        &self,
        s: &mut Checkpoint,
        mut turn: Turn<'_>,
    ) -> Result<TurnResult, TurnError> {
        let mut projector = Projector::new(&s.id, &s.conversation_id, &s.model);
        let mut prompt = turn.prompt.to_owned();
        let mut continued = false;
        let outcome = loop {
            match self.invoke(s, &prompt, &mut turn, &mut projector, continued) {
                Next::Done(outcome) => break outcome,
                Next::Steer(messages) => {
                    if turn.deadline.is_some_and(|at| at <= Instant::now()) {
                        // An expired deadline starts no new native work; the
                        // interrupted invocation's outcome is unresolved.
                        turn.steering.lock().pending.extend(messages);
                        break Err(uncertain(s, true, "context deadline exceeded"));
                    }
                    continued = true;
                    let reference = json!({"provider": "agy", "sessionID": s.conversation_id});
                    let recorded = messages.iter().try_for_each(|message| {
                        let event = project::event(
                            "agy.steer",
                            &json!({"message": message}),
                            Some(&reference),
                        )?;
                        (turn.observe)(&event)
                    });
                    if let Err(e) = recorded {
                        break Err(uncertain(s, true, e));
                    }
                    prompt = messages.join("\n\n");
                }
            }
        };
        let discarded = {
            let mut state = turn.steering.lock();
            state.live = false;
            state.interrupt = None;
            std::mem::take(&mut state.pending)
        };
        let reference = json!({"provider": "agy", "sessionID": s.conversation_id});
        for message in discarded {
            // The outcome is already settled; recording is best effort.
            if let Ok(event) = project::event(
                "agy.steer.discarded",
                &json!({"message": message}),
                Some(&reference),
            ) {
                let _ = (turn.observe)(&event);
            }
        }
        outcome
    }

    fn invoke(
        &self,
        s: &mut Checkpoint,
        prompt: &str,
        turn: &mut Turn<'_>,
        projector: &mut Projector,
        continued: bool,
    ) -> Next {
        let before = |reason: String| {
            Next::Done(Err(if continued {
                uncertain(s, true, reason)
            } else {
                TurnError::Failed(reason)
            }))
        };
        let agent = match self.agent_definition() {
            Ok(agent) => agent,
            Err(e) => {
                let mode = if self.access == Some(crate::selection::Access::ReadOnly) {
                    "plan"
                } else {
                    "run"
                };
                return before(format!("agy: configure {mode} mode: {e}"));
            }
        };
        let name = agent.as_ref().map(|root| super::agent_name(root.path()));
        let mut cmd = self.command(
            &Invocation {
                checkpoint: s,
                prompt,
                schema: turn.schema.map(OutputSchema::source),
                deadline: turn.deadline,
            },
            agent
                .as_ref()
                .zip(name.as_deref())
                .map(|(root, name)| (root.path(), name)),
        );
        cmd.stdin(Stdio::null());
        let pipes = output_pipes(&mut cmd)
            .and_then(|pipes| map_lease(&mut cmd, turn.lease).map(|()| pipes));
        let (stdout, stderr) = match pipes {
            Ok(pipes) => pipes,
            Err(e) => return before(format!("agy: start: {e}")),
        };
        let child = match turn.cancel.unless_cancelled(|| cmd.spawn()) {
            None if continued => return Next::Done(Err(uncertain(s, true, "context canceled"))),
            None => {
                return Next::Done(Err(TurnError::Failed(
                    "context canceled before Antigravity dispatch".into(),
                )));
            }
            Some(Err(e)) => return before(format!("agy: start: {e}")),
            Some(Ok(child)) => child,
        };
        drop(cmd);
        let process = ProcessIo::new(turn.cancel.clone(), None);
        let steering = turn.steering;
        let ended = std::thread::scope(|scope| {
            let supervisor = scope.spawn(|| process.supervise(child, self.config.interrupt_grace));
            let diagnostics = scope.spawn(|| capped(process.output(stderr)));
            let mut stdout = BufReader::with_capacity(64 << 10, process.output(stdout));
            let stream = read_stream(&mut stdout, s, turn, projector, &process);
            steering.lock().interrupt = None;
            // A terminal result ends event handling. Both pipes still need
            // to reach EOF within the supervisor's bounded drain.
            let out_status = io::copy(&mut stdout, &mut io::sink()).map(|_| ());
            let (diagnostic, err_status) = diagnostics
                .join()
                .unwrap_or_else(|_| (Vec::new(), Err(io::Error::other("stderr drain panicked"))));
            let status = supervisor
                .join()
                .unwrap_or_else(|_| Err(io::Error::other("supervisor panicked")))
                .and_then(|status| out_status.and(err_status).map(|()| status));
            Ended {
                stream,
                status,
                diagnostic,
                signalled: process.signalled(),
            }
        });
        drop(agent);
        settle(s, ended, turn, continued)
    }
}

fn settle(s: &Checkpoint, ended: Ended, turn: &Turn<'_>, continued: bool) -> Next {
    let Ended {
        stream,
        status,
        diagnostic,
        signalled,
    } = ended;
    let accepted = continued || !stream.init.is_empty();
    let done = |outcome| {
        let mut state = turn.steering.lock();
        state.live = false;
        Next::Done(outcome)
    };
    if turn.cancel.is_cancelled() {
        return done(Err(uncertain(s, accepted, "context canceled")));
    }
    if let Some(reason) = stream.protocol {
        return done(Err(uncertain(s, accepted, reason)));
    }
    let status = match status {
        Ok(status) => status,
        Err(e) => {
            return done(Err(uncertain(
                s,
                accepted,
                format!("agy: process cleanup: {e}"),
            )));
        }
    };
    let success = stream
        .result
        .as_ref()
        .is_some_and(|r| r.status == "SUCCESS");
    {
        let mut state = turn.steering.lock();
        let resumable = !stream.init.is_empty()
            && ((stream.interrupted && signalled) || (success && stream.steered_at_result));
        if resumable && !state.pending.is_empty() {
            return Next::Steer(std::mem::take(&mut state.pending));
        }
        state.live = false;
    }
    let Some(result) = stream.result else {
        let mut message = String::from_utf8_lossy(&diagnostic).trim().to_owned();
        if message.is_empty() && !status.success() {
            message = format!("agy: process: {status}");
        }
        if message.is_empty() {
            message = "agy: stream ended without a result".into();
        }
        return Next::Done(Err(uncertain(s, accepted, message)));
    };
    if result.status != "SUCCESS" {
        let message = if result.error.is_empty() {
            format!("turn ended with status {}", crate::go_quote(&result.status))
        } else {
            result.error
        };
        return Next::Done(Err(TurnError::Failed(format!("agy: {message}"))));
    }
    let output = if turn.schema.is_some() {
        if result.structured_output.is_null() {
            return Next::Done(Err(TurnError::InvalidOutput {
                result: TurnResult::default(),
                reason: "agy: the turn ended without structured_output".into(),
            }));
        }
        project::go_json(&result.structured_output)
    } else {
        project::go_json(&Value::String(result.response))
    };
    // Antigravity states no cost and no per-model turn report.
    let result = TurnResult {
        output,
        usage: None,
    };
    Next::Done(validate_prepared_result(turn.schema, &result).map(|()| result))
}

/// Reads one invocation's stream until its terminal result, end of file,
/// or a protocol error. Any error while the process is being stopped is
/// part of that stop, as in Go.
fn read_stream(
    reader: &mut impl io::BufRead,
    s: &mut Checkpoint,
    turn: &mut Turn<'_>,
    projector: &mut Projector,
    process: &ProcessIo,
) -> Stream {
    let mut stream = Stream::default();
    let mut line = Vec::new();
    let cancel = turn.cancel;
    let fail = |stream: &mut Stream, reason: String| {
        if !process.abort.is_cancelled() && !cancel.is_cancelled() {
            stream.protocol = Some(reason);
            process.abort.cancel();
        }
    };
    let mut interruptible = false;
    loop {
        let more = match read_frame(reader, &mut line) {
            Ok(true) => true,
            Ok(false) => break,
            // Go's scanner accepts a final line without a newline.
            Err(FrameError::Partial) => false,
            Err(FrameError::Oversized) => {
                fail(&mut stream, "agy: scan stream: token too long".into());
                break;
            }
            Err(FrameError::Io(e)) => {
                stream.protocol = Some(format!("agy: scan stream: {e}"));
                process.abort.cancel();
                break;
            }
        };
        if line.trim_ascii().is_empty() {
            if more {
                continue;
            }
            break;
        }
        let mut envelope = match Envelope::decode(&line) {
            Ok(envelope) => envelope,
            Err(e) => {
                fail(&mut stream, e);
                break;
            }
        };
        if envelope.event == "init" {
            let id = envelope.conversation_id().to_owned();
            if let Err(reason) = verify_init(s, &id) {
                stream.protocol = Some(reason);
                process.abort.cancel();
                break;
            }
            stream.init = id;
            if s.conversation_id.is_empty() {
                s.conversation_id.clone_from(&stream.init);
                projector.set_conversation(&stream.init);
                if let Err(e) = (turn.checkpoint)(s) {
                    stream.protocol = Some(format!("save Antigravity checkpoint: {e}"));
                    process.abort.cancel();
                    break;
                }
            }
            turn.steering.lock().live = !turn.cancel.is_cancelled();
        }
        if envelope.event == "result"
            && let Err(reason) = verify_result(&stream.init, envelope.result.as_ref())
        {
            stream.protocol = Some(reason.into());
            process.abort.cancel();
            break;
        }
        if let Err(reason) = projector.envelope(&envelope, turn.observe) {
            fail(&mut stream, reason);
            break;
        }
        if !interruptible && !stream.init.is_empty() && envelope.shows_prompt() {
            interruptible = true;
            let mut state = turn.steering.lock();
            if !state.pending.is_empty() {
                process.abort.cancel();
            }
            state.interrupt = Some(process.abort.clone());
        }
        if envelope.event == "result"
            && let Some(result) = envelope.result.take()
        {
            // The result starts bounded cleanup. With nothing queued, no
            // later steer can be delivered, whatever the status.
            let mut state = turn.steering.lock();
            stream.steered_at_result = !state.pending.is_empty();
            if !stream.steered_at_result {
                state.live = false;
            }
            state.interrupt = None;
            drop(state);
            stream.interrupted = process.abort.is_cancelled();
            stream.result = Some(result);
            process.abort.cancel();
            break;
        }
        if !more {
            break;
        }
    }
    if stream.result.is_none() && stream.protocol.is_none() {
        stream.interrupted = process.abort.is_cancelled();
    }
    stream
}

/// Verifies an invocation's announced identity against the retained one.
fn verify_init(s: &Checkpoint, id: &str) -> Result<(), String> {
    if !s.conversation_id.is_empty() {
        if id != s.conversation_id {
            return Err(format!(
                "agy: init returned conversation {}, want {}",
                crate::go_quote(id),
                crate::go_quote(&s.conversation_id)
            ));
        }
        return Ok(());
    }
    if !is_native_id(id) {
        return Err(format!(
            "agy: init returned an unusable conversation ID {}",
            crate::go_quote(id)
        ));
    }
    Ok(())
}

fn verify_result(init: &str, result: Option<&NativeResult>) -> Result<(), &'static str> {
    let result = result.ok_or("agy: result event omitted its result")?;
    if init.is_empty() || result.conversation_id.is_empty() {
        return Err("agy: stream omitted the required conversation_id");
    }
    if init != result.conversation_id {
        return Err("agy: init and result returned different conversation IDs");
    }
    if result.status.is_empty() {
        return Err("agy: result omitted the required status");
    }
    Ok(())
}

fn uncertain(s: &Checkpoint, accepted: bool, reason: impl Into<String>) -> TurnError {
    TurnError::DeliveryUncertain {
        request_id: if s.conversation_id.is_empty() {
            s.id.clone()
        } else {
            s.conversation_id.clone()
        },
        accepted,
        reason: reason.into(),
    }
}
