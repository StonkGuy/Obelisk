//! Detection and one-click installation of Microsoft's Visual C++ 2015–2022
//! Redistributable inside a custom game's Wine prefix.
use crate::{
    Locations, voile,
    wine::{Engine, registry},
};
use std::{
    fs,
    io::Read,
    path::{Path, PathBuf},
    process::{Command, Stdio},
    time::Duration,
};

/// Official Microsoft evergreen redirect URLs for the Visual C++ 2015–2022 Redistributable.
const VC_REDIST_X64_URL: &str = "https://aka.ms/vs/17/release/vc_redist.x64.exe";
const VC_REDIST_X86_URL: &str = "https://aka.ms/vs/17/release/vc_redist.x86.exe";

/// Trusted Microsoft hosts allowed after redirect resolution.
const TRUSTED_HOSTS: [&str; 4] = [
    "aka.ms",
    "download.visualstudio.microsoft.com",
    "download.microsoft.com",
    "visualstudio.microsoft.com",
];

/// Minimum expected size of a genuine `VC_redist.*.exe` installer (1 MiB).
const MIN_INSTALLER_BYTES: usize = 1024 * 1024;

/// Maximum time an installer run is allowed before termination.
const INSTALL_TIMEOUT: Duration = Duration::from_secs(5 * 60);

/// Marker bytes Wine embeds inside its builtin PE stub DLLs (typically at offset 0x40).
const WINE_BUILTIN_MARKER: &[u8] = b"Wine builtin DLL";

/// Visual C++ DLLs overridden to `native,builtin` after installing Microsoft's redistributable.
const VCPP_OVERRIDES: [&str; 6] = [
    "msvcp140",
    "msvcp140_1",
    "msvcp140_2",
    "vcruntime140",
    "vcruntime140_1",
    "concrt140",
];

/// Resolves the actual Wine prefix directory for a custom game given its base
/// `prefix` and `engine`.
pub fn effective_prefix(prefix: &Path, engine: Engine) -> PathBuf {
    match engine {
        Engine::Rosetta => prefix.to_path_buf(),
        Engine::Arm64 => prefix.join("arm64"),
        Engine::Linux => prefix.join("linux/prefix"),
        Engine::ProtonExperimental => prefix.join("proton-experimental/prefix"),
        Engine::ProtonGe => prefix.join("proton-ge/prefix"),
    }
}

/// Returns `true` when `prefix` contains a genuine Microsoft `msvcp140.dll`
/// (i.e. a PE binary that does NOT carry Wine's `"Wine builtin DLL"` stub header).
pub fn is_native_vcpp_installed(prefix: &Path) -> bool {
    let dll = prefix.join("drive_c/windows/system32/msvcp140.dll");
    is_native_pe_dll(&dll)
}

fn is_native_pe_dll(path: &Path) -> bool {
    let Ok(mut file) = fs::File::open(path) else {
        return false;
    };
    let mut header = [0u8; 160];
    let Ok(read) = file.read(&mut header) else {
        return false;
    };
    if read < 0x50 || &header[0..2] != b"MZ" {
        return false;
    }
    !header[..read]
        .windows(WINE_BUILTIN_MARKER.len())
        .any(|w| w == WINE_BUILTIN_MARKER)
}

/// Downloads Microsoft's official Visual C++ Redistributable (verifying HTTPS
/// redirect host + PE magic bytes) and installs it silently into `prefix`.
pub async fn install_for_custom_prefix(
    base_prefix: &Path,
    engine: Engine,
    runner: Option<&Path>,
    locations: &Locations,
) -> Result<(), String> {
    let prefix = effective_prefix(base_prefix, engine);
    let temp = tempfile::Builder::new()
        .prefix("obelisk-vcredist-")
        .tempdir()
        .map_err(|e| format!("Failed to create temporary directory: {e}"))?;

    let x64_path = temp.path().join("VC_redist.x64.exe");
    download_microsoft_installer(VC_REDIST_X64_URL, &x64_path).await?;

    let x86_path = if engine == Engine::Rosetta {
        let path = temp.path().join("VC_redist.x86.exe");
        download_microsoft_installer(VC_REDIST_X86_URL, &path).await?;
        Some(path)
    } else {
        None
    };

    let prefix_clone = prefix.clone();
    let runner_owned = runner.map(Path::to_path_buf);
    let locations_clone = locations.clone();

    tokio::task::spawn_blocking(move || {
        run_installers(
            &prefix_clone,
            engine,
            runner_owned.as_deref(),
            &locations_clone,
            &x64_path,
            x86_path.as_deref(),
        )
    })
    .await
    .map_err(|e| format!("Installer task failed: {e}"))?
}

