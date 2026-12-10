local hooks = require("orc.hooks")
local runtime = require("orc.runtime")
local uv = require("luv")

Test.test("context startup omits only guidance already injected by the Codex launcher", function()
	local function fake(root, cwd, rule)
		local rt = runtime.new({ root = root, cwd = cwd, env = { ORC = "1" } })
		rt.read = function(path)
			return path == root .. "/rules/orchestrator.md" and rule or nil
		end
		rt.exec = function()
			return { code = 1, stdout = "", stderr = "", signal = 0 }
		end
		return rt
	end
	local checkout = fake("/checkout", "/repo", "Always run targeted checks.")
	local _, fingerprint = hooks.context(checkout)
	local installed = fake("/installed", "/repo", "Always run targeted checks.")
	local launch_pid = 23456
	local advertised = launch_pid .. ":" .. fingerprint
	installed.env.ORC_CODEX_CONTEXT_FINGERPRINT = advertised
	local function start(rt, source, parent_pid)
		local out
		Test.replace(uv, "os_getppid", function()
			return parent_pid or launch_pid
		end, function()
			out = hooks.run(rt, "session-start", rt.encode({ source = source })).out
		end)
		return out
	end
	assert(start(installed, "startup", 12345):find("/installed/bin/orc", 1, true))
	assert(start(installed, "startup", 0):find("/installed/bin/orc", 1, true))
	Test.eq(start(installed, "startup"), "")
	for _, source in ipairs({ "resume", "clear", "compact", "fork", "unknown" }) do
		assert(start(installed, source):find("/installed/bin/orc", 1, true))
	end
	assert(start(installed, nil):find("/installed/bin/orc", 1, true))
	installed.env.ORC_LEVEL = "high"
	assert(start(installed, "startup"):find("Level high", 1, true))
	for _, other in ipairs({
		fake("/installed", "/other-repo", "Always run targeted checks."),
		fake("/installed", "/repo", "Different guidance."),
	}) do
		other.env.ORC_CODEX_CONTEXT_FINGERPRINT = advertised
		assert(start(other, "startup"):find("/installed/bin/orc", 1, true))
	end
	assert(start(checkout, "startup"):find("/checkout/bin/orc", 1, true))
end)

Test.test(
	"context native agent guard reserves validation operations for the orchestrator",
	function()
		local rt = runtime.new({ env = { ORC = "1" } })
		rt.exec = function()
			return { code = 1, stdout = "", stderr = "", signal = 0 }
		end
		local function guard(role, command)
			return hooks.run(
				rt,
				"guard",
				rt.encode({ agent_type = role, tool_name = "exec_command", tool_input = { cmd = command } })
			).out
		end
		for _, command in ipairs({
			"/checkout/bin/orc pane validate worker --path /task --check true",
			"orc pane close worker --validated --path /task",
			"orc pane close worker --path /task --validated=true",
		}) do
			for _, role in ipairs({ "orc:implementer", "orc:reviewer", "orc:scoper", "orc:comment-sicko" }) do
				assert(guard(role, command):find('"deny"', 1, true))
			end
			Test.eq(guard("main", command), "")
		end
		Test.eq(guard("orc:reviewer", "orc pane close worker --path /task"), "")
		Test.eq(guard("orc:reviewer", "orc pane close worker --path /task --validated=false"), "")
		Test.eq(guard("orc:reviewer", "orc pane close worker --path /task -- --validated"), "")
	end
)

local function fixture()
	local rt = runtime.new()
	rt.env = { ORC = "1" }
	local state = { transcript = "" }
	rt.read = function()
		error("context must not read the whole transcript")
	end
	rt.tail = function(path, bytes)
		Test.eq(path, "/transcript")
		Test.eq(bytes, 512 * 1024)
		return state.transcript
	end
	local function run(payload)
		return hooks.run(rt, "context", rt.encode(payload or { transcript_path = "/transcript" }))
	end
	local function usage(input, read, creation, sidechain)
		return rt.encode({
			isSidechain = sidechain,
			message = {
				usage = {
					input_tokens = input,
					cache_read_input_tokens = read,
					cache_creation_input_tokens = creation,
				},
			},
		})
	end
	return rt, state, run, usage
end

Test.test("context warning is off unless ORC_CONTEXT_WARN sets a threshold", function()
	local rt, state, run, usage = fixture()
	state.transcript = usage(900000)
	Test.eq(run(), { code = 0, out = "" })
	rt.env.ORC_CONTEXT_WARN = "900000"
	assert(rt.decode(run().out).systemMessage:find("~900k tokens (warn at 900k)", 1, true))
end)

