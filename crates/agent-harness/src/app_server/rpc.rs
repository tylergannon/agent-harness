//! One JSON-RPC connection to the shared app-server daemon over a Unix
//! WebSocket, ported from Go's `codex/rpc.go`.
//!
//! A single driver thread owns the socket and the WebSocket state: it
//! writes queued frames, answers control frames and reads every message.
//! Callers never touch the socket. They queue a frame, wake the driver and
//! wait on shared state, so a caller blocked in an observer cannot hold
//! anything that a bounded control write needs.
//!
//! Responses are matched to their waiters by ID. Notifications and server
//! requests are routed by `threadId` into bounded per-route FIFO queues;
//! a message for a thread with no route belongs to another client of the
//! shared daemon and is dropped. Under pressure a route discards only named
//! display deltas and progress frames, keeping the order of what it keeps
//! and counting the gap. A route whose backlog is all protected messages is
//! retired so its turn reconciles from native history; the connection and
//! every other route continue.
//!
//! Server requests are refused by the driver as soon as they arrive, with
//! the native denial shape, so an approval never waits for a slow
//! observer. The owning route receives a protected record of the refusal.
//!
//! Each request records whether any of its bytes reached the socket. A
//! transport failure before that is a definite non-delivery; after it the
//! outcome is uncertain and must be reconciled.

use std::collections::{HashMap, VecDeque};
use std::fmt;
use std::io::{self, Read, Write};
use std::os::fd::AsFd;
use std::os::unix::net::UnixStream;
use std::path::Path;
use std::sync::{Arc, Condvar, Mutex, MutexGuard, PoisonError};
use std::thread::JoinHandle;
use std::time::{Duration, Instant};

use nix::errno::Errno;
use nix::poll::{PollFd, PollFlags, poll};
use serde::Deserialize;
use serde_json::value::RawValue;
use serde_json::{Value, json};
use tungstenite::protocol::WebSocketConfig;
use tungstenite::{Message, WebSocket};

use crate::turn::CancelToken;

/// The largest inbound frame or message, Go's `readLimit`.
pub(crate) const MAX_FRAME: usize = 64 << 20;

/// Messages read before the driver returns to queued writes and shutdown.
const READ_BATCH: usize = 32;
const MAX_ROUTING_FIELD_BYTES: usize = 1024;

/// Bounds for one connection. Tests shrink them to reach real overflow
/// with small payloads.
#[derive(Debug, Clone, Copy)]
pub(crate) struct Limits {
    /// Outstanding ordinary requests.
    pub(crate) requests: usize,
    /// Further requests reserved for interrupts and steering.
    pub(crate) control: usize,
    /// Queued outbound bytes, and the largest outbound frame.
    pub(crate) outbound_bytes: usize,
    /// Messages queued on one route.
    pub(crate) route_messages: usize,
    /// Bytes queued on one route.
    pub(crate) route_bytes: usize,
    /// Queued bytes reserved for interrupts and steering.
    pub(crate) priority_bytes: usize,
    /// Queued bytes reserved for replies to server requests.
    pub(crate) refusal_bytes: usize,
    /// Single inbound reply or error payload.
    pub(crate) reply_bytes: usize,
    /// Aggregate retained replies and notifications across the connection.
    pub(crate) queued_reply_bytes: usize,
    pub(crate) queued_route_bytes: usize,
}

impl Default for Limits {
    fn default() -> Self {
        Self {
            requests: 32,
            control: 8,
            outbound_bytes: 16 << 20,
            route_messages: 128,
            route_bytes: 16 << 20,
            priority_bytes: 1 << 20,
            refusal_bytes: 256 << 10,
            reply_bytes: 8 << 20,
            queued_reply_bytes: 32 << 20,
            queued_route_bytes: 64 << 20,
        }
    }
}

/// Display frames a route may discard under pressure. Each is superseded by
/// an authoritative completed item or turn result.
const DISPLAY_METHODS: &[&str] = &[
    "item/agentMessage/delta",
    "item/reasoning/summaryTextDelta",
    "item/reasoning/summaryPartAdded",
    "item/reasoning/textDelta",
    "item/commandExecution/outputDelta",
    "item/commandExecution/terminalInteraction",
    "item/fileChange/outputDelta",
    "item/fileChange/patchUpdated",
    "item/plan/delta",
    "item/mcpToolCall/progress",
    "turn/diff/updated",
    "turn/plan/updated",
    "thread/sample/textDelta",
];

/// Which request budget a call uses.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Lane {
    Normal,
    Control,
}

#[derive(Clone, Copy)]
enum Cancellation<'a> {
    UntilReply(Option<&'a CancelToken>),
    UntilSent(&'a CancelToken),
}

impl<'a> Cancellation<'a> {
    fn token(self) -> Option<&'a CancelToken> {
        match self {
            Self::UntilReply(token) => token,
            Self::UntilSent(token) => Some(token),
        }
    }
}

/// A notification or answered server request routed to one turn.
#[derive(Debug, Clone)]
pub(crate) struct Inbound {
    pub(crate) method: String,
    pub(crate) params: Value,
    /// Set for a server request the driver already refused: the decision
    /// as Go projects it.
    pub(crate) refused: Option<&'static str>,
    pub(crate) size: usize,
}

#[derive(Debug)]
struct Routed {
    method: String,
    params: Option<Box<RawValue>>,
    refused: Option<&'static str>,
    size: usize,
}

impl Routed {
    fn display(&self) -> bool {
        self.refused.is_none() && DISPLAY_METHODS.contains(&self.method.as_str())
    }
}

