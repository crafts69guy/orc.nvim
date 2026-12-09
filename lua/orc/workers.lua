local codec = require("orc.codec")
local util = require("orc.util")
local uv = require("luv")
local M = {}
local review_delta = require("orc.review_delta")
local serial = 0
local statuses = { done = true, partial = true, ["needs-context"] = true, blocked = true }
local TERMINAL_CREATOR = "com.superlogical.terminal"
local TERMINAL_FLAVOR = TERMINAL_CREATOR .. ".shell"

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

local function main_root(rt, cwd)
	return assert(require("orc.worktrees").root(rt, cwd), "orc pane: not a git checkout")
end

local function key(task, path)
	return codec.sha256(path .. "\0" .. task)
end

local function record_path(rt, root, task, path)
	return rt.path(root, ".orc", "workers", key(task, path) .. ".json")
end

local function exec_lock(file, run_id)
	return file .. "." .. run_id .. ".exec.lock"
end

local function read_record(rt, file)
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
local function with_task_lock(rt, file, fn, wait)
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
local function exec_terminal_state(record)
	if record.rateLimited then
		return "rate-limited"
	end
	if record.execFinished then
		return record.exitCode == 0 and "exited" or "error"
	end
end

local function save(rt, record, mode, fields)
	local file = record_path(rt, record.root, record.task, record.path)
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
		local latest = read_record(rt, file)
		local stale_event = false
		if mode == "exec" then
			assert(
				latest and latest.runId == record.runId and latest.blockId == record.blockId,
				"orc worker: current run changed while saving runner state"
			)
			if latest.state == "closed" then
				return
			end
			for name, value in pairs(fields) do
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
			record.state = exec_terminal_state(record) or record.state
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

local function local_block(client, record, block)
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

local function verify_server(client, record)
	local identity = client.identity()
	assert(
		identity.host_id == record.hostId and identity.instance_id == record.instanceId,
		"orc pane: Rex server identity changed; refusing stale block"
	)
end

local function client_for(rt, record)
	local client = require("orc.rex").new(rt)
	verify_server(client, record)
	if record.blockId then
		local_block(client, record, record.blockId)
	end
	return client
end

---Parse the final-report fields shared by hooks, status and worker delivery.
---Labels may be bulleted, headed or wrapped in markdown emphasis.
---Validation ends at a heading of its level or higher, or at a report section label such as Notes:;
---item labels inside it, such as `- RED:`, stay validation content.
---The first Run and Status win: a report that quotes an earlier run's report keeps its own header.
---@param text string
---@return {run:string?,status:'done'|'partial'|'needs-context'|'blocked'|nil,validation:boolean}
function M.parse_report(text)
	local sections = {
		run = true,
		status = true,
		changes = true,
		validation = true,
		notes = true,
		docs = true,
		scope = true,
		decisions = true,
		target = true,
		findings = true,
		verdict = true,
	}
	local run, status, validation, depth
	for line in (text .. "\n"):gmatch("([^\n]*)\n") do
		local plain = line:gsub("[*_`]", ""):gsub("^%s*[#>%-]*%s*", "")
		run = run or plain:match("^Run:%s*([%w%-]+)%s*$")
		local found = (plain:match("^Status:%s*([%a%-]+)%s*$") or ""):lower()
		status = status or (statuses[found] and found or nil)
		local tail = plain:match("^Validation%s*:?(.*)$")
		local level = #line:match("^%s*(#*)")
		if tail then
			-- A headed Validation keeps its deeper sub-headings; label forms end at any heading.
			depth = level > 0 and level or math.huge
			if tail:match("%S") then
				validation = true
			end
		elseif depth and level <= depth then
			if level > 0 or sections[(plain:match("^(%u%w*):") or ""):lower()] then
				depth = nil
			elseif plain:match("%S") then
				validation = true
			end
		end
	end
	return { run = run, status = status, validation = validation == true }
end

local function report(rt, record)
	if not record.acknowledged then
		return false
	end
	local text = rt.read(record.report)
	if not text then
		return false
	end
	local parsed = M.parse_report(text)
	if parsed.run ~= record.runId or not parsed.status or not parsed.validation then
		return false
	end
	record.reportStatus = parsed.status
	return true
end

local function process_matches(rt, process, record, block)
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
		local file = record_path(rt, record.root, record.task, record.path)
		local text = rt.read(rt.path(exec_lock(file, record.runId), "ready.json"))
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

local function input_owner_matches(process, owner, kind)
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

local function snapshot(rt, client, record)
	if record.state == "closed" then
		return false
	end
	record.inputReady, record.nativeState, record.nativeOwner = false, nil, nil
	record.blockedKind = nil
	local ok, process = pcall(client.block, record.sessionId, record.blockId, "process")
	if not ok then
		record.state = "disconnected"
		save(rt, record, "snapshot")
		return false
	end
	local alive = process_matches(rt, process, record)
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
							and input_owner_matches(process, entry.owner, record.kind)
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
	local durable = read_record(rt, record_path(rt, record.root, record.task, record.path))
	if durable and durable.runId == record.runId and durable.acknowledged then
		record.acknowledged = true
	end
	local evidence = report(rt, record)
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
	save(rt, record, "snapshot")
	return record.state ~= "closed" and evidence
end

local function result(rt, code, value)
	return { code = code, out = rt.encode(value) .. "\n", err = "", result = value }
end

local function quote_path(path)
	return "'" .. path:gsub("[\\']", [['\%0']]) .. "'"
end

local function worker_target_args(task, path, ...)
	local args = { "--path", path, ... }
	if task:sub(1, 1) == "-" then
		util.list_extend(args, { "--", task })
	else
		table.insert(args, 1, task)
	end
	return args
end

local function worker_target_hint(task, path, ...)
	return table.concat(worker_target_args(task, quote_path(path), ...), " ")
end

local function legacy_pending_exec(record)
	return record.transport == "exec"
		and not record.blockId
		and not record.execHandshake
		and not (record.launchLabel and record.process)
end

-- Rex-side failures can strand a record; tell the user how to release it locally.
local function hinted(record, fn, ...)
	local legacy = legacy_pending_exec(record)
	local pending = not legacy and not record.blockId and record.launchLabel
	local ok, value, extra = pcall(fn, ...)
	if not ok then
		local recovery = pending
				and "; retry the same orc pane start to reconcile the pending launch. If the pane is gone, "
			or "; "
		local path = record.path:match("^[-/%w_.]+$") or quote_path(record.path)
		local target = table.concat(worker_target_args(record.task, path, "--force"), " ")
		error(
			tostring(value)
				.. recovery
				.. "run orc pane close "
				.. target
				.. " to mark it closed without touching Rex"
				.. (legacy and ". Close any remaining Rex pane manually." or ""),
			0
		)
	end
	return value, extra
end

local function new_run(rt, record)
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

local function prompt_text(rt, record, body)
	-- A review run reads the reviewer role whatever role the worker was started with.
	local role = record.review and "reviewer" or record.role
	local profile = rt.path(record.root, ".orc", "validation.md")
	if role == "implementer" and rt.exists(profile) then
		body = body
			.. " Validation profile: read "
			.. profile
			.. "; it overrides the brief's Validate section."
	end
	local can_continue = role ~= "reviewer" and record.transport ~= "exec"
	local report_statuses = can_continue and "done|partial|needs-context|blocked"
		or "done|partial|blocked"
	local question_status = can_continue and "needs-context" or "blocked"
	local prompt = "[orc-run:"
		.. record.runId
		.. "] You are the orc "
		.. role
		.. ". Read "
		.. rt.path(rt.root, "agents", role .. ".md")
		.. ". Work only in "
		.. record.path
		.. ". Do not commit or push. "
		.. body
		.. " If you need an answer to continue, end the turn with a Status: "
		.. question_status
		.. " report that puts the exact questions first. Never wait at an interactive prompt."
		.. " Keep the final report concise (about 60 lines max); put long logs/outputs in files under .scratch/ and cite their paths."
	if role == "scoper" then
		return prompt
			.. " Do not modify files. End your final message with the report. Include Run: "
			.. record.runId
			.. ", Status: "
			.. report_statuses
			.. ", Scope with file citations, Validation with commands and results, Decisions."
	elseif role == "reviewer" then
		return prompt
			.. " End your final message with the report; do not write a report file. Include Run: "
			.. record.runId
			.. ", Status: "
			.. report_statuses
			.. ", Target, Findings numbered with file citations (say none when clean), Validation with the read-only commands you ran and a statement that no tests ran, Verdict."
	end
	return prompt
		.. " Write the final report atomically to "
		.. record.report
		.. ". Include Run: "
		.. record.runId
		.. ", Status: "
		.. report_statuses
		.. ", Changes, Validation with commands and results, Notes and Docs."
