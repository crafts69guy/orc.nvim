local pane = require("orc.workers.pane")
local records = require("orc.workers.records")
local response = require("orc.workers.response")
local review_evidence = require("orc.workers.review")
local util = require("orc.util")
local uv = require("luv")
local M = {}

---@class orc.WorkerReport
---@field runId string
---@field report string
---@field acknowledged boolean
---@field reportStatus? 'done'|'partial'|'needs-context'|'blocked'

local UNACKNOWLEDGED_WAIT_MS = 60000
local UNACKNOWLEDGED_HINT = "Worker prompt was not acknowledged."
	.. " If needed, trust orc hooks in Codex (/hooks) or Claude."
	.. " Check the pane for 'Hook failed' messages."
	.. " Answer any dialog in the pane, then run orc pane wait again to restart the acknowledgment window."
local NO_REPORT_GRACE_MS = 300000
local STALLED_TRANSCRIPT_SECONDS = 30 * 60
local NO_REPORT_HINT =
	"the worker stayed idle without a report for this run; inspect the pane, then send orc pane prompt"
M.WAIT_FAILED_HINT =
	"read stderr and fix its cause, then rerun the same orc pane wait; if Rex restarted or the worker pane is gone, run orc pane close <task> --path <worktree> --force"

---@param rt orc.Runtime
---@param record orc.Worker
---@param timeout number
---@param until_report boolean
---@param report fun(rt: orc.Runtime, record: orc.Worker|orc.WorkerReport): boolean
---@param reviewable fun(record: orc.Worker): boolean
---@param validation_eligible fun(record: orc.Worker): boolean
---@return table result
function M.wait_for(rt, record, timeout, until_report, report, reviewable, validation_eligible)
	if record.state == "closed" then
		return response.result(rt, 0, {
			task = record.task,
			runId = record.runId,
			state = "closed",
			report = rt.null,
			evidence = false,
		})
	end
	assert(record.blockId, "orc pane: launch has no confirmed owned block")
	local client = pane.client_for(rt, record)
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
	local file = records.record_path(rt, record.root, record.task, record.path)
	---@type orc.WorkerReport
	local run = { runId = record.runId, report = record.report, acknowledged = true }
	local followed = {}
	local ok, answer = pcall(function()
		connect()
		repeat
			local disk =
				assert(records.read_record(rt, file), "orc pane: worker record disappeared while waiting")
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
				and records.exec_terminal_state(record)
			if terminal_state or changed or not connected or rt.clock() - last_snapshot >= 5000 then
				changed = false
				local evidence
				if terminal_state then
					record.state = terminal_state
					evidence = report(rt, record)
				else
					pane.client_for(rt, record)
					evidence = pane.snapshot(rt, client, record, report)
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
					changed = true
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
					local done = evidence and record.reportStatus == "done"
					local target = response.worker_target_hint(record.task, record.path)
					local next_command
					if record.review then
						local fingerprinted, now = pcall(review_evidence.fingerprint, rt, record.path)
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
						local ready =
							"after reading the report, inspecting the diff and running checks (and no-comments if the project uses it) once the worker is idle: "
						if validation_eligible(record) then
							answer.validationEligible = true
							answer.next = ready
								.. "orc pane validate "
								.. target
								.. " --check '<targeted command>', then orc pane close "
								.. target
								.. " --validated; when no targeted check proves the agreed result, orc pane review "
								.. target
								.. "; if the diff turned risky, "
								.. response.independent_review_hint(record)
						elseif record.risk == "risky" then
							answer.next = ready
								.. response.independent_review_hint(record)
								.. "; for a fix round that keeps the reviewed premise and adds no risky area, orc pane review "
								.. response.worker_target_hint(
									record.task,
									record.path,
									"--target",
									"<paths changed in the round>"
								)
						else
							next_command = "review"
							answer.next = ready
								.. "orc pane review "
								.. target
								.. "; or "
								.. response.independent_review_hint(record)
						end
					elseif done then
						next_command = "close"
						answer.next = "after accepting the report: orc pane close " .. target
					end
					if next_command then
						answer.nextArgv = util.list_extend(
							{ "orc", "pane", next_command },
							response.worker_target_args(record.task, record.path)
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
								.. response.worker_target_hint(record.task, record.path, "--file", "<answer>")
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
							.. response.worker_target_hint(record.task, record.path, "--no-review")
							.. ", record why in the task log, then review and validate the diff yourself or restart the same brief",
					}
				end
			end
			if record.queued and record.nativeState ~= "idle" and record.nativeState ~= "done" then
				started = rt.clock()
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
	return response.result(rt, 0, answer)
end

return M
