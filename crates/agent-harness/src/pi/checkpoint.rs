//! The Go adapter checkpoint owns the router and the v3 transcript location.

use std::fs::{self, File, OpenOptions};
use std::io::{self, Read, Write};
use std::os::unix::fs::{MetadataExt, OpenOptionsExt};
use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};

use super::history::{Header, History, ReadError};
use crate::durable;
use crate::router::Router;
use crate::session::{SessionError, SessionErrorKind, SessionRecord};

const MAX_CHECKPOINT: u64 = 64 * 1024;

#[derive(Clone, Debug, Default, PartialEq, Eq)]
enum ToolList {
    #[default]
    Absent,
    Null,
    Names(Vec<String>),
}

impl ToolList {
    fn absent(&self) -> bool {
        matches!(self, Self::Absent)
    }
}

impl Serialize for ToolList {
    fn serialize<S: serde::Serializer>(&self, s: S) -> Result<S::Ok, S::Error> {
        match self {
            Self::Absent | Self::Null => s.serialize_none(),
            Self::Names(names) => names.serialize(s),
        }
    }
}

impl<'de> Deserialize<'de> for ToolList {
    fn deserialize<D: serde::Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        Ok(Option::<Vec<String>>::deserialize(d)?.map_or(Self::Null, Self::Names))
    }
}

#[derive(Debug, Serialize, Deserialize)]
#[serde(rename_all = "PascalCase")]
pub(crate) struct Checkpoint {
    #[serde(rename = "ID")]
    pub(super) id: String,
    #[serde(rename = "NativeID")]
    pub(super) native_id: String,
    model: String,
    workdir: PathBuf,
    pub(super) root: PathBuf,
    pub(super) history: PathBuf,
    has_history: bool,
    #[serde(default)]
    retain_history: bool,
    #[serde(default)]
    common_policy: bool,
    #[serde(default, skip_serializing_if = "ToolList::absent")]
    tools: ToolList,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    router: Option<Router>,
}

#[derive(Debug)]
pub(crate) struct Retained {
    pub(crate) checkpoint: Checkpoint,
    pub(super) history: History,
}

impl Retained {
    pub(crate) fn load(dir: &Path, record: &SessionRecord) -> Result<Self, SessionError> {
        let checkpoint = Checkpoint::read(dir, record)?
            .ok_or_else(|| SessionError::new(SessionErrorKind::Invalid, "missing Pi checkpoint"))?;
        let file = open_regular(&checkpoint.history, false).map_err(|error| {
            if error.kind() == io::ErrorKind::NotFound {
                let detail = if checkpoint.has_history {
                    "Pi checkpoint claims retained history, but its file is missing"
                } else {
                    "Pi checkpoint has no retained conversation"
                };
                SessionError::new(SessionErrorKind::Invalid, detail)
            } else {
                SessionError::io(error)
            }
        })?;
        let history = History::read(file, &checkpoint.native_id, &checkpoint.workdir)
            .map_err(history_error)?;
        history.project().map_err(history_error)?;
        Ok(Self {
            checkpoint,
            history,
        })
    }

