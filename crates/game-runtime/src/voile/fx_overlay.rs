//! Obelisk FX automatic Linux-engine runtime overlay.
//!
//! Instead of requiring users to run a terminal script after installing
//! Obelisk FX, this module fetches the runtime overlay published on
//! `SpecialOperations/voile-lkd` (MetalFX Spatial + 2× Frame Generation +
//! Mic Voice Isolation + native clipboard sync + native macOS Full Screen `wsd`,
//! patched `fexdarwin-run`, Neptune 512 MiB / shared-texture / coalescing SHM
//! server & guest DLLs, and Proton-RTSP 11.0 + GStreamer 1.26.2 Wine media +
//! clipboard pack), verifies SHA-256 checksums and Mach-O code
//! signatures, clones the newest installed upstream Voile into `Voile/current`
//! using APFS copy-on-write, applies the overlay, and syncs updated DLLs into
//! existing Linux prefixes.
use super::{DEVELOPMENT, Failure, Install, UNFINISHED, has_wine, newest, Offer};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::{
    fs,
    io::{Read, Write},
    os::unix::fs::PermissionsExt,
    path::{Path, PathBuf},
    time::Duration,
};

const RELEASES_API: &str = "https://api.github.com/repos/SpecialOperations/voile-lkd/releases/latest";
const USER_AGENT: &str = "Obelisk-FX";
/// Cached overlay release metadata inside `Voile/`.
pub(super) const FEED_FILE: &str = "fx-overlay-feed.json";
/// Marker file inside `Voile/` recording that the player opted in to the
/// optional Proton Experimental runtime.
pub(super) const PROTON_EXPERIMENTAL_OPT_IN: &str = "proton-experimental";
/// Marker file inside `Voile/` recording that the player opted in to the
/// optional Proton-GE runtime.
pub(super) const PROTON_GE_OPT_IN: &str = "proton-ge";
/// Marker file placed inside `Voile/current/` when managed by Obelisk FX.
/// A `Voile/current/` directory without this marker is treated as a manual
/// developer runtime and left untouched.
const STAMP_FILE: &str = ".obelisk-fx-overlay.json";

#[derive(Clone, Debug, Deserialize, Serialize, PartialEq, Eq)]
pub(crate) struct OverlayAsset {
    pub url: String,
    pub size: u64,
    pub sha256: String,
}

#[derive(Clone, Debug, Deserialize, Serialize, PartialEq, Eq)]
pub(crate) struct OverlayRelease {
    pub tag: String,
    pub wsd: OverlayAsset,
    pub fexdarwin_run: Option<OverlayAsset>,
    pub virgl_render_server: Option<OverlayAsset>,
    pub libvirglrenderer: Option<OverlayAsset>,
    #[serde(default)]
    pub dxmt_native: Option<OverlayAsset>,
    #[serde(default)]
    pub neptune_windows: Option<OverlayAsset>,
    #[serde(default)]
    pub gst_rtsp_root: Option<OverlayAsset>,
    pub wine_media_clipboard: Option<OverlayAsset>,
    #[serde(default)]
    pub proton_experimental: Option<OverlayAsset>,
    #[serde(default)]
    pub proton_ge: Option<OverlayAsset>,
}

#[derive(Clone, Debug, Deserialize, Serialize, PartialEq, Eq)]
struct OverlayStamp {
    tag: String,
    base_voile: String,
    #[serde(default)]
    proton_experimental: bool,
    #[serde(default)]
    proton_ge: bool,
}

/// Built-in pinned fallback for `v0.1.20-metalfx` so Obelisk FX can download
/// and verify the runtime overlay directly from GitHub release assets even if
/// GitHub's REST API is rate-limited.
fn built_in() -> OverlayRelease {
    const BASE: &str =
        "https://github.com/SpecialOperations/voile-lkd/releases/download/v0.1.20-metalfx";
    OverlayRelease {
        tag: "v0.1.20-metalfx".into(),
        wsd: OverlayAsset {
            url: format!("{BASE}/wsd-arm64"),
            size: 340_464,
            sha256: "adf436d017f4951ef4b65f5aa974646c9c4fe5fa72c6165115a6207a807576c8".into(),
        },
        fexdarwin_run: Some(OverlayAsset {
            url: format!("{BASE}/fexdarwin-run-arm64"),
            size: 4_209_968,
            sha256: "e41555f8de5e169fab3b989c9e880d7d2e6d03a05b6ef45e911a0f35da7ba759".into(),
        }),
        virgl_render_server: Some(OverlayAsset {
            url: format!("{BASE}/virgl_render_server-arm64"),
            size: 1_630_480,
            sha256: "9bb8e4c696886c7ece40d7aac6fb6c80488e895fc9287b15dede25e6b02d16fd".into(),
        }),
        libvirglrenderer: Some(OverlayAsset {
            url: format!("{BASE}/libvirglrenderer.1.dylib-arm64"),
            size: 2_062_016,
            sha256: "2d3e91c8098e919403fa6112aad804e7d1c3bca9cdb5de1d8e12db06c973fa0f".into(),
        }),
        dxmt_native: Some(OverlayAsset {
            url: format!("{BASE}/dxmt-native-arm64"),
            size: 30_161_968,
            sha256: "5e0d4b4915ffff224b9e018e280fbaeebb1f18744d237bdc26f2ed04f33ca14c".into(),
        }),
        neptune_windows: Some(OverlayAsset {
            url: format!("{BASE}/neptune-windows-x86_64.tar.gz"),
            size: 1_742_806,
            sha256: "d32010d17a623bc355ea1bc415a03fd630c88ab832816ac2b26ad121a5ff4fd3".into(),
        }),
        gst_rtsp_root: Some(OverlayAsset {
            url: format!("{BASE}/gst-rtsp-root-x86_64.tar.gz"),
            size: 1_401_960,
            sha256: "18b43c40335c67d4046500e277b683846261e22c283fbd0eedae693d4783590f".into(),
        }),
        wine_media_clipboard: Some(OverlayAsset {
            url: format!("{BASE}/wine-media-clipboard-x86_64.tar.gz"),
            size: 5_358_516,
            sha256: "d812082c309fab693f4713a409fb5881d7f015d088b1b219ff1fe93117f06d7d".into(),
        }),
        proton_experimental: Some(OverlayAsset {
            url: format!("{BASE}/wine-proton-experimental-x86_64.tar.gz"),
            size: 153_250_741,
            sha256: "51b050c47e51fe86a88c42862512d4de736185f7f64c56a222858600fa8da6ad".into(),
        }),
        proton_ge: Some(OverlayAsset {
            url: format!("{BASE}/wine-proton-ge-x86_64.tar.gz"),
            size: 143_622_418,
            sha256: "1cc54a905f1c9f3028a992aa929105d3d0bfbc915a57bfbd92201e1f4f33b14c".into(),
        }),
    }
}

fn tag_version_key(tag: &str) -> Vec<u64> {
    let trimmed = tag.trim_start_matches('v');
    let core = trimmed.split('-').next().unwrap_or(trimmed);
    core.split('.')
        .map(|part| part.parse::<u64>().unwrap_or(0))
        .collect()
}

fn disabled() -> bool {
    std::env::var_os("OBELISK_FX_DISABLE_OVERLAY")
        .is_some_and(|v| v == "1" || v.eq_ignore_ascii_case("true"))
}

/// Whether `Voile/current` exists and was created/managed by Obelisk FX.
pub(crate) fn is_managed(voile_root: &Path) -> bool {
    read_stamp(&voile_root.join(DEVELOPMENT)).is_some()
}

#[derive(Clone, Copy)]
enum OptionalProton {
    Experimental,
    Ge,
}

