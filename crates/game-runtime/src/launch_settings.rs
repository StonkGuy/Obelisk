//! Launch settings: how one Windows installation runs, its game's profile
//! with the player's choices over it, in the player's language. The player
//! picks the arguments added to its command line, its engine, then the CPU
//! translator that engine has, then the graphics backend that renders its
//! Direct3D there and that backend's options, each offered as the engine
//! allows, the render resolution on the engines that offer one, Metal's
//! Performance HUD over the game, and whether macOS's Game Mode comes on for
//! it, on the engines that can keep it off. Only what differs from the
//! profile is kept, one file per installation in Obelisk's library, named
//! as its Wine prefix is. It goes when the
//! installation is uninstalled, and a change applies from the game's next
//! launch.
//!
//! The render resolution is the share of the screen's pixels, per axis and in
//! whole percent, that the game sees and renders at: the engine's window
//! server applies it for the whole session, and macOS scales the picture up.
//! It is no profile field, since a build that reads the profile table from
//! `main` refuses an entry with a field it does not know. A Voile release that
//! predates `--render-percent` ignores it.
//!
//! A frame cap holds the game to the screen's refresh rate over a whole
//! number of refreshes, which Obelisk tells the launch settings as the
//! screens change, so that each frame shows for about as many refreshes.
use crate::{
    profile::{self, Profile},
    vr::VrMode,
    wine::{Engine, Graphics, GraphicsOptions, Install},
};
use obelisk_core::launch::LaunchTarget;
use serde::{Deserialize, Serialize};
use std::{
    collections::BTreeMap,
    fs,
    path::{Path, PathBuf},
    sync::atomic::{AtomicU32, Ordering},
};

/// How one Windows installation runs from its next launch: its game's
/// profile with its player's choices over it, in its player's language. It
/// travels whole to the Game session, so nothing there looks the profile, or
/// the player's language, up again.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Settings {
    pub engine: Engine,
    /// What renders its Direct3D on that engine; always one `engine` offers.
    pub graphics: Graphics,
    /// What it asks of that backend.
    pub options: GraphicsOptions,
    /// Wine's own Direct3D renders it instead, through OpenGL; only on an
    /// engine that offers it.
    #[serde(default)]
    pub compatibility: bool,
    /// The program its profile starts instead of its publisher's, relative
    /// to the installation.
    pub executable: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(crate) replace_only: Option<PathBuf>,
    /// Its installation's Easy Anti-Cheat bootstrapper, relative to it, which
    /// starts instead of a publisher's program the engine cannot run.
    pub bootstrapper: Option<String>,
    /// What its profile adds to the storefront's arguments, then the
    /// player's language for a game that reads it from its command line.
    pub profile_arguments: Vec<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub(crate) arguments_unless: Vec<String>,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub(crate) hide_avx: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(crate) processes: Option<profile::Processes>,
    /// What its player adds after those, split as typed. The game's log
    /// shows only these.
    pub arguments: Vec<String>,
    /// The environment variables every Wine command of its prefix runs
    /// with, over Obelisk's own.
    pub variables: BTreeMap<String, String>,
    /// How Wine loads some of its DLLs, as `WINEDLLOVERRIDES` spells them.
    pub dll_overrides: BTreeMap<String, String>,
    /// Metal's Performance HUD shows over the game.
    pub performance_hud: bool,
    /// The share of the screen's pixels the game renders at; always one `engine` offers.
    #[serde(default = "full_render_percent")]
    pub render_percent: u32,
    /// MetalFX Spatial upscales the game's picture on its way to the screen;
    /// true only where its engine or backend offers it.
    #[serde(default)]
    pub metalfx_spatial: bool,
    /// Translates NVIDIA DLSS requests to MetalFX on Rosetta D3DMetal with
    /// RTX adapter spoofing and Apple's `nvngx-on-metalfx` shim.
    #[serde(default)]
    pub dlss_metalfx: bool,
    /// MetalFX Frame Generation inserts interpolated frames on macOS 26+;
    /// true only on an engine that offers it.
    #[serde(default)]
    pub metalfx_framegen: bool,
    /// CoreAudio VoiceProcessingIO echo cancellation and Voice Isolation mic mode;
    /// true only on an engine that offers it.
    #[serde(default)]
    pub voice_processing: bool,
    /// The game queues at most one frame ahead of the screen, for less input
    /// delay; true only where its backend offers it.
    #[serde(default)]
    pub low_latency: bool,
    /// Wine lists the common display modes a screen lacks, and macOS scales
    /// a full-screen game at one of them to the screen.
    #[serde(default)]
    pub emulate_modes: bool,
    /// How far a mouse wheel's notch scrolls, in whole percent of Wine's own.
    #[serde(default = "normal_scroll_percent")]
    pub scroll_percent: u16,
    /// macOS may turn its Game Mode on for the game; false only on an engine
    /// that can keep it off.
    #[serde(default = "game_mode")]
    pub game_mode: bool,
    /// The most frames a second it shows, the screen's refresh rate over a
    /// whole number of refreshes; None when uncapped.
    #[serde(default)]
    pub frame_cap: Option<u32>,
    /// The player's locale, such as `it_IT`, as `of` and `choose` were given
    /// it. The Linux engine's guest takes its Windows locale from it: the
    /// supervisor that builds an Epic or GOG target has no environment of
    /// Obelisk's to read it from. Rosetta's Wine takes its locale from the
    /// game's environment instead.
    #[serde(default)]
    pub locale: Option<String>,
    /// Virtual reality runtime mode (OpenXR, OpenComposite, or real SteamVR).
    #[serde(default)]
    pub vr_mode: VrMode,
    /// Suppress the 2D macOS mirror window (`wsd --headless`) when launching a
    /// Linux-engine game in VR for maximum VR performance.
    #[serde(default)]
    pub vr_headless: bool,
    /// Refresh rate of the Mac's main display in Hz when launch settings were
    /// resolved in the GUI process, carried across the `.env_clear()` supervisor
    /// boundary for display-matched smart frame pacing.
    #[serde(default)]
    pub display_rate: Option<u32>,
    /// Host-process `OBELISK_METAL_HUD` override captured in the GUI process
    /// before spawning the `.env_clear()` supervisor.
    #[serde(default)]
    pub host_metal_hud: Option<String>,
    /// Host-process `OBELISK_METAL_HUD_LOG` override captured in the GUI process
    /// before spawning the `.env_clear()` supervisor.
    #[serde(default)]
    pub host_metal_hud_log: Option<String>,
    /// Host-process `OBELISK_SMART_PACING` override captured in the GUI process
    /// before spawning the `.env_clear()` supervisor.
    #[serde(default)]
    pub host_smart_pacing: Option<String>,
    /// Enable `DXMT_MSAA_DISCARD_AFTER_RESOLVE` in VR mode when toggled on in
    /// the VR hub.
    #[serde(default)]
    pub vr_dxmt_msaa_discard: bool,
    /// Host-process `DXMT_MSAA_DISCARD_AFTER_RESOLVE` override captured in the
    /// GUI process before spawning the `.env_clear()` supervisor.
    #[serde(default)]
    pub host_dxmt_msaa_discard: Option<String>,
    /// Skip routine per-frame and telemetry log writes while keeping startup
    /// and crash/error details for troubleshooting reports.
    #[serde(default)]
    pub extra_logging_disabled: bool,
}

