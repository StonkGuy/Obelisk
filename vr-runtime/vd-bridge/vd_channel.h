// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once

#include "vd_crypto.h"

#include <array>
#include <atomic>
#include <cstdint>
#include <memory>
#include <mutex>
#include <span>
#include <stdexcept>
#include <string>
#include <sys/uio.h>
#include <vector>

namespace obelisk::vd
{
struct BindError : std::runtime_error
{
	uint16_t port;
	int err;
	BindError(uint16_t p, int e, const std::string & msg) : std::runtime_error(msg), port(p), err(e) {}
};
class Channel
{
public:
	explicit Channel(int fd);
	~Channel();
	Channel(const Channel &) = delete;
	Channel & operator=(const Channel &) = delete;

	void encrypt(const AesKey &);
	bool encrypted() const { return enc != nullptr; }
	bool send(std::span<const uint8_t>);
	using Parts = std::span<const std::span<const uint8_t>>;
	bool send_messages(std::span<const Parts> messages);
	bool read_exact(void * out, size_t n, int timeout_ms = 0);
	void shutdown();
	bool closed() const { return dead; }
	int fd() const { return sock; }
	uint64_t bytes_sent() const { return sent; }

private:
	int sock;
	std::mutex send_mutex;
	std::unique_ptr<CbcStream> enc, dec;
	std::vector<uint8_t> plain;
	std::vector<uint8_t> rx_buf;
	size_t plain_pos = 0;
	std::array<uint8_t, 65536> raw_rx{};
	size_t raw_pos = 0, raw_end = 0;
	std::atomic<bool> dead{false};
	std::atomic<uint64_t> sent{0};
	std::vector<uint8_t> wire;
	std::vector<iovec> iov;
	std::array<uint8_t, 512> pad_pool{};
	size_t pad_pos = pad_pool.size();

	bool write_all(iovec * v, size_t count, size_t total);
	void take_padding(uint8_t * out, size_t n);

	bool recv_raw(uint8_t * out, size_t n, int timeout_ms, int64_t deadline_ns = 0);
	bool next_chunk(int timeout_ms, int64_t deadline_ns = 0);
};

struct FrameMetadata;
struct SliceHeader;
size_t send_video_frame(Channel &, const FrameMetadata & md, std::span<const uint8_t> eye0, std::span<const uint8_t> eye1);
size_t send_video_slice(Channel &, const SliceHeader & sh, std::span<const uint8_t> data);

int listen_tcp(uint16_t port, uint16_t & bound_port);
int bind_udp(uint16_t port, uint16_t & bound_port);
void tune_socket(int fd, bool keepalive, int service_type = -1);
int connect_tcp(const std::string & host, uint16_t port);
} // namespace obelisk::vd
