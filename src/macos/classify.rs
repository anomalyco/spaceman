//! Pure rules [`super::observe_window`] uses to tell a primary window, which
//! tiles, from a dialog, settings window, browser popup, or panel, which floats.

/// The state of a window's title-bar button (`AXFullScreenButton`, `AXZoomButton`).
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(crate) enum TitleButton {
    /// Not exposed.
    Absent,
    /// Exposed but disabled, for now or for good.
    Disabled,
    Enabled,
}

/// The title-bar evidence [`is_dialog`] weighs.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(crate) struct TitleBar {
    pub(crate) fullscreen: TitleButton,
    pub(crate) zoom: TitleButton,
    pub(crate) close: bool,
}

/// Non-title-bar dialog evidence [`is_dialog`] weighs: AppKit Open/Save panel
/// identifiers, dialog action buttons, and Chromium popup window traits
/// (`AXIdentifier`, `AXCancelButton`, `AXDefaultButton`, `AXTitleUIElement`,
/// `AXDocument`). Kept in memory only; never logged or persisted.
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
pub(crate) struct DialogHint {
    pub(crate) file_panel: bool,
    pub(crate) cancel_button: bool,
    pub(crate) default_button: bool,
    pub(crate) browser_popup: bool,
}

impl TitleBar {
    /// Whether the window looks like an application's primary window: it can go
    /// fullscreen (even if that is blocked right now, as while a sheet is attached
    /// or for FaceTime's aspect-locked portrait window), or it can zoom (SwiftUI
    /// and scene-based windows such as FaceTime's landscape window, Phone, News,
    /// Podcasts, Games, Shortcuts and System Settings expose no fullscreen button).
    pub(crate) fn is_primary(self) -> bool {
        self.fullscreen != TitleButton::Absent || self.zoom == TitleButton::Enabled
    }

    /// Whether the window exposes no title-bar buttons at all (`AXCloseButton`,
    /// `AXFullScreenButton`, and `AXZoomButton` all absent).
    pub(crate) fn is_buttonless(self) -> bool {
        !self.close && self.fullscreen == TitleButton::Absent && self.zoom == TitleButton::Absent
    }
}

/// Chromium-family browsers whose tabbed (`TYPE_NORMAL`) and installed web-app
/// (`TYPE_APP`) windows always hide the native `NSWindow` title
/// (`NSWindowTitleHidden`, exposing no `AXTitleUIElement`), while popup
/// (`TYPE_POPUP`), extension pop-out (`TYPE_APP_POPUP`), and undocked DevTools
/// (`TYPE_DEVTOOLS`) windows use a native title bar (`AXTitleUIElement` present).
const CHROMIUM_HIDDEN_TITLE_BUNDLES: &[&str] = &[
    "com.google.Chrome",
    "org.chromium.Chromium",
    "com.brave.Browser",
    "com.microsoft.edgemac",
    "net.imput.helium",
    "company.thebrowser.Browser",
    "company.thebrowser.dia",
    "com.operasoftware.Opera",
    "com.operasoftware.OperaGX",
    "com.operasoftware.OperaNext",
    "com.operasoftware.OperaDeveloper",
];

fn matches_bundle_or_child(bundle_id: &str, base: &str) -> bool {
    let bytes = bundle_id.as_bytes();
    let base = base.as_bytes();
    bytes.eq_ignore_ascii_case(base)
        || (bytes.len() > base.len()
            && bytes[base.len()] == b'.'
            && bytes[..base.len()].eq_ignore_ascii_case(base))
}

fn starts_with_ignore_ascii_case(value: &str, prefix: &str) -> bool {
    value
        .as_bytes()
        .get(..prefix.len())
        .is_some_and(|head| head.eq_ignore_ascii_case(prefix.as_bytes()))
}

fn is_devtools_document(document: &str) -> bool {
    let trimmed = document.trim_start();
    starts_with_ignore_ascii_case(trimmed, "devtools://")
        || starts_with_ignore_ascii_case(trimmed, "chrome-devtools://")
}

