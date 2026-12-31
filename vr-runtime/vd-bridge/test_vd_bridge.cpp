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
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fcntl.h>
#include <filesystem>
#include <fstream>
#include <limits>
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

std::vector<uint8_t> annexb_to_avcc_scalar_ref(std::span<const uint8_t> annexb)
{
	std::vector<uint8_t> out;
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
	return out;
}

std::vector<double> parse_json_array(std::string_view json, std::string_view key)
{
	size_t kpos = json.find(key);
	check(kpos != std::string_view::npos, "missing JSON array key");
	size_t b = json.find('[', kpos);
	size_t e = json.find(']', b);
	check(b != std::string_view::npos and e != std::string_view::npos, "unterminated JSON array");
	std::vector<double> vals;
	const char * p = json.data() + b + 1;
	const char * end = json.data() + e;
	while (p < end)
	{
		while (p < end and (*p == ',' or *p == ' '))
			++p;
		if (p >= end)
			break;
		char * next = nullptr;
		double v = std::strtod(p, &next);
		check(next != p, "invalid number in JSON array");
		vals.push_back(v);
		p = next;
	}
	return vals;
}

void test_face_packet()
{
	std::vector<uint8_t> raw(frame_data_face), packet;
	auto set = [&](size_t i, float value) { memcpy(raw.data() + i, &value, 4); };
	auto read = [&](size_t i) { float v; memcpy(&v, packet.data() + i, 4); return v; };
	check(!build_face_packet(raw, packet), "no valid tracking");
	raw[4632] = 1;
	set(4648, 1.f);
	set(4692, .75f);
	raw[4700] = 1;
	set(4704, .2f);
	set(4708, std::numeric_limits<float>::quiet_NaN());
	set(4980, .85f);
	check(build_face_packet(raw, packet) && packet.size() == 324 && packet[0] == 12 &&
	      packet[1] == 5 && packet[2] == 70 && packet[3] == 0, "VRmin face packet header");
	check(read(16) == 1 && read(36) == .75f && read(44) == .2f && read(48) == 0 && read(320) == .85f,
	      "gaze, confidence and expression offsets");
	check(build_face_packet(std::span(raw).first(4700), packet) && packet.size() == 44 && packet[1] == 1 && packet[2] == 0,
	      "eye-only packet has no stale expression data");
	check(!build_face_packet(std::span(raw).first(4991), packet) && packet.empty(), "discard truncated face state");
	raw[4632] = 0;
	check(build_face_packet(raw, packet) && packet[1] == 4, "face without gaze");
	printf("[test] VD eyes and 70 face weights to VRmin packet: PASS\n");
}

void test_hand_skeleton()
{
	TrackingSample ts;
	ts.head.tracked = true;
	for (auto & c : ts.controller) c.tracked = controller_tracked | controller_hand_tracked;
	auto raw = encode_tracking(ts, frame_data_hands);
	for (int h = 0; h < 2; ++h)
	{
		raw[312 + h] = 1;
		for (int j = 0; j < 26; ++j)
		{
			const float pose[] = {0, 0, 0.6f, 0.8f, h ? 0.2f : -0.2f, -0.3f, -0.01f * j};
			std::memcpy(raw.data() + 316 + 1456*h + 56*j, pose, sizeof pose);
		}
	}
	std::array<EyePose, 2> eyes{};
	std::string json;
	auto emit = [&] {
		auto sample = decode_tracking(raw);
		check(sample.has_value(), "decode VD hands");
		build_pose_json(1, *sample, 0.064f, kDefaultFov, eyes, json, nullptr, 1.6f, true);
	};
	emit();
	check(parse_json_array(json, "\"xr\":[").size() == 77, "controller layout preserved");
	for (int h = 0; h < 2; ++h)
	{
		auto joints = parse_json_array(json, h ? "\"hj1\":[" : "\"hj0\":[");
		check(joints.size() == 182, "26 joints per hand");
		for (int j = 0; j < 26; ++j)
		{
			const double expected[] = {h ? 0.2 : -0.2, 1.3, -0.01*j, 0, 0, 0.6, 0.8};
			for (int k = 0; k < 7; ++k)
				check(std::abs(joints[7*j+k] - expected[k]) < 2e-5, "stage-space joint pose");
		}
	}
	std::memset(raw.data() + 316 + 56*10, 0, 16);
	emit();
	check(json.find("\"hj0\"") == std::string::npos && parse_json_array(json, "\"hj1\":[").size() == 182,
	      "invalid left joint does not disable right hand");
	raw[fd_off::right_controller + 64] = controller_tracked;
	emit();
	check(json.find("\"hj") == std::string::npos, "physical controller takes priority");
	printf("[test] VD hand skeletons: PASS\n");
}

