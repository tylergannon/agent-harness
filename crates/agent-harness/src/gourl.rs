//! The parts of Go 1.27 `net/url.Parse` that decide whether a router URL is
//! accepted.
//!
//! The `url` crate implements the WHATWG URL standard, which normalizes
//! before callers can inspect the result: it rewrites `127.1`, `0x7f.0.0.1`,
//! and `LOCALHOST` to canonical loopback spellings, recovers a host from
//! `https:///v1`, and rejects ports above 65535 that Go accepts. Go's harness
//! applies its loopback HTTP exception to the host exactly as written, so a
//! normalizing parser would broaden the destinations that may receive a
//! router credential. This module reproduces only the Go parsing steps that
//! `pi.Router.Validate` observes.

use std::net::{Ipv4Addr, Ipv6Addr};

/// The fields of a Go `*url.URL` that router validation reads.
#[derive(Debug, Default, PartialEq, Eq)]
pub(crate) struct Parsed {
    /// The scheme in lower case, as Go stores it.
    pub(crate) scheme: String,
    /// The `Host` field: the authority's host and port after unescaping.
    host: Vec<u8>,
    pub(crate) has_user: bool,
    pub(crate) raw_query: String,
    pub(crate) force_query: bool,
}

impl Parsed {
    /// Returns `URL.Hostname()`: the host without port or IPv6 brackets.
    pub(crate) fn hostname(&self) -> &[u8] {
        let mut host = self.host.as_slice();
        if let Some(colon) = host.iter().rposition(|&b| b == b':')
            && valid_optional_port(&host[colon..])
        {
            host = &host[..colon];
        }
        if host.len() >= 2 && host[0] == b'[' && host[host.len() - 1] == b']' {
            host = &host[1..host.len() - 1];
        }
        host
    }
}

/// Parses `raw` as Go's `url.Parse` does, reporting only success or failure.
pub(crate) fn parse(raw: &str) -> Result<Parsed, ()> {
    let (before_fragment, fragment) = match raw.split_once('#') {
        Some((u, f)) => (u, Some(f)),
        None => (raw, None),
    };
    let parsed = parse_without_fragment(before_fragment)?;
    if let Some(fragment) = fragment
        && !fragment.is_empty()
    {
        unescape(fragment.as_bytes(), Mode::Fragment)?;
    }
    Ok(parsed)
}

fn parse_without_fragment(raw: &str) -> Result<Parsed, ()> {
    if raw.bytes().any(|b| b < b' ' || b == 0x7f) {
        return Err(());
    }
    let mut url = Parsed::default();
    if raw == "*" {
        return Ok(url);
    }
    let (scheme, mut rest) = get_scheme(raw)?;
    url.scheme = scheme.to_ascii_lowercase();
    if rest.ends_with('?') && rest.bytes().filter(|&b| b == b'?').count() == 1 {
        url.force_query = true;
        rest = &rest[..rest.len() - 1];
    } else if let Some((before, query)) = rest.split_once('?') {
        url.raw_query = query.to_owned();
        rest = before;
    }
    if !rest.starts_with('/') {
        if !url.scheme.is_empty() {
            // An opaque URL has no host.
            return Ok(url);
        }
        let segment = rest.split('/').next().unwrap_or_default();
        if segment.contains(':') {
            return Err(());
        }
    }
    if (!url.scheme.is_empty() || !rest.starts_with("///")) && rest.starts_with("//") {
        let authority_and_path = &rest[2..];
        let (authority, path) = match authority_and_path.find('/') {
            Some(i) => authority_and_path.split_at(i),
            None => (authority_and_path, ""),
        };
        let (has_user, host) = parse_authority(&url.scheme, authority)?;
        url.has_user = has_user;
        url.host = host;
        rest = path;
    }
    unescape(rest.as_bytes(), Mode::Path)?;
    Ok(url)
}

