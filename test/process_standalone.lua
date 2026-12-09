local uv = require("luv")
assert(rawget(_G, "vim") == nil, "standalone tests require a LuaJIT host without Neovim")
local root = assert(uv.fs_realpath(debug.getinfo(1, "S").source:sub(2))):match("^(.*)/test/[^/]+$")
local lua_path = root .. "/lua/?.lua;"
if not Test then
	package.path = lua_path .. package.path
end
local process = require("orc.process")
local cwd = assert(uv.cwd())
local luv = assert(uv.fs_realpath(assert(package.searchpath("luv", package.cpath))))
local base_env = { PATH = "/usr/bin:/bin", ORC_PROCESS_VALUE = "base", LUA_CPATH = luv }
local driver = process.new({ cwd = cwd, env = base_env })
local luajit = assert(uv.exepath())

local function equal(actual, expected)
	assert(actual == expected, ("expected %s, got %s"):format(tostring(expected), tostring(actual)))
end

local function test(name, run)
	local function exercise()
		uv.run("nowait")
		local existing = {}
		uv.walk(function(handle)
			existing[handle] = true
		end)
		run()
		uv.run("nowait")
		local leaked = {}
		uv.walk(function(handle)
			if not existing[handle] then
				leaked[#leaked + 1] = handle:get_type()
			end
		end)
		equal(table.concat(leaked, ", "), "")
	end
	if Test then
		Test.test("process standalone " .. name, exercise)
	else
		exercise()
		print("ok " .. name)
	end
end

local function wait_for(condition, sleep)
	sleep = sleep or driver.sleep
	local deadline = uv.hrtime() + 5000000000
	while not condition() do
		assert(uv.hrtime() < deadline, "process callback did not complete")
		sleep(10)
	end
end

local child_preamble = ([[
package.path = %q .. package.path
local uv = require("luv")
local driver = require("orc.process").new({ cwd = assert(uv.cwd()), env = assert(uv.os_environ()) })
]]):format(lua_path)

local function child(source, options)
	options = options or {}
	options.timeout = 5000
	return driver.exec({ luajit, "-e", child_preamble .. source }, options)
end

test("exec preserves literal argv, stdin, and separate output", function()
	local literal = "a;$(false) 'quoted' b\n"
	local result = driver.exec({ "printf", "%s", literal })
	equal(result.code, 0)
	equal(result.signal, 0)
	equal(result.stdout, literal)
	equal(driver.exec({ "cat" }, { stdin = "input\0bytes\n" }).stdout, "input\0bytes\n")

	result = driver.exec({ "/bin/sh", "-c", "printf out; printf err >&2; exit 7" })
	equal(result.code, 7)
	equal(result.signal, 0)
	equal(result.stdout, "out")
	equal(result.stderr, "err")

	result = driver.exec({ "/bin/sh", "-c", "kill -TERM $$" })
	equal(result.signal, uv.constants.SIGTERM)
end)

test("exec closes pending stdin after early child exit", function()
	local result = driver.exec({ "/bin/sh", "-c", "printf exited; exit 23" }, {
		stdin = ("ignored input\n"):rep(256 * 1024),
		timeout = 2500,
	})
	equal(result.code, 23)
	equal(result.signal, 0)
	equal(result.stdout, "exited")
end)

test("stdin preserves an inherited ignored SIGPIPE disposition", function()
	local result = driver.exec({
		"/bin/sh",
		"-c",
		[[trap '' PIPE; exec "$@"]],
		"probe",
		luajit,
		"-e",
		child_preamble .. [[
local ffi = require("ffi")
ffi.cdef("int raise(int sig);")
assert(ffi.C.raise(uv.constants.SIGPIPE) == 0)
local input = ("input\0bytes\n"):rep(128 * 1024)
assert(driver.exec({ "/bin/cat" }, { stdin = input }).stdout == input)
local exited = driver.exec({ "/bin/sh", "-c", "exit 23" }, { stdin = input })
assert(exited.code == 23)
uv.run("nowait")
assert(ffi.C.raise(uv.constants.SIGPIPE) == 0)
io.write("continued")
]],
	}, { timeout = 5000 })
	equal(result.signal, 0)
	equal(result.code, 0)
	equal(result.stdout, "continued")
end)

test("cwd and complete environment are resolved per command", function()
	local dir = assert(uv.fs_mkdtemp(cwd .. "/process-cwd-XXXXXX"))
	local ok, err = pcall(function()
		local command = {
			"/bin/sh",
			"-c",
			'printf "%s|%s|" "${ORC_PROCESS_VALUE-unset}" "$ORC_PROCESS_ADDED"; pwd -P',
		}
		equal(driver.exec(command).stdout, "base||" .. cwd .. "\n")
		equal(
			driver.exec(command, {
				cwd = dir,
				env = { ORC_PROCESS_VALUE = false, ORC_PROCESS_ADDED = 42 },
			}).stdout,
			"unset|42|" .. assert(uv.fs_realpath(dir)) .. "\n"
		)
		equal(driver.exec(command).stdout, "base||" .. cwd .. "\n")
	end)
	assert(uv.fs_rmdir(dir))
	assert(ok, err)
end)

test("runtime resolves current defaults when launching each child", function()
	local runtime = require("orc.runtime")
	local rt = runtime.new({ cwd = cwd, env = { ORC_PROCESS_VALUE = "initial" } })
	local dir = assert(uv.fs_mkdtemp(cwd .. "/runtime-cwd-XXXXXX"))
	local ok, err = pcall(function()
		local command = {
			"/bin/sh",
			"-c",
			'printf "%s|%s|" "${ORC_PROCESS_VALUE-unset}" "$ORC_PROCESS_ADDED"; /bin/pwd -P',
		}
		local actual_dir = assert(uv.fs_realpath(dir)) .. "\n"
		equal(rt.exec(command).stdout, "initial||" .. cwd .. "\n")
		rt.cwd, rt.env = dir, { ORC_PROCESS_VALUE = "reassigned" }
		local async_result, stream_result, output = nil, nil, ""
		local async = rt.async(command, nil, function(result)
			async_result = result
		end)
		rt.env.ORC_PROCESS_VALUE = "mutated"
		local stream = rt.stream(command, {
			on_exit = function(result)
				stream_result = result
			end,
		}, function(chunk)
			output = output .. chunk
		end)
		equal(
			rt.exec(command, {
				cwd = "/",
				env = { ORC_PROCESS_VALUE = false, ORC_PROCESS_ADDED = 42 },
			}).stdout,
			"unset|42|/\n"
		)
		equal(async_result, nil)
		equal(stream_result, nil)
		wait_for(function()
			return async_result ~= nil and stream_result ~= nil
		end, rt.sleep)
		equal(assert(async_result).stdout, "reassigned||" .. actual_dir)
		equal(assert(stream_result).code, 0)
		equal(output, "mutated||" .. actual_dir)
		assert(not async.running() and not stream.running())
	end)
	assert(uv.fs_rmdir(dir))
	assert(ok, err)
	assert(rawget(_G, "vim") == nil, "runtime populated the Neovim global")
end)

test("runtime mkdir reports an obstructing file and preserves it", function()
	local rt = require("orc.runtime").new()
	local dir = assert(uv.fs_mkdtemp(cwd .. "/runtime-mkdir-XXXXXX"))
	local ok, err = pcall(function()
		local file = rt.path(dir, "file")
		rt.write(file, "keep")
		local created, mkdir_error = pcall(rt.mkdir, file)
		assert(not created, "mkdir accepted an existing regular file")
		assert(tostring(mkdir_error):find("cannot create directory", 1, true), tostring(mkdir_error))
		assert(tostring(mkdir_error):find("EEXIST", 1, true), tostring(mkdir_error))
		equal(rt.read(file), "keep")
		created, mkdir_error = pcall(rt.mkdir, rt.path(file, "child"))
		assert(not created and tostring(mkdir_error):find("ENOTDIR", 1, true), tostring(mkdir_error))
		equal(rt.read(file), "keep")
	end)
	rt.remove(dir)
	assert(ok, err)
end)

test("captured output normalizes CRLF even across read boundaries", function()
	local read_start = uv.read_start
	uv.read_start = function(pipe, callback)
		return read_start(pipe, function(err, data)
			if not data then
				callback(err, nil)
				return
			end
			for index = 1, #data do
				callback(nil, data:sub(index, index))
			end
		end)
	end
	local ok, result =
		pcall(driver.exec, { "/bin/sh", "-c", "printf 'a\r\nb\r'; printf 'c\r\n' >&2" })
	uv.read_start = read_start
	assert(ok, result)
	equal(result.stdout, "a\nb\r")
	equal(result.stderr, "c\n")
end)

test("stream drains both channels before completion and allows nested exec", function()
	local stdout, stderr = {}, {}
	local completed, nested
	local payload = ("large output\n"):rep(100000)
	local handle = driver.stream({
		luajit,
		"-e",
		[[io.write(("large output\n"):rep(100000), "last out\r\n")
io.stderr:write(("large output\n"):rep(100000), "last err\r\n")]],
	}, {
		timeout = 5000,
		on_stderr = function(chunk)
			equal(completed, nil)
			stderr[#stderr + 1] = chunk
		end,
		on_exit = function(result)
			assert(table.concat(stdout) == payload .. "last out\r\n", "incomplete or changed stdout")
			assert(table.concat(stderr) == payload .. "last err\r\n", "incomplete or changed stderr")
			equal(nested, "inside stream")
			equal(driver.exec({ "printf", "%s", "inside completion" }).stdout, "inside completion")
			completed = result
		end,
	}, function(chunk)
		equal(completed, nil)
		if not nested then
			nested = driver.exec({ "printf", "%s", "inside stream" }).stdout
		end
		stdout[#stdout + 1] = chunk
	end)
	equal(nested, nil)
	wait_for(function()
		return completed ~= nil
	end)
	equal(completed.code, 0)
	equal(completed.stdout, "")
	equal(completed.stderr, "")
	handle.stop()
end)

test("nested sleep pumps libuv without delivering completion inside a data callback", function()
	local completed = false
	local received = ""
	driver.stream({ "printf", "%s", "last chunk" }, {
		on_exit = function()
			equal(received, "last chunk")
			completed = true
		end,
	}, function(chunk)
		local fired = false
		local timer = assert(uv.new_timer())
		timer:start(0, 0, function()
			timer:close()
			fired = true
		end)
		driver.sleep(0)
		assert(fired, "nested sleep did not pump libuv")
		assert(not completed, "completion entered the data callback")
		received = received .. chunk
	end)
	uv.run()
	driver.sleep(0)
	assert(completed)
end)

test("callback exceptions leave later callbacks dispatchable", function()
	local completed = false
	driver.stream({ "printf", "%s", "last chunk" }, {
		on_exit = function()
			completed = true
		end,
	}, function()
		error("callback failed")
	end)
	uv.run()
	local ok, err = pcall(driver.sleep, 0)
	assert(not ok and tostring(err):find("callback failed", 1, true), err)
	assert(not completed)
	driver.sleep(0)
	assert(completed)
end)

test("missing executable and cwd return 127, including deferred async failure", function()
	local absent = "orc-standalone-missing-executable"
	local result = driver.exec({ absent })
	equal(result.code, 127)
	equal(result.signal, 0)
	assert(result.stderr:find("ENOENT", 1, true), result.stderr)
	equal(driver.exec({ "/bin/pwd" }, { cwd = cwd .. "/" .. absent }).code, 127)

	local completed
	local handle = driver.async({ absent }, nil, function(value)
		completed = value
	end)
	handle.stop()
	equal(completed, nil)
	wait_for(function()
		return completed ~= nil
	end)
	equal(completed.code, 127)
end)

test("timeout escalates when the child ignores SIGTERM", function()
	local started = uv.hrtime()
	local result = driver.exec({ "/bin/sh", "-c", "trap '' TERM; printf ready; exec /bin/sleep 4" }, {
		timeout = 1000,
	})
	equal(result.stdout, "ready")
	equal(result.code, 124)
	equal(result.signal, uv.constants.SIGKILL)
	assert(uv.hrtime() - started < 3000000000, "timeout did not bound execution")
end)

test("timeout bounds output drainage when a descendant holds a pipe open", function()
	local started = uv.hrtime()
	local result = driver.exec({
		"/bin/sh",
		"-c",
		[[/bin/sleep 4 2>/dev/null & printf '%s\n' "$!"]],
	}, { timeout = 500 })
	local elapsed = uv.hrtime() - started
	local descendant = assert(tonumber(result.stdout), result.stdout)
	if elapsed < 3000000000 then
		assert(uv.kill(descendant, "sigterm"))
	end
	equal(result.code, 124)
	equal(result.signal, 0)
	assert(elapsed < 3000000000, "timeout did not bound drainage")
end)

test("stop twice terminates only its own child and completes once", function()
	local stopped, other
	local completions = 0
	local handle
	handle = driver.stream({ "/bin/sh", "-c", "printf ready; exec /bin/sleep 4" }, {
		on_exit = function(result)
			completions = completions + 1
			stopped = result
		end,
	}, function()
		handle.stop()
		handle.stop()
	end)
	driver.async({ "cat" }, { stdin = "unaffected" }, function(result)
		other = result
	end)
	wait_for(function()
		return stopped and other
	end)
	equal(stopped.signal, uv.constants.SIGTERM)
	equal(other.code, 0)
	equal(other.stdout, "unaffected")
	handle.stop()
	driver.sleep(0)
	equal(completions, 1)
end)

local function with_kill_override(kill, start)
	local spawn = uv.spawn
	uv.spawn = function(...)
		local spawned, pid = spawn(...)
		local child_handle = assert(spawned, pid)
		local handle = {
			kill = function(_, name)
				return kill(child_handle, pid, name)
			end,
			is_closing = function()
				return child_handle:is_closing()
			end,
			close = function()
				child_handle:close()
			end,
		}
		return handle, pid
	end
	local ok, result = pcall(start)
	uv.spawn = spawn
	assert(ok, result)
	return result
end

test("failed escalation reports EPERM while the child remains watched", function()
	local pid
	local signals = {}
	local completions = 0
	local result, handle
	handle = with_kill_override(function(_, child_pid, name)
		pid = child_pid
		signals[#signals + 1] = name
		return nil, "EPERM: operation not permitted", "EPERM"
	end, function()
		return driver.stream({ "/bin/sh", "-c", "printf ready; exec /bin/sleep 4" }, {
			on_exit = function(value)
				completions = completions + 1
				result = value
			end,
		}, function()
			handle.stop()
		end)
	end)
	wait_for(function()
		return result
	end)
	assert(result.stop_error and result.stop_error:find("EPERM", 1, true), result.stderr)
	assert(result.stderr:find("SIGKILL", 1, true), result.stderr)
	assert(result.code ~= 0)
	equal(result.signal, 0)
	equal(table.concat(signals, ","), "sigterm,sigkill")
	assert(handle.running(), "the failure report was mistaken for an exit")
	assert(uv.kill(pid, "sigterm"))
	wait_for(function()
		return not handle.running()
	end)
	equal(completions, 1)
end)

test("ESRCH during escalation waits for the real exit status", function()
	local result = with_kill_override(function(child_handle, _, name)
		if name == "sigterm" then
			return 0
		end
		assert(child_handle:kill(name))
		return nil, "ESRCH: no such process", "ESRCH"
	end, function()
		return driver.exec({ "/bin/sleep", "4" }, { timeout = 10 })
	end)
	equal(result.stop_error, nil)
	equal(result.code, 124)
	equal(result.signal, uv.constants.SIGKILL)
end)

test("interactive inherits descriptors and propagates exit and signal status", function()
	local result = child(
		[[
assert(driver.interactive({ "/bin/sh", "-c", 'cat; printf "%s" "$ORC_PROCESS_VALUE" >&2; exit 7' }, {
	env = { ORC_PROCESS_VALUE = "interactive" },
}) == 7)
assert(driver.interactive({ "/bin/sh", "-c", "kill -TERM $$" }) == 143)
]],
		{ stdin = "input inherited" }
	)
	equal(result.code, 0)
	equal(result.stdout, "input inherited")
	equal(result.stderr, "interactive")
end)

test("interactive forwards parent SIGINT and SIGTERM to the child", function()
	local result = child(([[
for _, signal in ipairs({ "sigint", "sigterm" }) do
	local script = ([=[
		local uv = require("luv")
		local watcher = assert(uv.new_signal())
		watcher:start(%%q, function() os.exit(23) end)
		assert(uv.kill(%%d, %%q))
		local deadline = assert(uv.new_timer())
		deadline:start(2000, 0, function() os.exit(24) end)
		uv.run()
	]=]):format(signal, uv.os_getpid(), signal)
	assert(driver.interactive({ %q, "-e", script }) == 23, signal)
end
]]):format(luajit))
	assert(result.code == 0, result.stderr)
end)

test("replace searches the merged PATH and keeps the same PID", function()
	local result = child([[
io.write(uv.os_getpid(), "\n")
os.exit(driver.replace({ "sh", "-c", 'printf "%s|%s|%s\n" "$$" "$OVERRIDE" "${ORC_PROCESS_VALUE-unset}"; pwd -P' }, {
	cwd = "/",
	env = { PATH = ":bin", OVERRIDE = 42, ORC_PROCESS_VALUE = false },
}))
]])
	assert(result.code == 0, result.stderr)
	local before, after = result.stdout:match("^(%d+)\n(%d+)|42|unset\n/\n$")
	assert(before and after, result.stdout)
	equal(after, before)
end)

test("replace distinguishes missing executable and cwd and preserves the original cwd", function()
	local result = child([[
local original = assert(uv.cwd())
assert(driver.replace({ "./orc-standalone-missing-executable" }, { cwd = "/" }) == 127)
assert(uv.cwd() == original)
local status = driver.replace({ "/bin/sh" }, { cwd = "/orc-standalone-missing-cwd" })
assert(status == 1, "expected 1 for missing cwd, got " .. status)
assert(uv.cwd() == original)
io.write("continued")
]])
	assert(result.code == 0, result.stderr)
	equal(result.stdout, "continued")
	assert(result.stderr:find("./orc-standalone-missing-executable:", 1, true), result.stderr)
end)

test("replace launches from a deleted caller cwd", function()
	local result = child([[
local dir = assert(uv.fs_mkdtemp(assert(uv.os_tmpdir()) .. "/process-deleted-cwd-XXXXXX"))
assert(uv.chdir(dir))
assert(uv.fs_rmdir(dir))
assert(not uv.cwd(), "the caller cwd is still available")
os.exit(driver.replace({ "/bin/pwd", "-P" }, { cwd = "/" }))
]])
	equal(result.code, 0)
	equal(result.stdout, "/\n")
	equal(result.stderr, "")
end)

test("replace preserves failed execve status and diagnostic from a deleted caller cwd", function()
	local result = child([[
local dir = assert(uv.fs_mkdtemp(assert(uv.os_tmpdir()) .. "/process-deleted-cwd-XXXXXX"))
assert(uv.chdir(dir))
assert(uv.fs_rmdir(dir))
assert(not uv.cwd(), "the caller cwd is still available")
os.exit(driver.replace({ dir .. "/missing" }, { cwd = "/" }))
]])
	assert(result.code == 127, "expected 127, got " .. result.code .. ": " .. result.stderr)
	equal(result.signal, 0)
	equal(result.stdout, "")
	assert(
		result.stderr:match("^/.+/process%-deleted%-cwd%-.+/missing: No such file or directory\n$"),
		result.stderr
	)
end)
