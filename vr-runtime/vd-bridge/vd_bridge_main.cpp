// SPDX-License-Identifier: GPL-3.0-or-later
// ObeliskVDBridge — zero-OpenSSL native Virtual Desktop LAN host bridge for Obelisk FX.
// IPC framing matches ObeliskALVRBridge (4B BE len + 1B tag + payload):
//   In  (renderer -> bridge): 0x01 video [poseId:u32be][isIdr:u8][encMsX10:u16be][annexB]
//                             0x02 audio [rate:u32be][raw 48kHz stereo S16LE PCM]
//                             0x03 ctrl  JSON {"type":"disconnect"|"pair"|"haptic",...}
//   Out (bridge -> renderer): 0x10 quest msg (JSON {"type":"pose",...} or [0x0B][mic 48kHz mono PCM])
//                             0x11 status JSON

#include "third_party/lz4.h"
#define XXH_INLINE_ALL
#include "third_party/xxhash.h"
static_assert(XXH_VERSION_NUMBER >= 800, "XXH3 requires xxHash >= 0.8");

#include "vd_accounts.h"
#include "vd_assumptions.h"
#include "vd_channel.h"
#include "vd_crypto.h"
#include "vd_discovery.h"
#include "vd_settings.h"
#include "vd_streamer_key.h"
#include "vd_wire.h"

#include <arpa/inet.h>
#include <ifaddrs.h>
#include <net/if.h>
#include <net/if_dl.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <pthread/qos.h>
#include <signal.h>
#include <sys/qos.h>
#include <sys/socket.h>
#include <sys/uio.h>
#include <time.h>
#include <unistd.h>

#include <algorithm>
#include <array>
#include <atomic>
#include <cmath>
#include <condition_variable>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <filesystem>
#include <fstream>
#include <map>
#include <memory>
#include <mutex>
#include <optional>
#include <span>
#include <string>
#include <thread>
#include <vector>

