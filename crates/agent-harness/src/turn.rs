//! The turn contract shared by native routes: streamed events, the turn
//! result and its usage report, error classification, output validation,
//! and cooperative cancellation.
//!
//! These types port Go's `harness.go` and `result.go`. Go's distinctions
//! are preserved: an invalid answer is not a failed delivery, and an
//! unresolved delivery never proves that native work failed or stopped.

use std::collections::BTreeMap;
use std::fmt;
use std::sync::mpsc::{Receiver, SyncSender, TrySendError};
use std::sync::{Arc, Condvar, Mutex, PoisonError, Weak};
use std::time::{Duration, Instant};

use num_traits::ToPrimitive;
use serde::de::{self, DeserializeSeed, MapAccess, SeqAccess, Visitor};
use serde::{Deserialize, Serialize};
use serde_json::value::RawValue;

/// One streamed session event, with provider data and optional native identity.
#[derive(Debug, Clone)]
pub struct Event {
    /// The native event type, such as `turn.completed`.
    pub kind: String,
    /// The event's JSON value.
    pub data: Box<RawValue>,
    /// Native correlation metadata for live observers. Go's event log omits it.
    pub native_ref: Option<Box<RawValue>>,
}

impl Event {
    /// The event as one line of Go's `events.jsonl`: `{"type":…,"data":…}`
    /// with Go's HTML escaping, without a trailing newline.
    pub fn to_go_json(&self) -> String {
        let mut out = String::from("{\"type\":");
        crate::gotext::push_json_string(&mut out, &self.kind);
        out.push_str(",\"data\":");
        out.push_str(&go_escape_raw(self.data.get()));
        out.push('}');
        out
    }
}

/// Applies `encoding/json`'s HTML-safe escaping to valid JSON text. The
/// escaped characters can occur only inside strings in valid JSON.
pub(crate) fn go_escape_raw(json: &str) -> String {
    let mut out = String::with_capacity(json.len());
    for c in json.chars() {
        match c {
            '<' => out.push_str("\\u003c"),
            '>' => out.push_str("\\u003e"),
            '&' => out.push_str("\\u0026"),
            '\u{2028}' => out.push_str("\\u2028"),
            '\u{2029}' => out.push_str("\\u2029"),
            c => out.push(c),
        }
    }
    out
}

/// Serializes a decoded Go map with lexically sorted keys. Typed records
/// and opaque raw messages keep their declared or original order.
#[cfg(unix)]
pub(crate) fn go_map_json(value: &serde_json::Value) -> String {
    let mut sorted = value.clone();
    sorted.sort_all_objects();
    go_escape_raw(&sorted.to_string())
}

#[cfg(unix)]
pub(crate) fn go_map_raw(mut value: serde_json::Value) -> Result<Box<RawValue>, serde_json::Error> {
    value.sort_all_objects();
    serde_json::value::to_raw_value(&value)
}

/// Encodes a float as Go's `encoding/json` does for integral values
/// (`6`, not `6.0`); other values use the shortest representation.
fn go_float<S: serde::Serializer>(x: &f64, s: S) -> Result<S::Ok, S::Error> {
    if x.fract() == 0.0
        && x.abs() < 9_007_199_254_740_992.0
        && let Some(integer) = x.to_i64()
    {
        return s.serialize_i64(integer);
    }
    s.serialize_f64(*x)
}

/// The tokens one model read and wrote. Unreported fields are zero.
#[derive(Debug, Clone, Copy, Default, PartialEq, Serialize, Deserialize)]
pub struct Tokens {
    /// The uncached prompt.
    #[serde(serialize_with = "go_float")]
    pub input: f64,
    /// The visible output, less reasoning.
    #[serde(serialize_with = "go_float")]
    pub output: f64,
    /// The reasoning tokens.
    #[serde(serialize_with = "go_float")]
    pub reasoning: f64,
    /// Prompt cache reads and writes.
    pub cache: CacheTokens,
}

