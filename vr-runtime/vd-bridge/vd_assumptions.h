// SPDX-License-Identifier: GPL-3.0-or-later
// Virtual Desktop wire protocol constants and data structures.
// Wire assumptions derived cleanly from StonkGuy/steamac (GPL-3.0-or-later);
// no proprietary code or discovery keys are stored in this repository.
#pragma once

#include <cstddef>
#include <cstdint>

namespace obelisk::vd
{
inline constexpr uint16_t default_control_port = 38810;
inline constexpr uint16_t default_data_port = 38820;
inline constexpr uint16_t default_video_port = 38830;
inline constexpr uint16_t default_audio_port = 38840;
inline constexpr uint16_t default_discovery_port = 38850;

inline constexpr int streamer_version[4] = {1, 34, 25, 0};

inline constexpr std::size_t connect_now_size = 17;
inline constexpr std::size_t offer_key_chars = 243;
inline constexpr std::size_t rsa_block_size = 128;
inline constexpr const char * record_namespace = "http://schemas.datacontract.org/2004/07/VirtualDesktop.Interfaces";
inline constexpr const char * os_windows = "Windows";

enum class Region : uint8_t
{
	america_west,
	america_central,
	europe,
};

enum class Msg : uint8_t
{
	peer_info = 1,
	update_required = 4,
	update_unavailable = 5,
	update_in_progress = 6,
	reload_user_settings = 11,
	user_setting_changed = 12,
	reload_mobile_settings = 13,
	mobile_setting_changed = 14,
	reload_streamer_settings = 15,
	streamer_setting_changed = 16,
	boundary_data_changed = 21,
	skeleton_data_changed = 22,
	restart_stream = 23,
	force_key_frame = 24,
	switch_monitor = 25,
	toggle_dictation = 26,
	launch_steamvr = 27,
	exit_steamvr = 28,
	recenter = 29,
	request_games = 30,
	games = 31,
	request_game_thumbnails = 32,
	game_thumbnail = 33,
	launch_game = 34,
	exit_game = 35,
	game_exited = 36,
	show_desktop = 40,
	dispose_gamepad_emulation = 41,
	add_monitor = 42,
	remove_monitor = 43,
	set_monitor_portrait = 44,
	exit = 71,
	enable_vr_passthrough = 72,
	disable_vr_passthrough = 73,
	toggle_vr_passthrough = 74,
	toggle_hand_passthrough = 75,
	toggle_desk_passthrough = 76,
	toggle_performance_overlay = 77,
	toggle_foveated_streaming = 79,
	disconnect = 81,
	request_cursor = 82,
	cursor = 83,
	wake_up_computer = 90,
	computer_awaken = 91,
	log = 100,
};

enum KeyStateFlags : uint8_t
{
	key_none = 0,
	key_down = 1,
	key_pressed = 2,
};

enum class ActiveRuntime : int32_t
{
	oculus = 0,
	steamvr = 1,
	vdxr = 2,
	opencomposite = 3,
	steamxr = 4,
};

enum class GamePlatform : uint8_t
{
	oculus_rift,
	steam,
	viveport,
};
inline constexpr std::size_t games_entry_size = 10;

// Mobile settings (headset-owned)
inline constexpr const char * key_hmd_type = "HmdType";
inline constexpr const char * key_ipd = "IPD";
inline constexpr const char * key_fov_left = "FovLeft";
inline constexpr const char * key_fov_right = "FovRight";
inline constexpr const char * key_spacewarp = "UseSpacewarp";
inline constexpr const char * key_annexb = "UseAnnexB";
inline constexpr const char * key_foveated = "FoveatedStreaming";
inline constexpr const char * key_features = "Features";
inline constexpr const char * key_measured_bandwidth = "MeasuredBandwidth";
inline constexpr const char * key_refresh_rate = "RefreshRate";
inline constexpr const char * key_desktop_framerate = "DesktopFramerate";
inline constexpr const char * key_desktop_bitrate = "DesktopBitrate";
inline constexpr const char * key_resolution = "Resolution";
inline constexpr const char * key_is_portrait = "IsPortrait";
// User settings (headset-owned)
inline constexpr const char * key_framerate = "VRFramerate";
inline constexpr const char * key_quality = "VRGraphicsQuality";
inline constexpr const char * key_mic_passthrough = "MicPassthrough";
inline constexpr const char * key_desktop_bitrate_limit = "DesktopBitrateLimit";
inline constexpr const char * key_vr_bitrate_limit = "VRBitrateLimit";
inline constexpr const char * key_use_optimal_resolution = "UseOptimalResolution";
inline constexpr const char * key_extra_display = "ExtraDisplay";
// Streamer settings (ours)
inline constexpr const char * key_has_vr = "HasVR";
inline constexpr const char * key_streaming_source = "StreamingSource";
inline constexpr const char * key_active_codec = "ActiveCodec";
inline constexpr const char * key_allow_extrapolation = "AllowMotionExtrapolation";
inline constexpr const char * key_auto_bitrate = "AutoAdjustBitrate";
inline constexpr const char * key_can_switch_monitor = "CanSwitchMonitor";
inline constexpr const char * key_can_launch_steamvr = "CanLaunchSteamVR";
inline constexpr const char * key_active_runtime = "ActiveRuntime";
inline constexpr const char * key_adapter_name = "AdapterName";
inline constexpr const char * key_adapter_is_amd = "AdapterIsAMD";
inline constexpr const char * key_input_language = "InputLanguage";
inline constexpr const char * key_can_add_monitor = "CanAddMonitor";
inline constexpr const char * key_can_remove_monitor = "CanRemoveMonitor";

enum class HmdType : int32_t
{
	quest = 259,
	quest2 = 320,
	quest_pro = 400,
	quest3 = 1000,
	quest3s = 1001,
};

enum class Quality : int32_t
{
	potato = -1,
	low,
	medium,
	high,
	ultra,
	godlike,
	monster,
	rampage,
	unstoppable,
};

enum Feature : uint32_t
{
	feature_passthrough = 0x2,
	feature_app_spacewarp = 0x4,
	feature_hand_tracking = 0x20,
	feature_face_tracking = 0x40,
	feature_eye_tracking = 0x80,
	feature_body_tracking = 0x100,
	feature_av1 = 0x4000,
	feature_hevc = 0x40000,
};

// Virtual Desktop keeps device model number for phones, tablets and TVs smaller than
// the first headset, and only those non-VR devices who set feature_hevc indicate
// they decode HEVC. Such feature flag is not honoured by all VR devices.
// Every headset VD supports has a hardware HEVC decoder even without the
// feature_hevc flag, so we should not use the flag as the decider for VRs.
constexpr bool client_decodes_hevc(int32_t hmd_type, uint32_t features)
{
	return hmd_type >= int32_t(HmdType::quest) or (features & feature_hevc) != 0;
}

inline constexpr uint8_t tag_frame = 0, tag_slice = 1, tag_video_format_old = 2, tag_subtitle = 3, tag_video_format = 4;
inline constexpr std::size_t video_format_size = 112, video_format_old_size = 88;

enum class Source : uint8_t
{
	desktop = 0,
	vr = 1,
	video = 2,
	local_video = 3,
};

enum class VideoCodec : int32_t
{
	automatic = 0,
	h264 = 1,
	hevc = 2,
	vp8 = 3,
	vp9 = 4,
	h264_plus = 5,
	hevc_10bit = 6,
	av1 = 10,
	av1_10bit = 11,
};

struct EyeSize
{
	uint32_t width, height;
};
inline constexpr EyeSize quest3_render[9] = {{1344, 1440}, {1728, 1824}, {2112, 2304}, {2496, 2688}, {2688, 2880},
                                             {3072, 3264}, {3648, 4032}, {4224, 4608}, {4992, 5376}};
inline constexpr EyeSize quest3_stream[9] = {{896, 960},   {1152, 1216}, {1408, 1536}, {1664, 1792}, {1792, 1920},
                                             {2048, 2176}, {2432, 2688}, {2816, 3072}, {3328, 3584}};
inline constexpr uint32_t max_bitrate_bps = 200'000'000;
inline constexpr float default_ipd_m = 0.0635f;

inline constexpr std::size_t frame_data_prefix = 12;
inline constexpr std::size_t frame_data_base = 312, frame_data_hands = 3344, frame_data_body = 4632,
                             frame_data_eye = 4700, frame_data_face = 4992;

enum Button : uint16_t
{
	button_a = 0x1,
	button_b = 0x2,
	button_x = 0x4,
	button_y = 0x8,
	button_right_thumb = 0x10,
	button_right_trigger = 0x20,
	button_right_grip = 0x40,
	button_left_thumb = 0x80,
	button_left_trigger = 0x100,
	button_left_grip = 0x200,
	button_enter = 0x400,
	button_back = 0x800,
};

enum Touch : uint16_t
{
	touch_a = 0x1,
	touch_b = 0x2,
	touch_x = 0x4,
	touch_y = 0x8,
	touch_right_thumb = 0x10,
	touch_right_trigger = 0x20,
	touch_right_thumbrest = 0x40,
	touch_left_thumb = 0x80,
	touch_left_trigger = 0x100,
	touch_left_thumbrest = 0x200,
	touch_right_index_pointing = 0x400,
	touch_right_thumb_up = 0x800,
	touch_left_index_pointing = 0x1000,
	touch_left_thumb_up = 0x2000,
};

inline constexpr uint32_t audio_rate = 48000, speaker_channels = 2, mic_channels = 1;
inline constexpr uint32_t speaker_packet_bytes = 1152;
} // namespace obelisk::vd