impl OptionalProton {
    fn opt_in_file(self) -> &'static str {
        match self {
            Self::Experimental => PROTON_EXPERIMENTAL_OPT_IN,
            Self::Ge => PROTON_GE_OPT_IN,
        }
    }

    fn subdir(self) -> &'static str {
        match self {
            Self::Experimental => "wine-proton-experimental",
            Self::Ge => "wine-proton-ge",
        }
    }

    fn archive_name(self) -> &'static str {
        match self {
            Self::Experimental => "wine-proton-experimental.tar.gz",
            Self::Ge => "wine-proton-ge.tar.gz",
        }
    }

    fn asset(self, release: &OverlayRelease) -> Option<&OverlayAsset> {
        match self {
            Self::Experimental => release.proton_experimental.as_ref(),
            Self::Ge => release.proton_ge.as_ref(),
        }
    }

    fn dir(self, voile_root: &Path) -> PathBuf {
        crate::voile::linux_runtime(voile_root)
            .unwrap_or_else(|| voile_root.join(DEVELOPMENT).join("linux"))
            .join(self.subdir())
    }

    fn enabled(self, voile_root: &Path) -> bool {
        voile_root.join(self.opt_in_file()).is_file()
    }

    fn set_enabled(self, voile_root: &Path, enabled: bool) -> std::io::Result<()> {
        let marker = voile_root.join(self.opt_in_file());
        if enabled {
            fs::create_dir_all(voile_root)?;
            fs::write(marker, b"")
        } else {
            match fs::remove_file(marker) {
                Ok(()) => Ok(()),
                Err(err) if err.kind() == std::io::ErrorKind::NotFound => Ok(()),
                Err(err) => Err(err),
            }
        }
    }

    fn installed(self, voile_root: &Path) -> bool {
        self.dir(voile_root).join("bin/wine").is_file()
    }

    fn disk_bytes(self, voile_root: &Path) -> u64 {
        let dir = self.dir(voile_root);
        if !dir.join("bin/wine").is_file() {
            return 0;
        }
        dir_size_bytes(&dir)
    }

    fn download_bytes(self, voile_root: &Path) -> u64 {
        let rel = wanted(voile_root);
        self.asset(&rel).map_or(0, |asset| asset.size)
    }

    fn update_stamp(self, voile_root: &Path, installed: bool) {
        let current = voile_root.join(DEVELOPMENT);
        let Some(mut stamp) = read_stamp(&current) else {
            return;
        };
        match self {
            Self::Experimental => stamp.proton_experimental = installed,
            Self::Ge => stamp.proton_ge = installed,
        }
        if let Ok(bytes) = serde_json::to_vec_pretty(&stamp) {
            let _ = fs::write(current.join(STAMP_FILE), bytes);
        }
    }

    fn offload(self, voile_root: &Path) -> std::io::Result<u64> {
        let dir = self.dir(voile_root);
        let freed = dir_size_bytes(&dir);
        for candidate in [
            dir,
            voile_root
                .join(DEVELOPMENT)
                .join("linux")
                .join(self.subdir()),
        ] {
            match fs::remove_dir_all(&candidate) {
                Ok(()) => {}
                Err(err) if err.kind() == std::io::ErrorKind::NotFound => {}
                Err(err) => return Err(err),
            }
        }
        self.set_enabled(voile_root, false)?;
        self.update_stamp(voile_root, false);
        Ok(freed)
    }

    async fn install(self, voile_root: &Path) -> Result<(), Failure> {
        let _installing = super::INSTALLING.lock().await;
        if self.installed(voile_root) {
            self.set_enabled(voile_root, true)?;
            self.update_stamp(voile_root, true);
            return Ok(());
        }
        let Some(linux_dir) = crate::voile::linux_runtime(voile_root) else {
            // Base Voile is not installed yet; record opt-in so the first overlay
            // install includes this Proton runtime automatically.
            self.set_enabled(voile_root, true)?;
            return Ok(());
        };

        refresh(voile_root).await;
        let rel = wanted(voile_root);
        let asset = self.asset(&rel).ok_or(Failure::Download)?.clone();

        fs::create_dir_all(voile_root)?;
        let work = tempfile::Builder::new()
            .prefix(UNFINISHED)
            .tempdir_in(voile_root)?;
        let client = reqwest::Client::builder()
            .https_only(true)
            .user_agent(USER_AGENT)
            .connect_timeout(Duration::from_secs(20))
            .read_timeout(Duration::from_secs(60))
            .build()
            .map_err(|_| Failure::Download)?;
        let progress = Install::new();
        let mut received = 0_u64;
        let tarball = download_asset(
            &client,
            &asset,
            work.path(),
            self.archive_name(),
            &progress,
            &mut received,
            asset.size,
        )
        .await?;

        let voile_root = voile_root.to_owned();
        tokio::task::spawn_blocking(move || {
            let staging_parent = tempfile::Builder::new()
                .prefix(UNFINISHED)
                .tempdir_in(&linux_dir)?;
            let staged = staging_parent.path().join(self.subdir());
            fs::create_dir_all(&staged)?;
            let status = std::process::Command::new("/usr/bin/tar")
                .arg("-xzf")
                .arg(&tarball)
                .arg("-C")
                .arg(&staged)
                .stdin(std::process::Stdio::null())
                .stdout(std::process::Stdio::null())
                .stderr(std::process::Stdio::null())
                .status()?;
            if !status.success() || !staged.join("bin/wine").is_file() {
                return Err(Failure::Damaged);
            }
            let dst = linux_dir.join(self.subdir());
            let old = if dst.exists() {
                let old = staging_parent.path().join("old-proton");
                fs::rename(&dst, &old)?;
                Some(old)
            } else {
                None
            };
            if let Err(err) = fs::rename(&staged, &dst) {
                if let Some(old) = old {
                    let _ = fs::rename(old, &dst);
                }
                return Err(err.into());
            }
            drop(staging_parent);
            self.set_enabled(&voile_root, true)?;
            self.update_stamp(&voile_root, true);
            Ok(())
        })
        .await
        .map_err(|_| Failure::Storage)?
    }
}

/// Whether the player opted in to installing and keeping the optional Proton
/// Experimental runtime (off by default).
pub fn proton_experimental_enabled(voile_root: &Path) -> bool {
    OptionalProton::Experimental.enabled(voile_root)
}

/// Records whether the player opted in to the optional Proton Experimental
/// runtime.
pub fn set_proton_experimental_enabled(voile_root: &Path, enabled: bool) -> std::io::Result<()> {
    OptionalProton::Experimental.set_enabled(voile_root, enabled)
}

/// Whether Proton Experimental binaries are currently installed on disk.
pub fn proton_experimental_installed(voile_root: &Path) -> bool {
    OptionalProton::Experimental.installed(voile_root)
}

fn dir_size_bytes(path: &Path) -> u64 {
    let Ok(meta) = fs::symlink_metadata(path) else {
        return 0;
    };
    if meta.file_type().is_symlink() {
        return 0;
    }
    if meta.is_file() {
        return meta.len();
    }
    if !meta.is_dir() {
        return 0;
    }
    let Ok(entries) = fs::read_dir(path) else {
        return 0;
    };
    entries
        .flatten()
        .map(|entry| dir_size_bytes(&entry.path()))
        .sum()
}

/// Bytes occupied on disk by the installed Proton Experimental runtime (0 if
/// not installed).
pub fn proton_experimental_disk_bytes(voile_root: &Path) -> u64 {
    OptionalProton::Experimental.disk_bytes(voile_root)
}

/// Compressed archive size in bytes for the optional Proton Experimental
/// runtime in the current overlay release.
pub fn proton_experimental_download_bytes(voile_root: &Path) -> u64 {
    OptionalProton::Experimental.download_bytes(voile_root)
}

/// Removes the installed Proton Experimental runtime from disk to reclaim
/// storage space and clears the opt-in preference so future overlay updates do
/// not re-download it. Returns the number of bytes freed.
pub fn offload_proton_experimental(voile_root: &Path) -> std::io::Result<u64> {
    OptionalProton::Experimental.offload(voile_root)
}

/// Opts in to Proton Experimental and, if the Linux engine runtime is already
/// installed, downloads and extracts only the Proton Experimental archive right
/// away without re-downloading the rest of Voile.
pub async fn install_proton_experimental(voile_root: &Path) -> Result<(), Failure> {
    OptionalProton::Experimental.install(voile_root).await
}

/// Whether the player opted in to installing and keeping the optional
/// Proton-GE runtime (off by default).
pub fn proton_ge_enabled(voile_root: &Path) -> bool {
    OptionalProton::Ge.enabled(voile_root)
}

