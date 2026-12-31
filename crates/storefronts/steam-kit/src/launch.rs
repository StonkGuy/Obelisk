//! Resolve publisher-provided launch options without executing a game or a shell.
use std::path::Path;

use obelisk_core::{
    Platform,
    launch::{LaunchDirectory, LaunchTarget, StoreLaunchOption},
};

use crate::cm::{AppInfo, ContentLicenses, LaunchConfig, supports_platform};

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct LaunchPlan {
    pub app_id: u32,
    pub platform: Platform,
    pub target: LaunchTarget,
}

#[derive(Debug, thiserror::Error)]
#[error("{0}")]
pub struct LaunchError(String);

/// The caller checks account ownership and the installation receipt first.
/// `branch` is the one the installation holds, none for `public`.
pub fn plan(
    app: &AppInfo,
    owned: &ContentLicenses,
    platform: Platform,
    branch: Option<&str>,
    directory: &Path,
) -> Result<LaunchPlan, LaunchError> {
    plan_option(app, owned, platform, branch, directory, None)
}

/// Like `plan`, but resolves a specific publisher launch entry when
/// `option_index` is `Some`.
pub fn plan_option(
    app: &AppInfo,
    owned: &ContentLicenses,
    platform: Platform,
    branch: Option<&str>,
    directory: &Path,
    option_index: Option<u32>,
) -> Result<LaunchPlan, LaunchError> {
    if !supports_platform(&app.os_list, platform) {
        return Err(LaunchError(
            "backend.steam.launch.platformUnavailable".into(),
        ));
    }
    let root = LaunchDirectory::new(directory).map_err(shared_error)?;
    let config = match option_index {
        Some(index) => app
            .launch_configs
            .get(index as usize)
            .filter(|config| supports_platform(&config.os_list, platform))
            .filter(|config| {
                config
                    .required_dlc
                    .is_none_or(|id| owned.apps.contains(&id))
            })
            .ok_or_else(|| LaunchError("backend.steam.launch.noCompatibleConfiguration".into()))?,
        None => default_configuration(app, owned, platform, branch).ok_or_else(|| {
            LaunchError("backend.steam.launch.noCompatibleConfiguration".into())
        })?,
    };
    // EA publishes a handoff to EA app in place of a local program.
    // Never pass a store link to a shell or the system URL handler.
    if is_ea_launcher_link(&config.executable) {
        return Err(LaunchError("backend.steam.launch.eaAppRequired".into()));
    }
    let target = root
        .resolve(
            platform,
            install_relative(&config.executable),
            &config.arguments,
            install_relative(&config.working_directory),
        )
        .map_err(shared_error)?;
    Ok(LaunchPlan {
        app_id: app.app_id,
        platform,
        target,
    })
}

/// Publisher-provided launch options available for this installed build,
/// ordered with the default launch option first. Only entries whose
/// executable exists inside `directory` are returned.
pub fn options(
    app: &AppInfo,
    owned: &ContentLicenses,
    platform: Platform,
    branch: Option<&str>,
    directory: &Path,
) -> Vec<StoreLaunchOption> {
    if !supports_platform(&app.os_list, platform) {
        return Vec::new();
    }
    let Ok(root) = LaunchDirectory::new(directory) else {
        return Vec::new();
    };
    let default_ptr = default_configuration(app, owned, platform, branch)
        .map(|config| config as *const LaunchConfig);
    let eligible = |config: &&LaunchConfig| {
        supports_platform(&config.os_list, platform)
            && config
                .required_dlc
                .is_none_or(|id| owned.apps.contains(&id))
            && !config.launch_type.eq_ignore_ascii_case("uninstall")
            && !config.launch_type.eq_ignore_ascii_case("update")
            && !is_ea_launcher_link(&config.executable)
    };
    let branch_matches = |config: &LaunchConfig, target_branch: Option<&str>| {
        config
            .beta_key
            .as_deref()
            .is_none_or(|branches| names_branch(branches, target_branch))
    };
    let matching_branch: Vec<(usize, &LaunchConfig)> = app
        .launch_configs
        .iter()
        .enumerate()
        .filter(|(_, config)| eligible(config) && branch_matches(config, branch))
        .collect();
    let candidates = if !matching_branch.is_empty() {
        matching_branch
    } else if branch.is_some() {
        let public: Vec<(usize, &LaunchConfig)> = app
            .launch_configs
            .iter()
            .enumerate()
            .filter(|(_, config)| eligible(config) && branch_matches(config, None))
            .collect();
        if !public.is_empty() {
            public
        } else {
            app.launch_configs
                .iter()
                .enumerate()
                .filter(|(_, config)| eligible(config))
                .collect()
        }
    } else {
        app.launch_configs
            .iter()
            .enumerate()
            .filter(|(_, config)| eligible(config))
            .collect()
    };

    let mut result = Vec::new();
    for (idx, config) in candidates {
        let Ok(index) = u32::try_from(idx) else {
            continue;
        };
        if root
            .resolve(
                platform,
                install_relative(&config.executable),
                &config.arguments,
                install_relative(&config.working_directory),
            )
            .is_err()
        {
            continue;
        }
        let is_default = default_ptr == Some(config as *const LaunchConfig);
        let title = option_title(app, config, is_default);
        result.push(StoreLaunchOption {
            index,
            title,
            executable: config.executable.clone(),
            is_default,
        });
    }
    if let Some(pos) = result.iter().position(|opt| opt.is_default)
        && pos > 0
    {
        let default = result.remove(pos);
        result.insert(0, default);
    }
    result
}