void test_pose_json_and_annexb_bench()
{
	TrackingSample ts;
	ts.frame_index = 100;
	ts.head.tracked = true;
	ts.head.orientation = {0.0f, 0.0f, 0.0f, 1.0f};
	ts.head.position = {0.0f, 1.5f, -0.25f};
	ts.controller[0].tracked = 0; // untracked -> 27 zeros
	ts.controller[1].tracked = controller_tracked;
	ts.controller[1].position = {0.31234f, 1.12345f, -0.45678f};
	ts.controller[1].orientation = {0.1f, 0.2f, 0.3f, 0.92736185f};
	ts.input.trigger[1] = 255;
	ts.input.grip[1] = 128;
	ts.input.thumb_x[1] = -32767;
	ts.input.thumb_y[1] = 16384;
	ts.input.buttons = button_a;
	ts.input.touches = touch_right_trigger | touch_a;

	std::array<EyePose, 2> eyes{};
	std::string scratch;
	FovJsonCache cache;
	build_pose_json(42, ts, 0.064f, kDefaultFov, eyes, scratch, &cache);

	check(scratch.starts_with("{\"type\":\"pose\",\"id\":42,\"views\":["), "pose json prefix");
	auto xr = parse_json_array(scratch, "\"xr\":[");
	check(xr.size() == 77, "xr array has 77 elements");
	check(xr[0] == 1.0, "xr[0] == 1");
	check(std::abs(xr[1] - (-0.032)) < 2e-5 and std::abs(xr[12] - 0.032) < 2e-5, "eye IPD offsets");
	check(std::abs(xr[2] - 1.5) < 2e-5 and std::abs(xr[3] - (-0.25)) < 2e-5, "head position");
	for (size_t i = 23; i < 50; ++i)
		check(xr[i] == 0.0, "untracked left controller zeros");
	check(xr[50] == 1.0, "right controller tracked");
	for (size_t j = 0; j < 3; ++j)
		check(std::abs(xr[51 + j] - xr[58 + j]) < 1e-9, "controller grip/aim positions agree");
	check(xr[54] == xr[61], "unknown profile keeps native orientation");
	check(xr[65] == 1.0 and std::abs(xr[66] - (128.0 / 255.0)) < 2e-5, "trigger/grip");
	check(xr[67] == -1.0 and xr[70] == 1.0 and xr[71] == 0.0 and xr[72] == 1.0, "thumb/buttons/touches");

	// VD returns eye-relative input in some sessions. Keep the original eye
	// metadata for the client and shift both hands exactly as far as the eyes.
	TrackingSample local = ts;
	local.head.position.y = 0.05f;
	local.floor_height = -1.6f;
	local.controller[1].position.y = -0.3f;
	local.controller[1].orientation = {0, 0, 0, 1};
	local.controller[0] = local.controller[1];
	StageOrigin stage;
	stage.observe(local);
	build_pose_json(43, local, 0.064f, kDefaultFov, eyes, scratch, &cache, stage.lift, true);
	auto lifted = parse_json_array(scratch, "\"xr\":[");
	check(lifted.size() == 77 && std::abs(eyes[0].position.y - 0.05f) < 1e-5, "VD metadata retains original origin");
	for (int i : {2, 13}) check(std::abs(lifted[i] - 1.65) < 2e-5, "eye stage height");
	for (int i : {32, 59}) check(std::abs(lifted[i] - 1.3) < 2e-5, "hands follow the same floor");
	for (int i : {27, 54})
	{
		check(std::abs(lifted[i] - 0.5) < 2e-5, "Touch grip relative to aim");
		check(lifted[i+7] == 0 && lifted[i+10] == 1, "native aim preserved");
	}
	// Hand-tracked controllers must bypass the physical Touch aim-to-grip offset even with use_touch=true.
	TrackingSample hand_only = local;
	hand_only.controller[1].tracked = controller_hand_tracked;
	build_pose_json(44, hand_only, 0.064f, kDefaultFov, eyes, scratch, &cache, stage.lift, true);
	auto hand_xr = parse_json_array(scratch, "\"xr\":[");
	check(hand_xr[54] == 0.0 && hand_xr[57] == 1.0, "hand-tracked pose bypasses Touch controller offset");
	local.head.position.y = -0.8f;
	local.floor_height = 0;
	stage.observe(local);
	check(stage.lift == 1.6f, "crouching preserves origin");
	StageOrigin standing;
	local.head.position.y = 1.6f;
	local.floor_height = 1.6f;
	standing.observe(local);
	local.head.position.y = 0.2f;
	standing.observe(local);
	check(standing.lift == 0, "stage poses never double height on crouch");
	StageOrigin invalid;
	local.floor_height = std::numeric_limits<float>::quiet_NaN();
	invalid.observe(local);
	check(!invalid.resolved && invalid.lift == 0, "reject invalid floor");
	printf("[test] VD floor, reprojection coordinates and Touch controller poses: PASS\n");

	// Non-finite inputs must sanitize to 0 and FOV cache must update when FOV changes
	TrackingSample nan_ts = ts;
	nan_ts.head.position.x = std::numeric_limits<float>::quiet_NaN();
	std::array<FovRad, 2> alt_fov{FovRad{-0.9f, 0.9f, 0.9f, -0.9f}, FovRad{-0.9f, 0.9f, 0.9f, -0.9f}};
	build_pose_json(43, nan_ts, 0.064f, alt_fov, eyes, scratch, &cache);
	auto xr_nan = parse_json_array(scratch, "\"xr\":[");
	check(xr_nan.size() == 77 and std::abs(xr_nan[8] - std::tan(-0.9)) < 2e-5, "FOV cache updated");
	check(std::abs(xr_nan[1] - (-0.032)) < 2e-5, "NaN head pos fell back cleanly");

	// Annex-B -> AVCC vs scalar reference across edge cases
	std::vector<std::vector<uint8_t>> cases = {
	        {},
	        {0, 0, 1},
	        {0, 0, 0, 1},
	        {9, 8, 7, 0, 0, 1, 0x67, 0x42, 0, 0, 0, 1, 0x68, 0xCE, 0, 0, 0, 0, 1, 0x65, 0x88, 0, 0},
	        {0, 0, 0, 1, 0, 0, 1, 0, 0, 0, 0, 0, 1, 0x40, 0x01, 0x00, 0x00, 0x00},
	};
	std::vector<uint8_t> rnd(16384);
	uint32_t rng = 0xCAFEBABEu;
	for (size_t i = 0; i < rnd.size(); ++i)
	{
		rng = rng * 1664525u + 1013904223u;
		rnd[i] = (rng >> 24) < 32 ? 0 : ((rng >> 16) < 16 ? 1 : uint8_t(rng >> 8));
	}
	cases.push_back(rnd);
	std::vector<uint8_t> avcc_out;
	for (const auto & c: cases)
	{
		annexb_to_avcc(c, avcc_out);
		auto ref = annexb_to_avcc_scalar_ref(c);
		check(avcc_out == ref, "annexb_to_avcc matches scalar reference");
	}
	printf("[test] build_pose_json + annexb_to_avcc verification: PASS\n");

	// Microbenchmarks
	constexpr int kIters = 50000;
	ts.controller[0] = ts.controller[1];
	auto t0 = std::chrono::steady_clock::now();
	uint64_t json_bytes = 0;
	for (int i = 0; i < kIters; ++i)
	{
		build_pose_json(uint32_t(i + 1), ts, 0.064f, kDefaultFov, eyes, scratch, &cache);
		json_bytes += scratch.size();
	}
	auto t1 = std::chrono::steady_clock::now();
	double pose_ns = std::chrono::duration<double, std::nano>(t1 - t0).count() / kIters;

	std::vector<uint8_t> frame(4096, 0xAB);
	for (size_t off = 0; off + 4 < frame.size(); off += 512)
	{
		frame[off] = 0; frame[off + 1] = 0; frame[off + 2] = 0; frame[off + 3] = 1;
	}
	auto t2 = std::chrono::steady_clock::now();
	uint64_t avcc_bytes = 0;
	for (int i = 0; i < kIters; ++i)
	{
		annexb_to_avcc(frame, avcc_out);
		avcc_bytes += avcc_out.size();
	}
	auto t3 = std::chrono::steady_clock::now();
	double avcc_ns = std::chrono::duration<double, std::nano>(t3 - t2).count() / kIters;
	printf("[bench] build_pose_json: %.0f ns/call (avg %llu bytes) | annexb_to_avcc(4KB): %.0f ns/call (%llu bytes)\n",
	       pose_ns, (unsigned long long)(json_bytes / kIters), avcc_ns, (unsigned long long)(avcc_bytes / kIters));
}