/// How a game no profile names runs without choices: on the Linux engine,
/// with DXMT.
#[cfg(test)]
impl Default for Settings {
    fn default() -> Self {
        Choices::default().apply(&Profile::default())
    }
}

/// Filter the profile and player settings separately. Storefront arguments
/// belong to the launch target and must never reach this function.
fn rating_arguments(arguments: &[String]) -> Vec<String> {
    // Keep in sync with readArguments on the website. Match anywhere in a
    // token so that -flag=value and quoted options are covered too.
    static PRIVATE_ARGUMENT: std::sync::LazyLock<regex::Regex> = std::sync::LazyLock::new(|| {
        regex::Regex::new(concat!(
            r"(?i)auth|pass|token|secret|login|user|account|session|cookie|",
            r"connect|server|address|email|ticket|epic|steam[-_]?id|credential|proxy|host|",
            r"key(?:file|chain|id|value|$|[-_=:\s])|",
            r"bearer|private|nickname|(?:^|[-+\s])(?:ip(?:addr)?|name|pwd)(?:$|[=:\s])|",
            r"[@/\\\p{Cc}]|(?:[0-9]{1,3}\.){3}[0-9]{1,3}|::|(?:[0-9a-f]{1,4}:){2}|",
            r"[0-9]{12,}|[0-9a-f]{8}-[0-9a-f]{4}-|[a-z0-9_]{32,}",
        ))
        .expect("valid rating argument blacklist")
    });

    let mut result = Vec::new();
    let mut skip_value = false;
    // Remove the entire option with its values, including multi-word values.
    for group in arguments.chunk_by(|_, next| !next.starts_with(['-', '+'])) {
        let private = group.iter().any(|arg| PRIVATE_ARGUMENT.is_match(arg));
        if !private && !skip_value {
            result.extend_from_slice(group);
        }
        // A standalone credential flag can have a value starting with '-'.
        skip_value = private && group.len() == 1 && !group[0].contains(['=', ':', ' ']);
    }
    result
}

impl Settings {
    pub(crate) fn rating_profile_arguments(&self) -> Vec<String> {
        let mut arguments = rating_arguments(&self.profile_arguments);
        // Rocket League's automatic language switch comes from the Mac's locale.
        arguments.retain(|arg| !arg.starts_with("-language="));
        arguments
    }

    pub(crate) fn rating_custom_arguments(&self) -> Vec<String> {
        rating_arguments(&self.arguments)
    }

    /// Keep the raw command line out of the session. Filtered arguments travel separately.
    pub(crate) fn rating_options(&self) -> Choices {
        Choices {
            arguments: None,
            engine: Some(self.engine),
            graphics: Some(self.graphics),
            ray_tracing: Some(self.options.ray_tracing),
            compatibility: self.compatibility,
            render_percent: Some(self.render_percent),
            metalfx_spatial: self.metalfx_spatial,
            dlss_metalfx: self.dlss_metalfx,
            metalfx_framegen: self.metalfx_framegen,
            voice_processing: self.voice_processing,
            low_latency: self.low_latency,
            emulate_modes: self.emulate_modes,
            scroll_percent: Some(self.scroll_percent),
            performance_hud: self.performance_hud,
            game_mode: Some(self.game_mode),
            frame_cap: self.frame_cap,
            vr_mode: Some(self.vr_mode),
        }
    }

