use std::collections::VecDeque;
use std::io::{self, Read, Write};
use std::os::fd::OwnedFd;
use std::os::unix::process::CommandExt;
use std::process::Command;
use std::time::{Duration, Instant};

use command_fds::FdMapping;
use pi_agent::AgentToolResult;
use serde_json::{Value, json};

use super::files::{Truncation, size};
use super::{BYTES, LINES, Tools, string};
use crate::pi::Mutation;
use crate::process::{DEFAULT_ENV, ProcessIo, map_lease_with, set_nonblocking};

const SPOOL_BYTES: usize = 1024 * 1024;
const MAX_BASH_TIME: Duration = Duration::from_secs(300);
// The leader holds its group ID and the lease until the parent receives the
// user's Bash status. The user command receives neither internal descriptor.
const SHELL: &str = r#"
    /bin/bash --noprofile --norc -c "$1" </dev/null 16>&- 17>&-
    printf '%s\n' "$?" >&17
    IFS= read -r _
"#;

pub(super) fn run(
    state: &Tools,
    args: &Value,
    mutation: Option<&mut Mutation>,
) -> Result<AgentToolResult, String> {
    let mutation = mutation.ok_or("Pi Bash has no journal intent")?;
    let timeout = match args.get("timeout").and_then(Value::as_f64) {
        Some(n) if !n.is_finite() || n <= 0.0 => {
            return Err("Invalid timeout: must be a finite number of seconds".into());
        }
        Some(n) => Duration::from_secs_f64(n.min(MAX_BASH_TIME.as_secs_f64())),
        None => MAX_BASH_TIME,
    };
    let started = Instant::now();
    let process = ProcessIo::new(state.cancel.clone(), Some(started + timeout));
    let (output, writer) = io::pipe().map_err(io_error)?;
    let (status, status_writer) = io::pipe().map_err(io_error)?;
    let (control, _hold_leader) = io::pipe().map_err(io_error)?;
    set_nonblocking(&output)
        .and_then(|()| set_nonblocking(&status))
        .map_err(io_error)?;
    let mut cmd = Command::new("/bin/bash");
    cmd.args([
        "--noprofile",
        "--norc",
        "-c",
        SHELL,
        "pi-bash",
        string(args, "command"),
    ])
    .process_group(0)
    .env_clear()
    .envs(
        DEFAULT_ENV
            .iter()
            .filter(|name| **name != state.credential_env)
            .filter_map(|name| {
                let value = std::env::var_os(name)?;
                (!state.credential.matches(&value.to_string_lossy())).then_some((name, value))
            }),
    )
    .current_dir(&state.cwd)
    .stdin(control)
    .stdout(writer.try_clone().map_err(io_error)?)
    .stderr(writer);
    cmd.envs(
        state
            .session_env
            .iter()
            .filter(|(name, value)| {
                *name != state.credential_env && !state.credential.matches(value)
            })
            .map(|(name, value)| (name, value)),
    );
    map_lease_with(
        &mut cmd,
        &state.lease,
        [FdMapping {
            parent_fd: OwnedFd::from(status_writer),
            child_fd: 17,
        }],
    )
    .map_err(io_error)?;
    state.check()?;
    let child = cmd.spawn().map_err(io_error)?;
    mutation.enter_effect();
    drop(cmd);
    let (exit, status, capture) = std::thread::scope(|scope| {
        let supervision = scope.spawn(|| process.supervise_shell(child));
        let control = scope.spawn(|| {
            let mut status_text = String::new();
            let mut pipe = process.output(status).take(8);
            let mut byte = [0];
            let result = (|| -> io::Result<()> {
                loop {
                    if pipe.read(&mut byte)? == 0 || byte[0] == b'\n' {
                        return Ok(());
                    }
                    status_text.push(char::from(byte[0]));
                }
            })();
            process.abort.cancel();
            result.ok().and_then(|()| status_text.parse::<i32>().ok())
        });
        let capture = Capture::read(process.output(output));
        if capture.is_err() {
            process.abort.cancel();
        }
        (supervision.join(), control.join(), capture)
    });
    exit.map_err(|_| "Pi Bash supervisor failed")?
        .map_err(io_error)?;
    let status = status.map_err(|_| "Pi Bash status reader failed")?;
    let capture = capture.map_err(io_error)?;
    mutation.confirm_effect();
    let (mut text, details) = capture.output(state)?;
    if state.cancel.is_cancelled() || status.is_none() {
        let message = if state.cancel.is_cancelled() {
            "Command aborted".to_owned()
        } else if started.elapsed() >= timeout {
            format!("Command timed out after {} seconds", timeout.as_secs_f64())
        } else {
            "Command terminated without an exit code".to_owned()
        };
        return Err(with_status(text, &message));
    }
    if text.is_empty() {
        text.push_str("(no output)");
    }
    match status {
        Some(0) => {
            let result = AgentToolResult::text(text);
            Ok(if let Some(details) = details {
                result.with_details(details)
            } else {
                result
            })
        }
        Some(code) => Err(with_status(
            text,
            &format!("Command exited with code {code}"),
        )),
        None => Err(text),
    }
}