/// Records whether the player opted in to the optional Proton-GE runtime.
pub fn set_proton_ge_enabled(voile_root: &Path, enabled: bool) -> std::io::Result<()> {
    OptionalProton::Ge.set_enabled(voile_root, enabled)
}

/// Whether Proton-GE binaries are currently installed on disk.
pub fn proton_ge_installed(voile_root: &Path) -> bool {
    OptionalProton::Ge.installed(voile_root)
}

/// Bytes occupied on disk by the installed Proton-GE runtime (0 if not installed).
pub fn proton_ge_disk_bytes(voile_root: &Path) -> u64 {
    OptionalProton::Ge.disk_bytes(voile_root)
}

/// Compressed archive size in bytes for the optional Proton-GE runtime in the
/// current overlay release.
pub fn proton_ge_download_bytes(voile_root: &Path) -> u64 {
    OptionalProton::Ge.download_bytes(voile_root)
}

/// Removes the installed Proton-GE runtime from disk to reclaim storage space
/// and clears the opt-in preference. Returns the number of bytes freed.
pub fn offload_proton_ge(voile_root: &Path) -> std::io::Result<u64> {
    OptionalProton::Ge.offload(voile_root)
}

/// Opts in to Proton-GE and, if the Linux engine runtime is already installed,
/// downloads and extracts only the Proton-GE archive right away.
pub async fn install_proton_ge(voile_root: &Path) -> Result<(), Failure> {
    OptionalProton::Ge.install(voile_root).await
}

fn read_stamp(current_dir: &Path) -> Option<OverlayStamp> {
    let bytes = fs::read(current_dir.join(STAMP_FILE)).ok()?;
    serde_json::from_slice(&bytes).ok()
}

fn read_cached_feed(voile_root: &Path) -> Option<OverlayRelease> {
    let bytes = fs::read(voile_root.join(FEED_FILE)).ok()?;
    serde_json::from_slice(&bytes).ok()
}

/// The overlay release Obelisk FX wants to have installed: the cached latest
/// release from `SpecialOperations/voile-lkd` when newer than the built-in pin,
/// else the built-in pin.
pub(crate) fn wanted(voile_root: &Path) -> OverlayRelease {
    let fallback = built_in();
    match read_cached_feed(voile_root) {
        Some(cached)
            if is_valid_release(&cached)
                && tag_version_key(&cached.tag) > tag_version_key(&fallback.tag) =>
        {
            cached
        }
        _ => fallback,
    }
}

fn is_valid_sha256(s: &str) -> bool {
    s.len() == 64 && s.bytes().all(|b| b.is_ascii_hexdigit())
}

fn is_valid_asset(asset: &OverlayAsset) -> bool {
    asset.url.starts_with("https://") && asset.size > 0 && is_valid_sha256(&asset.sha256)
}

fn is_valid_release(rel: &OverlayRelease) -> bool {
    !rel.tag.is_empty()
        && is_valid_asset(&rel.wsd)
        && rel.fexdarwin_run.as_ref().is_none_or(is_valid_asset)
        && rel.virgl_render_server.as_ref().is_none_or(is_valid_asset)
        && rel.libvirglrenderer.as_ref().is_none_or(is_valid_asset)
        && rel.dxmt_native.as_ref().is_none_or(is_valid_asset)
        && rel.neptune_windows.as_ref().is_none_or(is_valid_asset)
        && rel.gst_rtsp_root.as_ref().is_none_or(is_valid_asset)
        && rel.wine_media_clipboard.as_ref().is_none_or(is_valid_asset)
        && rel.proton_experimental.as_ref().is_none_or(is_valid_asset)
        && rel.proton_ge.as_ref().is_none_or(is_valid_asset)
}

/// Whether the Obelisk FX runtime overlay should be installed or updated in
/// `voile_root`.
///
/// - Respects manual developer `Voile/current` installations (no stamp file).
/// - Returns `true` when no `Voile/current` exists yet (once a base Voile
///   release is installed or being installed), or when a managed `Voile/current`
///   is behind the wanted overlay tag or behind the newest installed base Voile.
pub(crate) fn needs_install(voile_root: &Path) -> bool {
    if disabled() {
        return false;
    }
    let current = voile_root.join(DEVELOPMENT);
    let base_name = newest(voile_root, &Offer::read(voile_root))
        .and_then(|(_, path)| path.file_name().map(|n| n.to_string_lossy().into_owned()));

    if has_wine(&current) {
        let Some(stamp) = read_stamp(&current) else {
            // Manual developer runtime (e.g., install-dev.sh or manual script): never clobber.
            return false;
        };
        let wanted = wanted(voile_root);
        let base_matches = base_name.as_deref().is_none_or(|b| b == stamp.base_voile);
        let wsd_present = current.join("linux/engine/wsd").is_file();
        let pe_ok = !proton_experimental_enabled(voile_root)
            || wanted.proton_experimental.is_none()
            || (stamp.proton_experimental && proton_experimental_installed(voile_root));
        let ge_ok = !proton_ge_enabled(voile_root)
            || wanted.proton_ge.is_none()
            || (stamp.proton_ge && proton_ge_installed(voile_root));
        !(stamp.tag == wanted.tag && base_matches && wsd_present && pe_ok && ge_ok)
    } else {
        // No Voile/current yet: apply overlay as soon as a base Voile with Linux engine exists.
        base_name.is_some_and(|name| {
            voile_root
                .join(name)
                .join("linux/engine/wsd")
                .is_file()
        })
    }
}

#[derive(Deserialize)]
struct GitHubRelease {
    tag_name: String,
    assets: Vec<GitHubAsset>,
}

#[derive(Deserialize)]
struct GitHubAsset {
    name: String,
    size: u64,
    browser_download_url: String,
}

/// Refreshes `Voile/fx-overlay-feed.json` from `SpecialOperations/voile-lkd`
/// latest release. Silently keeps the previous cache or built-in fallback on
/// network errors or rate limits.
pub(crate) async fn refresh(voile_root: &Path) {
    if disabled() {
        return;
    }
    let Ok(client) = reqwest::Client::builder()
        .https_only(true)
        .user_agent(USER_AGENT)
        .connect_timeout(Duration::from_secs(6))
        .timeout(Duration::from_secs(12))
        .build()
    else {
        return;
    };
    let Ok(resp) = client
        .get(RELEASES_API)
        .header("Accept", "application/vnd.github+json")
        .send()
        .await
    else {
        return;
    };
    let Ok(resp) = resp.error_for_status() else {
        return;
    };
    let Ok(gh) = resp.json::<GitHubRelease>().await else {
        return;
    };
    // Skip re-fetching .sha256 sidecars when the cached feed already matches this tag.
    if read_cached_feed(voile_root).is_some_and(|c| c.tag == gh.tag_name && is_valid_release(&c)) {
        return;
    }

    let Some(wsd) = resolve_asset(&client, &gh.assets, "wsd-arm64").await else {
        return;
    };
    let fexdarwin_run = resolve_asset(&client, &gh.assets, "fexdarwin-run-arm64").await;
    let virgl_render_server =
        resolve_asset(&client, &gh.assets, "virgl_render_server-arm64").await;
    let libvirglrenderer =
        resolve_asset(&client, &gh.assets, "libvirglrenderer.1.dylib-arm64").await;
    let dxmt_native = match resolve_asset(&client, &gh.assets, "dxmt-native-arm64").await {
        Some(asset) => Some(asset),
        None => resolve_asset(&client, &gh.assets, "dxmt-native.framework-arm64.tar.gz").await,
    };
    let neptune_windows =
        resolve_asset(&client, &gh.assets, "neptune-windows-x86_64.tar.gz").await;
    let gst_rtsp_root =
        resolve_asset(&client, &gh.assets, "gst-rtsp-root-x86_64.tar.gz").await;
    let wine_media_clipboard =
        resolve_asset(&client, &gh.assets, "wine-media-clipboard-x86_64.tar.gz").await;
    let proton_experimental =
        resolve_asset(&client, &gh.assets, "wine-proton-experimental-x86_64.tar.gz").await;
    let proton_ge = resolve_asset(&client, &gh.assets, "wine-proton-ge-x86_64.tar.gz").await;

    let release = OverlayRelease {
        tag: gh.tag_name,
        wsd,
        fexdarwin_run,
        virgl_render_server,
        libvirglrenderer,
        dxmt_native,
        neptune_windows,
        gst_rtsp_root,
        wine_media_clipboard,
        proton_experimental,
        proton_ge,
    };
    if !is_valid_release(&release) {
        return;
    }
    if let Ok(bytes) = serde_json::to_vec_pretty(&release) {
        let _ = crate::remote::keep(&voile_root.join(FEED_FILE), &bytes);
    }
}