fn is_extension_document(document: &str) -> bool {
    let trimmed = document.trim_start();
    starts_with_ignore_ascii_case(trimmed, "chrome-extension://")
        || starts_with_ignore_ascii_case(trimmed, "extension://")
}

/// Whether `AXIdentifier` names an AppKit Open or Save file panel.
pub(crate) fn is_file_panel_identifier(identifier: &str) -> bool {
    identifier.eq_ignore_ascii_case("open-panel")
        || identifier.eq_ignore_ascii_case("save-panel")
        || identifier.eq_ignore_ascii_case("nsopenpanel")
        || identifier.eq_ignore_ascii_case("nssavepanel")
}

/// Whether a Chromium-based browser window is an extension pop-out or popup
/// window (`chrome.windows.create({ type: "popup" })` or
/// `window.open(..., "popup")`) rather than a tabbed browser, PWA, or undocked
/// DevTools window (#485).
///
/// Chromium enables `AXFullScreenButton`, `AXZoomButton`, and `AXSize` on popup
/// windows, so title-bar button and resizability checks alone look primary.
/// Tabbed and PWA windows hide the native `NSWindow` title (`NSWindowTitleHidden`,
/// no `AXTitleUIElement`), even when a tab visits a `chrome-extension://` page,
/// whereas popup and DevTools windows keep a native title bar (`AXTitleUIElement`
/// present) and DevTools identifies itself via `AXDocument` (`devtools://`).
/// Vivaldi's optional "Use Native Window" mode also exposes `AXTitleUIElement`
/// on normal windows, so Vivaldi requires an extension `AXDocument` URL too.
pub(crate) fn is_chromium_popup(
    bundle_id: &str,
    title_ui_element: bool,
    document: Option<&str>,
) -> bool {
    if !title_ui_element || document.is_some_and(is_devtools_document) {
        return false;
    }
    if CHROMIUM_HIDDEN_TITLE_BUNDLES
        .iter()
        .any(|base| matches_bundle_or_child(bundle_id, base))
    {
        return true;
    }
    matches_bundle_or_child(bundle_id, "com.vivaldi.Vivaldi")
        && document.is_some_and(is_extension_document)
}

/// Whether reading `AXZoomButton`'s enabled state (an extra AX round trip) can
/// change [`is_dialog`]'s answer: only a regular application's closable (or
/// default-button) window without a fullscreen button or other dialog hint.
pub(crate) fn needs_zoom_button(
    accessory: bool,
    modal: bool,
    bar: TitleBar,
    hint: DialogHint,
) -> bool {
    !accessory
        && !modal
        && !hint.file_panel
        && !hint.cancel_button
        && !hint.browser_popup
        && bar.fullscreen == TitleButton::Absent
        && (bar.close || hint.default_button)
}

/// Whether to skip the window entirely: an accessory application's buttonless
/// window (a menu-bar popover or overlay).
pub(crate) fn is_ignored(accessory: bool, bar: TitleBar) -> bool {
    accessory && bar.fullscreen != TitleButton::Enabled && !bar.close
}

/// Whether a window floats as a dialog instead of tiling. Modal windows, AppKit
/// Open/Save file panels, windows exposing `AXCancelButton`, Chromium popup and
/// extension pop-out windows, and buttonless windows exposing `AXDefaultButton`
/// always float. A regular application's window with a close button floats
/// unless it looks primary ([`TitleBar::is_primary`]); dialogs and settings
/// windows expose neither a fullscreen button nor an enabled zoom button. An
/// accessory application's window tiles only with an enabled fullscreen button.
pub(crate) fn is_dialog(accessory: bool, modal: bool, bar: TitleBar, hint: DialogHint) -> bool {
    if modal
        || hint.file_panel
        || hint.cancel_button
        || hint.browser_popup
        || (bar.is_buttonless() && hint.default_button)
    {
        return true;
    }
    if accessory {
        return bar.fullscreen != TitleButton::Enabled;
    }
    bar.close && !bar.is_primary()
}
