//! UniFFI bridge for launching and managing custom Windows executables.

use crate::{LaunchEngine, LaunchGraphics, ObeliskLocations};
use game_runtime::{
    Locations,
    custom::{self, CustomError, CustomLaunchConfig},
    wine::{Engine, Graphics},
};
use std::{collections::HashMap, path::PathBuf};

#[derive(Clone, Debug, PartialEq, Eq, uniffi::Record)]
pub struct CustomGameLaunchConfig {
    pub executable: String,
    pub arguments: Vec<String>,
    pub prefix: String,
    pub runner: Option<String>,
    pub engine: LaunchEngine,
    pub graphics: LaunchGraphics,
    pub ray_tracing: bool,
    pub performance_hud: bool,
    pub render_percent: u32,
    pub metalfx_spatial: bool,
    pub metalfx_framegen: bool,
    pub environment: HashMap<String, String>,
}

#[derive(Clone, Debug, thiserror::Error, uniffi::Error)]
pub enum CustomLaunchError {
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
    #[error("{message}")]
    Failed { message: String },
}

impl From<CustomError> for CustomLaunchError {
    fn from(error: CustomError) -> Self {
        match error {
            CustomError::WineUnavailable => Self::WineUnavailable,
            CustomError::NotExecutable => Self::NotExecutable,
            CustomError::InvalidApplication => Self::InvalidApplication,
            CustomError::StartFailed => Self::StartFailed,
            CustomError::Storage => Self::Storage,
            CustomError::Failed(message) => Self::Failed { message },
        }
    }
}

#[uniffi::export]
pub fn launch_custom_executable(
    config: CustomGameLaunchConfig,
    locations: ObeliskLocations,
) -> Result<u32, CustomLaunchError> {
    let locations = Locations::from(&locations);
    let engine = Engine::from(config.engine);
    let graphics = match config.graphics {
        LaunchGraphics::D3dMetal => Graphics::D3DMetal,
        LaunchGraphics::Dxmt => Graphics::Dxmt,
    };
    let launch_config = CustomLaunchConfig {
        executable: PathBuf::from(config.executable),
        arguments: config.arguments,
        prefix: PathBuf::from(config.prefix),
        runner: config.runner.map(PathBuf::from),
        engine,
        graphics,
        ray_tracing: config.ray_tracing,
        performance_hud: config.performance_hud,
        render_percent: config.render_percent,
        metalfx_spatial: config.metalfx_spatial,
        metalfx_framegen: config.metalfx_framegen,
        environment: config.environment,
    };
    Ok(custom::launch_custom(&launch_config, &locations)?)
}

#[uniffi::export]
pub fn stop_custom_executable(
    pid: u32,
    prefix: String,
    runner: Option<String>,
    locations: ObeliskLocations,
) -> Result<(), CustomLaunchError> {
    let locations = Locations::from(&locations);
    custom::stop_custom(
        pid,
        std::path::Path::new(&prefix),
        runner.as_deref().map(std::path::Path::new),
        &locations,
    )
    .map_err(|message| CustomLaunchError::Failed { message })
}

#[uniffi::export]
pub fn force_quit_custom_executable(
    pid: u32,
    prefix: String,
    runner: Option<String>,
    locations: ObeliskLocations,
) -> Result<(), CustomLaunchError> {
    let locations = Locations::from(&locations);
    custom::force_quit_custom(
        pid,
        std::path::Path::new(&prefix),
        runner.as_deref().map(std::path::Path::new),
        &locations,
    )
    .map_err(|message| CustomLaunchError::Failed { message })
}

#[uniffi::export]
pub fn is_custom_process_running(pid: u32) -> bool {
    custom::is_custom_process_running(pid)
}

#[uniffi::export]
pub async fn download_default_wine_engine(
    locations: ObeliskLocations,
) -> Result<String, CustomLaunchError> {
    let locations = Locations::from(&locations);
    Ok(custom::download_default_wine_engine(&locations).await?)
}

#[uniffi::export]
pub fn is_default_wine_installed(locations: ObeliskLocations) -> bool {
    let locations = Locations::from(&locations);
    custom::is_default_wine_installed(&locations)
}