    /// Whether its backend takes `option` on its engine; none does in
    /// compatibility mode.
    pub(crate) fn takes(&self, option: GraphicsOption) -> bool {
        !self.compatibility
            && offer(self.engine)
                .graphics(self.graphics)
                .is_some_and(|offer| offer.options.contains(&option))
    }

    /// Resolve defaults for the session without retaining storefront arguments.
    /// The report and the game receive the same group of profile switches.
    pub(crate) fn prepare(&mut self, install: &Path, target: &LaunchTarget) -> LaunchTarget {
        let defaults = self.defaults_for(target);
        let prepared = self.launch(install, target, defaults);
        if defaults.is_empty() {
            self.profile_arguments.clear();
        }
        prepared
    }

    /// A storefront can issue a fresh target after preparation.
    pub(crate) fn started(&self, install: &Path, target: &LaunchTarget) -> LaunchTarget {
        self.launch(install, target, self.defaults_for(target))
    }

    fn defaults_for(&self, target: &LaunchTarget) -> &[String] {
        for switch in &self.arguments_unless {
            if target.arguments.iter().chain(&self.arguments).any(|arg| {
                let key = arg.split_once('=').map_or(arg.as_str(), |(key, _)| key);
                key.eq_ignore_ascii_case(switch)
            }) {
                return &[];
            }
        }
        &self.profile_arguments
    }

    fn replacement(&self, install: &Path, original: &Path) -> Option<&Path> {
        let alternative = Path::new(self.executable.as_ref()?);
        if let Some(expected) = &self.replace_only {
            let root = install.canonicalize().ok()?;
            if root.join(expected) != original
                || !crate::pe::Program::installed(&root, alternative)?
                    .machine()
                    .runs_in_wine()
            {
                return None;
            }
        }
        Some(alternative)
    }

    fn launch(&self, install: &Path, target: &LaunchTarget, defaults: &[String]) -> LaunchTarget {
        let original = Path::new(&target.executable);
        let instead = self.replacement(install, original).or_else(|| {
            self.bootstrapper
                .as_deref()
                .map(Path::new)
                .filter(|_| !self.engine.runs(original))
        });
        let mut started = match instead {
            None => target.clone(),
            Some(executable) => {
                let executable = install.join(executable);
                LaunchTarget {
                    working_directory: executable
                        .parent()
                        .unwrap_or(install)
                        .to_string_lossy()
                        .into_owned(),
                    executable: executable.to_string_lossy().into_owned(),
                    arguments: target.arguments.clone(),
                    is_application_bundle: false,
                }
            }
        };
        started.arguments.extend_from_slice(defaults);
        started.arguments.extend_from_slice(&self.arguments);
        let chromium_args = crate::wine::chromium::extra_arguments(
            install,
            Path::new(&started.executable),
            &started.arguments,
        );
        started.arguments.extend(chromium_args);
        if self.vr_mode.is_enabled() {
            strip_flat_vr_arguments(&mut started.arguments);
            let dx11_args = crate::vr::detect(install).dx11_arguments(&started.arguments);
            started.arguments.extend(dx11_args);
        }
        started
    }

    /// Captures host-process Metal HUD and smart frame-pacing overrides while
    /// still in Obelisk's GUI process, before spawning `.env_clear()`
    /// supervisors.
    pub(crate) fn capture_host_overrides(&mut self) {
        self.capture_host_overrides_from(|key| std::env::var(key).ok());
    }

    pub(crate) fn capture_host_overrides_from(&mut self, read: impl Fn(&str) -> Option<String>) {
        if self.host_metal_hud.is_none() {
            self.host_metal_hud = read(crate::metal_hud::OPT_IN);
        }
        if self.host_metal_hud_log.is_none() {
            self.host_metal_hud_log = read(crate::metal_hud::TELEMETRY_OPT_IN);
        }
        if self.host_smart_pacing.is_none() {
            self.host_smart_pacing = read(crate::wine::linux_engine::SMART_PACING_ENV);
        }
        if self.host_dxmt_msaa_discard.is_none() {
            self.host_dxmt_msaa_discard = read(crate::wine::linux_engine::DXMT_MSAA_DISCARD_ENV);
        }
    }
}

/// Removes flat-desktop forcing flags (such as Steam's default `--no-vr` on
/// VRChat) when the player explicitly enabled VR mode for this launch.
fn strip_flat_vr_arguments(arguments: &mut Vec<String>) {
    let mut i = 0;
    while i < arguments.len() {
        let lower = arguments[i].to_ascii_lowercase();
        if lower == "--no-vr" || lower == "-nohmd" {
            arguments.remove(i);
            continue;
        }
        if lower == "-vrmode"
            && i + 1 < arguments.len()
            && arguments[i + 1].eq_ignore_ascii_case("none")
        {
            arguments.drain(i..=i + 1);
            continue;
        }
        i += 1;
    }
}

/// All of the screen's pixels, which a game renders at without a choice.
pub const FULL_RENDER_PERCENT: u32 = 100;

/// How far a notch scrolls without a choice, as in Wine itself.
pub const NORMAL_SCROLL_PERCENT: u16 = 100;

/// The scroll speeds a player may choose, in whole percent.
const SCROLL_PERCENTS: std::ops::RangeInclusive<u16> = 25..=400;

