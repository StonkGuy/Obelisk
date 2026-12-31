//! A Windows game runs in Obelisk's Wine runtime, inside the prefix of its
//! installation. What a storefront adds, such as Steam's steam.exe helper or
//! the prerequisites it names, comes from that storefront's side, and is
//! translated here for the engine its Launch settings name, by that engine's
//! adapter.
use crate::{
    launch::Error,
    supervisor::{Target, architecture::Architecture},
};
use obelisk_core::{Platform, launch::LaunchTarget};
use serde::{Deserialize, Serialize};
use std::{
    collections::HashMap,
    ffi::OsStr,
    fs,
    path::{Path, PathBuf},
    process::{Child, Command, Stdio},
    thread,
    time::{Duration, Instant},
};

pub mod backups;
pub(crate) mod chromium;
mod fonts;
pub(crate) mod guard;
pub(crate) mod linux_engine;
pub(crate) mod macos;
pub(crate) mod prerequisites;
pub(crate) mod registry;
pub mod vcredist;

pub(crate) use macos::process::EpicRelaunch;

/// The Windows account every engine uses for its saves.
const USER: &str = "crossover";
/// A command that ends a game is stopped after this long: the Wine server it
/// talks to may be frozen with the game.
const QUIT_TIMEOUT: Duration = Duration::from_secs(10);

/// The Windows user profile inside `prefix`, where Auto-Cloud roots such as
/// AppData and Documents live.
pub fn profile(prefix: &Path) -> PathBuf {
    prefix.join("drive_c/users").join(USER)
}

/// How one Windows installation runs: the Wine runtime, the installation's
/// prefix, the log Wine writes while its game runs, and the launch settings
/// it runs with.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Config {
    pub runtime: PathBuf,
    pub prefix: PathBuf,
    pub log: PathBuf,
    pub settings: crate::launch_settings::Settings,
}

/// What runs a Windows game's Wine.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub enum Engine {
    /// Voile's Wine for macOS, under Rosetta.
    Rosetta,
    /// Voile's Wine for Linux, which voile-lkd's engine runs natively.
    #[default]
    Linux,
    /// Valve's Proton Experimental (Wine 11.0) built with Obelisk's Voile
    /// drivers, running natively under voile-lkd.
    ProtonExperimental,
    /// GloriousEggroll's Proton-GE (GE-Proton) built with Obelisk's Voile
    /// drivers, running natively under voile-lkd.
    ProtonGe,
    /// A Wine built for arm64 macOS, whose FEX runs only the game's x86 code;
    /// for the games whose Launch settings name it.
    Arm64,
}

/// The graphics backend that renders a Windows game's Direct3D 10 to 12
/// through Metal. dxgi is one per process, so a game has one: on DXMT, it has
/// no Direct3D 12.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub enum Graphics {
    /// DXMT: Direct3D 10 and 11. On the Linux engine, in Neptune's arm64
    /// render server.
    Dxmt,
    /// D3DMetal: Direct3D 11 and 12, for 64-bit programs only, so 32-bit
    /// games on Rosetta's Wine render through DXMT. On the Linux engine, in
    /// Neptune's Intel render server under Rosetta.
    D3DMetal,
}

impl Graphics {
    /// What renders on `engine` when neither the game's profile nor its
    /// player picks another backend.
    pub fn default_on(engine: Engine) -> Self {
        engine.adapter().facts().graphics
    }

    /// What renders `program` on `engine` when neither the game's profile
    /// nor its player picks another backend: the engine's default, unless
    /// that is DXMT and the program imports Direct3D 12 without Direct3D 11,
    /// as ELDEN RING does, since DXMT has no Direct3D 12.
    pub(crate) fn default_for(engine: Engine, program: Option<&crate::pe::Program>) -> Self {
        let imports = program.map(crate::pe::Program::imports).unwrap_or_default();
        let imported = |dll: &str| imports.iter().any(|import| import == dll);
        match Self::default_on(engine) {
            Self::Dxmt if imported("d3d12.dll") && !imported("d3d11.dll") => Self::D3DMetal,
            graphics => graphics,
        }
    }

    /// The name Wine, Neptune and Obelisk's reports know it by.
    pub fn name(self) -> &'static str {
        match self {
            Self::D3DMetal => "d3dmetal",
            Self::Dxmt => "dxmt",
        }
    }
}

/// What a game asks of D3DMetal on Rosetta's Wine. The Linux engine's render
/// servers take none of these.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct GraphicsOptions {
    /// Direct3D 12 offers DirectX Raytracing, as D3DMetal does by default.
    pub ray_tracing: bool,
}

impl Default for GraphicsOptions {
    fn default() -> Self {
        Self { ray_tracing: true }
    }
}

/// A Windows installation as what it runs with is kept: the folder its files
/// are in, and the name its Wine prefix and its Launch settings go by. A
/// storefront's installation goes by its folder's name, which names its
/// storefront and game; an Added program by its own, whatever folder holds
/// it.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Install<'a> {
    folder: &'a Path,
    /// None for a folder without a name, such as `/`, which keeps nothing.
    name: Option<&'a OsStr>,
    /// The engine it runs on whatever its Launch settings say, if any.
    engine: Option<Engine>,
}

impl<'a> Install<'a> {
    /// The installation in `folder`, named after it.
    pub fn new(folder: &'a Path) -> Self {
        Self {
            folder,
            name: folder.file_name(),
            engine: None,
        }
    }

    /// The installation in `folder`, named `name` apart from it.
    pub fn named(folder: &'a Path, name: &'a str) -> Self {
        Self {
            folder,
            name: Some(OsStr::new(name)),
            engine: None,
        }
    }

    /// It, on `engine` whatever its player or its profile choose, when there
    /// is one: an Added program its installer put in that engine's Wine
    /// prefix runs there.
    pub(crate) fn pinned(self, engine: Option<Engine>) -> Self {
        Self { engine, ..self }
    }

    /// The folder its files are in.
    pub fn folder(self) -> &'a Path {
        self.folder
    }

    /// The name its Wine prefix and Launch settings go by.
    pub(crate) fn name(self) -> Option<&'a OsStr> {
        self.name
    }

    /// The engine it is pinned to, if any.
    pub(crate) fn engine(self) -> Option<Engine> {
        self.engine
    }
}

/// The Wine prefix of the Windows installation `install`, named as it is.
pub fn prefix(prefixes: &Path, install: Install<'_>) -> Result<PathBuf, Error> {
    let name = install.name().ok_or(Error::NotExecutable)?;
    Ok(prefixes.join(name))
}

