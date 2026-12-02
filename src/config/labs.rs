//! `[labs]`: experimental features, each behind its own switch and off by default.

use serde::{Deserialize, Serialize};

/// The `[labs]` table: experimental features, each behind its own switch and off by default.
/// With every switch off Spaceman behaves exactly as if Labs did not exist.
///
/// Retired Labs remain deserializable (never serialized) so existing `config.toml` files
/// continue to load cleanly under `deny_unknown_fields`.
#[derive(Clone, Copy, Debug, Default, Deserialize, Eq, PartialEq, Serialize)]
#[serde(deny_unknown_fields)]
pub struct LabsConfig {
    /// The i3/sway-style Scratchpad ([`crate::scratchpad`]) and its `⌥\\` / `⌥⇧\\` shortcuts.
    #[serde(default)]
    pub scratchpad: bool,
    /// Settings › Activity: the live arrangement log, doctor diagnostics, and process vitals.
    #[serde(default)]
    pub activity: bool,
    /// A tile the pointer rests on takes focus, without a click.
    #[serde(default)]
    pub focus_follows_mouse: bool,
    /// Holding the shortcuts' base modifier and Shift (`⌥⇧` by default) shows a card on the
    /// window under the pointer to send it to a workspace, float, pin or swap it.
    #[serde(default)]
    pub window_overlay: bool,
    /// `⌘Tab` and `⌘⇧Tab` open Spaceman's Desk Switcher across workspaces instead of the Dock's
    /// app switcher, under a watchdog that gives native `⌘Tab` back if Spaceman dies.
    #[serde(default)]
    pub command_tab: bool,

    // --- Retired Labs (accepted on read for backward compatibility, never serialized) ---
    #[serde(default, skip_serializing)]
    #[allow(dead_code)]
    portrait_edge_rows: bool,
    #[serde(default, skip_serializing)]
    #[allow(dead_code)]
    physical_displays: bool,
    #[serde(default, skip_serializing)]
    #[allow(dead_code)]
    recent_focus: bool,
    #[serde(default, skip_serializing)]
    #[allow(dead_code)]
    swipe_switch: bool,
    #[serde(default, skip_serializing)]
    #[allow(dead_code)]
    empty_workspace_focus: bool,
    #[serde(default, skip_serializing)]
    #[allow(dead_code)]
    float_follows_display: bool,
    #[serde(default, skip_serializing)]
    #[allow(dead_code)]
    workspace_steps: bool,
    /// Legacy fallback for `settings.trackpad_swipe_fingers = 4` when that setting is unset.
    #[serde(default, skip_serializing)]
    pub(crate) four_finger_swipe: bool,
    #[serde(default, skip_serializing)]
    #[allow(dead_code)]
    single_window_height: bool,
    #[serde(default, skip_serializing)]
    #[allow(dead_code)]
    route_all_windows: bool,
    #[serde(default, skip_serializing)]
    #[allow(dead_code)]
    menu_bar_icon_style: bool,
}

impl LabsConfig {
    /// Builds a [`LabsConfig`] by asking `enabled` for each [`LabFeature`].
    #[must_use]
    pub fn from_fn(mut enabled: impl FnMut(LabFeature) -> bool) -> Self {
        Self {
            scratchpad: enabled(LabFeature::Scratchpad),
            activity: enabled(LabFeature::Activity),
            focus_follows_mouse: enabled(LabFeature::FocusFollowsMouse),
            window_overlay: enabled(LabFeature::WindowOverlay),
            command_tab: enabled(LabFeature::CommandTab),
            ..Self::default()
        }
    }

    /// Whether `feature`'s switch is on.
    #[must_use]
    pub const fn enabled(self, feature: LabFeature) -> bool {
        match feature {
            LabFeature::Scratchpad => self.scratchpad,
            LabFeature::Activity => self.activity,
            LabFeature::FocusFollowsMouse => self.focus_follows_mouse,
            LabFeature::WindowOverlay => self.window_overlay,
            LabFeature::CommandTab => self.command_tab,
        }
    }
}

