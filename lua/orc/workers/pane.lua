local codec = require("orc.codec")
local records = require("orc.workers.records")
local util = require("orc.util")
local uv = require("luv")

local M = { TERMINAL_CREATOR = "com.superlogical.terminal" }
M.TERMINAL_FLAVOR = M.TERMINAL_CREATOR .. ".shell"

---@param client orc.RexClient
---@param record orc.Worker
---@param block string
---@return table
function M.local_block(client, record, block)
	local listed = client.call("session.list_blocks", {}, record.sessionId)
	for _, found in ipairs(listed.blocks or {}) do
		if found.block_id == block then
			assert(
				found.host_id == record.hostId,
				"orc pane: block is remote; local worktrees are unavailable"
			)
			return found
		end
	end
	error("orc pane: owned block is missing", 0)
end

---@param client orc.RexClient
---@param record orc.Worker
function M.verify_server(client, record)
	local identity = client.identity()
	assert(
		identity.host_id == record.hostId and identity.instance_id == record.instanceId,
		"orc pane: Rex server identity changed; refusing stale block"
	)
end

---@param rt orc.Runtime
---@param record orc.Worker
---@return orc.RexClient
function M.client_for(rt, record)
	local client = require("orc.rex").new(rt)
	M.verify_server(client, record)
	if record.blockId then
		M.local_block(client, record, record.blockId)
	end
	return client
end

---@param rt orc.Runtime
---@param process table
---@param record orc.Worker
---@param block? string
---@return boolean
function M.process_matches(rt, process, record, block)
	local child = process.child
	if type(child) ~= "table" or type(child.pid) ~= "number" then
		return false
	end
	if record.process then
		return record.process.pid == child.pid
			and record.process.name == child.name
			and (not record.process.path or record.process.path == child.path)
			and (not record.process.script or record.process.script == child.script)
	end
	if record.transport == "exec" then
		local block_id = block or record.blockId
		if
			not record.execHandshake
			or not block_id
			or type(child.name) ~= "string"
			or child.name == ""
			or type(child.cwd) ~= "string"
			or uv.fs_realpath(child.cwd) ~= record.path
		then
			return false
		end
		local file = records.record_path(rt, record.root, record.task, record.path)
		local text = rt.read(rt.path(records.exec_lock(file, record.runId), "ready.json"))
		if not text then
			return false
		end
		local ok, ready = pcall(rt.decode, text)
		if
			not (
				ok
				and type(ready) == "table"
				and ready.runId == record.runId
				and ready.blockId == block_id
				and ready.pid == child.pid
			)
		then
			return false
		end
	else
		local foreground = type(process.foreground) == "table" and process.foreground or child
		local identity = table
			.concat({
				child.name or "",
				child.path or "",
				child.script or "",
				foreground.name or "",
				foreground.path or "",
				foreground.script or "",
			}, " ")
			:lower()
		if not identity:find(record.kind, 1, true) then
			return false
		end
	end
	record.process = { pid = child.pid, name = child.name, path = child.path, script = child.script }
	return true
end

---@param process table
---@param owner table|userdata|nil
---@param kind string
---@return boolean
function M.input_owner_matches(process, owner, kind)
	local foreground = process.foreground
	if type(foreground) ~= "table" or type(owner) ~= "table" then
		return false
	end
	if
		type(foreground.pid) ~= "number"
		or type(owner.pid) ~= "number"
		or type(foreground.name) ~= "string"
		or type(owner.name) ~= "string"
	then
		return false
	end
	if foreground.pid ~= owner.pid or foreground.name ~= owner.name then
		return false
	end
	local name =
		table.concat({ foreground.name, foreground.path or "", foreground.script or "" }, " "):lower()
	return name:find(kind, 1, true) ~= nil
end

