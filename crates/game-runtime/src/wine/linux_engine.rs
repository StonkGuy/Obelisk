//! Voile's Linux engine. A Windows game whose anti-cheat supports Linux, such
//! as Rocket League's Easy Anti-Cheat, runs in voile-wine built for x86-64
//! Linux, which voile-lkd's engine executes in native macOS processes: the
//! anti-cheat then loads its Linux module. Only the games whose Launch settings
//! name the engine run there, by their profile's choice or their player's;
//! every other Windows game keeps Rosetta's Wine.
use super::{
    Adapter, Additions, Config, Engine, Facts, Furnisher, Game, Graphics, Program, Programs,
    prerequisites,
};
use crate::{
    launch::Error,
    supervisor::{Target, architecture::Architecture},
};
use obelisk_core::launch::LaunchTarget;
use std::{
    collections::HashMap,
    fs,
    path::{Path, PathBuf},
    process::{Command, Stdio},
    time::Duration,
};

mod libraries;
pub(crate) use libraries::missing as missing_libraries;

/// Starts the window server and Neptune's render server, then the game, and
/// ends them with it (see the script).
pub(crate) const LAUNCHER: &str = include_str!("linux_engine/launch.sh");
/// The private folder of the window server and the render server that the
/// launcher with `pid` started, in the temporary folder of its `environment`.
fn sockets(environment: &HashMap<String, String>, pid: u32) -> PathBuf {
    let root = environment
        .get("TMPDIR")
        .filter(|root| !root.is_empty())
        .map_or("/tmp", String::as_str);
    Path::new(root).join(format!("obelisk-engine-{pid}"))
}

/// The window server socket of the launcher with `pid`.
fn window_server(environment: &HashMap<String, String>, pid: u32) -> PathBuf {
    sockets(environment, pid).join("wsd.sock")
}

/// The launcher's variable that names the game in the menu bar, the Dock and
/// Cmd-Tab: its name in the store, or its program's file name without one.
pub(crate) const APP_NAME: &str = "OBELISK_APP_NAME";

/// The guest sees the installation here, and the prefix in its home. Every
/// folder above a mount must exist in the engine's root: Wine's CreateProcess
/// lists each folder of the program's path, and a folder the engine makes up
/// for a mount, such as /games for /games/game, cannot be handed to the Wine
/// server, which then ends the game.
pub(crate) const GAME: &str = "/opt/game";
const HOME: &str = "/home/user";
/// What a Game session shares with its game, beside the engine's own
/// sockets in `/run/obelisk`.
const SESSION: &str = "/run/obelisk-session";
/// The runtime's Steam folder, where linux64 holds Valve's Linux steamclient.
const STEAM: &str = "/opt/steam";
/// Where the guest sees downloaded Steam Workshop content, read-only.
pub(crate) const WORKSHOP: &str = "/opt/workshop";
/// The runtime's guest libraries.
const LIBRARIES: &str = "/opt/obelisk";
/// Where Wine's mscoree looks for the runtime's Wine Mono inside the guest.
const MONO_GUEST: &str = "/usr/share/wine/mono";
/// Where the guest sees the Mac's fonts, read-only: a prefix's Fonts folder
/// links here, since a link to their place on the Mac leads nowhere in a
/// guest, which sees only the folders bound into it.
const FONTS: &str = "/opt/fonts";
/// Records, in a prefix, the Wine Mono version registered in it.
const MONO_RECORD: &str = ".obelisk-mono";
/// The library that gives Valve's steamclient the macOS pid of its process.
const HOST_PID: &str = "steam-hostpid.so";
/// The prefix's folder in the guest's home.
const PREFIX: &str = "prefix";
/// Neptune's Direct3D, which replaces Wine's in the prefix.
const DIRECT3D: [&str; 3] = ["d3d11.dll", "dxgi.dll", "d3d12.dll"];
/// The one of them that hands Neptune's Direct3D to the render server; a
/// prefix's system32 holds a copy. A game without either ends once its
/// Direct3D fails to load, with nothing said.
const NEPTUNE: &str = "nptunix.dll";
/// Wine's own 64-bit DLLs, in the runtime.
const WINE_DLLS: &str = "wine/lib/wine/x86_64-windows";
/// Creating a prefix through the engine takes about a minute.
const BOOT_TIMEOUT: Duration = Duration::from_secs(10 * 60);
/// Records, in a runtime, the macOS build Rosetta translated its D3DMetal for.
const TRANSLATED: &str = ".obelisk-d3dmetal-translated";
/// Translating D3DMetal takes about 8 seconds; one still running after this
/// long is abandoned, and the game pays for the rest.
const TRANSLATION_TIMEOUT: Duration = Duration::from_secs(2 * 60);
/// How long the launcher gets to stop its own servers on a Force Quit; it
/// gives them a second.
const LAUNCHER_GRACE: Duration = Duration::from_secs(2);
/// Default display-matched frame cap (Hz) when `display_rate()` is unknown or
/// matches a 60 Hz panel.
const DEFAULT_SMART_PACE_HZ: u32 = 60;
/// Opt-out (`0`/`off`/`false`) or explicit cap override (`1`/`on`/Hz) for smart
/// display-matched frame pacing.
pub(crate) const SMART_PACING_ENV: &str = "OBELISK_SMART_PACING";
/// Enables discarding resolved MSAA color/depth buffers in `dxmt-native`
/// instead of storing them back to RAM.
pub(crate) const DXMT_MSAA_DISCARD_ENV: &str = "DXMT_MSAA_DISCARD_AFTER_RESOLVE";

fn parse_dxmt_msaa_discard_flag(raw: &str) -> Option<bool> {
    match raw.trim().to_ascii_lowercase().as_str() {
        "1" | "on" | "true" => Some(true),
        "0" | "off" | "false" => Some(false),
        _ => None,
    }
}

/// Computes whether `--dxmt-msaa-discard` should be forwarded to `launch.sh`
/// for `virgl_test_server` (`dxmt-native`).
pub(crate) fn effective_dxmt_msaa_discard(config: &Config) -> Option<bool> {
    if config.settings.compatibility || config.settings.graphics != Graphics::Dxmt {
        return None;
    }
    if let Some(raw) = config.settings.variables.get(DXMT_MSAA_DISCARD_ENV)
        && let Some(parsed) = parse_dxmt_msaa_discard_flag(raw)
    {
        return Some(parsed);
    }
    let process_override = if config.settings.host_dxmt_msaa_discard.is_none() {
        std::env::var(DXMT_MSAA_DISCARD_ENV).ok()
    } else {
        None
    };
    if let Some(raw) = config
        .settings
        .host_dxmt_msaa_discard
        .as_deref()
        .or(process_override.as_deref())
        && let Some(parsed) = parse_dxmt_msaa_discard_flag(raw)
    {
        return Some(parsed);
    }
    config.settings.vr_dxmt_msaa_discard.then_some(true)
}

