//! Installing an update on macOS. The verified zip unpacks beside the installed
//! `Spaceman.app` (same volume) into `.Spaceman-update-<version>`; the bundle in
//! it must be `anomaly.spaceman`, satisfy Anomaly's notarized Developer ID
//! requirement (`app/update-requirement.txt`) and carry team `5NZ4Q7NXJ4`.
//! After Spaceman has restored every reachable parked window (inaccessible ones
//! stay saved in `parked-windows.json` for the next launch), the two bundles swap
//! in one step (`renamex_np` with `RENAME_SWAP`) and the new one opens once this process
//! exits (or, at a quit, at the next launch). The old bundle waits in the
//! staging folder until the next launch removes it. A read-only or translocated
//! location never stages an update; it is offered as a download instead.

use std::ffi::{CString, OsString};
use std::fs;
use std::os::unix::ffi::OsStrExt;
use std::os::unix::process::CommandExt;
use std::path::{Component, Path, PathBuf};
use std::process::{Command, Output, Stdio};
use std::sync::atomic::{AtomicU64, Ordering};

const BUNDLE_ID: &str = "anomaly.spaceman";
const TEAM_ID: &str = "5NZ4Q7NXJ4";
const REQUIREMENT: &str = include_str!("../../app/update-requirement.txt");
/// Staging folder prefix created by this updater beside the bundle.
const PREFIX: &str = ".Spaceman-update-";
/// Lowercase staging folder prefix written by Blood Spaceman beta builds;
/// also cleaned up by [`remove_beside`].
const LOWERCASE_PREFIX: &str = ".spaceman-update-";
const APP: &str = "Spaceman.app";
/// The executable whose hash identifies an installed build (`super::receipt`).
pub(super) const EXECUTABLE: &str = "Contents/MacOS/spaceman-agent";
static STAGE_ATTEMPT: AtomicU64 = AtomicU64::new(0);

/// Returns a fresh staging directory beside the installed bundle so each stage
/// attempt uses a unique path and a delayed `discard` never deletes a newer one.
fn next_staging_dir(parent: &Path, label: &str) -> PathBuf {
    let pid = std::process::id();
    loop {
        let attempt = STAGE_ATTEMPT.fetch_add(1, Ordering::Relaxed) + 1;
        let path = parent.join(format!("{PREFIX}{label}-{pid}-{attempt}"));
        if fs::symlink_metadata(&path).is_err() {
            return path;
        }
    }
}

/// An unpacked, verified bundle and the installed bundle it replaces.
#[derive(Clone, Debug, Eq, PartialEq)]
pub(super) struct Staged {
    pub(super) update: PathBuf,
    pub(super) installed: PathBuf,
}

/// The running `Spaceman.app`, when this executable is inside one.
pub(super) fn installed_bundle() -> Option<PathBuf> {
    let executable = std::env::current_exe().ok()?.canonicalize().ok()?;
    let bundle = executable.parent()?.parent()?.parent()?;
    (bundle
        .extension()
        .is_some_and(|extension| extension == "app")
        && bundle.join("Contents/Info.plist").is_file())
    .then(|| bundle.to_path_buf())
}

/// The swap renames inside the bundle's folder, so the folder and bundle must
/// be writable by this user, and the bundle not an App Translocation copy.
pub(super) fn replaceable(bundle: &Path) -> bool {
    let writable = |path: &Path| {
        CString::new(path.as_os_str().as_bytes()).is_ok_and(|path| {
            // SAFETY: `path` is NUL-terminated and outlives the call; access has no side effects.
            unsafe { libc::access(path.as_ptr(), libc::W_OK) == 0 }
        })
    };
    !bundle
        .components()
        .any(|component| component.as_os_str() == "AppTranslocation")
        && bundle.parent().is_some_and(writable)
        && writable(bundle)
}

/// Unpacks `archive` beside `installed` and verifies the bundle in it.
pub(super) fn stage(archive: &Path, installed: &Path, version: &str) -> Result<Staged, String> {
    let parent = installed
        .parent()
        .ok_or("Spaceman.app has no parent folder")?;
    let staging = next_staging_dir(parent, version);
    let result = unpack(archive, &staging).and_then(|update| {
        verify_bundle(&update, REQUIREMENT, Some(TEAM_ID))?;
        Ok(update)
    });
    match result {
        Ok(update) => Ok(Staged {
            update,
            installed: installed.to_path_buf(),
        }),
        Err(error) => {
            drop(fs::remove_dir_all(&staging));
            Err(error)
        }
    }
}

