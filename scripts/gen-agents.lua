#!/usr/bin/env -S luajit -E
local function absolute_entries(paths)
	local entries = {}
	for path in paths:gmatch("[^;]+") do
		if path:sub(1, 1) == "/" then
			entries[#entries + 1] = path
		end
	end
	return table.concat(entries, ";")
end

package.path = absolute_entries(package.path)
package.cpath = absolute_entries(package.cpath)
local home = os.getenv("HOME")
if home and home:sub(1, 1) == "/" and not home:find("[;?]") then
	local tree = home .. "/.local/share/orc/rocks"
	package.path = tree
		.. "/share/lua/5.1/?.lua;"
		.. tree
		.. "/share/lua/5.1/?/init.lua;"
		.. package.path
	package.cpath = tree .. "/lib/lua/5.1/?.so;" .. package.cpath
end
local install =
	" Install Lua 5.1 rocks in ~/.local/share/orc/rocks or the system LuaJIT tree (docs/runtime-dependencies.md)."
local found, uv = pcall(require, "luv")
assert(found, "orc requires luv: " .. tostring(uv) .. install)
local file = assert(uv.fs_realpath(arg[0]))
local root = assert(file:match("^(.*)/[^/]+/[^/]+$"))
assert(not root:find("[;?]"), "orc installation path cannot contain ';' or '?'")
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path
local codec_ok, codec_error = pcall(require, "orc.codec")
assert(codec_ok, tostring(codec_error) .. install)
assert(#arg == 0 or #arg == 1 and arg[1] == "--check", "usage: gen-agents.lua [--check]")
local result = require("orc.generator").generate(
	require("orc.runtime").new({ root = root }),
	arg[1] == "--check"
)
io.stdout:write(result.out)
io.stdout:flush()
os.exit(result.code)