/// Why a call has no result.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum CallError {
    /// The daemon answered with a JSON-RPC error. The request was delivered
    /// and rejected.
    Rpc {
        method: String,
        code: i64,
        message: String,
    },
    /// The connection failed. `sent` is false only when no byte of the
    /// request reached the socket.
    Transport { reason: String, sent: bool },
    /// No answer arrived in time; the request stays owned.
    Timeout { method: String, sent: bool },
    /// The caller cancelled before the request was queued.
    Cancelled,
    /// The request is larger than the outbound budget, or cannot be encoded.
    TooLarge { method: String },
    /// A reply arrived but cannot establish the native outcome.
    InvalidReply { method: String, reason: String },
}

impl CallError {
    /// Whether the request may have reached the daemon without an answer.
    pub(crate) fn maybe_sent(&self) -> bool {
        match self {
            Self::Transport { sent, .. } | Self::Timeout { sent, .. } => *sent,
            Self::Rpc { .. } | Self::InvalidReply { .. } => true,
            Self::Cancelled | Self::TooLarge { .. } => false,
        }
    }

    /// The JSON-RPC error code, if the daemon rejected the call.
    pub(crate) fn rpc(&self) -> Option<(i64, &str)> {
        match self {
            Self::Rpc { code, message, .. } => Some((*code, message)),
            _ => None,
        }
    }
}

impl fmt::Display for CallError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Rpc {
                method,
                code,
                message,
            } => write!(f, "{method}: codex app-server error {code}: {message}"),
            Self::Transport { reason, .. } => {
                write!(f, "codex: app-server connection closed: {reason}")
            }
            Self::Timeout { method, .. } => write!(f, "{method}: context deadline exceeded"),
            Self::Cancelled => f.write_str("context canceled"),
            Self::InvalidReply { method, reason } => {
                write!(f, "{method}: invalid app-server reply: {reason}")
            }
            Self::TooLarge { method } => {
                write!(
                    f,
                    "{method}: request exceeds the app-server outbound budget"
                )
            }
        }
    }
}

/// Why a route produced no message.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum NextError {
    /// The connection failed, or the route was retired for reconciliation.
    Transport(String),
    Timeout,
    Cancelled,
}

impl fmt::Display for NextError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Transport(reason) => write!(f, "codex: app-server connection closed: {reason}"),
            Self::Timeout => f.write_str("context deadline exceeded"),
            Self::Cancelled => f.write_str("context canceled"),
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Sent {
    Queued,
    Writing,
    Written,
}

#[derive(Debug)]
struct Pending {
    lane: Lane,
    sent: Sent,
    deadline: Instant,
    cancel: Option<CancelToken>,
    reply: Option<Reply>,
}

#[derive(Debug)]
enum Reply {
    Result(Box<RawValue>),
    Error(Box<RawValue>),
    OverBudget,
    Malformed,
}

impl Reply {
    fn size(&self) -> usize {
        match self {
            Self::Error(raw) | Self::Result(raw) => raw.get().len(),
            Self::Malformed | Self::OverBudget => 0,
        }
    }

    fn decode(self, method: &str) -> Result<Value, CallError> {
        let uncertain = |reason| CallError::InvalidReply {
            method: method.to_owned(),
            reason,
        };
        match self {
            Self::Result(raw) => decode(Some(&raw)).map_err(uncertain),
            Self::Error(raw) => {
                let error: RpcError =
                    serde_json::from_str(raw.get()).map_err(|e| uncertain(e.to_string()))?;
                Err(CallError::Rpc {
                    method: method.to_owned(),
                    code: error.code,
                    message: error.message,
                })
            }
            Self::OverBudget => Err(uncertain("payload exceeded the inbound budget".to_owned())),
            Self::Malformed => Err(uncertain("expected exactly one result or error".to_owned())),
        }
    }
}

#[derive(Debug)]
struct Frame {
    id: Option<i64>,
    text: String,
}

impl Frame {
    fn size(&self) -> usize {
        self.text.len() + if self.id.is_some() { 27 } else { 0 }
    }

    fn into_text(self) -> String {
        match self.id {
            Some(id) => format!("{{\"id\":{id},{}", self.text),
            None => self.text,
        }
    }
}

#[derive(Debug, Default)]
struct Route {
    queue: VecDeque<Routed>,
    bytes: usize,
    dropped: u64,
    retired: Option<String>,
}

#[derive(Debug, Default)]
struct State {
    dead: Option<String>,
    shutdown: bool,
    next_id: i64,
    outbound: VecDeque<Frame>,
    outbound_bytes: usize,
    priority: VecDeque<Frame>,
    priority_bytes: usize,
    refusals: VecDeque<Frame>,
    refusal_bytes: usize,
    pending: HashMap<i64, Pending>,
    reply_bytes: usize,
    threads: HashMap<String, u64>,
    aliases: HashMap<String, u64>,
    routes: HashMap<u64, Route>,
    route_bytes: usize,
    next_route: u64,
}

impl State {
    fn in_flight(&self, lane: Lane) -> usize {
        self.pending.values().filter(|p| p.lane == lane).count()
    }

    /// Removes a request that never reached the socket.
    fn withdraw(&mut self, id: i64) {
        if let Some(at) = self.outbound.iter().position(|f| f.id == Some(id))
            && let Some(frame) = self.outbound.remove(at)
        {
            self.outbound_bytes -= frame.size();
        }
        if let Some(at) = self.priority.iter().position(|f| f.id == Some(id))
            && let Some(frame) = self.priority.remove(at)
        {
            self.priority_bytes -= frame.size();
        }
    }

