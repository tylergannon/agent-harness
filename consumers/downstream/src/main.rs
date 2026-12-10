//! A downstream program that uses only the public `agent_harness` API: it
//! creates the home configuration if needed and prints the fresh selection
//! for a model, as `agent --explain --model MODEL` does.

use std::process::ExitCode;

use agent_harness::config;
use agent_harness::selection::{self, Request};

fn main() -> ExitCode {
    let model = std::env::args().nth(1).unwrap_or_default();
    let home = match config::home_dir(std::env::var_os("HOME")) {
        Ok(home) => home,
        Err(err) => {
            eprintln!("downstream: {err}");
            return ExitCode::FAILURE;
        }
    };
    if let Err(err) = config::create(&config::config_path(&home)) {
        eprintln!("downstream: {err}");
        return ExitCode::FAILURE;
    }
    let caller = selection::detect_caller(|name| std::env::var(name).ok());
    let request = Request {
        model,
        ..Request::default()
    };
    match agent_harness::fresh_selection(&home, &request, caller) {
        Ok(selected) => {
            print!("{}", selected.explanation_json());
            ExitCode::SUCCESS
        }
        Err(err) => {
            eprintln!("downstream: {err}");
            ExitCode::FAILURE
        }
    }
}
