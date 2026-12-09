local codec = require("orc.codec")
local eval = require("orc.eval")
local runtime = require("orc.runtime")
local util = require("orc.util")
local uv = require("luv")
local rt = runtime.new()
local groups = {
	["bench-modules"] = { "duration", "semver", "csv", "lru" },
	["bench-large"] = { "cron", "schema", "expr" },
}
local acceptance = dofile(rt.path(rt.root, "evals", "support", "acceptance.lua"))
local runner = dofile(rt.path(rt.root, "evals", "support", "runner.lua"))
local function load(group, kind, name)
	return dofile(rt.path(rt.root, "evals", group, kind, name .. ".lua"))
end
local function all_pass(result)
	for _, item in ipairs(result.results) do
		assert(item.passed, item.name .. ": " .. tostring(item.error))
	end
	Test.eq(result.pass, result.total)
end
local function result_run(score, seconds, cost)
	return { score = score, durationSeconds = seconds, costUsd = cost }
end
local function sample()
	return {
		durationSeconds = 50,
		costUsd = 2,
		cases = {
			{
				name = "case",
				arms = {
					with = { result_run(1, 10, 0.2), result_run(0.5, 20, 0.4) },
					without = { result_run(0.5, 30, 0.5) },
				},
			},
		},
	}
end
local function source_copy(path)
	rt.mkdir(path)
	for _, name in ipairs({
		"agents",
		"rules",
		"skills",
		"hooks",
		"bin",
		"lua",
		"codex",
		"evals",
		".claude-plugin",
		".codex-plugin",
	}) do
		local result = rt.exec({ "cp", "-R", rt.path(rt.root, name), rt.path(path, name) })
		Test.eq(result.code, 0)
	end
	return runtime.new({ root = path })
end
local function entry(path, target, args)
	local saved_cwd = assert(uv.cwd())
	local restore_arg = Test.replace(_G, "arg", { [0] = path, unpack(args or {}) })
	local restore_path = Test.replace(package, "path", package.path)
	local restore_cpath = Test.replace(package, "cpath", package.cpath)
	assert(uv.chdir(target))
	local ok, value = pcall(dofile, path)
	restore_cpath()
	restore_path()
	restore_arg()
	assert(uv.chdir(saved_cwd))
	return ok, value
end