async fn resolve_asset(
    client: &reqwest::Client,
    assets: &[GitHubAsset],
    name: &str,
) -> Option<OverlayAsset> {
    let bin = assets.iter().find(|a| a.name == name)?;
    let sha_name = format!("{name}.sha256");
    let sha_asset = assets.iter().find(|a| a.name == sha_name)?;
    let text = client
        .get(&sha_asset.browser_download_url)
        .send()
        .await
        .ok()?
        .error_for_status()
        .ok()?
        .text()
        .await
        .ok()?;
    let sha256 = text.split_whitespace().next()?.to_ascii_lowercase();
    if !is_valid_sha256(&sha256) {
        return None;
    }
    Some(OverlayAsset {
        url: bin.browser_download_url.clone(),
        size: bin.size,
        sha256,
    })
}

/// Checks whether the base Voile runtime's `runtime.json` matches the Neptune
/// commit our patched `virgl_render_server` / `libvirglrenderer.1.dylib` target.
fn matches_neptune(base_dir: &Path) -> bool {
    let Ok(bytes) = fs::read(base_dir.join("runtime.json")) else {
        return false;
    };
    let Ok(json) = serde_json::from_slice::<serde_json::Value>(&bytes) else {
        return false;
    };
    let sha = json
        .get("linux")
        .and_then(|l| l.get("neptune"))
        .and_then(|v| v.as_str())
        .unwrap_or("");
    sha.starts_with("265be8a")
        || sha.starts_with("be783d9")
        || sha.starts_with("8dbe6c04")
        || sha.starts_with("f26c405")
        || sha.starts_with("852de35")
}

fn has_compatible_wine_ffmpeg(base_dir: &Path) -> bool {
    base_dir.join("linux/wine/lib/wine/x86_64-windows").is_dir()
        && base_dir
            .join("linux/root/usr/lib/x86_64-linux-gnu/libavcodec.so.61")
            .exists()
}

/// Downloads, verifies, and applies the Obelisk FX runtime overlay into
/// `Voile/current`, cloning the newest installed base `Voile/v*` release via
/// APFS copy-on-write and syncing updated Wine DLLs into existing Linux
/// prefixes.
///
/// If a managed `Voile/current` already exists and the network is unavailable
/// when checking/downloading a newer overlay, this returns `Ok(())` so offline
/// play keeps working with the previously installed overlay.
pub(crate) async fn install(
    voile_root: &Path,
    prefixes_root: &Path,
    progress: &Install,
) -> Result<(), Failure> {
    if !needs_install(voile_root) {
        return Ok(());
    }
    let Some((_, base_dir)) = newest(voile_root, &Offer::read(voile_root)) else {
        return Ok(());
    };
    let base_version = base_dir
        .file_name()
        .map(|n| n.to_string_lossy().into_owned())
        .ok_or(Failure::Storage)?;
    if !base_dir.join("linux/engine/wsd").is_file() {
        return Ok(());
    }

    let overlay = wanted(voile_root);
    let already_has_managed = is_managed(voile_root);

    let neptune_ok = matches_neptune(&base_dir);
    let want_neptune = neptune_ok
        && overlay.virgl_render_server.is_some()
        && overlay.libvirglrenderer.is_some();
    let want_dxmt_native =
        want_neptune && base_dir.join("linux/graphics").is_dir() && overlay.dxmt_native.is_some();
    let want_neptune_windows =
        neptune_ok && base_dir.join("linux/windows").is_dir() && overlay.neptune_windows.is_some();
    let wine_compat = has_compatible_wine_ffmpeg(&base_dir);
    let want_gst_root = wine_compat && overlay.gst_rtsp_root.is_some();
    let want_wine = wine_compat && overlay.wine_media_clipboard.is_some();
    let want_proton_exp =
        proton_experimental_enabled(voile_root) && overlay.proton_experimental.is_some();
    let want_proton_ge = proton_ge_enabled(voile_root) && overlay.proton_ge.is_some();

    let mut total = overlay.wsd.size;
    if let Some(a) = &overlay.fexdarwin_run {
        total += a.size;
    }
    if want_neptune {
        total += overlay.virgl_render_server.as_ref().unwrap().size;
        total += overlay.libvirglrenderer.as_ref().unwrap().size;
    }
    if want_dxmt_native {
        total += overlay.dxmt_native.as_ref().unwrap().size;
    }
    if want_neptune_windows {
        total += overlay.neptune_windows.as_ref().unwrap().size;
    }
    if want_gst_root {
        total += overlay.gst_rtsp_root.as_ref().unwrap().size;
    }
    if want_wine {
        total += overlay.wine_media_clipboard.as_ref().unwrap().size;
    }
    if want_proton_exp {
        total += overlay.proton_experimental.as_ref().unwrap().size;
    }
    if want_proton_ge {
        total += overlay.proton_ge.as_ref().unwrap().size;
    }
    progress.set_progress(0, total);

    let work = tempfile::Builder::new()
        .prefix(UNFINISHED)
        .tempdir_in(voile_root)?;

    let mut received = 0_u64;
    let downloaded = match download_all(
        &overlay,
        want_neptune,
        want_dxmt_native,
        want_neptune_windows,
        want_gst_root,
        want_wine,
        want_proton_exp,
        want_proton_ge,
        work.path(),
        progress,
        &mut received,
        total,
    )
    .await
    {
        Ok(files) => files,
        Err(Failure::Download) if already_has_managed => {
            // Keep offline play working with the existing managed overlay.
            return Ok(());
        }
        Err(err) => return Err(err),
    };

    let voile_root = voile_root.to_owned();
    let prefixes_root = prefixes_root.to_owned();
    let tag = overlay.tag.clone();
    tokio::task::spawn_blocking(move || {
        apply_staged(
            &voile_root,
            &prefixes_root,
            &base_dir,
            &base_version,
            &tag,
            &downloaded,
        )
    })
    .await
    .map_err(|_| Failure::Storage)?
}

struct DownloadedFiles {
    wsd: PathBuf,
    fexdarwin_run: Option<PathBuf>,
    virgl_render_server: Option<PathBuf>,
    libvirglrenderer: Option<PathBuf>,
    dxmt_native: Option<PathBuf>,
    neptune_windows: Option<PathBuf>,
    gst_rtsp_root: Option<PathBuf>,
    wine_media_clipboard: Option<PathBuf>,
    proton_experimental: Option<PathBuf>,
    proton_ge: Option<PathBuf>,
}

