use std::path::{Path, PathBuf};

use super::Config;

/// Wall-clock duration since the Unix epoch.
#[must_use]
#[expect(
    clippy::disallowed_methods,
    reason = "config::now is the central wall-clock adapter"
)]
pub fn now() -> std::time::Duration {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap_or_default()
}

/// Optional `SPACEMAN_MANAGED_DISPLAY` override read at startup.
#[expect(
    clippy::disallowed_methods,
    reason = "startup environment variables are read in config"
)]
pub fn managed_display_env() -> Result<Option<String>, String> {
    match std::env::var("SPACEMAN_MANAGED_DISPLAY") {
        Ok(value) => Ok(Some(value)),
        Err(std::env::VarError::NotPresent) => Ok(None),
        Err(std::env::VarError::NotUnicode(_)) => {
            Err("SPACEMAN_MANAGED_DISPLAY must be valid UTF-8".into())
        }
    }
}

/// When the config file last changed, or `None` while it doesn't exist.
#[must_use]
pub fn modified() -> Option<std::time::SystemTime> {
    std::fs::metadata(config_path()?).ok()?.modified().ok()
}

fn absolutize_env_path(
    value: std::ffi::OsString,
    cwd: impl FnOnce() -> Option<PathBuf>,
) -> PathBuf {
    let path = PathBuf::from(value);
    if !path.as_os_str().is_empty()
        && path.is_relative()
        && let Some(cwd) = cwd()
    {
        return cwd.join(path);
    }
    path
}

fn env_path(name: &str) -> Option<PathBuf> {
    std::env::var_os(name).map(|value| absolutize_env_path(value, || std::env::current_dir().ok()))
}

pub fn config_path() -> Option<PathBuf> {
    env_path("SPACEMAN_CONFIG").or_else(|| application_support_path("config.toml"))
}

pub fn application_support_path(file: &str) -> Option<PathBuf> {
    env_path("SPACEMAN_APPLICATION_SUPPORT")
        .or_else(|| {
            std::env::var_os("HOME")
                .map(PathBuf::from)
                .map(|home| home.join("Library/Application Support/Spaceman"))
        })
        .map(|directory| directory.join(file))
}

pub const PAUSED_AFTER_SKIP_FILE: &str = "paused-after-skip";
pub const PAUSED_AFTER_UPDATE_FILE: &str = "paused-after-update";
const PAUSED_AFTER_UPDATE_MAX_BYTES: usize = 128;

#[cfg(test)]
pub(crate) const FIRST_RUN_STATE_MARKERS: [&str; 8] = FIRST_RUN_MARKERS;

const FIRST_RUN_MARKERS: [&str; 8] = [
    "onboarding-complete",
    "onboarding-step",
    PAUSED_AFTER_SKIP_FILE,
    "workspace-state.json",
    "parked-windows.json",
    "window-memory.json",
    crate::journal::JOURNAL_FILE,
    crate::journal::ROTATED_JOURNAL_FILE,
];

/// Whether the user skipped or dismissed the first-run setup tour before arranging, keeping
/// Spaceman paused across launches until they resume and confirm their arrangement.
#[must_use]
pub fn paused_after_skip() -> bool {
    application_support_path(PAUSED_AFTER_SKIP_FILE)
        .and_then(|path| path.parent().map(paused_after_skip_at))
        .unwrap_or(false)
}

#[must_use]
pub fn paused_after_skip_at(directory: &Path) -> bool {
    directory.join(PAUSED_AFTER_SKIP_FILE).is_file()
}

pub fn record_paused_after_skip() {
    if let Some(path) = application_support_path(PAUSED_AFTER_SKIP_FILE)
        && let Some(directory) = path.parent()
        && let Err(error) = record_paused_after_skip_at(directory)
    {
        crate::agent_log::write_line(&format!(
            "could not record {PAUSED_AFTER_SKIP_FILE}: {error}\n"
        ));
    }
}

pub fn record_paused_after_skip_at(directory: &Path) -> Result<(), String> {
    crate::state_file::write_atomic_owner_only(&directory.join(PAUSED_AFTER_SKIP_FILE), b"1\n")
        .map_err(|error| error.to_string())
}

pub fn clear_paused_after_skip() {
    if let Some(path) = application_support_path(PAUSED_AFTER_SKIP_FILE)
        && let Some(directory) = path.parent()
    {
        clear_paused_after_skip_at(directory);
    }
}

