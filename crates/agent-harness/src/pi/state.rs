use std::collections::{HashSet, VecDeque};
use std::fs::{File, Metadata};
use std::io::{self, Write};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, PoisonError, mpsc};

use pi_agent::AgentToolResult;
use pi_ai::{Message, UserContent, UserMessage};
use serde_json::{Value, json};

use super::history::{self, History, MAX_HISTORY, MAX_LINE, MAX_ROWS};
use super::transport::Credential;
use crate::durable;

pub(super) const MAX_PROMPT_BYTES: usize = 256 * 1024;
const MAX_STEERING: usize = 16;
const MAX_STEER_BYTES: usize = 64 * 1024;

#[derive(Clone, Debug, Default)]
pub(crate) struct Steering(Arc<Mutex<Queue>>);

#[derive(Debug, Default)]
struct Queue {
    active: bool,
    messages: VecDeque<Steer>,
}

#[derive(Debug)]
struct Steer {
    text: String,
    consumed: mpsc::SyncSender<()>,
}

impl Steering {
    pub(crate) fn steer(&self, text: &str) -> Result<bool, String> {
        let (consumed, receipt) = mpsc::sync_channel(1);
        {
            let mut queue = self.0.lock().unwrap_or_else(PoisonError::into_inner);
            if !queue.active {
                return Ok(false);
            }
            if text.len() > MAX_STEER_BYTES || queue.messages.len() >= MAX_STEERING {
                return Err("pi: steering queue or message limit exceeded".into());
            }
            queue.messages.push_back(Steer {
                text: text.to_owned(),
                consumed,
            });
        }
        Ok(receipt.recv().is_ok())
    }

    pub(super) fn open(&self) -> SealSteering {
        self.0.lock().unwrap_or_else(PoisonError::into_inner).active = true;
        SealSteering(self.clone())
    }

    pub(super) fn take(&self) -> Vec<Message> {
        let mut queue = self.0.lock().unwrap_or_else(PoisonError::into_inner);
        let Some(Steer { text, consumed }) = queue.messages.pop_front() else {
            return Vec::new();
        };
        let _ = consumed.send(());
        vec![user_message(text)]
    }

    pub(super) fn seal(&self) {
        let mut queue = self.0.lock().unwrap_or_else(PoisonError::into_inner);
        queue.active = false;
        queue.messages.clear();
    }
}

pub(super) struct SealSteering(Steering);

impl Drop for SealSteering {
    fn drop(&mut self) {
        self.0.seal();
    }
}

pub(super) fn user_message(text: String) -> Message {
    Message::User(UserMessage {
        content: UserContent::Blocks(vec![pi_ai::ContentBlock::text(text)]),
        timestamp: pi_ai::types::now_ms(),
    })
}

pub(super) struct Journal {
    state: Mutex<JournalFile>,
    uncertain: AtomicBool,
    confirmed_effect: AtomicBool,
    credential: Credential,
}

struct JournalFile {
    file: File,
    metadata: Metadata,
    path: PathBuf,
    bytes: usize,
    rows: usize,
    newline: bool,
    leaf: Option<String>,
    ids: HashSet<String>,
}

impl Journal {
    pub(super) fn new(path: &Path, history: History, credential: Credential) -> io::Result<Self> {
        let file = history.writer(path)?;
        Ok(Self {
            state: Mutex::new(JournalFile {
                metadata: file.metadata()?,
                file,
                path: path.into(),
                bytes: history.bytes,
                rows: history.rows,
                newline: history.newline,
                leaf: history.leaf(),
                ids: history.into_ids(),
            }),
            uncertain: AtomicBool::new(false),
            confirmed_effect: AtomicBool::new(false),
            credential,
        })
    }

    pub(super) fn uncertain(&self) -> bool {
        self.uncertain.load(Ordering::Acquire)
    }

    /// Whether a mutating operation reached execution and recorded a durable receipt.
    pub(super) fn has_confirmed_effect(&self) -> bool {
        self.confirmed_effect.load(Ordering::Acquire)
    }

    pub(super) fn append(&self, entry: Value) -> Result<(), String> {
        self.write(entry, true)
    }

    fn receipt(&self, entry: Value) -> Result<(), String> {
        self.write(entry, false)
    }