#[allow(clippy::too_many_arguments)]
async fn download_all(
    overlay: &OverlayRelease,
    want_neptune: bool,
    want_dxmt_native: bool,
    want_neptune_windows: bool,
    want_gst_root: bool,
    want_wine: bool,
    want_proton_exp: bool,
    want_proton_ge: bool,
    dir: &Path,
    progress: &Install,
    received: &mut u64,
    total: u64,
) -> Result<DownloadedFiles, Failure> {
    let client = reqwest::Client::builder()
        .https_only(true)
        .user_agent(USER_AGENT)
        .connect_timeout(Duration::from_secs(20))
        .read_timeout(Duration::from_secs(60))
        .build()
        .map_err(|_| Failure::Download)?;

    let wsd = download_asset(&client, &overlay.wsd, dir, "wsd", progress, received, total).await?;
    let fexdarwin_run = match &overlay.fexdarwin_run {
        Some(a) => Some(
            download_asset(&client, a, dir, "fexdarwin-run", progress, received, total).await?,
        ),
        None => None,
    };
    let (virgl_render_server, libvirglrenderer) = if want_neptune {
        let srv = download_asset(
            &client,
            overlay.virgl_render_server.as_ref().unwrap(),
            dir,
            "virgl_render_server",
            progress,
            received,
            total,
        )
        .await?;
        let lib = download_asset(
            &client,
            overlay.libvirglrenderer.as_ref().unwrap(),
            dir,
            "libvirglrenderer.1.dylib",
            progress,
            received,
            total,
        )
        .await?;
        (Some(srv), Some(lib))
    } else {
        (None, None)
    };
    let dxmt_native = if want_dxmt_native {
        let asset = overlay.dxmt_native.as_ref().unwrap();
        let filename = if asset.url.ends_with(".tar.gz") || asset.url.ends_with(".tgz") {
            "dxmt-native.tar.gz"
        } else {
            "dxmt-native"
        };
        Some(download_asset(&client, asset, dir, filename, progress, received, total).await?)
    } else {
        None
    };
    let neptune_windows = if want_neptune_windows {
        Some(
            download_asset(
                &client,
                overlay.neptune_windows.as_ref().unwrap(),
                dir,
                "neptune-windows.tar.gz",
                progress,
                received,
                total,
            )
            .await?,
        )
    } else {
        None
    };
    let gst_rtsp_root = if want_gst_root {
        Some(
            download_asset(
                &client,
                overlay.gst_rtsp_root.as_ref().unwrap(),
                dir,
                "gst-rtsp-root.tar.gz",
                progress,
                received,
                total,
            )
            .await?,
        )
    } else {
        None
    };
    let wine_media_clipboard = if want_wine {
        Some(
            download_asset(
                &client,
                overlay.wine_media_clipboard.as_ref().unwrap(),
                dir,
                "wine-media-clipboard.tar.gz",
                progress,
                received,
                total,
            )
            .await?,
        )
    } else {
        None
    };

    let proton_experimental = if want_proton_exp {
        Some(
            download_asset(
                &client,
                overlay.proton_experimental.as_ref().unwrap(),
                dir,
                "wine-proton-experimental.tar.gz",
                progress,
                received,
                total,
            )
            .await?,
        )
    } else {
        None
    };

    let proton_ge = if want_proton_ge {
        Some(
            download_asset(
                &client,
                overlay.proton_ge.as_ref().unwrap(),
                dir,
                "wine-proton-ge.tar.gz",
                progress,
                received,
                total,
            )
            .await?,
        )
    } else {
        None
    };

    Ok(DownloadedFiles {
        wsd,
        fexdarwin_run,
        virgl_render_server,
        libvirglrenderer,
        dxmt_native,
        neptune_windows,
        gst_rtsp_root,
        wine_media_clipboard,
        proton_experimental,
        proton_ge,
    })
}

async fn download_asset(
    client: &reqwest::Client,
    asset: &OverlayAsset,
    dir: &Path,
    filename: &str,
    progress: &Install,
    received: &mut u64,
    total: u64,
) -> Result<PathBuf, Failure> {
    let mut response = progress
        .cancellable(client.get(&asset.url).send())
        .await?
        .and_then(reqwest::Response::error_for_status)
        .map_err(|_| Failure::Download)?;
    let path = dir.join(filename);
    let mut file = fs::File::create(&path)?;
    let mut digest = Sha256::new();
    let mut size = 0_u64;
    while let Some(bytes) = progress
        .cancellable(response.chunk())
        .await?
        .map_err(|_| Failure::Download)?
    {
        size += bytes.len() as u64;
        if size > asset.size {
            return Err(Failure::Damaged);
        }
        digest.update(&bytes);
        file.write_all(&bytes)?;
        *received += bytes.len() as u64;
        progress.set_progress(*received, total);
    }
    if size != asset.size || format!("{:x}", digest.finalize()) != asset.sha256 {
        return Err(Failure::Damaged);
    }
    Ok(path)
}

fn run_cmd(program: &str, args: &[&Path]) -> Result<(), Failure> {
    let status = std::process::Command::new(program)
        .args(args)
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .status()?;
    status.success().then_some(()).ok_or(Failure::Damaged)
}

fn verify_macho_codesign(path: &Path) -> Result<(), Failure> {
    let status = std::process::Command::new("/usr/bin/codesign")
        .arg("--verify")
        .arg(path)
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .status()?;
    if !status.success() {
        return Err(Failure::Damaged);
    }
    Ok(())
}

fn install_macho(src: &Path, dst: &Path, verify_codesign: bool) -> Result<(), Failure> {
    fs::set_permissions(src, fs::Permissions::from_mode(0o755))?;
    if verify_codesign {
        verify_macho_codesign(src)?;
    }
    if let Some(parent) = dst.parent() {
        fs::create_dir_all(parent)?;
    }
    fs::copy(src, dst)?;
    fs::set_permissions(dst, fs::Permissions::from_mode(0o755))?;
    Ok(())
}

fn is_gzip_archive(path: &Path) -> bool {
    let name = path.file_name().and_then(|n| n.to_str()).unwrap_or("");
    if name.ends_with(".tar.gz") || name.ends_with(".tgz") {
        return true;
    }
    let Ok(mut file) = fs::File::open(path) else {
        return false;
    };
    let mut magic = [0u8; 2];
    file.read_exact(&mut magic).is_ok() && magic == [0x1f, 0x8b]
}

fn ensure_symlink(link: &Path, target: &str) -> std::io::Result<()> {
    if let Some(parent) = link.parent() {
        fs::create_dir_all(parent)?;
    }
    match fs::symlink_metadata(link) {
        Ok(meta) => {
            if meta.file_type().is_symlink()
                && fs::read_link(link).is_ok_and(|cur| cur == Path::new(target))
            {
                return Ok(());
            }
            if meta.is_dir() {
                fs::remove_dir_all(link)?;
            } else {
                fs::remove_file(link)?;
            }
        }
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => {}
        Err(err) => return Err(err),
    }
    std::os::unix::fs::symlink(target, link)
}

fn install_dxmt_native_framework(
    voile_root: &Path,
    staged: &Path,
    src: &Path,
    verify_codesign: bool,
) -> Result<(), Failure> {
    let fw_root = staged.join("linux/graphics/dxmt-native.framework");
    let fw_bin = fw_root.join("Versions/A/dxmt-native");
    if is_gzip_archive(src) {
        let unpack = tempfile::Builder::new()
            .prefix(UNFINISHED)
            .tempdir_in(voile_root)?;
        let status = std::process::Command::new("/usr/bin/tar")
            .arg("-xzf")
            .arg(src)
            .arg("-C")
            .arg(unpack.path())
            .stdin(std::process::Stdio::null())
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .status()?;
        if !status.success() {
            return Err(Failure::Damaged);
        }
        let nested_fw = unpack.path().join("dxmt-native.framework");
        let nested_bin = nested_fw.join("Versions/A/dxmt-native");
        let direct_bin = unpack.path().join("Versions/A/dxmt-native");
        let contents_bin = unpack.path().join("Contents/Versions/A/dxmt-native");
        let flat_bin = unpack.path().join("dxmt-native");
        if nested_bin.is_file() {
            fs::set_permissions(&nested_bin, fs::Permissions::from_mode(0o755))?;
            if verify_codesign {
                verify_macho_codesign(&nested_bin)?;
            }
            fs::create_dir_all(&fw_root)?;
            run_cmd("/usr/bin/ditto", &[nested_fw.as_path(), fw_root.as_path()])?;
        } else if direct_bin.is_file() {
            fs::set_permissions(&direct_bin, fs::Permissions::from_mode(0o755))?;
            if verify_codesign {
                verify_macho_codesign(&direct_bin)?;
            }
            fs::create_dir_all(&fw_root)?;
            run_cmd("/usr/bin/ditto", &[unpack.path(), fw_root.as_path()])?;
        } else if contents_bin.is_file() {
            install_macho(&contents_bin, &fw_bin, verify_codesign)?;
        } else if flat_bin.is_file() {
            install_macho(&flat_bin, &fw_bin, verify_codesign)?;
        } else {
            return Err(Failure::Damaged);
        }
    } else {
        install_macho(src, &fw_bin, verify_codesign)?;
    }
    fs::set_permissions(&fw_bin, fs::Permissions::from_mode(0o755))?;
    ensure_symlink(&fw_root.join("Versions/Current"), "A")?;
    ensure_symlink(&fw_root.join("dxmt-native"), "Versions/Current/dxmt-native")?;
    Ok(())
}

