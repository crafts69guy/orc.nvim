#!/usr/bin/env luajit
local uv = require("luv")
local M = {}
local source = assert(uv.fs_realpath(debug.getinfo(1, "S").source:sub(2)))
local root = assert(source:match("^(.*)/evals/[^/]+/fixture%.lua$"))

---Prepare this case's disposable repository; never execute models.
---@param target? string
---@return boolean
function M.run(target)
	package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path
	local rt = require("orc.runtime").new({ root = root })
	return require("orc.eval").scaffold(rt, "pressure-inconclusive-review", target or rt.cwd)
end
if arg and arg[0] and uv.fs_realpath(arg[0]) == source then
	M.run()
end
return M