/// The serde default of `Settings::scroll_percent`.
fn normal_scroll_percent() -> u16 {
    NORMAL_SCROLL_PERCENT
}

/// The serde default of `Settings::render_percent`, which a handoff that
/// predates it lacks: a derived default would be 0.
fn full_render_percent() -> u32 {
    FULL_RENDER_PERCENT
}

/// The frame cap that follows the screen's refresh rate.
pub const DISPLAY_FRAME_CAP: u32 = 0;

/// The refresh rate of the Mac's main screen in hertz, 0 while unknown.
static DISPLAY_RATE: AtomicU32 = AtomicU32::new(0);

/// Keeps the refresh rate of the Mac's main screen, in hertz, which the frame
/// caps of the games launched from now on divide.
pub fn set_display_rate(hertz: u32) {
    DISPLAY_RATE.store(hertz, Ordering::Relaxed);
}

/// The refresh rate of the Mac's main screen, once Obelisk told it.
pub(crate) fn display_rate() -> Option<u32> {
    Some(DISPLAY_RATE.load(Ordering::Relaxed)).filter(|&hertz| hertz > 0)
}

/// The rate a frame `cap` holds a game to on a screen refreshing at
/// `display_rate`: the refresh rate over the fewest whole refreshes per frame
/// that keep it at or below the cap, or the refresh rate itself for
/// `DISPLAY_FRAME_CAP`. Without a known refresh rate, the cap as
/// chosen, and none for `DISPLAY_FRAME_CAP`.
fn frame_cap(cap: u32, display_rate: Option<u32>) -> Option<u32> {
    let Some(rate) = display_rate else {
        return (cap != DISPLAY_FRAME_CAP).then_some(cap);
    };
    let cap = match cap {
        DISPLAY_FRAME_CAP => rate,
        cap => cap.min(rate),
    };
    Some(rate / rate.div_ceil(cap))
}

/// The serde default of `Settings::game_mode`, which a handoff that predates
/// it lacks: macOS chose alone then.
fn game_mode() -> bool {
    true
}

/// The launch settings of the Windows installation `install` of `game`,
/// by its profile and the choices kept for it in Obelisk's `library`, for a
/// player whose locale is `locale`, such as `it_IT`, on a screen that
/// refreshes at `display_rate`. An installation without choices, or whose
/// file cannot be read, runs as its profile says; one pinned to an engine
/// runs on it. It reads the installation's folders for Easy Anti-Cheat, so it
/// blocks on a slow disk.
pub fn of(
    library: &Path,
    game: profile::Game<'_>,
    install: Install<'_>,
    locale: Option<&str>,
    display_rate: Option<u32>,
) -> View {
    let profile = profile::of(game, install.folder());
    let choices = load_for_display(library, game, install, display_rate);
    View::new(library, game, &profile, choices, locale, display_rate)
}

/// Keeps `choices` for that installation, without those its profile or its
/// engine already gives, and returns its launch settings from its next
/// launch on, for a player whose locale is `locale`, on a screen that
/// refreshes at `display_rate`. No choice at all leaves no file. It reads the
/// installation's folders for Easy Anti-Cheat, so it blocks on a slow disk.
pub fn choose(
    library: &Path,
    game: profile::Game<'_>,
    install: Install<'_>,
    locale: Option<&str>,
    display_rate: Option<u32>,
    choices: Choices,
) -> std::io::Result<View> {
    let profile = profile::of(game, install.folder());
    let choices = pinned(game, install, choices).normalized(&profile);
    save(library, game, install, &choices)?;
    Ok(View::new(
        library,
        game,
        &profile,
        choices,
        locale,
        display_rate,
    ))
}

/// The engine the Windows installation `install` of `game` runs on from
/// its next launch, as `of` gives it: its player's, else its profile's,
/// reading no more of the profile than that engine takes. Only a game its
/// table does not name has its installation read for Easy Anti-Cheat, which
/// blocks on a slow disk.
pub(crate) fn engine(library: &Path, game: profile::Game<'_>, install: Install<'_>) -> Engine {
    load(library, game, install)
        .engine
        .unwrap_or_else(|| profile::engine(game, install.folder()))
}

/// What starts `game` in the player's language, `locale` such as `it_IT`,
/// when the game reads its language from its command line rather than from
/// Windows, and the player put no language of their own in `chosen`, their
/// arguments. Rocket League, from Epic or Steam, takes `-language=` in any
/// case for the languages below; another one leaves it to choose. This is no
/// table field: the builds that read the table from `main` refuse an entry
/// with a field they do not know.
fn language_argument(game: profile::Game<'_>, chosen: &[String], locale: &str) -> Option<String> {
    let rocket_league = matches!(
        game,
        profile::Game::Epic {
            namespace: "9773aa1aa54f4f7b80e44bef04986cea",
            ..
        } | profile::Game::Steam { app_id: 252950 }
    );
    let chose = chosen
        .iter()
        .any(|argument| argument.to_ascii_lowercase().starts_with("-language="));
    if !rocket_league || chose {
        return None;
    }
    let value = match locale.split('_').next()? {
        "en" => "INT",
        "fr" => "FRA",
        "it" => "ITA",
        "de" => "DEU",
        _ => return None,
    };
    Some(format!("-language={value}"))
}