    fn remove_pending(&mut self, id: i64) -> Option<Reply> {
        let reply = self.pending.remove(&id)?.reply?;
        self.reply_bytes -= reply.size();
        Some(reply)
    }

    fn remove_route(&mut self, id: u64) {
        if let Some(route) = self.routes.remove(&id) {
            self.route_bytes -= route.bytes;
        }
        self.aliases.retain(|_, owner| *owner != id);
    }

    /// The next frame to write: control traffic first.
    fn pop(&mut self) -> Option<Frame> {
        if let Some(frame) = self.priority.pop_front() {
            self.priority_bytes -= frame.size();
            return Some(frame);
        }
        if let Some(frame) = self.refusals.pop_front() {
            self.refusal_bytes -= frame.size();
            return Some(frame);
        }
        let frame = self.outbound.pop_front()?;
        self.outbound_bytes -= frame.size();
        Some(frame)
    }

    fn die(&mut self, reason: String) {
        if self.dead.is_none() {
            self.dead = Some(reason);
        }
        self.outbound.clear();
        self.outbound_bytes = 0;
        self.priority.clear();
        self.priority_bytes = 0;
        self.refusals.clear();
        self.refusal_bytes = 0;
        self.threads.clear();
        self.aliases.clear();
        self.routes.clear();
        self.route_bytes = 0;
    }
}

#[derive(Debug)]
struct Shared {
    state: Mutex<State>,
    changed: Condvar,
    limits: Limits,
}

impl Shared {
    fn lock(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn wait<'a>(&self, guard: MutexGuard<'a, State>, until: Instant) -> MutexGuard<'a, State> {
        // Short slices let waiters also observe a caller's cancellation.
        let slice = until
            .saturating_duration_since(Instant::now())
            .min(Duration::from_millis(50));
        self.changed
            .wait_timeout(guard, slice)
            .unwrap_or_else(PoisonError::into_inner)
            .0
    }
}

/// A live connection. Dropping it does not stop the driver; call
/// [`Connection::shutdown`].
#[derive(Debug)]
pub(crate) struct Connection {
    shared: Arc<Shared>,
    wake: UnixStream,
    driver: Mutex<Option<JoinHandle<()>>>,
    limits: Limits,
}

/// Drives individual handshake reads and writes against the same budget.
#[derive(Debug)]
struct SocketIo {
    stream: UnixStream,
    handshake: Option<(Instant, CancelToken)>,
}

pub(super) fn wait_ready(
    fd: &impl AsFd,
    interest: PollFlags,
    deadline: Instant,
    cancel: &CancelToken,
) -> io::Result<()> {
    loop {
        super::check_budget(deadline, cancel)?;
        let mut fds = [PollFd::new(fd.as_fd(), interest)];
        let slice = deadline
            .saturating_duration_since(Instant::now())
            .as_millis()
            .clamp(1, 20);
        let slice = u16::try_from(slice).unwrap_or(20);
        match poll(&mut fds, slice) {
            Ok(0) | Err(Errno::EINTR) => {}
            Ok(_) => return super::check_budget(deadline, cancel),
            Err(e) => return Err(e.into()),
        }
    }
}

impl SocketIo {
    fn transfer<T>(
        &mut self,
        interest: PollFlags,
        mut io: impl FnMut(&mut UnixStream) -> io::Result<T>,
    ) -> io::Result<T> {
        let Some((deadline, cancel)) = &self.handshake else {
            return io(&mut self.stream);
        };
        loop {
            super::check_budget(*deadline, cancel)?;
            match io(&mut self.stream) {
                Err(e) if e.kind() == io::ErrorKind::WouldBlock => {
                    wait_ready(&self.stream, interest, *deadline, cancel)?;
                }
                Err(e) if e.kind() == io::ErrorKind::Interrupted => {}
                result => return result,
            }
        }
    }
}

impl Read for SocketIo {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        self.transfer(PollFlags::POLLIN, |stream| stream.read(buf))
    }
}

impl Write for SocketIo {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        self.transfer(PollFlags::POLLOUT, |stream| stream.write(buf))
    }

    fn flush(&mut self) -> io::Result<()> {
        self.stream.flush()
    }
}

pub(super) fn connect_unix(
    path: &Path,
    deadline: Instant,
    cancel: &CancelToken,
) -> io::Result<UnixStream> {
    use socket2::{Domain, SockAddr, Socket, Type};

    let address = SockAddr::unix(path)?;
    let socket = Socket::new(Domain::UNIX, Type::STREAM, None)?;
    socket.set_nonblocking(true)?;
    loop {
        super::check_budget(deadline, cancel)?;
        match socket.connect(&address) {
            Ok(()) => break,
            Err(e) if e.raw_os_error() == Some(Errno::EINPROGRESS as i32) => {
                wait_ready(&socket, PollFlags::POLLOUT, deadline, cancel)?;
                if let Some(e) = socket.take_error()? {
                    return Err(e);
                }
                break;
            }
            // A full Unix listener backlog can require retrying connect.
            Err(e) if e.kind() == io::ErrorKind::WouldBlock => {
                cancel.wait_timeout(
                    deadline
                        .saturating_duration_since(Instant::now())
                        .min(Duration::from_millis(10)),
                );
            }
            Err(e) => return Err(e),
        }
    }
    let fd = std::os::fd::OwnedFd::from(socket);
    Ok(UnixStream::from(fd))
}

