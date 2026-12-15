//! Run the Agent Harness Codex supervisor as a per-user service.

use std::process::ExitCode;

fn main() -> ExitCode {
    let args: Vec<_> = std::env::args_os().skip(1).collect();
    match args.as_slice() {
        [arg] if arg == "--help" || arg == "-h" => {
            println!("Agent Harness Codex Supervisor\n\nUsage: codex-supervisor");
            ExitCode::SUCCESS
        }
        [arg] if arg == "--version" || arg == "-V" => {
            let version = env!("CARGO_PKG_VERSION");
            if let Some(build) = option_env!("AGENT_DEV_BUILD") {
                println!("codex-supervisor {version}-dev.{build}");
            } else {
                println!("codex-supervisor {version}");
            }
            ExitCode::SUCCESS
        }
        [] => match supervise() {
            Ok(()) => ExitCode::SUCCESS,
            Err(error) => {
                eprintln!("codex-supervisor: {error}");
                ExitCode::FAILURE
            }
        },
        _ => {
            eprintln!("Usage: codex-supervisor [--help | --version]");
            ExitCode::FAILURE
        }
    }
}

#[cfg(unix)]
fn supervise() -> std::io::Result<()> {
    use signal_hook::consts::signal::{SIGINT, SIGTERM};
    use std::sync::{Arc, atomic::AtomicBool};

    let stop = Arc::new(AtomicBool::new(false));
    for signal in [SIGINT, SIGTERM] {
        signal_hook::flag::register(signal, Arc::clone(&stop))?;
    }
    agent_harness::app_server::supervise(&stop)
}

#[cfg(not(unix))]
fn supervise() -> std::io::Result<()> {
    Err(std::io::Error::other(
        "the Codex supervisor requires a Unix platform",
    ))
}
