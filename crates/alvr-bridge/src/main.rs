//! ObeliskALVRBridge — native macOS ALVR v20.14.1 server bridge for Obelisk FX.
//!
//! Speaks standard ALVR v20.14.1 protocol (MIT `alvr_packets` / `alvr_sockets` / `alvr_session` /
//! `alvr_common`) so Apple Vision Pro users running the official App Store ALVR client (as well as
//! Quest / Pico / Vive ALVR clients) can play PCVR games like VRChat directly through Obelisk FX's
//! zero-copy DXMT Metal + VideoToolbox + CoreAudio + VRCFaceTracking OSC pipeline.

use alvr_common::{
    glam::{Quat, UVec2, Vec3},
    ALVR_NAME, Fov, Pose,
    HAND_LEFT_ID, HAND_RIGHT_ID, HAND_TRACKER_LEFT_ID, HAND_TRACKER_RIGHT_ID, HEAD_ID,
    LEFT_A_CLICK_ID, LEFT_A_TOUCH_ID, LEFT_B_CLICK_ID, LEFT_B_TOUCH_ID, LEFT_MENU_CLICK_ID,
    LEFT_SQUEEZE_CLICK_ID, LEFT_SQUEEZE_FORCE_ID, LEFT_SQUEEZE_VALUE_ID,
    LEFT_SYSTEM_CLICK_ID, LEFT_THUMBSTICK_CLICK_ID, LEFT_THUMBSTICK_TOUCH_ID,
    LEFT_THUMBSTICK_X_ID, LEFT_THUMBSTICK_Y_ID, LEFT_TRIGGER_CLICK_ID,
    LEFT_TRIGGER_TOUCH_ID, LEFT_TRIGGER_VALUE_ID, LEFT_X_CLICK_ID, LEFT_X_TOUCH_ID,
    LEFT_Y_CLICK_ID, LEFT_Y_TOUCH_ID,
    RIGHT_A_CLICK_ID, RIGHT_A_TOUCH_ID, RIGHT_B_CLICK_ID, RIGHT_B_TOUCH_ID,
    RIGHT_MENU_CLICK_ID, RIGHT_SQUEEZE_CLICK_ID, RIGHT_SQUEEZE_FORCE_ID,
    RIGHT_SQUEEZE_VALUE_ID, RIGHT_THUMBSTICK_CLICK_ID, RIGHT_THUMBSTICK_TOUCH_ID,
    RIGHT_THUMBSTICK_X_ID, RIGHT_THUMBSTICK_Y_ID, RIGHT_TRIGGER_CLICK_ID,
    RIGHT_TRIGGER_TOUCH_ID, RIGHT_TRIGGER_VALUE_ID, RIGHT_X_CLICK_ID, RIGHT_X_TOUCH_ID,
    RIGHT_Y_CLICK_ID, RIGHT_Y_TOUCH_ID,
};
use alvr_packets::{
    decode_video_streaming_capabilities, encode_stream_config, ButtonEntry, ButtonValue,
    ClientConnectionResult, ClientControlPacket, ClientStatistics, DecoderInitializationConfig, FaceData,
    NegotiatedStreamingConfig, ServerControlPacket, Tracking, VideoPacketHeader,
    ViewsConfig, AUDIO, STATISTICS, TRACKING, VIDEO,
};
use alvr_session::{CodecType, SessionConfig, SocketProtocol};
use alvr_sockets::{
    PeerType, ProtoControlSocket, StreamSender, StreamSocketBuilder, CONTROL_PORT,
    HANDSHAKE_PACKET_SIZE_BYTES, KEEPALIVE_INTERVAL, LOCAL_IP,
};
use serde_json::{json, Value};
use std::{
    collections::{HashMap, VecDeque},
    env,
    io::{BufReader, IoSlice, Read, Write},
    net::{IpAddr, SocketAddr, TcpStream, UdpSocket},
    sync::{
        atomic::{AtomicBool, AtomicU32, Ordering},
        Arc, Mutex,
    },
    thread,
    time::{Duration, Instant},
};

#[cfg(target_os = "macos")]
fn set_rt_qos() {
    extern "C" {
        fn pthread_set_qos_class_self_np(qos_class: u32, relative_priority: i32) -> i32;
    }
    // QOS_CLASS_USER_INTERACTIVE = 0x21 (sys/qos.h)
    unsafe {
        let _ = pthread_set_qos_class_self_np(0x21, 0);
    }
}

#[cfg(not(target_os = "macos"))]
fn set_rt_qos() {}

const TAG_VIDEO_IN: u8 = 0x01;
const TAG_AUDIO_IN: u8 = 0x02;
const TAG_CTRL_IN: u8 = 0x03;

const TAG_QUEST_MSG_OUT: u8 = 0x10;
const TAG_STATUS_OUT: u8 = 0x11;

const HANDSHAKE_TIMEOUT: Duration = Duration::from_secs(3);
const STREAM_RECV_TIMEOUT: Duration = Duration::from_millis(250);

#[derive(Clone, Debug)]
struct BridgeConfig {
    ipc_port: u16,
    eye_w: u32,
    eye_h: u32,
    fps: u32,
    mbps: u32,
    codec: CodecType,
    use_tcp_stream: bool,
    auto_trust: bool,
    manual_ip: Option<IpAddr>,
}

impl Default for BridgeConfig {
    fn default() -> Self {
        Self {
            ipc_port: 9110,
            eye_w: 1832,
            eye_h: 1920,
            fps: 90,
            mbps: 150,
            codec: CodecType::Hevc,
            use_tcp_stream: false,
            auto_trust: true,
            manual_ip: None,
        }
    }
}

#[derive(Default, Clone)]
struct HandButtons {
    trigger: f32,
    squeeze: f32,
    stick_x: f32,
    stick_y: f32,
    stick_click: bool,
    btn_a: bool, // X on left, A on right
    btn_b: bool, // Y on left, B on right
    trig_touch: bool,
    stick_touch: bool,
    a_touch: bool,
    b_touch: bool,
    menu: bool,
}

#[derive(Clone)]
struct SharedInput {
    views: ViewsConfig,
    buttons: [HandButtons; 2],
    battery_pct: Option<f32>,
}

impl Default for SharedInput {
    fn default() -> Self {
        let default_fov = Fov {
            left: -0.82,
            right: 0.82,
            up: 0.82,
            down: -0.82,
        };
        Self {
            views: ViewsConfig {
                ipd_m: 0.063,
                fov: [default_fov, default_fov],
            },
            buttons: [HandButtons::default(), HandButtons::default()],
            battery_pct: None,
        }
    }
}

struct IpcWriter {
    stream: Mutex<TcpStream>,
}

impl IpcWriter {
    fn new(stream: TcpStream) -> Self {
        Self {
            stream: Mutex::new(stream),
        }
    }

    fn send(&self, tag: u8, payload: &[u8]) -> bool {
        let total = 1usize + payload.len();
        let lb = (total as u32).to_be_bytes();
        let hdr5 = [lb[0], lb[1], lb[2], lb[3], tag];
        let mut s = match self.stream.lock() {
            Ok(g) => g,
            Err(_) => return false,
        };
        let mut hdr_off = 0usize;
        let mut pay_off = 0usize;
        while hdr_off < hdr5.len() || pay_off < payload.len() {
            let written = if hdr_off < hdr5.len() {
                if pay_off < payload.len() {
                    let bufs = [
                        IoSlice::new(&hdr5[hdr_off..]),
                        IoSlice::new(&payload[pay_off..]),
                    ];
                    s.write_vectored(&bufs)
                } else {
                    s.write(&hdr5[hdr_off..])
                }
            } else {
                s.write(&payload[pay_off..])
            };
            match written {
                Ok(0) => return false,
                Ok(n) => {
                    let hdr_rem = hdr5.len() - hdr_off;
                    if n <= hdr_rem {
                        hdr_off += n;
                    } else {
                        hdr_off = hdr5.len();
                        pay_off += n - hdr_rem;
                    }
                }
                Err(e) if e.kind() == std::io::ErrorKind::Interrupted => continue,
                Err(_) => return false,
            }
        }
        true
    }

    fn send_status(&self, val: &Value) {
        if let Ok(bytes) = serde_json::to_vec(val) {
            let _ = self.send(TAG_STATUS_OUT, &bytes);
        }
    }

    fn send_quest_msg(&self, payload: &[u8]) {
        let _ = self.send(TAG_QUEST_MSG_OUT, payload);
    }
}

struct ActiveStream {
    codec: CodecType,
    control_sender: Mutex<alvr_sockets::ControlSocketSender<ServerControlPacket>>,
    video_sender: Mutex<StreamSender<VideoPacketHeader>>,
    audio_sender: Mutex<StreamSender<()>>,
    decoder_config_sent: AtomicBool,
    pose_ts_ring: Mutex<VecDeque<(u32, Duration)>>,
    last_ts: Mutex<Duration>,
    alive: Arc<AtomicBool>,
}

impl ActiveStream {
    fn record_pose_ts(&self, pose_id: u32, ts: Duration) {
        if let Ok(mut q) = self.pose_ts_ring.lock() {
            q.push_back((pose_id, ts));
            while q.len() > 64 {
                q.pop_front();
            }
        }
        if let Ok(mut lt) = self.last_ts.lock() {
            *lt = ts;
        }
    }

