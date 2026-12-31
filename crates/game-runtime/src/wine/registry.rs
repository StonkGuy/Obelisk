//! Direct, atomic updates to Wine `.reg` files (`user.reg` / `system.reg`)
//! without spawning an extra `reg.exe` / `regedit.exe` process.
use std::{
    fs, io,
    path::Path,
    time::{SystemTime, UNIX_EPOCH},
};

/// Suppresses Wine's interactive crash dialog (`HKCU\Software\Wine\WineDbg\ShowCrashDialog = "0"`)
/// so a crashing game exits cleanly and lets Obelisk capture diagnostics rather than
/// hanging behind an invisible or orphaned popup window.
pub(crate) fn disable_crash_dialog(prefix: &Path) {
    let user_reg = prefix.join("user.reg");
    if !user_reg.is_file() {
        return;
    }
    let _ = upsert_string_value(
        &user_reg,
        r"[Software\\Wine\\WineDbg]",
        "ShowCrashDialog",
        "0",
    );
}

/// DirectShow `IFilterMapper2` `FilterData` blob for `CLSID_Colour`
/// (`Color Space Converter`, `MERIT_NORMAL`, input + output pins supporting
/// RGB32 / ARGB32 / RGB24 / RGB555 / RGB565). Fresh Wine 11 prefixes no longer
/// populate this `ActiveMovie Filter Class Manager` entry, which causes
/// `ICaptureGraphBuilder2::RenderStream` to fail with `VFW_E_CANNOT_CONNECT`
/// whenever a game requests RGB32 from a V4L2 RGB24 camera.
const COLOR_SPACE_CONVERTER_FILTER_DATA: &str = "hex:02,00,00,00,00,00,40,00,02,00,00,00,00,00,00,00,30,70,69,33,00,00,00,00,00,00,00,00,05,00,00,00,00,00,00,00,00,00,00,00,30,74,79,33,00,00,00,00,e0,00,00,00,f0,00,00,00,31,74,79,33,00,00,00,00,e0,00,00,00,00,01,00,00,32,74,79,33,00,00,00,00,e0,00,00,00,10,01,00,00,33,74,79,33,00,00,00,00,e0,00,00,00,20,01,00,00,34,74,79,33,00,00,00,00,e0,00,00,00,30,01,00,00,31,70,69,33,08,00,00,00,00,00,00,00,05,00,00,00,00,00,00,00,00,00,00,00,30,74,79,33,00,00,00,00,e0,00,00,00,f0,00,00,00,31,74,79,33,00,00,00,00,e0,00,00,00,00,01,00,00,32,74,79,33,00,00,00,00,e0,00,00,00,10,01,00,00,33,74,79,33,00,00,00,00,e0,00,00,00,20,01,00,00,34,74,79,33,00,00,00,00,e0,00,00,00,30,01,00,00,76,69,64,73,00,00,10,00,80,00,00,aa,00,38,9b,71,7e,eb,36,e4,4f,52,ce,11,9f,53,00,20,af,0b,a7,70,7d,eb,36,e4,4f,52,ce,11,9f,53,00,20,af,0b,a7,70,7b,eb,36,e4,4f,52,ce,11,9f,53,00,20,af,0b,a7,70,7c,eb,36,e4,4f,52,ce,11,9f,53,00,20,af,0b,a7,70,7a,eb,36,e4,4f,52,ce,11,9f,53,00,20,af,0b,a7,70";

/// Registers DirectShow's Color Space Converter (`CLSID_Colour`) and points it
/// at our lightweight `obelisk_csc.dll` in `system32` so RGB24 V4L2 camera
/// streams connect cleanly to apps (like Unity 6 `WebCamTexture`) that request
/// RGB32, including on fresh Wine 11 prefixes that omit the `IFilterMapper2`
/// `ActiveMovie Filter Class Manager` entry.
pub(crate) fn register_color_space_converter(prefix: &Path) {
    let system_reg = prefix.join("system.reg");
    if !system_reg.is_file() {
        return;
    }
    let clsid_section = r"[Software\\Classes\\CLSID\\{1643E180-90F5-11CE-97D5-00AA0055595A}]";
    let inproc_section =
        r"[Software\\Classes\\CLSID\\{1643E180-90F5-11CE-97D5-00AA0055595A}\\InprocServer32]";
    let filter_instance_section = r"[Software\\Classes\\CLSID\\{083863F1-70DE-11D0-BD40-00A0C911CE86}\\Instance\\{1643E180-90F5-11CE-97D5-00AA0055595A}]";

    let _ = upsert_default_value(&system_reg, clsid_section, "Color Space Converter");
    let _ = upsert_default_value(
        &system_reg,
        inproc_section,
        r"C:\windows\system32\obelisk_csc.dll",
    );
    let _ = upsert_string_value(&system_reg, inproc_section, "ThreadingModel", "Both");
    let _ = upsert_string_value(
        &system_reg,
        filter_instance_section,
        "CLSID",
        "{1643E180-90F5-11CE-97D5-00AA0055595A}",
    );
    let _ = upsert_raw_value(
        &system_reg,
        filter_instance_section,
        "FilterData",
        COLOR_SPACE_CONVERTER_FILTER_DATA,
    );
    let _ = upsert_string_value(
        &system_reg,
        filter_instance_section,
        "FriendlyName",
        "Color Space Converter",
    );
}

