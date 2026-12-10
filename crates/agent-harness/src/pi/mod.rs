//! Headless Pi turns with Go v3 history inside the shared session Store.

mod checkpoint;
mod compaction;
mod events;
mod history;
mod state;
mod tools;
mod transport;

use std::fs::File;
use std::path::Path;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, PoisonError, mpsc};
use std::time::{Duration, Instant};

use pi_agent::{
    AgentContext, AgentEvent, AgentLoopConfig, EventSink, ToolExecutionMode, run_agent_loop,
};
use pi_ai::{Message, StopReason, ThinkingLevel};
use serde_json::json;
use tokio_util::sync::CancellationToken;

pub(crate) use checkpoint::{Checkpoint, Retained};
use events::{Projection, schema_prompt};
pub(crate) use state::Steering;
use state::{Journal, MAX_PROMPT_BYTES, Mutation, user_message};
use transport::Authority;

use crate::policy::{Access, ToolFilter, TurnPolicy};
use crate::router::Router;
use crate::turn::{CancelToken, Event, OutputSchema, TurnError, TurnResult};

const POLL: Duration = Duration::from_millis(10);
const MAX_TURN_TIME: Duration = Duration::from_secs(300);

/// Resolves the static tool menu for `workdir` and `policy` for `--explain`.
pub(crate) fn preview_tools(workdir: &Path, policy: &TurnPolicy) -> Result<Vec<String>, String> {
    let settings = compaction::Settings::load_workspace(workdir)
        .map_err(|e| format!("pi: load settings: {e}"))?;
    let names = tools::resolve(policy.access, &policy.tools, settings.default_tools())?;
    Ok(names.into_iter().map(str::to_owned).collect())
}

#[derive(Debug)]
pub(crate) struct Pi {
    router: Router,
    access: Access,
    filter: ToolFilter,
    effort: Option<ThinkingLevel>,
}

impl Pi {
    pub(crate) fn new(router: Router, policy: &TurnPolicy, effort: &str) -> Result<Self, String> {
        router.validate().map_err(|e| format!("pi: router {e}"))?;
        if policy.access == Access::Workspace {
            return Err(
                "route pi does not support --access workspace: embedded Pi shell runs with host authority and cannot confine writes to --workdir"
                    .into(),
            );
        }
        let effort = if effort.is_empty() {
            None
        } else {
            let level = match effort {
                "low" => ThinkingLevel::Low,
                "medium" => ThinkingLevel::Medium,
                "high" => ThinkingLevel::High,
                _ => {
                    return Err(format!(
                        "unsupported effort {} (choose low, medium or high)",
                        crate::go_quote(effort)
                    ));
                }
            };
            if !router.is_diffusion() {
                return Err("pi: custom router models do not support --effort".to_owned());
            }
            Some(level)
        };
        policy.validate("tools")?;
        Ok(Self {
            router,
            access: policy.access,
            filter: policy.tools.clone(),
            effort,
        })
    }

