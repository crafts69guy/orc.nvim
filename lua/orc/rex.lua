local codec = require("orc.codec")
local util = require("orc.util")
local uv = require("luv")
local M = {}

local function is_gui(binary)
	local path = uv.fs_realpath(binary) or binary
	local bundle = path:lower():match("/([^/]+)%.app/contents/macos/rex$")
	return bundle ~= nil and bundle ~= "rex server"
end

---Prefer the current Rex server's CLI, then PATH and the bundled server CLI.
---@param rt orc.Runtime
---@return string? executable Nil when PATH points to the GUI and no CLI was found.
function M.resolve(rt)
	local dir = rt.env.REX_BIN_DIR
	if dir and dir ~= "" then
		local installed = rt.path(dir, "rex")
		if rt.exists(installed) and not is_gui(installed) then
			return installed
		end
	end
	local binary = util.exepath("rex", rt.cwd, rt.env.PATH)
	if binary and not is_gui(binary) then
		return binary
	end
	for _, app in ipairs({ "Rex", "Rex Beta" }) do
		local bundled = "/Applications/"
			.. app
			.. ".app/Contents/Helpers/Rex Server.rex/Contents/MacOS/rex"
		if rt.exists(bundled) and not is_gui(bundled) then
			return bundled
		end
	end
	return not binary and "rex" or nil
end

---Session of the current Rex terminal: REX_SESSION when set, else the session
---`rex whoami` reports for REX_BLOCK (newer Rex no longer exports REX_SESSION).
---@param rt orc.Runtime
---@param identity? {session_id?:string} Already-read whoami reply, to avoid a second call.
---@return string session
function M.session(rt, identity)
	local env = rt.env.REX_SESSION
	if type(env) == "string" and env ~= "" then
		return env
	end
	identity = identity or M.new(rt).identity()
	assert(
		type(identity.session_id) == "string" and identity.session_id ~= "",
		"rex: cannot resolve the session from REX_BLOCK"
	)
	return identity.session_id
end

---@class orc.RexIdentity
---@field host_id string Server host identity.
---@field instance_id string Current server process identity.
---@field endpoint string Local Unix socket URI.
---@field session_id? string Session of the calling terminal.

---@class orc.RexClient
---@field binary string Resolved CLI executable.
---@field argv fun(args:string[]):string[] Build a CLI argument vector.
---@field identity fun():orc.RexIdentity Read and validate local server identity.
---@field call fun(method:string,arguments?:table,session?:string):table Call a typed server method.
---@field block fun(session:string,block:string,method:string,arguments?:table):table Call a terminal method.
---@field watch fun(session:string,on_event:fun(event:table),on_exit?:fun(result:orc.ProcessResult)):orc.ProcessHandle Stream handle retained until running() is false.

---Build a Rex CLI adapter using the current terminal's server executable when available.
---@param rt orc.Runtime
---@return orc.RexClient client Methods return decoded JSON or raise a bounded diagnostic.
function M.new(rt)
	local binary =
		assert(M.resolve(rt), "rex: PATH points to the macOS GUI; use the Rex CLI from REX_BIN_DIR")
	local client = { binary = binary }
	function client.argv(args)
		local command = { binary }
		util.list_extend(command, args)
		return command
	end
	local function command(args, input)
		local result = rt.exec(client.argv(args), { stdin = input, timeout = 10000 })
		assert(
			result.code == 0,
			"rex: " .. (result.stderr ~= "" and result.stderr or "command failed (" .. result.code .. ")")
		)
		local ok, value = pcall(rt.decode, result.stdout)
		assert(ok and type(value) == "table", "rex: invalid JSON response")
		return value
	end
	function client.identity()
		local identity = command({ "whoami", "--json" })
		assert(
			type(identity.endpoint) == "string" and identity.endpoint:match("^unix://"),
			"rex: remote server cannot share local worktrees"
		)
		assert(
			type(identity.host_id) == "string" and type(identity.instance_id) == "string",
			"rex: server identity is missing"
		)
		return identity
	end
	function client.call(method, arguments, session)
		local args = { "api", "call" }
		if session then
			util.list_extend(args, { "-s", session })
		end
		util.list_extend(args, { method, "-" })
		return command(
			args,
			rt.encode(arguments and next(arguments) and arguments or codec.empty_object())
		)
	end
	function client.block(session, block, method, arguments)
		return command(
			{ "block", "call", "-s", session, "-b", block, method, "-" },
			rt.encode(arguments and next(arguments) and arguments or codec.empty_object())
		)
	end
	---Stream NDJSON notifications. The caller resnapshots state after disconnects.
	function client.watch(session, on_event, on_exit)
		assert(rt.stream, "rex: runtime streaming is unavailable")
		local pending, stream = "", nil
		local stopping, finished = false, false
		local function stop()
			if not stopping then
				stopping, pending = true, ""
				if stream then
					stream.stop()
				end
			end
		end
		local function finish(result, oversized)
			if finished then
				return
			end
			finished, pending = true, ""
			if oversized then
				stop()
			end
			if on_exit then
				on_exit(result)
			end
		end
		stream = rt.stream(client.argv({ "events", "-s", session, "--json" }), {
			on_exit = finish,
		}, function(chunk)
			if stopping or finished then
				return
			end
			pending = pending .. chunk
			if #pending > 1048576 then
				finish({ code = 1, signal = 0, stdout = "", stderr = "rex: event exceeded one MiB" }, true)
				return
			end
			while pending:find("\n", 1, true) do
				local at = pending:find("\n", 1, true)
				local line = pending:sub(1, at - 1)
				pending = pending:sub(at + 1)
				if line ~= "" then
					local ok, event = pcall(rt.decode, line)
					if ok and type(event) == "table" then
						on_event(event)
					end
				end
			end
		end)
		if stopping then
			stream.stop()
		end
		return { stop = stop, running = stream.running }
	end
	return client
end

return M