namespace
{
using namespace obelisk::vd;

constexpr uint8_t TAG_VIDEO_IN = 0x01;
constexpr uint8_t TAG_AUDIO_IN = 0x02;
constexpr uint8_t TAG_CTRL_IN = 0x03;

constexpr uint8_t TAG_QUEST_MSG_OUT = 0x10;
constexpr uint8_t TAG_STATUS_OUT = 0x11;

inline int64_t now_ns()
{
	return int64_t(clock_gettime_nsec_np(CLOCK_UPTIME_RAW));
}

void set_rt_qos()
{
	pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
}

struct BridgeConfig
{
	uint16_t ipc_port = 9112;
	uint32_t eye_w = 1440;
	uint32_t eye_h = 1584;
	uint32_t fps = 72;
	uint32_t bitrate_bps = 80'000'000;
	bool prefer_hevc = true;
	bool pairing = false;
	bool encrypt_local = true;
	uint16_t control_port = default_control_port;
	uint16_t data_port = default_data_port;
	uint16_t video_port = default_video_port;
	uint16_t audio_port = default_audio_port;
	uint16_t discovery_port = default_discovery_port;
	std::filesystem::path accounts_file;
	std::filesystem::path streamer_app;
};

BridgeConfig parse_args(int argc, char ** argv)
{
	BridgeConfig c;
	for (int i = 1; i < argc; ++i)
	{
		std::string a = argv[i];
		auto next = [&](const char * opt) -> const char * {
			if (i + 1 >= argc)
			{
				fprintf(stderr, "[vd-bridge] missing argument for %s\n", opt);
				std::exit(2);
			}
			return argv[++i];
		};
		if (a == "--ipc-port")
			c.ipc_port = uint16_t(atoi(next("--ipc-port")));
		else if (a == "--eye-w")
			c.eye_w = uint32_t(std::clamp(atoi(next("--eye-w")), 256, 4096));
		else if (a == "--eye-h")
			c.eye_h = uint32_t(std::clamp(atoi(next("--eye-h")), 256, 4096));
		else if (a == "--fps")
			c.fps = uint32_t(std::clamp(atoi(next("--fps")), 36, 144));
		else if (a == "--mbps")
			c.bitrate_bps = uint32_t(std::clamp(atoi(next("--mbps")), 5, 200)) * 1'000'000u;
		else if (a == "--codec")
			c.prefer_hevc = std::string(next("--codec")) != "h264";
		else if (a == "--pair")
			c.pairing = true;
		else if (a == "--no-encrypt")
			c.encrypt_local = false;
		else if (a == "--control-port")
			c.control_port = uint16_t(atoi(next("--control-port")));
		else if (a == "--data-port")
			c.data_port = uint16_t(atoi(next("--data-port")));
		else if (a == "--video-port")
			c.video_port = uint16_t(atoi(next("--video-port")));
		else if (a == "--audio-port")
			c.audio_port = uint16_t(atoi(next("--audio-port")));
		else if (a == "--discovery-port")
			c.discovery_port = uint16_t(atoi(next("--discovery-port")));
		else if (a == "--accounts-file")
			c.accounts_file = next("--accounts-file");
		else if (a == "--streamer-app")
			c.streamer_app = next("--streamer-app");
	}
	return c;
}

std::string json_escape(std::string_view s)
{
	std::string out;
	out.reserve(s.size() + 4);
	for (char c: s)
	{
		if (c == '"' or c == '\\')
			out.push_back('\\');
		else if (uint8_t(c) < 0x20)
			continue;
		out.push_back(c);
	}
	return out;
}

struct FovRad
{
	float left = -0.85f, right = 0.85f, up = 0.85f, down = -0.85f;
};

constexpr std::array<FovRad, 2> kDefaultFov{
        FovRad{-0.96f, 0.82f, 0.87f, -0.96f},
        FovRad{-0.82f, 0.96f, 0.87f, -0.96f},
};

FovPort to_fov_port(const FovRad & f)
{
	return {std::tan(f.up), std::tan(-f.down), std::tan(-f.left), std::tan(f.right)};
}

std::optional<FovRad> from_fov_json(const std::optional<std::string> & raw)
{
	Settings o;
	if (not raw or not o.parse(*raw))
		return std::nullopt;
	auto up = o.number("UpTan"), down = o.number("DownTan"), left = o.number("LeftTan"), right = o.number("RightTan");
	if (not up or not down or not left or not right or *up <= 0 or *down <= 0 or *left <= 0 or *right <= 0)
		return std::nullopt;
	return FovRad{-float(std::atan(*left)), float(std::atan(*right)), float(std::atan(*up)), -float(std::atan(*down))};
}

std::string hmd_name(int32_t t)
{
	switch (HmdType(t))
	{
		case HmdType::quest: return "Oculus Quest";
		case HmdType::quest2: return "Oculus Quest 2";
		case HmdType::quest_pro: return "Meta Quest Pro";
		case HmdType::quest3: return "Meta Quest 3";
		case HmdType::quest3s: return "Meta Quest 3S";
	}
	return "Virtual Desktop Headset";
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
	// q * (v, 0) * conj(q)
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

void append_f32(std::string & s, float v)
{
	char buf[32];
	if (not std::isfinite(v))
		v = 0.0f;
	int n = std::snprintf(buf, sizeof buf, "%.5f", double(v));
	if (n > 0)
		s.append(buf, size_t(n));
}

std::string build_pose_json(uint32_t seq, const TrackingSample & t, float ipd, const std::array<FovRad, 2> & fov,
                            std::array<EyePose, 2> & eyes_out, std::string & scratch)
{
	Quat hq = valid_pose(t.head.orientation, t.head.position) ? norm_quat(t.head.orientation) : Quat{0, 0, 0, 1};
	Vec3 hp = valid_pose(t.head.orientation, t.head.position) ? t.head.position : Vec3{0, 1.5f, 0};
	float half_ipd = std::clamp(ipd * 0.5f, 0.025f, 0.042f);
	for (int e = 0; e < 2; ++e)
	{
		Vec3 off = rotate_vec(hq, {e == 0 ? -half_ipd : half_ipd, 0.0f, 0.0f});
		eyes_out[e] = {hq, {hp.x + off.x, hp.y + off.y, hp.z + off.z}};
	}

	scratch.clear();
	scratch.reserve(4096);
	char hdr[64];
	int hn = std::snprintf(hdr, sizeof hdr, "{\"type\":\"pose\",\"id\":%u,\"views\":[", seq);
	scratch.append(hdr, size_t(hn));

	float pmat[16], vmat[16];
	for (int e = 0; e < 2; ++e)
	{
		if (e == 1)
			scratch.push_back(',');
		build_proj_matrix(fov[e], pmat);
		build_view_matrix(eyes_out[e].orientation, eyes_out[e].position, vmat);
		scratch.append("{\"P\":[");
		for (int i = 0; i < 16; ++i)
		{
			if (i > 0)
				scratch.push_back(',');
			append_f32(scratch, pmat[i]);
		}
		scratch.append("],\"V\":[");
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
		scratch.push_back(','); append_f32(scratch, eyes_out[e].position.y);
		scratch.push_back(','); append_f32(scratch, eyes_out[e].position.z);
		scratch.push_back(','); append_f32(scratch, eyes_out[e].orientation.x);
		scratch.push_back(','); append_f32(scratch, eyes_out[e].orientation.y);
		scratch.push_back(','); append_f32(scratch, eyes_out[e].orientation.z);
		scratch.push_back(','); append_f32(scratch, eyes_out[e].orientation.w);
		scratch.push_back(','); append_f32(scratch, std::tan(fov[e].left));
		scratch.push_back(','); append_f32(scratch, std::tan(fov[e].right));
		scratch.push_back(','); append_f32(scratch, std::tan(fov[e].down));
		scratch.push_back(','); append_f32(scratch, std::tan(fov[e].up));
	}

	auto bit = [](uint16_t m, uint16_t b) { return (m & b) ? 1.0f : 0.0f; };
	for (int h = 0; h < 2; ++h)
	{
		const auto & cp = t.controller[h];
		bool trk = (cp.tracked & controller_tracked) != 0 and valid_pose(cp.orientation, cp.position);
		if (not trk)
		{
			for (int k = 0; k < 27; ++k)
				scratch.append(",0");
			continue;
		}
		bool r = (h == 1);
		Quat cq = norm_quat(cp.orientation);
		Vec3 cpos = cp.position;
		scratch.append(",1");
		for (int g = 0; g < 2; ++g)
		{
			scratch.push_back(','); append_f32(scratch, cpos.x);
			scratch.push_back(','); append_f32(scratch, cpos.y);
			scratch.push_back(','); append_f32(scratch, cpos.z);
			scratch.push_back(','); append_f32(scratch, cq.x);
			scratch.push_back(','); append_f32(scratch, cq.y);
			scratch.push_back(','); append_f32(scratch, cq.z);
			scratch.push_back(','); append_f32(scratch, cq.w);
		}
		const auto & in = t.input;
		scratch.push_back(','); append_f32(scratch, in.trigger[h] / 255.0f);
		scratch.push_back(','); append_f32(scratch, in.grip[h] / 255.0f);
		scratch.push_back(','); append_f32(scratch, std::clamp(in.thumb_x[h] / 32767.0f, -1.0f, 1.0f));
		scratch.push_back(','); append_f32(scratch, std::clamp(in.thumb_y[h] / 32767.0f, -1.0f, 1.0f));
		scratch.push_back(','); append_f32(scratch, bit(in.buttons, r ? button_right_thumb : button_left_thumb));
		scratch.push_back(','); append_f32(scratch, bit(in.buttons, r ? button_a : button_x));
		scratch.push_back(','); append_f32(scratch, bit(in.buttons, r ? button_b : button_y));
		scratch.push_back(','); append_f32(scratch, bit(in.touches, r ? touch_right_trigger : touch_left_trigger));
		scratch.push_back(','); append_f32(scratch, bit(in.touches, r ? touch_right_thumb : touch_left_thumb));
		scratch.push_back(','); append_f32(scratch, bit(in.touches, r ? touch_a : touch_x));
		scratch.push_back(','); append_f32(scratch, bit(in.touches, r ? touch_b : touch_y));
		scratch.push_back(','); append_f32(scratch, h == 0 ? bit(in.buttons, button_enter) : 0.0f);
	}
	scratch.append("]}");
	return scratch;
}

void annexb_to_avcc(std::span<const uint8_t> annexb, std::vector<uint8_t> & out)
{
	out.clear();
	out.reserve(annexb.size() + 64);
	auto is_start = [&](size_t i, size_t & sc_len) {
		if (i + 3 <= annexb.size() and annexb[i] == 0 and annexb[i + 1] == 0)
		{
			if (annexb[i + 2] == 1)
			{
				sc_len = 3;
				return true;
			}
			if (i + 4 <= annexb.size() and annexb[i + 2] == 0 and annexb[i + 3] == 1)
			{
				sc_len = 4;
				return true;
			}
		}
		return false;
	};
	size_t i = 0;
	while (i < annexb.size())
	{
		size_t sc = 0;
		if (not is_start(i, sc))
		{
			++i;
			continue;
		}
		size_t body = i + sc;
		size_t end = body;
		while (end < annexb.size())
		{
			size_t sc2 = 0;
			if (is_start(end, sc2))
				break;
			++end;
		}
		uint32_t nlen = uint32_t(end - body);
		if (nlen > 0)
		{
			uint8_t hdr[4] = {uint8_t(nlen >> 24), uint8_t(nlen >> 16), uint8_t(nlen >> 8), uint8_t(nlen)};
			out.insert(out.end(), hdr, hdr + 4);
			out.insert(out.end(), annexb.begin() + body, annexb.begin() + end);
		}
		i = end;
	}
}

std::string local_hostname()
{
	char b[256] = {};
	gethostname(b, sizeof b - 1);
	std::string s = b;
	if (auto dot = s.find('.'); dot != std::string::npos)
		s.resize(dot);
	return s.empty() ? "Mac" : s;
}

std::vector<NetAdapter> local_adapters()
{
	std::vector<NetAdapter> out;
	ifaddrs * list = nullptr;
	if (getifaddrs(&list) != 0)
		return out;
	std::map<std::string, std::string> mac;
	for (auto i = list; i; i = i->ifa_next)
	{
		if (i->ifa_addr and i->ifa_addr->sa_family == AF_LINK)
		{
			auto dl = (sockaddr_dl *)i->ifa_addr;
			if (dl->sdl_alen != 6)
				continue;
			auto b = (const uint8_t *)LLADDR(dl);
			char s[13];
			snprintf(s, sizeof s, "%02X%02X%02X%02X%02X%02X", b[0], b[1], b[2], b[3], b[4], b[5]);
			mac[i->ifa_name] = s;
		}
	}
	for (auto i = list; i; i = i->ifa_next)
	{
		if (i->ifa_addr and i->ifa_addr->sa_family == AF_INET and (i->ifa_flags & IFF_UP) and not(i->ifa_flags & IFF_LOOPBACK))
		{
			char s[INET_ADDRSTRLEN];
			inet_ntop(AF_INET, &((sockaddr_in *)i->ifa_addr)->sin_addr, s, sizeof s);
			out.push_back({.ip = s, .mac = mac[i->ifa_name]});
		}
	}
	freeifaddrs(list);
	return out;
}

std::filesystem::path default_accounts_path()
{
	if (const char * home = getenv("HOME"))
		return std::filesystem::path(home) / "Library/Application Support/com.zagrios.obelisk/VR/vd_accounts";
	return "/tmp/obelisk_vd_accounts";
}

std::string load_or_create_computer_id(const std::filesystem::path & dir)
{
	auto file = dir / "vd_computer_id";
	std::string id;
	if (std::ifstream in(file); in)
		std::getline(in, id);
	if (id.size() == 36)
		return id;
	std::array<uint8_t, 16> g{};
	random_bytes(g);
	char s[40];
	snprintf(s, sizeof s, "%02x%02x%02x%02x-%02x%02x-%02x%02x-%02x%02x-%02x%02x%02x%02x%02x%02x",
	         g[0], g[1], g[2], g[3], g[4], g[5], (g[6] & 0x0f) | 0x40, g[7],
	         (g[8] & 0x3f) | 0x80, g[9], g[10], g[11], g[12], g[13], g[14], g[15]);
	std::error_code ec;
	std::filesystem::create_directories(dir, ec);
	if (std::ofstream o(file); o)
		o << s << "\n";
	return s;
}

std::vector<uint8_t> be32_bytes(int32_t v)
{
	return {uint8_t(uint32_t(v) >> 24), uint8_t(uint32_t(v) >> 16), uint8_t(uint32_t(v) >> 8), uint8_t(v)};
}

class IpcClient
{
public:
	bool connect_loopback(uint16_t port)
	{
		sockaddr_in addr{};
		addr.sin_len = sizeof addr;
		addr.sin_family = AF_INET;
		addr.sin_port = htons(port);
		addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
		for (int attempt = 0; attempt < 50; ++attempt)
		{
			int s = ::socket(AF_INET, SOCK_STREAM, 0);
			if (s < 0)
				return false;
			int one = 1;
			setsockopt(s, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
			setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one);
			int big = 2 << 20;
			setsockopt(s, SOL_SOCKET, SO_RCVBUF, &big, sizeof big);
			setsockopt(s, SOL_SOCKET, SO_SNDBUF, &big, sizeof big);
			if (::connect(s, (sockaddr *)&addr, sizeof addr) == 0)
			{
				fd = s;
				return true;
			}
			::close(s);
			usleep(100'000);
		}
		return false;
	}

	int socket_fd() const { return fd; }

	void close_fd()
	{
		std::lock_guard lk(write_mutex);
		int f = fd;
		fd = -1;
		if (f >= 0)
		{
			::shutdown(f, SHUT_RDWR);
			::close(f);
		}
	}

	bool read_exact(uint8_t * dst, size_t n)
	{
		size_t got = 0;
		while (got < n)
		{
			ssize_t r = ::recv(fd, dst + got, n - got, 0);
			if (r < 0 and errno == EINTR)
				continue;
			if (r <= 0)
				return false;
			got += size_t(r);
		}
		return true;
	}

	bool send_frame(uint8_t tag, std::span<const uint8_t> payload)
	{
		uint32_t total = uint32_t(1 + payload.size());
		uint8_t hdr[5] = {uint8_t(total >> 24), uint8_t(total >> 16), uint8_t(total >> 8), uint8_t(total), tag};
		iovec v[2] = {{hdr, 5}, {const_cast<uint8_t *>(payload.data()), payload.size()}};
		size_t count = payload.empty() ? 1 : 2;
		std::lock_guard lk(write_mutex);
		if (fd < 0)
			return false;
		size_t idx = 0;
		while (idx < count)
		{
			ssize_t n = ::writev(fd, v + idx, int(count - idx));
			if (n < 0 and errno == EINTR)
				continue;
			if (n <= 0)
				return false;
			size_t k = size_t(n);
			while (idx < count and k >= v[idx].iov_len)
			{
				k -= v[idx].iov_len;
				++idx;
			}
			if (idx < count and k > 0)
			{
				v[idx].iov_base = static_cast<uint8_t *>(v[idx].iov_base) + k;
				v[idx].iov_len -= k;
			}
		}
		return true;
	}

	bool send_status(std::string_view json_text)
	{
		return send_frame(TAG_STATUS_OUT, {reinterpret_cast<const uint8_t *>(json_text.data()), json_text.size()});
	}

private:
	int fd = -1;
	std::mutex write_mutex;
};

struct PoseEntry
{
	uint32_t seq = 0;
	int32_t vd_frame_index = 0;
	std::array<EyePose, 2> eyes{};
	std::array<FovRad, 2> fov = kDefaultFov;
	bool valid = false;
};

class BridgeServer
{
public:
	BridgeServer(BridgeConfig c, IpcClient & ipc_ref) :
	        cfg(std::move(c)),
	        ipc(ipc_ref),
	        accounts(cfg.accounts_file.empty() ? default_accounts_path() : cfg.accounts_file)
	{
		random_bytes(connection_id);
		comp_id = load_or_create_computer_id(accounts.file().parent_path());
		auto sk = read_installed_streamer_key(cfg.streamer_app);
		if (sk.key)
			discovery_key = sk.key;
		else
			key_error = sk.error;
		pairing = cfg.pairing or accounts.list().empty();

		streamer.set(key_has_vr, true);
		streamer.set_raw(key_streaming_source, std::to_string(int(Source::vr)));
		streamer.set_raw(key_active_codec, std::to_string(int(cfg.prefer_hevc ? VideoCodec::hevc : VideoCodec::h264)));
		streamer.set(key_allow_extrapolation, true);
		streamer.set(key_auto_bitrate, false);
		streamer.set(key_can_launch_steamvr, false);
	}

	~BridgeServer() { stop(); }

	bool start()
	{
		if (not discovery_key)
		{
			fprintf(stderr, "[vd-bridge] %s\n", key_error.c_str());
			char msg[512];
			snprintf(msg, sizeof msg, "{\"event\":\"error\",\"message\":\"%s\"}", json_escape(key_error).c_str());
			ipc.send_status(msg);
		}
		else
		{
			udp_fd = bind_udp(cfg.discovery_port, bound_discovery);
		}
		uint16_t * bp[] = {&bound_control, &bound_data, &bound_video, &bound_audio};
		uint16_t wp[] = {cfg.control_port, cfg.data_port, cfg.video_port, cfg.audio_port};
		for (int i = 0; i < 4; ++i)
			listen_fd[i] = listen_tcp(wp[i], *bp[i]);

		char buf[256];
		snprintf(buf, sizeof buf,
		         "{\"event\":\"listening\",\"controlPort\":%u,\"discoveryPort\":%u,\"pairing\":%s,\"encrypted\":%s}",
		         bound_control, bound_discovery, pairing.load() ? "true" : "false",
		         (cfg.encrypt_local and discovery_key) ? "true" : "false");
		ipc.send_status(buf);

		accept_th = std::thread([this] { accept_loop(); });
		sender_th = std::thread([this] { sender_loop(); });
		return true;
	}

	void stop()
	{
		if (quit.exchange(true))
			return;
		if (accept_th.joinable())
			accept_th.join();
		drop_session("bridge stopping");
		{
			std::lock_guard lk(send_mutex);
			send_queue.clear();
			send_cv.notify_all();
		}
		if (sender_th.joinable())
			sender_th.join();
		std::vector<std::unique_ptr<Task>> rs;
		{
			std::lock_guard lk(tasks_mutex);
			rs = std::move(readers);
		}
		for (auto & t: rs)
			if (t->th.joinable())
				t->th.join();
		for (int & fd: listen_fd)
			if (fd >= 0)
				::close(std::exchange(fd, -1));
		if (udp_fd >= 0)
			::close(std::exchange(udp_fd, -1));
	}

	void submit_video(uint32_t pose_id, bool is_idr, uint16_t enc_ms_x10, std::span<const uint8_t> annexb)
	{
		if (not is_connected.load(std::memory_order_acquire) or annexb.empty())
			return;
		{
			std::lock_guard lk(send_mutex);
			if (not send_queue.empty())
			{
				size_t dropped = 0;
				std::erase_if(send_queue, [&](const Outgoing & o) {
					if (not o.fmt)
					{
						++dropped;
						return true;
					}
					return false;
				});
				if (not is_idr)
				{
					frames_dropped += dropped + 1;
					ipc.send_status("{\"event\":\"request_idr\"}");
					return;
				}
				frames_dropped += dropped;
			}
		}

		std::shared_ptr<Channel> v;
		bool annexb_out = true;
		uint32_t ew = cfg.eye_w, eh = cfg.eye_h, rw = (ew * 3 / 2 + 1) & ~1u, rh = (eh * 3 / 2 + 1) & ~1u;
		{
			std::lock_guard lk(m);
			v = ch[video];
			annexb_out = use_annexb;
		}
		if (not v)
			return;

		PoseEntry pe = lookup_pose(pose_id);
		int64_t now = now_ns();
		float ft_ms = 1000.0f / float(cfg.fps);
		FrameMetadata md{};
		md.timestamp_us = now / 1000;
		md.frame_index = pe.vd_frame_index;
		md.source = Source::vr;
		md.is_sync_frame = is_idr ? 1 : 0;
		md.frame_time_ms = ft_ms;
		md.game_time_ms = last_submit_ns ? float(double(now - last_submit_ns) / 1e6) : ft_ms;
		last_submit_ns = now;
		md.encode_time_ms = float(enc_ms_x10) * 0.1f;
		md.pose.has_valid_pose = md.pose.left_rendered = md.pose.right_rendered = 1;
		for (int e = 0; e < 2; ++e)
		{
			md.pose.eye[e] = pe.eyes[e];
			md.pose.fov[e] = to_fov_port(pe.fov[e]);
		}
		{
			std::lock_guard hl(haptic_mutex);
			for (int hand = 0; hand < 2; ++hand)
				md.haptic[hand].amplitude = now < haptic_until[hand] ? haptic_amp[hand] : 0.0f;
		}
		md.render_width = int32_t(rw);
		md.render_height = int32_t(rh);

		Outgoing out;
		out.chan = std::move(v);
		out.md = md;
		if (annexb_out)
		{
			out.bits.assign(annexb.begin(), annexb.end());
		}
		else
		{
			annexb_to_avcc(annexb, avcc_scratch);
			out.bits = std::move(avcc_scratch);
		}
		out.md.data_size = int32_t(out.bits.size());

		std::lock_guard lk(send_mutex);
		send_queue.push_back(std::move(out));
		send_cv.notify_one();
	}

	void send_audio(std::span<const uint8_t> pcm_bytes)
	{
		std::shared_ptr<Channel> a;
		{
			std::lock_guard lk(audio_ch_mutex);
			a = audio_ch;
		}
		if (not a or not is_connected.load(std::memory_order_acquire) or pcm_bytes.empty())
			return;
		const size_t n_chunks = (pcm_bytes.size() + speaker_packet_bytes - 1) / speaker_packet_bytes;
		struct ChunkStorage
		{
			std::array<uint8_t, 4> hdr;
			std::array<std::span<const uint8_t>, 2> spans;
		};
		constexpr size_t kStack = 16;
		std::array<ChunkStorage, kStack> sc;
		std::array<Channel::Parts, kStack> sm;
		std::vector<ChunkStorage> hc;
		std::vector<Channel::Parts> hm;
		ChunkStorage * chunks = sc.data();
		Channel::Parts * msgs = sm.data();
		if (n_chunks > kStack)
		{
			hc.resize(n_chunks);
			hm.resize(n_chunks);
			chunks = hc.data();
			msgs = hm.data();
		}
		for (size_t i = 0; i < n_chunks; ++i)
		{
			auto part = pcm_bytes.first(std::min<size_t>(pcm_bytes.size(), speaker_packet_bytes));
			pcm_bytes = pcm_bytes.subspan(part.size());
			int32_t n = int32_t(part.size());
			memcpy(chunks[i].hdr.data(), &n, 4);
			chunks[i].spans = {std::span<const uint8_t>(chunks[i].hdr), part};
			msgs[i] = chunks[i].spans;
		}
		a->send_messages({msgs, n_chunks});
	}

	void handle_ctrl_json(std::string_view json)
	{
		Settings s;
		if (not s.parse(std::string(json)))
			return;
		auto type = s.string("type").value_or("");
		if (type == "disconnect")
		{
			drop_session("disconnect requested");
		}
		else if (type == "pair")
		{
			bool on = s.boolean("on").value_or(true);
			pairing.store(on);
			char msg[128];
			snprintf(msg, sizeof msg, "{\"event\":\"pairing\",\"pairing\":%s}", on ? "true" : "false");
			ipc.send_status(msg);
		}
		else if (type == "haptic")
		{
			int hand = int(s.number("hand").value_or(-1));
			float amp = float(s.number("amplitude").value_or(0.0));
			float dur = float(s.number("duration").value_or(0.05));
			if (hand == 0 or hand == 1)
			{
				std::lock_guard lk(haptic_mutex);
				haptic_amp[hand] = std::clamp(amp, 0.0f, 1.0f);
				int64_t hold = std::max(int64_t(std::clamp(dur, 0.0f, 5.0f) * 1e9), int64_t(2e9 / cfg.fps));
				haptic_until[hand] = now_ns() + hold;
			}
		}
	}

	uint16_t discovery_port() const { return bound_discovery; }
	uint16_t control_port() const { return bound_control; }
	uint16_t data_port() const { return bound_video ? bound_data : 0; }
	uint16_t video_port() const { return bound_video; }
	uint16_t audio_port() const { return bound_audio; }

private:
	enum Ch { control, data, video, audio, ch_count };

	BridgeConfig cfg;
	IpcClient & ipc;
	AccountStore accounts;
	std::string comp_id;
	std::optional<AesKey> discovery_key;
	std::string key_error;
	std::atomic<bool> pairing{false};

	std::mutex reg_mutex;
	AesKey channel_key = AesKey::random();
	std::array<uint8_t, 16> connection_id{};

	int listen_fd[ch_count] = {-1, -1, -1, -1};
	int udp_fd = -1;
	uint16_t bound_control = 0, bound_data = 0, bound_video = 0, bound_audio = 0, bound_discovery = 0;

	std::atomic<bool> quit{false};
	std::thread accept_th, sender_th;
	struct Task { std::atomic<bool> done{false}; std::thread th; };
	std::mutex tasks_mutex;
	std::vector<std::unique_ptr<Task>> readers;

	std::mutex m;
	std::array<std::shared_ptr<Channel>, ch_count> ch{};
	std::mutex audio_ch_mutex;
	std::shared_ptr<Channel> audio_ch;
	Settings user, mobile, streamer;
	bool have_mobile = false;
	std::string hmd_title = "Virtual Desktop Headset";
	bool headset_hevc = true;
	bool use_annexb = true;
	float ipd = default_ipd_m;
	std::array<FovRad, 2> fov = kDefaultFov;
	std::atomic<bool> is_connected{false};
	std::atomic<bool> mic_on{true};
	std::string peer_ip;

	std::mutex ring_mutex;
	std::array<PoseEntry, 64> pose_ring{};
	size_t pose_ring_pos = 0;
	std::atomic<uint32_t> pose_seq{0};

	std::mutex haptic_mutex;
	std::array<float, 2> haptic_amp{};
	std::array<int64_t, 2> haptic_until{};
	int64_t last_submit_ns = 0;
	std::vector<uint8_t> avcc_scratch;
	std::atomic<uint64_t> frames_dropped{0};

	struct Outgoing
	{
		std::shared_ptr<Channel> chan;
		std::optional<VideoFormat> fmt;
		FrameMetadata md{};
		std::vector<uint8_t> bits;
	};
	std::mutex send_mutex;
	std::condition_variable send_cv;
	std::deque<Outgoing> send_queue;

	void spawn(std::function<void()> fn)
	{
		std::lock_guard lk(tasks_mutex);
		std::erase_if(readers, [](std::unique_ptr<Task> & t) {
			if (not t->done.load(std::memory_order_acquire))
				return false;
			if (t->th.joinable())
				t->th.join();
			return true;
		});
		auto t = std::make_unique<Task>();
		t->th = std::thread([tp = t.get(), f = std::move(fn)]() mutable {
			f();
			tp->done.store(true, std::memory_order_release);
		});
		readers.push_back(std::move(t));
	}

	uint32_t record_pose(int32_t vd_idx, const std::array<EyePose, 2> & eyes, const std::array<FovRad, 2> & f)
	{
		uint32_t seq = pose_seq.fetch_add(1, std::memory_order_relaxed) + 1;
		std::lock_guard lk(ring_mutex);
		pose_ring[pose_ring_pos++ % pose_ring.size()] = {seq, vd_idx, eyes, f, true};
		return seq;
	}

	PoseEntry lookup_pose(uint32_t seq)
	{
		std::lock_guard lk(ring_mutex);
		if (seq != 0)
		{
			for (size_t i = 0; i < pose_ring.size(); ++i)
			{
				auto & e = pose_ring[(pose_ring_pos + pose_ring.size() - 1 - i) % pose_ring.size()];
				if (e.valid and e.seq == seq)
					return e;
			}
		}
		for (size_t i = 0; i < pose_ring.size(); ++i)
		{
			auto & e = pose_ring[(pose_ring_pos + pose_ring.size() - 1 - i) % pose_ring.size()];
			if (e.valid)
				return e;
		}
		return {};
	}

	void sender_loop()
	{
		set_rt_qos();
		std::unique_lock lk(send_mutex);
		while (true)
		{
			send_cv.wait(lk, [&] { return quit or not send_queue.empty(); });
			if (send_queue.empty())
				return;
			Outgoing o = std::move(send_queue.front());
			send_queue.pop_front();
			lk.unlock();
			if (o.fmt)
				o.chan->send(video_format_message(*o.fmt));
			else
				send_video_frame(*o.chan, o.md, o.bits, {});
			lk.lock();
		}
	}

	ComputerRecord make_record()
	{
		ComputerRecord r;
		r.id = comp_id;
		r.name = local_hostname();
		r.description = "Obelisk FX";
		r.adapters = local_adapters();
		r.encrypt_local = cfg.encrypt_local;
		std::lock_guard lk(reg_mutex);
		r.connection_id = connection_id;
		r.channel_key = channel_key;
		return r;
	}

	void renew_registration()
	{
		std::lock_guard lk(reg_mutex);
		channel_key = AesKey::random();
		random_bytes(connection_id);
	}

	void on_datagram()
	{
		uint8_t buf[65536];
		sockaddr_storage from{};
		socklen_t flen = sizeof from;
		ssize_t n = ::recvfrom(udp_fd, buf, sizeof buf, 0, (sockaddr *)&from, &flen);
		if (n <= 0 or not discovery_key)
			return;
		std::span<const uint8_t> d(buf, size_t(n));
		if (parse_connect_now(d))
			return;
		auto offer = unwrap_offer(*discovery_key, d);
		if (not offer)
			return;
		uint16_t platform = offer->platform.value_or(0);
		if (not accounts.allowed(platform, offer->account))
		{
			if (not pairing.exchange(false))
			{
				ipc.send_status("{\"event\":\"offer_refused\"}");
				return;
			}
		}
		accounts.allow(platform, offer->account);
		auto reply = encode_reply(offer->rsa_public_xml, make_record());
		if (reply)
			::sendto(udp_fd, reply->data(), reply->size(), 0, (sockaddr *)&from, flen);
	}

	void accept_loop()
	{
		std::vector<pollfd> fds;
		for (int i = 0; i < ch_count; ++i)
			fds.push_back({listen_fd[i], POLLIN, 0});
		if (udp_fd >= 0)
			fds.push_back({udp_fd, POLLIN, 0});
		while (not quit)
		{
			if (::poll(fds.data(), fds.size(), 100) <= 0)
				continue;
			for (int i = 0; i < ch_count; ++i)
				if (fds[i].revents & POLLIN)
					accept_channel(Ch(i));
			if (udp_fd >= 0 and (fds.back().revents & POLLIN))
				on_datagram();
		}
	}

	static std::string peer_ip_of(int fd)
	{
		sockaddr_storage ss{};
		socklen_t len = sizeof ss;
		if (getpeername(fd, (sockaddr *)&ss, &len) != 0)
			return "";
		char buf[INET6_ADDRSTRLEN] = {};
		if (ss.ss_family == AF_INET)
			inet_ntop(AF_INET, &((sockaddr_in *)&ss)->sin_addr, buf, sizeof buf);
		else if (ss.ss_family == AF_INET6)
		{
			auto * a6 = (sockaddr_in6 *)&ss;
			if (IN6_IS_ADDR_V4MAPPED(&a6->sin6_addr))
				inet_ntop(AF_INET, &a6->sin6_addr.s6_addr[12], buf, sizeof buf);
			else
				inet_ntop(AF_INET6, &a6->sin6_addr, buf, sizeof buf);
		}
		return buf;
	}

	void accept_channel(Ch c)
	{
		int fd = ::accept(listen_fd[c], nullptr, nullptr);
		if (fd < 0)
			return;
		tune_socket(fd, c == video);
		if (c == video)
		{
			int buf = int(std::clamp<uint64_t>(uint64_t(cfg.bitrate_bps) / 8 * 30 / 1000, 128 << 10, 1 << 20));
			setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &buf, sizeof buf);
		}
		auto chan = std::make_shared<Channel>(fd);
		if (discovery_key and (c == control or cfg.encrypt_local))
		{
			std::lock_guard lk(reg_mutex);
			chan->encrypt(channel_key);
		}
		std::string ip = peer_ip_of(fd);
		{
			std::lock_guard lk(m);
			if (ch[c])
				ch[c]->shutdown();
			ch[c] = chan;
			if (c == control and not ip.empty())
				peer_ip = ip;
		}
		if (c == audio)
		{
			std::lock_guard lk(audio_ch_mutex);
			audio_ch = chan;
		}
		switch (c)
		{
			case control: spawn([this, chan] { control_loop(chan); }); break;
			case data:
				chan->send(be32_bytes(0));
				spawn([this, chan] { data_loop(chan); });
				break;
			case audio: spawn([this, chan] { audio_loop(chan); }); break;
			case video: spawn([this, chan] { drain_loop(chan); }); break;
			case ch_count: break;
		}
		update_connection();
	}

	void channel_closed(Ch c, const std::shared_ptr<Channel> & chan)
	{
		{
			std::lock_guard lk(m);
			if (ch[c] != chan)
				return;
			ch[c].reset();
		}
		if (c == audio)
		{
			std::lock_guard lk(audio_ch_mutex);
			if (audio_ch == chan)
				audio_ch.reset();
		}
		if (c == control)
			drop_session("control closed");
		update_connection();
	}

	void drop_session(const char *)
	{
		{
			std::lock_guard lk(audio_ch_mutex);
			audio_ch.reset();
		}
		std::array<std::shared_ptr<Channel>, ch_count> old;
		{
			std::lock_guard lk(m);
			old = std::exchange(ch, {});
			have_mobile = false;
			mobile = {};
			user = {};
		}
		bool any = false;
		for (auto & c: old)
			if (c)
			{
				c->shutdown();
				any = true;
			}
		if (any)
			renew_registration();
		update_connection();
	}

	VideoFormat current_video_format() const
	{
		VideoFormat f;
		f.source = Source::vr;
		bool use_hevc = cfg.prefer_hevc and headset_hevc;
		f.codec = use_hevc ? VideoCodec::hevc : VideoCodec::h264;
		f.frame_rate = int32_t(cfg.fps);
		f.frame_size = {int32_t(cfg.eye_w * 2), int32_t(cfg.eye_h)};
		f.stream_count = 1; // Side-by-side SBS frame from ObeliskVRRenderer
		int32_t rw = int32_t((cfg.eye_w * 3 / 2 + 1) & ~1u);
		int32_t rh = int32_t((cfg.eye_h * 3 / 2 + 1) & ~1u);
		f.bounds = {0, 0, rw, rh};
		return f;
	}

	void update_connection()
	{
		bool now = false;
		std::shared_ptr<Channel> v;
		std::string name, ip, codec_str;
		VideoFormat vf;
		{
			std::lock_guard lk(m);
			now = have_mobile and ch[control] and ch[data] and ch[video];
			v = ch[video];
			name = hmd_title;
			ip = peer_ip;
			vf = current_video_format();
			codec_str = vf.codec == VideoCodec::hevc ? "hevc" : "h264";
		}
		bool was = is_connected.exchange(now);
		if (now and not was)
		{
			{
				std::lock_guard sk(send_mutex);
				std::erase_if(send_queue, [](const Outgoing & o) { return not o.fmt.has_value(); });
				send_queue.push_back(Outgoing{.chan = std::move(v), .fmt = vf});
				send_cv.notify_one();
			}
			char status[512];
			snprintf(status, sizeof status,
			         "{\"event\":\"connected\",\"displayName\":\"%s\",\"ip\":\"%s\","
			         "\"eyeW\":%u,\"eyeH\":%u,\"fps\":%u,\"codec\":\"%s\",\"encrypted\":%s}",
			         json_escape(name).c_str(), json_escape(ip).c_str(),
			         cfg.eye_w, cfg.eye_h, cfg.fps, codec_str.c_str(),
			         (cfg.encrypt_local and discovery_key) ? "true" : "false");
			ipc.send_status(status);
		}
		else if (was and not now)
		{
			ipc.send_status("{\"event\":\"disconnected\"}");
		}
	}

	bool send_control(Msg type, const std::string & payload = {})
	{
		std::shared_ptr<Channel> c;
		{
			std::lock_guard lk(m);
			c = ch[control];
		}
		return c and c->send(control_message(type, payload));
	}

	void control_loop(std::shared_ptr<Channel> chan)
	{
		try
		{
			{
				std::lock_guard lk(m);
				chan->send(control_message(Msg::reload_streamer_settings, streamer.to_json()));
			}
			while (not quit)
			{
				uint8_t hdr[5];
				if (not chan->read_exact(hdr, 5))
					break;
				uint32_t n = uint32_t(hdr[1]) << 24 | uint32_t(hdr[2]) << 16 | uint32_t(hdr[3]) << 8 | hdr[4];
				if (n > (16u << 20))
					break;
				std::vector<uint8_t> payload(n);
				if (n and not chan->read_exact(payload.data(), n))
					break;
				on_control(Msg(hdr[0]), payload);
			}
		}
		catch (...)
		{
		}
		channel_closed(control, chan);
	}

	void on_control(Msg type, std::span<const uint8_t> payload)
	{
		std::string text(payload.begin(), payload.end());
		switch (type)
		{
			case Msg::reload_user_settings:
			case Msg::reload_mobile_settings:
			case Msg::reload_streamer_settings: {
				std::lock_guard lk(m);
				Settings & s = type == Msg::reload_user_settings ? user
				             : type == Msg::reload_mobile_settings ? mobile
				                                                   : streamer;
				s.parse(text);
				break;
			}
			case Msg::user_setting_changed:
			case Msg::mobile_setting_changed:
			case Msg::streamer_setting_changed: {
				Settings chg;
				if (not chg.parse(text))
					return;
				std::lock_guard lk(m);
				Settings & s = type == Msg::user_setting_changed ? user
				             : type == Msg::mobile_setting_changed ? mobile
				                                                   : streamer;
				s.merge(chg);
				break;
			}
			case Msg::force_key_frame:
				ipc.send_status("{\"event\":\"request_idr\"}");
				return;
			case Msg::restart_stream:
				resend_video_format();
				ipc.send_status("{\"event\":\"request_idr\"}");
				return;
			case Msg::update_required:
				send_control(Msg::update_unavailable);
				return;
			case Msg::wake_up_computer:
				send_control(Msg::computer_awaken);
				return;
			case Msg::disconnect:
			case Msg::exit:
				drop_session("headset disconnected");
				return;
			case Msg::request_games: {
				GameEntry vrchat{GamePlatform::steam, 438100, false};
				auto g = games_payload({&vrchat, 1});
				send_control(Msg::games, std::string(g.begin(), g.end()));
				return;
			}
			default:
				return;
		}
		if (type != Msg::reload_streamer_settings and type != Msg::streamer_setting_changed)
			apply_mobile();
	}

	void apply_mobile()
	{
		bool became_ready = false;
		{
			std::lock_guard lk(m);
			if (mobile.empty())
				return;
			have_mobile = true;
			became_ready = true;
			int32_t hmd = int32_t(mobile.number(key_hmd_type).value_or(-1));
			hmd_title = hmd_name(hmd);
			ipd = std::clamp(float(mobile.number(key_ipd).value_or(default_ipd_m)), 0.04f, 0.09f);
			fov = {from_fov_json(mobile.raw(key_fov_left)).value_or(kDefaultFov[0]),
			       from_fov_json(mobile.raw(key_fov_right)).value_or(kDefaultFov[1])};
			auto features = mobile.number(key_features);
			headset_hevc = not features or (uint32_t(*features) & feature_hevc);
			use_annexb = mobile.boolean(key_annexb).value_or(true);
			std::string active = std::to_string(int((cfg.prefer_hevc and headset_hevc) ? VideoCodec::hevc : VideoCodec::h264));
			if (streamer.raw(key_active_codec) != active)
			{
				streamer.set_raw(key_active_codec, active);
				if (ch[control])
					ch[control]->send(control_message(Msg::streamer_setting_changed, setting_changed_payload(key_active_codec, active)));
			}
		}
		if (became_ready)
			update_connection();
	}

	void resend_video_format()
	{
		std::shared_ptr<Channel> v;
		VideoFormat vf;
		{
			std::lock_guard lk(m);
			if (not have_mobile)
				return;
			v = ch[video];
			vf = current_video_format();
		}
		if (v and is_connected.load(std::memory_order_acquire))
		{
			std::lock_guard lk(send_mutex);
			send_queue.push_back(Outgoing{.chan = std::move(v), .fmt = vf});
			send_cv.notify_one();
		}
	}

	void drain_loop(std::shared_ptr<Channel> chan)
	{
		uint8_t b;
		while (not quit and chan->read_exact(&b, 1))
			;
		channel_closed(video, chan);
	}

	void data_loop(std::shared_ptr<Channel> chan)
	{
		set_rt_qos();
		try
		{
			std::vector<uint8_t> in, out(frame_data_face);
			std::string pose_scratch;
			while (not quit)
			{
				uint8_t prefix[frame_data_prefix];
				if (not chan->read_exact(prefix, sizeof prefix))
					break;
				int32_t comp = 0;
				uint64_t hash = 0;
				memcpy(&comp, prefix, 4);
				memcpy(&hash, prefix + 4, 8);
				if (comp <= 0 or comp > (1 << 20))
					break;
				in.resize(size_t(comp));
				if (not chan->read_exact(in.data(), in.size()))
					break;
				int n = LZ4_decompress_safe((const char *)in.data(), (char *)out.data(), comp, int(out.size()));
				if (n <= 0 or XXH3_64bits(out.data(), size_t(n)) != hash)
					continue;
				auto sample = decode_tracking(std::span(out.data(), size_t(n)));
				if (not sample)
					continue;

				float cur_ipd = default_ipd_m;
				std::array<FovRad, 2> cur_fov = kDefaultFov;
				{
					std::lock_guard lk(m);
					cur_ipd = ipd;
					cur_fov = fov;
				}
				std::array<EyePose, 2> eye_poses{};
				uint32_t next_id = pose_seq.load(std::memory_order_relaxed) + 1;
				std::string json = build_pose_json(next_id, *sample, cur_ipd, cur_fov, eye_poses, pose_scratch);
				record_pose(sample->frame_index, eye_poses, cur_fov);
				ipc.send_frame(TAG_QUEST_MSG_OUT, {reinterpret_cast<const uint8_t *>(json.data()), json.size()});
			}
		}
		catch (...)
		{
		}
		channel_closed(data, chan);
	}

	void audio_loop(std::shared_ptr<Channel> chan)
	{
		set_rt_qos();
		try
		{
			std::vector<uint8_t> pkt;
			while (not quit)
			{
				int32_t n = 0;
				if (not chan->read_exact(&n, 4))
					break;
				if (n < 0 or n > (1 << 20) or (n % 2))
					break;
				pkt.resize(1 + size_t(n));
				pkt[0] = 0x0B;
				if (n > 0 and not chan->read_exact(pkt.data() + 1, size_t(n)))
					break;
				if (mic_on.load(std::memory_order_relaxed) and n > 0)
					ipc.send_frame(TAG_QUEST_MSG_OUT, pkt);
			}
		}
		catch (...)
		{
		}
		channel_closed(audio, chan);
	}
};
} // namespace

int main(int argc, char ** argv)
{
	signal(SIGPIPE, SIG_IGN);
	BridgeConfig cfg = parse_args(argc, argv);

	IpcClient ipc;
	if (not ipc.connect_loopback(cfg.ipc_port))
	{
		fprintf(stderr, "[vd-bridge] could not connect to ObeliskVRRenderer IPC 127.0.0.1:%u\n", cfg.ipc_port);
		return 1;
	}

	BridgeServer server(cfg, ipc);
	if (not server.start())
		return 1;

	std::atomic<bool> running{true};
	std::thread ipc_reader([&] {
		set_rt_qos();
		uint8_t len_be[4];
		std::vector<uint8_t> buf;
		while (running.load(std::memory_order_relaxed))
		{
			if (not ipc.read_exact(len_be, 4))
				break;
			uint32_t total = uint32_t(len_be[0]) << 24 | uint32_t(len_be[1]) << 16 | uint32_t(len_be[2]) << 8 | len_be[3];
			if (total == 0 or total > 16u * 1024u * 1024u)
				break;
			buf.resize(total);
			if (not ipc.read_exact(buf.data(), total))
				break;
			uint8_t tag = buf[0];
			std::span<const uint8_t> body(buf.data() + 1, buf.size() - 1);
			if (tag == TAG_VIDEO_IN and body.size() >= 7)
			{
				uint32_t pose_id = uint32_t(body[0]) << 24 | uint32_t(body[1]) << 16 | uint32_t(body[2]) << 8 | body[3];
				bool is_idr = body[4] != 0;
				uint16_t enc_ms_x10 = uint16_t(body[5]) << 8 | body[6];
				server.submit_video(pose_id, is_idr, enc_ms_x10, body.subspan(7));
			}
			else if (tag == TAG_AUDIO_IN and body.size() > 4)
			{
				server.send_audio(body.subspan(4));
			}
			else if (tag == TAG_CTRL_IN)
			{
				server.handle_ctrl_json(std::string_view(reinterpret_cast<const char *>(body.data()), body.size()));
			}
		}
		running.store(false, std::memory_order_relaxed);
		server.stop();
	});

	ipc_reader.join();
	ipc.close_fd();
	return 0;
}
