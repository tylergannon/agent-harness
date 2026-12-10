use std::collections::HashSet;
use std::fs::File;
use std::io::{BufRead, BufReader, Read};
use std::os::unix::fs::MetadataExt;
use std::path::Path;

use nix::dir::Dir;
use nix::fcntl::{self, OFlag};
use nix::sys::stat::Mode;
use serde::Deserialize;

const MAX_PROMPT: usize = 32 * 1024;
const MAX_HEADER: usize = 8 * 1024;
const MAX_ENTRIES: usize = 128;
const MAX_CATALOG: usize = 16 * 1024;
const READ_FLAGS: OFlag = OFlag::O_RDONLY
    .union(OFlag::O_CLOEXEC)
    .union(OFlag::O_NOFOLLOW)
    .union(OFlag::O_NONBLOCK);
const DIRECTORY_FLAGS: OFlag = READ_FLAGS.union(OFlag::O_DIRECTORY);

pub(super) fn open(cwd: &Path) -> Option<File> {
    let cwd = fcntl::open(cwd, DIRECTORY_FLAGS, Mode::empty()).ok()?;
    fcntl::openat(cwd, ".pi", DIRECTORY_FLAGS, Mode::empty())
        .ok()
        .map(File::from)
}

fn regular_file(dir: &File, name: &str) -> Option<File> {
    let file = File::from(fcntl::openat(dir, name, READ_FLAGS, Mode::empty()).ok()?);
    let metadata = file.metadata().ok()?;
    (metadata.is_file() && metadata.nlink() == 1).then_some(file)
}

pub(super) fn prompt(pi: &File, name: &str) -> Option<String> {
    let mut bytes = Vec::new();
    regular_file(pi, name)?
        .take((MAX_PROMPT + 1) as u64)
        .read_to_end(&mut bytes)
        .ok()?;
    if bytes.len() > MAX_PROMPT {
        return None;
    }
    let text = std::str::from_utf8(&bytes).ok()?;
    let text = text.trim_start_matches('\u{feff}').trim();
    (!text.is_empty()).then(|| text.to_owned())
}

#[derive(Deserialize)]
#[serde(rename_all = "kebab-case")]
struct SkillMetadata {
    name: Option<String>,
    description: String,
    #[serde(default)]
    disable_model_invocation: bool,
}

fn skill_metadata(dir: &File) -> Option<SkillMetadata> {
    // The byte limit includes both delimiter lines. Read only complete frontmatter.
    let mut reader = BufReader::new(regular_file(dir, "SKILL.md")?.take((MAX_HEADER + 1) as u64));
    let mut bytes = Vec::new();
    let start = reader.read_until(b'\n', &mut bytes).ok()?;
    if !matches!(
        bytes.strip_prefix(b"\xef\xbb\xbf").unwrap_or(&bytes),
        b"---\n" | b"---\r\n"
    ) {
        return None;
    }
    loop {
        let end = bytes.len();
        if reader.read_until(b'\n', &mut bytes).ok()? == 0 || bytes.len() > MAX_HEADER {
            return None;
        }
        if matches!(&bytes[end..], b"---\n" | b"---\r\n" | b"---") {
            let yaml = std::str::from_utf8(&bytes[start..end]).ok()?;
            return yaml_serde::from_str(yaml).ok();
        }
    }
}