    pub(crate) fn fork(&self, dir: &Path, adapter: &super::Pi) -> Result<Self, SessionError> {
        let projection = self.history.project().map_err(history_error)?;
        let checkpoint = Checkpoint::allocate(
            dir,
            &self.checkpoint.model,
            &self.checkpoint.workdir,
            self.checkpoint.common_policy,
            self.checkpoint.tools.clone(),
            self.checkpoint.router.clone(),
        )
        .map_err(SessionError::io)?;
        let mut file = checkpoint
            .create_file(Some(&self.checkpoint.history))
            .map_err(SessionError::io)?;
        self.history
            .copy_prefix(&projection, &mut file)
            .map_err(history_error)?;
        super::compaction::copy_agent_settings(&self.checkpoint.root, &checkpoint.root)
            .map_err(SessionError::io)?;
        let mut history = History::read(
            file.try_clone().map_err(SessionError::io)?,
            &checkpoint.native_id,
            &checkpoint.workdir,
        )
        .map_err(history_error)?;
        if !checkpoint.common_policy {
            let parent = adapter.legacy_declarations(&projection);
            let prefix = history.project().map_err(history_error)?;
            let child = pi_agent::transcript::declared_tools(prefix.messages());
            if append_legacy_snapshot(&history, &mut file, &child, &parent)? {
                history = History::read(
                    file.try_clone().map_err(SessionError::io)?,
                    &checkpoint.native_id,
                    &checkpoint.workdir,
                )
                .map_err(history_error)?;
            }
        }
        history.project().map_err(history_error)?;
        checkpoint
            .finish_create(dir, &file)
            .map_err(SessionError::io)?;
        let child = Self {
            checkpoint,
            history,
        };
        child.checkpoint.validate_policy(adapter)?;
        Ok(child)
    }
}

fn append_legacy_snapshot(
    history: &History,
    file: &mut File,
    prefix: &[pi_ai::Tool],
    parent: &[pi_ai::Tool],
) -> Result<bool, SessionError> {
    let (added, removed) = pi_ai::transcript::tool_state_changes(prefix, parent);
    if added.is_empty() && removed.is_empty() {
        return Ok(false);
    }
    let snapshot = pi_ai::Message::System(pi_ai::SystemMessage {
        content: pi_ai::UserContent::Text(String::new()),
        sections: None,
        tools_added: (!added.is_empty()).then_some(added),
        tools_removed: (!removed.is_empty()).then_some(removed),
        timestamp: pi_ai::types::now_ms(),
    });
    let mut fields = serde_json::json!({"type":"message","message":snapshot});
    fields = super::history::entry_value(
        fields,
        &history.new_entry_id().map_err(SessionError::io)?,
        history.leaf().as_deref(),
    );
    let raw = serde_json::to_vec(&fields).map_err(SessionError::io)?;
    if raw.len() >= super::history::MAX_LINE || !history.can_append(raw.len() + 1) {
        return Err(SessionError::new(
            SessionErrorKind::Invalid,
            "Pi fork tool snapshot exceeds history capacity",
        ));
    }
    file.write_all(&raw)
        .and_then(|()| file.write_all(b"\n"))
        .map_err(SessionError::io)?;
    Ok(true)
}

fn history_error(error: ReadError) -> SessionError {
    let kind = match error {
        ReadError::Io(_) => SessionErrorKind::Io,
        ReadError::Invalid(_) => SessionErrorKind::Invalid,
        ReadError::Unsupported(_) => SessionErrorKind::Unsupported,
    };
    SessionError::new(kind, error.to_string())
}

fn conflict(message: impl Into<String>) -> SessionError {
    SessionError::new(SessionErrorKind::Conflict, message)
}

impl Checkpoint {
    pub(crate) fn read(dir: &Path, record: &SessionRecord) -> Result<Option<Self>, SessionError> {
        let mut file = match open_regular(&dir.join("native.json"), false) {
            Ok(file) => file,
            Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(None),
            Err(error) => return Err(SessionError::io(error)),
        };
        let mut raw = Vec::new();
        Read::by_ref(&mut file)
            .take(MAX_CHECKPOINT + 1)
            .read_to_end(&mut raw)
            .map_err(SessionError::io)?;
        if raw.len() as u64 > MAX_CHECKPOINT {
            return Err(conflict("Pi checkpoint exceeds 64 KiB"));
        }
        let mut checkpoint: Self =
            serde_json::from_slice(&raw).map_err(|_| conflict("invalid Pi native checkpoint"))?;
        if !crate::process::is_native_id(&checkpoint.native_id)
            || checkpoint.id.len() != 32
            || !checkpoint.id.bytes().all(|byte| byte.is_ascii_hexdigit())
            || checkpoint.model != record.model
            || checkpoint.workdir != Path::new(&record.workdir)
            || !checkpoint.workdir.is_absolute()
        {
            return Err(conflict(
                "Pi checkpoint conflicts with the saved identity, model or workspace",
            ));
        }
        checkpoint.bind_paths(dir).map_err(conflict)?;
        checkpoint.validate_paths().map_err(conflict)?;
        Ok(Some(checkpoint))
    }

