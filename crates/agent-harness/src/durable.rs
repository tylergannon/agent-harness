//! Durable private records, as Go's `internal/checkpoint` writes them.

use std::fs::File;
use std::io::{self, Write};
use std::path::Path;
use std::time::SystemTime;

use serde::Serialize;
use serde::de::DeserializeOwned;

/// Atomically replaces `path` with `value` as one JSON line: a private
/// temporary file in the same directory is written, synced and renamed,
/// and the directory is synced.
pub(crate) fn write<T: Serialize>(path: &Path, value: &T) -> io::Result<()> {
    let mut raw = serde_json::to_vec(value).map_err(io::Error::other)?;
    raw.push(b'\n');
    let dir = path.parent().unwrap_or(Path::new("."));
    // tempfile creates the file with mode 0600 on Unix.
    let mut tmp = tempfile::Builder::new()
        .prefix(".write-")
        .tempfile_in(dir)?;
    tmp.write_all(&raw)?;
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

/// The current UTC time as Go's `time.Time` encodes it: RFC 3339 with
/// trailing fractional zeros removed.
pub(crate) fn now() -> String {
    go_time(&humantime::format_rfc3339_nanos(SystemTime::now()).to_string())
}

fn go_time(nanos: &str) -> String {
    let Some(body) = nanos.strip_suffix('Z') else {
        return nanos.to_owned();
    };
    let body = match body.split_once('.') {
        Some((secs, frac)) => {
            let frac = frac.trim_end_matches('0');
            if frac.is_empty() {
                secs.to_owned()
            } else {
                format!("{secs}.{frac}")
            }
        }
        None => body.to_owned(),
    };
    format!("{body}Z")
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
    fn formats_times_like_go() {
        assert_eq!(
            go_time("2026-12-10T00:18:34.897563000Z"),
            "2026-12-10T00:18:34.897563Z"
        );
        assert_eq!(
            go_time("2026-12-10T00:18:34.000000000Z"),
            "2026-12-10T00:18:34Z"
        );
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
