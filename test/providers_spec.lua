local cli = require("orc.cli")
local providers = require("orc.providers")
local runtime = require("orc.runtime")

local INKDROP_OFF = 'mcp_servers.inkdrop={enabled=false,url="http://127.0.0.1:9/"}'

local codex_policy = {
	"-c",
	"shell_environment_policy.ignore_default_excludes=false",
	"-c",
	'shell_environment_policy.exclude=["INKDROP_LOCAL_*","*KEY*","*TOKEN*","*SECRET*","*PASSWORD*","*PASSWD*","*CREDENTIAL*","*PRIVATE*"]',
}

local function fixture(fn)
	local rt = runtime.new({ root = "/plugin", cwd = "/repo" })
	rt.env = { HOME = "/home", PATH = "/tools", INKDROP_LOCAL_PASSWORD = "synthetic-secret" }
	local state = { files = {}, probes = {}, checks = 0, launched = {} }
	local endpoint = "http://127.0.0.1:19841/servers/inkdrop/mcp"
	state.entry = { enabled = true, transport = { type = "streamable_http", url = endpoint } }
	rt.read = function(path)
		if state.unreadable == path then
			return nil, state.readError
		end
		return state.files[path]
	end
	rt.list = function(path)
		return state.lists and state.lists[path] or {}
	end
	rt.write = function(path, text)
		state.files[path] = text
	end
	rt.mkdir = function() end
	rt.exec = function(argv, opts)
		state.probes[#state.probes + 1] = { argv = argv, opts = opts }
		if argv[1] == "codex" and argv[#argv - 2] == "mcp" and argv[#argv - 1] == "list" then
			local text = state.mcpList
				or rt.encode({
					{ name = "inkdrop", enabled = true, transport = { type = "streamable_http" } },
				})
			if argv[2] ~= "-c" then
				return { code = 0, stdout = text, stderr = "" }
			end
			-- The re-list applies the overrides like Codex 0.167, which rejects a server table
			-- without a transport (a plugin server has none in config).
			local listed, disabled = rt.decode(text), {}
			for index = 2, #argv - 3, 2 do
				Test.eq(argv[index], "-c")
				local name, entry = argv[index + 1]:match("^mcp_servers%.([%w_-]+)=(%b{})$")
				if not (entry:find('command="', 1, true) or entry:find('url="', 1, true)) then
					return { code = 1, stdout = "", stderr = "invalid transport in mcp_servers." .. name }
				end
				disabled[name] = entry:find("enabled=false", 1, true) ~= nil
			end
			for _, server in ipairs(listed) do
				server.enabled = server.enabled and not disabled[server.name]
			end
			return {
				code = state.verifyFail and 1 or 0,
				stdout = state.verifyText or rt.encode(listed),
				stderr = "rejected",
			}
		elseif argv[1] == "codex" then
			return {
				code = state.probeFail and 1 or 0,
				stdout = state.probeText or rt.encode(state.entry),
				stderr = "synthetic-secret",
			}
		end
		return { code = state.gitFail and 1 or 0, stdout = state.gitOutput or "/repo\n", stderr = "" }
	end
	rt.interactive = function()
		error("main sessions must replace the launcher")
	end
	rt.replace = function(argv, opts)
		state.launched[#state.launched + 1] = { argv = argv, opts = opts }
		return 0
	end
	local previous, hook = package.loaded["orc.inkdrop_mcp"], package.loaded["orc.hooks"]
	package.loaded["orc.hooks"] = {
		context = function()
			return "workflow context"
		end,
	}
	package.loaded["orc.inkdrop_mcp"] = {
		resolve = function(_, mode)
			mode = mode or rt.env.ORC_INKDROP_MCP_MODE or "inherit"
			assert(mode == "inherit" or mode == "shared", "invalid shared mode")
			return { mode = mode, url = endpoint, paths = { config = "/private/config.json" } }
		end,
		check = function()
			state.checks = state.checks + 1
			return {
				ok = not state.unhealthy,
				error = state.unhealthy and "endpoint health check timed out" or nil,
			}
		end,
	}
	local ok, err = xpcall(function()
		fn(rt, state, endpoint)
	end, debug.traceback)
	package.loaded["orc.inkdrop_mcp"], package.loaded["orc.hooks"] = previous, hook
	assert(ok, err)
end

local function options(argv, flag)
	for index, value in ipairs(argv) do
		if value == flag then
			return argv[index + 1]
		end
	end
end

Test.test("providers advertise injected context only for Codex with no caller override", function()
	fixture(function(rt)
		rt.env.ORC_CODEX_CONTEXT_FINGERPRINT = "inherited"
		Test.replace(package.loaded, "orc.hooks", {
			context = function()
				return "workflow context", "current"
			end,
		}, function()
			for _, args in ipairs({ {}, { "--", "-c" } }) do
				local plan = providers.plan(rt, { kind = "codex", role = "main", args = args })
				Test.eq(plan.env.ORC_CODEX_CONTEXT_FINGERPRINT, vim.uv.os_getpid() .. ":current")
				assert(vim.tbl_contains(plan.argv, 'developer_instructions="workflow context"'))
			end
			for _, args in ipairs({
				{ "-c", "some.option=1" },
				{ "-cdeveloper_instructions=other" },
				{ "-c=developer_instructions=other" },
				{ "--config", "developer_instructions=other" },
				{ "--config=developer_instructions=other" },
			}) do
				local plan = providers.plan(rt, { kind = "codex", role = "main", args = args })
				Test.eq(plan.env.ORC_CODEX_CONTEXT_FINGERPRINT, false)
			end
			for _, request in ipairs({
				{ kind = "claude", role = "main" },
				{ kind = "codex", role = "implementer", workerFile = "/worker.json" },
			}) do
				Test.eq(providers.plan(rt, request).env.ORC_CODEX_CONTEXT_FINGERPRINT, false)
			end
		end)
	end)
end)

Test.test(
	"providers exec workers preserve sandbox, environment policy and literal prompts",
	function()
		fixture(function(rt)
			for _, role in ipairs({ "implementer", "scoper" }) do
				for _, mode in ipairs({ "inherit", "shared" }) do
					local plan = providers.plan(rt, {
						kind = "codex",
						role = role,
						transport = "exec",
						workerFile = "/worker.json",
						flags = { ["inkdrop-mcp"] = mode },
						prompt = "[orc-run:abc] literal; $(prompt)",
					})
					Test.eq(vim.list_slice(plan.argv, 1, 4), { "codex", "--no-daemon", "exec", "--json" })
					Test.eq(
						options(plan.argv, "--sandbox"),
						role == "scoper" and "read-only" or "workspace-write"
					)
					Test.eq(vim.list_slice(plan.argv, #plan.argv - 4, #plan.argv - 1), codex_policy)
					Test.eq(plan.argv[#plan.argv], "[orc-run:abc] literal; $(prompt)")
					Test.eq(plan.env.ORC_WORKER_FILE, "/worker.json")
					Test.eq(plan.env.INKDROP_LOCAL_PASSWORD, false)
				end
			end
			for _, request in ipairs({
				{ kind = "claude", role = "implementer", transport = "exec" },
				{ kind = "codex", role = "main", transport = "exec" },
				{ kind = "codex", role = "scoper", transport = "invalid" },
			}) do
				Test.raises("transport", function()
					providers.plan(rt, request)
				end)
			end
		end)
	end
)

Test.test("providers Codex bypasses daemon for all roles and Inkdrop modes", function()
	fixture(function(rt)
		for _, role in ipairs({ "main", "implementer", "scoper" }) do
			for _, mode in ipairs({ "inherit", "shared" }) do
				local spec = providers.plan(rt, {
					kind = "codex",
					role = role,
					mcp = role ~= "main" and { "inkdrop" } or nil,
					flags = { ["inkdrop-mcp"] = mode },
					args = { "--model", "native-model" },
					prompt = "literal; assignment",
				})
				Test.eq(vim.list_slice(spec.argv, 1, 2), { "codex", "--no-daemon" })
				if mode == "shared" then
					Test.eq(vim.list_slice(spec.argv, 3, 4), { "-c", "mcp_servers.inkdrop.required=true" })
				end
				Test.eq(vim.list_slice(spec.argv, #spec.argv - 2), {
					"--model",
					"native-model",
					"literal; assignment",
				})
			end
		end
	end)
end)

Test.test("providers give Codex launches a writable Neovim log outside the checkout", function()
	fixture(function(rt, state)
		local temp, checkout = Test.temp(), Test.temp()
		rt.cwd = checkout
		Test.replace(vim.uv, "os_tmpdir", function()
			return temp
		end)
		for _, scenario in ipairs({
			{ role = "main", log = rt.path(vim.fn.stdpath("state"), "nvim.log") },
			{ role = "implementer", transport = "tui", log = "nvim.log" },
			{ role = "implementer", transport = "exec" },
			{ role = "scoper", log = "" },
		}) do
			rt.env.NVIM_LOG_FILE = scenario.log
			local env
			if scenario.role == "main" then
				Test.eq(cli.run(rt, { "codex", "--no-panes" }).code, 0)
				env = state.launched[#state.launched].opts.env
			else
				env = providers.plan(rt, {
					kind = "codex",
					role = scenario.role,
					transport = scenario.transport,
				}).env
			end
			local log = env.NVIM_LOG_FILE
			assert(type(log) == "string", "Codex launch needs a Neovim log path")
			assert(vim.startswith(log, temp .. "/"), log)
			local child = vim
				.system({ "nvim", "--clean", "--headless", "+lua io.write(vim.env.NVIM_LOG_FILE)", "+qa" }, {
					cwd = checkout,
					env = { NVIM_LOG_FILE = log },
					text = true,
				})
				:wait(5000)
			Test.eq(child.code, 0)
			Test.eq(child.stdout, log)
			assert(vim.uv.fs_stat(log), "temporary log is missing")
			Test.eq(vim.uv.fs_stat(rt.path(checkout, "nvim.log")), nil)
		end
		local custom_log = rt.path(temp, "custom.log")
		rt.env.NVIM_LOG_FILE = custom_log
		Test.eq(providers.plan(rt, { kind = "codex", role = "main" }).env.NVIM_LOG_FILE, custom_log)
		Test.eq(providers.plan(rt, { kind = "claude", role = "main" }).env.NVIM_LOG_FILE, nil)
		rt.env.NVIM_LOG_FILE = nil
		Test.replace(vim.uv, "os_tmpdir", function()
			return temp .. "/missing"
		end)
		Test.eq(providers.plan(rt, { kind = "codex", role = "main" }).env.NVIM_LOG_FILE, "/dev/null")
	end)
end)

Test.test(
	"providers scrub worker secrets while preserving harness auth and main environments",
	function()
		fixture(function(rt)
			local secrets = {
				"github_token",
				"Api_Key",
				"APP_SECRET",
				"Db_Password",
				"SSH_PASSWD",
				"SERVICE_CREDENTIALS",
				"private_cert",
				"INKDROP_LOCAL_SERVER_URL",
				"inkdrop_local_username",
				"INKDROP_LOCAL_EXTRA",
				"OTHER_OPENAI_KEY",
			}
			local auth = { "ANTHROPIC_API_KEY", "CLAUDE_TOKEN", "OPENAI_API_KEY", "codex_private_token" }
			for _, name in ipairs(vim.list_extend(vim.deepcopy(secrets), auth)) do
				rt.env[name] = "synthetic-secret"
			end
			rt.env.MONKEY = "also-matches-key"
			rt.env.NORMAL_SETTING = "safe"
			local original = vim.deepcopy(rt.env)
			for _, kind in ipairs({ "claude", "codex" }) do
				for _, mode in ipairs({ "inherit", "shared" }) do
					for _, role in ipairs({ "implementer", "scoper", "main" }) do
						local spec = providers.plan(rt, {
							kind = kind,
							role = role,
							flags = { ["inkdrop-mcp"] = mode },
							args = { "--model", "native-model" },
							prompt = "literal; worker assignment",
						})
						for _, name in ipairs(secrets) do
							local expected
							if role ~= "main" or mode == "shared" and name == "INKDROP_LOCAL_SERVER_URL" then
								expected = false
							end
							Test.eq(spec.env[name], expected)
						end
						for _, name in ipairs(auth) do
							Test.eq(spec.env[name], nil)
							Test.eq(vim.tbl_extend("force", {}, rt.env, spec.env)[name], "synthetic-secret")
						end
						Test.eq(spec.env.NORMAL_SETTING, nil)
						if role ~= "main" then
							Test.eq(spec.env.MONKEY, false)
						end
						Test.eq(spec.argv[#spec.argv], "literal; worker assignment")
						Test.eq(vim.list_slice(spec.argv, #spec.argv - 2), {
							"--model",
							"native-model",
							"literal; worker assignment",
						})
						if kind == "codex" and role ~= "main" then
							Test.eq(vim.list_slice(spec.argv, #spec.argv - 6, #spec.argv - 3), codex_policy)
						else
							assert(not table.concat(spec.argv, " "):find("shell_environment_policy", 1, true))
						end
						assert(not table.concat(spec.argv, " "):find("synthetic-secret", 1, true))
						Test.eq(rt.env, original)
					end
				end
			end
		end)
	end
)

Test.test("providers scopers are read-only with role-specific Claude models", function()
	fixture(function(rt, state)
		for _, level in ipairs({ "default", "high", "max" }) do
			rt.env.ORC_LEVEL = level
			for _, kind in ipairs({ "claude", "codex" }) do
				local spec = providers.plan(rt, {
					kind = kind,
					role = "scoper",
					workerFile = "/worker.json",
					prompt = "scope this",
				})
				Test.eq(spec.env.ORC_ROLE, "scoper")
				Test.eq(spec.env.ORC_WORKER_FILE, "/worker.json")
				if kind == "codex" then
					Test.eq(vim.list_slice(spec.argv, 1, 6), {
						"codex",
						"--no-daemon",
						"-c",
						INKDROP_OFF,
						"--sandbox",
						"read-only",
					})
					Test.eq(vim.list_slice(spec.argv, 7, 10), codex_policy)
					Test.eq(spec.argv[#spec.argv], "scope this")
				else
					Test.eq(options(spec.argv, "--model"), level == "default" and "haiku" or "sonnet")
					Test.eq(options(spec.argv, "--disallowedTools"), "Edit,Write,NotebookEdit")
					-- The variadic tool list must be closed by an option before the prompt.
					Test.eq(options(spec.argv, "Edit,Write,NotebookEdit"), "--plugin-dir")
					Test.eq(spec.argv[#spec.argv], "scope this")
					Test.eq(spec.argv[2], "--strict-mcp-config")
					Test.eq(options(spec.argv, "--mcp-config"), nil)
				end
			end
		end
		for index, probe in ipairs(state.probes) do
			Test.eq(
				probe.argv,
				index % 2 == 1 and { "codex", "mcp", "list", "--json" }
					or { "codex", "-c", INKDROP_OFF, "mcp", "list", "--json" }
			)
		end
		Test.eq(state.checks, 0)
	end)
end)

Test.test(
	"providers max matches high Claude routing and preserves native model overrides",
	function()
		fixture(function(rt, state)
			state.lists =
				{ ["/plugin/agents"] = { "implementer.md", "reviewer.md", "scoper.md", "shipper.md" } }
			for _, name in ipairs({ "implementer", "reviewer", "scoper", "shipper" }) do
				state.files["/plugin/agents/" .. name .. ".md"] = "---\nname: "
					.. name
					.. "\ndescription: role\n---\nBody"
			end
			for _, level in ipairs({ "high", "max" }) do
				rt.env.ORC_LEVEL = level
				for _, role in ipairs({ "main", "implementer", "scoper" }) do
					local spec = providers.plan(rt, { kind = "claude", role = role })
					Test.eq(options(spec.argv, "--model"), role == "scoper" and "sonnet" or "opus")
					if role == "main" then
						local agents = rt.decode(options(spec.argv, "--agents"))
						Test.eq(agents.implementer.model, "opus")
						Test.eq(agents.reviewer.model, "opus")
						Test.eq(agents.scoper.model, "sonnet")
						Test.eq(agents.shipper.model, "sonnet")
					end
					local native =
						providers.plan(rt, { kind = "claude", role = role, args = { "--model", "custom" } })
					Test.eq(options(native.argv, "--model"), "custom")
				end
				local overridden =
					providers.plan(rt, { kind = "claude", role = "main", flags = { level = "default" } })
				Test.eq(options(overridden.argv, "--agents"), nil)
			end
		end)
	end
)

Test.test(
	"providers retain Claude local policy selected through a canonical directory alias",
	function()
		fixture(function(rt, state)
			local target = Test.temp()
			local alias = Test.temp() .. "/alias"
			assert(vim.uv.fs_symlink(target, alias))
			local canonical = assert(vim.uv.fs_realpath(alias))
			rt.cwd = alias
			state.files["/home/.claude.json"] = rt.encode({
				projects = {
					[canonical] = { mcpServers = { inkdrop = { command = "legacy", timeout = 2345 } } },
				},
			})
			local plan = providers.plan(rt, {
				kind = "claude",
				role = "main",
				flags = { ["inkdrop-mcp"] = "shared" },
			})
			local overlay = rt.decode(options(plan.argv, "--mcp-config"))
			Test.eq(overlay.mcpServers.inkdrop.timeout, 2345)
		end)
	end
)

Test.test("providers preserve literal prompts and reject missing native override values", function()
	fixture(function(rt, state)
		for _, kind in ipairs({ "claude", "codex" }) do
			local spec = providers.plan(rt, {
				kind = kind,
				role = "implementer",
				mcp = { "inkdrop" },
				flags = { ["inkdrop-mcp"] = "shared" },
				workerFile = "/worker.json",
				args = { "--", "--mcp-config", "literal prompt" },
			})
			Test.eq(vim.list_slice(spec.argv, #spec.argv - 2), { "--", "--mcp-config", "literal prompt" })
		end
		for _, args in ipairs({ { "-c" }, { "--config", "" }, { "-p" } }) do
			Test.raises("missing provider configuration", function()
				providers.plan(rt, {
					kind = "codex",
					role = "implementer",
					mcp = { "inkdrop" },
					flags = { ["inkdrop-mcp"] = "shared" },
					args = args,
				})
			end)
		end
		Test.raises("conflicting Inkdrop transport", function()
			providers.plan(rt, {
				kind = "codex",
				role = "implementer",
				mcp = { "inkdrop" },
				flags = { ["inkdrop-mcp"] = "shared" },
				args = { "-c", "mcp_servers.'inkdrop'.required=false" },
			})
		end)
		state.probeFail = true
		Test.raises("must be migrated", function()
			providers.plan(rt, {
				kind = "codex",
				role = "implementer",
				mcp = { "inkdrop" },
				flags = { ["inkdrop-mcp"] = "shared" },
				args = { "-c", "malformed override" },
			})
		end)
	end)
end)

Test.test(
	"providers shared Codex config inspection cannot diverge through directory or short profile flags",
	function()
		fixture(function(rt, state)
			for _, args in ipairs({
				{ "-C", "/elsewhere" },
				{ "-C/elsewhere" },
				{ "--cd", "/elsewhere" },
				{ "--cd=/elsewhere" },
			}) do
				Test.raises("directory overrides", function()
					providers.plan(rt, {
						kind = "codex",
						role = "implementer",
						mcp = { "inkdrop" },
						flags = { ["inkdrop-mcp"] = "shared" },
						args = args,
					})
				end)
			end
			local args = { "-pwork", "--profile=final" }
			providers.plan(rt, {
				kind = "codex",
				role = "implementer",
				mcp = { "inkdrop" },
				flags = { ["inkdrop-mcp"] = "shared" },
				args = args,
			})
			Test.eq(
				state.probes[1].argv,
				{ "codex", "-p", "work", "--profile", "final", "mcp", "get", "inkdrop", "--json" }
			)
			for _, args2 in ipairs({
				{ "-c", "mcp_servers.inkdrop.required=false" },
				{ "--config=mcp_servers.inkdrop.required=false" },
				{ "-cmcp_servers.inkdrop.required=false" },
			}) do
				Test.raises("conflicting Inkdrop transport", function()
					providers.plan(rt, {
						kind = "codex",
						role = "implementer",
						mcp = { "inkdrop" },
						flags = { ["inkdrop-mcp"] = "shared" },
						args = args2,
					})
				end)
			end
			local inherited = providers.plan(
				rt,
				{ kind = "codex", role = "implementer", args = { "-C", "/elsewhere", "-pwork" } }
			)
			Test.eq(vim.list_slice(inherited.argv, 11), { "-C", "/elsewhere", "-pwork" })
		end)
	end
)

Test.test(
	"providers tolerate absent optional role metadata and empty project scope maps",
	function()
		fixture(function(rt, state)
			state.files["/home/.claude.json"] = rt.encode({ projects = {} })
			state.lists =
				{ ["/plugin/agents"] = { "role.md" }, ["/plugin/codex/agents"] = { "gone.toml" } }
			state.files["/plugin/agents/role.md"] = "---\nname: role\ndescription: role\n---\nBody"
			local spec = providers.plan(
				rt,
				{ kind = "claude", role = "main", flags = { ["inkdrop-mcp"] = "shared", level = "high" } }
			)
			Test.eq(rt.decode(options(spec.argv, "--agents")).role.tools, {})
			assert(providers.plan(rt, { kind = "codex", role = "main" }).argv)
		end)
	end
)

Test.test(
	"providers inherit retains native models, worker sandbox and environment ownership",
	function()
		fixture(function(rt, state)
			local main = providers.plan(rt, { kind = "claude", role = "main" })
			Test.eq(main.argv, { "claude", "--plugin-dir", "/plugin", "--model", "opus" })
			Test.eq(main.env.ORC_ROLE, "")
			Test.eq(main.env.ORC_INKDROP_MCP_MODE, "inherit")
			Test.eq(main.env.INKDROP_LOCAL_PASSWORD, nil)
			local worker = providers.plan(rt, {
				kind = "codex",
				role = "implementer",
				cwd = "/worktree",
				workerFile = "/worker.json",
				prompt = "literal; assignment\nline two",
			})
			Test.eq(vim.list_slice(worker.argv, 1, 6), {
				"codex",
				"--no-daemon",
				"-c",
				INKDROP_OFF,
				"--sandbox",
				"workspace-write",
			})
			Test.eq(vim.list_slice(worker.argv, 7, 10), codex_policy)
			Test.eq(worker.argv[11], "literal; assignment\nline two")
			Test.eq(worker.cwd, "/worktree")
			Test.eq(worker.env.ORC_ROLE, "implementer")
			Test.eq(worker.env.ORC_WORKER_FILE, "/worker.json")
			Test.eq(worker.env.PATH, "/tools")
			Test.eq(state.checks, 0)
			Test.eq(#state.probes, 2)
			Test.eq(state.probes[1].opts.cwd, "/worktree")
			Test.eq(state.probes[2].opts, state.probes[1].opts)
			rt.env.ORC_LEVEL = "high"
			Test.eq(
				options(providers.plan(rt, { kind = "claude", role = "implementer" }).argv, "--model"),
				"opus"
			)
			Test.raises("unknown provider$", function()
				providers.plan(rt, Test.invalid({ kind = "other", role = "main" }))
			end)
			Test.raises("unknown provider role", function()
				providers.plan(rt, Test.invalid({ kind = "claude", role = "other" }))
			end)
		end)
	end
)

Test.test(
	"providers Claude shared overlay preserves policy and never puts backend credentials in argv",
	function()
		fixture(function(rt, state, endpoint)
			state.files["/home/.claude.json"] = rt.encode({
				mcpServers = { inkdrop = { command = "legacy", env = { PASSWORD = "synthetic-secret" } } },
				projects = {
					["/repo"] = {
						mcpServers = {
							inkdrop = {
								command = "local-legacy",
								args = { "--old" },
								env = { SECRET = "synthetic-secret" },
								timeout = 1234,
								alwaysLoad = true,
								tools = { read = "allow", write = "ask" },
							},
						},
					},
				},
			})
			state.files["/repo/.mcp.json"] =
				rt.encode({ mcpServers = { inkdrop = { command = "project" } } })
			local request = {
				kind = "claude",
				role = "implementer",
				mcp = { "inkdrop" },
				flags = { ["inkdrop-mcp"] = "shared" },
				prompt = "worker prompt",
				workerFile = "/record.json",
			}
			local plan = providers.plan(rt, request)
			Test.eq(vim.list_slice(plan.argv, 2, 5), {
				"--strict-mcp-config",
				"--mcp-config",
				"/record.mcp.json",
				"--plugin-dir",
			})
			Test.eq(plan.argv[#plan.argv], "worker prompt")
			local overlay = rt.decode(state.files["/record.mcp.json"])
			Test.eq(overlay, {
				mcpServers = {
					inkdrop = {
						type = "http",
						url = endpoint,
						timeout = 1234,
						alwaysLoad = true,
						tools = { read = "allow", write = "ask" },
					},
				},
			})
			Test.eq(plan.env.INKDROP_LOCAL_USERNAME, false)
			Test.eq(plan.env.INKDROP_LOCAL_PASSWORD, false)
			Test.eq(plan.env.INKDROP_LOCAL_SERVER_URL, false)
			Test.eq(plan.env.ORC_INKDROP_MCP_CONFIG, "/private/config.json")
			assert(not table.concat(plan.argv, " "):find("synthetic-secret", 1, true))
			Test.eq(state.checks, 1)
		end)
	end
)

Test.test(
	"providers Claude custom configuration paths and malformed entries fail without credential diagnostics",
	function()
		fixture(function(rt, state)
			rt.env.CLAUDE_CONFIG_DIR = "/claude-home"
			local request = { kind = "claude", role = "main", flags = { ["inkdrop-mcp"] = "shared" } }
			state.unreadable, state.readError = "/claude-home/.claude.json", "EACCES: synthetic-secret"
			Test.raises("cannot read Claude MCP configuration", function()
				providers.plan(rt, request)
			end)
			state.readError = "ENOENT: missing"
			assert(providers.plan(rt, request).argv)
			state.unreadable = nil
			state.files["/claude-home/.claude.json"] = "synthetic-secret invalid JSON"
			Test.raises("cannot read Claude MCP configuration", function()
				providers.plan(rt, request)
			end)
			state.files["/claude-home/.claude.json"] = rt.encode({ mcpServers = { inkdrop = "bad" } })
			Test.raises("invalid Claude MCP entry", function()
				providers.plan(rt, request)
			end)
			state.files["/claude-home/.claude.json"] =
				rt.encode({ mcpServers = { inkdrop = { disabled = true } } })
			Test.raises("disabled", function()
				providers.plan(rt, request)
			end)
			for _, key in ipairs({ "headers", "headersHelper", "oauth", "auth" }) do
				state.files["/claude-home/.claude.json"] =
					rt.encode({ mcpServers = { inkdrop = { [key] = "synthetic-secret" } } })
				Test.raises("manual review", function()
					providers.plan(rt, request)
				end)
			end
			state.files["/claude-home/.claude.json"] =
				rt.encode({ mcpServers = { inkdrop = { headers = {}, auth = vim.NIL, oauth = "" } } })
			state.gitFail = true
			assert(providers.plan(rt, request).argv)
			state.gitFail, state.gitOutput = false, ""
			assert(providers.plan(rt, request).argv)
			rt.env.HOME = nil
			Test.raises("requires HOME", function()
				providers.plan(rt, request)
			end)
		end)
	end
)

Test.test(
	"providers shared mode rejects conflicting flags instead of hiding other MCP servers",
	function()
		fixture(function(rt)
			for _, flag in ipairs({
				"--mcp-config",
				"--mcp-config={}",
				"--strict-mcp-config",
				"--strict-mcp-config=true",
			}) do
				Test.raises("conflicting Claude MCP", function()
					providers.plan(rt, {
						kind = "claude",
						role = "main",
						flags = { ["inkdrop-mcp"] = "shared" },
						args = { flag },
					})
				end)
			end
			for _, value in ipairs({
				"mcp_servers={}",
				'mcp_servers.inkdrop={url="x"}',
				'mcp_servers."inkdrop".command="old"',
				'mcp_servers.inkdrop.url="x"',
				"mcp_servers.inkdrop.required=false",
			}) do
				Test.raises("conflicting Inkdrop transport", function()
					providers.plan(rt, {
						kind = "codex",
						role = "implementer",
						mcp = { "inkdrop" },
						flags = { ["inkdrop-mcp"] = "shared" },
						args = { "-c", value },
					})
				end)
			end
			Test.raises("local Codex", function()
				providers.plan(rt, {
					kind = "codex",
					role = "main",
					flags = { ["inkdrop-mcp"] = "shared" },
					args = { "--remote=unix:///remote" },
				})
			end)
		end)
	end
)

Test.test(
	"providers Codex inspects effective HTTP transport with profile and policy overrides unchanged",
	function()
		fixture(function(rt, state)
			local args = {
				"--profile",
				"work",
				"-c",
				'mcp_servers.inkdrop.enabled_tools=["read-note"]',
				'--config=model="fixture"',
				"--profile=alternate",
				"-cmodel_reasoning_effort=high",
				"prompt",
			}
			local plan = providers.plan(rt, {
				kind = "codex",
				role = "implementer",
				cwd = "/task",
				mcp = { "inkdrop" },
				flags = { ["inkdrop-mcp"] = "shared" },
				args = args,
			})
			Test.eq(state.probes[1].argv, {
				"codex",
				"--profile",
				"work",
				"-c",
				'mcp_servers.inkdrop.enabled_tools=["read-note"]',
				"--config",
				'model="fixture"',
				"--profile",
				"alternate",
				"-c",
				"model_reasoning_effort=high",
				"mcp",
				"get",
				"inkdrop",
				"--json",
			})
			Test.eq(state.probes[1].opts.cwd, "/task")
			Test.eq(vim.list_slice(plan.argv, 7, 10), codex_policy)
			Test.eq(vim.list_slice(plan.argv, 11), args)
			Test.eq(vim.list_slice(plan.argv, 1, 6), {
				"codex",
				"--no-daemon",
				"-c",
				"mcp_servers.inkdrop.required=true",
				"--sandbox",
				"workspace-write",
			})
			Test.eq(state.checks, 1)
			assert(not table.concat(plan.argv, " "):find("synthetic-secret", 1, true))
		end)
	end
)

Test.test(
	"providers Codex refuses mixed STDIO or unavailable effective configurations before launch",
	function()
		fixture(function(rt, state, endpoint)
			local request = {
				kind = "codex",
				role = "implementer",
				mcp = { "inkdrop" },
				flags = { ["inkdrop-mcp"] = "shared" },
			}
			for _, entry in ipairs({
				{},
				{ enabled = false },
				{ enabled = true, disabled_reason = "policy" },
				{ enabled = true, transport = "bad" },
				{ enabled = true, transport = { type = "stdio", command = "old" } },
				{
					enabled = true,
					transport = { type = "streamable_http", url = "http://127.0.0.1:12/mcp" },
				},
			}) do
				state.entry = entry
				Test.raises("must be migrated", function()
					providers.plan(rt, request)
				end)
			end
			state.entry = {
				enabled = true,
				disabled_reason = vim.NIL,
				transport = { type = "streamable_http", url = endpoint },
			}
			state.probeFail = true
			Test.raises("must be migrated", function()
				providers.plan(rt, request)
			end)
			state.probeFail, state.probeText = false, "synthetic-secret"
			Test.raises("must be migrated", function()
				providers.plan(rt, request)
			end)
			state.probeText, state.unhealthy = nil, true
			Test.raises(
				"unavailable: endpoint health check timed out; check orc inkdrop%-mcp status",
				function()
					providers.plan(rt, request)
				end
			)
			Test.eq(#state.launched, 0)
		end)
	end
)

Test.test(
	"providers CLI consumes opt-in mode and forwards the service command without activation",
	function()
		fixture(function(rt, state)
			Test.eq(cli.run(rt, { "claude", "--inkdrop-mcp", "shared", "prompt" }).code, 0)
			Test.eq(state.launched[1].opts.env.ORC_INKDROP_MCP_MODE, "shared")
			Test.eq(state.launched[1].opts.env.INKDROP_LOCAL_PASSWORD, false)
			assert(not table.concat(state.launched[1].argv, " "):find("--inkdrop-mcp", 1, true))
			state.unhealthy = true
			Test.eq(cli.run(rt, { "claude", "--inkdrop-mcp=shared" }).code, 1)
			Test.eq(#state.launched, 1)
			Test.eq(cli.run(rt, { "claude", "--inkdrop-mcp=invalid" }).code, 1)
			rt.env.ORC_INKDROP_MCP_MODE = "shared"
			Test.eq(cli.run(rt, { "claude", "--inkdrop-mcp=inherit" }).code, 0)
			Test.eq(state.launched[2].opts.env.ORC_INKDROP_MCP_MODE, "inherit")
			Test.replace(package.loaded, "orc.inkdrop_service", {
				run = function(_, args)
					Test.eq(args, { "status", "--json" })
					return { code = 0, out = "service status" }
				end,
			})
			local result = cli.run(rt, { "inkdrop-mcp", "status", "--json" })
			Test.eq(result.out, "service status")
		end)
	end
)

Test.test("providers workers start only allowlisted MCP servers", function()
	fixture(function(rt, state)
		state.files["/home/.claude.json"] = rt.encode({
			mcpServers = {
				figma = { command = "figma", args = { "--figma-api-key=synthetic-secret" } },
				chrome = { command = "chrome" },
				off = { command = "off", disabled = true },
			},
		})
		-- A parent .mcp.json (such as ~/.mcp.json) applies; the nearest one wins.
		state.files["/.mcp.json"] = rt.encode({ mcpServers = { ink = { command = "far" } } })
		state.files["/repo/.mcp.json"] = rt.encode({ mcpServers = { other = { command = "x" } } })
		providers.plan(
			rt,
			{ kind = "claude", role = "scoper", mcp = { "ink" }, workerFile = "/p.json" }
		)
		Test.eq(rt.decode(state.files["/p.mcp.json"]).mcpServers.ink.command, "far")
		local main = providers.plan(rt, { kind = "claude", role = "main" })
		assert(not vim.tbl_contains(main.argv, "--strict-mcp-config"))
		local claude = providers.plan(rt, {
			kind = "claude",
			role = "implementer",
			mcp = { "figma" },
			workerFile = "/w/abc.json",
		})
		Test.eq(
			vim.list_slice(claude.argv, 2, 4),
			{ "--strict-mcp-config", "--mcp-config", "/w/abc.mcp.json" }
		)
		Test.eq(rt.decode(state.files["/w/abc.mcp.json"]).mcpServers, {
			figma = { command = "figma", args = { "--figma-api-key=synthetic-secret" } },
		})
		assert(not table.concat(claude.argv, " "):find("synthetic-secret", 1, true))
		for _, name in ipairs({ "missing", "off" }) do
			Test.raises("not configured: " .. name, function()
				providers.plan(
					rt,
					{ kind = "claude", role = "scoper", mcp = { name }, workerFile = "/w.json" }
				)
			end)
		end
		Test.raises("needs a worker record", function()
			providers.plan(rt, { kind = "claude", role = "scoper", mcp = { "figma" } })
		end)
		-- `codex mcp list` mixes config servers (figma, inkdrop) with plugin servers (cua_repl,
		-- browser) and gives no source, so every override must be a valid table on its own.
		local http, stdio = { type = "streamable_http" }, { type = "stdio" }
		state.mcpList = rt.encode({
			{ name = "figma", enabled = true, transport = http },
			{ name = "inkdrop", enabled = true, transport = http },
			{ name = "cua_repl", enabled = true, transport = stdio },
			{ name = "browser", enabled = true, transport = stdio },
			{ name = "chrome", enabled = false, transport = stdio },
		})
		local function codex_plan(allowlist)
			state.probes = {}
			local plan = providers.plan(rt, { kind = "codex", role = "implementer", mcp = allowlist })
			Test.eq(#state.probes, 2)
			return table.concat(plan.argv, " ")
		end
		Test.eq(
			codex_plan({ "figma", "browser" }),
			"codex --no-daemon -c "
				.. INKDROP_OFF
				.. ' -c mcp_servers.cua_repl={enabled=false,command="false"} --sandbox workspace-write '
				.. table.concat(codex_policy, " ")
		)
		local plugin_only = codex_plan({ "cua_repl" })
		assert(plugin_only:find(INKDROP_OFF, 1, true))
		assert(plugin_only:find('mcp_servers.figma={enabled=false,url="http://127.0.0.1:9/"}', 1, true))
		assert(plugin_only:find('mcp_servers.browser={enabled=false,command="false"}', 1, true))
		assert(not plugin_only:find("cua_repl", 1, true))
		assert(not plugin_only:find("chrome", 1, true))
		state.probes = {}
		Test.raises("not configured: chrome2", function()
			providers.plan(rt, { kind = "codex", role = "implementer", mcp = { "chrome2" } })
		end)
		Test.eq(#state.probes, 1)
		-- Nothing to disable needs no re-list.
		state.mcpList, state.probes =
			rt.encode({ { name = "figma", enabled = true, transport = http } }), {}
		providers.plan(rt, { kind = "codex", role = "implementer", mcp = { "figma" } })
		Test.eq(#state.probes, 1)
		for _, server in ipairs({
			{ name = "dotted.name", enabled = true, transport = stdio },
			{ name = "sse", enabled = true, transport = { type = "sse" } },
			{ name = "bare", enabled = true },
		}) do
			state.mcpList = rt.encode({ server })
			Test.raises("cannot disable Codex MCP server " .. server.name:gsub("%.", "%%."), function()
				providers.plan(rt, { kind = "codex", role = "implementer" })
			end)
		end
		state.mcpList = rt.encode({ { name = "cua_repl", enabled = true, transport = stdio } })
		state.verifyFail = true
		Test.raises("Codex rejected the worker MCP overrides: rejected", function()
			providers.plan(rt, { kind = "codex", role = "scoper" })
		end)
		state.verifyFail, state.verifyText = false, "not json"
		Test.raises("Codex rejected the worker MCP overrides", function()
			providers.plan(rt, { kind = "codex", role = "scoper" })
		end)
		-- A Codex that ignored an override must not launch the server silently.
		state.mcpList = rt.encode({
			{ name = "cua_repl", enabled = true, transport = stdio },
			{ name = "figma", enabled = true, transport = http },
		})
		state.verifyText =
			rt.encode({ { name = "cua_repl", enabled = true }, { name = "figma", enabled = true } })
		Test.raises("would still start: cua_repl", function()
			providers.plan(rt, { kind = "codex", role = "scoper", mcp = { "figma" } })
		end)
		state.verifyText = nil
		state.mcpList = "not json"
		Test.raises("cannot list Codex MCP servers", function()
			providers.plan(rt, { kind = "codex", role = "scoper" })
		end)
	end)
end)
