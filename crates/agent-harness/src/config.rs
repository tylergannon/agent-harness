//! The home configuration file, `~/.agent/config.json`.
//!
//! The file is always read from the home directory, independently of the
//! state root. It is decoded strictly (see [`DecodeError`]) and then
//! validated with the same checks, in the same section order, as the Go
//! harness.

use std::collections::BTreeMap;
use std::ffi::OsString;
use std::fmt;
use std::fs::{self, DirBuilder, File};
use std::io::{self, Read as _, Write as _};
use std::os::unix::fs::DirBuilderExt as _;
use std::path::{Path, PathBuf};

use crate::catalog;
pub use crate::decode::DecodeError;
use crate::gotext::{clean_path, path_error, quote};
use crate::policy::{Access, ToolFilter};
use crate::router::Router;

/// The starter configuration, byte-for-byte as the Go harness writes it.
pub const STARTER_JSON: &str = r#"{
  "default": "sol",
  "providers": {
    "agy": "gemini-4-neon-low",
    "claude": "sonnet",
    "codex": "sol",
    "codex-app-server": "sol",
    "pi": "deepseek-flash"
  },
  "callers": {
    "claude": "sol",
    "codex": "opus"
  },
  "roles": {
    "df-sprint-plan/claude": {
      "model": "fable"
    },
    "df-sprint-plan/codex": {
      "model": "sol"
    }
  },
  "aliases": {},
  "router": "diffusion",
  "routers": {
    "diffusion": {
      "baseURL": "https://router.diffusion.io/v1",
      "apiKeyEnv": "DIFFUSION_API_KEY"
    }
  }
}
"#;

/// What `--create-config` reports after creating the file, after the path.
pub const CREATED_SUMMARY: &str = "Shell default: sol. Configured defaults for Codex, Claude, Antigravity, and Pi. Planner roles: fable and sol. Pi router: diffusion.";

/// User defaults for fresh selections.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct UserConfig {
    /// The shell default model (`default`).
    pub default: String,
    /// The top-level filesystem access default (`access`), empty for built-in `full`.
    pub access: String,
    /// Default models by provider (`providers`).
    pub providers: BTreeMap<String, String>,
    /// Default models by detected caller (`callers`).
    pub callers: BTreeMap<String, String>,
    /// Named model, effort, access, and tool selections (`roles`).
    pub roles: BTreeMap<String, RoleConfig>,
    /// Native model pins by family (`aliases`).
    pub aliases: BTreeMap<String, String>,
    /// The default Pi router name (`router`).
    pub router: String,
    /// Named Pi routers (`routers`).
    pub routers: BTreeMap<String, Router>,
}

/// A named role profile with optional model, effort, access, and tool filter.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct RoleConfig {
    /// The model shorthand or native ID, empty to inherit normal selection.
    pub model: String,
    /// The reasoning effort, empty for the provider default.
    pub effort: String,
    /// The filesystem access level, empty to inherit config/built-in default.
    pub access: String,
    /// Optional profile tool filter (`allow` or `deny`).
    pub tools: Option<ToolFilter>,
}

/// The providers a selection may name.
pub const PROVIDERS: [&str; 5] = ["codex", "codex-app-server", "claude", "agy", "pi"];

/// Reports whether `provider` is a supported provider name.
pub fn valid_provider(provider: &str) -> bool {
    PROVIDERS.contains(&provider)
}

/// Why the home directory is unknown.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct HomeError;

impl fmt::Display for HomeError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("$HOME is not defined")
    }
}

impl std::error::Error for HomeError {}

/// Returns the home directory from the value of `HOME`, which must be set
/// and nonempty.
pub fn home_dir(home: Option<OsString>) -> Result<PathBuf, HomeError> {
    match home {
        Some(home) if !home.is_empty() => Ok(PathBuf::from(home)),
        _ => Err(HomeError),
    }
}

/// Returns `HOME/.agent/config.json`, lexically cleaned as Go's
/// `filepath.Join` does.
pub fn config_path(home: &Path) -> PathBuf {
    clean_path(&home.join(".agent").join("config.json"))
}

/// Why the configuration could not be loaded.
#[derive(Debug)]
pub enum LoadError {
    /// The file exists but could not be opened or read.
    Io {
        /// The failing operation, `open` or `read`.
        op: &'static str,
        /// The configuration path.
        path: PathBuf,
        /// The underlying error.
        source: io::Error,
    },
    /// The file is not a well-formed configuration document.
    Decode {
        /// The configuration path.
        path: PathBuf,
        /// The decoder's error.
        source: DecodeError,
    },
    /// The document decoded but a value is invalid.
    Invalid {
        /// The configuration path.
        path: PathBuf,
        /// The validation error.
        source: ValidationError,
    },
}