    pub(crate) fn run(
        &self,
        turn: Turn<'_>,
        retained: Option<Retained>,
        observe: &mut dyn FnMut(&Event) -> Result<(), String>,
    ) -> Result<TurnResult, TurnError> {
        if turn.model.trim().is_empty() || turn.model.len() > 1024 {
            return Err(TurnError::Failed(
                "pi: model is required and must be at most 1024 bytes".into(),
            ));
        }
        let prompt = schema_prompt(turn.prompt, turn.schema)?;
        if prompt.len() > MAX_PROMPT_BYTES {
            return Err(TurnError::Failed(
                "pi: prompt including schema exceeds 256 KiB".into(),
            ));
        }
        let fresh = retained.is_none();
        let retained = match retained {
            Some(saved) => saved,
            None => {
                let preview = compaction::Settings::load_workspace(turn.cwd)
                    .map_err(|e| TurnError::Failed(format!("pi: load settings: {e}")))?;
                let initial_names =
                    tools::resolve(self.access, &self.filter, preview.default_tools())
                        .map_err(TurnError::Failed)?;
                Checkpoint::create(turn.dir, turn.model, turn.cwd, self, &initial_names)
                    .map_err(|e| TurnError::Failed(format!("pi: create native history: {e}")))?
            }
        };
        let settings = compaction::Settings::load(turn.cwd, &retained.checkpoint.root)
            .map_err(|e| TurnError::Failed(format!("pi: load settings: {e}")))?;
        let context = retained
            .history
            .project()
            .map_err(|e| TurnError::Failed(e.to_string()))?;
        let prompt_bytes = serde_json::to_string(&prompt)
            .map_err(|e| TurnError::Failed(e.to_string()))?
            .len();
        if !retained.history.can_append(prompt_bytes + 256) {
            return Err(TurnError::Failed(
                "pi: history has no capacity for the next prompt".into(),
            ));
        }
        let names = self.effective_tools(&settings).map_err(TurnError::Failed)?;
        let lease = turn
            .lease
            .try_clone()
            .map_err(|e| TurnError::Failed(e.to_string()))?;
        let (publish, events) = mpsc::sync_channel(1);
        let stop = CancelToken::new();
        let dispatched = AtomicBool::new(false);
        std::thread::scope(|scope| {
            let worker = scope.spawn(|| {
                self.drive(
                    &turn,
                    Admission {
                        retained,
                        fresh,
                        prompt,
                        context,
                        settings,
                        names,
                        lease,
                    },
                    Delivery {
                        publish,
                        stop: &stop,
                        dispatched: &dispatched,
                    },
                )
            });
            let mut failed = None;
            for event in events {
                if let Err(error) = observe(&event) {
                    failed = Some(error);
                    stop.cancel();
                    break;
                }
            }
            let result = worker
                .join()
                .unwrap_or_else(|_| Err(uncertain(turn.id, "Pi runtime thread failed")));
            if let Some(mut error) = failed {
                if let Some(secret) =
                    std::env::var_os(&self.router.api_key_env).filter(|value| !value.is_empty())
                {
                    error = error.replace(&*secret.to_string_lossy(), "[redacted]");
                }
                if dispatched.load(Ordering::Acquire) {
                    return Err(uncertain(turn.id, format!("event observer: {error}")));
                }
                return Err(TurnError::Failed(error));
            }
            result
        })
    }

