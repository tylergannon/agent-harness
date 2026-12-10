//! Pi router endpoints.

use serde::{Deserialize, Serialize};

use crate::gourl;

/// The built-in Diffusion router endpoint.
pub const DIFFUSION_URL: &str = "https://router.diffusion.io/v1";

/// The credential variable for the built-in Diffusion router.
pub const DIFFUSION_API_KEY_ENV: &str = "DIFFUSION_API_KEY";

/// Binds a Pi session to an OpenAI-compatible endpoint and the name of the
/// environment variable holding its credential. It never carries a secret.
#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Router {
    /// The endpoint base URL (`baseURL`).
    #[serde(rename = "baseURL")]
    pub base_url: String,
    /// The credential environment variable (`apiKeyEnv`).
    pub api_key_env: String,
    /// The model context window, or 0 for the default (`contextWindow`).
    #[serde(default, skip_serializing_if = "is_zero")]
    pub context_window: i64,
    /// The maximum output tokens, or 0 for the default (`maxTokens`).
    #[serde(default, skip_serializing_if = "is_zero")]
    pub max_tokens: i64,
}

/// Why a router was rejected. The display text matches the Go harness.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RouterError {
    /// The base URL is not absolute or carries credentials, a query, or a fragment.
    BaseUrl,
    /// The base URL is neither HTTPS nor loopback HTTP.
    Scheme,
    /// The credential variable is not a valid environment variable name.
    ApiKeyEnv,
    /// The token limits are negative or inconsistent.
    Limits,
}

impl std::fmt::Display for RouterError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(match self {
            Self::BaseUrl => "baseURL must be an absolute URL without credentials, query, or fragment",
            Self::Scheme => "baseURL requires HTTPS or loopback HTTP",
            Self::ApiKeyEnv => "apiKeyEnv must name an environment variable",
            Self::Limits => {
                "contextWindow and maxTokens must describe positive limits when supplied, with maxTokens at most contextWindow"
            }
        })
    }
}

impl std::error::Error for RouterError {}

impl Router {
    /// The built-in Diffusion router.
    pub fn diffusion() -> Self {
        Self {
            base_url: DIFFUSION_URL.to_owned(),
            api_key_env: DIFFUSION_API_KEY_ENV.to_owned(),
            ..Self::default()
        }
    }

    /// Checks the URL, credential variable, and optional token limits.
    ///
    /// Plain HTTP is accepted only for the host spellings `localhost`,
    /// `127.0.0.1`, and `::1` exactly as written.
    pub fn validate(&self) -> Result<(), RouterError> {
        let url = gourl::parse(&self.base_url).map_err(|()| RouterError::BaseUrl)?;
        if url.hostname().is_empty()
            || url.has_user
            || !url.raw_query.is_empty()
            || url.force_query
            || self.base_url.contains('#')
        {
            return Err(RouterError::BaseUrl);
        }
        let loopback = matches!(url.hostname(), b"localhost" | b"127.0.0.1" | b"::1");
        if url.scheme != "https" && !(url.scheme == "http" && loopback) {
            return Err(RouterError::Scheme);
        }
        if !valid_env_name(&self.api_key_env) {
            return Err(RouterError::ApiKeyEnv);
        }
        if self.context_window < 0
            || self.max_tokens < 0
            || (self.context_window != 0 && self.max_tokens > self.context_window)
        {
            return Err(RouterError::Limits);
        }
        Ok(())
    }

    /// Reports whether this is the built-in Diffusion endpoint.
    pub fn is_diffusion(&self) -> bool {
        self.base_url.trim_end_matches('/') == DIFFUSION_URL
    }
}

fn is_zero(value: &i64) -> bool {
    *value == 0
}

fn valid_env_name(name: &str) -> bool {
    let mut bytes = name.bytes();
    matches!(bytes.next(), Some(b'A'..=b'Z' | b'a'..=b'z' | b'_'))
        && bytes.all(|b| b.is_ascii_alphanumeric() || b == b'_')
}

#[cfg(test)]
mod tests {
    use super::*;

    fn router(url: &str) -> Router {
        Router {
            base_url: url.to_owned(),
            api_key_env: "K".to_owned(),
            ..Router::default()
        }
    }

    #[test]
    fn loopback_http_uses_the_written_host() {
        for ok in [
            "http://localhost:8080/v1",
            "http://127.0.0.1/v1",
            "http://[::1]/v1",
            "http://[::1]:80",
            "HTTPS://x/v1",
            "https://x:99999",
            "https://x/a b",
        ] {
            assert_eq!(router(ok).validate(), Ok(()), "{ok}");
        }
        for scheme in [
            "http://LOCALHOST/v1",
            "http://127.1/v1",
            "http://0x7f.0.0.1/",
            "http://localhost.:1/",
            "http://[0:0:0:0:0:0:0:1]/",
            "http://[::ffff:127.0.0.1]/",
            "ftp://x",
            "x://y",
        ] {
            assert_eq!(
                router(scheme).validate(),
                Err(RouterError::Scheme),
                "{scheme}"
            );
        }
        for base in [
            "https://u@x",
            "https://x?q",
            "https://x?",
            "https://x#f",
            "https:///v1",
            "https://%41/",
            "x",
            "",
        ] {
            assert_eq!(router(base).validate(), Err(RouterError::BaseUrl), "{base}");
        }
    }

    #[test]
    fn checks_credential_name_and_limits() {
        let mut r = router("https://x");
        r.api_key_env = "1K".to_owned();
        assert_eq!(r.validate(), Err(RouterError::ApiKeyEnv));
        r.api_key_env = "_k9".to_owned();
        assert_eq!(r.validate(), Ok(()));
        r.max_tokens = 5;
        r.context_window = 3;
        assert_eq!(r.validate(), Err(RouterError::Limits));
        r.context_window = 0;
        assert_eq!(r.validate(), Ok(()));
        r.max_tokens = -1;
        assert_eq!(r.validate(), Err(RouterError::Limits));
    }

    #[test]
    fn diffusion_ignores_trailing_slashes() {
        assert!(router("https://router.diffusion.io/v1//").is_diffusion());
        assert!(!router("https://router.diffusion.io/V1").is_diffusion());
    }
}
