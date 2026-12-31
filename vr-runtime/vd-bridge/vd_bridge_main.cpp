// SPDX-License-Identifier: GPL-3.0-or-later
// ObeliskVDBridge — zero-OpenSSL native Virtual Desktop LAN host bridge for Obelisk FX.
// IPC framing matches ObeliskALVRBridge (4B BE len + 1B tag + payload):
//   In  (renderer -> bridge): 0x01 video [poseId:u32be][isIdr:u8][encMsX10:u16be][annexB]
//                             0x04 dual  [poseId:u32be][isIdr:u8][encMsX10:u16be][eye0Len:u32be][eye0][eye1]
//                             0x05 desk  [streamIdx:u8][isIdr:u8][encMsX10:u16be][w:u16be][h:u16be][annexB]
//                             0x02 audio [rate:u32be][raw stereo S16LE PCM]
//                             0x03 ctrl  JSON {"type":"disconnect"|"pair"|"haptic"|"reconfigure"|"set_source"|"desktop_config"|"games",...}
//   Out (bridge -> renderer): 0x10 quest msg (JSON {"type":"pose",...}, {"type":"vd_input",...}, or [0x0B][mic 48kHz mono PCM])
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
constexpr uint8_t TAG_VIDEO_DUAL_IN = 0x04;
constexpr uint8_t TAG_DESKTOP_VIDEO_IN = 0x05;

constexpr uint8_t TAG_QUEST_MSG_OUT = 0x10;
constexpr uint8_t TAG_STATUS_OUT = 0x11;

inline uint16_t be16(const uint8_t * p)
{
	return uint16_t(p[0]) << 8 | p[1];
}

inline uint32_t be32(const uint8_t * p)
{
	return uint32_t(p[0]) << 24 | uint32_t(p[1]) << 16 | uint32_t(p[2]) << 8 | p[3];
}

inline int64_t now_ns()
{
	return int64_t(clock_gettime_nsec_np(CLOCK_UPTIME_RAW));
}

void set_rt_qos()
{
	pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
}

enum class SswMode
{
	headset,
	on,
	off,
};

struct BridgeConfig
{
	uint16_t ipc_port = 9112;
	uint32_t eye_w = 1440;
	uint32_t eye_h = 1584;
	uint32_t fps = 72;
	uint32_t bitrate_bps = 80'000'000;
	bool prefer_hevc = true;
	bool sbs = false;
	bool pairing = false;
	bool encrypt_local = true;
	SswMode ssw_mode = SswMode::headset;
	uint16_t control_port = default_control_port;
	uint16_t data_port = default_data_port;
	uint16_t video_port = default_video_port;
	uint16_t audio_port = default_audio_port;
	uint16_t discovery_port = default_discovery_port;
	std::filesystem::path accounts_file;
	std::filesystem::path streamer_app;
	Source initial_source = Source::vr;
	bool trace_desktop_input = false;
};

BridgeConfig parse_args(int argc, char ** argv)
{
	BridgeConfig c;
	if (const char * t = getenv("OBELISK_VD_TRACE_INPUT"); t and strcmp(t, "1") == 0)
		c.trace_desktop_input = true;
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
			c.bitrate_bps = uint32_t(std::clamp(atoi(next("--mbps")), 5, 400)) * 1'000'000u;
		else if (a == "--codec")
			c.prefer_hevc = std::string(next("--codec")) != "h264";
		else if (a == "--ssw")
		{
			std::string v = next("--ssw");
			if (v == "on")
				c.ssw_mode = SswMode::on;
			else if (v == "off")
				c.ssw_mode = SswMode::off;
			else
				c.ssw_mode = SswMode::headset;
		}
		else if (a == "--sbs")
			c.sbs = true;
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
		else if (a == "--start-mode")
		{
			std::string v = next("--start-mode");
			c.initial_source = (v == "desktop") ? Source::desktop : Source::vr;
		}
		else if (a == "--trace-desktop-input")
			c.trace_desktop_input = true;
	}
	return c;
}

