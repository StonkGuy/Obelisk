use super::*;

#[test]
fn the_hud_shows_over_the_game_only_when_asked() {
    assert!(environment(false).is_empty());
    let shown_env = environment(true);
    assert!(shown_env.contains(&(ENABLED, "1")));
    assert!(shown_env.contains(&(OPACITY, "1")));
    assert!(shown_env.contains(&(LOG_ENABLED, "1")));
    assert!(shown_env.contains(&(DISABLE_MENU_BAR, "1")));
}

#[test]
fn hud_mode_is_off_by_default_and_supports_explicit_opt_in() {
    assert_eq!(mode_from_sources(false, None, None, None), Mode::Off);
    assert_eq!(mode_from_sources(true, None, None, None), Mode::Visible);

    let visible_opt_in = BTreeMap::from([(OPT_IN.to_owned(), "1".to_owned())]);
    assert_eq!(
        mode_from_sources(false, Some(&visible_opt_in), None, None),
        Mode::Visible
    );

    let mtl_hud_var = BTreeMap::from([(ENABLED.to_owned(), "true".to_owned())]);
    assert_eq!(
        mode_from_sources(false, Some(&mtl_hud_var), None, None),
        Mode::Visible
    );

    let log_opt_in = BTreeMap::from([(TELEMETRY_OPT_IN.to_owned(), "on".to_owned())]);
    assert_eq!(
        mode_from_sources(false, Some(&log_opt_in), None, None),
        Mode::LogOnly
    );

    // Explicit per-game opt-out beats host environment opt-in.
    let explicit_off = BTreeMap::from([(OPT_IN.to_owned(), "0".to_owned())]);
    assert_eq!(
        mode_from_sources(false, Some(&explicit_off), Some("1"), Some("1")),
        Mode::Off
    );

    // Host environment variables can opt in visibly or for log-only telemetry.
    assert_eq!(
        mode_from_sources(false, None, Some("1"), None),
        Mode::Visible
    );
    assert_eq!(
        mode_from_sources(false, None, None, Some("1")),
        Mode::LogOnly
    );

    // Per-game OBELISK_METAL_HUD_LOG=0 suppresses host OBELISK_METAL_HUD_LOG=1,
    // while OBELISK_METAL_HUD=0 still allows explicit per-game OBELISK_METAL_HUD_LOG=1.
    let log_off = BTreeMap::from([(TELEMETRY_OPT_IN.to_owned(), "0".to_owned())]);
    assert_eq!(
        mode_from_sources(false, Some(&log_off), None, Some("1")),
        Mode::Off
    );
    assert_eq!(
        mode_from_sources(false, Some(&log_off), Some("1"), Some("1")),
        Mode::Visible
    );
    let visible_off_log_on = BTreeMap::from([
        (OPT_IN.to_owned(), "0".to_owned()),
        (TELEMETRY_OPT_IN.to_owned(), "1".to_owned()),
    ]);
    assert_eq!(
        mode_from_sources(false, Some(&visible_off_log_on), Some("1"), None),
        Mode::LogOnly
    );

    assert_eq!(
        resolve_mode_with_host(false, None, Some("1"), None),
        Mode::Visible
    );
    assert_eq!(
        resolve_mode_with_host(false, None, None, Some("1")),
        Mode::LogOnly
    );

    let log_env = environment_for(Mode::LogOnly);
    assert!(log_env.contains(&(ENABLED, "1")));
    assert!(log_env.contains(&(OPACITY, "0")));
    assert!(log_env.contains(&(LOG_ENABLED, "1")));
    assert!(log_env.contains(&(DISABLE_MENU_BAR, "1")));
}

#[test]
fn a_report_drops_every_line_the_frames_come_from() {
    let probe = include_str!("probe-60fps.log");
    assert!(probe.contains("metal-HUD:"));
    assert!(!without_frame_lines(probe).contains("metal-HUD:"));
    assert_eq!(
        without_frame_lines("a\n\nmetal-HUD:x\nb\r\nmetal-HUD: 1\n"),
        "a\n\nb\r\n"
    );
}