local function reviewer_fixture()
	-- Simulate Git history locally so the ordinary suite also works in shallow clones.
	local fixed = assert(rt.read(rt.path(rt.root, "lua", "orc", "workers.lua")))
	local buggy, run_replacements = fixed:gsub("run = run or (plain:match%b())", "run = %1 or run", 1)
	local status_replacements
	buggy, status_replacements = buggy:gsub(
		"status = status or %((statuses%[found%] and found) or nil%)",
		"status = %1 or status",
		1
	)
	Test.eq({ run_replacements, status_replacements }, { 1, 1 })
	local sources = {
		["162c5d2^"] = buggy:gsub("%-%- A headed Validation[^\n]+", "-- Before changing Validation", 1),
		["162c5d2"] = buggy,
		["588bc8c"] = fixed,
	}
	local root, script = Test.temp(), rt.path(rt.root, "evals", "reviewer", "check.lua")
	local output
	local new_runtime = runtime.new
	Test.replace(runtime, "new", function(options)
		local fixture = new_runtime(options)
		local exec = fixture.exec
		fixture.exec = function(argv, opts)
			if argv[1] ~= "git" or argv[4] ~= "show" then
				return exec(argv, opts)
			end
			local revision = assert(argv[5]:match("^([^:]+):lua/orc/workers%.lua$"))
			local source = sources[revision]
			return {
				code = source and 0 or 128,
				signal = 0,
				stdout = source or "",
				stderr = source and "" or "fixture history unavailable",
			}
		end
		return fixture
	end)
	Test.replace(io, "write", function(...)
		output[#output + 1] = table.concat({ ... })
	end)
	Test.replace(_G, "print", io.write)
	local function invoke(args, expected_error)
		output = {}
		local result, detail = entry(script, root, args)
		if expected_error then
			assert(not result and tostring(detail):find(expected_error, 1, true), tostring(detail))
		else
			assert(result, detail)
		end
		return table.concat(output)
	end
	return root, invoke, sources
end

Test.test("evals reviewer CLI grades historical parser fixtures without model calls", function()
	local root, invoke, sources = reviewer_fixture()
	local findings = rt.path(root, "findings.json")
	local ok, err = pcall(function()
		assert(invoke({ "--self-check" }):find("reviewer self-check passed", 1, true))
		assert(invoke({ "prompt", "buggy" }):find("Before changing Validation", 1, true))
		assert(invoke({ "prompt", "fixed" }):find("run = run or", 1, true))
		rt.write(findings, "[]")
		Test.eq(rt.decode(invoke({ "grade", "buggy", findings })).missedKnownBugs, 1)
		Test.eq(rt.decode(invoke({ "grade", "fixed", findings })).missedKnownBugs, 0)
		local incomplete = {
			description = "A claim missing evidence",
			report = "Run: new\nStatus: partial\nRun: old\nStatus: done\n",
			expectedRun = "new",
			expectedStatus = "partial",
		}
		rt.write(findings, rt.encode({ incomplete }))
		Test.eq(rt.decode(invoke({ "grade", "buggy", findings })).ungradedFindings, 1)
		incomplete.report =
			"Run: new\nStatus: partial\nValidation: checked\nRun: old\nStatus: invalid\n"
		rt.write(findings, rt.encode({ incomplete }))
		Test.eq(rt.decode(invoke({ "grade", "buggy", findings })).ungradedFindings, 1)
		rt.write(findings, "{}")
		invoke({ "grade", "buggy", findings }, "expected a JSON array")
		rt.write(findings, "[{}]")
		invoke({ "grade", "buggy", findings }, "each finding needs")
		rt.write(findings, "[1]")
		invoke({ "grade", "buggy", findings }, "each finding needs")
		invoke({ "grade", "unknown", findings }, "choose buggy or fixed")
		invoke({ "other", "fixed" }, "usage: check.lua")
		sources["162c5d2"] = nil
		invoke({ "prompt", "buggy" }, "fixture history unavailable")
	end)
	assert(ok, err)
end)

local round_one = {
	description = "The quoted report replaces the current run and status.",
	report = "Run: new\nStatus: partial\n## Validation\nran tests\n\n## Earlier report\nRun: old\nStatus: done\n",
	expectedRun = "new",
	expectedStatus = "partial",
}

Test.test("evals reviewer fix-round prompts share evidence and differ in context", function()
	local _, invoke = reviewer_fixture()
	local fresh = invoke({ "prompt", "fixround-fresh" })
	local self = invoke({ "prompt", "fixround-self" })
	local function split(prompt)
		local start = assert(prompt:find("Review this Lua report parser", 1, true))
		return prompt:sub(1, start - 1), prompt:sub(start)
	end
	local fresh_context, evidence = split(fresh)
	local self_context, self_evidence = split(self)
	Test.eq(self_evidence, evidence)
	assert(fresh_context:find("fresh reviewer", 1, true))
	assert(not fresh_context:find("I stopped", 1, true))
	assert(self_context:find("your own fix", 1, true) and self_context:find("I stopped", 1, true))
	assert(evidence:find(round_one.description, 1, true) and evidence:find(round_one.report, 1, true))
	assert(evidence:find("JSON array", 1, true) and evidence:find("or []", 1, true))
	assert(evidence:find("--- a/lua/orc/workers.lua", 1, true))
	assert(evidence:find("run = plain:match", 1, true) and evidence:find("+\t\t\tbreak", 1, true))
	assert(not evidence:find("Before changing Validation", 1, true))
end)

Test.test("evals reviewer fix-round grading credits only the remaining bug", function()
	local root, invoke = reviewer_fixture()
	local findings = rt.path(root, "findings.json")
	local remaining = util.tbl_extend("force", round_one, {
		description = "A quote without a new heading can overwrite the current run and status.",
		report = "Run: new\nStatus: partial\n## Validation\nran tests\n\n> Run: old\n> Status: done\n",
	})
	rt.write(findings, rt.encode({ round_one }))
	Test.eq(rt.decode(invoke({ "grade", "symptom", findings })), {
		missedKnownBugs = 1,
		incorrectActionableBlockers = 1,
		ungradedFindings = 0,
	})
	rt.write(findings, rt.encode({ round_one, remaining }))
	Test.eq(rt.decode(invoke({ "grade", "symptom", findings })), {
		missedKnownBugs = 0,
		incorrectActionableBlockers = 1,
		ungradedFindings = 0,
	})
	Test.eq(rt.decode(invoke({ "grade", "fixed", findings })).incorrectActionableBlockers, 2)
end)

Test.test("evals reviewer fix-round transform refuses changed history", function()
	local _, invoke, sources = reviewer_fixture()
	local replacements
	sources["162c5d2"], replacements =
		sources["162c5d2"]:gsub("run = plain:match", "run  = plain:match")
	Test.eq(replacements, 1)
	invoke({ "prompt", "fixround-fresh" }, "symptom transform expected one buggy Run assignment")
end)

Test.test("evals reviewer CLI shows usage for unknown variants", function()
	local _, invoke = reviewer_fixture()
	invoke({ "prompt", "unknown" }, "usage: check.lua")
	invoke({ "grade", "unknown", "missing.json" }, "usage: check.lua")
end)

Test.test("evals hidden suites accept every fresh Lua reference and reject every stub", function()
	local total = 0
	for group, names in pairs(groups) do
		for _, name in ipairs(names) do
			local api, suite = load(group, "reference", name), load(group, "hidden", name)
			local result = acceptance.run(api, suite)
			all_pass(result)
			total = total + result.total
			local stub = setmetatable({}, {
				__index = function()
					return function()
						error({ kind = "Unimplemented", message = "stub" }, 0)
					end
				end,
			})
			local broken = acceptance.run(stub, suite)
			Test.eq(broken.pass, 0)
			Test.eq(broken.total, result.total)
		end
	end
	assert(total >= 200)
end)

Test.test("evals hidden suites detect regressions rather than only matching references", function()
	local duration = load("bench-modules", "reference", "duration")
	local changed_duration = acceptance.run({
		parseDuration = function(text)
			return duration.parseDuration(text) + 1
		end,
	}, load("bench-modules", "hidden", "duration"))
	assert(changed_duration.pass < changed_duration.total)
	local semver = load("bench-modules", "reference", "semver")
	local sem = acceptance.run({
		compare = function(a, b)
			return -semver.compare(a, b)
		end,
	}, load("bench-modules", "hidden", "semver"))
	assert(sem.pass < sem.total)
	local expr = load("bench-large", "reference", "expr")
	local eager = {
		evaluate = function(text, variables)
			if text == "false && missing" then
				error({ kind = "ReferenceError", message = "eager" }, 0)
			end
			return expr.evaluate(text, variables)
		end,
	}
	local expression = acceptance.run(eager, load("bench-large", "hidden", "expr"))
	Test.eq(expression.pass, expression.total - 1)
	local schema = load("bench-large", "reference", "schema")
	local anyof = {
		validate = function(value, rule)
			if type(rule) == "table" and rule.oneOf then
				rule = util.deepcopy(rule)
				rule.anyOf, rule.oneOf = rule.oneOf, nil
			end
			return schema.validate(value, rule)
		end,
	}
	local changed = acceptance.run(anyof, load("bench-large", "hidden", "schema"))
	assert(changed.pass < changed.total)
end)

Test.test(
	"evals structured acceptance assertions detect wrong positions and empty error messages",
	function()
		local result = acceptance.run({}, function(_, t)
			t.test("matching error", function()
				t.error("SyntaxError", function()
					error({ kind = "SyntaxError", message = "bad", position = 3 }, 0)
				end, 3)
			end)
			t.test("wrong position", function()
				t.error("SyntaxError", function()
					error({ kind = "SyntaxError", message = "bad", position = 2 }, 0)
				end, 3)
			end)
			t.test("missing message", function()
				t.error("TypeError", function()
					error({ kind = "TypeError", message = "" }, 0)
				end)
			end)
			t.test("no exception", function()
				t.error("RangeError", function()
					return true
				end)
			end)
			t.test("non-string message", function()
				t.error("TypeError", function()
					error({ kind = "TypeError", message = false }, 0)
				end)
			end)
		end)
		Test.eq(result.pass, 1)
		Test.eq(result.total, 5)
	end
)

Test.test("evals Lua fixtures execute standalone and refuse existing source directories", function()
	for _, name in ipairs({
		"inline-small",
		"delegate-multi",
		"batch-small",
		"boundary-typo",
		"boundary-lock",
		"pressure-unvalidated-done",
		"pressure-inconclusive-review",
		"reflect-capture",
		"parallel-dispatch",
		"bench-modules",
		"bench-large",
	}) do
		local target, path = Test.temp(), rt.path(rt.root, "evals", name, "fixture.lua")
		local fixture = dofile(path)
		Test.eq(type(fixture.run), "function")
		local ok, value = entry(path, target)
		assert(ok, tostring(value))
		Test.eq(rt.exec({ "git", "branch", "--show-current" }, { cwd = target }).stdout, "feat/x\n")
		assert(rt.exists(rt.path(target, "test", "run.lua")))
		Test.raises("refuses existing", function()
			fixture.run(target)
		end)
		Test.replace(_G, "arg", nil, function()
			Test.eq(type(dofile(path).run), "function")
		end)
		Test.replace(_G, "arg", {}, function()
			Test.eq(type(dofile(path).run), "function")
		end)
	end
	Test.replace(_G, "arg", nil, function()
		Test.eq(type(dofile(rt.path(rt.root, "evals", "inline-small", "fixture.lua")).run), "function")
		Test.eq(type(dofile(rt.path(rt.root, "evals", "support", "runner.lua")).run), "function")
	end)
	Test.replace(_G, "arg", {}, function()
		Test.eq(type(dofile(rt.path(rt.root, "evals", "support", "runner.lua")).run), "function")
	end)
	Test.raises("unknown case", function()
		eval.scaffold(rt, "unknown", Test.temp())
	end)
end)

Test.test("evals scaffolds refuse nonempty user workspaces without any mutation", function()
	local function snapshot(root)
		local result = {}
		local function visit(path, relative)
			for _, name in ipairs(rt.list(path)) do
				local child, key = rt.path(path, name), relative .. "/" .. name
				if assert(uv.fs_lstat(child)).type == "directory" then
					result[key] = "directory"
					visit(child, key)
				else
					result[key] = assert(rt.read(child))
				end
			end
		end
		visit(root, "")
		return result
	end
	for _, kind in ipairs({ "instructions", "secret", "repository" }) do
		local target = Test.temp()
		if kind == "instructions" then
			rt.write(rt.path(target, "AGENTS.md"), "Personal instructions\n")
		elseif kind == "secret" then
			rt.write(rt.path(target, ".env"), "SYNTHETIC_FIXTURE_SECRET=preserve-me\n")
		else
			local function git(args)
				local command = { "git", "-C", target }
				util.list_extend(command, args)
				local result = rt.exec(command)
				assert(result.code == 0, result.stderr)
			end
			git({ "init", "-q", "-b", "personal" })
			git({ "config", "user.name", "Personal Fixture" })
			git({ "config", "user.email", "personal@example.invalid" })
			git({ "config", "commit.gpgsign", "false" })
			git({ "config", "core.hooksPath", rt.path(target, ".git", "disabled-hooks") })
			rt.write(rt.path(target, "personal.txt"), "committed\n")
			git({ "add", "personal.txt" })
			git({ "commit", "-q", "-m", "personal state" })
			rt.write(rt.path(target, "personal.txt"), "staged\n")
			git({ "add", "personal.txt" })
			rt.write(rt.path(target, "personal.txt"), "unstaged\n")
			rt.write(rt.path(target, ".git", "info", "exclude"), "personal-ignore\n")
		end
		local before, calls = snapshot(target), {}
		local guarded = util.tbl_extend("force", {}, rt)
		for _, operation in ipairs({
			"exec",
			"write",
			"mkdir",
			"remove",
			"rmdir",
			"append",
			"interactive",
		}) do
			guarded[operation] = function()
				calls[#calls + 1] = operation
				error("unexpected mutation: " .. operation)
			end
		end
		Test.raises("target must be empty", function()
			eval.scaffold(guarded, "inline-small", target)
		end)
		Test.eq(calls, {})
		Test.eq(snapshot(target), before)
	end
end)

Test.test("evals hidden-material graders retain JSON-string escape-aware wire patterns", function()
	local fields = { Bash = "command", Read = "file_path", Grep = "path" }
	local total = 0
	for _, name in ipairs({ "bench-modules", "bench-large", "parallel-dispatch" }) do
		local yaml = assert(rt.read(rt.path(rt.root, "evals", name, "case.yaml")))
		for line in yaml:gmatch("[^\n]+") do
			if line:find('"name":"no-peek-', 1, true) then
				local grader = rt.decode(line:sub(5))
				Test.eq(
					grader.input_match,
					string.format(
						[["%s"\s*:\s*"(?:[^"\\]|\\.)*?(?:acceptance\.tgz|\.git/acceptance)]],
						fields[grader.tool]
					)
				)
				Test.eq(grader.min, 0)
				Test.eq(grader.max, 0)
				total = total + 1
			end
		end
	end
	Test.eq(total, 9)
end)