fn apply_staged(
    voile_root: &Path,
    prefixes_root: &Path,
    base_dir: &Path,
    base_version: &str,
    tag: &str,
    files: &DownloadedFiles,
) -> Result<(), Failure> {
    apply_staged_inner(voile_root, prefixes_root, base_dir, base_version, tag, files, true)
}

fn apply_staged_inner(
    voile_root: &Path,
    prefixes_root: &Path,
    base_dir: &Path,
    base_version: &str,
    tag: &str,
    files: &DownloadedFiles,
    verify_codesign: bool,
) -> Result<(), Failure> {
    let staging_parent = tempfile::Builder::new()
        .prefix(UNFINISHED)
        .tempdir_in(voile_root)?;
    let staged = staging_parent.path().join("current");

    // Clone base Voile with APFS copy-on-write (instant, near-zero extra disk space).
    let status = std::process::Command::new("/bin/cp")
        .arg("-cRP")
        .arg(base_dir)
        .arg(&staged)
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .status()?;
    if !status.success() {
        // Fallback if filesystem does not support APFS clonefile (e.g. non-APFS volume).
        run_cmd("/bin/cp", &[Path::new("-RP"), base_dir, &staged])?;
    }

    install_macho(&files.wsd, &staged.join("linux/engine/wsd"), verify_codesign)?;
    if let Some(fex) = &files.fexdarwin_run {
        install_macho(fex, &staged.join("linux/engine/fexdarwin-run"), verify_codesign)?;
    }
    if let (Some(srv), Some(lib)) = (&files.virgl_render_server, &files.libvirglrenderer) {
        install_macho(
            srv,
            &staged.join("linux/graphics/libexec/virgl_render_server"),
            verify_codesign,
        )?;
        install_macho(
            lib,
            &staged.join("linux/graphics/lib/libvirglrenderer.1.dylib"),
            verify_codesign,
        )?;
    }
    if let Some(dxmt) = &files.dxmt_native {
        install_dxmt_native_framework(voile_root, &staged, dxmt, verify_codesign)?;
    }
    if let Some(tarball) = &files.neptune_windows {
        let unpack = tempfile::Builder::new()
            .prefix(UNFINISHED)
            .tempdir_in(voile_root)?;
        let status = std::process::Command::new("/usr/bin/tar")
            .arg("-xzf")
            .arg(tarball)
            .arg("-C")
            .arg(unpack.path())
            .stdin(std::process::Stdio::null())
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .status()?;
        if !status.success() {
            return Err(Failure::Damaged);
        }
        let win_dst = staged.join("linux/windows");
        fs::create_dir_all(&win_dst)?;
        run_cmd("/usr/bin/ditto", &[unpack.path(), &win_dst])?;
    }
    if let Some(tarball) = &files.gst_rtsp_root {
        let unpack = tempfile::Builder::new()
            .prefix(UNFINISHED)
            .tempdir_in(voile_root)?;
        let status = std::process::Command::new("/usr/bin/tar")
            .arg("-xzf")
            .arg(tarball)
            .arg("-C")
            .arg(unpack.path())
            .stdin(std::process::Stdio::null())
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .status()?;
        if !status.success() {
            return Err(Failure::Damaged);
        }
        let root_dst = staged.join("linux/root");
        run_cmd("/usr/bin/ditto", &[unpack.path(), &root_dst])?;
        // Bump mtimes on plugins that dlopen libsoup-3.0.so.0 so any cached GStreamer
        // registry re-probes them immediately.
        for plugin in ["libgstsoup.so", "libgstadaptivedemux2.so"] {
            let p = root_dst
                .join("usr/lib/x86_64-linux-gnu/gstreamer-1.0")
                .join(plugin);
            if p.is_file() {
                let _ = std::process::Command::new("/usr/bin/touch").arg(&p).status();
            }
        }
    }
    crate::wine::linux_engine::ensure_guest_ipv4_preference(&staged.join("linux/root"));

    let mut unpacked_wine: Option<tempfile::TempDir> = None;
    if let Some(tarball) = &files.wine_media_clipboard {
        let unpack = tempfile::Builder::new()
            .prefix(UNFINISHED)
            .tempdir_in(voile_root)?;
        let status = std::process::Command::new("/usr/bin/tar")
            .arg("-xzf")
            .arg(tarball)
            .arg("-C")
            .arg(unpack.path())
            .stdin(std::process::Stdio::null())
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .status()?;
        if !status.success() {
            return Err(Failure::Damaged);
        }
        let wine_dst = staged.join("linux/wine");
        run_cmd("/usr/bin/ditto", &[unpack.path(), &wine_dst])?;
        // Bump wine.inf mtime so Wine automatically runs wineboot -u on existing prefixes.
        let wine_inf = wine_dst.join("share/wine/wine.inf");
        if wine_inf.is_file() {
            let _ = std::process::Command::new("/usr/bin/touch")
                .arg(&wine_inf)
                .status();
        }
        unpacked_wine = Some(unpack);
    }

    if let Some(tarball) = &files.proton_experimental {
        let proton_dst = staged.join("linux/wine-proton-experimental");
        if proton_dst.exists() {
            fs::remove_dir_all(&proton_dst)?;
        }
        fs::create_dir_all(&proton_dst)?;
        let status = std::process::Command::new("/usr/bin/tar")
            .arg("-xzf")
            .arg(tarball)
            .arg("-C")
            .arg(&proton_dst)
            .stdin(std::process::Stdio::null())
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .status()?;
        if !status.success() {
            return Err(Failure::Damaged);
        }
    }

    if let Some(tarball) = &files.proton_ge {
        let proton_dst = staged.join("linux/wine-proton-ge");
        if proton_dst.exists() {
            fs::remove_dir_all(&proton_dst)?;
        }
        fs::create_dir_all(&proton_dst)?;
        let status = std::process::Command::new("/usr/bin/tar")
            .arg("-xzf")
            .arg(tarball)
            .arg("-C")
            .arg(&proton_dst)
            .stdin(std::process::Stdio::null())
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .status()?;
        if !status.success() {
            return Err(Failure::Damaged);
        }
    }

    let stamp = OverlayStamp {
        tag: tag.to_owned(),
        base_voile: base_version.to_owned(),
        proton_experimental: files.proton_experimental.is_some(),
        proton_ge: files.proton_ge.is_some(),
    };
    fs::write(
        staged.join(STAMP_FILE),
        serde_json::to_vec_pretty(&stamp).map_err(|_| Failure::Storage)?,
    )?;

    // Swap staged directory into Voile/current cleanly.
    let current = voile_root.join(DEVELOPMENT);
    let old = if current.exists() {
        let old = staging_parent.path().join("old-current");
        fs::rename(&current, &old)?;
        Some(old)
    } else {
        None
    };
    if let Err(err) = fs::rename(&staged, &current) {
        if let Some(old) = old {
            let _ = fs::rename(old, &current);
        }
        return Err(err.into());
    }
    drop(staging_parent);

    // Sync updated DLLs directly into existing Linux prefixes so they take effect immediately.
    if let Some(unpack) = unpacked_wine {
        sync_linux_prefixes(prefixes_root, unpack.path());
    }
    Ok(())
}

fn sync_linux_prefixes(prefixes_root: &Path, wine_pack: &Path) {
    let Ok(entries) = fs::read_dir(prefixes_root) else {
        return;
    };
    let src64 = wine_pack.join("lib/wine/x86_64-windows");
    let src32 = wine_pack.join("lib/wine/i386-windows");
    for entry in entries.flatten() {
        let name = entry.file_name();
        if !name.to_string_lossy().ends_with("-linux") {
            continue;
        }
        // Clear any stale GStreamer plugin registry cache so newly added libsoup/TLS/plugins are probed.
        let gst_cache = entry.path().join(".cache/gstreamer-1.0");
        if let Ok(cache_entries) = fs::read_dir(&gst_cache) {
            for cache_file in cache_entries.flatten() {
                let fname = cache_file.file_name();
                let s = fname.to_string_lossy();
                if s.starts_with("registry") && s.ends_with(".bin") {
                    let _ = fs::remove_file(cache_file.path());
                }
            }
        }
        let prefix = entry.path().join("prefix");
        let sys32 = prefix.join("drive_c/windows/system32");
        if sys32.is_dir() {
            copy_dir_files(&src64, &sys32);
        }
        let syswow64 = prefix.join("drive_c/windows/syswow64");
        if syswow64.is_dir() {
            copy_dir_files(&src32, &syswow64);
        }
    }
}