pub fn clear_paused_after_skip_at(directory: &Path) {
    drop(std::fs::remove_file(directory.join(PAUSED_AFTER_SKIP_FILE)));
}

/// Consumes the one-shot `paused-after-update` marker written before `Install & restart`,
/// returning `true` only when it is a regular file stamped with `build_version`.
#[must_use]
pub fn take_paused_after_update(build_version: &str) -> bool {
    application_support_path(PAUSED_AFTER_UPDATE_FILE)
        .and_then(|path| {
            path.parent()
                .map(|directory| take_paused_after_update_at(directory, build_version))
        })
        .unwrap_or(false)
}

#[must_use]
pub fn take_paused_after_update_at(directory: &Path, build_version: &str) -> bool {
    let path = directory.join(PAUSED_AFTER_UPDATE_FILE);
    let Ok(metadata) = std::fs::symlink_metadata(&path) else {
        return false;
    };
    let file_type = metadata.file_type();
    if file_type.is_symlink() {
        drop(std::fs::remove_file(&path));
        return false;
    }
    if !file_type.is_file() {
        return false;
    }
    // Allow one extra byte for the trailing newline written by record_paused_after_update_at.
    let bytes = (metadata.len() <= (PAUSED_AFTER_UPDATE_MAX_BYTES + 1) as u64)
        .then(|| std::fs::read(&path).ok())
        .flatten();
    drop(std::fs::remove_file(&path));
    let Some(bytes) = bytes else {
        return false;
    };
    let Ok(text) = std::str::from_utf8(&bytes) else {
        return false;
    };
    let expected = text.trim_ascii();
    !expected.is_empty()
        && expected.len() <= PAUSED_AFTER_UPDATE_MAX_BYTES
        && expected == build_version
}

/// Atomically writes the one-shot `paused-after-update` marker for `version` (mode `0600`).
pub fn record_paused_after_update_at(directory: &Path, version: &str) -> Result<(), String> {
    let trimmed = version.trim_ascii();
    if trimmed.is_empty() {
        return Err("version must not be empty".into());
    }
    if trimmed.len() > PAUSED_AFTER_UPDATE_MAX_BYTES {
        return Err(format!(
            "version exceeds {PAUSED_AFTER_UPDATE_MAX_BYTES} bytes"
        ));
    }
    if trimmed
        .chars()
        .any(|ch| ch.is_whitespace() || ch.is_control())
    {
        return Err("version must not contain whitespace or control characters".into());
    }
    let mut bytes = Vec::with_capacity(trimmed.len() + 1);
    bytes.extend_from_slice(trimmed.as_bytes());
    bytes.push(b'\n');
    crate::state_file::write_atomic_owner_only(&directory.join(PAUSED_AFTER_UPDATE_FILE), &bytes)
        .map_err(|error| error.to_string())
}

pub fn clear_paused_after_update_at(directory: &Path) {
    drop(std::fs::remove_file(
        directory.join(PAUSED_AFTER_UPDATE_FILE),
    ));
}

const FIRST_RUN_CTRL_ALT_CONFIG: &str =
    "# Spaceman configuration.\nversion = 1\n\n[shortcuts]\nmodifier = \"ctrl+alt\"\n";

fn is_missing(path: &Path) -> bool {
    matches!(
        std::fs::symlink_metadata(path),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound
    )
}

/// Seeds `config.toml` with `modifier = "ctrl+alt"` on a brand-new install when the active
/// keyboard layout relies on Option to type ASCII punctuation. Custom `SPACEMAN_CONFIG` paths,
/// existing `config.toml` files, and existing installs are left untouched.
pub(crate) fn seed_first_run_config() -> Result<bool, String> {
    if std::env::var_os("SPACEMAN_CONFIG").is_some() {
        return Ok(false);
    }
    let Some(config_path) = application_support_path("config.toml") else {
        return Ok(false);
    };
    let Some(support_dir) = config_path.parent() else {
        return Ok(false);
    };
    seed_first_run_config_at(support_dir, &config_path, || {
        crate::keyboard_layout::LayoutSnapshot::current()
            .is_ok_and(|layout| layout.option_types_ascii_punctuation())
    })
}