/// What the player changed from the profile. A missing choice follows the
/// profile, or the engine's defaults on another engine than the profile's.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct Choices {
    /// What the player adds to the game's command line, as typed: split on
    /// the spaces outside double quotes, after the storefront's arguments.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub arguments: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub engine: Option<Engine>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub graphics: Option<Graphics>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub ray_tracing: Option<bool>,
    /// Wine's own Direct3D over OpenGL instead of the backend. Apart from
    /// `graphics`, so a file that keeps it still opens in an older build.
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub compatibility: bool,
    /// A plain integer, so an older build still reads the file.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub render_percent: Option<u32>,
    /// MetalFX Spatial upscales the game's picture on its way to the screen.
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub metalfx_spatial: bool,
    /// Translates NVIDIA DLSS calls to MetalFX on Rosetta D3DMetal.
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub dlss_metalfx: bool,
    /// MetalFX Frame Generation inserts interpolated frames on macOS 26+.
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub metalfx_framegen: bool,
    /// CoreAudio VoiceProcessingIO echo cancellation and Voice Isolation mic mode.
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub voice_processing: bool,
    /// The game queues at most one frame ahead of the screen.
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub low_latency: bool,
    /// Wine lists the common display modes a screen lacks.
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub emulate_modes: bool,
    /// How far a mouse wheel's notch scrolls, in whole percent; a plain
    /// integer, so an older build still reads the file.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub scroll_percent: Option<u16>,
    /// Metal's Performance HUD shows over the game, whatever renders it.
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub performance_hud: bool,
    /// False where the profile leaves Game Mode to macOS, true where the
    /// profile keeps it off: only what differs from the profile is kept.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub game_mode: Option<bool>,
    /// The most frames a second the player wants, `DISPLAY_FRAME_CAP` for
    /// the screen's refresh rate, as chosen: the screen may change before
    /// the game starts.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub frame_cap: Option<u32>,
    /// Virtual reality runtime mode chosen by the player.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub vr_mode: Option<VrMode>,
}

/// What translates a game's x86 code on one engine.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Translator {
    Rosetta,
    Fex,
}

/// One of a graphics backend's options.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum GraphicsOption {
    RayTracing,
    /// Translates NVIDIA DLSS to MetalFX via D3DMetal's `nvngx-on-metalfx` shim.
    DlssMetalFx,
    /// MetalFX Spatial upscales the picture its swapchain presents.
    MetalFxSpatial,
    /// Its swapchain queues at most one frame ahead of the screen.
    LowLatency,
    /// Its frame rate holds to a cap.
    FrameCap,
}

/// What one engine offers, in the order the player sees it.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct EngineOffer {
    pub engine: Engine,
    pub translator: Translator,
    pub graphics: &'static [GraphicsOffer],
    /// The lowest render resolution it offers, up to all of the pixels; None
    /// when it offers none.
    pub lowest_render_percent: Option<u32>,
    /// Whether its window server offers MetalFX Spatial and Frame Generation.
    pub metalfx: bool,
    /// Whether its window server offers VoiceProcessingIO echo cancellation and Voice Isolation.
    pub voice_processing: bool,
    /// Whether it can keep macOS's Game Mode off a game.
    pub game_mode: bool,
    /// Whether Wine's own Direct3D can render a game instead of a backend,
    /// through OpenGL.
    pub compatibility: bool,
    /// Whether its Wine can list display modes the screen lacks.
    pub emulate_modes: bool,
}

/// What one graphics backend offers on one engine.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct GraphicsOffer {
    pub graphics: Graphics,
    pub options: &'static [GraphicsOption],
}