/// Prompt cache use.
#[derive(Debug, Clone, Copy, Default, PartialEq, Serialize, Deserialize)]
pub struct CacheTokens {
    /// Prompt tokens served from cache.
    #[serde(serialize_with = "go_float")]
    pub read: f64,
    /// Prompt tokens written to cache.
    #[serde(serialize_with = "go_float")]
    pub write: f64,
}

/// What one model spent: its tokens and the stated US dollar cost.
#[derive(Debug, Clone, Copy, Default, PartialEq, Serialize, Deserialize)]
pub struct Usage {
    /// Stated cost, zero when the provider stated none.
    #[serde(serialize_with = "go_float")]
    pub cost: f64,
    /// Token counts.
    pub tokens: Tokens,
}

/// What one turn produced.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct TurnResult {
    /// The JSON text of the answer: the structured value with a schema, or
    /// the final message encoded as a JSON string without one. It can be
    /// malformed only in a [`TurnError::InvalidOutput`].
    pub output: String,
    /// The provider's own report, keyed by model. `None` when the provider
    /// states no turn report.
    pub usage: Option<BTreeMap<String, Usage>>,
}

impl TurnResult {
    /// The answer as callers print it: the decoded string without a
    /// schema, or the JSON text with one.
    pub fn answer(&self, structured: bool) -> Result<String, serde_json::Error> {
        if structured {
            Ok(self.output.clone())
        } else {
            serde_json::from_str(&self.output)
        }
    }
}

/// Why a turn did not return a valid answer.
#[derive(Debug, Clone, PartialEq)]
pub enum TurnError {
    /// The native answer is invalid; the unchanged result is retained. Go's
    /// `ErrInvalidOutput`. The turn itself completed.
    InvalidOutput {
        /// The unchanged native result.
        result: TurnResult,
        /// Why it was rejected.
        reason: String,
    },
    /// The requested output schema is itself invalid.
    InvalidSchema(String),
    /// No authoritative outcome was obtained. This never proves that native
    /// work failed or stopped; the request remains owned and must not be
    /// replayed. Go's `DeliveryUncertain`.
    DeliveryUncertain {
        /// The native request or conversation identity.
        request_id: String,
        /// The native side acknowledged the request: delivery is certain,
        /// only its outcome or cessation is not.
        accepted: bool,
        /// The underlying cause.
        reason: String,
    },
    /// The turn failed before any request could reach the native side, or
    /// was rejected by it with a definite outcome.
    Failed(String),
}

impl TurnError {
    /// Whether this is an invalid answer from a completed turn.
    pub fn is_invalid_output(&self) -> bool {
        matches!(self, Self::InvalidOutput { .. })
    }

    /// Whether delivery is unresolved.
    pub fn is_uncertain(&self) -> bool {
        matches!(self, Self::DeliveryUncertain { .. })
    }
}

impl fmt::Display for TurnError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::InvalidOutput { reason, .. } => write!(f, "invalid agent output: {reason}"),
            Self::InvalidSchema(reason) => write!(f, "harness: invalid output schema: {reason}"),
            Self::DeliveryUncertain {
                request_id, reason, ..
            } => write!(f, "request {request_id} outcome unresolved: {reason}"),
            Self::Failed(reason) => f.write_str(reason),
        }
    }
}

impl std::error::Error for TurnError {}

/// A JSON Schema validated before dispatch and reusable for result validation.
#[derive(Debug)]
pub struct OutputSchema {
    source: String,
    validator: jsonschema::Validator,
}

impl OutputSchema {
    /// Parses and compiles one supplied schema. An empty string is invalid.
    pub fn parse(schema: &str) -> Result<Self, String> {
        Ok(Self {
            validator: compile_schema(schema)?,
            source: schema.to_owned(),
        })
    }

    pub(crate) fn source(&self) -> &str {
        &self.source
    }

    pub(crate) fn optional(schema: Option<&str>) -> Result<Option<Self>, TurnError> {
        schema
            .filter(|s| !s.is_empty())
            .map(Self::parse)
            .transpose()
            .map_err(TurnError::InvalidSchema)
    }
}