/// Computes the effective display-matched frame cap for a Linux-engine launch.
///
/// Priority:
/// 1. Disabled in VR mode (the headset session owns VR frame pacing).
/// 2. Explicit Launch Settings `frame_cap` always takes precedence.
/// 3. `OBELISK_SMART_PACING` (per-game variable, then host env override):
///    - `0`/`off`/`false` disables auto-pacing (`None`);
///    - integer `>= 20` pins to that Hz;
///    - `1`/`on`/`true` forces `display_rate.unwrap_or(60)`.
/// 4. Auto-match display refresh (`display_rate.unwrap_or(60)`) when MetalFX
///    Frame Generation is enabled.
pub(crate) fn effective_frame_cap_for(
    vr_enabled: bool,
    explicit_frame_cap: Option<u32>,
    metalfx_framegen: bool,
    _metalfx_spatial: bool,
    var_override: Option<&str>,
    display_rate: Option<u32>,
    env_override: Option<&str>,
) -> Option<u32> {
    if vr_enabled {
        return None;
    }
    if let Some(cap) = explicit_frame_cap {
        return Some(cap);
    }
    let display_rate = display_rate.filter(|&hz| hz > 0);
    if let Some(raw) = var_override.or(env_override) {
        let trimmed = raw.trim();
        let lower = trimmed.to_ascii_lowercase();
        if matches!(lower.as_str(), "0" | "off" | "false") {
            return None;
        }
        if let Ok(hz) = trimmed.parse::<u32>()
            && hz >= 20
        {
            return Some(hz);
        }
        if matches!(lower.as_str(), "1" | "on" | "true") {
            return Some(display_rate.unwrap_or(DEFAULT_SMART_PACE_HZ));
        }
    }
    if metalfx_framegen {
        return Some(display_rate.unwrap_or(DEFAULT_SMART_PACE_HZ));
    }
    None
}

fn effective_frame_cap(
    config: &Config,
    display_rate: Option<u32>,
    env_override: Option<&str>,
) -> Option<u32> {
    effective_frame_cap_for(
        config.settings.vr_mode.is_enabled(),
        config.settings.frame_cap,
        config.settings.metalfx_framegen,
        config.settings.metalfx_spatial,
        config
            .settings
            .variables
            .get(SMART_PACING_ENV)
            .map(String::as_str),
        display_rate,
        env_override,
    )
}

fn resolved_frame_cap(config: &Config) -> Option<u32> {
    let process_pacing = if config.settings.host_smart_pacing.is_none() {
        std::env::var(SMART_PACING_ENV).ok()
    } else {
        None
    };
    effective_frame_cap(
        config,
        config
            .settings
            .display_rate
            .or_else(crate::launch_settings::display_rate),
        config
            .settings
            .host_smart_pacing
            .as_deref()
            .or(process_pacing.as_deref()),
    )
}

/// Voile's Linux engine (`voile-wine`).
pub(super) struct LinuxEngine;

/// Valve's Proton Experimental (Wine 11.0) built with Obelisk's Voile drivers.
pub(super) struct ProtonExperimentalEngine;

/// GloriousEggroll's Proton-GE (GE-Proton) built with Obelisk's Voile drivers.
pub(super) struct ProtonGeEngine;

/// Which Wine tree inside `linux/` backs this engine.
#[derive(Clone, Copy, PartialEq, Eq)]
enum Variant {
    Voile,
    ProtonExperimental,
    ProtonGe,
}

impl Variant {
    fn wine_subdir(self) -> &'static str {
        match self {
            Self::Voile => "wine",
            Self::ProtonExperimental => "wine-proton-experimental",
            Self::ProtonGe => "wine-proton-ge",
        }
    }

    fn prefix_suffix(self) -> &'static str {
        match self {
            Self::Voile => "-linux",
            Self::ProtonExperimental => "-proton-experimental",
            Self::ProtonGe => "-proton-ge",
        }
    }

    fn wine_dlls(self) -> String {
        format!("{}/lib/wine/x86_64-windows", self.wine_subdir())
    }
}

static FACTS: Facts = Facts {
    name: "wine-linux",
    input_service: None,
    graphics: Graphics::Dxmt,
    launcher_grace: Some(LAUNCHER_GRACE),
    reserved: super::Reserved {
        variables: &[
            "HOME",
            "USER",
            "LOGNAME",
            "PATH",
            "LANG",
            "LC_ALL",
            "WINEPREFIX",
            "WINEARCH",
            "WINEDEBUG",
            "WINEDLLOVERRIDES",
            "VTEST_SOCKET_NAME",
            "NPT_DEBUG",
            "NPT_WSD_PACING",
            "NPT_MAX_FRAME_LATENCY",
            "NPT_PRESENT_QUEUE",
            "NPT_VR_HEADLESS_MIRROR",
            super::SCROLL_PERCENT,
            // The launcher sets them for DXMT's render server alone.
            "DXMT_APP_NAME",
            "DXMT_SHADER_CACHE_PATH",
            "LD_PRELOAD",
        ],
        dlls: &[
            "mscoree",
            "mshtml",
            "winemenubuilder.exe",
            "d3d11",
            "dxgi",
            "d3d12",
        ],
    },
    programs: Programs::Native,
};

static PROTON_EXP_FACTS: Facts = Facts {
    name: "proton-experimental",
    input_service: None,
    graphics: Graphics::Dxmt,
    launcher_grace: Some(LAUNCHER_GRACE),
    reserved: FACTS.reserved,
    programs: Programs::Native,
};

static PROTON_GE_FACTS: Facts = Facts {
    name: "proton-ge",
    input_service: None,
    graphics: Graphics::Dxmt,
    launcher_grace: Some(LAUNCHER_GRACE),
    reserved: FACTS.reserved,
    programs: Programs::Native,
};

fn variant_of(config: &Config) -> Variant {
    match config.settings.engine {
        super::Engine::ProtonExperimental => Variant::ProtonExperimental,
        super::Engine::ProtonGe => Variant::ProtonGe,
        _ => Variant::Voile,
    }
}

