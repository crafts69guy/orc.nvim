local home = os.getenv("HOME")
if home and home:match("^/") and not home:find("[;?]") then
	local tree = home .. "/.local/share/orc/rocks"
	package.path = tree
		.. "/share/lua/5.1/?.lua;"
		.. tree
		.. "/share/lua/5.1/?/init.lua;"
		.. package.path
	package.cpath = tree .. "/lib/lua/5.1/?.so;" .. package.cpath
end
local uv = require("luv")
local file = assert(uv.fs_realpath(arg[0]))
local cwd = assert(uv.cwd())
local source = assert(file:match("^(.*)/test/[^/]+$"))
local root = os.getenv("ORC_TEST_ROOT") or (uv.fs_stat(cwd .. "/test/run.lua") and cwd) or source
root = assert(uv.fs_realpath(root))
assert(not (root .. source):find("[;?]"), "test roots cannot contain ';' or '?'")
package.path = root
	.. "/lua/?.lua;"
	.. root
	.. "/lua/?/init.lua;"
	.. root
	.. "/?.lua;"
	.. source
	.. "/lua/?.lua;"
	.. source
	.. "/?.lua;"
	.. package.path

-- Tests must not see the invoking orc/Rex session.
for name in pairs(assert(uv.os_environ())) do
	if
		name:match("^ORC")
		or name:match("^REX_")
		or name:match("^INKDROP_")
		or name == "CLAUDE_CONFIG_DIR"
		or name == "CODEX_HOME"
	then
		assert(uv.os_unsetenv(name))
	end
end
assert(uv.os_setenv("LUA_PATH", package.path))
assert(uv.os_setenv("LUA_CPATH", package.cpath))
local runtime = require("orc.runtime")
local support = require("test.support.harness")
local util = require("orc.util")
local rt = runtime.new()

local tests, temporary, restorations = {}, {}, {}
local filter, coverage, coverage_session
local index = 1
while index <= #arg do
	if arg[index] == "--filter" then
		index = index + 1
		filter = assert(arg[index], "--filter needs a substring")
	elseif arg[index] == "--coverage" then
		coverage = true
	else
		error("unknown test option: " .. arg[index])
	end
	index = index + 1
end

---@class orc.Test
---@field test fun(name:string,fn:function) Register a test.
---@field eq fun(actual:any,expected:any) Assert deep equality.
---@field raises fun(pattern:string,fn:function)
---@field temp fun():string Create an automatically cleaned temporary directory.
Test = {}

function Test.test(name, fn)
	assert(type(name) == "string" and type(fn) == "function", "test needs a name and function")
	tests[#tests + 1] = { name = name, run = fn }
end

function Test.eq(actual, expected)
	assert(
		util.deep_equal(actual, expected),
		"expected " .. support.describe(expected) .. ", got " .. support.describe(actual)
	)
end

function Test.raises(pattern, fn)
	local ok, err = pcall(fn)
	assert(not ok, "expected an error matching " .. pattern)
	assert(
		tostring(err):match(pattern),
		"expected error matching " .. pattern .. ", got " .. tostring(err)
	)
end

---@param value unknown
---@return unknown
function Test.invalid(value)
	return value
end

function Test.temp()
	local dir = assert(util.fs.mkdtemp("orc-test"))
	local path = assert(uv.fs_realpath(dir))
	temporary[#temporary + 1] = path
	return path
end

---@param depth integer
local function unwind(depth)
	for index = #restorations, depth + 1, -1 do
		local entry = restorations[index]
		entry.target[entry.key] = entry.original
		restorations[index] = nil
	end
end

---@generic T
---@param target table
---@param key string
---@param value T
---@param exercise? fun()
---@return fun() restore
function Test.replace(target, key, value, exercise)
	local depth = #restorations
	local entry = { target = target, key = key, original = target[key] }
	restorations[depth + 1] = entry
	target[key] = value
	local function restore()
		if restorations[depth + 1] == entry then
			unwind(depth)
		end
	end
	if exercise then
		local ok, err = xpcall(exercise, debug.traceback)
		restore()
		assert(ok, err)
	end
	return restore
end

local current = "none"
local exit = os.exit
local function finish(code)
	unwind(0)
	if coverage_session then
		local ok, err = pcall(coverage_session.stop)
		if not ok then
			io.stderr:write("orc test runner: coverage shutdown failed: " .. tostring(err) .. "\n")
			code = 1
		end
	end
	for _, path in ipairs(temporary) do
		local ok, err = pcall(rt.remove, path)
		if not ok then
			io.stderr:write(tostring(err) .. "\n")
			code = 1
		end
	end
	io.stdout:flush()
	io.stderr:flush()
	exit(code)
end

rawset(os, "exit", function()
	io.stderr:write(
		"orc test runner: exited before the run finished (last test: " .. current .. ")\n"
	)
	finish(1)
end)

local function run()
	if coverage then
		local ok, module = pcall(require, "test.support.coverage")
		assert(ok, "coverage requested but coverage tooling is unavailable: " .. tostring(module))
		coverage_session = module.start(root)
	end
	local dir = rt.path(root, "test")
	for _, name in ipairs(rt.list(dir)) do
		if name:match("_spec%.lua$") then
			dofile(rt.path(dir, name))
		end
	end
	local passed, failed = 0, 0
	for _, test in ipairs(tests) do
		if not filter or test.name:find(filter, 1, true) then
			current = test.name
			local ok, err = xpcall(test.run, debug.traceback)
			unwind(0)
			if ok then
				passed = passed + 1
				io.stdout:write("ok " .. test.name .. "\n")
			else
				failed = failed + 1
				io.stderr:write("not ok " .. test.name .. "\n" .. tostring(err) .. "\n")
			end
		end
	end
	assert(passed + failed > 0, "no tests matched")
	io.stdout:write(string.format("# pass %d\n# fail %d\n", passed, failed))
	if coverage then
		local accepted, reason, report = coverage_session.check(90)
		rt.write(rt.path(root, "coverage", "report.json"), rt.encode(report) .. "\n")
		for _, name in ipairs({ "lines", "branches", "functions" }) do
			local metric = report[name]
			io.stdout:write(
				string.format(
					"# coverage %s %d/%d %.2f%%\n",
					name,
					metric.hit,
					metric.total,
					metric.percent
				)
			)
		end
		if not accepted then
			io.stderr:write(reason .. "\n")
			failed = failed + 1
		end
	end
	return failed == 0 and 0 or 1
end

local ok, result = xpcall(run, debug.traceback)
if not ok then
	io.stderr:write(tostring(result) .. "\n")
	result = 1
end
finish(result)