/// Checks native output without changing it, as Go's `ValidateTurnResult`
/// does. Without a schema the output must be one non-null JSON string.
/// With one, it must be a single JSON value with unique object member
/// names that the schema accepts. A defective schema is reported as
/// [`TurnError::InvalidSchema`], distinct from an invalid answer.
pub fn validate_turn_result(schema: Option<&str>, result: &TurnResult) -> Result<(), TurnError> {
    check_output_json(result)?;
    let schema = OutputSchema::optional(schema)?;
    validate_answer(schema.as_ref(), result)
}

pub(crate) fn validate_prepared_result(
    schema: Option<&OutputSchema>,
    result: &TurnResult,
) -> Result<(), TurnError> {
    check_output_json(result)?;
    validate_answer(schema, result)
}

fn check_output_json(result: &TurnResult) -> Result<(), TurnError> {
    check_unique_names(&result.output).map_err(|e| TurnError::InvalidOutput {
        result: result.clone(),
        reason: format!(
            "response must be one JSON value with unique object names and valid UTF-8: {e}"
        ),
    })
}

fn validate_answer(schema: Option<&OutputSchema>, result: &TurnResult) -> Result<(), TurnError> {
    let invalid = |reason: String| TurnError::InvalidOutput {
        result: result.clone(),
        reason,
    };
    let Some(schema) = schema else {
        if result.output.trim() == "null" {
            return Err(invalid("response must be a JSON string".to_owned()));
        }
        return serde_json::from_str::<String>(&result.output)
            .map(drop)
            .map_err(|e| invalid(format!("response must be a JSON string: {e}")));
    };
    let value: serde_json::Value =
        serde_json::from_str(&result.output).map_err(|e| invalid(e.to_string()))?;
    let errors: Vec<String> = schema
        .validator
        .iter_errors(&value)
        .map(|e| e.to_string())
        .collect();
    if errors.is_empty() {
        Ok(())
    } else {
        Err(invalid(errors.join("; ")))
    }
}

/// Compiles an output schema, reporting why it is defective.
pub fn compile_schema(schema: &str) -> Result<jsonschema::Validator, String> {
    let document: serde_json::Value = serde_json::from_str(schema).map_err(|e| e.to_string())?;
    jsonschema::validator_for(&document).map_err(|e| e.to_string())
}

/// Rejects anything but one JSON value whose objects have unique names.
fn check_unique_names(text: &str) -> Result<(), serde_json::Error> {
    let mut de = serde_json::Deserializer::from_str(text);
    UniqueNames.deserialize(&mut de)?;
    de.end()
}

#[derive(Clone, Copy)]
struct UniqueNames;

impl<'de> DeserializeSeed<'de> for UniqueNames {
    type Value = ();

    fn deserialize<D: de::Deserializer<'de>>(self, d: D) -> Result<(), D::Error> {
        d.deserialize_any(self)
    }
}

impl<'de> Visitor<'de> for UniqueNames {
    type Value = ();

    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("a JSON value")
    }

    fn visit_bool<E>(self, _: bool) -> Result<(), E> {
        Ok(())
    }
    fn visit_i64<E>(self, _: i64) -> Result<(), E> {
        Ok(())
    }
    fn visit_u64<E>(self, _: u64) -> Result<(), E> {
        Ok(())
    }
    fn visit_f64<E>(self, _: f64) -> Result<(), E> {
        Ok(())
    }
    fn visit_str<E>(self, _: &str) -> Result<(), E> {
        Ok(())
    }
    fn visit_unit<E>(self) -> Result<(), E> {
        Ok(())
    }

    fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<(), A::Error> {
        while seq.next_element_seed(self)?.is_some() {}
        Ok(())
    }

    fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<(), A::Error> {
        let mut seen = std::collections::HashSet::new();
        while let Some(name) = map.next_key::<String>()? {
            if !seen.insert(name.clone()) {
                return Err(de::Error::custom(format!(
                    "duplicate object member name {}",
                    crate::go_quote(&name)
                )));
            }
            map.next_value_seed(self)?;
        }
        Ok(())
    }
}

