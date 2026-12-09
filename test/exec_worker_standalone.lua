package.path = "./lua/?.lua;" .. package.path
local codec = require("orc.codec")
local runtime = require("orc.runtime")
local uv = require("luv")

local run_id, task = "pipe-run", "fixture"
local function record_path(root)
	return root .. "/.orc/workers/" .. codec.sha256(root .. "\0" .. task) .. ".json"
end

if arg[1] == "--runner" then
	local root = assert(arg[2])
	local file = record_path(root)
	local rt = runtime.new({
		cwd = root,
		env = {
			ORC_WORKER_FILE = file,
			ORC_WORKER_RUN_ID = run_id,
			ORC_FIXTURE_ROOT = root,
			ORC_INKDROP_MCP_MODE = "inherit",
			REX_SESSION = "session:fixture",
			REX_BLOCK = "block:fixture",
		},
	})
	rt.write(
		file,
		rt.encode({
			runId = run_id,
			task = task,
			path = root,
			root = root,
			feature = "fixture",
			kind = "codex",
			role = "implementer",
			transport = "exec",
			state = "working",
			report = root .. "/report.md",
			brief = root .. "/brief.md",
			blockId = rt.env.REX_BLOCK,
			sessionId = rt.env.REX_SESSION,
			hostId = "fixture-host",
			instanceId = "fixture-instance",
			execHandshake = true,
			process = { pid = uv.os_getpid() },
		})
	)
	local result = require("orc.workers").worker_run(rt, file)
	rt.write(root .. "/result.json", rt.encode(result))
	io.stdout:flush()
	os.exit(result.code)
end

local root =
	assert(uv.fs_realpath((assert(uv.fs_mkdtemp(assert(uv.os_tmpdir()) .. "/orc-exec-XXXXXX")))))
local rt = runtime.new({ cwd = root })
local file = record_path(root)
local lock = file .. "." .. run_id .. ".exec.lock"
local codex = root .. "/bin/codex"
local runner, pid, read_fd, child_exit, child_signal

local function ready(condition, message)
	local deadline = rt.clock() + 5000
	while not condition() do
		assert(rt.clock() < deadline, message)
		rt.sleep(10)
	end
end

local ok, err = xpcall(function()
	rt.write(
		codex,
		[=[#!/bin/sh
if [ "$1" = mcp ]; then printf '[]\n'; exit 0; fi
cd "$ORC_FIXTURE_ROOT" || exit 2
echo "$$" > child.pid
while [ ! -f release ]; do /bin/sleep 0.02; done
printf '%s\n' '{"type":"thread.started","thread_id":"pipe-test"}'
exec /bin/sleep 15
]=]
	)
	assert(uv.fs_chmod(codex, 493))
	local pipe = assert(uv.pipe())
	read_fd = pipe.read
	runner = assert(uv.spawn("/usr/bin/env", {
		args = {
			"PATH=" .. root .. "/bin:" .. assert(rt.env.PATH),
			assert(uv.exepath()),
			arg[0],
			"--runner",
			root,
		},
		stdio = { nil, pipe.write, 2 },
	}, function(code, signal)
		child_exit, child_signal = code, signal
		runner:close()
	end))
	assert(uv.fs_close(pipe.write))
	ready(function()
		pid = tonumber((rt.read(root .. "/child.pid")))
		return pid or child_exit
	end, "Codex fixture never started")
	assert(pid and uv.kill(pid, 0), "runner exited before starting its child")
	assert(rt.exists(lock) and not rt.decode(assert(rt.read(file))).execFinished)
	assert(uv.fs_close(read_fd))
	read_fd = nil
	rt.write(root .. "/release", "")
	ready(function()
		return child_exit ~= nil
	end, "runner did not exit after its pane disconnected")
	assert(
		child_signal == 0 and child_exit ~= 0,
		("broken pipe killed the runner before cleanup (exit %s, signal %s)"):format(
			child_exit,
			child_signal
		)
	)
	local alive, _, reason = uv.kill(pid, 0)
	assert(not alive and reason == "ESRCH", "runner left its Codex child alive")
	assert(not rt.exists(lock), "runner left its ownership lock")
	local record = rt.decode(assert(rt.read(file)))
	assert(record.execFinished and record.exitCode == child_exit and record.threadId == "pipe-test")
	local result = rt.decode(assert(rt.read(root .. "/result.json")))
	assert(result.code == child_exit and result.err:lower():find("broken pipe", 1, true))
end, debug.traceback)
if read_fd then
	uv.fs_close(read_fd)
end
if not ok then
	if pid then
		uv.kill(pid, "sigterm")
	end
	if runner and not runner:is_closing() then
		runner:kill("sigterm")
	end
end
rt.remove(root)
assert(ok, err)
print("ok closed exec pane stops the child, persists failure, and removes the run lock")
