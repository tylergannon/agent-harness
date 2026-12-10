//! Text conventions the Go harness uses in observable output.
//!
//! Harness diagnostics quote names with Go's `%q` verb and the explanation is
//! written by `encoding/json`, which escapes HTML-significant characters.
//! Rust's `{:?}` and `serde_json` differ in both, so the exact rules live here.

use std::fmt::Write as _;
use std::io;

/// Quotes `s` as Go's `strconv.Quote` does.
pub fn quote(s: &str) -> String {
    let mut out = String::with_capacity(s.len() + 2);
    out.push('"');
    for c in s.chars() {
        match c {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\u{7}' => out.push_str("\\a"),
            '\u{8}' => out.push_str("\\b"),
            '\u{c}' => out.push_str("\\f"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            '\u{b}' => out.push_str("\\v"),
            c if c.is_ascii() => {
                if c == ' ' || c.is_ascii_graphic() {
                    out.push(c);
                } else {
                    let _ = write!(out, "\\x{:02x}", u32::from(c));
                }
            }
            c if is_print(c) => out.push(c),
            c if u32::from(c) <= 0xFFFF => {
                let _ = write!(out, "\\u{:04x}", u32::from(c));
            }
            c => {
                let _ = write!(out, "\\U{:08x}", u32::from(c));
            }
        }
    }
    out.push('"');
    out
}

/// Reports whether Go's `unicode.IsPrint` accepts a non-ASCII character.
///
/// Go treats letters, marks, numbers, punctuation, and symbols as printable,
/// which is the complement of the control, format, surrogate, private-use,
/// unassigned, and separator categories that Rust's debug escaping removes.
/// Rust escapes combining marks only at the start of a string, so the
/// character is tested after a printable prefix.
fn is_print(c: char) -> bool {
    let mut probe = String::from("a");
    probe.push(c);
    probe.escape_debug().eq(probe.chars())
}

/// Appends `s` as a JSON string the way Go's `encoding/json` encoder does
/// with HTML escaping enabled.
pub(crate) fn push_json_string(out: &mut String, s: &str) {
    out.push('"');
    for c in s.chars() {
        match c {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\u{8}' => out.push_str("\\b"),
            '\u{c}' => out.push_str("\\f"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            '<' | '>' | '&' | '\u{2028}' | '\u{2029}' => {
                let _ = write!(out, "\\u{:04x}", u32::from(c));
            }
            c if u32::from(c) < 0x20 => {
                let _ = write!(out, "\\u{:04x}", u32::from(c));
            }
            c => out.push(c),
        }
    }
    out.push('"');
}

/// Formats an I/O error the way Go prints a `*PathError`:
/// `op path: description`, using the platform's lower-case errno text.
pub(crate) fn path_error(op: &str, path: &std::path::Path, err: &io::Error) -> String {
    format!("{op} {}: {}", path.display(), errno_text(err))
}

/// Returns the system description of an OS error without Rust's
/// `(os error N)` suffix and with Go's lower-case initial.
pub(crate) fn errno_text(err: &io::Error) -> String {
    let text = match err.raw_os_error() {
        Some(code) => {
            let full = io::Error::from_raw_os_error(code).to_string();
            match full.rfind(" (os error ") {
                Some(i) => full[..i].to_owned(),
                None => full,
            }
        }
        None => err.to_string(),
    };
    let mut chars = text.chars();
    match chars.next() {
        Some(first) => first.to_lowercase().chain(chars).collect(),
        None => text,
    }
}

/// Lexically cleans a path as Go's `filepath.Clean` does on Unix: repeated
/// separators collapse, `.` elements are dropped, and `..` removes the
/// preceding element where one exists.
pub(crate) fn clean_path(path: &std::path::Path) -> std::path::PathBuf {
    use std::os::unix::ffi::{OsStrExt as _, OsStringExt as _};
    let bytes = path.as_os_str().as_bytes();
    if bytes.is_empty() {
        return std::path::PathBuf::from(".");
    }
    let rooted = bytes.first() == Some(&b'/');
    let mut parts: Vec<&[u8]> = Vec::new();
    for part in bytes.split(|&b| b == b'/') {
        match part {
            b"" | b"." => {}
            b".." => match parts.last() {
                Some(last) if *last != b"..".as_slice() => {
                    parts.pop();
                }
                _ if rooted => {}
                _ => parts.push(part),
            },
            _ => parts.push(part),
        }
    }
    let mut out = Vec::with_capacity(bytes.len());
    if rooted {
        out.push(b'/');
    }
    out.extend_from_slice(&parts.join(&b'/'));
    if out.is_empty() {
        out.push(b'.');
    }
    std::path::PathBuf::from(std::ffi::OsString::from_vec(out))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn quote_matches_go() {
        assert_eq!(quote("df-sprint-plan/claude"), r#""df-sprint-plan/claude""#);
        assert_eq!(quote("a\"b\\c"), r#""a\"b\\c""#);
        assert_eq!(quote("\u{1}\u{7f}\n\t"), r#""\x01\x7f\n\t""#);
        assert_eq!(quote("é\u{a0}\u{2028}"), r#""é\u00a0\u2028""#);
        assert_eq!(quote("\u{301}x"), "\"\u{301}x\"");
        assert_eq!(quote("\u{e000}\u{10ffff}"), r#""\ue000\U0010ffff""#);
        assert_eq!(quote("😀"), "\"😀\"");
    }

    #[test]
    fn json_strings_match_go_encoder() {
        let mut out = String::new();
        push_json_string(&mut out, "a<b>&c\u{2028}\u{1}\u{8}\u{c}\"\\/é");
        assert_eq!(out, r#""a\u003cb\u003e\u0026c\u2028\u0001\b\f\"\\/é""#);
    }

    #[test]
    fn errno_text_is_lower_case_without_code() {
        let err = io::Error::from_raw_os_error(2);
        assert_eq!(errno_text(&err), "no such file or directory");
    }

    #[test]
    fn clean_path_matches_go() {
        use std::path::Path;
        for (input, want) in [
            ("", "."),
            ("/", "/"),
            ("//a//b/./c/", "/a/b/c"),
            ("/../a", "/a"),
            ("a/../..", ".."),
            ("../../a/b/..", "../../a"),
            ("./", "."),
        ] {
            assert_eq!(clean_path(Path::new(input)), Path::new(want), "{input}");
        }
    }
}
