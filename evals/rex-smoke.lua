#!/usr/bin/env luajit
local uv = require("luv")
local script = assert(uv.fs_realpath(arg[0]))
local root = assert(script:match("^(.*)/evals/rex%-smoke%.lua$"))

-- Specs pass a runtime with fake Rex process effects to the loaded script.
---@type orc.Runtime
local rt = ...
if type(rt) ~= "table" then
	package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path
	rt = require("orc.runtime").new({ root = root })
end
local orc = require("orc.cli").run
local codec = require("orc.codec")
local util = require("orc.util")

local function wait(timeout, ready, interval)
	local deadline = rt.clock() + timeout
	while not ready() do
		if rt.clock() >= deadline then
			return false
		end
		rt.sleep(interval or 5)
	end
	return true
end

local function describe(value)
	local ok, json = pcall(rt.encode, value)
	return ok and json or tostring(value)
end

local function quote(value)
	return "'" .. value:gsub("'", "'\\''") .. "'"
end

local function native_library_env()
	local ffi = require("ffi")
	if ffi.os ~= "OSX" then
		return ""
	end
	ffi.cdef("int dladdr(const void *address, void *info);")
	local info =
		ffi.new("struct { const char *path; void *base; const char *symbol; void *symbol_address; }[1]")
	local crypto = ffi.load("crypto")
	assert(ffi.C.dladdr(crypto.SHA256, info) ~= 0, "libcrypto path is unavailable")
	local directory = assert(util.fs.dirname(ffi.string(info[0].path)))
	return "export DYLD_LIBRARY_PATH=" .. quote(directory) .. "\n"
end

local function release_file(repo)
	return rt.path(util.fs.dirname(repo), "release")
end

local function fake_hook(event, fields)
	fields.hook_event_name = event
	local result = orc(rt, { "hook", "worker-event" }, rt.encode(fields))
	assert(result.code == 0, result.err)
end

local function finish_turn(run_id)
	fake_hook("Stop", {
		last_assistant_message = "Run: "
			.. run_id
			.. "\nStatus: done\n\n## Validation\nFake Codex acknowledged this run.\n",
	})
end

local function fake_tui(record, prompt)
	local tty = assert(uv.new_tty(0, true))
	assert(tty:set_mode(1))
	local pending, ended, read_error = "", false, nil
	assert(tty:read_start(function(err, chunk)
		if chunk then
			pending = pending .. chunk
		else
			ended, read_error = true, err
		end
	end))
	local function status(state)
		io.write("\27]7501;state=" .. state .. ":app=codex\27\\")
		io.stdout:flush()
	end
	local function begin_turn(text)
		local run = assert(text:match("^%[orc%-run:([%w%-]+)%]"), "fake TUI received no run marker")
		status("working")
		fake_hook("UserPromptSubmit", { prompt = text })
		return run
	end
	local function receive(key, release)
		local text
		assert(
			wait(25000, function()
				local at = pending:find("[\t\r]")
				if not text and at then
					assert(pending:sub(at, at) == key, "fake TUI received the wrong submit key")
					-- The smoke sends single-line prompts. Buffer through split paste markers.
					text = pending:sub(1, at - 1):gsub("\27%[20[01]~", "")
					pending = pending:sub(at + 1)
				end
				return ended or (text and (not release or rt.exists(release)))
			end, 10),
			"fake TUI did not receive or release its follow-up"
		)
		return not ended and text or nil
	end
	local ok, err = pcall(function()
		io.write("\27[?2004h")
		local first = begin_turn(prompt)
		local queued = receive("\t", release_file(record.root))
		if queued then
			finish_turn(first)
			finish_turn(begin_turn(queued))
			status("idle")
			local immediate = receive("\r")
			if immediate then
				finish_turn(begin_turn(immediate))
				status("idle")
				-- Keep the terminal process alive for pane close to verify ownership.
				wait(25000, function()
					return ended
				end, 25)
			end
		end
	end)
	tty:read_stop()
	tty:set_mode(0)
	tty:close()
	assert(ok, err)
	assert(not read_error, read_error)
end