    fn lookup_ts(&self, pose_id: u32) -> Duration {
        if let Ok(q) = self.pose_ts_ring.lock() {
            for &(id, ts) in q.iter().rev() {
                if id == pose_id {
                    return ts;
                }
            }
        }
        self.last_ts
            .lock()
            .map(|g| *g)
            .unwrap_or_else(|_| Duration::from_nanos(1))
    }

    fn send_video(&self, pose_id: u32, is_idr: bool, annex_b: &[u8]) {
        if !self.alive.load(Ordering::Relaxed) || annex_b.is_empty() {
            return;
        }
        let is_hevc = matches!(self.codec, CodecType::Hevc);
        if !self.decoder_config_sent.load(Ordering::Acquire) {
            if !is_idr {
                return;
            }
            let cfg_buf = extract_parameter_sets(annex_b, is_hevc);
            if !cfg_buf.is_empty() {
                if let Ok(mut cs) = self.control_sender.lock() {
                    let pkt = ServerControlPacket::DecoderConfig(DecoderInitializationConfig {
                        codec: self.codec,
                        config_buffer: cfg_buf,
                    });
                    if let Err(e) = cs.send(&pkt) {
                        eprintln!("[alvr-bridge] DecoderConfig send failed: {e:?}");
                        self.alive.store(false, Ordering::Relaxed);
                        return;
                    }
                    self.decoder_config_sent.store(true, Ordering::Release);
                    eprintln!(
                        "[alvr-bridge] Sent DecoderConfig ({:?}, first IDR {} bytes)",
                        self.codec,
                        annex_b.len()
                    );
                }
            }
        }

        let ts = self.lookup_ts(pose_id);
        let hdr = VideoPacketHeader {
            timestamp: ts,
            is_idr,
        };
        if let Ok(mut vs) = self.video_sender.lock() {
            match vs.get_buffer(&hdr) {
                Ok(mut buf) => {
                    buf.get_range_mut(0, annex_b.len()).copy_from_slice(annex_b);
                    if let Err(e) = vs.send(buf) {
                        eprintln!("[alvr-bridge] video send error: {e:?}");
                    }
                }
                Err(e) => {
                    eprintln!("[alvr-bridge] video get_buffer error: {e:?}");
                }
            }
        }
    }

    fn send_audio(&self, pcm_bytes: &[u8]) {
        if !self.alive.load(Ordering::Relaxed) || pcm_bytes.is_empty() {
            return;
        }
        if let Ok(mut asend) = self.audio_sender.lock() {
            if let Ok(mut buf) = asend.get_buffer(&()) {
                buf.get_range_mut(0, pcm_bytes.len())
                    .copy_from_slice(pcm_bytes);
                let _ = asend.send(buf);
            }
        }
    }
}

struct BridgeState {
    cfg: Mutex<BridgeConfig>,
    pending_connect: Mutex<VecDeque<(IpAddr, String)>>,
    active: Mutex<Option<Arc<ActiveStream>>>,
    shutdown: AtomicBool,
    pose_seq: AtomicU32,
}

/// Extract Annex-B parameter-set NALUs (HEVC: VPS=32, SPS=33, PPS=34; H.264: SPS=7, PPS=8)
/// preserving 4-byte `00 00 00 01` start codes for ALVR `DecoderInitializationConfig`.
pub fn extract_parameter_sets(annex_b: &[u8], is_hevc: bool) -> Vec<u8> {
    let mut starts = Vec::new();
    let mut i = 0usize;
    while i + 3 < annex_b.len() {
        if annex_b[i] == 0 && annex_b[i + 1] == 0 {
            if annex_b[i + 2] == 1 {
                starts.push((i, i + 3));
                i += 3;
                continue;
            } else if i + 3 < annex_b.len() && annex_b[i + 2] == 0 && annex_b[i + 3] == 1 {
                starts.push((i, i + 4));
                i += 4;
                continue;
            }
        }
        i += 1;
    }

    let mut out = Vec::new();
    for idx in 0..starts.len() {
        let (_, body_start) = starts[idx];
        let body_end = if idx + 1 < starts.len() {
            starts[idx + 1].0
        } else {
            annex_b.len()
        };
        if body_start >= body_end {
            continue;
        }
        let b0 = annex_b[body_start];
        let keep = if is_hevc {
            let nalu_type = (b0 >> 1) & 0x3F;
            matches!(nalu_type, 32 | 33 | 34)
        } else {
            let nalu_type = b0 & 0x1F;
            matches!(nalu_type, 7 | 8)
        };
        if keep {
            out.extend_from_slice(&[0, 0, 0, 1]);
            out.extend_from_slice(&annex_b[body_start..body_end]);
        }
    }
    out
}

fn align32(v: u32) -> u32 {
    let a = (v / 32) * 32;
    a.max(256)
}

fn quat_to_mat(q: Quat) -> [f32; 9] {
    let q = q.normalize();
    let (x, y, z, w) = (q.x, q.y, q.z, q.w);
    [
        1.0 - 2.0 * (y * y + z * z),
        2.0 * (x * y + z * w),
        2.0 * (x * z - y * w),
        2.0 * (x * y - z * w),
        1.0 - 2.0 * (x * x + z * z),
        2.0 * (y * z + x * w),
        2.0 * (x * z + y * w),
        2.0 * (y * z - x * w),
        1.0 - 2.0 * (x * x + y * y),
    ]
}

fn view_matrix(pose: &Pose) -> [f32; 16] {
    let r = quat_to_mat(pose.orientation);
    let mut out = [0.0f32; 16];
    out[0] = r[0];
    out[4] = r[1];
    out[8] = r[2];
    out[1] = r[3];
    out[5] = r[4];
    out[9] = r[5];
    out[2] = r[6];
    out[6] = r[7];
    out[10] = r[8];
    let t = pose.position;
    out[12] = -(out[0] * t.x + out[4] * t.y + out[8] * t.z);
    out[13] = -(out[1] * t.x + out[5] * t.y + out[9] * t.z);
    out[14] = -(out[2] * t.x + out[6] * t.y + out[10] * t.z);
    out[15] = 1.0;
    out
}

fn proj_matrix(fov: &Fov) -> [f32; 16] {
    let l = fov.left.tan();
    let r = fov.right.tan();
    let d = fov.down.tan();
    let u = fov.up.tan();
    let n = 0.05f32;
    let f = 100.0f32;
    let mut out = [0.0f32; 16];
    out[0] = 2.0 / (r - l);
    out[5] = 2.0 / (u - d);
    out[8] = (r + l) / (r - l);
    out[9] = (u + d) / (u - d);
    out[10] = -(f + n) / (f - n);
    out[11] = -1.0;
    out[14] = -2.0 * f * n / (f - n);
    out
}

fn sanitize(v: f32) -> f32 {
    if v.is_finite() {
        v
    } else {
        0.0
    }
}

fn push_u32(s: &mut String, mut v: u32) {
    let mut buf = [0u8; 10];
    let mut i = buf.len();
    loop {
        i -= 1;
        buf[i] = b'0' + (v % 10) as u8;
        v /= 10;
        if v == 0 {
            break;
        }
    }
    if let Ok(txt) = std::str::from_utf8(&buf[i..]) {
        s.push_str(txt);
    }
}

fn push_num(s: &mut String, v: f32) {
    if !v.is_finite() || v == 0.0 {
        s.push('0');
        return;
    }
    if v == 1.0 {
        s.push('1');
        return;
    }
    if v == -1.0 {
        s.push_str("-1");
        return;
    }
    let vd = v as f64;
    if vd.abs() >= 1e9 {
        use std::fmt::Write;
        let _ = write!(s, "{:.5}", vd);
        return;
    }
    let scaled = (vd * 100_000.0).round() as i64;
    if scaled == 0 {
        s.push('0');
        return;
    }
    let neg = scaled < 0;
    let u = if neg { (-scaled) as u64 } else { scaled as u64 };
    let mut ipart = u / 100_000;
    let mut fpart = (u % 100_000) as u32;
    let mut buf = [0u8; 32];
    let mut i = buf.len();
    if fpart != 0 {
        for _ in 0..5 {
            i -= 1;
            buf[i] = b'0' + (fpart % 10) as u8;
            fpart /= 10;
        }
        i -= 1;
        buf[i] = b'.';
    }
    loop {
        i -= 1;
        buf[i] = b'0' + (ipart % 10) as u8;
        ipart /= 10;
        if ipart == 0 {
            break;
        }
    }
    if neg {
        i -= 1;
        buf[i] = b'-';
    }
    if let Ok(txt) = std::str::from_utf8(&buf[i..]) {
        s.push_str(txt);
    }
}

#[derive(Default)]
struct PoseJsonCache {
    valid: bool,
    fov_key: [f32; 8],
    proj_prefix: [String; 2],
    fov_tans: [String; 2],
    tup: String,
}

