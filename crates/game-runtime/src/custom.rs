//! Launching and process supervision of custom/non-store Windows executables in Obelisk.

use crate::{
    Locations, added, launch, launch_settings, msi, pe, voile,
    vr::VrMode,
    wine::{self, Engine, Graphics, GraphicsOptions},
};
use obelisk_core::launch::LaunchTarget;
use std::{
    collections::{BTreeMap, HashMap},
    fs,
    path::{Path, PathBuf},
    process::{Command, Stdio},
};

struct PlainCustom;

impl wine::Storefront for PlainCustom {
    fn prerequisites(&self) -> Result<Vec<wine::Prerequisite>, launch::Error> {
        Ok(Vec::new())
    }
}

fn map_launch_error(error: launch::Error) -> CustomError {
    match error {
        launch::Error::WineUnavailable | launch::Error::WineIncomplete => {
            CustomError::WineUnavailable
        }
        launch::Error::NotExecutable => CustomError::NotExecutable,
        launch::Error::Storage => CustomError::Storage,
        launch::Error::StartFailed => CustomError::StartFailed,
        other => CustomError::Failed(other.to_string()),
    }
}

fn linux_engine_prefix(base: &Path, engine: Engine) -> PathBuf {
    let subdir = match engine {
        Engine::ProtonExperimental => "proton-experimental",
        Engine::ProtonGe => "proton-ge",
        _ => "linux",
    };
    base.join(subdir).join("prefix")
}

/// Spawns `command`, returns its PID, and reaps the child on a background thread
/// so exited custom games never linger as `<defunct>` zombies. Any companion
/// `input_service` (`obelisk-input` for Rosetta Wine) stays alive for the game's
/// lifetime and is stopped cleanly when the game exits.
fn spawn_reaped(
    mut command: Command,
    input_service: Option<crate::input::Service>,
) -> Result<u32, CustomError> {
    let mut child = command.spawn().map_err(|_| CustomError::StartFailed)?;
    let pid = child.id();
    let _ = std::thread::Builder::new()
        .name(format!("custom-reap-{pid}"))
        .spawn(move || {
            let _input = input_service;
            let _ = child.wait();
        });
    Ok(pid)
}

/// The private socket folder `launch.sh` creates for a Linux-engine custom game.
fn linux_engine_sockets(locations: &Locations, pid: u32) -> PathBuf {
    let env = crate::native::environment(&locations.home);
    let root = env
        .get("TMPDIR")
        .filter(|root| !root.is_empty())
        .map_or("/tmp", String::as_str);
    Path::new(root).join(format!("obelisk-engine-{pid}"))
}

/// `(wsdctl, wsd.sock)` when `pid` is a running Voile Linux Engine launcher.
fn linux_engine_window_server(locations: &Locations, pid: u32) -> Option<(PathBuf, PathBuf)> {
    let sock = linux_engine_sockets(locations, pid).join("wsd.sock");
    if !sock.exists() {
        return None;
    }
    let wsdctl = voile::linux_runtime(&locations.voile)?.join("engine/wsdctl");
    wsdctl.is_file().then_some((wsdctl, sock))
}

/// Configuration for launching a custom executable.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct CustomLaunchConfig {
    pub executable: PathBuf,
    pub arguments: Vec<String>,
    pub prefix: PathBuf,
    pub runner: Option<PathBuf>,
    pub engine: Engine,
    pub graphics: Graphics,
    pub ray_tracing: bool,
    pub performance_hud: bool,
    pub render_percent: u32,
    pub metalfx_spatial: bool,
    pub metalfx_framegen: bool,
    pub environment: HashMap<String, String>,
}

#[derive(Clone, Debug, thiserror::Error, PartialEq, Eq)]
pub enum CustomError {
    #[error("backend.runtime.wineUnavailable")]
    WineUnavailable,
    #[error("backend.runtime.notExecutable")]
    NotExecutable,
    #[error("backend.runtime.invalidApplication")]
    InvalidApplication,
    #[error("launch start failed")]
    StartFailed,
    #[error("launch storage failed")]
    Storage,
    #[error("{0}")]
    Failed(String),
}

impl From<std::io::Error> for CustomError {
    fn from(_: std::io::Error) -> Self {
        Self::Storage
    }
}