impl Adapter for ProtonExperimentalEngine {
    fn facts(&self) -> &'static Facts {
        &PROTON_EXP_FACTS
    }

    fn architecture(&self, settings: &crate::launch_settings::Settings) -> Architecture {
        LinuxEngine.architecture(settings)
    }

    fn runtime(&self, voile: &Path) -> Option<PathBuf> {
        LinuxEngine.runtime(voile)
    }

    fn libraries(&self, config: &Config) -> PathBuf {
        LinuxEngine.libraries(config)
    }

    fn prefix(&self, rosetta: &Path) -> Result<PathBuf, Error> {
        prefix_for(rosetta, Variant::ProtonExperimental)
    }

    fn ready(
        &self,
        config: &Config,
        locations: &crate::Locations,
        install: &Path,
        storefront: &dyn Furnisher,
    ) -> Result<(), Error> {
        LinuxEngine.ready(config, locations, install, storefront)
    }

    fn target(
        &self,
        config: &Config,
        game: &Game<'_>,
        launched: &LaunchTarget,
        program: Program,
        additions: Additions,
        environment: HashMap<String, String>,
        shared: Option<&super::Shared<'_>>,
    ) -> Result<Target, Error> {
        LinuxEngine.target(config, game, launched, program, additions, environment, shared)
    }

    fn private_file(
        &self,
        config: &Config,
        name: &str,
        bytes: &[u8],
    ) -> Result<(tempfile::TempDir, String), Error> {
        LinuxEngine.private_file(config, name, bytes)
    }

    fn quit_command(
        &self,
        config: &Config,
        environment: &HashMap<String, String>,
        program: Option<&Path>,
        pid: u32,
    ) -> Option<Command> {
        LinuxEngine.quit_command(config, environment, program, pid)
    }

    fn end_command(&self, config: &Config) -> Option<Command> {
        LinuxEngine.end_command(config)
    }

    fn private_folders(
        &self,
        config: &Config,
        environment: &HashMap<String, String>,
        pid: Option<u32>,
    ) -> Vec<PathBuf> {
        LinuxEngine.private_folders(config, environment, pid)
    }

    fn remove(
        &self,
        locations: &crate::Locations,
        prefix: &Path,
    ) -> Result<(), obelisk_core::installation::RemovalFailure> {
        LinuxEngine.remove(locations, prefix)
    }
}

impl Adapter for ProtonGeEngine {
    fn facts(&self) -> &'static Facts {
        &PROTON_GE_FACTS
    }

    fn architecture(&self, settings: &crate::launch_settings::Settings) -> Architecture {
        LinuxEngine.architecture(settings)
    }

    fn runtime(&self, voile: &Path) -> Option<PathBuf> {
        LinuxEngine.runtime(voile)
    }

    fn libraries(&self, config: &Config) -> PathBuf {
        LinuxEngine.libraries(config)
    }

    fn prefix(&self, rosetta: &Path) -> Result<PathBuf, Error> {
        prefix_for(rosetta, Variant::ProtonGe)
    }

    fn ready(
        &self,
        config: &Config,
        locations: &crate::Locations,
        install: &Path,
        storefront: &dyn Furnisher,
    ) -> Result<(), Error> {
        LinuxEngine.ready(config, locations, install, storefront)
    }

    fn target(
        &self,
        config: &Config,
        game: &Game<'_>,
        launched: &LaunchTarget,
        program: Program,
        additions: Additions,
        environment: HashMap<String, String>,
        shared: Option<&super::Shared<'_>>,
    ) -> Result<Target, Error> {
        LinuxEngine.target(config, game, launched, program, additions, environment, shared)
    }

    fn private_file(
        &self,
        config: &Config,
        name: &str,
        bytes: &[u8],
    ) -> Result<(tempfile::TempDir, String), Error> {
        LinuxEngine.private_file(config, name, bytes)
    }

    fn quit_command(
        &self,
        config: &Config,
        environment: &HashMap<String, String>,
        program: Option<&Path>,
        pid: u32,
    ) -> Option<Command> {
        LinuxEngine.quit_command(config, environment, program, pid)
    }

    fn end_command(&self, config: &Config) -> Option<Command> {
        LinuxEngine.end_command(config)
    }

    fn private_folders(
        &self,
        config: &Config,
        environment: &HashMap<String, String>,
        pid: Option<u32>,
    ) -> Vec<PathBuf> {
        LinuxEngine.private_folders(config, environment, pid)
    }

    fn remove(
        &self,
        locations: &crate::Locations,
        prefix: &Path,
    ) -> Result<(), obelisk_core::installation::RemovalFailure> {
        LinuxEngine.remove(locations, prefix)
    }
}

