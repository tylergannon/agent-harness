//! Go Pi v3 history. The index owns offsets and IDs only. Message bodies are
//! decoded for validation, then read again only for the selected projection.

mod wire;
pub(super) use wire::model_messages;

use std::collections::{HashMap, HashSet};
use std::fs::{File, Metadata};
use std::io::{self, BufRead, BufReader, Read, Seek, SeekFrom, Write};
use std::os::unix::fs::MetadataExt;
use std::path::Path;

use pi_ai::{Message, ThinkingLevel};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

use crate::durable;
use wire::{Entry, Kind, decode};

// The on-disk budget is independent of the active provider context. Old
// branches and opaque extension records are validated one line at a time.
pub(super) const MAX_HISTORY: usize = 64 * 1024 * 1024;
pub(super) const MAX_LINE: usize = 2 * 1024 * 1024;
pub(super) const MAX_ROWS: usize = 32_768;
pub(super) const MAX_CONTEXT: usize = 4 * 1024 * 1024;

#[derive(Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct Header {
    #[serde(rename = "type")]
    kind: String,
    version: u32,
    id: String,
    timestamp: String,
    cwd: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    parent_session: Option<String>,
}

impl Header {
    pub(super) fn write(
        file: &mut File,
        id: &str,
        cwd: &Path,
        parent: Option<&Path>,
    ) -> io::Result<()> {
        serde_json::to_writer(
            &mut *file,
            &Self {
                kind: "session".into(),
                version: 3,
                id: id.into(),
                timestamp: durable::now(),
                cwd: cwd.to_string_lossy().into_owned(),
                parent_session: parent.map(|path| path.to_string_lossy().into_owned()),
            },
        )?;
        file.write_all(b"\n")
    }
}

#[derive(Debug)]
struct Offset {
    start: u64,
    len: usize,
    id: String,
    parent: Option<String>,
    tag: Tag,
}

#[derive(Debug)]
pub(super) struct History {
    file: File,
    metadata: Metadata,
    branch: Vec<Offset>,
    ids: HashSet<String>,
    pub(super) bytes: usize,
    pub(super) rows: usize,
    pub(super) newline: bool,
}

#[derive(Debug)]
pub(super) enum ReadError {
    Io(io::Error),
    Invalid(&'static str),
    Unsupported(&'static str),
}

impl From<io::Error> for ReadError {
    fn from(value: io::Error) -> Self {
        Self::Io(value)
    }
}

impl std::fmt::Display for ReadError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Io(error) => write!(f, "pi: history I/O: {error}"),
            Self::Invalid(reason) | Self::Unsupported(reason) => write!(f, "pi: history: {reason}"),
        }
    }
}

#[derive(Debug)]
enum Tag {
    System,
    Compaction(String),
    Edit(String),
    Thinking(ThinkingLevel),
    Message,
    Metadata,
}

