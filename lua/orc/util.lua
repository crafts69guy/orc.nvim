local uv = require("luv")
local M = { fs = {} }

--- Remove leading and trailing Lua pattern whitespace.
---@param value string
---@return string
function M.trim(value)
	return value:gsub("^%s+", ""):match("^.*%S") or ""
end

--- Split on a nonempty literal separator or Lua pattern. Trim only edge fields when requested.
---@param value string
---@param separator string
---@param opts? {plain?: boolean, trimempty?: boolean}
---@return string[]
function M.split(value, separator, opts)
	local trimempty = opts and opts.trimempty
	local fields, start = {}, 1
	while true do
		local first, last = value:find(separator, start, opts and opts.plain)
		local field = value:sub(start, first and first - 1 or #value)
		if not trimempty or field ~= "" or #fields > 0 then
			fields[#fields + 1] = field
		end
		if not first or not last then
			break
		end
		assert(last >= first, "split separator must consume input")
		start = last + 1
	end
	if trimempty then
		while fields[#fields] == "" do
			fields[#fields] = nil
		end
	end
	return fields
end

--- Escape Lua pattern metacharacters.
---@param value string
---@return string
function M.pesc(value)
	return (value:gsub("[%(%)%.%%%+%-%*%?%[%]%^%$]", "%%%1"))
end

--- Append the source values in place, skipping missing entries, and return the destination.
---@generic T
---@param dst T[]
---@param src T[]
---@return T[]
function M.list_extend(dst, src)
	for index = 1, #src do
		table.insert(dst, src[index])
	end
	return dst
end

--- Copy an inclusive slice, dropping missing entries within the range.
---@generic T
---@param list T[]
---@param first? integer
---@param last? integer
---@return T[]
function M.list_slice(list, first, last)
	local slice = {}
	for index = first or 1, last or #list do
		slice[#slice + 1] = list[index]
	end
	return slice
end

---@generic K
---@param tbl table<K, unknown>
---@return K[] keys In unspecified order.
function M.tbl_keys(tbl)
	local keys = {}
	for key in pairs(tbl) do
		keys[#keys + 1] = key
	end
	return keys
end

---@param tbl table
---@return integer count Number of entries, including false values.
function M.tbl_count(tbl)
	local count = 0
	for _ in pairs(tbl) do
		count = count + 1
	end
	return count
end

--- Shallow-merge tables into a new table, giving precedence to later inputs.
---@param behavior 'force'
---@param ... table
---@return table
function M.tbl_extend(behavior, ...)
	assert(behavior == "force", "only force table merging is supported")
	local merged = {}
	for index = 1, select("#", ...) do
		for key, value in pairs((select(index, ...))) do
			merged[key] = value
		end
	end
	return merged
end

---@param tbl table
---@param wanted unknown
---@return boolean found Whether any value equals wanted.
function M.tbl_contains(tbl, wanted)
	for _, value in pairs(tbl) do
		if value == wanted then
			return true
		end
	end
	return false
end

---@generic K, V, R
---@param fn fun(value: V): R?
---@param tbl table<K, V>
---@return table<K, R> mapped A new table with the same keys where fn returns non-nil.
function M.tbl_map(fn, tbl)
	local mapped = {}
	for key, value in pairs(tbl) do
		mapped[key] = fn(value)
	end
	return mapped
end

---@generic T
---@param fn fun(value: T): boolean
---@param tbl table<unknown, T>
---@return T[] matches A new list of matching values in pairs iteration order.
function M.tbl_filter(fn, tbl)
	local matches = {}
	for _, value in pairs(tbl) do
		if fn(value) then
			matches[#matches + 1] = value
		end
	end
	return matches
end

---@param left unknown
---@param right unknown
---@param seen table<table, table<table, boolean>>
---@return boolean
local function deep_equal(left, right, seen)
	if left == right then
		return true
	end
	if type(left) ~= "table" or type(right) ~= "table" then
		return false
	end
	local comparisons = seen[left] or {}
	if comparisons[right] then
		return true
	end
	seen[left] = comparisons
	comparisons[right] = true
	for key, value in pairs(left) do
		if not deep_equal(value, right[key], seen) then
			return false
		end
	end
	for key in pairs(right) do
		if left[key] == nil then
			return false
		end
	end
	return true
end

--- Compare nested table values by key, with support for shared and cyclic references.
---@param left unknown
---@param right unknown
---@return boolean
function M.deep_equal(left, right)
	return deep_equal(left, right, {})
end

---@generic T
---@param value T
---@param copies table<table, table>
---@return T
local function deepcopy(value, copies)
	if type(value) ~= "table" then
		return value
	end
	if copies[value] then
		return copies[value]
	end
	local copy = {}
	copies[value] = copy
	for key, entry in pairs(value) do
		copy[deepcopy(key, copies)] = deepcopy(entry, copies)
	end
	return setmetatable(copy, getmetatable(value))
end

--- Copy table keys and values recursively, preserving metatables and shared references.
---@generic T
---@param value T
---@return T
function M.deepcopy(value)
	return deepcopy(value, {})
end

--- Join POSIX paths with single separators without resolving dot components.
---@param ... string?
---@return string
function M.fs.joinpath(...)
	local segments = {}
	for index = 1, select("#", ...) do
		local segment = select(index, ...)
		if segment and segment ~= "" then
			segments[#segments + 1] = segment
		end
	end
	return (table.concat(segments, "/"):gsub("/+", "/"))
end

--- Return the portion before the last POSIX separator, with root and dot fallbacks.
---@generic T: string|nil
---@param path T
---@return T
function M.fs.dirname(path)
	if path == nil then
		return nil
	end
	local parent = path:match("^(.*)/")
	return parent == "" and "/" or parent or "."
end

--- Return the final POSIX path component, empty after a trailing slash.
---@generic T: string|nil
---@param path T
---@return T
function M.fs.basename(path)
	return path and path:match("[^/]*$") or nil
end

---@param path string
---@return string
local function expand_home(path)
	if path:sub(1, 1) == "~" then
		local home = uv.os_homedir() or "~"
		return home:gsub("/$", "") .. path:sub(2)
	end
	return path
end

--- Normalize a POSIX path lexically with home and environment variable expansion.
---@param path string
---@return string
function M.fs.normalize(path)
	if path == "" then
		return path
	end
	path = expand_home(path):gsub("%$([%w_]+)", os.getenv)
	local absolute = path:sub(1, 1) == "/"
	local prefix = absolute and "/" or ""
	if path:sub(1, 2) == "//" and path:sub(3, 3) ~= "/" then
		prefix = "//"
	end
	local components = {}
	for component in path:gmatch("[^/]+") do
		if component == ".." and #components > 0 and components[#components] ~= ".." then
			components[#components] = nil
		elseif component ~= "." and (component ~= ".." or not absolute) then
			components[#components + 1] = component
		end
	end
	local normalized = prefix .. table.concat(components, "/")
	return normalized ~= "" and normalized or "."
end

---@param path string
---@return string
local function absolute_path(path)
	path = expand_home(path)
	if path:sub(1, 1) ~= "/" then
		path = M.fs.joinpath(assert(uv.cwd()), path)
	end
	return M.fs.normalize(path)
end

--- Return the target relative to its ancestor, or nil. Resolve both paths lexically from cwd.
---@param base string
---@param target string
---@return string?
function M.fs.relpath(base, target)
	base, target = absolute_path(base), absolute_path(target)
	if base == target then
		return "."
	end
	local prefix = base == "/" and base or base .. "/"
	if target:sub(1, #prefix) == prefix then
		return target:sub(#prefix + 1)
	end
end

---Find an executable file using the supplied working directory and PATH.
---@param name string
---@param cwd string
---@param path? string
---@return string?
function M.exepath(name, cwd, path)
	local function executable(file)
		if file:sub(1, 1) ~= "/" then
			file = M.fs.joinpath(cwd, file)
		end
		local stat = uv.fs_stat(file)
		return stat and stat.type == "file" and uv.fs_access(file, "X") and file or nil
	end
	if name:find("/", 1, true) then
		return executable(name)
	end
	for _, dir in ipairs(M.split(path or "/usr/bin:/bin", ":", { plain = true })) do
		local file = executable(M.fs.joinpath(dir, name))
		if file then
			return file
		end
	end
end

---Create a private temporary directory under the system temporary directory.
---@param prefix string
---@return string? path
---@return string? error
function M.fs.mkdtemp(prefix)
	local directory, err = uv.os_tmpdir()
	if not directory then
		return nil, err
	end
	return uv.fs_mkdtemp(M.fs.joinpath(directory, prefix .. "-XXXXXX"))
end

local function next_char(text, index)
	local byte = text:byte(index)
	if byte >= 192 and byte < 254 then
		local following = byte < 224 and 1
			or byte < 240 and 2
			or byte < 248 and 3
			or byte < 252 and 4
			or 5
		if text:find("^" .. ("[\128-\191]"):rep(following), index + 1) then
			return index + following + 1
		end
	end
	return index + 1
end

---Count UTF-8 code points, including combining marks and unmatched bytes.
---@param text string
---@return integer
function M.utf8_count(text)
	local index, count = 1, 0
	while index <= #text do
		index, count = next_char(text, index), count + 1
	end
	return count
end

---Return up to the first count UTF-8 code points.
---@param text string
---@param count integer
---@return string
function M.utf8_prefix(text, count)
	local index = 1
	for _ = 1, count do
		if index > #text then
			break
		end
		index = next_char(text, index)
	end
	return text:sub(1, index - 1)
end

local month_days = { 0, 31, 59, 90, 120, 151, 181, 212, 243, 273, 304, 334 }

local function leap_days(year)
	return math.floor(year / 4) - math.floor(year / 100) + math.floor(year / 400)
end

---Parse a timestamp with UTC or a numeric offset, independently of the local time zone.
---@param value unknown
---@return number? seconds Unix time, including any fractional seconds.
function M.timestamp(value)
	if type(value) ~= "string" then
		return nil
	end
	local y, m, d, h, min, s, fraction, offset =
		value:match("^(%d%d%d%d)%-(%d%d)%-(%d%d)T(%d%d):(%d%d):(%d%d)(%.?%d*)(.*)$")
	if not y then
		return nil
	end
	local year, month, day = tonumber(y), tonumber(m), tonumber(d)
	local hour, minute, second = tonumber(h), tonumber(min), tonumber(s)
	if not month_days[month] or day < 1 or day > 31 or hour > 23 or minute > 59 or second > 61 then
		return nil
	end
	local zone = 0
	if offset ~= "Z" then
		local sign, hours, minutes = offset:match("^([+-])(%d%d):?(%d%d)$")
		if not sign or tonumber(hours) > 23 or tonumber(minutes) > 59 then
			return nil
		end
		zone = (sign == "-" and -1 or 1) * (tonumber(hours) * 3600 + tonumber(minutes) * 60)
	end
	local days = (year - 1970) * 365 + leap_days(year - 1) - leap_days(1969)
	days = days + month_days[month] + day - 1
	if month > 2 then
		days = days + leap_days(year) - leap_days(year - 1)
	end
	return days * 86400 + hour * 3600 + minute * 60 + second - zone + (tonumber(fraction) or 0)
end

return M
