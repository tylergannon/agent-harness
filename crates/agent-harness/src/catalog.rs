//! The offline model catalog: family shorthands and native model IDs.
//!
//! The embedded data is generated from the shared model snapshot.

use std::collections::BTreeMap;
use std::fmt;
use std::sync::OnceLock;

use serde::Deserialize;

use crate::gotext::quote;

const CATALOG_JSON: &str = include_str!("../catalog/models.json");

/// A provider-native model selection.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct Model {
    /// The family shorthand, empty for a native ID outside the catalog.
    pub family: String,
    /// The family version, empty when unknown.
    pub version: String,
    /// The provider route.
    pub provider: String,
    /// The provider-native model ID.
    pub id: String,
    /// Whether the member lacks a verified current native target.
    pub historical: bool,
}

/// Where the embedded catalog came from.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
pub struct Provenance {
    /// The Go harness repository.
    pub repository: String,
    /// The full commit the catalog was exported from.
    pub commit: String,
    /// The Go package whose accessors produced it.
    pub package: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct ExportedCatalog {
    source: Provenance,
    families: Vec<ExportedFamily>,
    pi_fallbacks: Vec<PiFallback>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct ExportedFamily {
    name: String,
    latest: String,
    members: Vec<ExportedMember>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct ExportedMember {
    version: String,
    provider: String,
    id: String,
    #[serde(default)]
    historical: bool,
}

struct Family {
    latest: Model,
    versions: BTreeMap<String, Model>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct PiFallback {
    pub id: String,
    pub context_window: u64,
    pub max_output_tokens: u64,
    pub vision: bool,
}

struct Catalog {
    provenance: Provenance,
    pi_fallbacks: Vec<PiFallback>,
    families: BTreeMap<String, Family>,
}

fn catalog() -> &'static Catalog {
    static CATALOG: OnceLock<Catalog> = OnceLock::new();
    CATALOG.get_or_init(|| {
        let exported: ExportedCatalog = match serde_json::from_str(CATALOG_JSON) {
            Ok(exported) => exported,
            Err(err) => panic!("embedded model catalog is invalid: {err}"),
        };
        let families = exported
            .families
            .into_iter()
            .map(|family| {
                let versions: BTreeMap<String, Model> = family
                    .members
                    .into_iter()
                    .map(|m| {
                        let model = Model {
                            family: family.name.clone(),
                            version: m.version.clone(),
                            provider: m.provider,
                            id: m.id,
                            historical: m.historical,
                        };
                        (m.version, model)
                    })
                    .collect();
                let latest = match versions.get(&family.latest) {
                    Some(latest) => latest.clone(),
                    None => panic!("embedded model catalog has no latest {}", family.name),
                };
                (family.name, Family { latest, versions })
            })
            .collect();
        Catalog {
            provenance: exported.source,
            pi_fallbacks: exported.pi_fallbacks,
            families,
        }
    })
}

pub(crate) fn pi_fallback(id: &str) -> Option<&'static PiFallback> {
    catalog().pi_fallbacks.iter().find(|model| model.id == id)
}

/// Returns the provenance of the Go baseline for the embedded catalog.
pub fn provenance() -> &'static Provenance {
    &catalog().provenance
}

/// Returns the family names in sorted order.
pub fn families() -> impl Iterator<Item = &'static str> {
    catalog().families.keys().map(String::as_str)
}

/// Returns the newest member of a family, or the given version when nonempty.
pub fn family(name: &str, version: &str) -> Option<Model> {
    let family = catalog().families.get(name)?;
    if version.is_empty() {
        Some(family.latest.clone())
    } else {
        family.versions.get(version).cloned()
    }
}

/// Returns a family's members ordered by version string.
pub fn members(name: &str) -> Vec<Model> {
    catalog()
        .families
        .get(name)
        .map(|f| f.versions.values().cloned().collect())
        .unwrap_or_default()
}

