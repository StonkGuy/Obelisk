//! Private files and folders any part of Obelisk writes.
use std::{
    fs,
    io::{self, ErrorKind, Read},
    path::{Path, PathBuf},
};

pub(crate) fn private_directory(path: &Path) -> std::io::Result<()> {
    fs::create_dir_all(path)?;
    if !fs::symlink_metadata(path)?.file_type().is_dir() {
        return Err(std::io::ErrorKind::NotADirectory.into());
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        fs::set_permissions(path, fs::Permissions::from_mode(0o700))?;
    }
    Ok(())
}
/// Refuses a path for Cloud storage that is relative, climbs out with `..`,
/// or passes through a symbolic link other than macOS's /var and /tmp.
pub(crate) fn safe_storage_path(path: &Path) -> cloud_vault::Result<()> {
    if !path.is_absolute()
        || path
            .components()
            .any(|c| matches!(c, std::path::Component::ParentDir))
    {
        return Err(cloud_vault::Error::Invalid);
    }
    for parent in path.ancestors() {
        match fs::symlink_metadata(parent) {
            Ok(m)
                if m.file_type().is_symlink()
                    && ![Path::new("/var"), Path::new("/tmp")].contains(&parent) =>
            {
                return Err(cloud_vault::Error::Invalid);
            }
            Ok(_) => {}
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
            Err(e) => return Err(e.into()),
        }
    }
    Ok(())
}
/// A fresh folder accessible only to its owner, removed when the handle drops.
pub(crate) fn private_temp_dir(parent: &Path, prefix: &str) -> io::Result<tempfile::TempDir> {
    use std::os::unix::fs::PermissionsExt;
    tempfile::Builder::new()
        .prefix(prefix)
        .permissions(fs::Permissions::from_mode(0o700))
        .tempdir_in(parent)
}

/// Writes `bytes` to a file named `name` in a new folder inside `parent`
/// that only this user opens, whose name starts with `prefix`. The folder
/// lives as long as the returned TempDir.
pub(crate) fn private_temp_file(
    parent: &Path,
    prefix: &str,
    name: &str,
    bytes: &[u8],
) -> std::io::Result<(tempfile::TempDir, PathBuf)> {
    let directory = private_temp_dir(parent, prefix)?;
    let path = directory.path().join(name);
    obelisk_core::write_atomic(&path, bytes)?;
    Ok((directory, path))
}

/// Keep the prefix copy when it is already current. Stream a replacement
/// beside it so a failed copy leaves the old library intact, even if it is
/// read-only. The caller chooses and validates the destination directory.
///
/// # Errors
/// Returns the I/O error if the source cannot be read or the replacement
/// cannot be published. The existing copy stays in place on failure.
pub(crate) fn copy_library(source: &Path, destination: &Path) -> io::Result<()> {
    if same_contents(destination, source)? {
        return Ok(());
    }
    let parent = destination.parent().ok_or(io::ErrorKind::InvalidInput)?;
    let mut copy = tempfile::NamedTempFile::new_in(parent)?;
    io::copy(&mut fs::File::open(source)?, &mut copy)?;
    copy.persist(destination).map_err(|error| error.error)?;
    Ok(())
}

/// How much of each library is compared at a time.
const BLOCK: u64 = 64 * 1024;

/// Only reuse a regular file. A missing or unreadable prefix copy can
/// still be replaced in a writable directory, as can a symbolic link.
fn same_contents(destination: &Path, source: &Path) -> io::Result<bool> {
    match fs::symlink_metadata(destination) {
        Ok(metadata) if !metadata.is_file() => return Ok(false),
        Ok(_) => {}
        Err(error) if error.kind() == ErrorKind::NotFound => return Ok(false),
        Err(error) => return Err(error),
    }
    let mut existing = match fs::File::open(destination) {
        Ok(file) => file,
        Err(error)
            if matches!(
                error.kind(),
                ErrorKind::PermissionDenied | ErrorKind::NotFound
            ) =>
        {
            return Ok(false);
        }
        Err(error) => return Err(error),
    };
    let mut packaged = fs::File::open(source)?;
    if existing.metadata()?.len() != packaged.metadata()?.len() {
        return Ok(false);
    }
    let (mut left, mut right) = (Vec::new(), Vec::new());
    loop {
        left.clear();
        right.clear();
        let read = (&mut existing).take(BLOCK).read_to_end(&mut left)?;
        (&mut packaged).take(BLOCK).read_to_end(&mut right)?;
        if left != right {
            return Ok(false);
        }
        if read == 0 {
            return Ok(true);
        }
    }
}