    fn effective_tools(
        &self,
        settings: &compaction::Settings,
    ) -> Result<Vec<&'static str>, String> {
        tools::resolve(self.access, &self.filter, settings.default_tools())
    }

    fn drive(
        &self,
        turn: &Turn<'_>,
        admission: Admission,
        delivery: Delivery<'_>,
    ) -> Result<TurnResult, TurnError> {
        let Admission {
            retained,
            fresh,
            mut prompt,
            context,
            settings,
            names,
            lease,
        } = admission;
        let Retained {
            mut checkpoint,
            history,
        } = retained;
        let runtime = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .map_err(|e| TurnError::Failed(e.to_string()))?;
        let cancel = CancellationToken::new();
        let tool_cancel = CancelToken::new();
        let deadline = turn
            .deadline
            .unwrap_or_else(|| Instant::now() + MAX_TURN_TIME);
        let halt = Halt {
            cancel,
            tools: tool_cancel,
            steering: turn.steering.clone(),
        };
        let journal = runtime.block_on(async {
            let drive = async {
                let authority = Authority::resolve(&self.router, turn.model, &halt.cancel)
                    .await
                    .map_err(TurnError::Failed)?;
                if let Some(requested) = self.effort {
                    let supported = transport::reasoning(&authority.model).is_some()
                        && pi_ai::simple_options::supported_thinking_levels(&authority.model)
                            .contains(&requested);
                    if !supported {
                        return Err(TurnError::Failed(format!(
                            "pi: model {} does not support --effort {}",
                            crate::go_quote(turn.model),
                            requested.as_str()
                        )));
                    }
                }
                authority.credential.redact(&mut prompt);
                let journal = Arc::new(
                    Journal::new(&checkpoint.history, history, authority.credential.clone())
                        .map_err(|e| TurnError::Failed(format!("pi: open durable journal: {e}")))?,
                );
                let tools = Arc::new(tools::Tools {
                    names,
                    cwd: turn.cwd.to_owned(),
                    runtime_dir: checkpoint.root.clone(),
                    credential_env: self.router.api_key_env.clone(),
                    credential: authority.credential.clone(),
                    cancel: halt.tools.clone(),
                    journal: journal.clone(),
                    lease,
                    slots: Arc::new(tokio::sync::Semaphore::new(4)),
                    session_env: [
                        ("PI_SESSION_ID", checkpoint.native_id.clone()),
                        (
                            "PI_SESSION_FILE",
                            checkpoint.history.to_string_lossy().into_owned(),
                        ),
                        ("PI_PROVIDER", authority.model.provider.clone()),
                        ("PI_MODEL", authority.model.id.clone()),
                    ],
                });
                let running = Running {
                    turn,
                    checkpoint: &checkpoint,
                    authority,
                    tools,
                    delivery: &delivery,
                    halt: &halt,
                    settings: &settings,
                    effort: self.effort,
                };
                let result = running.execute(context, prompt, fresh).await;
                let result = if matches!(result, Ok(_) | Err(TurnError::InvalidOutput { .. }))
                    || (matches!(result, Err(TurnError::Failed(_)))
                        && turn.continuation.settled_prefix.load(Ordering::Acquire))
                {
                    let names = running.tools.names.clone();
                    drop(running);
                    checkpoint
                        .save_loadout(turn.dir, &names)
                        .map_err(|error| {
                            uncertain(turn.id, format!("save native Pi checkpoint: {error}"))
                        })
                        .and(result)
                } else {
                    result
                };
                Ok::<_, TurnError>((journal, result))
            };
            tokio::pin!(drive);
            let signal = async {
                while !(delivery.stop.is_cancelled()
                    || turn.cancel.is_cancelled()
                    || Instant::now() >= deadline)
                {
                    tokio::time::sleep(POLL).await;
                }
                halt.stop();
            };
            tokio::select! {
                biased;
                () = signal => drive.await,
                completed = &mut drive => completed,
            }
        });
        // Dropping the runtime also joins spill-over blocking tool work from
        // Pi's abort grace before a Store outcome can release the lease.
        drop(runtime);
        let (journal, result) = journal?;
        if journal.uncertain() {
            return Err(uncertain(
                turn.id,
                result.err().map_or_else(
                    || "native effects or transcript could not be confirmed".into(),
                    |e| e.to_string(),
                ),
            ));
        }
        result
    }
}

struct Admission {
    retained: Retained,
    fresh: bool,
    prompt: String,
    context: history::Projection,
    settings: compaction::Settings,
    names: Vec<&'static str>,
    lease: File,
}

struct Delivery<'a> {
    publish: mpsc::SyncSender<Event>,
    stop: &'a CancelToken,
    dispatched: &'a AtomicBool,
}

#[derive(Clone)]
struct Halt {
    cancel: CancellationToken,
    tools: CancelToken,
    steering: Steering,
}

impl Halt {
    fn stop(&self) {
        self.tools.cancel();
        self.cancel.cancel();
        self.steering.seal();
    }
}

pub(crate) struct Turn<'a> {
    pub(crate) id: &'a str,
    pub(crate) dir: &'a Path,
    pub(crate) cwd: &'a Path,
    pub(crate) model: &'a str,
    pub(crate) prompt: &'a str,
    pub(crate) schema: Option<&'a OutputSchema>,
    pub(crate) cancel: &'a CancelToken,
    pub(crate) deadline: Option<Instant>,
    pub(crate) lease: &'a File,
    pub(crate) steering: &'a Steering,
    pub(crate) continuation: &'a Continuation,
}

