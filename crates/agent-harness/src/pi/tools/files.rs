use std::fs::{self, File, OpenOptions};
use std::io::{Read, Seek, Write};
use std::os::unix::fs::OpenOptionsExt;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use base64::Engine;
use globset::{GlobBuilder, GlobMatcher};
use pi_agent::AgentToolResult;
use pi_ai::ContentBlock;
use serde_json::{Map, Value, json};

use super::{BYTES, LINES, Tools, number, string};
use crate::pi::Mutation;

const MAX_FILE: usize = 2 * 1024 * 1024;
const MAX_SCAN_BYTES: usize = 32 * 1024 * 1024;
const MAX_ENTRIES: usize = 20_000;

pub(super) fn run(
    state: &Tools,
    name: &str,
    args: &Value,
    mutation: Option<&mut Mutation>,
) -> Result<AgentToolResult, String> {
    let display = string(args, "path");
    let path = resolve(&state.cwd, display);
    match name {
        "read" => read(state, &path, display, args),
        "write" | "edit" => change(state, name, &path, display, args, mutation),
        "ls" => list(state, &path, args),
        "find" | "grep" => search(state, name, &path, args),
        _ => Err(format!("Tool {name} not found")),
    }
}

pub(super) fn resolve(cwd: &Path, path: &str) -> PathBuf {
    let path = path.strip_prefix('@').unwrap_or(path);
    let home_relative = if path == "~" {
        Some("")
    } else {
        path.strip_prefix("~/")
    };
    let resolved = match home_relative {
        Some(rest) => cwd
            .join(std::env::var_os("HOME").unwrap_or_default())
            .join(rest.trim_start_matches('/')),
        None => cwd.join(path),
    };
    crate::gotext::clean_path(&resolved)
}

fn open_regular(path: &Path) -> Result<File, String> {
    let explain = |error: std::io::Error| {
        let (op, reason) = match error.kind() {
            std::io::ErrorKind::NotFound => ("open", "no such file or directory".into()),
            std::io::ErrorKind::PermissionDenied => ("open", "permission denied".into()),
            _ => ("open", error.to_string()),
        };
        format!("{op} {}: {reason}", path.display())
    };
    let file = OpenOptions::new()
        .read(true)
        .custom_flags(nix::fcntl::OFlag::O_NONBLOCK.bits())
        .open(path)
        .map_err(explain)?;
    let meta = file.metadata().map_err(explain)?;
    if !meta.is_file() {
        let reason = if meta.is_dir() {
            "is a directory"
        } else {
            "not a regular file"
        };
        return Err(format!("read {}: {reason}", path.display()));
    }
    Ok(file)
}

fn read_bytes(path: &Path) -> Result<Vec<u8>, String> {
    let mut data = Vec::new();
    open_regular(path)?
        .take(MAX_FILE as u64 + 1)
        .read_to_end(&mut data)
        .map_err(|e| e.to_string())?;
    if data.len() > MAX_FILE {
        return Err(format!(
            "{} exceeds the 2 MiB file input limit",
            path.display()
        ));
    }
    Ok(data)
}

/// Go's `FormatSize`, which rounds like JavaScript's `toFixed(1)`.
pub(super) fn size(n: usize) -> String {
    let fixed = |value: f64| format!("{:.1}", (value * 10.0 + 0.5).floor() / 10.0);
    if n < 1024 {
        format!("{n}B")
    } else if n < 1024 * 1024 {
        format!("{}KB", fixed(n as f64 / 1024.0))
    } else {
        format!("{}MB", fixed(n as f64 / (1024.0 * 1024.0)))
    }
}

pub(super) struct Truncation<'a> {
    pub(super) content: &'a str,
    pub(super) by: &'static str,
    pub(super) total_lines: usize,
    pub(super) total_bytes: usize,
    pub(super) output_lines: usize,
    pub(super) max_lines: usize,
    pub(super) last_partial: bool,
    pub(super) first_exceeds: bool,
}