pub(super) fn skill_catalog(pi: &File, cwd: &Path) -> Option<String> {
    const OPEN: &str = "\n\nUse the read tool to load a skill's file when the task matches its description. Resolve relative paths in that file against its skill directory.\n\n<available_skills>\n";
    const CLOSE: &str = "</available_skills>";

    let mut skills = Dir::openat(pi, "skills", DIRECTORY_FLAGS, Mode::empty()).ok()?;
    let mut entries = Vec::new();
    for entry in skills.iter() {
        let entry = entry.ok()?;
        if matches!(entry.file_name().to_bytes(), b"." | b"..") {
            continue;
        }
        if entries.len() == MAX_ENTRIES {
            return None;
        }
        entries.push(entry);
    }
    entries.sort_unstable_by(|a, b| a.file_name().cmp(b.file_name()));

    let mut catalog = String::from(OPEN);
    let mut names = HashSet::new();
    let root = cwd.join(".pi/skills");
    for entry in entries {
        let Ok(directory_name) = entry.file_name().to_str() else {
            continue;
        };
        let Ok(dir) = fcntl::openat(&skills, entry.file_name(), DIRECTORY_FLAGS, Mode::empty())
        else {
            continue;
        };
        let Some(metadata) = skill_metadata(&File::from(dir)) else {
            continue;
        };
        let description = metadata.description.trim();
        let name = metadata
            .name
            .as_deref()
            .map(str::trim)
            .filter(|name| !name.is_empty())
            .unwrap_or(directory_name);
        if metadata.disable_model_invocation
            || description.is_empty()
            || !names.insert(name.to_owned())
        {
            continue;
        }
        let location = root.join(directory_name).join("SKILL.md");
        let item = format!(
            "  <skill>\n    <name>{}</name>\n    <description>{}</description>\n    <location>{}</location>\n  </skill>\n",
            escape_xml(name),
            escape_xml(description),
            escape_xml(location.to_string_lossy().as_ref())
        );
        if catalog.len() + item.len() + CLOSE.len() <= MAX_CATALOG {
            catalog.push_str(&item);
        }
    }
    if catalog.len() == OPEN.len() {
        return None;
    }
    catalog.push_str(CLOSE);
    Some(catalog)
}