/// A typed registry value written into a Wine `.reg` file.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) enum Value<'a> {
    String(&'a str),
    Dword(u32),
}

/// Applies a batch of `(subpath, values)` sections to a Wine `.reg` file
/// (`system.reg` or `user.reg`) in one atomic write. Empty `values` still
/// creates the section header if missing.
pub(crate) fn apply_batch(
    reg_file: &Path,
    sections: &[(String, Vec<(&str, Value<'_>)>)],
) -> io::Result<()> {
    if sections.is_empty() || !reg_file.is_file() {
        return Ok(());
    }
    let original = fs::read_to_string(reg_file)?;
    let now = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs();
    let mut text = original.clone();
    for (subpath, values) in sections {
        let section = format!("[{}]", subpath.replace('\\', r"\\"));
        if values.is_empty() {
            text = ensure_section_in_text(&text, &section, now);
            continue;
        }
        for (name, value) in values {
            let (key_prefix, value_line) = if name.is_empty() {
                let line = match value {
                    Value::String(s) => format!("@=\"{}\"", escape_reg_string(s)),
                    Value::Dword(n) => format!("@=dword:{n:08x}"),
                };
                ("@=".to_owned(), line)
            } else {
                let escaped_name = escape_reg_string(name);
                let prefix = format!("\"{}\"=", escaped_name.to_ascii_lowercase());
                let line = match value {
                    Value::String(s) => format!("\"{escaped_name}\"=\"{}\"", escape_reg_string(s)),
                    Value::Dword(n) => format!("\"{escaped_name}\"=dword:{n:08x}"),
                };
                (prefix, line)
            };
            text = upsert_entry_in_text(&text, &section, &key_prefix, &value_line, now);
        }
    }
    if text != original {
        obelisk_core::write_atomic(reg_file, text.as_bytes())?;
    }
    Ok(())
}

fn escape_reg_string(value: &str) -> String {
    value
        .replace('\\', r"\\")
        .replace('"', "\\\"")
        .replace('\r', r"\r")
        .replace('\n', r"\n")
}

fn ensure_section_in_text(text: &str, section_header: &str, now: u64) -> String {
    let section_prefix = section_header.trim_end_matches(']').to_ascii_lowercase();
    for line in text.lines() {
        let lower = line.to_ascii_lowercase();
        if lower.starts_with(&section_prefix)
            && lower.as_bytes().get(section_prefix.len()) == Some(&b']')
        {
            return text.to_owned();
        }
    }
    let mut out = text.to_owned();
    if !out.ends_with('\n') && !out.is_empty() {
        out.push('\n');
    }
    out.push_str(&format!("\n{section_header} {now}\n"));
    out
}

/// Inserts or updates a raw typed value `"name"=raw_value` (such as `hex:...` or
/// `dword:...`) inside `section` of a Wine `.reg` file, writing atomically.
pub(crate) fn upsert_raw_value(
    reg_file: &Path,
    section: &str,
    name: &str,
    raw_value: &str,
) -> io::Result<()> {
    let text = fs::read_to_string(reg_file)?;
    let now = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs();
    let value_line = format!("\"{name}\"={raw_value}");
    let key_prefix = format!("\"{}\"=", name.to_ascii_lowercase());
    let updated = upsert_entry_in_text(&text, section, &key_prefix, &value_line, now);
    if updated != text {
        obelisk_core::write_atomic(reg_file, updated.as_bytes())?;
    }
    Ok(())
}

/// Inserts or updates the default `@="value"` entry inside `section` of a Wine
/// `.reg` file (`user.reg` or `system.reg`), writing the result atomically.
pub(crate) fn upsert_default_value(reg_file: &Path, section: &str, value: &str) -> io::Result<()> {
    let text = fs::read_to_string(reg_file)?;
    let now = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs();
    let escaped_value = value.replace('\\', "\\\\").replace('"', "\\\"");
    let value_line = format!("@=\"{escaped_value}\"");
    let updated = upsert_entry_in_text(&text, section, "@=", &value_line, now);
    if updated != text {
        obelisk_core::write_atomic(reg_file, updated.as_bytes())?;
    }
    Ok(())
}

/// Inserts or updates a string value `"name"="value"` inside `section` of a Wine
/// `.reg` file (`user.reg` or `system.reg`), writing the result atomically.
pub(crate) fn upsert_string_value(
    reg_file: &Path,
    section: &str,
    name: &str,
    value: &str,
) -> io::Result<()> {
    let text = fs::read_to_string(reg_file)?;
    let now = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs();
    let escaped_value = value.replace('\\', "\\\\").replace('"', "\\\"");
    let value_line = format!("\"{name}\"=\"{escaped_value}\"");
    let key_prefix = format!("\"{}\"=", name.to_ascii_lowercase());
    let updated = upsert_entry_in_text(&text, section, &key_prefix, &value_line, now);
    if updated != text {
        obelisk_core::write_atomic(reg_file, updated.as_bytes())?;
    }
    Ok(())
}

/// Removes `"name"=...` inside `section` of a Wine `.reg` file if present.
pub(crate) fn remove_value(reg_file: &Path, section: &str, name: &str) -> io::Result<()> {
    let text = fs::read_to_string(reg_file)?;
    let updated = remove_value_in_text(&text, section, name);
    if updated != text {
        obelisk_core::write_atomic(reg_file, updated.as_bytes())?;
    }
    Ok(())
}

fn upsert_entry_in_text(
    text: &str,
    section_header: &str,
    key_prefix: &str,
    value_line: &str,
    now: u64,
) -> String {
    let section_prefix = section_header.trim_end_matches(']').to_ascii_lowercase();
    let mut lines: Vec<String> = text.lines().map(str::to_owned).collect();

    let mut found_section = None;
    for (idx, line) in lines.iter().enumerate() {
        let lower = line.to_ascii_lowercase();
        if lower.starts_with(&section_prefix)
            && lower.as_bytes().get(section_prefix.len()) == Some(&b']')
        {
            found_section = Some(idx);
            break;
        }
    }

    if let Some(sec_idx) = found_section {
        let mut end = sec_idx + 1;
        while end < lines.len() && !lines[end].starts_with('[') {
            end += 1;
        }
        let mut idx = sec_idx + 1;
        while idx < end {
            if lines[idx].to_ascii_lowercase().starts_with(key_prefix) {
                let mut span_end = idx + 1;
                while span_end < end && lines[span_end - 1].ends_with('\\') {
                    span_end += 1;
                }
                if span_end == idx + 1 && lines[idx] == value_line {
                    return text.to_owned();
                }
                lines.splice(idx..span_end, std::iter::once(value_line.to_owned()));
                let mut out = lines.join("\n");
                out.push('\n');
                return out;
            }
            idx += 1;
            while idx < end && lines[idx - 1].ends_with('\\') {
                idx += 1;
            }
        }
        let mut insert_at = sec_idx + 1;
        while insert_at < end && lines[insert_at].starts_with('#') {
            insert_at += 1;
        }
        lines.insert(insert_at, value_line.to_owned());
        let mut out = lines.join("\n");
        out.push('\n');
        return out;
    }

    let mut out = text.to_owned();
    if !out.ends_with('\n') && !out.is_empty() {
        out.push('\n');
    }
    out.push_str(&format!("\n{section_header} {now}\n{value_line}\n"));
    out
}

fn remove_value_in_text(text: &str, section_header: &str, key_name: &str) -> String {
    let section_prefix = section_header.trim_end_matches(']').to_ascii_lowercase();
    let key_prefix = format!("\"{}\"=", key_name.to_ascii_lowercase());
    let mut in_section = false;
    let mut skipping_continuation = false;
    let mut changed = false;
    let mut kept: Vec<&str> = Vec::new();
    for line in text.lines() {
        if skipping_continuation {
            skipping_continuation = line.ends_with('\\');
            continue;
        }
        if line.starts_with('[') {
            let lower = line.to_ascii_lowercase();
            in_section = lower.starts_with(&section_prefix)
                && lower.as_bytes().get(section_prefix.len()) == Some(&b']');
        } else if in_section && line.to_ascii_lowercase().starts_with(&key_prefix) {
            changed = true;
            skipping_continuation = line.ends_with('\\');
            continue;
        }
        kept.push(line);
    }
    if !changed {
        return text.to_owned();
    }
    let mut out = kept.join("\n");
    out.push('\n');
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use tempfile::tempdir;

    #[test]
    fn disable_crash_dialog_inserts_and_is_idempotent() {
        let dir = tempdir().unwrap();
        let user_reg = dir.path().join("user.reg");
        fs::write(&user_reg, "WINE REGISTRY Version 2\n").unwrap();

        disable_crash_dialog(dir.path());
        let first = fs::read_to_string(&user_reg).unwrap();
        assert!(first.contains(r"[Software\\Wine\\WineDbg]"));
        assert!(first.contains("\"ShowCrashDialog\"=\"0\""));

        disable_crash_dialog(dir.path());
        let second = fs::read_to_string(&user_reg).unwrap();
        assert_eq!(first, second);
    }

    #[test]
    fn upsert_updates_existing_key_case_insensitively() {
        let dir = tempdir().unwrap();
        let reg = dir.path().join("system.reg");
        fs::write(
            &reg,
            "WINE REGISTRY Version 2\n\n[Software\\\\NVIDIA Corporation\\\\Global\\\\NGXCore] 123\n\"fullpath\"=\"D:\\\\old\"\n",
        )
        .unwrap();

        upsert_string_value(
            &reg,
            r"[Software\\NVIDIA Corporation\\Global\\NGXCore]",
            "FullPath",
            r"C:\windows\system32",
        )
        .unwrap();
        let text = fs::read_to_string(&reg).unwrap();
        assert!(text.contains(r#""FullPath"="C:\\windows\\system32""#));
        assert!(!text.contains("old"));

        remove_value(
            &reg,
            r"[Software\\NVIDIA Corporation\\Global\\NGXCore]",
            "FullPath",
        )
        .unwrap();
        let removed = fs::read_to_string(&reg).unwrap();
        assert!(!removed.contains("FullPath"));
    }

    #[test]
    fn register_color_space_converter_populates_fresh_prefix_and_is_idempotent() {
        let dir = tempdir().unwrap();
        let reg = dir.path().join("system.reg");
        fs::write(&reg, "WINE REGISTRY Version 2\n").unwrap();

        register_color_space_converter(dir.path());
        let first = fs::read_to_string(&reg).unwrap();
        assert!(first.contains(
            r"[Software\\Classes\\CLSID\\{1643E180-90F5-11CE-97D5-00AA0055595A}]"
        ));
        assert!(first.contains(r#"@="Color Space Converter""#));
        assert!(first.contains(r#"@="C:\\windows\\system32\\obelisk_csc.dll""#));
        assert!(first.contains(r#""ThreadingModel"="Both""#));
        assert!(first.contains(
            r"[Software\\Classes\\CLSID\\{083863F1-70DE-11D0-BD40-00A0C911CE86}\\Instance\\{1643E180-90F5-11CE-97D5-00AA0055595A}]"
        ));
        assert!(first.contains(r#""CLSID"="{1643E180-90F5-11CE-97D5-00AA0055595A}""#));
        assert!(first.contains(&format!(
            "\"FilterData\"={COLOR_SPACE_CONVERTER_FILTER_DATA}"
        )));
        assert!(first.contains(r#""FriendlyName"="Color Space Converter""#));

        register_color_space_converter(dir.path());
        let second = fs::read_to_string(&reg).unwrap();
        assert_eq!(first, second);
    }

    #[test]
    fn register_color_space_converter_replaces_multiline_filter_data_and_quartz_default() {
        let dir = tempdir().unwrap();
        let reg = dir.path().join("system.reg");
        fs::write(
            &reg,
            concat!(
                "WINE REGISTRY Version 2\n\n",
                "[Software\\\\Classes\\\\CLSID\\\\{1643E180-90F5-11CE-97D5-00AA0055595A}\\\\InprocServer32] 123\n",
                "#time=1dc700000000000\n",
                "@=\"C:\\\\windows\\\\system32\\\\quartz.dll\"\n",
                "\"ThreadingModel\"=\"Both\"\n\n",
                "[Software\\\\Classes\\\\CLSID\\\\{083863F1-70DE-11D0-BD40-00A0C911CE86}\\\\Instance\\\\{1643E180-90F5-11CE-97D5-00AA0055595A}] 123\n",
                "\"CLSID\"=\"{1643E180-90F5-11CE-97D5-00AA0055595A}\"\n",
                "\"FilterData\"=hex:02,00,00,00,\\\n",
                "  de,ad,be,ef\n",
                "\"FriendlyName\"=\"Color Space Converter\"\n",
            ),
        )
        .unwrap();

        register_color_space_converter(dir.path());
        let first = fs::read_to_string(&reg).unwrap();
        assert!(first.contains(r#"@="C:\\windows\\system32\\obelisk_csc.dll""#));
        assert!(!first.contains("quartz.dll"));
        assert!(!first.contains("de,ad,be,ef"));
        assert!(first.contains(&format!(
            "\"FilterData\"={COLOR_SPACE_CONVERTER_FILTER_DATA}"
        )));

        register_color_space_converter(dir.path());
        let second = fs::read_to_string(&reg).unwrap();
        assert_eq!(first, second);
    }
}