/// Unpacks a zip that must hold exactly `Spaceman.app`, as the release builds it.
fn unpack(archive: &Path, staging: &Path) -> Result<PathBuf, String> {
    if staging.exists() {
        fs::remove_dir_all(staging).map_err(|error| error.to_string())?;
    }
    fs::create_dir(staging).map_err(|error| error.to_string())?;
    let status = Command::new("/usr/bin/ditto")
        .args(["-x", "-k"])
        .arg(archive)
        .arg(staging)
        .stdin(Stdio::null())
        .status()
        .map_err(|error| format!("couldn't run ditto: {error}"))?;
    if !status.success() {
        return Err(format!("couldn't unpack the update ({status})"));
    }
    let entries = fs::read_dir(staging)
        .map_err(|error| error.to_string())?
        .collect::<Result<Vec<_>, _>>()
        .map_err(|error| error.to_string())?
        .into_iter()
        .map(|entry| entry.file_name())
        .collect::<Vec<_>>();
    if entries.len() != 1 || entries[0] != APP {
        return Err("the update must hold exactly Spaceman.app".into());
    }
    let app = staging.join(APP);
    verify_confined(staging, &app)?;
    Ok(app)
}

/// Ensures the unpacked `Spaceman.app` is a real directory with no traversal components
/// and no symlinks (direct or chained) resolving outside `staging/Spaceman.app`.
fn verify_confined(staging: &Path, app: &Path) -> Result<(), String> {
    let staging_root = fs::canonicalize(staging).map_err(|error| error.to_string())?;
    let meta = fs::symlink_metadata(app).map_err(|error| error.to_string())?;
    if !meta.file_type().is_dir() {
        return Err("the update must hold a real Spaceman.app directory".into());
    }
    let bundle_root = staging_root.join(APP);
    let mut dirs = vec![bundle_root.clone()];
    while let Some(dir) = dirs.pop() {
        for entry in fs::read_dir(&dir).map_err(|error| error.to_string())? {
            let entry = entry.map_err(|error| error.to_string())?;
            let name = entry.file_name();
            let mut components = Path::new(&name).components();
            if !matches!(components.next(), Some(Component::Normal(_)))
                || components.next().is_some()
            {
                return Err("the update archive contains an unsafe path component".into());
            }
            let path = dir.join(&name);
            let kind = fs::symlink_metadata(&path)
                .map_err(|error| error.to_string())?
                .file_type();
            if kind.is_symlink() {
                let target = fs::read_link(&path).map_err(|error| error.to_string())?;
                let mut hops = 0;
                if resolve_symlink_within(&bundle_root, &dir, &target, &mut hops).is_none() {
                    return Err("the update archive contains a symlink outside the bundle".into());
                }
            } else if kind.is_dir() {
                dirs.push(path);
            }
        }
    }
    Ok(())
}

fn resolve_symlink_within(
    root: &Path,
    start_dir: &Path,
    target: &Path,
    hops: &mut usize,
) -> Option<PathBuf> {
    // Bound total symlink traversals (like POSIX/XNU ELOOP), not just recursion
    // stack depth, so doubling chains (`s1 -> s0/s0`, `s2 -> s1/s1`, ...) fail fast.
    const MAX_SYMLINK_HOPS: usize = 32;
    *hops += 1;
    if *hops > MAX_SYMLINK_HOPS || target.is_absolute() {
        return None;
    }
    let mut current = start_dir.to_path_buf();
    for component in target.components() {
        match component {
            Component::CurDir => {}
            Component::ParentDir => {
                if current == root || !current.pop() {
                    return None;
                }
            }
            Component::Normal(part) => {
                current.push(part);
                if let Ok(meta) = fs::symlink_metadata(&current)
                    && meta.file_type().is_symlink()
                {
                    let next = fs::read_link(&current).ok()?;
                    let parent = current.parent()?;
                    current = resolve_symlink_within(root, parent, &next, hops)?;
                }
            }
            Component::RootDir | Component::Prefix(_) => return None,
        }
    }
    current.starts_with(root).then_some(current)
}

/// Parses a 1-, 2-, or 3-part numeric macOS version (`"26"`, `"14.0"`, `"15.2.1"`).
fn parse_os_version(raw: &str) -> Option<(u32, u32, u32)> {
    let parse = |part: &str| {
        (!part.is_empty() && part.bytes().all(|byte| byte.is_ascii_digit()))
            .then(|| part.parse::<u32>().ok())
            .flatten()
    };
    let mut parts = raw.split('.');
    let major = parse(parts.next()?)?;
    let minor = match parts.next() {
        Some(part) => parse(part)?,
        None => 0,
    };
    let patch = match parts.next() {
        Some(part) => parse(part)?,
        None => 0,
    };
    parts.next().is_none().then_some((major, minor, patch))
}