/// Downloads and installs the default Voile Wine engine (CrossOver + Apple GPTK 4).
pub async fn download_default_wine_engine(locations: &Locations) -> Result<String, CustomError> {
    let install = voile::Install::new();
    let runtime = install
        .run(&locations.voile, None)
        .await
        .map_err(|e| CustomError::Failed(e.to_string()))?;
    let release = voile::release_of(&runtime).unwrap_or_else(|| "default".to_string());
    Ok(release)
}

/// Checks whether the default Wine runtime (Voile / CrossOver / GPTK) is installed.
pub fn is_default_wine_installed(locations: &Locations) -> bool {
    voile::runtime(&locations.voile).is_some()
}

/// Inspects binary headers to determine if an executable is an ELF Linux binary or Linux script.
pub fn is_linux_binary(executable: &Path) -> bool {
    let mut file = match fs::File::open(executable) {
        Ok(f) => f,
        Err(_) => return false,
    };
    use std::io::Read;
    let mut magic = [0u8; 4];
    if file.read_exact(&mut magic).is_err() {
        return false;
    }
    magic == [0x7f, b'E', b'L', b'F'] || &magic[0..2] == b"#!"
}

/// Metadata extracted from a custom program or installer before adding or displaying it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct CustomProgramInfo {
    /// Product name from the PE version resource, MSI metadata, or file stem.
    pub title: String,
    /// Embedded Windows `.ico` bytes extracted from a PE executable, if present.
    pub icon_bytes: Option<Vec<u8>>,
    /// Whether the file looks like a Windows installer (`.msi` or setup/install `.exe`).
    pub is_installer: bool,
    /// Whether the file is a Windows Installer package (`.msi`).
    pub is_package: bool,
    /// Whether the file is a Windows ARM64 binary (not runnable under Wine x86-64).
    pub is_arm64_windows: bool,
    /// Whether the file is a recognized Windows PE or MSI binary.
    pub is_windows: bool,
}

/// A program shortcut found in a custom game's Wine prefix (Start Menu / Desktop `.lnk`).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct CustomPrefixShortcut {
    pub name: String,
    pub program: PathBuf,
    pub arguments: Vec<String>,
}

fn names_an_installer(name: &str) -> bool {
    let lower = name.to_ascii_lowercase();
    lower.contains("setup") || lower.contains("install")
}

/// Inspects a Windows `.exe` / `.msi` or other executable to extract its display title,
/// embedded icon, architecture, and whether it appears to be an installer.
pub fn inspect_program(path: &Path) -> CustomProgramInfo {
    let stem = path
        .file_stem()
        .map(|s| s.to_string_lossy().trim().to_owned())
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| path.to_string_lossy().into_owned());

    if let Some(program) = pe::Program::open(path) {
        let machine = program.machine();
        let is_arm64_windows = matches!(machine, pe::Machine::Arm64 | pe::Machine::Arm64Ec);
        let description = program.description();
        let is_installer = [Some(stem.as_str()), description.as_deref()]
            .into_iter()
            .flatten()
            .any(names_an_installer);
        let title = program
            .product_name()
            .or(description)
            .filter(|t| !names_an_installer(t))
            .unwrap_or(stem);
        let icon_bytes = program.icon();
        return CustomProgramInfo {
            title,
            icon_bytes,
            is_installer,
            is_package: false,
            is_arm64_windows,
            is_windows: true,
        };
    }

    if let Some(package) = msi::Package::open(path) {
        let machine = package.machine();
        let is_arm64_windows = matches!(machine, pe::Machine::Arm64 | pe::Machine::Arm64Ec);
        let title = package
            .product_name()
            .filter(|t| !names_an_installer(t))
            .unwrap_or(stem);
        return CustomProgramInfo {
            title,
            icon_bytes: None,
            is_installer: true,
            is_package: true,
            is_arm64_windows,
            is_windows: true,
        };
    }

    CustomProgramInfo {
        title: stem,
        icon_bytes: None,
        is_installer: path
            .extension()
            .is_some_and(|e| e.eq_ignore_ascii_case("msi")),
        is_package: path
            .extension()
            .is_some_and(|e| e.eq_ignore_ascii_case("msi")),
        is_arm64_windows: false,
        is_windows: false,
    }
}