impl Config {
    /// The adapter of the engine its Launch settings name. It is derived on
    /// each call, never kept: a configuration crosses to its Game session as
    /// JSON.
    fn adapter(&self) -> &'static dyn Adapter {
        self.settings.engine.adapter()
    }

    /// What starting the game asks of the Mac: `Intel` asks for Rosetta.
    pub(crate) fn architecture(&self) -> Architecture {
        self.adapter().architecture(&self.settings)
    }

    /// Whether the runtime's Wine has the Windows library `name` built in,
    /// such as the one a storefront's games cannot start without and that an
    /// older Voile release lacks.
    pub(crate) fn has_library(&self, name: &str) -> bool {
        self.adapter().libraries(self).join(name).is_file()
    }

    /// How long the engine's launcher gets on a Force Quit to stop its own
    /// servers before it is killed; none when it has none.
    pub(crate) fn launcher_grace(&self) -> Option<Duration> {
        self.adapter().facts().launcher_grace
    }

    /// The gamepad service the game's supervisor runs while the game does;
    /// none when the engine's launcher starts its own.
    pub(crate) fn input_service(&self) -> Option<PathBuf> {
        self.adapter()
            .facts()
            .input_service
            .map(|path| self.runtime.join(path))
    }

    /// Wine's `own` DLL overrides, then the profile's.
    fn with_profile_overrides(&self, own: &str) -> String {
        std::iter::once(own.to_owned())
            .chain(self.profile_overrides())
            .collect::<Vec<_>>()
            .join(";")
    }

    /// The profile's DLL overrides, each as `WINEDLLOVERRIDES` spells it.
    fn profile_overrides(&self) -> impl Iterator<Item = String> + '_ {
        self.settings
            .dll_overrides
            .iter()
            .map(|(dll, mode)| format!("{dll}={mode}"))
    }

    /// Wine's errors, unless a development runtime's `winedebug` file names
    /// other channels, such as `+steamclient`.
    fn debug_channels(&self) -> String {
        fs::read_to_string(self.runtime.join("winedebug"))
            .ok()
            .and_then(|channels| channels.lines().next().map(str::to_owned))
            .filter(|channels| !channels.is_empty())
            .unwrap_or_else(|| "err+all,fixme-all".into())
    }

    /// The line the game's log starts with: how Obelisk runs it, for whoever
    /// reads the log, such as a bug report's reader. Of the arguments, only
    /// those its player adds: a storefront's may carry credentials.
    pub(crate) fn log_header(&self) -> String {
        let graphics = match self.settings.compatibility {
            true => "wined3d",
            false => self.settings.graphics.name(),
        };
        let mut header = format!(
            "obelisk: engine={} graphics={graphics}",
            self.adapter().facts().name,
        );
        let ray_tracing = self
            .settings
            .takes(crate::launch_settings::GraphicsOption::RayTracing);
        if ray_tracing {
            let state = if self.settings.options.ray_tracing {
                "on"
            } else {
                "off"
            };
            header.push_str(&format!(" ray_tracing={state}"));
        }
        if self.settings.render_percent != crate::launch_settings::FULL_RENDER_PERCENT {
            header.push_str(&format!(" render_percent={}", self.settings.render_percent));
        }
        if self.settings.metalfx_spatial {
            header.push_str(" metalfx_spatial=on");
        }
        if self.settings.dlss_metalfx {
            header.push_str(" dlss_metalfx=on");
        }
        if self.settings.metalfx_framegen {
            header.push_str(" metalfx_framegen=on");
        }
        if self.settings.voice_processing {
            header.push_str(" voice_processing=on");
        }
        if self.settings.low_latency {
            header.push_str(" low_latency=on");
        }
        if self.settings.emulate_modes {
            header.push_str(" emulate_modes=on");
        }
        if self.settings.scroll_percent != crate::launch_settings::NORMAL_SCROLL_PERCENT {
            header.push_str(&format!(" scroll_percent={}", self.settings.scroll_percent));
        }
        if !self.settings.game_mode {
            header.push_str(" game_mode=off");
        }
        if let Some(cap) = self.settings.frame_cap {
            header.push_str(&format!(" frame_cap={cap}"));
        }
        if self.settings.vr_mode.is_enabled() {
            header.push_str(&format!(" vr={}", self.settings.vr_mode.name()));
        }
        // Only a development runtime has no manifest.
        let voile = crate::voile::release_of(&self.runtime);
        header.push_str(&format!(
            " voile={}",
            voile.as_deref().unwrap_or("development")
        ));
        if !self.settings.variables.is_empty() {
            let variables: Vec<_> = self
                .settings
                .variables
                .iter()
                .map(|(name, value)| format!("{name}={value}"))
                .collect();
            header.push_str(&format!(" variables={}", typed(&variables)));
        }
        if !self.settings.dll_overrides.is_empty() {
            let overrides: Vec<_> = self.profile_overrides().collect();
            header.push_str(&format!(" dll_overrides={}", overrides.join(";")));
        }
        if !self.settings.arguments.is_empty() {
            header.push_str(&format!(" arguments={}", typed(&self.settings.arguments)));
        }
        header.push('\n');
        header
    }
}