std::string sanitize_log_preview(std::string_view s, size_t max_len)
{
	std::string out;
	out.reserve(std::min(s.size(), max_len) + 4);
	for (char c: s)
	{
		if (out.size() >= max_len)
		{
			out += "...";
			break;
		}
		unsigned char u = static_cast<unsigned char>(c);
		out.push_back((u >= 0x20 and u < 0x7f) ? c : ' ');
	}
	return out;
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

std::vector<Settings> parse_object_array(const std::string & raw)
{
	std::vector<Settings> out;
	size_t i = 0;
	while (i < raw.size() and raw[i] != '[')
		++i;
	if (i >= raw.size())
		return out;
	++i;
	while (i < raw.size())
	{
		while (i < raw.size() and raw[i] != '{' and raw[i] != ']')
			++i;
		if (i >= raw.size() or raw[i] == ']')
			break;
		size_t start = i;
		int depth = 0;
		bool in_str = false;
		for (; i < raw.size(); ++i)
		{
			char ch = raw[i];
			if (in_str)
			{
				if (ch == '\\' and i + 1 < raw.size())
					++i;
				else if (ch == '"')
					in_str = false;
			}
			else if (ch == '"')
			{
				in_str = true;
			}
			else if (ch == '{')
			{
				++depth;
			}
			else if (ch == '}')
			{
				if (--depth == 0)
				{
					++i;
					break;
				}
			}
		}
		Settings item;
		if (item.parse(raw.substr(start, i - start)))
			out.push_back(std::move(item));
	}
	return out;
}

const char * source_mode_str(Source s)
{
	return s == Source::desktop ? "desktop" : "vr";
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
				rx_pos = 0;
				rx_end = 0;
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
		rx_pos = 0;
		rx_end = 0;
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
			if (rx_pos < rx_end)
			{
				size_t take = std::min(rx_end - rx_pos, n - got);
				std::memcpy(dst + got, rx_buf.data() + rx_pos, take);
				rx_pos += take;
				got += take;
				continue;
			}
			size_t rem = n - got;
			ssize_t r = 0;
			if (rem >= rx_buf.size() / 2)
			{
				r = ::recv(fd, dst + got, rem, 0);
				if (r < 0 and errno == EINTR)
					continue;
				if (r <= 0)
					return false;
				got += size_t(r);
			}
			else
			{
				r = ::recv(fd, rx_buf.data(), rx_buf.size(), 0);
				if (r < 0 and errno == EINTR)
					continue;
				if (r <= 0)
					return false;
				rx_pos = 0;
				rx_end = size_t(r);
			}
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
	std::array<uint8_t, 65536> rx_buf{};
	size_t rx_pos = 0;
	size_t rx_end = 0;
};

class AudioPipeline
{
public:
	void reset()
	{
		phase = 0.0;
		have_prev = false;
		prev_l = 0;
		prev_r = 0;
		last_src_rate = 0;
		accum.clear();
		silent_streak = 0;
	}

	void push_pcm(uint32_t src_rate, std::span<const uint8_t> pcm_bytes, Channel & a,
	              std::atomic<uint64_t> & pkts_sent, std::atomic<uint64_t> & send_errs)
	{
		size_t n_frames = pcm_bytes.size() / 4;
		if (n_frames == 0)
			return;
		pcm_bytes = pcm_bytes.first(n_frames * 4);
		if (src_rate == audio_rate)
		{
			accum.insert(accum.end(), pcm_bytes.begin(), pcm_bytes.end());
			have_prev = false;
			phase = 0.0;
			last_src_rate = src_rate;
		}
		else
		{
			if (last_src_rate != src_rate)
			{
				last_src_rate = src_rate;
				if (not have_prev)
					phase = 0.0;
			}
			resample(src_rate, pcm_bytes.data(), n_frames);
		}
		flush_packets(a, pkts_sent, send_errs);
	}

private:
	double phase = 0.0;
	bool have_prev = false;
	int16_t prev_l = 0, prev_r = 0;
	uint32_t last_src_rate = 0;
	std::vector<uint8_t> accum;
	uint32_t silent_streak = 0;

	static inline void read_stereo_i16(const uint8_t * p, size_t frame_idx, int16_t & l, int16_t & r)
	{
		uint16_t ul = uint16_t(p[frame_idx * 4]) | uint16_t(p[frame_idx * 4 + 1]) << 8;
		uint16_t ur = uint16_t(p[frame_idx * 4 + 2]) | uint16_t(p[frame_idx * 4 + 3]) << 8;
		l = int16_t(ul);
		r = int16_t(ur);
	}

	static inline void append_i16_le(std::vector<uint8_t> & out, int16_t v)
	{
		uint16_t u = uint16_t(v);
		out.push_back(uint8_t(u & 0xFF));
		out.push_back(uint8_t(u >> 8));
	}

	void resample(uint32_t src_rate, const uint8_t * data, size_t n_frames)
	{
		const double step = double(src_rate) / double(audio_rate);
		int16_t f0_l = 0, f0_r = 0;
		read_stereo_i16(data, 0, f0_l, f0_r);
		if (not have_prev)
		{
			prev_l = f0_l;
			prev_r = f0_r;
			have_prev = true;
			phase = 0.0;
		}
		accum.reserve(accum.size() + size_t(double(n_frames) / step + 4.0) * 4);
		while (phase < double(n_frames))
		{
			double sl = 0.0, sr = 0.0;
			if (phase < 0.0)
			{
				double frac = phase + 1.0;
				sl = double(prev_l) + frac * double(f0_l - prev_l);
				sr = double(prev_r) + frac * double(f0_r - prev_r);
			}
			else
			{
				size_t idx = size_t(phase);
				if (idx + 1 >= n_frames)
					break;
				double frac = phase - double(idx);
				int16_t l0 = 0, r0 = 0, l1 = 0, r1 = 0;
				read_stereo_i16(data, idx, l0, r0);
				read_stereo_i16(data, idx + 1, l1, r1);
				sl = double(l0) + frac * double(l1 - l0);
				sr = double(r0) + frac * double(r1 - r0);
			}
			int32_t il = std::clamp(int32_t(std::llround(sl)), -32768, 32767);
			int32_t ir = std::clamp(int32_t(std::llround(sr)), -32768, 32767);
			append_i16_le(accum, int16_t(il));
			append_i16_le(accum, int16_t(ir));
			phase += step;
		}
		read_stereo_i16(data, n_frames - 1, prev_l, prev_r);
		have_prev = true;
		phase -= double(n_frames);
	}

	static bool is_all_zero(std::span<const uint8_t> b)
	{
		for (uint8_t v: b)
			if (v != 0)
				return false;
		return true;
	}

	void flush_packets(Channel & a, std::atomic<uint64_t> & pkts_sent, std::atomic<uint64_t> & send_errs)
	{
		static const std::array<uint8_t, speaker_packet_bytes> kZeroPkt{};
		std::vector<std::span<const uint8_t>> to_send;
		size_t off = 0;
		while (accum.size() - off >= speaker_packet_bytes)
		{
			std::span<const uint8_t> pkt(accum.data() + off, speaker_packet_bytes);
			if (is_all_zero(pkt))
			{
				if (silent_streak < 1000)
					++silent_streak;
				if (silent_streak <= 4)
					to_send.push_back(pkt);
			}
			else
			{
				if (silent_streak > 4)
					to_send.emplace_back(kZeroPkt);
				to_send.push_back(pkt);
				silent_streak = 0;
			}
			off += speaker_packet_bytes;
		}
		if (not to_send.empty())
		{
			if (send_packets(a, to_send))
				pkts_sent.fetch_add(to_send.size(), std::memory_order_relaxed);
			else
			{
				send_errs.fetch_add(1, std::memory_order_relaxed);
				fprintf(stderr, "[vd-bridge] audio send failed\n");
				a.shutdown();
			}
		}
		if (off > 0)
		{
			size_t rem = accum.size() - off;
			if (rem > 0)
				std::memmove(accum.data(), accum.data() + off, rem);
			accum.resize(rem);
		}
	}

	static bool send_packets(Channel & a, std::span<const std::span<const uint8_t>> pkts)
	{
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
		if (pkts.size() > kStack)
		{
			hc.resize(pkts.size());
			hm.resize(pkts.size());
			chunks = hc.data();
			msgs = hm.data();
		}
		for (size_t i = 0; i < pkts.size(); ++i)
		{
			int32_t n = int32_t(pkts[i].size());
			memcpy(chunks[i].hdr.data(), &n, 4);
			chunks[i].spans = {std::span<const uint8_t>(chunks[i].hdr), pkts[i]};
			msgs[i] = chunks[i].spans;
		}
		return a.send_messages({msgs, pkts.size()});
	}
};

struct PoseEntry
{
	uint32_t seq = 0;
	int32_t vd_frame_index = 0;
	std::array<EyePose, 2> eyes{};
	std::array<FovPort, 2> fov_ports{to_fov_port(kDefaultFov[0]), to_fov_port(kDefaultFov[1])};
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
		active_source.store(cfg.initial_source, std::memory_order_relaxed);
		desktop_hevc = cfg.prefer_hevc;
		desktop_monitors = {MonitorFormat{}};
		games_list = {GameEntry{GamePlatform::steam, 438100, false}};

		streamer.set(key_has_vr, true);
		streamer.set_raw(key_streaming_source, std::to_string(int(cfg.initial_source)));
		streamer.set_raw(key_active_codec, std::to_string(int(cfg.prefer_hevc ? VideoCodec::hevc : VideoCodec::h264)));
		streamer.set(key_allow_extrapolation, true);
		streamer.set(key_auto_bitrate, false);
		streamer.set(key_can_switch_monitor, false);
		streamer.set(key_can_launch_steamvr, true);
		streamer.set(key_can_add_monitor, true);
		streamer.set(key_can_remove_monitor, false);
		streamer.set_raw(key_active_runtime, std::to_string(int(ActiveRuntime::steamvr)));
		streamer.set(key_adapter_name, std::string("Apple Silicon GPU"));
		streamer.set(key_adapter_is_amd, false);
		streamer.set(key_input_language, std::string("en-US"));
	}

	~BridgeServer() { stop(); }

	bool start()
	{
		try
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
		}
		catch (const BindError & e)
		{
			close_bound_sockets();
			char msg[512];
			if (e.err == EADDRINUSE)
			{
				snprintf(msg, sizeof msg,
				         "{\"event\":\"error\",\"code\":\"port_in_use\",\"port\":%u,"
				         "\"message\":\"Port %u is already in use. Quit the official Virtual Desktop Streamer app and restart the Obelisk VR server.\"}",
				         e.port, e.port);
			}
			else
			{
				snprintf(msg, sizeof msg,
				         "{\"event\":\"error\",\"code\":\"bind_failed\",\"port\":%u,\"message\":\"%s\"}",
				         e.port, json_escape(e.what()).c_str());
			}
			fprintf(stderr, "[vd-bridge] %s\n", e.what());
			ipc.send_status(msg);
			return false;
		}
		catch (const std::exception & e)
		{
			close_bound_sockets();
			char msg[512];
			snprintf(msg, sizeof msg, "{\"event\":\"error\",\"code\":\"bind_failed\",\"message\":\"%s\"}",
			         json_escape(e.what()).c_str());
			fprintf(stderr, "[vd-bridge] %s\n", e.what());
			ipc.send_status(msg);
			return false;
		}

		char buf[256];
		snprintf(buf, sizeof buf,
		         "{\"event\":\"listening\",\"controlPort\":%u,\"discoveryPort\":%u,\"pairing\":%s,\"encrypted\":%s}",
		         bound_control, bound_discovery, pairing.load() ? "true" : "false",
		         (cfg.encrypt_local and discovery_key) ? "true" : "false");
		ipc.send_status(buf);

		accept_th = std::thread([this] { accept_loop(); });
		sender_th = std::thread([this] { sender_loop(); });
		audio_sender_th = std::thread([this] { audio_sender_loop(); });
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
			free_bits.clear();
			awaiting_idr = false;
			idr_requested = false;
			send_cv.notify_all();
		}
		{
			std::lock_guard lk(audio_queue_mutex);
			for (auto & slot: audio_ring)
				slot.chan.reset();
			audio_head = 0;
			audio_count = 0;
			audio_cv.notify_all();
		}
		if (sender_th.joinable())
			sender_th.join();
		if (audio_sender_th.joinable())
			audio_sender_th.join();
		std::vector<std::unique_ptr<Task>> rs;
		{
			std::lock_guard lk(tasks_mutex);
			rs = std::move(readers);
		}
		for (auto & t: rs)
			if (t->th.joinable())
				t->th.join();
		close_bound_sockets();
	}

	void submit_video(uint32_t pose_id, bool is_idr, uint16_t enc_ms_x10,
	                  std::span<const uint8_t> eye0, std::span<const uint8_t> eye1, bool dual)
	{
		if (active_source.load(std::memory_order_acquire) != Source::vr)
			return;
		if (not is_connected.load(std::memory_order_acquire) or eye0.empty() or (dual and eye1.empty()))
			return;
		frames_submitted.fetch_add(1, std::memory_order_relaxed);
		PoseEntry pe = lookup_pose(pose_id);
		if (not pe.valid)
		{
			bool emit_idr = false;
			{
				std::lock_guard lk(send_mutex);
				frames_dropped.fetch_add(1, std::memory_order_relaxed);
				awaiting_idr = true;
				if (not sender_busy and not idr_requested and not quit and is_connected.load(std::memory_order_acquire))
				{
					idr_requested = true;
					emit_idr = true;
				}
			}
			if (emit_idr)
			{
				idr_requested_count.fetch_add(1, std::memory_order_relaxed);
				ipc.send_status("{\"event\":\"request_idr\"}");
			}
			return;
		}

		std::array<std::vector<uint8_t>, 2> bits;
		bool drop_frame = false;
		bool send_req_idr = false;
		{
			std::lock_guard lk(send_mutex);
			if (sender_busy and awaiting_idr)
			{
				frames_dropped.fetch_add(1, std::memory_order_relaxed);
				drop_frame = true;
			}
			else
			{
				size_t dropped = 0;
				bool queued_video = false;
				if (not send_queue.empty())
				{
					for (auto it = send_queue.begin(); it != send_queue.end();)
					{
						if (not it->fmt)
						{
							queued_video = true;
							// Do not let an incoming P-frame evict a queued IDR.
							if (not is_idr and it->md.is_sync_frame)
							{
								++it;
								continue;
							}
							++dropped;
							recycle_bits_locked(it->bits);
							it = send_queue.erase(it);
						}
						else
						{
							++it;
						}
					}
				}
				if (queued_video)
				{
					frames_dropped.fetch_add(dropped, std::memory_order_relaxed);
					if (not is_idr)
					{
						frames_dropped.fetch_add(1, std::memory_order_relaxed);
						awaiting_idr = true;
						if (not sender_busy and not idr_requested)
						{
							idr_requested = true;
							send_req_idr = true;
						}
						drop_frame = true;
					}
					else
					{
						awaiting_idr = false;
						idr_requested = false;
					}
				}
				else if (awaiting_idr)
				{
					if (not is_idr)
					{
						frames_dropped.fetch_add(1, std::memory_order_relaxed);
						if (not sender_busy and not idr_requested)
						{
							idr_requested = true;
							send_req_idr = true;
						}
						drop_frame = true;
					}
					else
					{
						awaiting_idr = false;
						idr_requested = false;
					}
				}
				else if (is_idr)
				{
					idr_requested = false;
				}
			}
			if (not drop_frame)
			{
				for (size_t i = 0; i < (dual ? 2u : 1u) and not free_bits.empty(); ++i)
				{
					bits[i] = std::move(free_bits.back());
					free_bits.pop_back();
				}
			}
		}
		if (drop_frame)
		{
			if (send_req_idr)
			{
				idr_requested_count.fetch_add(1, std::memory_order_relaxed);
				ipc.send_status("{\"event\":\"request_idr\"}");
			}
			return;
		}

		std::shared_ptr<Channel> v;
		bool annexb_out = use_annexb.load(std::memory_order_acquire);
		uint32_t ew = 0, eh = 0;
		{
			std::lock_guard lk(m);
			v = ch[video];
			ew = cfg.eye_w;
			eh = cfg.eye_h;
		}
		uint32_t rw = (ew * 3 / 2 + 1) & ~1u, rh = (eh * 3 / 2 + 1) & ~1u;
		if (not v)
		{
			std::lock_guard lk(send_mutex);
			if (is_idr)
				awaiting_idr = true;
			recycle_bits_locked(bits);
			return;
		}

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
			md.pose.fov[e] = pe.fov_ports[e];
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
		out.dual = dual;
		if (annexb_out)
		{
			bits[0].assign(eye0.begin(), eye0.end());
			if (dual)
				bits[1].assign(eye1.begin(), eye1.end());
		}
		else
		{
			annexb_to_avcc(eye0, bits[0]);
			if (dual)
				annexb_to_avcc(eye1, bits[1]);
		}
		out.bits = std::move(bits);
		out.md.data_size = int32_t(out.bits[0].size());

		std::lock_guard lk(send_mutex);
		send_queue.push_back(std::move(out));
		send_cv.notify_one();
	}

	void submit_desktop_video(uint8_t stream_idx, bool is_idr, uint16_t enc_ms_x10, uint16_t w, uint16_t h,
	                          std::span<const uint8_t> annexb)
	{
		if (active_source.load(std::memory_order_acquire) != Source::desktop)
			return;
		if (not is_connected.load(std::memory_order_acquire) or annexb.empty() or w == 0 or h == 0)
			return;

		std::shared_ptr<Channel> v;
		uint32_t fps_cur = 60;
		size_t mon_count = 1;
		{
			std::lock_guard lk(m);
			v = ch[video];
			fps_cur = desktop_fps;
			mon_count = std::min<size_t>(std::max<size_t>(desktop_monitors.size(), 1), 4);
		}
		if (not v or size_t(stream_idx) >= mon_count)
			return;

		if (stream_idx == 0)
			frames_submitted.fetch_add(1, std::memory_order_relaxed);

		std::array<std::vector<uint8_t>, 2> bits;
		bool drop_frame = false;
		bool send_req_idr = false;
		{
			std::lock_guard lk(send_mutex);
			if (stream_idx > 0)
			{
				if (awaiting_idr)
					return;
				for (auto it = send_queue.begin(); it != send_queue.end();)
				{
					if (not it->fmt and it->is_slice and it->sh.stream_index == int32_t(stream_idx))
					{
						if (not is_idr and it->slice_idr)
						{
							++it;
							continue;
						}
						recycle_bits_locked(it->bits);
						it = send_queue.erase(it);
					}
					else
					{
						++it;
					}
				}
			}
			else if (sender_busy and awaiting_idr)
			{
				frames_dropped.fetch_add(1, std::memory_order_relaxed);
				drop_frame = true;
			}
			else
			{
				size_t dropped = 0;
				bool queued_video = false;
				for (auto it = send_queue.begin(); it != send_queue.end();)
				{
					if (not it->fmt and not it->is_slice)
					{
						queued_video = true;
						if (not is_idr and it->md.is_sync_frame)
						{
							++it;
							continue;
						}
						++dropped;
						recycle_bits_locked(it->bits);
						it = send_queue.erase(it);
					}
					else
					{
						++it;
					}
				}
				if (queued_video)
				{
					frames_dropped.fetch_add(dropped, std::memory_order_relaxed);
					if (not is_idr)
					{
						frames_dropped.fetch_add(1, std::memory_order_relaxed);
						awaiting_idr = true;
						if (not sender_busy and not idr_requested)
						{
							idr_requested = true;
							send_req_idr = true;
						}
						drop_frame = true;
					}
					else
					{
						awaiting_idr = false;
						idr_requested = false;
					}
				}
				else if (awaiting_idr)
				{
					if (not is_idr)
					{
						frames_dropped.fetch_add(1, std::memory_order_relaxed);
						if (not sender_busy and not idr_requested)
						{
							idr_requested = true;
							send_req_idr = true;
						}
						drop_frame = true;
					}
					else
					{
						awaiting_idr = false;
						idr_requested = false;
					}
				}
				else if (is_idr)
				{
					idr_requested = false;
				}
			}
			if (not drop_frame and not free_bits.empty())
			{
				bits[0] = std::move(free_bits.back());
				free_bits.pop_back();
			}
		}
		if (drop_frame)
		{
			if (send_req_idr)
			{
				idr_requested_count.fetch_add(1, std::memory_order_relaxed);
				ipc.send_status("{\"event\":\"request_desktop_idr\"}");
			}
			return;
		}

		bool annexb_out = use_annexb.load(std::memory_order_acquire);
		if (annexb_out)
			bits[0].assign(annexb.begin(), annexb.end());
		else
			annexb_to_avcc(annexb, bits[0]);

		int64_t now = now_ns();
		int64_t ts_us = now / 1000;
		Outgoing out;
		out.chan = std::move(v);
		if (stream_idx == 0)
		{
			float ft_ms = 1000.0f / float(std::max<uint32_t>(fps_cur, 1));
			FrameMetadata md{};
			md.timestamp_us = ts_us;
			md.frame_index = ++desktop_frame_idx;
			md.source = Source::desktop;
			md.is_sync_frame = is_idr ? 1 : 0;
			md.frame_time_ms = ft_ms;
			md.game_time_ms = last_submit_ns ? float(double(now - last_submit_ns) / 1e6) : ft_ms;
			last_submit_ns = now;
			md.encode_time_ms = float(enc_ms_x10) * 0.1f;
			md.render_width = int32_t(w);
			md.render_height = int32_t(h);
			md.data_size = int32_t(bits[0].size());
			last_desktop_ts_us.store(ts_us, std::memory_order_relaxed);
			out.md = md;
		}
		else
		{
			int64_t primary_ts = last_desktop_ts_us.load(std::memory_order_relaxed);
			out.is_slice = true;
			out.slice_idr = is_idr;
			out.sh = SliceHeader{
			        .timestamp_us = primary_ts ? primary_ts : ts_us,
			        .stream_index = int32_t(stream_idx),
			        .data_size = int32_t(bits[0].size()),
			};
		}
		out.bits = std::move(bits);

		std::lock_guard lk(send_mutex);
		send_queue.push_back(std::move(out));
		send_cv.notify_one();
	}

	void send_audio(uint32_t src_rate, std::span<const uint8_t> pcm_bytes)
	{
		size_t usable = pcm_bytes.size() & ~size_t(3);
		if (not is_connected.load(std::memory_order_acquire) or usable == 0)
			return;
		audio_src_hz.store(src_rate, std::memory_order_relaxed);
		std::shared_ptr<Channel> a;
		{
			std::lock_guard lk(audio_ch_mutex);
			a = audio_ch;
		}
		if (not a)
			return;
		std::lock_guard lk(audio_queue_mutex);
		if (audio_count == kAudioRingSlots)
		{
			audio_head = (audio_head + 1) % kAudioRingSlots;
			--audio_count;
			audio_drops.fetch_add(1, std::memory_order_relaxed);
		}
		size_t tail = (audio_head + audio_count) % kAudioRingSlots;
		audio_ring[tail].chan = std::move(a);
		audio_ring[tail].src_rate = src_rate;
		audio_ring[tail].pcm.assign(pcm_bytes.begin(), pcm_bytes.begin() + usable);
		++audio_count;
		audio_cv.notify_one();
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
			if (hand == 0 or hand == 1)
			{
				float amp = float(s.number("amplitude").value_or(s.number("amp").value_or(0.0)));
				amp = std::clamp(amp, 0.0f, 1.0f);
				double dur_s = 0.05;
				if (auto d = s.number("duration"))
					dur_s = *d;
				else if (auto dms = s.number("dur"))
					dur_s = (*dms < 0.0) ? 0.03 : (*dms / 1000.0);
				std::lock_guard lk(haptic_mutex);
				if (amp <= 0.0f)
				{
					haptic_amp[hand] = 0.0f;
					haptic_until[hand] = 0;
				}
				else
				{
					haptic_amp[hand] = amp;
					int64_t hold = std::max(int64_t(std::clamp(dur_s, 0.0, 5.0) * 1e9), int64_t(2e9 / cfg.fps));
					haptic_until[hand] = now_ns() + hold;
				}
			}
		}
		else if (type == "ssw")
		{
			auto mode = s.string("mode").value_or("headset");
			bool emit_fg = false, half = false;
			int sw = 0;
			bool conn = false;
			{
				std::lock_guard lk(m);
				if (mode == "on")
					cfg.ssw_mode = SswMode::on;
				else if (mode == "off")
					cfg.ssw_mode = SswMode::off;
				else
					cfg.ssw_mode = SswMode::headset;
				conn = is_connected.load(std::memory_order_acquire);
				update_spacewarp_locked(conn, emit_fg, half, sw);
			}
			if (emit_fg)
				emit_spacewarp_state(conn, half, sw);
		}
		else if (type == "reconfigure")
		{
			bool changed = false;
			bool codec_changed = false;
			std::shared_ptr<Channel> ctrl_ch;
			std::string active_codec_payload;
			{
				std::lock_guard lk(m);
				uint32_t new_w = cfg.eye_w, new_h = cfg.eye_h;
				bool new_hevc = cfg.prefer_hevc;
				if (auto ew = s.number("eyeW"))
					new_w = uint32_t(std::clamp(int(std::llround(*ew)), 256, 4096));
				if (auto eh = s.number("eyeH"))
					new_h = uint32_t(std::clamp(int(std::llround(*eh)), 256, 4096));
				if (auto c = s.string("codec"))
					new_hevc = (*c != "h264");
				if (new_w != cfg.eye_w or new_h != cfg.eye_h or new_hevc != cfg.prefer_hevc)
				{
					cfg.eye_w = new_w;
					cfg.eye_h = new_h;
					cfg.prefer_hevc = new_hevc;
					if (active_source.load(std::memory_order_acquire) == Source::vr)
					{
						changed = true;
						std::string active = std::to_string(int(effective_codec_locked()));
						if (streamer.raw(key_active_codec) != active)
						{
							streamer.set_raw(key_active_codec, active);
							codec_changed = true;
							if (ch[control])
							{
								ctrl_ch = ch[control];
								active_codec_payload = setting_changed_payload(key_active_codec, active);
							}
						}
					}
				}
			}
			if (codec_changed and ctrl_ch)
				ctrl_ch->send(control_message(Msg::streamer_setting_changed, active_codec_payload));
			if (changed)
				resend_video_format();
		}
		else if (type == "set_source")
		{
			auto mode = s.string("mode").value_or("desktop");
			Source target = (mode == "vr") ? Source::vr : Source::desktop;
			switch_source(target, "ipc_set_source");
		}
		else if (type == "desktop_config")
		{
			std::vector<MonitorFormat> mons;
			if (auto mraw = s.raw("monitors"))
			{
				for (const auto & item: parse_object_array(*mraw))
				{
					MonitorFormat mf;
					mf.frame_size.width = int32_t(std::clamp(int(std::llround(item.number("w").value_or(1920))), 128, 4096));
					mf.frame_size.height = int32_t(std::clamp(int(std::llround(item.number("h").value_or(1080))), 128, 4096));
					mf.bounds.x = int32_t(std::llround(item.number("bx").value_or(0)));
					mf.bounds.y = int32_t(std::llround(item.number("by").value_or(0)));
					mf.bounds.width = int32_t(std::max<long long>(1LL, std::llround(item.number("bw").value_or(double(mf.frame_size.width)))));
					mf.bounds.height = int32_t(std::max<long long>(1LL, std::llround(item.number("bh").value_or(double(mf.frame_size.height)))));
					mons.push_back(mf);
					if (mons.size() >= 4)
						break;
				}
			}
			bool need_resend = false;
			std::shared_ptr<Channel> ctrl_ch;
			std::vector<std::pair<const char *, std::string>> changes;
			{
				std::lock_guard lk(m);
				VideoFormat old_vf = current_video_format();
				if (not mons.empty())
					desktop_monitors = std::move(mons);
				if (auto fps_n = s.number("fps"))
					desktop_fps = uint32_t(std::clamp(int(std::llround(*fps_n)), 10, 120));
				if (auto c = s.string("codec"))
					desktop_hevc = (*c != "h264");
				bool can_switch = s.boolean("canSwitch").value_or(desktop_monitors.size() > 1);
				bool can_add = s.boolean("canAdd").value_or(true);
				bool can_remove = s.boolean("canRemove").value_or(false);
				auto set_if_changed = [&](const char * k, const std::string & val) {
					if (streamer.raw(k) != val)
					{
						streamer.set_raw(k, val);
						changes.emplace_back(k, val);
					}
				};
				set_if_changed(key_can_switch_monitor, can_switch ? "true" : "false");
				set_if_changed(key_can_add_monitor, can_add ? "true" : "false");
				set_if_changed(key_can_remove_monitor, can_remove ? "true" : "false");
				if (active_source.load(std::memory_order_acquire) == Source::desktop)
				{
					std::string active = std::to_string(int(effective_codec_locked()));
					set_if_changed(key_active_codec, active);
					VideoFormat new_vf = current_video_format();
					need_resend = std::memcmp(&old_vf, &new_vf, sizeof new_vf) != 0;
				}
				ctrl_ch = ch[control];
			}
			if (ctrl_ch)
			{
				for (const auto & [k, v]: changes)
					ctrl_ch->send(control_message(Msg::streamer_setting_changed, setting_changed_payload(k, v)));
			}
			if (need_resend)
				resend_video_format();
		}
		else if (type == "games")
		{
			std::vector<GameEntry> next_games;
			if (auto lraw = s.raw("list"))
			{
				for (const auto & item: parse_object_array(*lraw))
				{
					uint64_t app_id = uint64_t(std::max<long long>(0LL, std::llround(item.number("appId").value_or(0))));
					if (app_id == 0)
						continue;
					GamePlatform plat = GamePlatform(uint8_t(std::clamp(int(std::llround(item.number("platform").value_or(double(int(GamePlatform::steam))))), 0, 2)));
					bool run = item.boolean("running").value_or(false);
					next_games.push_back(GameEntry{plat, app_id, run});
				}
			}
			std::vector<GameEntry> exited;
			std::shared_ptr<Channel> ctrl_ch;
			{
				std::lock_guard lk(m);
				for (const auto & prev: games_list)
				{
					if (not prev.running)
						continue;
					bool still_running = false;
					for (const auto & ng: next_games)
					{
						if (ng.platform == prev.platform and ng.id == prev.id and ng.running)
						{
							still_running = true;
							break;
						}
					}
					if (not still_running)
						exited.push_back(prev);
				}
				if (not next_games.empty())
					games_list = std::move(next_games);
				ctrl_ch = ch[control];
			}
			if (ctrl_ch)
			{
				for (const auto & ex: exited)
				{
					auto p = game_id_payload(ex.platform, ex.id);
					ctrl_ch->send(control_message(Msg::game_exited, std::string(p.begin(), p.end())));
				}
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
	std::thread accept_th, sender_th, audio_sender_th;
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
	std::atomic<bool> use_annexb{true};
	int current_spacewarp = 0;
	bool last_ssw_half_rate = false;
	float ipd = default_ipd_m;
	std::array<FovRad, 2> fov = kDefaultFov;
	std::array<FovPort, 2> fov_ports{to_fov_port(kDefaultFov[0]), to_fov_port(kDefaultFov[1])};
	std::atomic<bool> is_connected{false};
	std::atomic<bool> mic_on{true};
	std::atomic<Source> active_source{Source::vr};
	std::atomic<bool> reset_desktop_input{false};
	std::vector<MonitorFormat> desktop_monitors;
	uint32_t desktop_fps = 60;
	bool desktop_hevc = true;
	int32_t desktop_frame_idx = 0;
	std::atomic<int64_t> last_desktop_ts_us{0};
	std::vector<GameEntry> games_list;
	int32_t last_reported_desk_fps = -1;
	int32_t last_reported_desk_mbps = -1;
	bool last_reported_extra_disp = false;
	bool have_reported_desk_prefs = false;
	std::string peer_ip;

	std::mutex ring_mutex;
	std::array<PoseEntry, 64> pose_ring{};
	size_t pose_ring_pos = 0;
	std::atomic<uint32_t> pose_seq{0};

	std::mutex haptic_mutex;
	std::array<float, 2> haptic_amp{};
	std::array<int64_t, 2> haptic_until{};
	int64_t last_submit_ns = 0;
	std::atomic<uint64_t> frames_submitted{0};
	std::atomic<uint64_t> frames_sent{0};
	std::atomic<uint64_t> frames_dropped{0};
	std::atomic<uint64_t> send_errors{0};
	std::atomic<uint64_t> idr_requested_count{0};
	std::atomic<uint64_t> idr_sent{0};
	std::atomic<uint64_t> audio_packets_sent{0};
	std::atomic<uint64_t> audio_drops{0};
	std::atomic<uint64_t> audio_send_errors{0};
	std::atomic<uint32_t> audio_src_hz{48000};
	std::atomic<uint64_t> audio_epoch{0};
	std::atomic<int64_t> last_cursor_log_ns{0};
	std::atomic<int64_t> last_unhandled_log_ns{0};

	std::mutex stats_mutex;
	int64_t stats_window_start_ns = 0;
	uint64_t stats_bytes_window = 0;
	int64_t stats_send_ns_sum = 0;
	int64_t stats_send_ns_max = 0;
	uint64_t stats_send_samples = 0;
	uint64_t stats_tracking_window = 0;

	struct Outgoing
	{
		std::shared_ptr<Channel> chan;
		std::optional<VideoFormat> fmt;
		FrameMetadata md{};
		SliceHeader sh{};
		bool is_slice = false;
		bool slice_idr = false;
		std::array<std::vector<uint8_t>, 2> bits;
		bool dual = false;
	};
	std::mutex send_mutex;
	std::condition_variable send_cv;
	std::deque<Outgoing> send_queue;
	std::vector<std::vector<uint8_t>> free_bits;
	bool awaiting_idr = false;
	bool sender_busy = false;
	bool idr_requested = false;

	static constexpr size_t kAudioRingSlots = 32;
	struct AudioSlot
	{
		std::shared_ptr<Channel> chan;
		uint32_t src_rate = 48000;
		std::vector<uint8_t> pcm;
	};
	std::mutex audio_queue_mutex;
	std::condition_variable audio_cv;
	std::array<AudioSlot, kAudioRingSlots> audio_ring{};
	size_t audio_head = 0;
	size_t audio_count = 0;
	AudioPipeline audio_pipeline;

	void close_bound_sockets()
	{
		for (int & fd: listen_fd)
			if (fd >= 0)
				::close(std::exchange(fd, -1));
		if (udp_fd >= 0)
			::close(std::exchange(udp_fd, -1));
	}

	void recycle_bits_locked(std::array<std::vector<uint8_t>, 2> & b)
	{
		for (auto & v: b)
		{
			if (v.capacity() > 0 and free_bits.size() < 4)
			{
				v.clear();
				free_bits.push_back(std::move(v));
			}
		}
	}

	void purge_video_queue_locked()
	{
		for (auto it = send_queue.begin(); it != send_queue.end();)
		{
			if (not it->fmt)
			{
				recycle_bits_locked(it->bits);
				it = send_queue.erase(it);
			}
			else
			{
				++it;
			}
		}
	}

	void reset_stats_window()
	{
		std::lock_guard lk(stats_mutex);
		stats_window_start_ns = now_ns();
		stats_bytes_window = 0;
		stats_send_ns_sum = 0;
		stats_send_ns_max = 0;
		stats_send_samples = 0;
		stats_tracking_window = 0;
	}

	void maybe_emit_stats()
	{
		if (not is_connected.load(std::memory_order_acquire))
			return;
		int64_t now = now_ns();
		uint64_t bytes = 0, samples = 0, trk = 0;
		int64_t sum_ns = 0, max_ns = 0;
		double dt_s = 0.0;
		{
			std::lock_guard lk(stats_mutex);
			if (stats_window_start_ns == 0)
			{
				stats_window_start_ns = now;
				return;
			}
			int64_t dt_ns = now - stats_window_start_ns;
			if (dt_ns < 2'000'000'000)
				return;
			dt_s = double(dt_ns) / 1e9;
			stats_window_start_ns = now;
			bytes = std::exchange(stats_bytes_window, 0);
			sum_ns = std::exchange(stats_send_ns_sum, 0);
			max_ns = std::exchange(stats_send_ns_max, 0);
			samples = std::exchange(stats_send_samples, 0);
			trk = std::exchange(stats_tracking_window, 0);
		}
		size_t q_depth = 0;
		{
			std::lock_guard lk(send_mutex);
			q_depth = send_queue.size();
		}
		VideoFormat vf;
		{
			std::lock_guard lk(m);
			vf = current_video_format();
		}
		double mbps = dt_s > 0.0 ? (double(bytes) * 8.0) / (dt_s * 1e6) : 0.0;
		double send_avg_ms = samples > 0 ? (double(sum_ns) / double(samples) / 1e6) : 0.0;
		double send_max_ms = double(max_ns) / 1e6;
		double trk_hz = dt_s > 0.0 ? double(trk) / dt_s : 0.0;
		const char * codec_str = vf.codec == VideoCodec::hevc ? "hevc" : "h264";
		bool annexb = use_annexb.load(std::memory_order_acquire);
		bool encrypted = cfg.encrypt_local and discovery_key.has_value();

		uint64_t sub = frames_submitted.load(std::memory_order_relaxed);
		uint64_t snt = frames_sent.load(std::memory_order_relaxed);
		uint64_t drp = frames_dropped.load(std::memory_order_relaxed);
		uint64_t serr = send_errors.load(std::memory_order_relaxed);
		uint64_t ireq = idr_requested_count.load(std::memory_order_relaxed);
		uint64_t isent = idr_sent.load(std::memory_order_relaxed);
		uint64_t apkt = audio_packets_sent.load(std::memory_order_relaxed);
		uint64_t adrp = audio_drops.load(std::memory_order_relaxed);
		uint32_t ahz = audio_src_hz.load(std::memory_order_relaxed);

		char msg[768];
		snprintf(msg, sizeof msg,
		         "{\"event\":\"stats\",\"source\":\"%s\",\"submitted\":%llu,\"sent\":%llu,\"dropped\":%llu,"
		         "\"sendErrors\":%llu,\"idrReq\":%llu,\"idrSent\":%llu,"
		         "\"mbps\":%.2f,\"sendMsAvg\":%.2f,\"sendMsMax\":%.2f,\"qDepth\":%zu,"
		         "\"audioPkts\":%llu,\"audioDrops\":%llu,\"audioSrcHz\":%u,\"trackingHz\":%.1f,"
		         "\"codec\":\"%s\",\"streams\":%d,\"w\":%d,\"h\":%d,\"annexB\":%s,\"encrypted\":%s}",
		         source_mode_str(vf.source),
		         (unsigned long long)sub, (unsigned long long)snt, (unsigned long long)drp,
		         (unsigned long long)serr, (unsigned long long)ireq, (unsigned long long)isent,
		         mbps, send_avg_ms, send_max_ms, q_depth,
		         (unsigned long long)apkt, (unsigned long long)adrp, ahz, trk_hz,
		         codec_str, vf.stream_count, vf.frame_size.width, vf.frame_size.height,
		         annexb ? "true" : "false", encrypted ? "true" : "false");
		ipc.send_status(msg);
		fprintf(stderr,
		        "[vd-bridge] stats [%s] %s %dx%d x%d | sent=%llu drop=%llu err=%llu | %.1f Mbps | send %.2f/%.2f ms | q=%zu | trk=%.0f Hz | aud=%llu (%u Hz, drop=%llu)\n",
		        source_mode_str(vf.source), codec_str, vf.frame_size.width, vf.frame_size.height, vf.stream_count,
		        (unsigned long long)snt, (unsigned long long)drp, (unsigned long long)serr,
		        mbps, send_avg_ms, send_max_ms, q_depth, trk_hz,
		        (unsigned long long)apkt, ahz, (unsigned long long)adrp);
	}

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

	uint32_t record_pose(int32_t vd_idx, const std::array<EyePose, 2> & eyes, const std::array<FovPort, 2> & fp)
	{
		uint32_t seq = pose_seq.fetch_add(1, std::memory_order_relaxed) + 1;
		std::lock_guard lk(ring_mutex);
		pose_ring[pose_ring_pos++ % pose_ring.size()] = {seq, vd_idx, eyes, fp, true};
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
			sender_busy = true;
			lk.unlock();
			int64_t t0 = now_ns();
			bool ok = false;
			size_t bytes = 0;
			if (o.fmt)
			{
				auto msg = video_format_message(*o.fmt);
				bytes = msg.size();
				ok = o.chan->send(msg);
			}
			else if (o.is_slice)
			{
				bytes = send_video_slice(*o.chan, o.sh, o.bits[0]);
				ok = bytes > 0;
			}
			else
			{
				bytes = send_video_frame(*o.chan, o.md, o.bits[0],
				                         o.dual ? std::span<const uint8_t>(o.bits[1]) : std::span<const uint8_t>{});
				ok = bytes > 0;
			}
			int64_t t1 = now_ns();
			if (not ok)
			{
				send_errors.fetch_add(1, std::memory_order_relaxed);
				fprintf(stderr, "[vd-bridge] video send failed\n");
				o.chan->shutdown();
			}
			else if (not o.fmt)
			{
				if (not o.is_slice)
				{
					frames_sent.fetch_add(1, std::memory_order_relaxed);
					if (o.md.is_sync_frame)
						idr_sent.fetch_add(1, std::memory_order_relaxed);
				}
				else if (o.slice_idr)
				{
					idr_sent.fetch_add(1, std::memory_order_relaxed);
				}
				int64_t dt = std::max<int64_t>(0, t1 - t0);
				std::lock_guard slk(stats_mutex);
				stats_bytes_window += bytes;
				stats_send_ns_sum += dt;
				if (dt > stats_send_ns_max)
					stats_send_ns_max = dt;
				++stats_send_samples;
			}
			lk.lock();
			sender_busy = false;
			if (not ok)
				awaiting_idr = true;
			if (not o.fmt)
				recycle_bits_locked(o.bits);
			bool emit_idr = awaiting_idr and not idr_requested and not quit and is_connected.load(std::memory_order_acquire);
			if (emit_idr)
			{
				idr_requested = true;
				lk.unlock();
				idr_requested_count.fetch_add(1, std::memory_order_relaxed);
				ipc.send_status(active_source.load(std::memory_order_acquire) == Source::desktop
				                        ? "{\"event\":\"request_desktop_idr\"}"
				                        : "{\"event\":\"request_idr\"}");
				lk.lock();
			}
		}
	}

	void audio_sender_loop()
	{
		set_rt_qos();
		std::vector<uint8_t> local_pcm;
		std::shared_ptr<Channel> local_chan;
		uint32_t local_rate = 48000;
		uint64_t seen_epoch = audio_epoch.load(std::memory_order_relaxed);
		std::unique_lock lk(audio_queue_mutex);
		while (true)
		{
			audio_cv.wait(lk, [&] { return quit or audio_count > 0; });
			if (quit and audio_count == 0)
				return;
			auto & slot = audio_ring[audio_head];
			local_chan = std::move(slot.chan);
			local_rate = slot.src_rate;
			local_pcm.swap(slot.pcm);
			audio_head = (audio_head + 1) % kAudioRingSlots;
			--audio_count;
			lk.unlock();
			uint64_t cur_epoch = audio_epoch.load(std::memory_order_relaxed);
			if (cur_epoch != seen_epoch)
			{
				seen_epoch = cur_epoch;
				audio_pipeline.reset();
			}
			if (local_chan and is_connected.load(std::memory_order_acquire) and not local_pcm.empty())
				audio_pipeline.push_pcm(local_rate, local_pcm, *local_chan, audio_packets_sent, audio_send_errors);
			local_chan.reset();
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
			ipc.send_status("{\"event\":\"pairing\",\"pairing\":false}");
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
			int pr = ::poll(fds.data(), fds.size(), 100);
			if (pr > 0)
			{
				for (int i = 0; i < ch_count; ++i)
					if (fds[i].revents & POLLIN)
						accept_channel(Ch(i));
				if (udp_fd >= 0 and (fds.back().revents & POLLIN))
					on_datagram();
			}
			maybe_emit_stats();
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
#ifdef NET_SERVICE_TYPE_VI
		int svc = (c == video) ? NET_SERVICE_TYPE_VI : NET_SERVICE_TYPE_VO;
#else
		int svc = -1;
#endif
		tune_socket(fd, c == video, svc);
		if (c == video)
		{
			int sndbuf = std::clamp(std::max(512 * 1024, 2 * std::max(int(cfg.bitrate_bps / 8 / 20), 256 * 1024)), 512 * 1024, 2 * 1024 * 1024);
			setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &sndbuf, sizeof sndbuf);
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
			have_reported_desk_prefs = false;
			last_reported_desk_fps = -1;
			last_reported_desk_mbps = -1;
			last_reported_extra_disp = false;
			last_desktop_ts_us.store(0, std::memory_order_relaxed);
			reset_desktop_input.store(true, std::memory_order_relaxed);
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

	VideoCodec effective_codec_locked() const
	{
		bool want_hevc = (active_source.load(std::memory_order_acquire) == Source::desktop) ? desktop_hevc : cfg.prefer_hevc;
		return (want_hevc and headset_hevc) ? VideoCodec::hevc : VideoCodec::h264;
	}

	VideoFormat current_video_format() const
	{
		if (active_source.load(std::memory_order_acquire) == Source::desktop)
			return make_desktop_video_format(effective_codec_locked(), int32_t(desktop_fps), desktop_monitors);
		VideoFormat f;
		f.source = Source::vr;
		f.codec = effective_codec_locked();
		f.frame_rate = int32_t(cfg.fps);
		f.frame_size = {int32_t(cfg.sbs ? cfg.eye_w * 2 : cfg.eye_w), int32_t(cfg.eye_h)};
		f.stream_count = cfg.sbs ? 1 : 2;
		int32_t rw = int32_t((cfg.eye_w * 3 / 2 + 1) & ~1u);
		int32_t rh = int32_t((cfg.eye_h * 3 / 2 + 1) & ~1u);
		f.bounds = {0, 0, rw, rh};
		return f;
	}

	void switch_source(Source target, const char * reason)
	{
		std::shared_ptr<Channel> ctrl_ch, v;
		std::vector<std::pair<const char *, std::string>> changes;
		VideoFormat vf;
		bool send_vf = false;
		{
			std::lock_guard lk(m);
			active_source.store(target, std::memory_order_release);
			reset_desktop_input.store(true, std::memory_order_release);
			std::string src_raw = std::to_string(int(target));
			if (streamer.raw(key_streaming_source) != src_raw)
			{
				streamer.set_raw(key_streaming_source, src_raw);
				changes.emplace_back(key_streaming_source, src_raw);
			}
			std::string codec_raw = std::to_string(int(effective_codec_locked()));
			if (streamer.raw(key_active_codec) != codec_raw)
			{
				streamer.set_raw(key_active_codec, codec_raw);
				changes.emplace_back(key_active_codec, codec_raw);
			}
			ctrl_ch = ch[control];
			v = ch[video];
			send_vf = have_mobile and v and is_connected.load(std::memory_order_acquire);
			if (send_vf)
				vf = current_video_format();
		}
		if (ctrl_ch)
		{
			for (const auto & [k, val]: changes)
				ctrl_ch->send(control_message(Msg::streamer_setting_changed, setting_changed_payload(k, val)));
		}
		if (send_vf)
		{
			std::lock_guard sk(send_mutex);
			purge_video_queue_locked();
			awaiting_idr = true;
			idr_requested = false;
			send_queue.push_back(Outgoing{.chan = std::move(v), .fmt = vf});
			send_cv.notify_one();
		}
		fprintf(stderr, "[vd-bridge] streaming source -> %s (%s)\n", source_mode_str(target), reason ? reason : "");
		char status[256];
		snprintf(status, sizeof status, "{\"event\":\"source\",\"mode\":\"%s\",\"reason\":\"%s\"}",
		         source_mode_str(target), json_escape(reason ? reason : "").c_str());
		ipc.send_status(status);
		if (send_vf)
		{
			idr_requested_count.fetch_add(1, std::memory_order_relaxed);
			ipc.send_status(target == Source::desktop ? "{\"event\":\"request_desktop_idr\"}" : "{\"event\":\"request_idr\"}");
		}
	}

	void update_connection()
	{
		bool now = false;
		std::shared_ptr<Channel> v;
		std::string name, ip, codec_str;
		VideoFormat vf;
		uint32_t ew = 0, eh = 0;
		bool emit_fg = false, half = false;
		int sw = 0;
		bool emit_cached_desk_prefs = false;
		int32_t cached_fps = 60, cached_mbps = 35;
		bool cached_extra = false;
		{
			std::lock_guard lk(m);
			now = have_mobile and ch[control] and ch[data] and ch[video];
			v = ch[video];
			name = hmd_title;
			ip = peer_ip;
			ew = cfg.eye_w;
			eh = cfg.eye_h;
			vf = current_video_format();
			codec_str = vf.codec == VideoCodec::hevc ? "hevc" : "h264";
			update_spacewarp_locked(now, emit_fg, half, sw);
			if (now and have_reported_desk_prefs)
			{
				emit_cached_desk_prefs = true;
				cached_fps = last_reported_desk_fps;
				cached_mbps = last_reported_desk_mbps;
				cached_extra = last_reported_extra_disp;
			}
		}
		bool was = is_connected.exchange(now);
		if (now and not was)
		{
			audio_epoch.fetch_add(1, std::memory_order_relaxed);
			reset_stats_window();
			{
				std::lock_guard sk(send_mutex);
				purge_video_queue_locked();
				awaiting_idr = true;
				idr_requested = false;
				send_queue.push_back(Outgoing{.chan = std::move(v), .fmt = vf});
				send_cv.notify_one();
			}
			char status[512];
			snprintf(status, sizeof status,
			         "{\"event\":\"connected\",\"source\":\"%s\",\"displayName\":\"%s\",\"ip\":\"%s\","
			         "\"eyeW\":%u,\"eyeH\":%u,\"fps\":%u,\"codec\":\"%s\",\"encrypted\":%s,"
			         "\"spacewarp\":%d,\"halfRate\":%s}",
			         source_mode_str(vf.source), json_escape(name).c_str(), json_escape(ip).c_str(),
			         ew, eh, cfg.fps, codec_str.c_str(),
			         (cfg.encrypt_local and discovery_key) ? "true" : "false",
			         sw, half ? "true" : "false");
			ipc.send_status(status);
			if (emit_cached_desk_prefs)
			{
				char pmsg[160];
				snprintf(pmsg, sizeof pmsg, "{\"event\":\"desktop_prefs\",\"fps\":%d,\"bitrateMbps\":%d,\"extraDisplay\":%s}",
				         cached_fps, cached_mbps, cached_extra ? "true" : "false");
				ipc.send_status(pmsg);
			}
			if (emit_fg)
				emit_spacewarp_state(false, half, sw);
			idr_requested_count.fetch_add(1, std::memory_order_relaxed);
			ipc.send_status(vf.source == Source::desktop ? "{\"event\":\"request_desktop_idr\"}" : "{\"event\":\"idr\"}");
		}
		else if (emit_fg)
		{
			emit_spacewarp_state(false, half, sw);
		}
		if (was and not now)
		{
			audio_epoch.fetch_add(1, std::memory_order_relaxed);
			{
				std::lock_guard ak(audio_queue_mutex);
				for (auto & slot: audio_ring)
					slot.chan.reset();
				audio_head = 0;
				audio_count = 0;
			}
			{
				std::lock_guard sk(send_mutex);
				purge_video_queue_locked();
				awaiting_idr = false;
				idr_requested = false;
			}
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
			std::string streamer_json;
			{
				std::lock_guard lk(m);
				streamer_json = streamer.to_json();
			}
			chan->send(control_message(Msg::reload_streamer_settings, streamer_json));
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
				if (cfg.trace_desktop_input and (type == Msg::reload_mobile_settings or type == Msg::reload_user_settings))
				{
					fprintf(stderr, "[vd-bridge] trace %s: %s\n",
					        type == Msg::reload_mobile_settings ? "mobile_settings" : "user_settings",
					        sanitize_log_preview(text, 512).c_str());
				}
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
				if (type == Msg::streamer_setting_changed)
				{
					fprintf(stderr, "[vd-bridge] control: streamer_setting_changed %s\n",
					        sanitize_log_preview(text, 160).c_str());
				}
				else if (cfg.trace_desktop_input)
				{
					fprintf(stderr, "[vd-bridge] trace %s: %s\n",
					        type == Msg::mobile_setting_changed ? "mobile_setting_changed" : "user_setting_changed",
					        sanitize_log_preview(text, 160).c_str());
				}
				Settings chg;
				if (not chg.parse(text))
					return;
				// Some clients select the source via settings instead of show_desktop.
				// Run the full format/keyframe transition before merging the setting.
				if (type == Msg::streamer_setting_changed)
				{
					auto src = chg.number(key_streaming_source);
					if (src && (*src == int(Source::desktop) || *src == int(Source::vr)))
					{
						const Source target = *src == int(Source::vr) ? Source::vr : Source::desktop;
						if (target != active_source.load(std::memory_order_acquire))
							switch_source(target, "headset_setting");
					}
				}
				std::lock_guard lk(m);
				Settings & s = type == Msg::user_setting_changed ? user
				             : type == Msg::mobile_setting_changed ? mobile
				                                                   : streamer;
				s.merge(chg);
				break;
			}
			case Msg::force_key_frame:
				idr_requested_count.fetch_add(1, std::memory_order_relaxed);
				ipc.send_status(active_source.load(std::memory_order_acquire) == Source::desktop
				                        ? "{\"event\":\"request_desktop_idr\"}"
				                        : "{\"event\":\"request_idr\"}");
				return;
			case Msg::restart_stream:
				resend_video_format();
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
				std::vector<GameEntry> snap;
				{
					std::lock_guard lk(m);
					snap = games_list;
				}
				auto g = games_payload(snap);
				send_control(Msg::games, std::string(g.begin(), g.end()));
				return;
			}
			case Msg::switch_monitor:
				fprintf(stderr, "[vd-bridge] control: switch_monitor (len=%zu)\n", payload.size());
				ipc.send_status("{\"event\":\"switch_monitor\"}");
				return;
			case Msg::launch_steamvr:
				fprintf(stderr, "[vd-bridge] control: launch_steamvr (len=%zu)\n", payload.size());
				switch_source(Source::vr, "launch_steamvr");
				ipc.send_status("{\"event\":\"launch_steamvr\"}");
				return;
			case Msg::exit_steamvr:
				fprintf(stderr, "[vd-bridge] control: exit_steamvr (len=%zu)\n", payload.size());
				switch_source(Source::desktop, "exit_steamvr");
				ipc.send_status("{\"event\":\"exit_steamvr\"}");
				return;
			case Msg::show_desktop:
				fprintf(stderr, "[vd-bridge] control: show_desktop (len=%zu)\n", payload.size());
				switch_source(Source::desktop, "show_desktop");
				ipc.send_status("{\"event\":\"show_desktop\"}");
				return;
			case Msg::add_monitor:
				fprintf(stderr, "[vd-bridge] control: add_monitor (len=%zu)\n", payload.size());
				ipc.send_status("{\"event\":\"add_monitor\"}");
				return;
			case Msg::remove_monitor:
				fprintf(stderr, "[vd-bridge] control: remove_monitor (len=%zu)\n", payload.size());
				ipc.send_status("{\"event\":\"remove_monitor\"}");
				return;
			case Msg::set_monitor_portrait:
				fprintf(stderr, "[vd-bridge] control: set_monitor_portrait (len=%zu)\n", payload.size());
				ipc.send_status("{\"event\":\"set_monitor_portrait\"}");
				return;
			case Msg::launch_game:
				if (auto g = parse_game_id(payload))
				{
					fprintf(stderr, "[vd-bridge] control: launch_game platform=%u appId=%llu\n",
					        unsigned(g->platform), (unsigned long long)g->id);
					char msg[128];
					snprintf(msg, sizeof msg, "{\"event\":\"launch_game\",\"platform\":%u,\"appId\":%llu}",
					         unsigned(g->platform), (unsigned long long)g->id);
					ipc.send_status(msg);
				}
				else
				{
					fprintf(stderr, "[vd-bridge] control: launch_game malformed payload (len=%zu)\n", payload.size());
				}
				return;
			case Msg::exit_game:
				if (auto g = parse_game_id(payload))
				{
					fprintf(stderr, "[vd-bridge] control: exit_game platform=%u appId=%llu\n",
					        unsigned(g->platform), (unsigned long long)g->id);
					char msg[128];
					snprintf(msg, sizeof msg, "{\"event\":\"exit_game\",\"platform\":%u,\"appId\":%llu}",
					         unsigned(g->platform), (unsigned long long)g->id);
					ipc.send_status(msg);
				}
				else
				{
					fprintf(stderr, "[vd-bridge] control: exit_game malformed payload (len=%zu)\n", payload.size());
				}
				return;
			case Msg::request_cursor: {
				int64_t now = now_ns();
				int64_t prev = last_cursor_log_ns.load(std::memory_order_relaxed);
				if (prev == 0 or now - prev >= 5'000'000'000)
				{
					last_cursor_log_ns.store(now, std::memory_order_relaxed);
					fprintf(stderr, "[vd-bridge] control: request_cursor (len=%zu)\n", payload.size());
				}
				return;
			}
			default: {
				int64_t now = now_ns();
				int64_t prev = last_unhandled_log_ns.load(std::memory_order_relaxed);
				if (cfg.trace_desktop_input or prev == 0 or now - prev >= 2'000'000'000)
				{
					last_unhandled_log_ns.store(now, std::memory_order_relaxed);
					fprintf(stderr, "[vd-bridge] control: unhandled msg=%u len=%zu\n",
					        unsigned(type), payload.size());
				}
				return;
			}
		}
		if (type != Msg::reload_streamer_settings and type != Msg::streamer_setting_changed)
			apply_mobile();
	}

	void update_spacewarp_locked(bool connected_now, bool & emit_fg, bool & out_half, int & out_sw)
	{
		int sw = int(mobile.number(key_spacewarp).value_or(user.number(key_spacewarp).value_or(0.0)));
		bool half = false;
		if (cfg.ssw_mode == SswMode::on)
			half = true;
		else if (cfg.ssw_mode == SswMode::off)
			half = false;
		else
			half = (sw == 1);
		if (not connected_now)
			half = false;
		current_spacewarp = sw;
		out_sw = sw;
		out_half = half;
		emit_fg = (half != last_ssw_half_rate);
		last_ssw_half_rate = half;
	}

	void emit_spacewarp_state(bool emit_status, bool half, int sw)
	{
		std::string fg = std::string("{\"type\":\"framegen\",\"on\":") + (half ? "true}" : "false}");
		ipc.send_frame(TAG_QUEST_MSG_OUT, {reinterpret_cast<const uint8_t *>(fg.data()), fg.size()});
		if (emit_status)
		{
			char msg[128];
			snprintf(msg, sizeof msg, "{\"event\":\"spacewarp\",\"spacewarp\":%d,\"halfRate\":%s}", sw, half ? "true" : "false");
			ipc.send_status(msg);
		}
	}

	void apply_mobile()
	{
		bool became_ready = false;
		bool emit_fg = false, half = false;
		int sw = 0;
		bool emit_desk_prefs = false;
		int32_t desk_fps = 60, desk_mbps = 35;
		bool desk_extra = false;
		std::shared_ptr<Channel> ctrl_ch;
		std::string active_codec_payload;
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
			fov_ports = {to_fov_port(fov[0]), to_fov_port(fov[1])};
			auto features = mobile.number(key_features);
			headset_hevc = not features or client_decodes_hevc(hmd, uint32_t(*features));
			use_annexb.store(mobile.boolean(key_annexb).value_or(true), std::memory_order_release);
			double d_fps = mobile.number(key_desktop_framerate).value_or(60.0);
			desk_fps = int32_t(std::clamp(int(std::llround(d_fps)), 10, 60));
			double d_br = mobile.number(key_desktop_bitrate).value_or(35.0);
			if (d_br >= 1'000'000.0)
				d_br /= 1'000'000.0;
			else if (d_br >= 1'000.0)
				d_br /= 1'000.0;
			if (auto lim = user.number(key_desktop_bitrate_limit))
			{
				if (*lim > 0.05 and *lim <= 1.0)
					d_br = std::max(8.0, d_br * (*lim));
				else if (*lim >= 5.0 and *lim <= 200.0)
					d_br = std::min(d_br, *lim);
			}
			desk_mbps = int32_t(std::clamp(int(std::llround(d_br)), 8, 100));
			desk_extra = user.boolean(key_extra_display).value_or(false);
			if (not have_reported_desk_prefs or desk_fps != last_reported_desk_fps or
			    desk_mbps != last_reported_desk_mbps or desk_extra != last_reported_extra_disp)
			{
				have_reported_desk_prefs = true;
				last_reported_desk_fps = desk_fps;
				last_reported_desk_mbps = desk_mbps;
				last_reported_extra_disp = desk_extra;
				emit_desk_prefs = true;
			}
			bool conn_now = have_mobile and ch[control] and ch[data] and ch[video] and is_connected.load(std::memory_order_acquire);
			if (conn_now)
				update_spacewarp_locked(conn_now, emit_fg, half, sw);
			std::string active = std::to_string(int(effective_codec_locked()));
			if (streamer.raw(key_active_codec) != active)
			{
				streamer.set_raw(key_active_codec, active);
				if (ch[control])
				{
					ctrl_ch = ch[control];
					active_codec_payload = setting_changed_payload(key_active_codec, active);
				}
			}
		}
		if (ctrl_ch)
			ctrl_ch->send(control_message(Msg::streamer_setting_changed, active_codec_payload));
		if (emit_fg)
			emit_spacewarp_state(true, half, sw);
		bool was_connected = is_connected.load(std::memory_order_acquire);
		if (became_ready)
			update_connection();
		if (emit_desk_prefs and was_connected and is_connected.load(std::memory_order_acquire))
		{
			char msg[160];
			snprintf(msg, sizeof msg, "{\"event\":\"desktop_prefs\",\"fps\":%d,\"bitrateMbps\":%d,\"extraDisplay\":%s}",
			         desk_fps, desk_mbps, desk_extra ? "true" : "false");
			ipc.send_status(msg);
		}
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
			{
				std::lock_guard lk(send_mutex);
				purge_video_queue_locked();
				awaiting_idr = true;
				idr_requested = false;
				send_queue.push_back(Outgoing{.chan = std::move(v), .fmt = vf});
				send_cv.notify_one();
			}
			idr_requested_count.fetch_add(1, std::memory_order_relaxed);
			ipc.send_status(vf.source == Source::desktop ? "{\"event\":\"request_desktop_idr\"}" : "{\"event\":\"idr\"}");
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
			std::string pose_scratch, input_scratch;
			FovJsonCache fov_cache;
			StageOrigin stage;
			std::vector<uint8_t> face_packet;
			int64_t last_face_ns = 0;
			uint8_t reported_tracking = 0;
			uint8_t hand_status[2]{};
			DesktopInputState prev_desktop_input{};
			DesktopStickScroll stick_scroll;
			constexpr size_t kDesktopOff = 12;
			constexpr size_t kDesktopLen = fd_off::controller - kDesktopOff;
			std::array<uint8_t, kDesktopLen> prev_fd_desktop{};
			bool have_prev_fd_desktop = false;
			int64_t last_fd_trace_ns = 0;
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
				if (cfg.trace_desktop_input and size_t(n) >= frame_data_base)
				{
					bool changed = false;
					if (not have_prev_fd_desktop)
					{
						for (size_t i = 0; i < kDesktopLen; ++i)
							if (out[kDesktopOff + i] != 0)
							{
								changed = true;
								break;
							}
					}
					else if (std::memcmp(out.data() + kDesktopOff, prev_fd_desktop.data(), kDesktopLen) != 0)
					{
						changed = true;
					}
					int64_t now = now_ns();
					if (changed and (last_fd_trace_ns == 0 or now - last_fd_trace_ns >= 200'000'000))
					{
						char trace_buf[384];
						size_t pos = 0;
						int shown = 0;
						for (size_t i = 0; i < kDesktopLen; ++i)
						{
							uint8_t v = out[kDesktopOff + i];
							bool diff = have_prev_fd_desktop ? (v != prev_fd_desktop[i]) : (v != 0);
							if (not diff and v == 0)
								continue;
							if (shown >= 20 or pos + 10 >= sizeof trace_buf)
							{
								pos += size_t(snprintf(trace_buf + pos, sizeof trace_buf - pos, " ..."));
								break;
							}
							pos += size_t(snprintf(trace_buf + pos, sizeof trace_buf - pos, "%s%zu=%02x",
							                       shown ? " " : "", kDesktopOff + i, unsigned(v)));
							++shown;
						}
						if (shown > 0)
						{
							fprintf(stderr, "[vd-bridge] trace FrameData[12..93] (len=%d): %s\n", n, trace_buf);
							std::memcpy(prev_fd_desktop.data(), out.data() + kDesktopOff, kDesktopLen);
							have_prev_fd_desktop = true;
							last_fd_trace_ns = now;
						}
					}
				}
				auto sample = decode_tracking(std::span(out.data(), size_t(n)));
				if (not sample)
					continue;

				float cur_ipd = default_ipd_m;
				std::array<FovRad, 2> cur_fov = kDefaultFov;
				std::array<FovPort, 2> cur_fov_ports{};
				{
					std::lock_guard lk(m);
					cur_ipd = ipd;
					cur_fov = fov;
					cur_fov_ports = fov_ports;
				}
				std::array<EyePose, 2> eye_poses{};
				uint32_t next_id = pose_seq.load(std::memory_order_relaxed) + 1;
				if (!stage.resolved && active_source.load(std::memory_order_acquire) == Source::vr)
				{
					stage.observe(*sample);
					if (stage.resolved)
						fprintf(stderr, "[vd-bridge] stage: headY=%.3f floor=%.3f lift=%.3f m\n",
								sample->head.position.y, sample->floor_height, stage.lift);
				}
				// Virtual Desktop sends a single aim-oriented pose per physical controller
				// across all headsets (Quest, Galaxy XR, Pico, Vive Focus, etc.), and
				// driver_vrmin always exposes the Oculus Touch profile. Apply the aim-to-grip
				// conversion unconditionally for physical controllers (hand tracking is
				// excluded inside build_pose_json).
				build_pose_json(next_id, *sample, cur_ipd, cur_fov, eye_poses, pose_scratch, &fov_cache, stage.lift,
				                true);
				// Report each outcome once per hand per connection, without logging poses.
				for (int h = 0; h < 2; ++h)
				{
					const auto count = sample->valid_joints[h];
					if (!count && !(sample->controller[h].tracked & controller_hand_tracked)) continue;
					const uint8_t outcome = count == TrackingSample::joint_count ? 1 : count ? 2 : 4;
					if (hand_status[h] & outcome) continue;
					hand_status[h] |= outcome;
					fprintf(stderr, "[vd-bridge] %s hand: %u/26 consecutive valid joints, frame=%d bytes, skeleton=%s\n",
					        h ? "right" : "left", unsigned(count), n, outcome == 1 ? "forwarded" : "unavailable");
				}
				record_pose(sample->frame_index, eye_poses, cur_fov_ports);
				{
					std::lock_guard slk(stats_mutex);
					++stats_tracking_window;
				}
				ipc.send_frame(TAG_QUEST_MSG_OUT, {reinterpret_cast<const uint8_t *>(pose_scratch.data()), pose_scratch.size()});
				if (active_source.load(std::memory_order_acquire) == Source::vr && is_connected.load(std::memory_order_acquire))
				{
					const int64_t now = now_ns();
					if (now - last_face_ns >= 16'000'000 &&
					    build_face_packet(std::span(out.data(), size_t(n)), face_packet))
					{
						last_face_ns = now;
						ipc.send_frame(TAG_QUEST_MSG_OUT, face_packet);
						if (face_packet[1] & ~reported_tracking)
						{
							reported_tracking |= face_packet[1];
							fprintf(stderr, "[vd-bridge] Tracking received: eyes=%s face=%s\n",
							        (reported_tracking & 3) ? "yes" : "no", (reported_tracking & 4) ? "yes" : "no");
						}
					}
				}
				if (reset_desktop_input.exchange(false, std::memory_order_acquire))
				{
					prev_desktop_input = {};
					stick_scroll = {};
				}
				const bool desktop = active_source.load(std::memory_order_acquire) == Source::desktop;
				bool want_desktop_input = desktop or
				                          sample->desktop.pointer[0].overlay_active or
				                          sample->desktop.pointer[1].overlay_active;
				if (want_desktop_input)
				{
					const int scroll = desktop ? stick_scroll.pixels(*sample, now_ns()) : 0;
					if (build_desktop_input_json(sample->desktop, prev_desktop_input, input_scratch, scroll))
					{
						ipc.send_frame(TAG_QUEST_MSG_OUT,
						               {reinterpret_cast<const uint8_t *>(input_scratch.data()), input_scratch.size()});
					}
					prev_desktop_input = sample->desktop;
				}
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
	setvbuf(stderr, nullptr, _IOLBF, 0);
	BridgeConfig cfg = parse_args(argc, argv);

	IpcClient ipc;
	if (not ipc.connect_loopback(cfg.ipc_port))
	{
		fprintf(stderr, "[vd-bridge] could not connect to ObeliskVRRenderer IPC 127.0.0.1:%u\n", cfg.ipc_port);
		return 1;
	}

	BridgeServer server(cfg, ipc);
	if (not server.start())
	{
		usleep(50'000);
		ipc.close_fd();
		return 2;
	}

	std::atomic<bool> running{true};
	std::thread ipc_reader([&] {
		set_rt_qos();
		uint8_t len_be[4];
		std::vector<uint8_t> buf;
		bool warned_sbs_ignored = false;
		while (running.load(std::memory_order_relaxed))
		{
			if (not ipc.read_exact(len_be, 4))
				break;
			uint32_t total = uint32_t(len_be[0]) << 24 | uint32_t(len_be[1]) << 16 | uint32_t(len_be[2]) << 8 | len_be[3];
			if (total == 0 or total > 16u * 1024u * 1024u)
				break;
			if (buf.size() < total)
				buf.resize(total);
			if (not ipc.read_exact(buf.data(), total))
				break;
			uint8_t tag = buf[0];
			std::span<const uint8_t> body(buf.data() + 1, total - 1);
			if (tag == TAG_VIDEO_IN and body.size() >= 7)
			{
				if (not cfg.sbs)
				{
					if (not warned_sbs_ignored)
					{
						warned_sbs_ignored = true;
						fprintf(stderr, "[vd-bridge] ignoring single-stream 0x01 video in 2-stream per-eye mode\n");
					}
					continue;
				}
				uint32_t pose_id = be32(body.data());
				bool is_idr = body[4] != 0;
				uint16_t enc_ms_x10 = uint16_t(body[5]) << 8 | body[6];
				server.submit_video(pose_id, is_idr, enc_ms_x10, body.subspan(7), {}, false);
			}
			else if (tag == TAG_VIDEO_DUAL_IN and body.size() >= 11)
			{
				if (cfg.sbs)
					continue;
				uint32_t pose_id = be32(body.data());
				bool is_idr = body[4] != 0;
				uint16_t enc_ms_x10 = uint16_t(body[5]) << 8 | body[6];
				uint32_t eye0_len = be32(body.data() + 7);
				if (size_t(eye0_len) <= body.size() - 11)
					server.submit_video(pose_id, is_idr, enc_ms_x10, body.subspan(11, eye0_len), body.subspan(11 + eye0_len), true);
			}
			else if (tag == TAG_DESKTOP_VIDEO_IN and body.size() >= 8)
			{
				uint8_t stream_idx = body[0];
				bool is_idr = body[1] != 0;
				uint16_t enc_ms_x10 = be16(body.data() + 2);
				uint16_t w = be16(body.data() + 4);
				uint16_t h = be16(body.data() + 6);
				server.submit_desktop_video(stream_idx, is_idr, enc_ms_x10, w, h, body.subspan(8));
			}
			else if (tag == TAG_AUDIO_IN and body.size() > 4)
			{
				uint32_t src_rate = be32(body.data());
				if (src_rate < 8000 or src_rate > 192000)
					src_rate = 48000;
				server.send_audio(src_rate, body.subspan(4));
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