impl Truncation<'_> {
    pub(super) fn value(&self) -> Value {
        json!({"content":self.content,"truncated":true,"truncatedBy":self.by,"totalLines":self.total_lines,
            "totalBytes":self.total_bytes,"outputLines":self.output_lines,"outputBytes":self.content.len(),
            "lastLinePartial":self.last_partial,"firstLineExceedsLimit":self.first_exceeds,
            "maxLines":self.max_lines,"maxBytes":BYTES})
    }
}

fn head(text: &str, max_lines: usize) -> Option<Truncation<'_>> {
    let lines = if text.is_empty() {
        0
    } else {
        text.split_terminator('\n').count()
    };
    if text.len() <= BYTES && lines <= max_lines {
        return None;
    }
    let (mut bytes, mut count) = (0, 0);
    let mut by = "lines";
    for line in text.split_terminator('\n').take(max_lines) {
        let next = bytes + line.len() + usize::from(count != 0);
        if next > BYTES {
            by = "bytes";
            break;
        }
        bytes = next;
        count += 1;
    }
    Some(Truncation {
        content: &text[..bytes],
        by,
        total_lines: lines,
        total_bytes: text.len(),
        output_lines: count,
        max_lines,
        last_partial: false,
        first_exceeds: count == 0,
    })
}

fn read(
    state: &Tools,
    path: &Path,
    display: &str,
    args: &Value,
) -> Result<AgentToolResult, String> {
    let mut file = open_regular(path)?;
    let mut magic = Vec::with_capacity(64);
    (&mut file)
        .take(64)
        .read_to_end(&mut magic)
        .map_err(|e| e.to_string())?;
    if let Some(mime) = image_mime(&magic) {
        const ATTACHMENT_BYTES: usize = 256 * 1024;
        let mut data = magic;
        file.take((ATTACHMENT_BYTES - data.len() + 1) as u64)
            .read_to_end(&mut data)
            .map_err(|error| error.to_string())?;
        if data.len() > ATTACHMENT_BYTES {
            return Err("Image exceeds the 256 KiB attachment limit".into());
        }
        let encoded = base64::engine::general_purpose::STANDARD.encode(data);
        let mut result = AgentToolResult::text(format!("Read image file [{mime}]"));
        result.content.push(ContentBlock::Image {
            data: encoded,
            mime_type: mime.into(),
        });
        return Ok(result);
    }
    let offset = number(args, "offset").unwrap_or(1).max(1);
    let start = (offset - 1) as usize;
    let limit = number(args, "limit");
    // Go slices with JavaScript semantics: a negative end counts back from the
    // line total, which needs a counting pass before the window is known.
    let requested_end = limit.map(|count| (offset - 1).saturating_add(count));
    let end = match requested_end {
        Some(end) if end < 0 => {
            let total = scan(state, &mut file, usize::MAX, usize::MAX)?.total as i64;
            total.saturating_add(end).max(0) as usize
        }
        Some(end) => end as usize,
        None => usize::MAX,
    };
    file.rewind().map_err(|e| e.to_string())?;
    let window = scan(state, &mut file, start, end.max(start))?;
    let total = window.total;
    if start >= total {
        return Err(format!(
            "Offset {offset} is beyond end of file ({total} lines total)"
        ));
    }
    let raw_end = requested_end.map_or(total as i64, |end| end.min(total as i64));
    let selected = String::from_utf8_lossy(&window.kept);
    let Some(tr) = window.truncation(&selected) else {
        return Ok(if raw_end < total as i64 {
            AgentToolResult::text(format!(
                "{selected}\n\n[{} more lines in file. Use offset={} to continue.]",
                (total as i64).saturating_sub(raw_end),
                raw_end + 1
            ))
        } else {
            AgentToolResult::text(selected)
        });
    };
    let output = if tr.first_exceeds {
        format!(
            "[Line {offset} is {}, exceeds 50.0KB limit. Use bash: sed -n '{offset}p' {display} | head -c {BYTES}]",
            size(window.first_len)
        )
    } else {
        let end = start + tr.output_lines;
        let limit = if tr.by == "bytes" {
            " (50.0KB limit)"
        } else {
            ""
        };
        format!(
            "{}\n\n[Showing lines {offset}-{end} of {total}{limit}. Use offset={} to continue.]",
            tr.content,
            end + 1
        )
    };
    Ok(AgentToolResult::text(output).with_details(json!({"truncation":tr.value()})))
}