impl Adapter for LinuxEngine {
    fn facts(&self) -> &'static Facts {
        &FACTS
    }

    /// The launcher, the engine and DXMT's render server are native
    /// programs. D3DMetal is an Intel library: the launcher starts the Intel
    /// render server for it, which does not start without Rosetta.
    fn architecture(&self, settings: &crate::launch_settings::Settings) -> Architecture {
        match settings.graphics {
            Graphics::Dxmt => Architecture::Arm64,
            Graphics::D3DMetal => Architecture::Intel,
        }
    }

    fn runtime(&self, voile: &Path) -> Option<PathBuf> {
        crate::voile::linux_runtime(voile)
    }

    fn libraries(&self, config: &Config) -> PathBuf {
        config.runtime.join(variant_of(config).wine_dlls())
    }

    fn prefix(&self, rosetta: &Path) -> Result<PathBuf, Error> {
        prefix(rosetta)
    }

    /// The prefix is created through the engine on first use, lsteamclient
    /// is led to Valve's Linux steamclient for a storefront whose games reach
    /// it, the storefront furnishes the prefix, any pending storefront
    /// prerequisites (such as OpenAL, DirectX, or Visual C++ redistributables)
    /// run once in the prefix, and Neptune's Direct3D goes into it before each
    /// launch. D3DMetal is translated before a game that renders with it starts.
    /// Fails with WineIncomplete, before the prefix is created too, when the
    /// runtime lost a library a launch takes from it: security software has
    /// taken Neptune's out of players' runtimes as Voile installed. A prefix
    /// such a runtime created lacks its copy of Neptune's for good, since
    /// Wine fills system32 once per release, so a prefix without it gets the
    /// runtime's.
    fn ready(
        &self,
        config: &Config,
        locations: &crate::Locations,
        install: &Path,
        storefront: &dyn Furnisher,
    ) -> Result<(), Error> {
        if !installed(config) {
            return Err(Error::WineUnavailable);
        }
        let variant = variant_of(config);
        let direct3d = DIRECT3D.map(|library| config.runtime.join("windows").join(library));
        let neptune = config.runtime.join(variant.wine_dlls()).join(NEPTUNE);
        if config.settings.engine == Engine::Linux {
            let missing = missing_libraries(&config.runtime);
            if !missing.is_empty() {
                crate::diagnostics::log(&format!("Wine is missing or cannot load {missing:?}"));
                return Err(Error::WineIncomplete);
            }
        } else if !direct3d.iter().chain([&neptune]).all(|file| file.is_file()) {
            return Err(Error::WineIncomplete);
        }
        crate::files::private_directory(home(&config.prefix)?)?;
        let created = !config.prefix.join("system.reg").is_file();
        if created {
            boot(config, "--init")?;
        }
        super::registry::disable_crash_dialog(&config.prefix);
        // wineboot registers Wine Mono's .NET support package when it creates
        // a prefix. A prefix created before the Linux engine bound Mono lacks
        // it: updating the prefix once registers it.
        if let Some((_, version)) = mono(config) {
            let record = config.prefix.join(MONO_RECORD);
            if fs::read_to_string(&record).unwrap_or_default() != version {
                if !created {
                    boot(config, "--update")?;
                }
                fs::write(record, version)?;
            }
        }
        super::fonts::furnish(&config.prefix, Path::new(FONTS));
        if storefront.additions().steam_client {
            link_steam_client(config)?;
        }
        storefront.furnish_prefix(config)?;
        if config.settings.engine == Engine::Linux {
            libraries::furnish(config)?;
        } else {
            let system32 = config.prefix.join("drive_c/windows/system32");
            for (library, name) in direct3d.iter().zip(DIRECT3D) {
                fs::copy(library, system32.join(name))?;
            }
            let copy = system32.join(NEPTUNE);
            if !copy.exists() {
                fs::copy(&neptune, copy)?;
            }
        }
        libraries::furnish_optional_direct3d(config)?;
        libraries::furnish_wow64(config, variant.wine_subdir())?;
        libraries::furnish_color_space_converter(config)?;
        install_prerequisites(config, install, &storefront.prerequisites_to_run()?)?;
        if config.settings.vr_mode.is_enabled() {
            crate::vr::prepare_linux_prefix(config, locations, install)?;
        } else {
            crate::vr::disable_in_prefix(config);
        }
        match config.log.parent() {
            Some(logs) => crate::files::private_directory(logs)?,
            None => return Err(Error::Storage),
        }
        translate_d3dmetal(config, &locations.helpers);
        Ok(())
    }

    /// The game starts through the engine's launcher, in a guest the
    /// storefront completes. The menu bar, the Dock and Cmd-Tab show its
    /// title, or the program's file name without one.
    fn target(
        &self,
        config: &Config,
        game: &Game<'_>,
        launched: &LaunchTarget,
        program: Program,
        additions: Additions,
        environment: HashMap<String, String>,
        shared: Option<&super::Shared<'_>>,
    ) -> Result<Target, Error> {
        // Only Rosetta's Wine installs a package, as it runs every installer.
        let Program::Executable(program) = program else {
            return Err(Error::NotExecutable);
        };
        let guest = Guest::of(config, additions.steam_client);
        ensure_guest_ipv4_preference(&config.runtime.join("root"));
        let executable = guest_path(game.install, &program).ok_or(Error::NotExecutable)?;
        let mut environment = environment;
        let hud_mode = crate::metal_hud::resolve_mode_with_host(
            config.settings.performance_hud,
            Some(&config.settings.variables),
            config.settings.host_metal_hud.as_deref(),
            config.settings.host_metal_hud_log.as_deref(),
        );
        if hud_mode == crate::metal_hud::Mode::Off {
            for key in crate::metal_hud::ALL_KEYS {
                environment.remove(key);
            }
        }
        environment.insert(
            APP_NAME.to_owned(),
            super::app_name(game.title, &launched.executable),
        );
        let install = game.install.canonicalize()?;
        let working_directory = guest_path(&install, Path::new(&launched.working_directory))
            .unwrap_or_else(|| GAME.to_owned());
        let mut arguments = vec![
            "-c".to_owned(),
            LAUNCHER.to_owned(),
            "obelisk-linux-engine".to_owned(),
            config.runtime.to_string_lossy().into_owned(),
            home(&config.prefix)?.to_string_lossy().into_owned(),
            install.to_string_lossy().into_owned(),
            working_directory,
            "--graphics".to_owned(),
            config.settings.graphics.name().to_owned(),
        ];
        let variant = variant_of(config);
        if variant != Variant::Voile {
            arguments.push("--wine".to_owned());
            arguments.push(
                config
                    .runtime
                    .join(variant.wine_subdir())
                    .to_string_lossy()
                    .into_owned(),
            );
        }
        // Desktop render-scale and MetalFX passes only apply to the flat window
        // mirror. Skip them in VR mode so they don't burn GPU budget alongside
        // ObeliskVRRenderer's own stereo MetalFX Spatial upscaling.
        if !config.settings.vr_mode.is_enabled() {
            // Without it, the window server shows all of the screen's pixels.
            if config.settings.render_percent != crate::launch_settings::FULL_RENDER_PERCENT {
                arguments.push("--render-percent".to_owned());
                arguments.push(config.settings.render_percent.to_string());
            }
            if config.settings.metalfx_spatial {
                arguments.extend(["--metalfx-spatial".to_owned(), "on".to_owned()]);
            }
            if config.settings.metalfx_framegen {
                arguments.extend(["--metalfx-framegen".to_owned(), "on".to_owned()]);
            }
            if config.settings.low_latency {
                arguments.extend(["--low-latency".to_owned(), "on".to_owned()]);
            }
        } else if config.settings.vr_headless {
            arguments.extend(["--headless".to_owned(), "on".to_owned()]);
        }
        if config.settings.voice_processing {
            arguments.extend(["--voice-processing".to_owned(), "on".to_owned()]);
        }
        // Without it, macOS turns Game Mode on while the game is full screen.
        if !config.settings.game_mode {
            arguments.extend(["--game-mode".to_owned(), "off".to_owned()]);
        }
        if let Some(cap) = resolved_frame_cap(config) {
            arguments.extend(["--frame-rate".to_owned(), cap.to_string()]);
        } else {
            arguments.extend(["--frame-rate".to_owned(), "0".to_owned()]);
        }
        match hud_mode {
            crate::metal_hud::Mode::Visible => {
                arguments.extend(["--metal-hud".to_owned(), "on".to_owned()]);
            }
            crate::metal_hud::Mode::LogOnly => {
                arguments.extend(["--metal-hud".to_owned(), "log".to_owned()]);
            }
            crate::metal_hud::Mode::Off => {}
        }
        match effective_dxmt_msaa_discard(config) {
            Some(true) => arguments.extend(["--dxmt-msaa-discard".to_owned(), "on".to_owned()]),
            Some(false) => arguments.extend(["--dxmt-msaa-discard".to_owned(), "off".to_owned()]),
            None => {}
        }
        if config.settings.extra_logging_disabled {
            arguments.extend(["--quiet-logging".to_owned(), "on".to_owned()]);
        }
        // Legacy 32-bit Windows games rely heavily on x87 FPU math (Windows D3D9 lowers x87 precision to 24-bit
        // anyway); hardware FP64 in FEX avoids 80-bit software emulation without changing 64-bit launches.
        if crate::pe::Program::open(&program)
            .is_some_and(|pe| pe.machine() == crate::pe::Machine::X86)
        {
            arguments.extend(["--x87-reduced-precision".to_owned(), "on".to_owned()]);
        }
        // DXMT picks its fixes for a game by its program's name, which its
        // render server, outside the guest, cannot see.
        if let Some(name) = program.file_name() {
            arguments.extend(["--program".to_owned(), name.to_string_lossy().into_owned()]);
        }
        for (path, folder) in &guest.binds {
            arguments.push("--bind".to_owned());
            arguments.push(format!("{path}={}:ro", folder.display()));
        }
        let variables = guest_environment(config).into_iter().chain(
            guest
                .environment
                .iter()
                .map(|(name, value)| ((*name).to_owned(), value.clone())),
        );
        for (name, value) in variables {
            arguments.push("--env".to_owned());
            arguments.push(format!("{name}={value}"));
        }
        // The guest sees the session's folder at a place of its own, and
        // connects to the sockets it holds: the folder is not read-only.
        if let Some(shared) = shared {
            arguments.push("--bind".to_owned());
            arguments.push(format!(
                "{SESSION}={}",
                shared.folder.canonicalize()?.display()
            ));
            for (name, path) in shared.paths {
                arguments.push("--env".to_owned());
                arguments.push(format!("{name}={SESSION}/{}", path.display()));
            }
            for name in shared.installation {
                arguments.push("--env".to_owned());
                arguments.push(format!("{name}={GAME}"));
            }
        }
        // The launcher hands the guest the variables the storefront's games
        // get from their session, which exist only once the game starts.
        for name in additions.passed {
            arguments.push("--pass".to_owned());
            arguments.push((*name).to_owned());
        }
        arguments.push("--".to_owned());
        arguments.extend(additions.helper.map(str::to_owned));
        arguments.push(executable);
        arguments.extend(launched.arguments.iter().cloned());
        Ok(Target {
            executable: "/bin/bash".into(),
            arguments,
            working_directory: install.clone(),
            environment,
            log: Some(config.log.clone()),
            installation: Some(install),
            program: Some(program),
        })
    }

    /// The guest cannot see the Mac's disk, so the file goes into the
    /// prefix's C: drive.
    fn private_file(
        &self,
        config: &Config,
        name: &str,
        bytes: &[u8],
    ) -> Result<(tempfile::TempDir, String), Error> {
        let drive = config.prefix.join("drive_c");
        let (directory, _) = crate::files::private_temp_file(&drive, ".obelisk-", name, bytes)?;
        let folder = directory
            .path()
            .file_name()
            .ok_or(Error::Storage)?
            .to_string_lossy()
            .into_owned();
        Ok((directory, format!("C:\\{folder}\\{name}")))
    }

    /// The window server asks every window of the game to close, as its own
    /// Quit menu does; a game that shows no window yet is asked nothing.
    fn quit_command(
        &self,
        config: &Config,
        environment: &HashMap<String, String>,
        _program: Option<&Path>,
        pid: u32,
    ) -> Option<Command> {
        let mut command = Command::new(config.runtime.join("engine/wsdctl"));
        command
            .arg(window_server(environment, pid))
            .args(["window", "quit"])
            .env_clear();
        Some(command)
    }

    fn end_command(&self, _config: &Config) -> Option<Command> {
        // The engine's processes follow its launcher, which the session stops
        // or kills.
        None
    }

    /// The guest's home, and once the launcher runs, its servers' folder.
    fn private_folders(
        &self,
        config: &Config,
        environment: &HashMap<String, String>,
        pid: Option<u32>,
    ) -> Vec<PathBuf> {
        let mut folders = home(&config.prefix)
            .map(|home| vec![home.to_owned()])
            .unwrap_or_default();
        if let Some(pid) = pid {
            folders.push(sockets(environment, pid));
        }
        folders
    }

    fn remove(
        &self,
        _locations: &crate::Locations,
        prefix: &Path,
    ) -> Result<(), obelisk_core::installation::RemovalFailure> {
        use obelisk_core::installation::RemovalFailure;
        super::remove_folder(home(prefix).map_err(|_| RemovalFailure::Unsafe(prefix.to_owned()))?)
    }
}