fn get_scheme(raw: &str) -> Result<(&str, &str), ()> {
    for (i, c) in raw.bytes().enumerate() {
        match c {
            b'a'..=b'z' | b'A'..=b'Z' => {}
            b'0'..=b'9' | b'+' | b'-' | b'.' => {
                if i == 0 {
                    return Ok(("", raw));
                }
            }
            b':' => {
                if i == 0 {
                    return Err(());
                }
                return Ok((&raw[..i], &raw[i + 1..]));
            }
            _ => return Ok(("", raw)),
        }
    }
    Ok(("", raw))
}

fn parse_authority(scheme: &str, authority: &str) -> Result<(bool, Vec<u8>), ()> {
    let at = authority.rfind('@');
    let host = parse_host(scheme, at.map_or(authority, |i| &authority[i + 1..]))?;
    let Some(at) = at else {
        return Ok((false, host));
    };
    let userinfo = &authority[..at];
    if !userinfo.chars().all(valid_userinfo_char) {
        return Err(());
    }
    match userinfo.split_once(':') {
        None => {
            unescape(userinfo.as_bytes(), Mode::UserPassword)?;
        }
        Some((user, password)) => {
            unescape(user.as_bytes(), Mode::UserPassword)?;
            unescape(password.as_bytes(), Mode::UserPassword)?;
        }
    }
    Ok((true, host))
}

fn valid_userinfo_char(c: char) -> bool {
    c.is_ascii_alphanumeric()
        || matches!(
            c,
            '-' | '.'
                | '_'
                | ':'
                | '~'
                | '!'
                | '$'
                | '&'
                | '\''
                | '('
                | ')'
                | '*'
                | '+'
                | ','
                | ';'
                | '='
                | '%'
                | '@'
        )
}

fn parse_host(scheme: &str, host: &str) -> Result<Vec<u8>, ()> {
    if let Some(open) = host.rfind('[') {
        if open > 0 {
            return Err(());
        }
        let close = host.rfind(']').ok_or(())?;
        let colon_port = &host[close + 1..];
        if !valid_optional_port(colon_port.as_bytes()) {
            return Err(());
        }
        let colon_port = unescape(colon_port.as_bytes(), Mode::Host)?;
        let hostname = &host[1..close];
        let unescaped = match hostname.find("%25") {
            Some(zone) => {
                let mut part = unescape(&hostname.as_bytes()[..zone], Mode::Host)?;
                part.extend(unescape(&hostname.as_bytes()[zone..], Mode::Zone)?);
                part
            }
            None => unescape(hostname.as_bytes(), Mode::Host)?,
        };
        if !is_ipv6_literal(&unescaped) {
            return Err(());
        }
        let mut out = Vec::with_capacity(unescaped.len() + colon_port.len() + 2);
        out.push(b'[');
        out.extend(unescaped);
        out.push(b']');
        out.extend(colon_port);
        return Ok(out);
    }
    if let Some(first) = host.find(':') {
        let last = host.rfind(':').unwrap_or(first);
        // Go 1.27 enforces strict colons for HTTP(S) by default
        // (GODEBUG urlstrictcolons=1) and uses the last colon otherwise.
        let i = if last != first && scheme != "http" && scheme != "https" {
            last
        } else {
            first
        };
        if !valid_optional_port(&host.as_bytes()[i..]) {
            return Err(());
        }
    }
    unescape(host.as_bytes(), Mode::Host)
}

/// Reports whether `netip.ParseAddr` accepts the bracketed host as an
/// address that is not plain IPv4.
fn is_ipv6_literal(host: &[u8]) -> bool {
    let Ok(host) = std::str::from_utf8(host) else {
        return false;
    };
    match host.find(['.', ':', '%']).map(|i| host.as_bytes()[i]) {
        Some(b':') => {
            let (address, zone) = match host.split_once('%') {
                Some((address, zone)) => (address, Some(zone)),
                None => (host, None),
            };
            address.parse::<Ipv6Addr>().is_ok() && zone.is_none_or(|zone| !zone.is_empty())
        }
        // An IPv4 address, valid or not, is rejected as an IP literal.
        Some(b'.') => {
            let _ = host.parse::<Ipv4Addr>();
            false
        }
        _ => false,
    }
}