/// Checks the bundle's code signature against `requirement`, its identifier, its
/// minimum macOS version, and its signing team before anything runs from it.
fn verify_bundle(bundle: &Path, requirement: &str, team: Option<&str>) -> Result<(), String> {
    verify_bundle_with(bundle, requirement, team, &mut |program, args| {
        Command::new(program)
            .args(args)
            .stdin(Stdio::null())
            .output()
    })
}

/// [`verify_bundle`] with the tool runner passed in. The signature is checked first:
/// `--strict` seals `Contents/Info.plist`, so `PlistBuddy` only ever reads a plist the
/// signature vouches for, never one an unsigned or tampered bundle supplies.
fn verify_bundle_with(
    bundle: &Path,
    requirement: &str,
    team: Option<&str>,
    run: &mut dyn FnMut(&str, &[OsString]) -> std::io::Result<Output>,
) -> Result<(), String> {
    let output = run(
        "/usr/bin/codesign",
        &[
            "--verify".into(),
            "--deep".into(),
            "--strict".into(),
            format!("-R={}", requirement.trim()).into(),
            bundle.into(),
        ],
    )
    .map_err(|error| format!("couldn't run codesign: {error}"))?;
    if !output.status.success() {
        return Err(format!(
            "the update's code signature is not Anomaly's notarized Developer ID: {}",
            String::from_utf8_lossy(&output.stderr).trim()
        ));
    }
    let plist = bundle.join("Contents/Info.plist");
    let output = run(
        "/usr/libexec/PlistBuddy",
        &[
            "-c".into(),
            "Print :CFBundleIdentifier".into(),
            plist.clone().into(),
        ],
    )
    .map_err(|error| format!("couldn't run PlistBuddy: {error}"))?;
    if !output.status.success() || String::from_utf8_lossy(&output.stdout).trim() != BUNDLE_ID {
        return Err(format!("the update is not {BUNDLE_ID}"));
    }
    let output = run(
        "/usr/libexec/PlistBuddy",
        &[
            "-c".into(),
            "Print :LSMinimumSystemVersion".into(),
            plist.into(),
        ],
    )
    .map_err(|error| format!("couldn't run PlistBuddy: {error}"))?;
    if !output.status.success() {
        return Err("the update is missing LSMinimumSystemVersion".into());
    }
    let required_raw = String::from_utf8_lossy(&output.stdout).trim().to_owned();
    let Some(required) = parse_os_version(&required_raw) else {
        return Err("the update has an invalid LSMinimumSystemVersion".into());
    };
    let output = run("/usr/bin/sw_vers", &["-productVersion".into()])
        .map_err(|error| format!("couldn't run sw_vers: {error}"))?;
    let host_raw = String::from_utf8_lossy(&output.stdout).trim().to_owned();
    let host = output
        .status
        .success()
        .then(|| parse_os_version(&host_raw))
        .flatten()
        .ok_or("couldn't determine this Mac's macOS version")?;
    if required > host {
        return Err(format!(
            "the update requires macOS {required_raw}, and this Mac is running macOS {host_raw}"
        ));
    }
    if let Some(team) = team {
        let output = run(
            "/usr/bin/codesign",
            &["--display".into(), "--verbose=2".into(), bundle.into()],
        )
        .map_err(|error| format!("couldn't run codesign: {error}"))?;
        let expected = format!("TeamIdentifier={team}");
        if !String::from_utf8_lossy(&output.stderr)
            .lines()
            .any(|line| line.trim() == expected)
        {
            return Err(format!("the update is not signed by team {team}"));
        }
    }
    Ok(())
}

/// Failure while installing a staged update, split at the atomic `RENAME_SWAP`
/// boundary so callers never delete the previous bundle or mark the install
/// failed once the new bundle is already in place.
#[derive(Clone, Debug, Eq, PartialEq)]
pub(super) enum InstallError {
    /// Verification or `RENAME_SWAP` failed; the installed bundle is untouched.
    BeforeSwap(String),
    /// `RENAME_SWAP` succeeded (the staging folder now holds the previous
    /// bundle), but spawning the relaunch helper failed.
    Relaunch(String),
}

