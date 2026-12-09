local util = require("orc.util")
local uv = require("luv")
local M = {}

local function limited(message)
	local text = message:lower():gsub("[_%-]", " ")
	return text:find("rate limit", 1, true) ~= nil
		or text:find("usage limit", 1, true) ~= nil
		or text:find("quota", 1, true) ~= nil
		or text:find("too many requests", 1, true) ~= nil
		or text:match("%f[%d]429%f[%D]") ~= nil
end

local function output(text)
	assert(io.stdout:write(text))
	assert(io.stdout:flush())
end

local function status(state)
	output("\27]7501;state=" .. state .. ":app=orc\27\\")
end

---Stream a Codex exec child into a raw JSONL file and short, control-safe pane messages.
---Skip malformed metadata events while preserving their raw lines in the log.
---Pane output failures stop a running child. Completion is saved after the final pane write.
---No stdin or approval replies are sent. Hook acknowledgement/report validation stays in workers.
---@param rt orc.Runtime
---@param launch orc.LaunchSpec
---@param log string Run-specific JSONL path.
---@param update fun(fields:table) Persist metadata using the worker state lock.
---@return table result Exit code, empty stdout, and child/runner diagnostics.
function M.run(rt, launch, log, update)
	local fd, pipe_guard, pane_ready
	local pending, failure, completed, handle = "", nil, nil, nil
	local rate_limited = false
	local function event(line)
		local ok, value = pcall(rt.decode, line)
		if not ok or type(value) ~= "table" or type(value.type) ~= "string" then
			return
		end
		local kind, summary = value.type, nil
		if kind == "thread.started" and type(value.thread_id) == "string" then
			update({ threadId = value.thread_id })
			summary = "thread started"
		elseif kind == "turn.started" then
			summary = "turn started"
		elseif kind == "turn.completed" and type(value.usage) == "table" then
			update({ usage = value.usage })
			summary = "turn completed"
		elseif kind == "error" or kind == "turn.failed" then
			local message = value.message
			if kind == "turn.failed" then
				message = type(value.error) == "table" and value.error.message
			end
			if type(message) ~= "string" then
				return
			end
			if limited(message) then
				rate_limited = true
				update({ rateLimited = true })
			end
			summary = kind .. ": " .. message
		elseif
			(kind == "item.started" or kind == "item.completed")
			and type(value.item) == "table"
			and type(value.item.type) == "string"
		then
			summary = kind .. ": " .. value.item.type
		end
		if summary then
			output("orc: " .. summary:gsub("[%z\1-\31\127-\159]", " "):sub(1, 180) .. "\n")
		end
	end
	local ok, err = pcall(function()
		pipe_guard = assert(uv.new_signal())
		assert(pipe_guard:start(uv.constants.SIGPIPE, function() end))
		assert(io.stdout:setvbuf("no"))
		pane_ready = true
		status("working")
		rt.mkdir(util.fs.dirname(log))
		fd = assert(uv.fs_open(log, "w", 384))
		handle = rt.stream(launch.argv, {
			cwd = launch.cwd,
			env = launch.env,
			on_exit = function(result)
				completed = result
			end,
		}, function(chunk)
			local accepted, reason = pcall(function()
				local written = assert(uv.fs_write(fd, chunk, -1))
				assert(written == #chunk, "orc worker: incomplete JSONL write")
				if failure then
					return
				end
				pending = pending .. chunk
				while true do
					local newline = pending:find("\n", 1, true)
					if not newline then
						break
					end
					local line = pending:sub(1, newline - 1)
					pending = pending:sub(newline + 1)
					event(line)
				end
			end)
			if not accepted then
				failure = failure or tostring(reason)
			end
		end)
	end)
	if not ok then
		failure = failure or tostring(err)
	end
	if handle then
		local stopping = false
		while not completed or completed.stop_error and handle.running() do
			if failure and not completed and not stopping then
				stopping = true
				handle.stop()
			end
			local pumped, problem = pcall(rt.sleep, 10)
			if not pumped then
				failure = failure or tostring(problem)
			end
		end
	end
	if not failure and pending ~= "" then
		local accepted, problem = pcall(event, pending)
		if not accepted then
			failure = tostring(problem)
		end
	end
	if fd then
		uv.fs_close(fd)
	end
	local code = 1
	local diagnostics = ""
	if completed then
		code, diagnostics = completed.code, completed.stderr
		if completed.signal ~= 0 then
			code = 128 + completed.signal
		end
	end
	local function record_failure(problem)
		if diagnostics ~= "" and diagnostics:sub(-1) ~= "\n" then
			diagnostics = diagnostics .. "\n"
		end
		diagnostics = diagnostics .. tostring(problem) .. "\n"
		if code == 0 then
			code = 1
		end
	end
	if failure then
		record_failure(failure)
	end
	rate_limited = rate_limited or limited(diagnostics)
	local done_shown
	if pane_ready then
		local final = code == 0 and not rate_limited and "done" or "error"
		local shown, problem = pcall(status, final)
		done_shown = shown and final == "done"
		if not shown then
			record_failure(problem)
		end
	end
	local saved, problem =
		pcall(update, { exitCode = code, execFinished = true, rateLimited = rate_limited })
	if not saved then
		record_failure(problem)
		if done_shown then
			local shown, output_problem = pcall(status, "error")
			if not shown then
				record_failure(output_problem)
			end
		end
	end
	if pipe_guard then
		pipe_guard:close()
	end
	return { code = code, out = "", err = diagnostics }
end

return M
