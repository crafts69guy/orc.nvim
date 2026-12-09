local uv = require("luv")
local M = {}
local execve_declared = false
local send_declared = false
local ENOENT = 2
local EINTR = 4
local TERMINATION_GRACE_MS = 250
local socket_flags = {
	OSX = { MSG_NOSIGNAL = 0x80000, EAGAIN = 35 },
	Linux = { MSG_NOSIGNAL = 0x4000, EAGAIN = 11 },
}

---@class orc.ProcessResult
---@field code integer Process status. A missing executable is reported as 127.
---@field signal integer Terminating signal, or zero.
---@field stdout string Captured standard output.
---@field stderr string Captured diagnostics.
---@field stop_error? string Escalation failed, so code and signal do not describe a child exit.

---@class orc.ProcessOptions
---@field cwd? string Override the current default working directory.
---@field env? table<string,string|number|false> Overrides; false removes a variable.
---@field stdin? string Input for a captured command.
---@field timeout? integer Timeout in milliseconds for captured commands.
---@field on_exit? fun(result:orc.ProcessResult) Stream completion or failed escalation.
---@field on_stderr? fun(chunk:string) Stream stderr separately from stdout.

---@class orc.ProcessHandle
---@field stop fun() Idempotently terminate only this owned child process.
---@field running fun():boolean True until the child exit watcher has run.

---@class orc.ProcessDefaults
---@field cwd string Working directory read at each launch.
---@field env table<string,string> Complete environment read at each launch.

---@class orc.ProcessDriver
---@field exec fun(argv:string[], opts?:orc.ProcessOptions):orc.ProcessResult
---@field async fun(argv:string[], opts:orc.ProcessOptions?, callback:fun(result:orc.ProcessResult)):orc.ProcessHandle
---@field stream fun(argv:string[], opts:orc.ProcessOptions?, on_data:fun(chunk:string)):orc.ProcessHandle
---@field sleep fun(ms:integer) Run the event loop and deliver pending process callbacks.
---@field interactive fun(argv:string[], opts?:orc.ProcessOptions):integer
---@field replace fun(argv:string[], opts?:orc.ProcessOptions):integer Replace this process. With FFI, chdir failure returns 1 and a missing executable returns 127. Without FFI, use interactive launch.

local function environment(base, overrides)
	local env = {}
	for key, value in pairs(base) do
		env[key] = value
	end
	for key, value in pairs(overrides or {}) do
		env[key] = value ~= false and tostring(value) or nil
	end
	return env
end