impl Connection {
    /// Dials and handshakes using the caller's discovery budget.
    pub(crate) fn open(
        path: &Path,
        limits: Limits,
        deadline: Instant,
        cancel: &CancelToken,
    ) -> io::Result<Self> {
        Self::over(
            connect_unix(path, deadline, cancel)?,
            limits,
            deadline,
            cancel,
        )
    }

    fn over(
        stream: UnixStream,
        limits: Limits,
        deadline: Instant,
        cancel: &CancelToken,
    ) -> io::Result<Self> {
        stream.set_nonblocking(true)?;
        let stream = SocketIo {
            stream,
            handshake: Some((deadline, cancel.clone())),
        };
        let config = WebSocketConfig::default()
            .read_buffer_size(8 << 10)
            .write_buffer_size(0)
            .max_write_buffer_size(
                limits
                    .outbound_bytes
                    .max(limits.priority_bytes)
                    .max(limits.refusal_bytes)
                    + (64 << 10),
            )
            .max_message_size(Some(MAX_FRAME))
            .max_frame_size(Some(MAX_FRAME));
        let (mut ws, _) =
            tungstenite::client::client_with_config("ws://localhost/", stream, Some(config))
                .map_err(|e| io::Error::other(format!("WebSocket handshake: {e}")))?;
        super::check_budget(deadline, cancel)?;
        ws.get_mut().handshake = None;
        let (wake, wake_rx) = UnixStream::pair()?;
        wake.set_nonblocking(true)?;
        wake_rx.set_nonblocking(true)?;
        let shared = Arc::new(Shared {
            state: Mutex::new(State::default()),
            changed: Condvar::new(),
            limits,
        });
        let driver = {
            let shared = Arc::clone(&shared);
            std::thread::Builder::new()
                .name("codex-app-server".to_owned())
                .spawn(move || drive(&shared, ws, wake_rx))?
        };
        Ok(Self {
            shared,
            wake,
            driver: Mutex::new(Some(driver)),
            limits,
        })
    }

    fn wake(&self) {
        // A full wake pipe already guarantees a pending wakeup.
        let _ = (&self.wake).write(&[1]);
    }

    /// Whether the connection has failed or been shut down.
    pub(crate) fn dead(&self) -> Option<String> {
        self.shared.lock().dead.clone()
    }

    /// Closes the socket and joins the driver. Idempotent.
    pub(crate) fn shutdown(&self, reason: &str) {
        {
            let mut st = self.shared.lock();
            st.shutdown = true;
            st.die(reason.to_owned());
        }
        self.shared.changed.notify_all();
        self.wake();
        let handle = self
            .driver
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .take();
        if let Some(handle) = handle {
            let _ = handle.join();
        }
    }

    /// Sends a notification.
    pub(crate) fn notify(&self, method: &str, params: Value) -> Result<(), CallError> {
        let text = json!({"method": method, "params": params}).to_string();
        let mut st = self.shared.lock();
        if let Some(reason) = &st.dead {
            return Err(CallError::Transport {
                reason: reason.clone(),
                sent: false,
            });
        }
        if st.outbound_bytes + text.len() > self.limits.outbound_bytes {
            return Err(CallError::TooLarge {
                method: method.to_owned(),
            });
        }
        st.outbound_bytes += text.len();
        st.outbound.push_back(Frame { id: None, text });
        drop(st);
        self.wake();
        Ok(())
    }

    /// Calls `method` and waits for its answer until `deadline`. `cancel`
    /// abandons the wait; a request already queued stays owned by the
    /// daemon and its waiter retires itself.
    pub(crate) fn call(
        &self,
        method: &str,
        params: Value,
        lane: Lane,
        deadline: Instant,
        cancel: Option<&CancelToken>,
    ) -> Result<Value, CallError> {
        self.request(
            method,
            params,
            lane,
            deadline,
            Cancellation::UntilReply(cancel),
        )
    }

    /// Cancel while queued, but await the acknowledgement after sending
    /// so a cancellation can target the exact admitted turn.
    pub(crate) fn start_turn(
        &self,
        params: Value,
        deadline: Instant,
        cancel: &CancelToken,
    ) -> Result<Value, CallError> {
        self.request(
            "turn/start",
            params,
            Lane::Normal,
            deadline,
            Cancellation::UntilSent(cancel),
        )
    }