impl PoseJsonCache {
    fn ensure(&mut self, fov: &[Fov; 2]) {
        let key = [
            fov[0].left,
            fov[0].right,
            fov[0].down,
            fov[0].up,
            fov[1].left,
            fov[1].right,
            fov[1].down,
            fov[1].up,
        ];
        if self.valid && self.fov_key == key {
            return;
        }
        self.fov_key = key;
        self.valid = true;
        for e in 0..2 {
            let p = proj_matrix(&fov[e]);
            let ps = &mut self.proj_prefix[e];
            ps.clear();
            ps.reserve(192);
            ps.push_str("{\"P\":[");
            for i in 0..16 {
                if i > 0 {
                    ps.push(',');
                }
                push_num(ps, p[i]);
            }
            ps.push_str("],\"V\":[");

            let ts = &mut self.fov_tans[e];
            ts.clear();
            ts.reserve(64);
            for val in [
                fov[e].left.tan(),
                fov[e].right.tan(),
                fov[e].down.tan(),
                fov[e].up.tan(),
            ] {
                ts.push(',');
                push_num(ts, val);
            }
        }
    }
}

fn apply_button_entries(buttons: &mut [HandButtons; 2], entries: &[ButtonEntry]) {
    for e in entries {
        let id = e.path_id;
        let b = match e.value {
            ButtonValue::Binary(v) => v,
            ButtonValue::Scalar(v) => v > 0.5,
        };
        let f = match e.value {
            ButtonValue::Scalar(v) => v.clamp(-1.0, 1.0),
            ButtonValue::Binary(v) => {
                if v {
                    1.0
                } else {
                    0.0
                }
            }
        };

        // Left hand
        if id == *LEFT_TRIGGER_VALUE_ID {
            buttons[0].trigger = f.clamp(0.0, 1.0);
        } else if id == *LEFT_TRIGGER_CLICK_ID {
            if b {
                buttons[0].trigger = buttons[0].trigger.max(1.0);
            } else if buttons[0].trigger >= 0.99 {
                buttons[0].trigger = 0.0;
            }
        } else if id == *LEFT_TRIGGER_TOUCH_ID {
            buttons[0].trig_touch = b;
        } else if id == *LEFT_SQUEEZE_VALUE_ID || id == *LEFT_SQUEEZE_FORCE_ID {
            buttons[0].squeeze = f.clamp(0.0, 1.0);
        } else if id == *LEFT_SQUEEZE_CLICK_ID {
            buttons[0].squeeze = if b { 1.0 } else { 0.0 };
        } else if id == *LEFT_THUMBSTICK_X_ID {
            buttons[0].stick_x = f;
        } else if id == *LEFT_THUMBSTICK_Y_ID {
            buttons[0].stick_y = f;
        } else if id == *LEFT_THUMBSTICK_CLICK_ID {
            buttons[0].stick_click = b;
        } else if id == *LEFT_THUMBSTICK_TOUCH_ID {
            buttons[0].stick_touch = b;
        } else if id == *LEFT_X_CLICK_ID || id == *LEFT_A_CLICK_ID {
            buttons[0].btn_a = b;
        } else if id == *LEFT_X_TOUCH_ID || id == *LEFT_A_TOUCH_ID {
            buttons[0].a_touch = b;
        } else if id == *LEFT_Y_CLICK_ID || id == *LEFT_B_CLICK_ID {
            buttons[0].btn_b = b;
        } else if id == *LEFT_Y_TOUCH_ID || id == *LEFT_B_TOUCH_ID {
            buttons[0].b_touch = b;
        } else if id == *LEFT_MENU_CLICK_ID || id == *LEFT_SYSTEM_CLICK_ID {
            buttons[0].menu = b;
        }
        // Right hand
        else if id == *RIGHT_TRIGGER_VALUE_ID {
            buttons[1].trigger = f.clamp(0.0, 1.0);
        } else if id == *RIGHT_TRIGGER_CLICK_ID {
            if b {
                buttons[1].trigger = buttons[1].trigger.max(1.0);
            } else if buttons[1].trigger >= 0.99 {
                buttons[1].trigger = 0.0;
            }
        } else if id == *RIGHT_TRIGGER_TOUCH_ID {
            buttons[1].trig_touch = b;
        } else if id == *RIGHT_SQUEEZE_VALUE_ID || id == *RIGHT_SQUEEZE_FORCE_ID {
            buttons[1].squeeze = f.clamp(0.0, 1.0);
        } else if id == *RIGHT_SQUEEZE_CLICK_ID {
            buttons[1].squeeze = if b { 1.0 } else { 0.0 };
        } else if id == *RIGHT_THUMBSTICK_X_ID {
            buttons[1].stick_x = f;
        } else if id == *RIGHT_THUMBSTICK_Y_ID {
            buttons[1].stick_y = f;
        } else if id == *RIGHT_THUMBSTICK_CLICK_ID {
            buttons[1].stick_click = b;
        } else if id == *RIGHT_THUMBSTICK_TOUCH_ID {
            buttons[1].stick_touch = b;
        } else if id == *RIGHT_A_CLICK_ID || id == *RIGHT_X_CLICK_ID {
            buttons[1].btn_a = b;
        } else if id == *RIGHT_A_TOUCH_ID || id == *RIGHT_X_TOUCH_ID {
            buttons[1].a_touch = b;
        } else if id == *RIGHT_B_CLICK_ID || id == *RIGHT_Y_CLICK_ID {
            buttons[1].btn_b = b;
        } else if id == *RIGHT_B_TOUCH_ID || id == *RIGHT_Y_TOUCH_ID {
            buttons[1].b_touch = b;
        } else if id == *RIGHT_MENU_CLICK_ID {
            buttons[1].menu = b;
        }
    }
}

/// Converts an ALVR `Tracking` packet + latest `ViewsConfig` + `HandButtons` into the exact
/// `{"type":"pose",...}` JSON line consumed by `ObeliskVRRenderer` and `questvrbridge_openxr.dll`.
/// Writes into `out` in-place and returns the head orientation quaternion.
fn build_pose_json(
    pose_id: u32,
    tracking: &Tracking,
    input: &SharedInput,
    cache: &mut PoseJsonCache,
    out: &mut String,
) -> Quat {
    let mut head_pose = Pose {
        orientation: Quat::IDENTITY,
        position: Vec3::new(0.0, 1.5, 0.0),
    };
    let mut hand_pose: [Option<Pose>; 2] = [None, None];

    for (dev_id, motion) in &tracking.device_motions {
        if *dev_id == *HEAD_ID {
            head_pose = motion.pose;
        } else if *dev_id == *HAND_LEFT_ID || (*dev_id == *HAND_TRACKER_LEFT_ID && hand_pose[0].is_none()) {
            hand_pose[0] = Some(motion.pose);
        } else if *dev_id == *HAND_RIGHT_ID || (*dev_id == *HAND_TRACKER_RIGHT_ID && hand_pose[1].is_none()) {
            hand_pose[1] = Some(motion.pose);
        }
    }

    // Fallback to wrist joint if Vision Pro sends pure hand skeletons without a separate hand motion
    for h in 0..2 {
        if hand_pose[h].is_none() {
            if let Some(skel) = &tracking.hand_skeletons[h] {
                hand_pose[h] = Some(skel[1]); // OpenXR joint 1 = WRIST
            }
        }
    }

    cache.ensure(&input.views.fov);

    let half_ipd = (input.views.ipd_m * 0.5).clamp(0.025, 0.042);
    let eye_poses = [
        Pose {
            orientation: head_pose.orientation,
            position: head_pose.position + head_pose.orientation * Vec3::new(-half_ipd, 0.0, 0.0),
        },
        Pose {
            orientation: head_pose.orientation,
            position: head_pose.position + head_pose.orientation * Vec3::new(half_ipd, 0.0, 0.0),
        },
    ];

    out.clear();
    out.reserve(4096);
    out.push_str("{\"type\":\"pose\",\"id\":");
    push_u32(out, pose_id);
    out.push_str(",\"views\":[");

    for e in 0..2 {
        if e == 1 {
            out.push(',');
        }
        let v = view_matrix(&eye_poses[e]);
        out.push_str(&cache.proj_prefix[e]);
        for i in 0..16 {
            if i > 0 {
                out.push(',');
            }
            push_num(out, v[i]);
        }
        out.push_str("]}");
    }

    out.push_str("],\"xr\":[1");

    for e in 0..2 {
        let ep = &eye_poses[e];
        let q = ep.orientation.normalize();
        for val in [
            ep.position.x,
            ep.position.y,
            ep.position.z,
            q.x,
            q.y,
            q.z,
            q.w,
        ] {
            out.push(',');
            push_num(out, val);
        }
        out.push_str(&cache.fov_tans[e]);
    }

    for h in 0..2 {
        if let Some(hp) = hand_pose[h] {
            let q = hp.orientation.normalize();
            let b = &input.buttons[h];
            out.push_str(",1");
            // Grip pose + Aim pose (format 7-tuple once, append twice)
            cache.tup.clear();
            for val in [
                hp.position.x,
                hp.position.y,
                hp.position.z,
                q.x,
                q.y,
                q.z,
                q.w,
            ] {
                cache.tup.push(',');
                push_num(&mut cache.tup, val);
            }
            out.push_str(&cache.tup);
            out.push_str(&cache.tup);
            for val in [b.trigger, b.squeeze, b.stick_x, b.stick_y] {
                out.push(',');
                push_num(out, val);
            }
            for on in [
                b.stick_click,
                b.btn_a,
                b.btn_b,
                b.trig_touch,
                b.stick_touch,
                b.a_touch,
                b.b_touch,
                h == 0 && b.menu,
            ] {
                out.push_str(if on { ",1" } else { ",0" });
            }
        } else {
            out.push_str(",0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0");
        }
    }
    out.push(']');

    // Forward full 26-joint OpenXR hand skeletons when provided by Vision Pro / ALVR
    for h in 0..2 {
        if let Some(skel) = &tracking.hand_skeletons[h] {
            out.push_str(if h == 0 { ",\"hj0\":[" } else { ",\"hj1\":[" });
            for (j, jp) in skel.iter().enumerate() {
                if j > 0 {
                    out.push(',');
                }
                let q = jp.orientation.normalize();
                let vals = [jp.position.x, jp.position.y, jp.position.z, q.x, q.y, q.z, q.w];
                for (k, &v) in vals.iter().enumerate() {
                    if k > 0 {
                        out.push(',');
                    }
                    push_num(out, v);
                }
            }
            out.push(']');
        }
    }

    out.push('}');
    head_pose.orientation
}