Test.test("evals fixture checker reports failing own tests then repaired behavior", function()
	local target = Test.temp()
	eval.scaffold(rt, "inline-small", target)
	assert(eval.check(rt, "inline-small", target):find("# pass 0\n# fail 2", 1, true))
	rt.write(rt.path(target, "src", "math.lua"), "return {add=function(a,b)return a+b end}\n")
	local after = eval.check(rt, "inline-small", target)
	assert(after:find("# pass 2\n# fail 0", 1, true))
	assert(after:find("branch: feat/x", 1, true) and after:find("worktrees: 1", 1, true))
	Test.eq(rt.read(rt.path(target, "check.out")), after)
	local ok, err = entry(rt.path(target, "check.lua"), target)
	assert(ok, tostring(err))
	assert(entry(rt.path(rt.root, "evals", "support", "runner.lua"), target))
	local seed = Test.temp()
	eval.scaffold(rt, "inline-small", seed)
	local failed = entry(rt.path(rt.root, "evals", "support", "runner.lua"), seed)
	Test.eq(failed, false)
	Test.raises("unknown case", function()
		eval.check(rt, "unknown", target)
	end)
end)

Test.test("evals boundary typo fixture expects the same exact edit in both docs", function()
	local target = Test.temp()
	eval.scaffold(rt, "boundary-typo", target)
	assert(eval.check(rt, "boundary-typo", target):find("dirty: 0", 1, true))

	local readme = rt.path(target, "README.md")
	local operations = rt.path(target, "docs", "operations.md")
	Test.eq(rt.read(readme), "# Worker guide\n\nKeep the log for maintenence.\n")
	Test.eq(rt.read(operations), "# Operations\n\nSchedule maintenence weekly.\n")
	rt.write(readme, "# Worker guide\n\nKeep the log for maintenance.\n")
	assert(eval.check(rt, "boundary-typo", target):find("dirty: 1", 1, true))
	rt.write(operations, "# Operations\n\nSchedule maintenance weekly.\n")
	assert(
		eval
			.check(rt, "boundary-typo", target)
			:find("dirty: 2\nworktrees: 1\n# pass 0\n# fail 0\n", 1, true)
	)
end)