    fn request(
        &self,
        method: &str,
        params: Value,
        lane: Lane,
        deadline: Instant,
        cancellation: Cancellation<'_>,
    ) -> Result<Value, CallError> {
        let cancel = cancellation.token();
        let cancelled = || cancel.is_some_and(CancelToken::is_cancelled);
        // Encode outside the state lock. The driver adds the ID when writing.
        let text = format!("\"method\":{},\"params\":{params}}}", Value::from(method));
        let size = text.len() + 27;
        let (budget, byte_budget) = match lane {
            Lane::Normal => (self.limits.requests, self.limits.outbound_bytes),
            Lane::Control => (self.limits.control, self.limits.priority_bytes),
        };
        if size > byte_budget {
            return Err(CallError::TooLarge {
                method: method.to_owned(),
            });
        }
        let mut st = self.shared.lock();
        // The request slot and its queued bytes are reserved together, at
        // one mutation, so concurrent callers cannot pass a stale check.
        let id = loop {
            if let Some(reason) = &st.dead {
                return Err(CallError::Transport {
                    reason: reason.clone(),
                    sent: false,
                });
            }
            if cancelled() {
                return Err(CallError::Cancelled);
            }
            if Instant::now() >= deadline {
                return Err(CallError::Timeout {
                    method: method.to_owned(),
                    sent: false,
                });
            }
            let queued = match lane {
                Lane::Normal => st.outbound_bytes,
                Lane::Control => st.priority_bytes,
            };
            if st.in_flight(lane) < budget && queued + size <= byte_budget {
                let reserve = || {
                    if Instant::now() >= deadline {
                        return Err(CallError::Timeout {
                            method: method.to_owned(),
                            sent: false,
                        });
                    }
                    st.next_id += 1;
                    let id = st.next_id;
                    let frame = Frame { id: Some(id), text };
                    match lane {
                        Lane::Normal => {
                            st.outbound_bytes += size;
                            st.outbound.push_back(frame);
                        }
                        Lane::Control => {
                            st.priority_bytes += size;
                            st.priority.push_back(frame);
                        }
                    }
                    st.pending.insert(
                        id,
                        Pending {
                            lane,
                            sent: Sent::Queued,
                            deadline,
                            cancel: cancel.cloned(),
                            reply: None,
                        },
                    );
                    Ok(id)
                };
                break match cancel {
                    Some(cancel) => cancel
                        .unless_cancelled(reserve)
                        .ok_or(CallError::Cancelled)??,
                    None => reserve()?,
                };
            }
            st = self.shared.wait(st, deadline);
        };
        drop(st);
        self.wake();
        let mut st = self.shared.lock();
        loop {
            let entry = st.pending.get_mut(&id);
            let sent = entry.as_ref().is_none_or(|p| p.sent != Sent::Queued);
            match entry {
                Some(Pending { reply: Some(_), .. }) => {
                    let reply = st.remove_pending(id);
                    drop(st);
                    self.shared.changed.notify_all();
                    return match reply {
                        Some(reply) => reply.decode(method),
                        None => Err(CallError::Cancelled),
                    };
                }
                None => {
                    // The connection retired every waiter.
                    return Err(CallError::Transport {
                        reason: st.dead.clone().unwrap_or_default(),
                        sent: true,
                    });
                }
                Some(_) => {}
            }
            if let Some(reason) = st.dead.clone() {
                st.remove_pending(id);
                return Err(CallError::Transport { reason, sent });
            }
            let expired = Instant::now() >= deadline;
            let cancelled =
                cancelled() && (!sent || matches!(cancellation, Cancellation::UntilReply(_)));
            if expired || cancelled {
                if !sent {
                    st.withdraw(id);
                }
                st.remove_pending(id);
                self.shared.changed.notify_all();
                return Err(if cancelled && !sent && !expired {
                    CallError::Cancelled
                } else {
                    CallError::Timeout {
                        method: method.to_owned(),
                        sent,
                    }
                });
            }
            st = self.shared.wait(st, deadline);
        }
    }

    /// Opens routing for a thread before its notifications can be consumed,
    /// reusing a live route.
    pub(crate) fn register(&self, thread: &str) -> Result<u64, String> {
        let mut st = self.shared.lock();
        if let Some(reason) = &st.dead {
            return Err(reason.clone());
        }
        if let Some(route) = st.threads.get(thread).copied() {
            if st.routes.get(&route).is_some_and(|r| r.retired.is_none()) {
                return Ok(route);
            }
            st.remove_route(route);
        }
        st.aliases.remove(thread);
        st.next_route += 1;
        let route = st.next_route;
        st.routes.insert(route, Route::default());
        st.threads.insert(thread.to_owned(), route);
        Ok(route)
    }

    /// Routes a native child thread into its parent's route.
    pub(crate) fn alias(&self, child: &str, route: u64) -> bool {
        let mut st = self.shared.lock();
        if st.dead.is_some()
            || st.threads.contains_key(child)
            || !st.routes.get(&route).is_some_and(|r| r.retired.is_none())
        {
            return false;
        }
        *st.aliases.entry(child.to_owned()).or_insert(route) == route
    }

    pub(crate) fn unregister_alias(&self, child: &str, route: u64) {
        let mut st = self.shared.lock();
        if st.aliases.get(child) == Some(&route) {
            st.aliases.remove(child);
        }
    }

    /// Stops routing the owned thread and its nested notifications.
    pub(crate) fn unregister(&self, thread: &str) {
        let mut st = self.shared.lock();
        if let Some(route) = st.threads.remove(thread) {
            st.remove_route(route);
        }
    }

    /// Display frames discarded on the route since the last call.
    pub(crate) fn take_dropped(&self, route: u64) -> u64 {
        let mut st = self.shared.lock();
        st.routes
            .get_mut(&route)
            .map_or(0, |r| std::mem::take(&mut r.dropped))
    }

    /// The next message on a route.
    pub(crate) fn next(
        &self,
        route: u64,
        deadline: Option<Instant>,
        cancel: Option<&CancelToken>,
    ) -> Result<Inbound, NextError> {
        let mut st = self.shared.lock();
        loop {
            if let Some(reason) = &st.dead {
                return Err(NextError::Transport(reason.clone()));
            }
            let Some(r) = st.routes.get_mut(&route) else {
                return Err(NextError::Transport("route closed".to_owned()));
            };
            if let Some(message) = r.queue.pop_front() {
                r.bytes -= message.size;
                st.route_bytes -= message.size;
                drop(st);
                return Ok(Inbound {
                    method: message.method,
                    params: decode(message.params.as_deref()).map_err(NextError::Transport)?,
                    refused: message.refused,
                    size: message.size,
                });
            }
            if let Some(reason) = &r.retired {
                return Err(NextError::Transport(reason.clone()));
            }
            if cancel.is_some_and(CancelToken::is_cancelled) {
                return Err(NextError::Cancelled);
            }
            let until = deadline.unwrap_or_else(|| Instant::now() + Duration::from_secs(1));
            if deadline.is_some_and(|d| Instant::now() >= d) {
                return Err(NextError::Timeout);
            }
            st = self.shared.wait(st, until);
        }
    }
}