/// Every engine, the translator it has and the backends it renders with.
/// Rosetta's Wine takes D3DMetal's and DXMT's options and no render
/// resolution, and its Wine renders through OpenGL too; the Linux engine and
/// optional Proton runtimes take low input delay, a frame cap, MetalFX, and
/// VoiceProcessingIO, and their Wine has Neptune's Direct3D alone.
pub const ENGINES: [EngineOffer; 5] = [
    EngineOffer {
        engine: Engine::Linux,
        translator: Translator::Fex,
        graphics: &[
            GraphicsOffer {
                graphics: Graphics::Dxmt,
                options: &[GraphicsOption::LowLatency, GraphicsOption::FrameCap],
            },
            GraphicsOffer {
                graphics: Graphics::D3DMetal,
                options: &[GraphicsOption::LowLatency, GraphicsOption::FrameCap],
            },
        ],
        // wsd keeps the desktop at 640x480 pixels or more: on a Retina MacBook, below about 25 gives the same one.
        lowest_render_percent: Some(1),
        metalfx: true,
        voice_processing: true,
        game_mode: true,
        compatibility: false,
        emulate_modes: false,
    },
    EngineOffer {
        engine: Engine::Rosetta,
        translator: Translator::Rosetta,
        graphics: &[
            GraphicsOffer {
                graphics: Graphics::D3DMetal,
                options: &[
                    GraphicsOption::RayTracing,
                    GraphicsOption::DlssMetalFx,
                    GraphicsOption::FrameCap,
                ],
            },
            GraphicsOffer {
                graphics: Graphics::Dxmt,
                options: &[
                    GraphicsOption::MetalFxSpatial,
                    GraphicsOption::LowLatency,
                    GraphicsOption::FrameCap,
                ],
            },
        ],
        lowest_render_percent: None,
        metalfx: false,
        voice_processing: false,
        game_mode: true,
        compatibility: true,
        emulate_modes: true,
    },
    EngineOffer {
        engine: Engine::ProtonExperimental,
        translator: Translator::Fex,
        graphics: &[
            GraphicsOffer {
                graphics: Graphics::Dxmt,
                options: &[GraphicsOption::LowLatency, GraphicsOption::FrameCap],
            },
            GraphicsOffer {
                graphics: Graphics::D3DMetal,
                options: &[GraphicsOption::LowLatency, GraphicsOption::FrameCap],
            },
        ],
        lowest_render_percent: Some(1),
        metalfx: true,
        voice_processing: true,
        game_mode: true,
        compatibility: false,
        emulate_modes: false,
    },
    EngineOffer {
        engine: Engine::ProtonGe,
        translator: Translator::Fex,
        graphics: &[
            GraphicsOffer {
                graphics: Graphics::Dxmt,
                options: &[GraphicsOption::LowLatency, GraphicsOption::FrameCap],
            },
            GraphicsOffer {
                graphics: Graphics::D3DMetal,
                options: &[GraphicsOption::LowLatency, GraphicsOption::FrameCap],
            },
        ],
        lowest_render_percent: Some(1),
        metalfx: true,
        voice_processing: true,
        game_mode: true,
        compatibility: false,
        emulate_modes: false,
    },
    // Its runtime's DXMT reads the same DXMT_CONFIG and MetalFX variable as
    // Voile's; a low-latency option is not known to reach it.
    EngineOffer {
        engine: Engine::Arm64,
        translator: Translator::Fex,
        graphics: &[GraphicsOffer {
            graphics: Graphics::Dxmt,
            options: &[GraphicsOption::MetalFxSpatial, GraphicsOption::FrameCap],
        }],
        lowest_render_percent: None,
        metalfx: false,
        voice_processing: false,
        game_mode: false,
        compatibility: false,
        emulate_modes: false,
    },
];

/// What `engine` offers.
pub fn offer(engine: Engine) -> &'static EngineOffer {
    ENGINES
        .iter()
        .find(|offer| offer.engine == engine)
        .expect("every engine has an offer")
}

impl EngineOffer {
    /// What `graphics` offers on this engine, when the engine renders with it.
    pub fn graphics(&self, graphics: Graphics) -> Option<&'static GraphicsOffer> {
        self.graphics
            .iter()
            .find(|offer| offer.graphics == graphics)
    }

    /// Whether this engine renders at `percent` of the screen's pixels: a
    /// whole percent from its lowest share to all of them.
    pub fn offers_render_percent(&self, percent: u32) -> bool {
        self.lowest_render_percent
            .is_some_and(|lowest| (lowest..=FULL_RENDER_PERCENT).contains(&percent))
    }
}

impl Choices {
    /// How the game of `profile` runs with these choices. A backend or a
    /// render resolution its engine does not offer falls back to the default
    /// one.
    fn apply(&self, profile: &Profile) -> Settings {
        let vr_mode = self.vr_mode.unwrap_or(VrMode::Off);
        let engine = self.engine.unwrap_or(profile.engine);
        let offered = offer(engine);
        let graphics = self
            .graphics
            .filter(|graphics| offered.graphics(*graphics).is_some())
            .unwrap_or_else(|| {
                if vr_mode.is_enabled() && engine == Engine::Rosetta {
                    Graphics::Dxmt
                } else {
                    default_graphics(profile, engine)
                }
            });
        let options = default_options(profile, engine, graphics);
        let mut settings = Settings {
            engine,
            graphics,
            options: GraphicsOptions {
                ray_tracing: self.ray_tracing.unwrap_or(options.ray_tracing),
            },
            compatibility: self.compatibility && offered.compatibility,
            metalfx_spatial: false,
            dlss_metalfx: false,
            metalfx_framegen: offered.metalfx && self.metalfx_framegen,
            voice_processing: offered.voice_processing && self.voice_processing,
            low_latency: false,
            emulate_modes: self.emulate_modes && offered.emulate_modes,
            scroll_percent: self
                .scroll_percent
                .filter(|percent| SCROLL_PERCENTS.contains(percent))
                .unwrap_or(NORMAL_SCROLL_PERCENT),
            executable: profile.executable.map(str::to_owned),
            replace_only: profile.replace_only.map(PathBuf::from),
            bootstrapper: profile.bootstrapper.clone(),
            profile_arguments: profile.arguments.to_vec(),
            arguments_unless: profile.arguments_unless.to_vec(),
            hide_avx: profile.hide_avx && engine == Engine::Rosetta,
            processes: profile.processes.and_then(|rules| rules.for_engine(engine)),
            arguments: crate::wine::command_line(self.arguments.as_deref().unwrap_or_default()),
            variables: profile.variables.clone(),
            dll_overrides: profile.dll_overrides.clone(),
            performance_hud: self.performance_hud,
            render_percent: self
                .render_percent
                .filter(|percent| offered.offers_render_percent(*percent))
                .unwrap_or(FULL_RENDER_PERCENT),
            game_mode: self
                .game_mode
                .filter(|_| offered.game_mode)
                .unwrap_or(default_game_mode(profile, engine)),
            frame_cap: None,
            locale: None,
            vr_mode,
            vr_headless: false,
            display_rate: None,
            host_metal_hud: None,
            host_metal_hud_log: None,
            host_smart_pacing: None,
            vr_dxmt_msaa_discard: false,
            host_dxmt_msaa_discard: None,
            extra_logging_disabled: false,
        };
        settings.metalfx_spatial = self.metalfx_spatial
            && (offered.metalfx || settings.takes(GraphicsOption::MetalFxSpatial));
        settings.dlss_metalfx = self.dlss_metalfx && settings.takes(GraphicsOption::DlssMetalFx);
        settings.low_latency = self.low_latency && settings.takes(GraphicsOption::LowLatency);
        settings
    }