local function env_vector(env)
	local values = {}
	for key, value in pairs(env) do
		values[#values + 1] = key .. "=" .. value
	end
	return values
end

local function spawn_error(err)
	return tostring(err):find("ENOENT", 1, true) and 127 or 1
end

local function close(handle)
	if handle and not handle:is_closing() then
		handle:close()
	end
end

local function write_stdin(fd, poll, text, done)
	local ffi = require("ffi")
	local flags = assert(socket_flags[ffi.os], "MSG_NOSIGNAL is unavailable on " .. ffi.os)
	if not send_declared then
		ffi.cdef("ssize_t send(int fd, const void *buf, size_t len, int flags);")
		send_declared = true
	end
	local buffer = ffi.cast("const char *", text)
	local offset = 0
	assert(poll:start("w", function(err)
		if err then
			done()
			return
		end
		local sent = tonumber(ffi.C.send(fd, buffer + offset, #text - offset, flags.MSG_NOSIGNAL))
		if sent < 0 then
			local errno = ffi.errno()
			if errno == flags.EAGAIN or errno == EINTR then
				return
			end
		end
		offset = offset + sent
		if sent <= 0 or offset == #text then
			done()
		end
	end))
end

local function owned_c_string_vector(ffi, values)
	local bytes = table.concat(values, "\0") .. "\0"
	local pointer_slots = #values + 1
	local string_slots = math.ceil(#bytes / ffi.sizeof("const char *"))
	local vector = ffi.new("const char *[?]", pointer_slots + string_slots)
	local cursor = ffi.cast("char *", vector + pointer_slots)
	ffi.copy(cursor, bytes, #bytes)
	for index, value in ipairs(values) do
		vector[index - 1] = cursor
		cursor = cursor + #value + 1
	end
	return vector
end

---Create a standalone process driver that reads its defaults from the supplied table.
---@param defaults orc.ProcessDefaults
---@return orc.ProcessDriver
function M.new(defaults)
	local driver = {}
	local pending = {}
	local first, last = 1, 0
	local dispatching = false
	local function enqueue(callback, value)
		last = last + 1
		pending[last] = function()
			callback(value)
		end
	end

	local function dispatch()
		while first <= last do
			local callback = pending[first]
			pending[first] = nil
			first = first + 1
			callback()
		end
		first, last = 1, 0
	end

	local function spawn(argv, options, stdio, on_exit)
		assert(type(argv) == "table" and type(argv[1]) == "string", "command needs an executable")
		local args = {}
		for index = 2, #argv do
			args[index - 1] = argv[index]
		end
		return uv.spawn(argv[1], {
			args = args,
			cwd = options.cwd or defaults.cwd,
			env = env_vector(environment(defaults.env, options.env)),
			stdio = stdio,
		}, on_exit)
	end

	local function capture(argv, options, on_stdout, on_stderr, on_exit)
		local input_fd, input_poll, child_stdin
		local output, errors
		local child, timer
		local code, signal
		local timed_out, stopping, reported = false, false, false
		local stdout, stderr = {}, {}

		local function close_input()
			close(input_poll)
			if input_fd then
				uv.fs_close(input_fd)
				input_fd = nil
			end
		end

		local function complete(stop_error)
			local drained = output:is_closing() and errors:is_closing()
			if reported or not drained or (code == nil and not stop_error) then
				return
			end
			reported = true
			close(timer)
			local diagnostics = table.concat(stderr):gsub("\r\n", "\n")
			if stop_error then
				if diagnostics ~= "" and diagnostics:sub(-1) ~= "\n" then
					diagnostics = diagnostics .. "\n"
				end
				diagnostics = diagnostics .. stop_error .. "\n"
			end
			on_exit({
				code = stop_error and 1 or timed_out and (code == 0 or code == 1) and 124 or code,
				signal = stop_error and 0 or signal,
				stdout = (table.concat(stdout):gsub("\r\n", "\n")),
				stderr = diagnostics,
				stop_error = stop_error,
			})
		end

		local function exited(exit_code, exit_signal)
			code, signal = exit_code, exit_signal
			close(child)
			close_input()
			complete()
		end

		local function start_timer(ms, callback)
			timer = timer or assert(uv.new_timer())
			uv.update_time()
			timer:start(ms, 0, callback)
		end

		local function stop()
			if stopping or reported then
				return
			end
			stopping = true
			if code == nil then
				child:kill("sigterm")
			end
			start_timer(TERMINATION_GRACE_MS, function()
				if code == nil then
					local killed, err, kind = child:kill("sigkill")
					if not killed and kind ~= "ESRCH" then
						close_input()
						close(output)
						close(errors)
						complete("SIGKILL failed: " .. tostring(err or kind))
						return
					end
				end
				start_timer(TERMINATION_GRACE_MS, function()
					close(output)
					close(errors)
					complete()
				end)
			end)
		end

		local function read(pipe, chunks, callback)
			local function received(err, data)
				if data then
					if callback then
						enqueue(callback, data)
					else
						chunks[#chunks + 1] = data
					end
					return
				end
				if err then
					stderr[#stderr + 1] = err
					stop()
				end
				close(pipe)
				complete()
			end
			local reading, err = uv.read_start(pipe, received)
			if not reading then
				received(err, nil)
			end
		end

		local ok, spawned, err = pcall(function()
			assert(not options.timeout or options.timeout >= 0, "timeout needs nonnegative milliseconds")
			if options.stdin then
				local sockets = assert(uv.socketpair(nil, nil, { nonblock = true }))
				input_fd, child_stdin = sockets[1], sockets[2]
				input_poll = assert(uv.new_poll(input_fd))
				write_stdin(input_fd, input_poll, options.stdin, close_input)
			end
			output = assert(uv.new_pipe(false))
			errors = assert(uv.new_pipe(false))
			return spawn(argv, options, { child_stdin, output, errors }, exited)
		end)
		if child_stdin then
			uv.fs_close(child_stdin)
		end
		if not ok or not spawned then
			err = ok and err or spawned
			close_input()
			close(output)
			close(errors)
			on_exit({ code = spawn_error(err), signal = 0, stdout = "", stderr = tostring(err) })
			return {
				stop = function() end,
				running = function()
					return false
				end,
			}
		end
		child = spawned

		if options.timeout then
			start_timer(options.timeout, function()
				timed_out = true
				stop()
			end)
		end
		read(output, stdout, on_stdout)
		read(errors, stderr, on_stderr)
		return {
			stop = stop,
			running = function()
				return code == nil
			end,
		}
	end

	driver.exec = function(argv, options)
		local result
		capture(argv, options or {}, nil, nil, function(value)
			result = value
		end)
		while not result do
			uv.run("once")
		end
		return result
	end

	driver.async = function(argv, options, callback)
		assert(type(callback) == "function", "async needs a completion callback")
		options = options or {}
		return capture(argv, options, nil, options.on_stderr, function(result)
			enqueue(callback, result)
		end)
	end

	driver.stream = function(argv, options, on_data)
		assert(type(on_data) == "function", "stream needs a data callback")
		options = options or {}
		local on_exit = options.on_exit
		return capture(argv, options, on_data, options.on_stderr, function(result)
			if on_exit then
				enqueue(on_exit, result)
			end
		end)
	end

	driver.sleep = function(ms)
		assert(type(ms) == "number" and ms >= 0, "sleep needs nonnegative milliseconds")
		local elapsed = false
		local timer = assert(uv.new_timer())
		uv.update_time()
		timer:start(ms, 0, function()
			timer:close()
			elapsed = true
		end)
		repeat
			uv.run(ms == 0 and "nowait" or "once")
			if not dispatching then
				dispatching = true
				local ok, err = pcall(dispatch)
				dispatching = false
				if not ok then
					close(timer)
					error(err, 0)
				end
			end
		until elapsed
	end

	driver.interactive = function(argv, options)
		local code, signal
		local child, err = spawn(argv, options or {}, { 0, 1, 2 }, function(exit_code, exit_signal)
			code, signal = exit_code, exit_signal
		end)
		if not child then
			io.stderr:write(tostring(err) .. "\n")
			return spawn_error(err)
		end
		local watchers = {}
		for _, name in ipairs({ "sigint", "sigterm" }) do
			local watcher = assert(uv.new_signal())
			watcher:start(name, function()
				if code == nil then
					child:kill(name)
				end
			end)
			watchers[#watchers + 1] = watcher
		end
		while code == nil do
			uv.run("once")
		end
		for _, watcher in ipairs(watchers) do
			watcher:close()
		end
		child:close()
		return signal == 0 and code or 128 + signal
	end

	driver.replace = function(argv, options)
		local has_ffi, ffi = pcall(require, "ffi")
		if not has_ffi then
			return driver.interactive(argv, options)
		end
		options = options or {}
		assert(type(argv) == "table" and type(argv[1]) == "string", "command needs an executable")
		if not execve_declared then
			ffi.cdef([[
				int execve(const char *path, const char *const argv[], const char *const envp[]);
				char *strerror(int errnum);
			]])
			execve_declared = true
		end

		local previous_cwd = uv.cwd()
		local child_env = environment(defaults.env, options.env)
		local argv_ptr = owned_c_string_vector(ffi, argv)
		local envp_ptr = owned_c_string_vector(ffi, env_vector(child_env))
		local changed, err = uv.chdir(options.cwd or defaults.cwd)
		if not changed then
			io.stderr:write(tostring(err) .. "\n")
			return 1
		end
		local function failed(message, code)
			if previous_cwd then
				uv.chdir(previous_cwd)
			end
			io.stderr:write(argv[1] .. ": " .. message .. "\n")
			return code
		end

		local file = argv[1]
		if not file:find("/", 1, true) then
			local executable
			if child_env.PATH then
				for dir in (child_env.PATH .. ":"):gmatch("([^:]*):") do
					local candidate = dir == "" and file or dir .. "/" .. file
					local stat = uv.fs_stat(candidate)
					if stat and stat.type == "file" and uv.fs_access(candidate, "X") then
						executable = candidate
						break
					end
				end
			end
			if not executable then
				return failed("executable not found", 127)
			end
			file = executable
		end

		io.stdout:flush()
		io.stderr:flush()
		ffi.C.execve(file, argv_ptr, envp_ptr)
		local errno = ffi.errno()
		return failed(ffi.string(ffi.C.strerror(errno)), errno == ENOENT and 127 or 126)
	end

	return driver
end

return M