/// The engine's prefix of the installation whose Rosetta prefix is
/// `rosetta`: its own folder beside it, the prefix inside, since the guest
/// sees that folder as its home.
fn prefix(rosetta: &Path) -> Result<PathBuf, Error> {
    prefix_for(rosetta, Variant::Voile)
}

fn prefix_for(rosetta: &Path, variant: Variant) -> Result<PathBuf, Error> {
    let name = rosetta.file_name().ok_or(Error::Storage)?;
    let mut home = name.to_owned();
    home.push(variant.prefix_suffix());
    Ok(rosetta.with_file_name(home).join(PREFIX))
}

/// The guest's home of an engine prefix.
fn home(prefix: &Path) -> Result<&Path, Error> {
    prefix.parent().ok_or(Error::Storage)
}

/// Whether the runtime is in place.
fn installed(config: &Config) -> bool {
    let variant = variant_of(config);
    config.runtime.join("engine/fexdarwin-run").is_file()
        && (variant == Variant::Voile
            || config
                .runtime
                .join(variant.wine_subdir())
                .join("bin/wine")
                .is_file())
}

/// The Wine Mono folder the Voile release carries beside `linux/`, and its
/// newest `wine-mono-*` directory (such as `wine-mono-10.4.1`). Wine Mono is
/// pure Windows PE binaries, so the Linux engine shares Rosetta's copy.
fn mono(config: &Config) -> Option<(PathBuf, String)> {
    let dir = config.runtime.parent()?.join("share/wine/mono");
    let version = fs::read_dir(&dir)
        .ok()?
        .filter_map(|entry| entry.ok()?.file_name().into_string().ok())
        .filter(|name| name.starts_with("wine-mono-"))
        .max()?;
    Some((dir, version))
}