/// Every `[labs]` switch, one per experimental feature.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum LabFeature {
    /// The i3/sway-style Scratchpad ([`crate::scratchpad`]) and its `⌥\\` / `⌥⇧\\` shortcuts.
    Scratchpad,
    /// Settings › Activity: the live arrangement log, doctor diagnostics, and process vitals.
    Activity,
    /// A tile the pointer rests on takes focus, without a click.
    FocusFollowsMouse,
    /// Hold `⌥⇧` for a card on the window under the pointer: send, float, pin, swap.
    WindowOverlay,
    /// `⌘Tab` switches windows across workspaces; native `⌘Tab` returns if Spaceman stops.
    CommandTab,
}

impl LabFeature {
    /// Every switch, in the order `[labs]` lists them.
    pub const ALL: [Self; 5] = [
        Self::Scratchpad,
        Self::Activity,
        Self::FocusFollowsMouse,
        Self::WindowOverlay,
        Self::CommandTab,
    ];

    /// The `[labs]` key that turns this feature on.
    #[must_use]
    pub const fn key(self) -> &'static str {
        match self {
            Self::Scratchpad => "scratchpad",
            Self::Activity => "activity",
            Self::FocusFollowsMouse => "focus_follows_mouse",
            Self::WindowOverlay => "window_overlay",
            Self::CommandTab => "command_tab",
        }
    }

    /// Parses a `[labs]` key such as `activity`.
    #[must_use]
    pub fn parse(key: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|feature| feature.key() == key)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn from_fn_sets_every_lab_feature_independently() {
        assert_eq!(LabsConfig::from_fn(|_| false), LabsConfig::default());
        for target in LabFeature::ALL {
            let labs = LabsConfig::from_fn(|feature| feature == target);
            for feature in LabFeature::ALL {
                assert_eq!(
                    labs.enabled(feature),
                    feature == target,
                    "target={target:?}, checked={feature:?}"
                );
            }
        }
    }

    #[test]
    fn window_overlay_round_trips_through_toml() {
        let labs: LabsConfig = toml::from_str("window_overlay = true").unwrap();
        assert!(labs.window_overlay);
        assert!(labs.enabled(LabFeature::WindowOverlay));
        assert_eq!(LabsConfig::from_fn(|_| false), LabsConfig::default());
        let written = toml::to_string(&labs).unwrap();
        assert!(written.contains("window_overlay = true"), "{written}");
        assert_eq!(toml::from_str::<LabsConfig>(&written).unwrap(), labs);
        assert_eq!(
            LabFeature::parse("window_overlay"),
            Some(LabFeature::WindowOverlay)
        );
    }

    #[test]
    fn command_tab_is_off_by_default_and_round_trips() {
        assert!(!LabsConfig::default().command_tab);
        let labs: LabsConfig = toml::from_str("command_tab = true").unwrap();
        assert!(labs.enabled(LabFeature::CommandTab));
        let written = toml::to_string(&labs).unwrap();
        assert!(written.contains("command_tab = true"), "{written}");
        assert_eq!(
            LabFeature::parse("command_tab"),
            Some(LabFeature::CommandTab)
        );
    }

    #[test]
    fn retired_labs_deserialize_cleanly_and_never_serialize() {
        let legacy = "
portrait_edge_rows = true
physical_displays = true
recent_focus = true
swipe_switch = true
empty_workspace_focus = true
float_follows_display = true
workspace_steps = true
four_finger_swipe = true
single_window_height = true
route_all_windows = true
menu_bar_icon_style = true
activity = true
";
        let labs: LabsConfig = toml::from_str(legacy).unwrap();
        assert!(labs.activity);
        assert!(labs.four_finger_swipe);
        let written = toml::to_string(&labs).unwrap();
        assert!(written.contains("activity = true"), "{written}");
        for retired in [
            "portrait_edge_rows",
            "physical_displays",
            "recent_focus",
            "swipe_switch",
            "empty_workspace_focus",
            "float_follows_display",
            "workspace_steps",
            "four_finger_swipe",
            "single_window_height",
            "route_all_windows",
            "menu_bar_icon_style",
        ] {
            assert!(!written.contains(retired), "{retired} in {written}");
            assert_eq!(LabFeature::parse(retired), None);
        }
    }
}
