// SPDX-License-Identifier: GPL-3.0-or-later
// Self-contained unit & E2E loopback test for ObeliskVDBridge (zero OpenSSL).

#include "third_party/lz4.h"
#define XXH_INLINE_ALL
#include "third_party/xxhash.h"

#include "vd_accounts.h"
#include "vd_assumptions.h"
#include "vd_channel.h"
#include "vd_crypto.h"
#include "vd_discovery.h"
#include "vd_settings.h"
#include "vd_streamer_key.h"
#include "vd_wire.h"

#include <arpa/inet.h>
#include <cassert>
#include <chrono>
#include <cstdio>
#include <cstring>
#include <fcntl.h>
#include <filesystem>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <signal.h>
#include <spawn.h>
#include <sys/socket.h>
#include <sys/wait.h>
#include <thread>
#include <unistd.h>
#include <vector>

extern char ** environ;

using namespace obelisk::vd;

namespace
{
void check(bool cond, const char * msg)
{
	if (not cond)
	{
		fprintf(stderr, "FAIL: %s\n", msg);
		std::exit(1);
	}
}

uint16_t pick_free_udp()
{
	int fd = ::socket(AF_INET, SOCK_DGRAM, 0);
	sockaddr_in a{};
	a.sin_family = AF_INET;
	a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
	assert(::bind(fd, (sockaddr *)&a, sizeof a) == 0);
	socklen_t len = sizeof a;
	assert(::getsockname(fd, (sockaddr *)&a, &len) == 0);
	uint16_t p = ntohs(a.sin_port);
	::close(fd);
	return p;
}

uint16_t pick_free_tcp()
{
	int fd = ::socket(AF_INET, SOCK_STREAM, 0);
	sockaddr_in a{};
	a.sin_family = AF_INET;
	a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
	assert(::bind(fd, (sockaddr *)&a, sizeof a) == 0);
	socklen_t len = sizeof a;
	assert(::getsockname(fd, (sockaddr *)&a, &len) == 0);
	uint16_t p = ntohs(a.sin_port);
	::close(fd);
	return p;
}

bool read_exact(int fd, void * out, size_t n)
{
	auto p = static_cast<uint8_t *>(out);
	size_t got = 0;
	while (got < n)
	{
		ssize_t r = ::recv(fd, p + got, n - got, 0);
		if (r <= 0)
			return false;
		got += size_t(r);
	}
	return true;
}

bool write_all(int fd, const void * data, size_t n)
{
	auto p = static_cast<const uint8_t *>(data);
	size_t off = 0;
	while (off < n)
	{
		ssize_t w = ::send(fd, p + off, n - off, 0);
		if (w <= 0)
			return false;
		off += size_t(w);
	}
	return true;
}

void send_ipc(int fd, uint8_t tag, std::span<const uint8_t> body)
{
	uint32_t total = uint32_t(1 + body.size());
	uint8_t hdr[5] = {uint8_t(total >> 24), uint8_t(total >> 16), uint8_t(total >> 8), uint8_t(total), tag};
	check(write_all(fd, hdr, 5), "ipc write hdr");
	if (not body.empty())
		check(write_all(fd, body.data(), body.size()), "ipc write body");
}

bool recv_ipc(int fd, uint8_t & tag, std::vector<uint8_t> & body)
{
	uint8_t len_be[4];
	if (not read_exact(fd, len_be, 4))
		return false;
	uint32_t total = uint32_t(len_be[0]) << 24 | uint32_t(len_be[1]) << 16 | uint32_t(len_be[2]) << 8 | len_be[3];
	if (total == 0 or total > 16u * 1024u * 1024u)
		return false;
	std::vector<uint8_t> full(total);
	if (not read_exact(fd, full.data(), total))
		return false;
	tag = full[0];
	body.assign(full.begin() + 1, full.end());
	return true;
}

void test_crypto_and_channel()
{
	// 1. Apple SecKey RSA-1024 OAEP XML round-trip & base64
	std::vector<uint8_t> raw = {0xde, 0xad, 0xbe, 0xef, 0x01, 0x23};
	auto b64 = base64(raw);
	auto dec = unbase64(b64);
	check(dec and *dec == raw, "base64 round-trip");
	check(not unbase64("AA=A").has_value(), "non-trailing padding rejected");

	RsaKeyPair kp(1024);
	std::string xml = kp.public_xml();
	check(xml.size() == offer_key_chars, "1024-bit RSA public XML exact 243 chars");

	ComputerRecord cr;
	cr.id = "00000000-0000-4000-8000-000000000001";
	cr.name = "TestMac";
	cr.description = "Obelisk FX";
	cr.channel_key = AesKey::random();
	random_bytes(cr.connection_id);
	auto rep = encode_reply(xml, cr);
	check(rep.has_value(), "encode_reply with Apple SecKey");
	auto parsed = parse_reply(*rep, [&](std::span<const uint8_t> ct) { return kp.decrypt(ct); });
	check(parsed and parsed->name == "TestMac" and parsed->channel_key.key == cr.channel_key.key and
	      parsed->channel_key.iv == cr.channel_key.iv, "Apple SecKey OAEP decrypt + chunk unwrap");

	// 2. Buffered Channel RX + Coalesced AES-256-CBC
	int sv[2];
	check(socketpair(AF_UNIX, SOCK_STREAM, 0, sv) == 0, "socketpair");
	AesKey k = AesKey::random();
	Channel w(sv[0]), r(sv[1]);
	w.encrypt(k);
	r.encrypt(k);
	std::vector<uint8_t> small_msg(61, 0x42), big_msg(24000);
	for (size_t i = 0; i < big_msg.size(); ++i)
		big_msg[i] = uint8_t(i * 97 + 3);
	bool wr_ok = false;
	std::thread wt([&] { wr_ok = w.send(small_msg) and w.send(big_msg) and w.send(small_msg); });
	std::vector<uint8_t> g1(small_msg.size()), g2(big_msg.size()), g3(small_msg.size());
	check(r.read_exact(g1.data(), g1.size(), 1000) and r.read_exact(g2.data(), g2.size(), 1000) and
	      r.read_exact(g3.data(), g3.size(), 1000), "buffered channel read");
	wt.join();
	check(wr_ok and g1 == small_msg and g2 == big_msg and g3 == small_msg, "coalesced channel data match");
	printf("[test] Apple SecKey RSA-OAEP + CommonCrypto Channel: PASS\n");

	if (std::filesystem::exists("/Applications/Virtual Desktop Streamer.app"))
	{
		check(read_installed_streamer_key("/Applications/Virtual Desktop Streamer.app").key.has_value(),
		      "read installed VD Streamer key");
		printf("[test] Installed VD Streamer key read: PASS\n");
	}
}

void test_e2e_bridge(const char * bridge_path)
{
	int ipc_listen = ::socket(AF_INET, SOCK_STREAM, 0);
	fcntl(ipc_listen, F_SETFD, FD_CLOEXEC);
	int one = 1;
	setsockopt(ipc_listen, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
	sockaddr_in a{};
	a.sin_family = AF_INET;
	a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
	check(::bind(ipc_listen, (sockaddr *)&a, sizeof a) == 0, "bind ipc");
	check(::listen(ipc_listen, 1) == 0, "listen ipc");
	socklen_t alen = sizeof a;
	::getsockname(ipc_listen, (sockaddr *)&a, &alen);
	uint16_t ipc_port = ntohs(a.sin_port);

	uint16_t p_ctrl = pick_free_tcp();
	uint16_t p_data = pick_free_tcp();
	uint16_t p_vid = pick_free_tcp();
	uint16_t p_aud = pick_free_tcp();
	uint16_t p_disc = pick_free_udp();

	char s_ipc[16], s_ctrl[16], s_data[16], s_vid[16], s_aud[16], s_disc[16];
	snprintf(s_ipc, sizeof s_ipc, "%u", ipc_port);
	snprintf(s_ctrl, sizeof s_ctrl, "%u", p_ctrl);
	snprintf(s_data, sizeof s_data, "%u", p_data);
	snprintf(s_vid, sizeof s_vid, "%u", p_vid);
	snprintf(s_aud, sizeof s_aud, "%u", p_aud);
	snprintf(s_disc, sizeof s_disc, "%u", p_disc);

	std::string acct = "/tmp/test_vd_bridge_accts_" + std::to_string(getpid());
	::unlink(acct.c_str());

	const char * argv[] = {
	        bridge_path,
	        "--ipc-port", s_ipc,
	        "--eye-w", "1440",
	        "--eye-h", "1584",
	        "--fps", "72",
	        "--mbps", "80",
	        "--codec", "hevc",
	        "--pair",
	        "--no-encrypt",
	        "--control-port", s_ctrl,
	        "--data-port", s_data,
	        "--video-port", s_vid,
	        "--audio-port", s_aud,
	        "--discovery-port", s_disc,
	        "--streamer-app", "/nonexistent",
	        "--accounts-file", acct.c_str(),
	        nullptr,
	};
	pid_t pid = -1;
	check(posix_spawn(&pid, bridge_path, nullptr, nullptr, const_cast<char * const *>(argv), environ) == 0, "posix_spawn bridge");

	int ipc_fd = ::accept(ipc_listen, nullptr, nullptr);
	check(ipc_fd >= 0, "accept ipc");
	::close(ipc_listen);

	// Wait for "listening" status event
	bool got_listening = false;
	for (int i = 0; i < 10 and not got_listening; ++i)
	{
		uint8_t tag = 0;
		std::vector<uint8_t> body;
		check(recv_ipc(ipc_fd, tag, body), "recv listening");
		std::string s(body.begin(), body.end());
		if (tag == 0x11 and s.find("\"listening\"") != std::string::npos)
			got_listening = true;
	}
	check(got_listening, "bridge emitted listening");

	// Dial VD channels: control, video, audio, data
	int c_fd = connect_tcp("127.0.0.1", p_ctrl);
	int v_fd = connect_tcp("127.0.0.1", p_vid);
	int a_fd = connect_tcp("127.0.0.1", p_aud);
	int d_fd = connect_tcp("127.0.0.1", p_data);
	check(c_fd >= 0 and v_fd >= 0 and a_fd >= 0 and d_fd >= 0, "dial all 4 VD TCP ports");

	Channel c_ch(c_fd), v_ch(v_fd), a_ch(a_fd), d_ch(d_fd);
	uint8_t probe[4];
	check(d_ch.read_exact(probe, 4, 2000), "read bandwidth probe");

	// Send mobile + user settings
	Settings mobile, user;
	mobile.set(key_hmd_type, double(int(HmdType::quest3)));
	mobile.set(key_ipd, 0.064);
	mobile.set(key_features, double(int(feature_hevc | feature_hand_tracking)));
	mobile.set(key_annexb, true);
	user.set(key_framerate, 72);
	check(c_ch.send(control_message(Msg::reload_mobile_settings, mobile.to_json())), "send mobile settings");
	check(c_ch.send(control_message(Msg::reload_user_settings, user.to_json())), "send user settings");

	bool got_connected = false;
	for (int i = 0; i < 10 and not got_connected; ++i)
	{
		uint8_t tag = 0;
		std::vector<uint8_t> body;
		check(recv_ipc(ipc_fd, tag, body), "recv connected");
		std::string s(body.begin(), body.end());
		if (tag == 0x11 and s.find("\"connected\"") != std::string::npos)
			got_connected = true;
	}
	check(got_connected, "bridge emitted connected");

	// Verify VideoFormat received on video channel (SBS 2880x1584, stream_count=1, hevc)
	uint8_t vf_tag = 0;
	VideoFormat vf{};
	check(v_ch.read_exact(&vf_tag, 1, 2000) and vf_tag == tag_video_format, "video format tag 4");
	check(v_ch.read_exact(&vf, sizeof vf, 2000), "video format struct");
	check(vf.frame_size.width == 2880 and vf.frame_size.height == 1584 and vf.stream_count == 1 and vf.frame_rate == 72,
	      "video format matches SBS 1440*2 x 1584 @ 72 Hz");

	// Send tracking sample (FrameData LZ4 + XXH3) -> verify {"type":"pose",...,"xr":[1,...]} over IPC
	TrackingSample ts;
	ts.frame_index = 4242;
	ts.head.tracked = true;
	ts.head.position = {0.1f, 1.6f, -0.2f};
	ts.controller[1].tracked = controller_tracked;
	ts.input.trigger[1] = 255;
	auto raw_ts = encode_tracking(ts, frame_data_base);
	std::vector<uint8_t> comp(size_t(LZ4_compressBound(int(raw_ts.size()))));
	int csz = LZ4_compress_default((const char *)raw_ts.data(), (char *)comp.data(), int(raw_ts.size()), int(comp.size()));
	check(csz > 0, "LZ4 compress tracking");
	comp.resize(size_t(csz));
	uint64_t hash = XXH3_64bits(raw_ts.data(), raw_ts.size());
	std::vector<uint8_t> dpkt(frame_data_prefix + comp.size());
	memcpy(dpkt.data(), &csz, 4);
	memcpy(dpkt.data() + 4, &hash, 8);
	memcpy(dpkt.data() + frame_data_prefix, comp.data(), comp.size());
	check(d_ch.send(dpkt), "send tracking frame");

	uint8_t ptag = 0;
	std::vector<uint8_t> pbody;
	check(recv_ipc(ipc_fd, ptag, pbody) and ptag == 0x10, "recv pose JSON on IPC 0x10");
	std::string pjson(pbody.begin(), pbody.end());
	check(pjson.starts_with("{\"type\":\"pose\",\"id\":1,\"views\":[") and pjson.find("\"xr\":[1,") != std::string::npos,
	      "pose JSON matches zero-parse format");

	// Send SBS Annex-B video frame over IPC (pose_id = 1) -> verify VD client receives FrameMetadata(frame_index=4242) + payload
	std::vector<uint8_t> annexb = {0, 0, 0, 1, 0x40, 0x01, 0xAA, 0, 0, 0, 1, 0x26, 0x01, 0xBB, 0xCC};
	std::vector<uint8_t> vip(7 + annexb.size());
	vip[0] = 0; vip[1] = 0; vip[2] = 0; vip[3] = 1; // pose_id = 1
	vip[4] = 1; // is_idr
	vip[5] = 0; vip[6] = 45; // 4.5 ms
	memcpy(vip.data() + 7, annexb.data(), annexb.size());
	send_ipc(ipc_fd, 0x01, vip);

	uint8_t ftag = 0;
	FrameMetadata md{};
	check(v_ch.read_exact(&ftag, 1, 2000) and ftag == tag_frame, "recv tag_frame");
	check(v_ch.read_exact(&md, sizeof md, 2000), "recv FrameMetadata");
	check(md.frame_index == 4242 and md.is_sync_frame == 1 and md.data_size == int32_t(annexb.size()) and
	      std::abs(md.encode_time_ms - 4.5f) < 0.15f, "FrameMetadata exact match");
	std::vector<uint8_t> got_annexb(size_t(md.data_size));
	check(v_ch.read_exact(got_annexb.data(), got_annexb.size(), 2000) and got_annexb == annexb, "Annex-B payload intact");

	// Force key frame -> verify request_idr over IPC 0x11
	check(c_ch.send(control_message(Msg::force_key_frame, "")), "send force_key_frame");
	bool got_idr_req = false;
	for (int i = 0; i < 10 and not got_idr_req; ++i)
	{
		uint8_t tag = 0;
		std::vector<uint8_t> body;
		check(recv_ipc(ipc_fd, tag, body), "recv request_idr");
		std::string s(body.begin(), body.end());
		if (tag == 0x11 and s.find("\"request_idr\"") != std::string::npos)
			got_idr_req = true;
	}
	check(got_idr_req, "force_key_frame -> request_idr status");

	// Send audio over IPC -> verify audio packet received by client
	std::vector<uint8_t> apcm(4 + 1152, 0x11);
	send_ipc(ipc_fd, 0x02, apcm);
	int32_t alen_out = 0;
	check(a_ch.read_exact(&alen_out, 4, 2000) and alen_out == 1152, "recv audio packet hdr");
	std::vector<uint8_t> apcm_rx(1152);
	check(a_ch.read_exact(apcm_rx.data(), 1152, 2000) and apcm_rx[0] == 0x11, "recv audio PCM");

	::close(ipc_fd);
	int st = 0;
	waitpid(pid, &st, 0);
	::unlink(acct.c_str());
	check(WIFEXITED(st) and WEXITSTATUS(st) == 0, "bridge exited cleanly on IPC close");
	printf("[test] ObeliskVDBridge full E2E loopback: PASS\n");
}
} // namespace

int main(int argc, char ** argv)
{
	signal(SIGPIPE, SIG_IGN);
	test_crypto_and_channel();
	if (argc >= 2)
		test_e2e_bridge(argv[1]);
	return 0;
}