/// One streaming pass over a text file: the `\n`-split line total, and Go's
/// `TruncateHead` inputs for the lines in `[start, end)`. Only the leading
/// window that can be shown is retained, so memory stays near `BYTES`.
#[derive(Default)]
struct Window {
    total: usize,
    lines: usize,
    bytes: usize,
    last_empty: bool,
    first_len: usize,
    kept: Vec<u8>,
    kept_lines: usize,
    full: bool,
    mark: usize,
    open: bool,
}

impl Window {
    fn begin(&mut self) {
        if self.open {
            return;
        }
        self.open = true;
        self.mark = self.kept.len();
        if self.kept_lines > 0 {
            self.keep(b"\n");
        }
    }

    fn keep(&mut self, piece: &[u8]) {
        if self.full {
            return;
        }
        if piece.len() > BYTES - self.kept.len().min(BYTES) {
            self.kept.truncate(self.mark);
            self.full = true;
        } else {
            self.kept.extend_from_slice(piece);
        }
    }

    fn finish_line(&mut self, len: usize) {
        self.begin();
        self.open = false;
        if self.lines == 0 {
            self.first_len = len;
        }
        self.bytes += len + usize::from(self.lines > 0);
        self.lines += 1;
        self.last_empty = len == 0;
        if !self.full {
            self.kept_lines += 1;
            self.full = self.kept_lines > LINES;
        }
    }

    /// Go's `TruncateHead` over the selected lines, or `None` when they fit.
    fn truncation<'a>(&self, content: &'a str) -> Option<Truncation<'a>> {
        let counted = self.lines - usize::from(self.lines > 0 && self.last_empty);
        if counted <= LINES && self.bytes <= BYTES {
            return None;
        }
        let first_exceeds = counted > 0 && self.first_len > BYTES;
        let output_lines = self.kept_lines.min(LINES).min(counted);
        let shown = if first_exceeds || output_lines == 0 {
            0
        } else {
            content
                .match_indices('\n')
                .nth(output_lines - 1)
                .map_or(content.len(), |(at, _)| at)
        };
        Some(Truncation {
            content: &content[..shown],
            by: if output_lines < LINES.min(counted) {
                "bytes"
            } else {
                "lines"
            },
            total_lines: counted,
            total_bytes: self.bytes,
            output_lines,
            max_lines: LINES,
            last_partial: false,
            first_exceeds,
        })
    }
}

fn scan(state: &Tools, file: &mut File, start: usize, end: usize) -> Result<Window, String> {
    let mut window = Window::default();
    let (mut line, mut len) = (0_usize, 0_usize);
    let mut buffer = vec![0; 64 * 1024];
    loop {
        state.check()?;
        let read = match file.read(&mut buffer) {
            Ok(0) => break,
            Ok(read) => read,
            Err(error) if error.kind() == std::io::ErrorKind::Interrupted => continue,
            Err(error) => return Err(error.to_string()),
        };
        let mut rest = &buffer[..read];
        loop {
            let newline = rest.iter().position(|byte| *byte == b'\n');
            let piece = &rest[..newline.unwrap_or(rest.len())];
            let selected = (start..end).contains(&line);
            if selected {
                window.begin();
                window.keep(piece);
            }
            len += piece.len();
            let Some(at) = newline else { break };
            if selected {
                window.finish_line(len);
            }
            (line, len) = (line + 1, 0);
            rest = &rest[at + 1..];
        }
    }
    if (start..end).contains(&line) {
        window.finish_line(len);
    }
    window.total = line + 1;
    Ok(window)
}

