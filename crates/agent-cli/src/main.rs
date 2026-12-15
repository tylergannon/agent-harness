//! `agent`: run a coding agent from the shell.
//!
//! This build supports configuration and selection (`--create-config`,
//! `--explain`) and retained sessions through direct Codex execution and Claude Code:
//! starting, resuming, and closing them. Other transports are rejected
//! before any session state is created.
//!
//! As in Go, the foreground process re-executes itself as
//! `agent _turn ARGS` and holds the only writer of the worker's standard
//! input. The worker cancels its turn when that pipe closes, so losing the
//! foreground (even to SIGKILL) interrupts native work and records the
//! outcome before the session lock is released.

mod flags;
mod goflags;
#[cfg(unix)]
mod worker;

use std::ffi::OsString;
use std::io::{self, Write};
use std::path::{Path, PathBuf};
use std::process::ExitCode;

use agent_harness::config::{self, HomeError};
use agent_harness::selection::{self, Access, Request};
use agent_harness::turn::OutputSchema;
use agent_harness::{Error, go_quote};

use crate::flags::Options;

const HELP: &str = include_str!("help.txt");

/// The diagnostic for an operation that would start a native session on
/// a platform without session support.
#[cfg(not(unix))]
const DISPATCH_UNAVAILABLE: &str = "native dispatch is not available on this platform; the request passed every pre-dispatch check (use --explain to inspect a fresh selection)";

/// The process environment the command reads.
struct Env;

impl Env {
    fn var(&self, name: &str) -> Option<OsString> {
        std::env::var_os(name)
    }

    fn var_string(&self, name: &str) -> Option<String> {
        self.var(name).map(|v| v.to_string_lossy().into_owned())
    }

    fn home(&self) -> Result<PathBuf, HomeError> {
        config::home_dir(self.var("HOME"))
    }
}

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args_os()
        .skip(1)
        .map(|a| a.to_string_lossy().into_owned())
        .collect();
    #[cfg(unix)]
    if args == ["--supervise-codex"] {
        return worker::supervise();
    }
    #[cfg(unix)]
    let cancel = match args.split_first() {
        Some((first, _)) if first == "_turn" => worker::watch(),
        _ => return worker::foreground(&args),
    };
    #[cfg(not(unix))]
    let cancel = Cancel;
    let env = Env;
    let mut out = io::stdout().lock();
    let result = run(&args, &env, &mut out, &cancel);
    let flushed = out.flush();
    match result.and_then(|()| flushed.map_err(|e| e.to_string())) {
        Ok(()) => ExitCode::SUCCESS,
        Err(message) => {
            let _ = writeln!(io::stderr(), "agent: {message}");
            ExitCode::FAILURE
        }
    }
}

fn write(out: &mut dyn Write, text: &str) -> Result<(), String> {
    out.write_all(text.as_bytes()).map_err(|e| e.to_string())
}

/// What interrupts the current operation.
#[cfg(unix)]
type Cancel = agent_harness::turn::CancelToken;
#[cfg(not(unix))]
struct Cancel;

fn run(args: &[String], env: &Env, out: &mut dyn Write, cancel: &Cancel) -> Result<(), String> {
    // The worker runs as `agent _turn ARGS`.
    let args = match args.split_first() {
        Some((first, rest)) if first == "_turn" => rest,
        _ => args,
    };
    let opt = flags::parse(args)?;
    if opt.help || (opt.args.is_empty() && opt.set.is_empty()) {
        return write(out, HELP);
    }
    if opt.version {
        let version = env!("CARGO_PKG_VERSION");
        return match option_env!("AGENT_DEV_BUILD") {
            Some(build) => write(out, &format!("agent {version}-dev.{build}\n")),
            None => write(out, &format!("agent {version}\n")),
        };
    }
    execute(&opt, env, out, cancel)
}

fn request(opt: &Options) -> Request {
    let given = |name: &str, value: &str| opt.is_set(name).then(|| value.to_owned());
    Request {
        provider: opt.provider.clone(),
        model: opt.model.clone(),
        role: opt.role.clone(),
        router: opt.router.clone(),
        api_key_env: opt.api_key_env.clone(),
        effort: given("effort", &opt.effort),
        access: given("access", &opt.access),
        harness_args: given("harness-args", &opt.harness_args),
    }
}

/// The access given for one continuation, if any. It is sent for that
/// invocation only and never saved, so omitting it sends no override.
fn continuation_access(opt: &Options) -> Result<Option<Access>, String> {
    if !opt.is_set("access") {
        return Ok(None);
    }
    Access::parse(&opt.access).map(Some).ok_or_else(|| {
        format!(
            "invalid --access {} (choose full, workspace or read-only)",
            go_quote(&opt.access)
        )
    })
}

fn caller(env: &Env) -> &'static str {
    selection::detect_caller(|name| env.var_string(name))
}

