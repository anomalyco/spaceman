//! Giving the keyboard to Finder's desktop when a workspace has no window left to focus (#1098).

use objc2::rc::{Retained, autoreleasepool};
use objc2_app_kit::{NSApplicationActivationOptions, NSRunningApplication};
use objc2_application_services::{AXError, AXUIElement};
use objc2_core_foundation::{CFArray, CFBoolean, CFString};
use objc2_foundation::ns_string;

use crate::{AppInstanceId, PhysicalWindowId};

use crate::macos::{
    app_instance_with_pid,
    ax::{application_element, attribute, cf_array_items, is_desktop_role, set_attribute},
    focused_window,
};

fn finder() -> Option<Retained<NSRunningApplication>> {
    NSRunningApplication::runningApplicationsWithBundleIdentifier(ns_string!("com.apple.finder"))
        .firstObject()
}

/// The running Finder, which owns the desktop.
#[must_use]
pub fn desktop_application() -> Option<AppInstanceId> {
    autoreleasepool(|_| {
        let finder = finder()?;
        let pid = finder.processIdentifier();
        (pid > 0).then(|| app_instance_with_pid(&finder, pid))
    })
}

/// Brings Finder forward so its desktop takes the keyboard from `holder`, without opening or
/// raising any window. Does nothing when Finder is hidden or lists a window of its own (one in
/// the Dock or on a hidden workspace included), which would take the keyboard instead, or once
/// `holder` no longer has focus. Returns whether Finder accepted.
pub fn focus_desktop(holder: &PhysicalWindowId) -> bool {
    autoreleasepool(|_| {
        let Some(finder) = finder().filter(|finder| !finder.isHidden()) else {
            return false;
        };
        let pid = finder.processIdentifier();
        if pid <= 0 {
            return false;
        }
        let element = application_element(pid);
        if !lists_only_desktop(&element) || focused_window().as_ref() != Some(holder) {
            return false;
        }
        // Both ways, as for a window: macOS 14 and later honour `AXFrontmost`, older ones AppKit.
        let frontmost =
            set_attribute(&element, "AXFrontmost", CFBoolean::new(true)) == AXError::Success;
        let activated = finder.activateWithOptions(NSApplicationActivationOptions::empty());
        frontmost || activated
    })
}

/// Whether Finder answers and every entry in its `AXWindows` is the desktop.
fn lists_only_desktop(finder: &AXUIElement) -> bool {
    attribute::<CFArray>(finder, "AXWindows").is_ok_and(|windows| {
        cf_array_items::<AXUIElement>(&windows).all(|entry| {
            let read = |name| {
                attribute::<CFString>(entry, name)
                    .ok()
                    .map(|value| value.to_string())
            };
            is_desktop_entry(read("AXRole").as_deref(), read("AXSubrole").as_deref())
        })
    })
}

/// Finder lists its desktop as an `AXScrollArea`, not always with the `AXDesktop` subrole. An
/// entry whose role is unreadable may be a window.
fn is_desktop_entry(role: Option<&str>, subrole: Option<&str>) -> bool {
    role == Some("AXScrollArea") || is_desktop_role(role, subrole)
}

#[cfg(test)]
mod tests {
    use super::is_desktop_entry;

    #[test]
    fn only_finders_desktop_entries_count_as_the_desktop() {
        assert!(is_desktop_entry(Some("AXScrollArea"), Some("AXDesktop")));
        assert!(is_desktop_entry(Some("AXScrollArea"), None));
        assert!(is_desktop_entry(Some("AXDesktop"), None));
        assert!(!is_desktop_entry(
            Some("AXWindow"),
            Some("AXStandardWindow")
        ));
        assert!(!is_desktop_entry(None, None));
    }
}
