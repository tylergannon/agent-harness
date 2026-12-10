//! Command-line flags.
//!
//! The Go command parses flags with cobra and pflag. Their syntax differs
//! from clap's defaults in ways users can observe: flags stop at the first
//! positional argument, a string flag takes the next argument even when it
//! begins with `-`, booleans accept only `--flag=value`, repeated flags keep
//! the last value, and diagnostics have pflag's wording.
//!
//! [`lex`] reproduces pflag's tokenizer and diagnostics, in pflag's order.
//! It produces canonical tokens, `--name=value` for each flag followed by
//! `--` and the positional arguments, which clap then parses against the
//! schema in [`command`].

use std::collections::BTreeSet;

use agent_harness::go_quote;
use agent_harness::selection::{Policy, PolicyFlag};
use clap::parser::ValueSource;
use clap::{Arg, ArgAction, ArgMatches, Command};

use crate::goflags::{parse_bool, parse_duration};

#[derive(Clone, Copy, PartialEq, Eq)]
enum Kind {
    String,
    Bool,
    Duration,
}

struct Spec {
    name: &'static str,
    short: Option<char>,
    kind: Kind,
    default: &'static str,
}

const fn spec(name: &'static str, kind: Kind, default: &'static str) -> Spec {
    Spec {
        name,
        short: None,
        kind,
        default,
    }
}

const FLAGS: [Spec; 27] = [
    spec("state-dir", Kind::String, ""),
    spec("resume", Kind::String, ""),
    spec("fork", Kind::String, ""),
    spec("steer-file", Kind::String, ""),
    spec("close", Kind::String, ""),
    spec("workdir", Kind::String, "."),
    spec("provider", Kind::String, ""),
    spec("model", Kind::String, ""),
    spec("router", Kind::String, ""),
    spec("api-key-env", Kind::String, ""),
    spec("role", Kind::String, ""),
    spec("create-config", Kind::Bool, "false"),
    spec("explain", Kind::Bool, "false"),
    spec("mode", Kind::String, ""),
    spec("harness-args", Kind::String, ""),
    spec("effort", Kind::String, ""),
    spec("timeout", Kind::Duration, "20m0s"),
    spec("output-schema", Kind::String, ""),
    spec("codex-sandbox", Kind::String, "read-only"),
    spec("claude-permission", Kind::String, "default"),
    spec("claude-text-only", Kind::Bool, "false"),
    spec("pi-tools", Kind::String, "none"),
    spec("agy-mode", Kind::String, ""),
    spec("agy-sandbox", Kind::Bool, "false"),
    spec("agy-skip-tool-approval", Kind::Bool, "false"),
    Spec {
        name: "help",
        short: Some('h'),
        kind: Kind::Bool,
        default: "false",
    },
    Spec {
        name: "version",
        short: Some('v'),
        kind: Kind::Bool,
        default: "false",
    },
];

fn lookup(name: &str) -> Option<&'static Spec> {
    FLAGS.iter().find(|f| f.name == name)
}

fn lookup_short(c: char) -> Option<&'static Spec> {
    FLAGS.iter().find(|f| f.short == Some(c))
}

/// Quotes a character as Go's `%q` verb does for a rune.
fn quote_rune(c: char) -> String {
    match c {
        '\'' => r"'\''".to_owned(),
        '"' => "'\"'".to_owned(),
        _ => {
            let quoted = go_quote(&c.to_string());
            format!("'{}'", &quoted[1..quoted.len() - 1])
        }
    }
}

/// Checks a value as pflag's `Set` would, with pflag's error text.
fn check_value(spec: &Spec, value: &str) -> Result<(), String> {
    let result = match spec.kind {
        Kind::String => Ok(()),
        Kind::Bool => parse_bool(value).map(drop),
        Kind::Duration => parse_duration(value).map(drop),
    };
    result.map_err(|err| {
        let flag = match spec.short {
            Some(short) => format!("-{short}, --{}", spec.name),
            None => format!("--{}", spec.name),
        };
        format!(
            "invalid argument {} for {} flag: {err}",
            go_quote(value),
            go_quote(&flag)
        )
    })
}