/// One engine's side of a Windows game: where it keeps an installation's
/// prefix and its runtime, how it readies the prefix and starts the game
/// there, and how what runs there ends. The two macOS engines share an
/// adapter. The Linux engine supplies its own.
trait Adapter {
    /// What the engine is, whatever the game.
    fn facts(&self) -> &'static Facts;
    /// What starting a game its launch `settings` run asks of the Mac:
    /// `Intel` when any of what runs it is an Intel program, which Rosetta
    /// translates.
    fn architecture(&self, settings: &crate::launch_settings::Settings) -> Architecture;
    /// Its runtime among Voile's in `voile`, once installed.
    fn runtime(&self, voile: &Path) -> Option<PathBuf>;
    /// Where the runtime's Wine keeps the 64-bit Windows libraries it has
    /// built in.
    fn libraries(&self, config: &Config) -> PathBuf;
    /// Its prefix of the installation whose Rosetta prefix is `rosetta`.
    fn prefix(&self, rosetta: &Path) -> Result<PathBuf, Error>;
    /// Readies config's prefix for a game whose program is already checked:
    /// creates or updates it, has `storefront` furnish it, then makes the
    /// log's folder. Fails with WineUnavailable before the prefix is created.
    fn ready(
        &self,
        config: &Config,
        locations: &crate::Locations,
        install: &Path,
        storefront: &dyn Furnisher,
    ) -> Result<(), Error>;
    /// How `program`, checked inside `game.install`, starts with
    /// `launched`'s arguments and working directory, behind the storefront's
    /// helper, with `environment`, the Game session's own, and reads what
    /// that session shares with it.
    #[allow(clippy::too_many_arguments)]
    fn target(
        &self,
        config: &Config,
        game: &Game<'_>,
        launched: &LaunchTarget,
        program: Program,
        additions: Additions,
        environment: HashMap<String, String>,
        shared: Option<&Shared<'_>>,
    ) -> Result<Target, Error>;
    /// A file the game reads, in a private folder that lives as long as the
    /// returned TempDir, and its Windows path.
    fn private_file(
        &self,
        config: &Config,
        name: &str,
        bytes: &[u8],
    ) -> Result<(tempfile::TempDir, String), Error>;
    /// The command asking the game to close its windows, if it can be asked.
    /// `environment` is the game's own, `pid` its launch helper's.
    fn quit_command(
        &self,
        config: &Config,
        environment: &HashMap<String, String>,
        program: Option<&Path>,
        pid: u32,
    ) -> Option<Command>;
    /// The command ending every process of the prefix at once; none when
    /// they follow the engine's launcher, which the session ends.
    fn end_command(&self, config: &Config) -> Option<Command>;
    /// The folders whose files only this game's processes use, given its
    /// environment and, once spawned, its launch helper's `pid`.
    fn private_folders(
        &self,
        config: &Config,
        environment: &HashMap<String, String>,
        pid: Option<u32>,
    ) -> Vec<PathBuf>;
    /// Deletes `prefix`, its prefix of an uninstalled installation. A missing
    /// one is already gone; a link in its place is never followed.
    fn remove(
        &self,
        locations: &crate::Locations,
        prefix: &Path,
    ) -> Result<(), obelisk_core::installation::RemovalFailure>;
}

/// What an engine is, whatever the game it runs.
struct Facts {
    /// How the game's log names it.
    name: &'static str,
    /// The gamepad service its supervisor runs while the game does, inside
    /// its runtime; none when the engine's launcher starts its own.
    input_service: Option<&'static str>,
    /// What renders its games when neither the game's profile nor its player
    /// picks another backend.
    graphics: Graphics,
    /// How long its launcher gets on a Force Quit to stop its own servers
    /// before it is killed; none when it has none.
    launcher_grace: Option<Duration>,
    /// The variables and DLL overrides its Wine gets from Obelisk.
    reserved: Reserved,
    /// The Windows programs its Wine runs.
    programs: Programs,
}

/// The Windows programs an engine's Wine runs.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Programs {
    /// 32-bit and 64-bit ones, and .NET ones through Wine Mono.
    All,
    /// Native 32-bit (WoW64) and 64-bit Windows programs, skipping .NET
    /// launchers in favor of a game's Easy Anti-Cheat bootstrapper.
    Native,
}

/// Names Obelisk sets in an engine's Wine. A profile could still replace one
/// for its game; the profiles table sets none, and a table that does loses
/// that game.
#[derive(Clone, Copy)]
pub(crate) struct Reserved {
    pub variables: &'static [&'static str],
    pub dlls: &'static [&'static str],
}

/// What a storefront adds to its games' launches, as an engine reads it.
#[derive(Clone, Copy)]
struct Additions {
    /// `Storefront::HELPER`.
    helper: Option<&'static str>,
    /// `Storefront::PASSED`.
    passed: &'static [&'static str],
    /// `Storefront::STEAM_CLIENT`.
    steam_client: bool,
}

impl Additions {
    fn of<S: Storefront>() -> Self {
        Self {
            helper: S::HELPER,
            passed: S::PASSED,
            steam_client: S::STEAM_CLIENT,
        }
    }
}

/// A storefront as an engine readies a prefix for it, whatever its type.
/// Its methods are named apart from `Storefront`'s: with both traits in
/// scope, a call on a concrete storefront would be ambiguous.
trait Furnisher {
    /// What it adds to its games' launches.
    fn additions(&self) -> Additions;
    /// `Storefront::furnish`.
    fn furnish_prefix(&self, config: &Config) -> Result<(), Error>;
    /// `Storefront::prerequisites`.
    fn prerequisites_to_run(&self) -> Result<Vec<Prerequisite>, Error>;
}

impl<S: Storefront> Furnisher for S {
    fn additions(&self) -> Additions {
        Additions::of::<S>()
    }
    fn furnish_prefix(&self, config: &Config) -> Result<(), Error> {
        Storefront::furnish(self, config)
    }
    fn prerequisites_to_run(&self) -> Result<Vec<Prerequisite>, Error> {
        Storefront::prerequisites(self)
    }
}

impl Engine {
    /// The adapter that runs this engine's games.
    fn adapter(self) -> &'static dyn Adapter {
        match self {
            Self::Rosetta => &macos::MacWine::Rosetta,
            Self::Linux => &linux_engine::LinuxEngine,
            Self::ProtonExperimental => &linux_engine::ProtonExperimentalEngine,
            Self::ProtonGe => &linux_engine::ProtonGeEngine,
            Self::Arm64 => &macos::MacWine::Arm64,
        }
    }

    /// The Wine prefix this engine keeps of the Windows installation
    /// `install`, among `prefixes`.
    pub(crate) fn prefix(self, prefixes: &Path, install: Install<'_>) -> Result<PathBuf, Error> {
        self.adapter().prefix(&prefix(prefixes, install)?)
    }

    /// The optional Mach9 engine runs only where Voile supplies it.
    pub(crate) fn arm64_available(library: &Path) -> bool {
        Self::Arm64
            .adapter()
            .runtime(&crate::Locations::voile(library))
            .is_some()
    }

    /// The names Obelisk sets in this engine's Wine.
    pub(crate) fn reserved(self) -> &'static Reserved {
        &self.adapter().facts().reserved
    }

    /// Whether this engine's Wine runs the Windows program at `path`. A file
    /// that is no Windows program is left to the launch to refuse.
    pub(crate) fn runs(self, path: &Path) -> bool {
        match self.adapter().facts().programs {
            Programs::All => true,
            Programs::Native => crate::pe::Program::open(path).is_none_or(|program| {
                program.machine().runs_in_wine() && !program.is_dotnet()
            }),
        }
    }
}