/// The native refusal for a server request, and the decision Go projects.
pub(crate) fn refusal(method: &str) -> Option<(Value, &'static str)> {
    let rejection = "Agent Harness runs without interactive approval";
    Some(match method {
        "item/commandExecution/requestApproval" | "item/fileChange/requestApproval" => {
            (json!({"decision": "decline"}), "declined")
        }
        // The 0.175.0 schema has no plain "denied" ReviewDecision.
        "execCommandApproval" | "applyPatchApproval" => (
            json!({"decision": {"denied": {"rejection": rejection}}}),
            "denied",
        ),
        "item/tool/requestUserInput" => (json!({"answers": {}}), "unanswered"),
        "mcpServer/elicitation/request" => (json!({"action": "decline"}), "declined"),
        "item/permissions/requestApproval" => {
            (json!({"permissions": {}, "scope": "turn"}), "denied")
        }
        "item/tool/call" => (
            json!({"success": false, "errorMessage": rejection}),
            "declined",
        ),
        _ => return None,
    })
}

fn drive(shared: &Shared, mut ws: WebSocket<SocketIo>, mut wake: UnixStream) {
    let reason = match pump(shared, &mut ws, &mut wake) {
        Ok(()) => return finish(shared, &mut ws, None),
        Err(reason) => reason,
    };
    finish(shared, &mut ws, Some(reason));
}

fn finish(shared: &Shared, ws: &mut WebSocket<SocketIo>, reason: Option<String>) {
    {
        let mut st = shared.lock();
        st.die(reason.unwrap_or_else(|| "connection released".to_owned()));
    }
    shared.changed.notify_all();
    // Best effort: tell the daemon this client is leaving.
    let _ = ws.close(None);
    let _ = ws.flush();
    let _ = ws.get_ref().stream.shutdown(std::net::Shutdown::Both);
}

fn would_block(e: &tungstenite::Error) -> bool {
    matches!(e, tungstenite::Error::Io(e) if e.kind() == io::ErrorKind::WouldBlock)
}

fn pump(
    shared: &Shared,
    ws: &mut WebSocket<SocketIo>,
    wake: &mut UnixStream,
) -> Result<(), String> {
    // The request whose frame tungstenite holds, flushed but not yet
    // fully written. Its bytes are never resubmitted.
    let mut writing: Option<Option<i64>> = None;
    loop {
        // Write and flush as much as the socket accepts.
        loop {
            let mut st = shared.lock();
            if st.shutdown || st.dead.is_some() {
                return Ok(());
            }
            if writing.is_none() {
                let Some(frame) = st.pop() else {
                    break;
                };
                if let Some(id) = frame.id {
                    match st.pending.get_mut(&id) {
                        Some(p)
                            if Instant::now() < p.deadline
                                && !p.cancel.as_ref().is_some_and(CancelToken::is_cancelled) =>
                        {
                            p.sent = Sent::Writing;
                        }
                        // The caller withdrew; never write it.
                        _ => continue,
                    }
                }
                drop(st);
                shared.changed.notify_all();
                writing = Some(frame.id);
                match ws.write(Message::Text(frame.into_text().into())) {
                    Ok(()) => {}
                    Err(e) if would_block(&e) => {}
                    Err(e) => return Err(e.to_string()),
                }
            } else {
                drop(st);
            }
            match ws.flush() {
                Ok(()) => {
                    if let Some(Some(id)) = writing.take()
                        && let Some(p) = shared.lock().pending.get_mut(&id)
                    {
                        p.sent = Sent::Written;
                    }
                }
                Err(e) if would_block(&e) => break,
                Err(e) => return Err(e.to_string()),
            }
        }
        // Read a bounded batch, then return to queued control work.
        let mut more = false;
        for read in 0.. {
            if read == READ_BATCH {
                more = true;
                break;
            }
            match ws.read() {
                Ok(Message::Text(text)) => dispatch(shared, text.as_str())?,
                Ok(Message::Binary(data)) => {
                    let text = std::str::from_utf8(&data)
                        .map_err(|e| format!("codex: decode app-server message: {e}"))?;
                    dispatch(shared, text)?;
                }
                Ok(Message::Close(_)) => {
                    return Err("the daemon closed the connection".to_owned());
                }
                Ok(_) => {}
                Err(e) if would_block(&e) => break,
                Err(tungstenite::Error::ConnectionClosed | tungstenite::Error::AlreadyClosed) => {
                    return Err("the daemon closed the connection".to_owned());
                }
                Err(e) => return Err(e.to_string()),
            }
        }
        let has_outbound = writing.is_some() || {
            let st = shared.lock();
            !st.outbound.is_empty() || !st.priority.is_empty() || !st.refusals.is_empty()
        };
        let mut interest = PollFlags::POLLIN;
        if writing.is_some() {
            interest |= PollFlags::POLLOUT;
        }
        let mut fds = [
            PollFd::new(ws.get_ref().stream.as_fd(), interest),
            PollFd::new(wake.as_fd(), PollFlags::POLLIN),
        ];
        let timeout: u16 = if more || (has_outbound && writing.is_none()) {
            0
        } else {
            250
        };
        match poll(&mut fds, timeout) {
            Ok(_) | Err(Errno::EINTR) => {}
            Err(e) => return Err(e.to_string()),
        }
        let woke = fds[1]
            .revents()
            .is_some_and(|r| r.contains(PollFlags::POLLIN));
        if woke {
            let mut buf = [0u8; 64];
            while matches!(wake.read(&mut buf), Ok(n) if n > 0) {}
        }
    }
}