/// What a finished Pi turn established about manual continuation.
pub(crate) struct Continuation {
    /// The settled history can carry another assignment.
    pub(crate) available: AtomicBool,
    /// A definite failure followed at least one confirmed mutating effect
    /// whose tool batch settled durably on the active branch.
    pub(crate) settled_prefix: AtomicBool,
}

impl Continuation {
    pub(crate) const fn new() -> Self {
        Self {
            available: AtomicBool::new(true),
            settled_prefix: AtomicBool::new(false),
        }
    }
}

/// Reports whether every tool call on the active branch has its result.
fn batches_settled(projection: &history::Projection) -> bool {
    let mut pending = std::collections::HashSet::new();
    for message in projection.messages() {
        match message {
            Message::Assistant(assistant) => {
                if !pending.is_empty()
                    || !assistant
                        .tool_calls()
                        .all(|call| pending.insert(call.id.as_str()))
                {
                    return false;
                }
            }
            Message::ToolResult(result) => {
                let Some(_) = pending.take(result.tool_call_id.as_str()) else {
                    return false;
                };
            }
            _ => {}
        }
    }
    pending.is_empty()
}

struct Running<'a> {
    turn: &'a Turn<'a>,
    checkpoint: &'a Checkpoint,
    authority: Authority,
    tools: Arc<tools::Tools>,
    delivery: &'a Delivery<'a>,
    halt: &'a Halt,
    settings: &'a compaction::Settings,
    effort: Option<ThinkingLevel>,
}

