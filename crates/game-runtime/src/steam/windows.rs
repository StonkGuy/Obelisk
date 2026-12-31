//! A Windows Steam game: Wine starts it behind Proton's steam.exe helper,
//! which stands in for Steam, once its prefix ran the steps of the install
//! scripts the installation lists.
use crate::{launch::Error, supervisor::Target, wine};
use obelisk_core::launch::LaunchTarget;
use std::{fs, path::Path};

/// The helper every Windows game starts behind. Wine installs it in each prefix.
const HELPER: &str = r"C:\windows\system32\steam.exe";
/// Valve's Windows libraries that steam_api loads through the ActiveProcess
/// registry keys. The runtime's ntdll redirects their exports to lsteamclient.
const CLIENTS: [&str; 2] = ["steamclient.dll", "steamclient64.dll"];
/// What the game's steam_api and lsteamclient read, which its session sets
/// as it starts the game (see `launch::game_environment` and the host's
/// ports). The Linux engine's guest receives them from its launcher.
const GAME_ENVIRONMENT: &[&str] = &[
    "SteamAppId",
    "SteamGameId",
    "SteamOS",
    "Steam3Master",
    "SteamClientService",
];
/// What Steam adds to the prefix of the installation in `install`.
pub(super) struct Prefix<'a> {
    pub install: &'a Path,
    pub workshop: &'a Path,
    pub language: &'a str,
}