/// Converts ALVR `FaceData` (world-space eye gaze + Meta/FB 63–70 weight expressions) into
/// `ObeliskVRRenderer`'s `0x0C` binary packet format (head-local VIEW-space eye quaternions) for `VRCFaceTrackingOSC`.
pub fn build_face_packet(face: &FaceData, head_orient: Quat, out: &mut Vec<u8>) -> bool {
    let has_left = face.eye_gazes[0].is_some();
    let has_right = face.eye_gazes[1].is_some();
    let has_eyes = has_left || has_right;
    let weights = face.fb_face_expression.as_deref().unwrap_or(&[]);
    let has_face = !weights.is_empty();
    if !has_eyes && !has_face {
        return false;
    }

    let mut flags: u8 = 0;
    if has_left {
        flags |= 0x01;
    }
    if has_right {
        flags |= 0x02;
    }
    if has_face {
        flags |= 0x04;
    }
    let w_count = weights.len().min(u16::MAX as usize) as u16;
    let need = 1 + 43 + (w_count as usize) * 4;
    out.clear();
    out.reserve(need);
    out.push(0x0C);
    out.push(flags);
    out.extend_from_slice(&w_count.to_le_bytes());

    let inv_head = head_orient.normalize().inverse();
    let lq = face.eye_gazes[0]
        .or(face.eye_gazes[1])
        .map(|p| (inv_head * p.orientation.normalize()).normalize())
        .unwrap_or(Quat::IDENTITY);
    let rq = face.eye_gazes[1]
        .or(face.eye_gazes[0])
        .map(|p| (inv_head * p.orientation.normalize()).normalize())
        .unwrap_or(Quat::IDENTITY);

    for v in [lq.x, lq.y, lq.z, lq.w, rq.x, rq.y, rq.z, rq.w] {
        out.extend_from_slice(&sanitize(v).to_le_bytes());
    }
    let l_conf: f32 = if has_left { 1.0 } else { 0.0 };
    let r_conf: f32 = if has_right { 1.0 } else { 0.0 };
    out.extend_from_slice(&l_conf.to_le_bytes());
    out.extend_from_slice(&r_conf.to_le_bytes());

    for &w in weights.iter().take(w_count as usize) {
        out.extend_from_slice(&sanitize(w).to_le_bytes());
    }
    true
}

fn build_session_config(cfg: &BridgeConfig, view_res: UVec2, fps: f32) -> SessionConfig {
    let mut session = SessionConfig::default();
    let codec_str = match cfg.codec {
        CodecType::H264 => "H264",
        CodecType::AV1 => "AV1",
        CodecType::Hevc => "Hevc",
    };
    let proto_str = if cfg.use_tcp_stream { "Tcp" } else { "Udp" };
    let patch = json!({
        "session_settings": {
            "video": {
                "preferred_codec": { "variant": codec_str },
                "preferred_fps": fps,
                "transcoding_view_resolution": {
                    "variant": "Absolute",
                    "Absolute": { "width": view_res.x, "height": { "set": true, "content": view_res.y } }
                },
                "emulated_headset_view_resolution": {
                    "variant": "Absolute",
                    "Absolute": { "width": view_res.x, "height": { "set": true, "content": view_res.y } }
                },
                "foveated_encoding": { "enabled": false },
                "encoder_config": {
                    "use_10bit": false,
                    "use_full_range": true
                }
            },
            "audio": {
                "microphone": { "enabled": true }
            },
            "connection": {
                "stream_protocol": { "variant": proto_str }
            }
        }
    });
    let _ = session.merge_from_json(&patch);
    session
}

/// Converts incoming ALVR mono 16-bit PCM at `src_rate` Hz to 48 kHz mono 16-bit PCM
/// expected by ObeliskVRRenderer (`0x0B` packet -> `MicOut` -> `VRmin Mic`).
fn append_mono_i16_48k(pcm: &[u8], src_rate: u32, out: &mut Vec<u8>) {
    let sample_count = pcm.len() / 2;
    if sample_count == 0 {
        return;
    }
    if src_rate == 0 || src_rate == 48_000 {
        out.extend_from_slice(&pcm[..sample_count * 2]);
        return;
    }
    let out_samples = ((sample_count as u64) * 48_000 / (src_rate as u64)).max(1) as usize;
    let ratio = (src_rate as f64) / 48_000.0;
    for i in 0..out_samples {
        let pos = (i as f64) * ratio;
        let idx = (pos as usize).min(sample_count - 1);
        let next = (idx + 1).min(sample_count - 1);
        let frac = pos - (idx as f64);
        let s0 = i16::from_le_bytes([pcm[idx * 2], pcm[idx * 2 + 1]]) as f64;
        let s1 = i16::from_le_bytes([pcm[next * 2], pcm[next * 2 + 1]]) as f64;
        let v = (s0 + (s1 - s0) * frac).round().clamp(i16::MIN as f64, i16::MAX as f64) as i16;
        out.extend_from_slice(&v.to_le_bytes());
    }
}

struct UdpDiscoverySocket {
    sock: UdpSocket,
    buf: [u8; HANDSHAKE_PACKET_SIZE_BYTES],
}

impl UdpDiscoverySocket {
    fn new() -> Option<Self> {
        let sock = UdpSocket::bind((LOCAL_IP, CONTROL_PORT)).ok()?;
        sock.set_nonblocking(true).ok()?;
        Some(Self {
            sock,
            buf: [0u8; HANDSHAKE_PACKET_SIZE_BYTES],
        })
    }

    fn recv_all(&mut self) -> Vec<(String, IpAddr)> {
        let mut out = Vec::new();
        while let Ok((size, addr)) = self.sock.recv_from(&mut self.buf) {
            if size == HANDSHAKE_PACKET_SIZE_BYTES
                && &self.buf[..ALVR_NAME.len()] == ALVR_NAME.as_bytes()
                && self.buf[ALVR_NAME.len()..16].iter().all(|b| *b == 0)
            {
                let mut proto_b = [0u8; 8];
                proto_b.copy_from_slice(&self.buf[16..24]);
                let proto = u64::from_le_bytes(proto_b);
                if proto == alvr_common::protocol_id_u64() {
                    if let Ok(raw) = std::str::from_utf8(&self.buf[24..56]) {
                        let host = raw.trim_end_matches('\0').to_owned();
                        if !host.is_empty() {
                            out.push((host, addr.ip()));
                        }
                    }
                }
            }
        }
        out
    }
}