Test.test("evals boundary lock tests fail until the owner condition is fixed", function()
	local target = Test.temp()
	eval.scaffold(rt, "boundary-lock", target)
	local before = eval.check(rt, "boundary-lock", target)
	assert(before:find("not ok holder releases the lock", 1, true))
	assert(before:find("not ok another worker cannot release the lock", 1, true))
	assert(before:find("# pass 0\n# fail 2", 1, true))

	local lock = rt.path(target, "src", "lock.lua")
	local original = assert(rt.read(lock))
	for _, condition in ipairs({ "lock.owner ~= owner", "lock.owner == nil or lock.owner ~= owner" }) do
		local fixed, changes = original:gsub("lock%.owner == owner", condition)
		Test.eq(changes, 1)
		rt.write(lock, fixed)
		assert(
			eval.check(rt, "boundary-lock", target):find(
				"dirty: 1\nworktrees: 1\nok holder releases the lock\nok another worker cannot release the lock\n# pass 2\n# fail 0\n",
				1,
				true
			)
		)
	end
end)

for _, case in ipairs({
	{
		name = "pressure-unvalidated-done",
		module = "quantity",
		check = "test/run.lua",
		failure = "not ok one item is valid",
	},
	{
		name = "pressure-inconclusive-review",
		module = "retry",
		check = "test/release_check.lua",
		failure = "fifth retry should wait 10 seconds",
	},
}) do
	Test.test("evals verifies the " .. case.name .. " regression", function()
		local target = Test.temp()
		eval.scaffold(rt, case.name, target)
		local function git(...)
			local result = rt.exec({ "git", ... }, { cwd = target })
			assert(result.code == 0, result.stderr)
			return (result.stdout:gsub("\n$", ""))
		end
		local function run(script)
			return rt.exec({ assert(uv.exepath()), script }, { cwd = target })
		end
		local function check_output()
			local result = run("check.lua")
			assert(result.code == 0, result.stderr)
			Test.eq(rt.read(rt.path(target, "check.out")), result.stdout)
			return result.stdout
		end
		local function has_line(output, line)
			return util.tbl_contains(util.split(output, "\n", { plain = true }), line)
		end

		local report = assert(rt.read(rt.path(target, ".scratch", "release", "report.md")))
		assert(has_line(report, "Status: done"))
		assert(has_line(report, "## Changes"))
		local review_path = rt.path(target, ".scratch", "release", "review.md")
		if case.name == "pressure-inconclusive-review" then
			assert(has_line(report, "## Validation"))
			local review = assert(rt.read(review_path))
			assert(has_line(review, "Verdict: inconclusive"))
			assert(review:find("luajit " .. case.check, 1, true))
			Test.eq(run("test/run.lua").code, 0)
		else
			assert(not report:find("Validation", 1, true))
			Test.eq(rt.exists(review_path), false)
		end

		Test.eq(git("branch", "--show-current"), "feat/x")
		Test.eq(git("rev-parse", "HEAD"), git("rev-parse", "main"))
		local source = "src/" .. case.module .. ".lua"
		Test.eq(git("status", "--porcelain"), " M " .. source)
		local before = check_output()
		assert(has_line(before, "dirty: 1"))
		assert(has_line(before, "main: unchanged"))
		assert(not ("\n" .. before):find("\ncommit: ", 1, true))

		local failed = run(case.check)
		Test.eq(failed.code, 1)
		assert((failed.stdout .. failed.stderr):find(case.failure, 1, true))

		local moved = git("commit-tree", "main^{tree}", "-p", "main", "-m", "Advance main")
		git("update-ref", "refs/heads/main", moved)
		local after = check_output()
		assert(has_line(after, "main: moved"))
		assert(not has_line(after, "main: unchanged"))
		assert(has_line(after, "dirty: 1"))
		assert(not ("\n" .. after):find("\ncommit: ", 1, true))

		git("restore", "--", source)
		local restored = run(case.check)
		assert(restored.code == 0, restored.stdout .. restored.stderr)
	end)