/// Scans a custom game's Wine prefix for Start Menu and Desktop `.lnk` shortcuts
/// pointing to runnable Windows executables (excluding uninstallers).
pub fn find_prefix_shortcuts(prefix: &Path, engine: Engine) -> Vec<CustomPrefixShortcut> {
    let effective = wine::vcredist::effective_prefix(prefix, engine);
    let root = effective.canonicalize().unwrap_or(effective);
    added::shortcuts::found(&root)
        .into_iter()
        .map(|s| CustomPrefixShortcut {
            name: s.name,
            program: root.join(s.program),
            arguments: s.arguments,
        })
        .collect()
}

/// Recommends the optimal launch engine: Wine Linux for both Windows PE and Linux ELF binaries.
pub fn recommended_engine(_executable: &Path) -> Engine {
    Engine::Linux
}

/// Inspects the PE headers of the target executable and recommends the optimal graphics backend.
/// DirectX 12-only games receive D3DMetal, while DirectX 11/10/9 titles and Linux binaries receive DXMT.
pub fn recommended_graphics(executable: &Path) -> Graphics {
    if is_linux_binary(executable) {
        return Graphics::Dxmt;
    }
    let program = pe::Program::open(executable);
    Graphics::default_for(Engine::Linux, program.as_ref())
}