/// What one storefront adds to the prefix of its Windows installations, and
/// to the games that start there.
pub trait Storefront {
    /// The Windows program its games start behind, given the game's program
    /// and arguments, such as Steam's steam.exe.
    const HELPER: Option<&'static str> = None;
    /// Variables its games read that exist only once their Game session
    /// starts them, such as the Steam host's ports.
    const PASSED: &'static [&'static str] = &[];
    /// Whether its games reach Valve's steamclient through lsteamclient.
    const STEAM_CLIENT: bool = false;
    /// Whether its installations keep their programs sealed, as an Xbox
    /// package does: encrypted on disk, where they read as no Windows
    /// program, and opened for a Game session alone, which shares their
    /// plain bytes with its game's Wine.
    const SEALED: bool = false;
    /// The programs it names to run once in a prefix before a game first
    /// starts, in order.
    fn prerequisites(&self) -> Result<Vec<Prerequisite>, Error>;
    /// Places its own files in the prefix, before any prerequisite runs.
    fn furnish(&self, _config: &Config) -> Result<(), Error> {
        Ok(())
    }
}

/// A storefront's Windows game as Wine starts it: its installation's folder
/// and its name in the store.
pub(crate) struct Game<'a> {
    pub install: &'a Path,
    pub title: &'a str,
}

/// Readies the prefix of the Windows installation in `install` to start
/// `target`: the game must be a Windows program inside the installation; then
/// its engine readies the prefix. Nothing touches the prefix for a game that
/// cannot start.
pub(crate) fn prepare<S: Storefront>(
    config: &Config,
    locations: &crate::Locations,
    install: &Path,
    target: &LaunchTarget,
    storefront: &S,
) -> Result<(), Error> {
    program(install, target, S::SEALED)?;
    if !S::SEALED {
        crate::files::clean_apple_double_on_external_volume(install, &locations.library);
    }
    config.adapter().ready(config, locations, install, storefront)?;
    if install.join("VRChat.exe").is_file() {
        bridge_vrchat_sdk_data(&config.prefix);
        bridge_vrchat_pictures(&locations.home, &config.prefix);
    }
    Ok(())
}

/// Bridges macOS Unity VRChat SDK "Build & Test" directories
/// (`~/Library/Application Support/VRChat/VRChat/{Avatars,Worlds}`) into the active
/// VRChat Wine prefix so compiled `.vrca` / `.vrcw` test bundles are immediately
/// detected by VRChat inside both Rosetta Wine and Voile's Linux Engine (`voile-lkd`).
///
/// The real directories live inside the Wine prefix (visible in the Linux Engine's
/// virtualized rootfs) while macOS points to them via symlinks. Any pre-existing files
/// in the macOS folder are copied into the prefix before symlinking.
fn bridge_vrchat_sdk_data(prefix: &Path) {
    let Ok(home_dir) = std::env::var("HOME") else {
        return;
    };
    let mac_root = PathBuf::from(home_dir).join("Library/Application Support/VRChat/VRChat");
    let prefix_root = profile(prefix).join("AppData/LocalLow/VRChat/VRChat");
    let _ = bridge_vrchat_sdk_dirs(&mac_root, &prefix_root);
}

fn bridge_vrchat_sdk_dirs(mac_root: &Path, prefix_root: &Path) -> std::io::Result<()> {
    fs::create_dir_all(mac_root)?;
    for sub in ["Avatars", "Worlds"] {
        let prefix_dir = prefix_root.join(sub);
        let mac_link = mac_root.join(sub);
        fs::create_dir_all(&prefix_dir)?;

        match fs::symlink_metadata(&mac_link) {
            Ok(meta) if meta.file_type().is_symlink() => {
                if fs::read_link(&mac_link).ok().as_deref() == Some(prefix_dir.as_path()) {
                    continue;
                }
                let _ = fs::remove_file(&mac_link);
            }
            Ok(meta) if meta.is_dir() => {
                if let Ok(entries) = fs::read_dir(&mac_link) {
                    for entry in entries.flatten() {
                        let dest = prefix_dir.join(entry.file_name());
                        if !dest.exists() {
                            let src = entry.path();
                            if src.is_file() {
                                let _ = fs::copy(&src, &dest);
                            }
                        }
                    }
                }
                let _ = fs::remove_dir_all(&mac_link);
            }
            Ok(_) => {
                let _ = fs::remove_file(&mac_link);
            }
            Err(_) => {}
        }
        #[cfg(unix)]
        let _ = std::os::unix::fs::symlink(&prefix_dir, &mac_link);
    }
    Ok(())
}

/// Bridges macOS `~/Pictures/VRChat` to the active VRChat Wine prefix's
/// `Pictures/VRChat` folder so in-game VRChat photos immediately appear in
/// `~/Pictures/VRChat` on both Wine (macOS) and Voile's Linux Engine.
///
/// The real directory lives inside the Wine prefix (accessible inside the
/// Linux Engine's virtualized rootfs) while `~/Pictures/VRChat` symlinks to it.
/// Any pre-existing photos in a real `~/Pictures/VRChat` folder (or a previous
/// engine prefix when switching engines) are merged non-destructively into the
/// active prefix first.
fn bridge_vrchat_pictures(home: &Path, prefix: &Path) {
    let mac_link = home.join("Pictures/VRChat");
    let prefix_dir = profile(prefix).join("Pictures/VRChat");
    let _ = bridge_vrchat_pictures_dir(&mac_link, &prefix_dir);
}

fn bridge_vrchat_pictures_dir(mac_link: &Path, prefix_dir: &Path) -> std::io::Result<()> {
    fs::create_dir_all(prefix_dir)?;
    if let Some(parent) = mac_link.parent() {
        fs::create_dir_all(parent)?;
    }

    match fs::symlink_metadata(mac_link) {
        Ok(meta) if meta.file_type().is_symlink() => {
            if let Ok(old_target) = fs::read_link(mac_link) {
                if old_target == prefix_dir {
                    return Ok(());
                }
                if old_target.is_dir() {
                    let _ = copy_tree_missing(&old_target, prefix_dir);
                }
            }
            fs::remove_file(mac_link)?;
        }
        Ok(meta) if meta.is_dir() => {
            // Only replace the real directory if every existing photo copies cleanly.
            copy_tree_missing(mac_link, prefix_dir)?;
            fs::remove_dir_all(mac_link)?;
        }
        Ok(_) => {
            // Never overwrite an unexpected regular file at `~/Pictures/VRChat`.
            return Ok(());
        }
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
        Err(error) => return Err(error),
    }

    #[cfg(unix)]
    std::os::unix::fs::symlink(prefix_dir, mac_link)?;
    Ok(())
}