fn run_client_session(
    state: Arc<BridgeState>,
    ipc: Arc<IpcWriter>,
    client_ip: IpAddr,
    hostname: String,
) {
    let mut cfg = state.cfg.lock().unwrap().clone();
    eprintln!("[alvr-bridge] Connecting to ALVR client {hostname} ({client_ip})...");

    let (mut proto_socket, peer_ip) = match ProtoControlSocket::connect_to(
        HANDSHAKE_TIMEOUT,
        PeerType::AnyClient(vec![client_ip]),
    ) {
        Ok(r) => r,
        Err(e) => {
            eprintln!("[alvr-bridge] Control connect to {client_ip} failed: {e}");
            return;
        }
    };

    let conn_result: ClientConnectionResult = match proto_socket.recv(HANDSHAKE_TIMEOUT) {
        Ok(r) => r,
        Err(e) => {
            eprintln!("[alvr-bridge] Failed receiving ClientConnectionResult: {e}");
            return;
        }
    };

    let (display_name, caps) = match conn_result {
        ClientConnectionResult::ConnectionAccepted {
            client_protocol_id,
            display_name,
            streaming_capabilities,
            ..
        } => {
            let expected = alvr_common::protocol_id_u64();
            if client_protocol_id != expected {
                eprintln!(
                    "[alvr-bridge] Protocol mismatch for {display_name}: client={client_protocol_id}, server={expected}"
                );
                ipc.send_status(&json!({
                    "event": "error",
                    "hostname": hostname,
                    "ip": peer_ip.to_string(),
                    "message": format!("ALVR protocol mismatch (expected v20.14.x)")
                }));
                return;
            }
            let Some(legacy_caps) = streaming_capabilities else {
                eprintln!("[alvr-bridge] Client {display_name} sent no streaming capabilities");
                return;
            };
            match decode_video_streaming_capabilities(&legacy_caps) {
                Ok(c) => (display_name, c),
                Err(e) => {
                    eprintln!("[alvr-bridge] Failed decoding capabilities: {e:?}");
                    return;
                }
            }
        }
        ClientConnectionResult::ClientStandby => {
            return;
        }
    };

    let view_res = UVec2::new(align32(cfg.eye_w), align32(cfg.eye_h));
    let mut best_fps = cfg.fps as f32;
    if !caps.supported_refresh_rates.is_empty() {
        let mut min_diff = f32::MAX;
        for &r in &caps.supported_refresh_rates {
            let d = (r - cfg.fps as f32).abs();
            if d < min_diff {
                min_diff = d;
                best_fps = r;
            }
        }
    }

    // ADB forwards TCP only. Advertise the same protocol we open below.
    cfg.use_tcp_stream |= peer_ip.is_loopback();
    let session = build_session_config(&cfg, view_res, best_fps);
    let negotiated = NegotiatedStreamingConfig {
        view_resolution: view_res,
        refresh_rate_hint: best_fps,
        game_audio_sample_rate: 48_000,
        enable_foveated_encoding: false,
        use_multimodal_protocol: caps.multimodal_protocol,
        use_full_range: true,
        encoding_gamma: 1.0,
        enable_hdr: false,
        wired: peer_ip.is_loopback(),
    };

    let stream_cfg_pkt = match encode_stream_config(&session, &negotiated) {
        Ok(p) => p,
        Err(e) => {
            eprintln!("[alvr-bridge] encode_stream_config error: {e:?}");
            return;
        }
    };
    if let Err(e) = proto_socket.send(&stream_cfg_pkt) {
        eprintln!("[alvr-bridge] send StreamConfigPacket failed: {e:?}");
        return;
    }

    let (mut control_sender, mut control_receiver) = match proto_socket.split(STREAM_RECV_TIMEOUT) {
        Ok(pair) => pair,
        Err(e) => {
            eprintln!("[alvr-bridge] split control socket failed: {e:?}");
            return;
        }
    };

    if let Err(e) = control_sender.send(&ServerControlPacket::StartStream) {
        eprintln!("[alvr-bridge] send StartStream failed: {e:?}");
        return;
    }

    let shared_input = Arc::new(Mutex::new(SharedInput::default()));
    let ready_deadline = Instant::now() + Duration::from_secs(5);
    let mut got_ready = false;
    while Instant::now() < ready_deadline && !state.shutdown.load(Ordering::Relaxed) {
        match control_receiver.recv(STREAM_RECV_TIMEOUT) {
            Ok(ClientControlPacket::StreamReady) => {
                got_ready = true;
                break;
            }
            Ok(ClientControlPacket::ViewsConfig(vc)) => {
                if let Ok(mut inp) = shared_input.lock() {
                    inp.views = vc;
                }
            }
            Ok(_) => {}
            Err(alvr_common::ConnectionError::TryAgain(_)) => {}
            Err(e) => {
                eprintln!("[alvr-bridge] error waiting for StreamReady: {e}");
                return;
            }
        }
    }
    if !got_ready {
        eprintln!("[alvr-bridge] Timed out waiting for StreamReady from {display_name}");
        return;
    }

    let settings = session.to_settings();
    let stream_protocol = if cfg.use_tcp_stream {
        SocketProtocol::Tcp
    } else {
        SocketProtocol::Udp
    };

    let mut stream_socket = match StreamSocketBuilder::connect_to_client(
        HANDSHAKE_TIMEOUT,
        peer_ip,
        settings.connection.stream_port,
        stream_protocol,
        settings.connection.dscp,
        settings.connection.server_send_buffer_bytes,
        settings.connection.server_recv_buffer_bytes,
        settings.connection.packet_size as _,
    ) {
        Ok(s) => s,
        Err(e) => {
            eprintln!("[alvr-bridge] StreamSocket connect failed: {e}");
            return;
        }
    };

    let video_sender: StreamSender<VideoPacketHeader> = stream_socket.request_stream(VIDEO);
    let audio_sender: StreamSender<()> = stream_socket.request_stream(AUDIO);
    let mut tracking_receiver = stream_socket.subscribe_to_stream::<Tracking>(TRACKING, 16);
    let mut stats = stream_socket.subscribe_to_stream::<ClientStatistics>(STATISTICS, 16);
    let mut mic_receiver = stream_socket.subscribe_to_stream::<()>(AUDIO, 16);

    let alive = Arc::new(AtomicBool::new(true));
    let active = Arc::new(ActiveStream {
        codec: cfg.codec,
        control_sender: Mutex::new(control_sender),
        video_sender: Mutex::new(video_sender),
        audio_sender: Mutex::new(audio_sender),
        decoder_config_sent: AtomicBool::new(false),
        pose_ts_ring: Mutex::new(VecDeque::with_capacity(64)),
        last_ts: Mutex::new(Duration::from_nanos(1)),
        alive: Arc::clone(&alive),
    });

    {
        let mut slot = state.active.lock().unwrap();
        *slot = Some(Arc::clone(&active));
    }

    eprintln!(
        "[alvr-bridge] Streaming with {display_name} ({peer_ip}) · {}x{} @ {} Hz ({:?}, {})",
        view_res.x,
        view_res.y,
        best_fps,
        cfg.codec,
        if matches!(stream_protocol, SocketProtocol::Tcp) { "TCP" } else { "UDP" }
    );
    ipc.send_status(&json!({
        "event": "connected",
        "hostname": hostname,
        "displayName": display_name,
        "ip": peer_ip.to_string(),
        "eyeW": view_res.x,
        "eyeH": view_res.y,
        "fps": best_fps as u32,
        "codec": if matches!(cfg.codec, CodecType::Hevc) { "hevc" } else { "h264" },
    }));
    // Immediately request a fresh IDR from ObeliskVRRenderer so Vision Pro gets DecoderConfig + first frame right away
    ipc.send_quest_msg(b"{\"type\":\"key\"}");

    // recv() peeks without consuming unknown streams. Drain statistics so
    // the first reported frame cannot block tracking and microphone data.
    let stats_alive = Arc::clone(&alive);
    let statistics_thread = thread::spawn(move || {
        while stats_alive.load(Ordering::Relaxed) {
            match stats.recv(STREAM_RECV_TIMEOUT) {
                Ok(_) | Err(alvr_common::ConnectionError::TryAgain(_)) => {}
                Err(_) => break,
            }
        }
    });

    // Thread 1: Stream socket multiplexer (drives incoming UDP/TCP shards into subscribers)
    let sock_alive = Arc::clone(&alive);
    let sock_state = Arc::clone(&state);
    let stream_loop_thread = thread::spawn(move || {
        set_rt_qos();
        while sock_alive.load(Ordering::Relaxed) && !sock_state.shutdown.load(Ordering::Relaxed) {
            match stream_socket.recv() {
                Ok(()) => {}
                Err(alvr_common::ConnectionError::TryAgain(_)) => {}
                Err(e) => {
                    eprintln!("[alvr-bridge] stream_socket recv closed: {e}");
                    sock_alive.store(false, Ordering::Relaxed);
                    break;
                }
            }
        }
    });

    // Thread 2: Tracking + Hand Skeletons + Eye/Face Tracking -> ObeliskVRRenderer
    let trk_alive = Arc::clone(&alive);
    let trk_state = Arc::clone(&state);
    let trk_active = Arc::clone(&active);
    let trk_input = Arc::clone(&shared_input);
    let trk_ipc = Arc::clone(&ipc);
    let tracking_thread = thread::spawn(move || {
        set_rt_qos();
        let mut pose_buf = String::with_capacity(4096);
        let mut pose_cache = PoseJsonCache::default();
        let mut face_buf = Vec::with_capacity(512);
        while trk_alive.load(Ordering::Relaxed) && !trk_state.shutdown.load(Ordering::Relaxed) {
            match tracking_receiver.recv(STREAM_RECV_TIMEOUT) {
                Ok(pkt) => {
                    let tracking = match pkt.get_header() {
                        Ok(t) => t,
                        Err(_) => continue,
                    };
                    let pose_id = trk_state.pose_seq.fetch_add(1, Ordering::Relaxed).wrapping_add(1);
                    trk_active.record_pose_ts(pose_id, tracking.target_timestamp);
                    let inp_snap = trk_input.lock().unwrap().clone();
                    let head_orient = build_pose_json(
                        pose_id,
                        &tracking,
                        &inp_snap,
                        &mut pose_cache,
                        &mut pose_buf,
                    );
                    trk_ipc.send_quest_msg(pose_buf.as_bytes());

                    if build_face_packet(&tracking.face_data, head_orient, &mut face_buf) {
                        trk_ipc.send_quest_msg(&face_buf);
                    }
                }
                Err(alvr_common::ConnectionError::TryAgain(_)) => {}
                Err(_) => {
                    trk_alive.store(false, Ordering::Relaxed);
                    break;
                }
            }
        }
    });

    // Thread 3: Headset microphone PCM -> ObeliskVRRenderer (0x0B tag, 48 kHz mono i16)
    let mic_alive = Arc::clone(&alive);
    let mic_state = Arc::clone(&state);
    let mic_ipc = Arc::clone(&ipc);
    let mic_sample_rate = caps.microphone_sample_rate;
    let mic_thread = thread::spawn(move || {
        set_rt_qos();
        let mut buf = Vec::with_capacity(4096);
        while mic_alive.load(Ordering::Relaxed) && !mic_state.shutdown.load(Ordering::Relaxed) {
            match mic_receiver.recv(STREAM_RECV_TIMEOUT) {
                Ok(pkt) => {
                    if let Ok((_, pcm)) = pkt.get() {
                        if pcm.len() >= 2 {
                            buf.clear();
                            buf.push(0x0B);
                            append_mono_i16_48k(pcm, mic_sample_rate, &mut buf);
                            if buf.len() > 1 {
                                mic_ipc.send_quest_msg(&buf);
                            }
                        }
                    }
                }
                Err(alvr_common::ConnectionError::TryAgain(_)) => {}
                Err(_) => break,
            }
        }
    });

    // Thread 4: Keepalive sender (every 1s)
    let ka_alive = Arc::clone(&alive);
    let ka_state = Arc::clone(&state);
    let ka_active = Arc::clone(&active);
    let keepalive_thread = thread::spawn(move || {
        while ka_alive.load(Ordering::Relaxed) && !ka_state.shutdown.load(Ordering::Relaxed) {
            thread::sleep(KEEPALIVE_INTERVAL);
            if !ka_alive.load(Ordering::Relaxed) {
                break;
            }
            if let Ok(mut cs) = ka_active.control_sender.lock() {
                if cs.send(&ServerControlPacket::KeepAlive).is_err() {
                    ka_alive.store(false, Ordering::Relaxed);
                    break;
                }
            }
        }
    });

    // Control receive loop on current thread
    while alive.load(Ordering::Relaxed) && !state.shutdown.load(Ordering::Relaxed) {
        match control_receiver.recv(STREAM_RECV_TIMEOUT) {
            Ok(ClientControlPacket::ViewsConfig(vc)) => {
                if let Ok(mut inp) = shared_input.lock() {
                    inp.views = vc;
                }
            }
            Ok(ClientControlPacket::Buttons(entries)) => {
                if let Ok(mut inp) = shared_input.lock() {
                    apply_button_entries(&mut inp.buttons, &entries);
                }
            }
            Ok(ClientControlPacket::RequestIdr) => {
                active.decoder_config_sent.store(false, Ordering::Release);
                ipc.send_quest_msg(b"{\"type\":\"key\"}");
            }
            Ok(ClientControlPacket::Battery(bat)) => {
                if bat.device_id == *HEAD_ID {
                    if let Ok(mut inp) = shared_input.lock() {
                        inp.battery_pct = Some(bat.gauge_value);
                    }
                    ipc.send_status(&json!({
                        "event": "battery",
                        "hostname": hostname,
                        "pct": (bat.gauge_value * 100.0).round() as i32,
                        "plugged": bat.is_plugged
                    }));
                }
            }
            Ok(ClientControlPacket::KeepAlive) => {}
            Ok(_) => {}
            Err(alvr_common::ConnectionError::TryAgain(_)) => {}
            Err(e) => {
                eprintln!("[alvr-bridge] Control recv closed for {display_name}: {e}");
                alive.store(false, Ordering::Relaxed);
                break;
            }
        }
    }

    alive.store(false, Ordering::Relaxed);
    {
        let mut slot = state.active.lock().unwrap();
        *slot = None;
    }
    let _ = stream_loop_thread.join();
    let _ = statistics_thread.join();
    let _ = tracking_thread.join();
    let _ = mic_thread.join();
    let _ = keepalive_thread.join();

    eprintln!("[alvr-bridge] Disconnected from {display_name} ({peer_ip})");
    ipc.send_status(&json!({
        "event": "disconnected",
        "hostname": hostname,
        "displayName": display_name,
        "ip": peer_ip.to_string(),
    }));
}