    /// These choices without those `profile` already gives, or the chosen
    /// engine gives by default, and without arguments that are only spaces.
    fn normalized(&self, profile: &Profile) -> Self {
        let applied = self.apply(profile);
        let graphics = if applied.vr_mode.is_enabled() && applied.engine == Engine::Rosetta {
            Graphics::Dxmt
        } else {
            default_graphics(profile, applied.engine)
        };
        let options = default_options(profile, applied.engine, applied.graphics);
        Self {
            arguments: self
                .arguments
                .as_deref()
                .map(str::trim)
                .filter(|arguments| !arguments.is_empty())
                .map(str::to_owned),
            engine: (applied.engine != profile.engine).then_some(applied.engine),
            graphics: (applied.graphics != graphics).then_some(applied.graphics),
            ray_tracing: (applied.options.ray_tracing != options.ray_tracing)
                .then_some(applied.options.ray_tracing),
            compatibility: applied.compatibility,
            render_percent: (applied.render_percent != FULL_RENDER_PERCENT)
                .then_some(applied.render_percent),
            metalfx_spatial: applied.metalfx_spatial,
            dlss_metalfx: applied.dlss_metalfx,
            metalfx_framegen: applied.metalfx_framegen,
            voice_processing: applied.voice_processing,
            low_latency: applied.low_latency,
            emulate_modes: applied.emulate_modes,
            scroll_percent: (applied.scroll_percent != NORMAL_SCROLL_PERCENT)
                .then_some(applied.scroll_percent),
            performance_hud: self.performance_hud,
            game_mode: (applied.game_mode != default_game_mode(profile, applied.engine))
                .then_some(applied.game_mode),
            frame_cap: self.frame_cap,
            vr_mode: applied.vr_mode.is_enabled().then_some(applied.vr_mode),
        }
    }

    /// Whether the player changed nothing.
    fn is_empty(&self) -> bool {
        *self == Self::default()
    }
}

/// What renders `profile`'s game on `engine` without choices: what its
/// profile says on the profile's engine, else that engine's default backend.
fn default_graphics(profile: &Profile, engine: Engine) -> Graphics {
    if engine == profile.engine {
        profile.graphics
    } else {
        Graphics::default_on(engine)
    }
}

/// Whether macOS may turn its Game Mode on for `profile`'s game on `engine`
/// without choices: always on an engine that cannot keep it off, else as its
/// profile says, whichever engine the profile names: Game Mode slows the
/// game, not one engine.
fn default_game_mode(profile: &Profile, engine: Engine) -> bool {
    !offer(engine).game_mode || profile.game_mode
}

/// The options the profile gives its own engine and backend; any other
/// pair starts from D3DMetal's own defaults.
fn default_options(profile: &Profile, engine: Engine, graphics: Graphics) -> GraphicsOptions {
    if engine == profile.engine && graphics == profile.graphics {
        profile.options
    } else {
        GraphicsOptions::default()
    }
}

/// The folder of every installation's launch settings in Obelisk's library.
const FOLDER: &str = "LaunchSettings";

/// The launch settings file of the installation `install`, in Obelisk's
/// `library`.
fn file(library: &Path, install: Install<'_>) -> Option<PathBuf> {
    let mut name = install.name()?.to_owned();
    name.push(".json");
    Some(library.join(FOLDER).join(name))
}

/// First-time launch setting defaults for games that benefit from pre-tuned
/// desktop settings out of the box (applied only before the player saves any
/// choices; desktop-only options are automatically skipped when VR mode is on).
fn default_metalfx_framegen(display_rate: Option<u32>, low_latency: bool) -> bool {
    !low_latency && display_rate.is_some_and(|hz| hz > 60)
}

fn first_time_choices(game: profile::Game<'_>, display_rate: Option<u32>) -> Choices {
    if matches!(game, profile::Game::Steam { app_id: 438100 }) {
        let low_latency = true;
        Choices {
            render_percent: Some(50),
            metalfx_spatial: true,
            metalfx_framegen: default_metalfx_framegen(display_rate, low_latency),
            low_latency,
            frame_cap: Some(DISPLAY_FRAME_CAP),
            ..Choices::default()
        }
    } else {
        Choices::default()
    }
}

/// The player's choices for the installation `install`, on the engine it is
/// pinned to if it is. When no choices file exists yet, returns the game's
/// first-time defaults.
fn load(library: &Path, game: profile::Game<'_>, install: Install<'_>) -> Choices {
    load_for_display(library, game, install, None)
}