async fn download_microsoft_installer(url: &str, dest: &Path) -> Result<(), String> {
    let client = reqwest::Client::builder()
        .timeout(Duration::from_secs(120))
        .build()
        .map_err(|e| format!("HTTP client error: {e}"))?;

    let response = client
        .get(url)
        .send()
        .await
        .map_err(|e| format!("Failed to download Visual C++ Redistributable: {e}"))?;

    if !response.status().is_success() {
        return Err(format!(
            "Microsoft download server returned HTTP {}",
            response.status().as_u16()
        ));
    }

    let final_url = response.url().clone();
    if final_url.scheme() != "https" || !is_trusted_microsoft_host(final_url.host_str()) {
        return Err(format!(
            "Refused untrusted redirect host: {}",
            final_url.host_str().unwrap_or("<none>")
        ));
    }

    let bytes = response
        .bytes()
        .await
        .map_err(|e| format!("Failed reading Visual C++ Redistributable download: {e}"))?;

    if bytes.len() < MIN_INSTALLER_BYTES || !bytes.starts_with(b"MZ") {
        return Err("Downloaded file is not a valid Windows executable installer.".to_owned());
    }

    fs::write(dest, &bytes).map_err(|e| format!("Failed writing installer to disk: {e}"))?;
    Ok(())
}

fn is_trusted_microsoft_host(host: Option<&str>) -> bool {
    let Some(host) = host else {
        return false;
    };
    let lower = host.to_ascii_lowercase();
    TRUSTED_HOSTS
        .iter()
        .any(|trusted| lower == *trusted || lower.ends_with(&format!(".{trusted}")))
}

fn run_installers(
    prefix: &Path,
    engine: Engine,
    runner: Option<&Path>,
    locations: &Locations,
    x64_installer: &Path,
    x86_installer: Option<&Path>,
) -> Result<(), String> {
    if matches!(
        engine,
        Engine::Linux | Engine::ProtonExperimental | Engine::ProtonGe
    ) && runner.is_none()
    {
        return run_linux_engine_installer(prefix, engine, locations, x64_installer);
    }

    let (wine_bin, wineserver_bin) = if let Some(runner) = runner {
        if !runner.is_file() {
            return Err("Configured custom Wine runner was not found.".to_owned());
        }
        let server = runner.parent().map(|p| p.join("wineserver"));
        (runner.to_path_buf(), server)
    } else {
        let runtime = voile::runtime(&locations.voile)
            .ok_or_else(|| "Voile Wine runtime is not installed.".to_owned())?;
        (runtime.join("bin/wine"), Some(runtime.join("bin/wineserver")))
    };

    fs::create_dir_all(prefix).map_err(|e| format!("Failed creating prefix: {e}"))?;

    // Ensure the prefix is initialized before installing.
    if !prefix.join("system.reg").is_file() {
        let _ = Command::new(&wine_bin)
            .args(["wineboot", "--init"])
            .env_clear()
            .envs(crate::native::environment(&locations.home))
            .env("WINEPREFIX", prefix)
            .env("WINEDLLOVERRIDES", "mscoree,mshtml=;winemenubuilder.exe=d")
            .env("WINEMSYNC", "1")
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status();
        wait_wineserver(wineserver_bin.as_deref(), prefix);
    }

    let installers: Vec<&Path> = std::iter::once(x64_installer)
        .chain(x86_installer)
        .collect();

    for installer in installers {
        let child = Command::new(&wine_bin)
            .arg(installer)
            .args(["/install", "/quiet", "/norestart"])
            .env_clear()
            .envs(crate::native::environment(&locations.home))
            .env("WINEPREFIX", prefix)
            .env("WINEDEBUG", "-all")
            .env("WINEMSYNC", "1")
            .env("CX_HIDE_BUILTIN_VERSION_RESOURCES", "1")
            .env("WINEDLLOVERRIDES", "mscoree,mshtml=;winemenubuilder.exe=d")
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
            .map_err(|e| format!("Failed starting VC++ installer: {e}"))?;

        let code = crate::wine::wait(child, INSTALL_TIMEOUT)
            .map_err(|e| format!("VC++ installer failed: {e}"))?;
        match code {
            Some(c) if [0, 102, 194, 1638, 3010].contains(&c) => {}
            Some(c) => return Err(format!("Visual C++ installer exited with code {c}.")),
            None => return Err("Visual C++ installer timed out.".to_owned()),
        }
        wait_wineserver(wineserver_bin.as_deref(), prefix);
    }

    apply_vcpp_overrides(prefix);
    Ok(())
}