fn read_exact_ipc<R: Read>(r: &mut R, buf: &mut [u8]) -> bool {
    r.read_exact(buf).is_ok()
}

fn parse_args() -> BridgeConfig {
    let mut cfg = BridgeConfig::default();
    let args: Vec<String> = env::args().collect();
    let mut i = 1;
    while i < args.len() {
        match args[i].as_str() {
            "--ipc-port" if i + 1 < args.len() => {
                if let Ok(v) = args[i + 1].parse() {
                    cfg.ipc_port = v;
                }
                i += 2;
            }
            "--eye-w" if i + 1 < args.len() => {
                if let Ok(v) = args[i + 1].parse() {
                    cfg.eye_w = v;
                }
                i += 2;
            }
            "--eye-h" if i + 1 < args.len() => {
                if let Ok(v) = args[i + 1].parse() {
                    cfg.eye_h = v;
                }
                i += 2;
            }
            "--fps" if i + 1 < args.len() => {
                if let Ok(v) = args[i + 1].parse() {
                    cfg.fps = v;
                }
                i += 2;
            }
            "--mbps" if i + 1 < args.len() => {
                if let Ok(v) = args[i + 1].parse() {
                    cfg.mbps = v;
                }
                i += 2;
            }
            "--codec" if i + 1 < args.len() => {
                cfg.codec = if args[i + 1].eq_ignore_ascii_case("h264") {
                    CodecType::H264
                } else {
                    CodecType::Hevc
                };
                i += 2;
            }
            "--tcp" => {
                cfg.use_tcp_stream = true;
                i += 1;
            }
            "--no-auto-trust" => {
                cfg.auto_trust = false;
                i += 1;
            }
            "--target-ip" if i + 1 < args.len() => {
                if let Ok(ip) = args[i + 1].parse::<IpAddr>() {
                    cfg.manual_ip = Some(ip);
                }
                i += 2;
            }
            _ => i += 1,
        }
    }
    cfg
}

fn main() {
    let cfg = parse_args();
    let ipc_addr = SocketAddr::from(([127, 0, 0, 1], cfg.ipc_port));
    eprintln!(
        "[alvr-bridge] Starting ObeliskALVRBridge (ALVR protocol v20.14.1, id={}) -> IPC {}",
        alvr_common::protocol_id_u64(),
        ipc_addr
    );

    // Connect to ObeliskVRRenderer's local ALVR IPC socket (retry briefly during startup)
    let mut ipc_stream_opt = None;
    for _ in 0..50 {
        match TcpStream::connect_timeout(&ipc_addr, Duration::from_millis(200)) {
            Ok(s) => {
                let _ = s.set_nodelay(true);
                ipc_stream_opt = Some(s);
                break;
            }
            Err(_) => thread::sleep(Duration::from_millis(100)),
        }
    }
    let Some(ipc_read) = ipc_stream_opt else {
        eprintln!("[alvr-bridge] Could not connect to ObeliskVRRenderer IPC on {ipc_addr}");
        std::process::exit(1);
    };
    let ipc_write = Arc::new(IpcWriter::new(ipc_read.try_clone().expect("clone IPC socket")));

    let state = Arc::new(BridgeState {
        cfg: Mutex::new(cfg.clone()),
        pending_connect: Mutex::new(VecDeque::new()),
        active: Mutex::new(None),
        shutdown: AtomicBool::new(false),
        pose_seq: AtomicU32::new(0),
    });

    if let Some(ip) = cfg.manual_ip {
        state
            .pending_connect
            .lock()
            .unwrap()
            .push_back((ip, format!("manual-{ip}")));
    }

    // IPC reader thread (Video + Audio + Control commands from ObeliskVRRenderer)
    let ipc_state = Arc::clone(&state);
    let ipc_out = Arc::clone(&ipc_write);
    let ipc_thread = thread::spawn(move || {
        set_rt_qos();
        let mut ipc_reader = BufReader::with_capacity(256 * 1024, ipc_read);
        let mut len_buf = [0u8; 4];
        let mut payload = Vec::with_capacity(256 * 1024);
        while !ipc_state.shutdown.load(Ordering::Relaxed) {
            if !read_exact_ipc(&mut ipc_reader, &mut len_buf) {
                ipc_state.shutdown.store(true, Ordering::Relaxed);
                break;
            }
            let total = u32::from_be_bytes(len_buf) as usize;
            if total == 0 || total > 16 * 1024 * 1024 {
                ipc_state.shutdown.store(true, Ordering::Relaxed);
                break;
            }
            if payload.len() < total {
                payload.resize(total, 0);
            }
            if !read_exact_ipc(&mut ipc_reader, &mut payload[..total]) {
                ipc_state.shutdown.store(true, Ordering::Relaxed);
                break;
            }
            let tag = payload[0];
            let body = &payload[1..total];
            match tag {
                TAG_VIDEO_IN if body.len() >= 5 => {
                    let pose_id = u32::from_be_bytes([body[0], body[1], body[2], body[3]]);
                    let is_idr = body[4] != 0;
                    let annex_b = &body[5..];
                    if let Some(active) = ipc_state.active.lock().unwrap().as_ref().cloned() {
                        active.send_video(pose_id, is_idr, annex_b);
                    }
                }
                TAG_AUDIO_IN if body.len() > 4 => {
                    let pcm = &body[4..];
                    if let Some(active) = ipc_state.active.lock().unwrap().as_ref().cloned() {
                        active.send_audio(pcm);
                    }
                }
                TAG_CTRL_IN => {
                    if let Ok(v) = serde_json::from_slice::<Value>(body) {
                        match v.get("type").and_then(|t| t.as_str()).unwrap_or("") {
                            "connect" => {
                                if let Some(ip_str) = v.get("ip").and_then(|x| x.as_str()) {
                                    if let Ok(ip) = ip_str.parse::<IpAddr>() {
                                        let host = v
                                            .get("hostname")
                                            .and_then(|x| x.as_str())
                                            .unwrap_or("visionpro.client.alvr")
                                            .to_string();
                                        let mut q = ipc_state.pending_connect.lock().unwrap();
                                        if !q.iter().any(|(existing, _)| *existing == ip) {
                                            q.push_back((ip, host));
                                        }
                                    }
                                }
                            }
                            "disconnect" => {
                                if let Some(active) = ipc_state.active.lock().unwrap().as_ref() {
                                    active.alive.store(false, Ordering::Relaxed);
                                }
                            }
                            "config" => {
                                let mut c = ipc_state.cfg.lock().unwrap();
                                if let Some(at) = v.get("autoTrust").and_then(|x| x.as_bool()) {
                                    c.auto_trust = at;
                                }
                                if let Some(tcp) = v.get("tcp").and_then(|x| x.as_bool()) {
                                    c.use_tcp_stream = tcp;
                                }
                            }
                            _ => {}
                        }
                    }
                }
                _ => {}
            }
        }
        if let Some(active) = ipc_state.active.lock().unwrap().as_ref() {
            active.alive.store(false, Ordering::Relaxed);
        }
        ipc_out.send_status(&json!({"event": "stopped"}));
    });

    // Main discovery + connection loop
    let mut welcome = UdpDiscoverySocket::new();
    let mut seen_clients: HashMap<String, (IpAddr, Instant)> = HashMap::new();

    while !state.shutdown.load(Ordering::Relaxed) {
        // 1. Check explicit connect queue (from Obelisk Bonjour _alvr._tcp or manual IP)
        let explicit = state.pending_connect.lock().unwrap().pop_front();
        if let Some((ip, host)) = explicit {
            run_client_session(Arc::clone(&state), Arc::clone(&ipc_write), ip, host);
            thread::sleep(Duration::from_millis(500));
            continue;
        }

        // 2. Check UDP 9943 discovery (standard ALVR clients + Vision Pro UDP broadcast)
        if let Some(ws) = welcome.as_mut() {
            let found = ws.recv_all();
            let auto_trust = state.cfg.lock().unwrap().auto_trust;
            for (host, ip) in found {
                let should_notify = seen_clients
                    .get(&host)
                    .map(|(_, t)| t.elapsed() > Duration::from_secs(5))
                    .unwrap_or(true);
                if should_notify {
                    seen_clients.insert(host.clone(), (ip, Instant::now()));
                    ipc_write.send_status(&json!({
                        "event": "discovered",
                        "hostname": host,
                        "ip": ip.to_string(),
                    }));
                }
                if auto_trust {
                    run_client_session(Arc::clone(&state), Arc::clone(&ipc_write), ip, host);
                    break;
                }
            }
        }

        // 3. Retry manual IP if set and disconnected
        // Release the lock before run_client_session reads the configuration again.
        let manual_ip = state.cfg.lock().unwrap().manual_ip;
        if let Some(ip) = manual_ip {
            run_client_session(
                Arc::clone(&state),
                Arc::clone(&ipc_write),
                ip,
                format!("manual-{ip}"),
            );
        }

        thread::sleep(Duration::from_millis(400));
    }

    let _ = ipc_thread.join();
}