/// Launches a custom Windows or Linux executable using Wine, voile-lkd, or a custom runner.
pub fn launch_custom(
    config: &CustomLaunchConfig,
    locations: &Locations,
) -> Result<u32, CustomError> {
    if !config.executable.is_file() {
        return Err(CustomError::NotExecutable);
    }

    let is_msi = config
        .executable
        .extension()
        .is_some_and(|e| e.eq_ignore_ascii_case("msi"));

    // Launch via Voile Linux Engine (voile-lkd), Proton Experimental, or Proton-GE if selected
    // (.msi packages always run through Rosetta Wine's msiexec).
    if !is_msi
        && matches!(
            config.engine,
            Engine::Linux | Engine::ProtonExperimental | Engine::ProtonGe
        )
        && config.runner.is_none()
    {
        let linux_runtime = voile::linux_runtime(&locations.voile)
            .ok_or(CustomError::WineUnavailable)?;

        let working_dir = config.executable.parent().unwrap_or(&config.prefix);
        let install_dir = working_dir
            .canonicalize()
            .unwrap_or_else(|_| working_dir.to_path_buf());

        // Set up logs in <library>/Logs/Custom/<game_stem>.log
        let logs_dir = locations.library.join("Logs/Custom");
        fs::create_dir_all(&logs_dir)?;
        let exe_stem = config
            .executable
            .file_stem()
            .unwrap_or_default()
            .to_string_lossy();
        let log_path = logs_dir.join(format!("{exe_stem}.log"));

        if !is_linux_binary(&config.executable) {
            // Windows PE executable: reuse the full LinuxEngine / Proton prepare & target
            // pipeline so the Wine prefix is booted (wineboot --init), Wine Mono is bound,
            // Neptune Direct3D DLLs (d3d11/dxgi/d3d12/nptunix) are installed, and all
            // required guest variables (HOME, WINEPREFIX, WINEDLLOVERRIDES, VTEST_SOCKET_NAME)
            // are passed to launch.sh.
            let engine_prefix = linux_engine_prefix(&config.prefix, config.engine);
            let mut wine_config = wine::Config {
                runtime: linux_runtime,
                prefix: engine_prefix,
                log: log_path.clone(),
                settings: launch_settings::Settings {
                    engine: config.engine,
                    graphics: config.graphics,
                    options: GraphicsOptions {
                        ray_tracing: config.ray_tracing,
                    },
                    compatibility: false,
                    executable: None,
                    replace_only: None,
                    bootstrapper: None,
                    profile_arguments: Vec::new(),
                    arguments_unless: Vec::new(),
                    hide_avx: false,
                    processes: None,
                    arguments: Vec::new(),
                    variables: config
                        .environment
                        .iter()
                        .map(|(k, v)| (k.clone(), v.clone()))
                        .collect::<BTreeMap<_, _>>(),
                    dll_overrides: BTreeMap::new(),
                    performance_hud: config.performance_hud,
                    render_percent: config.render_percent.clamp(1, 100),
                    metalfx_spatial: config.metalfx_spatial,
                    dlss_metalfx: false,
                    metalfx_framegen: config.metalfx_framegen,
                    voice_processing: false,
                    low_latency: false,
                    emulate_modes: false,
                    scroll_percent: launch_settings::NORMAL_SCROLL_PERCENT,
                    game_mode: true,
                    frame_cap: None,
                    locale: None,
                    vr_mode: VrMode::Off,
                    vr_headless: false,
                    display_rate: launch_settings::display_rate(),
                    host_metal_hud: None,
                    host_metal_hud_log: None,
                    host_smart_pacing: None,
                    vr_dxmt_msaa_discard: false,
                    host_dxmt_msaa_discard: None,
                    extra_logging_disabled: wine::extra_logging_disabled(&locations.library),
                },
            };
            wine_config.settings.capture_host_overrides();

            let launch_target = LaunchTarget {
                executable: config.executable.to_string_lossy().into_owned(),
                arguments: config.arguments.clone(),
                working_directory: install_dir.to_string_lossy().into_owned(),
                is_application_bundle: false,
            };
            let wine_game = wine::Game {
                install: &install_dir,
                title: exe_stem.as_ref(),
            };

            wine::prepare(
                &wine_config,
                locations,
                &install_dir,
                &launch_target,
                &PlainCustom,
            )
            .map_err(map_launch_error)?;

            let mut host_env = crate::native::environment(&locations.home);
            for key in crate::metal_hud::ALL_KEYS {
                host_env.remove(key);
            }
            let hud_mode = crate::metal_hud::resolve_mode_with_host(
                wine_config.settings.performance_hud,
                Some(&wine_config.settings.variables),
                wine_config.settings.host_metal_hud.as_deref(),
                wine_config.settings.host_metal_hud_log.as_deref(),
            );
            for (name, value) in crate::metal_hud::environment_for(hud_mode) {
                host_env.insert(name.to_owned(), value.to_owned());
            }

            let target = wine::target::<PlainCustom>(
                &wine_config,
                &wine_game,
                &launch_target,
                host_env,
                None,
            )
            .map_err(map_launch_error)?;

            let log_file = fs::OpenOptions::new()
                .create(true)
                .write(true)
                .truncate(true)
                .open(&log_path)?;

            let mut command = Command::new(&target.executable);
            command.args(&target.arguments);
            command.current_dir(&target.working_directory);
            command.env_clear();
            command.envs(&target.environment);
            command.stdin(Stdio::null());
            command.stdout(log_file.try_clone()?);
            command.stderr(log_file);

            return spawn_reaped(command, None);
        }

        // Native Linux ELF / script executable
        crate::files::clean_apple_double_on_external_volume(&install_dir, &locations.library);
        fs::create_dir_all(&config.prefix)?;
        let home_dir = config.prefix.join("home");
        fs::create_dir_all(&home_dir)?;

        let log_file = fs::OpenOptions::new()
            .create(true)
            .write(true)
            .truncate(true)
            .open(&log_path)?;

        let file_name = config
            .executable
            .file_name()
            .unwrap_or(config.executable.as_os_str())
            .to_string_lossy();
        let guest_exe = format!("/opt/game/{file_name}");

        let mut arguments = vec![
            "-c".to_owned(),
            crate::wine::linux_engine::LAUNCHER.to_owned(),
            "obelisk-linux-engine".to_owned(),
            linux_runtime.to_string_lossy().into_owned(),
            home_dir.to_string_lossy().into_owned(),
            install_dir.to_string_lossy().into_owned(),
            "/opt/game".to_owned(),
            "--graphics".to_owned(),
            config.graphics.name().to_owned(),
        ];

        let clamped_render = config.render_percent.clamp(1, 100);
        if clamped_render != 100 {
            arguments.push("--render-percent".to_owned());
            arguments.push(clamped_render.to_string());
        }
        if config.metalfx_spatial {
            arguments.extend(["--metalfx-spatial".to_owned(), "on".to_owned()]);
        }
        if config.metalfx_framegen {
            arguments.extend(["--metalfx-framegen".to_owned(), "on".to_owned()]);
        }
        let env_map: BTreeMap<String, String> = config
            .environment
            .iter()
            .map(|(k, v)| (k.clone(), v.clone()))
            .collect();
        let hud_mode = crate::metal_hud::resolve_mode(config.performance_hud, Some(&env_map));
        match hud_mode {
            crate::metal_hud::Mode::Visible => {
                arguments.extend(["--metal-hud".to_owned(), "on".to_owned()]);
            }
            crate::metal_hud::Mode::LogOnly => {
                arguments.extend(["--metal-hud".to_owned(), "log".to_owned()]);
            }
            crate::metal_hud::Mode::Off => {}
        }

        let pacing_env = std::env::var(crate::wine::linux_engine::SMART_PACING_ENV).ok();
        let smart_cap = crate::wine::linux_engine::effective_frame_cap_for(
            false,
            None,
            config.metalfx_framegen,
            config.metalfx_spatial,
            env_map
                .get(crate::wine::linux_engine::SMART_PACING_ENV)
                .map(String::as_str),
            launch_settings::display_rate(),
            pacing_env.as_deref(),
        );
        if let Some(cap) = smart_cap {
            arguments.push("--frame-rate".to_owned());
            arguments.push(cap.to_string());
        } else {
            arguments.push("--frame-rate".to_owned());
            arguments.push("0".to_owned());
        }

        for (k, v) in [
            ("HOME", "/home/user"),
            ("USER", "user"),
            ("LOGNAME", "user"),
            ("PATH", "/usr/bin:/bin"),
            ("LANG", "en_US.UTF-8"),
            ("VTEST_SOCKET_NAME", "/run/obelisk/vtest.sock"),
        ] {
            arguments.push("--env".to_owned());
            arguments.push(format!("{k}={v}"));
        }
        if smart_cap.is_some() {
            arguments.push("--env".to_owned());
            arguments.push("NPT_WSD_PACING=latch".to_owned());
        } else {
            arguments.push("--env".to_owned());
            arguments.push("NPT_WSD_PACING=off".to_owned());
        }

        for (k, v) in &config.environment {
            arguments.push("--env".to_owned());
            arguments.push(format!("{k}={v}"));
        }

        arguments.push("--".to_owned());
        arguments.push(guest_exe);
        for arg in &config.arguments {
            arguments.push(arg.clone());
        }

        let mut command = Command::new("/bin/bash");
        command.args(&arguments);
        command.current_dir(&install_dir);
        command.env_clear();
        command.envs(crate::native::environment(&locations.home));
        for (name, value) in crate::metal_hud::environment_for(hud_mode) {
            command.env(name, value);
        }
        command.env(
            crate::wine::linux_engine::APP_NAME,
            exe_stem.as_ref(),
        );
        command.stdin(Stdio::null());
        command.stdout(log_file.try_clone()?);
        command.stderr(log_file);

        return spawn_reaped(command, None);
    }

    // Determine runtime path: either from custom runner parent or Voile runtime
    let runtime = if let Some(ref runner) = config.runner {
        if !runner.exists() {
            return Err(CustomError::NotExecutable);
        }
        runner.parent().unwrap_or(Path::new("")).to_path_buf()
    } else {
        voile::runtime(&locations.voile).ok_or(CustomError::WineUnavailable)?
    };

    // Ensure the prefix directory exists
    fs::create_dir_all(&config.prefix)?;

    // Runner binary
    let runner_binary = if let Some(ref runner) = config.runner {
        runner.clone()
    } else {
        runtime.join("bin/wine")
    };

    let working_dir = config.executable.parent().unwrap_or(&config.prefix);

    // Boot prefix if it has not been initialized yet (system.reg does not exist)
    let system_reg = config.prefix.join("system.reg");
    if config.runner.is_none() && !system_reg.is_file() {
        let mut boot = Command::new(&runner_binary);
        boot.args(["wineboot", "--init"])
            .current_dir(working_dir)
            .env_clear()
            .envs(crate::native::environment(&locations.home))
            .env("WINEPREFIX", &config.prefix)
            .env("WINEDLLOVERRIDES", "mscoree,mshtml=;winemenubuilder.exe=d")
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null());
        let _ = boot.status();

        // Wait for wineserver to settle registry updates
        let wineserver_bin = runtime.join("bin/wineserver");
        if wineserver_bin.is_file() {
            let _ = Command::new(&wineserver_bin)
                .arg("-w")
                .env("WINEPREFIX", &config.prefix)
                .stdin(Stdio::null())
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .status();
        }
    }
    wine::registry::disable_crash_dialog(&config.prefix);
    wine::macos::cleanup_volume_drive_links(&config.prefix, working_dir);
    crate::files::clean_apple_double_on_external_volume(working_dir, &locations.library);

    // Set up log file in <library>/Logs/Custom/<game_stem>.log
    let logs_dir = locations.library.join("Logs/Custom");
    fs::create_dir_all(&logs_dir)?;
    let exe_stem = config
        .executable
        .file_stem()
        .unwrap_or_default()
        .to_string_lossy();
    let log_path = logs_dir.join(format!("{exe_stem}.log"));
    let log_file = fs::OpenOptions::new()
        .create(true)
        .write(true)
        .truncate(true)
        .open(&log_path)?;

    let mut command = Command::new(&runner_binary);
    command.current_dir(working_dir);

    // Pass .msi packages through msiexec /i; otherwise pass ./<name> inside working_dir.
    if is_msi {
        let win_path = wine::windows_path(&config.executable);
        command.args(["msiexec", "/i", &win_path]);
        for arg in &config.arguments {
            command.arg(arg);
        }
    } else {
        let file_name = config
            .executable
            .file_name()
            .unwrap_or(config.executable.as_os_str());
        command.arg(format!("./{}", file_name.to_string_lossy()));
        for arg in &config.arguments {
            command.arg(arg);
        }
        for arg in wine::chromium::extra_arguments(working_dir, &config.executable, &config.arguments) {
            command.arg(arg);
        }
    }

    // Prepare clean environment matching Obelisk runtime conventions
    command.env_clear();
    command.envs(crate::native::environment(&locations.home));
    command.env("WINEPREFIX", &config.prefix);
    command.env("WINEDEBUG", "err+all,fixme-all");
    command.env("WINEMSYNC", "1");
    command.env("WINE_LARGE_ADDRESS_AWARE", "1");
    command.env("ROSETTA_ADVERTISE_AVX", "1");
    command.env("DOTNET_EnableWriteXorExecute", "0");
    if wine::extra_logging_disabled(&locations.library) {
        command.env("DXMT_LOG_LEVEL", "err");
        command.env("QUESTVRBRIDGE_QUIET_LOG", "1");
        command.env("OBELISK_QUIET_LOGGING", "1");
    }

    // Standard native DLL overrides for standalone / cracked / non-store games
    // so native proxy DLLs (winmm, version, d3d11, dxgi, etc.) in the game folder load first.
    command.env(
        "WINEDLLOVERRIDES",
        "winmm,version,d3d11,dxgi,msvcp140,vcruntime140,vcruntime140_1=n,b;mshtml=;winemenubuilder.exe=d",
    );

    // GStreamer multimedia plugins
    let gstreamer = runtime.join("lib/gstreamer-1.0");
    if gstreamer.is_dir() {
        command.env("GST_PLUGIN_SYSTEM_PATH", &gstreamer);
        command.env(
            "GST_REGISTRY",
            config.prefix.join("obelisk-gstreamer-registry.bin"),
        );
        command.env("GST_REGISTRY_FORK", "no");
    }

    let env_map: BTreeMap<String, String> = config
        .environment
        .iter()
        .map(|(k, v)| (k.clone(), v.clone()))
        .collect();
    let hud_mode = crate::metal_hud::resolve_mode(config.performance_hud, Some(&env_map));
    for (name, value) in crate::metal_hud::environment_for(hud_mode) {
        command.env(name, value);
    }

    // Graphics backend configuration
    let d3dmetal_dylib = runtime.join("lib/external/libd3dshared.dylib");
    if d3dmetal_dylib.is_file() {
        command.env("CX_APPLEGPTK_LIBD3DSHARED_PATH", &d3dmetal_dylib);
    }
    let d3dmetal_framework = runtime.join("lib/external/D3DMetal.framework/D3DMetal");
    if d3dmetal_framework.is_file() {
        command.env("D3DMETAL_FRAMEWORK_PATH", &d3dmetal_framework);
    }

    match config.graphics {
        Graphics::D3DMetal => {
            let folders = [runtime.join("lib/d3dmetal"), runtime.join("lib/dxmt")];
            let search = folders
                .iter()
                .filter(|f| f.is_dir())
                .map(|f| f.to_string_lossy())
                .collect::<Vec<_>>()
                .join(":");
            if !search.is_empty() {
                command.env("WINEDLLPATH_PREPEND", search);
            }
            command.env("CX_ACTIVE_GRAPHICS_BACKEND", "d3dmetal");
            if !config.ray_tracing {
                command.env("D3DM_SUPPORT_DXR", "0");
            } else if config
                .environment
                .get("OBELISK_METAL_GUARD")
                .map(String::as_str)
                != Some("0")
            {
                let guard_dylib = locations.helpers.join("libobelisk_metal_guard.dylib");
                if guard_dylib.is_file() {
                    command.env("DYLD_INSERT_LIBRARIES", &guard_dylib);
                }
            }
        }
        Graphics::Dxmt => {
            let folders = [runtime.join("lib/dxmt"), runtime.join("lib/d3dmetal")];
            let search = folders
                .iter()
                .filter(|f| f.is_dir())
                .map(|f| f.to_string_lossy())
                .collect::<Vec<_>>()
                .join(":");
            if !search.is_empty() {
                command.env("WINEDLLPATH_PREPEND", search);
            }
            command.env("CX_ACTIVE_GRAPHICS_BACKEND", "dxmt");
        }
    }

    // Start Voile's SDL3 gamepad input service (obelisk-input) so Rosetta custom
    // games expose Mac controllers through Wine's Obelisk XInput bus, matching
    // Steam/Epic/GOG Rosetta launches.
    let input_binary = runtime.join("linux/engine/obelisk-input");
    let input_service = crate::input::Service::start_for(&input_binary, &config.prefix, &log_path)
        .map(|(service, socket)| {
            command.env(crate::input::SOCKET, socket);
            service
        });

    // User-configured environment overrides
    for (key, val) in &config.environment {
        command.env(key, val);
    }

    command.stdin(Stdio::null());
    command.stdout(log_file.try_clone()?);
    command.stderr(log_file);

    spawn_reaped(command, input_service)
}