---@param rt orc.Runtime
---@param client orc.RexClient
---@param record orc.Worker
---@param read_report fun(rt:orc.Runtime, record:orc.Worker):boolean
---@return boolean
function M.snapshot(rt, client, record, read_report)
	if record.state == "closed" then
		return false
	end
	record.inputReady, record.nativeState, record.nativeOwner = false, nil, nil
	record.blockedKind = nil
	local ok, process = pcall(client.block, record.sessionId, record.blockId, "process")
	if not ok then
		record.state = "disconnected"
		records.save(rt, record, "snapshot")
		return false
	end
	local alive = M.process_matches(rt, process, record)
	if type(process.last_exit) == "table" then
		record.exitCode = process.last_exit.exit_code
		record.state = process.last_exit.exit_code == 0 and "exited" or "error"
	elseif not alive then
		record.state = "unknown"
	else
		record.state = "unknown"
		local got, status = pcall(client.block, record.sessionId, record.blockId, "program_status")
		if got then
			for _, entry in ipairs(status.records or {}) do
				local app = entry.effective_app or entry.app or ""
				local matching_app = app:lower():find(record.kind, 1, true) ~= nil
				if record.transport == "exec" then
					matching_app = app == "orc"
				end
				if matching_app and (entry.id == nil or entry.id == rt.null) then
					local state = entry.state
					if
						state == "working"
						or state == "blocked"
						or state == "idle"
						or state == "done"
						or state == "error"
					then
						record.state = state
						record.nativeState, record.nativeOwner = state, entry.owner
						record.inputReady = record.hookState == "idle"
							and (state == "idle" or state == "done")
							and M.input_owner_matches(process, entry.owner, record.kind)
						record.blockedKind = state == "blocked"
								and type(entry.kind) == "string"
								and entry.kind ~= ""
								and entry.kind ~= "no-evidence"
								and entry.kind
							or nil
					end
				end
			end
		end
	end
	local durable =
		records.read_record(rt, records.record_path(rt, record.root, record.task, record.path))
	if durable and durable.runId == record.runId and durable.acknowledged then
		record.acknowledged = true
	end
	local evidence = read_report(rt, record)
	if
		record.hookState == "blocked"
		and record.state ~= "exited"
		and record.state ~= "error"
		and not (record.nativeState == "working" and not record.blockedKind)
	then
		record.state = "blocked"
	elseif record.hookState == "working" and (record.state == "idle" or record.state == "done") then
		record.state = "working"
	end
	if
		not evidence
		and record.hookState == "idle"
		and not record.blockedKind
		and (
			record.state == "working"
			or record.state == "idle"
			or record.state == "done"
			or record.state == "blocked"
		)
	then
		record.state = "turn-ended-no-report"
	end
	records.save(rt, record, "snapshot")
	return record.state ~= "closed" and evidence
end

---@param found table
---@param record orc.Worker
---@return boolean
function M.launch_block(found, record)
	return found.host_id == record.hostId
		and found.label == record.launchLabel
		and found.flavor == M.TERMINAL_FLAVOR
		and found.creator_name == M.TERMINAL_CREATOR
end

local function process_name_matches(value, expected)
	return type(value) == "string" and util.fs.basename(value):lower() == expected
end

---@param rt orc.Runtime
---@param client orc.RexClient
---@param record orc.Worker
function M.reconcile_launch(rt, client, record)
	local listed = client.call("session.list_blocks", {}, record.sessionId)
	local candidate
	for _, block in ipairs(listed.blocks or {}) do
		if block.label == record.launchLabel then
			assert(not candidate, "orc pane: multiple Rex blocks match the pending launch")
			candidate = block
		end
	end
	assert(
		candidate
			and type(candidate.block_id) == "string"
			and candidate.block_id ~= ""
			and M.launch_block(candidate, record),
		"orc pane: pending launch has no unique local terminal with its run label"
	)
	local process = client.block(record.sessionId, candidate.block_id, "process")
	local child = type(process.child) == "table" and process.child or {}
	local matching_name = record.transport == "exec"
		or process_name_matches(child.name, record.kind)
		or process_name_matches(child.path, record.kind)
		or process_name_matches(child.script, record.kind .. ".js")
	assert(
		matching_name
			and type(child.cwd) == "string"
			and (uv.fs_realpath(child.cwd) or child.cwd) == record.path
			and M.process_matches(rt, process, record, candidate.block_id),
		"orc pane: pending launch process does not match the worker and checkout"
	)
	M.verify_server(client, record)
	record.blockId = candidate.block_id
	record.windowId = type(candidate.window_id) == "string" and candidate.window_id or nil
	records.save(rt, record)
end

---Hooks cannot call Rex, so REX_SESSION is compared only when the terminal sets it.
---@param rt orc.Runtime
---@param record orc.Worker
---@return boolean
function M.session_matches(rt, record)
	local session = rt.env.REX_SESSION
	return not session or session == "" or session == record.sessionId