pub(super) fn project_context(cwd: &Path) -> String {
    const NAMES: [&str; 5] = [
        "AGENTS.override.md",
        "AGENTS.md",
        "AGENTS.MD",
        "CLAUDE.md",
        "CLAUDE.MD",
    ];
    let mut folders: Vec<_> = cwd.ancestors().take(64).collect();
    folders.reverse();
    let mut context = String::new();
    for folder in folders {
        if context.len() >= 128 * 1024 {
            break;
        }
        for name in NAMES {
            let path = folder.join(name);
            let Ok(file) = open_regular(&path) else {
                continue;
            };
            let mut data = Vec::new();
            let room = 128 * 1024 - context.len();
            if file.take(room as u64 + 1).read_to_end(&mut data).is_ok() {
                if context.is_empty() {
                    context.push_str(
                        "\n\n<project_context>\nProject-specific instructions and guidelines:",
                    );
                }
                let text = String::from_utf8_lossy(&data[..data.len().min(room)]);
                context.push_str(&format!(
                    "\n\n<project_instructions path=\"{}\">\n{}\n</project_instructions>",
                    path.display(),
                    text.trim_start_matches('\u{feff}')
                ));
                break;
            }
        }
    }
    if !context.is_empty() {
        context.push_str("\n</project_context>");
    }
    context
}

fn image_mime(data: &[u8]) -> Option<&'static str> {
    if data.starts_with(b"\x89PNG\r\n\x1a\n") {
        Some("image/png")
    } else if data.starts_with(b"\xff\xd8\xff") {
        Some("image/jpeg")
    } else if data.starts_with(b"GIF87a") || data.starts_with(b"GIF89a") {
        Some("image/gif")
    } else if data.starts_with(b"RIFF") && data.get(8..12) == Some(b"WEBP") {
        Some("image/webp")
    } else if data.starts_with(b"BM") && data.len() >= 54 {
        Some("image/bmp")
    } else {
        None
    }
}

fn io_error(op: &str, path: &Path, error: &std::io::Error) -> String {
    let reason = match error.raw_os_error().map(nix::errno::Errno::from_raw) {
        Some(errno) => errno.desc().to_lowercase(),
        None => error.to_string(),
    };
    format!("{op} {}: {reason}", path.display())
}

fn change(
    state: &Tools,
    name: &str,
    path: &Path,
    display: &str,
    args: &Value,
    mutation: Option<&mut Mutation>,
) -> Result<AgentToolResult, String> {
    let mutation = mutation.ok_or("Pi mutation has no journal intent")?;
    let (bytes, result) = if name == "edit" {
        let data = read_bytes(path).map_err(|e| {
            if !path.exists() {
                format!("Could not edit file: {display}. Error code: ENOENT.")
            } else {
                e
            }
        })?;
        edit(&data, display, args)?
    } else {
        (
            string(args, "content").as_bytes().to_vec(),
            AgentToolResult::text(format!("Successfully wrote to {display}")),
        )
    };
    state.check()?;
    // Journal an effect as uncertain only while its outcome is unknown. A known
    // rejection before any change leaves the mutation confirmed with no effect.
    let mut created = None;
    if name == "write"
        && let Some(parent) = path.parent()
        && !parent.is_dir()
    {
        // The highest missing ancestor is the first directory mkdir would create.
        let topmost = parent
            .ancestors()
            .take_while(|folder| fs::symlink_metadata(folder).is_err())
            .last()
            .map(Path::to_path_buf);
        mutation.enter_effect();
        if let Err(error) = fs::create_dir_all(parent) {
            if topmost
                .as_ref()
                .is_none_or(|folder| fs::symlink_metadata(folder).is_err())
            {
                mutation.confirm_effect();
            }
            return Err(io_error("mkdir", parent, &error));
        }
        mutation.confirm_effect();
        created = topmost.map(|folder| format!("created directory {}", folder.display()));
    }
    let after = |message: String, created: &Option<String>| match created {
        Some(effect) => format!("{message} (after it {effect})"),
        None => message,
    };
    // Reject existing special files before truncating them. Open nonblocking so a
    // file replaced by a FIFO between the check and open cannot stall the turn.
    // An O_CREAT open that fails creates nothing.
    let existed = fs::symlink_metadata(path).is_ok();
    let file = OpenOptions::new()
        .write(true)
        .create(name == "write")
        .mode(0o644)
        .custom_flags(nix::fcntl::OFlag::O_NONBLOCK.bits())
        .open(path)
        .map_err(|e| after(io_error("open", path, &e), &created))?;
    if !existed {
        mutation.enter_effect();
        created = Some(format!("created file {}", path.display()));
    }
    let meta = file
        .metadata()
        .map_err(|e| after(io_error("stat", path, &e), &created))?;
    if !meta.is_file() {
        return Err(after(
            format!("{}: not a regular file", path.display()),
            &created,
        ));
    }
    file.set_len(0)
        .map_err(|error| after(io_error("truncate", path, &error), &created))?;
    mutation.enter_effect();
    let mut file = file;
    file.write_all(&bytes)
        .and_then(|()| file.sync_all())
        .map_err(|e| io_error("write", path, &e))?;
    mutation.confirm_effect();
    Ok(result)
}