fn load_for_display(
    library: &Path,
    game: profile::Game<'_>,
    install: Install<'_>,
    display_rate: Option<u32>,
) -> Choices {
    let choices = match file(library, install) {
        None => first_time_choices(game, display_rate),
        Some(path) => match fs::read(&path) {
            Ok(bytes) => serde_json::from_slice(&bytes).unwrap_or_default(),
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
                first_time_choices(game, display_rate)
            }
            Err(_) => Choices::default(),
        },
    };
    pinned(game, install, choices)
}

/// `choices` on the engine `install` is pinned to, when it is.
fn pinned(game: profile::Game<'_>, install: Install<'_>, choices: Choices) -> Choices {
    Choices {
        engine: install.engine().or(choices.engine.filter(|engine| {
            *engine != Engine::Arm64 || !matches!(game, profile::Game::Xbox { .. })
        })),
        ..choices
    }
}

/// Keeps `choices` for the installation `install`, but for the engine of one
/// pinned to it. For games without first-time defaults, empty choices leave no
/// file; for games with first-time defaults (like VRChat), keep `{}` on disk so
/// explicitly turning defaults off persists across launches.
fn save(
    library: &Path,
    game: profile::Game<'_>,
    install: Install<'_>,
    choices: &Choices,
) -> std::io::Result<()> {
    let Some(file) = file(library, install) else {
        return Err(std::io::ErrorKind::InvalidInput.into());
    };
    let choices = Choices {
        engine: choices.engine.filter(|_| install.engine().is_none()),
        ..choices.clone()
    };
    if choices.is_empty() && first_time_choices(game, None).is_empty() {
        return remove(library, install);
    }
    fs::create_dir_all(library.join(FOLDER))?;
    obelisk_core::write_atomic(&file, &serde_json::to_vec_pretty(&choices)?)
}

/// Forgets the choices for the uninstalled installation `install`.
pub fn remove(library: &Path, install: Install<'_>) -> std::io::Result<()> {
    let Some(file) = file(library, install) else {
        return Ok(());
    };
    match fs::remove_file(file) {
        Err(error) if error.kind() != std::io::ErrorKind::NotFound => Err(error),
        _ => Ok(()),
    }
}

/// One installation's launch settings as its player sees them: how it runs,
/// what the player changed, how it runs without choices, and the oldest
/// Voile release it waits for.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct View {
    pub settings: Settings,
    pub choices: Choices,
    /// Only a compatible installation can opt in to Mach9. A previous
    /// choice keeps its prefix if a Voile rollback takes the engine away.
    pub arm64_available: bool,
    /// The engine its profile names.
    pub default_engine: Engine,
    /// What renders it on each engine without choices, in `ENGINES`' order.
    pub default_graphics: [Graphics; ENGINES.len()],
    /// The oldest Voile release its game runs in, as its profile says,
    /// whatever the player chose: its launch waits for one when an older one
    /// is in place.
    pub minimum_voile: Option<&'static str>,
}

impl View {
    /// The launch settings of `game`, whose profile is `profile`, with
    /// `choices`, for a player whose locale is `locale`, on a screen that
    /// refreshes at `display_rate`. The player's frame cap stays for a
    /// backend that takes one.
    fn new(
        library: &Path,
        game: profile::Game<'_>,
        profile: &Profile,
        choices: Choices,
        locale: Option<&str>,
        display_rate: Option<u32>,
    ) -> Self {
        let display_rate = display_rate.filter(|&hz| hz > 0);
        let mut settings = choices.apply(profile);
        settings.locale = locale.map(str::to_owned);
        settings.display_rate = display_rate;
        settings.frame_cap = choices
            .frame_cap
            .filter(|_| settings.takes(GraphicsOption::FrameCap))
            .and_then(|cap| frame_cap(cap, display_rate));
        let language =
            locale.and_then(|locale| language_argument(game, &settings.arguments, locale));
        settings.profile_arguments.extend(language);
        Self {
            settings,
            choices,
            arm64_available: !matches!(game, profile::Game::Xbox { .. })
                && Engine::arm64_available(library),
            default_engine: profile.engine,
            default_graphics: ENGINES.map(|offer| default_graphics(profile, offer.engine)),
            minimum_voile: profile.minimum_voile,
        }
    }
}

/// Returns `true` when the installation at `install` ships NVIDIA Streamline
/// (`sl.interposer.dll`), which verifies NVIDIA code signatures on `nvngx.dll`
/// and rejects non-NVIDIA DLSS-to-MetalFX shims.
pub fn has_nvidia_streamline(install: &Path) -> bool {
    const MAX_DEPTH: usize = 4;
    const MAX_DIRS: usize = 256;
    let mut stack = vec![(install.to_path_buf(), 0usize)];
    let mut visited = 0usize;
    while let Some((dir, depth)) = stack.pop() {
        if visited >= MAX_DIRS {
            break;
        }
        visited += 1;
        let Ok(entries) = fs::read_dir(&dir) else {
            continue;
        };
        for entry in entries.flatten() {
            let name = entry.file_name();
            let Some(name_str) = name.to_str() else {
                continue;
            };
            if name_str.eq_ignore_ascii_case("sl.interposer.dll")
                && entry.file_type().is_ok_and(|t| t.is_file())
            {
                return true;
            }
            if depth < MAX_DEPTH && entry.file_type().is_ok_and(|t| t.is_dir()) {
                stack.push((entry.path(), depth + 1));
            }
        }
    }
    false
}

#[cfg(test)]
mod tests;
