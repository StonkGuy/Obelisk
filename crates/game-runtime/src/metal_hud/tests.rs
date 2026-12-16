use super::*;

fn line(process: &str, pid: u32, first: u64, intervals: &[f32]) -> String {
    let frames: Vec<String> = intervals.iter().map(|i| format!("{i:.2},0.02")).collect();
    format!(
        "2026-10-14 09:04:41.290 {process}[{pid}:38256263] metal-HUD: {first},3.08,277.88,{}\n",
        frames.join(",")
    )
}

fn parsed(log: &str) -> Frames {
    parse(log.as_bytes()).unwrap()
}

#[test]
fn a_real_capture_reads_as_60_fps() {
    // Six seconds of a Metal test app presenting at 60 fps on a 120 Hz screen.
    let frames = parsed(include_str!("probe-60fps.log"));
    assert_eq!(frames.count, 363);
    assert_eq!(frames.median_us, Some(16_670));
    assert_eq!(frames.median_fps(), Some(60.0));
    assert_eq!(frames.low_1pct_fps(), Some(40.0));
    assert_eq!(frames.hitches, 0);
}

#[test]
fn the_process_with_the_most_frames_is_the_game() {
    let log = [
        line("Launcher.exe", 11, 1, &[16.67; 30]),
        "wine: some diagnostic\n".to_owned(),
        line("Game.exe", 12, 1, &[8.33; 120]),
        line("Game.exe", 12, 121, &[8.33; 120]),
    ]
    .concat();
    let frames = parsed(&log);
    assert_eq!(frames.count, 240);
    assert_eq!(frames.median_fps(), Some(120.0));
}

#[test]
fn the_slowest_percent_and_hitches_come_from_the_long_intervals() {
    let mut intervals = vec![10.0; 98];
    intervals.extend([50.0, 250.0]);
    let frames = parsed(&line("Game", 7, 1, &intervals));
    assert_eq!(frames.median_fps(), Some(100.0));
    assert_eq!(frames.low_1pct_fps(), Some(20.0));
    assert_eq!(frames.hitches, 1);
}

#[test]
fn an_uncapped_menu_reports_at_most_1000_fps() {
    let frames = parsed(&line("Game", 7, 1, &[0.25; 10]));
    assert_eq!(frames.median_fps(), Some(MAX_FPS));
    assert_eq!(frames.low_1pct_fps(), Some(MAX_FPS));
}

#[test]
fn a_log_without_hud_lines_reports_no_frames() {
    assert_eq!(Frames::default().median_fps(), None);
    assert_eq!(
        parsed("wine: starting\nerr:module:import_dll\n"),
        Frames::default()
    );
    assert_eq!(parsed(""), Frames::default());
    assert_eq!(read(Path::new("/nonexistent/game.log")), Frames::default());
}

#[test]
fn malformed_values_and_invalid_utf8_are_skipped() {
    let mut log = line("Game", 7, 1, &[16.67; 4]).into_bytes();
    log.extend(b"\xff\xfe Game[7:1] metal-HUD: 5,1,1,abc,0.02,-3,0.02,16.67\n");
    let frames = parse(log.as_slice()).unwrap();
    assert_eq!(frames.count, 5);
}

#[test]
fn a_line_without_a_process_counts_as_process_zero() {
    assert_eq!(pid(b"metal"), 0);
    assert_eq!(pid(b"2026-10-14 09:04:41.290 Game[38516:38256263] "), 38516);
    assert_eq!(pid(b"Df probe[38314:2479811] (libMTLHud.dylib) "), 38314);
}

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
    assert!(parsed(probe).count > 0);
    assert_eq!(parsed(&without_frame_lines(probe)), Frames::default());
    assert_eq!(
        without_frame_lines("a\n\nmetal-HUD:x\nb\r\nmetal-HUD: 1\n"),
        "a\n\nb\r\n"
    );
}