/// AppleDouble header magic (`0x00051607`, RFC 1740) written by macOS to
/// `._*` sidecar files on non-APFS volumes such as ExFAT, FAT32, NTFS, and SMB.
const APPLE_DOUBLE_MAGIC: [u8; 4] = [0x00, 0x05, 0x16, 0x07];

/// Removes macOS AppleDouble (`._*`) metadata sidecar files inside `install`
/// when it lives on a different volume from `reference` (typically an external
/// ExFAT/FAT32 drive). Windows games—especially Unity titles scanning asset
/// folders like `StreamingAssets/*.assetbundle`—can otherwise pick up the 4 KB
/// sidecars as real game assets and fail to load.
///
/// On internal APFS volumes matching `reference`, this returns immediately
/// without walking `install`. Best-effort: I/O errors are ignored so cleanup
/// never blocks a game launch.
pub(crate) fn clean_apple_double_on_external_volume(install: &Path, reference: &Path) -> usize {
    let canonical = fs::canonicalize(install).unwrap_or_else(|_| install.to_path_buf());
    if !is_external_volume_subdir(&canonical, reference) {
        return 0;
    }
    remove_apple_double_files(&canonical)
}

fn is_external_volume_subdir(canonical: &Path, reference: &Path) -> bool {
    // Never scan the filesystem root, `/Volumes`, or a bare mount root `/Volumes/<vol>`.
    if canonical == Path::new("/")
        || canonical == Path::new("/Volumes")
        || canonical.parent() == Some(Path::new("/Volumes"))
    {
        return false;
    }
    if canonical.starts_with("/Volumes/") {
        return true;
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        if let (Ok(install_meta), Ok(ref_meta)) =
            (fs::metadata(canonical), fs::metadata(reference))
        {
            return install_meta.dev() != ref_meta.dev();
        }
    }
    false
}

/// Iteratively removes regular `._*` files under `root` whose first 4 bytes
/// match [`APPLE_DOUBLE_MAGIC`]. Symbolic links are never followed or removed.
fn remove_apple_double_files(root: &Path) -> usize {
    let mut removed = 0;
    let mut stack = vec![root.to_path_buf()];
    while let Some(dir) = stack.pop() {
        let Ok(entries) = fs::read_dir(&dir) else {
            continue;
        };
        for entry in entries.flatten() {
            let Ok(file_type) = entry.file_type() else {
                continue;
            };
            if file_type.is_dir() {
                stack.push(entry.path());
            } else if file_type.is_file()
                && entry.file_name().as_encoded_bytes().starts_with(b"._")
            {
                let path = entry.path();
                if is_apple_double_file(&path) && fs::remove_file(&path).is_ok() {
                    removed += 1;
                }
            }
        }
    }
    removed
}

fn is_apple_double_file(path: &Path) -> bool {
    let Ok(mut file) = fs::File::open(path) else {
        return false;
    };
    let mut header = [0_u8; 4];
    file.read_exact(&mut header).is_ok() && header == APPLE_DOUBLE_MAGIC
}

#[test]
fn libraries_compare_by_their_bytes_across_blocks() {
    let directory = tempfile::tempdir().unwrap();
    let write = |name: &str, bytes: &[u8]| {
        let path = directory.path().join(name);
        fs::write(&path, bytes).unwrap();
        path
    };
    let library = vec![7_u8; BLOCK as usize * 2 + 5];
    let mut changed = library.clone();
    *changed.last_mut().unwrap() = 8;
    let original = write("original", &library);

    assert!(same_contents(&original, &write("copy", &library)).unwrap());
    assert!(!same_contents(&original, &write("changed", &changed)).unwrap());
    assert!(!same_contents(&original, &write("shorter", &library[1..])).unwrap());
}

#[test]
fn a_missing_library_source_leaves_the_prefix_copy_intact() -> io::Result<()> {
    let directory = tempfile::tempdir()?;
    let destination = directory.path().join("steamclient64.dll");
    fs::write(&destination, b"installed")?;
    let error = copy_library(&directory.path().join("missing.dll"), &destination)
        .expect_err("missing source must fail the launch");
    assert_eq!(error.kind(), ErrorKind::NotFound);
    assert_eq!(fs::read(destination)?, b"installed");
    Ok(())
}

