//! A prefix's Windows fonts. Wine brings stand-ins for a handful of them and
//! leaves `C:\windows\Fonts` empty. A Unity game lists that folder itself and
//! asks for its fonts by name, Arial first: VRChat finds none there and draws
//! the text set in them as blanks. The Mac holds its own copies of Arial and
//! of most fonts Windows software names, so each of those files is linked into
//! the prefix's Fonts folder: no prefix stores a copy, and the folder itself
//! stays writable for games and installers that drop fonts of their own there.
use std::{
    collections::HashSet,
    ffi::OsString,
    fs, io,
    path::Path,
};

/// The Mac's fonts that Windows has too: Arial, Arial Unicode, Microsoft Sans
/// Serif, Tahoma, Verdana, Times New Roman, Courier New and their like.
pub(super) const MAC: &str = "/System/Library/Fonts/Supplemental";
/// A prefix's Fonts folder.
const FOLDER: &str = "drive_c/windows/Fonts";

/// Whether the Fonts folder of `prefix` holds any link into `target`.
pub(super) fn linked(prefix: &Path, target: &Path) -> bool {
    let folder = prefix.join(FOLDER);
    let Ok(metadata) = fs::symlink_metadata(&folder) else {
        return false;
    };
    if metadata.file_type().is_symlink() {
        return fs::read_link(&folder).is_ok_and(|current| current == target);
    }
    if !metadata.is_dir() {
        return false;
    }
    let Ok(entries) = fs::read_dir(&folder) else {
        return false;
    };
    entries.flatten().any(|entry| {
        entry.file_type().is_ok_and(|kind| kind.is_symlink())
            && fs::read_link(entry.path()).is_ok_and(|dest| dest.parent() == Some(target))
    })
}

/// Links the Mac's fonts, which the prefix's Wine sees at `target`, into the
/// Fonts folder of `prefix`: on every launch, so a prefix older than the links
/// gets them too. Fonts are not worth a launch: a prefix that cannot get them
/// starts its game as before.
pub(super) fn furnish(prefix: &Path, target: &Path) {
    let source = Path::new(MAC);
    if !source.is_dir() {
        return;
    }
    if let Err(error) = link(prefix, source, target) {
        crate::diagnostics::log(&format!(
            "The fonts of {} were not linked: {error}",
            prefix.display()
        ));
    }
}