/// What every Wine command of the engine runs with in the guest, then the
/// variables the game's profile adds. Wine takes its Windows locale from the
/// guest's `LC_ALL`, and only from it: not from `LANG`, nor from the
/// `WINEUSERLOCALE` its own sources name. The guest holds no locale but
/// `C.utf8`, which Wine does not need. The locale is the player's, from the
/// launch settings: a supervisor, which builds the target of an Epic or GOG
/// game, starts with no environment to read it from.
fn guest_environment(config: &Config) -> Vec<(String, String)> {
    let locale = config
        .settings
        .locale
        .as_deref()
        .map(|locale| ("LC_ALL".to_owned(), format!("{locale}.UTF-8")));
    let mut native_d3d = vec!["d3d11", "dxgi", "d3d12"];
    native_d3d.extend(libraries::optional_direct3d_overrides(&config.runtime));
    let native_d3d = native_d3d.join(",");
    let overrides = if mono(config).is_some() {
        format!("mshtml=;winemenubuilder.exe=d;{native_d3d}=n")
    } else {
        format!("mscoree,mshtml=;winemenubuilder.exe=d;{native_d3d}=n")
    };
    let own = [
        ("HOME", HOME.into()),
        ("USER", "user".into()),
        ("LOGNAME", "user".into()),
        ("PATH", "/opt/wine/bin:/usr/bin:/bin".into()),
        ("LANG", "en_US.UTF-8".into()),
        ("WINEPREFIX", format!("{HOME}/{PREFIX}")),
        ("WINEARCH", "win64".into()),
        ("WINEDEBUG", config.debug_channels()),
        ("WINEDLLOVERRIDES", config.with_profile_overrides(&overrides)),
        ("VTEST_SOCKET_NAME", "/run/obelisk/vtest.sock".into()),
        ("NPT_DEBUG", "force_vtest".into()),
    ];
    // wsd holds a game to its frame cap: Neptune's swapchain waits for it
    // when latch pacing is active, and OpenGL asks for the same rate through
    // WINE_GL_FRAME_LOCK, which reads a value under 20 as a divisor.
    // In low-latency mode without FrameGen, avoid forcing NPT_WSD_PACING=latch
    // so pacing ack stays decoupled from buffer release.
    let force_latch = !config.settings.low_latency || config.settings.metalfx_framegen;
    let frame_cap = match resolved_frame_cap(config) {
        Some(cap) => {
            let wsd_pacing =
                force_latch.then(|| ("NPT_WSD_PACING".to_owned(), "latch".to_owned()));
            let gl_frame_lock =
                (cap >= 20).then(|| ("WINE_GL_FRAME_LOCK".to_owned(), cap.to_string()));
            [wsd_pacing, gl_frame_lock]
        }
        None => [Some(("NPT_WSD_PACING".to_owned(), "off".to_owned())), None],
    };
    // Neptune's swapchain lets the game queue one frame ahead, not three (desktop mode only).
    let low_latency = (config.settings.low_latency && !config.settings.vr_mode.is_enabled())
        .then(|| ("NPT_MAX_FRAME_LATENCY".to_owned(), "1".to_owned()));
    let vr_env = if config.settings.vr_mode.is_enabled() {
        if config.settings.vr_headless {
            [
                Some(("NPT_VR_HEADLESS_MIRROR".to_owned(), "1".to_owned())),
                Some(("NPT_PRESENT_QUEUE".to_owned(), "0".to_owned())),
            ]
        } else {
            [
                Some(("NPT_PRESENT_QUEUE".to_owned(), "3".to_owned())),
                None,
            ]
        }
    } else {
        [None, None]
    };
    let quiet_env = if config.settings.extra_logging_disabled {
        vec![
            ("DXMT_LOG_LEVEL".to_owned(), "err".to_owned()),
            ("NPT_WSI_QUIET".to_owned(), "1".to_owned()),
            ("QUESTVRBRIDGE_QUIET_LOG".to_owned(), "1".to_owned()),
            ("OBELISK_QUIET_LOGGING".to_owned(), "1".to_owned()),
        ]
    } else {
        Vec::new()
    };
    own.into_iter()
        .map(|(name, value)| (name.to_owned(), value))
        .chain(frame_cap.into_iter().flatten())
        .chain(low_latency)
        .chain(vr_env.into_iter().flatten())
        .chain(quiet_env)
        .chain(super::scroll_percent(config))
        .chain(locale)
        .chain(config.settings.variables.clone())
        .collect()
}

/// Ensure Voile's Linux guest `/etc/gai.conf` prefers IPv4 over IPv6 when both
/// A and AAAA records exist (RFC 6724 `precedence ::ffff:0:0/96  100`).
///
/// Voile's stock rootfs ships `etc/gai.conf` with all rules commented out, so
/// glibc attempts IPv6 first. Because guest IPv6 connections do not reach macOS
/// cleanly under LKD, dual-stack endpoints such as VRChat's `api.vrchat.cloud`
/// (2 AAAA records) stall 20–40 seconds per startup/world fetch before falling
/// back to IPv4. Preferring IPv4 avoids the stall while still allowing
/// IPv6-only hosts to resolve.
pub(crate) fn ensure_guest_ipv4_preference(linux_root: &Path) {
    let etc_dir = linux_root.join("etc");
    if !etc_dir.is_dir() {
        return;
    }
    let gai_conf = etc_dir.join("gai.conf");
    let existing = match fs::read_to_string(&gai_conf) {
        Ok(text) => text,
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => String::new(),
        Err(_) => return,
    };
    let already_set = existing.lines().any(|line| {
        let trimmed = line.trim();
        if trimmed.is_empty() || trimmed.starts_with('#') {
            return false;
        }
        let mut parts = trimmed.split_whitespace();
        matches!(
            (parts.next(), parts.next()),
            (Some("precedence"), Some("::ffff:0:0/96"))
        )
    });
    if already_set {
        return;
    }
    let mut updated = existing;
    if !updated.is_empty() && !updated.ends_with('\n') {
        updated.push('\n');
    }
    updated.push_str(
        "# Obelisk FX: prefer IPv4 over IPv6 in the Linux guest to avoid dual-stack connect stalls.\n\
         precedence ::ffff:0:0/96  100\n",
    );
    let _ = fs::write(&gai_conf, updated);
}

/// Where the guest sees `path`, a file or folder inside `install`.
fn guest_path(install: &Path, path: &Path) -> Option<String> {
    let root = install.canonicalize().ok()?;
    let path = path.canonicalize().ok()?;
    let relative = path.strip_prefix(&root).ok()?;
    Some(match relative.as_os_str().is_empty() {
        true => GAME.to_owned(),
        false => format!("{GAME}/{}", relative.to_string_lossy()),
    })
}

/// A bounded Wine command. The timeout wrapper owns every guest process,
/// including any descendants still running when the command exits.
fn guest(
    config: &Config,
    install: Option<&Path>,
    cwd: &str,
    timeout: Duration,
) -> Result<Command, Error> {
    let engine = config.runtime.join("engine");
    let mut command = Command::new(engine.join("run-with-timeout.sh"));
    command
        .arg(timeout.as_secs().to_string())
        .arg(engine.join("fexdarwin-run"))
        .args(["--cwd", cwd]);
    for (name, value) in guest_environment(config) {
        command.arg("--env").arg(format!("{name}={value}"));
    }
    command
        .env_clear()
        .env("FEXDARWIN_LKD", "1")
        .env("FEXDARWIN_ROOT", config.runtime.join("root"))
        .env("FEXDARWIN_ROOT_RO", "1")
        .env("FEXDARWIN_BIND", binds(config, install)?)
        .stdin(Stdio::null());
    Ok(command)
}