/// If `~/Pictures/VRChat` is a symlink pointing inside `prefix`, materializes
/// those photos back into a real `~/Pictures/VRChat` directory before `prefix`
/// is deleted (e.g. when uninstalling VRChat) so user photos are never lost.
fn preserve_vrchat_pictures_before_removal(home: &Path, prefix: &Path) {
    let mac_link = home.join("Pictures/VRChat");
    let Ok(meta) = fs::symlink_metadata(&mac_link) else {
        return;
    };
    if !meta.file_type().is_symlink() {
        return;
    }
    let Ok(target) = fs::read_link(&mac_link) else {
        return;
    };
    let points_into_prefix = target.starts_with(prefix)
        || match (fs::canonicalize(&target), fs::canonicalize(prefix)) {
            (Ok(canon_target), Ok(canon_prefix)) => canon_target.starts_with(&canon_prefix),
            _ => false,
        };
    if !points_into_prefix || !target.is_dir() {
        return;
    }
    let Some(parent) = mac_link.parent() else {
        return;
    };
    let staging = parent.join(format!(".VRChat-preserve-{}", std::process::id()));
    let _ = fs::remove_dir_all(&staging);
    let moved = fs::rename(&target, &staging)
        .or_else(|_| copy_tree_missing(&target, &staging))
        .is_ok();
    if moved && fs::remove_file(&mac_link).is_ok() {
        let _ = fs::rename(&staging, &mac_link);
    } else {
        let _ = fs::remove_dir_all(&staging);
    }
}

/// Recursively copies regular files from `src` into `dst` without overwriting
/// existing files or following symlinks.
fn copy_tree_missing(src: &Path, dst: &Path) -> std::io::Result<()> {
    fs::create_dir_all(dst)?;
    let mut stack = vec![(src.to_path_buf(), dst.to_path_buf())];
    while let Some((src_dir, dst_dir)) = stack.pop() {
        for entry in fs::read_dir(&src_dir)? {
            let entry = entry?;
            let file_type = entry.file_type()?;
            let child_dst = dst_dir.join(entry.file_name());
            if file_type.is_dir() {
                fs::create_dir_all(&child_dst)?;
                stack.push((entry.path(), child_dst));
            } else if file_type.is_file() && !child_dst.exists() {
                fs::copy(entry.path(), &child_dst)?;
            }
        }
    }
    Ok(())
}

/// Maximum age (in seconds) of a one-shot VRChat SDK World Build & Test launch
/// request written by Obelisk's macOS Unity client shim.
const VRCHAT_SDK_PENDING_MAX_AGE_SECS: u64 = 120;

#[derive(Debug, Deserialize)]
struct VrchatSdkPendingLaunch {
    created_at_unix: u64,
    arguments: Vec<String>,
}

/// Consumes a fresh one-shot VRChat SDK World Build & Test launch request (if
/// present), translates any macOS `url=file:///...` `.vrcw` path into the
/// corresponding Wine prefix `C:/users/.../VRChat/VRChat/Worlds/...` URI so
/// `VRChat.exe` can load it inside both Voile's Linux Engine and Rosetta Wine,
/// and appends the SDK arguments to `arguments`.
fn apply_vrchat_sdk_launch_args(prefix: &Path, arguments: &mut Vec<String>) {
    let Ok(home_dir) = std::env::var("HOME") else {
        return;
    };
    let pending_path = PathBuf::from(home_dir)
        .join("Library/Application Support/com.zagrios.obelisk/vrchat-sdk/pending-launch.json");
    let now_unix = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0);
    apply_vrchat_sdk_launch_args_from_file(&pending_path, prefix, arguments, now_unix);
}

fn apply_vrchat_sdk_launch_args_from_file(
    pending_path: &Path,
    prefix: &Path,
    arguments: &mut Vec<String>,
    now_unix: u64,
) {
    let Ok(raw) = fs::read_to_string(pending_path) else {
        return;
    };
    // Always consume the one-shot file so future normal launches never replay it.
    let _ = fs::remove_file(pending_path);

    let Ok(pending) = serde_json::from_str::<VrchatSdkPendingLaunch>(&raw) else {
        return;
    };
    if now_unix.saturating_sub(pending.created_at_unix) > VRCHAT_SDK_PENDING_MAX_AGE_SECS {
        return;
    }

    let worlds_dir = profile(prefix).join("AppData/LocalLow/VRChat/VRChat/Worlds");
    let _ = fs::create_dir_all(&worlds_dir);

    for arg in pending.arguments {
        let trimmed = arg.trim();
        if trimmed.is_empty() {
            continue;
        }
        let rewritten = rewrite_vrchat_world_url_arg(trimmed, &worlds_dir);
        if rewritten.eq_ignore_ascii_case("--no-vr")
            && arguments
                .iter()
                .any(|existing| existing.eq_ignore_ascii_case("--no-vr"))
        {
            continue;
        }
        arguments.push(rewritten);
    }
}

/// Translates a `--url=create?...&url=file:///...` argument generated by Unity
/// on macOS so `VRChat.exe` inside Wine / Voile's Linux Engine reads the `.vrcw`
/// from `C:/users/crossover/AppData/LocalLow/VRChat/VRChat/Worlds/<file>`.
fn rewrite_vrchat_world_url_arg(arg: &str, worlds_dir: &Path) -> String {
    let lower = arg.to_ascii_lowercase();
    if !lower.starts_with("--url=") {
        return arg.to_owned();
    }
    let Some(marker_pos) = lower.find("url=file:///") else {
        return arg.to_owned();
    };
    let value_start = marker_pos + "url=file:///".len();
    let value_end = arg[value_start..]
        .find('&')
        .map(|offset| value_start + offset)
        .unwrap_or(arg.len());
    let encoded_path = &arg[value_start..value_end];
    if encoded_path.is_empty() {
        return arg.to_owned();
    }

    let mut decoded = percent_decode(encoded_path);
    // Already a Windows drive path (e.g. C:/... or C:\...): keep as-is.
    if decoded.len() >= 2 && decoded.as_bytes()[0].is_ascii_alphabetic() && decoded.as_bytes()[1] == b':' {
        return arg.to_owned();
    }
    if !decoded.starts_with('/') {
        let with_slash = format!("/{decoded}");
        if Path::new(&with_slash).exists() {
            decoded = with_slash;
        }
    }

    let source = PathBuf::from(&decoded);
    let filename = source
        .file_name()
        .and_then(|n| n.to_str())
        .filter(|n| !n.is_empty())
        .unwrap_or("BuildAndTest.vrcw")
        .to_owned();

    let dest = worlds_dir.join(&filename);
    if source.is_file() {
        let same_file = match (fs::canonicalize(&source), fs::canonicalize(&dest)) {
            (Ok(a), Ok(b)) => a == b,
            _ => false,
        };
        if !same_file {
            let _ = fs::create_dir_all(worlds_dir);
            let _ = fs::copy(&source, &dest);
        }
    }

    let windows_path = format!(
        "C:/users/{USER}/AppData/LocalLow/VRChat/VRChat/Worlds/{filename}"
    );
    let encoded_windows = percent_encode_unity_url(&windows_path);
    let mut result = String::with_capacity(arg.len() + encoded_windows.len());
    result.push_str(&arg[..value_start]);
    result.push_str(&encoded_windows);
    result.push_str(&arg[value_end..]);
    result
}

