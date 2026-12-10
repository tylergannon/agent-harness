//! Durable private records, as Go's `internal/checkpoint` writes them.

use std::fs::File;
use std::io::{self, Write};
use std::path::Path;

use serde::Serialize;
use serde::de::DeserializeOwned;

/// Atomically replaces `path` with `value` as one JSON line: a private
/// temporary file in the same directory is written, synced and renamed,
/// and the directory is synced.
pub(crate) fn write<T: Serialize>(path: &Path, value: &T) -> io::Result<()> {
    let mut raw = serde_json::to_vec(value).map_err(io::Error::other)?;
    raw.push(b'\n');
    write_bytes(path, &raw)
}

/// Atomically replaces `path` with private `raw` bytes (0600 on Unix).
pub(crate) fn write_bytes(path: &Path, raw: &[u8]) -> io::Result<()> {
    let dir = path.parent().unwrap_or(Path::new("."));
    // tempfile creates the file with mode 0600 on Unix.
    let mut tmp = tempfile::Builder::new()
        .prefix(".write-")
        .tempfile_in(dir)?;
    tmp.write_all(raw)?;
    tmp.as_file().sync_all()?;
    tmp.persist(path).map_err(|e| e.error)?;
    sync_dir(dir)
}

/// Reads a JSON record.
pub(crate) fn read<T: DeserializeOwned>(path: &Path) -> io::Result<T> {
    let raw = std::fs::read(path)?;
    serde_json::from_slice(&raw).map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e))
}

/// Makes a directory entry change durable.
pub(crate) fn sync_dir(dir: &Path) -> io::Result<()> {
    if cfg!(unix) {
        File::open(dir)?.sync_all()
    } else {
        Ok(())
    }
}

/// A random identifier: `prefix` and 32 lower-case hex digits.
pub(crate) fn new_id(prefix: &str) -> io::Result<String> {
    let mut bytes = [0u8; 16];
    getrandom::fill(&mut bytes).map_err(io::Error::other)?;
    let mut id = String::with_capacity(prefix.len() + 32);
    id.push_str(prefix);
    for b in bytes {
        id.push_str(&format!("{b:02x}"));
    }
    Ok(id)
}

/// Returns the current UTC timestamp in RFC 3339 with nanosecond precision.
pub(crate) fn now() -> String {
    jiff::Timestamp::now().to_string()
}

/// Creates a private directory, failing if it exists.
pub(crate) fn create_private_dir(path: &Path) -> io::Result<()> {
    let mut builder = std::fs::DirBuilder::new();
    #[cfg(unix)]
    std::os::unix::fs::DirBuilderExt::mode(&mut builder, 0o700);
    builder.create(path)
}

/// Creates a private directory and any missing parents.
pub(crate) fn create_private_dir_all(path: &Path) -> io::Result<()> {
    let mut builder = std::fs::DirBuilder::new();
    builder.recursive(true);
    #[cfg(unix)]
    std::os::unix::fs::DirBuilderExt::mode(&mut builder, 0o700);
    builder.create(path)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn writes_a_current_rfc3339_utc_timestamp() {
        let before = jiff::Timestamp::now();
        let written = now();
        let after = jiff::Timestamp::now();
        let parsed: jiff::Timestamp = written.parse().expect("UTC timestamp");
        assert!(written.ends_with('Z'));
        assert!((before..=after).contains(&parsed));
    }

    #[test]
    fn writes_private_records_atomically() {
        let dir = tempfile::tempdir().expect("tempdir");
        let path = dir.path().join("r.json");
        write(&path, &serde_json::json!({"A": 1})).expect("write");
        write(&path, &serde_json::json!({"A": 2})).expect("rewrite");
        assert_eq!(std::fs::read_to_string(&path).expect("read"), "{\"A\":2}\n");
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = std::fs::metadata(&path).expect("meta").permissions().mode();
            assert_eq!(mode & 0o777, 0o600);
        }
        let names: Vec<_> = std::fs::read_dir(dir.path()).expect("dir").collect();
        assert_eq!(names.len(), 1, "temporary files are cleaned up");
        let id = new_id("run_").expect("id");
        assert_eq!(id.len(), 36);
        assert!(now().ends_with('Z'));
    }
}