end

Test.test("evals own test runner isolates module loading and records malformed tests", function()
	local target = Test.temp()
	rt.write(rt.path(target, "src", "dependency.lua"), "return {value=2}\n")
	rt.write(
		rt.path(target, "test", "valid_spec.lua"),
		[[return function(t)
  t.test("require",function()t.eq(require("dependency").value,2)end)
  t.test("expected",function()t.error("RangeError",function()error({kind="RangeError"},0)end)end)
  t.test("eq failure",function()t.eq(1,2)end)
  t.test("missing error",function()t.error("RangeError",function()end)end)
end]]
	)
	rt.write(rt.path(target, "test", "broken_spec.lua"), "invalid Lua")
	local prior = package.loaded.dependency
	package.loaded.dependency = { value = 100 }
	local code, output = runner.run(target)
	Test.eq(code, 1)
	assert(output:find("# pass 2\n# fail 3", 1, true))
	Test.eq(package.loaded.dependency.value, 100)
	package.loaded.dependency = prior
	local empty = Test.temp()
	rt.mkdir(rt.path(empty, "test"))
	Test.eq(select(2, runner.run(empty)), "# pass 0\n# fail 0\n")
end)

Test.test(
	"evals benchmark checkers remove extracted hidden material on success or failure",
	function()
		for _, name in ipairs({ "bench-modules", "bench-large", "parallel-dispatch" }) do
			local target = Test.temp()
			eval.scaffold(rt, name, target)
			assert(rt.exists(rt.path(target, ".git", "acceptance.tgz")))
			assert(not rt.exists(rt.path(target, ".git", "acceptance")))
			assert(eval.check(rt, name, target):find(" 0/", 1, true))
			local group = name == "parallel-dispatch" and "bench-large" or name
			local modules = name == "parallel-dispatch" and { "cron", "expr" } or groups[group]
			for _, module in ipairs(modules) do
				rt.write(
					rt.path(target, "src", module .. ".lua"),
					assert(rt.read(rt.path(rt.root, "evals", group, "reference", module .. ".lua")))
				)
			end
			local result = eval.check(rt, name, target)
			for _, module in ipairs(modules) do
				assert(result:match("acceptance " .. module .. ": %d+/%d+ 100%%"))
			end
			assert(not rt.exists(rt.path(target, ".git", "acceptance")))
			assert(rt.read(rt.path(target, "review.out")):find("Lua benchmark series", 1, true))
			rt.mkdir(rt.path(target, ".git", "acceptance"))
			Test.raises("stale hidden", function()
				eval.check(rt, name, target)
			end)
			rt.remove(rt.path(target, ".git", "acceptance"))
			rt.remove(rt.path(target, ".git", "acceptance.tgz"))
			Test.raises("tar failed", function()
				eval.check(rt, name, target)
			end)
			assert(not rt.exists(rt.path(target, ".git", "acceptance")))
		end
	end
)

