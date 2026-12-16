//! The frames a game presented, as Metal's Performance HUD reports them. Metal's
//! Performance HUD is disabled by default (removing `libMTLHud`'s extra
//! synchronous Metal command buffer per frame inside `wsd`), and is enabled only
//! when requested in Launch Settings or explicitly opted in via
//! `OBELISK_METAL_HUD=1` / `OBELISK_METAL_HUD_LOG=1`; once per second Metal then
//! writes a `metal-HUD:` line to the presenting process's standard error, which
//! the game's log keeps.
use serde::{Deserialize, Serialize};
use std::{
    collections::{BTreeMap, HashMap},
    fs::File,
    io::{self, BufRead, BufReader},
    path::Path,
};

/// Turns the HUD on.
pub(crate) const ENABLED: &str = "MTL_HUD_ENABLED";
/// Has Metal write the HUD's `metal-HUD:` lines.
pub(crate) const LOG_ENABLED: &str = "MTL_HUD_LOG_ENABLED";
/// How visible the HUD is over the game.
pub(crate) const OPACITY: &str = "MTL_HUD_OPACITY";
/// Leaves the HUD's menu out.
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

const MARKER: &[u8] = b"metal-HUD: ";
/// A frame shown this long after the previous one is a hitch the player sees.
const HITCH_MS: f32 = 100.0;
/// Rates above this, such as an uncapped menu's, are reported as this.
const MAX_FPS: f64 = 1000.0;

/// The frames of the process that presented the most of them.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct Frames {
    pub count: u64,
    /// The median present interval, in microseconds.
    pub median_us: Option<u32>,
    /// The 99th percentile present interval, in microseconds: the slowest
    /// 1 % of frames took at least this long.
    pub slowest_percent_us: Option<u32>,
    /// Frames shown more than 100 ms after the previous one.
    pub hitches: u64,
}
impl Frames {
    /// Frames per second at the median interval, to a tenth.
    pub fn median_fps(&self) -> Option<f64> {
        self.median_us.map(rate)
    }
    /// Frames per second the slowest 1 % of frames stay under, to a tenth.
    pub fn low_1pct_fps(&self) -> Option<f64> {
        self.slowest_percent_us.map(rate)
    }
}

/// The frames `log` reports. A log that cannot be read reports none.
pub fn read(log: &Path) -> Frames {
    File::open(log)
        .and_then(|file| parse(BufReader::new(file)))
        .unwrap_or_default()
}

/// `text` without the lines Metal writes the frames in: a bug report
/// carries the game's messages, not a line per second of frame times.
pub fn without_frame_lines(text: &str) -> String {
    // Reports have always dropped the marker without its trailing space too.
    let marker = MARKER.trim_ascii_end();
    text.split('\n')
        .filter(|line| !line.as_bytes().windows(marker.len()).any(|w| w == marker))
        .collect::<Vec<_>>()
        .join("\n")
}

fn parse(log: impl BufRead) -> io::Result<Frames> {
    // Present intervals in ms, per process: a game's launcher may present too.
    let mut intervals: HashMap<u32, Vec<f32>> = HashMap::new();
    for line in log.split(b'\n') {
        let line = line?;
        let Some(at) = line.windows(MARKER.len()).position(|w| w == MARKER) else {
            continue;
        };
        let values = String::from_utf8_lossy(&line[at + MARKER.len()..]);
        // <first frame>,<GPU MB>,<process MB>, then <interval>,<GPU time> per frame.
        let process = intervals.entry(pid(&line[..at])).or_default();
        process.extend(
            values
                .trim_end()
                .split(',')
                .skip(3)
                .step_by(2)
                .filter_map(|value| value.parse::<f32>().ok())
                .filter(|interval| interval.is_finite() && *interval > 0.0),
        );
    }
    let mut intervals = intervals
        .into_values()
        .max_by_key(Vec::len)
        .unwrap_or_default();
    Ok(frames(&mut intervals))
}

/// The process ID in the `name[pid:thread]` that precedes the marker; 0 when
/// the line has none.
fn pid(prefix: &[u8]) -> u32 {
    let prefix = String::from_utf8_lossy(prefix);
    prefix
        .rfind('[')
        .and_then(|open| prefix[open + 1..].split(':').next()?.parse().ok())
        .unwrap_or(0)
}

fn frames(intervals: &mut [f32]) -> Frames {
    if intervals.is_empty() {
        return Frames::default();
    }
    intervals.sort_by(f32::total_cmp);
    let count = intervals.len();
    let middle = count / 2;
    let median = if count.is_multiple_of(2) {
        (intervals[middle - 1] + intervals[middle]) / 2.0
    } else {
        intervals[middle]
    };
    // Nearest rank: the smallest interval at least 99 % of frames don't exceed.
    let p99 = intervals[(count * 99).div_ceil(100) - 1];
    Frames {
        count: count as u64,
        median_us: Some(microseconds(median)),
        slowest_percent_us: Some(microseconds(p99)),
        hitches: intervals.iter().filter(|&&i| i > HITCH_MS).count() as u64,
    }
}

fn microseconds(interval_ms: f32) -> u32 {
    (f64::from(interval_ms) * 1000.0).round() as u32
}

/// Frames per second for a present interval, to a tenth.
fn rate(interval_us: u32) -> f64 {
    ((1_000_000.0 / f64::from(interval_us.max(1))).min(MAX_FPS) * 10.0).round() / 10.0
}

#[cfg(test)]
mod tests;