fn execute(opt: &Options, env: &Env, out: &mut dyn Write, cancel: &Cancel) -> Result<(), String> {
    for name in [
        "state-dir",
        "resume",
        "fork",
        "steer-file",
        "close",
        "provider",
        "model",
        "workdir",
        "role",
        "router",
        "api-key-env",
        "access",
    ] {
        if opt.is_set(name) && opt.string(name).trim().is_empty() {
            return Err(format!("--{name} requires a value"));
        }
    }
    if opt.create_config {
        if opt.set.len() != 1 || !opt.args.is_empty() {
            return Err("--create-config takes no other options or prompt".to_owned());
        }
        let home = env.home().map_err(|e| e.to_string())?;
        let created = config::create(&config::config_path(&home)).map_err(|e| e.to_string())?;
        return write(out, &format!("{created}\n"));
    }
    if !opt.fork.is_empty() && !opt.resume.is_empty() {
        return Err("--fork cannot be combined with --resume".to_owned());
    }
    if opt.explain {
        if !opt.resume.is_empty()
            || !opt.fork.is_empty()
            || !opt.steer_file.is_empty()
            || !opt.close.is_empty()
            || !opt.args.is_empty()
            || opt.is_set("output-schema")
        {
            return Err(
                "--explain applies to fresh selections and takes no prompt or --output-schema"
                    .to_owned(),
            );
        }
        let home = env.home().map_err(|e| e.to_string())?;
        let selected = agent_harness::fresh_selection(&home, &request(opt), caller(env))
            .map_err(|e: Error| e.to_string())?;
        return write(out, &selected.explanation_json());
    }
    if !opt.resume.is_empty() || !opt.fork.is_empty() {
        for name in ["role", "router", "api-key-env"] {
            if opt.is_set(name) {
                return Err(format!(
                    "--{name} applies to new sessions; resume retains the saved selection"
                ));
            }
        }
    }
    let schema = if opt.close.is_empty() {
        if opt.args.len() != 1 || opt.args[0].trim().is_empty() {
            return Err("expected one nonblank PROMPT argument".to_owned());
        }
        opt.is_set("output-schema")
            .then(|| OutputSchema::parse(&opt.output_schema))
            .transpose()
            .map_err(|e| format!("--output-schema: {e}"))?
    } else {
        // Go reports one of several conflicting flags at random; this
        // reports the first by name.
        if let Some(name) = opt
            .set
            .iter()
            .find(|n| !matches!(**n, "close" | "state-dir" | "timeout"))
        {
            return Err(format!("--close cannot be combined with --{name}"));
        }
        if !opt.args.is_empty() {
            return Err("--close takes no prompt".to_owned());
        }
        None
    };
    if opt.timeout_ns <= 0 {
        return Err("--timeout must be positive".to_owned());
    }
    let root = [
        opt.state_dir.clone(),
        env.var_string("AGENT_STATE_DIR").unwrap_or_default(),
    ]
    .into_iter()
    .find(|r| !r.is_empty());
    let custom_root = root.is_some();
    let root = match root {
        Some(root) => PathBuf::from(root),
        None => env.home().map_err(|e| e.to_string())?.join(".agent"),
    };
    let root = std::path::absolute(&root).map_err(|e| e.to_string())?;
    preflight(opt, env)?;
    #[cfg(unix)]
    {
        worker::dispatch(
            &worker::Request {
                opt,
                root: &root,
                custom_root,
                home: env.home(),
                caller: caller(env),
                selection: request(opt),
                schema: schema.as_ref(),
            },
            out,
            cancel,
        )
    }
    #[cfg(not(unix))]
    {
        let _ = (root, custom_root, cancel, schema);
        Err(DISPATCH_UNAVAILABLE.to_owned())
    }
}

/// The checks the Go command makes in `operate` before it creates session
/// state.
fn preflight(opt: &Options, env: &Env) -> Result<(), String> {
    let id = [&opt.close, &opt.fork, &opt.resume]
        .into_iter()
        .find(|s| !s.is_empty())
        .map_or("", String::as_str);
    let fresh = id.is_empty();
    if fresh {
        let home = env.home().map_err(|e| e.to_string())?;
        let path = config::config_path(&home);
        let cfg = config::load(&path).map_err(|e| e.to_string())?;
        let selected = selection::resolve(&request(opt), &cfg, caller(env), &path)
            .map_err(|e| e.to_string())?;
        selection::workspace(Path::new(&opt.workdir)).map_err(|e| e.to_string())?;
        selected.check_native().map_err(|e| e.to_string())?;
    } else if !selection::valid_session_id(id) {
        return Err(format!("invalid session ID {}", go_quote(id)));
    }
    if !fresh {
        continuation_access(opt)?;
        if opt.is_set("harness-args") {
            return Err(
                "--harness-args applies to new sessions; resume leaves native options to the provider"
                    .to_owned(),
            );
        }
    }
    Ok(())
}