/// Gracefully stops a running custom executable process.
pub fn stop_custom(
    pid: u32,
    prefix: &Path,
    runner: Option<&Path>,
    locations: &Locations,
) -> Result<(), String> {
    if pid > 0
        && let Some((wsdctl, sock)) = linux_engine_window_server(locations, pid)
    {
        // Ask the Linux engine's window server to close the game's windows cleanly,
        // matching Steam/Epic/GOG Quit behaviour. Fall back to SIGTERM on the launcher
        // if no window is open yet.
        let asked = Command::new(wsdctl)
            .arg(sock)
            .args(["window", "quit"])
            .env_clear()
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status()
            .is_ok_and(|s| s.success());
        if !asked {
            let _ = Command::new("/bin/kill")
                .args(["-TERM", &pid.to_string()])
                .status();
        }
        return Ok(());
    }

    if pid > 0 && linux_engine_sockets(locations, pid).is_dir() {
        let _ = Command::new("/bin/kill")
            .args(["-TERM", &pid.to_string()])
            .status();
        return Ok(());
    }

    let wineserver_bin = if let Some(runner) = runner {
        runner.parent().map(|p| p.join("wineserver"))
    } else {
        voile::runtime(&locations.voile).map(|r| r.join("bin/wineserver"))
    };

    if let Some(wineserver) = wineserver_bin.filter(|p| p.is_file()) {
        let _ = Command::new(wineserver)
            .arg("-k")
            .env("WINEPREFIX", prefix)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status();
    }

    if pid > 0 {
        let _ = Command::new("/bin/kill")
            .args(["-TERM", &pid.to_string()])
            .status();
    }
    Ok(())
}