/// Go edits byte strings: CRLF and CR become LF without decoding other bytes.
fn normalized_bytes(data: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(data.len());
    let mut bytes = data.iter().peekable();
    while let Some(&byte) = bytes.next() {
        if byte == b'\r' {
            bytes.next_if_eq(&&b'\n');
            out.push(b'\n');
        } else {
            out.push(byte);
        }
    }
    out
}

#[cfg(test)]
#[test]
fn edit_preserves_non_utf8_data_and_untouched_bom() {
    let before = b"\xef\xbb\xbf\xef\xbb\xbforiginal\r\n\xff\r\n";
    let after = b"\xef\xbb\xbf\xef\xbb\xbfupdated\r\n\xff\r\n";
    let args = json!({"edits":[{"oldText":"original","newText":"updated"}]});
    let (output, _) = edit(before, "bytes.txt", &args).expect("byte-preserving edit");
    assert_eq!(output, after);
}

/// Byte offsets of `needle` in `haystack`, in order and non-overlapping. A
/// valid UTF-8 needle can only match inside a valid run of the haystack.
fn occurrences<'a>(haystack: &'a [u8], needle: &'a str) -> impl Iterator<Item = usize> + 'a {
    let mut at = 0;
    haystack.utf8_chunks().flat_map(move |chunk| {
        let base = at;
        at += chunk.valid().len() + chunk.invalid().len();
        chunk
            .valid()
            .match_indices(needle)
            .map(move |(offset, _)| base + offset)
    })
}

fn normalized(text: &str) -> String {
    text.replace("\r\n", "\n").replace('\r', "\n")
}

