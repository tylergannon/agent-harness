use std::collections::BTreeMap;
use std::path::PathBuf;

use anyhow::{Result, bail, ensure};

use crate::inputs::parse_draft_spec;
use crate::routes::{AdapterOverrides, parse_critic_route};

#[derive(Debug, Clone)]
pub(crate) struct CliArgs {
    pub(crate) fixture: Option<PathBuf>,
    pub(crate) include_gemini: bool,
    pub(crate) intent: Option<PathBuf>,
    pub(crate) drafts: Vec<(String, PathBuf)>,
    pub(crate) synthesize_from: Option<PathBuf>,
    pub(crate) project: PathBuf,
    pub(crate) output: PathBuf,
    pub(crate) state_dir: Option<PathBuf>,
    pub(crate) artifact_dir: Option<PathBuf>,
    pub(crate) home: Option<PathBuf>,
    pub(crate) critic_routes: BTreeMap<String, String>,
    pub(crate) editor: Option<String>,
    pub(crate) adapters: AdapterOverrides,
    pub(crate) debug: bool,
}

pub(crate) fn parse_args<I>(args: I) -> Result<CliArgs>
where
    I: IntoIterator<Item = String>,
{
    let mut iter = args.into_iter();
    let _bin = iter.next();

    let mut fixture = None;
    let mut include_gemini = false;
    let mut intent = None;
    let mut drafts = Vec::new();
    let mut synthesize_from = None;
    let mut project = PathBuf::from(".");
    let mut output = None;
    let mut state_dir = None;
    let mut artifact_dir = None;
    let mut home = None;
    let mut critic_routes = BTreeMap::new();
    let mut editor = None;
    let mut adapters = AdapterOverrides::default();
    let mut debug = false;

    while let Some(arg) = iter.next() {
        let take_value = |flag: &str, it: &mut I::IntoIter| -> Result<String> {
            it.next()
                .ok_or_else(|| anyhow::anyhow!("missing value for {flag}"))
        };
        match arg.as_str() {
            "--fixture" => fixture = Some(PathBuf::from(take_value("--fixture", &mut iter)?)),
            "--gemini" => include_gemini = true,
            "--intent" => intent = Some(PathBuf::from(take_value("--intent", &mut iter)?)),
            "--draft" => {
                let raw = take_value("--draft", &mut iter)?;
                drafts.push(parse_draft_spec(&raw)?);
            }
            "--synthesize-from" => {
                synthesize_from = Some(PathBuf::from(take_value("--synthesize-from", &mut iter)?));
            }
            "--project" => project = PathBuf::from(take_value("--project", &mut iter)?),
            "--output" => output = Some(PathBuf::from(take_value("--output", &mut iter)?)),
            "--state-dir" => state_dir = Some(PathBuf::from(take_value("--state-dir", &mut iter)?)),
            "--artifact-dir" => {
                artifact_dir = Some(PathBuf::from(take_value("--artifact-dir", &mut iter)?));
            }
            "--home" => home = Some(PathBuf::from(take_value("--home", &mut iter)?)),
            "--critic-route" => {
                let raw = take_value("--critic-route", &mut iter)?;
                let (author, spec) = parse_critic_route(&raw)?;
                critic_routes.insert(author, spec);
            }
            "--editor" | "--editor-route" => {
                editor = Some(take_value(&arg, &mut iter)?);
            }
            "--codex-program" => {
                adapters.codex_program = Some(take_value("--codex-program", &mut iter)?);
            }
            "--codex-home" => {
                adapters.codex_home = Some(take_value("--codex-home", &mut iter)?);
            }
            "--app-server-program" => {
                adapters.app_server_program = Some(take_value("--app-server-program", &mut iter)?);
            }
            "--claude-program" => {
                adapters.claude_program = Some(take_value("--claude-program", &mut iter)?);
            }
            "--agy-program" => {
                adapters.agy_program = Some(take_value("--agy-program", &mut iter)?);
            }
            "--debug" => debug = true,
            "--help" | "-h" => {
                bail!("{}", usage());
            }
            other => bail!("unknown argument {other:?}\n\n{}", usage()),
        }
    }

    let output = output.ok_or_else(|| anyhow::anyhow!("--output <path> is required"))?;
    let input_modes = usize::from(fixture.is_some())
        + usize::from(intent.is_some() || !drafts.is_empty())
        + usize::from(synthesize_from.is_some());
    ensure!(
        input_modes == 1,
        "specify exactly one input mode: --fixture <dir>, --intent <file> --draft <author>=<file>..., or --synthesize-from <bundle.json>"
    );
    if intent.is_some() || !drafts.is_empty() {
        ensure!(
            intent.is_some(),
            "--intent <file> is required when passing --draft"
        );
        ensure!(
            drafts.len() >= 2,
            "at least two --draft <author>=<file> flags are required"
        );
    }

    Ok(CliArgs {
        fixture,
        include_gemini,
        intent,
        drafts,
        synthesize_from,
        project,
        output,
        state_dir,
        artifact_dir,
        home,
        critic_routes,
        editor,
        adapters,
        debug,
    })
}

pub(crate) fn usage() -> &'static str {
    "Usage: sprint_plan --output <FILE> [INPUT] [OPTIONS]\n\
     \n\
     Inputs (choose one):\n\
       --fixture <DIR>               Fixture directory with provenance.json\n\
       --intent <FILE> --draft <AUTHOR>=<FILE> [--draft ...]\n\
       --synthesize-from <BUNDLE>    Reuse captured drafts, reviews, and interview questions for one fresh synthesis turn\n\
     \n\
     Options:\n\
       --gemini                      Include optional gemini draft from --fixture\n\
       --project <DIR>               Source project root copied into clean scratch workdir (default: .)\n\
       --state-dir <DIR>             Harness session/run store directory (kept outside scratch workdir)\n\
       --artifact-dir <DIR>          Save submitted prompts, routes, observed reads, and bundle.json\n\
       --home <DIR>                  Home directory containing .agent/config.json (default: $HOME)\n\
       --critic-route <AUTHOR>=<SPEC> Override route for a critic lane (provider[:model] or role:<name>)\n\
       --editor <SPEC>               Editor lane or route override\n\
       --codex-program <PATH>        Override Codex CLI binary\n\
       --codex-home <DIR>            Override CODEX_HOME\n\
       --app-server-program <PATH>   Override Codex app-server CLI binary\n\
       --claude-program <PATH>       Override Claude CLI binary\n\
       --agy-program <PATH>          Override Antigravity CLI binary\n\
       --debug                       Print workflow scope assignments and turn diagnostics to stderr"
}