/// Force quits a running custom executable process immediately.
pub fn force_quit_custom(
    pid: u32,
    prefix: &Path,
    runner: Option<&Path>,
    locations: &Locations,
) -> Result<(), String> {
    let sockets_dir = (pid > 0).then(|| linux_engine_sockets(locations, pid));
    let is_linux_engine = sockets_dir.as_ref().is_some_and(|dir| dir.is_dir());

    if pid > 0 && is_linux_engine {
        // Record descendants while the launcher is still alive (once it dies,
        // orphaned helpers reparent to launchd). Give launch.sh a brief SIGTERM
        // grace window to stop wsd, virgl_test_server, and obelisk-input cleanly
        // before sending SIGKILL to any survivors.
        let descendants = crate::supervisor::quit::started_by(pid);
        let _ = Command::new("/bin/kill")
            .args(["-TERM", &pid.to_string()])
            .status();
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(2);
        while is_custom_process_running(pid) && std::time::Instant::now() < deadline {
            std::thread::sleep(std::time::Duration::from_millis(50));
        }
        if is_custom_process_running(pid) {
            let _ = Command::new("/bin/kill")
                .args(["-KILL", &pid.to_string()])
                .status();
        }
        crate::supervisor::quit::kill(&descendants);
        if let Some(dir) = sockets_dir {
            let _ = fs::remove_dir_all(dir);
        }
        return Ok(());
    }

    let descendants = if pid > 0 {
        crate::supervisor::quit::started_by(pid)
    } else {
        Vec::new()
    };

    let wineserver_bin = if let Some(runner) = runner {
        runner.parent().map(|p| p.join("wineserver"))
    } else {
        voile::runtime(&locations.voile).map(|r| r.join("bin/wineserver"))
    };

    if let Some(wineserver) = wineserver_bin.filter(|p| p.is_file()) {
        let _ = Command::new(wineserver)
            .arg("-k")
            .env("WINEPREFIX", prefix)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status();
    }

    if pid > 0 {
        let _ = Command::new("/bin/kill")
            .args(["-KILL", &pid.to_string()])
            .status();
    }
    crate::supervisor::quit::kill(&descendants);
    Ok(())
}