impl History {
    pub(super) fn read(mut file: File, id: &str, cwd: &Path) -> Result<Self, ReadError> {
        let before = file.metadata()?;
        if before.len() > MAX_HISTORY as u64 {
            return Err(ReadError::Invalid("file exceeds 64 MiB"));
        }
        file.seek(SeekFrom::Start(0))?;
        let mut reader = BufReader::new(file);
        let mut bytes = 0;
        let mut rows = 0;
        let mut newline = true;
        let mut seen_header = false;
        let mut entries = Vec::new();
        let mut index = HashMap::new();
        let mut raw = Vec::new();
        loop {
            raw.clear();
            let len = reader
                .by_ref()
                .take((MAX_LINE + 1) as u64)
                .read_until(b'\n', &mut raw)?;
            if len == 0 {
                break;
            }
            let start = bytes as u64;
            bytes += len;
            rows += 1;
            if len > MAX_LINE || bytes > MAX_HISTORY || rows > MAX_ROWS {
                return Err(ReadError::Invalid("line, file, or record limit exceeded"));
            }
            newline = raw.ends_with(b"\n");
            if raw.trim_ascii().is_empty() {
                continue;
            }
            if !seen_header {
                #[derive(Deserialize)]
                struct Format {
                    format: Option<String>,
                }
                if serde_json::from_slice::<Format>(&raw).is_ok_and(|header| {
                    header.format.as_deref() == Some("agent-harness/pi-rust-fresh/v1")
                }) {
                    return Err(ReadError::Unsupported(
                        "retired Rust fresh-preview history cannot be continued",
                    ));
                }
                let header: Header = serde_json::from_slice(&raw)
                    .map_err(|_| ReadError::Invalid("missing or malformed session header"))?;
                if header.kind != "session" || header.id != id || Path::new(&header.cwd) != cwd {
                    return Err(ReadError::Invalid(
                        "header conflicts with native identity or workspace",
                    ));
                }
                if header.version != 3 {
                    return Err(ReadError::Unsupported(
                        "only Go Pi history version 3 is supported",
                    ));
                }
                validate_time(&header.timestamp)?;
                seen_header = true;
                continue;
            }
            let Some(entry) = decode(&raw)? else { continue };
            let tag = match entry.kind {
                Kind::Message { message } if matches!(*message, Message::System(_)) => Tag::System,
                Kind::Compaction {
                    first_kept_entry_id,
                    ..
                } => Tag::Compaction(first_kept_entry_id),
                Kind::ContextEdit { target_id, .. } => Tag::Edit(target_id),
                Kind::ThinkingLevelChange { thinking_level } => Tag::Thinking(thinking_level),
                Kind::Message { .. } | Kind::CustomMessage { .. } | Kind::BranchSummary { .. } => {
                    Tag::Message
                }
                _ => Tag::Metadata,
            };
            index
                .entry(entry.id.clone())
                .and_modify(|slot| *slot = None)
                .or_insert(Some(entries.len()));
            entries.push(Some(Offset {
                start,
                len,
                id: entry.id,
                parent: entry.parent_id,
                tag,
            }));
        }
        if !seen_header {
            return Err(ReadError::Invalid("checkpoint has no retained header"));
        }
        let file = reader.into_inner();
        if bytes as u64 != before.len() || !unchanged(&before, &file.metadata()?) {
            return Err(ReadError::Invalid("file changed while indexing"));
        }
        let mut branch = Vec::new();
        let mut next = entries
            .last()
            .and_then(Option::as_ref)
            .map(|row| row.id.clone());
        while let Some(id) = next {
            let Some(Some(position)) = index.get(&id) else {
                return Err(ReadError::Invalid(
                    "active branch has a missing or ambiguous entry ID",
                ));
            };
            let row = entries[*position]
                .take()
                .ok_or(ReadError::Invalid("cycle in active branch"))?;
            next = row.parent.clone();
            branch.push(row);
        }
        branch.reverse();
        let mut ancestors = HashSet::new();
        for row in &branch {
            match &row.tag {
                Tag::Compaction(target) | Tag::Edit(target)
                    if !ancestors.contains(target.as_str()) =>
                {
                    return Err(ReadError::Invalid(
                        "active compaction or context edit refers outside its prefix",
                    ));
                }
                _ => {}
            }
            ancestors.insert(row.id.as_str());
        }
        Ok(Self {
            file,
            metadata: before,
            branch,
            ids: index.into_keys().collect(),
            bytes,
            rows,
            newline,
        })
    }

    pub(super) fn empty(file: File) -> io::Result<Self> {
        let metadata = file.metadata()?;
        let bytes = metadata.len() as usize;
        Ok(Self {
            file,
            metadata,
            branch: Vec::new(),
            ids: HashSet::new(),
            bytes,
            rows: 1,
            newline: true,
        })
    }

    pub(super) fn leaf(&self) -> Option<String> {
        self.branch.last().map(|row| row.id.clone())
    }

    pub(super) fn writer(&self, path: &Path) -> io::Result<File> {
        let file = super::checkpoint::open_regular(path, true)?;
        if !unchanged(&self.metadata, &file.metadata()?) {
            return Err(io::Error::other("Pi history changed before append"));
        }
        Ok(file)
    }

    pub(super) fn can_append(&self, bytes: usize) -> bool {
        self.rows < MAX_ROWS && bytes <= MAX_HISTORY.saturating_sub(self.bytes)
    }

    pub(super) fn new_entry_id(&self) -> io::Result<String> {
        new_entry_id(&self.ids)
    }

    pub(super) fn into_ids(self) -> HashSet<String> {
        self.ids
    }

    fn selected(&self) -> (Vec<usize>, Option<usize>) {
        let Some(cut) = self
            .branch
            .iter()
            .rposition(|row| matches!(row.tag, Tag::Compaction(_)))
        else {
            return ((0..self.branch.len()).collect(), None);
        };
        let Tag::Compaction(kept) = &self.branch[cut].tag else {
            unreachable!()
        };
        let first = self.branch[..cut]
            .iter()
            .position(|row| &row.id == kept)
            .unwrap_or(cut);
        let selected = std::iter::once(cut)
            .chain((first..cut).filter(|&i| !matches!(self.branch[i].tag, Tag::System)))
            .chain(cut + 1..self.branch.len())
            .collect();
        (selected, Some(cut))
    }