end

---@param client orc.RexClient
---@param session string
---@return table
local function session_view(client, session)
	return client.call("session.view", { session_id = session }, session)
end

---@class orc.WorkerLayout
---@field layout 'grid'|'skipped'|'failed'
---@field layoutReason? string

---@param rt orc.Runtime
---@param client orc.RexClient
---@param record orc.Worker
---@param new_block? string
---@param window? string Window containing both caller and worker before close.
---@return orc.WorkerLayout
function M.tile(rt, client, record, new_block, window)
	local ok, layout = pcall(function()
		local cache = rt.env.XDG_CACHE_HOME or rt.path(assert(rt.env.HOME, "HOME is not set"), ".cache")
		local file = rt.path(cache, "orc", "rex-layout", codec.sha256(record.sessionId))
		return records.with_task_lock(rt, file, function()
			local grid = require("orc.rex_grid")
			local anchor = rt.env.REX_BLOCK
			local layer, current_window = grid.find_layer(session_view(client, record.sessionId), anchor)
			if not layer or (window and window ~= current_window) then
				return { layout = "skipped", layoutReason = "anchor is outside the worker's tiled window" }
			end
			local calls, reason = grid.plan(layer, anchor, new_block)
			if not calls then
				return { layout = "skipped", layoutReason = reason }
			end
			for _, call in ipairs(calls) do
				local now = os.time()
				assert(uv.fs_utime(file .. ".lock", now, now))
				call.arguments.session_id = record.sessionId
				client.call(call.method, call.arguments, record.sessionId)
			end
			return { layout = "grid" }
		end, true)
	end)
	if not ok then
		return {
			layout = "failed",
			layoutReason = tostring(layout):match("^(.-)\nstack traceback:") or tostring(layout),
		}
	end
	return layout
end

---@param rt orc.Runtime
---@param client orc.RexClient
---@param record orc.Worker
---@return { window?:string, outcome?:orc.WorkerLayout }?
local function closing_layout(rt, client, record)
	if record.here == false then
		return nil
	end
	local anchor = rt.env.REX_BLOCK
	if not anchor or anchor == "" or not M.session_matches(rt, record) then
		return record.here
				and {
					outcome = { layout = "skipped", layoutReason = "no anchor in the worker's Rex session" },
				}
			or nil
	end
	local ok, window = pcall(function()
		local grid = require("orc.rex_grid")
		local view = session_view(client, record.sessionId)
		local worker_layer, worker_window = grid.find_layer(view, assert(record.blockId))
		if worker_layer and grid.find_layer(view, anchor) == worker_layer then
			return worker_window
		end
	end)
	if not ok then
		return { outcome = { layout = "failed", layoutReason = tostring(window) } }
	end
	if window then
		return { window = window }
	end
	return record.here
			and {
				outcome = {
					layout = "skipped",
					layoutReason = "anchor is outside the worker's tiled window",
				},
			}
		or nil
end

---@class orc.WorkerClosedLayout
---@field client orc.RexClient
---@field window? string
---@field outcome? orc.WorkerLayout

---@param rt orc.Runtime
---@param record orc.Worker
---@param authorize fun(exited:boolean):string?
---@param validated? boolean
---@return string? refusal Why the worker still needs a review.
---@return orc.WorkerClosedLayout? layout
function M.close_owned(rt, record, authorize, validated)
	local client = M.client_for(rt, record)
	assert(record.blockId, "orc pane: run has no confirmed owned block")
	local process = client.block(record.sessionId, record.blockId, "process")
	local exited = type(process.last_exit) == "table"
	assert(
		(exited and type(process.child) ~= "table") or M.process_matches(rt, process, record),
		"orc pane: process changed; refusing to close block"
	)
	M.verify_server(client, record)
	local layout
	if validated then
		layout = closing_layout(rt, client, record)
	end
	local refusal = authorize(exited)
	if refusal then
		return refusal
	end
	if not validated then
		layout = closing_layout(rt, client, record)
	end
	client.call("block.close", { block_id = record.blockId }, record.sessionId)
	if layout then
		return nil, { client = client, window = layout.window, outcome = layout.outcome }
	end
end

return M