fn run_linux_engine_installer(
    prefix: &Path,
    engine: Engine,
    locations: &Locations,
    x64_installer: &Path,
) -> Result<(), String> {
    let linux_runtime = voile::linux_runtime(&locations.voile)
        .ok_or_else(|| "Voile Linux Engine runtime is not installed.".to_owned())?;
    let install_dir = x64_installer
        .parent()
        .ok_or_else(|| "Invalid installer path.".to_owned())?;
    let exe_name = x64_installer
        .file_name()
        .ok_or_else(|| "Invalid installer filename.".to_owned())?
        .to_string_lossy();
    let home_dir = prefix.parent().unwrap_or(prefix);
    fs::create_dir_all(home_dir).map_err(|e| format!("Failed creating Linux prefix: {e}"))?;

    let wine_guest = match engine {
        Engine::ProtonExperimental => "/opt/proton-experimental/bin/wine",
        Engine::ProtonGe => "/opt/proton-ge/bin/wine",
        _ => "/usr/bin/wine-stable",
    };

    let mut args = vec![
        "-c".to_owned(),
        crate::wine::linux_engine::LAUNCHER.to_owned(),
        "obelisk-linux-engine".to_owned(),
        linux_runtime.to_string_lossy().into_owned(),
        home_dir.to_string_lossy().into_owned(),
        install_dir.to_string_lossy().into_owned(),
        "/opt/game".to_owned(),
        "--graphics".to_owned(),
        "dxmt".to_owned(),
        "--headless".to_owned(),
        "on".to_owned(),
    ];
    for (k, v) in [
        ("HOME", "/home/user"),
        ("WINEPREFIX", "/home/user/prefix"),
        ("WINEDEBUG", "-all"),
        ("CX_HIDE_BUILTIN_VERSION_RESOURCES", "1"),
        ("WINEDLLOVERRIDES", "mscoree,mshtml=;winemenubuilder.exe=d"),
    ] {
        args.push("--env".to_owned());
        args.push(format!("{k}={v}"));
    }
    args.push("--".to_owned());
    args.push(wine_guest.to_owned());
    args.push(format!("/opt/game/{exe_name}"));
    args.extend([
        "/install".to_owned(),
        "/quiet".to_owned(),
        "/norestart".to_owned(),
    ]);

    let child = Command::new("/bin/bash")
        .args(&args)
        .env_clear()
        .envs(crate::native::environment(&locations.home))
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .map_err(|e| format!("Failed starting VC++ installer in Linux Engine: {e}"))?;

    let code = crate::wine::wait(child, INSTALL_TIMEOUT)
        .map_err(|e| format!("VC++ installer failed: {e}"))?;
    match code {
        Some(c) if [0, 102, 194, 1638, 3010].contains(&c) => {}
        Some(c) => return Err(format!("Visual C++ installer exited with code {c}.")),
        None => return Err("Visual C++ installer timed out.".to_owned()),
    }
    apply_vcpp_overrides(prefix);
    Ok(())
}

fn wait_wineserver(wineserver: Option<&Path>, prefix: &Path) {
    if let Some(bin) = wineserver.filter(|p| p.is_file()) {
        let _ = Command::new(bin)
            .arg("-w")
            .env_clear()
            .env("WINEPREFIX", prefix)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status();
    }
}

fn apply_vcpp_overrides(prefix: &Path) {
    let user_reg = prefix.join("user.reg");
    if !user_reg.is_file() {
        return;
    }
    for dll in VCPP_OVERRIDES {
        let _ = registry::upsert_string_value(
            &user_reg,
            r"[Software\\Wine\\DllOverrides]",
            dll,
            "native,builtin",
        );
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use tempfile::tempdir;

    #[test]
    fn distinguishes_wine_builtin_stub_from_native_msvcp140() {
        let dir = tempdir().unwrap();
        let sys32 = dir.path().join("drive_c/windows/system32");
        fs::create_dir_all(&sys32).unwrap();
        let dll = sys32.join("msvcp140.dll");

        // Missing file -> false
        assert!(!is_native_vcpp_installed(dir.path()));

        // Wine builtin stub (marker at 0x40) -> false
        let mut stub = vec![0u8; 128];
        stub[0..2].copy_from_slice(b"MZ");
        stub[0x40..0x40 + WINE_BUILTIN_MARKER.len()].copy_from_slice(WINE_BUILTIN_MARKER);
        fs::write(&dll, &stub).unwrap();
        assert!(!is_native_vcpp_installed(dir.path()));

        // Native Microsoft PE -> true
        let mut native = vec![0u8; 128];
        native[0..2].copy_from_slice(b"MZ");
        native[0x40..0x4e].copy_from_slice(b"This program c");
        fs::write(&dll, &native).unwrap();
        assert!(is_native_vcpp_installed(dir.path()));
    }

    #[test]
    fn trusted_host_validation_rejects_non_microsoft_domains() {
        assert!(is_trusted_microsoft_host(Some("download.visualstudio.microsoft.com")));
        assert!(is_trusted_microsoft_host(Some("aka.ms")));
        assert!(!is_trusted_microsoft_host(Some("evil-microsoft.com")));
        assert!(!is_trusted_microsoft_host(Some("example.com")));
        assert!(!is_trusted_microsoft_host(None));
    }
}
