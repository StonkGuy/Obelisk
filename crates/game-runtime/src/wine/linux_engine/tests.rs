use super::*;
use crate::launch_settings::Settings;
use crate::wine;
use crate::wine::tests::{installation, pe, target as launch_target};

fn linux_config(root: &Path) -> wine::Config {
    wine::Config {
        runtime: root.join("runtime"),
        prefix: root.join("Prefixes/game-linux/prefix"),
        log: root.join("logs/wine-game.log"),
        settings: Settings {
            engine: wine::Engine::Linux,
            graphics: wine::Graphics::Dxmt,
            ..Settings::default()
        },
    }
}

/// A game installed in `install`, without a store title.
fn game(install: &Path) -> wine::Game<'_> {
    wine::Game { install, title: "" }
}

/// A storefront that adds nothing.
struct Plain;
impl wine::Storefront for Plain {
    fn prerequisites(&self) -> Result<Vec<wine::Prerequisite>, Error> {
        Ok(Vec::new())
    }
}

/// A storefront whose games start behind steam.exe and reach Valve's
/// steamclient, as Steam's do.
struct SteamClient;
impl wine::Storefront for SteamClient {
    const HELPER: Option<&'static str> = Some(r"C:\windows\system32\steam.exe");
    const PASSED: &'static [&'static str] = &["SteamAppId", "Steam3Master"];
    const STEAM_CLIENT: bool = true;
    fn prerequisites(&self) -> Result<Vec<wine::Prerequisite>, Error> {
        Ok(Vec::new())
    }
}

/// The values of every `option` pair in the launcher's arguments.
pub(crate) fn options<'a>(target: &'a Target, option: &str) -> Vec<&'a str> {
    let separator = target
        .arguments
        .iter()
        .position(|argument| argument == "--")
        .unwrap();
    target.arguments[7..separator]
        .chunks(2)
        .filter(|pair| pair[0] == option)
        .map(|pair| pair[1].as_str())
        .collect()
}

/// What the launcher starts in the guest: the program and its arguments.
pub(crate) fn guest_command(target: &Target) -> &[String] {
    let separator = target
        .arguments
        .iter()
        .position(|argument| argument == "--")
        .unwrap();
    &target.arguments[separator + 1..]
}

#[test]
fn the_engine_keeps_its_prefix_in_its_own_folder_beside_rosetta_s() {
    let rosetta = Path::new("/library/Prefixes/epic-game-Windows");
    let prefix = prefix(rosetta).unwrap();
    assert_eq!(
        prefix,
        Path::new("/library/Prefixes/epic-game-Windows-linux/prefix")
    );
    assert_eq!(
        home(&prefix).unwrap(),
        Path::new("/library/Prefixes/epic-game-Windows-linux")
    );
}

#[test]
fn a_game_starts_through_the_native_launcher_with_guest_paths() {
    let (_directory, root) = installation();
    let install = root.join("install");
    fs::create_dir_all(install.join("Binaries/Win64")).unwrap();
    let executable = install.join("Binaries/Win64/Game.exe");
    fs::write(&executable, pe()).unwrap();
    let config = linux_config(&root);
    let mut environment = HashMap::new();
    environment.insert("HOME".to_owned(), "/Users/player".to_owned());

    let target = wine::target::<Plain>(
        &config,
        &game(&install),
        &launch_target(&executable, &["-AUTH_TYPE=exchangecode"]),
        environment,
        None,
    )
    .unwrap();

    assert_eq!(target.executable, Path::new("/bin/bash"));
    assert_eq!(target.arguments[0], "-c");
    assert_eq!(target.arguments[1], LAUNCHER);
    assert_eq!(
        target.arguments[3..7],
        [
            root.join("runtime").to_string_lossy().into_owned(),
            root.join("Prefixes/game-linux")
                .to_string_lossy()
                .into_owned(),
            install.to_string_lossy().into_owned(),
            "/opt/game/Binaries/Win64".to_owned(),
        ]
    );
    assert_eq!(
        guest_command(&target),
        [
            "/opt/game/Binaries/Win64/Game.exe",
            "-AUTH_TYPE=exchangecode"
        ]
    );
    assert!(options(&target, "--env").contains(&"WINEPREFIX=/home/user/prefix"));
    assert_eq!(options(&target, "--graphics"), ["dxmt"]);
    // Only a storefront's guest sees more of the runtime.
    assert!(options(&target, "--bind").is_empty());
    assert!(options(&target, "--pass").is_empty());
    assert_eq!(target.environment["HOME"], "/Users/player");
    // Without a title, the Dock names the game after its program.
    assert_eq!(target.environment[APP_NAME], "Game");
    assert_eq!(target.log, Some(config.log.clone()));
}

#[test]
fn a_d3dmetal_game_asks_the_launcher_for_the_d3dmetal_render_server() {
    let (_directory, root) = installation();
    let install = root.join("install");
    fs::create_dir_all(&install).unwrap();
    fs::write(install.join("Game.exe"), pe()).unwrap();
    let config = linux_config(&root);
    let config = wine::Config {
        settings: Settings {
            graphics: wine::Graphics::D3DMetal,
            ..config.settings.clone()
        },
        ..config
    };

    let target = wine::target::<Plain>(
        &config,
        &game(&install),
        &launch_target(&install.join("Game.exe"), &[]),
        HashMap::new(),
        None,
    )
    .unwrap();

    assert_eq!(options(&target, "--graphics"), ["d3dmetal"]);
}

#[test]
fn a_render_resolution_below_all_pixels_follows_the_graphics_pair_to_the_launcher() {
    let (_directory, root) = installation();
    let install = root.join("install");
    fs::create_dir_all(&install).unwrap();
    fs::write(install.join("Game.exe"), pe()).unwrap();
    let config = linux_config(&root);
    let started = |render_percent| {
        let config = wine::Config {
            settings: Settings {
                render_percent,
                ..config.settings.clone()
            },
            ..config.clone()
        };
        wine::target::<Plain>(
            &config,
            &game(&install),
            &launch_target(&install.join("Game.exe"), &[]),
            HashMap::new(),
            None,
        )
        .unwrap()
    };

    let (full, half) = (started(100), started(50));

    // A launch without a choice is the launcher's arguments of before.
    assert!(options(&full, "--render-percent").is_empty());
    assert_eq!(options(&half, "--render-percent"), ["50"]);
    assert_eq!(
        half.arguments[7..11],
        ["--graphics", "dxmt", "--render-percent", "50"]
    );
    let mut without = half.arguments.clone();
    without.drain(9..11);
    assert_eq!(without, full.arguments);
}

#[test]
fn game_mode_kept_off_reaches_the_launcher() {
    let (_directory, root) = installation();
    let install = root.join("install");
    fs::create_dir_all(&install).unwrap();
    fs::write(install.join("Game.exe"), pe()).unwrap();
    let mut config = linux_config(&root);
    let mut started = |game_mode| {
        config.settings.game_mode = game_mode;
        wine::target::<Plain>(
            &config,
            &game(&install),
            &launch_target(&install.join("Game.exe"), &[]),
            HashMap::new(),
            None,
        )
        .unwrap()
    };

    let (on, off) = (started(true), started(false));

    assert!(options(&on, "--game-mode").is_empty());
    assert_eq!(options(&off, "--game-mode"), ["off"]);
}

#[test]
fn metalfx_options_reach_the_launcher_and_window_server() {
    let (_directory, root) = installation();
    let install = root.join("install");
    fs::create_dir_all(&install).unwrap();
    fs::write(install.join("Game.exe"), pe()).unwrap();
    let mut config = linux_config(&root);
    config.settings.metalfx_spatial = true;
    config.settings.metalfx_framegen = true;

    let target = wine::target::<Plain>(
        &config,
        &game(&install),
        &launch_target(&install.join("Game.exe"), &[]),
        HashMap::new(),
        None,
    )
    .unwrap();
    assert_eq!(options(&target, "--metalfx-spatial"), ["on"]);
    assert_eq!(options(&target, "--metalfx-framegen"), ["on"]);

    let (engine, _) = run_launcher(
        &root,
        &[
            "--render-percent",
            "50",
            "--metalfx-spatial",
            "on",
            "--metalfx-framegen",
            "on",
        ],
        &[],
    );
    let recorded = fs::read_to_string(root.join("wsd.txt")).unwrap();
    let lines: Vec<&str> = recorded.lines().collect();
    assert_eq!(
        lines[2..],
        [
            "--render-percent",
            "50",
            "--metalfx-spatial",
            "--metalfx-framegen"
        ]
    );
    assert!(!engine.contains("--metalfx-spatial"), "{engine}");
    assert!(!engine.contains("--metalfx-framegen"), "{engine}");
}

#[test]
fn voice_processing_reaches_the_launcher_and_window_server() {
    let (_directory, root) = installation();
    let install = root.join("install");
    fs::create_dir_all(&install).unwrap();
    fs::write(install.join("Game.exe"), pe()).unwrap();
    let mut config = linux_config(&root);

    let off = wine::target::<Plain>(
        &config,
        &game(&install),
        &launch_target(&install.join("Game.exe"), &[]),
        HashMap::new(),
        None,
    )
    .unwrap();
    assert!(options(&off, "--voice-processing").is_empty());

    config.settings.voice_processing = true;
    let on = wine::target::<Plain>(
        &config,
        &game(&install),
        &launch_target(&install.join("Game.exe"), &[]),
        HashMap::new(),
        None,
    )
    .unwrap();
    assert_eq!(options(&on, "--voice-processing"), ["on"]);

    let (engine, _) = run_launcher(&root, &["--voice-processing", "on"], &[]);
    let recorded = fs::read_to_string(root.join("wsd.txt")).unwrap();
    let lines: Vec<&str> = recorded.lines().collect();
    assert_eq!(lines[2..], ["--voice-processing"]);
    assert!(!engine.contains("--voice-processing"), "{engine}");
}

