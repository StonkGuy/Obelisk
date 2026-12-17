// SPDX-License-Identifier: GPL-3.0-or-later
// Native Apple Security.framework + CommonCrypto cryptographic primitives for Virtual Desktop.
#pragma once

#include <array>
#include <cstdint>
#include <optional>
#include <span>
#include <string>
#include <vector>

namespace obelisk::vd
{
struct AesKey
{
	std::array<uint8_t, 32> key{};
	std::array<uint8_t, 16> iv{};
	static AesKey random();
};

void random_bytes(std::span<uint8_t>);

class CbcStream
{
public:
	CbcStream(const AesKey &, bool encrypt);
	~CbcStream();
	CbcStream(const CbcStream &) = delete;
	CbcStream & operator=(const CbcStream &) = delete;

	std::vector<uint8_t> update(std::span<const uint8_t> in);
	size_t update(std::span<const uint8_t> in, std::span<uint8_t> out);

private:
	void * ctx = nullptr;
};

std::vector<uint8_t> chunk_wrap(const AesKey &, std::span<const std::vector<uint8_t>> payloads);
std::optional<std::vector<uint8_t>> chunk_unwrap(const AesKey &, std::span<const uint8_t> wrapped);

std::optional<std::vector<uint8_t>> rsa_encrypt(const std::string & xml_public_key, std::span<const uint8_t> data);

class RsaKeyPair
{
public:
	explicit RsaKeyPair(int bits = 1024);
	~RsaKeyPair();
	RsaKeyPair(const RsaKeyPair &) = delete;
	RsaKeyPair & operator=(const RsaKeyPair &) = delete;
	std::string public_xml() const;
	size_t size() const;
	std::optional<std::vector<uint8_t>> decrypt(std::span<const uint8_t>) const;

private:
	void * pkey = nullptr;
};

std::string base64(std::span<const uint8_t>);
std::optional<std::vector<uint8_t>> unbase64(const std::string &);
} // namespace obelisk::vd