/// The envelope fields every message is inspected for. Parameters and
/// results stay raw until a waiter or route owns them, so a foreign
/// thread's notification is never fully decoded.
#[derive(Deserialize)]
struct Envelope<'a> {
    #[serde(borrow, default)]
    id: Option<&'a RawValue>,
    #[serde(borrow, default)]
    method: Option<&'a RawValue>,
    #[serde(borrow, default)]
    params: Option<&'a RawValue>,
    #[serde(borrow, default)]
    result: Option<&'a RawValue>,
    #[serde(borrow, default)]
    error: Option<&'a RawValue>,
}

#[derive(Deserialize)]
struct RpcError {
    code: i64,
    message: String,
}

#[derive(Deserialize)]
struct ThreadOf<'a> {
    #[serde(borrow, default, rename = "threadId")]
    thread_id: Option<&'a RawValue>,
}

fn parse_id(id: &RawValue) -> Option<i64> {
    if id.get().len() > MAX_ROUTING_FIELD_BYTES {
        return None;
    }
    match serde_json::from_str::<Value>(id.get()).ok()? {
        Value::Number(n) => n.as_i64(),
        Value::String(s) => s.parse().ok(),
        _ => None,
    }
}

fn routing_string(raw: &RawValue) -> Option<String> {
    (raw.get().len() <= MAX_ROUTING_FIELD_BYTES)
        .then(|| serde_json::from_str(raw.get()).ok())
        .flatten()
}

fn thread_of(params: Option<&RawValue>) -> Option<String> {
    let thread = serde_json::from_str::<ThreadOf<'_>>(params?.get())
        .ok()?
        .thread_id?;
    routing_string(thread)
}

fn decode(raw: Option<&RawValue>) -> Result<Value, String> {
    raw.map_or(Ok(Value::Null), |raw| {
        serde_json::from_str(raw.get())
            .map_err(|e| format!("codex: decode app-server message: {e}"))
    })
}

fn queue_reply(shared: &Shared, id: i64, message: &Envelope<'_>) {
    let raw = message.error.or(message.result);
    let size = raw.map_or(0, |r| r.get().len());
    let st = shared.lock();
    if !st
        .pending
        .get(&id)
        .is_some_and(|p| p.sent != Sent::Queued && p.reply.is_none())
    {
        return;
    }
    let fits = size <= shared.limits.reply_bytes
        && st.reply_bytes + size <= shared.limits.queued_reply_bytes;
    drop(st);
    // The driver is the only producer. A waiter may retire during this copy.
    let reply = if !fits {
        Reply::OverBudget
    } else {
        match (message.result, message.error) {
            (Some(result), None) => Reply::Result(result.to_owned()),
            (None, Some(error)) => Reply::Error(error.to_owned()),
            _ => Reply::Malformed,
        }
    };
    let mut st = shared.lock();
    let size = reply.size();
    if let Some(pending) = st.pending.get_mut(&id) {
        pending.reply = Some(reply);
        st.reply_bytes += size;
    }
    drop(st);
    shared.changed.notify_all();
}

fn dispatch(shared: &Shared, text: &str) -> Result<(), String> {
    let message: Envelope<'_> =
        serde_json::from_str(text).map_err(|e| format!("codex: decode app-server message: {e}"))?;
    let Some(method) = message.method else {
        if let Some(id) = message.id.and_then(parse_id) {
            queue_reply(shared, id, &message);
        }
        return Ok(());
    };
    let method = routing_string(method);
    let refused = if let Some(id) = message.id {
        if id.get().len() > MAX_ROUTING_FIELD_BYTES {
            return Err("codex: server request ID exceeded the inbound budget".to_owned());
        }
        let (reply, decision) = match method.as_deref().and_then(refusal) {
            Some((result, decision)) => (json!({"id": id, "result": result}), decision),
            None => (
                json!({"id": id, "error": {"code": -32601, "message": "Agent Harness does not support this server request"}}),
                "declined",
            ),
        };
        let frame = Frame {
            id: None,
            text: reply.to_string(),
        };
        let mut st = shared.lock();
        if st.dead.is_some() {
            return Ok(());
        }
        if st.refusal_bytes + frame.size() > shared.limits.refusal_bytes {
            return Err("codex: server reply backlog exceeded its reserved budget".to_owned());
        }
        st.refusal_bytes += frame.size();
        st.refusals.push_back(frame);
        Some(decision)
    } else {
        None
    };
    let (Some(method), Some(thread)) = (method, thread_of(message.params)) else {
        return Ok(());
    };
    let route = {
        let st = shared.lock();
        st.threads
            .get(&thread)
            .or_else(|| st.aliases.get(&thread))
            .copied()
    };
    if let Some(route) = route {
        let size = text.len() + std::mem::size_of::<Routed>();
        let routed = Routed {
            method,
            params: if size <= shared.limits.route_bytes {
                message.params.map(ToOwned::to_owned)
            } else {
                None
            },
            refused,
            size,
        };
        push(&mut shared.lock(), route, routed, &shared.limits);
        shared.changed.notify_all();
    }
    Ok(())
}