if arg[1] == "--fake-codex" or arg[1] == "--fake-codex-tui" then
	if arg[2] == "mcp" and arg[3] == "list" and arg[4] == "--json" then
		io.write("[]\n")
		return
	end
	local tui = arg[1] == "--fake-codex-tui"
	assert(arg[2] == "--no-daemon" and (tui or (arg[3] == "exec" and arg[4] == "--json")))
	local worker = assert(rt.env.ORC_WORKER_FILE)
	local record = rt.decode((assert(rt.read(worker))))
	local prompt = arg[#arg]
	assert(prompt:match("^%[orc%-run:([%w%-]+)%]") == record.runId)
	if tui then
		return fake_tui(record, prompt)
	end
	fake_hook("UserPromptSubmit", { prompt = prompt })
	io.write(rt.encode({ type = "thread.started", thread_id = "rex-smoke" }) .. "\n")
	io.stdout:flush()
	assert(
		wait(25000, function()
			return rt.exists(release_file(record.root))
		end, 25),
		"smoke never released the fake worker"
	)
	finish_turn(record.runId)
	io.write(
		rt.encode({ type = "turn.completed", usage = { input_tokens = 0, output_tokens = 0 } }) .. "\n"
	)
	return
end

local offline, transport, index = false, nil, 1
local usage = "usage: rex-smoke.lua [--self-check] [--transport exec|tui]"
while index <= #arg do
	if arg[index] == "--self-check" and not offline then
		offline = true
	else
		assert(arg[index] == "--transport" and not transport, usage)
		index = index + 1
		transport = arg[index]
		assert(transport == "exec" or transport == "tui", usage)
	end
	index = index + 1
end
transport = transport or "exec"
local rex_module = require("orc.rex")
local rex = rex_module.new(rt)
local session
local exec, stream, sleep = rt.exec, rt.stream, rt.sleep
local scheduled = {}
local function defer(callback, delay)
	scheduled[#scheduled + 1] = { callback = callback, at = rt.clock() + delay }
	table.sort(scheduled, function(a, b)
		return a.at < b.at
	end)
end
local function interrupt_stream(argv, opts, on_data, delay)
	---@type {exit?:{code:integer,signal:integer},interrupted?:boolean}
	local first = {}
	local handle = stream(
		argv,
		util.tbl_extend("force", opts, {
			on_exit = function(result)
				first.exit = { code = result.code, signal = result.signal }
				opts.on_exit(result)
			end,
		}),
		on_data
	)
	defer(function()
		if not first.exit then
			first.interrupted = true
			handle.stop()
		end
	end, delay)
	return handle, first
end

local function rex_command(argv)
	return util.list_extend({ rex.binary, "--autostart=false" }, util.list_slice(argv, 2))
end
if not offline then
	assert(rt.env.REX_BLOCK and rt.env.REX_BLOCK ~= "", "run from a local Rex terminal")
	rt.exec = function(argv, opts)
		return exec(argv[1] == rex.binary and rex_command(argv) or argv, opts)
	end
	session = rex_module.session(rt, rex.identity())
end

local temp = assert(uv.fs_mkdtemp(rt.path(assert(uv.os_tmpdir()), "orc-rex-smoke-XXXXXX")))
local parent = assert(uv.fs_realpath(temp))
local repo, checkout = rt.path(parent, "repo"), rt.path(parent, "worktree")
local task = "smoke-" .. util.fs.basename(parent)
local worker = rt.path(repo, ".orc", "workers", codec.sha256(checkout .. "\0" .. task) .. ".json")
local brief = rt.path(parent, "brief.md")

local function run(argv)
	local result = rt.exec(argv, { timeout = 10000 })
	assert(
		result.code == 0 and result.signal == 0,
		table.concat(argv, " ") .. " signal " .. result.signal .. "\n" .. result.stderr .. result.stdout
	)
	return result.stdout
end

local function pane(command, ...)
	local args = { "pane", command }
	if command == "start" then
		args[#args + 1] = "rex-smoke"
	end
	util.list_extend(args, { task, "--path", checkout, ... })
	local result = orc(rt, args)
	assert(result.code == 0, (result.err or "") .. (result.out or ""))
	return rt.decode(result.out)
end

local function fixture()
	for name in pairs(rt.env) do
		if name:match("^GIT_") then
			rt.env[name] = nil
		end
	end
	rt.env.GIT_CONFIG_GLOBAL, rt.env.GIT_CONFIG_NOSYSTEM = "/dev/null", "1"
	rt.env.ORC_INKDROP_MCP_MODE = "inherit"
	rt.mkdir(repo)
	run({ "git", "init", "-q", "--template=", repo })
	run({
		"git",
		"-C",
		repo,
		"-c",
		"user.name=Orc Smoke",
		"-c",
		"user.email=smoke@example.test",
		"-c",
		"commit.gpgsign=false",
		"commit",
		"-qm",
		"Private smoke fixture",
		"--allow-empty",
	})
	run({ "git", "-C", repo, "worktree", "add", "-q", "--detach", checkout })
	rt.write(
		brief,
		"Fake Codex will acknowledge the prompt and write a report through the Stop hook.\n"
	)
	local bin = rt.path(parent, "bin")
	local codex = rt.path(bin, "codex")
	local luajit = assert(uv.exepath())
	local executable, mode = luajit, "--fake-codex"
	local launcher = "#!/bin/sh\n"
		.. "export LUA_PATH="
		.. quote(package.path)
		.. "\n"
		.. "export LUA_CPATH="
		.. quote(package.cpath)
		.. "\n"
	if transport == "tui" then
		local native = rt.path(parent, "libexec", "codex")
		rt.mkdir(util.fs.dirname(native))
		-- Rex identifies the executable behind exec, so the fixture needs its own executable name.
		assert(uv.fs_copyfile(luajit, native))
		assert(uv.fs_chmod(native, 448))
		launcher = launcher .. native_library_env()
		executable, mode = native, "--fake-codex-tui"
	end
	rt.write(
		codex,
		launcher .. "exec " .. quote(executable) .. " " .. quote(script) .. " " .. mode .. ' "$@"\n'
	)
	assert(uv.fs_chmod(codex, 448))
	assert(uv.fs_symlink(luajit, rt.path(bin, "luajit")))
	assert(uv.fs_symlink(assert(util.exepath("git", rt.cwd, rt.env.PATH)), rt.path(bin, "git")))
	if not offline then
		assert(uv.fs_symlink(rex.binary, rt.path(bin, "rex")))
	end
	-- libuv can resolve executables using the caller's PATH on macOS.
	assert(uv.os_setenv("PATH", bin))
	rt.env.PATH = bin
	rex = rex_module.new(rt)
	assert(util.trim(run({ "codex", "mcp", "list", "--json" })) == "[]", "fake Codex lost on PATH")
end

local function record()
	return rt.decode((assert(rt.read(worker))))
end

local function check_server(client, owned)
	local identity = client.identity()
	assert(
		identity.host_id == owned.hostId and identity.instance_id == owned.instanceId,
		"Rex server identity changed"
	)
end

local function confirm_absent(client, owned, session_id)
	assert(type(owned.blockId) == "string" and owned.blockId ~= "", "no confirmed owned block")
	check_server(client, owned)
	local listed = client.call("session.list_blocks", {}, session_id)
	assert(codec.islist(listed.blocks), "Rex returned no block list")
	for _, block in ipairs(listed.blocks) do
		assert(type(block) == "table" and type(block.block_id) == "string", "invalid Rex block list")
		assert(block.block_id ~= owned.blockId, "the owned pane is still listed after close")
	end
end

local function observe_replacement(replacement, release)
	local pending = ""
	return function(chunk)
		if replacement.observed or replacement.exit or replacement.finished then
			return
		end
		pending = pending .. chunk
		if #pending > 1048576 then
			pending = ""
			return
		end
		local lines = util.split(pending, "\n", { plain = true })
		pending = table.remove(lines)
		for _, line in ipairs(lines) do
			local ok, event = pcall(rt.decode, line)
			if ok and type(event) == "table" and next(event) and not codec.islist(event) then
				release()
				replacement.observed = true
				return
			end
		end
	end
end

local function self_check_tui(env)
	local output = ""
	local ffi = require("ffi")
	ffi.cdef("int openpty(int *master, int *slave, char *name, void *termios, void *winsize);")
	local has_openpty = pcall(function()
		return ffi.C.openpty
	end)
	local library = has_openpty and ffi.C or ffi.load("libutil.so.1")
	local fds = ffi.new("int[2]")
	assert(library.openpty(fds, fds + 1, nil, nil, nil) == 0, "could not allocate a local PTY")
	local master, slave = assert(tonumber(fds[0])), assert(tonumber(fds[1]))
	local environment = {}
	for name, value in pairs(util.tbl_extend("force", env, { ORC = "1", ORC_ROLE = "implementer" })) do
		environment[#environment + 1] = name .. "=" .. value
	end
	local exited
	local job, spawn_error = uv.spawn(rt.path(parent, "bin", "codex"), {
		args = { "--no-daemon", "[orc-run:self-check] Start" },
		cwd = checkout,
		env = environment,
		stdio = { slave, slave, slave },
	}, function(code, signal)
		exited = { code = code, signal = signal }
	end)
	assert(uv.fs_close(slave))
	if not job then
		assert(uv.fs_close(master))
		error(spawn_error)
	end
	---@type uv.uv_poll_t?
	local poll
	local read_error
	local function read(err)
		if err then
			read_error = err
			return
		end
		local chunk, failure = uv.fs_read(master, 4096, -1)
		if chunk and #chunk > 0 then
			output = output .. chunk
		else
			read_error = failure or "PTY closed"
		end
	end
	local function send(data)
		assert(uv.fs_write(master, data, -1) == #data, "could not submit fake TUI input")
	end
	local function await_turn(run_id, state)
		local osc = "\27]7501;state=" .. state .. ":app=codex\27\\"
		assert(
			wait(5000, function()
				assert(not exited, "fake TUI exited: " .. describe(exited) .. " " .. output)
				assert(not read_error, read_error)
				local latest = record()
				return util.deep_equal(
					{ latest.runId, latest.acknowledged, latest.hookState, output:find(osc, 1, true) ~= nil },
					{ run_id, true, state, true }
				)
			end, 10),
			"fake TUI did not acknowledge " .. run_id .. " in state " .. state .. ": " .. output
		)
		output = ""
	end
	local function next_prompt(run_id)
		local latest = record()
		latest.previousRunId, latest.previousReport = latest.runId, latest.report
		latest.runId, latest.report = run_id, rt.path(checkout, ".orc", "reports", run_id .. ".md")
		latest.acknowledged, latest.hookState, latest.reportStatus = false, "pending", nil
		rt.write(worker, rt.encode(latest))
		return "[orc-run:" .. run_id .. "] Follow-up"
	end
	local ok, err = pcall(function()
		poll = assert(uv.new_poll(master))
		assert(poll:start("r", read))
		await_turn("self-check", "working")
		local prompt = next_prompt("self-check-queued")
		send("\27[20")
		send("0~" .. prompt .. "\27[201~\t")
		rt.write(release_file(repo), "offline\n")
		await_turn("self-check-queued", "idle")
		local latest = record()
		assert(latest.reportStatus == "done", "fake TUI queued report was not done")
		local previous = assert(rt.read(latest.previousReport))
		assert(previous:find("Run: self-check\n", 1, true), "fake TUI lost the first turn's report")
		send(next_prompt("self-check-enter") .. "\r")
		await_turn("self-check-enter", "idle")
		assert(record().reportStatus == "done")
	end)
	if poll then
		poll:close()
	end
	if not exited then
		job:kill("sigterm")
	end
	local closed, close_error = uv.fs_close(master)
	if not wait(2000, function()
		return exited
	end) then
		job:kill("sigkill")
		assert(
			wait(2000, function()
				return exited
			end),
			"fake TUI was not reaped"
		)
	end
	job:close()
	assert(closed, close_error)
	assert(ok, err)
end

local function self_check()
	local report = rt.path(checkout, ".orc", "reports", "self-check.md")
	rt.write(
		worker,
		rt.encode({
			runId = "self-check",
			path = checkout,
			root = repo,
			feature = "rex-smoke",
			task = task,
			sessionId = "fixture-session",
			blockId = "fixture-block",
			kind = "codex",
			transport = transport,
			state = "unconfirmed",
			report = report,
			hostId = "fixture-host",
			instanceId = "fixture-instance",
			brief = brief,
		})
	)
	local opts = {
		root = root,
		cwd = checkout,
		env = util.tbl_extend("force", rt.env, {
			ORC_WORKER_FILE = worker,
			REX_SESSION = "fixture-session",
			REX_BLOCK = "fixture-block",
		}),
	}
	if transport == "tui" then
		return self_check_tui(opts.env)
	end
	rt.write(release_file(repo), "offline\n")
	local launch_rt = require("orc.runtime").new(opts)
	local result = orc(launch_rt, { "worker-run", worker })
	assert(result.code == 0, result.err)
	local ended = record()
	assert(ended.acknowledged and ended.reportStatus == "done" and ended.execFinished)
	assert(ended.threadId == "rex-smoke" and ended.usage.input_tokens == 0)
	assert(rt.read(report):find("Run: self-check", 1, true))
	local exited = false
	local output = ""
	local handle, first = interrupt_stream(
		{ "/bin/sh", "-c", "trap 'exit 0' TERM; printf 'ready\\n'; while :; do /bin/sleep 0.02; done" },
		{
			on_exit = function()
				exited = true
			end,
		},
		function(chunk)
			output = output .. chunk
		end,
		200
	)
	local ended_cleanly = wait(2000, function()
		return exited
	end)
	handle.stop()
	assert(
		ended_cleanly and first.interrupted and first.exit.code == 0,
		"event stream interruption failed " .. describe(first)
	)
	assert(output == "ready\n", "interrupt test did not receive subprocess output")

	local released = 0
	local function release()
		released = released + 1
	end
	local replacement = {}
	local receive = observe_replacement(replacement, release)
	receive('{"type":"oversized","padding":"' .. ("x"):rep(1048577) .. '"}\n')
	assert(released == 0, "oversized event released the worker")
	receive('bad json\n{}\n{"type":"session_view')
	assert(released == 0)
	receive('_changed"}\n{"type":"extra"}\n')
	assert(replacement.observed and released == 1)
	observe_replacement({ exit = { code = 1 } }, release)('{"type":"late"}\n')
	assert(released == 1, "an exited replacement released the worker")

	local blocks = { { block_id = "other-pane" } }
	local client = {
		identity = function()
			return { host_id = ended.hostId, instance_id = ended.instanceId }
		end,
		call = function(method, _, session)
			assert(method == "session.list_blocks" and session == ended.sessionId)
			return { blocks = blocks }
		end,
	}
	confirm_absent(client, ended, ended.sessionId)
	blocks[2] = { block_id = ended.blockId }
	assert(
		not pcall(confirm_absent, client, ended, ended.sessionId),
		"a listed owned block passed cleanup"
	)
	blocks = nil
	assert(
		not pcall(confirm_absent, client, ended, ended.sessionId),
		"a missing block list passed cleanup"
	)
end

local function start_owned()
	local started = pane("start", "--brief", brief, "--transport", transport)
	assert(type(started.pane) == "string" and started.pane ~= rt.env.REX_BLOCK, "no owned pane")
	local owned = record()
	assert(
		started.runId == owned.runId and started.pane == owned.blockId and owned.sessionId == session,
		"smoke pane ownership changed"
	)
	return started, owned
end

local function live_exec()
	local started, owned = start_owned()
	local watches, first = 0, nil
	local replacement = { probes = 0, failedProbes = 0 }
	rt.stream = function(argv, opts, on_data)
		if argv[1] ~= rex.binary or argv[2] ~= "events" then
			return stream(argv, opts, on_data)
		end
		watches = watches + 1
		if watches == 1 then
			local handle
			handle, first = interrupt_stream(rex_command(argv), opts, on_data, 700)
			return handle
		end
		if watches ~= 2 or not (first and first.interrupted and first.exit) then
			return stream(rex_command(argv), opts, on_data)
		end
		local receive = observe_replacement(replacement, function()
			rt.write(release_file(repo), "watch reconnected\n")
		end)
		local handle = stream(
			rex_command(argv),
			util.tbl_extend("force", opts, {
				on_exit = function(result)
					replacement.exit = { code = result.code, signal = result.signal }
					opts.on_exit(result)
				end,
			}),
			function(chunk)
				on_data(chunk)
				receive(chunk)
			end
		)
		-- Retry the probe briefly in case the client is still subscribing.
		for _, delay in ipairs({ 250, 750, 1500 }) do
			defer(function()
				if replacement.observed or replacement.exit or replacement.finished then
					return
				end
				replacement.probes = replacement.probes + 1
				local ok = pcall(function()
					check_server(rex, owned)
					rex.call("session.set_block_label", {
						block_id = owned.blockId,
						label = "orc:" .. task .. " reconnect " .. replacement.probes,
					}, session)
				end)
				if not ok then
					replacement.failedProbes = replacement.failedProbes + 1
				end
			end, delay)
		end
		return handle
	end
	local ok, waited = pcall(pane, "wait", "--until", "report", "--timeout", "20000")
	replacement.finished = true
	assert(ok, waited)
	assert(
		replacement.observed,
		("replacement watch received no event (watches=%d, first=%s, replacement=%s, wait=%s)"):format(
			watches,
			describe(first),
			describe(replacement),
			tostring(waited.state)
		)
	)
	assert(
		waited.runId == started.runId and waited.evidence and waited.status == "done",
		describe(waited)
	)
	assert(record().acknowledged and waited.report == record().report)
	assert(
		wait(2000, function()
			return record().execFinished
		end, 25),
		"fake worker did not exit"
	)
	assert(record().exitCode == 0 and record().threadId == "rex-smoke")
end

local function live_tui()
	rt.stream = function(argv, opts, on_data)
		return stream(rex_command(argv), opts, on_data)
	end
	local started, first = start_owned()
	local function await_state(run_id, state)
		local deadline = rt.clock() + 10000
		repeat
			local snapshot = pane("start", "--brief", brief, "--transport", transport)
			local latest = record()
			assert(snapshot.runId == run_id, "TUI run changed before reaching " .. state)
			if
				snapshot.status == "started"
				and latest.nativeState == state
				and latest.hookState == state
			then
				return
			end
			rt.sleep(100)
		until rt.clock() >= deadline
		error("TUI run was not acknowledged in state " .. state)
	end
	local function assert_report(waited, run_id)
		local latest = record()
		assert(
			waited.runId == run_id
				and waited.evidence
				and waited.status == "done"
				and latest.runId == run_id
				and latest.acknowledged
				and waited.report == latest.report,
			"TUI wait did not return the acknowledged run's done report: " .. describe(waited)
		)
	end
	await_state(started.runId, "working")
	local queued
	local sleep = rt.sleep
	-- The waiter must hold the first run before the Tab prompt replaces it.
	rt.sleep = function(ms)
		rt.sleep = sleep
		queued = pane("prompt", "--queue", "--text", "Complete the queued follow-up.")
		assert(
			util.deep_equal({ queued.status, queued.sent, queued.queued }, { "queued", true, true }),
			describe(queued)
		)
		assert(queued.runId ~= started.runId, "TUI queue reused the startup run ID")
		rt.write(release_file(repo), "queued\n")
		sleep(ms)
	end
	local ok, waited = pcall(pane, "wait", "--until", "report", "--timeout", "20000")
	rt.sleep = sleep
	assert(ok, waited)
	assert(queued, "TUI wait ended before the queue prompt was sent")
	assert_report(waited, queued.runId)
	assert(
		util.deep_equal(waited.previousRuns, {
			{ runId = first.runId, report = first.report, status = "done" },
		}),
		"TUI wait did not list the replaced run's done report: " .. describe(waited)
	)

	await_state(queued.runId, "idle")
	local immediate = pane("prompt", "--text", "Complete the idle follow-up.")
	assert(
		util.deep_equal({ immediate.sent, immediate.queued }, { true, false }),
		describe(immediate)
	)
	assert(immediate.runId ~= queued.runId, "TUI Enter reused the queued run ID")
	assert_report(pane("wait", "--until", "report", "--timeout", "20000"), immediate.runId)
end

local caller_path = os.getenv("PATH")
rt.sleep = function(ms)
	sleep(ms)
	while scheduled[1] and scheduled[1].at <= rt.clock() do
		table.remove(scheduled, 1).callback()
	end
end
local ok, err = xpcall(function()
	fixture()
	if offline then
		self_check()
	elseif transport == "tui" then
		live_tui()
	else
		live_exec()
	end
end, debug.traceback)
local cleaned, cleanup_error = true, nil
if not offline and (ok or rt.exists(worker)) then
	cleaned, cleanup_error = pcall(function()
		local owned = record()
		assert(owned.sessionId == session, "refusing to close a pane in another Rex session")
		assert(owned.blockId ~= rt.env.REX_BLOCK, "refusing to close the caller's Rex pane")
		local closed, result = pcall(pane, "close", transport == "tui" and "--no-review" or nil)
		confirm_absent(rex, owned, session)
		assert(closed, result)
		assert(
			result.status == "closed" and result.pane == owned.blockId,
			"close did not confirm ownership"
		)
	end)
end
rt.sleep = sleep
if caller_path then
	assert(uv.os_setenv("PATH", caller_path))
else
	assert(uv.os_unsetenv("PATH"))
end
if not cleaned then
	error(
		(ok and "" or err .. "\n")
			.. "Could not confirm cleanup. Retained "
			.. parent
			.. "\n"
			.. tostring(cleanup_error),
		0
	)
end
rt.remove(parent)
assert(ok, err)
print(
	offline and "Rex smoke self-check passed"
		or transport == "tui" and "Rex smoke passed (tui start, ack, queued follow-up, newest run, prompt, close)"
		or "Rex smoke passed (start, ack, reconnect, wait, close)"
)