/// Links each font file in `source` into the Fonts folder of `prefix` pointing
/// at `target/<file>`, and says whether the folder now links into `target`.
/// The Fonts folder stays a writable directory so installers and games can
/// still add their own fonts; any font already present is left untouched, as
/// is a Fonts symlink pointing elsewhere (which is the player's own). An older
/// directory symlink to `target` itself is migrated to a writable directory of
/// per-file links. A prefix without its Windows folder is not one yet.
fn link(prefix: &Path, source: &Path, target: &Path) -> io::Result<bool> {
    let folder = prefix.join(FOLDER);
    match fs::symlink_metadata(&folder) {
        Ok(found) if found.file_type().is_symlink() => {
            if !fs::read_link(&folder).is_ok_and(|current| current == target) {
                return Ok(false);
            }
            fs::remove_file(&folder)?;
            fs::create_dir(&folder)?;
        }
        Ok(found) if found.is_dir() => {}
        Ok(_) => return Ok(false),
        Err(error) if error.kind() == io::ErrorKind::NotFound => {
            if !folder.parent().is_some_and(Path::is_dir) {
                return Ok(false);
            }
            fs::create_dir(&folder)?;
        }
        Err(error) => return Err(error),
    }

    let mut expected = HashSet::new();
    for entry in fs::read_dir(source)? {
        let entry = entry?;
        let name = entry.file_name();
        if name.as_encoded_bytes().starts_with(b".") || entry.file_type()?.is_dir() {
            continue;
        }
        expected.insert(name);
    }
    if expected.is_empty() {
        return Ok(false);
    }

    let mut existing: HashSet<OsString> = HashSet::new();
    let mut has_ours = false;
    for entry in fs::read_dir(&folder)? {
        let entry = entry?;
        let name = entry.file_name();
        let path = entry.path();
        if entry.file_type()?.is_symlink()
            && let Ok(dest) = fs::read_link(&path)
            && dest.parent() == Some(target)
        {
            if !expected.contains(&name) {
                fs::remove_file(&path)?;
                continue;
            }
            has_ours = true;
        }
        existing.insert(name);
    }

    for name in &expected {
        if existing.contains(name) {
            continue;
        }
        match std::os::unix::fs::symlink(target.join(name), folder.join(name)) {
            Ok(()) => has_ours = true,
            // On case-insensitive APFS a game's own font may differ only in case.
            Err(error) if error.kind() == io::ErrorKind::AlreadyExists => {}
            Err(error) => return Err(error),
        }
    }

    Ok(has_ours)
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A prefix whose Windows folder exists, and a folder of fonts to link.
    fn prefix() -> (tempfile::TempDir, std::path::PathBuf, std::path::PathBuf) {
        let directory = tempfile::tempdir().unwrap();
        let prefix = directory.path().join("prefix");
        let fonts = directory.path().join("fonts");
        fs::create_dir_all(prefix.join("drive_c/windows")).unwrap();
        fs::create_dir_all(&fonts).unwrap();
        fs::write(fonts.join("Arial.ttf"), "arial").unwrap();
        fs::write(fonts.join("Tahoma.ttf"), "tahoma").unwrap();
        fs::write(fonts.join(".DS_Store"), "").unwrap();
        (directory, prefix, fonts)
    }

    #[test]
    fn the_empty_fonts_folder_gets_per_file_links_and_stays_writable() {
        let (_directory, prefix, fonts) = prefix();
        let folder = prefix.join(FOLDER);
        // Wine creates the folder and puts nothing in it.
        fs::create_dir(&folder).unwrap();
        assert!(!linked(&prefix, &fonts));

        assert!(link(&prefix, &fonts, &fonts).unwrap());

        assert!(linked(&prefix, &fonts));
        assert!(fs::symlink_metadata(&folder).unwrap().is_dir());
        assert_eq!(
            fs::read_link(folder.join("Arial.ttf")).unwrap(),
            fonts.join("Arial.ttf")
        );
        assert_eq!(
            fs::read_to_string(folder.join("Arial.ttf")).unwrap(),
            "arial"
        );
        assert!(!folder.join(".DS_Store").exists());

        // An installer can still drop its own font into the folder afterwards.
        fs::write(folder.join("installer.ttf"), "custom").unwrap();
        assert!(link(&prefix, &fonts, &fonts).unwrap());
        assert_eq!(
            fs::read_to_string(folder.join("installer.ttf")).unwrap(),
            "custom"
        );
    }

    #[test]
    fn a_prefix_without_its_fonts_folder_gets_one_with_links() {
        let (_directory, prefix, fonts) = prefix();

        assert!(link(&prefix, &fonts, &fonts).unwrap());

        assert!(linked(&prefix, &fonts));
        assert!(fs::symlink_metadata(prefix.join(FOLDER)).unwrap().is_dir());
        assert_eq!(
            fs::read_link(prefix.join(FOLDER).join("Arial.ttf")).unwrap(),
            fonts.join("Arial.ttf")
        );
    }

    #[test]
    fn a_folder_that_already_holds_fonts_keeps_them_and_gets_the_rest() {
        let (_directory, prefix, fonts) = prefix();
        let folder = prefix.join(FOLDER);
        fs::create_dir(&folder).unwrap();
        fs::write(folder.join("game.ttf"), "installed").unwrap();
        fs::write(folder.join("Arial.ttf"), "game-arial").unwrap();

        assert!(link(&prefix, &fonts, &fonts).unwrap());

        assert!(linked(&prefix, &fonts));
        assert!(fs::symlink_metadata(&folder).unwrap().is_dir());
        // Existing fonts (including same-named ones) stay untouched.
        assert!(!fs::symlink_metadata(folder.join("Arial.ttf"))
            .unwrap()
            .file_type()
            .is_symlink());
        assert_eq!(
            fs::read_to_string(folder.join("Arial.ttf")).unwrap(),
            "game-arial"
        );
        assert_eq!(
            fs::read_to_string(folder.join("game.ttf")).unwrap(),
            "installed"
        );
        // Non-conflicting fonts from the Mac are linked alongside them.
        assert_eq!(
            fs::read_link(folder.join("Tahoma.ttf")).unwrap(),
            fonts.join("Tahoma.ttf")
        );
    }

    #[test]
    fn an_older_directory_symlink_to_target_migrates_to_per_file_links() {
        let (_directory, prefix, fonts) = prefix();
        let folder = prefix.join(FOLDER);
        std::os::unix::fs::symlink(&fonts, &folder).unwrap();
        assert!(linked(&prefix, &fonts));

        assert!(link(&prefix, &fonts, &fonts).unwrap());

        assert!(fs::symlink_metadata(&folder).unwrap().is_dir());
        assert!(linked(&prefix, &fonts));
        assert_eq!(
            fs::read_link(folder.join("Arial.ttf")).unwrap(),
            fonts.join("Arial.ttf")
        );
    }

    #[test]
    fn stale_links_to_removed_mac_fonts_are_pruned() {
        let (_directory, prefix, fonts) = prefix();
        let folder = prefix.join(FOLDER);
        fs::create_dir(&folder).unwrap();
        assert!(link(&prefix, &fonts, &fonts).unwrap());

        fs::remove_file(fonts.join("Tahoma.ttf")).unwrap();
        assert!(link(&prefix, &fonts, &fonts).unwrap());

        assert!(fs::symlink_metadata(folder.join("Tahoma.ttf")).is_err());
        assert_eq!(
            fs::read_link(folder.join("Arial.ttf")).unwrap(),
            fonts.join("Arial.ttf")
        );
    }

    #[test]
    fn a_link_to_elsewhere_stays() {
        let (directory, prefix, fonts) = prefix();
        let own = directory.path().join("own");
        fs::create_dir(&own).unwrap();
        let folder = prefix.join(FOLDER);
        std::os::unix::fs::symlink(&own, &folder).unwrap();

        assert!(!link(&prefix, &fonts, &fonts).unwrap());

        assert_eq!(fs::read_link(&folder).unwrap(), own);
    }

    #[test]
    fn a_folder_that_is_no_prefix_yet_gets_nothing() {
        let directory = tempfile::tempdir().unwrap();
        let prefix = directory.path().join("prefix");
        let fonts = directory.path().join("fonts");
        fs::create_dir_all(&prefix).unwrap();
        fs::create_dir_all(&fonts).unwrap();
        fs::write(fonts.join("Arial.ttf"), "arial").unwrap();

        assert!(!link(&prefix, &fonts, &fonts).unwrap());

        assert!(!prefix.join("drive_c").exists());
    }
}
