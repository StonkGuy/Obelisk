// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once

#include <cstdint>
#include <filesystem>
#include <string>
#include <vector>

namespace obelisk::vd
{
struct Account
{
	uint16_t platform = 0;
	std::string name;
	int64_t last_connection = 0;
};

class AccountStore
{
public:
	explicit AccountStore(std::filesystem::path file);
	std::vector<Account> list() const;
	bool allowed(uint16_t platform, const std::string & name) const;
	void allow(uint16_t platform, const std::string & name);
	int remove(const std::string & name);
	const std::filesystem::path & file() const { return path; }

private:
	std::filesystem::path path;
	void save(const std::vector<Account> &) const;
};
} // namespace obelisk::vd