fn percent_decode(input: &str) -> String {
    let bytes = input.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' && i + 2 < bytes.len() {
            if let (Some(hi), Some(lo)) = (hex_val(bytes[i + 1]), hex_val(bytes[i + 2])) {
                out.push((hi << 4) | lo);
                i += 3;
                continue;
            }
        } else if bytes[i] == b'+' {
            out.push(b' ');
            i += 1;
            continue;
        }
        out.push(bytes[i]);
        i += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

fn hex_val(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b - b'0'),
        b'a'..=b'f' => Some(b - b'a' + 10),
        b'A'..=b'F' => Some(b - b'A' + 10),
        _ => None,
    }
}

/// Encodes a Windows path identically to Unity's
/// `UnityWebRequest.EscapeURL(path).Replace("+", "%20")`.
fn percent_encode_unity_url(input: &str) -> String {
    let mut out = String::with_capacity(input.len() * 2);
    for &b in input.as_bytes() {
        if b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.' | b'~') {
            out.push(b as char);
        } else {
            out.push_str(&format!("%{b:02X}"));
        }
    }
    out
}

/// What a Game session shares with its game's Wine while the game runs: a
/// private folder on the Mac's disk, and the variables that tell that Wine's
/// unix side where to read. Rosetta's Wine reads the folder where it is; the
/// Linux engine's guest, which cannot see the Mac's disk, at a place of its
/// own.
pub(crate) struct Shared<'a> {
    pub folder: &'a Path,
    /// Variables that each name a path inside the folder.
    pub paths: &'a [(&'static str, &'a Path)],
    /// Variables that name the game's installation.
    pub installation: &'a [&'static str],
}

/// The game `target` names, or the program its launch settings start
/// instead, that Wine starts in the prefix with `environment` and Wine's own
/// settings, as S completes it, logging to the installation's log. `shared`
/// is what its Game session shares with that Wine, if anything.
pub(crate) fn target<S: Storefront>(
    config: &Config,
    game: &Game<'_>,
    target: &LaunchTarget,
    environment: HashMap<String, String>,
    shared: Option<&Shared<'_>>,
) -> Result<Target, Error> {
    let mut launched = config.settings.started(game.install, target);
    if game.install.join("VRChat.exe").is_file() {
        apply_vrchat_sdk_launch_args(&config.prefix, &mut launched.arguments);
    }
    let program = program(game.install, &launched, S::SEALED)?;
    config.adapter().target(
        config,
        game,
        &launched,
        program,
        Additions::of::<S>(),
        environment,
        shared,
    )
}

/// A file the game reads, in a private folder that lives as long as the
/// returned TempDir, and its Windows path. Rosetta's Wine reads it on the
/// Mac's disk, through its Z: drive; the engine's guest, which cannot see
/// that disk, in the prefix's C: drive.
pub(crate) fn private_file(
    config: &Config,
    name: &str,
    bytes: &[u8],
) -> Result<(tempfile::TempDir, String), Error> {
    config.adapter().private_file(config, name, bytes)
}

/// What Wine starts of an installation, checked inside it.
#[derive(Clone, Debug, PartialEq, Eq)]
enum Program {
    /// A Windows program.
    Executable(PathBuf),
    /// A Windows Installer package, which Windows Installer installs.
    Package(PathBuf),
}

/// The Windows program or package `target` names, when it is one inside
/// `install`. A `sealed` program is a file there, which reads as a program
/// only once its Game session opened it.
fn program(install: &Path, target: &LaunchTarget, sealed: bool) -> Result<Program, Error> {
    let root = install.canonicalize()?;
    let executable = Path::new(&target.executable)
        .canonicalize()
        .map_err(|_| Error::NotExecutable)?;
    if !executable.starts_with(&root) {
        return Err(Error::NotExecutable);
    }
    if sealed {
        return match executable.is_file() {
            true => Ok(Program::Executable(executable)),
            false => Err(Error::NotExecutable),
        };
    }
    if crate::pe::Program::open(&executable).is_some() {
        Ok(Program::Executable(executable))
    } else if crate::msi::Package::open(&executable).is_some() {
        Ok(Program::Package(executable))
    } else {
        Err(Error::NotExecutable)
    }
}

/// A program run once in a prefix before its game starts, such as a DirectX
/// installer. Storefronts name them: Steam in install scripts, Epic in its
/// manifests.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Prerequisite {
    /// A prefix runs each id once.
    pub id: String,
    /// Run in order, each with its Windows command line.
    pub programs: Vec<(PathBuf, String)>,
}

/// Where `path` is inside a prefix of Rosetta's Wine, whose Z: drive is the
/// Mac's root.
pub(crate) fn windows_path(path: &Path) -> String {
    format!("Z:{}", path.to_string_lossy().replace('/', "\\"))
}

/// One Windows installation: its game runs in Wine, in the installation's own
/// prefix, where its saves live too. The prefix is readied before each launch
/// and goes when the installation is uninstalled.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Installation {
    install: PathBuf,
    prefix: PathBuf,
    /// Where Wine logs while its game runs.
    log: PathBuf,
    settings: crate::launch_settings::Settings,
    /// The oldest Voile release its game runs in, as its profile says.
    minimum_voile: Option<&'static str>,
}