/// Recognizes an unversioned or versioned shorthand. Claude shorthands may
/// also carry the `claude-` prefix.
pub fn alias(name: &str) -> Option<Model> {
    let families = &catalog().families;
    if let Some(short) = name.strip_prefix("claude-") {
        return families
            .get(short)
            .filter(|f| f.latest.provider == "claude")
            .map(|f| f.latest.clone());
    }
    if let Some(f) = families.get(name) {
        return Some(f.latest.clone());
    }
    // Try each split of `family-version` from the left, as Go does. An empty
    // version selects the newest member.
    let (first, mut version) = name.split_once('-')?;
    let mut family_name = first.to_owned();
    loop {
        if let Some(m) = family(&family_name, version) {
            return Some(m);
        }
        let (next, rest) = version.split_once('-')?;
        family_name = format!("{family_name}-{next}");
        version = rest;
    }
}

/// Infers the direct provider route from a recognized native ID prefix.
pub fn native_provider(id: &str) -> Option<&'static str> {
    if id.starts_with("claude-") {
        return Some("claude");
    }
    if id.starts_with("gemini-") {
        return Some("agy");
    }
    if id.starts_with("diffusion/") {
        return Some("pi");
    }
    if id.starts_with("gpt-") {
        return Some("codex");
    }
    ["o1", "o3", "o4"]
        .iter()
        .any(|n| id == *n || id.strip_prefix(n).is_some_and(|r| r.starts_with('-')))
        .then_some("codex")
}

/// Why a model name could not be resolved. The display text matches Go.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum CatalogError {
    /// The name is empty or contains whitespace or NUL.
    InvalidName,
    /// An Antigravity family has no verified current target.
    Historical {
        /// The requested family name.
        name: String,
    },
    /// The shorthand selects a provider other than the requested one.
    ProviderConflict {
        /// The requested shorthand.
        name: String,
        /// The shorthand's provider.
        selects: String,
        /// The requested provider.
        provider: String,
    },
    /// The name is not a shorthand and has no recognized native prefix.
    Ambiguous {
        /// The requested name.
        name: String,
    },
}

impl fmt::Display for CatalogError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::InvalidName => f.write_str("expected a model name without whitespace"),
            Self::Historical { name } => write!(
                f,
                "Antigravity alias {} has no verified current target; choose an exact ID from agy models or pin the family in aliases",
                quote(name)
            ),
            Self::ProviderConflict {
                name,
                selects,
                provider,
            } => write!(
                f,
                "model alias {} selects {selects}, conflicting with --provider {provider}",
                quote(name)
            ),
            Self::Ambiguous { name } => write!(
                f,
                "ambiguous model {}: choose --provider codex, codex-app-server, claude, agy, or pi, or select a configured --router",
                quote(name)
            ),
        }
    }
}

impl std::error::Error for CatalogError {}

pub(crate) fn has_invalid_name_char(name: &str) -> bool {
    name.contains([' ', '\t', '\r', '\n', '\0'])
}