impl Prefix<'_> {
    /// Applies `"Registry"` entries from the installation's Steam install
    /// scripts (both listed in `.obelisk-content/install-scripts` and any
    /// root `installscript.vdf` shipped by older games) into `system.reg` and
    /// `user.reg`, mirroring `HKLM\SOFTWARE\...` into `Wow6432Node` so both
    /// 32-bit and 64-bit games find their keys.
    fn apply_install_script_registry(&self, config: &wine::Config) {
        let read = |relative: &Path| {
            obelisk_core::install::read_cached_file(
                self.install,
                relative,
                steam_kit::install_script::MAX_BYTES,
            )
            .ok()
            .flatten()
        };

        let mut scripts: Vec<String> = Vec::new();
        if let Some(list) = read(Path::new(steam_kit::install_script::LIST)) {
            for line in String::from_utf8_lossy(&list).lines() {
                let trimmed = line.trim();
                if !trimmed.is_empty()
                    && !scripts.iter().any(|seen| seen.eq_ignore_ascii_case(trimmed))
                {
                    scripts.push(trimmed.to_owned());
                }
            }
        }
        if let Ok(entries) = fs::read_dir(self.install) {
            for entry in entries.flatten() {
                let file_name = entry.file_name();
                let Some(name) = file_name.to_str() else {
                    continue;
                };
                if !name.eq_ignore_ascii_case("installscript.vdf") {
                    continue;
                }
                if entry
                    .file_type()
                    .ok()
                    .is_some_and(|ft| ft.is_file() && !ft.is_symlink())
                    && !scripts.iter().any(|seen| seen.eq_ignore_ascii_case(name))
                {
                    scripts.push(name.to_owned());
                }
            }
        }
        if scripts.is_empty() {
            return;
        }

        let windows_install = match config.settings.engine {
            wine::Engine::Linux
            | wine::Engine::ProtonExperimental
            | wine::Engine::ProtonGe => {
                format!("Z:{}", wine::linux_engine::GAME.replace('/', "\\"))
            }
            wine::Engine::Rosetta | wine::Engine::Arm64 => wine::windows_path(self.install),
        };

        let mut parsed = Vec::new();
        for script in &scripts {
            let Some(bytes) = read(Path::new(script)) else {
                continue;
            };
            if let Ok(keys) = steam_kit::install_script::registry_entries(
                &bytes,
                &windows_install,
                self.language,
            ) {
                parsed.extend(keys);
            }
        }
        if parsed.is_empty() {
            return;
        }

        let mut system_sections: Vec<(String, Vec<(&str, wine::registry::Value<'_>)>)> = Vec::new();
        let mut user_sections: Vec<(String, Vec<(&str, wine::registry::Value<'_>)>)> = Vec::new();

        for key in &parsed {
            if is_protected_wine_subpath(&key.subpath) {
                continue;
            }
            let values: Vec<(&str, wine::registry::Value<'_>)> = key
                .values
                .iter()
                .map(|(name, value)| {
                    let mapped = match value {
                        steam_kit::install_script::RegistryValue::String(s) => {
                            wine::registry::Value::String(s.as_str())
                        }
                        steam_kit::install_script::RegistryValue::Dword(n) => {
                            wine::registry::Value::Dword(*n)
                        }
                    };
                    (name.as_str(), mapped)
                })
                .collect();
            match key.hive {
                steam_kit::install_script::RegistryHive::LocalMachine => {
                    if let Some(wow64) = wow64_mirror_subpath(&key.subpath) {
                        system_sections.push((wow64, values.clone()));
                    }
                    system_sections.push((key.subpath.clone(), values));
                }
                steam_kit::install_script::RegistryHive::CurrentUser => {
                    user_sections.push((key.subpath.clone(), values));
                }
            }
        }

        let _ = wine::registry::apply_batch(&config.prefix.join("system.reg"), &system_sections);
        let _ = wine::registry::apply_batch(&config.prefix.join("user.reg"), &user_sections);
    }
}

fn is_protected_wine_subpath(subpath: &str) -> bool {
    let lower = subpath.to_ascii_lowercase();
    lower == r"software\wine" || lower.starts_with(r"software\wine\")
}

/// Returns the `Software\Wow6432Node\...` mirror path for `HKLM\Software\...`
/// keys that are not already under `Wow6432Node` or `Classes`.
fn wow64_mirror_subpath(subpath: &str) -> Option<String> {
    let prefix = subpath.get(..9)?;
    if !prefix.eq_ignore_ascii_case("software\\") {
        return None;
    }
    let rest = &subpath[9..];
    let lower = rest.to_ascii_lowercase();
    if lower == "wow6432node"
        || lower.starts_with("wow6432node\\")
        || lower == "classes"
        || lower.starts_with("classes\\")
    {
        return None;
    }
    Some(format!("Software\\Wow6432Node\\{rest}"))
}

impl wine::Storefront for Prefix<'_> {
    const HELPER: Option<&'static str> = Some(HELPER);
    const PASSED: &'static [&'static str] = GAME_ENVIRONMENT;
    const STEAM_CLIENT: bool = true;

    /// The steps of the install scripts the installation lists, which Steam
    /// runs before a game first starts. A script that cannot be read is left
    /// out.
    fn prerequisites(&self) -> Result<Vec<wine::Prerequisite>, Error> {
        let read = |relative: &Path| {
            obelisk_core::install::read_cached_file(
                self.install,
                relative,
                steam_kit::install_script::MAX_BYTES,
            )
            .map_err(|_| Error::Storage)
        };
        let Some(list) = read(Path::new(steam_kit::install_script::LIST))? else {
            return Ok(Vec::new());
        };
        let windows_install = wine::windows_path(self.install);
        let mut prerequisites = Vec::new();
        for script in String::from_utf8_lossy(&list).lines() {
            let Ok(Some(bytes)) = read(Path::new(script)) else {
                continue;
            };
            let Ok(steps) =
                steam_kit::install_script::steps(&bytes, self.install, &windows_install)
            else {
                continue;
            };
            prerequisites.extend(steps.into_iter().map(|step| {
                wine::Prerequisite {
                    id: step.id,
                    programs: step
                        .programs
                        .into_iter()
                        .map(|program| (program.path, program.arguments))
                        .collect(),
                }
            }));
        }
        Ok(prerequisites)
    }

    /// Places Valve's steamclient libraries where the prefix's registry
    /// points steam_api, and projects downloaded Steam Workshop content into
    /// `Steam/steamapps/workshop` when present.
    fn furnish(&self, config: &wine::Config) -> Result<(), Error> {
        let libraries = config.runtime.join("steam");
        for name in CLIENTS {
            let source = libraries.join(name);
            match fs::metadata(&source) {
                Ok(file) if file.is_file() => continue,
                Err(error) if error.kind() != std::io::ErrorKind::NotFound => {
                    return Err(error.into());
                }
                _ => {
                    crate::diagnostics::log(&format!("Wine is missing {}", source.display()));
                    return Err(Error::WineIncomplete);
                }
            }
        }
        let steam = config.prefix.join("drive_c/Program Files (x86)/Steam");
        fs::create_dir_all(&steam)?;
        for name in CLIENTS {
            let source = libraries.join(name);
            let destination = steam.join(name);
            crate::files::copy_library(&source, &destination)?;
        }
        if self.workshop.is_dir() {
            let steamapps = steam.join("steamapps");
            fs::create_dir_all(&steamapps)?;
            let link = steamapps.join("workshop");
            let target = match config.settings.engine {
                wine::Engine::Rosetta => self
                    .workshop
                    .canonicalize()
                    .unwrap_or_else(|_| self.workshop.to_path_buf()),
                _ => std::path::PathBuf::from(wine::linux_engine::WORKSHOP),
            };
            let needs_link = match fs::symlink_metadata(&link) {
                Ok(meta) if meta.file_type().is_symlink() => {
                    if fs::read_link(&link).ok().as_deref() == Some(target.as_path()) {
                        false
                    } else {
                        let _ = fs::remove_file(&link);
                        true
                    }
                }
                Ok(_) => false,
                Err(error) if error.kind() == std::io::ErrorKind::NotFound => true,
                Err(_) => false,
            };
            if needs_link {
                let _ = std::os::unix::fs::symlink(&target, &link);
            }
        }
        self.apply_install_script_registry(config);
        Ok(())
    }
}

/// The Windows game `target` names, started by steam.exe. A game that ships
/// no Steam API starts all the same, and its Game session keeps the host,
/// Cloud and quitting.
pub(super) fn target(
    config: &wine::Config,
    game: &wine::Game<'_>,
    target: &LaunchTarget,
    home: &Path,
) -> Result<Target, Error> {
    wine::target::<Prefix<'_>>(config, game, target, crate::native::environment(home), None)
}

#[cfg(test)]
mod tests;