void test_discovery_offers_and_accounts()
{
	RsaKeyPair kp(1024);
	std::string xml = kp.public_xml();
	AesKey disc = AesKey::random();

	// 1. VD 1.34.25 signed discovery offers across randomized 256-byte signatures
	uint32_t rng = 0x13579BDFu;
	for (int iter = 0; iter < 16; ++iter)
	{
		std::vector<uint8_t> raw(xml.begin(), xml.end());
		raw.push_back(1); // signed v1 marker
		for (int i = 0; i < 256; ++i)
		{
			rng = rng * 1664525u + 1013904223u;
			uint8_t byte = uint8_t(rng >> 24);
			if (iter == 0 && i == 0)
				byte = 0x00;
			if (iter == 1 && i == 5)
				byte = '\n';
			if (iter == 2 && i == 7)
				byte = '\t';
			raw.push_back(byte);
		}
		raw.push_back(1); // major version
		raw.push_back(34); // minor version
		uint8_t plat = uint8_t((iter % 4) + 1);
		raw.push_back(plat); // offset 259 in rest
		std::string acct = "SignedUser_" + std::to_string(iter);
		raw.insert(raw.end(), acct.begin(), acct.end());
		if (iter % 2 == 0)
		{
			raw.push_back(' ');
			raw.push_back('\0');
		}
		auto parsed = parse_offer(raw);
		check(parsed and parsed->platform == plat and parsed->account == acct,
		      "VD 1.34.25 signed offer parse");

		std::vector<uint8_t> parts[] = {raw};
		auto wrapped = chunk_wrap(disc, parts);
		auto unwrapped = unwrap_offer(disc, wrapped);
		check(unwrapped and unwrapped->platform == plat and unwrapped->account == acct,
		      "VD 1.34.25 signed offer unwrap");
	}

	// 2. Legacy 0x00 offer
	{
		Offer leg{.rsa_public_xml = xml, .platform = uint8_t(2), .account = "LegacyUser"};
		auto w = wrap_offer(disc, leg);
		auto u = unwrap_offer(disc, w);
		check(u and u->platform == 2 and u->account == "LegacyUser", "legacy 0x00 offer round-trip");
	}

	// 3. Control-char & empty rejection
	const std::string bad_offers[] = {
	        "", "bad\ruser", "bad\nuser", "bad\tuser", std::string("bad\0user", 8), std::string("   \0\r\n", 6),
	};
	for (const std::string & bad: bad_offers)
	{
		std::vector<uint8_t> raw(xml.begin(), xml.end());
		raw.push_back(0);
		raw.push_back(1);
		raw.insert(raw.end(), bad.begin(), bad.end());
		check(not parse_offer(raw).has_value(), "reject empty/control-char offer");
	}
	printf("[test] VD 1.34.25 signed offers + legacy + control rejection: PASS\n");

	// 4. AccountStore malformed resilience + legacy signed entry auto-migration
	std::string acct_path = "/tmp/test_vd_accounts_" + std::to_string(getpid());
	::unlink(acct_path.c_str());
	{
		std::ofstream f(acct_path, std::ios::binary | std::ios::trunc);
		f << "not_a_num\t12345\tBadLine\n";
		f << "1\tnot_ts\tBadTs\n";
		f << "999999\t123\tOverflowPlat\n";
		f << "missing_tabs\n";
		f << "0\t1700000000\t";
		f.put(1);
		for (int i = 0; i < 256; ++i)
			f.put(char((i % 200) + 32)); // printable bytes without tab/newline
		f.put(1);
		f.put(34);
		f.put(3); // platform = 3
		f << "MigratedUser\n";
		f << "0\t1700000001\t";
		f.put(1);
		for (int i = 0; i < 258; ++i)
			f.put(char(0x21));
		f.put(2);
		f << "\xFF\xFE" "BadUtf8\n";
		f << "2\t1700000002\tCleanUser\n";
	}
	AccountStore store(acct_path);
	auto all = store.list();
	check(all.size() == 2, "AccountStore skipped malformed & kept migrated + clean");
	check(store.allowed(3, "MigratedUser"), "AccountStore migrated legacy signed entry");
	check(store.allowed(2, "CleanUser"), "AccountStore kept valid entry");
	// Verify migrated file was persisted cleanly on disk
	auto all2 = store.list();
	check(all2.size() == 2 and all2[0].platform == 3 and all2[0].name == "MigratedUser",
	      "AccountStore persisted migrated entry");

	// Reject control chars & empty in allow()
	store.allow(1, "");
	store.allow(1, "bad\tname");
	store.allow(1, "bad\nname");
	store.allow(1, "bad\rname");
	store.allow(1, std::string("bad\0name", 8));
	check(store.list().size() == 2, "AccountStore::allow rejected control/empty names");
	::unlink(acct_path.c_str());
	printf("[test] AccountStore corruption resilience + migration: PASS\n");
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
	        "--trace-desktop-input",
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

	// Verify VideoFormat received on video channel (2-stream per-eye 1440x1584, stream_count=2, hevc)
	uint8_t vf_tag = 0;
	VideoFormat vf{};
	check(v_ch.read_exact(&vf_tag, 1, 2000) and vf_tag == tag_video_format, "video format tag 4");
	check(v_ch.read_exact(&vf, sizeof vf, 2000), "video format struct");
	check(vf.frame_size.width == 1440 and vf.frame_size.height == 1584 and vf.stream_count == 2 and vf.frame_rate == 72,
	      "video format matches 2-stream per-eye 1440x1584 @ 72 Hz");

	// Verify bridge emitted "idr" right after "connected"
	{
		bool got_idr = false;
		for (int i = 0; i < 10 and not got_idr; ++i)
		{
			uint8_t tag = 0;
			std::vector<uint8_t> body;
			check(recv_ipc(ipc_fd, tag, body), "recv idr after connect");
			std::string s(body.begin(), body.end());
			if (tag == 0x11 and s.find("\"idr\"") != std::string::npos)
				got_idr = true;
		}
		check(got_idr, "bridge emitted idr on connect");
	}

	// Send dual-eye video BEFORE any pose arrives -> must drop cleanly (no zero-quaternion frame!) and request IDR
	{
		std::vector<uint8_t> dummy = {0, 0, 0, 1, 0x40, 0x01, 0xAA};
		std::vector<uint8_t> vip(11 + dummy.size() * 2);
		vip[0] = 0; vip[1] = 0; vip[2] = 0; vip[3] = 1;
		vip[4] = 1;
		vip[5] = 0; vip[6] = 10;
		uint32_t e0l = uint32_t(dummy.size());
		vip[7] = uint8_t(e0l >> 24); vip[8] = uint8_t(e0l >> 16); vip[9] = uint8_t(e0l >> 8); vip[10] = uint8_t(e0l);
		memcpy(vip.data() + 11, dummy.data(), e0l);
		memcpy(vip.data() + 11 + e0l, dummy.data(), e0l);
		send_ipc(ipc_fd, 0x04, vip);
		uint8_t rtag = 0;
		std::vector<uint8_t> rbody;
		check(recv_ipc(ipc_fd, rtag, rbody) and rtag == 0x11 and
		      std::string(rbody.begin(), rbody.end()).find("\"request_idr\"") != std::string::npos,
		      "dropped pose-less frame emitted request_idr");
		uint8_t probe_b = 0;
		check(not v_ch.read_exact(&probe_b, 1, 150), "dropped video frame when pose ring empty");
	}

	// Send tracking sample (FrameData LZ4 + XXH3) -> verify {"type":"pose",...,"xr":[1,...]} over IPC
	TrackingSample ts;
	ts.frame_index = 4242;
	ts.head.tracked = true;
	ts.head.position = {0.1f, 1.6f, -0.2f};
	ts.controller[1].tracked = controller_tracked;
	ts.input.trigger[1] = 255;
	auto raw_ts = encode_tracking(ts, frame_data_face);
	raw_ts[4700] = 1;
	const float jaw = 0.625f;
	memcpy(raw_ts.data() + 4704 + 4 * 24, &jaw, 4);
	// Exercise --trace-desktop-input over FrameData[12..93] without disturbing tracking
	raw_ts[12] = 0x01;
	raw_ts[16] = 0x3f;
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

	check(recv_ipc(ipc_fd, ptag, pbody) && ptag == 0x10 && pbody.size() == 324 && pbody[0] == 12 &&
	      pbody[1] == 4 && !memcmp(pbody.data() + 44 + 4 * 24, &jaw, 4), "VD tracking to VRmin IPC");
	// Verify non-Quest headsets (e.g. Samsung Galaxy XR) still receive the aim-to-grip conversion.
	{
		Settings non_quest_chg;
		non_quest_chg.set(key_hmd_type, 9999.0);
		check(c_ch.send(control_message(Msg::mobile_setting_changed, non_quest_chg.to_json())),
		      "send non-Quest HmdType change");
		usleep(20'000);
		TrackingSample nq_ts = ts;
		nq_ts.frame_index = 4243;
		nq_ts.controller[1].orientation = {0, 0, 0, 1};
		auto nq_raw = encode_tracking(nq_ts, frame_data_base);
		std::vector<uint8_t> nq_comp(size_t(LZ4_compressBound(int(nq_raw.size()))));
		int nq_csz = LZ4_compress_default((const char *)nq_raw.data(), (char *)nq_comp.data(),
		                                  int(nq_raw.size()), int(nq_comp.size()));
		check(nq_csz > 0, "LZ4 compress non-Quest tracking");
		nq_comp.resize(size_t(nq_csz));
		uint64_t nq_hash = XXH3_64bits(nq_raw.data(), nq_raw.size());
		std::vector<uint8_t> nq_pkt(frame_data_prefix + nq_comp.size());
		memcpy(nq_pkt.data(), &nq_csz, 4);
		memcpy(nq_pkt.data() + 4, &nq_hash, 8);
		memcpy(nq_pkt.data() + frame_data_prefix, nq_comp.data(), nq_comp.size());
		check(d_ch.send(nq_pkt), "send non-Quest tracking frame");

		std::string nq_json;
		for (int i = 0; i < 6; ++i)
		{
			check(recv_ipc(ipc_fd, ptag, pbody), "recv non-Quest pose");
			if (ptag == 0x10 and !pbody.empty() and pbody[0] == '{')
			{
				nq_json.assign(pbody.begin(), pbody.end());
				break;
			}
		}
		auto nq_xr = parse_json_array(nq_json, "\"xr\":[");
		check(nq_xr.size() == 77, "non-Quest xr array has 77 elements");
		check(std::abs(nq_xr[54] - 0.5) < 2e-5 and nq_xr[61] == 0.0 and nq_xr[64] == 1.0,
		      "non-Quest headset applies Touch aim-to-grip conversion");
	}
	// Send OpenXR-style haptic ("amp"/"dur" ms) BEFORE video frame -> verify FrameMetadata.haptic[0]
	{
		std::string hjson = "{\"type\":\"haptic\",\"hand\":0,\"dur\":200.0,\"amp\":0.75,\"freq\":0.0}";
		send_ipc(ipc_fd, 0x03, {reinterpret_cast<const uint8_t *>(hjson.data()), hjson.size()});
		usleep(20'000);
	}

	// Send 2-stream per-eye Annex-B video frame over IPC 0x04 (pose_id = 1) -> verify tag_frame + tag_slice
	std::vector<uint8_t> eye0 = {0, 0, 0, 1, 0x40, 0x01, 0xAA, 0, 0, 0, 1, 0x26, 0x01, 0xBB, 0xCC};
	std::vector<uint8_t> eye1 = {0, 0, 0, 1, 0x40, 0x01, 0xDD, 0, 0, 0, 1, 0x26, 0x01, 0xEE, 0xFF, 0x12};
	std::vector<uint8_t> vip(11 + eye0.size() + eye1.size());
	vip[0] = 0; vip[1] = 0; vip[2] = 0; vip[3] = 1; // pose_id = 1
	vip[4] = 1; // is_idr
	vip[5] = 0; vip[6] = 45; // 4.5 ms
	uint32_t e0len = uint32_t(eye0.size());
	vip[7] = uint8_t(e0len >> 24); vip[8] = uint8_t(e0len >> 16); vip[9] = uint8_t(e0len >> 8); vip[10] = uint8_t(e0len);
	memcpy(vip.data() + 11, eye0.data(), e0len);
	memcpy(vip.data() + 11 + e0len, eye1.data(), eye1.size());
	send_ipc(ipc_fd, 0x04, vip);

	uint8_t ftag = 0;
	FrameMetadata md{};
	check(v_ch.read_exact(&ftag, 1, 2000) and ftag == tag_frame, "recv tag_frame");
	check(v_ch.read_exact(&md, sizeof md, 2000), "recv FrameMetadata");
	check(md.frame_index == 4242 and md.is_sync_frame == 1 and md.data_size == int32_t(eye0.size()) and
	      std::abs(md.encode_time_ms - 4.5f) < 0.15f and std::abs(md.haptic[0].amplitude - 0.75f) < 0.02f,
	      "FrameMetadata + OpenXR haptic exact match");
	std::vector<uint8_t> got_eye0(size_t(md.data_size));
	check(v_ch.read_exact(got_eye0.data(), got_eye0.size(), 2000) and got_eye0 == eye0, "eye0 payload intact");

	uint8_t stag = 0;
	SliceHeader sh{};
	check(v_ch.read_exact(&stag, 1, 2000) and stag == tag_slice, "recv tag_slice");
	check(v_ch.read_exact(&sh, sizeof sh, 2000), "recv SliceHeader");
	check(sh.timestamp_us == md.timestamp_us and sh.stream_index == 1 and sh.data_size == int32_t(eye1.size()),
	      "SliceHeader timestamp & stream_index == 1 match");
	std::vector<uint8_t> got_eye1(size_t(sh.data_size));
	check(v_ch.read_exact(got_eye1.data(), got_eye1.size(), 2000) and got_eye1 == eye1, "eye1 payload intact");

	// Stop haptic with amp=0, dur=-1 and send P-frame -> verify haptic[0] cleared to 0
	{
		std::string hstop = "{\"type\":\"haptic\",\"hand\":0,\"dur\":-1.0,\"amp\":0.0,\"freq\":0.0}";
		send_ipc(ipc_fd, 0x03, {reinterpret_cast<const uint8_t *>(hstop.data()), hstop.size()});
		usleep(20'000);
		vip[4] = 0; // P-frame
		send_ipc(ipc_fd, 0x04, vip);
		uint8_t pft = 0;
		FrameMetadata pmd{};
		check(v_ch.read_exact(&pft, 1, 2000) and pft == tag_frame, "recv P-frame tag");
		check(v_ch.read_exact(&pmd, sizeof pmd, 2000), "recv P-frame md");
		check(pmd.is_sync_frame == 0 and pmd.haptic[0].amplitude == 0.0f, "haptic cleared on amp=0");
		std::vector<uint8_t> skip0(size_t(pmd.data_size));
		check(v_ch.read_exact(skip0.data(), skip0.size(), 2000), "skip P eye0");
		uint8_t pst = 0;
		SliceHeader psh{};
		check(v_ch.read_exact(&pst, 1, 2000) and pst == tag_slice and v_ch.read_exact(&psh, sizeof psh, 2000), "recv P slice hdr");
		std::vector<uint8_t> skip1(size_t(psh.data_size));
		check(v_ch.read_exact(skip1.data(), skip1.size(), 2000), "skip P eye1");
	}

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

	// UseSpacewarp=1 (Always) -> halfRate=true; UseSpacewarp=2 (Auto) -> halfRate=false
	{
		Settings sw_always;
		sw_always.set(key_spacewarp, 1);
		check(c_ch.send(control_message(Msg::mobile_setting_changed, sw_always.to_json())), "send UseSpacewarp=1");
		bool got_on = false;
		for (int i = 0; i < 8 and not got_on; ++i)
		{
			uint8_t tag = 0;
			std::vector<uint8_t> body;
			check(recv_ipc(ipc_fd, tag, body), "recv framegen on");
			std::string s(body.begin(), body.end());
			if (tag == 0x10 and s == "{\"type\":\"framegen\",\"on\":true}")
				got_on = true;
		}
		check(got_on, "UseSpacewarp=1 emitted framegen on=true");

		Settings sw_auto;
		sw_auto.set(key_spacewarp, 2);
		check(c_ch.send(control_message(Msg::mobile_setting_changed, sw_auto.to_json())), "send UseSpacewarp=2");
		bool got_off = false;
		for (int i = 0; i < 8 and not got_off; ++i)
		{
			uint8_t tag = 0;
			std::vector<uint8_t> body;
			check(recv_ipc(ipc_fd, tag, body), "recv framegen off");
			std::string s(body.begin(), body.end());
			if (tag == 0x10 and s == "{\"type\":\"framegen\",\"on\":false}")
				got_off = true;
		}
		check(got_off, "UseSpacewarp=2 (Auto) left halfRate=false");
	}

	// Audio 44.1 kHz -> 48 kHz resampler + exact 1,152B packetizer + silence gating
	{
		// 2206 frames @ 44100 Hz -> 2400 frames @ 48 kHz (9600 B = 8 * 1152 + 384 B)
		constexpr size_t kInFrames = 2206;
		std::vector<uint8_t> a44(4 + kInFrames * 4);
		uint32_t rate44 = 44100;
		a44[0] = uint8_t(rate44 >> 24); a44[1] = uint8_t(rate44 >> 16); a44[2] = uint8_t(rate44 >> 8); a44[3] = uint8_t(rate44);
		for (size_t i = 0; i < kInFrames; ++i)
		{
			int16_t s = int16_t(12000.0 * std::sin(2.0 * 3.14159265 * 440.0 * double(i) / 44100.0));
			if (s == 0)
				s = 1;
			uint16_t u = uint16_t(s);
			a44[4 + i * 4 + 0] = uint8_t(u & 0xFF); a44[4 + i * 4 + 1] = uint8_t(u >> 8);
			a44[4 + i * 4 + 2] = uint8_t(u & 0xFF); a44[4 + i * 4 + 3] = uint8_t(u >> 8);
		}
		send_ipc(ipc_fd, 0x02, a44);
		// Flush remaining 384 B in accumulator with 768 B (192 frames) @ 48 kHz -> 9 exact 1152B packets, 0 remainder
		uint32_t rate48 = 48000;
		std::vector<uint8_t> flush48(4 + 768, 0x11);
		flush48[0] = uint8_t(rate48 >> 24); flush48[1] = uint8_t(rate48 >> 16); flush48[2] = uint8_t(rate48 >> 8); flush48[3] = uint8_t(rate48);
		send_ipc(ipc_fd, 0x02, flush48);

		for (int p = 0; p < 9; ++p)
		{
			int32_t alen = 0;
			check(a_ch.read_exact(&alen, 4, 2000) and alen == 1152, "resampled audio exact 1152B pkt");
			std::vector<uint8_t> rxp(1152);
			check(a_ch.read_exact(rxp.data(), 1152, 2000), "read resampled audio pkt");
			bool nonzero = false;
			for (uint8_t v: rxp)
				if (v != 0) { nonzero = true; break; }
			check(nonzero, "resampled audio pkt non-zero");
		}

		// Send 7 silent 1152B packets at 48 kHz -> only 4 silent packets should be transmitted (paused on >4)
		std::vector<uint8_t> silent(4 + 7 * 1152, 0);
		silent[0] = uint8_t(rate48 >> 24); silent[1] = uint8_t(rate48 >> 16); silent[2] = uint8_t(rate48 >> 8); silent[3] = uint8_t(rate48);
		send_ipc(ipc_fd, 0x02, silent);
		for (int p = 0; p < 4; ++p)
		{
			int32_t alen = 0;
			check(a_ch.read_exact(&alen, 4, 2000) and alen == 1152, "silent streak packet 1152B");
			std::vector<uint8_t> rxp(1152);
			check(a_ch.read_exact(rxp.data(), 1152, 2000), "read silent streak pkt");
		}
		int32_t extra_len = 0;
		check(not a_ch.read_exact(&extra_len, 4, 150), "silence gating paused after 4 silent packets");

		// Wake with 1 non-zero packet -> must prepend 1 zero pre-roll packet before the live packet!
		std::vector<uint8_t> wake(4 + 1152, 0x22);
		wake[0] = uint8_t(rate48 >> 24); wake[1] = uint8_t(rate48 >> 16); wake[2] = uint8_t(rate48 >> 8); wake[3] = uint8_t(rate48);
		send_ipc(ipc_fd, 0x02, wake);
		int32_t pre_len = 0, live_len = 0;
		std::vector<uint8_t> pre_pkt(1152), live_pkt(1152);
		check(a_ch.read_exact(&pre_len, 4, 2000) and pre_len == 1152, "wake zero pre-roll hdr");
		check(a_ch.read_exact(pre_pkt.data(), 1152, 2000), "wake zero pre-roll body");
		for (uint8_t v: pre_pkt)
			check(v == 0, "wake pre-roll is all zero");
		check(a_ch.read_exact(&live_len, 4, 2000) and live_len == 1152, "wake live hdr");
		check(a_ch.read_exact(live_pkt.data(), 1152, 2000) and live_pkt[0] == 0x22, "wake live body");
	}
	printf("[test] 2-stream video + haptics + 44.1->48kHz resampler + silence gating E2E: PASS\n");

	// Desktop/session control messages -> verify clean logging & IPC event emission
	{
		check(c_ch.send(control_message(Msg::switch_monitor, "")), "send switch_monitor");
		check(c_ch.send(control_message(Msg::launch_steamvr, "")), "send launch_steamvr");
		check(c_ch.send(control_message(Msg::exit_steamvr, "")), "send exit_steamvr");
		auto vrc = game_id_payload(GamePlatform::steam, 438100);
		std::string vrc_str(vrc.begin(), vrc.end());
		check(c_ch.send(control_message(Msg::launch_game, vrc_str)), "send launch_game");
		check(c_ch.send(control_message(Msg::exit_game, vrc_str)), "send exit_game");
		check(c_ch.send(control_message(Msg::request_cursor, "")), "send request_cursor");

		bool got_sw = false, got_lsvr = false, got_esvr = false, got_lg = false, got_eg = false;
		for (int i = 0; i < 32 and not(got_sw and got_lsvr and got_esvr and got_lg and got_eg); ++i)
		{
			uint8_t tag = 0;
			std::vector<uint8_t> body;
			check(recv_ipc(ipc_fd, tag, body), "recv desktop/session control ipc");
			if (tag != 0x11)
				continue;
			std::string s(body.begin(), body.end());
			if (s == "{\"event\":\"switch_monitor\"}")
				got_sw = true;
			else if (s == "{\"event\":\"launch_steamvr\"}")
				got_lsvr = true;
			else if (s == "{\"event\":\"exit_steamvr\"}")
				got_esvr = true;
			else if (s == "{\"event\":\"launch_game\",\"platform\":1,\"appId\":438100}")
				got_lg = true;
			else if (s == "{\"event\":\"exit_game\",\"platform\":1,\"appId\":438100}")
				got_eg = true;
		}
		check(got_sw and got_lsvr and got_esvr and got_lg and got_eg,
		      "all 5 desktop/session control IPC events observed");
	}
	printf("[test] Desktop/session control logging & IPC events E2E: PASS\n");

	::close(ipc_fd);
	int st = 0;
	waitpid(pid, &st, 0);
	::unlink(acct.c_str());
	check(WIFEXITED(st) and WEXITSTATUS(st) == 0, "bridge exited cleanly on IPC close");
	printf("[test] ObeliskVDBridge full E2E loopback: PASS\n");
}

void test_eaddrinuse_graceful(const char * bridge_path)
{
	// Occupy a TCP port to force EADDRINUSE
	int busy_fd = ::socket(AF_INET6, SOCK_STREAM, 0);
	check(busy_fd >= 0, "busy socket");
	int zero = 0, one = 1;
	setsockopt(busy_fd, IPPROTO_IPV6, IPV6_V6ONLY, &zero, sizeof zero);
	setsockopt(busy_fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
	sockaddr_in6 ba{};
	ba.sin6_family = AF_INET6;
	ba.sin6_addr = in6addr_any;
	check(::bind(busy_fd, (sockaddr *)&ba, sizeof ba) == 0 and ::listen(busy_fd, 1) == 0, "bind busy port");
	socklen_t blen = sizeof ba;
	::getsockname(busy_fd, (sockaddr *)&ba, &blen);
	uint16_t busy_port = ntohs(ba.sin6_port);

	int ipc_listen = ::socket(AF_INET, SOCK_STREAM, 0);
	setsockopt(ipc_listen, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
	sockaddr_in ia{};
	ia.sin_family = AF_INET;
	ia.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
	check(::bind(ipc_listen, (sockaddr *)&ia, sizeof ia) == 0 and ::listen(ipc_listen, 1) == 0, "listen ipc eaddrinuse");
	socklen_t ilen = sizeof ia;
	::getsockname(ipc_listen, (sockaddr *)&ia, &ilen);
	uint16_t ipc_port = ntohs(ia.sin_port);

	char s_ipc[16], s_ctrl[16], s_data[16], s_vid[16], s_aud[16], s_disc[16];
	snprintf(s_ipc, sizeof s_ipc, "%u", ipc_port);
	snprintf(s_ctrl, sizeof s_ctrl, "%u", busy_port);
	snprintf(s_data, sizeof s_data, "%u", pick_free_tcp());
	snprintf(s_vid, sizeof s_vid, "%u", pick_free_tcp());
	snprintf(s_aud, sizeof s_aud, "%u", pick_free_tcp());
	snprintf(s_disc, sizeof s_disc, "%u", pick_free_udp());

	std::string acct = "/tmp/test_vd_eaddrinuse_" + std::to_string(getpid());
	const char * argv[] = {
	        bridge_path,
	        "--ipc-port", s_ipc,
	        "--control-port", s_ctrl,
	        "--data-port", s_data,
	        "--video-port", s_vid,
	        "--audio-port", s_aud,
	        "--discovery-port", s_disc,
	        "--streamer-app", "/nonexistent",
	        "--accounts-file", acct.c_str(),
	        "--trace-desktop-input",
	        nullptr,
	};
	pid_t pid = -1;
	check(posix_spawn(&pid, bridge_path, nullptr, nullptr, const_cast<char * const *>(argv), environ) == 0, "spawn eaddrinuse");
	int ipc_fd = ::accept(ipc_listen, nullptr, nullptr);
	check(ipc_fd >= 0, "accept ipc eaddrinuse");
	::close(ipc_listen);

	bool got_port_in_use = false;
	for (int i = 0; i < 8 and not got_port_in_use; ++i)
	{
		uint8_t tag = 0;
		std::vector<uint8_t> body;
		if (not recv_ipc(ipc_fd, tag, body))
			break;
		std::string s(body.begin(), body.end());
		if (tag == 0x11 and s.find("\"port_in_use\"") != std::string::npos and
		    s.find("\"port\":" + std::to_string(busy_port)) != std::string::npos)
			got_port_in_use = true;
	}
	check(got_port_in_use, "emitted structured port_in_use JSON");
	::close(ipc_fd);
	::close(busy_fd);
	int st = 0;
	waitpid(pid, &st, 0);
	::unlink(acct.c_str());
	check(WIFEXITED(st) and WEXITSTATUS(st) == 2, "EADDRINUSE exited cleanly with code 2 (non-aborting)");
	printf("[test] EADDRINUSE graceful error reporting: PASS\n");
}

// The codec a bridge that prefers HEVC negotiates with a client of `hmd_type` that reports `features`.
VideoCodec negotiated_codec(const char * bridge_path, int32_t hmd_type, uint32_t features)
{
	int ipc_listen = ::socket(AF_INET, SOCK_STREAM, 0);
	fcntl(ipc_listen, F_SETFD, FD_CLOEXEC);
	int one = 1;
	setsockopt(ipc_listen, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
	sockaddr_in a{};
	a.sin_family = AF_INET;
	a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
	check(::bind(ipc_listen, (sockaddr *)&a, sizeof a) == 0 and ::listen(ipc_listen, 1) == 0, "listen ipc codec");
	socklen_t alen = sizeof a;
	::getsockname(ipc_listen, (sockaddr *)&a, &alen);

	uint16_t p_ctrl = pick_free_tcp(), p_data = pick_free_tcp(), p_vid = pick_free_tcp(), p_aud = pick_free_tcp();
	char s_ipc[16], s_ctrl[16], s_data[16], s_vid[16], s_aud[16], s_disc[16];
	snprintf(s_ipc, sizeof s_ipc, "%u", ntohs(a.sin_port));
	snprintf(s_ctrl, sizeof s_ctrl, "%u", p_ctrl);
	snprintf(s_data, sizeof s_data, "%u", p_data);
	snprintf(s_vid, sizeof s_vid, "%u", p_vid);
	snprintf(s_aud, sizeof s_aud, "%u", p_aud);
	snprintf(s_disc, sizeof s_disc, "%u", pick_free_udp());

	std::string acct = "/tmp/test_vd_codec_accts_" + std::to_string(getpid());
	::unlink(acct.c_str());
	const char * argv[] = {
	        bridge_path,
	        "--ipc-port", s_ipc,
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
	check(posix_spawn(&pid, bridge_path, nullptr, nullptr, const_cast<char * const *>(argv), environ) == 0, "spawn codec bridge");
	int ipc_fd = ::accept(ipc_listen, nullptr, nullptr);
	check(ipc_fd >= 0, "accept ipc codec");
	::close(ipc_listen);
	auto wait_status = [&](const char * status) {
		for (int i = 0; i < 10; ++i)
		{
			uint8_t tag = 0;
			std::vector<uint8_t> body;
			check(recv_ipc(ipc_fd, tag, body), status);
			if (tag == 0x11 and std::string(body.begin(), body.end()).find(status) != std::string::npos)
				return;
		}
		check(false, status);
	};
	wait_status("\"listening\"");

	VideoFormat vf{};
	{
		int c_fd = connect_tcp("127.0.0.1", p_ctrl);
		int v_fd = connect_tcp("127.0.0.1", p_vid);
		int a_fd = connect_tcp("127.0.0.1", p_aud);
		int d_fd = connect_tcp("127.0.0.1", p_data);
		check(c_fd >= 0 and v_fd >= 0 and a_fd >= 0 and d_fd >= 0, "dial codec bridge");
		Channel c_ch(c_fd), v_ch(v_fd), a_ch(a_fd), d_ch(d_fd);
		uint8_t probe[4];
		check(d_ch.read_exact(probe, 4, 2000), "read codec bandwidth probe");

		Settings mobile, user;
		mobile.set(key_hmd_type, double(hmd_type));
		mobile.set(key_ipd, 0.064);
		mobile.set(key_features, double(features));
		mobile.set(key_annexb, true);
		user.set(key_framerate, 72);
		check(c_ch.send(control_message(Msg::reload_mobile_settings, mobile.to_json())), "send codec mobile settings");
		check(c_ch.send(control_message(Msg::reload_user_settings, user.to_json())), "send codec user settings");
		wait_status("\"connected\"");

		uint8_t vf_tag = 0;
		check(v_ch.read_exact(&vf_tag, 1, 2000) and vf_tag == tag_video_format, "codec video format tag");
		check(v_ch.read_exact(&vf, sizeof vf, 2000), "codec video format struct");
	}
	::close(ipc_fd);
	int st = 0;
	waitpid(pid, &st, 0);
	::unlink(acct.c_str());
	check(WIFEXITED(st) and WEXITSTATUS(st) == 0, "codec bridge exited cleanly on IPC close");
	return vf.codec;
}

void test_hevc_availability_e2e(const char * bridge_path)
{
	// Virtual Desktop numbers phones, tablets and TVs below the first headset. Only those say
	// through feature_hevc whether they decode HEVC: every headset does, whether or not it sets the bit.
	check(not client_decodes_hevc(30, 0) and client_decodes_hevc(30, feature_hevc) and
	      client_decodes_hevc(int32_t(HmdType::quest), 0) and not client_decodes_hevc(-1, feature_av1),
	      "only clients below the first headset need the HEVC feature bit");

	const int32_t galaxy_xr = 1100, android_phone = 30;
	check(negotiated_codec(bridge_path, galaxy_xr, feature_hand_tracking | feature_eye_tracking) == VideoCodec::hevc,
	      "a headset that leaves the HEVC feature bit clear still gets HEVC");
	check(negotiated_codec(bridge_path, android_phone, 0) == VideoCodec::h264,
	      "a phone without the HEVC feature bit falls back to H.264");
	check(negotiated_codec(bridge_path, android_phone, feature_hevc) == VideoCodec::hevc,
	      "a phone with the HEVC feature bit gets HEVC");
	printf("[test] HEVC availability by client type and feature bit E2E: PASS\n");
}

void test_stick_scroll()
{
	DesktopStickScroll scroll;
	TrackingSample s;
	s.input.thumb_y[0] = 1500;
	check(scroll.pixels(s, 1000000000) == 0, "ignore idle stick drift");
	s.input.thumb_y[0] = 32767;
	const int up = scroll.pixels(s, 1010000000);
	std::string js;
	check(up == 5 && build_desktop_input_json(s.desktop, s.desktop, js, up) &&
	      js == "{\"type\":\"vd_input\",\"scrollY\":5}", "scroll without pointer movement");
	check(scroll.pixels(s, 1030000000) == 2*up, "held stick scrolls by elapsed time");
	s.input.thumb_y[0] = 0;
	s.input.thumb_y[1] = -32768;
	check(scroll.pixels(s, 1040000000) == -up, "right stick scrolls down");
	s.desktop.mouse.active = true;
	s.desktop.mouse.scroll_y = -1;
	check(scroll.pixels(s, 1050000000) == 0, "native wheel takes priority");
	s.desktop.mouse.active = false;
	check(scroll.pixels(s, 1060000000) == 0 &&
	      build_desktop_input_json(s.desktop, s.desktop, js) && js.find("\"m\":[") != std::string::npos,
	      "wheel-only input repeats without an active mouse");
	s.desktop.mouse.scroll_y = 0;
	s.input.thumb_y[1] = 0;
	auto raw = encode_tracking(s);
	raw[12] = 1;
	raw[90] = 0xff;
	raw[91] = 0x7f;
	auto sample = decode_tracking(raw);
	check(sample && scroll.pixels(*sample, 1070000000) == up, "gamepad axis with VD pointer");
	sample->desktop.pointer[0].active = false;
	check(scroll.pixels(*sample, 1080000000) == 0, "ordinary gamepad without pointer ignored");
	printf("[test] VD stick scroll: PASS\n");
}

void test_desktop_wire_and_input()
{
	// Verify exact RawInputState field offsets & round-trip encode/decode
	TrackingSample s{};
	s.frame_index = 777;
	s.latency_s = 0.012f;
	s.floor_height = 0.0f;
	s.desktop.pointer[0] = {.active = true, .overlay_active = false, .left_down = true, .right_down = false, .middle_down = false, .x = 640, .y = 360};
	s.desktop.pointer[1] = {.active = true, .overlay_active = true, .left_down = false, .right_down = true, .middle_down = false, .x = -120, .y = 480};
	s.desktop.keys[0] = {.scan_code = 0x001E, .state = key_down | key_pressed}; // A
	s.desktop.keys[1] = {.scan_code = 0xE048, .state = key_down};               // Up arrow
	s.desktop.mouse = {.active = true, .left = false, .middle = true, .right = false, .x1 = false, .x2 = true, .x = 12.5f, .y = -4.25f, .scroll_x = -1, .scroll_y = 2};
	s.lock_states = 3;
	s.input.buttons = button_a;
	s.head.tracked = true;
	s.head.orientation = {0, 0, 0, 1};
	s.head.position = {0, 1.5f, 0};

	auto raw = encode_tracking(s);
	check(raw.size() >= frame_data_base, "encoded desktop FrameData size");
	check(raw[fd_off::left_pointer] == 1 and raw[fd_off::left_pointer + 2] == 1, "raw left_pointer @12");
	check(raw[fd_off::right_pointer + 1] == 1 and raw[fd_off::right_pointer + 3] == 1, "raw right_pointer @22");
	uint16_t sc0 = 0, sc1 = 0;
	memcpy(&sc0, raw.data() + fd_off::keyboard, 2);
	memcpy(&sc1, raw.data() + fd_off::keyboard + 3, 2);
	check(sc0 == 0x001E and raw[fd_off::keyboard + 2] == (key_down | key_pressed), "raw keyboard key0 @32");
	check(sc1 == 0xE048 and raw[fd_off::keyboard + 5] == key_down, "raw keyboard key1 @35");
	check(raw[fd_off::mouse] == 1 and raw[fd_off::mouse + 2] == 1 and raw[fd_off::mouse + 5] == 1, "raw mouse @60");
	check(int8_t(raw[fd_off::mouse + 16]) == -1 and int8_t(raw[fd_off::mouse + 17]) == 2, "raw mouse scroll @76..77");

	auto dec = decode_tracking(raw);
	check(dec.has_value(), "decode desktop FrameData");
	check(dec->desktop.pointer[0] == s.desktop.pointer[0] and dec->desktop.pointer[1] == s.desktop.pointer[1], "pointer round-trip");
	check(dec->desktop.keys == s.desktop.keys, "keyboard round-trip");
	check(dec->desktop.mouse == s.desktop.mouse, "mouse round-trip");
	check(dec->lock_states == 3 and dec->input.buttons == button_a, "controller & lock_states intact");

	DesktopInputState idle{};
	std::string js;
	check(not build_desktop_input_json(idle, idle, js), "idle desktop input produces no JSON");
	check(build_desktop_input_json(dec->desktop, idle, js), "active desktop input produces JSON");
	check(js.find("\"type\":\"vd_input\"") != std::string::npos and
	      js.find("\"p0\":[1,0,1,0,0,640,360]") != std::string::npos and
	      js.find("\"p1\":[1,1,0,1,0,-120,480]") != std::string::npos and
	      js.find("\"m\":[1,0,1,0,0,1,12.50000,-4.25000,-1,2]") != std::string::npos and
	      js.find("\"k\":[[30,3],[57416,1]]") != std::string::npos and
	      js.find("\"locks\":3") != std::string::npos,
	      "desktop input JSON format matches contract");

	// Key release emits empty k array so held keys are cleanly released
	DesktopInputState released = dec->desktop;
	released.keys = {};
	released.mouse.x = 0; released.mouse.y = 0; released.mouse.scroll_x = 0; released.mouse.scroll_y = 0;
	check(build_desktop_input_json(released, dec->desktop, js), "key release emits JSON");
	check(js.find("\"k\":[]") != std::string::npos, "key release emits empty k array");

	// Desktop VideoFormat 1-monitor & 2-monitor layouts
	std::array<MonitorFormat, 2> mons = {
	        MonitorFormat{.frame_size = {2560, 1600}, .bounds = {0, 0, 1440, 900}},
	        MonitorFormat{.frame_size = {1920, 1080}, .bounds = {1440, 0, 1920, 1080}},
	};
	VideoFormat vf1 = make_desktop_video_format(VideoCodec::hevc, 60, std::span(mons).first(1));
	check(vf1.source == Source::desktop and vf1.stream_count == 1 and vf1.frame_size.width == 2560 and vf1.bounds.width == 1440,
	      "1-monitor desktop VideoFormat");
	VideoFormat vf2 = make_desktop_video_format(VideoCodec::hevc, 60, mons);
	check(vf2.source == Source::desktop and vf2.stream_count == 2 and
	      vf2.more[0].size.width == 1920 and vf2.more[0].bounds.x == 1440,
	      "2-monitor desktop VideoFormat");
	printf("[test] Desktop RawInputState + JSON + VideoFormat unit tests: PASS\n");
}

void test_desktop_and_switching_e2e(const char * bridge_path)
{
	int ipc_listen = ::socket(AF_INET, SOCK_STREAM, 0);
	check(ipc_listen >= 0, "desktop e2e listen");
	int one = 1;
	setsockopt(ipc_listen, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
	sockaddr_in ia{};
	ia.sin_family = AF_INET;
	ia.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
	check(::bind(ipc_listen, (sockaddr *)&ia, sizeof ia) == 0 and ::listen(ipc_listen, 1) == 0, "bind ipc");
	socklen_t ilen = sizeof ia;
	::getsockname(ipc_listen, (sockaddr *)&ia, &ilen);
	uint16_t ipc_port = ntohs(ia.sin_port);

	uint16_t p_ctrl = pick_free_tcp(), p_data = pick_free_tcp(), p_vid = pick_free_tcp(), p_aud = pick_free_tcp();
	uint16_t p_disc = pick_free_udp();
	char s_ipc[16], s_ctrl[16], s_data[16], s_vid[16], s_aud[16], s_disc[16];
	snprintf(s_ipc, sizeof s_ipc, "%u", ipc_port);
	snprintf(s_ctrl, sizeof s_ctrl, "%u", p_ctrl);
	snprintf(s_data, sizeof s_data, "%u", p_data);
	snprintf(s_vid, sizeof s_vid, "%u", p_vid);
	snprintf(s_aud, sizeof s_aud, "%u", p_aud);
	snprintf(s_disc, sizeof s_disc, "%u", p_disc);
	std::string acct = "/tmp/test_vd_desktop_accts_" + std::to_string(getpid());
	::unlink(acct.c_str());

	const char * argv[] = {
	        bridge_path,
	        "--ipc-port", s_ipc,
	        "--eye-w", "1440",
	        "--eye-h", "1584",
	        "--fps", "90",
	        "--mbps", "100",
	        "--codec", "hevc",
	        "--start-mode", "desktop",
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
	check(posix_spawn(&pid, bridge_path, nullptr, nullptr, const_cast<char * const *>(argv), environ) == 0, "spawn desktop bridge");
	int ipc_fd = ::accept(ipc_listen, nullptr, nullptr);
	check(ipc_fd >= 0, "accept desktop ipc");
	::close(ipc_listen);

	// Wait for listening
	{
		bool ok = false;
		for (int i = 0; i < 8 and not ok; ++i)
		{
			uint8_t t = 0; std::vector<uint8_t> b;
			check(recv_ipc(ipc_fd, t, b), "recv listening desktop");
			if (t == 0x11 and std::string(b.begin(), b.end()).find("\"listening\"") != std::string::npos)
				ok = true;
		}
		check(ok, "desktop bridge listening");
	}

	int c_fd = connect_tcp("127.0.0.1", p_ctrl);
	int v_fd = connect_tcp("127.0.0.1", p_vid);
	int a_fd = connect_tcp("127.0.0.1", p_aud);
	int d_fd = connect_tcp("127.0.0.1", p_data);
	check(c_fd >= 0 and v_fd >= 0 and a_fd >= 0 and d_fd >= 0, "connect all 4 channels in desktop mode");
	Channel c_ch(c_fd), v_ch(v_fd), a_ch(a_fd), d_ch(d_fd);
	uint8_t probe[4];
	check(d_ch.read_exact(probe, 4, 2000), "read probe");

	// Read initial reload_streamer_settings -> must advertise desktop source (0), HasVR=true, CanLaunchSteamVR=true
	auto read_ctrl_msg = [&](Msg expected, std::string & out_text) {
		for (int i = 0; i < 16; ++i)
		{
			uint8_t hdr[5];
			check(c_ch.read_exact(hdr, 5, 2000), "read control hdr");
			uint32_t len = uint32_t(hdr[1]) << 24 | uint32_t(hdr[2]) << 16 | uint32_t(hdr[3]) << 8 | hdr[4];
			std::vector<uint8_t> pl(len);
			if (len) check(c_ch.read_exact(pl.data(), len, 2000), "read control payload");
			if (Msg(hdr[0]) == expected)
			{
				out_text.assign(pl.begin(), pl.end());
				return;
			}
		}
		check(false, "expected control message not received");
	};
	std::string ss_json;
	read_ctrl_msg(Msg::reload_streamer_settings, ss_json);
	Settings ss;
	check(ss.parse(ss_json), "parse reload_streamer_settings");
	check(ss.boolean(key_has_vr) == true and ss.boolean(key_can_launch_steamvr) == true and
	      ss.boolean(key_can_add_monitor) == true and int(ss.number(key_streaming_source).value_or(-1)) == 0,
	      "streamer settings advertise Desktop (0) + HasVR + CanLaunchSteamVR + CanAddMonitor");

	Settings mob;
	mob.set(key_hmd_type, double(int(HmdType::quest3)));
	mob.set(key_ipd, 0.064);
	mob.set(key_features, double(int(feature_hevc)));
	mob.set(key_annexb, true);
	mob.set(key_desktop_framerate, 60);
	mob.set(key_desktop_bitrate, 35);
	check(c_ch.send(control_message(Msg::reload_mobile_settings, mob.to_json())), "send desktop mobile settings");

	// Initial VideoFormat must be Source::desktop!
	uint8_t vf_tag = 0; VideoFormat vf{};
	check(v_ch.read_exact(&vf_tag, 1, 2000) and vf_tag == tag_video_format, "initial vf tag");
	check(v_ch.read_exact(&vf, sizeof vf, 2000) and vf.source == Source::desktop, "initial VideoFormat is Source::desktop");

	// Push 2-monitor desktop_config -> expect new VideoFormat (stream_count=2) and CanSwitchMonitor=true
	const std::string dcfg =
	        "{\"type\":\"desktop_config\",\"monitors\":["
	        "{\"w\":2560,\"h\":1600,\"bx\":0,\"by\":0,\"bw\":1440,\"bh\":900},"
	        "{\"w\":1920,\"h\":1080,\"bx\":1440,\"by\":0,\"bw\":1920,\"bh\":1080}],"
	        "\"canSwitch\":true,\"canAdd\":true,\"canRemove\":true,\"fps\":60,\"codec\":\"hevc\"}";
	send_ipc(ipc_fd, 0x03, {reinterpret_cast<const uint8_t *>(dcfg.data()), dcfg.size()});
	std::string chg1, chg2;
	read_ctrl_msg(Msg::streamer_setting_changed, chg1);
	read_ctrl_msg(Msg::streamer_setting_changed, chg2);
	std::string both_chg = chg1 + " " + chg2;
	check(both_chg.find("\"CanSwitchMonitor\":true") != std::string::npos and
	      both_chg.find("\"CanRemoveMonitor\":true") != std::string::npos,
	      "CanSwitchMonitor and CanRemoveMonitor updated on multi-monitor config");
	check(v_ch.read_exact(&vf_tag, 1, 2000) and vf_tag == tag_video_format, "multi-monitor vf tag");
	check(v_ch.read_exact(&vf, sizeof vf, 2000) and vf.source == Source::desktop and vf.stream_count == 2 and
	      vf.more[0].size.width == 1920 and vf.more[0].bounds.x == 1440,
	      "2-monitor VideoFormat matches desktop_config");

	// Submit desktop primary frame (0x05 streamIdx=0 IDR) + secondary monitor slice (streamIdx=1)
	auto submit_desk = [&](uint8_t sIdx, bool idr, uint16_t w, uint16_t h, const std::vector<uint8_t> & nal) {
		std::vector<uint8_t> p(8 + nal.size());
		p[0] = sIdx; p[1] = idr ? 1 : 0; p[2] = 0; p[3] = 12;
		p[4] = uint8_t(w >> 8); p[5] = uint8_t(w); p[6] = uint8_t(h >> 8); p[7] = uint8_t(h);
		memcpy(p.data() + 8, nal.data(), nal.size());
		send_ipc(ipc_fd, 0x05, p);
	};
	submit_desk(0, true, 2560, 1600, {0, 0, 0, 1, 0x40, 0x01, 0xAA});
	submit_desk(1, true, 1920, 1080, {0, 0, 0, 1, 0x40, 0x01, 0xBB});
	uint8_t ftag = 0; FrameMetadata fmd{};
	check(v_ch.read_exact(&ftag, 1, 2000) and ftag == tag_frame, "desktop primary tag_frame");
	check(v_ch.read_exact(&fmd, sizeof fmd, 2000) and fmd.source == Source::desktop and fmd.is_sync_frame == 1 and
	      fmd.render_width == 2560 and fmd.data_size == 7, "desktop FrameMetadata");
	std::vector<uint8_t> fdata(size_t(fmd.data_size));
	check(v_ch.read_exact(fdata.data(), fdata.size(), 2000) and fdata[6] == 0xAA, "desktop primary payload");
	uint8_t stag = 0; SliceHeader sh{};
	check(v_ch.read_exact(&stag, 1, 2000) and stag == tag_slice, "desktop secondary tag_slice");
	check(v_ch.read_exact(&sh, sizeof sh, 2000) and sh.stream_index == 1 and sh.data_size == 7, "desktop SliceHeader");
	std::vector<uint8_t> sdata(size_t(sh.data_size));
	check(v_ch.read_exact(sdata.data(), sdata.size(), 2000) and sdata[6] == 0xBB, "desktop secondary payload");

	// Send FrameData with desktop pointer click -> verify vd_input arrives over IPC 0x10
	TrackingSample ds{};
	ds.frame_index = 10;
	ds.desktop.pointer[0] = {.active = true, .left_down = true, .x = 500, .y = 300};
	ds.head.tracked = true;
	ds.head.orientation = {0, 0, 0, 1};
	ds.head.position = {0, 1.5f, 0};
	auto raw_ds = encode_tracking(ds);
	std::vector<uint8_t> comp_ds(size_t(LZ4_compressBound(int(raw_ds.size()))));
	int csz = LZ4_compress_default((const char *)raw_ds.data(), (char *)comp_ds.data(), int(raw_ds.size()), int(comp_ds.size()));
	check(csz > 0, "lz4 desktop FrameData");
	uint64_t h64 = XXH3_64bits(raw_ds.data(), raw_ds.size());
	std::vector<uint8_t> df(12 + size_t(csz));
	memcpy(df.data(), &csz, 4); memcpy(df.data() + 4, &h64, 8);
	memcpy(df.data() + 12, comp_ds.data(), size_t(csz));
	check(d_ch.send(df), "send desktop FrameData");
	{
		bool got_vd_in = false;
		for (int i = 0; i < 16 and not got_vd_in; ++i)
		{
			uint8_t t = 0; std::vector<uint8_t> b;
			check(recv_ipc(ipc_fd, t, b), "recv vd_input");
			std::string s(b.begin(), b.end());
			if (t == 0x10 and s.find("\"type\":\"vd_input\"") != std::string::npos and
			    s.find("[1,0,1,0,0,500,300]") != std::string::npos)
				got_vd_in = true;
		}
		check(got_vd_in, "renderer received vd_input over IPC 0x10");
	}

	// Switch to VR via LaunchSteamVR without disconnecting TCP channels
	check(c_ch.send(control_message(Msg::launch_steamvr, "")), "send launch_steamvr");
	std::string src_chg;
	read_ctrl_msg(Msg::streamer_setting_changed, src_chg);
	check(src_chg.find("\"StreamingSource\":1") != std::string::npos, "StreamingSource changed to VR (1)");
	check(v_ch.read_exact(&vf_tag, 1, 2000) and vf_tag == tag_video_format, "vr vf tag");
	check(v_ch.read_exact(&vf, sizeof vf, 2000) and vf.source == Source::vr and vf.stream_count == 2,
	      "switched seamlessly to Source::vr VideoFormat");

	// Submit dual-eye VR frame -> verify Source::vr frame arrives
	std::vector<uint8_t> vr_nal = {0, 0, 0, 1, 0x40, 0x01, 0xCC};
	std::vector<uint8_t> vr_pkt(11 + vr_nal.size() * 2);
	vr_pkt[4] = 1; vr_pkt[6] = 10;
	uint32_t el = uint32_t(vr_nal.size());
	vr_pkt[7] = uint8_t(el >> 24); vr_pkt[8] = uint8_t(el >> 16); vr_pkt[9] = uint8_t(el >> 8); vr_pkt[10] = uint8_t(el);
	memcpy(vr_pkt.data() + 11, vr_nal.data(), el);
	memcpy(vr_pkt.data() + 11 + el, vr_nal.data(), el);
	send_ipc(ipc_fd, 0x04, vr_pkt);
	check(v_ch.read_exact(&ftag, 1, 2000) and ftag == tag_frame, "vr tag_frame");
	check(v_ch.read_exact(&fmd, sizeof fmd, 2000) and fmd.source == Source::vr, "vr FrameMetadata");
	fdata.resize(size_t(fmd.data_size));
	check(v_ch.read_exact(fdata.data(), fdata.size(), 2000), "vr eye0 payload");
	check(v_ch.read_exact(&stag, 1, 2000) and stag == tag_slice, "vr eye1 tag_slice");
	check(v_ch.read_exact(&sh, sizeof sh, 2000) and sh.stream_index == 1, "vr eye1 SliceHeader");
	sdata.resize(size_t(sh.data_size));
	check(v_ch.read_exact(sdata.data(), sdata.size(), 2000), "vr eye1 payload");

	// Switch back to Desktop via ShowDesktop while keeping TCP connected
	check(c_ch.send(control_message(Msg::show_desktop, "")), "send show_desktop");
	read_ctrl_msg(Msg::streamer_setting_changed, src_chg);
	check(src_chg.find("\"StreamingSource\":0") != std::string::npos, "StreamingSource changed back to Desktop (0)");
	check(v_ch.read_exact(&vf_tag, 1, 2000) and vf_tag == tag_video_format, "desktop return vf tag");
	check(v_ch.read_exact(&vf, sizeof vf, 2000) and vf.source == Source::desktop,
	      "switched seamlessly back to Source::desktop VideoFormat");

	// Test dynamic games + game_exited notification
	const std::string g1 = "{\"type\":\"games\",\"list\":[{\"platform\":1,\"appId\":438100,\"running\":true}]}";
	const std::string g2 = "{\"type\":\"games\",\"list\":[{\"platform\":1,\"appId\":438100,\"running\":false}]}";
	send_ipc(ipc_fd, 0x03, {reinterpret_cast<const uint8_t *>(g1.data()), g1.size()});
	usleep(50'000);
	check(c_ch.send(control_message(Msg::request_games, "")), "request_games");
	std::string gm_bin;
	read_ctrl_msg(Msg::games, gm_bin);
	auto parsed_games = parse_games({reinterpret_cast<const uint8_t *>(gm_bin.data()), gm_bin.size()});
	check(parsed_games and parsed_games->size() == 1 and (*parsed_games)[0].id == 438100 and (*parsed_games)[0].running,
	      "dynamic Msg::games returned running VRChat");
	send_ipc(ipc_fd, 0x03, {reinterpret_cast<const uint8_t *>(g2.data()), g2.size()});
	std::string gx_bin;
	read_ctrl_msg(Msg::game_exited, gx_bin);
	auto ex = parse_game_id({reinterpret_cast<const uint8_t *>(gx_bin.data()), gx_bin.size()});
	check(ex and ex->id == 438100, "Msg::game_exited emitted when game stopped");

	// Test add_monitor / remove_monitor IPC forwarding
	check(c_ch.send(control_message(Msg::add_monitor, "")), "send add_monitor");
	check(c_ch.send(control_message(Msg::remove_monitor, "")), "send remove_monitor");
	bool got_add = false, got_rem = false;
	for (int i = 0; i < 32 and not(got_add and got_rem); ++i)
	{
		uint8_t t = 0; std::vector<uint8_t> b;
		check(recv_ipc(ipc_fd, t, b), "recv monitor ipc");
		std::string s(b.begin(), b.end());
		if (t == 0x11 and s == "{\"event\":\"add_monitor\"}") got_add = true;
		if (t == 0x11 and s == "{\"event\":\"remove_monitor\"}") got_rem = true;
	}
	check(got_add and got_rem, "add_monitor and remove_monitor IPC events emitted");

	::close(ipc_fd);
	int st = 0;
	waitpid(pid, &st, 0);
	::unlink(acct.c_str());
	check(WIFEXITED(st) and WEXITSTATUS(st) == 0, "desktop bridge exited cleanly on IPC close");
	printf("[test] Desktop mode + live Desktop <-> VR switching E2E: PASS\n");
}
} // namespace

int main(int argc, char ** argv)
{
	signal(SIGPIPE, SIG_IGN);
	test_crypto_and_channel();
	test_face_packet();
	test_hand_skeleton();
	test_pose_json_and_annexb_bench();
	test_discovery_offers_and_accounts();
	test_stick_scroll();
	test_desktop_wire_and_input();
	if (argc >= 2)
	{
		test_e2e_bridge(argv[1]);
		test_desktop_and_switching_e2e(argv[1]);
		test_hevc_availability_e2e(argv[1]);
		test_eaddrinuse_graceful(argv[1]);
	}
	return 0;
}
