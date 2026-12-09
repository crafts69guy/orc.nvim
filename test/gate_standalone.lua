if not Test then
	package.path = "./lua/?.lua;" .. package.path
end
local gate = require("orc.gate")
local runtime = require("orc.runtime")
local uv = require("luv")
local root = Test and Test.temp()
	or assert(uv.fs_mkdtemp(assert(uv.os_tmpdir()) .. "/orc-gate-XXXXXX"))
local lock = root .. "/gate.lock"
local rt = runtime.new({ cwd = root, env = { ORC_GATE_LOCK = lock } })
local children = {}

local function failed_stop()
	local rt = runtime.new({ cwd = root, env = { ORC_GATE_LOCK = lock } })
	local watchers = {}
	local interrupt, complete
	local pumps, running = 0, true
	local new_signal = uv.new_signal
	uv.new_signal = function()
		return {
			start = function(_, signal, callback)
				watchers[signal] = callback
				return true
			end,
			stop = function() end,
			close = function() end,
		}
	end
	rt.stream = function(_, opts)
		interrupt = assert(watchers[uv.constants.SIGTERM], "missing numeric SIGTERM watcher")
		complete = assert(opts.on_exit)
		return {
			stop = function() end,
			running = function()
				return running
			end,
		}
	end
	rt.sleep = function()
		pumps = pumps + 1
		assert(rt.exists(lock), "gate released the lock while the child was live")
		if pumps == 1 then
			interrupt("sigterm")
		elseif pumps == 2 then
			complete({
				code = 1,
				signal = 0,
				stdout = "",
				stderr = "kill denied",
				stop_error = "kill denied",
			})
		else
			assert(pumps == 3, "gate failed to finish after the child exited")
			running = false
		end
	end
	local ok, result = pcall(gate.run, rt, { "--", "true" })
	uv.new_signal = new_signal
	assert(ok, result)
	assert(not running, "gate returned before the child exited")
	assert(result.code == 143 and not rt.exists(lock), "gate lost signal status or leaked the lock")
	assert(result.err:find("kill denied", 1, true), "gate lost the stop diagnostic")
end

local function real_children()
	local bin = rt.path(rt.root, "bin", "orc")
	local function command(label, script)
		return { assert(uv.exepath()), bin, "gate", "--label", label, "--", "/bin/sh", "-c", script }
	end
	local function start(label, script, callback, on_stderr)
		children[#children + 1] =
			rt.async(command(label, script), { timeout = 7000, on_stderr = on_stderr }, callback)
	end
	local function wait_for(condition, message)
		local deadline = rt.clock() + 5000
		while not condition() do
			assert(rt.clock() < deadline, message)
			rt.sleep(10)
		end
	end
	local first, second, interrupted
	local queued = false
	start(
		"first fixture",
		"touch started; while [ ! -f release ]; do sleep 0.02; done; touch finished",
		function(result)
			first = result
		end
	)
	wait_for(function()
		return rt.exists(root .. "/started") or first
	end, "first gate did not start its child")
	assert(not first, first and first.stderr)
	local owner = assert(rt.read(lock))
	start("second fixture", "test -f finished", function(result)
		second = result
	end, function(chunk)
		queued = queued or chunk:find("waiting for first fixture", 1, true) ~= nil
	end)
	wait_for(function()
		return queued or second
	end, "second gate did not queue")
	assert(queued and not second and rt.read(lock) == owner, "competing gate acquired a live lock")
	rt.write(root .. "/release", "")
	wait_for(function()
		return first and second
	end, "gates did not exit after release")
	assert(first.code == 0 and second.code == 0 and not rt.exists(lock))

	start("signal fixture", 'echo "$$" > child.pid; exec /bin/sleep 15', function(result)
		interrupted = result
	end)
	wait_for(function()
		return tonumber((rt.read(root .. "/child.pid"))) or interrupted
	end, "signal gate did not start its child")
	assert(not interrupted, interrupted and interrupted.stderr)
	local pid = assert(tonumber(rt.read(root .. "/child.pid")))
	local owner_pid = rt.decode(assert(rt.read(lock))).pid
	assert(uv.kill(pid, 0))
	assert(uv.kill(owner_pid, "sigterm"))
	wait_for(function()
		return interrupted
	end, "signal gate did not exit")
	local alive, _, reason = uv.kill(pid, 0)
	assert(not alive and reason == "ESRCH", "gate exited with a live child")
	assert(
		interrupted.code == 143 and not rt.exists(lock),
		("expected signal exit 143 and no lock, got exit %s and lock %s: %s"):format(
			interrupted.code,
			tostring(rt.exists(lock)),
			interrupted.stderr
		)
	)

	rt.write(lock, rt.encode({ pid = owner_pid, label = "dead fixture" }))
	local recovered = rt.exec(command("recovery fixture", "exit 7"), { timeout = 5000 })
	assert(recovered.code == 7 and not rt.exists(lock))
	assert(recovered.stderr:find("taking over stale lock", 1, true))

	local pipe = assert(uv.pipe())
	assert(uv.fs_close(pipe.read))
	local diagnostics = root .. "/pipe.stderr"
	local stderr = assert(uv.fs_open(diagnostics, "w", 384))
	local pipe_exit, pipe_signal
	local gate_process = assert(uv.spawn("/usr/bin/env", {
		args = {
			"ORC_GATE_LOCK=" .. lock,
			unpack(command("broken pipe", 'echo "$$" > writer.pid; echo output; exec /bin/sleep 15')),
		},
		cwd = root,
		stdio = { nil, pipe.write, stderr },
	}, function(code, signal)
		pipe_exit, pipe_signal = code, signal
	end))
	assert(uv.fs_close(pipe.write))
	assert(uv.fs_close(stderr))
	wait_for(function()
		return pipe_exit ~= nil
	end, "gate did not handle a closed stdout pipe")
	gate_process:close()
	assert(pipe_exit == 1 and pipe_signal == 0, "broken pipe bypassed gate cleanup")
	assert(assert(rt.read(diagnostics)):lower():find("broken pipe", 1, true))
	assert(not rt.exists(lock), "broken pipe leaked the gate lock")
	local writer = assert(tonumber((rt.read(root .. "/writer.pid"))))
	local writer_alive, _, writer_error = uv.kill(writer, 0)
	assert(not writer_alive and writer_error == "ESRCH", "broken pipe left a live child")
end

if Test then
	Test.test("gate holds its lock through a failed stop until child exit", failed_stop)
	return
end

local ok, err = xpcall(function()
	failed_stop()
	if arg[1] == "--real" then
		real_children()
	end
end, debug.traceback)
if not ok and #children > 0 then
	rt.write(root .. "/release", "")
	local deadline = rt.clock() + 2000
	for _, child in ipairs(children) do
		if child.running() then
			child.stop()
			while child.running() and rt.clock() < deadline do
				rt.sleep(10)
			end
		end
	end
end
rt.remove(root)
assert(ok, err)
print("ok gate holds its lock through a failed stop until child exit")
if arg[1] == "--real" then
	print("ok standalone gate serialization, signals, stale recovery and broken stdout")
end