fn escape_xml(text: &str) -> String {
    text.replace('&', "&amp;")
        .replace('<', "&lt;")
        .replace('>', "&gt;")
        .replace('"', "&quot;")
        .replace('\'', "&apos;")
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;
    use std::os::unix::fs::symlink;

    fn write_skill(cwd: &Path, directory: &str, contents: impl AsRef<[u8]>) {
        let dir = cwd.join(".pi/skills").join(directory);
        fs::create_dir_all(&dir).expect("skill directory");
        fs::write(dir.join("SKILL.md"), contents).expect("skill file");
    }

    #[test]
    fn prompt_is_bounded_and_skips_unusable_leaves() {
        let work = tempfile::tempdir().expect("workspace");
        let cwd = work.path();
        let path = cwd.join(".pi/SYSTEM.md");
        fs::create_dir(cwd.join(".pi")).expect(".pi directory");
        let pi = open(cwd).expect("open .pi");

        fs::write(&path, "x".repeat(MAX_PROMPT)).expect("maximum prompt");
        assert_eq!(
            prompt(&pi, "SYSTEM.md").expect("valid prompt").len(),
            MAX_PROMPT
        );
        fs::write(&path, "x".repeat(MAX_PROMPT + 1)).expect("oversize prompt");
        assert!(prompt(&pi, "SYSTEM.md").is_none());
        fs::write(&path, [0xff]).expect("invalid UTF-8");
        assert!(prompt(&pi, "SYSTEM.md").is_none());
        fs::write(&path, "\u{feff} \r\n Hello \r\n").expect("UTF-8 BOM");
        assert_eq!(prompt(&pi, "SYSTEM.md").as_deref(), Some("Hello"));

        let alias = cwd.join(".pi/APPEND_SYSTEM.md");
        fs::hard_link(&path, &alias).expect("hard link");
        assert!(prompt(&pi, "APPEND_SYSTEM.md").is_none());
        fs::remove_file(&alias).expect("remove hard link");
        symlink(&path, &alias).expect("symlink");
        assert!(prompt(&pi, "APPEND_SYSTEM.md").is_none());
        fs::remove_file(&alias).expect("remove symlink");
        nix::unistd::mkfifo(&alias, Mode::S_IRUSR).expect("named pipe");
        assert!(prompt(&pi, "APPEND_SYSTEM.md").is_none());
    }

    #[test]
    fn catalog_uses_typed_visible_metadata_in_directory_order() {
        let work = tempfile::tempdir().expect("workspace");
        let cwd = work.path();
        write_skill(
            cwd,
            "z-duplicate",
            "---\nname: shared\ndescription: duplicate\n---\n",
        );
        write_skill(cwd, "b-default", "---\ndescription: default name\n---\n");
        write_skill(
            cwd,
            "a-first",
            "\u{feff}---\r\nname: shared\r\ndescription: |\r\n  first & line\r\n  second <line>\r\n---\r\nbody marker\r\n",
        );
        write_skill(
            cwd,
            "c-hidden",
            "---\ndescription: hidden marker\ndisable-model-invocation: true\n---\n",
        );
        write_skill(cwd, "d-invalid", "---\ndescription: [wrong type]\n---\n");
        write_skill(
            cwd,
            "e-malformed",
            "---not a delimiter\ndescription: malformed marker\n---\n",
        );
        write_skill(cwd, "f-blank", "---\ndescription: ' '\n---\n");

        let catalog = skill_catalog(&open(cwd).expect("open .pi"), cwd).expect("skill catalog");
        assert_eq!(catalog.matches("<skill>").count(), 2);
        assert!(
            catalog.find("<name>shared</name>").expect("named skill")
                < catalog
                    .find("<name>b-default</name>")
                    .expect("default name")
        );
        assert!(
            catalog.contains("<description>first &amp; line\nsecond &lt;line&gt;</description>")
        );
        assert!(!catalog.contains("body marker"));
        assert!(!catalog.contains("duplicate"));

        let system = super::super::system_prompt(&["bash"], cwd);
        assert!(!system.contains("<available_skills>"));
    }

    #[test]
    fn catalog_respects_header_rendering_and_entry_bounds() {
        let work = tempfile::tempdir().expect("workspace");
        let cwd = work.path();
        let prefix = "---\ndescription: ";
        let suffix = "\n---\n";
        let padding = MAX_HEADER - prefix.len() - suffix.len();
        let header = format!("{prefix}{}{suffix}", "x".repeat(padding));
        write_skill(
            cwd,
            "a-exact",
            format!("{header}{}", "body".repeat(MAX_HEADER)),
        );
        write_skill(
            cwd,
            "b-too-long",
            format!("{prefix}{}{suffix}", "x".repeat(padding + 1)),
        );
        write_skill(
            cwd,
            "c-escaped-overflow",
            format!("{prefix}'{}'{suffix}", "&".repeat(4000)),
        );
        write_skill(cwd, "d-small", "---\ndescription: still fits\n---");
        write_skill(cwd, "e-cumulative-overflow", header);

        let skills = cwd.join(".pi/skills");
        for index in 5..MAX_ENTRIES {
            fs::write(skills.join(format!("loose-{index}.md")), "Ignored").expect("loose entry");
        }
        let pi = open(cwd).expect("open .pi");
        let catalog = skill_catalog(&pi, cwd).expect("at the entry limit");
        assert!(catalog.len() <= MAX_CATALOG);
        assert!(catalog.ends_with("  </skill>\n</available_skills>"));
        assert_eq!(catalog.matches("<skill>").count(), 2);
        assert!(catalog.contains("<name>a-exact</name>"));
        assert!(catalog.contains("<name>d-small</name>"));
        fs::create_dir(skills.join("overflow")).expect("one entry too many");
        assert!(skill_catalog(&pi, cwd).is_none());
    }

    #[test]
    fn catalog_does_not_follow_directory_or_skill_file_symlinks() {
        let work = tempfile::tempdir().expect("workspace");
        let cwd = work.path();
        let pi_path = cwd.join(".pi");
        write_skill(cwd, "valid", "---\ndescription: ordinary skill\n---\n");
        let skills = pi_path.join("skills");
        let target = cwd.join("moved-skills");
        fs::rename(&skills, &target).expect("move real skills directory");
        symlink(&target, &skills).expect("link skills directory");
        let pi = open(cwd).expect("open .pi");
        assert!(skill_catalog(&pi, cwd).is_none());

        fs::remove_file(&skills).expect("unlink skills directory");
        fs::create_dir_all(skills.join("file-link")).expect("workspace skill directory");
        fs::create_dir_all(skills.join("hard-link")).expect("workspace skill directory");
        symlink(target.join("valid"), skills.join("directory-link")).expect("link skill directory");
        symlink(
            target.join("valid/SKILL.md"),
            skills.join("file-link/SKILL.md"),
        )
        .expect("link skill file");
        assert!(skill_catalog(&pi, cwd).is_none());
        fs::hard_link(
            target.join("valid/SKILL.md"),
            skills.join("hard-link/SKILL.md"),
        )
        .expect("hard link skill file");
        assert!(skill_catalog(&pi, cwd).is_none());

        let moved_pi = cwd.join("moved-pi");
        fs::rename(&pi_path, &moved_pi).expect("move .pi directory");
        symlink(moved_pi, pi_path).expect("link .pi directory");
        assert!(open(cwd).is_none());
    }
}