impl Running<'_> {
    fn load_projection(&self) -> Result<history::Projection, TurnError> {
        self.tools
            .journal
            .verify()
            .map_err(|error| uncertain(self.turn.id, error.to_string()))?;
        let file = checkpoint::open_regular(&self.checkpoint.history, false)
            .map_err(|error| uncertain(self.turn.id, error.to_string()))?;
        history::History::read(file, &self.checkpoint.native_id, self.turn.cwd)
            .and_then(|history| history.project())
            .map_err(|error| uncertain(self.turn.id, error.to_string()))
    }

    async fn execute(
        &self,
        mut history: history::Projection,
        prompt: String,
        fresh: bool,
    ) -> Result<TurnResult, TurnError> {
        let compact = compaction::Compact {
            authority: &self.authority,
            journal: &self.tools.journal,
            settings: self.settings,
            effort: self.effort,
            native_id: &self.checkpoint.native_id,
            cancel: &self.halt.cancel,
        };
        if compact.apply(&history, false).await.unwrap_or(false) {
            history = self.load_projection()?;
        }
        if self.tools.journal.uncertain() {
            return Err(uncertain(
                self.turn.id,
                "automatic compaction could not be committed",
            ));
        }

        let (mut result, recover) = self.attempt(history, Some(prompt)).await;
        if recover
            && !self.halt.cancel.is_cancelled()
            && !self.tools.journal.uncertain()
            && self.settings.compaction(&self.authority.model.id).is_some()
        {
            let failed = self.load_projection()?;
            let id = failed
                .entries
                .last()
                .ok_or_else(|| uncertain(self.turn.id, "missing failed Pi entry"))?
                .id
                .clone();
            self.tools
                .journal
                .append(json!({"type":"context_edit","targetId":id,"replacement":null}))
                .map_err(|error| uncertain(self.turn.id, error))?;
            drop(failed);
            let projected = self.load_projection()?;
            if compact.apply(&projected, true).await.unwrap_or(false) {
                drop(projected);
                (result, _) = self.attempt(self.load_projection()?, None).await;
            }
        }
        if !self.halt.cancel.is_cancelled()
            && !self.tools.journal.uncertain()
            && (result.is_ok() || result.as_ref().is_err_and(TurnError::is_invalid_output))
        {
            // Projection limits affect the next assignment. The current result
            // and its native transcript have already settled.
            let available = match self.load_projection() {
                Ok(settled) if !recover => {
                    if compact.apply(&settled, false).await.unwrap_or(false) {
                        drop(settled);
                        self.load_projection().is_ok()
                    } else {
                        true
                    }
                }
                Ok(_) => true,
                Err(_) => false,
            };
            self.turn
                .continuation
                .available
                .store(available, Ordering::Release);
        }
        if fresh
            && !self.halt.cancel.is_cancelled()
            && matches!(result, Err(TurnError::Failed(_)))
            && !self.tools.journal.uncertain()
            && self.tools.journal.has_confirmed_effect()
        {
            if !batches_settled(&self.load_projection()?) {
                return Err(uncertain(self.turn.id, "Pi tool batch did not settle"));
            }
            // Manual resume may continue from the durable settled prefix. The
            // failed assignment itself is still reported, not retried.
            self.turn
                .continuation
                .settled_prefix
                .store(true, Ordering::Release);
        }
        self.tools
            .journal
            .verify()
            .map_err(|error| uncertain(self.turn.id, error.to_string()))?;
        result
    }

    async fn attempt(
        &self,
        history: history::Projection,
        prompt: Option<String>,
    ) -> (Result<TurnResult, TurnError>, bool) {
        let reached = AtomicUsize::new(0);
        let overflow = AtomicBool::new(false);
        let result = self.run_loop(history, prompt, &reached, &overflow).await;
        (
            result,
            reached.load(Ordering::Acquire) == 1 && overflow.load(Ordering::Acquire),
        )
    }

    async fn run_loop(
        &self,
        history: history::Projection,
        prompt: Option<String>,
        reached: &AtomicUsize,
        overflow: &AtomicBool,
    ) -> Result<TurnResult, TurnError> {
        let Self {
            turn,
            checkpoint,
            authority,
            tools,
            delivery,
            halt,
            settings,
            effort,
        } = self;
        let reasoning = effort.unwrap_or_else(|| settings.thinking(&authority.model, &history));
        let mut context = AgentContext {
            messages: history
                .entries
                .into_iter()
                .flat_map(|entry| entry.messages)
                .collect(),
            tools: tools.load(),
            ..Default::default()
        };
        let mut prompts: Vec<_> = prompt.into_iter().map(user_message).collect();
        let initial_context = context.messages.is_empty();
        if initial_context {
            let mut system_prompt = tools::system_prompt(&tools.names, turn.cwd);
            authority.credential.redact(&mut system_prompt);
            if let Some(system) =
                pi_ai::transcript::create_initial_system_message(Some(&system_prompt), &[])
            {
                prompts.insert(0, Message::System(system));
            }
        }
        let _steering = turn.steering.open();
        if halt.cancel.is_cancelled() {
            return Err(TurnError::Failed("pi: turn cancelled".into()));
        }
        let mut config = AgentLoopConfig::new(authority.model.clone());
        let request_count = Arc::new(AtomicUsize::new(0));
        config.stream_fn = Some(Arc::new({
            let count = request_count.clone();
            move |model, context, options| {
                count.fetch_add(1, Ordering::Release);
                transport::stream(model, context, options)
            }
        }));
        config.convert_to_llm = Some(Arc::new(history::model_messages));
        config.reasoning = transport::reasoning(&config.model).map(|_| reasoning);
        config.stream_options = authority.options.clone();
        config.tool_execution = ToolExecutionMode::Parallel;
        config.session_id = Some(checkpoint.native_id.clone());
        config.get_steering_messages = Some(Arc::new({
            let steering = turn.steering.clone();
            let cancel = halt.cancel.clone();
            let secret = authority.credential.clone();
            move || {
                let mut next = if cancel.is_cancelled() {
                    Vec::new()
                } else {
                    steering.take()
                };
                if let Some(pi_ai::Message::User(pi_ai::UserMessage {
                    content: pi_ai::UserContent::Blocks(blocks),
                    ..
                })) = next.first_mut()
                    && let Some(pi_ai::ContentBlock::Text { text, .. }) = blocks.first_mut()
                {
                    secret.redact(text);
                }
                Box::pin(async move { next })
            }
        }));
        let projection = Arc::new(Mutex::new(Some(Projection::new(
            &checkpoint.id,
            config.model.id.clone(),
            authority.credential.clone(),
        ))));
        let internal_failure = Arc::new(Mutex::new(None));
        let sink: EventSink = Arc::new({
            let publish = delivery.publish.clone();
            let projection = projection.clone();
            let failure = internal_failure.clone();
            let halt = Halt::clone(halt);
            let journal = tools.journal.clone();
            let model = config.model.id.clone();
            let provider = config.model.provider.clone();
            let initial_settings =
                Mutex::new(initial_context.then_some((provider, model, reasoning)));
            move |event| {
                if let AgentEvent::AgentEnd { .. } = &event {
                    halt.steering.seal();
                }
                let events = (|| {
                    if let AgentEvent::MessageEnd { message } = &event {
                        journal.append(json!({"type":"message","message":message}))?;
                        if matches!(message, Message::System(_))
                            && let Some((provider, model, reasoning)) = initial_settings
                                .lock()
                                .unwrap_or_else(PoisonError::into_inner)
                                .take()
                        {
                            journal.append(
                                json!({"type":"model_change","provider":provider,"modelId":model}),
                            )?;
                            journal.append(
                                json!({"type":"thinking_level_change","thinkingLevel":reasoning}),
                            )?;
                        }
                    }
                    let mut slot = projection.lock().unwrap_or_else(PoisonError::into_inner);
                    slot.as_mut().map_or(Ok(Vec::new()), |p| p.project(event))
                })();
                let (publish, halt, failure) = (publish.clone(), halt.clone(), failure.clone());
                Box::pin(async move {
                    match events {
                        Ok(events) => {
                            for event in events {
                                if !send_event(&publish, event, &halt).await {
                                    break;
                                }
                            }
                        }
                        Err(error) => {
                            failure
                                .lock()
                                .unwrap_or_else(PoisonError::into_inner)
                                .get_or_insert(error);
                            halt.stop();
                        }
                    }
                    None
                })
            }
        });
        delivery.dispatched.store(true, Ordering::Release);
        let new = run_agent_loop(prompts, &mut context, &config, sink, halt.cancel.clone()).await;
        reached.store(request_count.load(Ordering::Acquire), Ordering::Release);
        if let Some(Message::Assistant(assistant)) = new.last() {
            overflow.store(
                assistant.stop_reason == StopReason::Error
                    && pi_ai::is_context_overflow(assistant, None)
                    && new
                        .iter()
                        .all(|message| !matches!(message, Message::ToolResult(_)))
                    && assistant.tool_calls().next().is_none(),
                Ordering::Release,
            );
        }
        drop(new);
        // Release committed context before validating the terminal answer.
        drop(context);
        if let Some(reason) = internal_failure
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .take()
        {
            return Err(uncertain(turn.id, reason));
        }
        if halt.cancel.is_cancelled() {
            return Err(TurnError::Failed("pi: turn cancelled".into()));
        }
        let projection = projection
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .take();
        projection
            .ok_or_else(|| uncertain(turn.id, "missing Pi settlement"))?
            .result(turn.schema)
    }
}

async fn send_event(publish: &mpsc::SyncSender<Event>, mut event: Event, halt: &Halt) -> bool {
    loop {
        if halt.cancel.is_cancelled() {
            return false;
        }
        match publish.try_send(event) {
            Ok(()) => return true,
            Err(mpsc::TrySendError::Disconnected(_)) => {
                halt.stop();
                return false;
            }
            Err(mpsc::TrySendError::Full(pending)) => event = pending,
        }
        tokio::select! {
            () = halt.cancel.cancelled() => return false,
            () = tokio::time::sleep(POLL) => {}
        }
    }
}

fn uncertain(request_id: &str, reason: impl Into<String>) -> TurnError {
    TurnError::DeliveryUncertain {
        request_id: request_id.to_owned(),
        accepted: true,
        reason: reason.into(),
    }
}