fn edit(original: &[u8], path: &str, args: &Value) -> Result<(Vec<u8>, AgentToolResult), String> {
    let edits = args
        .get("edits")
        .and_then(Value::as_array)
        .filter(|edits| !edits.is_empty())
        .ok_or("Edit tool input is invalid. edits must contain at least one replacement.")?;
    if edits.len() > 128 {
        return Err("Edit tool input exceeds 128 replacements".into());
    }
    const BOM: &[u8] = "\u{feff}".as_bytes();
    let unmarked = original.strip_prefix(BOM).unwrap_or(original);
    let base = normalized_bytes(unmarked);
    let mut spans = Vec::with_capacity(edits.len());
    for (index, entry) in edits.iter().enumerate() {
        let old = normalized(string(entry, "oldText"));
        let new = normalized(string(entry, "newText"));
        let mut matches = occurrences(&base, &old);
        let start = matches.next().filter(|_| !old.is_empty())
            .ok_or_else(|| format!("Could not find edits[{}] in {path}. The oldText must match exactly including all whitespace and newlines.", index))?;
        if matches.next().is_some() {
            return Err(format!(
                "Found multiple occurrences of edits[{index}] in {path}. The oldText must be unique."
            ));
        }
        spans.push((start, start + old.len(), new));
    }
    spans.sort_by_key(|span| span.0);
    let mut out = Vec::with_capacity(base.len());
    let mut previous = 0;
    for (start, end, new) in &spans {
        if *start < previous {
            return Err(format!(
                "Overlapping edits in {path}. Merge them into one edit."
            ));
        }
        out.extend_from_slice(&base[previous..*start]);
        out.extend_from_slice(new.as_bytes());
        previous = *end;
    }
    out.extend_from_slice(&base[previous..]);
    if out == base {
        return Err(format!(
            "No changes made to {path}. The replacement produced identical content."
        ));
    }
    let result = AgentToolResult::text(format!(
        "Successfully replaced {} block(s) in {path}.",
        edits.len()
    ))
    .with_details(edit_details(
        path,
        &String::from_utf8_lossy(&base),
        &String::from_utf8_lossy(&out),
    ));
    if original
        .iter()
        .position(|byte| *byte == b'\n')
        .is_some_and(|i| original.get(i.wrapping_sub(1)) == Some(&b'\r'))
    {
        out = out
            .iter()
            .fold(Vec::with_capacity(out.len()), |mut crlf, byte| {
                if *byte == b'\n' {
                    crlf.push(b'\r');
                }
                crlf.push(*byte);
                crlf
            });
    }
    if original.starts_with(BOM) {
        out.splice(0..0, BOM.iter().copied());
    }
    Ok((out, result))
}

fn edit_details(path: &str, base: &str, out: &str) -> Value {
    use similar::ChangeTag;
    use std::fmt::Write as _;

    let diff = similar::TextDiff::configure()
        .deadline(Instant::now() + Duration::from_millis(250))
        .diff_lines(base, out);
    let mut patch = format!("--- {path}\n+++ {path}\n");
    let mut display = String::new();
    let mut first = None;
    let width = base
        .split('\n')
        .count()
        .max(out.split('\n').count())
        .to_string()
        .len();
    let mut last_old = 0;
    for group in diff.grouped_ops(4) {
        let (Some(start), Some(end)) = (group.first(), group.last()) else {
            continue;
        };
        let (old, new) = (start.old_range().start, start.new_range().start);
        let old_count = end.old_range().end.saturating_sub(old);
        let new_count = end.new_range().end.saturating_sub(new);
        let _ = writeln!(
            patch,
            "@@ -{},{old_count} +{},{new_count} @@",
            old + 1,
            new + 1
        );
        if last_old < old {
            let _ = writeln!(display, " {:width$} ...", "");
        }
        let mut next_new = new + 1;
        for op in &group {
            for change in diff.iter_changes(op) {
                let (prefix, line) = match change.tag() {
                    ChangeTag::Equal => (' ', change.old_index().unwrap_or_default() + 1),
                    ChangeTag::Delete => ('-', change.old_index().unwrap_or_default() + 1),
                    ChangeTag::Insert => ('+', next_new),
                };
                if prefix != ' ' {
                    first.get_or_insert(next_new);
                }
                if prefix != '-' {
                    next_new += 1;
                }
                let text = change.value();
                if patch.len() <= BYTES {
                    let _ = write!(patch, "{prefix}{text}");
                    if !text.ends_with('\n') {
                        patch.push_str("\n\\ No newline at end of file\n");
                    }
                }
                if display.len() <= BYTES {
                    let _ = writeln!(
                        display,
                        "{prefix}{line:>width$} {}",
                        text.strip_suffix('\n').unwrap_or(text)
                    );
                }
            }
        }
        last_old = end.old_range().end;
    }
    if last_old < base.split_terminator('\n').count() {
        let _ = writeln!(display, " {:width$} ...", "");
    }
    display.pop();
    display.truncate(display.floor_char_boundary(BYTES));
    patch.truncate(patch.floor_char_boundary(BYTES));
    json!({"diff":display,"patch":patch,"firstChangedLine":first.unwrap_or(1)})
}