    fn write(&self, mut entry: Value, chained: bool) -> Result<(), String> {
        self.credential.redact_json(&mut entry);
        let mut state = self.state.lock().unwrap_or_else(PoisonError::into_inner);
        if self.uncertain() {
            return Err("pi: native history or a tool effect is unresolved".into());
        }
        let result = state.write(entry, chained);
        if result.is_err() {
            self.uncertain.store(true, Ordering::Release);
        }
        result.map_err(|error| format!("pi: write transcript: {error}"))
    }

    pub(super) fn verify(&self) -> io::Result<()> {
        self.state
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .verify()
    }

    pub(super) fn begin_mutation(
        self: &Arc<Self>,
        id: &str,
        name: &str,
        args: &Value,
    ) -> Result<Mutation, String> {
        let entry_id = durable::new_id("effect-").map_err(|e| e.to_string())?;
        self.receipt(json!({"type":"mutation_started","id":entry_id,"callID":id,"tool":name,"arguments":args}))?;
        Ok(Mutation {
            journal: self.clone(),
            id: entry_id,
            effect: Effect::NotStarted,
        })
    }
}

impl JournalFile {
    fn verify(&self) -> io::Result<()> {
        let named = std::fs::symlink_metadata(&self.path)?;
        if !named.is_file()
            || !history::unchanged(&self.metadata, &named)
            || named.len() != self.bytes as u64
        {
            return Err(io::Error::other("owned history changed during turn"));
        }
        Ok(())
    }

    fn write(&mut self, mut entry: Value, chained: bool) -> io::Result<()> {
        self.verify()?;
        let id = if chained {
            let id = history::new_entry_id(&self.ids)?;
            entry = history::entry_value(entry, &id, self.leaf.as_deref());
            Some(id)
        } else {
            // Go ignores extension records it does not recognize. Receipts
            // never change the active Go branch or purport to be tool results.
            None
        };
        let limit = MAX_LINE.min(MAX_HISTORY.saturating_sub(self.bytes));
        if self.rows >= MAX_ROWS || limit <= 2 {
            return Err(io::Error::other("Pi history capacity exhausted"));
        }
        let mut bytes = Limited {
            buffer: Vec::new(),
            limit: limit - 1,
        };
        if !self.newline {
            bytes.write_all(b"\n")?;
        }
        serde_json::to_writer(&mut bytes, &entry).map_err(io::Error::other)?;
        bytes.buffer.push(b'\n');
        self.file.write_all(&bytes.buffer)?;
        self.file.sync_data()?;
        self.metadata = self.file.metadata()?;
        self.bytes += bytes.buffer.len();
        self.rows += 1;
        self.newline = true;
        if let Some(id) = id {
            self.ids.insert(id.clone());
            self.leaf = Some(id);
        }
        self.verify()
    }
}

struct Limited {
    buffer: Vec<u8>,
    limit: usize,
}

impl Write for Limited {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        if buf.len() > self.limit - self.buffer.len() {
            return Err(io::Error::other(
                "Pi history record or file capacity exhausted",
            ));
        }
        self.buffer.extend_from_slice(buf);
        Ok(buf.len())
    }

    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

pub(super) struct Mutation {
    journal: Arc<Journal>,
    id: String,
    effect: Effect,
}

#[derive(PartialEq, Eq)]
enum Effect {
    NotStarted,
    Unconfirmed,
    Confirmed,
}

impl Mutation {
    pub(super) fn enter_effect(&mut self) {
        self.effect = Effect::Unconfirmed;
    }

    pub(super) fn confirm_effect(&mut self) {
        self.effect = Effect::Confirmed;
    }

    pub(super) fn finish(self, result: &AgentToolResult) -> Result<(), String> {
        let confirmed = self.effect != Effect::Unconfirmed;
        self.journal.receipt(
            json!({"type":"mutation_finished","id":self.id,"confirmed":confirmed,"result":result}),
        )?;
        if self.effect == Effect::Confirmed {
            self.journal.confirmed_effect.store(true, Ordering::Release);
        }
        Ok(())
    }
}

impl Drop for Mutation {
    fn drop(&mut self) {
        if self.effect == Effect::Unconfirmed {
            self.journal.uncertain.store(true, Ordering::Release);
        }
    }
}