/// A cancellation request shared between a turn and its owner. Cancelling
/// asks the native side to interrupt; it does not prove that work stopped.
#[derive(Debug, Clone, Default)]
pub struct CancelToken(Arc<CancelState>);

#[derive(Debug, Default)]
struct CancelState {
    at: Mutex<Cancelled>,
    cv: Condvar,
    /// Keeps the parent's link to this token alive while this token lives,
    /// even after every other handle to the parent is dropped.
    _parent: Option<CancelToken>,
}

#[derive(Debug, Default)]
struct Cancelled {
    at: Option<Instant>,
    /// Tokens cancelled with this one. See [`CancelToken::child`].
    children: Vec<Weak<CancelState>>,
}

impl CancelToken {
    /// A token that has not been cancelled.
    pub fn new() -> Self {
        Self::default()
    }

    /// A token cancelled whenever this one is, which can also be cancelled
    /// alone. It starts cancelled if this one already is.
    pub(crate) fn child(&self) -> Self {
        let mut state = self.lock();
        if state.at.is_some() {
            drop(state);
            let child = Self::new();
            child.cancel();
            return child;
        }
        let child = Self(Arc::new(CancelState {
            _parent: Some(self.clone()),
            ..CancelState::default()
        }));
        state.children.retain(|c| c.strong_count() > 0);
        state.children.push(Arc::downgrade(&child.0));
        child
    }

    fn lock(&self) -> std::sync::MutexGuard<'_, Cancelled> {
        self.0.at.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Requests cancellation, and that of every child. Idempotent.
    pub fn cancel(&self) {
        let children = {
            let mut state = self.lock();
            state.at.get_or_insert_with(Instant::now);
            std::mem::take(&mut state.children)
        };
        self.0.cv.notify_all();
        for child in children.iter().filter_map(Weak::upgrade) {
            Self(child).cancel();
        }
    }

    /// Whether cancellation was requested.
    pub fn is_cancelled(&self) -> bool {
        self.cancelled_at().is_some()
    }

    pub(crate) fn cancelled_at(&self) -> Option<Instant> {
        self.lock().at
    }

    /// Serializes the native spawn with cancellation. A refused `start` is
    /// dropped after the lock is released.
    pub(crate) fn unless_cancelled<T>(&self, start: impl FnOnce() -> T) -> Option<T> {
        let state = self.lock();
        if state.at.is_some() {
            drop(state);
            return None;
        }
        Some(start())
    }

    /// Waits until cancellation or the timeout; returns whether cancelled.
    pub fn wait_timeout(&self, timeout: Duration) -> bool {
        let guard = self.lock();
        let (guard, _) = self
            .0
            .cv
            .wait_timeout_while(guard, timeout, |state| state.at.is_none())
            .unwrap_or_else(PoisonError::into_inner);
        guard.at.is_some()
    }
}

/// How long a channel observer keeps offering an event to a full queue
/// after cancellation before it gives up on a stalled reader.
pub const STALLED_READER_GRACE: Duration = Duration::from_secs(2);