fn default_configuration<'a>(
    app: &'a AppInfo,
    owned: &ContentLicenses,
    platform: Platform,
    branch: Option<&str>,
) -> Option<&'a LaunchConfig> {
    configuration_on(app, owned, platform, branch)
        .or_else(|| fallback_configuration(app, platform, "vr"))
        .or_else(|| fallback_configuration(app, platform, "config"))
}

fn is_ea_launcher_link(executable: &str) -> bool {
    executable
        .split_once("://")
        .is_some_and(|(scheme, _)| {
            scheme.eq_ignore_ascii_case("steam2ea") || scheme.eq_ignore_ascii_case("link2ea")
        })
}

fn option_title(app: &AppInfo, config: &LaunchConfig, is_default: bool) -> String {
    let trimmed = config.description.trim();
    if !trimmed.is_empty() {
        return trimmed.to_owned();
    }
    if is_default && !app.name.trim().is_empty() {
        return app.name.trim().to_owned();
    }
    if config.launch_type.eq_ignore_ascii_case("config") {
        return "Configure".into();
    }
    if config.launch_type.eq_ignore_ascii_case("editor") {
        return "Editor".into();
    }
    if config.launch_type.eq_ignore_ascii_case("vr") {
        return "VR Mode".into();
    }
    let normalized = config.executable.replace('\\', "/");
    normalized
        .rsplit('/')
        .next()
        .filter(|name| !name.is_empty())
        .unwrap_or(&config.executable)
        .to_owned()
}

/// Pick a program the platform supports and the account can run.
/// Prefer the installed branch, then the public branch. Some publishers
/// use a different name for the public branch, so try the remaining
/// eligible programs if neither branch has one.
pub(crate) fn configuration_on<'a>(
    app: &'a AppInfo,
    owned: &ContentLicenses,
    platform: Platform,
    branch: Option<&str>,
) -> Option<&'a LaunchConfig> {
    let options = app
        .launch_configs
        .iter()
        .filter(|config| supports_platform(&config.os_list, platform))
        .filter(|config| {
            config
                .required_dlc
                .is_none_or(|id| owned.apps.contains(&id))
        });
    let on_branch = |branch| {
        preferred(options.clone().filter(|config| {
            config
                .beta_key
                .as_deref()
                .is_none_or(|branches| names_branch(branches, branch))
        }))
    };
    on_branch(branch)
        .or_else(|| branch.and_then(|_| on_branch(None)))
        .or_else(|| preferred(options))
}