#[test]
fn an_identical_symlink_is_replaced_without_touching_its_target() -> io::Result<()> {
    let directory = tempfile::tempdir()?;
    let source = directory.path().join("packaged.dll");
    let destination = directory.path().join("installed.dll");
    fs::write(&source, b"library")?;
    std::os::unix::fs::symlink(&source, &destination)?;
    copy_library(&source, &destination)?;
    assert!(!destination.is_symlink());
    assert_eq!(fs::read(destination)?, b"library");
    assert_eq!(fs::read(source)?, b"library");
    Ok(())
}

#[test]
fn remove_apple_double_files_strips_nested_sidecars_only() -> io::Result<()> {
    let workspace = tempfile::tempdir()?;
    let game = workspace.path().join("game");
    let assets = game.join("Data/StreamingAssets/maps");
    let outside = workspace.path().join("outside");
    fs::create_dir_all(&assets)?;
    fs::create_dir_all(&outside)?;

    let mut apple_double = vec![0x00, 0x05, 0x16, 0x07, 0x00, 0x02, 0x00, 0x00];
    apple_double.extend_from_slice(b"Mac OS X        ");

    // Genuine AppleDouble sidecars (file + directory sidecar) should be removed.
    let sidecar_bundle = assets.join("._level01.assetbundle");
    let sidecar_dir = game.join("Data/StreamingAssets/._maps");
    fs::write(&sidecar_bundle, &apple_double)?;
    fs::write(&sidecar_dir, &apple_double)?;

    // Real asset bundle and non-AppleDouble `._*` files must stay intact.
    let real_bundle = assets.join("level01.assetbundle");
    let custom_dot_underscore = assets.join("._custom_game_data.bin");
    let tiny_dot_underscore = assets.join("._tiny");
    fs::write(&real_bundle, b"UnityFS\0real-asset-data")?;
    fs::write(&custom_dot_underscore, b"NOT_APPLE_DOUBLE")?;
    fs::write(&tiny_dot_underscore, b"\x00\x05")?;

    // Symlinks (file and directory) must never be followed or removed.
    let external_sidecar = outside.join("._external.assetbundle");
    fs::write(&external_sidecar, &apple_double)?;
    let linked_sidecar = assets.join("._linked.assetbundle");
    let linked_dir = game.join("linked_dir");
    std::os::unix::fs::symlink(&external_sidecar, &linked_sidecar)?;
    std::os::unix::fs::symlink(&outside, &linked_dir)?;

    let removed = remove_apple_double_files(&game);
    assert_eq!(removed, 2);
    assert!(!sidecar_bundle.exists());
    assert!(!sidecar_dir.exists());
    assert!(real_bundle.is_file());
    assert!(custom_dot_underscore.is_file());
    assert!(tiny_dot_underscore.is_file());
    assert!(linked_sidecar.is_symlink());
    assert!(external_sidecar.is_file());
    Ok(())
}

#[test]
fn clean_apple_double_on_external_volume_skips_same_volume() -> io::Result<()> {
    let root = tempfile::tempdir()?;
    let library = root.path().join("library");
    let install = root.path().join("game");
    fs::create_dir_all(&library)?;
    fs::create_dir_all(&install)?;

    let sidecar = install.join("._asset.bundle");
    fs::write(&sidecar, [0x00, 0x05, 0x16, 0x07, 0x00, 0x02, 0x00, 0x00])?;

    assert_eq!(clean_apple_double_on_external_volume(&install, &library), 0);
    assert!(sidecar.is_file());
    Ok(())
}

#[test]
fn is_external_volume_subdir_guards_roots_and_matches_external_games() -> io::Result<()> {
    let reference = tempfile::tempdir()?;
    assert!(!is_external_volume_subdir(Path::new("/"), reference.path()));
    assert!(!is_external_volume_subdir(
        Path::new("/Volumes"),
        reference.path()
    ));
    assert!(!is_external_volume_subdir(
        Path::new("/Volumes/ExternalSSD"),
        reference.path()
    ));
    assert!(is_external_volume_subdir(
        Path::new("/Volumes/ExternalSSD/Obelisk Games/Game"),
        reference.path()
    ));
    Ok(())
}