/// Applies a per-family pin and an optional provider constraint.
///
/// An explicit provider passes other native IDs through for validation by
/// its adapter. Only a recognized shorthand is reserved to its own provider.
pub fn resolve(
    name: &str,
    provider: &str,
    pins: &BTreeMap<String, String>,
) -> Result<Model, CatalogError> {
    if name.is_empty() || has_invalid_name_char(name) {
        return Err(CatalogError::InvalidName);
    }
    if let Some(mut m) = alias(name) {
        let unversioned = name == m.family || name.strip_prefix("claude-") == Some(&m.family);
        if let Some(pin) = pins.get(&m.family).filter(|p| !p.is_empty())
            && unversioned
        {
            m.id.clone_from(pin);
            m.version.clear();
            m.historical = false;
            if let Some(member) = members(&m.family).into_iter().find(|v| v.id == *pin) {
                m.version = member.version;
                m.historical = member.historical;
            }
        }
        if m.historical && name == m.family {
            return Err(CatalogError::Historical {
                name: name.to_owned(),
            });
        }
        if !provider.is_empty()
            && provider != m.provider
            && !(provider == "codex-app-server" && m.provider == "codex")
        {
            return Err(CatalogError::ProviderConflict {
                name: name.to_owned(),
                selects: m.provider,
                provider: provider.to_owned(),
            });
        }
        if !provider.is_empty() {
            provider.clone_into(&mut m.provider);
        }
        return Ok(m);
    }
    let provider = if provider.is_empty() {
        native_provider(name).ok_or_else(|| CatalogError::Ambiguous {
            name: name.to_owned(),
        })?
    } else {
        provider
    };
    Ok(Model {
        provider: provider.to_owned(),
        id: name.to_owned(),
        ..Model::default()
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn route(
        name: &str,
        provider: &str,
        pins: &[(&str, &str)],
    ) -> Result<(String, String), String> {
        let pins = pins
            .iter()
            .map(|(k, v)| ((*k).to_owned(), (*v).to_owned()))
            .collect();
        resolve(name, provider, &pins)
            .map(|m| (m.id, m.provider))
            .map_err(|e| e.to_string())
    }

    #[test]
    fn provenance_is_pinned() {
        assert_eq!(
            provenance().commit,
            "f95cbfe626e60d25b74a05b9f74bbd0dce65decb"
        );
        assert_eq!(provenance().package, "go/modelcatalog");
        assert!(families().any(|f| f == "sonnet"));
    }

    #[test]
    fn resolves_shorthands_and_native_ids() {
        let ok = |id: &str, provider: &str| Ok((id.to_owned(), provider.to_owned()));
        let pins = [("sonnet", "claude-sonnet-4-5")];
        assert_eq!(
            route("sonnet", "", &pins),
            ok("claude-sonnet-4-5", "claude")
        );
        assert_eq!(
            route("claude-sonnet", "", &pins),
            ok("claude-sonnet-4-5", "claude")
        );
        assert_eq!(
            route("sonnet-4.6", "", &pins),
            ok("claude-sonnet-4-6", "claude")
        );
        assert_eq!(route("sonnet-", "", &[]), ok("claude-sonnet-5-5", "claude"));
        assert_eq!(
            route("claude-sonnet-5-5", "", &[]),
            ok("claude-sonnet-5-5", "claude")
        );
        assert_eq!(
            route("deepseek-flash-4.1", "", &[]),
            ok("diffusion/deepseek-4.1-flash", "pi")
        );
        assert_eq!(route("o3-mini", "", &[]), ok("o3-mini", "codex"));
        assert_eq!(route("astra", "", &[]), ok("gpt-6.3-astra", "codex"));
        assert_eq!(
            route("astra-6.3", "codex-app-server", &[]),
            ok("gpt-6.3-astra", "codex-app-server")
        );
        assert_eq!(route("astra-6.2", "", &[]), ok("gpt-6.2-astra", "codex"));
        assert_eq!(
            route("gpt-6-sol", "codex-app-server", &[]),
            ok("gpt-6-sol", "codex-app-server")
        );
        assert_eq!(
            route("sol", "codex-app-server", &[]),
            ok("gpt-6.2-sol", "codex-app-server")
        );
        assert_eq!(route("claude-custom", "pi", &[]), ok("claude-custom", "pi"));
        assert_eq!(route("neon", "", &[]), ok("gemini-4-neon-low", "agy"));
        assert_eq!(
            route("flash-3.8", "", &[]),
            ok("gemini-3.8-flash-medium", "agy")
        );
        assert_eq!(
            route("flash", "", &[("flash", "gemini-x")]),
            ok("gemini-x", "agy")
        );
    }

    #[test]
    fn rejects_like_go() {
        for name in ["o300", "router/model", "flash", "pro"] {
            assert!(route(name, "", &[]).is_err(), "{name}");
        }
        // A `claude-` prefix names a Claude shorthand only; otherwise it is a
        // native Claude ID, as in Go.
        assert_eq!(
            route("claude-neon", "", &[]),
            Ok(("claude-neon".to_owned(), "claude".to_owned()))
        );
        assert_eq!(
            route("flash", "", &[("flash", "gemini-3.8-flash-medium")]),
            Err("Antigravity alias \"flash\" has no verified current target; choose an exact ID from agy models or pin the family in aliases".to_owned())
        );
        assert_eq!(
            route("sonnet", "agy", &[]),
            Err(
                "model alias \"sonnet\" selects claude, conflicting with --provider agy".to_owned()
            )
        );
        assert_eq!(
            route("a b", "", &[]),
            Err("expected a model name without whitespace".to_owned())
        );
    }
}
