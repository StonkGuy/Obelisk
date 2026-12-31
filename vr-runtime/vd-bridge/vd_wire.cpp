// SPDX-License-Identifier: GPL-3.0-or-later
#include "vd_wire.h"

#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <limits>

namespace obelisk::vd
{
void BeWriter::u16(uint16_t v)
{
	u8(v >> 8);
	u8(v);
}
void BeWriter::u32(uint32_t v)
{
	u16(v >> 16);
	u16(v);
}
void BeWriter::u64(uint64_t v)
{
	u32(v >> 32);
	u32(v);
}
void BeWriter::str(const std::string & s)
{
	if (s.size() > 0xffff)
		throw std::runtime_error("vd: string too long");
	u16(s.size());
	out.insert(out.end(), s.begin(), s.end());
}
void BeWriter::address(std::span<const uint8_t> addr, uint32_t port)
{
	if (addr.size() != 4 and addr.size() != 16)
		throw std::runtime_error("vd: bad address size");
	u8(addr.size());
	raw(addr);
	u32(port);
}

std::span<const uint8_t> BeReader::raw(size_t n)
{
	if (left() < n)
		throw std::runtime_error("vd: short message");
	auto r = b.subspan(pos, n);
	pos += n;
	return r;
}
uint8_t BeReader::u8() { return raw(1)[0]; }
uint16_t BeReader::u16()
{
	auto r = raw(2);
	return uint16_t(r[0] << 8 | r[1]);
}
uint32_t BeReader::u32()
{
	uint32_t hi = u16();
	return hi << 16 | u16();
}
uint64_t BeReader::u64()
{
	uint64_t hi = u32();
	return hi << 32 | u32();
}
std::string BeReader::str()
{
	auto r = raw(u16());
	return {r.begin(), r.end()};
}
std::vector<uint8_t> BeReader::address(uint32_t & port)
{
	uint8_t family = u8();
	if (family != 4 and family != 16)
		throw std::runtime_error("vd: bad address family");
	auto r = raw(family);
	port = u32();
	return {r.begin(), r.end()};
}

void put_varint(std::vector<uint8_t> & out, uint32_t v)
{
	uint8_t b[5];
	out.insert(out.end(), b, b + put_varint(b, v));
}

size_t put_varint(uint8_t * out, uint32_t v)
{
	size_t n = 0;
	while (v >= 0x80)
	{
		out[n++] = uint8_t(v) | 0x80;
		v >>= 7;
	}
	out[n++] = uint8_t(v);
	return n;
}

std::optional<uint32_t> get_varint(std::span<const uint8_t> b, size_t & used)
{
	used = 0;
	uint32_t v = 0;
	for (size_t i = 0; i < b.size() and i < 5; ++i)
	{
		if (i == 4 and (b[i] & 0xf0))
			return std::nullopt;
		v |= uint32_t(b[i] & 0x7f) << (7 * i);
		if (not(b[i] & 0x80))
		{
			used = i + 1;
			return v;
		}
	}
	return std::nullopt;
}

std::vector<uint8_t> control_message(Msg type, std::span<const uint8_t> payload)
{
	if (payload.size() > std::numeric_limits<uint32_t>::max())
		throw std::runtime_error("vd: payload too large");
	BeWriter w;
	w.u8(uint8_t(type));
	w.u32(uint32_t(payload.size()));
	w.raw(payload);
	return w.out;
}

std::vector<uint8_t> control_message(Msg type, const std::string & payload)
{
	return control_message(type, {reinterpret_cast<const uint8_t *>(payload.data()), payload.size()});
}

std::string setting_changed_payload(const std::string & name, const std::string & json_value)
{
	std::string q = "\"";
	for (char c: name)
	{
		if (c == '"' or c == '\\')
			q += '\\';
		q += c;
	}
	return "{" + q + "\":" + json_value + "}";
}

std::vector<uint8_t> video_format_message(const VideoFormat & f)
{
	std::vector<uint8_t> out{tag_video_format};
	auto b = bytes_of(f);
	out.insert(out.end(), b.begin(), b.end());
	return out;
}

VideoFormat make_desktop_video_format(VideoCodec codec, int32_t fps, std::span<const MonitorFormat> monitors)
{
	VideoFormat f;
	f.source = Source::desktop;
	f.codec = codec;
	f.frame_rate = std::max<int32_t>(fps, 1);
	if (monitors.empty())
	{
		f.stream_count = 1;
		f.frame_size = {1920, 1080};
		f.bounds = {0, 0, 1920, 1080};
		return f;
	}
	int32_t n = std::min<int32_t>(int32_t(monitors.size()), 4);
	f.stream_count = n;
	f.frame_size = monitors[0].frame_size;
	f.bounds = monitors[0].bounds;
	for (int32_t i = 1; i < n; ++i)
	{
		f.more[i - 1].size = monitors[size_t(i)].frame_size;
		f.more[i - 1].bounds = monitors[size_t(i)].bounds;
	}
	return f;
}

std::vector<uint8_t> frame_message(const FrameMetadata & md, std::span<const uint8_t> data)
{
	std::vector<uint8_t> out{tag_frame};
	auto b = bytes_of(md);
	out.insert(out.end(), b.begin(), b.end());
	out.insert(out.end(), data.begin(), data.end());
	return out;
}

std::vector<uint8_t> slice_message(const SliceHeader & sh, std::span<const uint8_t> data)
{
	std::vector<uint8_t> out{tag_slice};
	auto b = bytes_of(sh);
	out.insert(out.end(), b.begin(), b.end());
	out.insert(out.end(), data.begin(), data.end());
	return out;
}

namespace
{
template <typename T>
T get(std::span<const uint8_t> b, size_t off)
{
	T v;
	memcpy(&v, b.data() + off, sizeof v);
	return v;
}
template <typename T>
void put(std::vector<uint8_t> & b, size_t off, const T & v)
{
	memcpy(b.data() + off, &v, sizeof v);
}
Quat get_quat(std::span<const uint8_t> b, size_t off)
{
	return {get<float>(b, off), get<float>(b, off + 4), get<float>(b, off + 8), get<float>(b, off + 12)};
}
Vec3 get_vec(std::span<const uint8_t> b, size_t off)
{
	return {get<float>(b, off), get<float>(b, off + 4), get<float>(b, off + 8)};
}
void put_quat(std::vector<uint8_t> & b, size_t off, const Quat & q)
{
	float v[4] = {q.x, q.y, q.z, q.w};
	memcpy(b.data() + off, v, sizeof v);
}
void put_vec(std::vector<uint8_t> & b, size_t off, const Vec3 & p)
{
	float v[3] = {p.x, p.y, p.z};
	memcpy(b.data() + off, v, sizeof v);
}
} // namespace

std::optional<TrackingSample> decode_tracking(std::span<const uint8_t> b)
{
	if (b.size() < frame_data_base)
		return std::nullopt;
	TrackingSample s;
	s.size = b.size();
	s.frame_index = get<int32_t>(b, fd_off::frame_index);
	s.latency_s = get<float>(b, fd_off::latency);
	s.floor_height = get<float>(b, fd_off::floor_height);
	for (int i = 0; i < 2; ++i)
	{
		size_t p = i ? fd_off::right_pointer : fd_off::left_pointer;
		auto & dst = s.desktop.pointer[size_t(i)];
		dst.active = b[p] != 0;
		dst.overlay_active = b[p + 1] != 0;
		dst.left_down = b[p + 2] != 0;
		dst.right_down = b[p + 3] != 0;
		dst.middle_down = b[p + 4] != 0;
		dst.x = get<int16_t>(b, p + 6);
		dst.y = get<int16_t>(b, p + 8);
	}
	for (size_t i = 0; i < 8; ++i)
	{
		size_t k = fd_off::keyboard + i * 3;
		s.desktop.keys[i].scan_code = get<uint16_t>(b, k);
		s.desktop.keys[i].state = b[k + 2];
	}
	{
		size_t ms = fd_off::mouse;
		auto & dst = s.desktop.mouse;
		dst.active = b[ms] != 0;
		dst.left = b[ms + 1] != 0;
		dst.middle = b[ms + 2] != 0;
		dst.right = b[ms + 3] != 0;
		dst.x1 = b[ms + 4] != 0;
		dst.x2 = b[ms + 5] != 0;
		dst.x = get<float>(b, ms + 8);
		dst.y = get<float>(b, ms + 12);
		dst.scroll_x = int8_t(b[ms + 16]);
		dst.scroll_y = int8_t(b[ms + 17]);
	}
	// RawGamepadState is separate from RawControllerState in VD desktop mode.
	s.gamepad_y[0] = get<int16_t>(b, fd_off::gamepad + 6);
	s.gamepad_y[1] = get<int16_t>(b, fd_off::gamepad + 10);
	size_t c = fd_off::controller;
	s.input.buttons = get<uint16_t>(b, c);
	s.input.touches = get<uint16_t>(b, c + 2);
	s.input.trigger[0] = b[c + 4];
	s.input.trigger[1] = b[c + 5];
	s.input.grip[0] = b[c + 6];
	s.input.grip[1] = b[c + 7];
	s.input.thumb_x[0] = get<int16_t>(b, c + 8);
	s.input.thumb_y[0] = get<int16_t>(b, c + 10);
	s.input.thumb_x[1] = get<int16_t>(b, c + 12);
	s.input.thumb_y[1] = get<int16_t>(b, c + 14);
	s.lock_states = b[fd_off::lock_states];
	s.desktop.lock_states = s.lock_states;
	size_t h = fd_off::head;
	s.head.orientation = get_quat(b, h);
	s.head.position = get_vec(b, h + 16);
	s.head.velocity = get_vec(b, h + 28);
	s.head.angular_velocity = get_vec(b, h + 40);
	s.head.tracked = b[h + 52] != 0;
	s.head.mounted = b[h + 53] != 0;
	s.head.battery = int8_t(b[h + 54]);
	for (int i = 0; i < 2; ++i)
	{
		size_t o = i ? fd_off::right_controller : fd_off::left_controller;
		auto & p = s.controller[i];
		p.orientation = get_quat(b, o);
		p.position = get_vec(b, o + 16);
		p.velocity = get_vec(b, o + 28);
		p.acceleration = get_vec(b, o + 40);
		p.angular_velocity = get_vec(b, o + 52);
		p.tracked = b[o + 64];
		p.battery = int8_t(b[o + 65]);

		// VD HandsState: active flags, two 26-joint arrays, two aligned aim states.
		// Only use hand data for the hand currently driving this controller slot.
		constexpr size_t joints = frame_data_base + 4, joint_stride = 56;
		constexpr size_t hand_bytes = TrackingSample::joint_count * joint_stride;
		constexpr size_t aims = (joints + 2 * hand_bytes + 7) & ~size_t(7);
		static_assert(aims + 2 * 56 == frame_data_hands);
		if (b.size() >= frame_data_hands && b[frame_data_base + i] &&
		    ((p.tracked & controller_hand_tracked) || !(p.tracked & controller_tracked)))
		{
			auto read_pose = [&](size_t offset) -> std::optional<TrackingSample::HandPose> {
				const Quat q = get_quat(b, offset);
				const Vec3 pos = get_vec(b, offset + 16);
				if (!valid_pose(q, pos) || (!pos.x && !pos.y && !pos.z))
					return std::nullopt;
				return TrackingSample::HandPose{norm_quat(q), pos};
			};
			// VD FingerJointStateArray is 1456 bytes per hand. Keep the original
			// OpenXR joint order, starting with palm and wrist. Never compact gaps.
			for (size_t j = 0; j < TrackingSample::joint_count; ++j)
			{
				auto joint = read_pose(joints + i * hand_bytes + j * joint_stride);
				if (!joint) break;
				s.joints[i][j] = *joint;
				++s.valid_joints[i];
			}
			const size_t aim = aims + i * 56;
			if (get<uint64_t>(b, aim) & 2) // XR_HAND_TRACKING_AIM_VALID_BIT_FB
				s.hand_aim[i] = read_pose(aim + 8);
		}
	}
	return s;
}

std::vector<uint8_t> encode_tracking(const TrackingSample & s, size_t size)
{
	std::vector<uint8_t> b(std::max(size, frame_data_base));
	put(b, fd_off::frame_index, s.frame_index);
	put(b, fd_off::latency, s.latency_s);
	put(b, fd_off::floor_height, s.floor_height);
	for (int i = 0; i < 2; ++i)
	{
		size_t p = i ? fd_off::right_pointer : fd_off::left_pointer;
		const auto & src = s.desktop.pointer[size_t(i)];
		b[p] = src.active ? 1 : 0;
		b[p + 1] = src.overlay_active ? 1 : 0;
		b[p + 2] = src.left_down ? 1 : 0;
		b[p + 3] = src.right_down ? 1 : 0;
		b[p + 4] = src.middle_down ? 1 : 0;
		put(b, p + 6, src.x);
		put(b, p + 8, src.y);
	}
	for (size_t i = 0; i < 8; ++i)
	{
		size_t k = fd_off::keyboard + i * 3;
		put(b, k, s.desktop.keys[i].scan_code);
		b[k + 2] = s.desktop.keys[i].state;
	}
	{
		size_t ms = fd_off::mouse;
		const auto & src = s.desktop.mouse;
		b[ms] = src.active ? 1 : 0;
		b[ms + 1] = src.left ? 1 : 0;
		b[ms + 2] = src.middle ? 1 : 0;
		b[ms + 3] = src.right ? 1 : 0;
		b[ms + 4] = src.x1 ? 1 : 0;
		b[ms + 5] = src.x2 ? 1 : 0;
		put(b, ms + 8, src.x);
		put(b, ms + 12, src.y);
		b[ms + 16] = uint8_t(src.scroll_x);
		b[ms + 17] = uint8_t(src.scroll_y);
	}
	put(b, fd_off::gamepad + 6, s.gamepad_y[0]);
	put(b, fd_off::gamepad + 10, s.gamepad_y[1]);
	size_t c = fd_off::controller;
	put(b, c, s.input.buttons);
	put(b, c + 2, s.input.touches);
	b[c + 4] = s.input.trigger[0];
	b[c + 5] = s.input.trigger[1];
	b[c + 6] = s.input.grip[0];
	b[c + 7] = s.input.grip[1];
	put(b, c + 8, s.input.thumb_x[0]);
	put(b, c + 10, s.input.thumb_y[0]);
	put(b, c + 12, s.input.thumb_x[1]);
	put(b, c + 14, s.input.thumb_y[1]);
	b[fd_off::lock_states] = s.lock_states ? s.lock_states : s.desktop.lock_states;
	size_t h = fd_off::head;
	put_quat(b, h, s.head.orientation);
	put_vec(b, h + 16, s.head.position);
	put_vec(b, h + 28, s.head.velocity);
	put_vec(b, h + 40, s.head.angular_velocity);
	b[h + 52] = s.head.tracked;
	b[h + 53] = s.head.mounted;
	b[h + 54] = uint8_t(s.head.battery);
	for (int i = 0; i < 2; ++i)
	{
		size_t o = i ? fd_off::right_controller : fd_off::left_controller;
		auto & p = s.controller[i];
		put_quat(b, o, p.orientation);
		put_vec(b, o + 16, p.position);
		put_vec(b, o + 28, p.velocity);
		put_vec(b, o + 40, p.acceleration);
		put_vec(b, o + 52, p.angular_velocity);
		b[o + 64] = p.tracked;
		b[o + 65] = uint8_t(p.battery);
	}
	return b;
}

std::vector<uint8_t> games_payload(std::span<const GameEntry> games)
{
	size_t n = std::min<size_t>(games.size(), 0x7fff);
	std::vector<uint8_t> out{uint8_t(n >> 8), uint8_t(n)};
	for (size_t i = 0; i < n; ++i)
	{
		out.push_back(uint8_t(games[i].platform));
		for (int b = 7; b >= 0; --b)
			out.push_back(uint8_t(games[i].id >> (8 * b)));
		out.push_back(games[i].running ? 1 : 0);
	}
	return out;
}

std::optional<GameEntry> parse_game_id(std::span<const uint8_t> b)
{
	if (b.size() < 9)
		return std::nullopt;
	GameEntry e{.platform = GamePlatform(b[0])};
	for (int i = 1; i < 9; ++i)
		e.id = e.id << 8 | b[i];
	return e;
}

std::vector<uint8_t> game_id_payload(GamePlatform p, uint64_t id)
{
	std::vector<uint8_t> out{uint8_t(p)};
	for (int b = 7; b >= 0; --b)
		out.push_back(uint8_t(id >> (8 * b)));
	return out;
}

std::optional<std::vector<GameEntry>> parse_games(std::span<const uint8_t> b)
{
	if (b.size() < 2)
		return std::nullopt;
	size_t n = size_t(b[0]) << 8 | b[1];
	if (b.size() != 2 + n * games_entry_size)
		return std::nullopt;
	std::vector<GameEntry> out;
	out.reserve(n);
	for (size_t i = 0; i < n; ++i)
	{
		auto e = parse_game_id(b.subspan(2 + i * games_entry_size, 9));
		if (not e)
			return std::nullopt;
		e->running = b[2 + i * games_entry_size + 9] != 0;
		out.push_back(*e);
	}
	return out;
}

FovPort to_fov_port(const FovRad & f)
{
	return {std::tan(f.up), std::tan(-f.down), std::tan(-f.left), std::tan(f.right)};
}

Quat norm_quat(Quat q)
{
	float n = std::sqrt(q.x * q.x + q.y * q.y + q.z * q.z + q.w * q.w);
	if (not std::isfinite(n) or n < 1e-6f)
		return {0, 0, 0, 1};
	float inv = 1.0f / n;
	return {q.x * inv, q.y * inv, q.z * inv, q.w * inv};
}

bool valid_pose(Quat q, Vec3 p)
{
	float n2 = q.x * q.x + q.y * q.y + q.z * q.z + q.w * q.w;
	return std::isfinite(n2) and n2 >= 0.25f and n2 <= 4.0f and
	       std::isfinite(p.x) and std::isfinite(p.y) and std::isfinite(p.z);
}

Vec3 rotate_vec(Quat q, Vec3 v)
{
	float tx = 2.0f * (q.y * v.z - q.z * v.y);
	float ty = 2.0f * (q.z * v.x - q.x * v.z);
	float tz = 2.0f * (q.x * v.y - q.y * v.x);
	return {
	        v.x + q.w * tx + (q.y * tz - q.z * ty),
	        v.y + q.w * ty + (q.z * tx - q.x * tz),
	        v.z + q.w * tz + (q.x * ty - q.y * tx),
	};
}

void build_view_matrix(Quat orient, Vec3 pos, float out[16])
{
	Quat q = norm_quat(orient);
	float x = q.x, y = q.y, z = q.z, w = q.w;
	float r[9] = {
	        1.0f - 2.0f * (y * y + z * z), 2.0f * (x * y + z * w),        2.0f * (x * z - y * w),
	        2.0f * (x * y - z * w),        1.0f - 2.0f * (x * x + z * z), 2.0f * (y * z + x * w),
	        2.0f * (x * z + y * w),        2.0f * (y * z - x * w),        1.0f - 2.0f * (x * x + y * y),
	};
	std::memset(out, 0, sizeof(float) * 16);
	out[0] = r[0]; out[4] = r[1]; out[8]  = r[2];
	out[1] = r[3]; out[5] = r[4]; out[9]  = r[5];
	out[2] = r[6]; out[6] = r[7]; out[10] = r[8];
	out[12] = -(out[0] * pos.x + out[4] * pos.y + out[8] * pos.z);
	out[13] = -(out[1] * pos.x + out[5] * pos.y + out[9] * pos.z);
	out[14] = -(out[2] * pos.x + out[6] * pos.y + out[10] * pos.z);
	out[15] = 1.0f;
}

void build_proj_matrix(FovRad fov, float out[16])
{
	float l = std::tan(fov.left);
	float r = std::tan(fov.right);
	float d = std::tan(fov.down);
	float u = std::tan(fov.up);
	constexpr float n = 0.05f, f = 100.0f;
	std::memset(out, 0, sizeof(float) * 16);
	out[0] = 2.0f / (r - l);
	out[5] = 2.0f / (u - d);
	out[8] = (r + l) / (r - l);
	out[9] = (u + d) / (u - d);
	out[10] = -(f + n) / (f - n);
	out[11] = -1.0f;
	out[14] = -2.0f * f * n / (f - n);
}

namespace
{
size_t format_f32(char * out, float v)
{
	if (not std::isfinite(v) or v == 0.0f)
	{
		out[0] = '0';
		return 1;
	}
	if (v == 1.0f)
	{
		out[0] = '1';
		return 1;
	}
	if (v == -1.0f)
	{
		out[0] = '-';
		out[1] = '1';
		return 2;
	}
	double vd = double(v);
	if (std::abs(vd) >= 1e9)
	{
		int n = std::snprintf(out, 32, "%.5f", vd);
		return n > 0 ? size_t(n) : 0;
	}
	int64_t scaled = int64_t(std::llround(vd * 100000.0));
	if (scaled == 0)
	{
		out[0] = '0';
		return 1;
	}
	bool neg = scaled < 0;
	uint64_t u = neg ? uint64_t(-scaled) : uint64_t(scaled);
	uint64_t ipart = u / 100000;
	uint32_t fpart = uint32_t(u % 100000);
	char buf[32];
	char * p = buf + sizeof(buf);
	if (fpart != 0)
	{
		for (int d = 0; d < 5; ++d)
		{
			*--p = char('0' + (fpart % 10));
			fpart /= 10;
		}
		*--p = '.';
	}
	do
	{
		*--p = char('0' + (ipart % 10));
		ipart /= 10;
	} while (ipart != 0);
	if (neg)
		*--p = '-';
	size_t len = size_t((buf + sizeof(buf)) - p);
	std::memcpy(out, p, len);
	return len;
}

void append_f32(std::string & s, float v)
{
	char buf[32];
	size_t len = format_f32(buf, v);
	s.append(buf, len);
}

void append_u32(std::string & s, uint32_t v)
{
	char buf[16];
	char * p = buf + sizeof(buf);
	do
	{
		*--p = char('0' + (v % 10));
		v /= 10;
	} while (v != 0);
	s.append(p, size_t((buf + sizeof(buf)) - p));
}

void append_i32(std::string & s, int32_t v)
{
	if (v < 0)
	{
		s.push_back('-');
		append_u32(s, uint32_t(-(int64_t(v))));
		return;
	}
	append_u32(s, uint32_t(v));
}

bool fov_equal(const std::array<FovRad, 2> & a, const std::array<FovRad, 2> & b)
{
	for (int i = 0; i < 2; ++i)
	{
		if (a[i].left != b[i].left or a[i].right != b[i].right or a[i].up != b[i].up or a[i].down != b[i].down)
			return false;
	}
	return true;
}

void ensure_fov_cache(FovJsonCache & cache, const std::array<FovRad, 2> & fov)
{
	if (cache.valid and fov_equal(cache.fov, fov))
		return;
	cache.fov = fov;
	cache.valid = true;
	float pmat[16];
	for (int e = 0; e < 2; ++e)
	{
		build_proj_matrix(fov[e], pmat);
		auto & ps = cache.proj_prefix[e];
		ps.clear();
		ps.reserve(192);
		ps.append("{\"P\":[");
		for (int i = 0; i < 16; ++i)
		{
			if (i > 0)
				ps.push_back(',');
			append_f32(ps, pmat[i]);
		}
		ps.append("],\"V\":[");

		auto & ts = cache.fov_tans[e];
		ts.clear();
		ts.reserve(64);
		ts.push_back(','); append_f32(ts, std::tan(fov[e].left));
		ts.push_back(','); append_f32(ts, std::tan(fov[e].right));
		ts.push_back(','); append_f32(ts, std::tan(fov[e].down));
		ts.push_back(','); append_f32(ts, std::tan(fov[e].up));
	}
}

size_t find_start_code(const uint8_t * data, size_t size, size_t from, size_t & sc_len)
{
	size_t i = from;
	while (i + 3 <= size)
	{
		const void * z = std::memchr(data + i, 0, size - i - 2);
		if (not z)
			break;
		size_t pos = size_t(static_cast<const uint8_t *>(z) - data);
		if (data[pos + 1] == 0)
		{
			if (data[pos + 2] == 1)
			{
				sc_len = 3;
				return pos;
			}
			if (pos + 4 <= size and data[pos + 2] == 0 and data[pos + 3] == 1)
			{
				sc_len = 4;
				return pos;
			}
			i = (data[pos + 2] != 0) ? (pos + 3) : (pos + 1);
		}
		else
		{
			i = pos + 2;
		}
	}
	sc_len = 0;
	return size;
}
} // namespace

void StageOrigin::observe(const TrackingSample & sample)
{
	if (resolved || !sample.head.tracked || !valid_pose(sample.head.orientation, sample.head.position))
		return;
	// Some sessions already supply stage coordinates. For eye-relative poses,
	// accept only a plausible floor distance, never a per-frame height clamp.
	const float y = sample.head.position.y;
	const float floor = std::abs(sample.floor_height);
	if (y > 0.65f)
		resolved = true;
	else if (std::abs(y) <= 0.65f && floor >= 0.7f && floor <= 2.4f)
	{
		lift = floor;
		resolved = true;
	}
}

// VD EyeState follows the body joints. Two validity bytes and padding precede
// two 28-byte poses (xyzw, xyz), then two confidences. FaceState follows
// with validity, eye-following validity, padding, 70 weights and 2 confidences.
// Copy only the fields consumed by VRCFaceTrackingOSC, never the raw frame.
bool build_face_packet(std::span<const uint8_t> frame, std::vector<uint8_t> & packet)
{
	packet.clear();
	if (frame.size() != frame_data_eye && frame.size() != frame_data_face)
		return false;
	constexpr size_t eye = frame_data_body, face = frame_data_eye;
	static_assert(face - eye == 4 + 2 * 28 + 8);
	static_assert(frame_data_face - face == 4 + 70 * 4 + 8);
	const bool expressions = frame.size() == frame_data_face && frame[face] == 1;
	packet.resize(44 + (expressions ? 70 * 4 : 0), 0);
	packet[0] = 0x0c;
	auto unit = [](float x) { return std::isfinite(x) ? std::clamp(x, 0.f, 1.f) : 0.f; };
	for (size_t i = 0; i < 2; ++i)
	{
		Quat q = get_quat(frame, eye + 4 + 28 * i);
		if (frame[eye + i] == 1 && valid_pose(q, {}))
		{
			packet[1] |= uint8_t(1u << i);
			put_quat(packet, 4 + 16 * i, norm_quat(q));
			put(packet, 36 + 4 * i, unit(get<float>(frame, eye + 60 + 4 * i)));
		}
		else
			put_quat(packet, 4 + 16 * i, Quat{});
	}
	if (expressions)
	{
		packet[1] |= 4;
		packet[2] = 70;
		for (size_t i = 0; i < 70; ++i)
			put(packet, 44 + 4 * i, unit(get<float>(frame, face + 4 + 4 * i)));
	}
	if (packet[1]) return true;
	packet.clear();
	return false;
}

void build_pose_json(uint32_t seq, const TrackingSample & t, float ipd, const std::array<FovRad, 2> & fov,
					 std::array<EyePose, 2> & eyes_out, std::string & scratch, FovJsonCache * fov_cache, float stage_lift, bool use_touch)
{
	FovJsonCache local_cache;
	FovJsonCache & cache = fov_cache ? *fov_cache : local_cache;
	ensure_fov_cache(cache, fov);

	bool head_ok = valid_pose(t.head.orientation, t.head.position);
	Quat hq = head_ok ? norm_quat(t.head.orientation) : Quat{0, 0, 0, 1};
	Vec3 hp = head_ok ? t.head.position : Vec3{0, 1.5f, 0};
	// eyes_out goes back to VD for reprojection in its original tracking space.
	// Only the game and lobby receive the floor-relative coordinates.
	const float lift = head_ok ? stage_lift : 0.f;
	float half_ipd = std::clamp(ipd * 0.5f, 0.025f, 0.042f);
	for (int e = 0; e < 2; ++e)
	{
		Vec3 off = rotate_vec(hq, {e == 0 ? -half_ipd : half_ipd, 0.0f, 0.0f});
		eyes_out[e] = {hq, {hp.x + off.x, hp.y + off.y, hp.z + off.z}};
	}

	scratch.clear();
	scratch.reserve(4096);
	scratch.append("{\"type\":\"pose\",\"id\":");
	append_u32(scratch, seq);
	scratch.append(",\"views\":[");

	float vmat[16];
	for (int e = 0; e < 2; ++e)
	{
		if (e == 1)
			scratch.push_back(',');
		auto stage_eye = eyes_out[e].position;
		stage_eye.y += lift;
		build_view_matrix(eyes_out[e].orientation, stage_eye, vmat);
		scratch.append(cache.proj_prefix[e]);
		for (int i = 0; i < 16; ++i)
		{
			if (i > 0)
				scratch.push_back(',');
			append_f32(scratch, vmat[i]);
		}
		scratch.append("]}");
	}

	scratch.append("],\"xr\":[1");
	for (int e = 0; e < 2; ++e)
	{
		scratch.push_back(','); append_f32(scratch, eyes_out[e].position.x);
		scratch.push_back(','); append_f32(scratch, eyes_out[e].position.y + lift);
		scratch.push_back(','); append_f32(scratch, eyes_out[e].position.z);
		scratch.push_back(','); append_f32(scratch, eyes_out[e].orientation.x);
		scratch.push_back(','); append_f32(scratch, eyes_out[e].orientation.y);
		scratch.push_back(','); append_f32(scratch, eyes_out[e].orientation.z);
		scratch.push_back(','); append_f32(scratch, eyes_out[e].orientation.w);
		scratch.append(cache.fov_tans[e]);
	}

	auto append_bit = [&](bool on) { scratch.append(on ? ",1" : ",0", 2); };
	for (int h = 0; h < 2; ++h)
	{
		const auto & cp = t.controller[h];
		const bool has_pose = (cp.tracked & (controller_tracked | controller_hand_tracked)) &&
		                      valid_pose(cp.orientation, cp.position);
		bool trk = has_pose || t.valid_joints[h] || t.hand_aim[h];
		if (not trk)
		{
			static constexpr char kUntracked27[] = ",0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0";
			scratch.append(kUntracked27, sizeof(kUntracked27) - 1);
			continue;
		}
		bool r = (h == 1);
		const auto * aim = t.hand_aim[h] ? &*t.hand_aim[h] : nullptr;
		if (!aim && !has_pose) aim = &t.joints[h][0];
		Quat cq = aim ? aim->orientation : norm_quat(cp.orientation);
		Vec3 cpos = aim ? aim->position : cp.position;
		scratch.append(",1", 2);
		cpos.y += stage_lift;
		auto append_pose = [&](Vec3 pos, Quat orientation) {
			for (float value : {pos.x, pos.y, pos.z, orientation.x, orientation.y, orientation.z, orientation.w})
			{
				scratch.push_back(',');
				append_f32(scratch, value);
			}
		};
		if (t.valid_joints[h])
		{
			// VRMin gGripPose: turn the palm basis around local Z so +Y faces
			// the thumb, then move 2 cm inward along the original palm normal.
			const auto & palm = t.joints[h][0];
			const Quat q = palm.orientation;
			constexpr float w = 0.70710678f;
			const float z = h == 0 ? -w : w;
			const Vec3 d = rotate_vec(q, {0, -0.02f, 0});
			const auto & p = palm.position;
			append_pose({p.x+d.x, p.y+d.y+stage_lift, p.z+d.z},
			            {q.x*w + q.y*z, q.y*w - q.x*z, q.z*w + q.w*z, q.w*w - q.z*z});
		}
		// Treat VD's single tracked Touch pose as aim. VRmin sends grip first, then aim.
		// SteamVR resources/rendermodels/oculus_quest_pro_controller_{left,right}:
		// worldGrip = worldAim * inverse(modelAim) * modelGrip. Mirrored X origins cancel.
		else if (use_touch && !aim && !(cp.tracked & controller_hand_tracked))
		{
			constexpr float halfRad = 3.14159265359f / 360.f;
			constexpr float aimX = -39.4f, gripX = 20.6f;
			static const Quat inverseAim{std::sin(-aimX * halfRad), 0, 0, std::cos(-aimX * halfRad)};
			static const Vec3 delta = rotate_vec(inverseAim, {0, -0.00182941f - (-0.03894766f), 0.1019482f - 0.00949694f});
			static const float s = std::sin((gripX - aimX) * halfRad), c = std::cos((gripX - aimX) * halfRad);
			const Vec3 d = rotate_vec(cq, delta);
			append_pose({cpos.x + d.x, cpos.y + d.y, cpos.z + d.z},
			            {cq.x*c + cq.w*s, cq.y*c + cq.z*s, cq.z*c - cq.y*s, cq.w*c - cq.x*s});
		}
		else
			append_pose(cpos, cq);
		append_pose(cpos, cq);

		const auto & in = t.input;
		scratch.push_back(','); append_f32(scratch, in.trigger[h] / 255.0f);
		scratch.push_back(','); append_f32(scratch, in.grip[h] / 255.0f);
		scratch.push_back(','); append_f32(scratch, std::clamp(in.thumb_x[h] / 32767.0f, -1.0f, 1.0f));
		scratch.push_back(','); append_f32(scratch, std::clamp(in.thumb_y[h] / 32767.0f, -1.0f, 1.0f));
		append_bit((in.buttons & (r ? button_right_thumb : button_left_thumb)) != 0);
		append_bit((in.buttons & (r ? button_a : button_x)) != 0);
		append_bit((in.buttons & (r ? button_b : button_y)) != 0);
		append_bit((in.touches & (r ? touch_right_trigger : touch_left_trigger)) != 0);
		append_bit((in.touches & (r ? touch_right_thumb : touch_left_thumb)) != 0);
		append_bit((in.touches & (r ? touch_a : touch_x)) != 0);
		append_bit((in.touches & (r ? touch_b : touch_y)) != 0);
		append_bit(h == 0 and (in.buttons & button_enter) != 0);
	}
	scratch.push_back(']');
	// VRMin sends absolute stage-space joint poses alongside the 77 XR values.
	// The grip basis conversion belongs to the emulated controller only.
	for (int h = 0; h < 2; ++h)
	{
		if (t.valid_joints[h] != TrackingSample::joint_count) continue;
		scratch.append(h ? ",\"hj1\":[" : ",\"hj0\":[");
		bool first = true;
		for (const auto & joint : t.joints[h])
		{
			const auto & p = joint.position;
			const auto & q = joint.orientation;
			for (float value : {p.x, p.y + stage_lift, p.z, q.x, q.y, q.z, q.w})
			{
				if (!first) scratch.push_back(',');
				append_f32(scratch, value);
				first = false;
			}
		}
		scratch.push_back(']');
	}
	scratch.push_back('}');
}

int DesktopStickScroll::pixels(const TrackingSample & sample, int64_t now)
{
	// Integrate stick deflection over time, independent of headset refresh rate.
	auto strongest = [](const int16_t (&y)[2]) {
		return std::abs(int(y[0])) > std::abs(int(y[1])) ? int(y[0]) : int(y[1]);
	};
	constexpr double dead_zone = 0.18;
	int axis = strongest(sample.input.thumb_y);
	// Only use the alternate axes with a live VD desktop pointer. Leave ordinary
	// gamepad input alone when using the Mac mouse or playing a game.
	if (std::abs(axis) <= dead_zone * 32767 &&
	    (sample.desktop.pointer[0].active || sample.desktop.pointer[1].active))
		axis = strongest(sample.gamepad_y);
	const auto & mouse = sample.desktop.mouse;
	const double strength = std::min(1.0, std::abs(axis) / 32767.0);
	const int64_t dt = now - last_ns;
	last_ns = now;
	if (strength <= dead_zone || mouse.scroll_y || dt <= 0 || dt > 100000000)
	{
		remainder = 0;
		return 0;
	}
	const double travel = (strength - dead_zone) / (1 - dead_zone);
	if (remainder * axis < 0) remainder = 0;
	remainder += std::copysign(500.0 * travel * (0.25 + 0.75 * travel) * dt / 1e9, axis);
	const int delta = int(remainder);
	remainder -= delta;
	return delta;
}

bool build_desktop_input_json(const DesktopInputState & cur, const DesktopInputState & prev,
                              std::string & out, int scroll_pixels)
{
	bool p_emit[2] = {not(cur.pointer[0] == prev.pointer[0]), not(cur.pointer[1] == prev.pointer[1])};
	// Wheel deltas are independent of mouse motion. Consecutive identical
	// deltas are separate events, including when pointing with a controller.
	bool m_motion = cur.mouse.scroll_x != 0 || cur.mouse.scroll_y != 0 ||
	                (cur.mouse.active && ((std::isfinite(cur.mouse.x) && cur.mouse.x != 0.0f) ||
	                                      (std::isfinite(cur.mouse.y) && cur.mouse.y != 0.0f)));
	bool m_emit = m_motion or not(cur.mouse == prev.mouse);
	bool k_pressed = false;
	for (const auto & k: cur.keys)
	{
		if (k.scan_code != 0 and (k.state & key_pressed) != 0)
		{
			k_pressed = true;
			break;
		}
	}
	bool k_emit = k_pressed or not(cur.keys == prev.keys);
	bool locks_emit = (cur.lock_states != prev.lock_states);
	if (!scroll_pixels and not p_emit[0] and not p_emit[1] and not m_emit and not k_emit and not locks_emit)
		return false;

	out.clear();
	out.reserve(256);
	out.append("{\"type\":\"vd_input\"");
	if (scroll_pixels)
	{
		out.append(",\"scrollY\":");
		append_i32(out, scroll_pixels);
	}
	for (int i = 0; i < 2; ++i)
	{
		if (not p_emit[size_t(i)])
			continue;
		const auto & p = cur.pointer[size_t(i)];
		out.append(i == 0 ? ",\"p0\":[" : ",\"p1\":[");
		out.push_back(p.active ? '1' : '0');
		out.push_back(','); out.push_back(p.overlay_active ? '1' : '0');
		out.push_back(','); out.push_back(p.left_down ? '1' : '0');
		out.push_back(','); out.push_back(p.right_down ? '1' : '0');
		out.push_back(','); out.push_back(p.middle_down ? '1' : '0');
		out.push_back(','); append_i32(out, int32_t(p.x));
		out.push_back(','); append_i32(out, int32_t(p.y));
		out.push_back(']');
	}
	if (m_emit)
	{
		const auto & m = cur.mouse;
		out.append(",\"m\":[");
		out.push_back(m.active ? '1' : '0');
		out.push_back(','); out.push_back(m.left ? '1' : '0');
		out.push_back(','); out.push_back(m.middle ? '1' : '0');
		out.push_back(','); out.push_back(m.right ? '1' : '0');
		out.push_back(','); out.push_back(m.x1 ? '1' : '0');
		out.push_back(','); out.push_back(m.x2 ? '1' : '0');
		out.push_back(','); append_f32(out, std::isfinite(m.x) ? m.x : 0.0f);
		out.push_back(','); append_f32(out, std::isfinite(m.y) ? m.y : 0.0f);
		out.push_back(','); append_i32(out, int32_t(m.scroll_x));
		out.push_back(','); append_i32(out, int32_t(m.scroll_y));
		out.push_back(']');
	}
	if (k_emit)
	{
		out.append(",\"k\":[");
		bool first = true;
		for (const auto & k: cur.keys)
		{
			if (k.scan_code == 0 or k.state == 0)
				continue;
			if (not first)
				out.push_back(',');
			first = false;
			out.push_back('[');
			append_u32(out, uint32_t(k.scan_code));
			out.push_back(',');
			append_u32(out, uint32_t(k.state));
			out.push_back(']');
		}
		out.push_back(']');
	}
	if (locks_emit)
	{
		out.append(",\"locks\":");
		append_u32(out, uint32_t(cur.lock_states));
	}
	out.push_back('}');
	return true;
}

void annexb_to_avcc(std::span<const uint8_t> annexb, std::vector<uint8_t> & out)
{
	out.clear();
	out.reserve(annexb.size() + 64);
	const uint8_t * data = annexb.data();
	const size_t size = annexb.size();
	size_t sc = 0;
	size_t i = find_start_code(data, size, 0, sc);
	while (i < size)
	{
		size_t body = i + sc;
		size_t next_sc = 0;
		size_t end = find_start_code(data, size, body, next_sc);
		uint32_t nlen = uint32_t(end - body);
		if (nlen > 0)
		{
			size_t old_sz = out.size();
			out.resize(old_sz + 4 + nlen);
			uint8_t * dst = out.data() + old_sz;
			dst[0] = uint8_t(nlen >> 24);
			dst[1] = uint8_t(nlen >> 16);
			dst[2] = uint8_t(nlen >> 8);
			dst[3] = uint8_t(nlen);
			std::memcpy(dst + 4, data + body, nlen);
		}
		i = end;
		sc = next_sc;
	}
}
} // namespace obelisk::vd
