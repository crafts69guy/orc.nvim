local pane = require("orc.workers.pane")
local records = require("orc.workers.records")
local response = require("orc.workers.response")
local review_delta = require("orc.review_delta")
local review_evidence = require("orc.workers.review")
local util = require("orc.util")
local uv = require("luv")
local M = {}

---@alias orc.WorkerReadReport fun(rt:orc.Runtime, record:orc.Worker):boolean

local function legacy_pending_exec(record)
	return record.transport == "exec"
		and not record.blockId
		and not record.execHandshake
		and not (record.launchLabel and record.process)
end

---@generic First, Second
---@param record orc.Worker
---@param fn fun(...: unknown): First?, Second?
---@param ... unknown
---@return First?, Second?
function M.hinted(record, fn, ...)
	local legacy = legacy_pending_exec(record)
	local pending = not legacy and not record.blockId and record.launchLabel
	local ok, value, extra = pcall(fn, ...)
	if not ok then
		local recovery = pending
				and "; retry the same orc pane start to reconcile the pending launch. If the pane is gone, "
			or "; "
		local path = record.path:match("^[-/%w_.]+$") or response.quote_path(record.path)
		local target = table.concat(response.worker_target_args(record.task, path, "--force"), " ")
		local close_hint = record.transport == "tui"
				and record.blockId
				and " to close the owned pane when Rex verifies it, or release the record otherwise"
			or " to mark it closed without touching Rex"
		error(
			tostring(value)
				.. recovery
				.. "run orc pane close "
				.. target
				.. close_hint
				.. (legacy and ". Close any remaining Rex pane manually." or ""),
			0
		)
	end
	return value, extra
end

local function prompt_text(rt, record, body)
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
		.. " Keep the final report to what the orchestrator needs to accept or act on; put long logs/outputs in files under .scratch/ and cite their paths."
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

local function review_body(rt, record, review)
	local call = record.kind == "claude" and "Use the Skill tool to run ponytail:" or "Run $"
	return "Review-only turn: for this run agents/reviewer.md replaces your "
		.. record.role
		.. " role and brief. Do not edit, create, delete or stage files; run no tests, builds, typechecks, linters or orc gate; use read-only commands only. orc compares the checkout before and after this run. "
		.. call
		.. review.skill
		.. " on "
		.. review.target
		.. ". If the skill is unavailable, review with that role's checklist. For .ts or .tsx changes, also check them against "
		.. rt.path(rt.root, "skills", "typescript-best-practices", "SKILL.md")
		.. ". When the diff adds or changes tests, also check them against "
		.. rt.path(rt.root, "skills", "test-discipline", "SKILL.md")
		.. ". For UI changes, also check their evidence against "
		.. rt.path(rt.root, "skills", "ui-verification", "SKILL.md")
		.. "."
end