/// Checks the staged bundle once more and swaps it in; with `relaunch`, opens
/// it once this process has exited, else it starts at the next launch (a
/// quit). Called only after every reachable parked window is restored;
/// inaccessible ones stay saved in `parked-windows.json` for the next launch.
pub(super) fn install(staged: &Staged, relaunch: bool) -> Result<(), InstallError> {
    install_with(
        staged,
        relaunch,
        |bundle| verify_bundle(bundle, REQUIREMENT, Some(TEAM_ID)),
        swap,
        spawn_relaunch,
    )
}

fn install_with(
    staged: &Staged,
    relaunch: bool,
    verify: impl FnOnce(&Path) -> Result<(), String>,
    swap_bundle: impl FnOnce(&Staged) -> Result<(), String>,
    relaunch_app: impl FnOnce(&Path) -> Result<(), String>,
) -> Result<(), InstallError> {
    verify(&staged.update).map_err(InstallError::BeforeSwap)?;
    swap_bundle(staged).map_err(InstallError::BeforeSwap)?;
    if !relaunch {
        return Ok(());
    }
    relaunch_app(&staged.installed).map_err(InstallError::Relaunch)
}

fn spawn_relaunch(installed: &Path) -> Result<(), String> {
    Command::new("/bin/sh")
        .args([
            "-c",
            "while kill -0 \"$SPACEMAN_PID\" 2>/dev/null; do sleep 0.2; done; exec /usr/bin/open \"$SPACEMAN_BUNDLE\"",
        ])
        .env("SPACEMAN_PID", std::process::id().to_string())
        .env("SPACEMAN_BUNDLE", installed)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        // Its own process group, so nothing that ends Spaceman's group ends it.
        .process_group(0)
        .spawn()
        .map(drop)
        .map_err(|error| format!("couldn't schedule the relaunch: {error}"))
}

/// Afterwards the installed path holds the update and the staging folder the
/// previous version.
fn swap(staged: &Staged) -> Result<(), String> {
    let from =
        CString::new(staged.update.as_os_str().as_bytes()).map_err(|error| error.to_string())?;
    let to =
        CString::new(staged.installed.as_os_str().as_bytes()).map_err(|error| error.to_string())?;
    // SAFETY: Both paths are NUL-terminated and outlive the call.
    if unsafe { libc::renamex_np(from.as_ptr(), to.as_ptr(), libc::RENAME_SWAP) } != 0 {
        return Err(format!(
            "couldn't swap in the updated Spaceman.app: {}",
            std::io::Error::last_os_error()
        ));
    }
    Ok(())
}

/// Removes a staged update Spaceman won't install.
pub(super) fn discard(staged: &Staged) {
    if let Some(folder) = staged.update.parent() {
        drop(fs::remove_dir_all(folder));
    }
}

