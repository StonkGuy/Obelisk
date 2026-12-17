// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once

#include "vd_crypto.h"

#include <filesystem>
#include <optional>
#include <string>
#include <vector>

namespace obelisk::vd
{
struct StreamerKeyResult
{
	std::optional<AesKey> key;
	std::string error;
};

StreamerKeyResult read_streamer_key(const std::filesystem::path & assembly, const std::string & type_name = "ComputerDiscoveryClient");
std::vector<std::filesystem::path> streamer_assembly_candidates(const std::filesystem::path & streamer_app_override = {});
StreamerKeyResult read_installed_streamer_key(const std::filesystem::path & streamer_app_override = {});
} // namespace obelisk::vd