    fn read_row(&self, index: usize, raw: &mut Vec<u8>) -> io::Result<()> {
        let row = &self.branch[index];
        read_at(&self.file, row.start, row.len, raw)
    }

    fn entry(&self, index: usize, raw: &mut Vec<u8>) -> Result<Entry, ReadError> {
        self.read_row(index, raw)?;
        let parsed = decode(raw)?.ok_or(ReadError::Invalid("indexed entry changed"))?;
        if parsed.id != self.branch[index].id || parsed.parent_id != self.branch[index].parent {
            return Err(ReadError::Invalid("indexed entry changed"));
        }
        Ok(parsed)
    }

    pub(super) fn project(&self) -> Result<Projection, ReadError> {
        self.verify()?;
        let (selected, cut) = self.selected();
        let edits: HashMap<_, _> = selected
            .iter()
            .filter_map(|&i| match &self.branch[i].tag {
                Tag::Edit(target) => Some((target.as_str(), i)),
                _ => None,
            })
            .collect();
        let bytes: usize = selected
            .iter()
            .filter_map(|&i| {
                let row = &self.branch[i];
                match row.tag {
                    Tag::Metadata | Tag::Thinking(_) => None,
                    _ => Some(row.len),
                }
            })
            .sum();
        if bytes > MAX_CONTEXT {
            return Err(ReadError::Invalid("active context exceeds 4 MiB"));
        }
        let mut raw = Vec::new();
        let mut entries = Vec::with_capacity(selected.len());
        for i in selected {
            let row = &self.branch[i];
            let (mut messages, previous_summary) = match row.tag {
                Tag::Metadata | Tag::Thinking(_) | Tag::Edit(_) => (Vec::new(), None),
                _ => {
                    let entry = self.entry(i, &mut raw)?;
                    let previous_summary = match &entry.kind {
                        Kind::Compaction { summary, .. } if Some(i) == cut => Some(summary.clone()),
                        _ => None,
                    };
                    (entry.messages(Some(i) == cut), previous_summary)
                }
            };
            if let Some(&edit) = edits.get(row.id.as_str())
                && let Kind::ContextEdit { replacement, .. } = self.entry(edit, &mut raw)?.kind
            {
                wire::apply_edit(&mut messages, replacement);
            }
            entries.push(Projected {
                id: row.id.clone(),
                branch_index: i,
                messages,
                previous_summary,
            });
        }
        let thinking = self.branch.iter().rev().find_map(|row| match row.tag {
            Tag::Thinking(level) => Some(level),
            _ => None,
        });
        let usage_boundary = self
            .branch
            .iter()
            .rposition(|row| matches!(row.tag, Tag::Edit(_) | Tag::Compaction(_)));
        self.verify()?;
        Ok(Projection {
            entries,
            thinking,
            compaction: cut,
            usage_boundary,
        })
    }

    pub(super) fn copy_prefix(
        &self,
        projection: &Projection,
        to: &mut File,
    ) -> Result<(), ReadError> {
        self.verify()?;
        let end = projection.complete_prefix();
        let mut raw = Vec::new();
        for i in 0..end {
            // A selected branch already has the correct parent links. Copy the
            // record bytes verbatim, including opaque extension payloads.
            self.read_row(i, &mut raw)?;
            to.write_all(&raw)?;
            if !raw.ends_with(b"\n") {
                to.write_all(b"\n")?;
            }
        }
        self.verify()
    }

    fn verify(&self) -> Result<(), ReadError> {
        if !unchanged(&self.metadata, &self.file.metadata()?) {
            return Err(ReadError::Invalid("indexed history changed"));
        }
        Ok(())
    }
}

pub(super) fn unchanged(before: &Metadata, after: &Metadata) -> bool {
    before.dev() == after.dev()
        && before.ino() == after.ino()
        && before.len() == after.len()
        && before.mtime() == after.mtime()
        && before.mtime_nsec() == after.mtime_nsec()
        && before.ctime() == after.ctime()
        && before.ctime_nsec() == after.ctime_nsec()
        && after.nlink() == 1
}

fn read_at(file: &File, start: u64, len: usize, raw: &mut Vec<u8>) -> io::Result<()> {
    use std::os::unix::fs::FileExt;
    raw.resize(len, 0);
    file.read_exact_at(raw, start)
}

