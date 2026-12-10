use std::fs::{self, File};
use std::io::Write;
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};

use anyhow::{Context, Result, bail, ensure};

/// Holds the persisted public candidate path alongside the exact in-memory
/// bytes and filesystem identity recorded when it was offered for inspection.
pub(crate) struct StagedCandidate {
    pub(crate) path: PathBuf,
    pub(crate) dir: PathBuf,
    pub(crate) offered_bytes: Vec<u8>,
    dev: u64,
    ino: u64,
}

/// Writes the rendered plan bytes to a persistent candidate file on the
/// destination's filesystem, syncing it completely before returning so a caller
/// can open and inspect it while the planner waits for approval.
pub(crate) fn stage_candidate(
    destination: &Path,
    offered_bytes: Vec<u8>,
) -> Result<StagedCandidate> {
    let dest_parent = destination_parent(destination)?;
    fs::create_dir_all(&dest_parent).with_context(|| {
        format!(
            "create destination parent directory {}",
            dest_parent.display()
        )
    })?;
    let dir = tempfile::Builder::new()
        .prefix(".sprint-plan-candidate-")
        .tempdir_in(&dest_parent)
        .with_context(|| {
            format!(
                "create persistent candidate directory in {}",
                dest_parent.display()
            )
        })?
        .keep();
    let stem = destination
        .file_stem()
        .and_then(|s| s.to_str())
        .filter(|s| !s.is_empty())
        .unwrap_or("sprint-plan");
    let candidate = dir.join(format!("{stem}-proposed.md"));
    let mut file = File::create(&candidate)
        .with_context(|| format!("create candidate file {}", candidate.display()))?;
    file.write_all(&offered_bytes)
        .with_context(|| format!("write candidate file {}", candidate.display()))?;
    file.sync_all()
        .with_context(|| format!("sync candidate file {}", candidate.display()))?;
    let meta = file
        .metadata()
        .with_context(|| format!("stat candidate file {}", candidate.display()))?;
    drop(file);
    sync_dir(&dir)?;
    sync_dir(&dest_parent)?;
    Ok(StagedCandidate {
        path: candidate,
        dir,
        offered_bytes,
        dev: meta.dev(),
        ino: meta.ino(),
    })
}

/// Atomically publishes `staged.offered_bytes` to a previously absent
/// `destination` without ever overwriting `destination` or an edited candidate.
///
/// 1. Verifies the public candidate file on disk still matches `staged`
///    (same regular file identity and byte-for-byte equal to `offered_bytes`).
///    If it was edited, replaced, or deleted, refuses publication while leaving
///    both the candidate and destination untouched.
/// 2. Writes `offered_bytes` to a private same-filesystem staging file (`0o600`
///    via `tempfile::NamedTempFile`), flushes and `sync_all()`s it.
/// 3. Links the private staging file to `destination` via `std::fs::hard_link`,
///    which atomically fails with `AlreadyExists` if `destination` exists.
/// 4. Once `hard_link` succeeds, publication is committed: drops the private
///    staging file, best-effort syncs `destination`'s parent directory (warning
///    on stderr if sync fails rather than misreporting publication failure),
///    and removes the public candidate only if it still matches `staged` (so a
///    concurrent edit racing publication is preserved rather than deleted).
pub(crate) fn publish_once(destination: &Path, staged: &StagedCandidate) -> Result<()> {
    verify_candidate_intact(staged, destination)?;

    let dest_parent = destination_parent(destination)?;
    let mut private_stage = tempfile::Builder::new()
        .prefix(".sprint-plan-publish-")
        .tempfile_in(&dest_parent)
        .with_context(|| format!("create private staging file in {}", dest_parent.display()))?;
    private_stage
        .write_all(&staged.offered_bytes)
        .context("write offered bytes to private staging file")?;
    private_stage
        .as_file()
        .sync_all()
        .context("sync private staging file")?;

    if let Err(err) = fs::hard_link(private_stage.path(), destination) {
        if err.kind() == std::io::ErrorKind::AlreadyExists {
            bail!(
                "destination {} already exists; refusing to overwrite (retained candidate at {})",
                destination.display(),
                staged.path.display()
            );
        }
        return Err(err).with_context(|| {
            format!(
                "publish reviewed plan to {} (retained candidate at {})",
                destination.display(),
                staged.path.display()
            )
        });
    }

    // Publication has committed at `destination`. From this point on, any
    // post-commit sync or cleanup issue is reported as a warning on stderr
    // rather than failing the already-published result.
    drop(private_stage);
    if let Err(err) = sync_dir(&dest_parent) {
        eprintln!(
            "warning: published {} but failed to sync parent directory: {err:#}",
            destination.display()
        );
    }

    cleanup_public_candidate(staged, destination);
    Ok(())
}

fn verify_candidate_intact(staged: &StagedCandidate, destination: &Path) -> Result<()> {
    let meta = fs::symlink_metadata(&staged.path).with_context(|| {
        format!(
            "stat candidate {} before publication (refusing to publish without intact candidate)",
            staged.path.display()
        )
    })?;
    ensure!(
        meta.file_type().is_file() && meta.dev() == staged.dev && meta.ino() == staged.ino,
        "candidate {} was replaced after review; refusing to publish (retained candidate at {} and left destination {} untouched)",
        staged.path.display(),
        staged.path.display(),
        destination.display()
    );
    let current = fs::read(&staged.path).with_context(|| {
        format!(
            "read candidate {} before publication (refusing to publish without intact candidate)",
            staged.path.display()
        )
    })?;
    ensure!(
        current == staged.offered_bytes,
        "candidate {} was modified after review; refusing to publish (retained candidate at {} and left destination {} untouched)",
        staged.path.display(),
        staged.path.display(),
        destination.display()
    );
    Ok(())
}