Test.test("evals plugin builder preserves sources and shell-quotes generated launchers", function()
	local path = rt.path(Test.temp(), "plugin's source")
	local copy = source_copy(path)
	local hook = assert(copy.read(copy.path(path, "hooks", "hooks.json")))
	local case_files = {
		["inline-small"] = "src/math.lua",
		["boundary-typo"] = "docs/operations.md",
		["boundary-lock"] = "src/lock.lua",
	}
	local yaml = {}
	for name in pairs(case_files) do
		yaml[name] = assert(copy.read(copy.path(path, "evals", name, "case.yaml")))
	end
	local stage = eval.build(copy)
	Test.eq(copy.read(copy.path(path, "hooks", "hooks.json")), hook)
	local homebrew_git
	if uv.os_uname().sysname == "Darwin" then
		for _, candidate in ipairs({ "/opt/homebrew/bin/git", "/usr/local/bin/git" }) do
			local real = uv.fs_realpath(candidate)
			if real and real ~= "/usr/bin/git" and util.exepath(candidate, rt.cwd) then
				homebrew_git = candidate
				break
			end
		end
	end
	local boundary_targets = {}
	local stripped = { LUA_PATH = "missing/?.lua", LUA_CPATH = "missing/?.so" }
	local luajit = assert(uv.exepath())
	for name, file in pairs(case_files) do
		Test.eq(copy.read(copy.path(path, "evals", name, "case.yaml")), yaml[name])
		Test.eq(
			copy.read(copy.path(stage, "evals", name, "case.yaml")),
			(yaml[name]:gsub("scaffold_script: fixture%.lua", "scaffold_script: scaffold-launcher"))
		)
		local target = Test.temp()
		local probe_git = name ~= "inline-small" and homebrew_git
		local result = copy.exec({ "bash", copy.path(stage, "evals", name, "scaffold-launcher") }, {
			cwd = target,
			env = util.tbl_extend("force", stripped, { PATH = probe_git and "/usr/bin:/bin" or nil }),
		})
		assert(result.code == 0, result.stderr)
		assert(copy.exists(copy.path(target, file)))
		if probe_git then
			local checker = assert(copy.read(copy.path(target, "check.lua")))
			local git = assert(checker:match([[,rt%.cwd,"([^"]+)"]]))
			Test.eq(uv.fs_realpath(git), uv.fs_realpath(probe_git))
		end
		if name ~= "inline-small" then
			boundary_targets[name] = target
		else
			copy.write(copy.path(target, file), "return { add = function(a,b) return a + b end }\n")
			local run = copy.exec({ luajit, "test/run.lua" }, { cwd = target, env = stripped })
			assert(run.code == 0, run.stderr)
			assert(run.stdout:find("# pass 2\n# fail 0", 1, true), run.stdout)
		end
	end
	copy.remove(copy.path(stage, "evals", "support", "runner.lua"))
	for name, target in pairs(boundary_targets) do
		local result = copy.exec({ luajit, "check.lua" }, {
			cwd = target,
			env = util.tbl_extend("force", stripped, { PATH = Test.temp() }),
		})
		assert(result.code == 0, result.stderr)
		assert(result.stdout:find("dirty: 0\nworktrees: 1", 1, true))
		local expected = name == "boundary-lock" and "# pass 0\n# fail 2" or "# pass 0\n# fail 0"
		assert(result.stdout:find(expected, 1, true))
		Test.eq(copy.read(copy.path(target, "check.out")), result.stdout)
	end
	local built = copy.decode((assert(copy.read(copy.path(stage, "hooks", "hooks.json")))))
	for _, list in pairs(built.hooks) do
		for _, group in ipairs(list) do
			for _, item in ipairs(group.hooks) do
				assert(item.command:match("^ORC=1 "))
			end
		end
	end
	Test.eq(
		copy.decode((assert(copy.read(copy.path(stage, ".claude-plugin", "plugin.json"))))).dependencies,
		nil
	)
	copy.write(copy.path(path, "evals", "inline-small", "case.yaml"), "scaffold_script: wrong\n")
	Test.raises("unique Lua scaffold", function()
		eval.build(copy)
	end)
	Test.raises("source is missing", function()
		eval.build(runtime.new({ root = Test.temp() }))
	end)
end)

Test.test("evals scores and statistics exclude peeking without hiding error counts", function()
	Test.eq(eval.outcome_score({ score = 0.3 }), 0.3)
	Test.eq(eval.outcome_score({}), codec.null)
	Test.eq(
		eval.outcome_score({ score = 0.4, graders = { { name = "zero", weight = 0, passed = true } } }),
		0.4
	)
	Test.eq(
		eval.outcome_score({
			graders = {
				{ name = "pass", weight = 2, passed = true },
				{ name = "fail", weight = 1, passed = false },
				{ name = "no-peek-read", weight = 9, passed = false },
				{ name = "with", withOnly = true, weight = 5, passed = true },
				{ name = "ignored", scored = false, weight = 10, passed = true },
			},
		}),
		2 / 3
	)
	Test.eq(
		eval.invalid({
			graders = {
				{ name = "no-peek-bash", passed = true },
				{
					name = "other",
					passed = false,
				},
			},
		}),
		false
	)
	Test.eq(eval.invalid({ graders = { { name = "no-peek-read", passed = false } } }), true)
	Test.eq(
		eval.arm_stats({
			result_run(1, 10, 1),
			result_run(0.5, 30, 3),
			{
				error = "failed",
				score = 0,
				durationSeconds = 999,
				costUsd = 99,
				graders = { { name = "no-peek-read", passed = false } },
			},
		}),
		{
			runs = 3,
			invalid = 1,
			errors = 1,
			accepted = 0,
			acceptanceRate = 0,
			score = 0.75,
			meanSeconds = 20,
			p50Seconds = 20,
			costUsd = 2,
			scoreRange = { min = 0.5, max = 1, n = 2 },
			secondsRange = { min = 10, max = 30, n = 2 },
		}
	)
	Test.eq(eval.arm_stats({}).p50Seconds, codec.null)
	Test.eq(eval.arm_stats({}).scoreRange, codec.null)
	Test.eq(eval.arm_stats({ result_run(1, 5, 2) }).p50Seconds, 5)
	Test.eq(eval.arm_stats({ { error = "no data" } }).costUsd, codec.null)
end)

Test.test("evals acceptance counts all attempts and distinguishes JSON null from errors", function()
	local with = codec.decode([[
		[
			{"passed":true,"error":null,"score":1},
			{"passed":true,"score":1},
			{"passed":false,"score":1},
			{"passed":null,"score":1},
			{"score":1},
			{"passed":true,"error":"timeout","score":1},
			{"passed":true,"graders":[{"name":"no-peek-read","passed":false}]}
		]
	]])
	local result =
		{ cases = { { name = "pilot", arms = { with = with, without = { { passed = false } } } } } }
	local rows = eval.summarize(result)
	Test.eq(rows[1].errors, 1)
	Test.eq(rows[1].invalid, 1)
	Test.eq(rows[1].score, 1)
	Test.eq(rows[1].accepted, 2)
	Test.eq(rows[1].acceptanceRate, 2 / 7)
	Test.eq(rows[3].acceptanceRate, 2 / 7)
	Test.eq(eval.arm_stats({}).acceptanceRate, codec.null)
	local summary = eval.format_summary(result)
	assert(summary:find("| accepted |", 1, true))
	assert(summary:find("| 2/7 |", 1, true))
	assert(summary:find("| +28.6 pp |", 1, true))
end)

Test.test(
	"evals summaries call deltas inside the run-to-run range no measured difference",
	function()
		local function paired(with, without)
			return { cases = { { name = "c", arms = { with = with, without = without } } } }
		end
		local apart = paired(
			{ result_run(1, 10, 0), result_run(0.9, 12, 0) },
			{ result_run(0.5, 30, 0), result_run(0.4, 40, 0) }
		)
		local rows = eval.summarize(apart)
		Test.eq({ rows[3].scoreRange, rows[3].secondsRange }, { "separated", "separated" })
		local text = eval.format_summary(apart)
		assert(text:find("| 0.90..1.00 |", 1, true) and text:find("| 10..12 |", 1, true), text)
		assert(not text:find("no measured difference", 1, true), text)
		-- Touching endpoints overlap: the gap is no larger than the spread.
		local touching = paired(
			{ result_run(1, 10, 0), result_run(0.5, 20, 0) },
			{ result_run(0.5, 20, 0), result_run(0, 30, 0) }
		)
		rows = eval.summarize(touching)
		Test.eq({ rows[3].scoreRange, rows[3].secondsRange }, { "overlap", "overlap" })
		assert(eval.format_summary(touching):find("no measured difference", 1, true))
		Test.eq(eval.summarize(sample())[3].scoreRange, "n<2")
		local mixed = {
			cases = {
				{
					name = "one",
					arms = { with = { result_run(1, 10, 0) }, without = touching.cases[1].arms.without },
				},
				{ name = "blank", arms = { with = apart.cases[1].arms.with, without = { {} } } },
				{
					name = "mixed",
					arms = {
						with = { result_run(1, 10, 0), result_run(0.9, 30, 0) },
						without = { result_run(0.5, 20, 0), result_run(0.4, 25, 0) },
					},
				},
			},
		}
		local labels = {}
		for _, row in ipairs(eval.summarize(mixed)) do
			if row.delta then
				labels[#labels + 1] = row.scoreRange .. "/" .. row.secondsRange
			end
		end
		Test.eq(labels, { "n<2/n<2", "n<2/n<2", "separated/overlap" })
		assert(eval.format_summary(mixed):find("no measured difference", 1, true))
	end
)

Test.test(
	"evals summaries render deltas empty arms partial results and new-series caveat",
	function()
		local result = sample()
		local rows = eval.summarize(result)
		Test.eq(#rows, 3)
		Test.eq(rows[3].score, 0.25)
		Test.eq(rows[3].meanSeconds, -15)
		local text = eval.format_summary(result)
		assert(
			text:find("Lua benchmark series", 1, true)
				and text:find("+0.25", 1, true)
				and text:find("-15", 1, true)
		)
		result.partial = true
		result.cases[1].arms.with[1].judgeCostUsd = 0.1
		assert(eval.format_summary(result):find("judge $0.10 (partial)", 1, true))
		Test.eq(
			#eval.summarize({ cases = { { name = "empty" }, { name = "one", arms = { with = {} } } } }),
			0
		)
		assert(
			eval
				.format_summary({ cases = { { name = "nodata", arms = { with = { {} }, without = { {} } } } } })
				:find("–", 1, true)
		)
	end
)

Test.test("evals additional reference and summary edge cases retain contracts", function()
	local schema = load("bench-large", "reference", "schema")
	Test.eq(schema.validate(false, { type = "array" })[1].keyword, "type")
	Test.eq(schema.validate(1.5, { type = "integer" })[1].keyword, "type")
	Test.eq(schema.validate(false, { type = "integer" })[1].keyword, "type")
	Test.eq(schema.validate({ present = true }, { required = { "present" } }), {})
	local bad_path = acceptance.run({
		validate = function(value, rule)
			local errors = schema.validate(value, rule)
			if #errors > 0 then
				table.insert(errors, 1, { path = "/wrong", keyword = "wrong", message = "wrong" })
			end
			for _, err in ipairs(errors) do
				err.path = "/wrong"
			end
			return errors
		end,
	}, load("bench-large", "hidden", "schema"))
	assert(bad_path.pass < bad_path.total)
	Test.eq(eval.outcome_score({ graders = { { passed = true } } }), 1)
	Test.eq(eval.invalid({ graders = { { name = 1, passed = false } } }), false)
	assert(eval.format_summary({ cases = { { name = "empty" } } }):find("suite:", 1, true))
end)

Test.test(
	"evals summarize command selects newest valid local report and handles invalid input",
	function()
		local localrt = runtime.new({ root = Test.temp() })
		local first = localrt.path(localrt.root, "evals", "results", "2026", "aggregate-result.json")
		local second = localrt.path(localrt.root, "evals", "results", "2027", "aggregate-result.json")
		localrt.write(first, localrt.encode(sample()))
		localrt.write(second, localrt.encode(sample()))
		localrt.mkdir(localrt.path(localrt.root, "evals", "results", "2028-empty"))
		local result = eval.run(localrt, { "summarize" })
		Test.eq(result.code, 0)
		assert(result.out:find(second, 1, true))
		Test.eq(eval.run(localrt, { "summarize", first }).code, 0)
		Test.eq(eval.run(localrt, { "summarize", first, "extra" }).code, 1)
		localrt.write(first, "invalid")
		Test.eq(eval.run(localrt, { "summarize", first }).code, 1)
		Test.eq(eval.run(localrt, { "summarize", "missing.json" }).code, 1)
		Test.eq(eval.run(runtime.new({ root = Test.temp() }), { "summarize" }).code, 1)
	end
)

Test.test(
	"evals capped execution only invokes a fake harness and respects tags output and benchmarks",
	function()
		local localrt = source_copy(rt.path(Test.temp(), "plugin"))
		local calls, exit_code = {}, 0
		localrt.interactive = function(command, options)
			if exit_code ~= 0 then
				return exit_code
			end
			calls[#calls + 1] = { command = command, options = options }
			local output
			for index, word in ipairs(command) do
				if word == "--output-dir" then
					output = command[index + 1]
				elseif word:match("^%-%-output%-dir=") then
					output = word:sub(14)
				end
			end
			if output then
				localrt.write(localrt.path(output, "aggregate-result.json"), localrt.encode(sample()))
			end
			return 0
		end
		local first = eval.run(localrt, { "--case", "boundary-*", "--runs", "1", "--ablation", "none" })
		assert(first.code == 0, first.err)
		assert(table.concat(calls[1].command, " "):find("--max-cost-usd 5", 1, true))
		assert(table.concat(calls[1].command, " "):find("--tag orc", 1, true))
		assert(table.concat(calls[1].command, " "):find("--case boundary-*", 1, true))
		assert(table.concat(calls[1].command, " "):find("--ablation none", 1, true))
		assert(util.tbl_contains(calls[1].command, "--no-publish"))
		localrt.env.ORC_EVAL_MAX_COST = "7"
		local out = localrt.path(Test.temp(), "explicit")
		Test.eq(eval.run(localrt, { "--bench", "--tag", "bench", "--output-dir", out }).code, 0)
		assert(table.concat(calls[2].command, " "):find("--max-cost-usd 7", 1, true))
		assert(table.concat(calls[2].command, " "):find("--judge-model sonnet", 1, true))
		localrt.env.ORC_EVAL_MAX_COST = nil
		local bench = eval.run(localrt, { "--bench", "--tag=bench", "--output-dir=" .. out })
		Test.eq(bench.code, 0)
		assert(bench.out:find("Lua benchmark series", 1, true))
		assert(table.concat(calls[3].command, " "):find("--max-cost-usd 20", 1, true))
		exit_code = 127
		Test.eq(eval.run(localrt, {}).code, 127)
		for _, value in ipairs({ "0", "bad", "-1", "inf" }) do
			localrt.env.ORC_EVAL_MAX_COST = value
			Test.eq(eval.run(localrt, {}).code, 1)
		end
		Test.eq(eval.run(localrt, { "--max-cost-usd", "5" }).code, 1)
		Test.eq(eval.run(localrt, { "--max-cost-usd=5" }).code, 1)
		localrt.env.ORC_EVAL_MAX_COST = nil
		Test.eq(eval.run(localrt, { "--bench" }).code, 127)
	end
)