impl fmt::Display for LoadError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Io { op, path, source } => f.write_str(&path_error(op, path, source)),
            Self::Decode { path, source } => write!(f, "{}: {source}", path.display()),
            Self::Invalid { path, source } => write!(f, "{}: {source}", path.display()),
        }
    }
}

impl std::error::Error for LoadError {
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        match self {
            Self::Io { source, .. } => Some(source),
            Self::Decode { source, .. } => Some(source),
            Self::Invalid { source, .. } => Some(source),
        }
    }
}

/// A configuration value the harness rejects. The text matches Go.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ValidationError(String);

impl fmt::Display for ValidationError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.0)
    }
}

impl std::error::Error for ValidationError {}

/// Returns an error unless `name` is nonblank and free of whitespace.
pub(crate) fn validate_name(field: &str, name: &str) -> Result<(), ValidationError> {
    if name.is_empty() || catalog::has_invalid_name_char(name) {
        return Err(ValidationError(format!(
            "{field} must be nonblank and contain no whitespace"
        )));
    }
    Ok(())
}

impl UserConfig {
    /// The starter configuration written by [`create`].
    pub fn starter() -> Self {
        match crate::decode::decode(STARTER_JSON.as_bytes()) {
            Ok(config) => config,
            Err(err) => unreachable!("the starter configuration is valid: {err}"),
        }
    }

    /// Decodes and validates a configuration document. A `null` document
    /// and an invalid value are both errors.
    pub fn parse(data: &[u8]) -> Result<Self, ParseError> {
        let config = crate::decode::decode(data).map_err(ParseError::Decode)?;
        config.validate().map_err(ParseError::Invalid)?;
        Ok(config)
    }

    /// Checks names, routes, and routers.
    ///
    /// Sections are checked in Go's order. Within a section Go visits map
    /// entries in random order; this checks them in sorted order, so a
    /// document with several defects reports the first by name.
    pub fn validate(&self) -> Result<(), ValidationError> {
        for (name, target) in &self.aliases {
            let field = format!("aliases[{}]", quote(name));
            let Some(m) = catalog::family(name, "") else {
                return Err(ValidationError(format!(
                    "{field} must name an unversioned built-in family"
                )));
            };
            if catalog::alias(target).is_some()
                || catalog::native_provider(target) != Some(m.provider.as_str())
            {
                return Err(ValidationError(format!(
                    "{field} must pin a native {} model ID",
                    m.provider
                )));
            }
            validate_name(&field, target)?;
        }
        for (provider, name) in &self.providers {
            if !valid_provider(provider) {
                return Err(ValidationError(format!(
                    "providers[{}] is not a supported provider",
                    quote(provider)
                )));
            }
            validate_name(&format!("providers[{}]", quote(provider)), name)?;
        }
        for (caller, name) in &self.callers {
            if caller != "claude" && caller != "codex" {
                return Err(ValidationError(format!(
                    "callers[{}] is not a supported caller",
                    quote(caller)
                )));
            }
            validate_name(&format!("callers[{}]", quote(caller)), name)?;
        }
        for (name, role) in &self.roles {
            validate_name("role name", name)?;
            if !role.model.is_empty() {
                validate_name(&format!("roles[{}].model", quote(name)), &role.model)?;
            }
            if !role.effort.is_empty() {
                validate_name(&format!("roles[{}].effort", quote(name)), &role.effort)?;
            }
            if !role.access.is_empty() {
                Access::parse(&role.access)
                    .map_err(|e| ValidationError(format!("roles[{}].access: {e}", quote(name))))?;
            }
            if let Some(tools) = &role.tools {
                tools
                    .validate(&format!("roles[{}].tools", quote(name)))
                    .map_err(ValidationError)?;
            }
        }
        if !self.default.is_empty() {
            validate_name("default", &self.default)?;
        }
        if !self.access.is_empty() {
            Access::parse(&self.access).map_err(|e| ValidationError(format!("access: {e}")))?;
        }
        for (name, router) in &self.routers {
            validate_name("router name", name)?;
            if let Err(err) = router.validate() {
                return Err(ValidationError(format!("routers[{}].{err}", quote(name))));
            }
        }
        if !self.router.is_empty()
            && self.router != "diffusion"
            && !self.routers.contains_key(&self.router)
        {
            return Err(ValidationError(format!(
                "router {} has no entry in routers",
                quote(&self.router)
            )));
        }
        Ok(())
    }
}