pub(crate) fn seed_first_run_config_at(
    support_dir: &Path,
    config_path: &Path,
    option_types_punctuation: impl FnOnce() -> bool,
) -> Result<bool, String> {
    if !is_missing(config_path)
        || FIRST_RUN_MARKERS
            .iter()
            .any(|marker| !is_missing(&support_dir.join(marker)))
        || !option_types_punctuation()
    {
        return Ok(false);
    }
    crate::state_file::write_atomic_owner_only(config_path, FIRST_RUN_CTRL_ALT_CONFIG.as_bytes())
        .map_err(|error| error.to_string())?;
    Ok(true)
}

pub fn load_path(path: &Path) -> Result<Config, String> {
    let source = std::fs::read_to_string(path)
        .map_err(|error| format!("failed to read {}: {error}", path.display()))?;
    parse_path(path, &source)
}

pub(super) fn parse_path(path: &Path, source: &str) -> Result<Config, String> {
    Config::parse(source).map_err(|error| format!("{}: {error}", path.display()))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn absolutize_env_path_joins_non_empty_relative_paths_without_folding() {
        let cwd = PathBuf::from("/work/spaceman");
        assert_eq!(
            absolutize_env_path("state/support".into(), || Some(cwd.clone())),
            PathBuf::from("/work/spaceman/state/support")
        );
        assert_eq!(
            absolutize_env_path("../missing/config.toml".into(), || Some(cwd.clone())),
            PathBuf::from("/work/spaceman/../missing/config.toml")
        );
        assert_eq!(
            absolutize_env_path("/abs/config.toml".into(), || panic!("cwd not needed")),
            PathBuf::from("/abs/config.toml")
        );
        assert_eq!(
            absolutize_env_path("".into(), || panic!("cwd not needed")),
            PathBuf::new()
        );
        assert_eq!(
            absolutize_env_path("relative/only".into(), || None),
            PathBuf::from("relative/only")
        );
    }

    struct TempDir(PathBuf);

    impl TempDir {
        fn new(label: &str) -> Self {
            use std::sync::atomic::{AtomicU64, Ordering};
            static NEXT: AtomicU64 = AtomicU64::new(0);
            let dir = std::env::temp_dir().join(format!(
                "spaceman-paths-{label}-{}-{}-{}",
                std::process::id(),
                now().as_nanos(),
                NEXT.fetch_add(1, Ordering::Relaxed),
            ));
            std::fs::create_dir_all(&dir).unwrap();
            Self(dir)
        }
    }

    impl Drop for TempDir {
        fn drop(&mut self) {
            drop(std::fs::remove_dir_all(&self.0));
        }
    }

    #[test]
    fn paused_after_update_is_not_a_first_run_marker() {
        assert_eq!(FIRST_RUN_MARKERS.len(), 8);
        assert!(!FIRST_RUN_MARKERS.contains(&PAUSED_AFTER_UPDATE_FILE));
    }

    #[test]
    fn paused_after_update_round_trips_owner_only_and_consumes_once() {
        let dir = TempDir::new("round-trip");
        let marker = dir.0.join(PAUSED_AFTER_UPDATE_FILE);
        assert!(!take_paused_after_update_at(&dir.0, "0.3.12"));

        record_paused_after_update_at(&dir.0, " 0.3.12\n").unwrap();
        assert_eq!(std::fs::read_to_string(&marker).unwrap(), "0.3.12\n");
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = std::fs::metadata(&marker).unwrap().permissions().mode() & 0o777;
            assert_eq!(mode, 0o600, "paused-after-update must be mode 0600");
        }

        assert!(take_paused_after_update_at(&dir.0, "0.3.12"));
        assert!(!marker.exists());
        assert!(!take_paused_after_update_at(&dir.0, "0.3.12"));

        for version in ["0.0.0-dev-458", "0.4.0-beta.2", "0.3.12"] {
            record_paused_after_update_at(&dir.0, version).unwrap();
            assert!(take_paused_after_update_at(&dir.0, version));
            assert!(!marker.exists());
        }
    }

    #[test]
    fn paused_after_update_mismatched_version_deletes_stale_marker() {
        let dir = TempDir::new("mismatch");
        let marker = dir.0.join(PAUSED_AFTER_UPDATE_FILE);
        record_paused_after_update_at(&dir.0, "0.3.11").unwrap();

        assert!(!take_paused_after_update_at(&dir.0, "0.3.12"));
        assert!(!marker.exists());
    }

    #[test]
    fn paused_after_update_rejects_invalid_versions_without_writing() {
        let dir = TempDir::new("invalid");
        let marker = dir.0.join(PAUSED_AFTER_UPDATE_FILE);
        let oversized = "a".repeat(PAUSED_AFTER_UPDATE_MAX_BYTES + 1);
        for bad in [
            "",
            "   ",
            "\n\t",
            "0.3.12 beta",
            "0.3.12\t1",
            "0.3.12\n0.3.13",
            "0.3.12\r1",
            "0.3.12\0",
            "0.3.12\u{0007}",
            "0.3.12\u{00A0}1",
            oversized.as_str(),
        ] {
            assert!(
                record_paused_after_update_at(&dir.0, bad).is_err(),
                "expected rejection for {bad:?}"
            );
            assert!(std::fs::symlink_metadata(&marker).is_err());
        }
    }

    #[test]
    fn paused_after_update_take_handles_empty_invalid_utf8_and_oversized_files() {
        let dir = TempDir::new("malformed");
        let marker = dir.0.join(PAUSED_AFTER_UPDATE_FILE);

        for bytes in [
            b"".as_slice(),
            b"   \n".as_slice(),
            b"\xff\xfe\n".as_slice(),
        ] {
            std::fs::write(&marker, bytes).unwrap();
            assert!(!take_paused_after_update_at(&dir.0, ""));
            assert!(!marker.exists());
        }

        // 128-byte version plus trailing newline is 129 bytes on disk and round-trips.
        let fits = "v".repeat(PAUSED_AFTER_UPDATE_MAX_BYTES);
        record_paused_after_update_at(&dir.0, &fits).unwrap();
        assert_eq!(
            std::fs::metadata(&marker).unwrap().len(),
            (PAUSED_AFTER_UPDATE_MAX_BYTES + 1) as u64
        );
        assert!(take_paused_after_update_at(&dir.0, &fits));
        assert!(!marker.exists());

        // A 129-byte version without a trailing newline is rejected and removed.
        let over_version = "v".repeat(PAUSED_AFTER_UPDATE_MAX_BYTES + 1);
        std::fs::write(&marker, over_version.as_bytes()).unwrap();
        assert!(!take_paused_after_update_at(&dir.0, &over_version));
        assert!(!marker.exists());

        // A file larger than 129 bytes is not read and is still removed.
        let too_big = "v".repeat(PAUSED_AFTER_UPDATE_MAX_BYTES + 2);
        std::fs::write(&marker, too_big.as_bytes()).unwrap();
        assert!(!take_paused_after_update_at(&dir.0, &too_big));
        assert!(!marker.exists());
    }

    #[cfg(unix)]
    #[test]
    fn paused_after_update_take_removes_symlink_without_following_and_keeps_directory() {
        let dir = TempDir::new("special");
        let marker = dir.0.join(PAUSED_AFTER_UPDATE_FILE);
        let target = dir.0.join("target");
        std::fs::write(&target, b"0.3.12\n").unwrap();

        std::os::unix::fs::symlink(&target, &marker).unwrap();
        assert!(!take_paused_after_update_at(&dir.0, "0.3.12"));
        assert!(std::fs::symlink_metadata(&marker).is_err());
        assert_eq!(std::fs::read_to_string(&target).unwrap(), "0.3.12\n");

        std::os::unix::fs::symlink(dir.0.join("missing"), &marker).unwrap();
        assert!(!take_paused_after_update_at(&dir.0, "0.3.12"));
        assert!(std::fs::symlink_metadata(&marker).is_err());

        std::fs::create_dir(&marker).unwrap();
        assert!(!take_paused_after_update_at(&dir.0, "0.3.12"));
        assert!(std::fs::symlink_metadata(&marker).unwrap().is_dir());
    }

    #[test]
    fn paused_after_update_clear_is_idempotent() {
        let dir = TempDir::new("clear");
        let marker = dir.0.join(PAUSED_AFTER_UPDATE_FILE);
        clear_paused_after_update_at(&dir.0);
        record_paused_after_update_at(&dir.0, "0.3.12").unwrap();
        assert!(marker.is_file());
        clear_paused_after_update_at(&dir.0);
        assert!(!marker.exists());
        clear_paused_after_update_at(&dir.0);
    }
}