Test.test("context warning uses latest main-thread usage including both caches", function()
	local rt, state, run, usage = fixture()
	rt.env.ORC_CONTEXT_WARN = "200000"
	state.transcript = usage(199999)
	Test.eq(run(), { code = 0, out = "" })
	state.transcript = usage(200000)
	local warning = rt.decode(run().out)
	assert(warning.systemMessage:find("~200k tokens (warn at 200k)", 1, true))
	Test.eq(warning.hookSpecificOutput.hookEventName, "UserPromptSubmit")
	local context = warning.hookSpecificOutput.additionalContext
	assert(context:find(".scratch/<feature>/log.md", 1, true))
	assert(context:find("current T accepted, its pane closed", 1, true))
	assert(context:find("/clear", 1, true))
	assert(context:find("/compact <focus>", 1, true))
	Test.eq(select(2, context:gsub("\n", "")), 2)
	state.transcript = usage(10000, 500000, 4000) .. "\n" .. usage(1, 0, 0, true)
	assert(rt.decode(run().out).systemMessage:find("~514k", 1, true))
	state.transcript = state.transcript .. "\n{}\ninvalid"
	assert(run().out ~= "")
	state.transcript = state.transcript .. "\n{}\ninvalid\n" .. usage(5)
	Test.eq(run().out, "")
	for _, role in ipairs({ "implementer", "scoper", "reviewer", "comment-sicko" }) do
		rt.env.ORC_ROLE, state.transcript = role, usage(300000)
		Test.eq(run().out, "")
	end
	rt.env.ORC_ROLE = ""
	warning = rt.decode(run().out)
	assert(warning.systemMessage:find("~300k tokens (warn at 200k)", 1, true))
	Test.eq(warning.hookSpecificOutput.hookEventName, "UserPromptSubmit")
	assert(warning.hookSpecificOutput.additionalContext:find("/clear", 1, true))
	rt.env.ORC_ROLE = nil
	rt.env.ORC = "0"
	Test.eq(run().out, "")
end)

Test.test("context warning thresholds and unusable transcripts fail quietly", function()
	local rt, state, run, usage = fixture()
	state.transcript = usage(300000)
	rt.env.ORC_CONTEXT_WARN = "0"
	Test.eq(run().out, "")
	rt.env.ORC_CONTEXT_WARN, state.transcript = "42", usage(42)
	assert(run().out ~= "")
	state.transcript = usage(41)
	Test.eq(run().out, "")
	for _, value in ipairs({ "bad", "-1", "inf", "nan", "0.0", "" }) do
		rt.env.ORC_CONTEXT_WARN, state.transcript = value, usage(300000)
		assert(run().out == "", value)
	end
	rt.env.ORC_CONTEXT_WARN = "200000"
	for _, payload in ipairs({ {}, { transcript_path = "" }, { transcript_path = false } }) do
		Test.eq(run(payload).out, "")
	end
	for _, data in ipairs({
		"garbage\nnull\n42\n{}",
		usage(300000) .. '\n{"message":{"usage":false}}',
		'{"message":{"usage":{"input_tokens":"300000"}}}',
		usage(-1),
		usage(300000, "bad"),
		usage(300000, 0, -1),
		'{"message":{"usage":{}}}',
	}) do
		state.transcript = data
		Test.eq(run(), { code = 0, out = "" })
	end
	state.transcript = nil
	Test.eq(run().out, "")
end)

Test.test("context warning accepts verified Codex rollout last input usage", function()
	local rt, state, run = fixture()
	rt.env.ORC_CONTEXT_WARN = "200000"
	local function event(info, kind)
		return rt.encode({ type = "event_msg", payload = { type = kind or "token_count", info = info } })
	end
	state.transcript =
		event({ last_token_usage = { input_tokens = 250000, cached_input_tokens = 50000 } })
	assert(rt.decode(run().out).systemMessage:find("~250k", 1, true))
	state.transcript = state.transcript .. "\n" .. event({ last_token_usage = { input_tokens = 12 } })
	Test.eq(run().out, "")
	for _, data in ipairs({
		event({ total_token_usage = { input_tokens = 900000 } }),
		event(false),
		event({}, "other"),
		event({ last_token_usage = false }),
		event({ last_token_usage = { input_tokens = "900000" } }),
		'{"type":"event_msg","payload":false}',
	}) do
		state.transcript = data
		Test.eq(run().out, "")
	end
end)

Test.test("context warning reads only a bounded tail of large real files", function()
	local rt, dir = runtime.new(), Test.temp()
	rt.env = { ORC = "1", ORC_CONTEXT_WARN = "200000" }
	local path = rt.path(dir, "large.jsonl")
	local usage = rt.encode({ message = { usage = { input_tokens = 300000 } } })
	rt.write(path, usage .. "\n" .. string.rep("x", 1024 * 1024) .. "\n{}\n")
	Test.eq(hooks.run(rt, "context", rt.encode({ transcript_path = path })).out, "")
	rt.write(path, string.rep("x", 1024 * 1024) .. "\n" .. usage .. "\n")
	assert(#assert(rt.tail(path, 512 * 1024)) < 512 * 1024)
	assert(hooks.run(rt, "context", rt.encode({ transcript_path = path })).out ~= "")
	Test.eq(hooks.run(rt, "context", rt.encode({ transcript_path = dir .. "/missing" })).out, "")
	Test.eq(hooks.run(rt, "context", rt.encode({ transcript_path = dir })).out, "")
end)

Test.test("context hook registration preserves worker event hook", function()
	local rt = runtime.new()
	local entries =
		rt.decode((assert(rt.read(rt.path(rt.root, "hooks/hooks.json"))))).hooks.UserPromptSubmit
	local commands = entries[1].hooks
	Test.eq(#commands, 2)
	Test.eq(commands[1].command, '"${CLAUDE_PLUGIN_ROOT}/bin/orc" hook worker-event')
	Test.eq(commands[2], {
		type = "command",
		command = '"${CLAUDE_PLUGIN_ROOT}/bin/orc" hook context',
		timeout = 5,
	})
end)