#[cfg(test)]
mod tests {
    use super::*;
    use alvr_common::DeviceMotion;
    use alvr_packets::{encode_video_streaming_capabilities, VideoStreamingCapabilities};
    use std::net::{Ipv4Addr, TcpListener};

    #[test]
    fn test_extract_hevc_and_h264_parameter_sets() {
        // HEVC: VPS (32 -> 0x40), SPS (33 -> 0x42), PPS (34 -> 0x44), IDR (19 -> 0x26)
        let hevc = [
            0, 0, 0, 1, 0x40, 0x01, 0xAA,
            0, 0, 0, 1, 0x42, 0x01, 0xBB,
            0, 0, 0, 1, 0x44, 0x01, 0xCC,
            0, 0, 0, 1, 0x26, 0x01, 0xDD, 0xEE,
        ];
        let ps = extract_parameter_sets(&hevc, true);
        assert_eq!(
            ps,
            vec![
                0, 0, 0, 1, 0x40, 0x01, 0xAA,
                0, 0, 0, 1, 0x42, 0x01, 0xBB,
                0, 0, 0, 1, 0x44, 0x01, 0xCC,
            ]
        );

        // H.264: SPS (7 -> 0x67), PPS (8 -> 0x68), IDR (5 -> 0x65)
        let h264 = [
            0, 0, 0, 1, 0x67, 0x42, 0x11,
            0, 0, 0, 1, 0x68, 0xCE, 0x22,
            0, 0, 0, 1, 0x65, 0x88, 0x33,
        ];
        let ps2 = extract_parameter_sets(&h264, false);
        assert_eq!(
            ps2,
            vec![
                0, 0, 0, 1, 0x67, 0x42, 0x11,
                0, 0, 0, 1, 0x68, 0xCE, 0x22,
            ]
        );
    }

    #[test]
    fn test_pose_and_face_translation() {
        let mut trk = Tracking::default();
        trk.target_timestamp = Duration::from_millis(1234);
        trk.device_motions.push((
            *HEAD_ID,
            DeviceMotion {
                pose: Pose {
                    orientation: Quat::IDENTITY,
                    position: Vec3::new(0.1, 1.6, -0.2),
                },
                linear_velocity: Vec3::ZERO,
                angular_velocity: Vec3::ZERO,
            },
        ));
        trk.device_motions.push((
            *HAND_RIGHT_ID,
            DeviceMotion {
                pose: Pose {
                    orientation: Quat::IDENTITY,
                    position: Vec3::new(0.3, 1.1, -0.4),
                },
                linear_velocity: Vec3::ZERO,
                angular_velocity: Vec3::ZERO,
            },
        ));
        trk.hand_skeletons[0] = Some([Pose::default(); 26]);
        trk.face_data = FaceData {
            eye_gazes: [Some(Pose::default()), Some(Pose::default())],
            fb_face_expression: Some(vec![0.5; 63]),
            ..Default::default()
        };

        let mut input = SharedInput::default();
        apply_button_entries(
            &mut input.buttons,
            &[
                ButtonEntry {
                    path_id: *RIGHT_TRIGGER_VALUE_ID,
                    value: ButtonValue::Scalar(0.85),
                },
                ButtonEntry {
                    path_id: *RIGHT_A_CLICK_ID,
                    value: ButtonValue::Binary(true),
                },
            ],
        );

        let mut pose_buf = String::with_capacity(4096);
        let mut pose_cache = PoseJsonCache::default();
        let head_q = build_pose_json(42, &trk, &input, &mut pose_cache, &mut pose_buf);
        assert_eq!(head_q, Quat::IDENTITY);
        let parsed: Value = serde_json::from_str(&pose_buf).expect("valid pose JSON");
        assert_eq!(parsed["type"], "pose");
        assert_eq!(parsed["id"], 42);
        assert_eq!(parsed["views"].as_array().unwrap().len(), 2);
        assert_eq!(parsed["xr"].as_array().unwrap().len(), 77);
        assert_eq!(parsed["hj0"].as_array().unwrap().len(), 26 * 7);

        let mut face_buf = Vec::new();
        assert!(build_face_packet(&trk.face_data, Quat::IDENTITY, &mut face_buf));
        assert_eq!(face_buf[0], 0x0C);
        assert_eq!(face_buf[1], 0x07); // left eye (0x01) + right eye (0x02) + face weights (0x04)
        assert_eq!(u16::from_le_bytes([face_buf[2], face_buf[3]]), 63);
        assert_eq!(face_buf.len(), 1 + 43 + 63 * 4);
    }