/// A fallback launch entry (`"vr"` for VR-only games such as Half-Life: Alyx,
/// or `"config"` when a publisher tags a platform's only launcher as `"config"`,
/// as Danganronpa 1 & 2 do on Windows). Only starting a game falls back to it:
/// neither establishes a platform's build during installation.
fn fallback_configuration<'a>(
    app: &'a AppInfo,
    platform: Platform,
    launch_type: &str,
) -> Option<&'a LaunchConfig> {
    app.launch_configs
        .iter()
        .filter(|config| supports_platform(&config.os_list, platform))
        .filter(|config| config.launch_type.eq_ignore_ascii_case(launch_type))
        .min_by_key(|config| {
            (
                config.os_list.is_empty(),
                config.os_arch.as_deref() == Some("32"),
            )
        })
}

/// The best of `options` to start: the best ranked type, then one that names
/// its platform, then one not built for 32-bit.
fn preferred<'a>(options: impl Iterator<Item = &'a LaunchConfig>) -> Option<&'a LaunchConfig> {
    options
        .filter_map(|config| launch_rank(config).map(|rank| (config, rank)))
        .min_by_key(|(config, rank)| {
            (
                *rank,
                config.os_list.is_empty(),
                config.os_arch.as_deref() == Some("32"),
            )
        })
        .map(|(config, _)| config)
}

/// Whether a launch option's branches include `installed`, none for the
/// public one, which publishers name `public` or, as The Outlast Trials
/// does, `default`. One option may serve several branches, which publishers
/// separate with commas, as Hell Clock's program does with `default, alpha,
/// press`, or with spaces, as Hunt's test programs do with `qa_testroom
/// latest`. A branch name holds neither, so splitting on both cannot cut one
/// in two.
fn names_branch(branches: &str, installed: Option<&str>) -> bool {
    let names: &[&str] = match &installed {
        Some(branch) => std::slice::from_ref(branch),
        None => &["public", "default"],
    };
    branches
        .split(|c: char| c == ',' || c.is_whitespace())
        .filter(|branch| !branch.is_empty())
        .any(|branch| names.iter().any(|name| branch.eq_ignore_ascii_case(name)))
}

/// Steam joins launch paths onto the install folder, so publishers may write
/// `/Bin/game.exe`. Only one separator goes: `\\server` stays a network path.
fn install_relative(path: &str) -> &str {
    path.strip_prefix(['/', '\\']).unwrap_or(path)
}

fn shared_error(error: obelisk_core::launch::LaunchError) -> LaunchError {
    LaunchError(format!("backend.steam.launch.{}", error.key_suffix()))
}

