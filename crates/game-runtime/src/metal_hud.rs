//! The optional on-screen Metal Performance HUD. Disabled by default (removing
//! `libMTLHud`'s extra synchronous Metal command buffer per frame inside `wsd`),
//! and enabled only when requested in Launch Settings or explicitly opted in via
//! `OBELISK_METAL_HUD=1` / `OBELISK_METAL_HUD_LOG=1`.
use std::collections::BTreeMap;

pub(crate) const ENABLED: &str = "MTL_HUD_ENABLED";
pub(crate) const LOG_ENABLED: &str = "MTL_HUD_LOG_ENABLED";
pub(crate) const OPACITY: &str = "MTL_HUD_OPACITY";
pub(crate) const DISABLE_MENU_BAR: &str = "MTL_HUD_DISABLE_MENU_BAR";
/// Explicit opt-in environment variable enabling the visible Metal Performance HUD.
pub(crate) const OPT_IN: &str = "OBELISK_METAL_HUD";
/// Explicit opt-in environment variable enabling invisible Metal HUD log telemetry.
pub(crate) const TELEMETRY_OPT_IN: &str = "OBELISK_METAL_HUD_LOG";
/// All Metal HUD environment keys managed by Obelisk.
pub(crate) const ALL_KEYS: [&str; 4] = [ENABLED, LOG_ENABLED, OPACITY, DISABLE_MENU_BAR];

/// Whether Metal Performance HUD is off, visible, or logging invisibly.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Mode {
    Off,
    Visible,
    LogOnly,
}

fn is_truthy(value: &str) -> bool {
    matches!(
        value.trim().to_ascii_lowercase().as_str(),
        "1" | "true" | "on"
    )
}

fn is_falsy(value: &str) -> bool {
    matches!(
        value.trim().to_ascii_lowercase().as_str(),
        "0" | "false" | "off"
    )
}

/// Resolves the Metal Performance HUD mode from Launch Settings, per-game
/// variables, and optional host environment overrides.
pub(crate) fn mode_from_sources(
    shown: bool,
    variables: Option<&BTreeMap<String, String>>,
    env_visible: Option<&str>,
    env_log: Option<&str>,
) -> Mode {
    if shown {
        return Mode::Visible;
    }
    let mut allow_env_visible = true;
    let mut allow_env_log = true;
    if let Some(vars) = variables {
        let var_visible = vars.get(OPT_IN).or_else(|| vars.get(ENABLED)).map(String::as_str);
        let var_log = vars.get(TELEMETRY_OPT_IN).map(String::as_str);
        if var_visible.is_some_and(is_truthy) {
            return Mode::Visible;
        }
        if var_log.is_some_and(is_truthy) {
            return Mode::LogOnly;
        }
        if var_visible.is_some_and(is_falsy) {
            allow_env_visible = false;
            allow_env_log = false;
        }
        if var_log.is_some_and(is_falsy) {
            allow_env_log = false;
        }
    }
    if allow_env_visible && env_visible.is_some_and(is_truthy) {
        return Mode::Visible;
    }
    if allow_env_log && env_log.is_some_and(is_truthy) {
        return Mode::LogOnly;
    }
    Mode::Off
}

/// Resolves the Metal Performance HUD mode from Launch Settings, per-game
/// variables, captured host environment overrides (falling back to the current
/// process environment when absent).
pub(crate) fn resolve_mode_with_host(
    shown: bool,
    variables: Option<&BTreeMap<String, String>>,
    host_visible: Option<&str>,
    host_log: Option<&str>,
) -> Mode {
    let process_visible = if host_visible.is_none() {
        std::env::var(OPT_IN).ok()
    } else {
        None
    };
    let process_log = if host_log.is_none() {
        std::env::var(TELEMETRY_OPT_IN).ok()
    } else {
        None
    };
    mode_from_sources(
        shown,
        variables,
        host_visible.or(process_visible.as_deref()),
        host_log.or(process_log.as_deref()),
    )
}

/// Resolves the Metal Performance HUD mode from Launch Settings, per-game
/// variables, and the current process environment.
pub(crate) fn resolve_mode(shown: bool, variables: Option<&BTreeMap<String, String>>) -> Mode {
    resolve_mode_with_host(shown, variables, None, None)
}

/// Environment variables for `mode`.
pub(crate) fn environment_for(mode: Mode) -> Vec<(&'static str, &'static str)> {
    match mode {
        Mode::Off => Vec::new(),
        Mode::Visible => vec![
            (ENABLED, "1"),
            (LOG_ENABLED, "1"),
            (OPACITY, "1"),
            (DISABLE_MENU_BAR, "1"),
        ],
        Mode::LogOnly => vec![
            (ENABLED, "1"),
            (LOG_ENABLED, "1"),
            (OPACITY, "0"),
            (DISABLE_MENU_BAR, "1"),
        ],
    }
}

/// What turns the HUD on for a process, without its menu: over the game when
/// `shown`, else empty so `libMTLHud` stays disabled by default.
#[cfg(test)]
pub(crate) fn environment(shown: bool) -> Vec<(&'static str, &'static str)> {
    environment_for(if shown { Mode::Visible } else { Mode::Off })
}

/// Older logs may still contain frame times. Omit those from bug reports.
pub fn without_frame_lines(text: &str) -> String {
    text.split('\n')
        .filter(|line| !line.contains("metal-HUD:"))
        .collect::<Vec<_>>()
        .join("\n")
}

#[cfg(test)]
mod tests;