fn valid_optional_port(port: &[u8]) -> bool {
    match port.split_first() {
        None => true,
        Some((b':', digits)) => digits.iter().all(u8::is_ascii_digit),
        Some(_) => false,
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Mode {
    Path,
    Host,
    Zone,
    UserPassword,
    Fragment,
}

/// Reports whether Go's `shouldEscape` requires escaping an ASCII byte in a
/// host or zone.
fn host_should_escape(c: u8) -> bool {
    !(c.is_ascii_alphanumeric()
        || matches!(
            c,
            b'!' | b'$'
                | b'&'
                | b'\''
                | b'('
                | b')'
                | b'*'
                | b'+'
                | b','
                | b';'
                | b'='
                | b':'
                | b'['
                | b']'
                | b'<'
                | b'>'
                | b'"'
                | b'-'
                | b'_'
                | b'.'
                | b'~'
        ))
}

fn hex_value(c: u8) -> Option<u8> {
    match c {
        b'0'..=b'9' => Some(c - b'0'),
        b'a'..=b'f' => Some(c - b'a' + 10),
        b'A'..=b'F' => Some(c - b'A' + 10),
        _ => None,
    }
}

/// Go's `unescape`: validates escapes for `mode` and decodes them.
fn unescape(s: &[u8], mode: Mode) -> Result<Vec<u8>, ()> {
    let mut out = Vec::with_capacity(s.len());
    let mut i = 0;
    while i < s.len() {
        match s[i] {
            b'%' => {
                let (Some(&a), Some(&b)) = (s.get(i + 1), s.get(i + 2)) else {
                    return Err(());
                };
                let (Some(high), Some(low)) = (hex_value(a), hex_value(b)) else {
                    return Err(());
                };
                let is_escaped_percent = &s[i..i + 3] == b"%25";
                if mode == Mode::Host && high < 8 && !is_escaped_percent {
                    return Err(());
                }
                let value = (high << 4) | low;
                if mode == Mode::Zone
                    && !is_escaped_percent
                    && value != b' '
                    && host_should_escape(value)
                {
                    return Err(());
                }
                out.push(value);
                i += 3;
            }
            c => {
                if matches!(mode, Mode::Host | Mode::Zone) && c < 0x80 && host_should_escape(c) {
                    return Err(());
                }
                out.push(c);
                i += 1;
            }
        }
    }
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn hostname(raw: &str) -> Option<String> {
        parse(raw)
            .ok()
            .map(|u| String::from_utf8_lossy(u.hostname()).into_owned())
    }

    #[test]
    fn hostnames_keep_their_original_spelling() {
        assert_eq!(
            hostname("http://LOCALHOST/v1").as_deref(),
            Some("LOCALHOST")
        );
        assert_eq!(hostname("http://127.1/v1").as_deref(), Some("127.1"));
        assert_eq!(hostname("http://[::1]:80/v1").as_deref(), Some("::1"));
        assert_eq!(hostname("http://[::1]").as_deref(), Some("::1"));
        assert_eq!(hostname("https://x:99999").as_deref(), Some("x"));
        assert_eq!(hostname("https:///v1").as_deref(), Some(""));
        assert_eq!(hostname("https://x/a b").as_deref(), Some("x"));
    }

    #[test]
    fn rejects_what_go_rejects() {
        for raw in [
            "https://%41/",
            "https://x:1:2/",
            "https://[1.2.3.4]/",
            "https://a[::1]/",
            "https://x/%zz",
            "https://x y/",
            ":foo",
            "https://\u{7f}x",
            "https://[::1%25]/",
        ] {
            assert!(parse(raw).is_err(), "{raw}");
        }
    }

    #[test]
    fn records_user_query_and_force_query() {
        let u = parse("HTTPS://u@x?").expect("parses");
        assert_eq!(u.scheme, "https");
        assert!(u.has_user && u.force_query && u.raw_query.is_empty());
        let u = parse("https://x/?a=1").expect("parses");
        assert_eq!(u.raw_query, "a=1");
        assert!(parse("https://x:1:2/").is_err());
        assert!(parse("redis://x:1:2/").is_ok());
    }
}