fn launch_rank(config: &LaunchConfig) -> Option<u8> {
    // Special config, uninstall, editor and VR entries must not become the
    // default. `plan()` falls back to `"vr"` and `"config"` only when no
    // normal game entry exists for the platform.
    match config.launch_type.to_ascii_lowercase().as_str() {
        "default" => Some(0),
        "" | "none" => Some(1),
        "option1" | "option2" | "option3" | "option4" => Some(2),
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    // Unless a case grants a DLC, only the base game is available.
    fn plan(
        app: &AppInfo,
        platform: Platform,
        branch: Option<&str>,
        directory: &Path,
    ) -> Result<LaunchPlan, LaunchError> {
        super::plan(
            app,
            &ContentLicenses::default(),
            platform,
            branch,
            directory,
        )
    }

    fn configuration(app: &AppInfo, platform: Platform) -> Option<&LaunchConfig> {
        configuration_on(app, &ContentLicenses::default(), platform, None)
    }

    fn app(configs: Vec<LaunchConfig>) -> AppInfo {
        AppInfo {
            app_id: 42,
            name: "Fixture".into(),
            os_list: vec!["macos".into(), "windows".into()],
            free_to_download: false,
            branches: Vec::new(),
            depots: vec![],
            launch_configs: configs,
            cloud: None,
            tree: crate::kv::Kv::Object(Vec::new()),
        }
    }
    fn config(executable: &str, os: &str, kind: &str) -> LaunchConfig {
        LaunchConfig {
            executable: executable.into(),
            arguments: "--title \"My game\"".into(),
            working_directory: String::new(),
            description: String::new(),
            launch_type: kind.into(),
            os_list: vec![os.into()],
            os_arch: None,
            beta_key: None,
            required_dlc: None,
        }
    }
    fn file(root: &Path, relative: &str) {
        let path = root.join(relative);
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        std::fs::write(path, b"fixture, never executed").unwrap();
    }

    #[test]
    fn ea_launcher_links_explain_the_requirement_without_opening_a_url() {
        let root = tempfile::tempdir().unwrap();
        for link in [
            "steam2ea://launchgame/1237970?platform=steam&theme=tf2",
            "link2ea://launchgame/3405690?platform=steam&theme=fc26",
        ] {
            let app = app(vec![config(link, "windows", "")]);
            assert_eq!(
                plan(&app, Platform::Windows, None, root.path())
                    .unwrap_err()
                    .to_string(),
                "backend.steam.launch.eaAppRequired"
            );
        }
        let other = app(vec![config("https://example.org", "windows", "")]);
        assert_eq!(
            plan(&other, Platform::Windows, None, root.path())
                .unwrap_err()
                .to_string(),
            "backend.steam.launch.invalidPath"
        );
    }

    #[test]
    fn selects_platform_and_default_game_without_running_setup() {
        let root = tempfile::tempdir().unwrap();
        file(root.path(), "game");
        file(root.path(), "game.exe");
        let app = app(vec![
            config("setup", "macos", "config"),
            config("game.exe", "windows", "default"),
            config("alternate", "macos", "option1"),
            config("game", "macos", "default"),
        ]);
        let plan = plan(&app, Platform::Mac, None, root.path()).unwrap();
        assert_eq!(
            Path::new(&plan.target.executable).file_name().unwrap(),
            "game"
        );
        assert_eq!(plan.target.arguments, ["--title", "My game"]);
        assert!(!plan.target.is_application_bundle);
    }

    #[test]
    fn starts_a_vr_entry_only_when_the_platform_has_no_other_game_entry() {
        // Half-Life: Alyx publishes a "vr" entry and a Workshop Tools "editor"
        // entry for Windows, and nothing else.
        let root = tempfile::tempdir().unwrap();
        file(root.path(), "game/bin/win64/hlvr.exe");
        file(root.path(), "game/bin/win64/hlvrcfg.exe");
        file(root.path(), "desktop.exe");
        let vr_only = app(vec![
            config("game/bin/win64/hlvr.exe", "windows", "vr"),
            config("game/bin/win64/hlvrcfg.exe", "windows", "editor"),
        ]);
        let plan_vr = plan(&vr_only, Platform::Windows, None, root.path()).unwrap();
        assert_eq!(
            Path::new(&plan_vr.target.executable).file_name().unwrap(),
            "hlvr.exe"
        );

        let both = app(vec![
            config("game/bin/win64/hlvr.exe", "windows", "vr"),
            config("desktop.exe", "windows", "default"),
        ]);
        let plan_both = plan(&both, Platform::Windows, None, root.path()).unwrap();
        assert_eq!(
            Path::new(&plan_both.target.executable).file_name().unwrap(),
            "desktop.exe"
        );
    }

    #[test]
    fn falls_back_to_config_launcher_when_it_is_the_only_platform_entry() {
        // Danganronpa 1 & 2 tag their only Windows entry ("Launcher.exe -s")
        // with type "config", while macOS has both a "config" launcher and a
        // "none" direct-launch entry.
        let root = tempfile::tempdir().unwrap();
        file(root.path(), "Launcher.exe");
        file(root.path(), "Danganronpa2.app/Contents/MacOS/Danganronpa2");
        let mut win_launcher = config("Launcher.exe", "windows", "config");
        win_launcher.arguments = "-s".into();
        let game = app(vec![
            win_launcher,
            config("Launcher.app/Contents/MacOS/Launcher", "macos", "config"),
            config("Danganronpa2.app/Contents/MacOS/Danganronpa2", "macos", "none"),
        ]);

        let win_plan = plan(&game, Platform::Windows, None, root.path()).unwrap();
        assert_eq!(
            Path::new(&win_plan.target.executable).file_name().unwrap(),
            "Launcher.exe"
        );
        assert_eq!(win_plan.target.arguments, ["-s"]);

        // macOS still prefers "none" over "config".
        let mac_plan = plan(&game, Platform::Mac, None, root.path()).unwrap();
        assert_eq!(
            Path::new(&mac_plan.target.executable).file_name().unwrap(),
            "Danganronpa2"
        );
    }

    #[test]
    fn skips_the_programs_of_branches_obelisk_does_not_install() {
        // CONTROL Resonant lists its development builds' programs first, each
        // under its branch, and gives no option a type.
        let on = |branch: &str, executable: &str| LaunchConfig {
            beta_key: Some(branch.into()),
            ..config(executable, "windows", "")
        };
        let game = app(vec![
            on("milestone", "profile/Game_prof.exe"),
            on("development", "development/Game_dev.exe"),
            config("Game.exe", "windows", ""),
        ]);
        let chosen = configuration(&game, Platform::Windows).unwrap();
        assert_eq!(chosen.executable, "Game.exe");

        // The Outlast Trials names its public program's branch `default`,
        // between those of two test branches.
        for branch in ["Public", "default"] {
            let public = app(vec![
                on("oppqa", "TOTClient.exe"),
                on(branch, "start_protected_game.exe"),
                on("oppqa-eac", "start_protected_game.exe"),
            ]);
            let chosen = configuration(&public, Platform::Windows).unwrap();
            assert_eq!(chosen.beta_key.as_deref(), Some(branch));
        }

        // Hell Clock's program serves the public branch, as `default`, among
        // test branches; its other options serve test branches alone, one
        // with the public program's type and a DLC unlock. Steam lists them
        // in this order, and the order must not decide.
        let public = "default, alpha, release_candidate, production, sandbox, press";
        let hell_clock = |branches: &str, kind: &str, arguments: &str| LaunchConfig {
            arguments: arguments.into(),
            os_list: vec![],
            beta_key: Some(branches.into()),
            ..config("Hell Clock.exe", "windows", kind)
        };
        let mut options = vec![
            hell_clock(public, "default", ""),
            hell_clock("alpha, release_candidate", "option1", "--enableBeta true"),
            hell_clock("alpha, release_candidate", "option1", "--maxActEnabled 2"),
            hell_clock("demo", "default", "--enableBeta true --enableCheats false"),
            hell_clock(
                "playtest",
                "",
                "--alwaysAllowSkipCampaign true --enableCheats false",
            ),
            hell_clock("ptr-2.0, press", "default", "--unlockAllDlc"),
        ];
        for _ in 0..2 {
            let game = app(options.clone());
            let chosen = configuration(&game, Platform::Windows).unwrap();
            assert_eq!(chosen.beta_key.as_deref(), Some(public));
            assert_eq!(chosen.arguments, "");
            options.reverse();
        }

        // Apex and Hunt separate the branches of their test programs with
        // spaces; a public program listed the same way must still win.
        for public in ["default latest", "latest\tpublic"] {
            let game = app(vec![
                on("r5dev non_rebase_build r5-310", "r5apex_dev.exe"),
                on(public, "r5apex.exe"),
                on("qa_testroom latest qa_testroom2", "r5apex_qa.exe"),
            ]);
            let chosen = configuration(&game, Platform::Windows).unwrap();
            assert_eq!(chosen.executable, "r5apex.exe");
        }
    }

    #[test]
    fn an_option_of_several_branches_counts_when_one_is_the_installed_one() {
        for branches in [
            "Public",
            "DEFAULT",
            "default, alpha, release_candidate",
            "alpha,public",
            "  sandbox ,  Default  ",
            "press,, public,",
            "default latest",
            "public\tbeta",
        ] {
            assert!(names_branch(branches, None), "{branches}");
        }
        for branches in [
            "alpha, release_candidate",
            "ptr-2.0, press",
            "publicbeta, default-test",
            "qa_testroom latest qa_testroom2",
            "r5dev non_rebase_build r5-310",
            ",",
            " ",
        ] {
            assert!(!names_branch(branches, None), "{branches}");
        }
    }

    #[test]
    fn a_branch_installation_starts_its_own_branchs_program() {
        let on = |branch: &str, executable: &str| LaunchConfig {
            beta_key: Some(branch.into()),
            ..config(executable, "windows", "default")
        };
        let game = app(vec![
            on("public", "Game.exe"),
            on("previousbuild, legacy", "Game_old.exe"),
        ]);
        let owned = ContentLicenses::default();
        let chosen = |branch| {
            configuration_on(&game, &owned, Platform::Windows, branch)
                .unwrap()
                .executable
                .clone()
        };
        assert_eq!(chosen(None), "Game.exe");
        assert_eq!(chosen(Some("previousbuild")), "Game_old.exe");
        assert_eq!(chosen(Some("Legacy")), "Game_old.exe");
        // A branch no option names starts the public branch's program.
        let game = app(vec![
            on("previousbuild", "Game_old.exe"),
            on("public", "Game.exe"),
        ]);
        let beta = configuration_on(&game, &owned, Platform::Windows, Some("beta")).unwrap();
        assert_eq!(beta.executable, "Game.exe");
    }

    #[test]
    fn falls_back_to_other_branches_when_none_is_the_installed_one() {
        // A game whose every option names a branch not known here as public
        // would otherwise have no program at all; the options still rank as
        // they did before Obelisk read branches, so setup stays out.
        let on = |branch: &str, executable: &str, kind: &str| LaunchConfig {
            beta_key: Some(branch.into()),
            ..config(executable, "windows", kind)
        };
        let game = app(vec![
            on("live", "setup.exe", "config"),
            on("live", "Game.exe", "default"),
            on("staging", "Game_staging.exe", "default"),
        ]);
        let chosen = configuration(&game, Platform::Windows).unwrap();
        assert_eq!(chosen.executable, "Game.exe");

        // An option of every branch serves the public one too, so the others
        // stay out even when they rank better.
        let game = app(vec![
            on("live", "Game_live.exe", "default"),
            config("Game.exe", "windows", "option1"),
        ]);
        let chosen = configuration(&game, Platform::Windows).unwrap();
        assert_eq!(chosen.executable, "Game.exe");

        // The fallback keeps to the platform and leaves setup out.
        let game = app(vec![
            on("live", "setup.exe", "config"),
            LaunchConfig {
                os_list: vec!["macos".into()],
                ..on("live", "Game", "default")
            },
        ]);
        assert!(configuration(&game, Platform::Windows).is_none());
    }

    #[test]
    fn falling_back_to_another_branch_still_requires_its_dlc() {
        let game = app(vec![LaunchConfig {
            beta_key: Some("development".into()),
            required_dlc: Some(123),
            ..config("test.exe", "windows", "default")
        }]);
        assert!(configuration(&game, Platform::Windows).is_none());
    }

    #[test]
    fn resolves_bundle_and_working_directory_from_metadata() {
        let root = tempfile::tempdir().unwrap();
        file(root.path(), "My Game.app/Contents/MacOS/My Game");
        let mut launch = config("My Game.app", "macos", "default");
        launch.working_directory = "My Game.app/Contents".into();
        let resolved = plan(&app(vec![launch]), Platform::Mac, None, root.path()).unwrap();
        assert!(resolved.target.is_application_bundle);
        assert!(resolved.target.executable.ends_with("/My Game.app"));
        assert!(
            resolved
                .target
                .working_directory
                .ends_with("/My Game.app/Contents")
        );
        let explicit = config("My Game.app/Contents/MacOS/My Game", "macos", "default");
        let resolved = plan(&app(vec![explicit]), Platform::Mac, None, root.path()).unwrap();
        assert!(!resolved.target.is_application_bundle);
        assert!(
            resolved
                .target
                .executable
                .ends_with("/Contents/MacOS/My Game")
        );
    }

    #[test]
    fn resolves_paths_steam_writes_from_the_install_root() {
        let root = tempfile::tempdir().unwrap();
        file(root.path(), "Game/Binaries/Win64/Game.exe");
        for path in [
            "/Game/Binaries/Win64/Game.exe",
            r"\Game\Binaries\Win64\Game.exe",
        ] {
            let mut launch = config(path, "windows", "default");
            launch.working_directory = "/Game".into();
            let resolved = plan(&app(vec![launch]), Platform::Windows, None, root.path()).unwrap();
            assert!(
                resolved
                    .target
                    .executable
                    .ends_with("/Game/Binaries/Win64/Game.exe"),
                "{path}"
            );
            assert!(resolved.target.working_directory.ends_with("/Game"));
        }
    }

    #[test]
    fn rejects_missing_traversal_absolute_and_wrong_platform_paths() {
        let root = tempfile::tempdir().unwrap();
        file(root.path(), "game.exe");
        for path in [
            "missing",
            "../game",
            "..\\game",
            "/bin/sh",
            "C:\\game.exe",
            "\\\\server\\game",
            "game.exe",
        ] {
            assert!(
                plan(
                    &app(vec![config(path, "macos", "default")]),
                    Platform::Mac,
                    None,
                    root.path()
                )
                .is_err(),
                "{path}"
            );
        }
        let mut app = app(vec![config("game.exe", "windows", "default")]);
        app.os_list = vec!["windows".into()];
        assert!(plan(&app, Platform::Mac, None, root.path()).is_err());
    }

    #[cfg(unix)]
    #[test]
    fn rejects_executable_and_working_directory_symlink_escapes() {
        use std::os::unix::fs::symlink;
        let root = tempfile::tempdir().unwrap();
        let outside = tempfile::tempdir().unwrap();
        file(outside.path(), "game");
        symlink(outside.path(), root.path().join("linked")).unwrap();
        assert!(
            plan(
                &app(vec![config("linked/game", "macos", "default")]),
                Platform::Mac,
                None,
                root.path()
            )
            .is_err()
        );
        file(root.path(), "game");
        let mut config = config("game", "macos", "default");
        config.working_directory = "linked".into();
        assert!(plan(&app(vec![config]), Platform::Mac, None, root.path()).is_err());
    }

    #[test]
    fn shared_resolution_preserves_steam_error_keys_and_validation_order() {
        let root = tempfile::tempdir().unwrap();
        assert_eq!(
            plan(&app(vec![]), Platform::Mac, None, Path::new("missing"))
                .unwrap_err()
                .to_string(),
            "backend.steam.launch.directoryMissing"
        );
        assert_eq!(
            plan(&app(vec![]), Platform::Mac, None, root.path())
                .unwrap_err()
                .to_string(),
            "backend.steam.launch.noCompatibleConfiguration"
        );
        let mut windows_only = app(vec![]);
        windows_only.os_list = vec!["windows".into()];
        assert_eq!(
            plan(&windows_only, Platform::Mac, None, Path::new("missing"))
                .unwrap_err()
                .to_string(),
            "backend.steam.launch.platformUnavailable"
        );
        assert_eq!(
            plan(
                &app(vec![config("../game", "macos", "default")]),
                Platform::Mac,
                None,
                root.path()
            )
            .unwrap_err()
            .to_string(),
            "backend.steam.launch.pathOutsideGame"
        );
        file(root.path(), "game");
        let mut launch = config("game", "macos", "default");
        launch.arguments = "'unfinished".into();
        assert_eq!(
            plan(&app(vec![launch]), Platform::Mac, None, root.path())
                .unwrap_err()
                .to_string(),
            "backend.steam.launch.unclosedQuotes"
        );
    }

    #[test]
    fn lists_secondary_launch_options_and_resolves_by_index() {
        let root = tempfile::tempdir().unwrap();
        file(root.path(), "SonicGenerations.exe");
        file(root.path(), "ConfigurationTool.exe");
        let mut game_entry = config("SonicGenerations.exe", "windows", "");
        game_entry.arguments.clear();
        let mut config_entry = config("ConfigurationTool.exe", "windows", "");
        config_entry.arguments.clear();
        config_entry.description = "Configure".into();
        let mut missing_entry = config("Missing.exe", "windows", "option1");
        missing_entry.description = "Missing".into();
        let mut game = app(vec![game_entry, config_entry, missing_entry]);
        game.name = "Sonic Generations".into();

        let owned = ContentLicenses::default();
        let list = options(&game, &owned, Platform::Windows, None, root.path());
        assert_eq!(list.len(), 2);
        assert_eq!(list[0].index, 0);
        assert_eq!(list[0].title, "Sonic Generations");
        assert!(list[0].is_default);
        assert_eq!(list[1].index, 1);
        assert_eq!(list[1].title, "Configure");
        assert!(!list[1].is_default);

        let secondary = plan_option(&game, &owned, Platform::Windows, None, root.path(), Some(1))
            .unwrap();
        assert_eq!(
            Path::new(&secondary.target.executable).file_name().unwrap(),
            "ConfigurationTool.exe"
        );
    }
}