/// Removes the public candidate after publication ONLY if its inode and bytes
/// still match the unmodified offered bytes. If a concurrent edit raced with
/// `hard_link`, preserves the edited candidate and warns on stderr instead of
/// deleting the caller's edits.
fn cleanup_public_candidate(staged: &StagedCandidate, destination: &Path) {
    let still_unmodified = match (fs::symlink_metadata(&staged.path), fs::read(&staged.path)) {
        (Ok(meta), Ok(bytes)) => {
            meta.file_type().is_file()
                && meta.dev() == staged.dev
                && meta.ino() == staged.ino
                && bytes == staged.offered_bytes
        }
        (Err(err), _) | (_, Err(err)) if err.kind() == std::io::ErrorKind::NotFound => return,
        (Err(err), _) | (_, Err(err)) => {
            eprintln!(
                "warning: published {} but could not re-verify candidate {} before cleanup (preserving candidate): {err}",
                destination.display(),
                staged.path.display()
            );
            return;
        }
    };

    if !still_unmodified {
        eprintln!(
            "warning: published {} with reviewed bytes, but candidate {} changed concurrently during publish; preserving edited candidate",
            destination.display(),
            staged.path.display()
        );
        return;
    }

    if let Err(err) = fs::remove_file(&staged.path) {
        eprintln!(
            "warning: published {} but could not remove candidate {}: {err}",
            destination.display(),
            staged.path.display()
        );
    } else {
        let _ = fs::remove_dir(&staged.dir);
    }
}

fn destination_parent(destination: &Path) -> Result<PathBuf> {
    let parent = match destination.parent() {
        Some(p) if !p.as_os_str().is_empty() => p.to_path_buf(),
        _ => PathBuf::from("."),
    };
    ensure!(
        destination.file_name().is_some(),
        "destination {} must name a file",
        destination.display()
    );
    Ok(parent)
}

fn sync_dir(dir: &Path) -> Result<()> {
    let handle =
        File::open(dir).with_context(|| format!("open directory {} for sync", dir.display()))?;
    handle
        .sync_all()
        .with_context(|| format!("sync directory {}", dir.display()))?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn publishes_reviewed_bytes_and_removes_public_candidate() {
        let dir = tempfile::tempdir().expect("tempdir");
        let dest = dir.path().join("SPRINT-0010.md");
        let bytes = b"# Sprint 0010\n\nReviewed content.\n".to_vec();
        let staged = stage_candidate(&dest, bytes.clone()).expect("stage");
        assert!(staged.path.exists());
        assert_eq!(fs::read(&staged.path).expect("read candidate"), bytes);

        publish_once(&dest, &staged).expect("publish");
        assert_eq!(fs::read(&dest).expect("read dest"), bytes);
        assert!(!staged.path.exists(), "public candidate must be removed");
        assert!(
            !staged.dir.exists(),
            "empty candidate dir should be removed"
        );
    }

    #[test]
    fn destination_collision_preserves_both_destination_and_candidate() {
        let dir = tempfile::tempdir().expect("tempdir");
        let dest = dir.path().join("SPRINT-0010.md");
        let offered = b"# New plan\n".to_vec();
        let staged = stage_candidate(&dest, offered.clone()).expect("stage");

        // Destination appears while waiting for approval.
        let existing = b"# Existing canonical plan\n";
        fs::write(&dest, existing).expect("write existing");

        let err = publish_once(&dest, &staged).expect_err("collision must fail");
        assert!(err.to_string().contains("already exists"), "{err}");
        assert_eq!(
            fs::read(&dest).expect("existing preserved"),
            existing,
            "destination must not be overwritten"
        );
        assert_eq!(
            fs::read(&staged.path).expect("candidate preserved"),
            offered,
            "candidate must remain intact"
        );
    }

    #[test]
    fn edited_candidate_refuses_publish_without_overwriting_either_path() {
        let dir = tempfile::tempdir().expect("tempdir");
        let dest = dir.path().join("SPRINT-0010.md");
        let offered = b"# Reviewed plan\n".to_vec();
        let staged = stage_candidate(&dest, offered).expect("stage");

        let edited = b"# Edited while waiting\n";
        fs::write(&staged.path, edited).expect("edit candidate");

        let err = publish_once(&dest, &staged).expect_err("edited candidate must fail");
        assert!(err.to_string().contains("modified after review"), "{err}");
        assert!(!dest.exists(), "destination must remain absent");
        assert_eq!(
            fs::read(&staged.path).expect("edited candidate preserved"),
            edited,
            "edited candidate must not be overwritten"
        );
    }

    #[test]
    fn cleanup_preserves_candidate_edited_concurrently_after_hard_link() {
        let dir = tempfile::tempdir().expect("tempdir");
        let dest = dir.path().join("SPRINT-0010.md");
        let offered = b"# Reviewed plan\n".to_vec();
        let staged = stage_candidate(&dest, offered).expect("stage");

        // Simulate a concurrent edit occurring between hard_link and cleanup.
        let concurrent_edit = b"# Concurrent user edit\n";
        fs::write(&staged.path, concurrent_edit).expect("concurrent edit");

        cleanup_public_candidate(&staged, &dest);
        assert_eq!(
            fs::read(&staged.path).expect("concurrently edited candidate preserved"),
            concurrent_edit,
            "cleanup must never delete a concurrently edited candidate"
        );
    }
}
