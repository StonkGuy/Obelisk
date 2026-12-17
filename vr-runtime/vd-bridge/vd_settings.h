// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once

#include <map>
#include <optional>
#include <string>

namespace obelisk::vd
{
class Settings
{
public:
	bool parse(const std::string & json);
	std::string to_json() const;
	void set_raw(const std::string & key, const std::string & json_value) { values[key] = json_value; }
	void set(const std::string & key, bool v) { values[key] = v ? "true" : "false"; }
	void set(const std::string & key, int v) { set(key, double(v)); }
	void set(const std::string & key, double v);
	void set(const std::string & key, const std::string & v);
	std::optional<std::string> raw(const std::string & key) const;
	std::optional<double> number(const std::string & key) const;
	std::optional<bool> boolean(const std::string & key) const;
	std::optional<std::string> string(const std::string & key) const;
	bool empty() const { return values.empty(); }
	void merge(const Settings & o)
	{
		for (auto & [k, v]: o.values)
			values[k] = v;
	}

	static std::string quote(const std::string &);

private:
	std::map<std::string, std::string> values;
};
} // namespace obelisk::vd
