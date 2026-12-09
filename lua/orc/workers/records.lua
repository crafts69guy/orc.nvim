local codec = require("orc.codec")
local util = require("orc.util")
local uv = require("luv")
local M = {}
local serial = 0

---@class orc.Worker
---@field runId string Identity of the current prompt attempt.
---@field feature string Feature name.
---@field task string Task identifier.
---@field path string Canonical absolute checkout used by the worker; scopers do not own edits.
---@field root string Main checkout containing the durable record.
---@field kind 'claude'|'codex' Harness executable.
---@field transport 'tui'|'exec' Missing transports in older records default to tui.
---@field threadId? string Codex exec thread identity.
---@field usage? table<string,number> Last completed exec turn's token usage.
---@field rateLimited? boolean Exec errors indicated a usage or rate limit.
---@field execFinished? boolean Runner has saved final usage and child exit status.
---@field execHandshake? boolean Launch passes its run ID to the Exec runner.
---@field role 'implementer'|'scoper' Missing roles in older records default to implementer.
---@field level 'default'|'high'|'max' ORC_LEVEL at start; missing levels default to default.
---@field risk? 'non-risky'|'risky' Immutable declaration for this worker.
---@field mcp? string[] MCP servers allowed for this worker.
---@field validation? {runId:string,baseline:string,eventRevision?:integer} Last successful targeted check on this run.
---@field sessionId string Rex session ID.
---@field here? boolean Whether launch used a split. Older records infer this from the live tiled layer.
---@field blockId? string Rex block created by this run.
---@field launchLabel? string Unique Rex label for the original launch, absent on legacy records.
---@field windowId? string Rex window returned during creation.
---@field state string Observed worker lifecycle state.
---@field acknowledged boolean Whether UserPromptSubmit accepted this run marker.
---@field report string Run-specific report path.
---@field transcript? string Harness transcript path, retained across follow-up runs.
---@field brief string Original handoff file.
---@field hostId string Rex host identity.
---@field instanceId string Rex server instance identity.
---@field createdAt string UTC creation timestamp.
---@field updatedAt string Last state change timestamp.
---@field revision integer Atomic record revision.
---@field eventRevision? integer Revision of the latest applied hook state.
---@field hookState 'pending'|'working'|'blocked'|'idle' Independent harness lifecycle, never inferred from Rex status.
---@field _authorizedHook? 'pending'|'working'|'blocked'|'idle' Hook state checked before saving a replacement run.
---@field previousRunId? string Previous accepted attempt used for compare-and-swap.
---@field previousReport? string Preserved historical report while delivery is pending.
---@field queued? boolean Follow-up queued behind a working turn; it is acknowledged only when that turn ends.
---@field reportStatus? 'done'|'partial'|'needs-context'|'blocked' Status in the matching report.
---@field process? {pid:integer,name:string,path?:string,script?:string} Captured terminal child identity.
---@field inputReady boolean Last observed readiness; always recomputed before input.
---@field nativeState? string Latest recognized root program status.
---@field nativeOwner? table|userdata Foreground owner, or JSON null when unavailable.
---@field blockedKind? string User action requested by the native program.
---@field exitCode? integer Last terminal child exit code.
---@field deliveryError? string Diagnostic for an unconfirmed terminal write.
---@field observationError? string Diagnostic for a failed live status observation.
---@field review? {skill:string,target:string,baseline:string,tree?:string,stagedFingerprint?:string} Read-only review run and its checkout baseline.
---@field reviewPin? {runId:string,report:string,baseline:string,tree?:string,stagedFingerprint?:string,started:number} Independent review requested before dispatch.
---@field reviewed? {runId?:string,report?:string,baseline:string,tree?:string,stagedFingerprint?:string} Last done review run or absolute saved report, kept across runs.

---Whether the worker record still owns its checkout. A failed worker may have left edits.
---@param worker orc.Worker
---@return boolean
function M.owns_checkout(worker)
	return worker.role ~= "scoper" and worker.state ~= "closed" and worker.state ~= "exited"
end

---@param rt orc.Runtime
---@param cwd string
---@return string
function M.main_root(rt, cwd)
	return assert(require("orc.worktrees").root(rt, cwd), "orc pane: not a git checkout")
end

local function key(task, path)
	return codec.sha256(path .. "\0" .. task)
end

---@param rt orc.Runtime
---@param root string
---@param task string
---@param path string
---@return string
function M.record_path(rt, root, task, path)
	return rt.path(root, ".orc", "workers", key(task, path) .. ".json")
end