fn validate_time(stamp: &str) -> Result<jiff::Timestamp, ReadError> {
    let invalid = || ReadError::Invalid("invalid entry timestamp");
    if stamp.len() > 64 || stamp.as_bytes().get(10) != Some(&b'T') {
        return Err(invalid());
    }
    let suffix = stamp.get(19..).ok_or_else(invalid)?;
    let timestamp = if suffix
        .bytes()
        .all(|byte| byte.is_ascii_digit() || byte == b'.')
    {
        // Older imported records can omit the UTC suffix.
        stamp
            .parse::<jiff::civil::DateTime>()
            .and_then(|time| jiff::tz::Offset::UTC.to_timestamp(time))
    } else {
        stamp.parse::<jiff::Timestamp>()
    }
    .map_err(|_| invalid())?;
    if timestamp < jiff::Timestamp::UNIX_EPOCH {
        return Err(invalid());
    }
    Ok(timestamp)
}

pub(super) fn new_entry_id(used: &HashSet<String>) -> io::Result<String> {
    loop {
        let id = durable::new_id("")?[..8].to_owned();
        if !used.contains(&id) {
            return Ok(id);
        }
    }
}

pub(super) fn entry_value(mut fields: Value, id: &str, parent: Option<&str>) -> Value {
    fields["id"] = json!(id);
    fields["parentId"] = json!(parent);
    fields["timestamp"] = json!(durable::now());
    fields
}

#[derive(Debug)]
pub(super) struct Projection {
    pub(super) entries: Vec<Projected>,
    pub(super) thinking: Option<ThinkingLevel>,
    compaction: Option<usize>,
    usage_boundary: Option<usize>,
}

#[derive(Debug)]
pub(super) struct Projected {
    pub(super) id: String,
    pub(super) branch_index: usize,
    pub(super) messages: Vec<Message>,
    pub(super) previous_summary: Option<String>,
}

impl Projection {
    pub(super) fn messages(&self) -> impl DoubleEndedIterator<Item = &Message> {
        self.entries.iter().flat_map(|entry| &entry.messages)
    }

    pub(super) fn compaction_branch_index(&self) -> Option<usize> {
        self.compaction
    }

    pub(super) fn usage_boundary(&self) -> usize {
        self.usage_boundary.map_or(0, |index| index + 1)
    }