/// An observer that forwards events into a bounded queue for another
/// thread to read. A slow reader applies backpressure to the native
/// stream. Once `cancel` fires, a reader that stays stalled for
/// [`STALLED_READER_GRACE`] returns an error. A disconnected receiver
/// returns an error immediately. Pass the turn's cancellation token to
/// bound the observer during cleanup of an already dispatched turn.
pub fn channel_observer(
    capacity: usize,
    cancel: CancelToken,
) -> (
    impl FnMut(&Event) -> Result<(), String> + Send,
    Receiver<Event>,
) {
    let (tx, rx): (SyncSender<Event>, Receiver<Event>) = std::sync::mpsc::sync_channel(capacity);
    let observer = move |event: &Event| {
        let mut item = event.clone();
        loop {
            match tx.try_send(item) {
                Ok(()) => return Ok(()),
                Err(TrySendError::Disconnected(_)) => {
                    return Err("event reader disconnected".to_owned());
                }
                Err(TrySendError::Full(back)) => item = back,
            }
            if let Some(at) = cancel.cancelled_at() {
                if at.elapsed() >= STALLED_READER_GRACE {
                    return Err("event reader stalled after cancellation".to_owned());
                }
                std::thread::sleep(Duration::from_millis(10));
            } else {
                cancel.wait_timeout(Duration::from_millis(10));
            }
        }
    };
    (observer, rx)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn result(output: &str) -> TurnResult {
        TurnResult {
            output: output.to_owned(),
            usage: None,
        }
    }

    #[test]
    fn validates_like_go() {
        let schema = r#"{"type":"object","properties":{"a":{"type":"integer"}},"required":["a"]}"#;
        assert!(validate_turn_result(None, &result("\"hi\"")).is_ok());
        assert!(validate_turn_result(Some(schema), &result(r#"{"a":1}"#)).is_ok());
        for (schema, output) in [
            (None, "null"),
            (None, "{}"),
            (None, "\"a\" \"b\""),
            (None, "{"),
            (Some(schema), r#"{"a":"x"}"#),
            (Some(schema), r#"{"a":1,"a":2}"#),
            (Some(schema), r#"[]"#),
            (Some(schema), r#"{"a":1} {}"#),
        ] {
            let err = validate_turn_result(schema, &result(output)).expect_err(output);
            assert!(err.is_invalid_output(), "{output}: {err}");
            assert!(err.to_string().starts_with("invalid agent output: "));
        }
        let err = validate_turn_result(Some(r#"{"type":7}"#), &result("{}")).expect_err("schema");
        assert!(matches!(err, TurnError::InvalidSchema(_)), "{err}");
    }

    #[test]
    fn encodes_usage_like_go() {
        let usage = Usage {
            cost: 0.25,
            tokens: Tokens {
                input: 6.0,
                ..Tokens::default()
            },
        };
        assert_eq!(
            serde_json::to_string(&usage).expect("encode"),
            r#"{"cost":0.25,"tokens":{"input":6,"output":0,"reasoning":0,"cache":{"read":0,"write":0}}}"#
        );
    }

    #[test]
    fn escapes_events_like_go() {
        let event = Event {
            native_ref: None,
            kind: "x<".to_owned(),
            data: RawValue::from_string(r#"{"t":"a<b>&c"}"#.to_owned()).expect("raw"),
        };
        assert_eq!(
            event.to_go_json(),
            r#"{"type":"x\u003c","data":{"t":"a\u003cb\u003e\u0026c"}}"#
        );
    }

    #[test]
    fn child_tokens_cancel_downward_only() {
        let root = CancelToken::new();
        let group = root.child();
        let nested = group.child();
        let sibling = root.child();
        nested.cancel();
        assert!(!group.is_cancelled() && !root.is_cancelled());
        group.cancel();
        assert!(nested.is_cancelled() && !root.is_cancelled() && !sibling.is_cancelled());
        // A child created after cancellation starts cancelled.
        assert!(group.child().is_cancelled());
        root.cancel();
        assert!(sibling.is_cancelled());

        // Dropping an intermediate token keeps its descendants linked.
        let root = CancelToken::new();
        let inner = root.child().child();
        root.cancel();
        assert!(inner.is_cancelled());

        // A child created while another thread cancels its parent is never missed.
        for _ in 0..200 {
            let parent = CancelToken::new();
            let canceller = parent.clone();
            let t = std::thread::spawn(move || canceller.cancel());
            let child = parent.child();
            t.join().expect("cancel thread");
            assert!(child.wait_timeout(Duration::from_secs(1)));
        }
    }

    #[test]
    fn stalled_reader_releases_after_cancel() {
        let cancel = CancelToken::new();
        let (mut observer, _rx) = channel_observer(1, cancel.clone());
        let event = Event {
            native_ref: None,
            kind: "e".to_owned(),
            data: RawValue::from_string("{}".to_owned()).expect("raw"),
        };
        observer(&event).expect("first fits");
        cancel.cancel();
        let start = Instant::now();
        assert!(observer(&event).is_err());
        assert!(start.elapsed() < STALLED_READER_GRACE + Duration::from_secs(1));
    }
}