/// Removes every staging folder beside `bundle` except `keep`: earlier updates,
/// and the bundle an update replaced once the new one runs. Never the bundle
/// itself, and never a symlink.
pub(super) fn remove_beside(bundle: &Path, keep: Option<&Path>) {
    let Some(folder) = bundle
        .parent()
        .and_then(|folder| folder.canonicalize().ok())
    else {
        return;
    };
    let Ok(entries) = fs::read_dir(&folder) else {
        return;
    };
    let keep = keep.and_then(Path::parent).and_then(Path::file_name);
    let running = bundle
        .canonicalize()
        .ok()
        .and_then(|bundle| bundle.parent().map(Path::to_path_buf));
    for entry in entries.flatten() {
        let name = entry.file_name();
        let path = entry.path();
        if entry.file_type().is_ok_and(|kind| kind.is_dir())
            && name
                .to_str()
                .is_some_and(|name| name.starts_with(PREFIX) || name.starts_with(LOWERCASE_PREFIX))
            && Some(name.as_os_str()) != keep
            && running.as_deref() != Some(path.as_path())
        {
            drop(fs::remove_dir_all(path));
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn temporary(name: &str) -> PathBuf {
        let path =
            std::env::temp_dir().join(format!("spaceman-bundle-{name}-{}", std::process::id()));
        drop(fs::remove_dir_all(&path));
        fs::create_dir_all(&path).unwrap();
        path.canonicalize().unwrap()
    }

    /// A minimal ad-hoc signed `Spaceman.app` with `identifier`.
    fn bundle(root: &Path, identifier: &str) -> PathBuf {
        let bundle = root.join(APP);
        fs::create_dir_all(bundle.join("Contents/MacOS")).unwrap();
        fs::copy("/usr/bin/true", bundle.join(EXECUTABLE)).unwrap();
        fs::write(
            bundle.join("Contents/Info.plist"),
            format!(
                "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<plist version=\"1.0\"><dict>\
                 <key>CFBundleIdentifier</key><string>{identifier}</string>\
                 <key>CFBundleExecutable</key><string>spaceman-agent</string>\
                 <key>LSMinimumSystemVersion</key><string>14.0</string>\
                 </dict></plist>"
            ),
        )
        .unwrap();
        let status = Command::new("/usr/bin/codesign")
            .args(["--force", "--sign", "-", "--identifier", identifier])
            .arg(&bundle)
            .stderr(Stdio::null())
            .status()
            .unwrap();
        assert!(status.success());
        bundle
    }

    #[test]
    fn the_developer_id_requirement_compiles_and_names_the_team() {
        assert!(REQUIREMENT.contains(&format!("leaf[subject.OU] = \"{TEAM_ID}\"")));
        assert!(REQUIREMENT.contains(&format!("identifier \"{BUNDLE_ID}\"")));
        assert!(REQUIREMENT.trim_end().ends_with("and notarized"));
        let status = Command::new("/usr/bin/csreq")
            .arg(format!("-r={}", REQUIREMENT.trim()))
            .arg("-t")
            .stdout(Stdio::null())
            .status()
            .unwrap();
        assert!(status.success());
    }

    #[test]
    fn only_anomalys_signature_team_and_identity_pass() {
        let root = temporary("verify");
        let app = bundle(&root, BUNDLE_ID);
        let identifier = "identifier \"anomaly.spaceman\"";
        // An ad-hoc signature satisfies a plain identifier requirement…
        verify_bundle(&app, identifier, None).unwrap();
        // …but has no team, and never satisfies Anomaly's Developer ID requirement.
        assert!(verify_bundle(&app, identifier, Some(TEAM_ID)).is_err());
        let error = verify_bundle(&app, REQUIREMENT, None).unwrap_err();
        assert!(error.contains("code signature"), "{error}");
        let other = bundle(&root.join("other"), "com.kitlangton.spaceman");
        let error =
            verify_bundle(&other, "identifier \"com.kitlangton.spaceman\"", None).unwrap_err();
        assert!(error.contains("not anomaly.spaceman"), "{error}");
        // A modified bundle no longer satisfies its signature.
        fs::write(app.join(EXECUTABLE), b"tampered").unwrap();
        assert!(verify_bundle(&app, identifier, None).is_err());
        drop(fs::remove_dir_all(root));
    }

    /// Runs nothing: records the tool and its first argument, and answers `code` and `stdout`.
    fn record(
        calls: &std::cell::RefCell<Vec<String>>,
        program: &str,
        args: &[OsString],
        code: i32,
    ) -> std::io::Result<Output> {
        use std::os::unix::process::ExitStatusExt;
        let first = args.first().map(|arg| arg.to_string_lossy().into_owned());
        calls
            .borrow_mut()
            .push(format!("{program} {}", first.unwrap_or_default()));
        let stdout = if program == "/usr/bin/sw_vers" {
            "15.0"
        } else if args
            .get(1)
            .is_some_and(|arg| arg == "Print :LSMinimumSystemVersion")
        {
            "14.0"
        } else {
            BUNDLE_ID
        };
        Ok(Output {
            status: std::process::ExitStatus::from_raw(code << 8),
            stdout: stdout.as_bytes().to_vec(),
            stderr: format!("TeamIdentifier={TEAM_ID}").into_bytes(),
        })
    }

    #[test]
    fn the_signature_is_verified_before_the_plist_is_read() {
        let bundle = Path::new("/nonexistent/Spaceman.app");
        let calls = std::cell::RefCell::new(Vec::new());
        verify_bundle_with(bundle, REQUIREMENT, Some(TEAM_ID), &mut |program, args| {
            record(&calls, program, args, 0)
        })
        .unwrap();
        assert_eq!(
            calls.take(),
            [
                "/usr/bin/codesign --verify",
                "/usr/libexec/PlistBuddy -c",
                "/usr/libexec/PlistBuddy -c",
                "/usr/bin/sw_vers -productVersion",
                "/usr/bin/codesign --display",
            ]
        );

        // A bad signature stops before anything reads the bundle's own plist.
        let error = verify_bundle_with(bundle, REQUIREMENT, Some(TEAM_ID), &mut |program, args| {
            record(
                &calls,
                program,
                args,
                i32::from(program == "/usr/bin/codesign"),
            )
        })
        .unwrap_err();
        assert!(error.contains("code signature"), "{error}");
        assert_eq!(calls.take(), ["/usr/bin/codesign --verify"]);
    }

    #[test]
    fn a_zip_must_hold_exactly_spaceman_app() {
        let root = temporary("unpack");
        let app = bundle(&root.join("source"), BUNDLE_ID);
        let zip = |name: &str, extra: bool| {
            let archive = root.join(name);
            let mut command = Command::new("/usr/bin/ditto");
            command.args(["-c", "-k"]);
            if extra {
                fs::write(root.join("source/extra"), "x").unwrap();
                command.arg(root.join("source"));
            } else {
                command.arg("--keepParent").arg(&app);
            }
            assert!(command.arg(&archive).status().unwrap().success());
            archive
        };
        let staging = root.join(format!("{PREFIX}9.9.9"));
        fs::create_dir_all(staging.join("stale")).unwrap();
        let unpacked = unpack(&zip("good.zip", false), &staging).unwrap();
        assert_eq!(unpacked, staging.join(APP));
        assert!(!staging.join("stale").exists());
        verify_bundle(&unpacked, "identifier \"anomaly.spaceman\"", None).unwrap();
        assert!(unpack(&zip("extra.zip", true), &staging).is_err());
        drop(fs::remove_dir_all(root));
    }

    #[test]
    fn the_swap_exchanges_bundles_and_launch_cleanup_removes_the_old_one() {
        let root = temporary("swap");
        let installed = root.join(APP);
        fs::create_dir_all(installed.join("Contents")).unwrap();
        fs::write(installed.join("Contents/version"), "old").unwrap();
        let staging = root.join(format!("{PREFIX}9.9.9"));
        let update = staging.join(APP);
        fs::create_dir_all(update.join("Contents")).unwrap();
        fs::write(update.join("Contents/version"), "new").unwrap();
        let older = root.join(format!("{PREFIX}9.9.8"));
        fs::create_dir_all(older.join(APP)).unwrap();
        fs::create_dir_all(root.join("Other.app")).unwrap();

        let staged = Staged {
            update: update.clone(),
            installed: installed.clone(),
        };
        remove_beside(&installed, Some(&update));
        assert!(!older.exists(), "an earlier update is removed");
        assert!(staging.exists(), "the staged update stays");

        swap(&staged).unwrap();
        assert_eq!(
            fs::read_to_string(installed.join("Contents/version")).unwrap(),
            "new"
        );
        assert_eq!(
            fs::read_to_string(update.join("Contents/version")).unwrap(),
            "old"
        );

        remove_beside(&installed, None);
        assert!(
            !staging.exists(),
            "the replaced bundle goes at the next launch"
        );
        assert!(installed.exists());
        assert!(root.join("Other.app").exists(), "only the prefix is ours");
        drop(fs::remove_dir_all(root));
    }

    #[test]
    fn a_bundle_running_from_a_staging_folder_keeps_that_folder() {
        let root = temporary("inside");
        let staging = root.join(format!("{PREFIX}9.9.9"));
        let bundle = staging.join(APP);
        fs::create_dir_all(bundle.join("Contents")).unwrap();
        remove_beside(&bundle, None);
        assert!(bundle.exists());
        drop(fs::remove_dir_all(root));
    }

    #[test]
    fn translocated_and_read_only_locations_are_not_replaceable() {
        let root = temporary("replaceable");
        let app = root.join(APP);
        fs::create_dir_all(&app).unwrap();
        assert!(replaceable(&app));
        assert!(!replaceable(&root.join("AppTranslocation/x/Spaceman.app")));
        assert!(!replaceable(Path::new("/System/Applications/Spaceman.app")));
        drop(fs::remove_dir_all(root));
    }

    #[test]
    fn install_distinguishes_pre_swap_and_post_swap_relaunch_failures() {
        let root = temporary("install-errors");
        let installed = root.join(APP);
        fs::create_dir_all(installed.join("Contents")).unwrap();
        fs::write(installed.join("Contents/version"), "old").unwrap();
        let staging = root.join(format!("{PREFIX}9.9.9"));
        let update = staging.join(APP);
        fs::create_dir_all(update.join("Contents")).unwrap();
        fs::write(update.join("Contents/version"), "new").unwrap();
        let staged = Staged {
            update: update.clone(),
            installed: installed.clone(),
        };

        // Verification failure happens before swap; bundles stay untouched.
        let err = install_with(
            &staged,
            true,
            |_| Err("bad signature".into()),
            swap,
            |_| Ok(()),
        )
        .unwrap_err();
        assert_eq!(err, InstallError::BeforeSwap("bad signature".into()));
        assert_eq!(
            fs::read_to_string(installed.join("Contents/version")).unwrap(),
            "old"
        );

        // Relaunch spawn failure after RENAME_SWAP reports Relaunch and leaves backup intact.
        let err = install_with(
            &staged,
            true,
            |_| Ok(()),
            swap,
            |_| Err("couldn't schedule the relaunch: EAGAIN".into()),
        )
        .unwrap_err();
        assert_eq!(
            err,
            InstallError::Relaunch("couldn't schedule the relaunch: EAGAIN".into())
        );
        assert_eq!(
            fs::read_to_string(installed.join("Contents/version")).unwrap(),
            "new"
        );
        assert_eq!(
            fs::read_to_string(update.join("Contents/version")).unwrap(),
            "old"
        );
        drop(fs::remove_dir_all(root));
    }

    #[test]
    fn staging_attempts_get_unique_dirs_and_remove_beside_cleans_old_ones() {
        let root = temporary("unique-stage");
        let installed = root.join(APP);
        fs::create_dir_all(&installed).unwrap();

        let first = next_staging_dir(&root, "0.3.3-aaaaaaaaaaaa");
        let second = next_staging_dir(&root, "0.3.3-aaaaaaaaaaaa");
        assert_ne!(first, second);
        for dir in [&first, &second] {
            let name = dir.file_name().unwrap().to_str().unwrap();
            assert!(name.starts_with(&format!("{PREFIX}0.3.3-aaaaaaaaaaaa-")));
            fs::create_dir_all(dir.join(APP)).unwrap();
        }

        // Discarding the first attempt leaves the second untouched.
        discard(&Staged {
            update: first.join(APP),
            installed: installed.clone(),
        });
        assert!(!first.exists());
        assert!(second.join(APP).is_dir());

        // `remove_beside` cleans earlier attempt dirs while keeping the active one.
        let third = next_staging_dir(&root, "0.3.3-aaaaaaaaaaaa");
        fs::create_dir_all(third.join(APP)).unwrap();
        remove_beside(&installed, Some(&third.join(APP)));
        assert!(!second.exists());
        assert!(third.exists());

        remove_beside(&installed, None);
        assert!(!third.exists());
        drop(fs::remove_dir_all(root));
    }

    #[test]
    fn verify_confined_allows_internal_symlinks_and_rejects_escapes() {
        use std::os::unix::fs::symlink;

        let root = temporary("confined");
        let staging = root.join(format!("{PREFIX}9.9.9"));
        let app = staging.join(APP);
        fs::create_dir_all(app.join("Contents/MacOS")).unwrap();
        fs::create_dir_all(app.join("Contents/Resources")).unwrap();
        fs::write(app.join("Contents/Resources/data"), "ok").unwrap();

        // Relative symlink staying inside Spaceman.app is allowed.
        symlink("../Resources/data", app.join("Contents/MacOS/data")).unwrap();
        verify_confined(&staging, &app).unwrap();

        // Escaping relative symlink is rejected.
        symlink("../../../outside", app.join("Contents/MacOS/escape")).unwrap();
        assert!(verify_confined(&staging, &app).is_err());
        fs::remove_file(app.join("Contents/MacOS/escape")).unwrap();

        // Absolute symlink is rejected.
        symlink("/etc/hosts", app.join("Contents/MacOS/abs")).unwrap();
        assert!(verify_confined(&staging, &app).is_err());
        fs::remove_file(app.join("Contents/MacOS/abs")).unwrap();

        // Chained symlink whose combined traversal escapes Spaceman.app is rejected.
        symlink("..", app.join("Contents/MacOS/up")).unwrap();
        symlink("up/../../outside", app.join("Contents/MacOS/chained")).unwrap();
        assert!(verify_confined(&staging, &app).is_err());
        fs::remove_file(app.join("Contents/MacOS/chained")).unwrap();
        fs::remove_file(app.join("Contents/MacOS/up")).unwrap();

        // Doubling symlink chain (exponential expansion under depth-only caps) fails fast.
        symlink(".", app.join("Contents/MacOS/s0")).unwrap();
        for i in 1..=10 {
            let prev = format!("s{}/s{}", i - 1, i - 1);
            symlink(&prev, app.join(format!("Contents/MacOS/s{i}"))).unwrap();
        }
        assert!(verify_confined(&staging, &app).is_err());
        for i in 0..=10 {
            fs::remove_file(app.join(format!("Contents/MacOS/s{i}"))).unwrap();
        }

        // Symlinked Spaceman.app root is rejected.
        let real_outside = root.join("outside.app");
        fs::create_dir_all(&real_outside).unwrap();
        let sym_staging = root.join(format!("{PREFIX}9.9.10"));
        fs::create_dir_all(&sym_staging).unwrap();
        symlink(&real_outside, sym_staging.join(APP)).unwrap();
        assert!(verify_confined(&sym_staging, &sym_staging.join(APP)).is_err());

        drop(fs::remove_dir_all(root));
    }

    #[test]
    fn minimum_system_version_is_checked_against_host_macos() {
        use std::os::unix::process::ExitStatusExt;

        let check = |min_os: Option<&str>, host_os: Option<&str>| {
            verify_bundle_with(
                Path::new("/nonexistent/Spaceman.app"),
                REQUIREMENT,
                Some(TEAM_ID),
                &mut |program, args| {
                    let (code, stdout) = if program == "/usr/bin/sw_vers" {
                        match host_os {
                            Some(version) => (0, version),
                            None => (1, ""),
                        }
                    } else if args
                        .get(1)
                        .is_some_and(|arg| arg == "Print :LSMinimumSystemVersion")
                    {
                        match min_os {
                            Some(version) => (0, version),
                            None => (1, ""),
                        }
                    } else {
                        (0, BUNDLE_ID)
                    };
                    Ok(Output {
                        status: std::process::ExitStatus::from_raw(code << 8),
                        stdout: stdout.as_bytes().to_vec(),
                        stderr: format!("TeamIdentifier={TEAM_ID}").into_bytes(),
                    })
                },
            )
        };

        assert_eq!(check(Some("14.0"), Some("14.0.0")), Ok(()));
        assert_eq!(check(Some("14.0"), Some("15.2.1")), Ok(()));
        assert_eq!(check(Some("26"), Some("26.0")), Ok(()));
        assert_eq!(check(Some("26"), Some("26.0.1")), Ok(()));

        assert_eq!(
            check(Some("26.1"), Some("26.0.1")),
            Err("the update requires macOS 26.1, and this Mac is running macOS 26.0.1".into())
        );
        assert_eq!(
            check(Some("27"), Some("26.4")),
            Err("the update requires macOS 27, and this Mac is running macOS 26.4".into())
        );

        let missing = check(None, Some("26.0")).unwrap_err();
        assert!(missing.contains("LSMinimumSystemVersion"), "{missing}");
        for invalid in ["", "14.", "14.x", "+14.0", "14.0.0.1", "14.0-beta"] {
            let error = check(Some(invalid), Some("26.0")).unwrap_err();
            assert!(
                error.contains("LSMinimumSystemVersion"),
                "{invalid}: {error}"
            );
        }
        assert!(check(Some("14.0"), None).is_err());
        assert!(check(Some("14.0"), Some("unknown")).is_err());
    }

    #[test]
    fn remove_beside_cleans_lowercase_staging_dirs_with_same_guards() {
        use std::os::unix::fs::symlink;

        let root = temporary("lowercase-cleanup");
        let installed = root.join(APP);
        fs::create_dir_all(&installed).unwrap();

        let stale = root.join(format!("{LOWERCASE_PREFIX}0.4.0-1"));
        fs::create_dir_all(stale.join(APP)).unwrap();
        let kept = root.join(format!("{LOWERCASE_PREFIX}0.4.0-2"));
        let kept_app = kept.join(APP);
        fs::create_dir_all(&kept_app).unwrap();
        let target = root.join("KeepTarget");
        fs::create_dir_all(&target).unwrap();
        let link = root.join(format!("{LOWERCASE_PREFIX}link"));
        symlink(&target, &link).unwrap();
        let file = root.join(format!("{LOWERCASE_PREFIX}file"));
        fs::write(&file, b"x").unwrap();

        remove_beside(&installed, Some(&kept_app));
        assert!(!stale.exists(), "lowercase staging dir is removed");
        assert!(kept.exists(), "kept lowercase staging dir stays");
        assert!(fs::symlink_metadata(&link).is_ok(), "symlink stays");
        assert!(target.exists(), "symlink target stays");
        assert!(file.is_file(), "regular file stays");

        // Running from inside a lowercase staging dir keeps it too.
        remove_beside(&kept_app, None);
        assert!(kept_app.exists());

        remove_beside(&installed, None);
        assert!(!kept.exists());
        drop(fs::remove_dir_all(root));
    }
}
