if not Test then
	package.path = "./lua/?.lua;" .. package.path
end
local codec = require("orc.codec")
local runtime = require("orc.runtime")
local util = require("orc.util")
local uv = require("luv")

local function copy(rt, from, to)
	if assert(uv.fs_stat(from)).type == "directory" then
		rt.mkdir(to)
		for _, name in ipairs(rt.list(from)) do
			copy(rt, rt.path(from, name), rt.path(to, name))
		end
	else
		rt.write(to, assert(rt.read(from)))
	end
end

local function run(rt, root, jit_path, rocks)
	local source = rt.root
	local fixture = rt.path(root, "project")
	local home = rt.path(root, "home")
	local tools = rt.path(root, "tools")
	rt.mkdir(tools)
	assert(uv.fs_symlink(jit_path, rt.path(tools, "luajit")))
	local git = assert(util.exepath("git", rt.cwd, rt.env.PATH), "Git is required")
	assert(uv.fs_symlink(git, rt.path(tools, "git")))
	for _, name in ipairs({ "wt", "claude", "codex" }) do
		local path = rt.path(tools, name)
		rt.write(
			path,
			'#!/bin/sh\n[ "$1" = "--version" ] && { echo ' .. name .. "-fixture; exit 0; }\nexit 1\n"
		)
		assert(uv.fs_chmod(path, 493))
	end
	local tree = rt.path(home, ".local", "share", "orc", "rocks")
	local share = rt.path(tree, "share", "lua", "5.1")
	rt.mkdir(share)
	local json = rocks and rt.path(rocks, "share", "lua", "5.1", "lunajson")
		or util.fs.dirname(assert(package.searchpath("lunajson.decoder", package.path)))
	assert(uv.fs_symlink(assert(uv.fs_realpath(json)), rt.path(share, "lunajson")))
	local native_path = rocks and rt.path(rocks, "lib", "lua", "5.1", "luv.so")
	if not native_path or not rt.exists(native_path) then
		native_path = assert(package.searchpath("luv", package.cpath))
	end
	native_path = assert(uv.fs_realpath(native_path))
	rt.mkdir(rt.path(tree, "lib", "lua", "5.1"))
	assert(uv.fs_symlink(native_path, rt.path(tree, "lib", "lua", "5.1", "luv.so")))
	rt.write(rt.path(share, "orc", "cli.lua"), 'error("dependency tree shadowed Orc")\n')
	rt.mkdir(rt.path(fixture, "orc"))
	rt.mkdir(rt.path(fixture, "lunajson"))
	for _, name in ipairs({ "init.lua", "luv.lua", "lunajson/decoder.lua", "orc/cli.lua" }) do
		rt.write(rt.path(fixture, name), 'error("project Lua executed: ' .. name .. '")\n')
	end
	rt.cwd = fixture
	rt.env = {
		HOME = home,
		PATH = tools .. ":/usr/bin:/bin",
		LUA_INIT = "@" .. rt.path(fixture, "init.lua"),
		LUA_PATH = rt.path(fixture, "?.lua") .. ";;",
		LUA_CPATH = rt.path(fixture, "?.so") .. ";;",
		ORC = "1",
		ORC_INKDROP = "0",
	}
	assert(rt.exec({ "sh", "-c", "! command -v nvim" }).code == 0)
	local bin = rt.path(source, "bin", "orc")
	local function checked(argv, opts)
		local result = rt.exec(argv, opts)
		assert(result.code == 0, table.concat(argv, " ") .. ": " .. result.stderr)
		return result.stdout
	end
	assert(checked({ bin, "--version" }):match("^%d+%.%d+%.%d+\n$"))
	assert(uv.fs_unlink(rt.path(fixture, "luv.lua")))
	rt.write(rt.path(fixture, "luv.so"), "invalid native module")

	local function bootstrap(home_override, lua_path, cpath)
		local code = (
			"package.path = %q\npackage.cpath = %q\n"
			.. "arg = { [0] = %q, '--version' }\ndofile(arg[0])"
		):format(lua_path, cpath, bin)
		return rt.exec({ jit_path, "-E", "-e", code }, { env = { HOME = home_override } })
	end
	local native_probe = bootstrap(false, share .. "/?.lua", "./?.so;" .. native_path)
	assert(
		native_probe.code == 0 and native_probe.stdout:match("^%d+%.%d+%.%d+\n$"),
		"relative native path probe: " .. native_probe.stderr
	)
	assert(checked({ bin, "--version" }):match("^%d+%.%d+%.%d+\n$"))

	local missing_luv = bootstrap(false, share .. "/?.lua", "")
	assert(missing_luv.code == 1 and missing_luv.stderr:find("orc requires luv:", 1, true))
	assert(missing_luv.stderr:find("Install Lua 5.1 rocks", 1, true))
	local relative_tree = rt.path(fixture, "relative-home", ".local", "share", "orc", "rocks")
	rt.write(
		rt.path(relative_tree, "share", "lua", "5.1", "lunajson", "decoder.lua"),
		'error("relative HOME loaded")\n'
	)
	local missing_json = bootstrap("relative-home", "", native_path)
	assert(
		missing_json.code == 1 and missing_json.stderr:find("orc codec requires lunajson", 1, true)
	)
	assert(missing_json.stderr:find("Install Lua 5.1 rocks", 1, true))
	assert(not missing_json.stderr:find("relative HOME loaded", 1, true), missing_json.stderr)

	checked({ "git", "init", "-q" })
	local checkout = assert(uv.fs_realpath(fixture))
	local records = rt.path(checkout, ".orc", "workers")
	local record = rt.encode({
		root = checkout,
		path = checkout,
		task = "fixture",
		runId = "fixture-run",
		feature = "fixture",
		sessionId = "fixture-session",
		report = checkout .. "/report.md",
		hostId = "fixture-host",
		instanceId = "fixture-instance",
		kind = "codex",
		state = "closed",
	})
	rt.write(rt.path(records, codec.sha256(checkout .. "\0fixture") .. ".json"), record)
	rt.write(rt.path(records, ("0"):rep(64) .. ".json"), record)
	local status = rt.decode(checked({ bin, "status", "--json" }))
	assert(
		status.schemaVersion == 1 and #status.workers == 1 and status.workers[1].runId == "fixture-run"
	)
	assert(status.warnings[1]:find("worker record identity mismatch", 1, true))
	local doctor = rt.decode(checked({ bin, "doctor", "--json" }))
	assert(doctor.schemaVersion == 1)
	local checks = {}
	for _, entry in ipairs(doctor.checks) do
		checks[entry.name] = entry.status
	end
	assert(checks.luajit == "pass" and checks.git == "pass" and checks.wt == "pass")
	local broken_wt = rt.path(tools, "wt")
	rt.write(broken_wt, "#!/bin/sh\necho wt-missing >&2\nexit 127\n")
	assert(uv.fs_chmod(broken_wt, 493))
	local failed = rt.exec({ bin, "doctor", "--json" })
	assert(failed.code == 1 and failed.stdout:find("wt-missing", 1, true))
	assert(
		checked({ rt.path(source, "scripts", "gen-agents.lua"), "--check" }) == "agents are current\n"
	)

	for _, layout in ipairs({
		".claude/plugins/cache/orc-nvim/orc",
		".codex/plugins/cache/orc-nvim/orc",
	}) do
		local cache = rt.path(home, layout, "0.1.16")
		for _, directory in ipairs({ "bin", "hooks", "lua", "rules" }) do
			copy(rt, rt.path(source, directory), rt.path(cache, directory))
		end
		local cached_bin = rt.path(cache, "bin", "orc")
		assert(uv.fs_chmod(cached_bin, 493))
		local hooks = rt.decode(assert(rt.read(rt.path(cache, "hooks", "hooks.json"))))
		local command = hooks.hooks.SessionStart[1].hooks[1].command
		local output = checked({ "sh", "-c", command }, {
			env = { CLAUDE_PLUGIN_ROOT = cache },
			stdin = '{"source":"startup"}',
		})
		local context = rt.decode(output).hookSpecificOutput
		assert(context.hookEventName == "SessionStart")
		assert(context.additionalContext:find(cached_bin, 1, true))
		local linked = rt.path(fixture, "orc-link")
		assert(uv.fs_symlink(cached_bin, linked))
		assert(
			checked({ linked, "hook", "session-start" }, { stdin = '{"source":"startup"}' }) == output
		)
		assert(uv.fs_unlink(linked))
	end
end

if Test then
	Test.test("launcher standalone CLI, generator and cached hooks in an isolated project", function()
		local root = Test.temp()
		run(runtime.new({ cwd = root }), root, assert(uv.exepath()))
	end)
else
	local root = assert(util.fs.mkdtemp("orc-launcher-"))
	local rt = runtime.new({ cwd = root })
	local ok, err = xpcall(function()
		run(rt, root, assert(uv.fs_realpath(arg[1])), assert(uv.fs_realpath(arg[2])))
	end, debug.traceback)
	rt.remove(root)
	assert(ok, err)
	print("ok standalone CLI, generator and cached hooks in an isolated project")
end