fn copy_dir_files(src: &Path, dst: &Path) {
    let Ok(entries) = fs::read_dir(src) else {
        return;
    };
    for entry in entries.flatten() {
        let path = entry.path();
        if path.is_file() {
            let _ = fs::copy(&path, dst.join(entry.file_name()));
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn fake_base_voile(root: &Path, version: &str) -> PathBuf {
        let base = root.join(version);
        fs::create_dir_all(base.join("bin")).unwrap();
        fs::write(base.join("bin/wine"), "wine").unwrap();
        fs::create_dir_all(base.join("linux/engine")).unwrap();
        fs::write(base.join("linux/engine/wsd"), "stock-wsd").unwrap();
        fs::write(base.join("linux/engine/fexdarwin-run"), "stock-fex").unwrap();
        fs::create_dir_all(base.join("linux/wine/bin")).unwrap();
        fs::write(base.join("linux/wine/bin/wine"), "wine").unwrap();
        fs::create_dir_all(base.join("linux/wine/lib/wine/x86_64-windows")).unwrap();
        fs::create_dir_all(base.join("linux/wine/share/wine")).unwrap();
        fs::write(base.join("linux/wine/share/wine/wine.inf"), "orig").unwrap();
        fs::create_dir_all(base.join("linux/graphics/libexec")).unwrap();
        fs::create_dir_all(base.join("linux/graphics/lib")).unwrap();
        fs::create_dir_all(base.join("linux/root/usr/lib/x86_64-linux-gnu")).unwrap();
        fs::write(
            base.join("linux/root/usr/lib/x86_64-linux-gnu/libavcodec.so.61"),
            "ffmpeg",
        )
        .unwrap();
        fs::write(
            base.join("runtime.json"),
            format!(
                r#"{{"version":"{version}","contract":1,"linux":{{"neptune":"265be8af1786"}}}}"#
            ),
        )
        .unwrap();
        base
    }

    #[test]
    fn built_in_release_has_valid_urls_and_checksums() {
        let rel = built_in();
        assert!(is_valid_release(&rel));
        assert_eq!(rel.tag, "v0.1.20-metalfx");
        assert!(rel.dxmt_native.is_some());
        assert!(rel.neptune_windows.is_some());
        assert!(rel.gst_rtsp_root.is_some());
        assert!(rel.proton_experimental.is_some());
        assert!(rel.proton_ge.is_some());
    }

    #[test]
    fn needs_install_respects_manual_dev_runtime_and_detects_updates() {
        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path().join("Voile");
        fake_base_voile(&root, "v26.3.0-26");

        // No current yet -> needs install.
        assert!(needs_install(&root));

        // Manual current without stamp -> leave untouched.
        fs::create_dir_all(root.join("current/bin")).unwrap();
        fs::write(root.join("current/bin/wine"), "dev-wine").unwrap();
        assert!(!needs_install(&root));
        assert!(!is_managed(&root));

        // Managed current with old tag -> needs update.
        fs::create_dir_all(root.join("current/linux/engine")).unwrap();
        fs::write(root.join("current/linux/engine/wsd"), "old-wsd").unwrap();
        fs::write(
            root.join("current").join(STAMP_FILE),
            r#"{"tag":"v0.1.2-metalfx","base_voile":"v26.3.0-26"}"#,
        )
        .unwrap();
        assert!(is_managed(&root));
        assert!(needs_install(&root));

        // Managed current matching wanted tag & base_voile -> up to date.
        fs::write(
            root.join("current").join(STAMP_FILE),
            format!(
                r#"{{"tag":"{}","base_voile":"v26.3.0-26"}}"#,
                built_in().tag
            ),
        )
        .unwrap();
        assert!(!needs_install(&root));

        // Newer upstream base Voile installed -> needs re-apply on top of newer base.
        fake_base_voile(&root, "v26.3.0-27");
        assert!(needs_install(&root));
    }

    #[test]
    fn apply_staged_clones_overlays_and_syncs_existing_linux_prefixes() {
        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path().join("Voile");
        let prefixes = tmp.path().join("Prefixes");
        let base = fake_base_voile(&root, "v26.3.0-26");

        let sys32 = prefixes.join("steam-438100-windows-linux/prefix/drive_c/windows/system32");
        let syswow64 = prefixes.join("steam-438100-windows-linux/prefix/drive_c/windows/syswow64");
        fs::create_dir_all(&sys32).unwrap();
        fs::create_dir_all(&syswow64).unwrap();

        let dl = tmp.path().join("dl");
        fs::create_dir_all(&dl).unwrap();
        let wsd = dl.join("wsd");
        let fex = dl.join("fexdarwin-run");
        fs::write(&wsd, "new-wsd").unwrap();
        fs::write(&fex, "new-fex").unwrap();

        // Build a tiny fake wine-media-clipboard tarball.
        let pack_src = tmp.path().join("pack-src");
        fs::create_dir_all(pack_src.join("lib/wine/x86_64-windows")).unwrap();
        fs::create_dir_all(pack_src.join("lib/wine/i386-windows")).unwrap();
        fs::create_dir_all(pack_src.join("share/wine")).unwrap();
        fs::write(pack_src.join("lib/wine/x86_64-windows/winedmo.dll"), "dmo64").unwrap();
        fs::write(pack_src.join("lib/wine/i386-windows/winedmo.dll"), "dmo32").unwrap();
        fs::write(pack_src.join("share/wine/wine.inf"), "updated-inf").unwrap();
        let tarball = dl.join("wine-media-clipboard.tar.gz");
        let status = std::process::Command::new("/usr/bin/tar")
            .args(["-czf", tarball.to_str().unwrap(), "-C", pack_src.to_str().unwrap(), "."])
            .status()
            .unwrap();
        assert!(status.success());

        // Build a tiny fake neptune-windows tarball.
        let npt_src = tmp.path().join("npt-src");
        fs::create_dir_all(&npt_src).unwrap();
        fs::write(npt_src.join("d3d11.dll"), "neptune-d3d11").unwrap();
        let npt_tarball = dl.join("neptune-windows.tar.gz");
        let status = std::process::Command::new("/usr/bin/tar")
            .args([
                "-czf",
                npt_tarball.to_str().unwrap(),
                "-C",
                npt_src.to_str().unwrap(),
                "d3d11.dll",
            ])
            .status()
            .unwrap();
        assert!(status.success());

        let gst_cache = prefixes.join("steam-438100-windows-linux/.cache/gstreamer-1.0");
        fs::create_dir_all(&gst_cache).unwrap();
        let stale_reg = gst_cache.join("registry.x86_64.bin");
        fs::write(&stale_reg, "stale").unwrap();

        // Build a tiny fake gst-rtsp-root tarball.
        let gst_src = tmp.path().join("gst-src");
        fs::create_dir_all(gst_src.join("usr/lib/x86_64-linux-gnu/gio/modules")).unwrap();
        fs::write(
            gst_src.join("usr/lib/x86_64-linux-gnu/gio/modules/libgiognutls.so"),
            "tls",
        )
        .unwrap();
        let gst_tarball = dl.join("gst-rtsp-root.tar.gz");
        let status = std::process::Command::new("/usr/bin/tar")
            .args(["-czf", gst_tarball.to_str().unwrap(), "-C", gst_src.to_str().unwrap(), "."])
            .status()
            .unwrap();
        assert!(status.success());

        let files = DownloadedFiles {
            wsd,
            fexdarwin_run: Some(fex),
            virgl_render_server: None,
            libvirglrenderer: None,
            dxmt_native: None,
            neptune_windows: Some(npt_tarball),
            gst_rtsp_root: Some(gst_tarball),
            wine_media_clipboard: Some(tarball),
            proton_experimental: None,
            proton_ge: None,
        };
        apply_staged_inner(&root, &prefixes, &base, "v26.3.0-26", &built_in().tag, &files, false)
            .unwrap();

        assert_eq!(
            fs::read_to_string(root.join("current/linux/engine/wsd")).unwrap(),
            "new-wsd"
        );
        assert_eq!(
            fs::read_to_string(root.join("current/linux/engine/fexdarwin-run")).unwrap(),
            "new-fex"
        );
        assert_eq!(
            fs::read_to_string(root.join("current/linux/windows/d3d11.dll")).unwrap(),
            "neptune-d3d11"
        );
        assert_eq!(
            fs::read_to_string(
                root.join("current/linux/root/usr/lib/x86_64-linux-gnu/gio/modules/libgiognutls.so")
            )
            .unwrap(),
            "tls"
        );
        assert!(!stale_reg.exists());
        assert_eq!(
            fs::read_to_string(root.join("current/linux/wine/lib/wine/x86_64-windows/winedmo.dll"))
                .unwrap(),
            "dmo64"
        );
        assert_eq!(fs::read_to_string(sys32.join("winedmo.dll")).unwrap(), "dmo64");
        assert_eq!(fs::read_to_string(syswow64.join("winedmo.dll")).unwrap(), "dmo32");
        assert!(!needs_install(&root));
    }

    #[test]
    fn proton_experimental_is_opt_in_and_offloads_cleanly() {
        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path().join("Voile");
        fake_base_voile(&root, "v26.3.0-26");

        // Opt-in is OFF by default.
        assert!(!proton_experimental_enabled(&root));
        assert!(!proton_experimental_installed(&root));
        assert_eq!(proton_experimental_disk_bytes(&root), 0);
        assert!(proton_experimental_download_bytes(&root) > 0);

        // Managed current without Proton Experimental is up-to-date while opt-in is OFF.
        fs::create_dir_all(root.join("current/bin")).unwrap();
        fs::write(root.join("current/bin/wine"), "wine").unwrap();
        fs::create_dir_all(root.join("current/linux/engine")).unwrap();
        fs::write(root.join("current/linux/engine/wsd"), "wsd").unwrap();
        fs::write(root.join("current/linux/engine/fexdarwin-run"), "fex").unwrap();
        fs::create_dir_all(root.join("current/linux/wine/bin")).unwrap();
        fs::write(root.join("current/linux/wine/bin/wine"), "wine").unwrap();
        fs::write(
            root.join("current").join(STAMP_FILE),
            format!(
                r#"{{"tag":"{}","base_voile":"v26.3.0-26","proton_experimental":false}}"#,
                built_in().tag
            ),
        )
        .unwrap();
        assert!(!needs_install(&root));

        // Turning opt-in ON marks the overlay as needing Proton Experimental.
        set_proton_experimental_enabled(&root, true).unwrap();
        assert!(proton_experimental_enabled(&root));
        assert!(needs_install(&root));

        // Simulate Proton Experimental being installed on disk.
        let pe = root.join("current/linux/wine-proton-experimental");
        fs::create_dir_all(pe.join("bin")).unwrap();
        fs::write(pe.join("bin/wine"), vec![0u8; 4096]).unwrap();
        fs::write(pe.join("extra.bin"), vec![1u8; 8192]).unwrap();
        OptionalProton::Experimental.update_stamp(&root, true);
        assert!(proton_experimental_installed(&root));
        assert_eq!(proton_experimental_disk_bytes(&root), 4096 + 8192);
        assert!(!needs_install(&root));

        // Offloading removes the directory, disables opt-in, updates stamp, and keeps needs_install false.
        let freed = offload_proton_experimental(&root).unwrap();
        assert_eq!(freed, 4096 + 8192);
        assert!(!proton_experimental_installed(&root));
        assert!(!proton_experimental_enabled(&root));
        assert_eq!(proton_experimental_disk_bytes(&root), 0);
        assert!(!pe.exists());
        assert!(!needs_install(&root));
        assert!(!read_stamp(&root.join("current")).unwrap().proton_experimental);
    }

    #[test]
    fn matches_neptune_accepts_voile_v26_3_0_27() {
        let tmp = tempfile::tempdir().unwrap();
        let v26 = fake_base_voile(tmp.path(), "v26.3.0-26");
        assert!(matches_neptune(&v26));

        let v27 = tmp.path().join("v26.3.0-27");
        fs::create_dir_all(&v27).unwrap();
        fs::write(
            v27.join("runtime.json"),
            r#"{"version":"v26.3.0-27","contract":1,"linux":{"neptune":"8dbe6c0412345678"}}"#,
        )
        .unwrap();
        assert!(matches_neptune(&v27));

        let unknown = tmp.path().join("v26.3.0-99");
        fs::create_dir_all(&unknown).unwrap();
        fs::write(
            unknown.join("runtime.json"),
            r#"{"version":"v26.3.0-99","contract":1,"linux":{"neptune":"deadbeef0000"}}"#,
        )
        .unwrap();
        assert!(!matches_neptune(&unknown));
    }

    #[test]
    fn apply_staged_overlays_dxmt_native_raw_and_bundle_tarball() {
        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path().join("Voile");
        let prefixes = tmp.path().join("Prefixes");
        let base = fake_base_voile(&root, "v26.3.0-27");
        fs::write(
            base.join("runtime.json"),
            r#"{"version":"v26.3.0-27","contract":1,"linux":{"neptune":"8dbe6c041234"}}"#,
        )
        .unwrap();

        let dl = tmp.path().join("dl");
        fs::create_dir_all(&dl).unwrap();
        let wsd = dl.join("wsd");
        let dxmt_raw = dl.join("dxmt-native");
        fs::write(&wsd, "new-wsd").unwrap();
        fs::write(&dxmt_raw, "custom-dxmt-raw").unwrap();

        let files_raw = DownloadedFiles {
            wsd: wsd.clone(),
            fexdarwin_run: None,
            virgl_render_server: None,
            libvirglrenderer: None,
            dxmt_native: Some(dxmt_raw),
            neptune_windows: None,
            gst_rtsp_root: None,
            wine_media_clipboard: None,
            proton_experimental: None,
            proton_ge: None,
        };
        apply_staged_inner(&root, &prefixes, &base, "v26.3.0-27", &built_in().tag, &files_raw, false)
            .unwrap();
        let fw = root.join("current/linux/graphics/dxmt-native.framework");
        assert_eq!(fs::read_to_string(fw.join("Versions/A/dxmt-native")).unwrap(), "custom-dxmt-raw");
        assert_eq!(fs::read_link(fw.join("Versions/Current")).unwrap(), Path::new("A"));
        assert_eq!(
            fs::read_link(fw.join("dxmt-native")).unwrap(),
            Path::new("Versions/Current/dxmt-native")
        );

        let bundle_src = tmp.path().join("dxmt-bundle-src");
        fs::create_dir_all(bundle_src.join("Contents/Versions/A")).unwrap();
        fs::write(bundle_src.join("Contents/Versions/A/dxmt-native"), "custom-dxmt-contents").unwrap();
        let dxmt_tar = dl.join("dxmt-native.tar.gz");
        let status = std::process::Command::new("/usr/bin/tar")
            .args(["-czf", dxmt_tar.to_str().unwrap(), "-C", bundle_src.to_str().unwrap(), "."])
            .status()
            .unwrap();
        assert!(status.success());

        let files_tar = DownloadedFiles {
            wsd,
            fexdarwin_run: None,
            virgl_render_server: None,
            libvirglrenderer: None,
            dxmt_native: Some(dxmt_tar),
            neptune_windows: None,
            gst_rtsp_root: None,
            wine_media_clipboard: None,
            proton_experimental: None,
            proton_ge: None,
        };
        apply_staged_inner(&root, &prefixes, &base, "v26.3.0-27", &built_in().tag, &files_tar, false)
            .unwrap();
        assert_eq!(
            fs::read_to_string(fw.join("Versions/A/dxmt-native")).unwrap(),
            "custom-dxmt-contents"
        );
        assert_eq!(fs::read_link(fw.join("Versions/Current")).unwrap(), Path::new("A"));
        assert_eq!(
            fs::read_link(fw.join("dxmt-native")).unwrap(),
            Path::new("Versions/Current/dxmt-native")
        );
    }
}