#[uniffi::export]
pub fn recommended_graphics_backend(executable_path: String) -> LaunchGraphics {
    let path = std::path::Path::new(&executable_path);
    let graphics = custom::recommended_graphics(path);
    match graphics {
        Graphics::D3DMetal => LaunchGraphics::D3dMetal,
        Graphics::Dxmt => LaunchGraphics::Dxmt,
    }
}

#[uniffi::export]
pub fn recommended_engine_backend(executable_path: String) -> LaunchEngine {
    let path = std::path::Path::new(&executable_path);
    LaunchEngine::from(custom::recommended_engine(path))
}

#[uniffi::export]
pub fn is_linux_executable(executable_path: String) -> bool {
    let path = std::path::Path::new(&executable_path);
    custom::is_linux_binary(path)
}

/// Checks whether Microsoft's native Visual C++ Redistributable (`msvcp140.dll`,
/// not Wine's builtin stub) is installed in the custom game's Wine prefix.
#[uniffi::export]
pub fn is_custom_vcpp_installed(prefix: String, engine: LaunchEngine) -> bool {
    let engine = Engine::from(engine);
    let effective = game_runtime::wine::vcredist::effective_prefix(std::path::Path::new(&prefix), engine);
    game_runtime::wine::vcredist::is_native_vcpp_installed(&effective)
}

/// Downloads Microsoft's official Visual C++ 2015–2022 Redistributable and
/// installs it silently into the custom game's Wine prefix.
#[uniffi::export]
pub async fn install_custom_vcpp(
    prefix: String,
    engine: LaunchEngine,
    runner: Option<String>,
    locations: ObeliskLocations,
) -> Result<(), CustomLaunchError> {
    let locations = Locations::from(&locations);
    let engine = Engine::from(engine);
    game_runtime::wine::vcredist::install_for_custom_prefix(
        std::path::Path::new(&prefix),
        engine,
        runner.as_deref().map(std::path::Path::new),
        &locations,
    )
    .await
    .map_err(|message| CustomLaunchError::Failed { message })
}

/// Takes a local APFS copy-on-write snapshot of saves inside `prefix` before a
/// destructive prefix reset or removal, returning the snapshot folder path if
/// any save files were backed up.
#[uniffi::export]
pub fn backup_wine_prefix_saves(locations: ObeliskLocations, prefix: String) -> Option<String> {
    let locations = Locations::from(&locations);
    game_runtime::wine::backups::backup_prefix_saves(
        &locations.library,
        std::path::Path::new(&prefix),
    )
    .map(|path| path.to_string_lossy().into_owned())
}

#[derive(Clone, Debug, PartialEq, Eq, uniffi::Record)]
pub struct CustomProgramMetadata {
    pub title: String,
    pub icon_bytes: Option<Vec<u8>>,
    pub is_installer: bool,
    pub is_package: bool,
    pub is_arm64_windows: bool,
    pub is_windows: bool,
}

#[derive(Clone, Debug, PartialEq, Eq, uniffi::Record)]
pub struct CustomPrefixShortcut {
    pub name: String,
    pub program: String,
    pub arguments: Vec<String>,
}

/// Extracts display title, embedded `.ico` bytes, architecture, and installer hints
/// from a custom `.exe` or `.msi` file.
#[uniffi::export]
pub fn inspect_custom_program(path: String) -> CustomProgramMetadata {
    let info = custom::inspect_program(std::path::Path::new(&path));
    CustomProgramMetadata {
        title: info.title,
        icon_bytes: info.icon_bytes,
        is_installer: info.is_installer,
        is_package: info.is_package,
        is_arm64_windows: info.is_arm64_windows,
        is_windows: info.is_windows,
    }
}

/// Scans a custom game's Wine prefix for Start Menu and Desktop `.lnk` shortcuts
/// pointing to runnable Windows executables (excluding uninstallers).
#[uniffi::export]
pub fn find_custom_prefix_shortcuts(prefix: String, engine: LaunchEngine) -> Vec<CustomPrefixShortcut> {
    let engine = Engine::from(engine);
    custom::find_prefix_shortcuts(std::path::Path::new(&prefix), engine)
        .into_iter()
        .map(|s| CustomPrefixShortcut {
            name: s.name,
            program: s.program.to_string_lossy().into_owned(),
            arguments: s.arguments,
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn process_running_bridge_check() {
        assert!(is_custom_process_running(std::process::id()));
        assert!(!is_custom_process_running(0));
    }
}