    fn bind_paths(&mut self, dir: &Path) -> Result<(), String> {
        let owned = dir.canonicalize().map_err(|e| e.to_string())?;
        let parent = self.root.parent().filter(|_| self.root.is_absolute());
        let root_name = self
            .root
            .file_name()
            .and_then(|name| name.to_str())
            .unwrap_or_default();
        if !parent.is_some_and(|parent| parent.canonicalize().is_ok_and(|path| path == owned))
            || self
                .root
                .components()
                .any(|part| matches!(part, std::path::Component::ParentDir))
            || !(root_name.starts_with("gimbal-pi-") || root_name == "pi")
        {
            return Err("Pi checkpoint root is outside its owned session".into());
        }
        let preview = root_name == "pi";
        let history_dir = if preview {
            self.root.clone()
        } else {
            self.root.join("sessions")
        };
        let history_name = self
            .history
            .file_name()
            .and_then(|name| name.to_str())
            .unwrap_or_default();
        let expected = format!("_{}.jsonl", self.native_id);
        if self.history.parent() != Some(history_dir.as_path())
            || !(history_name.ends_with(&expected)
                || (preview && history_name == "rust-fresh-history.jsonl"))
        {
            return Err(
                "Pi checkpoint history is outside its owned native directory or has the wrong ID"
                    .into(),
            );
        }
        // Go may spell the system temp directory through an OS-level alias
        // (/var on macOS). Use the verified owner directory for all later I/O.
        self.root = owned.join(root_name);
        self.history = if preview {
            self.root.clone()
        } else {
            self.root.join("sessions")
        }
        .join(history_name);
        Ok(())
    }

    fn validate_paths(&self) -> Result<(), String> {
        let history_dir = self
            .history
            .parent()
            .ok_or("missing Pi history directory")?;
        for path in [self.root.as_path(), history_dir] {
            match fs::symlink_metadata(path) {
                Ok(meta) if meta.is_dir() => {}
                Err(error) if error.kind() == io::ErrorKind::NotFound => {}
                _ => return Err("Pi checkpoint directory is not an owned directory".into()),
            }
        }
        match fs::symlink_metadata(&self.history) {
            Ok(meta) if meta.is_file() && meta.nlink() == 1 => {}
            Err(error) if error.kind() == io::ErrorKind::NotFound => {}
            _ => return Err("Pi history must be a regular, independently owned file".into()),
        }
        Ok(())
    }

    pub(crate) fn router(&self) -> Router {
        self.router.clone().unwrap_or_else(Router::diffusion)
    }

