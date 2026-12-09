local codec = require("orc.codec")
local records = require("orc.workers.records")
local response = require("orc.workers.response")
local review_delta = require("orc.review_delta")
local util = require("orc.util")
local uv = require("luv")
local M = {}

---@class orc.WorkerReviewEvidence
---@field runId? string
---@field report? string
---@field baseline string
---@field tree? string
---@field stagedFingerprint? string

local function git(rt, path, ...)
	local done = rt.exec({ "git", ... }, { cwd = path, env = { GIT_OPTIONAL_LOCKS = "0" } })
	assert(done.code == 0, "orc pane: git " .. (...) .. " failed: " .. util.trim(done.stderr))
	return done.stdout
end

---@param rt orc.Runtime
---@param path string
---@return string baseline
---@return string staged
---@return string status
function M.fingerprint(rt, path)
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

---@param rt orc.Runtime
---@param path string
---@param review orc.WorkerReviewEvidence
---@return boolean matched
---@return 'comments-only'? delta
function M.matches(rt, path, review)
	local current, staged = M.fingerprint(rt, path)
	if current == review.baseline then
		return true
	end
	if review.tree and review.stagedFingerprint == staged then
		local accepted, deleted = review_delta.compare(rt, path, review.tree)
		if accepted and deleted and M.fingerprint(rt, path) == current then
			return true, "comments-only"
		end
	end
	return false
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

---@param rt orc.Runtime
---@param record orc.Worker
---@param path string
---@param prompt? string
---@return table
function M.begin(rt, record, path, prompt)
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
	local baseline, staged, status = M.fingerprint(rt, record.path)
	local contents = review_package(rt, record, checkout, status)
	local tree = review_delta.snapshot(rt, record.path)
	assert(
		M.fingerprint(rt, record.path) == baseline,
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
	local saved, err = pcall(records.save, rt, record, "review-pin")
	if not saved then
		rt.remove(package)
		error(err, 0)
	end
	return response.result(rt, 0, {
		status = "review-pinned",
		task = record.task,
		runId = record.runId,
		report = file,
		package = package,
	})
end

---@param rt orc.Runtime
---@param record orc.Worker
---@param path string
---@return orc.WorkerReviewEvidence
---@return 'comments-only'? delta
function M.independent(rt, record, path)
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
	local matched, delta = M.matches(rt, record.path, pin)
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

---@param rt orc.Runtime
---@param record orc.Worker
---@param target? string
---@param skill string
---@return string
function M.target(rt, record, target, skill)
	if target then
		return target
	elseif skill == "ponytail-audit" then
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

return M