#[test]
fn a_frame_cap_reaches_the_window_server_and_holds_the_guest_s_frames_to_it() {
    let (_directory, root) = installation();
    let install = root.join("install");
    fs::create_dir_all(&install).unwrap();
    fs::write(install.join("Game.exe"), pe()).unwrap();
    let mut config = linux_config(&root);
    let mut started = |frame_cap, variables: &[(&str, &str)]| {
        config.settings.frame_cap = frame_cap;
        config.settings.variables = variables
            .iter()
            .map(|(name, value)| ((*name).to_owned(), (*value).to_owned()))
            .collect();
        wine::target::<Plain>(
            &config,
            &game(&install),
            &launch_target(&install.join("Game.exe"), &[]),
            HashMap::new(),
            None,
        )
        .unwrap()
    };

    let uncapped = started(None, &[]);
    assert_eq!(options(&uncapped, "--frame-rate"), ["0"]);
    let uncapped_vars = options(&uncapped, "--env");
    assert!(
        uncapped_vars.contains(&"NPT_WSD_PACING=off"),
        "{uncapped_vars:?}"
    );
    assert!(
        !uncapped_vars
            .iter()
            .any(|variable| variable.starts_with("WINE_GL_FRAME_LOCK="))
    );

    let capped = started(Some(48), &[]);
    assert_eq!(options(&capped, "--frame-rate"), ["48"]);
    let variables = options(&capped, "--env");
    assert!(variables.contains(&"NPT_WSD_PACING=latch"), "{variables:?}");
    assert!(
        variables.contains(&"WINE_GL_FRAME_LOCK=48"),
        "{variables:?}"
    );
    // The OpenGL frame lock would read 15 as a divisor.
    let slow = started(Some(15), &[]);
    let variables = options(&slow, "--env");
    assert!(variables.contains(&"NPT_WSD_PACING=latch"), "{variables:?}");
    assert!(
        !variables
            .iter()
            .any(|variable| variable.starts_with("WINE_GL_FRAME_LOCK=")),
        "{variables:?}"
    );

    // A profile's OpenGL frame lock comes after, and the guest keeps the last.
    let profile = started(Some(48), &[("WINE_GL_FRAME_LOCK", "75")]);
    let locks: Vec<_> = options(&profile, "--env")
        .into_iter()
        .filter(|variable| variable.starts_with("WINE_GL_FRAME_LOCK="))
        .collect();
    assert_eq!(locks, ["WINE_GL_FRAME_LOCK=48", "WINE_GL_FRAME_LOCK=75"]);
}

#[test]
fn dxmt_s_render_server_knows_the_game_s_program_and_keeps_its_shaders_per_game() {
    let (_directory, root) = installation();
    let install = root.join("install");
    fs::create_dir_all(install.join("Game")).unwrap();
    fs::write(install.join("Game/Game.exe"), pe()).unwrap();
    let target = wine::target::<Plain>(
        &linux_config(&root),
        &game(&install),
        &launch_target(&install.join("Game/Game.exe"), &[]),
        HashMap::new(),
        None,
    )
    .unwrap();
    assert_eq!(options(&target, "--program"), ["Game.exe"]);

    let (_, server) = run_launcher(
        &root,
        &["--program", "Game.exe"],
        &[("OBELISK_APP_NAME", "My Game")],
    );
    let lines: Vec<&str> = server.lines().collect();
    assert_eq!(lines[3], "Game.exe");
    assert!(
        lines[4].starts_with('/')
            && lines[4].ends_with("/com.zagrios.obelisk/dxmt-cache/My-Game"),
        "{}",
        lines[4]
    );

    let (_, server_with_home) = run_launcher(
        &root,
        &["--program", "Game.exe"],
        &[("OBELISK_APP_NAME", "My Game"), ("HOME", root.to_str().unwrap())],
    );
    let home_lines: Vec<&str> = server_with_home.lines().collect();
    assert_eq!(
        home_lines[4],
        format!("{}/Library/Caches/com.zagrios.obelisk/dxmt-cache/My-Game", root.display())
    );

    // D3DMetal's server is no DXMT, and a launch that names no program
    // leaves DXMT its own.
    for options in [
        &["--graphics", "d3dmetal", "--program", "Game.exe"][..],
        &[],
    ] {
        let (_, server) = run_launcher(&root, options, &[]);
        assert_eq!(server.lines().nth(3), Some("unset"), "{options:?}");
    }
}

#[test]
fn low_input_delay_reaches_neptune_s_swapchain_in_the_guest() {
    let (_directory, root) = installation();
    let install = root.join("install");
    fs::create_dir_all(&install).unwrap();
    fs::write(install.join("Game.exe"), pe()).unwrap();
    let mut config = linux_config(&root);
    let mut started = |low_latency| {
        config.settings.low_latency = low_latency;
        wine::target::<Plain>(
            &config,
            &game(&install),
            &launch_target(&install.join("Game.exe"), &[]),
            HashMap::new(),
            None,
        )
        .unwrap()
    };

    let (on, off) = (started(true), started(false));

    assert!(options(&on, "--env").contains(&"NPT_MAX_FRAME_LATENCY=1"));
    assert_eq!(options(&on, "--low-latency"), ["on"]);
    assert!(options(&off, "--low-latency").is_empty());
    assert!(options(&on, "--max-drawables").is_empty());
    assert!(options(&off, "--max-drawables").is_empty());
    config.settings.scroll_percent = 50;
    let slower = wine::target::<Plain>(
        &config,
        &game(&install),
        &launch_target(&install.join("Game.exe"), &[]),
        HashMap::new(),
        None,
    )
    .unwrap();
    assert!(options(&slower, "--env").contains(&"WINE_OBELISK_SCROLL_PERCENT=50"));
    assert!(
        !options(&off, "--env")
            .iter()
            .any(|variable| variable.starts_with("NPT_MAX_FRAME_LATENCY="))
    );
    assert!(
        wine::Engine::Linux
            .reserved()
            .variables
            .contains(&"NPT_MAX_FRAME_LATENCY")
    );
}

/// A Steam game whose program is `Game/start_protected_game.exe`, in a
/// runtime that carries steam-hostpid.so when `host_pid`.
fn steam_target(root: &Path, host_pid: bool) -> (wine::Config, Target) {
    let install = root.join("install");
    fs::create_dir_all(install.join("Game")).unwrap();
    let program = install.join("Game/start_protected_game.exe");
    fs::write(&program, pe()).unwrap();
    let config = linux_config(root);
    if host_pid {
        fs::create_dir_all(config.runtime.join("guest")).unwrap();
        fs::write(config.runtime.join("guest").join(HOST_PID), b"elf").unwrap();
    }
    let target = wine::target::<SteamClient>(
        &config,
        &game(&install),
        &launch_target(&program, &["-eac"]),
        HashMap::new(),
        None,
    )
    .unwrap();
    (config, target)
}

#[test]
fn a_steam_game_starts_behind_steam_exe_with_valve_s_linux_client_and_its_session_s_values() {
    let (_directory, root) = installation();
    let (config, target) = steam_target(&root, true);

    assert_eq!(
        guest_command(&target),
        [
            r"C:\windows\system32\steam.exe",
            "/opt/game/Game/start_protected_game.exe",
            "-eac"
        ]
    );
    assert_eq!(target.arguments[6], "/opt/game/Game");
    let runtime = config.runtime.display();
    assert_eq!(
        options(&target, "--bind"),
        [
            format!("/opt/steam={runtime}/steam:ro"),
            format!("/opt/obelisk={runtime}/guest:ro"),
        ]
    );
    assert!(options(&target, "--env").contains(&"LD_PRELOAD=/opt/obelisk/steam-hostpid.so"));
    // The host's ports exist only once the session starts the game.
    assert_eq!(options(&target, "--pass"), ["SteamAppId", "Steam3Master"]);
}

#[test]
fn a_runtime_without_the_host_pid_library_preloads_nothing() {
    let (_directory, root) = installation();
    let (config, target) = steam_target(&root, false);

    assert_eq!(
        options(&target, "--bind"),
        [format!("/opt/steam={}/steam:ro", config.runtime.display())]
    );
    assert!(
        !options(&target, "--env")
            .iter()
            .any(|variable| variable.starts_with("LD_PRELOAD="))
    );
}

#[test]
fn the_guest_home_leads_lsteamclient_to_the_runtime_s_linux_steamclient() {
    let (_directory, root) = installation();
    let config = linux_config(&root);
    let link = home(&config.prefix).unwrap().join(".steam/sdk64");

    link_steam_client(&config).unwrap();
    assert_eq!(
        fs::read_link(&link).unwrap(),
        Path::new("/opt/steam/linux64")
    );
    link_steam_client(&config).unwrap();
    assert_eq!(
        fs::read_link(&link).unwrap(),
        Path::new("/opt/steam/linux64")
    );

    // A link elsewhere is replaced; anything else is never removed.
    fs::remove_file(&link).unwrap();
    std::os::unix::fs::symlink("/elsewhere", &link).unwrap();
    link_steam_client(&config).unwrap();
    assert_eq!(
        fs::read_link(&link).unwrap(),
        Path::new("/opt/steam/linux64")
    );
    fs::remove_file(&link).unwrap();
    fs::create_dir(&link).unwrap();
    assert!(matches!(link_steam_client(&config), Err(Error::Storage)));
    assert!(link.is_dir());
}

/// The servers record their arguments in `wsd.txt` and `server.txt` before
/// listening. The engine checks the render socket in the guest's bind and
/// records what it was asked to run in `engine.txt`.
fn recording_runtime(root: &Path) -> PathBuf {
    use std::os::unix::fs::PermissionsExt;
    let runtime = root.join("runtime");
    let script = |relative: &str, body: &str| {
        let path = runtime.join(relative);
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(&path, format!("#!/bin/sh\n{body}\n")).unwrap();
        fs::set_permissions(&path, fs::Permissions::from_mode(0o755)).unwrap();
    };
    script(
        "engine/wsd",
        r#"printf '%s\n' "$@" > "$OBELISK_TEST_ROOT/wsd.txt"
exec /usr/bin/nc -lU "$2/wsd.sock""#,
    );
    let server = r#"printf '%s\n' "$NPT_BACKEND $NPT_D3D12_LIBRARY_PATH" "$RENDER_SERVER_EXEC_PATH" \
    "residency set ${DMN_RESIDENCY_SET-default}" "${DXMT_APP_NAME-unset}" "${DXMT_SHADER_CACHE_PATH-unset}" \
    "$@" > "$OBELISK_TEST_ROOT/server.txt"
while [ "$#" -gt 1 ]; do
    [ "$1" = --socket-path ] && exec /usr/bin/nc -lU "$2"
    shift
done
exit 2"#;
    script("graphics/bin/virgl_test_server", server);
    script("graphics/x86_64/bin/virgl_test_server", server);
    script(
        "graphics/libexec/virgl_render_server",
        r#"echo "arm64 $*" >> "$OBELISK_TEST_ROOT/servers.txt""#,
    );
    script(
        "graphics/x86_64/libexec/virgl_render_server",
        r#"echo "Intel $*" >> "$OBELISK_TEST_ROOT/servers.txt""#,
    );
    script(
        "engine/fexdarwin-run",
        r#"sockets=${FEXDARWIN_BIND#*;/run/obelisk=}
[ -S "${sockets%%;*}/vtest.sock" ] || exit 1
{ printf '%s\n' "$FEXDARWIN_BIND" "files $(ulimit -S -n)"; printf '%s\n' "$@"; } > "$OBELISK_TEST_ROOT/engine.txt""#,
    );
    runtime
}