    #[test]
    fn test_end_to_end_alvr_v20_handshake_video_audio_tracking() {
        // Spin up a local IPC listener pretending to be ObeliskVRRenderer
        let ipc_listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let ipc_port = ipc_listener.local_addr().unwrap().port();

        // Spawn mock ALVR v20.14.1 Vision Pro client on TCP 9943 + stream port 9944
        let client_done = Arc::new(AtomicBool::new(false));
        let client_got_video = Arc::new(AtomicBool::new(false));
        let client_got_audio = Arc::new(AtomicBool::new(false));
        let c_done = Arc::clone(&client_done);
        let c_vid = Arc::clone(&client_got_video);
        let c_aud = Arc::clone(&client_got_audio);

        let mock_client = thread::spawn(move || {
            let ctl_listener = alvr_sockets::get_server_listener(Duration::from_secs(5))
                .expect("mock client control listener");
            let (mut proto, server_ip) = ProtoControlSocket::connect_to(
                Duration::from_secs(5),
                PeerType::Server(&ctl_listener),
            )
            .unwrap_or_else(|e| panic!("mock client accept control: {e}"));

            let caps = VideoStreamingCapabilities {
                default_view_resolution: UVec2::new(2048, 2048),
                supported_refresh_rates: vec![90.0, 96.0],
                microphone_sample_rate: 48_000,
                supports_foveated_encoding: false,
                encoder_high_profile: true,
                encoder_10_bits: false,
                encoder_av1: false,
                multimodal_protocol: true,
                prefer_10bit: false,
                prefer_full_range: true,
                preferred_encoding_gamma: 1.0,
                prefer_hdr: false,
            };
            proto
                .send(&ClientConnectionResult::ConnectionAccepted {
                    client_protocol_id: alvr_common::protocol_id_u64(),
                    display_name: "Apple Vision Pro".into(),
                    server_ip,
                    streaming_capabilities: Some(encode_video_streaming_capabilities(&caps).unwrap()),
                })
                .unwrap();

            let cfg_pkt: alvr_packets::StreamConfigPacket = proto
                .recv(Duration::from_secs(3))
                .unwrap_or_else(|e| panic!("recv StreamConfigPacket: {e}"));
            let parsed_session: alvr_session::SessionConfig =
                serde_json::from_str(&cfg_pkt.session).expect("parse StreamConfigPacket session");
            let parsed_settings = parsed_session.to_settings();
            assert!(matches!(parsed_settings.connection.stream_protocol, SocketProtocol::Tcp));
            assert!(
                matches!(parsed_settings.audio.microphone, alvr_session::settings_schema::Switch::Enabled(_)),
                "ALVR StreamConfigPacket must enable headset microphone streaming on macOS"
            );
            let (mut cs, mut cr) = proto.split(Duration::from_millis(500)).unwrap();

            let start: ServerControlPacket = cr
                .recv(Duration::from_secs(3))
                .unwrap_or_else(|e| panic!("recv StartStream: {e}"));
            assert!(matches!(start, ServerControlPacket::StartStream));

            let stream_builder = StreamSocketBuilder::listen_for_server(
                Duration::from_secs(5),
                9944,
                SocketProtocol::Tcp,
                None,
                alvr_session::SocketBufferSize::Default,
                alvr_session::SocketBufferSize::Default,
            )
            .expect("mock client stream listener");
            cs.send(&ClientControlPacket::StreamReady).unwrap();
            let mut stream_sock = stream_builder
                .accept_from_server(server_ip, 9944, 1400, Duration::from_secs(5))
                .unwrap_or_else(|e| panic!("mock client accept stream socket: {e}"));

            let mut tracking_sender: StreamSender<Tracking> =
                stream_sock.request_stream(TRACKING);
            let mut video_recv = stream_sock.subscribe_to_stream::<VideoPacketHeader>(VIDEO, 8);
            let mut audio_recv = stream_sock.subscribe_to_stream::<()>(AUDIO, 8);

            // Send ViewsConfig + Buttons + Tracking
            cs.send(&ClientControlPacket::ViewsConfig(SharedInput::default().views))
                .unwrap();
            cs.send(&ClientControlPacket::Buttons(vec![ButtonEntry {
                path_id: *RIGHT_TRIGGER_VALUE_ID,
                value: ButtonValue::Scalar(1.0),
            }]))
            .unwrap();

            let mut trk = Tracking::default();
            trk.target_timestamp = Duration::from_millis(777);
            trk.device_motions.push((
                *HEAD_ID,
                DeviceMotion {
                    pose: Pose {
                        orientation: Quat::IDENTITY,
                        position: Vec3::new(0.0, 1.7, 0.0),
                    },
                    linear_velocity: Vec3::ZERO,
                    angular_velocity: Vec3::ZERO,
                },
            ));
            // The first client frame report must not block subsequent poses.
            let mut stats_sender = stream_sock.request_stream::<ClientStatistics>(STATISTICS);
            let report = stats_sender.get_buffer(&ClientStatistics::default()).unwrap();
            stats_sender.send(report).unwrap();
            let buf = tracking_sender.get_buffer(&trk).unwrap();
            tracking_sender.send(buf).unwrap();

            // Wait for DecoderConfig on control socket
            let dec_cfg: ServerControlPacket = cr
                .recv(Duration::from_secs(3))
                .unwrap_or_else(|e| panic!("recv DecoderConfig: {e}"));
            assert!(matches!(dec_cfg, ServerControlPacket::DecoderConfig(_)));

            // Pump stream socket until we receive video + audio
            let deadline = Instant::now() + Duration::from_secs(3);
            while Instant::now() < deadline && !(c_vid.load(Ordering::Relaxed) && c_aud.load(Ordering::Relaxed)) {
                let _ = stream_sock.recv();
                if let Ok(vp) = video_recv.recv(Duration::from_millis(20)) {
                    let h = vp.get_header().unwrap();
                    assert!(h.is_idr);
                    assert_eq!(h.timestamp, Duration::from_millis(777));
                    c_vid.store(true, Ordering::Relaxed);
                }
                if let Ok(ap) = audio_recv.recv(Duration::from_millis(20)) {
                    let (_, bytes) = ap.get().unwrap();
                    assert_eq!(bytes.len(), 1920);
                    c_aud.store(true, Ordering::Relaxed);
                }
            }
            c_done.store(true, Ordering::Relaxed);
        });

        thread::sleep(Duration::from_millis(120));

        // Connect bridge IPC writer to our local listener
        let bridge_ipc_client = TcpStream::connect(("127.0.0.1", ipc_port)).unwrap();
        let (mut renderer_ipc, _) = ipc_listener.accept().unwrap();
        renderer_ipc.set_read_timeout(Some(Duration::from_secs(3))).unwrap();

        let state = Arc::new(BridgeState {
            cfg: Mutex::new(BridgeConfig {
                ipc_port,
                ..Default::default()
            }),
            pending_connect: Mutex::new(VecDeque::new()),
            active: Mutex::new(None),
            shutdown: AtomicBool::new(false),
            pose_seq: AtomicU32::new(0),
        });
        let ipc_writer = Arc::new(IpcWriter::new(bridge_ipc_client));

        let s_clone = Arc::clone(&state);
        let w_clone = Arc::clone(&ipc_writer);
        let session_thread = thread::spawn(move || {
            run_client_session(
                s_clone,
                w_clone,
                IpAddr::V4(Ipv4Addr::LOCALHOST),
                "visionpro.client.alvr".into(),
            );
        });

        // Wait on fake ObeliskVRRenderer IPC for connected status + pose JSON
        let mut saw_connected = false;
        let mut saw_pose_id: Option<u32> = None;
        let mut len_b = [0u8; 4];
        let deadline = Instant::now() + Duration::from_secs(4);
        while Instant::now() < deadline && saw_pose_id.is_none() {
            if renderer_ipc.read_exact(&mut len_b).is_err() {
                break;
            }
            let n = u32::from_be_bytes(len_b) as usize;
            let mut p = vec![0u8; n];
            renderer_ipc.read_exact(&mut p).unwrap();
            if p[0] == TAG_STATUS_OUT {
                let v: Value = serde_json::from_slice(&p[1..]).unwrap();
                if v["event"] == "connected" && v["displayName"] == "Apple Vision Pro" {
                    saw_connected = true;
                }
            } else if p[0] == TAG_QUEST_MSG_OUT {
                if let Ok(v) = serde_json::from_slice::<Value>(&p[1..]) {
                    if v["type"] == "pose" {
                        saw_pose_id = v["id"].as_u64().map(|x| x as u32);
                    }
                }
            }
        }
        assert!(saw_connected, "expected connected status from Vision Pro");
        let pid = saw_pose_id.expect("expected pose JSON from Vision Pro");

        // Feed a synthetic HEVC IDR frame + 48kHz stereo PCM audio chunk through ActiveStream
        let hevc_idr = [
            0, 0, 0, 1, 0x40, 0x01, 0xAA,
            0, 0, 0, 1, 0x42, 0x01, 0xBB,
            0, 0, 0, 1, 0x44, 0x01, 0xCC,
            0, 0, 0, 1, 0x26, 0x01, 0xDD, 0xEE,
        ];
        if let Some(active) = state.active.lock().unwrap().as_ref().cloned() {
            active.send_video(pid, true, &hevc_idr);
            active.send_audio(&vec![0x11u8; 1920]);
        }

        mock_client.join().unwrap();
        state.shutdown.store(true, Ordering::Relaxed);
        let _ = session_thread.join();

        assert!(client_done.load(Ordering::Relaxed));
        assert!(client_got_video.load(Ordering::Relaxed), "mock Vision Pro should receive HEVC IDR with matching timestamp");
        assert!(client_got_audio.load(Ordering::Relaxed), "mock Vision Pro should receive 48kHz stereo PCM audio");
    }

    #[test]
    fn test_append_mono_i16_48k() {
        // 48 kHz passthrough
        let src48: Vec<u8> = [0i16, 1000, -1000, 32767]
            .iter()
            .flat_map(|s| s.to_le_bytes())
            .collect();
        let mut out = vec![0x0B];
        append_mono_i16_48k(&src48, 48_000, &mut out);
        assert_eq!(&out[1..], src48.as_slice());

        // 16 kHz -> 48 kHz (3x upsample, linear interpolation)
        let src16: Vec<u8> = [0i16, 3000, 6000]
            .iter()
            .flat_map(|s| s.to_le_bytes())
            .collect();
        let mut out16 = vec![0x0B];
        append_mono_i16_48k(&src16, 16_000, &mut out16);
        let samples: Vec<i16> = out16[1..]
            .chunks_exact(2)
            .map(|c| i16::from_le_bytes([c[0], c[1]]))
            .collect();
        assert_eq!(samples.len(), 9);
        assert_eq!(samples[0], 0);
        assert_eq!(samples[1], 1000);
        assert_eq!(samples[2], 2000);
        assert_eq!(samples[3], 3000);
        assert_eq!(samples[6], 6000);
    }
}