/// Creates or updates the prefix through the engine, under its timeout
/// wrapper, which ends every process of the engine it started.
fn boot(config: &Config, action: &str) -> Result<(), Error> {
    let script = format!("/opt/wine/bin/wine wineboot {action}; /opt/wine/bin/wineserver -w");
    let status = guest(config, None, HOME, BOOT_TIMEOUT)?
        .args(["/bin/sh", "-c", &script])
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()?;
    if !status.success() || !config.prefix.join("system.reg").is_file() {
        return Err(Error::StartFailed);
    }
    Ok(())
}

/// Whether `program` is a Microsoft .NET Framework redistributable installer
/// (`dotNetFx*.exe`, `NDP*.exe`). Wine Mono already provides .NET 2.0–4.8 in
/// the prefix, and Microsoft's `/passive` setup GUI hangs under the headless
/// Linux Engine prerequisite runner because no display driver is attached.
fn dotnet_installer(program: &Path) -> bool {
    let Some(name) = program.file_name().and_then(|name| name.to_str()) else {
        return false;
    };
    let lower = name.to_ascii_lowercase();
    lower.ends_with(".exe") && (lower.starts_with("dotnetfx") || lower.starts_with("ndp"))
}

/// Whether `step` is a safe headless redistributable installer for the Linux
/// engine (silent DirectX setup, or installers under `_CommonRedist` / `Redist`
/// / OpenAL / Visual C++ redistributables). Interactive DirectX setups or
/// arbitrary game binaries are skipped.
fn headless_prerequisite(step: &super::Prerequisite) -> Option<&super::Prerequisite> {
    if step.programs.is_empty() {
        return None;
    }
    let ok = step.programs.iter().all(|(program, arguments)| {
        let name = program
            .file_name()
            .and_then(|n| n.to_str())
            .map(str::to_ascii_lowercase)
            .unwrap_or_default();
        if name == "dxsetup.exe" {
            let args = super::command_line(arguments);
            return args.len() == 1 && args[0].eq_ignore_ascii_case("/silent");
        }
        program.components().any(|c| {
            let s = c.as_os_str().to_string_lossy();
            s.eq_ignore_ascii_case("_CommonRedist") || s.eq_ignore_ascii_case("Redist")
        })
    });
    ok.then_some(step)
}

/// Runs, in order, the storefront prerequisites this Linux-engine prefix has
/// not run yet (such as Steam's OpenAL, DirectX, or Visual C++ installers).
/// One that fails or outlasts its timeout runs again on the next launch; the
/// game still starts so it can report anything still missing.
fn install_prerequisites(
    config: &Config,
    install: &Path,
    steps: &[super::Prerequisite],
) -> Result<(), Error> {
    let has_mono = mono(config).is_some();
    let Ok(canonical_install) = install.canonicalize() else {
        return Ok(());
    };
    prerequisites::install(
        &config.prefix,
        install,
        steps,
        headless_prerequisite,
        |prerequisite, log| {
            if has_mono
                && !prerequisite.programs.is_empty()
                && prerequisite
                    .programs
                    .iter()
                    .all(|(program, _)| dotnet_installer(program))
            {
                return Ok(true);
            }
            run_prerequisite(config, install, &canonical_install, prerequisite, log)
        },
    )?;
    Ok(())
}

/// Whether every program of `prerequisite` ran inside the Linux engine and
/// reported a success exit code.
fn run_prerequisite(
    config: &Config,
    install: &Path,
    canonical_install: &Path,
    prerequisite: &super::Prerequisite,
    log: &fs::File,
) -> Result<bool, Error> {
    let engine = config.runtime.join("engine");
    let bind = binds(config, Some(install))?;
    let host_win_raw = super::windows_path(install);
    let host_win_canon = super::windows_path(canonical_install);
    let guest_win_root = format!("Z:{}", GAME.replace('/', "\\"));
    for (program, arguments) in &prerequisite.programs {
        let Some(guest_program) = guest_path(canonical_install, program) else {
            return Ok(false);
        };
        let guest_cwd = program
            .parent()
            .and_then(|parent| guest_path(canonical_install, parent))
            .unwrap_or_else(|| GAME.to_owned());
        let rewritten = rewrite_windows_root(arguments, &host_win_raw, &guest_win_root);
        let rewritten = if host_win_canon.eq_ignore_ascii_case(&host_win_raw) {
            rewritten
        } else {
            rewrite_windows_root(&rewritten, &host_win_canon, &guest_win_root)
        };
        let script = program
            .extension()
            .and_then(|extension| extension.to_str())
            .is_some_and(|extension| {
                matches!(extension.to_ascii_lowercase().as_str(), "cmd" | "bat")
            });
        let mut command = Command::new(engine.join("run-with-timeout.sh"));
        command
            .arg(prerequisites::TIMEOUT.as_secs().to_string())
            .arg(engine.join("fexdarwin-run"))
            .args(["--cwd", &guest_cwd]);
        for (name, value) in guest_environment(config) {
            command.arg("--env").arg(format!("{name}={value}"));
        }
        if super::macos::visual_cpp_installer(program) {
            command
                .arg("--env")
                .arg("CX_HIDE_BUILTIN_VERSION_RESOURCES=1");
        }
        command.args([
            "/bin/sh",
            "-c",
            "/opt/wine/bin/wineserver -p0; /opt/wine/bin/wine \"$@\"; status=$?; /opt/wine/bin/wineserver -w; exit $status",
            "sh",
        ]);
        if script {
            command
                .args(["cmd", "/c"])
                .arg(format!("Z:{}", guest_program.replace('/', "\\")));
        } else {
            command.arg(&guest_program);
        }
        command
            .args(super::command_line(&rewritten))
            .env_clear()
            .env("FEXDARWIN_LKD", "1")
            .env("FEXDARWIN_ROOT", config.runtime.join("root"))
            .env("FEXDARWIN_ROOT_RO", "1")
            .env("FEXDARWIN_BIND", &bind)
            .stdin(Stdio::null())
            .stdout(log.try_clone()?)
            .stderr(log.try_clone()?);
        let status = command.status()?;
        if !status
            .code()
            .is_some_and(|code| super::macos::INSTALLED.contains(&code))
        {
            return Ok(false);
        }
    }
    Ok(true)
}