end

local review_skills = { ["ponytail-review"] = true, ["ponytail-audit"] = true }

-- Only a TUI implementer can take `pane review`; scopers and exec runs close without one.
local function reviewable(record)
	return record.role == "implementer" and record.transport == "tui"
end

local function validation_eligible(record)
	return reviewable(record)
		and record.risk == "non-risky"
		and record.level == "default"
		and not record.review
		and not (record.reviewPin and record.reviewPin.runId == record.runId)
end

local function git(rt, path, ...)
	local done = rt.exec({ "git", ... }, { cwd = path, env = { GIT_OPTIONAL_LOCKS = "0" } })
	assert(done.code == 0, "orc pane: git " .. (...) .. " failed: " .. util.trim(done.stderr))
	return done.stdout
end

-- shortcut: ignored paths (.orc, .scratch, build output) are not compared; hash them if reviewers write there.
local function fingerprint(rt, path)
	local status =
		git(rt, path, "status", "--porcelain=v1", "-z", "--untracked-files=all", "--no-renames")
	local head = git(rt, path, "rev-parse", "HEAD")
	local combined = git(rt, path, "diff", "--no-ext-diff", "--no-textconv", "--binary", "HEAD")
	local staged =
		git(rt, path, "diff", "--cached", "--no-ext-diff", "--no-textconv", "--binary", "HEAD")
	local parts = { head, status, combined, staged }
	local untracked = { "hash-object", "--" }
	for _, entry in ipairs(util.split(status, "\0", { trimempty = true })) do
		if entry:sub(1, 3) == "?? " then
			untracked[#untracked + 1] = entry:sub(4)
		end
	end
	if #untracked > 2 then
		local checkout = util.trim(git(rt, path, "rev-parse", "--show-toplevel"))
		parts[#parts + 1] = git(rt, checkout, unpack(untracked))
	end
	return codec.sha256(table.concat(parts, "\0")), codec.sha256(head .. "\0" .. staged), status
end

local function review_base(rt, record)
	local branch = util.trim(git(rt, record.path, "branch", "--show-current"))
	local base = branch:match("^(.+)%-%-" .. util.pesc(record.task) .. "$")
	if base and util.trim(git(rt, record.path, "rev-list", "--count", base .. "..HEAD")) ~= "0" then
		return base
	end
end

local function review_package(rt, record, checkout, status)
	local sections = {}
	local function section(title, ...)
		sections[#sections + 1] = "=== " .. title .. " ===\n" .. git(rt, checkout, ...)
	end
	local range = "HEAD"
	if status ~= "" then
		section("git status", "status", "--porcelain=v1", "--untracked-files=all")
	else
		local base = assert(
			review_base(rt, record),
			"orc pane review-begin: " .. record.path .. " has no uncommitted changes or task commits"
		)
		local commits = base .. "..HEAD"
		section("git log --oneline " .. commits, "log", "--oneline", "--no-color", commits)
		range = base .. "...HEAD"
	end
	section("git diff --stat " .. range, "diff", "--stat", "--no-color", range, "--")
	section(
		"git diff " .. range,
		"diff",
		"--no-ext-diff",
		"--no-textconv",
		"--no-color",
		"-U10",
		range,
		"--"
	)
	for _, entry in ipairs(util.split(status, "\0", { trimempty = true })) do
		if entry:sub(1, 3) == "?? " then
			local name = entry:sub(4)
			local done = rt.exec({
				"git",
				"diff",
				"--no-index",
				"--no-ext-diff",
				"--no-textconv",
				"--no-color",
				"-U10",
				"--",
				"/dev/null",
				name == "-" and "./-" or name,
			}, { cwd = checkout })
			assert(
				done.code == 0 or (done.code == 1 and done.stdout ~= ""),
				"orc pane review-begin: cannot diff " .. name .. ": " .. util.trim(done.stderr)
			)
			sections[#sections + 1] = "=== Untracked " .. codec.encode(name) .. " ===\n" .. done.stdout
		end
	end
	return table.concat(sections, "\n")
end

local function review_match(rt, path, review)
	local current, staged = fingerprint(rt, path)
	if current == review.baseline then
		return true
	end
	if review.tree and review.stagedFingerprint == staged then
		local accepted, deleted = review_delta.compare(rt, path, review.tree)
		if accepted and deleted and fingerprint(rt, path) == current then
			return true, "comments-only"
		end
	end
	return false
end

local function independent_review_hint(record)
	return "run no-comments on the current diff, then orc pane review-begin "
		.. worker_target_hint(record.task, record.path, "--review", "<new-file>", "[--prompt <file>]")
		.. " to create the package for independent review; read and accept its verdict, then run orc pane close "
		.. worker_target_hint(record.task, record.path, "--review", "<saved report>")
end

local function require_new_review_file(file, kind)
	local _, err, code = uv.fs_lstat(file)
	assert(
		code == "ENOENT",
		"orc pane review-begin: " .. kind .. " must be a new file: " .. (err or file)
	)
end

local function require_review_location(rt, checkout, file)
	local parent = util.fs.dirname(file)
	local resolved = uv.fs_realpath(parent)
	while not resolved do
		parent = util.fs.dirname(parent)
		resolved = uv.fs_realpath(parent)
	end
	local destination = resolved .. file:sub(#parent + 1)
	if util.fs.relpath(checkout, destination) then
		local ignored = rt.exec({ "git", "check-ignore", "-q", "--", destination }, { cwd = checkout })
		assert(
			ignored.code == 0,
			"orc pane review-begin: use a path outside the checkout or Git-ignored: " .. file
		)
	end
end

local function check_review_prompt(rt, path)
	local file = rt.abspath(path)
	local stat, stat_error = uv.fs_stat(file)
	local message = "orc pane review-begin: cannot read review prompt " .. file .. ": "
	assert(stat and stat.type == "file", message .. (stat_error or "expected a regular file"))
	local text, read_error = rt.read(file)
	assert(text, message .. tostring(read_error))
	local phrases = {
		"do not flag",
		"don't flag",
		"at most minor",
		"the plan chose",
		"not a defect",
		"don't treat",
	}
	for number, line in ipairs(util.split(text:lower(), "\n", { plain = true })) do
		for _, phrase in ipairs(phrases) do
			if line:find(phrase, 1, true) then
				error(
					("orc pane review-begin: %s line %d pre-judges findings with %q"):format(
						file,
						number,
						phrase
					),
					0
				)
			end
		end
	end
end

local function write_review_package(rt, file, contents)
	rt.mkdir(util.fs.dirname(file))
	local fd, open_error = uv.fs_open(file, "wx", 384)
	local message = "orc pane review-begin: cannot write package " .. file .. ": "
	assert(fd, message .. tostring(open_error))
	local ok, err = pcall(function()
		local offset = 0
		while offset < #contents do
			local written = assert(uv.fs_write(fd, contents:sub(offset + 1), offset))
			assert(written > 0, "file write made no progress")
			offset = offset + written
		end
		assert(uv.fs_fsync(fd))
	end)
	local closed, close_error = uv.fs_close(fd)
	if not ok or not closed then
		rt.remove(file)
		error(message .. tostring(err or close_error), 0)
	end
end

local function review_begin(rt, record, path, prompt)
	assert(record.state ~= "closed", "orc pane review-begin: worker is closed")
	assert(path and path ~= "", "orc pane review-begin: --review is required")
	local file = rt.abspath(path)
	local package = file .. ".diff"
	require_new_review_file(file, "report")
	require_new_review_file(package, "package")
	if prompt then
		check_review_prompt(rt, prompt)
	end
	local checkout = util.trim(git(rt, record.path, "rev-parse", "--show-toplevel"))
	checkout = uv.fs_realpath(checkout) or checkout
	require_review_location(rt, checkout, file)
	require_review_location(rt, checkout, package)
	local baseline, staged, status = fingerprint(rt, record.path)
	local contents = review_package(rt, record, checkout, status)
	local tree = review_delta.snapshot(rt, record.path)
	assert(
		fingerprint(rt, record.path) == baseline,
		"orc pane review-begin: checkout changed while packaging"
	)
	require_new_review_file(file, "report")
	write_review_package(rt, package, contents)
	local seconds, microseconds = uv.gettimeofday()
	record.reviewPin = {
		runId = record.runId,
		report = file,
		baseline = baseline,
		tree = tree,
		stagedFingerprint = staged,
		started = seconds + microseconds / 1000000,
	}
	local saved, err = pcall(save, rt, record, "review-pin")
	if not saved then
		rt.remove(package)
		error(err, 0)
	end
	return result(rt, 0, {
		status = "review-pinned",
		task = record.task,
		runId = record.runId,
		report = file,
		package = package,
	})
end

local function independent_review(rt, record, path)
	local pin = record.reviewPin
	assert(
		pin and pin.runId == record.runId,
		"orc pane close: no independent review pinned for the current run"
	)
	local file = rt.abspath(path)
	assert(
		file == pin.report,
		"orc pane close: review report differs from the pinned path " .. pin.report
	)
	local stat, err = uv.fs_lstat(file)
	assert(stat, "orc pane close: cannot read review report " .. file .. ": " .. tostring(err))
	assert(stat.type == "file", "orc pane close: review report must be a regular file")
	assert(
		stat.mtime.sec + stat.mtime.nsec / 1000000000 >= pin.started,
		"orc pane close: review report predates the pin"
	)
	local text, read_error = rt.read(file)
	assert(text, "orc pane close: cannot read review report " .. file .. ": " .. tostring(read_error))
	assert(text:find("%S"), "orc pane close: review report is empty: " .. file)
	local matched, delta = review_match(rt, record.path, pin)
	assert(matched, "orc pane close: checkout changed after review-begin")
	return {
		runId = pin.runId,
		report = pin.report,
		baseline = pin.baseline,
		tree = pin.tree,
		stagedFingerprint = pin.stagedFingerprint,
	},
		delta
end

-- Default target: the checkout's uncommitted diff, else its task branch against the base.
local function review_target(rt, record, values)
	if values.target then
		return values.target
	elseif values.skill == "ponytail-audit" then
		return "the whole repository"
	elseif git(rt, record.path, "status", "--porcelain", "--untracked-files=all") ~= "" then
		return "the uncommitted changes (staged, unstaged and untracked)"
	end
	local base = review_base(rt, record)
	if base then
		return "the branch diff `git diff " .. base .. "...HEAD`"
	end
	error(
		"orc pane review: "
			.. record.path
			.. " has no uncommitted changes or task commits; pass --target <range|paths> or --skill ponytail-audit",
		0
	)
end

local function review_body(rt, record, review)
	local call = record.kind == "claude" and "Use the Skill tool to run ponytail:" or "Run $"
	return "Review-only turn: for this run agents/reviewer.md replaces your "
		.. record.role
		.. " role and brief. Do not edit, create, delete or stage files; run no tests, builds, typechecks, linters or orc gate; use read-only commands only. orc compares the checkout before and after this run. "
		.. call
		.. review.skill
		.. " on "
		.. review.target
		.. ". If the skill is unavailable, end with Status: blocked. For .ts or .tsx changes, also check them against "
		.. rt.path(rt.root, "skills", "typescript-best-practices", "SKILL.md")
		.. ". When the diff adds or changes tests, also check them against "
		.. rt.path(rt.root, "skills", "test-discipline", "SKILL.md")
		.. ". For UI changes, also check their evidence against "
		.. rt.path(rt.root, "skills", "ui-verification", "SKILL.md")
		.. "."
end

local function launch_block(found, record)
	return found.host_id == record.hostId
		and found.label == record.launchLabel
		and found.flavor == TERMINAL_FLAVOR
		and found.creator_name == TERMINAL_CREATOR
end

local function process_name_matches(value, expected)
	return type(value) == "string" and util.fs.basename(value):lower() == expected
end

local function reconcile_launch(rt, client, record)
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
			and launch_block(candidate, record),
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
			and process_matches(rt, process, record, candidate.block_id),
		"orc pane: pending launch process does not match the worker and checkout"
	)
	verify_server(client, record)
	record.blockId = candidate.block_id
	record.windowId = type(candidate.window_id) == "string" and candidate.window_id or nil
	save(rt, record)
end

---@class orc.WorkerLayout
---@field layout 'grid'|'skipped'|'failed'
---@field layoutReason? string

---@param layout? orc.WorkerLayout
local function start_result(rt, record, layout)
	return result(
		rt,
		0,
		util.tbl_extend("force", {
			task = record.task,
			runId = record.runId,
			status = record.acknowledged and "started" or "unconfirmed",
			state = record.state,
			pane = record.blockId or rt.null,
			path = record.path,
		}, layout or {})
	)
end

---Hooks cannot call Rex, so REX_SESSION is compared only when the terminal sets it.
local function session_matches(rt, record)
	local session = rt.env.REX_SESSION
	return not session or session == "" or session == record.sessionId
end

---@param client orc.RexClient
---@param session string
---@return table
local function session_view(client, session)
	return client.call("session.view", { session_id = session }, session)
end

---@param rt orc.Runtime
---@param client orc.RexClient
---@param record orc.Worker
---@param new_block? string
---@param window? string Window containing both caller and worker before close.
---@return orc.WorkerLayout
local function tile(rt, client, record, new_block, window)
	local ok, layout = pcall(function()
		local cache = rt.env.XDG_CACHE_HOME or rt.path(assert(rt.env.HOME, "HOME is not set"), ".cache")
		local file = rt.path(cache, "orc", "rex-layout", codec.sha256(record.sessionId))
		return with_task_lock(rt, file, function()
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

-- Rex's create RPC alone can take ten seconds before reconciliation begins.
local function launch_deadline(rt, record)
	return rt.clock() + (record.launchLabel and 60000 or 5000)
end

local function start(rt, feature, task, values, file, servers)
	local transport = values.transport or "tui"
	assert(transport == "tui" or transport == "exec", "orc pane: transport must be tui or exec")
	assert(
		transport ~= "exec" or (values.kind or "codex") == "codex",
		"orc pane: exec transport requires --kind codex"
	)
	local previous = read_record(rt, file)
	if previous and previous.state ~= "closed" then
		assert(
			not values.risk or previous.risk == values.risk,
			"orc pane start: worker risk declaration cannot change"
		)
		local layout
		hinted(previous, function()
			assert(
				not legacy_pending_exec(previous),
				"orc pane: pending Exec launch predates the readiness handshake"
			)
			local client = client_for(rt, previous)
			local recovered
			if not previous.blockId and previous.launchLabel then
				reconcile_launch(rt, client, previous)
				recovered = previous.blockId
			end
			if previous.blockId then
				snapshot(rt, client, previous)
			end
			if recovered and (previous.here or (previous.here == nil and values.here)) then
				if rt.env.REX_BLOCK and session_matches(rt, previous) then
					layout = tile(rt, client, previous, recovered)
				else
					layout = { layout = "skipped", layoutReason = "no anchor in the worker's Rex session" }
				end
			end
		end)
		return start_result(rt, previous, layout)
	end
	local client = require("orc.rex").new(rt)
	local identity = client.identity()
	local session = require("orc.rex").session(rt, identity)
	local kind = values.kind or "codex"
	assert(kind == "claude" or kind == "codex", "orc pane: kind must be claude or codex")
	local role = values.role or "implementer"
	assert(role == "implementer" or role == "scoper", "orc pane: role must be implementer or scoper")
	local path = values.path
	assert(rt.exists(path), "orc pane: worktree does not exist")
	local brief = rt.abspath(values.brief)
	assert(rt.read(brief), "orc pane: cannot read brief")
	if values.precheck then
		local checked = rt.exec({ "sh", "-c", values.precheck }, { cwd = path })
		local signal = checked.signal or 0
		local exit_code = signal ~= 0 and 128 + signal or checked.code
		if exit_code ~= 0 then
			local lines =
				util.split((checked.stdout .. checked.stderr):gsub("\n$", ""), "\n", { plain = true })
			return result(rt, 0, {
				status = "precheck-failed",
				exitCode = exit_code,
				output = table.concat(util.list_slice(lines, math.max(1, #lines - 39)), "\n"),
			})
		end
	end
	local record = {
		feature = feature,
		task = task,
		path = path,
		root = main_root(rt, path),
		kind = kind,
		transport = transport,
		role = role,
		level = rt.env.ORC_LEVEL or "default",
		risk = values.risk,
		mcp = servers or {},
		sessionId = session,
		here = values.here == true,
		hostId = identity.host_id,
		instanceId = identity.instance_id,
		brief = brief,
	}
	assert(rt.env.REX_BLOCK, "orc pane: start needs a local Rex anchor")
	local_block(client, record, rt.env.REX_BLOCK)
	local creators = client.call("block_creator.list", {})
	local terminal
	for _, creator in ipairs(creators.creators or {}) do
		if creator.name == TERMINAL_CREATOR then
			assert(creator.host_id == record.hostId, "orc pane: terminal creator is remote")
			terminal = true
		end
	end
	assert(terminal, "orc pane: local terminal creator unavailable")
	new_run(rt, record)
	record.launchLabel = "orc:" .. record.runId .. ":" .. task:sub(1, 99)
	record.execHandshake = transport == "exec" or nil
	local launch = require("orc.providers").plan(rt, {
		kind = kind,
		role = role,
		transport = transport,
		mcp = record.mcp,
		cwd = path,
		workerFile = file,
		prompt = prompt_text(rt, record, "Your brief: " .. brief .. "."),
	})
	-- Already-installed hook copies still require REX_SESSION, which new Rex no longer exports.
	launch.env.REX_SESSION = session
	if record.execHandshake then
		launch.env.ORC_WORKER_RUN_ID = record.runId
	end
	require("orc.worktrees").ignore(rt, path)
	if values.here and role == "implementer" then
		assert(rt.env.REX_BLOCK, "orc pane: --here needs REX_BLOCK")
		for _, worker in ipairs(M.collect(rt, path)) do
			if worker.path == path and M.owns_checkout(worker) then
				local failed = worker.state == "error"
				local command = "orc pane close "
					.. worker_target_hint(worker.task, path, failed and "--no-review" or nil)
				if failed then
					command = command .. ". If the worker has stopped and its pane is gone, use --force."
				end
				error("orc pane: close the existing pair worker first. Run " .. command, 0)
			end
		end
	end
	save(rt, record, "new")
	local command, names = { "env" }, util.tbl_keys(launch.env)
	table.sort(names)
	for _, name in ipairs(names) do
		if launch.env[name] == false then
			util.list_extend(command, { "-u", name })
		end
	end
	for _, name in ipairs(names) do
		if launch.env[name] ~= false then
			command[#command + 1] = name .. "=" .. launch.env[name]
		end
	end
	if transport == "exec" then
		util.list_extend(command, { rt.path(rt.root, "bin", "orc"), "worker-run", file })
	else
		util.list_extend(command, launch.argv)
	end
	local layout = {
		block = {
			flavor = TERMINAL_FLAVOR,
			label = record.launchLabel,
			options = {
				shell = "none",
				login = false,
				cwd = path,
				command = command,
				exit = { on_completion = false },
			},
		},
	}
	local method, request =
		"session.new_window",
		{ window_label = "orc:" .. feature .. "/" .. task, layout = layout, focus = false }
	if values.here then
		method, request =
			"session.new_split", {
				anchor_id = rt.env.REX_BLOCK,
				direction = "horizontal",
				side = "after",
				layout = layout,
				focus = false,
			}
	end
	local ok, created = pcall(client.call, method, request, record.sessionId)
	hinted(record, function()
		client = client_for(rt, record)
		if
			ok
			and type(created.block_ids) == "table"
			and #created.block_ids == 1
			and type(created.block_ids[1]) == "string"
			and created.block_ids[1] ~= ""
		then
			local block = local_block(client, record, created.block_ids[1])
			assert(
				launch_block(block, record),
				"orc pane: create reply does not identify the launched terminal"
			)
			record.blockId, record.windowId = created.block_ids[1], created.window_id
			save(rt, record)
		else
			local recovered, reason = pcall(reconcile_launch, rt, client, record)
			if not recovered then
				error(
					(ok and "rex: creation returned no single block ID" or tostring(created))
						.. "; "
						.. tostring(reason),
					0
				)
			end
		end
		snapshot(rt, client, record)
	end)
	local grid = record.here and tile(rt, client, record, record.blockId) or nil
	return start_result(rt, record, grid)
end

---@param review? {skill:string,target:string,baseline?:string,tree?:string,stagedFingerprint?:string}
local function follow_up(rt, record, values, review)
	-- shortcut: exec resume needs a new owned block; add it when follow-ups are required.
	assert(
		record.transport ~= "exec",
		"orc pane: exec follow-ups are not supported; close and start a new worker, or use --transport tui"
	)
	local client = client_for(rt, record)
	snapshot(rt, client, record)
	local queue = values.queue
		and record.nativeState == "working"
		and (record.hookState == "working" or record.hookState == "idle")
	if not record.acknowledged or not (record.inputReady or queue) then
		return result(
			rt,
			0,
			{ status = "not-sent", task = record.task, state = record.state, runId = record.runId }
		)
	end
	local process = client.block(record.sessionId, record.blockId, "process")
	assert(
		process_matches(rt, process, record)
			and input_owner_matches(process, record.nativeOwner, record.kind),
		"orc pane: worker process changed; refusing terminal input"
	)
	local body = "Follow-up: " .. tostring(values.text)
	if review then
		body = review_body(rt, record, review)
		-- Baseline after readiness so it is the state the reviewer starts from.
		review.baseline, review.stagedFingerprint = fingerprint(rt, record.path)
		review.tree = review_delta.snapshot(rt, record.path)
	elseif values.file then
		local file = rt.abspath(values.file)
		assert(rt.read(file), "orc pane: cannot read follow-up file")
		body = "Follow-up: Read and act on " .. file .. "."
	end
	local authorization =
		{ runId = record.runId, eventRevision = record.eventRevision, owner = record.nativeOwner }
	local authorized_hook = record.hookState
	new_run(rt, record)
	record.review = review
	record.queued = queue or nil
	record._authorizedHook = authorized_hook
	save(rt, record, "new")
	local text = prompt_text(rt, record, body)
	local sent, err = pcall(function()
		client.call(
			"block.event",
			{ block_id = record.blockId, event = { type = "paste", payload = { text = text } } },
			record.sessionId
		)
		client_for(rt, record)
		local current_process = client.block(record.sessionId, record.blockId, "process")
		assert(process_matches(rt, current_process, record), "orc pane: process changed after paste")
		local current_status = client.block(record.sessionId, record.blockId, "program_status")
		local ready = false
		for _, entry in ipairs(current_status.records or {}) do
			local app = entry.effective_app or entry.app or ""
			if
				(entry.id == nil or entry.id == rt.null)
				and app:find(record.kind, 1, true)
				and (
					queue and entry.state == "working"
					or not queue and (entry.state == "idle" or entry.state == "done")
				)
			then
				ready = input_owner_matches(current_process, entry.owner, record.kind)
					and entry.owner.pid == authorization.owner.pid
					and entry.owner.name == authorization.owner.name
			end
		end
		assert(ready, "orc pane: native readiness changed after paste; Enter was not sent")
		local durable = assert(
			read_record(rt, record_path(rt, record.root, record.task, record.path)),
			"orc pane: run disappeared after paste"
		)
		assert(
			durable.runId == record.runId
				and durable.previousRunId == authorization.runId
				and durable.eventRevision == authorization.eventRevision
				and durable.hookState == "pending"
				and not durable.acknowledged,
			"orc pane: hook authorization changed after paste; Enter was not sent"
		)
		client.block(
			record.sessionId,
			record.blockId,
			"write",
			{ data = queue and record.kind == "codex" and "\t" or "\r" }
		)
	end)
	if not sent then
		record.deliveryError = "terminal write was not confirmed"
		save(rt, record, "snapshot")
	end
	local answer = {
		status = queue and sent and "queued" or "unconfirmed",
		task = record.task,
		state = record.state,
		runId = record.runId,
		sent = sent,
		queued = (queue and sent) == true,
		message = sent and "Awaiting UserPromptSubmit acknowledgment" or tostring(err),
	}
	if review then
		answer.mode, answer.skill, answer.target = "review", review.skill, review.target
	end
	return result(rt, 0, answer)
end

local function review_run(rt, record, values)
	assert(
		not (values.text or values.file),
		"orc pane review: the prompt is generated; --text and --file do not apply"
	)
	assert(not values.target or util.trim(values.target) ~= "", "orc pane review: --target is empty")
	values.skill = values.skill or "ponytail-review"
	assert(
		review_skills[values.skill],
		"orc pane review: --skill must be ponytail-review or ponytail-audit"
	)
	return follow_up(
		rt,
		record,
		values,
		{ skill = values.skill, target = review_target(rt, record, values) }
	)
end

local PAUSE_WAIT_MS = 10000

-- Esc interrupts a TUI turn without a Stop hook, so record the ended turn explicitly;
-- a later `pane prompt` then resumes it as a normal follow-up run.
local function pause(rt, record)
	assert(record.transport ~= "exec", "orc pane: exec workers cannot be paused; close them instead")
	assert(record.state ~= "closed", "orc pane: worker is closed")
	local client = client_for(rt, record)
	snapshot(rt, client, record)
	local function answer(status)
		return result(
			rt,
			0,
			{ status = status, task = record.task, state = record.state, runId = record.runId }
		)
	end
	local function idle()
		return record.nativeState == "idle" or record.nativeState == "done"
	end
	-- Never dismiss a permission or user-action dialog on the user's behalf.
	local function blocked()
		return record.hookState == "blocked" or record.blockedKind ~= nil
	end
	if blocked() or not (idle() or record.nativeState == "working") then
		return answer("not-paused")
	end
	local process = client.block(record.sessionId, record.blockId, "process")
	assert(
		process_matches(rt, process, record)
			and input_owner_matches(process, record.nativeOwner, record.kind),
		"orc pane: worker process changed; refusing terminal input"
	)
	if not idle() then
		client.block(record.sessionId, record.blockId, "write", { data = "\27" })
		local deadline = rt.clock() + PAUSE_WAIT_MS
		repeat
			rt.sleep(250)
			snapshot(rt, client, record)
		until idle() or blocked() or rt.clock() >= deadline
		if blocked() or not idle() then
			return answer("not-paused")
		end
	end
	record.hookState = "idle"
	save(rt, record, "event")
	snapshot(rt, client, record)
	return answer(record.hookState == "idle" and "paused" or "not-paused")
end

---Run the owned Codex exec child from its Rex block; used by the hidden worker-run command.
---New launches publish their run, block and PID before waiting for the durable Rex block binding.
---Runner metadata shares the hook/snapshot state lock and cannot update a different run.
---@param rt orc.Runtime
---@param file string Absolute durable worker record path.
---@return table result Child exit status and diagnostics; progress is streamed to stdout.
function M.worker_run(rt, file)
	local record = assert(read_record(rt, file), "orc worker: missing record")
	local run_id = record.runId
	assert(
		record.transport == "exec" and not record.execFinished,
		"orc worker: expected an unfinished exec worker"
	)
	assert(
		file == record_path(rt, record.root, record.task, record.path)
			and rt.env.ORC_WORKER_FILE == file,
		"orc worker: record path mismatch"
	)
	local block, pid = rt.env.REX_BLOCK, uv.os_getpid()
	assert(
		session_matches(rt, record)
			and block
			and block ~= ""
			and (not record.blockId or record.blockId == block),
		"orc worker: Rex block identity mismatch"
	)
	if record.execHandshake or rt.env.ORC_WORKER_RUN_ID then
		assert(rt.env.ORC_WORKER_RUN_ID == run_id, "orc worker: launch run identity mismatch")
		assert(uv.fs_realpath(rt.cwd) == record.path, "orc worker: launch checkout mismatch")
	end
	local deadline = launch_deadline(rt, record)
	local lock = exec_lock(file, run_id)
	assert(rt.mkdir_lock(lock), "orc worker: exec runner already active")
	local ok, response = pcall(function()
		record = assert(read_record(rt, file), "orc worker: missing record")
		assert(record.runId == run_id, "orc worker: current run changed during launch")
		assert(not record.execFinished, "orc worker: expected an unfinished exec worker")
		assert(
			record.state ~= "closed" and (not record.blockId or record.blockId == block),
			"orc worker: Rex block identity mismatch"
		)
		if record.execHandshake then
			---@type {runId:string,blockId:string,pid:integer}
			local readiness = { runId = run_id, blockId = block, pid = pid }
			rt.write(rt.path(lock, "ready.json"), rt.encode(readiness))
		end
		while not record.blockId and record.state ~= "closed" and rt.clock() < deadline do
			rt.sleep(25)
			record = assert(read_record(rt, file), "orc worker: missing record")
			assert(record.runId == run_id, "orc worker: current run changed during launch")
		end
		assert(
			record.state ~= "closed" and record.blockId == block,
			"orc worker: Rex block identity mismatch"
		)
		assert(
			not record.execHandshake or not record.process or record.process.pid == pid,
			"orc worker: Rex child PID mismatch"
		)
		local launch = require("orc.providers").plan(rt, {
			kind = record.kind,
			role = record.role,
			cwd = record.path,
			transport = "exec",
			mcp = record.mcp,
			workerFile = file,
			prompt = prompt_text(rt, record, "Your brief: " .. record.brief .. "."),
		})
		return require("orc.exec_worker").run(
			rt,
			launch,
			rt.path(record.path, ".orc", "runs", run_id .. ".jsonl"),
			function(fields)
				save(rt, record, "exec", fields)
			end
		)
	end)
	rt.remove(lock)
	assert(ok, response)
	return response
end

-- Missing or failing hooks can leave a prompt unacknowledged.
local UNACKNOWLEDGED_WAIT_MS = 60000
local UNACKNOWLEDGED_HINT = "Worker prompt was not acknowledged."
	.. " If needed, trust orc hooks in Codex (/hooks) or Claude."
	.. " Check the pane for 'Hook failed' messages."
	.. " Answer any dialog in the pane, then run orc pane wait again to restart the acknowledgment window."
-- Pane workers never resume on their own after a turn ends without a report.
local NO_REPORT_GRACE_MS = 300000
local STALLED_TRANSCRIPT_SECONDS = 30 * 60
local NO_REPORT_HINT =
	"the worker stayed idle without a report for this run; inspect the pane, then send orc pane prompt"
local WAIT_FAILED_HINT =
	"read stderr and fix its cause, then rerun the same orc pane wait; if Rex restarted or the worker pane is gone, run orc pane close <task> --path <worktree> --force"

local function wait_for(rt, record, timeout, until_report)
	if record.state == "closed" then
		return result(rt, 0, {
			task = record.task,
			runId = record.runId,
			state = "closed",
			report = rt.null,
			evidence = false,
		})
	end
	assert(record.blockId, "orc pane: launch has no confirmed owned block")
	local client = client_for(rt, record)
	local changed, connected = true, false
	local stream, generation = nil, 0
	local function close_stream()
		generation = generation + 1
		if stream then
			stream.stop()
			while stream.running() do
				rt.sleep(10)
			end
			stream = nil
		end
	end
	local function connect()
		local current = generation
		changed, connected = true, true
		stream = client.watch(record.sessionId, function()
			if generation == current then
				changed = true
			end
		end, function()
			if generation == current then
				connected = false
				changed = true
			end
		end)
	end
	local started = rt.clock()
	local deadline = started + timeout
	local last_snapshot = started
	local ended_since
	local file = record_path(rt, record.root, record.task, record.path)
	-- A follow-up (queued or not) replaces the run on this record; keep waiting for the newest.
	-- acknowledged: a replaced run's report is identified by its Run line, not by the hook.
	local run, followed = { runId = record.runId, report = record.report, acknowledged = true }, {}
	local ok, answer = pcall(function()
		connect()
		repeat
			local disk =
				assert(read_record(rt, file), "orc pane: worker record disappeared while waiting")
			if disk.runId ~= run.runId then
				followed[#followed + 1] = run
				run = { runId = disk.runId, report = disk.report, acknowledged = true }
				started, ended_since, changed = rt.clock(), nil, true
			end
			record = disk
			if record.state == "closed" then
				return {
					task = record.task,
					runId = record.runId,
					state = "closed",
					report = rt.null,
					evidence = false,
				}
			end
			local terminal_state = record.transport == "exec"
				and record.execFinished
				and exec_terminal_state(record)
			if terminal_state or changed or not connected or rt.clock() - last_snapshot >= 5000 then
				changed = false
				local evidence
				if terminal_state then
					record.state = terminal_state
					evidence = report(rt, record)
				else
					client_for(rt, record)
					evidence = snapshot(rt, client, record)
				end
				last_snapshot = rt.clock()
				if record.state == "turn-ended-no-report" then
					ended_since = ended_since or last_snapshot
				else
					ended_since = nil
				end
				---@type uv.fs_stat.result|false|nil
				local transcript_stat = (record.transport == nil or record.transport == "tui")
					and record.hookState == "working"
					and record.transcript
					and uv.fs_access(record.transcript, "R")
					and uv.fs_stat(record.transcript)
				if transcript_stat and transcript_stat.type ~= "file" then
					transcript_stat = nil
				end
				if record.runId ~= run.runId then
					changed = true -- replaced during this snapshot; the next pass follows it
				elseif
					(until_report and evidence)
					or (record.state == "blocked" and (not until_report or record.blockedKind ~= nil))
					or (record.state == "turn-ended-no-report" and (not until_report or last_snapshot - ended_since >= NO_REPORT_GRACE_MS))
					or record.state == "closed"
					or record.state == "error"
					or record.state == "rate-limited"
					or record.state == "exited"
					or (
						record.transport ~= "exec"
						and evidence
						and (record.state == "idle" or record.state == "done")
					)
				then
					local answer = {
						task = record.task,
						runId = record.runId,
						state = record.state,
						report = evidence and record.report or rt.null,
						evidence = evidence,
						status = record.reportStatus or rt.null,
					}
					-- The worker may still be ending its turn; the result carries the next step.
					local done = evidence and record.reportStatus == "done"
					local target = worker_target_hint(record.task, record.path)
					local next_command
					if record.review then
						-- Detection, not prevention: the worker keeps its write tools during a review.
						local fingerprinted, now = pcall(fingerprint, rt, record.path)
						answer.mode = "review"
						answer.readOnly = fingerprinted and now == record.review.baseline
						if not answer.readOnly then
							answer.violation = "checkout changed during review run "
								.. record.runId
								.. "; inspect git status and git diff in "
								.. record.path
								.. (fingerprinted and "" or ": " .. tostring(now))
						elseif done then
							next_command = "close"
							answer.next = "after accepting the review verdict: orc pane close "
								.. target
								.. "; send findings as one orc pane prompt follow-up instead"
						end
					elseif
						done
						and reviewable(record)
						and record.state ~= "exited"
						and record.state ~= "error"
					then
						next_command = "review"
						answer.next = "after reading the report, inspecting the diff, running checks and no-comments once the worker is idle: orc pane review "
							.. target
							.. "; or "
							.. independent_review_hint(record)
						if validation_eligible(record) then
							answer.validationEligible = true
						end
					elseif done then
						next_command = "close"
						answer.next = "after accepting the report: orc pane close " .. target
					end
					if next_command then
						answer.nextArgv = util.list_extend(
							{ "orc", "pane", next_command },
							worker_target_args(record.task, record.path)
						)
					end
					if evidence and record.reportStatus == "needs-context" and not answer.violation then
						if
							record.transport == "exec"
							or record.state == "exited"
							or record.state == "error"
							or record.state == "rate-limited"
						then
							answer.next = "include the answers in the brief for a new TUI worker"
						else
							answer.next = "send answers to the same worker: orc pane prompt "
								.. worker_target_hint(record.task, record.path, "--file", "<answer>")
						end
					end
					if record.state == "rate-limited" then
						answer.hint =
							"close this worker and restart the same brief and worktree with --kind claude --transport tui"
					elseif until_report and record.state == "turn-ended-no-report" then
						answer.hint = NO_REPORT_HINT
					end
					return answer
				elseif
					transcript_stat
					and os.time() - transcript_stat.mtime.sec >= STALLED_TRANSCRIPT_SECONDS
				then
					return {
						task = record.task,
						runId = record.runId,
						state = "stalled",
						report = rt.null,
						evidence = false,
						transcript = record.transcript,
						hint = "worker transcript unchanged for 30+ minutes while working; check the pane for a running child process (a long test); if none, close with orc pane close "
							.. worker_target_hint(record.task, record.path, "--no-review")
							.. ", record why in the task log, then review and validate the diff yourself or restart the same brief",
					}
				end
			end
			if record.queued and record.nativeState ~= "idle" and record.nativeState ~= "done" then
				started = rt.clock() -- a queued prompt needs evidence that the running turn ended
			end
			if
				record.runId == run.runId
				and not record.acknowledged
				and rt.clock() - started > UNACKNOWLEDGED_WAIT_MS
			then
				return {
					task = record.task,
					runId = record.runId,
					state = "unacknowledged",
					report = rt.null,
					evidence = false,
					hint = UNACKNOWLEDGED_HINT,
				}
			end
			local reconnected = false
			if not connected and rt.clock() < deadline then
				close_stream()
				if rt.clock() < deadline then
					connect()
					reconnected = connected
				end
			end
			local remaining = deadline - rt.clock()
			if not reconnected and remaining > 0 then
				rt.sleep(math.min(250, remaining))
			end
		until rt.clock() >= deadline
		return {
			task = record.task,
			runId = record.runId,
			state = "timeout",
			report = rt.null,
			evidence = false,
			hint = not record.acknowledged and UNACKNOWLEDGED_HINT or nil,
		}
	end)
	close_stream()
	if not ok then
		error(answer, 0)
	end
	if #followed > 0 then
		answer.previousRuns = {}
		for _, entry in ipairs(followed) do
			local found = report(rt, entry)
			answer.previousRuns[#answer.previousRuns + 1] = {
				runId = entry.runId,
				report = found and entry.report or rt.null,
				status = entry.reportStatus or rt.null,
			}
		end
	end
	return result(rt, 0, answer)
end

local function unreviewed(rt, record)
	local last = record.reviewed
	if
		not (last and last.report)
		and record.review
		and report(rt, record)
		and record.reportStatus == "done"
	then
		last = {
			runId = record.runId,
			baseline = record.review.baseline,
			tree = record.review.tree,
			stagedFingerprint = record.review.stagedFingerprint,
		}
	end
	if last then
		local matched, delta = review_match(rt, record.path, last)
		if matched then
			record.reviewed = last
			return nil, delta
		end
	end
	return "orc pane close: "
		.. (last and "the checkout changed after " .. (last.report and "saved review " .. last.report or "self-review run " .. last.runId) or "no done self-review for this implementer")
		.. "; run no-comments on the current diff, then orc pane review "
		.. worker_target_hint(record.task, record.path)
		.. " and wait for it, then close; or "
		.. independent_review_hint(record)
		.. "; pass --no-review only for an abandoned, stalled or failed task, an unavailable review skill, or a non-risky fix round the orchestrator verified (record why in the task log)"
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
	if not anchor or anchor == "" or not session_matches(rt, record) then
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

---@return string? refusal Why the worker still needs a review.
---@return {client:orc.RexClient, window?:string, outcome?:orc.WorkerLayout}? layout
local function close_owned(rt, record, authorize, validated)
	local client = client_for(rt, record)
	assert(record.blockId, "orc pane: run has no confirmed owned block")
	local process = client.block(record.sessionId, record.blockId, "process")
	local exited = type(process.last_exit) == "table"
	assert(
		(exited and type(process.child) ~= "table") or process_matches(rt, process, record),
		"orc pane: process changed; refusing to close block"
	)
	verify_server(client, record)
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

local function validation_ready(rt, record)
	if record.state == "closed" or not record.blockId then
		return false
	end
	local client = client_for(rt, record)
	if not (snapshot(rt, client, record) and record.inputReady and record.reportStatus == "done") then
		return false
	end
	verify_server(client, record)
	return true
end

local function validate(rt, record, check)
	assert(
		validation_eligible(record),
		"orc pane validate: requires a non-risky Single TUI implementer without a current review"
	)
	record.validation = nil
	save(rt, record, "validation")
	assert(
		validation_ready(rt, record),
		"orc pane validate: requires an acknowledged done report and an idle owned worker"
	)
	local run, revision, baseline = record.runId, record.eventRevision, fingerprint(rt, record.path)
	local checked = rt.exec({ "sh", "-c", check }, { cwd = record.path })
	local output =
		util.split((checked.stdout .. checked.stderr):gsub("\n$", ""), "\n", { plain = true })
	local answer = {
		status = "validation-failed",
		task = record.task,
		runId = run,
		exitCode = checked.code,
		output = table.concat(util.list_slice(output, math.max(1, #output - 39)), "\n"),
	}
	if checked.code ~= 0 or checked.signal ~= 0 then
		return result(rt, 1, answer)
	end
	assert(
		validation_ready(rt, record)
			and record.runId == run
			and record.eventRevision == revision
			and fingerprint(rt, record.path) == baseline,
		"orc pane validate: worker or checkout changed during check"
	)
	record.validation = { runId = run, baseline = baseline, eventRevision = revision }
	save(rt, record, "validation")
	answer.status = "validated"
	return result(rt, 0, answer)
end

local function validation_state_matches(rt, record)
	local latest = read_record(rt, record_path(rt, record.root, record.task, record.path))
	return latest
		and latest.runId == record.runId
		and latest.sessionId == record.sessionId
		and latest.blockId == record.blockId
		and latest.hostId == record.hostId
		and latest.instanceId == record.instanceId
		and latest.eventRevision == record.eventRevision
		and latest.acknowledged
		and latest.hookState == "idle"
		and (latest.state == "idle" or latest.state == "done")
end

local function close(rt, record, force, no_review, review, validated)
	local accepted, review_delta_kind
	local function authorize(skip_self_review)
		if validated then
			local proof = record.validation
			if
				not (
					validation_eligible(record)
					and proof
					and validation_ready(rt, record)
					and proof.runId == record.runId
					and proof.eventRevision == record.eventRevision
					and fingerprint(rt, record.path) == proof.baseline
					and validation_state_matches(rt, record)
				)
			then
				return "orc pane close: no current validation for this worker; inspect the diff and rerun pane validate or review it"
			end
		elseif review then
			local checked, value, delta = pcall(independent_review, rt, record, review)
			if not checked then
				return tostring(value) .. "; " .. independent_review_hint(record)
			end
			accepted, review_delta_kind = value, delta
		elseif not (skip_self_review or no_review) and reviewable(record) then
			-- Keep review failures out of hinted's local-only recovery path.
			local checked, refusal, delta = pcall(unreviewed, rt, record)
			if not checked then
				return "orc pane close: cannot compare the checkout with its review: "
					.. tostring(refusal)
					.. "; inspect git status in "
					.. record.path
					.. ", or pass --no-review"
			end
			review_delta_kind = delta
			return refusal
		end
	end
	local already_closed = record.state == "closed"
	local refusal, layout
	if force or already_closed then
		refusal = authorize(true)
	else
		refusal, layout = hinted(record, close_owned, rt, record, authorize, validated)
	end
	if refusal then
		return result(
			rt,
			1,
			{ status = "not-reviewed", task = record.task, runId = record.runId, stderr = refusal }
		)
	end
	if not already_closed then
		if accepted then
			record.reviewed = accepted
		end
		record.state = "closed"
		save(rt, record)
		-- Best effort: the allowlisted MCP config can carry credentials.
		local file = record_path(rt, record.root, record.task, record.path)
		pcall(rt.remove, (file:gsub("%.json$", "")) .. ".mcp.json")
	end
	local outcome = layout and (layout.outcome or tile(rt, layout.client, record, nil, layout.window))
	return result(
		rt,
		0,
		util.tbl_extend("force", {
			status = "closed",
			task = record.task,
			pane = record.blockId or rt.null,
			reviewDelta = review_delta_kind,
			validation = validated and "validated" or nil,
		}, outcome or {})
	)
end

---Read worker records, including pair-mode workers that have no plan task.
---@param rt orc.Runtime
---@param cwd? string
---@param opts? {durable_only?: boolean} Set durable_only to read recorded states without querying Rex.
---@return orc.Worker[]
---@return string[] skipped Paths with mismatched or missing record identities.
function M.collect(rt, cwd, opts)
	local root = main_root(rt, cwd or rt.cwd)
	local dir, workers, skipped = rt.path(root, ".orc", "workers"), {}, {}
	local refresh = not (opts and opts.durable_only)
	for _, name in ipairs(rt.list(dir)) do
		if name:match("^[%x]+%.json$") then
			local file = rt.path(dir, name)
			local record = read_record(rt, file)
			if
				record
				and record.root == root
				and record_path(rt, root, record.task, record.path) == file
			then
				if refresh and record.state ~= "closed" and record.blockId then
					local ok, err = pcall(function()
						snapshot(rt, client_for(rt, record), record)
					end)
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

---Acknowledge only matching worker hook events; a queued terminal write is not delivery.
---@param rt orc.Runtime
---@param input table|string Harness hook payload.
---@return table result Quiet hook result; invalid worker identity is an error.
function M.event(rt, input)
	if
		(rt.env.ORC_ROLE ~= "implementer" and rt.env.ORC_ROLE ~= "scoper")
		or not rt.env.ORC_WORKER_FILE
	then
		return { code = 0, out = "", err = "" }
	end
	if type(input) == "string" then
		input = rt.decode(input)
	end
	assert(type(input) == "table", "orc worker: invalid hook input")
	local record = assert(read_record(rt, rt.env.ORC_WORKER_FILE), "orc worker: missing record")
	local deadline = launch_deadline(rt, record)
	while not record.blockId and record.state ~= "closed" and rt.clock() < deadline do
		rt.sleep(25)
		record = assert(read_record(rt, rt.env.ORC_WORKER_FILE), "orc worker: missing record")
	end
	assert(
		rt.env.ORC_WORKER_FILE == record_path(rt, record.root, record.task, record.path),
		"orc worker: record path mismatch"
	)
	assert(
		type(record.blockId) == "string"
			and session_matches(rt, record)
			and rt.env.REX_BLOCK == record.blockId,
		"orc worker: Rex block identity mismatch"
	)
	if record.state == "closed" then
		return { code = 0, out = "", err = "" }
	end
	local event = input.hook_event_name
	record.inputReady = false
	if event == "UserPromptSubmit" then
		if type(input.transcript_path) == "string" and input.transcript_path ~= "" then
			record.transcript = input.transcript_path
		end
		local marker = type(input.prompt) == "string"
			and input.prompt:gsub("^%s*<pasted_content[^>]*>%s*", "", 1):match("^%[orc%-run:([%w%-]+)%]")
		if marker == record.runId then
			record.acknowledged = true
		end
		record.state, record.hookState = "working", "working"
	elseif event == "PermissionRequest" then
		record.state, record.hookState = "blocked", "blocked"
	elseif event == "PostToolUse" and record.hookState == "blocked" then
		record.state, record.hookState = "working", "working"
	elseif event == "Stop" then
		-- Until a queued run is acknowledged, Stop ends the previous run's turn: keep only its report.
		local run, file = record.runId, record.report
		if not record.acknowledged then
			run, file = record.previousRunId, record.previousReport
		end
		local message = input.last_assistant_message
		if
			file
			and not rt.exists(file)
			and type(message) == "string"
			and M.parse_report(message).run == run
		then
			rt.write(file, message)
		end
		if not record.acknowledged then
			return { code = 0, out = "", err = "" }
		end
		record.state, record.hookState = "idle", "idle"
		report(rt, record)
	else
		return { code = 0, out = "", err = "" }
	end
	save(rt, record, "event")
	return { code = 0, out = "", err = "" }
end

local function prune(rt, path)
	local closed, skipped = {}, {}
	for _, worker in ipairs(M.collect(rt, path)) do
		if worker.state ~= "closed" then
			local file = record_path(rt, worker.root, worker.task, worker.path)
			local layout, layout_reason
			local ok, reason = pcall(with_task_lock, rt, file, function()
				worker = assert(read_record(rt, file), "orc pane: worker not found")
				local evidence = snapshot(rt, client_for(rt, worker), worker)
				local completed = (worker.state == "idle" or worker.state == "done")
					and worker.reportStatus == "done"
					and evidence
				if worker.state ~= "exited" and not completed then
					return "worker has no completed report or successful exit"
				end
				local closed = close(rt, worker, false)
				if closed.code ~= 0 then
					return closed.result.stderr
				end
				layout, layout_reason = closed.result.layout, closed.result.layoutReason
			end)
			if ok and not reason then
				closed[#closed + 1] = {
					task = worker.task,
					pane = worker.blockId or rt.null,
					layout = layout,
					layoutReason = layout_reason,
				}
			else
				skipped[#skipped + 1] =
					{ task = worker.task, state = worker.state, reason = tostring(reason) }
			end
		end
	end
	return result(rt, 0, { status = "pruned", closed = closed, skipped = skipped })
end

---Manage workers, targeted validation, and independent reviews with machine-readable output.
---@param rt orc.Runtime
---@param argv string[]
---@return table result Exit code, JSON stdout and diagnostics.
function M.run(rt, argv)
	local ok, response = xpcall(function()
		local command = argv[1]
		local values, pos = require("orc.args").parse(util.list_slice(argv, 2), {
			path = "string",
			brief = "string",
			kind = "string",
			transport = "string",
			role = "string",
			here = "boolean",
			["allow-subdir"] = "boolean",
			precheck = "string",
			mcp = "string",
			queue = "boolean",
			["until"] = "string",
			timeout = "string",
			text = "string",
			file = "string",
			force = "boolean",
			["no-review"] = "boolean",
			review = "string",
			prompt = "string",
			skill = "string",
			target = "string",
			risk = "string",
			check = "string",
			validated = "boolean",
		})
		assert(
			not values.risk
				or (command == "start" and (values.risk == "non-risky" or values.risk == "risky")),
			"orc pane: --risk must be non-risky or risky and only applies to start"
		)
		local check = values.check
		assert(
			(command == "validate" and type(check) == "string" and util.trim(check) ~= "")
				or (command ~= "validate" and not check),
			"orc pane validate: supply --check <command>"
		)
		assert(
			not values.validated
				or (command == "close" and not (values.review or values["no-review"] or values.force)),
			"orc pane: --validated applies to close and cannot be combined with --review, --no-review or --force"
		)
		local role = rt.env.ORC_ROLE
		assert(
			not (command == "validate" or values.validated)
				or (not rt.env.ORC_WORKER_FILE and (role == nil or role == "" or role == "main")),
			"orc pane: validation is an orchestrator operation"
		)
		assert(not values.force or command == "close", "orc pane: --force only applies to close")
		assert(
			not values.review or command == "close" or command == "review-begin",
			"orc pane: --review only applies to close and review-begin"
		)
		assert(
			not values.prompt or command == "review-begin",
			"orc pane: --prompt only applies to review-begin"
		)
		assert(
			not (values.review and values["no-review"]),
			"orc pane: --review and --no-review are mutually exclusive"
		)
		assert(
			not values["no-review"] or command == "close",
			"orc pane: --no-review only applies to close"
		)
		assert(not values.queue or command == "prompt", "orc pane: --queue only applies to prompt")
		assert(
			not (values.skill or values.target) or command == "review",
			"orc pane: --skill and --target only apply to review"
		)
		assert(
			not values["until"] or (command == "wait" and values["until"] == "report"),
			"orc pane: --until must be report and only applies to wait"
		)
		assert(
			not (values.precheck or values["allow-subdir"]) or command == "start",
			"orc pane: --precheck and --allow-subdir only apply to start"
		)
		assert(
			not values.transport or command == "start",
			"orc pane: --transport only applies to start"
		)
		assert(not values.mcp or command == "start", "orc pane: --mcp only applies to start")
		local mcp = values.mcp --[[@as string?]]
		local servers
		if mcp then
			local names = {}
			for _, name in ipairs(util.split(mcp, ",", { trimempty = true })) do
				name = util.trim(name)
				-- Claude allows display names such as "Framelink MCP for Figma".
				assert(name:match("^[%w_.:-][%w_.: -]*$"), "orc pane: invalid MCP server name " .. name)
				names[name] = true
			end
			servers = util.tbl_keys(names)
			table.sort(servers)
		end
		local raw_path = values.path --[[@as string?]]
		assert(raw_path and raw_path ~= "", "orc pane: --path is required")
		local path = rt.abspath(raw_path)
		path = uv.fs_realpath(path) or path
		values.path = path
		if command == "prune" then
			assert(#pos == 0 and util.tbl_count(values) == 1, "usage: orc pane prune --path <dir>")
			return prune(rt, path)
		end
		local task = command == "start" and pos[2] or pos[1]
		assert(task and task:match("^[%w_.%-]+$") and not task:match("^%.+$"), "orc pane: invalid task")
		assert(
			(command == "start" and #pos == 2 and values.brief) or (command ~= "start" and #pos == 1),
			"orc pane: invalid arguments"
		)
		local root = main_root(rt, path)
		if command == "start" then
			local checkout =
				assert(require("orc.worktrees").checkout(rt, path), "orc pane: not a git checkout")
			assert(
				values["allow-subdir"] or path == (uv.fs_realpath(checkout) or checkout),
				"orc pane: --path must be checkout toplevel "
					.. checkout
					.. "; use --allow-subdir to override"
			)
		end
		local file = record_path(rt, root, task, path)
		if command == "wait" then
			local record = assert(read_record(rt, file), "orc pane: worker not found")
			local timeout = tonumber(values.timeout or "1800000")
			assert(timeout and timeout >= 0, "orc pane: invalid timeout")
			return wait_for(rt, record, timeout, values["until"] == "report")
		end
		return with_task_lock(rt, file, function()
			if command == "start" then
				assert(
					pos[1]:match("^[%w_.%-]+$") and not pos[1]:match("^%.+$"),
					"orc pane: invalid feature"
				)
				return start(rt, pos[1], task, values, file, servers)
			end
			local record = assert(read_record(rt, file), "orc pane: worker not found")
			if command == "prompt" then
				assert((values.text ~= nil) ~= (values.file ~= nil), "orc pane: supply --text or --file")
				return follow_up(rt, record, values)
			elseif command == "review" then
				return review_run(rt, record, values)
			elseif command == "review-begin" then
				assert(
					util.tbl_count(values) == (values.prompt and 3 or 2) and values.review,
					"usage: orc pane review-begin <task> --path <dir> --review <new-file> [--prompt <file>]"
				)
				return review_begin(rt, record, values.review, values.prompt)
			elseif command == "pause" then
				return pause(rt, record)
			elseif command == "validate" then
				return validate(rt, record, check)
			elseif command == "close" then
				return close(rt, record, values.force, values["no-review"], values.review, values.validated)
			end
			error("orc pane: unknown command", 0)
		end)
	end, function(err)
		return tostring(err)
	end)
	if not ok then
		local answer = { status = "error", stderr = response }
		if argv[1] == "wait" then
			answer.state, answer.hint = "wait-failed", WAIT_FAILED_HINT
		end
		return result(rt, 1, answer)
	end
	return response
end

return M