---@param layout? orc.WorkerLayout
local function start_result(rt, record, layout)
	return response.result(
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

---@param rt orc.Runtime
---@param record orc.Worker
---@return integer
function M.launch_deadline(rt, record)
	return rt.clock() + (record.launchLabel and 60000 or 5000)
end

---@class orc.WorkerStartOptions
---@field path string
---@field brief string
---@field kind? 'claude'|'codex'
---@field transport? 'tui'|'exec'
---@field role? 'implementer'|'scoper'
---@field risk? 'non-risky'|'risky'
---@field here? boolean
---@field precheck? string

---@param rt orc.Runtime
---@param feature string
---@param task string
---@param values orc.WorkerStartOptions
---@param file string
---@param servers string[]?
---@param read_report orc.WorkerReadReport
---@param collect fun(rt:orc.Runtime, cwd:string):orc.Worker[]
---@return table
function M.start(rt, feature, task, values, file, servers, read_report, collect)
	local transport = values.transport or "tui"
	assert(transport == "tui" or transport == "exec", "orc pane: transport must be tui or exec")
	assert(
		transport ~= "exec" or (values.kind or "codex") == "codex",
		"orc pane: exec transport requires --kind codex"
	)
	local previous = records.read_record(rt, file)
	if previous and previous.state ~= "closed" then
		assert(
			not values.risk or previous.risk == values.risk,
			"orc pane start: worker risk declaration cannot change"
		)
		local layout
		M.hinted(previous, function()
			assert(
				not legacy_pending_exec(previous),
				"orc pane: pending Exec launch predates the readiness handshake"
			)
			local client = pane.client_for(rt, previous)
			local recovered
			if not previous.blockId and previous.launchLabel then
				pane.reconcile_launch(rt, client, previous)
				recovered = previous.blockId
			end
			if previous.blockId then
				pane.snapshot(rt, client, previous, read_report)
			end
			if recovered and (previous.here or (previous.here == nil and values.here)) then
				if rt.env.REX_BLOCK and pane.session_matches(rt, previous) then
					layout = pane.tile(rt, client, previous, recovered)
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
			return response.result(rt, 0, {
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
		root = records.main_root(rt, path),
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
	pane.local_block(client, record, rt.env.REX_BLOCK)
	local creators = client.call("block_creator.list", {})
	local terminal
	for _, creator in ipairs(creators.creators or {}) do
		if creator.name == pane.TERMINAL_CREATOR then
			assert(creator.host_id == record.hostId, "orc pane: terminal creator is remote")
			terminal = true
		end
	end
	assert(terminal, "orc pane: local terminal creator unavailable")
	records.new_run(rt, record)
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
	launch.env.REX_SESSION = session
	if record.execHandshake then
		launch.env.ORC_WORKER_RUN_ID = record.runId
	end
	require("orc.worktrees").ignore(rt, path)
	if values.here and role == "implementer" then
		assert(rt.env.REX_BLOCK, "orc pane: --here needs REX_BLOCK")
		for _, worker in ipairs(collect(rt, path)) do
			if worker.path == path and records.owns_checkout(worker) then
				local failed = worker.state == "error"
				local command = "orc pane close "
					.. response.worker_target_hint(worker.task, path, failed and "--no-review" or nil)
				if failed then
					command = command .. ". If the worker has stopped and its pane is gone, use --force."
				end
				error("orc pane: close the existing pair worker first. Run " .. command, 0)
			end
		end
	end
	records.save(rt, record, "new")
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
			flavor = pane.TERMINAL_FLAVOR,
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
	M.hinted(record, function()
		client = pane.client_for(rt, record)
		if
			ok
			and type(created.block_ids) == "table"
			and #created.block_ids == 1
			and type(created.block_ids[1]) == "string"
			and created.block_ids[1] ~= ""
		then
			local block = pane.local_block(client, record, created.block_ids[1])
			assert(
				pane.launch_block(block, record),
				"orc pane: create reply does not identify the launched terminal"
			)
			record.blockId, record.windowId = created.block_ids[1], created.window_id
			records.save(rt, record)
		else
			local recovered, reason = pcall(pane.reconcile_launch, rt, client, record)
			if not recovered then
				error(
					(ok and "rex: creation returned no single block ID" or tostring(created))
						.. "; "
						.. tostring(reason),
					0
				)
			end
		end
		pane.snapshot(rt, client, record, read_report)
	end)
	local grid = record.here and pane.tile(rt, client, record, record.blockId) or nil
	return start_result(rt, record, grid)
end

---@class orc.WorkerFollowUpOptions
---@field queue? boolean
---@field text? string
---@field file? string
---@field skill? string
---@field target? string

---@class orc.WorkerReviewRequest
---@field skill string
---@field target string

---@param rt orc.Runtime
---@param record orc.Worker
---@param values orc.WorkerFollowUpOptions
---@param read_report orc.WorkerReadReport
---@param review? orc.WorkerReviewRequest
---@return table
function M.follow_up(rt, record, values, read_report, review)
	assert(
		record.transport ~= "exec",
		"orc pane: exec follow-ups are not supported; close and start a new worker, or use --transport tui"
	)
	local client = pane.client_for(rt, record)
	pane.snapshot(rt, client, record, read_report)
	local queue = values.queue
		and record.nativeState == "working"
		and (record.hookState == "working" or record.hookState == "idle")
	if not record.acknowledged or not (record.inputReady or queue) then
		return response.result(
			rt,
			0,
			{ status = "not-sent", task = record.task, state = record.state, runId = record.runId }
		)
	end
	local process = client.block(record.sessionId, record.blockId, "process")
	assert(
		pane.process_matches(rt, process, record)
			and pane.input_owner_matches(process, record.nativeOwner, record.kind),
		"orc pane: worker process changed; refusing terminal input"
	)
	local body = "Follow-up: " .. tostring(values.text)
	local review_state
	if review then
		body = review_body(rt, record, review)
		local baseline, staged = review_evidence.fingerprint(rt, record.path)
		review_state = {
			skill = review.skill,
			target = review.target,
			baseline = baseline,
			stagedFingerprint = staged,
			tree = review_delta.snapshot(rt, record.path),
		}
	elseif values.file then
		local file = rt.abspath(values.file)
		assert(rt.read(file), "orc pane: cannot read follow-up file")
		body = "Follow-up: Read and act on " .. file .. "."
	end
	local authorization =
		{ runId = record.runId, eventRevision = record.eventRevision, owner = record.nativeOwner }
	local authorized_hook = record.hookState
	records.new_run(rt, record)
	record.review = review_state
	record.queued = queue or nil
	record._authorizedHook = authorized_hook
	records.save(rt, record, "new")
	local text = prompt_text(rt, record, body)
	local sent, err = pcall(function()
		client.call(
			"block.event",
			{ block_id = record.blockId, event = { type = "paste", payload = { text = text } } },
			record.sessionId
		)
		pane.client_for(rt, record)
		local current_process = client.block(record.sessionId, record.blockId, "process")
		assert(
			pane.process_matches(rt, current_process, record),
			"orc pane: process changed after paste"
		)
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
				ready = pane.input_owner_matches(current_process, entry.owner, record.kind)
					and entry.owner.pid == authorization.owner.pid
					and entry.owner.name == authorization.owner.name
			end
		end
		assert(ready, "orc pane: native readiness changed after paste; Enter was not sent")
		local durable = assert(
			records.read_record(rt, records.record_path(rt, record.root, record.task, record.path)),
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
		records.save(rt, record, "snapshot")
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
	return response.result(rt, 0, answer)
end

---@param rt orc.Runtime
---@param record orc.Worker
---@param values orc.WorkerFollowUpOptions
---@param read_report orc.WorkerReadReport
---@return table
function M.review_run(rt, record, values, read_report)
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
	return M.follow_up(rt, record, values, read_report, {
		skill = values.skill,
		target = review_evidence.target(rt, record, values.target, values.skill),
	})
end

local PAUSE_WAIT_MS = 10000

---@param rt orc.Runtime
---@param record orc.Worker
---@param read_report orc.WorkerReadReport
---@return table
function M.pause(rt, record, read_report)
	assert(record.transport ~= "exec", "orc pane: exec workers cannot be paused; close them instead")
	assert(record.state ~= "closed", "orc pane: worker is closed")
	local client = pane.client_for(rt, record)
	pane.snapshot(rt, client, record, read_report)
	local function answer(status)
		return response.result(
			rt,
			0,
			{ status = status, task = record.task, state = record.state, runId = record.runId }
		)
	end
	local function idle()
		return record.nativeState == "idle" or record.nativeState == "done"
	end
	local function blocked()
		return record.hookState == "blocked" or record.blockedKind ~= nil
	end
	if blocked() or not (idle() or record.nativeState == "working") then
		return answer("not-paused")
	end
	local process = client.block(record.sessionId, record.blockId, "process")
	assert(
		pane.process_matches(rt, process, record)
			and pane.input_owner_matches(process, record.nativeOwner, record.kind),
		"orc pane: worker process changed; refusing terminal input"
	)
	if not idle() then
		client.block(record.sessionId, record.blockId, "write", { data = "\27" })
		local deadline = rt.clock() + PAUSE_WAIT_MS
		repeat
			rt.sleep(250)
			pane.snapshot(rt, client, record, read_report)
		until idle() or blocked() or rt.clock() >= deadline
		if blocked() or not idle() then
			return answer("not-paused")
		end
	end
	record.hookState = "idle"
	records.save(rt, record, "event")
	pane.snapshot(rt, client, record, read_report)
	return answer(record.hookState == "idle" and "paused" or "not-paused")
end

---Run the owned Codex exec child from its Rex block; used by the hidden worker-run command.
---New launches publish their run, block and PID before waiting for the durable Rex block binding.
---Runner metadata shares the hook/snapshot state lock and cannot update a different run.
---@param rt orc.Runtime
---@param file string Absolute durable worker record path.
---@return table result Child exit status and diagnostics; progress is streamed to stdout.
function M.worker_run(rt, file)
	local record = assert(records.read_record(rt, file), "orc worker: missing record")
	local run_id = record.runId
	assert(
		record.transport == "exec" and not record.execFinished,
		"orc worker: expected an unfinished exec worker"
	)
	assert(
		file == records.record_path(rt, record.root, record.task, record.path)
			and rt.env.ORC_WORKER_FILE == file,
		"orc worker: record path mismatch"
	)
	local block, pid = rt.env.REX_BLOCK, uv.os_getpid()
	assert(
		pane.session_matches(rt, record)
			and block
			and block ~= ""
			and (not record.blockId or record.blockId == block),
		"orc worker: Rex block identity mismatch"
	)
	if record.execHandshake or rt.env.ORC_WORKER_RUN_ID then
		assert(rt.env.ORC_WORKER_RUN_ID == run_id, "orc worker: launch run identity mismatch")
		assert(uv.fs_realpath(rt.cwd) == record.path, "orc worker: launch checkout mismatch")
	end
	local deadline = M.launch_deadline(rt, record)
	local lock = records.exec_lock(file, run_id)
	assert(rt.mkdir_lock(lock), "orc worker: exec runner already active")
	local ok, response = pcall(function()
		record = assert(records.read_record(rt, file), "orc worker: missing record")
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
			record = assert(records.read_record(rt, file), "orc worker: missing record")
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
				records.save(rt, record, "exec", fields)
			end
		)
	end)
	rt.remove(lock)
	assert(ok, response)
	return response
end

return M