/// Splits arguments into flag assignments and positional arguments with
/// pflag's rules, returning canonical tokens for clap.
pub(crate) fn lex(args: &[String]) -> Result<Vec<String>, String> {
    let mut tokens = Vec::new();
    let mut set = |spec: &Spec, value: String| -> Result<(), String> {
        check_value(spec, &value)?;
        tokens.push(format!("--{}={value}", spec.name));
        Ok(())
    };
    let mut rest = args.iter();
    let mut positional: Vec<String> = Vec::new();
    while let Some(arg) = rest.next() {
        if arg.len() < 2 || !arg.starts_with('-') {
            positional.push(arg.clone());
            positional.extend(rest.by_ref().cloned());
            break;
        }
        if let Some(long) = arg.strip_prefix("--") {
            if long.is_empty() {
                positional.extend(rest.by_ref().cloned());
                break;
            }
            if long.starts_with(['-', '=']) {
                return Err(format!("bad flag syntax: {arg}"));
            }
            let (name, inline) = match long.split_once('=') {
                Some((name, value)) => (name, Some(value)),
                None => (long, None),
            };
            let spec = lookup(name).ok_or_else(|| format!("unknown flag: --{name}"))?;
            let value = match (inline, spec.kind) {
                (Some(value), _) => value.to_owned(),
                (None, Kind::Bool) => "true".to_owned(),
                (None, _) => rest
                    .next()
                    .cloned()
                    .ok_or_else(|| format!("flag needs an argument: {arg}"))?,
            };
            set(spec, value)?;
            continue;
        }
        // A run of shorthands; each is reported with the text that remains.
        let mut shorts = &arg[1..];
        while let Some(c) = shorts.chars().next() {
            let after = &shorts[c.len_utf8()..];
            let spec = lookup_short(c)
                .ok_or_else(|| format!("unknown shorthand flag: {} in -{shorts}", quote_rune(c)))?;
            let value = if let Some(value) = after.strip_prefix('=').filter(|v| !v.is_empty()) {
                shorts = "";
                value.to_owned()
            } else if spec.kind == Kind::Bool {
                shorts = after;
                "true".to_owned()
            } else if !after.is_empty() {
                shorts = "";
                after.to_owned()
            } else {
                shorts = "";
                rest.next()
                    .cloned()
                    .ok_or_else(|| format!("flag needs an argument: {} in -{c}", quote_rune(c)))?
            };
            set(spec, value)?;
        }
    }
    tokens.push("--".to_owned());
    tokens.extend(positional);
    Ok(tokens)
}

/// The flag schema.
pub(crate) fn command() -> Command {
    let mut cmd = Command::new("agent")
        .no_binary_name(true)
        .disable_help_flag(true)
        .disable_version_flag(true)
        .args_override_self(true)
        .arg(
            Arg::new("prompt")
                .num_args(0..)
                .trailing_var_arg(true)
                .allow_hyphen_values(true)
                .action(ArgAction::Append),
        );
    for spec in &FLAGS {
        let mut arg = Arg::new(spec.name)
            .long(spec.name)
            .num_args(1)
            .require_equals(true)
            .allow_hyphen_values(true)
            .default_value(spec.default)
            .action(ArgAction::Set);
        if let Some(short) = spec.short {
            arg = arg.short(short);
        }
        arg = match spec.kind {
            Kind::String => arg,
            Kind::Bool => arg.value_parser(parse_bool),
            Kind::Duration => arg.value_parser(parse_duration),
        };
        cmd = cmd.arg(arg);
    }
    cmd
}

/// Parsed options, mirroring the Go command's `options`.
#[derive(Debug, Clone)]
pub(crate) struct Options {
    pub(crate) state_dir: String,
    pub(crate) resume: String,
    pub(crate) fork: String,
    pub(crate) steer_file: String,
    pub(crate) close: String,
    pub(crate) workdir: String,
    pub(crate) provider: String,
    pub(crate) model: String,
    pub(crate) router: String,
    pub(crate) api_key_env: String,
    pub(crate) role: String,
    pub(crate) create_config: bool,
    pub(crate) explain: bool,
    pub(crate) mode: String,
    pub(crate) output_schema: String,
    pub(crate) harness_args: String,
    pub(crate) effort: String,
    pub(crate) timeout_ns: i64,
    pub(crate) help: bool,
    pub(crate) version: bool,
    pub(crate) policy: Policy,
    /// The names of the flags given on the command line.
    pub(crate) set: BTreeSet<&'static str>,
    pub(crate) args: Vec<String>,
}

impl Options {
    pub(crate) fn is_set(&self, name: &str) -> bool {
        self.set.contains(name)
    }

    /// The legacy permission flags that were given.
    pub(crate) fn policy_flags(&self) -> BTreeSet<PolicyFlag> {
        PolicyFlag::ALL
            .into_iter()
            .filter(|f| self.is_set(f.name()))
            .collect()
    }

    /// A string flag's value by name.
    pub(crate) fn string(&self, name: &str) -> &str {
        match name {
            "state-dir" => &self.state_dir,
            "resume" => &self.resume,
            "fork" => &self.fork,
            "steer-file" => &self.steer_file,
            "close" => &self.close,
            "workdir" => &self.workdir,
            "provider" => &self.provider,
            "model" => &self.model,
            "router" => &self.router,
            "api-key-env" => &self.api_key_env,
            "role" => &self.role,
            _ => "",
        }
    }
}

