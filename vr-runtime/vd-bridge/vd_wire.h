// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once

#include "vd_assumptions.h"

#include <array>
#include <cstdint>
#include <cstring>
#include <optional>
#include <span>
#include <stdexcept>
#include <string>
#include <vector>

namespace obelisk::vd
{
struct Quat
{
	float x = 0, y = 0, z = 0, w = 1;
};
struct Vec3
{
	float x = 0, y = 0, z = 0;
};
struct FovPort
{
	float up = 0, down = 0, left = 0, right = 0;
};
struct EyePose
{
	Quat orientation;
	Vec3 position;
};
struct RenderPose
{
	uint8_t has_valid_pose = 0, left_rendered = 0, right_rendered = 0;
	EyePose eye[2];
	FovPort fov[2];
};
static_assert(sizeof(RenderPose) == 92);

struct HapticVibration
{
	float amplitude = 0;
	int32_t fovea_x = 0, fovea_y = 0;
};
static_assert(sizeof(HapticVibration) == 12);

struct FrameMetadata
{
	int64_t timestamp_us = 0;
	int32_t frame_index = 0;
	Source source = Source::vr;
	uint8_t is_sync_frame = 0, is_hdr = 0;
	float frame_time_ms = 0, game_time_ms = 0, encode_time_ms = 0;
	RenderPose pose;
	HapticVibration haptic[2];
	int32_t render_width = 0, render_height = 0;
	int32_t data_size = 0;
};
static_assert(sizeof(FrameMetadata) == 160);

struct SliceHeader
{
	int64_t timestamp_us = 0;
	int32_t stream_index = 0;
	int32_t data_size = 0;
};
static_assert(sizeof(SliceHeader) == 16);

struct Size2
{
	int32_t width = 0, height = 0;
};
struct Rect
{
	int32_t x = 0, y = 0, width = 0, height = 0;
};
struct StreamDesc
{
	Size2 size;
	Rect bounds;
};
struct VideoFormat
{
	Source source = Source::vr;
	VideoCodec codec = VideoCodec::hevc;
	int32_t frame_rate = 0;
	Size2 frame_size;
	int32_t stream_count = 0;
	Rect bounds;
	StreamDesc more[3];
};
static_assert(sizeof(VideoFormat) == 112);

struct ControllerState
{
	uint16_t buttons = 0, touches = 0;
	uint8_t trigger[2]{}, grip[2]{};
	int16_t thumb_x[2]{}, thumb_y[2]{};
};
struct PointerState
{
	bool active = false, overlay_active = false, left_down = false, right_down = false, middle_down = false;
	int16_t x = 0, y = 0;
	bool operator==(const PointerState &) const = default;
};
struct KeyInput
{
	uint16_t scan_code = 0;
	uint8_t state = 0;
	bool operator==(const KeyInput &) const = default;
};
struct MouseState
{
	bool active = false, left = false, middle = false, right = false, x1 = false, x2 = false;
	float x = 0, y = 0;
	int8_t scroll_x = 0, scroll_y = 0;
	bool operator==(const MouseState &) const = default;
};
struct DesktopInputState
{
	std::array<PointerState, 2> pointer{};
	std::array<KeyInput, 8> keys{};
	MouseState mouse{};
	uint8_t lock_states = 0;
	bool operator==(const DesktopInputState &) const = default;
};
struct HeadPose
{
	Quat orientation;
	Vec3 position, velocity, angular_velocity;
	bool tracked = false, mounted = false;
	int8_t battery = 0;
};
enum ControllerTracked : uint8_t
{
	controller_tracked = 1,
	controller_hand_tracked = 2,
};
struct ControllerPose
{
	Quat orientation;
	Vec3 position, velocity, acceleration, angular_velocity;
	uint8_t tracked = 0;
	int8_t battery = 0;
};
struct TrackingSample
{
	int32_t frame_index = 0;
	float latency_s = 0, floor_height = 0;
	DesktopInputState desktop;
	ControllerState input;
	int16_t gamepad_y[2]{};
	uint8_t lock_states = 0;
	HeadPose head;
	ControllerPose controller[2];
	struct HandPose { Quat orientation; Vec3 position; };
	static constexpr size_t joint_count = 26;
	std::array<HandPose, joint_count> joints[2];
	// Only complete arrays may be published to XR_EXT_hand_tracking.
	uint8_t valid_joints[2]{};
	std::optional<HandPose> hand_aim[2];
	size_t size = frame_data_base;
};

namespace fd_off
{
inline constexpr size_t frame_index = 0, latency = 4, floor_height = 8, left_pointer = 12, right_pointer = 22,
                        keyboard = 32, mouse = 60, gamepad = 80, controller = 94, gamepad_model = 112,
                        lock_states = 116, head = 120, left_controller = 176, right_controller = 244;
static_assert(left_pointer + 10 == right_pointer);
static_assert(right_pointer + 10 == keyboard);
static_assert(keyboard + 28 == mouse);
static_assert(mouse + 20 == gamepad);
static_assert(gamepad + 14 == controller);
} // namespace fd_off

std::optional<TrackingSample> decode_tracking(std::span<const uint8_t> raw);
std::vector<uint8_t> encode_tracking(const TrackingSample &, size_t size = frame_data_base);

template <typename T>
std::span<const uint8_t> bytes_of(const T & v)
{
	return {reinterpret_cast<const uint8_t *>(&v), sizeof v};
}

class BeWriter
{
public:
	std::vector<uint8_t> out;
	void u8(uint8_t v) { out.push_back(v); }
	void u16(uint16_t v);
	void u32(uint32_t v);
	void u64(uint64_t v);
	void str(const std::string & s);
	void raw(std::span<const uint8_t> b) { out.insert(out.end(), b.begin(), b.end()); }
	void address(std::span<const uint8_t> addr, uint32_t port);
};

class BeReader
{
public:
	explicit BeReader(std::span<const uint8_t> b) : b(b) {}
	uint8_t u8();
	uint16_t u16();
	uint32_t u32();
	uint64_t u64();
	std::string str();
	std::span<const uint8_t> raw(size_t n);
	std::vector<uint8_t> address(uint32_t & port);
	size_t left() const { return b.size() - pos; }

private:
	std::span<const uint8_t> b;
	size_t pos = 0;
};

void put_varint(std::vector<uint8_t> & out, uint32_t v);
size_t put_varint(uint8_t * out, uint32_t v);
constexpr size_t varint_size(uint32_t v)
{
	size_t n = 1;
	for (; v >= 0x80; v >>= 7)
		++n;
	return n;
}
std::optional<uint32_t> get_varint(std::span<const uint8_t> b, size_t & used);

std::vector<uint8_t> control_message(Msg, std::span<const uint8_t> payload);
std::vector<uint8_t> control_message(Msg, const std::string & payload);

struct GameEntry
{
	GamePlatform platform = GamePlatform::steam;
	uint64_t id = 0;
	bool running = false;
};
std::vector<uint8_t> games_payload(std::span<const GameEntry>);
std::optional<std::vector<GameEntry>> parse_games(std::span<const uint8_t>);
std::optional<GameEntry> parse_game_id(std::span<const uint8_t>);
std::vector<uint8_t> game_id_payload(GamePlatform, uint64_t);
std::string setting_changed_payload(const std::string & name, const std::string & json_value);
struct MonitorFormat
{
	Size2 frame_size{1920, 1080};
	Rect bounds{0, 0, 1920, 1080};
};
VideoFormat make_desktop_video_format(VideoCodec codec, int32_t fps, std::span<const MonitorFormat> monitors);
std::vector<uint8_t> video_format_message(const VideoFormat &);
std::vector<uint8_t> frame_message(const FrameMetadata &, std::span<const uint8_t> data);
std::vector<uint8_t> slice_message(const SliceHeader &, std::span<const uint8_t> data);
struct DesktopStickScroll
{
	int64_t last_ns = 0;
	double remainder = 0;
	int pixels(const TrackingSample & sample, int64_t now);
};
bool build_desktop_input_json(const DesktopInputState & cur, const DesktopInputState & prev,
                              std::string & scratch, int scroll_pixels = 0);
struct FovRad
{
	float left = -0.85f, right = 0.85f, up = 0.85f, down = -0.85f;
};

inline constexpr std::array<FovRad, 2> kDefaultFov{
        FovRad{-0.96f, 0.82f, 0.87f, -0.96f},
        FovRad{-0.82f, 0.96f, 0.87f, -0.96f},
};

struct FovJsonCache
{
	bool valid = false;
	std::array<FovRad, 2> fov{};
	std::array<std::string, 2> proj_prefix;
	std::array<std::string, 2> fov_tans;
};

FovPort to_fov_port(const FovRad & f);
Quat norm_quat(Quat q);
bool valid_pose(Quat q, Vec3 p);
Vec3 rotate_vec(Quat q, Vec3 v);
void build_view_matrix(Quat orient, Vec3 pos, float out[16]);
void build_proj_matrix(FovRad fov, float out[16]);
// Keep the floor reference stable across crouching and desktop switches.
struct StageOrigin {
	bool resolved = false;
	float lift = 0;
	void observe(const TrackingSample & sample);
};
// VRmin 0x0C payload, including the tag. Returns false for missing/invalid data.
bool build_face_packet(std::span<const uint8_t> frame, std::vector<uint8_t> & packet);
void build_pose_json(uint32_t seq, const TrackingSample & t, float ipd, const std::array<FovRad, 2> & fov,
					 std::array<EyePose, 2> & eyes_out, std::string & scratch, FovJsonCache * fov_cache = nullptr, float stage_lift = 0,
                     bool use_touch = false);
void annexb_to_avcc(std::span<const uint8_t> annexb, std::vector<uint8_t> & out);
} // namespace obelisk::vd