fn with_status(text: String, status: &str) -> String {
    if text.is_empty() {
        status.to_owned()
    } else {
        format!("{text}\n\n{status}")
    }
}

fn io_error(e: io::Error) -> String {
    e.to_string()
}

#[derive(Default)]
struct Capture {
    first: Vec<u8>,
    tail: VecDeque<u8>,
    bytes: usize,
    newlines: usize,
    last_byte: Option<u8>,
    last_line: usize,
    line_bytes: usize,
}

impl Capture {
    fn read(mut pipe: impl Read) -> io::Result<Self> {
        let mut capture = Self::default();
        let mut buffer = [0; 8192];
        loop {
            let n = match pipe.read(&mut buffer) {
                Ok(0) => return Ok(capture),
                Ok(n) => n,
                Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
                Err(e) => return Err(e),
            };
            let chunk = &buffer[..n];
            let room = SPOOL_BYTES - capture.first.len();
            capture.first.extend_from_slice(&chunk[..n.min(room)]);
            let excess = (capture.tail.len() + n).saturating_sub(BYTES + 4);
            capture.tail.drain(..excess);
            capture.tail.extend(chunk);
            capture.bytes = capture.bytes.saturating_add(n);
            for &byte in chunk {
                if byte == b'\n' {
                    capture.newlines += 1;
                    capture.last_line = capture.line_bytes;
                    capture.line_bytes = 0;
                } else {
                    capture.line_bytes += 1;
                }
            }
            capture.last_byte = chunk.last().copied();
        }
    }

    fn output(mut self, state: &Tools) -> Result<(String, Option<Value>), String> {
        if self.bytes == 0 {
            return Ok((String::new(), None));
        }
        let ending_newline = self.last_byte == Some(b'\n');
        let total_lines = self.newlines + usize::from(!ending_newline);
        let exceeds_bytes = self.bytes > BYTES;
        let bytes = self.tail.make_contiguous();
        let mut tail = String::from_utf8_lossy(bytes);
        let start = tail.ceil_char_boundary(tail.len().saturating_sub(BYTES));
        let without_final_newline = tail.trim_end_matches('\n');
        let mut selection = &without_final_newline[start.min(without_final_newline.len())..];
        let last_partial = exceeds_bytes && !selection.contains('\n');
        if exceeds_bytes && let Some((_, rest)) = selection.split_once('\n') {
            selection = rest;
        }
        let tail_lines = selection.split('\n').count();
        if tail_lines > LINES {
            let skip = tail_lines - LINES;
            selection = selection.splitn(skip + 1, '\n').last().unwrap_or_default();
        }
        if !exceeds_bytes && total_lines <= LINES {
            return Ok((std::mem::take(&mut tail).into_owned(), None));
        }
        let output_lines = selection.split('\n').count();
        let truncated = Truncation {
            content: selection,
            by: if tail_lines > LINES { "lines" } else { "bytes" },
            total_lines,
            total_bytes: self.bytes,
            output_lines,
            max_lines: LINES,
            last_partial,
            first_exceeds: false,
        };
        let mut file = tempfile::Builder::new()
            .prefix("bash-output-")
            .tempfile_in(&state.runtime_dir)
            .map_err(io_error)?;
        let mut retained = String::from_utf8_lossy(&self.first).into_owned();
        state.credential.redact(&mut retained);
        file.write_all(retained.as_bytes())
            .and_then(|()| file.as_file().sync_all())
            .map_err(io_error)?;
        let (_, path) = file.keep().map_err(|e| io_error(e.error))?;
        let cap = if self.bytes > SPOOL_BYTES {
            " (first 1 MiB retained)"
        } else {
            ""
        };
        let from = total_lines.saturating_sub(output_lines) + 1;
        let label = if last_partial {
            let last_line = if ending_newline {
                self.last_line
            } else {
                self.line_bytes
            };
            format!(
                "Showing last {} of line {total_lines} (line is {}).",
                size(selection.len()),
                size(last_line)
            )
        } else {
            let limit = if truncated.by == "bytes" {
                " (50.0KB limit)"
            } else {
                ""
            };
            format!("Showing lines {from}-{total_lines} of {total_lines}{limit}.")
        };
        let text = format!(
            "{selection}\n\n[{label} Full output: {}{cap}]",
            path.display()
        );
        let mut details = json!({"truncation": truncated.value(), "fullOutputPath": path});
        if !cap.is_empty() {
            details["fullOutputTruncated"] = json!(true);
        }
        Ok((text, Some(details)))
    }
}