/// Why a configuration document was rejected.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ParseError {
    /// The document is malformed.
    Decode(DecodeError),
    /// A value is invalid.
    Invalid(ValidationError),
}

impl fmt::Display for ParseError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Decode(err) => err.fmt(f),
            Self::Invalid(err) => err.fmt(f),
        }
    }
}

impl std::error::Error for ParseError {
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        match self {
            Self::Decode(err) => Some(err),
            Self::Invalid(err) => Some(err),
        }
    }
}

/// Loads the configuration at `path`. A missing file is the empty
/// configuration.
pub fn load(path: &Path) -> Result<UserConfig, LoadError> {
    let io_error = |op, source| LoadError::Io {
        op,
        path: path.to_owned(),
        source,
    };
    let mut file = match File::open(path) {
        Ok(file) => file,
        Err(err) if err.kind() == io::ErrorKind::NotFound => return Ok(UserConfig::default()),
        Err(err) => return Err(io_error("open", err)),
    };
    let mut data = Vec::new();
    file.read_to_end(&mut data)
        .map_err(|err| io_error("read", err))?;
    UserConfig::parse(&data).map_err(|err| match err {
        ParseError::Decode(source) => LoadError::Decode {
            path: path.to_owned(),
            source,
        },
        ParseError::Invalid(source) => LoadError::Invalid {
            path: path.to_owned(),
            source,
        },
    })
}

/// The result of [`create`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Created {
    /// The starter file was published at this path.
    New(PathBuf),
    /// A file, directory, or link already occupied the path; it was not
    /// changed.
    Existing(PathBuf),
}

impl fmt::Display for Created {
    /// The message `--create-config` prints, without a final newline.
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::New(path) => write!(f, "Created {}\n{CREATED_SUMMARY}", path.display()),
            Self::Existing(path) => write!(f, "Config already exists at {}", path.display()),
        }
    }
}

/// An operating-system failure while creating the configuration.
#[derive(Debug)]
pub struct CreateError {
    op: &'static str,
    path: PathBuf,
    source: io::Error,
}

impl CreateError {
    fn new(op: &'static str, path: &Path, source: io::Error) -> Self {
        Self {
            op,
            path: path.to_owned(),
            source,
        }
    }

    /// The failing operation, such as `mkdir` or `link`.
    pub fn op(&self) -> &str {
        self.op
    }

    /// The path the operation failed on.
    pub fn path(&self) -> &Path {
        &self.path
    }
}

impl fmt::Display for CreateError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&path_error(self.op, &self.path, &self.source))
    }
}

impl std::error::Error for CreateError {
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        Some(&self.source)
    }
}