fn list(state: &Tools, dir: &Path, args: &Value) -> Result<AgentToolResult, String> {
    if !dir.exists() {
        return Err(format!("path not found: {}", dir.display()));
    }
    if !dir.is_dir() {
        return Err(format!("not a directory: {}", dir.display()));
    }
    let entries = fs::read_dir(dir).map_err(|e| format!("cannot read directory: {e}"))?;
    let limit = number(args, "limit")
        .unwrap_or(500)
        .clamp(0, MAX_ENTRIES as i64) as usize;
    let mut names = Vec::new();
    for (count, entry) in entries.enumerate() {
        state.check()?;
        if count >= MAX_ENTRIES {
            return Err("ls directory scan limit reached".into());
        }
        if let Ok(entry) = entry
            && let Ok(meta) = fs::metadata(entry.path())
        {
            let name = entry.file_name().to_string_lossy().into_owned();
            names.push(if meta.is_dir() {
                format!("{name}/")
            } else {
                name
            });
        }
    }
    names.sort_by_cached_key(|name| name.to_lowercase());
    let limited = names.len() > limit;
    names.truncate(limit);
    let mut details = Map::new();
    let mut notices = Vec::new();
    if limited {
        details.insert("entryLimitReached".into(), json!(limit));
        notices.push(format!(
            "{limit} entries limit reached. Use limit={} for more",
            limit * 2
        ));
    }
    Ok(matches_output(names, "(empty directory)", details, notices))
}

fn glob(pattern: &str) -> Result<GlobMatcher, String> {
    GlobBuilder::new(pattern)
        .literal_separator(true)
        .build()
        .map(|glob| glob.compile_matcher())
        .map_err(|e| format!("error parsing glob: {e}"))
}

fn search(state: &Tools, name: &str, root: &Path, args: &Value) -> Result<AgentToolResult, String> {
    if !root.exists() {
        return Err(format!("path not found: {}", root.display()));
    }
    if name == "find" {
        return find(state, root, args);
    }
    grep(state, root, args)
}

fn walk(root: &Path, hidden: bool) -> ignore::Walk {
    ignore::WalkBuilder::new(root)
        .hidden(hidden)
        .ignore(false)
        .git_global(false)
        .git_exclude(false)
        .require_git(false)
        .max_depth(Some(64))
        .sort_by_file_name(|a, b| a.cmp(b))
        .filter_entry(|entry| entry.file_name() != ".git")
        .build()
}

fn find(state: &Tools, root: &Path, args: &Value) -> Result<AgentToolResult, String> {
    let pattern = string(args, "pattern");
    let matcher = glob(pattern)?;
    let limit = number(args, "limit").unwrap_or(1000);
    let max = if limit < 0 {
        MAX_ENTRIES
    } else {
        (limit as usize).min(MAX_ENTRIES)
    };
    let mut found = Vec::new();
    for (count, entry) in walk(root, true).filter_map(Result::ok).enumerate() {
        state.check()?;
        if count >= MAX_ENTRIES {
            return Err("find directory scan limit reached".into());
        }
        if entry.depth() == 0 {
            continue;
        }
        if found.len() >= max {
            break;
        }
        let relative = entry.path().strip_prefix(root).unwrap_or(entry.path());
        if matcher.is_match(relative)
            || (!pattern.contains('/') && matcher.is_match(entry.file_name()))
        {
            let suffix = if entry.file_type().is_some_and(|kind| kind.is_dir()) {
                "/"
            } else {
                ""
            };
            found.push(format!("{}{suffix}", relative.display()));
        }
    }
    found.sort();
    let (mut details, mut notices) = (Map::new(), Vec::new());
    if limit >= 0 && found.len() >= max {
        details.insert("resultLimitReached".into(), json!(max));
        notices.push(format!(
            "{max} results limit reached. Use limit={} for more, or refine pattern",
            max * 2
        ));
    }
    Ok(matches_output(
        found,
        "No files found matching pattern",
        details,
        notices,
    ))
}