    /// The tools a common-policy session retained.
    pub(super) fn loadout(&self) -> Vec<&'static str> {
        match &self.tools {
            ToolList::Names(names) => super::tools::known_names(names.iter().map(String::as_str)),
            ToolList::Absent | ToolList::Null => Vec::new(),
        }
    }

    pub(super) fn save_loadout(&mut self, dir: &Path, names: &[&str]) -> io::Result<()> {
        if self.common_policy {
            self.tools = ToolList::Names(names.iter().map(|name| (*name).to_owned()).collect());
            durable::write(&dir.join("native.json"), self)?;
        }
        Ok(())
    }

    pub(crate) fn validate_policy(&self, adapter: &super::Pi) -> Result<(), SessionError> {
        if self.common_policy != adapter.common_policy {
            return Err(conflict(
                "Pi checkpoint conflicts with the saved permission policy",
            ));
        }
        if !self.common_policy && !self.tools.absent() {
            let expected = ToolList::from_adapter(adapter);
            if self.tools != expected {
                return Err(conflict(
                    "Pi checkpoint conflicts with the saved legacy tools",
                ));
            }
        }
        Ok(())
    }

    pub(super) fn create(
        dir: &Path,
        model: &str,
        workdir: &Path,
        adapter: &super::Pi,
    ) -> io::Result<Retained> {
        let tools = ToolList::from_adapter(adapter);
        let checkpoint = Self::allocate(
            dir,
            model,
            workdir,
            adapter.common_policy,
            tools,
            Some(adapter.router.clone()),
        )?;
        let file = checkpoint.create_file(None)?;
        checkpoint.finish_create(dir, &file)?;
        let history = History::empty(file)?;
        Ok(Retained {
            checkpoint,
            history,
        })
    }

    fn allocate(
        dir: &Path,
        model: &str,
        workdir: &Path,
        common_policy: bool,
        tools: ToolList,
        router: Option<Router>,
    ) -> io::Result<Self> {
        let dir = dir.canonicalize()?;
        let id = durable::new_id("")?;
        let native_id = crate::process::new_native_id()?;
        let root = dir.join(format!("gimbal-pi-{id}"));
        let stamp = durable::now().replace([':', '.'], "-");
        let history = root
            .join("sessions")
            .join(format!("{stamp}_{native_id}.jsonl"));
        Ok(Self {
            id,
            native_id,
            model: model.into(),
            workdir: workdir.into(),
            root,
            history,
            has_history: true,
            retain_history: true,
            common_policy,
            tools,
            router,
        })
    }

    fn create_file(&self, parent: Option<&Path>) -> io::Result<File> {
        durable::create_private_dir(&self.root)?;
        durable::create_private_dir(&self.root.join("agent"))?;
        durable::create_private_dir(&self.root.join("sessions"))?;
        let mut file = OpenOptions::new()
            .read(true)
            .append(true)
            .create_new(true)
            .mode(0o600)
            .open(&self.history)?;
        Header::write(&mut file, &self.native_id, &self.workdir, parent)?;
        Ok(file)
    }

    fn finish_create(&self, dir: &Path, file: &File) -> io::Result<()> {
        file.sync_all()?;
        durable::sync_dir(&self.root.join("sessions"))?;
        durable::sync_dir(&self.root)?;
        durable::write(&dir.join("native.json"), self)
    }

    pub(crate) fn close(self, dir: &Path) -> Result<(), SessionError> {
        self.validate_paths().map_err(conflict)?;
        if !self.retain_history {
            match fs::remove_dir_all(&self.root) {
                Ok(()) => durable::sync_dir(dir).map_err(SessionError::io)?,
                Err(error) if error.kind() == io::ErrorKind::NotFound => {}
                Err(error) => return Err(SessionError::io(error)),
            }
        }
        Ok(())
    }
}

impl ToolList {
    fn from_adapter(adapter: &super::Pi) -> Self {
        match adapter.legacy.as_str() {
            "default" => Self::Null,
            "none" => Self::Names(Vec::new()),
            "" => Self::Names(
                adapter
                    .names
                    .iter()
                    .map(|name| (*name).to_owned())
                    .collect(),
            ),
            legacy => Self::Names(legacy.split(',').map(str::to_owned).collect()),
        }
    }
}

pub(super) fn open_regular(path: &Path, append: bool) -> io::Result<File> {
    let file = OpenOptions::new()
        .read(true)
        .append(append)
        .custom_flags(nix::libc::O_NOFOLLOW | nix::libc::O_NONBLOCK)
        .open(path)?;
    let meta = file.metadata()?;
    if !meta.is_file() || meta.nlink() != 1 {
        return Err(io::Error::other(
            "Pi state requires an independently owned regular file",
        ));
    }
    Ok(file)
}