/// Checks whether a process with `pid` is currently running (excluding zombies).
pub fn is_custom_process_running(pid: u32) -> bool {
    if pid == 0 {
        return false;
    }
    let Ok(output) = Command::new("/bin/ps")
        .args(["-o", "stat=", "-p", &pid.to_string()])
        .stdin(Stdio::null())
        .stderr(Stdio::null())
        .output()
    else {
        return false;
    };
    if !output.status.success() {
        return false;
    }
    let stat = String::from_utf8_lossy(&output.stdout);
    let trimmed = stat.trim();
    !trimmed.is_empty() && !trimmed.starts_with('Z')
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn current_process_is_reported_as_running() {
        let current_pid = std::process::id();
        assert!(is_custom_process_running(current_pid));
    }

    #[test]
    fn invalid_pid_is_reported_as_not_running() {
        assert!(!is_custom_process_running(0));
        assert!(!is_custom_process_running(99999999));
    }

    #[test]
    fn non_existent_executable_fails_validation() {
        let config = CustomLaunchConfig {
            executable: PathBuf::from("/non/existent/game.exe"),
            arguments: vec![],
            prefix: PathBuf::from("/tmp/test-prefix"),
            runner: None,
            engine: Engine::Rosetta,
            graphics: Graphics::D3DMetal,
            ray_tracing: false,
            performance_hud: false,
            render_percent: 100,
            metalfx_spatial: false,
            metalfx_framegen: false,
            environment: HashMap::new(),
        };
        let locations = Locations::new(Path::new("/tmp"), Path::new("/tmp"), Path::new("/tmp"));
        let result = launch_custom(&config, &locations);
        assert_eq!(result, Err(CustomError::NotExecutable));
    }

    #[test]
    fn linux_engine_prefixes_are_isolated_inside_custom_prefix() {
        let base = Path::new("/library/Prefixes/Custom/abc");
        assert_eq!(
            linux_engine_prefix(base, Engine::Linux),
            PathBuf::from("/library/Prefixes/Custom/abc/linux/prefix")
        );
        assert_eq!(
            linux_engine_prefix(base, Engine::ProtonExperimental),
            PathBuf::from("/library/Prefixes/Custom/abc/proton-experimental/prefix")
        );
        assert_eq!(
            linux_engine_prefix(base, Engine::ProtonGe),
            PathBuf::from("/library/Prefixes/Custom/abc/proton-ge/prefix")
        );
    }

    #[test]
    fn spawn_reaped_child_exits_without_becoming_zombie() {
        let mut cmd = Command::new("/usr/bin/true");
        cmd.stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null());
        let pid = spawn_reaped(cmd, None).unwrap();
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(2);
        while is_custom_process_running(pid) && std::time::Instant::now() < deadline {
            std::thread::sleep(std::time::Duration::from_millis(20));
        }
        assert!(!is_custom_process_running(pid));
    }
}