---@param file string
---@param run_id string
---@return string
function M.exec_lock(file, run_id)
	return file .. "." .. run_id .. ".exec.lock"
end

---@param rt orc.Runtime
---@param file string
---@return orc.Worker?
function M.read_record(rt, file)
	local text, err = rt.read(file)
	if not text then
		assert(not err or err:find("ENOENT", 1, true), "orc pane: cannot read worker record")
		return nil
	end
	local ok, record = pcall(rt.decode, text)
	assert(ok and type(record) == "table", "orc pane: invalid worker record")
	for _, field in ipairs({
		"runId",
		"path",
		"root",
		"feature",
		"task",
		"sessionId",
		"kind",
		"state",
		"report",
		"hostId",
		"instanceId",
	}) do
		assert(type(record[field]) == "string", "orc pane: invalid worker record field " .. field)
	end
	if record.role == nil then
		record.role = "implementer"
	end
	record.level = record.level or "default"
	record.transport = record.transport or "tui"
	assert(
		record.transport == "tui" or record.transport == "exec",
		"orc pane: invalid worker transport"
	)
	assert(
		record.transport ~= "exec" or record.kind == "codex",
		"orc pane: exec transport requires Codex"
	)
	assert(record.role == "implementer" or record.role == "scoper", "orc pane: invalid worker role")
	return record
end

-- The state lock is held for milliseconds, so an old directory is a crashed holder.
local function stale_lock(lock)
	local stat = uv.fs_stat(lock)
	return stat ~= nil and os.time() - stat.mtime.sec > 60
end

---@param rt orc.Runtime
---@param file string
---@param fn fun():any
---@param wait? boolean Wait briefly and reclaim an expired lock.
---@return any
function M.with_task_lock(rt, file, fn, wait)
	local lock = file .. ".lock"
	rt.mkdir(util.fs.dirname(file))
	local deadline = rt.clock() + 5000
	while not rt.mkdir_lock(lock) do
		assert(
			wait and rt.clock() < deadline,
			"orc pane: another command holds this lock; remove "
				.. lock
				.. " if no orc command is running"
		)
		if stale_lock(lock) then
			local reaper = lock .. ".reaper"
			if rt.mkdir_lock(reaper) then
				local ok, err = pcall(function()
					if stale_lock(lock) then
						rt.rmdir(lock)
					end
				end)
				rt.rmdir(reaper)
				assert(ok, err)
			elseif stale_lock(reaper) then
				rt.rmdir(reaper)
			else
				rt.sleep(25)
			end
		else
			rt.sleep(25)
		end
	end
	local ok, value = xpcall(fn, debug.traceback)
	rt.remove(lock)
	assert(ok, value)
	return value
end

---@param record orc.Worker
---@return string?
function M.exec_terminal_state(record)
	if record.rateLimited then
		return "rate-limited"
	end
	if record.execFinished then
		return record.exitCode == 0 and "exited" or "error"
	end
end