/// Toggle file in Obelisk's library folder written by Settings -> Storage ->
/// "Turn off extra logging".
pub(crate) const QUIET_LOGGING_FILE: &str = "quiet-logging.txt";

/// Returns `true` when "Turn off extra logging" is enabled in Settings -> Storage.
/// Defaults to `true` when `<library>/quiet-logging.txt` is absent and turns off
/// only when explicitly written as `0`/`false`/`off`.
pub(crate) fn extra_logging_disabled(library: &Path) -> bool {
    let Ok(text) = fs::read_to_string(library.join(QUIET_LOGGING_FILE)) else {
        return true;
    };
    let trimmed = text.trim();
    !(trimmed == "0"
        || trimmed.eq_ignore_ascii_case("false")
        || trimmed.eq_ignore_ascii_case("off"))
}

impl Installation {
    /// The Windows installation `install` of `game`, run as
    /// `launch_settings` say, resolved once for this launch.
    pub(crate) fn new(
        locations: &crate::Locations,
        game: crate::profile::Game<'_>,
        install: Install<'_>,
        launch_settings: crate::launch_settings::View,
    ) -> Result<Self, Error> {
        let mut settings = launch_settings.settings;
        if settings.vr_mode == crate::vr::VrMode::Auto
            && !crate::vr::is_renderer_active(&locations.vr_data)
        {
            settings.vr_mode = crate::vr::VrMode::Off;
        }
        settings.vr_headless = settings.vr_mode.is_enabled()
            && crate::vr::hide_desktop_window_in_vr(&locations.vr_data);
        settings.vr_dxmt_msaa_discard = settings.vr_mode.is_enabled()
            && crate::vr::dxmt_msaa_discard_in_vr(&locations.vr_data);
        settings.extra_logging_disabled = extra_logging_disabled(&locations.library);
        Ok(Self {
            install: install.folder().to_owned(),
            prefix: settings.engine.prefix(&locations.wine_prefixes, install)?,
            log: log(locations, game),
            settings,
            minimum_voile: launch_settings.minimum_voile,
        })
    }

    /// The oldest Voile release its game runs in: its launch waits for one
    /// when an older one is in place.
    pub(crate) fn minimum_voile(&self) -> Option<&'static str> {
        self.minimum_voile
    }

    pub(crate) fn requirement(&self) -> crate::voile::Requirement {
        crate::voile::Requirement {
            engine: self.settings.engine,
            minimum: self.minimum_voile(),
        }
    }

    /// The Windows machine the installation runs in.
    pub fn prefix(&self) -> &Path {
        &self.prefix
    }

    /// What starting its game asks of the Mac, as its launch settings say:
    /// `Intel` asks for Rosetta, before its prefix is readied too.
    pub(crate) fn architecture(&self) -> Architecture {
        let settings = &self.settings;
        settings.engine.adapter().architecture(settings)
    }

    /// Readies the prefix, with `storefront`'s additions, to start `target`
    /// or the program the game's profile names instead, and returns how its
    /// game runs. D3DMetal is translated before a game that renders with it
    /// starts.
    pub fn ready<S: Storefront>(
        &self,
        locations: &crate::Locations,
        target: &LaunchTarget,
        storefront: &S,
    ) -> Result<Config, Error> {
        let mut config = self.runtime(locations)?;
        let target = config.settings.prepare(&self.install, target);
        prepare(&config, locations, &self.install, &target, storefront)?;
        Ok(config)
    }

    /// How its game runs, once Voile is installed.
    fn runtime(&self, locations: &crate::Locations) -> Result<Config, Error> {
        let runtime = self.settings.engine.adapter().runtime(&locations.voile);
        Ok(Config {
            runtime: runtime.ok_or(Error::WineUnavailable)?,
            prefix: self.prefix.clone(),
            log: self.log.clone(),
            settings: self.settings.clone(),
        })
    }
}

/// Forgets the prerequisites `forget` picks among those any prefix of the
/// Windows installation in `install` ran: they run again at the next launch.
pub(crate) fn forget_prerequisites(
    locations: &crate::Locations,
    install: Install<'_>,
    forget: impl Fn(&str) -> bool,
) -> std::io::Result<()> {
    let Ok(rosetta) = prefix(&locations.wine_prefixes, install) else {
        return Ok(());
    };
    for engine in [
        Engine::Rosetta,
        Engine::Arm64,
        Engine::Linux,
        Engine::ProtonExperimental,
        Engine::ProtonGe,
    ] {
        if let Ok(prefix) = engine.adapter().prefix(&rosetta) {
            prerequisites::forget(&prefix, &forget)?;
        }
    }
    Ok(())
}

/// Deletes the prefixes of the uninstalled Windows installation `install`,
/// as Steam deletes a Proton prefix, and its launch settings. All engines'
/// prefixes go, whichever ran the game last. A missing prefix is already gone; a link in
/// its place is never followed. None when it can have no prefix.
pub(crate) fn remove(
    locations: &crate::Locations,
    install: Install<'_>,
) -> Option<Result<(), obelisk_core::installation::RemovalFailure>> {
    let rosetta = prefix(&locations.wine_prefixes, install).ok()?;
    Some(remove_prefixes(locations, install, &rosetta))
}

/// Deletes every engine's prefix of the installation `install`, whose
/// Rosetta prefix is `rosetta`, then its launch settings.
fn remove_prefixes(
    locations: &crate::Locations,
    install: Install<'_>,
    rosetta: &Path,
) -> Result<(), obelisk_core::installation::RemovalFailure> {
    use obelisk_core::installation::RemovalFailure;
    for engine in [
        Engine::Linux,
        Engine::ProtonExperimental,
        Engine::ProtonGe,
        Engine::Arm64,
        Engine::Rosetta,
    ] {
        let adapter = engine.adapter();
        let prefix = adapter
            .prefix(rosetta)
            .map_err(|_| RemovalFailure::Unsafe(rosetta.to_owned()))?;
        let _ = backups::backup_prefix_saves(&locations.library, &prefix);
        preserve_vrchat_pictures_before_removal(&locations.home, &prefix);
        adapter.remove(locations, &prefix)?;
    }
    crate::launch_settings::remove(&locations.library, install)?;
    Ok(())
}

/// Where Wine logs `game`: in its storefront's diagnostics folder.
fn log(locations: &crate::Locations, game: crate::profile::Game<'_>) -> PathBuf {
    crate::diagnostics::game_log(&locations.home, game.into(), Platform::Windows)
}