fn grep(state: &Tools, root: &Path, args: &Value) -> Result<AgentToolResult, String> {
    let pattern = string(args, "pattern");
    let escaped;
    let pattern = if args["literal"] == true {
        escaped = regex::escape(pattern);
        &escaped
    } else {
        pattern
    };
    let re = regex::RegexBuilder::new(pattern)
        .case_insensitive(args["ignoreCase"] == true)
        .size_limit(1024 * 1024)
        .build()
        .map_err(|e| format!("invalid regex: {e}"))?;
    let filter = string(args, "glob");
    let matcher = (!filter.is_empty()).then(|| glob(filter)).transpose()?;
    let limit = number(args, "limit")
        .unwrap_or(100)
        .clamp(1, MAX_ENTRIES as i64) as usize;
    let context = number(args, "context").unwrap_or(0).clamp(0, 1000) as usize;
    let mut matches = Vec::new();
    let (mut count, mut total, mut lines_truncated, mut output_bytes) = (0, 0, false, 0);
    'entries: for (visited, entry) in walk(root, false).filter_map(Result::ok).enumerate() {
        state.check()?;
        if visited >= MAX_ENTRIES || total >= MAX_SCAN_BYTES {
            return Err("grep scan limit reached".into());
        }
        if !entry.file_type().is_some_and(|kind| kind.is_file()) {
            continue;
        }
        let relative = if root.is_file() {
            Path::new(entry.file_name())
        } else {
            entry.path().strip_prefix(root).unwrap_or(entry.path())
        };
        if matcher.as_ref().is_some_and(|matcher| {
            !matcher.is_match(relative)
                && (filter.contains('/') || !matcher.is_match(entry.file_name()))
        }) {
            continue;
        }
        let Ok(bytes) = read_bytes(entry.path()) else {
            continue;
        };
        total += bytes.len();
        let text = normalized(&String::from_utf8_lossy(&bytes));
        let lines: Vec<_> = text.split('\n').collect();
        for (index, line) in lines.iter().enumerate() {
            if !re.is_match(line) {
                continue;
            }
            count += 1;
            let start = index.saturating_sub(context);
            let end = (index + context + 1).min(lines.len());
            for (at, line) in lines.iter().enumerate().take(end).skip(start) {
                let text = if let Some((byte, _)) = line.char_indices().nth(500) {
                    lines_truncated = true;
                    format!("{}...", &line[..byte])
                } else {
                    (*line).to_owned()
                };
                let sep = if index == at { ':' } else { '-' };
                let rendered = format!("{}{sep}{}{sep} {text}", relative.display(), at + 1);
                output_bytes += rendered.len() + 1;
                matches.push(rendered);
                if output_bytes > BYTES {
                    break 'entries;
                }
            }
            if count >= limit {
                break 'entries;
            }
        }
    }
    let (mut details, mut notices) = (Map::new(), Vec::new());
    if count >= limit {
        details.insert("matchLimitReached".into(), json!(limit));
        notices.push(format!(
            "{limit} matches limit reached. Use limit={} for more, or refine pattern",
            limit * 2
        ));
    }
    if lines_truncated {
        details.insert("linesTruncated".into(), json!(true));
        notices.push("Some lines truncated to 500 chars. Use read tool to see full lines".into());
    }
    Ok(matches_output(
        matches,
        "No matches found",
        details,
        notices,
    ))
}

fn matches_output(
    lines: Vec<String>,
    empty: &str,
    mut details: Map<String, Value>,
    mut notices: Vec<String>,
) -> AgentToolResult {
    if lines.is_empty() {
        return AgentToolResult::text(empty);
    }
    let text = lines.join("\n");
    let mut output = if let Some(tr) = head(&text, i64::MAX as usize) {
        notices.insert(notices.len().min(1), "50.0KB limit reached".into());
        details.insert("truncation".into(), tr.value());
        tr.content.to_owned()
    } else {
        text
    };
    if !notices.is_empty() {
        output.push_str(&format!("\n\n[{}]", notices.join(". ")));
    }
    let result = AgentToolResult::text(output);
    if details.is_empty() {
        result
    } else {
        result.with_details(Value::Object(details))
    }
}