---@param rt orc.Runtime
---@param record orc.Worker
---@param mode? 'exec'|'validation'|'new'|'review-pin'|'snapshot'|'event'
---@param fields? table
function M.save(rt, record, mode, fields)
	local file = M.record_path(rt, record.root, record.task, record.path)
	local lock = file .. ".state.lock"
	rt.mkdir(util.fs.dirname(file))
	local deadline = rt.clock() + 5000
	while not rt.mkdir_lock(lock) do
		if stale_lock(lock) then
			rt.remove(lock)
		else
			assert(
				rt.clock() < deadline,
				"orc pane: worker state lock is busy; remove " .. lock .. " if no orc command is running"
			)
			rt.sleep(25)
		end
	end
	local ok, err = pcall(function()
		local latest = M.read_record(rt, file)
		local stale_event = false
		if mode == "exec" then
			assert(
				latest and latest.runId == record.runId and latest.blockId == record.blockId,
				"orc worker: current run changed while saving runner state"
			)
			if latest.state == "closed" then
				return
			end
			for name, value in
				pairs(fields --[[@as table]])
			do
				latest[name] = value
			end
			record = latest
		end
		if mode == "validation" then
			assert(
				latest
					and latest.state ~= "closed"
					and latest.runId == record.runId
					and (not record.validation or latest.eventRevision == record.validation.eventRevision),
				"orc pane validate: current run changed while storing evidence"
			)
			latest.validation = record.validation
			record = latest
		end
		if mode == "new" and record.previousRunId then
			assert(
				latest
					and latest.runId == record.previousRunId
					and latest.state ~= "closed"
					and latest.eventRevision == record.eventRevision
					and latest.hookState == record._authorizedHook
					and latest.acknowledged,
				"orc pane: hook authorization changed before paste"
			)
		end
		if latest then
			-- Closed wins; a lock-free observer's snapshot of a run a follow-up replaced is dropped.
			if
				(latest.state == "closed" and mode ~= "new")
				or (mode == "snapshot" and latest.runId ~= record.runId)
			then
				for name in pairs(record) do
					record[name] = nil
				end
				for name, value in pairs(latest) do
					record[name] = value
				end
				return
			end
			if mode == "review-pin" then
				assert(latest.runId == record.runId, "orc pane: current run changed while writing")
				latest.reviewPin = record.reviewPin
				record = latest
			elseif mode == "new" then
				assert(
					latest.state == "closed" or latest.runId == record.previousRunId,
					"orc pane: current run changed while writing"
				)
			else
				assert(latest.runId == record.runId, "orc pane: current run changed while writing")
				record.reviewPin = latest.reviewPin
				record.validation = latest.validation
				if record.transport == "exec" and mode ~= "exec" then
					record.blockId = latest.blockId or record.blockId
					record.windowId = latest.windowId or record.windowId
					record.process = latest.process or record.process
					for _, field in ipairs({ "threadId", "usage", "exitCode", "rateLimited", "execFinished" }) do
						if latest[field] ~= nil then
							record[field] = latest[field]
						end
					end
				end
				record.acknowledged = record.acknowledged or latest.acknowledged
				stale_event = (latest.eventRevision or 0) > (record.eventRevision or 0)
				if (mode == "snapshot" or mode == "event") and stale_event then
					record.state = latest.state
					record.inputReady = false
				end
				if mode ~= "event" or stale_event then
					record.hookState = latest.hookState
					record.transcript = latest.transcript
				end
				record.eventRevision = latest.eventRevision
			end
		end
		if record.state ~= "closed" then
			record.state = M.exec_terminal_state(record) or record.state
		end
		record.revision = (latest and latest.revision or 0) + 1
		if mode == "event" and not stale_event then
			record.eventRevision = record.revision
		end
		record.updatedAt = rt.now()
		record._authorizedHook = nil
		rt.write(file, rt.encode(record) .. "\n")
	end)
	rt.remove(lock)
	assert(ok, err)
end

---@param rt orc.Runtime
---@param record table
function M.new_run(rt, record)
	-- A follow-up replaces the review run; keep a done review so close can still match it.
	if record.review and record.reportStatus == "done" then
		record.reviewed = {
			runId = record.runId,
			baseline = record.review.baseline,
			tree = record.review.tree,
			stagedFingerprint = record.review.stagedFingerprint,
		}
	end
	record.previousRunId = record.runId
	record.validation = nil
	record.previousReport = record.report or record.previousReport
	serial = serial + 1
	record.runId = codec
		.sha256(record.path .. record.task .. rt.now() .. rt.clock() .. serial .. uv.os_getpid())
		:sub(1, 24)
	record.report = rt.path(record.path, ".orc", "reports", record.runId .. ".md")
	record.state, record.acknowledged, record.reportStatus = "unconfirmed", false, nil
	record.hookState, record.review = "pending", nil
	record.reviewPin = nil
	record.inputReady, record.nativeState, record.nativeOwner = false, nil, nil
	record.createdAt = rt.now()
end

---@class orc.WorkerCollectOptions
---@field durable_only? boolean Read recorded states without querying Rex.

---@param rt orc.Runtime
---@param cwd string?
---@param opts? orc.WorkerCollectOptions
---@param observe fun(record: orc.Worker)
---@return orc.Worker[]
---@return string[] skipped Paths with mismatched or missing record identities.
function M.collect(rt, cwd, opts, observe)
	local root = M.main_root(rt, cwd or rt.cwd)
	local dir, workers, skipped = rt.path(root, ".orc", "workers"), {}, {}
	local refresh = not (opts and opts.durable_only)
	for _, name in ipairs(rt.list(dir)) do
		if name:match("^[%x]+%.json$") then
			local file = rt.path(dir, name)
			local record = M.read_record(rt, file)
			if
				record
				and record.root == root
				and M.record_path(rt, root, record.task, record.path) == file
			then
				if refresh and record.state ~= "closed" and record.blockId then
					local ok, err = pcall(observe, record)
					if not ok then
						record.state, record.observationError = "disconnected", tostring(err)
					end
				end
				workers[#workers + 1] = record
			else
				skipped[#skipped + 1] = file
			end
		end
	end
	return workers, skipped
end

return M