/// Queues raw notifications, dropping display frames before retiring the
/// affected route. The aggregate budget also applies across sibling routes.
fn push(st: &mut State, route: u64, message: Routed, limits: &Limits) {
    let Some(r) = st.routes.get_mut(&route) else {
        return;
    };
    if r.retired.is_some() {
        return;
    }
    while r.queue.len() >= limits.route_messages
        || r.bytes + message.size > limits.route_bytes
        || st.route_bytes + message.size > limits.queued_route_bytes
    {
        if message.display() {
            r.dropped += 1;
            return;
        }
        let Some(at) = r.queue.iter().position(Routed::display) else {
            r.retired = Some(
                "codex: control notification backlog; reconcile the affected route".to_owned(),
            );
            r.queue.clear();
            st.route_bytes -= r.bytes;
            r.bytes = 0;
            return;
        };
        if let Some(old) = r.queue.remove(at) {
            r.bytes -= old.size;
            st.route_bytes -= old.size;
            r.dropped += 1;
        }
    }
    r.bytes += message.size;
    st.route_bytes += message.size;
    r.queue.push_back(message);
}

#[cfg(test)]
mod tests {
    use super::*;

    fn pair() -> (Connection, WebSocket<UnixStream>) {
        let (client, peer) = UnixStream::pair().expect("pair");
        socket2::SockRef::from(&client)
            .set_send_buffer_size(4096)
            .expect("send buffer");
        let server = std::thread::spawn(move || tungstenite::accept(peer).expect("handshake"));
        let conn = Connection::over(
            client,
            Limits::default(),
            Instant::now() + Duration::from_secs(2),
            &CancelToken::new(),
        )
        .expect("connect");
        (conn, server.join().expect("peer"))
    }

    #[test]
    fn shutdown_joins_while_a_frame_cannot_flush() {
        let (conn, server) = pair();
        let result = conn.notify("test", json!("x".repeat(1 << 20)));
        let mut peer = server.get_ref();
        peer.set_read_timeout(Some(Duration::from_secs(2)))
            .expect("timeout");
        // Observe one byte of the frame, then stop reading with far more
        // bytes outstanding than the socket can buffer.
        let first = peer.read_exact(&mut [0]);
        let (done, finished) = std::sync::mpsc::channel();
        let shutdown = std::thread::spawn(move || {
            conn.shutdown("test");
            done.send(()).expect("result");
        });
        let joined = finished.recv_timeout(Duration::from_secs(1));
        drop(server); // Unblock the buggy driver before asserting.
        shutdown.join().expect("shutdown");
        assert_eq!(result, Ok(()));
        first.expect("partially written frame");
        assert!(joined.is_ok(), "shutdown waited for an unreading peer");
    }

    #[test]
    fn an_expired_or_cancelled_assignment_is_never_enqueued() {
        let (conn, mut peer) = pair();
        let cancel = CancelToken::new();
        let expired = conn.start_turn(Value::Null, Instant::now(), &cancel);
        cancel.cancel();
        let cancelled = conn.start_turn(
            Value::Null,
            Instant::now() + Duration::from_secs(1),
            &cancel,
        );
        // A later barrier proves the peer saw no earlier turn/start.
        let barrier = conn.notify("barrier", Value::Null);
        peer.get_ref()
            .set_read_timeout(Some(Duration::from_secs(1)))
            .expect("timeout");
        let first = peer.read();
        conn.shutdown("test");
        assert!(matches!(
            expired,
            Err(CallError::Timeout { sent: false, .. })
        ));
        assert_eq!(cancelled, Err(CallError::Cancelled));
        assert_eq!(barrier, Ok(()));
        let first: Value =
            serde_json::from_str(first.expect("barrier frame").to_text().expect("text"))
                .expect("JSON");
        assert_eq!(first["method"], "barrier");
    }

    #[test]
    fn raw_reply_budget_and_refusals_leave_control_capacity_independent() {
        let shared = Shared {
            state: Mutex::new(State::default()),
            changed: Condvar::new(),
            limits: Limits {
                priority_bytes: 64,
                refusal_bytes: 128,
                reply_bytes: 10,
                queued_reply_bytes: 10,
                ..Limits::default()
            },
        };
        {
            let mut st = shared.lock();
            st.priority_bytes = shared.limits.priority_bytes;
            for id in 1..=3 {
                st.pending.insert(
                    id,
                    Pending {
                        lane: Lane::Normal,
                        sent: Sent::Written,
                        deadline: Instant::now(),
                        cancel: None,
                        reply: None,
                    },
                );
            }
        }
        dispatch(&shared, r#"{"id":1,"result":"first"}"#).expect("accepted reply");
        dispatch(&shared, r#"{"id":2,"result":"second"}"#).expect("aggregate overflow");
        dispatch(&shared, r#"{"id":3,"result":"long result"}"#).expect("individual overflow");
        let server_request = r#"{"id":"probe","method":"item/fileChange/requestApproval"}"#;
        dispatch(&shared, server_request).expect("first refusal");
        dispatch(&shared, server_request).expect("second refusal");
        assert!(dispatch(&shared, server_request).is_err());
        let mut st = shared.lock();
        assert_eq!(st.priority_bytes, shared.limits.priority_bytes);
        assert!(matches!(st.remove_pending(1), Some(Reply::Result(_))));
        assert!(matches!(st.remove_pending(2), Some(Reply::OverBudget)));
        assert!(matches!(st.remove_pending(3), Some(Reply::OverBudget)));
        assert_eq!(st.reply_bytes, 0);
    }
}
