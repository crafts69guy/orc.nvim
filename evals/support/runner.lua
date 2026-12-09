local util = require("orc.util")
local uv = require("luv")
local M = {}

local function lua_files(path, pattern)
	local files = {}
	local request, err, code = uv.fs_scandir(path)
	if not request then
		assert(code == "ENOENT", err)
		return files
	end
	while true do
		local name = uv.fs_scandir_next(request)
		if not name then
			break
		end
		if name:match(pattern) then
			files[#files + 1] = name
		end
	end
	table.sort(files)
	return files
end

---Run a scaffold's own tests without dependencies, returning TAP-style totals.
---@param root string
---@return integer code
---@return string output
function M.run(root)
	local old_path, saved = package.path, {}
	package.path = root .. "/src/?.lua;" .. package.path
	for _, file in ipairs(lua_files(root .. "/src", "%.lua$")) do
		local name = file:sub(1, -5)
		saved[name] = package.loaded[name] or false
		package.loaded[name] = nil
	end
	local passed, failed, output = 0, 0, {}
	local test = {}
	function test.eq(actual, expected)
		assert(
			util.deep_equal(actual, expected),
			"expected " .. tostring(expected) .. ", got " .. tostring(actual)
		)
	end
	function test.error(kind, fn)
		local ok, err = pcall(fn)
		assert(not ok and type(err) == "table" and err.kind == kind, "expected " .. kind)
	end
	function test.test(name, fn)
		local ok, err = pcall(fn)
		if ok then
			passed = passed + 1
		else
			failed = failed + 1
		end
		output[#output + 1] = (ok and "ok " or "not ok ")
			.. name
			.. (ok and "" or (" " .. tostring(err)))
	end
	for _, file in ipairs(lua_files(root .. "/test", "_spec%.lua$")) do
		local ok, err = pcall(function()
			assert(loadfile(root .. "/test/" .. file))()(test)
		end)
		if not ok then
			failed = failed + 1
			output[#output + 1] = "not ok " .. file .. " " .. tostring(err)
		end
	end
	package.path = old_path
	for name, value in pairs(saved) do
		package.loaded[name] = value or nil
	end
	output[#output + 1] = "# pass " .. passed
	output[#output + 1] = "# fail " .. failed
	return failed == 0 and 0 or 1, table.concat(output, "\n") .. "\n"
end

if
	arg
	and arg[0]
	and uv.fs_realpath(arg[0]) == uv.fs_realpath(debug.getinfo(1, "S").source:sub(2))
then
	local code, output = M.run(assert(uv.cwd()))
	io.stdout:write(output)
	if code ~= 0 then
		error("fixture tests failed", 0)
	end
end
return M
