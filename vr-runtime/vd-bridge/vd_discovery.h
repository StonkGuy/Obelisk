// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once

#include "vd_assumptions.h"
#include "vd_crypto.h"

#include <array>
#include <cstdint>
#include <functional>
#include <optional>
#include <span>
#include <string>
#include <vector>

namespace obelisk::vd
{
struct Offer
{
	std::string rsa_public_xml;
	std::optional<uint8_t> platform;
	std::string account;
};
std::vector<uint8_t> encode_offer(const Offer &);
std::optional<Offer> parse_offer(std::span<const uint8_t> plain);
std::vector<uint8_t> wrap_offer(const AesKey & discovery, const Offer &);
std::optional<Offer> unwrap_offer(const AesKey & discovery, std::span<const uint8_t> datagram);

struct ConnectNow
{
	std::array<uint8_t, 16> connection_id{};
	uint8_t platform = 0;
};
std::vector<uint8_t> encode_connect_now(const ConnectNow &);
std::optional<ConnectNow> parse_connect_now(std::span<const uint8_t> datagram);

struct NetAdapter
{
	std::string ip, mac;
	bool wireless = false, gigabit = false, usb = false;
};
struct ComputerRecord
{
	std::string id, name, description;
	std::string os = os_windows;
	std::array<int, 4> version{streamer_version[0], streamer_version[1], streamer_version[2], streamer_version[3]};
	std::vector<NetAdapter> adapters;
	bool allow_remote = false, encrypt_local = true, encrypt_remote = true;
	std::array<uint8_t, 16> connection_id{};
	AesKey channel_key;
	Region region = Region::europe;
};
std::string encode_record(const ComputerRecord &);
std::optional<ComputerRecord> parse_record(const std::string & xml);

std::optional<std::vector<uint8_t>> encode_reply(const std::string & rsa_public_xml, const ComputerRecord &);
std::optional<ComputerRecord> parse_reply(std::span<const uint8_t> datagram,
                                          const std::function<std::optional<std::vector<uint8_t>>(std::span<const uint8_t>)> & rsa_decrypt);
} // namespace obelisk::vd