/// Deletes `folder`. A missing one is already gone; a link in its place is
/// never followed.
fn remove_folder(folder: &Path) -> Result<(), obelisk_core::installation::RemovalFailure> {
    use obelisk_core::installation::RemovalFailure;
    match fs::symlink_metadata(folder) {
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(()),
        Err(error) => return Err(error.into()),
        Ok(metadata) if !metadata.is_dir() => {
            return Err(RemovalFailure::Unsafe(folder.to_owned()));
        }
        Ok(_) => {}
    }
    Ok(fs::remove_dir_all(folder)?)
}

/// The exit code of `child`, or `None` once it ran for `timeout` and was killed.
pub(crate) fn wait(mut child: Child, timeout: Duration) -> Result<Option<i32>, Error> {
    let deadline = Instant::now() + timeout;
    loop {
        if let Some(status) = child.try_wait()? {
            return Ok(Some(status.code().unwrap_or(-1)));
        }
        if Instant::now() >= deadline {
            child.kill()?;
            child.wait()?;
            return Ok(None);
        }
        thread::sleep(Duration::from_millis(100));
    }
}

/// Ends every process of the prefix: Wine asks them to quit, then kills
/// those that remain, including the ones it started apart from the game.
pub(crate) fn stop(config: &Config) {
    crate::vr::stop_steamvr_gracefully(config);
    if let Some(mut command) = config.adapter().end_command(config) {
        let _ = command
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status();
    }
}

/// Asks the Windows game to quit as its player closing its windows would, and
/// kills nothing. `environment` is the game's own, `pid` its launch helper's.
pub(crate) fn quit(
    config: &Config,
    environment: &HashMap<String, String>,
    program: Option<&Path>,
    pid: u32,
) {
    if let Some(command) = config
        .adapter()
        .quit_command(config, environment, program, pid)
    {
        let _ = run(command, QUIT_TIMEOUT);
    }
}

/// Kills every process of the prefix at once. Unlike `stop`, it never waits
/// on a Wine server frozen with its game for longer than `QUIT_TIMEOUT`.
pub(crate) fn kill(config: &Config) {
    crate::vr::stop_steamvr_gracefully(config);
    if let Some(command) = config.adapter().end_command(config) {
        let _ = run(command, QUIT_TIMEOUT);
    }
}

/// The folders whose files only the game's processes use, given its
/// `environment` and, once spawned, its launch helper's `pid`.
pub(crate) fn private_folders(
    config: &Config,
    environment: &HashMap<String, String>,
    pid: Option<u32>,
) -> Vec<PathBuf> {
    config.adapter().private_folders(config, environment, pid)
}

/// Runs `command` without input or output for at most `timeout`.
fn run(mut command: Command, timeout: Duration) -> Result<Option<i32>, Error> {
    let child = command
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()?;
    wait(child, timeout)
}

/// Ends the Wine processes an Obelisk that died left behind, and returns how
/// many. macOS ends every process of an Obelisk that dies, its sessions'
/// supervisors and Steam hosts included, but not the Windows processes Wine
/// starts apart: those froze without their session, and nothing else runs
/// from `voile`.
pub fn end_orphans(voile: &Path) -> usize {
    let mut command = Command::new("/usr/sbin/lsof");
    command.args(["-n", "-P", "-d", "txt", "-Fpn"]);
    let Some(listing) = crate::supervisor::quit::listing(command) else {
        return 0;
    };
    let voile = voile.canonicalize().unwrap_or_else(|_| voile.to_owned());
    let orphans = running_from(&listing, &voile, std::process::id());
    crate::supervisor::quit::kill(&orphans);
    orphans.len()
}

/// The processes of an `lsof -Fpn` listing that run files from `root`.
fn running_from(listing: &str, root: &Path, own: u32) -> Vec<u32> {
    let mut found = Vec::new();
    let mut pid = None;
    for line in listing.lines() {
        if let Some(value) = line.strip_prefix('p') {
            pid = value.parse::<u32>().ok().filter(|pid| *pid != own);
        } else if let Some(path) = line.strip_prefix('n')
            && let Some(current) = pid
            && Path::new(path).starts_with(root)
            && !found.contains(&current)
        {
            found.push(current);
        }
    }
    found
}

/// Splits a Windows command line on the spaces outside double quotes.
pub(crate) fn command_line(line: &str) -> Vec<String> {
    let mut arguments = Vec::new();
    let mut current = String::new();
    let mut quoted = false;
    let mut started = false;
    for character in line.chars() {
        match character {
            '"' => {
                quoted = !quoted;
                started = true;
            }
            ' ' | '\t' if !quoted => {
                if started {
                    arguments.push(std::mem::take(&mut current));
                    started = false;
                }
            }
            _ => {
                current.push(character);
                started = true;
            }
        }
    }
    if started {
        arguments.push(current);
    }
    arguments
}

/// `arguments` as a command line `command_line` splits back into them.
fn typed(arguments: &[String]) -> String {
    arguments
        .iter()
        .map(|argument| {
            if argument.is_empty() || argument.contains([' ', '\t']) {
                format!("\"{argument}\"")
            } else {
                argument.clone()
            }
        })
        .collect::<Vec<_>>()
        .join(" ")
}

/// The name a game's app shows in the menu bar, the Dock and Cmd-Tab: its
/// store `title` without the trademark signs stores add ("Rocket League®"),
/// which Mac apps leave out, or the file name of its program, `executable`,
/// when the title leaves none.
fn app_name(title: &str, executable: &str) -> String {
    let name = title
        .chars()
        .filter(|c| !matches!(c, '®' | '™' | '©'))
        .collect::<String>()
        .trim()
        .to_owned();
    match Path::new(executable).file_stem() {
        Some(stem) if name.is_empty() => stem.to_string_lossy().into_owned(),
        _ => name,
    }
}

/// How far Wine scrolls a mouse wheel's notch, in whole percent, on either
/// engine.
const SCROLL_PERCENT: &str = "WINE_OBELISK_SCROLL_PERCENT";

/// `SCROLL_PERCENT` for a scroll speed other than Wine's own.
fn scroll_percent(config: &Config) -> Option<(String, String)> {
    let percent = config.settings.scroll_percent;
    (percent != crate::launch_settings::NORMAL_SCROLL_PERCENT)
        .then(|| (SCROLL_PERCENT.to_owned(), percent.to_string()))
}

#[cfg(test)]
pub(crate) mod tests;