/// Writes the starter configuration to `path` without replacing anything
/// already there.
///
/// The directory is created with mode 0700 and the file with mode 0600. The
/// complete, synced file is published with a hard link, which fails rather
/// than replacing a file published concurrently; the temporary name is then
/// removed and the directory synced.
pub fn create(path: &Path) -> Result<Created, CreateError> {
    match fs::symlink_metadata(path) {
        Ok(_) => return Ok(Created::Existing(path.to_owned())),
        Err(err) if err.kind() == io::ErrorKind::NotFound => {}
        Err(err) => return Err(CreateError::new("lstat", path, err)),
    }
    let dir = path.parent().unwrap_or(Path::new("."));
    DirBuilder::new()
        .recursive(true)
        .mode(0o700)
        .create(dir)
        .map_err(|err| CreateError::new("mkdir", dir, err))?;
    let mut temp = tempfile::Builder::new()
        .prefix(".config-")
        .tempfile_in(dir)
        .map_err(|err| CreateError::new("open", &dir.join(".config-*"), err))?;
    temp.write_all(STARTER_JSON.as_bytes())
        .and_then(|()| temp.as_file().sync_all())
        .map_err(|err| CreateError::new("write", temp.path(), err))?;
    let linked = fs::hard_link(temp.path(), path);
    // The temporary name is removed whether or not the link succeeded.
    let temp_path = temp.path().to_owned();
    temp.close()
        .map_err(|err| CreateError::new("remove", &temp_path, err))?;
    match linked {
        Ok(()) => {}
        Err(err) if err.kind() == io::ErrorKind::AlreadyExists => {
            return Ok(Created::Existing(path.to_owned()));
        }
        Err(err) => return Err(CreateError::new("link", path, err)),
    }
    File::open(dir)
        .and_then(|d| d.sync_all())
        .map_err(|err| CreateError::new("sync", dir, err))?;
    Ok(Created::New(path.to_owned()))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::PermissionsExt as _;

    fn invalid(json: &str) -> String {
        match UserConfig::parse(json.as_bytes()) {
            Err(ParseError::Invalid(err)) => err.to_string(),
            other => panic!("{json}: {other:?}"),
        }
    }

    #[test]
    fn starter_matches_go_order_and_is_valid() {
        let starter = UserConfig::starter();
        assert_eq!(starter.default, "sol");
        assert_eq!(starter.routers["diffusion"], Router::diffusion());
        assert!(starter.validate().is_ok());
        assert_eq!(STARTER_JSON.len(), 553);
    }

    #[test]
    fn validation_messages_match_go() {
        assert_eq!(
            invalid(r#"{"aliases":{"nope":"gpt-5"}}"#),
            r#"aliases["nope"] must name an unversioned built-in family"#
        );
        assert_eq!(
            invalid(r#"{"providers":{"openai":"x"}}"#),
            r#"providers["openai"] is not a supported provider"#
        );
        assert_eq!(
            invalid(r#"{"callers":{"agy":"x"}}"#),
            r#"callers["agy"] is not a supported caller"#
        );
        assert_eq!(
            invalid(r#"{"roles":{"r":{"model":"a b"}}}"#),
            r#"roles["r"].model must be nonblank and contain no whitespace"#
        );
        assert_eq!(
            invalid(r#"{"default":" "}"#),
            "default must be nonblank and contain no whitespace"
        );
        assert_eq!(
            invalid(r#"{"routers":{"x":{"baseURL":"http://example.com","apiKeyEnv":"K"}}}"#),
            r#"routers["x"].baseURL requires HTTPS or loopback HTTP"#
        );
        assert_eq!(
            invalid(r#"{"router":"missing"}"#),
            r#"router "missing" has no entry in routers"#
        );
        assert!(UserConfig::parse(br#"{"router":"diffusion","default":""}"#).is_ok());
        assert!(
            UserConfig::parse(
                br#"{"access":"workspace","roles":{"reviewer":{"access":"read-only"},"reader":{"model":"sonnet","access":"full","tools":{"allow":["Read","Glob","Grep"]}},"no-bash":{"model":"sonnet","tools":{"deny":["Bash"]}},"empty":{"tools":{"allow":[]}}}}"#
            )
            .is_ok()
        );
        assert_eq!(
            invalid(r#"{"access":"unsafe"}"#),
            r#"access: invalid access "unsafe" (choose full, workspace or read-only)"#
        );
        assert_eq!(
            invalid(r#"{"roles":{"r":{"access":"plan"}}}"#),
            r#"roles["r"].access: invalid access "plan" (choose full, workspace or read-only)"#
        );
        assert_eq!(
            invalid(r#"{"roles":{"r":{"tools":{"allow":["Read",""]}}}}"#),
            r#"roles["r"].tools.allow[1] must be a nonempty tool name"#
        );
        assert_eq!(
            invalid(r#"{"roles":{"r":{"tools":{"deny":["  "]}}}}"#),
            r#"roles["r"].tools.deny[0] must be a nonempty tool name"#
        );
    }

    #[test]
    fn create_publishes_once_with_private_modes() {
        let home = tempfile::tempdir().expect("tempdir");
        let path = config_path(home.path());
        assert_eq!(create(&path).expect("create"), Created::New(path.clone()));
        assert_eq!(fs::read_to_string(&path).expect("read"), STARTER_JSON);
        let mode = |p: &Path| fs::metadata(p).expect("stat").permissions().mode() & 0o777;
        assert_eq!(mode(&path), 0o600);
        assert_eq!(mode(path.parent().expect("dir")), 0o700);
        fs::write(&path, "{}").expect("edit");
        assert_eq!(
            create(&path).expect("again"),
            Created::Existing(path.clone())
        );
        assert_eq!(fs::read_to_string(&path).expect("read"), "{}");
        let names: Vec<_> = fs::read_dir(path.parent().expect("dir"))
            .expect("list")
            .map(|e| e.expect("entry").file_name())
            .collect();
        assert_eq!(names, ["config.json"]);
    }

    #[test]
    fn load_treats_missing_as_empty_and_prefixes_errors() {
        let home = tempfile::tempdir().expect("tempdir");
        let path = config_path(home.path());
        assert_eq!(load(&path).expect("missing"), UserConfig::default());
        fs::create_dir_all(path.parent().expect("dir")).expect("mkdir");
        fs::write(&path, "null").expect("write");
        let err = load(&path).expect_err("null").to_string();
        assert_eq!(
            err,
            format!("{}: expected a configuration object", path.display())
        );
    }
}