    fn complete_prefix(&self) -> usize {
        let last = self
            .entries
            .iter()
            .map(|entry| entry.branch_index + 1)
            .max()
            .unwrap_or(0);
        let mut results = HashSet::new();
        for (index, entry) in self.entries.iter().enumerate().rev() {
            for message in entry.messages.iter().rev() {
                match message {
                    Message::ToolResult(result) => {
                        results.insert(result.tool_call_id.as_str());
                    }
                    Message::Assistant(assistant)
                        if matches!(
                            assistant.stop_reason,
                            pi_ai::StopReason::Stop | pi_ai::StopReason::Length
                        ) && assistant.error_message.is_none()
                            && assistant.tool_calls().next().is_none()
                            && assistant
                                .content
                                .iter()
                                .filter_map(pi_ai::ContentBlock::as_text)
                                .any(|text| !text.trim().is_empty()) =>
                    {
                        // A later settled response closes the logical turn. An
                        // older orphan repaired on the wire is history now.
                        return last;
                    }
                    Message::Assistant(assistant) if assistant.tool_calls().next().is_some() => {
                        if assistant
                            .tool_calls()
                            .all(|call| results.contains(call.id.as_str()))
                        {
                            return last;
                        }
                        return self.entries[index].branch_index;
                    }
                    _ => {}
                }
            }
        }
        last
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const STAMP: &str = "2026-12-10T04:27:36.775Z";
    const ID: &str = "01a25e34-edc7-757a-b7e7-3fda91cd1e27";

    fn read(rows: &str) -> Result<(), ReadError> {
        let mut file = tempfile::NamedTempFile::new().expect("history fixture");
        Header::write(file.as_file_mut(), ID, Path::new("/work"), None).expect("session header");
        file.write_all(rows.replace("STAMP", STAMP).as_bytes())
            .expect("fixture rows");
        History::read(file.reopen().expect("read history"), ID, Path::new("/work"))?
            .project()
            .map(|_| ())
    }

    #[test]
    fn validates_stored_utc_timestamps() {
        for stamp in [
            "1970-01-01T00:00:03.125456789Z",
            "1970-01-01T00:00:03.125456789+00:00",
            "1970-01-01T00:00:03.125456789",
        ] {
            let time = validate_time(stamp).expect("accepted history timestamp");
            assert_eq!(time.as_nanosecond(), 3_125_456_789);
            assert_eq!(time.as_millisecond(), 3_125);
        }
        for stamp in [
            "2025-02-29T12:00:00Z",
            "2026-12-10T99:00:00Z",
            "2026-12-10T03:00:00junk",
            "2026-12-10",
        ] {
            assert!(validate_time(stamp).is_err(), "{stamp}");
        }
    }

    #[test]
    fn rejects_torn_or_inconsistent_go_entries() {
        let cases = [
            r#"{"type":"cut""#,
            r#"{"type":"message","id":"a","parentId":null,"timestamp":"STAMP","message":{"role":"user","content":5,"timestamp":0}}"#,
            r#"{"type":"label","id":"a","parentId":"missing","timestamp":"STAMP","targetId":"a","label":"q"}"#,
            r#"{"type":"session_info","id":"a","parentId":"a","timestamp":"STAMP"}"#,
            concat!(
                r#"{"type":"session_info","id":"a","parentId":null,"timestamp":"STAMP"}"#,
                "\n",
                r#"{"type":"session_info","id":"a","parentId":null,"timestamp":"STAMP"}"#
            ),
            r#"{"type":"compaction","id":"a","parentId":null,"timestamp":"STAMP","summary":"summary","firstKeptEntryId":"lost","tokensBefore":3}"#,
        ];
        for rows in cases {
            assert!(matches!(read(rows), Err(ReadError::Invalid(_))), "{rows}");
        }
    }

    #[test]
    fn projects_edits_and_compaction_and_preserves_raw_complete_prefix() {
        let mut file = tempfile::NamedTempFile::new().expect("history fixture");
        Header::write(file.as_file_mut(), ID, Path::new("/work"), None).expect("header");
        let opaque = r#"{"type":"custom","id":"b","parentId":"a","timestamp":"2026-12-10T04:27:36.775Z","customType":"witness","data":{ "z": 1, "a": "\u0078" }}"#;
        let body = [
            r#"{"type":"message","id":"a","parentId":null,"timestamp":"STAMP","message":{"role":"user","content":"early only","timestamp":1}}"#,
            opaque,
            r#"{"type":"message","id":"c","parentId":"b","timestamp":"STAMP","message":{"role":"user","content":[{"type":"text","text":"old value"}],"timestamp":3}}"#,
            r#"{"type":"context_edit","id":"d","parentId":"c","timestamp":"STAMP","targetId":"c","replacement":{"content":[{"type":"text","text":"updated value"}]}}"#,
            r#"{"type":"compaction","id":"e","parentId":"d","timestamp":"STAMP","summary":"the summary","firstKeptEntryId":"c","tokensBefore":42,"systemMessage":{"role":"system","timestamp":0,"content":"base","sections":{"z":"first","a":"second"}}}"#,
            r#"{"type":"future_extension","id":"unknown","parentId":"e","opaque": { "n": 1e+10 }}"#,
        ].join("\n").replace("STAMP", STAMP);
        file.write_all(body.as_bytes())
            .expect("v3 JSONL with no final newline");
        let history = History::read(file.reopen().expect("open fixture"), ID, Path::new("/work"))
            .expect("read");
        assert_eq!(history.leaf().as_deref(), Some("e"));
        assert!(!history.newline);
        let messages: Vec<_> = history
            .project()
            .expect("projection")
            .messages()
            .cloned()
            .collect();
        let request = model_messages(&messages);
        let Message::System(system) = &request[0] else {
            panic!("compaction system snapshot")
        };
        assert_eq!(
            pi_ai::transcript::system_message_text(system),
            "base\n\nfirst\n\nsecond"
        );
        let request = serde_json::to_string(&request).expect("provider roles");
        assert!(request.contains("<summary>") && request.contains("the summary"));
        assert!(
            request.contains("updated value")
                && !request.contains("old value")
                && !request.contains("early only")
        );
        let mut child = tempfile::tempfile().expect("child");
        history
            .copy_prefix(&history.project().expect("projection"), &mut child)
            .expect("copy complete prefix");
        child.rewind().expect("rewind");
        let mut copied = String::new();
        child.read_to_string(&mut copied).expect("raw fork rows");
        assert!(copied.contains(opaque), "opaque source bytes changed");
        assert!(
            copied.contains("\"id\":\"e\""),
            "compaction missing from a fork at the cut"
        );
        assert!(!copied.contains("future_extension"));
        assert!(
            std::fs::read_to_string(file.path())
                .expect("original")
                .ends_with(&body)
        );
    }
}
