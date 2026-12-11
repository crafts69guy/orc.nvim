local cli = require("orc.cli")
local codec = require("orc.codec")
local generator = require("orc.generator")
local hooks = require("orc.hooks")
local lessons = require("orc.lessons")
local runtime = require("orc.runtime")
local status = require("orc.status")
local util = require("orc.util")
local uv = require("luv")
local wt = require("orc.worktrees")

local function result(code, stdout, stderr)
	return { code = code or 0, stdout = stdout or "", stderr = stderr or "", signal = 0 }
end

local LIST = "git worktree list --porcelain -z"

-- `git worktree list --porcelain -z` output for {path, branch?} entries.
local function trees(...)
	local fields = {}
	for _, tree in ipairs({ ... }) do
		fields[#fields + 1] = "worktree "
			.. tree.path
			.. "\0HEAD 0\0"
			.. (tree.branch and "branch refs/heads/" .. tree.branch or "detached")
			.. "\0\0"
	end
	return result(0, table.concat(fields))
end

---@class orc.TestCoreCommand
---@field argv string[]
---@field options? orc.ProcessOptions

---@class orc.TestCoreHandlers
---@field read_error? fun(path:string):string?
---@field before_append? fun(rt:orc.Runtime)

---@param handlers? orc.TestCoreHandlers
local function fake(handlers)
	---@class orc.TestCoreRuntime: orc.Runtime
	---@field files table<string,string>
	---@field commands orc.TestCoreCommand[]
	---@field launched orc.TestCoreCommand[]
	local rt = runtime.new({ root = "/plugin", cwd = "/repo" })
	rt.env, rt.files, rt.commands, rt.launched = {}, {}, {}, {}
	rt.read = function(path)
		local err = handlers and handlers.read_error and handlers.read_error(path)
		if err then
			return nil, err
		end
		return rt.files[path]
	end
	rt.write = function(path, text)
		rt.files[path] = text
	end
	rt.append = function(path, line)
		if handlers and handlers.before_append then
			handlers.before_append(rt)
		end
		rt.files[path] = (rt.files[path] or "") .. line
	end
	rt.rmdir = function(path)
		assert(#rt.list(path) == 0, "ENOTEMPTY: directory not empty")
		rt.files[path] = nil
	end
	rt.mkdir = function() end
	rt.remove = function(path)
		rt.files[path] = nil
	end
	rt.exists = function(path)
		return rt.files[path] ~= nil
	end
	rt.list = function(path)
		local seen, names = {}, {}
		for file in pairs(rt.files) do
			if file:sub(1, #path + 1) == path .. "/" then
				local name = file:sub(#path + 2):match("^[^/]+")
				if not seen[name] then
					seen[name], names[#names + 1] = true, name
				end
			end
		end
		table.sort(names)
		return names
	end
	rt.exec = function(argv, options)
		rt.commands[#rt.commands + 1] = { argv = argv, options = options }
		local key = table.concat(argv, " ")
		if key == "git rev-parse --path-format=absolute --git-common-dir" then
			return result(0, "/repo/.git\n")
		elseif key == "git rev-parse --show-toplevel" then
			return result(0, "/repo\n")
		elseif key == LIST then
			return trees()
		elseif key == "git diff -z --name-only --no-renames feat...HEAD" then
			return result(0, "file\0")
		elseif key:match("^git check%-ignore") then
			return result(1)
		end
		return result()
	end
	rt.interactive = function()
		error("main sessions must replace the launcher")
	end
	rt.replace = function(argv, options)
		rt.launched[#rt.launched + 1] = { argv = argv, options = options }
		return 0
	end
	rt.files["/plugin/rules/orchestrator.md"] = "Fixture rules"
	return rt
end

local function route(rt, routes)
	local previous = rt.exec
	rt.exec = function(argv, options)
		local found = routes[table.concat(argv, " ")]
		if type(found) == "function" then
			return found(argv, options)
		end
		return found or previous(argv, options)
	end
end

local function with_module(name, value, fn)
	Test.replace(package.loaded, name, value, fn)
end

Test.test("core CLI help, version, errors and lazy routing", function()
	local rt = fake()
	for _, argv in ipairs({
		{},
		{ "help" },
		{ "-h" },
		{ "--help" },
		{ "wt", "--help" },
		{ "pane", "start", "-h" },
		{ "status", "--help" },
		{ "gate", "--help" },
	}) do
		Test.eq(cli.run(rt, argv), { code = 0, out = cli.usage })
	end
	Test.eq(cli.run(rt, { "gate", "--label", "x", "--", "ls", "--help" }).out == cli.usage, false)
	Test.eq(cli.run(rt, { "--version" }).out, "0.3.2\n")
	Test.eq(cli.run(rt, { "-V" }).code, 0)
	Test.eq(cli.run(rt, { "unknown" }).code, 1)
	Test.eq(cli.run(rt, { "completion", "zsh" }).code, 1)
	assert(cli.run(rt, { "completion", "fish" }).out:find("complete -c orc", 1, true))
	assert(cli.usage:find("--transport tui|exec", 1, true))
	assert(
		cli.usage:find(
			"pane review <task> --path <dir> [--skill ponytail-review|ponytail-audit]",
			1,
			true
		)
	)
	assert(
		cli.usage:find(
			"pane close <task> --path <dir> [--force] [--no-review | --review <file> | --validated]",
			1,
			true
		)
	)
	assert(
		cli.run(rt, { "completion", "fish" }).out:find(
			"__fish_seen_subcommand_from pane; and __fish_seen_subcommand_from close' -l review -r",
			1,
			true
		)
	)
	assert(cli.run(rt, { "completion", "fish" }).out:find("-l transport -x -a 'tui exec'", 1, true))
	assert(cli.run(rt, { "completion", "fish" }).out:find("complete -c orc -l no-review\n", 1, true))
	assert(cli.usage:find("pane validate <task> --path <dir> --check <cmd>", 1, true))
	assert(cli.usage:find("[--timing] -- <cmd...>", 1, true))
	local completion = cli.run(rt, { "completion", "fish" }).out
	assert(completion:find("from validate' -l check -r", 1, true))
	assert(completion:find("from start' -l risk -x -a 'non-risky risky'", 1, true))
	assert(completion:find("from close' -l validated", 1, true))
	assert(completion:find("from gate' -l timing", 1, true))
	assert(not cli.run(rt, { "completion", "fish" }).out:find("worker-run", 1, true))
	Test.eq(cli.run(rt, { "worker-run" }).code, 1)
	with_module("orc.workers", {
		worker_run = function(_, file)
			Test.eq(file, "/record.json")
			return { code = 42, out = "", err = "child failed" }
		end,
	}, function()
		Test.eq(cli.run(rt, { "worker-run", "/record.json" }).code, 42)
	end)
	for command, module in pairs({
		pane = "workers",
		context = "context",
		inkdrop = "inkdrop",
		eval = "eval",
	}) do
		with_module("orc." .. module, {
			run = function(_, args)
				Test.eq(args, { "argument" })
				return { code = 0, out = "routed" }
			end,
		}, function()
			Test.eq(cli.run(rt, { command, "argument" }).out, "routed")
		end)
	end
end)

Test.test(
	"core Claude launcher preserves harness args, plugin root, permission defaults and overrides",
	function()
		local rt = fake()
		Test.eq(cli.run(rt, { "claude", "-c", "literal config", "prompt" }).code, 0)
		Test.eq(
			rt.launched[1].argv,
			{ "claude", "--plugin-dir", "/plugin", "--model", "opus", "-c", "literal config", "prompt" }
		)
		Test.eq(rt.launched[1].options.env.ORC_ROLE, "")
		Test.eq(rt.launched[1].options.env.ORC, "1")
		Test.eq(cli.run(rt, { "claude", "--yolo", "--model=sonnet", "--", "--pair" }).code, 0)
		Test.eq(rt.launched[2].argv, {
			"claude",
			"--plugin-dir",
			"/plugin",
			"--dangerously-skip-permissions",
			"--model=sonnet",
			"--",
			"--pair",
		})
		for _, args in ipairs({
			{ "--base", "main" },
			{ "--wt" },
			{ "--level=bad" },
			{ "--yolo=true" },
			{ "--yolo", "--yolo" },
			{ "--pair", "--panes" },
			{ "--pair" },
		}) do
			Test.eq(cli.run(rt, util.list_extend({ "claude" }, args)).code, 1)
		end
		Test.eq(cli.run(rt, { "codex", "--pair" }).code, 1)
	end
)

Test.test("core Claude high mode and Rex mode are explicit per-run options", function()
	local rt = fake()
	rt.env.REX_SESSION, rt.env.REX_BLOCK = "session:1", "block:1"
	for _, name in ipairs({ "implementer", "reviewer", "scoper", "comment-sicko" }) do
		local tools = name == "implementer" and "Read, Write, Edit, Bash" or "Read, Grep, Glob, Bash"
		rt.files["/plugin/agents/" .. name .. ".md"] = "---\nname: "
			.. name
			.. "\ndescription: role\ntools: "
			.. tools
			.. (name == "reviewer" and "\nskills: ponytail:ponytail-review" or "")
			.. "\n---\nBody"
	end
	Test.eq(cli.run(rt, { "claude", "--level", "high", "--pair", "prompt" }).code, 0)
	Test.eq(rt.launched[1].options.env.ORC_PAIR, "1")
	local agents
	for index, word in ipairs(rt.launched[1].argv) do
		if word == "--agents" then
			agents = rt.decode(rt.launched[1].argv[index + 1])
		end
	end
	Test.eq(agents.implementer.model, "opus")
	Test.eq(agents.scoper.model, "opus")
	Test.eq(agents.reviewer.model, "opus")
	Test.eq(agents["comment-sicko"].model, "sonnet")
	Test.eq(agents.scoper.tools, { "Read", "Grep", "Glob", "Bash" })
	Test.eq(agents.implementer.tools, { "Read", "Write", "Edit", "Bash" })
	Test.eq(agents.reviewer.skills, { "ponytail:ponytail-review" })
	Test.eq(agents.scoper.skills, nil)
	Test.eq(cli.run(rt, { "claude", "--panes", "--level=default" }).code, 0)
	Test.eq(rt.launched[2].options.env.ORC_PANES, "1")
	Test.eq(cli.run(rt, { "claude", "--level", "max", "--pair", "prompt" }).code, 0)
	Test.eq(rt.launched[3].options.env.ORC_LEVEL, "max")
	Test.eq(rt.launched[3].argv, rt.launched[1].argv)
end)

Test.test(
	"core levels accept max from flags and environment without native Codex model flags",
	function()
		for _, kind in ipairs({ "claude", "codex" }) do
			local rt = fake()
			rt.env.ORC_LEVEL = "max"
			Test.eq(cli.run(rt, { kind }).code, 0)
			Test.eq(rt.launched[1].options.env.ORC_LEVEL, "max")
			Test.eq(cli.run(rt, { kind, "--level=default" }).code, 0)
			Test.eq(rt.launched[2].options.env.ORC_LEVEL, "default")
			if kind == "codex" then
				assert(not util.tbl_contains(rt.launched[1].argv, "--model"))
				assert(not util.tbl_contains(rt.launched[1].argv, "--agents"))
			end
			local invalid = cli.run(rt, { kind, "--level=bad" })
			Test.eq(invalid.code, 1)
			assert(invalid.err:find("--level must be default, high or max", 1, true))
			Test.eq(#rt.launched, 2)
		end
		assert(cli.usage:find("--level default|high|max", 1, true))
	end
)

Test.test(
	"core launcher automatically enables Rex panes with explicit opt-outs and conflicts",
	function()
		for _, kind in ipairs({ "claude", "codex" }) do
			for _, case in ipairs({
				{ env = {}, args = {}, panes = true },
				{ env = {}, args = { "--no-panes" }, panes = false },
				{ env = { ORC_PANES = "0" }, args = {}, panes = false },
				{ env = { ORC_PANES = "0" }, args = { "--panes" }, panes = true },
				{ env = { ORC_PANES = "1" }, args = { "--no-panes" }, panes = false },
				{ env = { ORC_PANES = "1" }, args = {}, panes = true },
				{ env = { REX_SESSION = "" }, args = {}, panes = true },
				{ env = { REX_SESSION = false }, args = {}, panes = true },
				{ env = { REX_BLOCK = "" }, args = {}, panes = false },
			}) do
				local rt = fake()
				rt.env = util.tbl_extend("force", { REX_SESSION = "s", REX_BLOCK = "b" }, case.env)
				Test.eq(cli.run(rt, util.list_extend({ kind }, case.args)).code, 0)
				Test.eq(rt.launched[1].options.env.ORC_PANES, case.panes and "1" or false)
			end
			local rt = fake()
			for _, args in ipairs({
				{ "--panes", "--no-panes" },
				{ "--no-panes=true" },
				{ "--no-panes", "--no-panes" },
			}) do
				Test.eq(cli.run(rt, util.list_extend({ kind }, args)).code, 1)
			end
		end
		local completion = require("orc.completion").fish()
		assert(completion:find("-l no-panes", 1, true))
		assert(completion:find("start wait prompt review pause close prune", 1, true))
		assert(completion:find("-l skill -x -a 'ponytail-review ponytail-audit'", 1, true))
		assert(completion:find("-l target -r", 1, true))
		assert(completion:find("-l role -x -a 'implementer scoper'", 1, true))
		assert(completion:find("-l level -x -a 'default high max'", 1, true))
	end
)

Test.test(
	"core launcher honors documented environment modes and detects combined conflicts",
	function()
		local rt = fake()
		rt.env.REX_SESSION, rt.env.REX_BLOCK = "s", "b"
		rt.env.ORC_PAIR, rt.env.ORC_LEVEL = "1", "high"
		Test.eq(cli.run(rt, { "claude" }).code, 0)
		Test.eq(rt.launched[1].options.env.ORC_PAIR, "1")
		Test.eq(rt.launched[1].options.env.ORC_LEVEL, "high")
		Test.eq(cli.run(rt, { "claude", "--panes" }).code, 1)
		Test.eq(cli.run(rt, { "codex" }).code, 0)
		Test.eq(rt.launched[2].options.env.ORC_PAIR, false)
		rt.env.ORC_PAIR, rt.env.ORC_PANES = nil, "1"
		Test.eq(cli.run(rt, { "claude", "--level=default" }).code, 0)
		Test.eq(rt.launched[3].options.env.ORC_PANES, "1")
		Test.eq(rt.launched[3].options.env.ORC_LEVEL, "default")
		rt.env.ORC_LEVEL = "bad"
		Test.eq(cli.run(rt, { "claude" }).code, 1)
	end
)

Test.test(
	"core context warns about active foreign checkout owners but permits its own pair",
	function()
		local rt = fake()
		rt.env.REX_SESSION, rt.env.REX_BLOCK = "own", "main"
		with_module("orc.workers", {
			parse_report = require("orc.workers").parse_report,
			owns_checkout = require("orc.workers").owns_checkout,
			collect = function()
				return {
					{ path = "/repo", task = "T1", blockId = "worker", sessionId = "own", state = "working" },
					{ path = "/repo", task = "closed", blockId = "old", state = "closed" },
					{ path = "/repo", task = "scope", role = "scoper", blockId = "scope", state = "working" },
				}
			end,
		}, function()
			assert(hooks.context(rt):find("Another worker owns", 1, true))
			rt.env.ORC_PAIR = "1"
			assert(not hooks.context(rt):find("Another worker owns", 1, true))
		end)
	end
)

Test.test("core hooks context warns from durable worker records without calling Rex", function()
	local rt = fake()
	rt.env.REX_BLOCK = "block:main"
	local name = codec.sha256("/repo\0T1") .. ".json"
	local file = rt.path("/repo", ".orc", "workers", name)
	local record = {
		runId = "current",
		path = "/repo",
		root = "/repo",
		feature = "feature",
		task = "T1",
		sessionId = "session:fixture",
		blockId = "block:worker",
		kind = "codex",
		report = "/repo/.orc/reports/current.md",
		hostId = "host",
		instanceId = "instance",
	}
	for _, state in ipairs({ "working", "error", "closed", "exited" }) do
		record.state = state
		rt.files[file] = rt.encode(record)
		local context = hooks.context(rt)
		local warns = context:find("Another worker owns this checkout (T1, block:worker)", 1, true)
		Test.eq(warns ~= nil, state == "working" or state == "error")
	end
	local rex = require("orc.rex").resolve(rt)
	Test.eq(#util.tbl_filter(function(command)
		return command.argv[1] == rex
	end, rt.commands), 0)
end)

Test.test(
	"core Codex launcher injects context and generated roles without persisted config",
	function()
		local rt = fake()
		rt.files["/plugin/rules/delegated-workflow.md"] = "Detailed workflow fixture"
		rt.files["/plugin/codex/agents/implementer.toml"] =
			'name = "implementer"\ndescription = "role"\n'
		rt.files["/plugin/codex/agents/ignored.txt"] = ""
		Test.eq(cli.run(rt, { "codex", "--yolo", "--sandbox", "workspace-write", "prompt" }).code, 0)
		local joined = table.concat(rt.launched[1].argv, " ")
		assert(joined:find("developer_instructions=", 1, true))
		assert(joined:find(codec.sha256("Fixture rules"), 1, true))
		assert(joined:find("/plugin/rules/delegated-workflow.md", 1, true))
		assert(not joined:find("Detailed workflow fixture", 1, true))
		assert(joined:find('agents.implementer.description="role"', 1, true))
		assert(joined:find("--add-dir /repo/.git", 1, true))
		assert(joined:find("--dangerously-bypass-approvals-and-sandbox", 1, true))
		Test.eq(rt.files["/plugin/rules/orchestrator.md"], "Fixture rules")
		route(rt, { ["git rev-parse --path-format=absolute --git-common-dir"] = result(128) })
		Test.eq(cli.run(rt, { "codex" }).code, 0)
		assert(not table.concat(rt.launched[2].argv, " "):find("--add-dir", 1, true))
	end
)

Test.test("core context resolves rule and guide paths from the invoking root", function()
	local rt = fake()
	local install = runtime.new()
	local rules = assert(install.read(install.path(install.root, "rules/orchestrator.md")))
	local guide = assert(install.read(install.path(install.root, "rules/delegated-workflow.md")))
	local version = util.trim(cli.run(rt, { "--version" }).out)
	rt.env.ORC = "1"
	local read, reads = rt.read, {}
	rt.read = function(path)
		reads[path] = true
		return read(path)
	end
	local fingerprints = {}
	for _, root in ipairs({ "/checkout", "/cached-plugin" }) do
		rt.root = root
		local path = rt.path(root, "rules/orchestrator.md")
		local guide_path = rt.path(root, "rules/delegated-workflow.md")
		local content = rules .. "\n" .. root
		rt.files[path], rt.files[guide_path] = content, guide
		local hash = codec.sha256(content)
		fingerprints[#fingerprints + 1] = hash
		local expected = { path = path, version = version, sha256 = hash }
		for _, scope in ipairs({ "user", "project", "all" }) do
			local result = cli.run(rt, { "context", "--scope", scope, "--json" })
			Test.eq(result.code, 0)
			Test.eq(rt.decode(result.out).orchestratorRule, expected)
		end
		local line = ("Orc runtime orchestrator rule: `%s` (CLI version `%s`, SHA-256 `%s`)."):format(
			path,
			version,
			hash
		)
		assert(cli.run(rt, { "context" }).out:find(line, 1, true))
		for _, level in ipairs({ "default", "high", "max" }) do
			rt.env.ORC_LEVEL = level
			local hook = cli.run(rt, { "hook", "session-start" }, "{}")
			local context = rt.decode(hook.out).hookSpecificOutput.additionalContext
			assert(context:find(line, 1, true))
			local policy = context:gsub("%s+", " ")
			for _, clause in ipairs({
				"low-risk changes directly",
				"read the exact absolute delegated workflow guide path",
				"Never edit beside an active implementer or overwrite another session's work",
				"only with a `done` report and validation evidence",
				"`partial`, `blocked`, idle, and process exit as insufficient",
			}) do
				assert(policy:find(clause, 1, true), clause)
			end
			local discovered = context:match("`(/[^`\n]+/delegated%-workflow%.md)`")
			Test.eq(discovered, guide_path)
			Test.eq(reads[discovered], nil)
			assert(not context:find(guide, 1, true), "delegated guide was injected at startup")
		end
		local procedure = assert(rt.read(guide_path)):gsub("\n  +", " ")
		for level, clauses in pairs({
			Single = { "pane self-review", "one independent review" },
			Cascade = { "escalates after a failed review round" },
			Critique = { "two independent reviews in parallel", "Prefer different vendors" },
		}) do
			local bullet =
				assert(procedure:match("\n%- " .. level .. " ([^\n]+)"), "missing " .. level .. " bullet")
			for _, clause in ipairs(clauses) do
				assert(bullet:find(clause, 1, true), level .. ": " .. clause)
			end
		end
		assert(procedure:find("start a fresh same-vendor reviewer", 1, true))
	end
	assert(fingerprints[1] ~= fingerprints[2])
end)

Test.test("core context reports unavailable rule provenance through warnings", function()
	local path = "/plugin/rules/orchestrator.md"
	local throw = false
	local rt = fake({
		read_error = function(file)
			if file == path then
				if throw then
					error("rule read failed")
				end
				return "permission denied"
			end
		end,
	})
	rt.files["/repo/CLAUDE.md"] = "@missing.md"
	local result = cli.run(rt, { "context", "--scope=user", "--json" })
	Test.eq(result.code, 0)
	local doc = rt.decode(result.out)
	Test.eq(doc.orchestratorRule, { path = path, version = cli.version })
	Test.eq(#doc.findings, 1)
	local item = doc.findings[1]
	Test.eq({ item.harness, item.status, item.name }, { "orc", "warn", "unreadable" })
	Test.eq(item.scope, nil)
	Test.eq(item.detail, path .. ": permission denied")
	result = cli.run(rt, { "context", "--scope=project" })
	Test.eq(result.code, 1)
	assert(result.out:find("broken-import", 1, true))
	assert(result.out:find("SHA-256 `unavailable`", 1, true))
	assert(result.out:find(item.detail, 1, true))
	rt.env.ORC = "1"
	result = cli.run(rt, { "hook", "session-start" }, "{}")
	Test.eq(result.code, 1)
	assert(result.err:find(item.detail, 1, true))

	throw = true
	result = cli.run(rt, { "context", "--scope=user" })
	Test.eq(result.code, 0)
	assert(result.out:find("rule read failed", 1, true))

	with_module("orc.cli", {}, function()
		result = cli.run(rt, { "context", "--scope=project", "--json" })
		Test.eq(result.code, 1)
		doc = rt.decode(result.out)
		Test.eq(doc.orchestratorRule, nil)
		Test.eq(doc.sources[1].path, "/repo/CLAUDE.md")
		assert(doc.findings[#doc.findings].detail:find("Orc CLI version is unavailable", 1, true))
	end)
end)

Test.test("core context and status surface failures loading owned modules", function()
	for _, name in ipairs({ "orc.workers", "orc.inkdrop" }) do
		local previous = package.preload[name]
		package.preload[name] = function()
			error("module '" .. name .. "' not found: fixture")
		end
		local ok, err = xpcall(function()
			with_module(name, nil, function()
				Test.raises("not found: fixture", function()
					hooks.context(fake())
				end)
				if name == "orc.workers" then
					package.loaded[name] = nil
					Test.raises("not found: fixture", function()
						status.collect(fake())
					end)
				end
			end)
		end, debug.traceback)
		package.preload[name] = previous
		assert(ok, err)
	end
end)

Test.test(
	"core generator validates frontmatter, sandbox and drift without writes in check mode",
	function()
		local source =
			'---\nname: reader\ndescription: "Read only"\neffort: max\ntools: Read, Bash\n---\nBody with "quotes"\n'
		local rendered = generator.render(source, "reader.md")
		assert(rendered:find('sandbox_mode = "read-only"', 1, true))
		assert(rendered:find('model_reasoning_effort = "xhigh"', 1, true))
		Test.raises("frontmatter", function()
			generator.render("body", "bad.md")
		end)
		Test.raises("missing name", function()
			generator.render("---\ndescription: test\n---\nbody", "bad.md")
		end)
		Test.raises("missing description", function()
			generator.render("---\nname: a\n---\nbody", "bad.md")
		end)
		Test.raises("invalid codex%-sandbox", function()
			generator.render(source:gsub("effort: max", "codex-sandbox: bad"), "bad.md")
		end)
		assert(
			not generator
				.render(source:gsub("effort: max", "codex-sandbox: inherit"), "a.md")
				:find("sandbox_mode", 1, true)
		)
		assert(
			generator
				.render(source:gsub("effort: max", "codex-sandbox: workspace-write"), "a.md")
				:find('sandbox_mode = "workspace-write"', 1, true)
		)
		assert(
			not generator
				.render(source:gsub("Read, Bash", "Write, Edit"), "a.md")
				:find("sandbox_mode", 1, true)
		)
		local rt = fake()
		rt.files["/plugin/agents/reader.md"], rt.files["/plugin/agents/ignore.txt"] = source, ""
		rt.files["/plugin/codex/agents/extra.toml"] = "old"
		Test.eq(generator.generate(rt, true).code, 1)
		assert(rt.files["/plugin/codex/agents/extra.toml"])
		Test.eq(generator.generate(rt).code, 0)
		Test.eq(rt.files["/plugin/codex/agents/extra.toml"], nil)
		Test.eq(rt.files["/plugin/codex/agents/reader.toml"], rendered)
		Test.eq(generator.generate(rt, true).code, 0)
	end
)

Test.test(
	"core lessons preserve file order, recognize legacy rows and cap approved memory",
	function()
		local text =
			"# Lessons\r\n- [L009] +2 -0 project · feature with spaces · First\r\n- [L001] +3 -1 orc · other · Second\r\n- [L003] +0 -0 project · retired · Gone\r\n- [bad]\r\n- prose\r\n"
		local parsed, malformed = lessons.parse(text)
		Test.eq(#parsed, 3)
		Test.eq(malformed, { 5 })
		Test.eq(lessons.select(parsed, 1)[1].id, "L009")
		Test.eq(#lessons.select(parsed), 2)
		local rt = fake()
		rt.files["/repo/.orc/lessons.md"] = text
		assert(lessons.read(rt):find("First", 1, true))
		assert(not lessons.read(rt):find("Gone", 1, true))
		route(rt, { ["git rev-parse --path-format=absolute --git-common-dir"] = result(128) })
		Test.eq(lessons.read(rt), "")
	end
)

Test.test("core workflow guards classify direct, chained, quoted and wrapped writes", function()
	Test.eq(hooks.role(nil), "main")
	Test.eq(hooks.role(""), "main")
	Test.eq(hooks.role("orc:implementer"), "implementer")
	for _, command in ipairs({
		"git push",
		"git -C /repo push",
		"env A=1 git -c a=b push",
		"command git commit -m x",
		"gh -R owner/repo pr create",
		"gh pr merge",
		"gh pr edit",
		"gh pr close 7",
		"gh pr reopen 7",
		"gh pr comment 7 -b x",
		"gh pr review 7 --approve",
		"gh pr ready 7",
		"gh pr --repo owner/repo close 7",
		"gh pr -R owner/repo merge 7",
		"gh pr --repo=owner/repo close 7",
		"true && git push",
		"false; git commit -m x",
		"(git commit -m x)",
		"sh -c 'git push'",
		'bash -lc "git commit -m x"',
		"rex run -- git push",
		"rex split -- git commit -m x",
		"rex session rename other fix-login",
		"rex session rename -S host",
		"rex session rename fix-login && rex block send x",
		"rex session rename fix-login -- git commit -m x",
		"rex session new fix-login",
		"orc wt merge feat T1",
	}) do
		assert(hooks.decide("implementer", command), command)
	end
	for _, command in ipairs({
		"git status",
		"git diff",
		"gh pr view",
		"gh pr list",
		"gh pr status",
		"gh pr diff 7",
		"gh pr checks 7",
		"gh pr --help",
		"gh pr",
		"gh pr --repo owner/repo view 7",
		"rex ls",
		"rex capture",
		"rex session rename fix-login",
		"env A=1 rex session rename fix-login",
		"echo 'git push'",
		'printf "a;b"',
		"A=1",
		"",
	}) do
		Test.eq(hooks.decide("implementer", command), nil)
	end
	local main_reason = "orc: pushing or managing a pull request needs the user's explicit approval"
	local other_reason =
		"orc: only the main agent may push or manage pull requests, with the user's approval"
	for _, command in ipairs({
		"git push",
		"sh -c 'git commit -m x && git push'",
		"sh -c 'rex open x; git push'",
		"sh -c 'git commit -m x; gh pr edit'",
	}) do
		Test.eq({ hooks.decide("main", command) }, { main_reason, true })
		Test.eq({ hooks.decide("implementer", command) }, { other_reason })
		Test.eq({ hooks.decide("general-purpose", command) }, { other_reason })
	end
	Test.eq(hooks.decide("main", "git commit -m x"), nil)
	Test.eq(hooks.decide("main", "rex run -- git push") ~= nil, true)
	Test.eq(hooks.decide("reviewer", "rex do action") ~= nil, true)
	Test.eq(hooks.decide("comment-sicko", "git commit -m x") ~= nil, true)
	Test.eq(hooks.decide(hooks.role("orc:comment-sicko"), "rex run -- ls") ~= nil, true)
	Test.eq(hooks.decide("main", nil), nil)
end)

Test.test("core workflow guards protect the shared Git stash", function()
	local reason =
		"orc: git stash is shared by every worktree; copy files aside and use git checkout HEAD -- <file> instead"
	for _, command in ipairs({
		"git stash",
		"git stash -u",
		"git stash -m x",
		"git stash push -m x",
		"git stash pop",
		"git stash apply stash@{0}",
		"git stash drop",
		"git stash clear",
		"git -C /repo stash pop",
		"env A=1 git stash pop",
		"sh -c 'git stash'",
		"bash -ec 'git stash'",
		"bash -xc 'git stash'",
		"bash -euc 'git stash'",
		"rex run -- git stash",
		"true && git stash pop",
		"(cd sub && git stash)",
		"echo $(git stash)",
		"sh -c 'git stash; git commit -m x'",
	}) do
		local actual = hooks.decide("implementer", command)
		assert(
			actual == reason,
			command .. " should be denied with stash guidance, got " .. tostring(actual)
		)
	end
	for _, role in ipairs({ "scoper", "reviewer", "comment-sicko" }) do
		Test.eq(hooks.decide(role, "git stash pop"), reason)
	end
	for _, command in ipairs({
		"git stash list",
		"git stash show -p",
		"echo 'git stash'",
		"echo '(git stash)'",
		'echo "a (b) c"',
		"bash -e 'git stash'",
		"bash --rcfile 'git stash'",
		"git status",
	}) do
		Test.eq(hooks.decide("implementer", command), nil)
	end
	for _, role in ipairs({ "main", "general-purpose" }) do
		Test.eq(hooks.decide(role, "git stash"), nil)
		Test.eq(hooks.decide(role, "git stash pop"), nil)
	end
	Test.eq(
		hooks.decide("main", "sh -c 'git stash; git push'"),
		"orc: pushing or managing a pull request needs the user's explicit approval"
	)
end)

Test.test("core guard warns the main Claude agent before a bare cd moves its shell", function()
	for _, command in ipairs({
		"cd sub && x",
		"cd .worktrees/feat--T1; nvim -l test/run.lua",
		"cd /repo/.scratch",
		"(cd sub && x); cd sub",
	}) do
		assert(hooks.drift(command, "/repo/"), command)
	end
	for _, command in ipairs({
		"(cd sub && x)",
		"cd /repo && x",
		"cd /repo/ && x",
		"echo $(cd sub && pwd)",
		"bash -c 'cd sub && x'",
		"echo cd sub",
		"git -C sub status",
	}) do
		Test.eq(hooks.drift(command, "/repo"), nil)
	end
	Test.eq(hooks.drift("cd sub", nil), nil)
	Test.eq(hooks.drift(nil, "/repo"), nil)
	local rt = fake()
	rt.env.ORC, rt.env.CLAUDE_PROJECT_DIR = "1", "/repo"
	local input = { tool_name = "Bash", tool_input = { command = "cd sub && x" } }
	local output = rt.decode(hooks.run(rt, "guard", rt.encode(input)).out).hookSpecificOutput
	Test.eq(output.permissionDecision, nil)
	assert(output.additionalContext:find("(cd sub && cmd)", 1, true))
	for _, case in ipairs({
		{ tool_name = "Bash", agent_type = "orc:implementer", tool_input = input.tool_input },
		{ tool_name = "exec_command", tool_input = input.tool_input },
		{ tool_name = "Bash", tool_input = { command = "(cd sub && x)" } },
	}) do
		Test.eq(hooks.run(rt, "guard", rt.encode(case)).out, "")
	end
end)

Test.test(
	"core hooks gate activation, malformed input, role restrictions and report evidence",
	function()
		local rt = fake()
		Test.eq(hooks.run(rt, "guard", "{}").out, "")
		rt.env.ORC = "1"
		Test.eq(hooks.run(rt, "guard", "invalid").out, "")
		Test.eq(hooks.run(rt, "guard", "null").out, "")
		local denied = hooks.run(
			rt,
			"guard",
			rt.encode({ agent_type = "orc:implementer", tool_input = { command = "git commit -m x" } })
		)
		Test.eq(rt.decode(denied.out).hookSpecificOutput.permissionDecision, "deny")
		assert(rt.files["/repo/.orc/signals.jsonl"]:find('"kind":"deny"', 1, true))
		local signals = rt.files["/repo/.orc/signals.jsonl"]
		local push = { tool_name = "Bash", tool_input = { command = "git push" } }
		local asked = rt.decode(hooks.run(rt, "guard", rt.encode(push)).out).hookSpecificOutput
		Test.eq(
			{ asked.permissionDecision, asked.permissionDecisionReason },
			{ "ask", "orc: pushing or managing a pull request needs the user's explicit approval" }
		)
		Test.eq(rt.files["/repo/.orc/signals.jsonl"], signals)
		for _, extra in ipairs({ { turn_id = "codex-turn" }, { permission_mode = "bypassPermissions" } }) do
			Test.eq(hooks.run(rt, "guard", rt.encode(util.tbl_extend("force", push, extra))).out, "")
		end
		Test.eq(rt.files["/repo/.orc/signals.jsonl"], signals)
		for _, extra in ipairs({
			{ agent_type = "orc:implementer", turn_id = "codex-turn" },
			{ agent_type = "orc:implementer" },
			{ agent_id = "a1" },
			{ agent_id = "a1", agent_type = "plugin:main" },
		}) do
			local case = util.tbl_extend("force", push, extra)
			Test.eq(
				rt.decode(hooks.run(rt, "guard", rt.encode(case)).out).hookSpecificOutput.permissionDecision,
				"deny"
			)
		end
		local background = { command = "npm test", run_in_background = true }
		for _, agent in ipairs({ "orc:reviewer", "orc:scoper", "orc:comment-sicko" }) do
			local reason = rt.decode(
				hooks.run(rt, "guard", rt.encode({ agent_type = agent, tool_input = background })).out
			).hookSpecificOutput.permissionDecisionReason
			assert(reason:find("background", 1, true))
		end
		for _, case in ipairs({
			{ agent_type = "orc:implementer", tool_input = background },
			{ agent_type = "orc:reviewer", tool_input = { command = "rg x" } },
			{ tool_input = background },
		}) do
			Test.eq(hooks.run(rt, "guard", rt.encode(case)).out, "")
		end
		rt.env.ORC_ROLE = "implementer"
		Test.eq(
			rt.decode(
				hooks.run(
					rt,
					"guard",
					rt.encode({ agent_type = "Explore", tool_input = { cmd = "git push" } })
				).out
			).hookSpecificOutput.permissionDecision,
			"deny"
		)
		Test.eq(hooks.run(rt, "session-start", "{}").out, "")
		rt.env.ORC_ROLE = ""
		Test.eq(
			rt.decode(hooks.run(rt, "session-start", "{}").out).hookSpecificOutput.hookEventName,
			"SessionStart"
		)
		Test.eq(hooks.evidence(nil), false)
		Test.eq(hooks.evidence("Status: done. I did not run validation.\nNotes: flaky"), false)
		Test.eq(hooks.evidence("- Status: done\n- Changes: x\n- Validation: nvim -l t -> ok"), true)
		Test.eq(hooks.evidence("**Status:** blocked\n**Validation**\nran tests"), true)
		Test.eq(hooks.evidence("Status: done\nValidation\n"), false)
		Test.eq(hooks.evidence("Status: unknown\nValidation\npass"), false)
		local payload = {
			agent_type = "implementer",
			last_assistant_message = "Status: done\nValidation\nnvim tests passed",
		}
		Test.eq(hooks.run(rt, "subagent-stop", rt.encode(payload)).out, "")
		payload.last_assistant_message = "incomplete"
		Test.eq(rt.decode(hooks.run(rt, "subagent-stop", rt.encode(payload)).out).decision, "block")
		payload.stop_hook_active = true
		Test.eq(hooks.run(rt, "subagent-stop", rt.encode(payload)).out, "")
		Test.eq(cli.run(rt, { "hook" }).code, 1)
		Test.eq(cli.run(rt, { "hook", "guard" }, "{}").code, 0)
	end
)

Test.test("core hooks require validation for needs-context reports", function()
	local rt = fake()
	rt.env.ORC = "1"
	local function stop(message)
		local payload = { agent_type = "implementer", last_assistant_message = message }
		return hooks.run(rt, "subagent-stop", rt.encode(payload)).out
	end
	local report = "Status: needs-context\n"
	Test.eq(stop(report .. "Validation: traced callers"), "")
	local denied = rt.decode(stop(report .. "Validation:\n"))
	Test.eq(denied.decision, "block")
	assert(denied.reason:find("needs-context", 1, true))
end)

Test.test(
	"core hooks read the last handback and surface context flags without trusting output",
	function()
		local rt = fake()
		local part = function(message)
			return rt.encode({
				message = {
					content = {
						{ type = "tool_use", name = "SubagentHandback", input = { message = message } },
					},
				},
			})
		end
		rt.files["/transcript"] = "invalid\n"
			.. part("old")
			.. "\n"
			.. part("Status: done\nValidation\npassed")
		Test.eq(hooks.handback(rt, nil), nil)
		assert(hooks.handback(rt, "/transcript"):find("passed", 1, true))
		rt.env.ORC = "1"
		Test.eq(
			hooks.run(
				rt,
				"subagent-stop",
				rt.encode({ agent_type = "implementer", agent_transcript_path = "/transcript" })
			).out,
			""
		)
		rt.files["/repo/.orc/lessons.md"] = "- [L001] +1 -0 project · feature · Remember\n"
		rt.env.ORC_PAIR, rt.env.REX_SESSION, rt.env.REX_BLOCK, rt.env.ORC_LEVEL = "1", "s", "b", "high"
		route(rt, { ["git status --porcelain"] = result(0, " M file\n") })
		local context = hooks.context(rt)
		assert(
			context:find("Pair mode", 1, true)
				and context:find("Level high (Cascade)", 1, true)
				and context:find("Remember", 1, true)
		)
		rt.env.ORC_PAIR, rt.env.ORC_PANES = nil, "1"
		local pane_context = hooks.context(rt)
		assert(pane_context:find("Pane mode delegates scoping and implementation in Rex.", 1, true))
		assert(not pane_context:find("Pair mode", 1, true))
		rt.env.REX_BLOCK = nil
		Test.raises("Rex terminal", function()
			hooks.context(rt)
		end)
		with_module("orc.workers", {
			event = function(_, input)
				return { code = 0, out = input.value }
			end,
		}, function()
			Test.eq(hooks.run(rt, "worker-event", '{"value":"received"}').out, "received")
		end)
	end
)

Test.test(
	"core plan parser handles documented fields, comments, quotes and missing sections",
	function()
		local plan =
			"Base branch: feat/x # comment\r\n## Decisions\r\nignored\r\n## Tasks\r\n```yaml\r\n- id: T1\r\n  goal: 'Preserve # content' # comment\r\n  size: substantial\r\n  depends_on: [T0, \"T2\"]\r\n  files: [ignored]\r\n```\r\n## Other\r\n- id: wrong\r\n"
		Test.eq(status.parse_base(plan), "feat/x")
		Test.eq(status.parse_base("nothing"), nil)
		Test.eq(status.parse_tasks(plan), {
			{ id = "T1", goal = "Preserve # content", size = "substantial", dependsOn = { "T0", "T2" } },
		})
		Test.eq(status.parse_tasks("## Tasks\n```yml\n- goal: orphan\n```\n"), {})
		Test.eq(status.parse_tasks("## Other\n```yaml\n- id: wrong\n```\n"), {})
	end
)

Test.test(
	"core status joins worktrees, pair workers, reports, nulls, merges and orphan tasks",
	function()
		local rt = fake()
		rt.files["/repo/.scratch/f/plan.md"] =
			"Base branch: feat/x\n## Tasks\n```yaml\n- id: T1\n  goal: Task\n- id: T2\n```\n"
		rt.files["/repo/.scratch/f/merged"] = "T2 abc123\n"
		rt.files["/repo/.scratch/f/inkdrop.json"] = '{"noteId":"note:test"}'
		rt.files["/repo/.scratch/no-plan/log.md"] = "ignore"
		route(rt, {
			[LIST] = trees(
				{ branch = "feat/x--T1", path = "/repo/task" },
				{ branch = "feat/x--orphan", path = "/repo/orphan" },
				{ branch = "unrelated", path = "/other" }
			),
		})
		with_module("orc.workers", {
			collect = function()
				return {
					{
						feature = "f",
						task = "T1",
						runId = "one",
						state = "done",
						path = "/repo/pair",
						reportStatus = "done",
					},
					{
						feature = "f",
						task = "T2",
						runId = "run",
						state = "idle",
						path = "/repo/pair",
						reportStatus = "blocked",
					},
				}
			end,
		}, function()
			local snapshot = status.collect(rt)
			Test.eq(#snapshot.features, 1)
			local feature = snapshot.features[1]
			Test.eq(feature.note, "note:test")
			Test.eq(#feature.tasks, 3)
			Test.eq(feature.tasks[1].report, { status = "done" })
			Test.eq(feature.tasks[1].state, "done")
			Test.eq(feature.tasks[2].state, "merged")
			Test.eq(feature.tasks[2].report, { status = "blocked" })
			Test.eq(feature.tasks[3].state, "worktree")
			Test.eq(feature.tasks[2].agent, { name = "run", state = "idle" })
			Test.eq(feature.tasks[2].worktree, rt.null)
			Test.eq(feature.tasks[2].merged, { commit = "abc123" })
			Test.eq(feature.tasks[3].goal, rt.null)
			Test.eq(rt.decode(status.run(rt, { "--json" }).out).schemaVersion, 1)
			assert(status.run(rt, {}).out:find("f/T2  merged", 1, true))
		end)
		route(rt, { [LIST] = result(1, "", "offline") })
		assert(#status.collect(rt).warnings == 1)
		Test.eq(cli.run(rt, { "status", "--bad" }).code, 1)
	end
)

Test.test(
	"core status reports a shared-base worktree without assigning it to either feature",
	function()
		local rt = fake()
		rt.files["/repo/.scratch/a/plan.md"] = "Base branch: main\n"
		rt.files["/repo/.scratch/b/plan.md"] = "Base branch: main\n"
		route(rt, { [LIST] = trees({ branch = "main--x", path = "/repo/left over" }) })

		local snapshot = rt.decode(status.run(rt, { "--json" }).out)
		Test.eq(snapshot.schemaVersion, 1)
		Test.eq(snapshot.features[1].tasks, {})
		Test.eq(snapshot.features[2].tasks, {})
		Test.eq(#snapshot.warnings, 1)
		assert(snapshot.warnings[1]:find("main--x", 1, true))
		assert(snapshot.warnings[1]:find("/repo/left over", 1, true))
		local plain = status.run(rt, {})
		Test.eq(plain.out, "no tasks\n")
		Test.eq(plain.err, snapshot.warnings[1] .. "\n")
	end
)

Test.test(
	"core status uses worker claims for shared-base orphans and gives plans precedence",
	function()
		local rt = fake()
		rt.files["/repo/.scratch/a/plan.md"] = "Base branch: main\n"
		rt.files["/repo/.scratch/b/plan.md"] = "Base branch: main\n"
		route(rt, { [LIST] = trees({ branch = "main--x", path = "/repo/x" }) })
		with_module("orc.workers", {
			collect = function()
				return { { feature = "b", task = "x", path = "/repo/x", runId = "run", state = "working" } }
			end,
		}, function()
			local snapshot = status.collect(rt)
			Test.eq(snapshot.features[1].tasks, {})
			Test.eq(snapshot.features[2].tasks[1].worktree, "/repo/x")
			Test.eq(snapshot.features[2].tasks[1].state, "working")
			Test.eq(snapshot.warnings, {})

			rt.files["/repo/.scratch/a/plan.md"] = "Base branch: main\n## Tasks\n```yaml\n- id: x\n```\n"
			snapshot = status.collect(rt)
			Test.eq(snapshot.features[1].tasks[1].worktree, "/repo/x")
			Test.eq(snapshot.features[2].tasks, {})
			Test.eq(snapshot.warnings, {})
		end)
	end
)

Test.test("core status matches worker claims by checkout across feature bases", function()
	local rt = fake()
	rt.files["/repo/.scratch/a/plan.md"] = "Base branch: main\n"
	rt.files["/repo/.scratch/b/plan.md"] = "Base branch: feat/b\n"
	route(rt, { [LIST] = trees({ branch = "main--x", path = "/repo/x" }) })
	local worker = { feature = "b", task = "x", path = "/repo/x", runId = "run", state = "working" }
	local workers = { worker }
	with_module("orc.workers", {
		collect = function()
			return workers
		end,
	}, function()
		local snapshot = status.collect(rt)
		Test.eq(snapshot.features[1].tasks, {})
		Test.eq(snapshot.features[2].tasks[1].id, "x")
		Test.eq(snapshot.features[2].tasks[1].branch, "main--x")
		Test.eq(snapshot.features[2].tasks[1].worktree, "/repo/x")
		Test.eq(snapshot.warnings, {})

		worker.task = "assigned"
		snapshot = status.collect(rt)
		Test.eq(snapshot.features[1].tasks, {})
		Test.eq(snapshot.features[2].tasks[1].id, "assigned")
		Test.eq(snapshot.features[2].tasks[1].branch, "main--x")

		local function expect_base_fallback()
			local fallback = status.collect(rt)
			Test.eq(fallback.features[1].tasks[1].worktree, "/repo/x")
			Test.eq(fallback.features[2].tasks, {})
			Test.eq(fallback.warnings, {})
		end
		worker.task, worker.path = "x", "/repo/other"
		expect_base_fallback()
		worker.feature, worker.path = "no-plan", "/repo/x"
		expect_base_fallback()
		workers = {}
		expect_base_fallback()
	end)
end)

Test.test("core status reports task worktrees whose base has no active plan", function()
	local rt = fake()
	route(rt, {
		[LIST] = trees(
			{ branch = "main", path = "/repo" },
			{ branch = "retired--x", path = "/leftover" },
			{ branch = "unrelated", path = "/other" },
			{ path = "/detached" }
		),
	})

	local snapshot = status.collect(rt)
	Test.eq(snapshot.features, {})
	Test.eq(#snapshot.warnings, 1)
	assert(snapshot.warnings[1]:find("retired--x", 1, true))
	assert(snapshot.warnings[1]:find("/leftover", 1, true))
end)

Test.test("core status counts stash entries from the shared repository root", function()
	local rt = fake()
	local listing = result(0, "stash@{0}: WIP on main\nstash@{1}: On feature: saved work\n")
	route(rt, {
		["git stash list"] = function(_, options)
			Test.eq(options and options.cwd, "/repo")
			return listing
		end,
	})

	local warnings = status.collect(rt, "/repo/linked").warnings
	Test.eq(#warnings, 1)
	assert(warnings[1]:find("2 stash entries", 1, true))
	assert(warnings[1]:find("shared by all worktrees", 1, true))
	listing = result(0, "stash@{0}: WIP on main\n")
	assert(status.collect(rt, "/repo/linked").warnings[1]:find("1 stash entry", 1, true))
	listing = result(0)
	Test.eq(status.collect(rt, "/repo/linked").warnings, {})
	listing = result(1, "partial listing\n", "unavailable")
	Test.eq(status.collect(rt, "/repo/linked").warnings, {})
end)

Test.test("core status suggests archiving only features with merged or closed tasks", function()
	local rt = fake()
	rt.files["/repo/.scratch/finished/plan.md"] = "## Tasks\n```yaml\n- id: x\n- id: y\n```\n"
	rt.files["/repo/.scratch/finished/merged"] = "x abc\n"
	rt.files["/repo/.scratch/active/plan.md"] = "## Tasks\n```yaml\n- id: x\n- id: y\n```\n"
	rt.files["/repo/.scratch/active/merged"] = "x def\n"
	rt.files["/repo/.scratch/empty/plan.md"] = "# No tasks\n"
	with_module("orc.workers", {
		collect = function()
			return {
				{ feature = "finished", task = "y", runId = "closed-run", state = "closed" },
				{ feature = "active", task = "y", runId = "done-run", state = "done" },
			}
		end,
	}, function()
		local warnings = status.collect(rt).warnings
		Test.eq(#warnings, 1)
		assert(warnings[1]:find(".scratch/finished", 1, true))
		assert(warnings[1]:find(".scratch/.archive/finished", 1, true))
	end)
end)

Test.test(
	"core status records unique merges, preserves ambiguity and warns on mirror failures",
	function()
		local rt = fake()
		Test.eq(status.record_merge(rt, "feat/x", "T1", "abc"), nil)
		rt.files["/repo/.scratch/f/plan.md"] = "Base branch: feat/x\n"
		Test.eq(status.record_merge(rt, "feat/x", "T1", "abc"), nil)
		Test.eq(rt.files["/repo/.scratch/f/merged"], "T1 abc\n")
		rt.files["/repo/.scratch/f/inkdrop.json"] = "{}"
		with_module("orc.inkdrop", {
			push = function()
				return { code = 1, err = "offline" }
			end,
		}, function()
			assert(status.record_merge(rt, "feat/x", "T2", "def"):find("offline", 1, true))
		end)
		rt.files["/repo/.scratch/g/plan.md"] = "Base branch: feat/x\n"
		assert(status.record_merge(rt, "feat/x", "T3", "ghi"):find("several plans", 1, true))
		assert(not rt.files["/repo/.scratch/f/merged"]:find("T3", 1, true))
	end
)

Test.test(
	"core worktree parser and session creation validate output and preserve user template",
	function()
		local rt = fake()
		Test.eq(wt.branch("feat/x", "T1"), "feat/x--T1")
		Test.raises("invalid task", function()
			wt.branch("feat/x", "../bad")
		end)
		Test.eq(wt.checkout(rt), "/repo")
		wt.ignore(rt)
		assert(rt.files["/repo/.git/info/exclude"]:find(".orc/", 1, true))
		Test.eq(wt.common(rt), "/repo/.git")
		route(
			rt,
			{ ["git rev-parse --path-format=absolute --git-common-dir"] = result(0, "/gitdirs/r\n") }
		)
		Test.eq(wt.root(rt), "/gitdirs")
		wt.ignore(rt)
		assert(rt.files["/gitdirs/r/info/exclude"]:find(".orc/", 1, true))
		route(rt, { ["git rev-parse --path-format=absolute --git-common-dir"] = result(1) })
		Test.eq(wt.common(rt), nil)
		route(rt, {
			["git rev-parse --path-format=absolute --git-common-dir"] = result(0, "/repo/.git\n"),
		})
		route(rt, {
			["git rev-parse --verify --quiet refs/heads/new"] = result(1),
			["wt switch -c new --base main --no-cd --format=json --yes"] = result(0, '{"path":"/new"}'),
			["wt switch existing --no-cd --format=json"] = result(0, '{"path":"/existing"}'),
		})
		Test.eq(wt.session(rt, "new", "main", true).action, "created")
		Test.eq(wt.session(rt, "existing", "ignored").path, "/existing")
		Test.eq(wt.run(rt, { "bad" }).code, 1)
		Test.eq(wt.run(rt, { "session", "existing" }).code, 0)
		Test.eq(wt.run(rt, { "list", "feat/x" }).code, 0)
		Test.eq(wt.run(rt, { "new", "feat/x", "T1" }).code, 1)
		route(rt, { [LIST] = trees({ branch = "main", path = "/m" }, { path = "/d" }) })
		Test.eq(wt.list(rt), { { branch = "main", path = "/m" }, { path = "/d" } })
		-- new validates every id before creating any, then reuses live task worktrees.
		rt.commands = {}
		Test.eq(wt.run(rt, { "new", "feat", "T1", "../bad" }).code, 1)
		for _, command in ipairs(rt.commands) do
			assert(command.argv[1] ~= "wt", "invalid ids must not create worktrees")
		end
		route(rt, {
			[LIST] = trees({ branch = "feat--T1", path = "/t1" }),
			['wt --config-set worktree-path=".worktrees/{{ branch | sanitize }}" switch -c feat--T2 --base feat --no-cd --format=json'] = result(
				0,
				'{"path":"/t2"}'
			),
		})
		Test.eq(wt.run(rt, { "new", "feat", "T1", "T2" }).result, {
			{ task = "T1", branch = "feat--T1", path = "/t1", action = "reused" },
			{ task = "T2", branch = "feat--T2", path = "/t2", action = "created" },
		})
	end
)

Test.test(
	"core worktree merge handles conflict before merge and never deletes its worktree",
	function()
		local rt = fake()
		route(rt, {
			[LIST] = trees({ branch = "feat--T1", path = "/task" }),
			["git merge-base feat HEAD"] = result(0, "base\n"),
			["git rev-list --count base..HEAD"] = result(0, "1\n"),
			["git merge-tree --write-tree --name-only -z feat HEAD"] = result(
				1,
				"tree\0conflict.lua\0\0conflict detail"
			),
		})
		local output = wt.run(rt, { "merge", "feat", "T1", "--message", "feat: work" })
		Test.eq(output.code, 2)
		Test.eq(output.result, { status = "conflict", task = "T1", files = { "conflict.lua" } })
		for _, command in ipairs(rt.commands) do
			assert(not table.concat(command.argv, " "):find("wt remove", 1, true))
		end
		-- A clean single commit is redone so the caller's message always lands on base.
		local message
		for _, command in ipairs(rt.commands) do
			if command.argv[2] == "commit" then
				message = command.argv[4]
				Test.eq(command.options.cwd, "/task")
			end
		end
		Test.eq(message, "feat: work")
		Test.eq(wt.run(rt, { "remove", "feat", "missing" }).code, 1)
	end
)

Test.test("core worktree merge, apply and remove refuse while the task worker writes", function()
	local rt = fake()
	route(rt, { [LIST] = trees({ branch = "feat--T1", path = "/task" }) })
	local state = "working"
	with_module("orc.workers", {
		collect = function()
			return {
				{ task = "T1", path = "/task", state = state },
				{ task = "T2", path = "/other", state = "working" },
			}
		end,
	}, function()
		for _, argv in ipairs({
			{ "merge", "feat", "T1", "--message=x" },
			{ "apply", "feat", "T1" },
			{ "remove", "feat", "T1" },
		}) do
			for _, current in ipairs({ "working", "blocked" }) do
				state, rt.commands = current, {}
				local refused = wt.run(rt, argv)
				Test.eq(refused.code, 1)
				assert(refused.result.stderr:find("is still " .. current, 1, true))
				for _, command in ipairs(rt.commands) do
					assert(command.argv[2] ~= "commit" and command.argv[1] ~= "wt", "must not touch the task")
				end
			end
		end
		state = "idle"
		Test.eq(wt.run(rt, { "remove", "feat", "T1" }).code, 0)
	end)
end)

Test.test(
	"core worktree merge commits dirty tasks, cleans accepted work and reports failures",
	function()
		local rt = fake()
		route(rt, {
			[LIST] = trees({ branch = "feat--T1", path = "/task" }),
			["git merge-base feat HEAD"] = result(0, "base\n"),
			["git rev-list --count base..HEAD"] = result(0, "2\n"),
			["git status --porcelain"] = result(0, " M file\n"),
			["git rev-parse feat"] = result(0, "commit\n"),
		})
		local merged = wt.run(rt, { "merge", "feat", "T1", "--message=feat: work", "--yes" })
		Test.eq(merged.result, { status = "merged", base = "feat", task = "T1", commit = "commit" })
		Test.eq(wt.run(rt, { "remove", "feat", "T1", "--yes" }).result.status, "removed")
		route(rt, { ["git add -A"] = result(1, "", "write denied") })
		assert(
			wt.run(rt, { "merge", "feat", "T1", "--message=x" }).result.stderr
				:find("write denied", 1, true)
		)
		-- A task without changes is never reported merged or removed.
		route(rt, {
			["git add -A"] = result(),
			["git diff -z --name-only --no-renames feat...HEAD"] = result(0, ""),
		})
		rt.commands = {}
		local empty = wt.run(rt, { "merge", "feat", "T1", "--message=x" })
		Test.eq(empty.code, 1)
		assert(empty.result.stderr:find("has no changes", 1, true))
		for _, command in ipairs(rt.commands) do
			Test.eq(command.argv[1] == "wt", false)
		end
	end
)

Test.test("core doctor reports optional integrations and required failures in schema1", function()
	local rt = fake()
	local doctor = require("orc.doctor")
	rt.files["/plugin/hooks/hooks.json"] = "{}"
	Test.eq(doctor.run(rt, { "--json" }).code, 0)
	Test.eq(rt.decode(doctor.run(rt, { "--json" }).out).schemaVersion, 1)
	assert(doctor.run(rt, {}).out:find("luajit", 1, true))
	route(rt, {
		["git --version"] = result(127, "", "missing git"),
		["claude --version"] = result(127),
		["codex --version"] = result(127),
		["rex version"] = result(127),
	})
	Test.eq(doctor.run(rt, {}).code, 1)
	rt.env.ORC_PANES, rt.env.INKDROP_LOCAL_USERNAME, rt.env.INKDROP_LOCAL_PASSWORD =
		"1", "user", "secret"
	with_module("orc.inkdrop", {
		probe = function()
			return { error = "offline" }
		end,
	}, function()
		Test.eq(doctor.run(rt, {}).code, 1)
	end)
	Test.eq(cli.run(rt, { "doctor", "unexpected" }).code, 1)
end)

local function trusted_doctor()
	local rt = fake()
	rt.env.HOME, rt.env.CODEX_HOME = "/home/test", "/codex"
	rt.cwd = "/repo/.worktrees/feat--T1"
	rt.files["/repo/.worktrees/feat--T1/.git"] = "gitdir: /repo/.git/worktrees/feat--T1"
	rt.files["/repo/.worktrees/feat--T2/.git"] = "gitdir: /repo/.git/worktrees/feat--T2"
	rt.files["/repo/.worktrees/README.md"] = "not a worktree"
	local actual = runtime.new()
	rt.files["/plugin/hooks/hooks.json"] =
		assert(actual.read(actual.path(actual.root, "hooks", "hooks.json")))
	rt.files["/codex/config.toml"] = [[
trusted_hash = "outside-a-table"
[hooks.state."orc@orc-nvim:hooks/hooks.json:session_start:0:0"]
trusted_hash = "session"
[hooks.state."orc@orc-nvim:hooks/hooks.json:pre_tool_use:0:0"]
trusted_hash = "pre"
[hooks.state."orc@orc-nvim:hooks/hooks.json:subagent_stop:0:0"]
trusted_hash = "subagent"
[hooks.state."orc@orc-nvim:hooks/hooks.json:user_prompt_submit:0:0"]
trusted_hash = "prompt"
[hooks.state."orc@orc-nvim:hooks/hooks.json:stop:0:0"]
trusted_hash = "stop"
[hooks.state."orc@orc-nvim:hooks/hooks.json:permission_request:0:0"]
trusted_hash = "permission"
[hooks.state."orc@orc-nvim:hooks/hooks.json:post_tool_use:0:0"] # hook table
trusted_hash = 'post' # hash contents are not checked
[projects."/repo/.worktrees/feat--T1"]
trust_level = "trusted"
[projects."/repo/.worktrees/feat--T2"]
trust_level = 'trusted'
]]
	return rt
end

local function doctor_checks(rt)
	local checks = {}
	for _, check in ipairs(require("orc.doctor").collect(rt).checks) do
		checks[check.name] = check
	end
	return checks
end

Test.test(
	"core doctor appends trusted Codex checks without writing config or changing schema",
	function()
		local rt = trusted_doctor()
		local files, env = util.deepcopy(rt.files), util.deepcopy(rt.env)
		for _, name in ipairs({ "write", "append", "mkdir", "rmdir", "remove" }) do
			rt[name] = function()
				error("doctor must be read-only")
			end
		end
		with_module("orc.rex", {
			resolve = function()
				return "/rex/bin/rex"
			end,
		}, function()
			local response = cli.run(rt, { "doctor", "--json" })
			Test.eq(response.code, 0)
			local document = rt.decode(response.out)
			Test.eq(util.tbl_count(document), 2)
			Test.eq(document.schemaVersion, 1)
			local names = {}
			for _, check in ipairs(document.checks) do
				names[#names + 1] = check.name
			end
			Test.eq(names, {
				"luajit",
				"git",
				"wt",
				"claude",
				"codex",
				"rex",
				"plugin",
				"inkdrop-mcp",
				"inkdrop",
				"codex-hooks",
				"codex-worktrees",
			})
			local checks = doctor_checks(rt)
			for _, name in ipairs({ "codex-hooks", "codex-worktrees" }) do
				Test.eq(checks[name].status, "pass")
				Test.eq(checks[name].mark, "✓")
			end
			assert(not response.out:find("outside-a-table", 1, true))
		end)
		Test.eq(rt.files, files)
		Test.eq(rt.env, env)
	end
)

Test.test("core doctor warns for missing or empty event trust scoped to the hook table", function()
	for _, replacement in ipairs({
		"",
		'# trusted_hash = "prompt"',
		'trusted_hash = ""',
		'[other]\ntrusted_hash = "prompt"',
	}) do
		local rt = trusted_doctor()
		rt.files["/codex/config.toml"] =
			rt.files["/codex/config.toml"]:gsub('trusted_hash = "prompt"', replacement)
		local check = doctor_checks(rt)["codex-hooks"]
		Test.eq(check.status, "warn")
		Test.eq(check.mark, "!")
		Test.eq(check.detail, "missing hook trust: user_prompt_submit")
		Test.eq(check.fix, "open Codex, run /hooks and trust orc hooks")
		Test.eq(require("orc.doctor").run(rt, {}).code, 0)
	end
	local rt = trusted_doctor()
	rt.files["/codex/config.toml"] = ""
	Test.eq(
		doctor_checks(rt)["codex-hooks"].detail,
		"missing hook trust: permission_request, post_tool_use, pre_tool_use, session_start, stop, subagent_stop, user_prompt_submit"
	)
	Test.eq(
		doctor_checks(rt)["codex-worktrees"].detail,
		"untrusted task worktrees: /repo/.worktrees/feat--T1, /repo/.worktrees/feat--T2"
	)
end)

Test.test(
	"core doctor handles missing and unreadable Codex config and recovers at the default home",
	function()
		local rt = trusted_doctor()
		local config = rt.files["/codex/config.toml"]
		rt.files["/codex/config.toml"] = nil
		Test.eq(doctor_checks(rt)["codex-hooks"].status, "info")
		Test.eq(doctor_checks(rt)["codex-worktrees"].status, "info")
		rt.env.CODEX_HOME = nil
		local read = rt.read
		rt.read = function(path)
			if path == "/home/test/.codex/config.toml" then
				return nil, "EACCES"
			end
			return read(path)
		end
		Test.eq(doctor_checks(rt)["codex-hooks"].status, "info")
		rt.read = read
		rt.files["/home/test/.codex/config.toml"] = config:gsub("\n", "\r\n")
		Test.eq(doctor_checks(rt)["codex-hooks"].status, "pass")
		Test.eq(doctor_checks(rt)["codex-worktrees"].status, "pass")
		for _, content in ipairs({ "invalid JSON", "null", "{}", '{"hooks":false}' }) do
			rt.files["/plugin/hooks/hooks.json"] = content
			Test.eq(doctor_checks(rt)["codex-hooks"].status, "info")
		end
	end
)

Test.test("core doctor warns for untrusted task worktrees using the main root", function()
	for _, replacement in ipairs({ 'trust_level = "untrusted"', '# trust_level = "trusted"' }) do
		local rt = trusted_doctor()
		rt.files["/codex/config.toml"] =
			rt.files["/codex/config.toml"]:gsub('trust_level = "trusted"', replacement)
		local check = doctor_checks(rt)["codex-worktrees"]
		Test.eq(check.status, "warn")
		Test.eq(check.detail, "untrusted task worktrees: /repo/.worktrees/feat--T1")
		Test.eq(check.fix, "trust the folder in Codex once; orc never writes trust")
	end
	local rt = trusted_doctor()
	rt.files["/repo/.worktrees/feat--T1/.git"], rt.files["/repo/.worktrees/feat--T2/.git"] = nil, nil
	Test.eq(doctor_checks(rt)["codex-worktrees"].status, "info")
	route(rt, { ["git rev-parse --path-format=absolute --git-common-dir"] = result(1) })
	Test.eq(doctor_checks(rt)["codex-worktrees"].detail, "no task worktrees")
end)

Test.test("core doctor skips Codex trust checks when Codex is unavailable", function()
	local rt = trusted_doctor()
	rt.files["/codex/config.toml"] = ""
	route(rt, { ["codex --version"] = result(127) })
	local checks = doctor_checks(rt)
	Test.eq(checks["codex-hooks"], nil)
	Test.eq(checks["codex-worktrees"], nil)
end)

Test.test("core doctor accepts main checkout trust without per-worktree entries", function()
	local rt = trusted_doctor()
	rt.files["/codex/config.toml"] = '[projects."/repo"]\ntrust_level = "trusted"'
	Test.eq(doctor_checks(rt)["codex-worktrees"].status, "pass")
	rt.files["/codex/config.toml"] = '[projects."/repo"]\ntrust_level = "untrusted"'
	Test.eq(doctor_checks(rt)["codex-worktrees"].status, "warn")
end)

Test.test("core doctor compares trusted Codex plugin contents with the installed cache", function()
	local rt = trusted_doctor()
	local cache = "/codex/plugins/cache/orc-nvim/orc/0.3.2/"
	rt.files[cache .. ".git/index"] = "ref"
	rt.files[cache .. "hooks/hooks.json"] = "{}"
	rt.files[cache .. "py/__pycache__/x"] = "z"
	rt.files[cache .. "py/m.pyc"] = "p"
	rt.files[cache .. "py/main.py"] = "code"
	rt.files[cache .. "$HOME.txt"] = "h"
	rt.files["/codex/plugins/cache/orc-nvim/orc/.DS_Store"] = "finder"
	rt.files["/codex/plugins/cache/orc-nvim/orc/README.txt"] = "note"
	local fingerprint = "sha256:7ddd983f1f5cff9a6272e98766a29029b3de70a8fb64e91fafa2fd5596c5a893"
	local config = rt.files["/codex/config.toml"]
	local function check(hash)
		rt.files["/codex/config.toml"] = config:gsub(
			'(trusted_hash = "session")',
			'%1\ntrusted_content_hash = "' .. hash .. '"'
		) .. '[hooks.state."orc@orc-nvim:hooks/hooks.json:session_end:0:0"]\ntrusted_content_hash = "old"\n'
		return doctor_checks(rt)["codex-hooks"]
	end
	Test.eq(check(fingerprint).status, "pass")
	Test.eq(check("sha256:old").detail, "orc plugin cache changed since hook trust: session_start")
	rt.files[cache .. ".git/index"] = "refreshed"
	Test.eq(check(fingerprint).status, "warn")
	rt.files["/codex/plugins/cache/orc-nvim/orc/0.3.1/README.md"] = "old"
	Test.eq(check(fingerprint).status, "pass")
	local list = rt.list
	rt.list = function(path)
		assert(path ~= "/codex/plugins/cache/orc-nvim/orc", "ENOTDIR: not a directory")
		return list(path)
	end
	Test.eq(check("sha256:old").status, "pass")
end)

Test.test("core doctor reports unknown Codex config location without HOME or CODEX_HOME", function()
	local rt = trusted_doctor()
	rt.env.HOME, rt.env.CODEX_HOME = nil, nil
	local read = rt.read
	rt.read = function(path)
		assert(not path:find("config.toml", 1, true), "must not guess the Codex config path")
		return read(path)
	end
	local checks = doctor_checks(rt)
	for _, name in ipairs({ "codex-hooks", "codex-worktrees" }) do
		Test.eq(checks[name].status, "info")
		Test.eq(checks[name].detail, "Codex config location unknown")
	end
	rt.env.CODEX_HOME = "/codex"
	rt.read = read
	Test.eq(doctor_checks(rt)["codex-hooks"].status, "pass")
	Test.eq(doctor_checks(rt)["codex-worktrees"].status, "pass")
end)

Test.test(
	"core update refuses local modifications and only updates installed new marketplaces",
	function()
		local rt = fake()
		route(rt, { ["git status --porcelain"] = result(0, " M local\n") })
		assert(cli.run(rt, { "update" }).err:find("dirty checkout", 1, true))
		route(rt, {
			["git status --porcelain"] = result(),
			["git pull --ff-only"] = result(1, "", "no upstream"),
		})
		Test.eq(cli.run(rt, { "update" }).code, 1)
		for _, codes in ipairs({ { 0, 0, 0 }, { 1, 2, 1 }, { 0, 2, 2 } }) do
			local refreshed = {}
			route(rt, {
				["git pull --ff-only"] = result(0, "updated\n"),
				["claude plugin marketplace list --json"] = result(0, '[{"name":"orc-nvim"}]'),
				["codex plugin marketplace list --json"] = result(
					0,
					'{"marketplaces":[{"name":"orc-nvim"}]}'
				),
				["claude plugin update orc@orc-nvim"] = function(argv)
					refreshed[#refreshed + 1] = argv
					return result(codes[1], "claude output\n", "claude diagnostic\n")
				end,
				["codex plugin add orc@orc-nvim"] = function(argv)
					refreshed[#refreshed + 1] = argv
					return result(codes[2], "codex output\n", "codex diagnostic\n")
				end,
			})
			Test.eq(cli.run(rt, { "update" }), {
				code = codes[3],
				out = "updated\nclaude output\ncodex output\n",
				err = "claude diagnostic\ncodex diagnostic\n",
			})
			Test.eq(refreshed, {
				{ "claude", "plugin", "update", "orc@orc-nvim" },
				{ "codex", "plugin", "add", "orc@orc-nvim" },
			})
		end
		Test.eq(cli.run(rt, { "update", "bad" }).code, 1)
	end
)

Test.test("core update pulls the clone each orc marketplace installs from", function()
	local claude = '[{"name":"orc-nvim","source":"directory","path":"/clone"}]'
	local codex = '{"marketplaces":[{"name":"orc-nvim","root":"/clone",'
		.. '"marketplaceSource":{"sourceType":"local","source":"/clone"}}]}'
	for _, case in ipairs({
		{ status = "", pull = 0, code = 0, pulls = { "/plugin", "/clone" }, updated = 2 },
		{ status = "", pull = 1, code = 1, pulls = { "/plugin", "/clone" }, updated = 0 },
		{ status = " M x\n", code = 1, pulls = { "/plugin" }, updated = 0 },
	}) do
		local rt = fake()
		local pulls, updated = {}, 0
		route(rt, {
			["git status --porcelain"] = function(_, options)
				return result(0, options.cwd == "/clone" and case.status or "")
			end,
			["git pull --ff-only"] = function(_, options)
				pulls[#pulls + 1] = options.cwd
				return result(options.cwd == "/clone" and case.pull or 0)
			end,
			["claude plugin marketplace list --json"] = result(0, claude),
			["codex plugin marketplace list --json"] = result(0, codex),
			["claude plugin update orc@orc-nvim"] = function()
				updated = updated + 1
				return result()
			end,
			["codex plugin add orc@orc-nvim"] = function()
				updated = updated + 1
				return result()
			end,
		})
		local ran = cli.run(rt, { "update" })
		Test.eq({ ran.code, pulls, updated }, { case.code, case.pulls, case.updated })
		assert(case.status == "" or ran.err:find("dirty checkout: /clone", 1, true))
	end
end)

Test.test("core update removes Git metadata from real Codex plugin cache versions only", function()
	local real = runtime.new()
	local home = assert(uv.fs_mkdtemp(real.path(os.getenv("TMPDIR") or "/tmp", "orc-codex-XXXXXX")))
	home = assert(uv.fs_realpath(home))
	local cache = real.path(home, "plugins", "cache", "orc-nvim", "orc")
	local outside = real.path(home, "checkout")
	for _, dir in ipairs({ cache .. "/0.3.2/.git/refs", outside .. "/.git" }) do
		real.mkdir(dir)
	end
	real.write(cache .. "/0.3.2/.git/index", "index")
	real.write(cache .. "/0.3.2/README.md", "readme")
	real.write(outside .. "/.git/index", "keep")
	real.write(cache .. "/.DS_Store", "finder")
	real.write(cache .. "/manual backup/.git/index", "keep")
	assert(uv.fs_symlink(outside, cache .. "/linked"))
	local rt = fake()
	rt.env.CODEX_HOME = home
	rt.list, rt.remove = real.list, real.remove
	local codes = { add = 0 }
	route(rt, {
		["codex plugin marketplace list --json"] = result(0, '{"marketplaces":[{"name":"orc-nvim"}]}'),
		["codex plugin add orc@orc-nvim"] = function()
			return result(codes.add)
		end,
	})
	codes.add = 1
	Test.eq(cli.run(rt, { "update" }).code, 1)
	Test.eq(real.exists(cache .. "/0.3.2/.git/index"), true)
	codes.add = 0
	Test.eq(cli.run(rt, { "update" }).code, 0)
	Test.eq(real.exists(cache .. "/0.3.2/.git"), false)
	Test.eq(real.read(cache .. "/0.3.2/README.md"), "readme")
	Test.eq(real.read(outside .. "/.git/index"), "keep")
	Test.eq(real.read(cache .. "/manual backup/.git/index"), "keep")
	local redirected = real.path(home, "redirected")
	real.mkdir(real.path(outside, "0.3.2", ".git"))
	real.mkdir(real.path(redirected, ".codex", "plugins", "cache", "orc-nvim"))
	assert(
		uv.fs_symlink(outside, real.path(redirected, ".codex", "plugins", "cache", "orc-nvim", "orc"))
	)
	rt.env.CODEX_HOME, rt.env.HOME = "", redirected
	Test.eq(cli.run(rt, { "update" }).code, 0)
	Test.eq(real.exists(real.path(outside, "0.3.2", ".git")), true)
	rt.env.CODEX_HOME = home
	real.mkdir(cache .. "/0.3.2/.git")
	rt.remove = function()
		error("EACCES: permission denied", 0)
	end
	local failed = cli.run(rt, { "update" })
	Test.eq({ failed.code, failed.err }, { 1, "orc update: EACCES: permission denied\n" })
	real.remove(home)
end)

Test.test("core update refreshes every Claude scope that has orc installed", function()
	local update = "claude plugin update orc@orc-nvim"
	for _, case in ipairs({
		{
			installs = {
				{ id = "orc@orc-nvim", scope = "user" },
				{ id = "orc@orc-nvim", scope = "project", projectPath = "/dots" },
				{ id = "orc@orc-nvim", scope = "local", projectPath = "/work" },
				{ id = "orc@orc-nvim", scope = "project" },
				{ id = "orc@orc-nvim", scope = "managed", projectPath = "/managed" },
				{ id = "other@orc-nvim", scope = "user" },
				"bad",
			},
			code = 1,
			expected = {
				{ argv = { "claude", "plugin", "update", "orc@orc-nvim", "--scope", "user" } },
				{
					argv = { "claude", "plugin", "update", "orc@orc-nvim", "--scope", "project" },
					cwd = "/dots",
				},
				{
					argv = { "claude", "plugin", "update", "orc@orc-nvim", "--scope", "local" },
					cwd = "/work",
				},
			},
		},
		{
			installs = { { id = "other@orc-nvim", scope = "user" } },
			code = 0,
			expected = { { argv = { "claude", "plugin", "update", "orc@orc-nvim" } } },
		},
	}) do
		local rt = fake()
		local refreshed = {}
		local function record(code)
			return function(argv, options)
				refreshed[#refreshed + 1] = { argv = argv, cwd = options and options.cwd }
				return result(code)
			end
		end
		route(rt, {
			["claude plugin marketplace list --json"] = result(0, '[{"name":"orc-nvim"}]'),
			["claude plugin list --json"] = result(0, rt.encode(case.installs)),
			[update] = record(0),
			[update .. " --scope user"] = record(0),
			[update .. " --scope project"] = record(1),
			[update .. " --scope local"] = record(0),
		})
		Test.eq(cli.run(rt, { "update" }).code, case.code)
		Test.eq(refreshed, case.expected)
	end
end)

Test.test("core Git root helpers distinguish linked worktrees from the main checkout", function()
	local dir = assert(uv.fs_realpath(Test.temp()))
	local rt = runtime.new({ cwd = dir })
	for _, command in ipairs({
		{ "git", "init", "-b", "main" },
		{ "git", "config", "user.name", "test" },
		{ "git", "config", "user.email", "test@example.invalid" },
		{ "git", "-c", "commit.gpgsign=false", "commit", "--allow-empty", "-m", "fixture" },
		{ "git", "worktree", "add", "-b", "worker", dir .. "/linked" },
	}) do
		Test.eq(rt.exec(command).code, 0)
	end
	Test.eq(wt.root(rt, dir .. "/linked"), dir)
	Test.eq(wt.checkout(rt, dir .. "/linked"), dir .. "/linked")
	wt.ignore(rt, dir .. "/linked")
	assert(rt.read(dir .. "/.git/info/exclude"):find(".orc/", 1, true))
	local outside = runtime.new({ cwd = "/" })
	Test.eq(wt.root(outside), nil)
	Test.eq(wt.checkout(outside), nil)
end)

Test.test("core apply stages non-ASCII paths and fix-round deltas with real Git", function()
	local dir = assert(uv.fs_realpath(Test.temp()))
	local task = dir .. "/.worktrees/T1"
	local rt = runtime.new({ cwd = dir })
	local function run(cwd, ...)
		local done = rt.exec({ "git", ... }, { cwd = cwd })
		assert(done.code == 0, done.stderr)
		return done.stdout
	end
	run(dir, "init", "-b", "main")
	run(dir, "config", "user.name", "test")
	run(dir, "config", "user.email", "test@example.invalid")
	run(dir, "config", "commit.gpgsign", "false")
	rt.write(dir .. "/é.txt", "base\n")
	run(dir, "add", "-A")
	run(dir, "commit", "-m", "fixture")
	run(dir, "worktree", "add", "-b", "main--T1", task)
	rt.write(task .. "/é.txt", "round 1\n")
	rt.write(task .. "/mới tệp.txt", "new\n")
	local first = wt.run(rt, { "apply", "main", "T1" })
	Test.eq(first.result, {
		status = "applied",
		base = "main",
		task = "T1",
		files = { "mới tệp.txt", "é.txt" },
	})
	Test.eq(run(dir, "diff", "--cached", "-z", "--name-only"), "mới tệp.txt\0é.txt\0")
	-- A fix round on an untouched earlier apply stages only its delta.
	rt.write(task .. "/é.txt", "round 2\n")
	local delta = wt.run(rt, { "apply", "main", "T1" })
	Test.eq(delta.code, 0)
	Test.eq(delta.result.incremental, true)
	Test.eq(delta.result.files, { "é.txt" })
	Test.eq(rt.read(dir .. "/é.txt"), "round 2\n")
	Test.eq(run(dir, "diff", "-z", "--name-only"), "")
	-- A user edit since the last apply is named as a conflict and left untouched.
	rt.write(dir .. "/é.txt", "user\n")
	rt.write(task .. "/é.txt", "round 3\n")
	local touched = wt.run(rt, { "apply", "main", "T1" })
	Test.eq(touched.code, 2)
	Test.eq(touched.result.files, { "é.txt" })
	Test.eq(rt.read(dir .. "/é.txt"), "user\n")
	Test.eq(run(dir, "rev-list", "--count", "main"), "1\n")
end)

Test.test("core CLI entrypoints emit clean machine output and propagate failures", function()
	local rt = runtime.new()
	Test.replace(package, "path", package.path)
	local out, err, exit = "", "", nil
	Test.replace(io, "stdout", {
		write = function(_, text)
			out = out .. text
		end,
		flush = function() end,
	})
	Test.replace(io, "stderr", {
		write = function(_, text)
			err = err .. text
		end,
		flush = function() end,
	})
	Test.replace(io, "stdin", {
		read = function()
			return "{}"
		end,
	})
	Test.replace(os, "exit", function(code)
		exit = code
	end)
	local ok, failure = xpcall(function()
		Test.replace(_G, "arg", { [0] = rt.path(rt.root, "bin", "orc"), "--version" })
		dofile(arg[0])
		Test.eq(out, "0.3.2\n")
		Test.eq(err, "")
		Test.eq(exit, 0)
		Test.replace(_G, "arg", { [0] = rt.path(rt.root, "bin", "orc"), "unknown" })
		dofile(arg[0])
		Test.eq(exit, 1)
		assert(err:find("unknown command", 1, true))
		Test.replace(_G, "arg", { [0] = rt.path(rt.root, "bin", "orc"), "hook", "guard" })
		dofile(arg[0])
		Test.eq(exit, 0)
		Test.replace(_G, "arg", { [0] = rt.path(rt.root, "scripts", "gen-agents.lua"), "--check" })
		dofile(arg[0])
		Test.eq(exit, 0)
		Test.replace(_G, "arg", { [0] = rt.path(rt.root, "scripts", "gen-agents.lua") })
		dofile(arg[0])
		Test.eq(exit, 0)
		Test.replace(_G, "arg", { [0] = rt.path(rt.root, "scripts", "gen-agents.lua"), "--unknown" })
		Test.raises("usage", function()
			dofile(arg[0])
		end)
	end, debug.traceback)
	assert(ok, failure)
end)

Test.test("core launcher switches session cwd before starting the native harness", function()
	local rt = fake()
	route(rt, { ["wt switch existing --no-cd --format=json"] = result(0, '{"path":"/session"}') })
	Test.eq(cli.run(rt, { "claude", "--wt=existing" }).code, 0)
	Test.eq(rt.launched[1].options.cwd, "/session")
	local source = "---\nname: lone\ndescription: d\n---\nbody"
	Test.eq(generator.render(source, "lone.md"):find("sandbox_mode", 1, true), nil)
	Test.eq(generator.generate(fake(), true).code, 0)
end)

Test.test(
	"core worktree creation, listing and post-merge receipts use canonical task branches",
	function()
		local rt = fake()
		route(rt, {
			['wt --config-set worktree-path=".worktrees/{{ branch | sanitize }}" switch -c feat--T1 --base feat --no-cd --format=json'] = result(
				0,
				'{"path":"/task"}'
			),
			["git merge-base feat HEAD"] = result(0, "base\n"),
			["git rev-list --count base..HEAD"] = result(0, "0\n"),
			["git rev-parse feat"] = result(0, "sha\n"),
		})
		Test.eq(
			wt.run(rt, { "new", "feat", "T1" }).result,
			{ { task = "T1", branch = "feat--T1", path = "/task", action = "created" } }
		)
		route(rt, {
			[LIST] = trees({ branch = "feat--T1", path = "/task" }, { branch = "other", path = "/else" }),
		})
		Test.eq(#wt.run(rt, { "list", "feat" }).result, 1)
		rt.files["/repo/.scratch/feature/plan.md"] = "Base branch: feat\n"
		local merged = cli.run(rt, { "wt", "merge", "feat", "T1", "--message=x", "--base", "other" })
		Test.eq(merged.code, 0)
		Test.eq(merged.result.base, "feat")
		Test.eq(merged.result.task, "T1")
		Test.eq(rt.files["/repo/.scratch/feature/merged"], "T1 sha\n")
		Test.eq(wt.run(rt, { "list", "feat", "extra" }).code, 1)
		route(rt, {
			["git check-ignore -q .orc/x"] = result(),
			["git check-ignore -q .scratch/x"] = result(),
			["git check-ignore -q .worktrees/x"] = result(),
		})
		local prior = rt.files["/repo/.git/info/exclude"]
		wt.ignore(rt)
		Test.eq(rt.files["/repo/.git/info/exclude"], prior)
	end
)

Test.test("core merge aborts rebase conflicts and retains nonempty cleanup leftovers", function()
	local rt = fake()
	route(rt, {
		[LIST] = trees({ branch = "feat--T1", path = "/task" }),
		["git merge-base feat HEAD"] = result(0, "base\n"),
		["git rev-list --count base..HEAD"] = result(0, "1\n"),
		["wt -C /task merge feat --no-commit --no-remove"] = result(1, "", "conflict"),
		["git rev-parse --git-path rebase-merge"] = result(0, ".git/rebase-merge\n"),
		["git diff -z --name-only --diff-filter=U"] = result(0, "a.lua\0b.lua\0"),
	})
	rt.files["/task/.git/rebase-merge"] = "present"
	local conflict = wt.run(rt, { "merge", "feat", "T1", "--message=x" })
	Test.eq(conflict.result.files, { "a.lua", "b.lua" })
	Test.eq(conflict.code, 2)
	rt.files["/task/.git/rebase-merge"] = nil
	Test.eq(wt.run(rt, { "merge", "feat", "T1", "--message=x" }).code, 1)
	route(rt, {
		["wt -C /task merge feat --no-commit --no-remove"] = result(),
		["git rev-parse feat"] = result(0, "sha\n"),
	})
	rt.files["/task"], rt.files["/task/unrelated"] = "directory", "must retain"
	rt.files["/repo/.scratch/feature/plan.md"] = "Base branch: feat\n"
	-- The merge landed, so leftover cleanup is a warning and the receipt is still recorded.
	local leftover = cli.run(rt, { "wt", "merge", "feat", "T1", "--message=x" })
	Test.eq(leftover.code, 0)
	Test.eq(leftover.result.status, "merged")
	assert(leftover.result.warning:find("worktree remains", 1, true))
	Test.eq(rt.files["/repo/.scratch/feature/merged"], "T1 sha\n")
	Test.eq(rt.files["/task/unrelated"], "must retain")
	rt.files["/task/unrelated"] = nil
	Test.eq(wt.run(rt, { "merge", "feat", "T1", "--message=x" }).code, 0)
	Test.eq(rt.files["/task"], nil)
end)

Test.test("core apply stages a task without committing base or recording a merge", function()
	local rt = fake()
	local diff, local_status, branch = "a.lua\0new.lua\0", " M b.lua\0?? notes/\0", "feat\n"
	local applied = result(1)
	route(rt, {
		["git rev-parse --verify --quiet refs/orc/applied/feat--T1^{commit}"] = function()
			return applied
		end,
		["git rev-parse HEAD"] = result(0, "s2\n"),
		[LIST] = trees({ branch = "feat--T1", path = "/task" }),
		["git rev-parse --abbrev-ref HEAD"] = function()
			return result(0, branch)
		end,
		["git merge-base feat HEAD"] = result(0, "base\n"),
		["git rev-list --count base..HEAD"] = result(0, "0\n"),
		["git status --porcelain"] = result(0, " M a.lua\n"),
		["git diff -z --name-only --no-renames feat...HEAD"] = function()
			return result(0, diff)
		end,
		["git status --porcelain -z --no-renames"] = function()
			return result(0, local_status)
		end,
	})
	local function ran(command)
		for _, call in ipairs(rt.commands) do
			if table.concat(call.argv, " ") == command then
				return call
			end
		end
	end
	rt.files["/repo/.scratch/feature/plan.md"] = "Base branch: feat\n"
	local first = cli.run(rt, { "wt", "apply", "feat", "T1" })
	Test.eq(first.code, 0)
	Test.eq(first.result, {
		status = "applied",
		base = "feat",
		task = "T1",
		files = { "a.lua", "new.lua" },
	})
	Test.eq(ran("git commit -m orc: apply T1").options.cwd, "/task")
	Test.eq(ran("git merge --squash feat--T1").options.cwd, "/repo")
	Test.eq(ran("wt -C /task merge feat --no-commit --no-remove"), nil)
	Test.eq(rt.files["/repo/.scratch/feature/merged"], nil)
	Test.eq(ran("git update-ref refs/orc/applied/feat--T1 s2").options.cwd, "/repo")
	-- A fix round on top of an untouched earlier apply lands only its delta.
	local since, edited = "a.lua\0c.lua\0", ""
	applied = result(0, "s1\n")
	route(rt, {
		["git diff -z --name-only --no-renames s1 s2"] = function()
			return result(0, since)
		end,
		["git diff -z --name-only --no-renames s1 -- a.lua c.lua"] = function()
			return result(0, edited)
		end,
		["git diff -z --name-only --no-renames s1 -- a.lua new.lua"] = function()
			return result(0, edited)
		end,
		["git diff --binary --no-renames s1 s2"] = result(0, "patch\n"),
	})
	rt.commands, local_status = {}, "M  a.lua\0A  new.lua\0"
	local delta = wt.run(rt, { "apply", "feat", "T1" })
	Test.eq(delta.result.incremental, true)
	Test.eq(delta.result.files, { "a.lua", "c.lua" })
	Test.eq(ran("git apply --binary").options.stdin, "patch\n")
	assert(ran("git add -A -- a.lua c.lua"))
	Test.eq(ran("git merge --squash feat--T1"), nil)
	since = ""
	assert(wt.run(rt, { "apply", "feat", "T1" }).result.stderr:find("already applied", 1, true))
	-- Edits made after the earlier apply are named instead of the applied files.
	since, edited, rt.commands = "a.lua\0c.lua\0", "a.lua\0", {}
	local touched = wt.run(rt, { "apply", "feat", "T1" })
	Test.eq(touched.code, 2)
	Test.eq(touched.result.files, { "a.lua" })
	Test.eq(ran("git apply --binary"), nil)
	-- A discarded earlier apply falls back to a full squash merge.
	since, edited, local_status, rt.commands = "", "a.lua\0", "", {}
	Test.eq(wt.run(rt, { "apply", "feat", "T1" }).result.incremental, nil)
	assert(ran("git merge --squash feat--T1"))
	applied, rt.commands, local_status = result(1), {}, "M  new.lua\0"
	local overlap = wt.run(rt, { "apply", "feat", "T1", "--message", "task" })
	Test.eq(overlap.code, 2)
	Test.eq(overlap.result, { status = "conflict", task = "T1", files = { "new.lua" } })
	Test.eq(ran("git merge --squash feat--T1"), nil)
	diff = ""
	assert(wt.run(rt, { "apply", "feat", "T1" }).result.stderr:find("no changes", 1, true))
	branch = "main\n"
	assert(wt.run(rt, { "apply", "feat", "T1" }).result.stderr:find("not feat", 1, true))
	assert(hooks.decide("implementer", "orc wt apply feat T1"))
	rt.commands = {}
	Test.eq(wt.run(rt, { "remove", "feat", "T1" }).code, 0)
	assert(ran("git update-ref -d refs/orc/applied/feat--T1"))
end)

Test.test(
	"core status covers empty plans, orphan-only worktrees and malformed note links",
	function()
		local rt = fake()
		with_module("orc.workers", {
			parse_report = require("orc.workers").parse_report,
			collect = function()
				return {}
			end,
		}, function()
			Test.eq(status.run(rt, {}).out, "no features\n")
			rt.files["/repo/.scratch/.archive/done/plan.md"] = "## Tasks\n```yaml\n- id: T1\n```\n"
			Test.eq(status.run(rt, {}).out, "no features\n")
			rt.files["/repo/.scratch/empty/plan.md"] = "# No tasks\n"
			Test.eq(status.run(rt, {}).out, "no tasks\n")
			rt.files["/repo/.scratch/empty/inkdrop.json"] = "malformed"
			Test.eq(status.collect(rt).features[1].note, rt.null)
			rt.files["/repo/.scratch/empty/inkdrop.json"] = "null"
			Test.eq(status.collect(rt).features[1].note, rt.null)
			route(rt, {
				[LIST] = trees({ branch = "empty--orphan", path = "/orphan" }),
			})
			Test.eq(status.collect(rt).features[1].tasks[1].branch, "empty--orphan")
			assert(status.run(rt, {}).out:find("worktree", 1, true))
			rt.files["/orphan/.orc/report.md"] = "Status: partial\n"
			Test.eq(status.collect(rt).features[1].tasks[1].report, rt.null)
			assert(status.run(rt, {}).out:find("worktree", 1, true))
		end)
		Test.eq(
			status.parse_tasks(
				"## Tasks\n```yaml\n  goal: before task\n- id: x # comment\n  depends_on: []\n```"
			)[1].dependsOn,
			{}
		)
		Test.eq(
			status.parse_tasks('## Tasks\n```yaml\n- id: "unterminated\n```')[1].id,
			'"unterminated'
		)
	end
)

Test.test("core hooks cover escaped arguments, safe shells and report fallback shapes", function()
	for _, command in ipairs({
		"echo escaped\\ word",
		"sh",
		"sh -c ''",
		"bash --version",
		"sh -c 'echo safe'",
		"git --version",
		"gh issue list",
		"gh pr view",
		"rex",
		"rex run -- true",
		"orc wt list feature",
	}) do
		local denied = hooks.decide("main", command)
		Test.eq(denied, nil)
	end
	assert(hooks.decide("implementer", "sh -c 'git push; echo after'"))
	local nested = "git status"
	for _ = 1, 7 do
		nested = "sh -c " .. string.format("%q", nested)
	end
	assert(hooks.decide("implementer", nested))
	local rt = fake()
	rt.files["/transcript"] = table.concat({
		"null",
		"{}",
		'{"message":{"content":"text"}}',
		'{"message":{"content":[null,{}, {"type":"tool_use","name":"other"}]}}',
	}, "\n")
	Test.eq(hooks.handback(rt, "/transcript"), nil)
	with_module("orc.inkdrop", {
		flag = function()
			return { id = "book:x", name = "Notebook" }
		end,
	}, function()
		assert(hooks.context(rt):find("Notebook", 1, true))
	end)
end)

Test.test("core doctor probes connected Rex and Inkdrop without exposing credentials", function()
	local rt = fake()
	rt.files["/plugin/hooks/hooks.json"] = "{}"
	rt.env.ORC_PAIR, rt.env.INKDROP_LOCAL_USERNAME, rt.env.INKDROP_LOCAL_PASSWORD =
		"1", "user", "private"
	local rex = require("orc.rex")
	Test.replace(
		package.loaded,
		"orc.rex",
		util.tbl_extend("force", rex, {
			resolve = function()
				return "rex"
			end,
		})
	)
	with_module("orc.inkdrop", {
		probe = function()
			return { version = "6" }
		end,
	}, function()
		local document = require("orc.doctor").collect(rt)
		assert(rt.encode(document):find("connected", 1, true))
		assert(rt.encode(document):find("v6", 1, true))
		assert(not rt.encode(document):find("private", 1, true))
		route(rt, { ["rex whoami --json"] = result(1) })
		Test.eq(require("orc.doctor").run(rt, {}).code, 1)
	end)
end)

Test.test("core update tolerates unavailable or malformed marketplace inventories", function()
	for _, listing in ipairs({
		result(127),
		result(0, "bad JSON"),
		result(0, "null"),
		result(0, "[]"),
		result(0, '[{"name":"unrelated"}]'),
	}) do
		local rt = fake()
		route(rt, {
			["claude plugin marketplace list --json"] = listing,
			["codex plugin marketplace list --json"] = listing,
		})
		Test.eq(cli.run(rt, { "update" }).code, 0)
		for _, command in ipairs(rt.commands) do
			assert(not table.concat(command.argv, " "):find("plugin update", 1, true))
			assert(not table.concat(command.argv, " "):find("plugin add", 1, true))
		end
	end
	Test.eq(cli.run(fake(), { "wt", "bad" }).code, 1)
	Test.eq(cli.run(fake(), { "hook", "guard" }).code, 0)
	Test.eq(cli.run(fake(), { "completion" }).code, 1)
	local rt = fake()
	rt.files["/plugin/agents/ignored.txt"] = "ignored"
	Test.eq(cli.run(rt, { "claude", "--level=high" }).code, 0)
	rt.files["/plugin/codex/agents/empty.toml"] = "name = 'empty'"
	Test.eq(cli.run(rt, { "codex" }).code, 0)
end)

Test.test("core merge receipts warn without changing a completed merge's exit status", function()
	local rt = fake()
	local response = {
		code = 0,
		out = "merged\n",
		result = { status = "merged", base = "main", task = "T1", commit = "sha" },
	}
	with_module("orc.worktrees", {
		run = function()
			return response
		end,
	}, function()
		with_module("orc.status", {
			record_merge = function()
				return "ambiguous plans"
			end,
		}, function()
			local found = cli.run(rt, { "wt", "merge", "main", "T1", "--message=x" })
			Test.eq(found.code, 0)
			assert(found.err:find("ambiguous plans", 1, true))
		end)
		with_module("orc.status", {
			record_merge = function()
				error("disk failed")
			end,
		}, function()
			Test.eq(cli.run(rt, { "wt", "merge", "main", "T1", "--message=x" }).code, 0)
		end)
	end)
end)

Test.test(
	"core status tolerates malformed note metadata and reports pending and live tasks",
	function()
		local rt = fake()
		rt.files["/repo/.scratch/f/plan.md"] =
			"## Tasks\n```yaml\n- id: T1\n  depends_on: missing-list\n- id: T2\n```\n"
		rt.files["/repo/.scratch/else/log.md"] = "no plan"
		with_module("orc.workers", {
			parse_report = require("orc.workers").parse_report,
			collect = function()
				return { { feature = "f", task = "T2", runId = "run", state = "working", path = "/pair" } }
			end,
		}, function()
			for _, note in ipairs({ "{}", '{"noteId":1}', '{"noteId":"wrong"}' }) do
				rt.files["/repo/.scratch/f/inkdrop.json"] = note
				Test.eq(status.collect(rt).features[1].note, rt.null)
			end
			local text = status.run(rt, {}).out
			assert(text:find("f/T1  pending", 1, true))
			assert(text:find("f/T2  working", 1, true))
			route(rt, { [LIST] = result(1, "", "unavailable") })
			assert(status.run(rt, {}).err:find("unavailable", 1, true))
		end)
		with_module("orc.inkdrop", {
			push = function()
				return { code = 0 }
			end,
		}, function()
			Test.eq(status.record_merge(rt, "f", "T1", "sha"), nil)
		end)
		with_module("orc.inkdrop", {
			push = function()
				return { code = 1, error = "HTTP failed" }
			end,
		}, function()
			assert(status.record_merge(rt, "f", "T1", "sha"):find("HTTP failed", 1, true))
		end)
		with_module("orc.inkdrop", {
			push = function()
				return { code = 1 }
			end,
		}, function()
			assert(status.record_merge(rt, "f", "T1", "sha"):find("unknown error", 1, true))
		end)
		rt.env.ORC_INKDROP = "0"
		Test.eq(status.record_merge(rt, "f", "T1", "sha"), nil)
	end
)

Test.test("core context injects only the active level with its routing instructions", function()
	for _, case in ipairs({
		{
			pattern = "Single",
			guidance = { "one implementer per task", "independent review for risky diffs", "public APIs" },
		},
		{
			level = "default",
			pattern = "Single",
			guidance = { "security", "concurrency", "migrations", "delegated guide for fallback" },
		},
		{
			level = "high",
			pattern = "Cascade",
			guidance = { "Escalate after a failed review round" },
		},
		{
			level = "max",
			pattern = "Critique",
			guidance = {
				"every substantial diff",
				"two independent reviews in parallel",
				"different vendors when available",
				"same implementer",
			},
		},
	}) do
		local rt = fake()
		rt.env.ORC_LEVEL = case.level
		local context = hooks.context(rt)
		assert(context:lower():find("deterministic checks first", 1, true))
		for _, pattern in ipairs({ "Single", "Cascade", "Critique" }) do
			Test.eq(context:find("(" .. pattern .. ")", 1, true) ~= nil, pattern == case.pattern)
		end
		for _, guidance in ipairs(case.guidance) do
			assert(context:find(guidance, 1, true), guidance)
		end
	end
end)

Test.test(
	"core lessons rank by score and denied hooks tolerate unavailable signal storage",
	function()
		local parsed =
			lessons.parse("- [L001] +1 -0 project · f · Lower\n- [L002] +4 -0 orc · f · Higher\n")
		Test.eq(lessons.select(parsed)[1].id, "L002")
		Test.eq(hooks.role(":"), ":")
		local rt = fake()
		rt.env.ORC = "1"
		route(rt, { ["git rev-parse --path-format=absolute --git-common-dir"] = result(128) })
		Test.eq(
			rt.decode(
				hooks.run(
					rt,
					"guard",
					'{"agent_type":"general-purpose","tool_input":{"command":"git push"}}'
				).out
			).hookSpecificOutput.permissionDecision,
			"deny"
		)
		rt.files["/transcript"] = "{}"
		Test.eq(hooks.handback(rt, "/transcript"), nil)
		Test.eq(hooks.run(rt, "subagent-stop", '{"agent_type":"reviewer"}').out, "")
		assert(hooks.context(rt):find("Fixture rules\n\nCLI: `/plugin/bin/orc`.", 1, true) == 1)
	end
)

Test.test(
	"core worktrees validate references and preserve cwd and quiet error diagnostics",
	function()
		for _, base in ipairs({ "", "-option" }) do
			Test.raises("invalid base", function()
				wt.branch(base, "T")
			end)
		end
		local rt = fake()
		route(rt, {
			[LIST] = trees({ path = "/orphan" }),
			["wt switch existing --no-cd --format=json"] = result(0, '{"path":"/session"}'),
		})
		Test.eq(#wt.run(rt, { "list", "base" }).result, 0)
		Test.eq(wt.session(rt, "existing", nil, false, "/explicit").path, "/session")
		Test.eq(wt.list(rt, "/explicit")[1].path, "/orphan")
		Test.raises("needs a branch", function()
			wt.session(rt, Test.invalid(nil))
		end)
		route(rt, { [LIST] = result(1, "quiet error", "") })
		Test.raises("quiet error", function()
			wt.list(rt)
		end)
		local source = "---\nname: editor\ndescription: role\ntools: Edit\n---\nbody"
		assert(not generator.render(source, "editor.md"):find("sandbox_mode", 1, true))
		rt.files["/plugin/agents/editor.md"], rt.files["/plugin/codex/agents/readme.txt"] =
			source, "ignore"
		Test.eq(generator.generate(rt).code, 0)
	end
)

Test.test("core doctor enforces LuaJIT 2.1 and accepts later versions", function()
	local rt = fake()
	local doctor = require("orc.doctor")
	for _, case in ipairs({
		{ version_num = 20099, version = "LuaJIT 2.0.99", status = "fail" },
		{ version_num = 20100, version = "LuaJIT 2.1.0", status = "pass" },
		{ version_num = 30000, version = "LuaJIT 3.0.0", status = "pass" },
	}) do
		Test.replace(jit, "version_num", case.version_num)
		Test.replace(jit, "version", case.version)
		local check = doctor.collect(rt).checks[1]
		Test.eq({ check.name, check.status, check.detail }, { "luajit", case.status, case.version })
	end
end)

Test.test("core entrypoints handle absent output and reject extra generator arguments", function()
	local root = runtime.new().root
	Test.replace(os, "exit", function() end)
	local ok, err = xpcall(function()
		with_module("orc.cli", {
			run = function()
				return { code = 0 }
			end,
		}, function()
			Test.replace(_G, "arg", { [0] = root .. "/bin/orc" })
			dofile(arg[0])
		end)
		Test.replace(_G, "arg", { [0] = root .. "/scripts/gen-agents.lua", "--check", "extra" })
		Test.raises("usage", function()
			dofile(arg[0])
		end)
	end, debug.traceback)
	assert(ok, err)
end)

Test.test("core merge cleanup preserves files created after worktrunk removal", function()
	local real, rt = runtime.new(), fake()
	local path = real.path(Test.temp(), "task")
	real.mkdir(path)
	rt.exists, rt.rmdir = real.exists, real.rmdir
	rt.list = function(dir)
		assert(dir ~= path, "cleanup must not use a list-then-delete check")
		return {}
	end
	rt.remove = function()
		error("cleanup must never recursively delete")
	end
	route(rt, {
		[LIST] = trees({ branch = "feat--T1", path = path }),
		["git merge-base feat HEAD"] = result(0, "base\n"),
		["git rev-list --count base..HEAD"] = result(0, "1\n"),
		["git rev-parse feat"] = result(0, "sha\n"),
		["wt remove feat--T1 --foreground -D"] = function()
			real.write(real.path(path, "late-user-work"), "must survive")
			return result()
		end,
	})
	local merged = wt.run(rt, { "merge", "feat", "T1", "--message=x" })
	Test.eq(merged.code, 0)
	assert(merged.result.warning:find("worktree remains", 1, true))
	Test.eq(real.read(real.path(path, "late-user-work")), "must survive")
end)

Test.test(
	"core hook signals append interleaved events without replacing earlier records",
	function()
		local interleaved, fail_append = false, false
		local rt = fake({
			read_error = function(path)
				assert(path ~= "/repo/.orc/signals.jsonl", "signal writes must not read-modify-replace")
			end,
			before_append = function(active_rt)
				if fail_append then
					error("disk full")
				end
				if not interleaved then
					interleaved = true
					hooks.run(
						active_rt,
						"guard",
						'{"agent_type":"implementer","tool_input":{"command":"git commit -m x"}}'
					)
				end
			end,
		})
		rt.env.ORC = "1"
		rt.files["/repo/.orc/signals.jsonl"] = '{"existing":true}\n'
		local denied =
			hooks.run(rt, "guard", '{"agent_type":"general-purpose","tool_input":{"command":"git push"}}')
		Test.eq(rt.decode(denied.out).hookSpecificOutput.permissionDecision, "deny")
		local records = {}
		for line in rt.files["/repo/.orc/signals.jsonl"]:gmatch("[^\n]+") do
			records[#records + 1] = rt.decode(line)
		end
		Test.eq(#records, 3)
		Test.eq(records[1], { existing = true })
		Test.eq(records[2].role, "implementer")
		Test.eq(records[3].role, "general-purpose")
		fail_append = true
		Test.eq(
			rt.decode(
				hooks.run(
					rt,
					"guard",
					'{"agent_type":"general-purpose","tool_input":{"command":"git push"}}'
				).out
			).hookSpecificOutput.permissionDecision,
			"deny"
		)
	end
)

Test.test(
	"core doctor resolves bundled Rex off PATH for both version and session probes",
	function()
		local bundled = "/Applications/Rex.app/Contents/Helpers/Rex Server.rex/Contents/MacOS/rex"
		local rt, exepath = fake(), util.exepath
		rt.env.ORC_PANES = "1"
		rt.files[bundled] = "exists"
		local previous, probes = rt.exec, {}
		rt.exec = function(argv, options)
			assert(argv[1] ~= "rex", "off-PATH Rex must use its resolved executable")
			if argv[1] == bundled then
				probes[#probes + 1] = argv
				return result(0, argv[2] == "version" and "rex fixture\n" or "{}")
			end
			return previous(argv, options)
		end
		Test.replace(util, "exepath", function(name, cwd, path)
			if name ~= "rex" then
				return exepath(name, cwd, path)
			end
		end)
		local ok, err = xpcall(function()
			local document = require("orc.doctor").collect(rt)
			Test.eq(probes, { { bundled, "version" }, { bundled, "whoami", "--json" } })
			local checks = {}
			for _, check in ipairs(document.checks) do
				checks[check.name] = check
			end
			Test.eq(checks.rex.status, "pass")
			Test.eq(checks["rex-session"].status, "pass")
		end, debug.traceback)
		assert(ok, err)
	end
)

Test.test(
	"core Rex resolves its bundled executable, preferring Rex.app over Rex Beta.app",
	function()
		local rt = fake()
		local tail = ".app/Contents/Helpers/Rex Server.rex/Contents/MacOS/rex"
		Test.replace(util, "exepath", function() end)
		local ok, err = xpcall(function()
			Test.eq(require("orc.rex").resolve(rt), "rex")
			rt.files["/Applications/Rex Beta" .. tail] = "exists"
			Test.eq(require("orc.rex").resolve(rt), "/Applications/Rex Beta" .. tail)
			rt.files["/Applications/Rex" .. tail] = "exists"
			Test.eq(require("orc.rex").resolve(rt), "/Applications/Rex" .. tail)
		end, debug.traceback)
		assert(ok, err)
	end
)

Test.test("core Rex uses REX_BIN_DIR ahead of PATH and the embedded CLI", function()
	local rt = fake()
	local bundled = "/Applications/Rex.app/Contents/Helpers/Rex Server.rex/Contents/MacOS/rex"
	rt.env.REX_BIN_DIR = "/installed/Rex Server.app/Contents/MacOS"
	local installed = rt.env.REX_BIN_DIR .. "/rex"
	rt.files[installed], rt.files[bundled] = "exists", "exists"
	Test.replace(util, "exepath", function()
		return "/other/bin/rex"
	end)
	Test.eq(require("orc.rex").resolve(rt), installed)
	rt.files[installed] = nil
	Test.eq(require("orc.rex").resolve(rt), "/other/bin/rex")
end)

Test.test("core Rex skips a PATH symlink to the macOS GUI", function()
	local rt, fs = fake(), runtime.new()
	local gui = fs.path(Test.temp(), "Rex Beta.app", "Contents", "MacOS", "Rex")
	local shim = fs.path(Test.temp(), "rex")
	fs.write(gui, "")
	assert(uv.fs_symlink(gui, shim))
	local candidate = shim
	Test.replace(util, "exepath", function()
		return candidate
	end)
	local rex = require("orc.rex")
	local bundled = "/Applications/Rex.app/Contents/Helpers/Rex Server.rex/Contents/MacOS/rex"
	rt.files[bundled] = "exists"
	Test.eq(rex.resolve(rt), bundled)
	rt.files[bundled] = nil
	Test.raises("Rex CLI", function()
		rex.new(rt)
	end)
	candidate = fs.path(util.fs.dirname(gui), "rex")
	Test.eq(rex.resolve(rt), nil)
	Test.eq(#rt.commands, 0)
end)

Test.test("core doctor reports Rex socket denial after finding the CLI", function()
	local rt = fake()
	rt.env.ORC_PANES = "1"
	Test.replace(util, "exepath", function()
		return "/bin/rex"
	end)
	local denied = "dial unix /run/rex/server.sock: connect: operation not permitted"
	route(rt, {
		["/bin/rex version"] = result(0, "rex fixture\n"),
		["/bin/rex whoami --json"] = result(4, "", denied .. "\n"),
	})
	local checks = {}
	for _, check in ipairs(require("orc.doctor").collect(rt).checks) do
		checks[check.name] = check
	end
	Test.eq(checks.rex.status, "pass")
	Test.eq(checks["rex-session"].status, "fail")
	Test.eq(checks["rex-session"].detail, "server socket access denied")
end)

Test.test("core hooks tell Rex agents how to handle socket denials without probing Rex", function()
	local rt = fake()
	local hint = "operation not permitted"
	assert(not hooks.context(rt):find(hint, 1, true))
	rt.env.REX_BLOCK = "block:1"
	local context = hooks.context(rt)
	assert(context:find(hint, 1, true))
	assert(not context:find("REX_BIN_DIR", 1, true))
	assert(not context:find("GUI", 1, true))
	for _, command in ipairs(rt.commands) do
		assert(command.argv[1] == "git")
	end
end)

Test.test(
	"core pair launch resolves REX_SESSION from REX_BLOCK while hooks never call Rex",
	function()
		local rt = fake()
		rt.env.REX_SESSION, rt.env.REX_BLOCK = nil, "block:1"
		local whoami = 0
		route(rt, {
			["rex whoami --json"] = function()
				whoami = whoami + 1
				return result(
					0,
					rt.encode({
						endpoint = "unix:///x",
						host_id = "h",
						instance_id = "i",
						session_id = "session:resolved",
					})
				)
			end,
		})
		local exepath = util.exepath
		Test.replace(util, "exepath", function(name, cwd, path)
			return name == "rex" and "rex" or exepath(name, cwd, path)
		end)
		local ok, err = xpcall(function()
			Test.eq(cli.run(rt, { "claude", "--pair", "prompt" }).code, 0)
			Test.eq(rt.launched[#rt.launched].options.env.REX_SESSION, "session:resolved")
			Test.eq(whoami, 1)
			rt.env.ORC_PAIR = "1"
			hooks.context(rt)
			Test.eq(whoami, 1)
		end, debug.traceback)
		assert(ok, err)
	end
)