/// Runs the launcher with `options` and the program `Game.exe`, from an
/// environment with `variables` and the Finder's 256 open files.
fn run_launcher(root: &Path, options: &[&str], variables: &[(&str, &str)]) -> (String, String) {
    run_launcher_of(&recording_runtime(root), root, options, variables);
    (
        fs::read_to_string(root.join("engine.txt")).unwrap(),
        fs::read_to_string(root.join("server.txt")).unwrap(),
    )
}

/// Runs the launcher of `runtime` so, to its end.
fn run_launcher_of(runtime: &Path, root: &Path, options: &[&str], variables: &[(&str, &str)]) {
    let mut command = Command::new("/bin/bash");
    command
        .arg("-c")
        .arg(r#"ulimit -S -n 256; exec /bin/bash -c "$0" "$@""#)
        .arg(LAUNCHER)
        .arg("obelisk-linux-engine")
        .arg(runtime)
        .arg(root.join("home"))
        .arg(root.join("install"))
        .arg("/opt/game")
        .args(options)
        .args(["--", "/opt/game/Game.exe", "-flag"])
        .env_clear()
        .env("PATH", "/usr/bin:/bin")
        .env("TMPDIR", root)
        .env("OBELISK_TEST_ROOT", root)
        .envs(variables.iter().copied());
    let status = command.stdin(Stdio::null()).status().unwrap();
    assert!(status.success(), "{status:?}");
}

#[test]
fn the_launcher_hands_the_guest_its_binds_its_variables_and_the_session_s_values() {
    let (_directory, root) = installation();
    let runtime = root.join("runtime");

    let (engine, server) = run_launcher(
        &root,
        &[
            "--graphics",
            "dxmt",
            "--bind",
            "/opt/steam=/runtime/steam:ro",
            "--env",
            "WINEPREFIX=/home/user/prefix",
            "--pass",
            "Steam3Master",
            "--pass",
            "SteamClientService",
        ],
        &[("Steam3Master", "127.0.0.1:5000")],
    );

    let lines: Vec<&str> = engine.lines().collect();
    assert!(
        lines[0].starts_with(&format!(
            "/opt/wine={}/wine:ro;/home/user={};/opt/game={};/run/obelisk=",
            runtime.display(),
            root.join("home").display(),
            root.join("install").display()
        )),
        "{}",
        lines[0]
    );
    assert!(
        lines[0].ends_with(";/opt/steam=/runtime/steam:ro"),
        "{}",
        lines[0]
    );
    // The Finder's 256 files are not enough for Wine.
    let files: u64 = lines[1].strip_prefix("files ").unwrap().parse().unwrap();
    assert!(files >= 10240, "{files}");
    let variables: Vec<&str> = lines
        .windows(2)
        .filter(|pair| pair[0] == "--env" && !pair[1].starts_with("TZ="))
        .map(|pair| pair[1])
        .collect();
    assert_eq!(
        variables,
        [
            "WINEPREFIX=/home/user/prefix",
            "Steam3Master=127.0.0.1:5000"
        ]
    );
    assert!(lines.ends_with(&["sh", "/opt/game/Game.exe", "-flag"]));
    let dxmt = runtime.join("graphics/dxmt-native.framework/Versions/A/dxmt-native");
    assert_eq!(
        server.lines().next().unwrap(),
        format!("dxmt {}", dxmt.display())
    );
    assert_eq!(server.lines().nth(2).unwrap(), "residency set default");
}

#[test]
fn the_launcher_starts_the_window_server_with_the_render_resolution_and_frame_rate_it_was_given() {
    for options in [
        &[][..],
        &["--render-percent", "50"],
        &["--render-percent", "50", "--frame-rate", "60"],
    ] {
        let (_directory, root) = installation();

        let (engine, _) = run_launcher(&root, options, &[]);

        // Its folder is the launcher's own, named after its pid.
        let recorded = fs::read_to_string(root.join("wsd.txt")).unwrap();
        let lines: Vec<&str> = recorded.lines().collect();
        assert_eq!(lines[0], "--dir", "{options:?}");
        assert!(lines[1].starts_with("obelisk-engine-"), "{options:?}");
        assert_eq!(lines[2..], *options, "{options:?}");
        // The render resolution and the frame rate are the window server's
        // alone: the guest and its Wine never see them.
        assert!(!engine.contains("--render-percent"), "{engine}");
        assert!(!engine.contains("--frame-rate"), "{engine}");
    }
}

#[test]
fn a_window_server_that_asks_the_launcher_to_end_while_it_ends_keeps_the_game_s_exit_status() {
    use std::os::unix::fs::PermissionsExt;
    let (_directory, root) = installation();
    let runtime = recording_runtime(&root);
    // wsd stopped with a window still open asks its parent, the launcher, to
    // end the game.
    let wsd = runtime.join("engine/wsd");
    fs::write(
        &wsd,
        r#"#!/bin/sh
trap 'kill -TERM $PPID; kill $listener; exit 0' TERM
/usr/bin/nc -lU "$2/wsd.sock" &
listener=$!
wait $listener
"#,
    )
    .unwrap();
    fs::set_permissions(&wsd, fs::Permissions::from_mode(0o755)).unwrap();

    run_launcher_of(&runtime, &root, &[], &[]);
}

#[test]
fn the_launcher_s_game_bundle_is_a_game_that_says_when_game_mode_is_kept_off() {
    for (options, off) in [(&[][..], false), (&["--game-mode", "off"], true)] {
        let (_directory, root) = installation();

        run_launcher(&root, options, &[("OBELISK_APP_NAME", "My Game")]);

        let bundle = root.join("obelisk-apps/My-Game/My Game.app");
        let plist = fs::read_to_string(bundle.join("Contents/Info.plist")).unwrap();
        assert!(plist.contains("public.app-category.games"), "{plist}");
        assert_eq!(
            plist.contains("<key>LSSupportsGameMode</key><false/>"),
            off,
            "{plist}"
        );
    }
}

#[test]
fn the_guest_gets_the_mac_s_time_zone_unless_the_caller_passes_one() {
    // The guest root has no zone file: without TZ, every program ran in UTC.
    let mac = fs::read("/etc/localtime").ok().and_then(|zone| {
        let text = String::from_utf8_lossy(&zone).into_owned();
        let rule: String = text
            .trim_end()
            .rsplit('\n')
            .next()?
            .chars()
            .filter(|c| c.is_ascii_graphic() || *c == ' ')
            .collect();
        (!rule.is_empty()).then(|| format!("TZ={rule}"))
    });
    for (options, expected) in [
        (&[][..], mac.clone()),
        (&["--env", "TZ=UTC0"][..], Some("TZ=UTC0".to_owned())),
    ] {
        let (_directory, root) = installation();

        let (engine, _) = run_launcher(&root, options, &[]);

        let lines: Vec<&str> = engine.lines().collect();
        let zones: Vec<&str> = lines
            .windows(2)
            .filter(|pair| pair[0] == "--env" && pair[1].starts_with("TZ="))
            .map(|pair| pair[1])
            .collect();
        assert_eq!(
            zones,
            expected.iter().map(String::as_str).collect::<Vec<_>>()
        );
    }
}

#[test]
fn the_launcher_hands_the_guest_none_of_the_locale_in_its_own_environment() {
    let (_directory, root) = installation();

    let (engine, _) = run_launcher(
        &root,
        &["--env", "LC_ALL=it_IT.UTF-8"],
        &[
            ("LANG", "fr_FR.UTF-8"),
            ("LC_ALL", "de_DE.UTF-8"),
            ("LC_CTYPE", "de_DE.UTF-8"),
        ],
    );

    // Only the variables the caller names reach the guest: the locale of the
    // launcher's own process, which the game's environment holds, does not.
    let lines: Vec<&str> = engine.lines().collect();
    let variables: Vec<&str> = lines
        .windows(2)
        .filter(|pair| pair[0] == "--env" && !pair[1].starts_with("TZ="))
        .map(|pair| pair[1])
        .collect();
    assert_eq!(variables, ["LC_ALL=it_IT.UTF-8"]);
}

#[test]
fn the_guest_speaks_the_locale_its_launch_settings_carry_and_no_other() {
    let (_directory, root) = installation();
    let environment = |locale: Option<&str>| {
        let mut config = linux_config(&root);
        config.settings.locale = locale.map(str::to_owned);
        config.settings.variables =
            std::collections::BTreeMap::from([("ZZ_PROFILE".to_owned(), "1".to_owned())]);
        guest_environment(&config)
    };
    let names = |environment: &[(String, String)]| -> Vec<String> {
        environment.iter().map(|(name, _)| name.clone()).collect()
    };

    // A locale no runner has, so no process environment can stand in for it.
    let with = environment(Some("tl_PH"));

    assert!(with.contains(&("LC_ALL".into(), "tl_PH.UTF-8".into())));
    assert!(
        with.contains(&("LANG".into(), "en_US.UTF-8".into())),
        "Wine takes nothing from LANG"
    );
    // The chain: the engine's own variables, then the locale, then the
    // profile's.
    assert_eq!(
        names(&with)[names(&with).len() - 2..],
        ["LC_ALL", "ZZ_PROFILE"]
    );
    assert!(
        !names(&environment(None))
            .iter()
            .any(|name| name == "LC_ALL")
    );
}

#[test]
fn the_launcher_enables_multiple_render_clients_on_both_backends() {
    for backend in ["dxmt", "d3dmetal"] {
        let (_directory, root) = installation();
        let (_, server) = run_launcher(&root, &["--graphics", backend], &[]);

        assert!(
            server.lines().any(|arg| arg == "--multi-clients"),
            "{backend}: {server}"
        );
    }
}

#[test]
fn the_launcher_runs_d3dmetal_in_the_intel_render_server() {
    let (_directory, root) = installation();

    let (_, server) = run_launcher(&root, &["--graphics", "d3dmetal"], &[]);

    let library = root.join("runtime/graphics/x86_64/lib/libd3dmetal-native.dylib");
    assert_eq!(
        server.lines().next().unwrap(),
        format!("d3dmetal {}", library.display())
    );
    // Buffers are resident per command buffer, not pinned in a residency set.
    assert_eq!(server.lines().nth(2).unwrap(), "residency set 0");
}

#[test]
fn each_backend_s_render_server_runs_from_its_own_bundle_inside_the_game_s() {
    use std::os::unix::fs::MetadataExt;
    // Metal keeps compiled shaders per bundle identifier: a server outside any
    // bundle shared one cache with every other, which DXMT's emptied.
    for (backend, source, translated) in [
        ("dxmt", "graphics/libexec/virgl_render_server", ""),
        (
            "d3dmetal",
            "graphics/x86_64/libexec/virgl_render_server",
            "Intel --obelisk-translate\nIntel --obelisk-translate\n",
        ),
    ] {
        let (_directory, root) = installation();
        let helper = root.join(format!(
            "obelisk-apps/My-Game/My Game.app/Contents/Helpers/{backend}.app"
        ));
        let executable = helper.join("Contents/MacOS/virgl_render_server");
        let mut copies = Vec::new();

        for _ in 0..2 {
            let (_, server) = run_launcher(
                &root,
                &["--graphics", backend],
                &[("OBELISK_APP_NAME", "My Game")],
            );
            assert_eq!(server.lines().nth(1).unwrap(), executable.to_str().unwrap());
            copies.push(fs::metadata(&executable).unwrap().ino());
        }

        assert_eq!(
            fs::read(&executable).unwrap(),
            fs::read(root.join("runtime").join(source)).unwrap()
        );
        // The copy stays from one launch to the next, with its Rosetta
        // translation, and the Intel one is translated before the game.
        assert_eq!(copies[0], copies[1]);
        let runs = fs::read_to_string(root.join("servers.txt")).unwrap_or_default();
        assert_eq!(runs, translated);
        let plist = fs::read_to_string(helper.join("Contents/Info.plist")).unwrap();
        assert!(
            plist.contains(&format!(
                "<string>com.zagrios.obelisk.game.My-Game.{backend}</string>"
            )),
            "{plist}"
        );
    }
}

#[test]
fn the_launcher_refuses_an_option_it_does_not_know_or_a_variable_name_that_is_not_one() {
    let (_directory, root) = installation();
    let runtime = recording_runtime(&root);
    for options in [&["--other", "x"][..], &["--pass", "A;B"], &["--env"]] {
        let status = Command::new("/bin/bash")
            .arg("-c")
            .arg(LAUNCHER)
            .arg("obelisk-linux-engine")
            .arg(&runtime)
            .arg(root.join("home"))
            .arg(root.join("install"))
            .arg("/opt/game")
            .args(options)
            .args(["--", "/opt/game/Game.exe"])
            .env_clear()
            .env("TMPDIR", &root)
            .stdin(Stdio::null())
            .status()
            .unwrap();
        assert_eq!(status.code(), Some(2), "{options:?}");
    }
    assert!(!root.join("engine.txt").exists());
}

/// A release whose Intel render servers and Obelisk's Intel helper only
/// record that they ran, into `calls`; the helper succeeds unless `failing`.
fn translating_release(root: &Path, failing: bool) -> (wine::Config, PathBuf) {
    use std::os::unix::fs::PermissionsExt;
    let config = linux_config(root);
    let config = wine::Config {
        runtime: root.join("release/linux"),
        settings: Settings {
            graphics: wine::Graphics::D3DMetal,
            ..config.settings.clone()
        },
        ..config
    };
    let helpers = root.join("Helpers");
    let calls = root.join("calls");
    let script = |path: PathBuf, body: String| {
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(&path, format!("#!/bin/sh\n{body}\n")).unwrap();
        fs::set_permissions(&path, fs::Permissions::from_mode(0o755)).unwrap();
    };
    let record = format!(r#"echo "$(basename "$0") $*" >> "{}""#, calls.display());
    let server = config.runtime.join("graphics/x86_64");
    script(server.join("bin/virgl_test_server"), record.clone());
    script(server.join("libexec/virgl_render_server"), record.clone());
    let exit = if failing { "exit 1" } else { "exit 0" };
    script(
        helpers.join(crate::package::SDK_INTEL),
        format!("{record}\n{exit}"),
    );
    (config, calls)
}

#[test]
fn d3dmetal_is_translated_once_per_runtime_and_macos_build_before_its_first_game() {
    let (_directory, root) = installation();
    let (config, calls) = translating_release(&root, false);
    let helpers = root.join("Helpers");

    translate_d3dmetal(&config, &helpers);

    let server = config.runtime.join("graphics/x86_64");
    assert_eq!(
        fs::read_to_string(&calls)
            .unwrap()
            .lines()
            .collect::<Vec<_>>(),
        [
            "virgl_test_server --obelisk-translate".to_owned(),
            "virgl_render_server --obelisk-translate".to_owned(),
            format!(
                "{} warm-d3dmetal {} {}",
                crate::package::SDK_INTEL,
                server.join("lib/libd3dmetal-native.dylib").display(),
                root.join("release/lib/external/D3DMetal.framework")
                    .display()
            ),
        ]
    );
    let record = config.runtime.join(TRANSLATED);
    assert_eq!(fs::read_to_string(&record).ok(), macos_build());

    fs::remove_file(&calls).unwrap();
    translate_d3dmetal(&config, &helpers);
    assert!(!calls.exists(), "already translated");

    // A macOS update drops Rosetta's translations.
    fs::write(&record, "an older build").unwrap();
    translate_d3dmetal(&config, &helpers);
    assert_eq!(fs::read_to_string(&calls).unwrap().lines().count(), 3);
}

#[test]
fn a_failed_translation_is_tried_again_and_a_dxmt_game_needs_none() {
    let (_directory, root) = installation();
    let (config, calls) = translating_release(&root, true);
    let helpers = root.join("Helpers");

    translate_d3dmetal(&config, &helpers);
    assert!(!config.runtime.join(TRANSLATED).exists());
    translate_d3dmetal(&config, &helpers);
    assert_eq!(fs::read_to_string(&calls).unwrap().lines().count(), 6);

    fs::remove_file(&calls).unwrap();
    let dxmt = wine::Config {
        settings: Settings {
            graphics: wine::Graphics::Dxmt,
            ..config.settings.clone()
        },
        ..config
    };
    translate_d3dmetal(&dxmt, &helpers);
    assert!(!calls.exists());
}

/// macOS itself follows the switch from one launch of a game to the next,
/// which it did not while the launcher only rewrote the bundle's Info.plist.
/// The window server here is an app that goes full screen, and the engine
/// asks `gamepolicyctl`, which Xcode ships, whether Game Mode is on. It takes
/// the screen for a few seconds at each launch.
#[test]
#[ignore]
fn macos_follows_game_mode_from_one_launch_to_the_next() {
    use std::os::unix::fs::PermissionsExt;
    let (_directory, root) = installation();
    let runtime = recording_runtime(&root);
    let source = root.join("wsd.swift");
    fs::write(
        &source,
        r#"import AppKit
let app = NSApplication.shared
app.setActivationPolicy(.regular)
let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
                      styleMask: [.titled, .resizable], backing: .buffered, defer: false)
window.collectionBehavior = [.fullScreenPrimary]
window.makeKeyAndOrderFront(nil)
app.activate(ignoringOtherApps: true)
DispatchQueue.main.asyncAfter(deadline: .now() + 1) { window.toggleFullScreen(nil) }
app.run()
"#,
    )
    .unwrap();
    let wsd = runtime.join("engine/wsd");
    let built = Command::new("/usr/bin/xcrun")
        .args(["swiftc", "-O", "-o"])
        .args([&wsd, &source])
        .status()
        .unwrap();
    assert!(built.success(), "{built:?}");
    // This window server listens on no socket: the launcher waits its five
    // seconds for one, by when the window is full screen.
    let engine = runtime.join("engine/fexdarwin-run");
    fs::write(
        &engine,
        "#!/bin/sh\nsleep 2\n/usr/bin/xcrun gamepolicyctl game-mode status > \"$OBELISK_TEST_ROOT/game-mode.txt\"\n",
    )
    .unwrap();
    fs::set_permissions(&engine, fs::Permissions::from_mode(0o755)).unwrap();

    for (options, on) in [
        (&[][..], true),
        (&["--game-mode", "off"], false),
        (&[], true),
    ] {
        run_launcher_of(&runtime, &root, options, &[("OBELISK_APP_NAME", "My Game")]);

        let status = fs::read_to_string(root.join("game-mode.txt")).unwrap();
        let first = status.lines().next().unwrap_or_default();
        assert_eq!(first.contains("on"), on, "{options:?}: {status}");
    }
}

/// End to end on an installed engine runtime, through `prepare` and the
/// launcher as a launch runs them: `OBELISK_LINUX_ENGINE_RUNTIME` names the
/// runtime, `OBELISK_LINUX_ENGINE_PROGRAM` a Windows program that exits by
/// itself, `OBELISK_LINUX_ENGINE_ARGUMENTS` its arguments, and
/// `OBELISK_LINUX_ENGINE_GRAPHICS=d3dmetal` its renderer. It opens a window.
#[test]
#[ignore]
fn smoke() {
    let runtime = PathBuf::from(std::env::var("OBELISK_LINUX_ENGINE_RUNTIME").unwrap());
    let program = PathBuf::from(std::env::var("OBELISK_LINUX_ENGINE_PROGRAM").unwrap());
    let arguments = std::env::var("OBELISK_LINUX_ENGINE_ARGUMENTS").unwrap_or_default();
    let (_directory, root) = installation();
    let install = root.join("install");
    fs::create_dir_all(&install).unwrap();
    let executable = install.join(program.file_name().unwrap());
    fs::copy(&program, &executable).unwrap();
    let config = wine::Config {
        runtime,
        prefix: root.join("Prefixes/game-linux/prefix"),
        log: root.join("logs/game.log"),
        settings: Settings {
            engine: wine::Engine::Linux,
            graphics: match std::env::var("OBELISK_LINUX_ENGINE_GRAPHICS").as_deref() {
                Ok("d3dmetal") => wine::Graphics::D3DMetal,
                _ => wine::Graphics::Dxmt,
            },
            ..Settings::default()
        },
    };
    let arguments: Vec<&str> = arguments.split_whitespace().collect();
    let launch = launch_target(&executable, &arguments);

    let locations = crate::wine::tests::locations(&root);
    wine::prepare(&config, &locations, &install, &launch, &Plain).unwrap();
    let target =
        wine::target::<Plain>(&config, &game(&install), &launch, HashMap::new(), None).unwrap();
    let output = Command::new(&target.executable)
        .args(&target.arguments)
        .current_dir(&target.working_directory)
        .stdin(Stdio::null())
        .output()
        .unwrap();
    println!("{}", String::from_utf8_lossy(&output.stdout));
    let errors = String::from_utf8_lossy(&output.stderr);
    println!(
        "{}",
        errors
            .lines()
            .rev()
            .take(15)
            .collect::<Vec<_>>()
            .into_iter()
            .rev()
            .collect::<Vec<_>>()
            .join("\n")
    );
    assert!(output.status.success(), "{:?}", output.status);
}

#[test]
fn wine_mono_from_voile_release_is_bound_and_enables_mscoree() {
    let (_directory, root) = installation();
    let install = root.join("install");
    fs::create_dir_all(&install).unwrap();
    let executable = install.join("Launcher.exe");
    fs::write(&executable, pe()).unwrap();
    let launched = launch_target(&executable, &[]);
    let mut config = linux_config(&root);
    config.settings.engine = wine::Engine::ProtonGe;
    let mono_dir = config.runtime.parent().unwrap().join("share/wine/mono");
    fs::create_dir_all(mono_dir.join("wine-mono-10.4.1")).unwrap();

    let target =
        wine::target::<Plain>(&config, &game(&install), &launched, HashMap::new(), None).unwrap();
    let bound = options(&target, "--bind");
    assert_eq!(
        bound,
        vec![format!("/usr/share/wine/mono={}:ro", mono_dir.display())]
    );
    let overrides = options(&target, "--env")
        .into_iter()
        .find_map(|entry| entry.strip_prefix("WINEDLLOVERRIDES=").map(str::to_owned))
        .unwrap();
    assert_eq!(overrides, "mshtml=;winemenubuilder.exe=d;d3d11,dxgi,d3d12=n");
}

#[test]
fn vr_headless_passes_headless_flag_only_in_vr_mode() {
    let (_directory, root) = installation();
    let install = root.join("install");
    fs::create_dir_all(&install).unwrap();
    let executable = install.join("VRChat.exe");
    fs::write(&executable, pe()).unwrap();
    let launched = launch_target(&executable, &[]);

    let mut flat = linux_config(&root);
    flat.settings.vr_headless = true;
    let flat_target =
        wine::target::<Plain>(&flat, &game(&install), &launched, HashMap::new(), None).unwrap();
    assert!(options(&flat_target, "--headless").is_empty());
    let flat_vars = options(&flat_target, "--env");
    assert!(!flat_vars.contains(&"NPT_VR_HEADLESS_MIRROR=1"));
    assert!(
        !flat_vars
            .iter()
            .any(|v| v.starts_with("NPT_PRESENT_QUEUE=")),
        "{flat_vars:?}"
    );

    let mut vr = linux_config(&root);
    vr.settings.vr_mode = crate::vr::VrMode::OpenXr;
    vr.settings.vr_headless = true;
    vr.settings.low_latency = true;
    let vr_target =
        wine::target::<Plain>(&vr, &game(&install), &launched, HashMap::new(), None).unwrap();
    assert_eq!(options(&vr_target, "--headless"), vec!["on"]);
    assert_eq!(options(&vr_target, "--frame-rate"), vec!["0"]);
    assert!(options(&vr_target, "--low-latency").is_empty());
    assert!(options(&vr_target, "--max-drawables").is_empty());
    let vr_vars = options(&vr_target, "--env");
    assert!(vr_vars.contains(&"NPT_VR_HEADLESS_MIRROR=1"), "{vr_vars:?}");
    assert!(vr_vars.contains(&"NPT_PRESENT_QUEUE=0"), "{vr_vars:?}");
    assert!(vr_vars.contains(&"NPT_WSD_PACING=off"), "{vr_vars:?}");

    let mut vr_visible = linux_config(&root);
    vr_visible.settings.vr_mode = crate::vr::VrMode::OpenXr;
    vr_visible.settings.vr_headless = false;
    let visible_target =
        wine::target::<Plain>(&vr_visible, &game(&install), &launched, HashMap::new(), None)
            .unwrap();
    assert!(options(&visible_target, "--headless").is_empty());
    assert_eq!(options(&visible_target, "--frame-rate"), vec!["0"]);
    let visible_vars = options(&visible_target, "--env");
    assert!(!visible_vars.contains(&"NPT_VR_HEADLESS_MIRROR=1"));
    assert!(visible_vars.contains(&"NPT_WSD_PACING=off"), "{visible_vars:?}");
    assert!(visible_vars.contains(&"NPT_PRESENT_QUEUE=3"), "{visible_vars:?}");
}

#[test]
fn ready_runs_storefront_prerequisites_in_the_linux_engine_and_records_successes() {
    use std::os::unix::fs::PermissionsExt;

    let (_directory, root) = installation();
    let install = root.join("install");
    let openal = install.join("_CommonRedist/OpenAL/2.0.7.0/oalinst.exe");
    let vc_cmd = install.join("_CommonRedist/vcredist/2022/Microsoft Visual C++ 2022 x64.cmd");
    let vc_exe = install.join("_CommonRedist/vcredist/2022/VC_redist.x64.exe");
    let failing = install.join("_CommonRedist/fail/fail.exe");
    for file in [&openal, &vc_cmd, &vc_exe, &failing] {
        fs::create_dir_all(file.parent().unwrap()).unwrap();
        fs::write(file, "").unwrap();
    }

    let config = linux_config(&root);
    fs::create_dir_all(config.runtime.join("engine")).unwrap();
    fs::create_dir_all(config.runtime.join("windows")).unwrap();
    fs::create_dir_all(config.runtime.join("wine/lib/wine/x86_64-windows")).unwrap();
    for dll in DIRECT3D {
        fs::write(config.runtime.join("windows").join(dll), pe()).unwrap();
    }
    for dll in [NEPTUNE, "advapi32.dll", "cryptbase.dll"] {
        fs::write(
            config.runtime.join("wine/lib/wine/x86_64-windows").join(dll),
            pe(),
        )
        .unwrap();
    }
    // Pretend prefix is already initialized so ready() skips wineboot and runs prerequisites.
    fs::create_dir_all(config.prefix.join("drive_c/windows/system32")).unwrap();
    fs::write(config.prefix.join("system.reg"), "").unwrap();

    let calls = root.join("prereq-calls.log");
    let wrapper = config.runtime.join("engine/run-with-timeout.sh");
    fs::write(
        &wrapper,
        format!(
            "#!/bin/sh\nprintf 'BIND=%s\\n' \"$FEXDARWIN_BIND\" >> \"{0}\"\nprintf 'ARGS=%s\\n' \"$*\" >> \"{0}\"\ncase \"$*\" in\n  *fail.exe*) exit 1 ;;\n  *VC_redist.x64.exe*) exit 102 ;;\n  *) exit 0 ;;\nesac\n",
            calls.display()
        ),
    )
    .unwrap();
    fs::set_permissions(&wrapper, fs::Permissions::from_mode(0o755)).unwrap();
    fs::write(config.runtime.join("engine/fexdarwin-run"), "").unwrap();

    let host_win_install = wine::windows_path(&install);
    struct WithPrereqs(Vec<wine::Prerequisite>);
    impl wine::Storefront for WithPrereqs {
        fn prerequisites(&self) -> Result<Vec<wine::Prerequisite>, Error> {
            Ok(self.0.clone())
        }
    }
    let storefront = WithPrereqs(vec![
        wine::Prerequisite {
            id: "openal".into(),
            programs: vec![(openal.clone(), "/s".into())],
        },
        wine::Prerequisite {
            id: "vcredist".into(),
            programs: vec![
                (vc_cmd.clone(), format!("/dir {host_win_install}\\data")),
                (vc_exe.clone(), "/q /norestart".into()),
            ],
        },
        wine::Prerequisite {
            id: "failing".into(),
            programs: vec![(failing.clone(), String::new())],
        },
    ]);

    let locations = crate::wine::tests::locations(&root);
    let executable = install.join("grid.exe");
    fs::write(&executable, pe()).unwrap();
    let launched = launch_target(&executable, &[]);

    wine::prepare(&config, &locations, &install, &launched, &storefront).unwrap();

    let logged = fs::read_to_string(&calls).unwrap();
    assert!(logged.contains("/opt/game/_CommonRedist/OpenAL/2.0.7.0/oalinst.exe /s"), "{logged}");
    assert!(logged.contains("cmd /c Z:\\opt\\game\\_CommonRedist\\vcredist\\2022\\Microsoft Visual C++ 2022 x64.cmd /dir Z:\\opt\\game\\data"), "{logged}");
    assert!(logged.contains("CX_HIDE_BUILTIN_VERSION_RESOURCES=1"), "{logged}");
    assert!(logged.contains("/opt/game/_CommonRedist/vcredist/2022/VC_redist.x64.exe /q /norestart"), "{logged}");
    assert!(logged.contains(&format!("/opt/game={}", install.display())), "{logged}");
    assert_eq!(
        fs::read_to_string(config.prefix.join(crate::wine::prerequisites::RECORD)).unwrap(),
        "openal\nvcredist"
    );

    // Second launch skips completed prerequisites and only retries the failed one.
    fs::write(&calls, "").unwrap();
    wine::prepare(&config, &locations, &install, &launched, &storefront).unwrap();
    let second = fs::read_to_string(&calls).unwrap();
    assert!(!second.contains("oalinst.exe"), "{second}");
    assert!(!second.contains("VC_redist.x64.exe"), "{second}");
    assert!(second.contains("fail.exe"), "{second}");
}

#[test]
fn metal_hud_is_disabled_by_default_and_scoped_to_wsd_when_opted_in() {
    use std::os::unix::fs::PermissionsExt;

    let (_directory, root) = installation();
    let install = root.join("install");
    fs::create_dir_all(&install).unwrap();
    fs::write(install.join("Game.exe"), pe()).unwrap();

    // Default: no --metal-hud flag and inherited MTL_HUD_ENABLED is stripped.
    let config = linux_config(&root);
    let target = wine::target::<Plain>(
        &config,
        &game(&install),
        &launch_target(&install.join("Game.exe"), &[]),
        HashMap::from([(crate::metal_hud::ENABLED.to_owned(), "1".to_owned())]),
        None,
    )
    .unwrap();
    assert!(options(&target, "--metal-hud").is_empty());
    assert!(!target.environment.contains_key(crate::metal_hud::ENABLED));

    // Launch Settings toggle emits --metal-hud on; log-only variable emits --metal-hud log.
    let mut visible_cfg = linux_config(&root);
    visible_cfg.settings.performance_hud = true;
    let visible_target = wine::target::<Plain>(
        &visible_cfg,
        &game(&install),
        &launch_target(&install.join("Game.exe"), &[]),
        HashMap::new(),
        None,
    )
    .unwrap();
    assert_eq!(options(&visible_target, "--metal-hud"), ["on"]);

    let mut log_cfg = linux_config(&root);
    log_cfg.settings.variables.insert(
        crate::metal_hud::TELEMETRY_OPT_IN.to_owned(),
        "1".to_owned(),
    );
    let log_target = wine::target::<Plain>(
        &log_cfg,
        &game(&install),
        &launch_target(&install.join("Game.exe"), &[]),
        HashMap::new(),
        None,
    )
    .unwrap();
    assert_eq!(options(&log_target, "--metal-hud"), ["log"]);

    // Verify launch.sh strips inherited MTL_HUD_ENABLED and isolates opt-in to wsd only.
    let runtime = recording_runtime(&root);
    let wsd = runtime.join("engine/wsd");
    fs::write(
        &wsd,
        r#"#!/bin/sh
printf '%s:%s\n' "${MTL_HUD_ENABLED-unset}" "${MTL_HUD_OPACITY-unset}" > "$OBELISK_TEST_ROOT/wsd-hud.txt"
printf '%s\n' "$@" > "$OBELISK_TEST_ROOT/wsd.txt"
exec /usr/bin/nc -lU "$2/wsd.sock"
"#,
    )
    .unwrap();
    fs::set_permissions(&wsd, fs::Permissions::from_mode(0o755)).unwrap();
    let vtest = runtime.join("graphics/bin/virgl_test_server");
    fs::write(
        &vtest,
        r#"#!/bin/sh
printf '%s:%s\n' "${MTL_HUD_ENABLED-unset}" "${MTL_HUD_OPACITY-unset}" > "$OBELISK_TEST_ROOT/vtest-hud.txt"
while [ $# -gt 0 ]; do
    if [ "$1" = --socket-path ]; then
        exec /usr/bin/nc -lU "$2"
    fi
    shift
done
exit 2
"#,
    )
    .unwrap();
    fs::set_permissions(&vtest, fs::Permissions::from_mode(0o755)).unwrap();

    run_launcher_of(&runtime, &root, &[], &[("MTL_HUD_ENABLED", "1")]);
    assert_eq!(
        fs::read_to_string(root.join("wsd-hud.txt")).unwrap().trim(),
        "unset:unset"
    );
    assert_eq!(
        fs::read_to_string(root.join("vtest-hud.txt")).unwrap().trim(),
        "unset:unset"
    );

    run_launcher_of(&runtime, &root, &["--metal-hud", "on"], &[]);
    assert_eq!(
        fs::read_to_string(root.join("wsd-hud.txt")).unwrap().trim(),
        "1:1"
    );
    assert_eq!(
        fs::read_to_string(root.join("vtest-hud.txt")).unwrap().trim(),
        "unset:unset"
    );

    run_launcher_of(&runtime, &root, &[], &[("OBELISK_METAL_HUD", "1")]);
    assert_eq!(
        fs::read_to_string(root.join("wsd-hud.txt")).unwrap().trim(),
        "1:1"
    );
    assert_eq!(
        fs::read_to_string(root.join("vtest-hud.txt")).unwrap().trim(),
        "unset:unset"
    );

    run_launcher_of(&runtime, &root, &["--metal-hud", "log"], &[]);
    assert_eq!(
        fs::read_to_string(root.join("wsd-hud.txt")).unwrap().trim(),
        "1:0"
    );
    assert_eq!(
        fs::read_to_string(root.join("vtest-hud.txt")).unwrap().trim(),
        "unset:unset"
    );

    run_launcher_of(&runtime, &root, &[], &[("OBELISK_METAL_HUD_LOG", "1")]);
    assert_eq!(
        fs::read_to_string(root.join("wsd-hud.txt")).unwrap().trim(),
        "1:0"
    );
    assert_eq!(
        fs::read_to_string(root.join("vtest-hud.txt")).unwrap().trim(),
        "unset:unset"
    );

    // Explicit --metal-hud off overrides inherited OBELISK_METAL_HUD=1.
    run_launcher_of(
        &runtime,
        &root,
        &["--metal-hud", "off"],
        &[("OBELISK_METAL_HUD", "1"), ("OBELISK_METAL_HUD_LOG", "1")],
    );
    assert_eq!(
        fs::read_to_string(root.join("wsd-hud.txt")).unwrap().trim(),
        "unset:unset"
    );

    // Mixed-case / whitespace OBELISK_METAL_HUD=" True " and '=' in OBELISK_APP_NAME work cleanly.
    run_launcher_of(
        &runtime,
        &root,
        &[],
        &[("OBELISK_METAL_HUD", " True "), ("OBELISK_APP_NAME", "Game=Test")],
    );
    assert_eq!(
        fs::read_to_string(root.join("wsd-hud.txt")).unwrap().trim(),
        "1:1"
    );

    // Invalid --metal-hud value exits with 2.
    let status = Command::new("/bin/bash")
        .arg("-c")
        .arg(LAUNCHER)
        .arg("obelisk-linux-engine")
        .arg(&runtime)
        .arg(root.join("home"))
        .arg(root.join("install"))
        .arg("/opt/game")
        .args(["--metal-hud", "invalid", "--", "/opt/game/Game.exe"])
        .env_clear()
        .env("TMPDIR", &root)
        .stdin(Stdio::null())
        .status()
        .unwrap();
    assert_eq!(status.code(), Some(2));
}

#[test]
fn smart_frame_pacing_matches_display_refresh_for_metalfx_and_respects_overrides() {
    let (_directory, root) = installation();
    let install = root.join("install");
    fs::create_dir_all(&install).unwrap();
    fs::write(install.join("Game.exe"), pe()).unwrap();

    // Base config without MetalFX or explicit cap stays uncapped.
    let base = linux_config(&root);
    assert_eq!(effective_frame_cap(&base, Some(60), None), None);
    assert_eq!(effective_frame_cap(&base, Some(120), None), None);

    // MetalFX FrameGen auto-matches display refresh (falling back to 60 Hz when unknown).
    let mut fg = linux_config(&root);
    fg.settings.metalfx_framegen = true;
    assert_eq!(effective_frame_cap(&fg, Some(60), None), Some(60));
    assert_eq!(effective_frame_cap(&fg, Some(120), None), Some(120));
    assert_eq!(effective_frame_cap(&fg, None, None), Some(60));

    // MetalFX Spatial without FrameGen stays uncapped regardless of panel refresh.
    let mut spatial = linux_config(&root);
    spatial.settings.metalfx_spatial = true;
    assert_eq!(effective_frame_cap(&spatial, Some(60), None), None);
    assert_eq!(effective_frame_cap(&spatial, Some(120), None), None);

    // Explicit OBELISK_SMART_PACING=0/off disables auto-pacing; =1 or Hz forces it.
    assert_eq!(effective_frame_cap(&fg, Some(60), Some("0")), None);
    assert_eq!(effective_frame_cap(&fg, Some(60), Some("off")), None);
    assert_eq!(effective_frame_cap(&base, Some(60), Some("1")), Some(60));
    assert_eq!(effective_frame_cap(&base, Some(120), Some("72")), Some(72));

    // Per-game variable override beats host environment override.
    let mut var_off = fg.clone();
    var_off
        .settings
        .variables
        .insert(SMART_PACING_ENV.to_owned(), "0".to_owned());
    assert_eq!(effective_frame_cap(&var_off, Some(60), Some("1")), None);

    // Explicit Launch Settings frame_cap always wins over smart pacing.
    let mut explicit = fg.clone();
    explicit.settings.frame_cap = Some(48);
    assert_eq!(effective_frame_cap(&explicit, Some(60), Some("0")), Some(48));

    // VR mode never applies desktop smart pacing.
    let mut vr = fg.clone();
    vr.settings.vr_mode = crate::vr::VrMode::OpenXr;
    assert_eq!(effective_frame_cap(&vr, Some(60), None), None);

    // Zero display_rate must never trigger <= 60 Hz Spatial cap of 0 Hz.
    assert_eq!(effective_frame_cap(&spatial, Some(0), None), None);

    // Supervisor handoff fields (`display_rate`, `host_smart_pacing`, `host_metal_hud*`)
    // take effect even inside `.env_clear()` supervisors without GUI atomics or host env.
    let mut fg_supervised = fg.clone();
    fg_supervised.settings.display_rate = Some(120);
    let fg_supervised_target = wine::target::<Plain>(
        &fg_supervised,
        &game(&install),
        &launch_target(&install.join("Game.exe"), &[]),
        HashMap::new(),
        None,
    )
    .unwrap();
    assert_eq!(options(&fg_supervised_target, "--frame-rate"), ["120"]);
    let fg_vars = options(&fg_supervised_target, "--env");
    assert!(fg_vars.contains(&"NPT_WSD_PACING=latch"), "{fg_vars:?}");
    assert!(fg_vars.contains(&"WINE_GL_FRAME_LOCK=120"), "{fg_vars:?}");

    let mut spatial_60 = spatial.clone();
    spatial_60.settings.display_rate = Some(60);
    spatial_60.settings.host_metal_hud = Some("1".to_owned());
    let spatial_target = wine::target::<Plain>(
        &spatial_60,
        &game(&install),
        &launch_target(&install.join("Game.exe"), &[]),
        HashMap::new(),
        None,
    )
    .unwrap();
    assert_eq!(options(&spatial_target, "--frame-rate"), ["0"]);
    assert_eq!(options(&spatial_target, "--metal-hud"), ["on"]);
    assert!(
        options(&spatial_target, "--env").contains(&"NPT_WSD_PACING=off"),
        "{:?}",
        options(&spatial_target, "--env")
    );

    let mut host_pacing = base.clone();
    host_pacing.settings.host_smart_pacing = Some("72".to_owned());
    host_pacing.settings.host_metal_hud_log = Some("1".to_owned());
    let host_target = wine::target::<Plain>(
        &host_pacing,
        &game(&install),
        &launch_target(&install.join("Game.exe"), &[]),
        HashMap::new(),
        None,
    )
    .unwrap();
    assert_eq!(options(&host_target, "--frame-rate"), ["72"]);
    assert_eq!(options(&host_target, "--metal-hud"), ["log"]);

    // Low-latency capped Spatial without FrameGen emits --frame-rate + --low-latency on
    // without forcing --max-drawables 2 (which halves 120 Hz ProMotion throughput) or NPT_WSD_PACING=latch.
    let mut low_lat_spatial = spatial_60.clone();
    low_lat_spatial.settings.frame_cap = Some(60);
    low_lat_spatial.settings.low_latency = true;
    let low_lat_target = wine::target::<Plain>(
        &low_lat_spatial,
        &game(&install),
        &launch_target(&install.join("Game.exe"), &[]),
        HashMap::new(),
        None,
    )
    .unwrap();
    assert_eq!(options(&low_lat_target, "--frame-rate"), ["60"]);
    assert_eq!(options(&low_lat_target, "--low-latency"), ["on"]);
    assert!(options(&low_lat_target, "--max-drawables").is_empty());
    let low_lat_vars = options(&low_lat_target, "--env");
    assert!(
        !low_lat_vars.iter().any(|v| v.starts_with("NPT_WSD_PACING=")),
        "{low_lat_vars:?}"
    );
    assert!(low_lat_vars.contains(&"WINE_GL_FRAME_LOCK=60"), "{low_lat_vars:?}");

    // End-to-end wine::target emits --frame-rate and NPT_WSD_PACING=latch for FrameGen.
    let fg_target = wine::target::<Plain>(
        &fg,
        &game(&install),
        &launch_target(&install.join("Game.exe"), &[]),
        HashMap::new(),
        None,
    )
    .unwrap();
    let expected_rate = crate::launch_settings::display_rate()
        .unwrap_or(60)
        .to_string();
    assert_eq!(options(&fg_target, "--frame-rate"), [expected_rate.as_str()]);
    let vars = options(&fg_target, "--env");
    assert!(vars.contains(&"NPT_WSD_PACING=latch"), "{vars:?}");
    assert!(
        vars.contains(&format!("WINE_GL_FRAME_LOCK={expected_rate}").as_str()),
        "{vars:?}"
    );
}

#[test]
fn dxmt_msaa_discard_respects_vr_defaults_overrides_and_backend() {
    let (_directory, root) = installation();
    let install = root.join("install");
    fs::create_dir_all(&install).unwrap();
    let executable = install.join("Game.exe");
    fs::write(&executable, pe()).unwrap();
    let launched = launch_target(&executable, &[]);

    // Desktop default without overrides omits --dxmt-msaa-discard.
    let desktop = linux_config(&root);
    assert_eq!(effective_dxmt_msaa_discard(&desktop), None);
    let desktop_target =
        wine::target::<Plain>(&desktop, &game(&install), &launched, HashMap::new(), None).unwrap();
    assert!(options(&desktop_target, "--dxmt-msaa-discard").is_empty());

    // VR default (Installation::new sets vr_dxmt_msaa_discard=true when toggle file is missing)
    // enables --dxmt-msaa-discard on.
    let locations = crate::wine::tests::locations(&root);
    let mut vr_choices = crate::launch_settings::Choices::default();
    vr_choices.engine = Some(wine::Engine::Linux);
    vr_choices.graphics = Some(wine::Graphics::Dxmt);
    vr_choices.vr_mode = Some(crate::vr::VrMode::OpenXr);
    let vr_view = crate::launch_settings::View {
        settings: Settings {
            engine: wine::Engine::Linux,
            graphics: wine::Graphics::Dxmt,
            vr_mode: crate::vr::VrMode::OpenXr,
            ..Settings::default()
        },
        choices: vr_choices,
        default_engine: wine::Engine::Linux,
        default_graphics: [wine::Graphics::Dxmt; crate::launch_settings::ENGINES.len()],
        arm64_available: false,
        minimum_voile: None,
    };
    let vr_inst = wine::Installation::new(
        &locations,
        crate::profile::Game::Steam { app_id: 438100 },
        wine::Install::new(&install),
        vr_view.clone(),
    )
    .unwrap();
    let vr_cfg = wine::Config {
        runtime: desktop.runtime.clone(),
        prefix: vr_inst.prefix().to_path_buf(),
        log: desktop.log.clone(),
        settings: vr_inst.settings.clone(),
    };
    assert_eq!(effective_dxmt_msaa_discard(&vr_cfg), Some(true));
    let vr_target =
        wine::target::<Plain>(&vr_cfg, &game(&install), &launched, HashMap::new(), None).unwrap();
    assert_eq!(options(&vr_target, "--dxmt-msaa-discard"), ["on"]);

    // VR toggle off disables vr_dxmt_msaa_discard.
    fs::create_dir_all(&locations.vr_data).unwrap();
    fs::write(locations.vr_data.join("msaa-discard-toggle.txt"), "0\n").unwrap();
    let vr_off_inst = wine::Installation::new(
        &locations,
        crate::profile::Game::Steam { app_id: 438100 },
        wine::Install::new(&install),
        vr_view,
    )
    .unwrap();
    let vr_off_cfg = wine::Config {
        runtime: desktop.runtime.clone(),
        prefix: vr_off_inst.prefix().to_path_buf(),
        log: desktop.log.clone(),
        settings: vr_off_inst.settings.clone(),
    };
    assert_eq!(effective_dxmt_msaa_discard(&vr_off_cfg), None);
    let vr_off_target =
        wine::target::<Plain>(&vr_off_cfg, &game(&install), &launched, HashMap::new(), None)
            .unwrap();
    assert!(options(&vr_off_target, "--dxmt-msaa-discard").is_empty());

    // Variable override beats both VR default and host override.
    let mut var_off = vr_cfg.clone();
    var_off
        .settings
        .variables
        .insert(DXMT_MSAA_DISCARD_ENV.to_owned(), "0".to_owned());
    var_off.settings.host_dxmt_msaa_discard = Some("1".to_owned());
    assert_eq!(effective_dxmt_msaa_discard(&var_off), Some(false));
    let var_off_target =
        wine::target::<Plain>(&var_off, &game(&install), &launched, HashMap::new(), None).unwrap();
    assert_eq!(options(&var_off_target, "--dxmt-msaa-discard"), ["off"]);

    // Host env opt-in enables it on Desktop DXMT.
    let mut host_on = desktop.clone();
    host_on.settings.host_dxmt_msaa_discard = Some("true".to_owned());
    assert_eq!(effective_dxmt_msaa_discard(&host_on), Some(true));
    let host_on_target =
        wine::target::<Plain>(&host_on, &game(&install), &launched, HashMap::new(), None).unwrap();
    assert_eq!(options(&host_on_target, "--dxmt-msaa-discard"), ["on"]);

    // D3DMetal and compatibility mode skip DXMT MSAA discard even in VR or with host override.
    let mut d3dmetal = vr_cfg.clone();
    d3dmetal.settings.graphics = wine::Graphics::D3DMetal;
    d3dmetal.settings.host_dxmt_msaa_discard = Some("1".to_owned());
    assert_eq!(effective_dxmt_msaa_discard(&d3dmetal), None);
    let d3dmetal_target =
        wine::target::<Plain>(&d3dmetal, &game(&install), &launched, HashMap::new(), None).unwrap();
    assert!(options(&d3dmetal_target, "--dxmt-msaa-discard").is_empty());

    let mut compat = vr_cfg.clone();
    compat.settings.compatibility = true;
    assert_eq!(effective_dxmt_msaa_discard(&compat), None);
}

#[test]
fn vrchat_linux_launch_forwards_winencpu_8_and_sets_ipv4_gai_conf() {
    let (_directory, root) = installation();
    let install = root.join("install");
    fs::create_dir_all(&install).unwrap();
    let executable = install.join("start_protected_game.exe");
    fs::write(&executable, pe()).unwrap();
    let launched = launch_target(&executable, &[]);

    let profile = crate::profile::of(crate::profile::Game::Steam { app_id: 438100 }, &install);
    let mut cfg = linux_config(&root);
    cfg.settings.variables = profile.variables.clone();
    let etc = cfg.runtime.join("root/etc");
    fs::create_dir_all(&etc).unwrap();
    let gai_conf = etc.join("gai.conf");
    fs::write(&gai_conf, "#precedence ::ffff:0:0/96  100\n").unwrap();

    let target = wine::target::<Plain>(&cfg, &game(&install), &launched, HashMap::new(), None).unwrap();
    let env_opts = options(&target, "--env");
    assert!(
        env_opts.contains(&"WINENCPU=8"),
        "expected WINENCPU=8 in guest env: {env_opts:?}"
    );
    let after_first = fs::read_to_string(&gai_conf).unwrap();
    assert!(
        after_first
            .lines()
            .any(|l| l.trim() == "precedence ::ffff:0:0/96  100"),
        "expected uncommented IPv4 precedence in gai.conf: {after_first:?}"
    );

    // Idempotent on subsequent launches.
    let _ = wine::target::<Plain>(&cfg, &game(&install), &launched, HashMap::new(), None).unwrap();
    let after_second = fs::read_to_string(&gai_conf).unwrap();
    assert_eq!(after_first, after_second);
}

#[test]
fn ensure_guest_ipv4_preference_handles_missing_and_custom_gai_conf() {
    let tmp = tempfile::tempdir().unwrap();
    let etc = tmp.path().join("etc");
    fs::create_dir_all(&etc).unwrap();
    let gai_conf = etc.join("gai.conf");

    // Creates gai.conf when missing inside an existing etc/ directory.
    ensure_guest_ipv4_preference(tmp.path());
    let created = fs::read_to_string(&gai_conf).unwrap();
    assert!(created.contains("precedence ::ffff:0:0/96  100"));

    // Respects a custom uncommented rule without duplicating it.
    let custom = "precedence ::ffff:0:0/96 90\n";
    fs::write(&gai_conf, custom).unwrap();
    ensure_guest_ipv4_preference(tmp.path());
    assert_eq!(fs::read_to_string(&gai_conf).unwrap(), custom);
}

#[test]
fn extra_logging_disabled_toggle_forwards_quiet_flags_and_filters_periodic_spam() {
    let (_directory, root) = installation();
    let install = root.join("install");
    fs::create_dir_all(&install).unwrap();
    let executable = install.join("VRChat.exe");
    fs::write(&executable, pe()).unwrap();
    let launched = launch_target(&executable, &[]);

    let locations = crate::wine::tests::locations(&root);
    assert!(wine::extra_logging_disabled(&locations.library));
    fs::create_dir_all(&locations.library).unwrap();
    fs::write(locations.library.join(wine::QUIET_LOGGING_FILE), "0\n").unwrap();
    assert!(!wine::extra_logging_disabled(&locations.library));
    fs::write(locations.library.join(wine::QUIET_LOGGING_FILE), "1\n").unwrap();
    assert!(wine::extra_logging_disabled(&locations.library));

    let mut cfg = linux_config(&root);
    cfg.settings.extra_logging_disabled = wine::extra_logging_disabled(&locations.library);
    let target = wine::target::<Plain>(&cfg, &game(&install), &launched, HashMap::new(), None).unwrap();
    assert_eq!(options(&target, "--quiet-logging"), ["on"]);
    let env_opts = options(&target, "--env");
    assert!(env_opts.contains(&"DXMT_LOG_LEVEL=err"), "{env_opts:?}");
    assert!(env_opts.contains(&"NPT_WSI_QUIET=1"), "{env_opts:?}");
    assert!(env_opts.contains(&"QUESTVRBRIDGE_QUIET_LOG=1"), "{env_opts:?}");
    assert!(env_opts.contains(&"OBELISK_QUIET_LOGGING=1"), "{env_opts:?}");

    // Verify launch.sh's quiet filter drops periodic healthy present/alive spam
    // while keeping startup presents, non-zero timeouts, and real errors.
    let runtime = recording_runtime(&root);
    let fex = runtime.join("engine/fexdarwin-run");
    fs::write(
        &fex,
        "#!/bin/bash\n\
         echo 'neptune unixlib wsi (wsd): 1 presents (0 shown events), last 1: interval avg 0.000 ms, fence wait avg 1.000 ms, pacing wait avg 0.000 ms, pacing timeouts 0, presents without fence 0, fence timeouts 0, window 1' >&2\n\
         echo 'neptune unixlib wsi (wsd): 60 presents (56 shown events), last 57: interval avg 11.100 ms, fence wait avg 2.000 ms, pacing wait avg 0.000 ms, pacing timeouts 0, presents without fence 0, fence timeouts 0, window 1' >&2\n\
         echo 'neptune unixlib wsi (wsd): 120 presents (116 shown events), last 60: interval avg 11.100 ms, fence wait avg 2.000 ms, pacing wait avg 0.000 ms, pacing timeouts 0, presents without fence 0, fence timeouts 1, window 1' >&2\n\
         echo 'neptune unixlib wsi (wsd): alive: 300 presents, 300 shown events, 300 drains, in flight 0, window 1' >&2\n\
         echo '2026-12-21 13:29:35.446 wsd[40183:11781845] [libMTLHud] Metric com.apple.hud-stat.fps already exist' >&2\n\
         echo 'preloader: Warning: failed to reserve range 00007ffffe000000-00007fffffff0000' >&2\n\
         echo 'warn:  GetCurrentThread not implemented.' >&2\n\
         echo '0024:err:module:import_dll Library foo.dll not found' >&2\n",
    )
    .unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        fs::set_permissions(&fex, fs::Permissions::from_mode(0o755)).unwrap();
    }
    let home = root.join("home");
    fs::create_dir_all(&home).unwrap();
    let out = Command::new("/bin/bash")
        .args([
            "-c",
            LAUNCHER,
            "obelisk-linux-engine",
            runtime.to_str().unwrap(),
            home.to_str().unwrap(),
            install.to_str().unwrap(),
            "/opt/game",
            "--quiet-logging",
            "on",
            "--",
            "/opt/game/VRChat.exe",
        ])
        .output()
        .unwrap();
    assert!(out.status.success(), "{:?}", String::from_utf8_lossy(&out.stderr));
    let stderr = String::from_utf8_lossy(&out.stderr);
    assert!(stderr.contains("1 presents"), "startup present should stay: {stderr}");
    assert!(!stderr.contains("60 presents"), "healthy periodic present should be dropped: {stderr}");
    assert!(stderr.contains("fence timeouts 1"), "timeout present should stay: {stderr}");
    assert!(!stderr.contains("alive:"), "alive heartbeat should be dropped: {stderr}");
    assert!(!stderr.contains("[libMTLHud]"), "libMTLHud duplicate metric should be dropped: {stderr}");
    assert!(!stderr.contains("preloader: Warning:"), "preloader warning should be dropped: {stderr}");
    assert!(!stderr.contains("GetCurrentThread not implemented"), "DXMT stub warning should be dropped: {stderr}");
    assert!(stderr.contains("Library foo.dll not found"), "real Wine errors must stay: {stderr}");
}

#[test]
fn optional_d3d9_and_d3d10core_are_furnished_and_enabled_when_present() {
    let (_directory, root) = installation();
    let install = root.join("install");
    fs::create_dir_all(&install).unwrap();
    let executable = install.join("Game.exe");
    fs::write(&executable, pe()).unwrap();
    let config = linux_config(&root);
    let launched = launch_target(&executable, &[]);

    // Without d3d9.dll / d3d10core.dll in runtime/windows/, WINEDLLOVERRIDES stays d3d11,dxgi,d3d12=n
    // and furnish_optional_direct3d is a clean no-op.
    libraries::furnish_optional_direct3d(&config).unwrap();
    let target_without =
        wine::target::<Plain>(&config, &game(&install), &launched, HashMap::new(), None).unwrap();
    let ov_without = options(&target_without, "--env")
        .into_iter()
        .find_map(|entry| entry.strip_prefix("WINEDLLOVERRIDES=").map(str::to_owned))
        .unwrap();
    assert_eq!(
        ov_without,
        "mscoree,mshtml=;winemenubuilder.exe=d;d3d11,dxgi,d3d12=n"
    );

    // Place valid x86_64 PE stubs for d3d9.dll and d3d10core.dll in runtime/windows/.
    fs::create_dir_all(&config.prefix).unwrap();
    let win_dir = config.runtime.join("windows");
    fs::create_dir_all(&win_dir).unwrap();
    fs::write(win_dir.join("d3d9.dll"), pe()).unwrap();
    fs::write(win_dir.join("d3d10core.dll"), pe()).unwrap();

    libraries::furnish_optional_direct3d(&config).unwrap();
    let sys32 = config.prefix.join("drive_c/windows/system32");
    assert!(sys32.join("d3d9.dll").is_file());
    assert!(sys32.join("d3d10core.dll").is_file());

    let target_with =
        wine::target::<Plain>(&config, &game(&install), &launched, HashMap::new(), None).unwrap();
    let ov_with = options(&target_with, "--env")
        .into_iter()
        .find_map(|entry| entry.strip_prefix("WINEDLLOVERRIDES=").map(str::to_owned))
        .unwrap();
    assert_eq!(
        ov_with,
        "mscoree,mshtml=;winemenubuilder.exe=d;d3d11,dxgi,d3d12,d3d9,d3d10core=n"
    );
}

#[test]
fn wow64_32bit_libraries_are_furnished_into_syswow64_when_present() {
    let (_directory, root) = installation();
    let config = linux_config(&root);
    fs::create_dir_all(&config.prefix).unwrap();

    let pe32 = crate::pe::tests::Fixture {
        machine: crate::pe::tests::I386,
        ..crate::pe::tests::Fixture::default()
    }
    .bytes();

    // Missing windows/i386 is a clean no-op.
    libraries::furnish_wow64(&config, "wine").unwrap();
    let syswow64 = config.prefix.join("drive_c/windows/syswow64");
    assert!(!syswow64.exists());

    // Stage 32-bit Direct3D DLLs and 32-bit Wine bridge DLLs.
    let win32 = config.runtime.join("windows/i386");
    let wine32 = config.runtime.join("wine/lib/wine/i386-windows");
    fs::create_dir_all(&win32).unwrap();
    fs::create_dir_all(&wine32).unwrap();
    for dll in ["d3d11.dll", "dxgi.dll", "d3d12.dll", "d3d9.dll", "d3d10core.dll"] {
        fs::write(win32.join(dll), &pe32).unwrap();
    }
    for dll in ["nptunix.dll", "advapi32.dll", "cryptbase.dll"] {
        fs::write(wine32.join(dll), &pe32).unwrap();
    }

    libraries::furnish_wow64(&config, "wine").unwrap();
    for dll in [
        "d3d11.dll",
        "dxgi.dll",
        "d3d12.dll",
        "d3d9.dll",
        "d3d10core.dll",
        "nptunix.dll",
        "advapi32.dll",
        "cryptbase.dll",
    ] {
        assert!(syswow64.join(dll).is_file(), "missing syswow64/{dll}");
    }
}

#[test]
fn x87_reduced_precision_is_enabled_only_for_32_bit_games() {
    let (_directory, root) = installation();
    let install = root.join("install");
    fs::create_dir_all(&install).unwrap();

    let pe32 = crate::pe::tests::Fixture {
        machine: crate::pe::tests::I386,
        ..crate::pe::tests::Fixture::default()
    }
    .bytes();
    let pe64 = pe();
    let exe32 = install.join("Game32.exe");
    let exe64 = install.join("Game64.exe");
    fs::write(&exe32, &pe32).unwrap();
    fs::write(&exe64, &pe64).unwrap();

    let config = linux_config(&root);
    let target32 = wine::target::<Plain>(
        &config,
        &game(&install),
        &launch_target(&exe32, &[]),
        HashMap::new(),
        None,
    )
    .unwrap();
    let target64 = wine::target::<Plain>(
        &config,
        &game(&install),
        &launch_target(&exe64, &[]),
        HashMap::new(),
        None,
    )
    .unwrap();

    assert_eq!(options(&target32, "--x87-reduced-precision"), ["on"]);
    assert!(options(&target64, "--x87-reduced-precision").is_empty());
}

#[test]
fn a_prefix_whose_fonts_lead_to_the_mac_s_has_them_bound_in_its_guest() {
    let (_directory, root) = installation();
    let install = root.join("install");
    fs::create_dir_all(&install).unwrap();
    let executable = install.join("Game.exe");
    fs::write(&executable, pe()).unwrap();
    let launched = launch_target(&executable, &[]);
    let config = linux_config(&root);
    let bound = format!("{FONTS}={}:ro", wine::fonts::MAC);

    // The guest of a prefix that does not link to the Mac's fonts sees none.
    assert!(!binds(&config, None).unwrap().contains(FONTS));

    fs::create_dir_all(config.prefix.join("drive_c/windows/Fonts")).unwrap();
    wine::fonts::furnish(&config.prefix, Path::new(FONTS));

    // The Fonts folder stays a writable directory whose files link into the
    // guest's folder, which the engine binds to the Mac's for the game, and
    // for wineboot and the installers before it.
    let fonts_dir = config.prefix.join("drive_c/windows/Fonts");
    assert!(fs::symlink_metadata(&fonts_dir).unwrap().is_dir());
    assert_eq!(
        fs::read_link(fonts_dir.join("Arial.ttf")).unwrap(),
        Path::new(FONTS).join("Arial.ttf")
    );
    let target =
        wine::target::<Plain>(&config, &game(&install), &launched, HashMap::new(), None).unwrap();
    assert_eq!(options(&target, "--bind"), [bound.as_str()]);
    assert!(
        binds(&config, None)
            .unwrap()
            .split(';')
            .any(|bind| bind == bound)
    );
}