/// Replaces case-insensitive occurrences of `from` with `to` in `text`,
/// translating host `Z:\...` installation paths in prerequisite command lines
/// to the Linux guest's `Z:\opt\game`.
fn rewrite_windows_root(text: &str, from: &str, to: &str) -> String {
    if from.is_empty() {
        return text.to_owned();
    }
    let lower_text = text.to_ascii_lowercase();
    let lower_from = from.to_ascii_lowercase();
    let mut out = String::with_capacity(text.len());
    let mut cursor = 0;
    while let Some(offset) = lower_text[cursor..].find(&lower_from) {
        let start = cursor + offset;
        out.push_str(&text[cursor..start]);
        out.push_str(to);
        cursor = start + from.len();
    }
    out.push_str(&text[cursor..]);
    out
}

/// The Mac's fonts, for a prefix whose Fonts folder leads to them. The guest
/// of any other prefix sees none of the Mac's.
fn fonts(config: &Config) -> Option<&'static Path> {
    let fonts = Path::new(super::fonts::MAC);
    (super::fonts::linked(&config.prefix, Path::new(FONTS)) && fonts.is_dir()).then_some(fonts)
}

/// The engine's folders as the guest sees them; a launch adds the game.
fn binds(config: &Config, install: Option<&Path>) -> Result<String, Error> {
    let variant = variant_of(config);
    let mut binds = vec![
        format!(
            "/opt/wine={}:ro",
            config.runtime.join(variant.wine_subdir()).display()
        ),
        format!("{HOME}={}", home(&config.prefix)?.display()),
    ];
    if let Some((mono_dir, _)) = mono(config) {
        binds.push(format!("{MONO_GUEST}={}:ro", mono_dir.display()));
    }
    if let Some(fonts) = fonts(config) {
        binds.push(format!("{FONTS}={}:ro", fonts.display()));
    }
    if let Some(install) = install {
        binds.push(format!("{GAME}={}", install.display()));
    }
    Ok(binds.join(";"))
}

/// Has Rosetta translate D3DMetal and the Intel render server before the
/// first game of `config` that renders with D3DMetal. The render server
/// loads D3DMetal when its game first asks for Direct3D, and translating it
/// then holds the game about 7 seconds, long enough for Easy Anti-Cheat to
/// give up. Rosetta keeps a translation per file until macOS updates, so it
/// runs once per runtime and macOS build, through Obelisk's Intel helper in
/// `helpers`. A failure only leaves the cost to the game.
fn translate_d3dmetal(config: &Config, helpers: &Path) {
    if config.settings.graphics != Graphics::D3DMetal {
        return;
    }
    let (Some(system), Some(release)) = (macos_build(), config.runtime.parent()) else {
        return;
    };
    let record = config.runtime.join(TRANSLATED);
    if fs::read_to_string(&record).is_ok_and(|translated| translated == system) {
        return;
    }
    let server = config.runtime.join("graphics/x86_64");
    // Each server is translated as it starts, and stops at an unknown option.
    for program in ["bin/virgl_test_server", "libexec/virgl_render_server"] {
        let mut command = Command::new(server.join(program));
        command.arg("--obelisk-translate");
        quietly(command);
    }
    let mut command = Command::new(helpers.join(crate::package::SDK_INTEL));
    command
        .arg("warm-d3dmetal")
        .arg(server.join("lib/libd3dmetal-native.dylib"))
        .arg(release.join("lib/external/D3DMetal.framework"));
    if quietly(command) == Some(0) {
        let _ = obelisk_core::write_atomic(&record, system.as_bytes());
    }
}

/// The exit code of `command`, run without input or output, or `None` when
/// it could not start or outlasted `TRANSLATION_TIMEOUT`.
fn quietly(mut command: Command) -> Option<i32> {
    let child = command
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .ok()?;
    super::wait(child, TRANSLATION_TIMEOUT).ok().flatten()
}

/// The running macOS build, such as `25A354`.
fn macos_build() -> Option<String> {
    let output = Command::new("/usr/sbin/sysctl")
        .args(["-n", "kern.osversion"])
        .stdin(Stdio::null())
        .stderr(Stdio::null())
        .output()
        .ok()?;
    let build = String::from_utf8(output.stdout).ok()?.trim().to_owned();
    (output.status.success() && !build.is_empty()).then_some(build)
}

/// Leads lsteamclient to Valve's Linux steamclient: it loads the library the
/// guest home's .steam/sdk64 leads to, here the runtime's, which the guest
/// sees in /opt/steam.
fn link_steam_client(config: &Config) -> Result<(), Error> {
    let steam = home(&config.prefix)?.join(".steam");
    crate::files::private_directory(&steam)?;
    let link = steam.join("sdk64");
    let client = Path::new(STEAM).join("linux64");
    match fs::read_link(&link) {
        Ok(current) if current == client => return Ok(()),
        Ok(_) => fs::remove_file(&link)?,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
        // Something that is not a link stands there.
        Err(_) => return Err(Error::Storage),
    }
    std::os::unix::fs::symlink(client, link)?;
    Ok(())
}

/// What a storefront's games need in the guest beyond Wine's own.
#[derive(Debug, Default)]
struct Guest {
    /// Runtime folders the guest sees, read-only, by their guest path.
    binds: Vec<(&'static str, PathBuf)>,
    environment: Vec<(&'static str, String)>,
}

impl Guest {
    /// The guest of a storefront's games. When they reach Valve's steamclient,
    /// lsteamclient finds Valve's Linux steamclient in the runtime. Steam's
    /// engine drops a client whose pid is not a live macOS process: a runtime
    /// that carries steam-hostpid.so has it preloaded in every guest process,
    /// where it gives that pid to Valve's steamclient alone.
    fn of(config: &Config, steam_client: bool) -> Self {
        let mut guest = Self::default();
        if let Some((mono_dir, _)) = mono(config) {
            guest.binds.push((MONO_GUEST, mono_dir));
        }
        if let Some(fonts) = fonts(config) {
            guest.binds.push((FONTS, fonts.to_owned()));
        }
        if !steam_client {
            return guest;
        }
        guest.binds.push((STEAM, config.runtime.join("steam")));
        if let Some(workshop) = config
            .prefix
            .parent()
            .and_then(Path::parent)
            .and_then(Path::parent)
            .map(crate::steam::workshop::workshop_root)
            .filter(|path| path.is_dir())
        {
            let target = workshop.canonicalize().unwrap_or(workshop);
            guest.binds.push((WORKSHOP, target));
        }
        let libraries = config.runtime.join("guest");
        if libraries.join(HOST_PID).is_file() {
            guest.binds.push((LIBRARIES, libraries));
            guest
                .environment
                .push(("LD_PRELOAD", format!("{LIBRARIES}/{HOST_PID}")));
        }
        guest
    }
}

#[cfg(test)]
pub(super) mod tests;