/// Parses arguments with pflag syntax and diagnostics.
pub(crate) fn parse(args: &[String]) -> Result<Options, String> {
    let tokens = lex(args)?;
    let m = command()
        .try_get_matches_from(tokens)
        .map_err(|err| err.to_string())?;
    let s = |name: &str| m.get_one::<String>(name).cloned().unwrap_or_default();
    let b = |name: &str| m.get_one::<bool>(name).copied().unwrap_or_default();
    let set = FLAGS
        .iter()
        .filter(|f| m.value_source(f.name) == Some(ValueSource::CommandLine))
        .map(|f| f.name)
        .collect();
    Ok(Options {
        state_dir: s("state-dir"),
        resume: s("resume"),
        fork: s("fork"),
        steer_file: s("steer-file"),
        close: s("close"),
        workdir: s("workdir"),
        provider: s("provider"),
        model: s("model"),
        router: s("router"),
        api_key_env: s("api-key-env"),
        role: s("role"),
        create_config: b("create-config"),
        explain: b("explain"),
        mode: s("mode"),
        output_schema: s("output-schema"),
        harness_args: s("harness-args"),
        effort: s("effort"),
        timeout_ns: m.get_one::<i64>("timeout").copied().unwrap_or_default(),
        help: b("help"),
        version: b("version"),
        policy: Policy {
            codex_sandbox: s("codex-sandbox"),
            claude_permission: s("claude-permission"),
            claude_text_only: b("claude-text-only"),
            pi_tools: s("pi-tools"),
            agy_mode: s("agy-mode"),
            agy_sandbox: b("agy-sandbox"),
            agy_skip_tool_approval: b("agy-skip-tool-approval"),
        },
        set,
        args: prompt_args(&m),
    })
}

fn prompt_args(m: &ArgMatches) -> Vec<String> {
    m.get_many::<String>("prompt")
        .map(|v| v.cloned().collect())
        .unwrap_or_default()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn p(args: &[&str]) -> Result<Options, String> {
        parse(&args.iter().map(|s| (*s).to_owned()).collect::<Vec<_>>())
    }

    fn e(args: &[&str]) -> String {
        p(args).expect_err("rejected")
    }

    #[test]
    fn schema_is_valid() {
        command().debug_assert();
    }

    #[test]
    fn pflag_diagnostics() {
        assert_eq!(e(&["--bogus=1"]), "unknown flag: --bogus");
        assert_eq!(e(&["-x"]), "unknown shorthand flag: 'x' in -x");
        assert_eq!(e(&["-hx"]), "unknown shorthand flag: 'x' in -x");
        assert_eq!(e(&["-xh"]), "unknown shorthand flag: 'x' in -xh");
        assert_eq!(e(&["-h -v"]), "unknown shorthand flag: ' ' in - -v");
        assert_eq!(e(&["--=x"]), "bad flag syntax: --=x");
        assert_eq!(e(&["---x"]), "bad flag syntax: ---x");
        assert_eq!(e(&["--model"]), "flag needs an argument: --model");
        assert_eq!(
            e(&["--explain=yes"]),
            r#"invalid argument "yes" for "--explain" flag: strconv.ParseBool: parsing "yes": invalid syntax"#
        );
        assert_eq!(
            e(&["--help=yes"]),
            r#"invalid argument "yes" for "-h, --help" flag: strconv.ParseBool: parsing "yes": invalid syntax"#
        );
        assert_eq!(
            e(&["--timeout", "1q"]),
            r#"invalid argument "1q" for "--timeout" flag: time: unknown unit "q" in duration "1q""#
        );
        assert_eq!(e(&["--bogus", "--help"]), "unknown flag: --bogus");
    }

    #[test]
    fn values_follow_pflag() {
        let o = p(&["--model", "--explain"]).expect("hyphen value");
        assert_eq!(o.model, "--explain");
        assert!(!o.explain);
        let o = p(&["--model", "a", "--model=b", "x", "--explain"]).expect("last wins");
        assert_eq!(o.model, "b");
        assert_eq!(o.args, ["x", "--explain"]);
        let o = p(&["--explain", "false"]).expect("bool takes no separate value");
        assert!(o.explain);
        assert_eq!(o.args, ["false"]);
        let o = p(&["--explain=false", "--model="]).expect("explicit values");
        assert!(!o.explain && o.is_set("explain") && o.is_set("model"));
        assert_eq!(p(&["-"]).expect("dash").args, ["-"]);
        assert_eq!(p(&["--", "-x"]).expect("terminator").args, ["-x"]);
        assert_eq!(p(&["--model", "--", "x"]).expect("value").args, ["x"]);
        let o = p(&["-hv"]).expect("shorthands");
        assert!(o.help && o.version);
        assert!(p(&["-h=0"]).expect("short value").is_set("help"));
        assert_eq!(p(&[]).expect("defaults").timeout_ns, 1_200_000_000_000);
        assert_eq!(p(&[]).expect("defaults").workdir, ".");
        assert!(p(&[]).expect("defaults").set.is_empty());
    }
}
