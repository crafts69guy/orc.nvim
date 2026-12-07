local M = {}

local credential_names = {
	"INKDROP_LOCAL_USERNAME",
	"INKDROP_LOCAL_PASSWORD",
	"INKDROP_LOCAL_SERVER_URL",
}

local secret_fragments = { "KEY", "TOKEN", "SECRET", "PASSWORD", "PASSWD", "CREDENTIAL", "PRIVATE" }

local function worker_secret(name)
	name = name:upper()
	-- shortcut: harness auth prefixes stay at launch until provider authentication can be isolated.
	if
		name:match("^ANTHROPIC_")
		or name:match("^CLAUDE_")
		or name:match("^OPENAI_")
		or name:match("^CODEX_")
	then
		return false
	end
	if name:match("^INKDROP_LOCAL_") then
		return true
	end
	for _, fragment in ipairs(secret_fragments) do
		if name:find(fragment, 1, true) then
			return true
		end
	end
	return false
end

local function decoded(rt, path)
	local text, err = rt.read(path)
	if not text then
		assert(not err or tostring(err):match("^ENOENT"), "orc: cannot read Claude MCP configuration")
		return {}
	end
	local ok, value = pcall(rt.decode, text)
	assert(ok and type(value) == "table", "orc: cannot read Claude MCP configuration")
	return value
end

-- Claude's effective entry for one MCP server: local project, then .mcp.json, then user scope.
local function claude_lookup(rt, cwd, name)
	local home = assert(rt.env.HOME, "orc: Claude MCP lookup requires HOME")
	local path = rt.env.CLAUDE_CONFIG_DIR and rt.path(rt.env.CLAUDE_CONFIG_DIR, ".claude.json")
		or rt.path(home, ".claude.json")
	local user = decoded(rt, path)
	local entry = user.mcpServers and user.mcpServers[name]
	local git = rt.exec({ "git", "rev-parse", "--show-toplevel" }, { cwd = cwd })
	local root = git.code == 0 and vim.trim(git.stdout) or cwd
	if root == "" then
		root = cwd
	end
	-- Claude also loads .mcp.json from parent directories (for example ~/.mcp.json); nearest wins.
	local dir = root
	repeat
		local project = decoded(rt, rt.path(dir, ".mcp.json"))
		if project.mcpServers and project.mcpServers[name] then
			entry = project.mcpServers[name]
			break
		end
		local parent = vim.fs.dirname(dir)
		local top = parent == dir
		dir = parent
	until top
	local canonical = vim.uv.fs_realpath(cwd) or cwd
	local local_config = user.projects
		and (user.projects[canonical] or user.projects[cwd] or user.projects[root])
	entry = local_config and local_config.mcpServers and local_config.mcpServers[name] or entry
	assert(entry == nil or type(entry) == "table", "orc: invalid Claude MCP entry " .. name)
	return entry and vim.deepcopy(entry)
end

local function claude_entry(rt, cwd)
	local result = claude_lookup(rt, cwd, "inkdrop") or {}
	assert(result.disabled ~= true, "orc: Inkdrop is disabled in the provider configuration")
	for _, key in ipairs({ "headers", "headersHelper", "oauth", "auth" }) do
		local value = result[key]
		assert(
			value == nil
				or value == vim.NIL
				or value == ""
				or type(value) == "table" and next(value) == nil,
			"orc: authenticated Claude Inkdrop cannot be converted safely to this unauthenticated local bridge; manual review of authentication fields is required"
		)
	end
	for _, key in ipairs({
		"command",
		"args",
		"env",
		"cwd",
		"headers",
		"headersHelper",
		"oauth",
		"auth",
	}) do
		result[key] = nil
	end
	return result
end

local function codex_config_args(args)
	local config, index = {}, 1
	while index <= #args do
		local word = args[index]
		if word == "--" then
			break
		end
		assert(
			word ~= "--cd" and not word:match("^%-%-cd=") and not word:match("^%-C"),
			"orc: shared Inkdrop does not support native Codex directory overrides; select the working directory before launching orc"
		)
		assert(
			not word:match("^%-%-remote[=%-]?") and word ~= "--remote",
			"orc: shared Inkdrop requires a local Codex provider"
		)
		local option, value
		if word == "-c" or word == "--config" or word == "-p" or word == "--profile" then
			option, value = word, args[index + 1]
			assert(value and value ~= "", "orc: missing provider configuration value")
			index = index + 1
		elseif word:match("^%-%-config=") then
			option, value = "--config", word:sub(10)
		elseif word:match("^%-%-profile=") then
			option, value = "--profile", word:sub(11)
		elseif word:match("^%-c.") then
			option, value = "-c", word:sub(3)
		elseif word:match("^%-p.") then
			option, value = "-p", word:sub(3)
		end
		if option then
			if option == "-c" or option == "--config" then
				local key = (value:match("^%s*([^=]+)=") or ""):gsub("['\"%s]", "")
				local field = key:match("^mcp_servers%.inkdrop%.([^.]+)$")
				assert(
					key ~= "mcp_servers"
						and key ~= "mcp_servers.inkdrop"
						and not vim.tbl_contains(
							{ "command", "args", "env", "env_vars", "cwd", "url", "required" },
							field
						),
					"orc: conflicting Inkdrop transport override; use explicit migration"
				)
			end
			vim.list_extend(config, { option, value })
		end
		index = index + 1
	end
	return config
end

local function shared_args(rt, kind, cwd, args, config)
	if kind == "claude" then
		for _, word in ipairs(args) do
			if word == "--" then
				break
			end
			assert(
				word ~= "--strict-mcp-config"
					and not word:match("^%-%-mcp%-config[=]?")
					and not word:match("^%-%-strict%-mcp%-config="),
				"orc: conflicting Claude MCP options in shared Inkdrop mode"
			)
		end
		local entry = claude_entry(rt, cwd)
		entry.type, entry.url = "http", config.url
		return entry
	end
	local inspect = { "codex" }
	vim.list_extend(inspect, codex_config_args(args))
	vim.list_extend(inspect, { "mcp", "get", "inkdrop", "--json" })
	local clean_env = {}
	for _, name in ipairs(credential_names) do
		clean_env[name] = false
	end
	local response = rt.exec(inspect, { cwd = cwd, timeout = 5000, env = clean_env })
	local ok, entry = pcall(rt.decode, response.stdout)
	assert(
		response.code == 0
			and ok
			and type(entry) == "table"
			and entry.enabled == true
			and (entry.disabled_reason == nil or entry.disabled_reason == vim.NIL)
			and type(entry.transport) == "table"
			and entry.transport.type == "streamable_http"
			and entry.transport.url == config.url,
		"orc: Codex Inkdrop must be migrated to the shared HTTP endpoint; run orc inkdrop-mcp migrate --provider codex"
	)
	return { "-c", "mcp_servers.inkdrop.required=true" }
end

local codex_placeholder =
	{ stdio = 'command="false"', streamable_http = 'url="http://127.0.0.1:9/"' }

-- Workers start no MCP server unless the brief allowlists it: every session otherwise
-- spawns its own copy of each configured or plugin-provided server.
local function worker_mcp(rt, kind, cwd, allowed, shared, worker_file)
	if kind == "claude" then
		local servers = {}
		if shared then
			servers.inkdrop = shared
		end
		for name in pairs(allowed) do
			if not servers[name] then
				local entry = claude_lookup(rt, cwd, name)
				assert(entry and entry.disabled ~= true, "orc: Claude MCP server not configured: " .. name)
				servers[name] = entry
			end
		end
		if next(servers) == nil then
			return { "--strict-mcp-config" }
		end
		-- A private file, not argv: entries can carry credentials in env or args.
		local file = assert(worker_file, "orc: MCP allowlist needs a worker record"):gsub("%.json$", "")
			.. ".mcp.json"
		rt.mkdir(vim.fs.dirname(file))
		rt.write(file, rt.encode({ mcpServers = servers }))
		return { "--strict-mcp-config", "--mcp-config", file }
	end
	local clean_env = {}
	for _, name in ipairs(credential_names) do
		clean_env[name] = false
	end
	local response = rt.exec(
		{ "codex", "mcp", "list", "--json" },
		{ cwd = cwd, timeout = 5000, env = clean_env }
	)
	local ok, servers = pcall(rt.decode, response.stdout)
	assert(
		response.code == 0 and ok and type(servers) == "table",
		"orc: cannot list Codex MCP servers: " .. response.stderr
	)
	local args, found = {}, {}
	for _, server in ipairs(servers) do
		local name = server.name
		found[name] = true
		if server.enabled == true and not allowed[name] then
			assert(name:match("^[%w_-]+$"), "orc: cannot disable Codex MCP server " .. name)
			-- Plugin servers have no config table, and Codex rejects one without a transport,
			-- so the disabled entry carries a never-started placeholder of the listed type.
			local transport =
				codex_placeholder[type(server.transport) == "table" and server.transport.type]
			assert(transport, "orc: cannot disable Codex MCP server " .. name .. ": unknown transport")
			vim.list_extend(
				args,
				{ "-c", "mcp_servers." .. name .. "={enabled=false," .. transport .. "}" }
			)
		end
	end
	for name in pairs(allowed) do
		assert(found[name], "orc: Codex MCP server not configured: " .. name)
	end
	if #args == 0 then
		return args
	end
	-- Re-list with the overrides: the worker must load its config and start only the allowlist.
	local check = rt.exec(
		vim.list_extend(vim.list_extend({ "codex" }, args), { "mcp", "list", "--json" }),
		{ cwd = cwd, timeout = 5000, env = clean_env }
	)
	local loaded, after = pcall(rt.decode, check.stdout)
	assert(
		check.code == 0 and loaded and type(after) == "table",
		"orc: Codex rejected the worker MCP overrides: " .. check.stderr
	)
	for _, server in ipairs(after) do
		assert(
			server.enabled ~= true or allowed[server.name],
			"orc: Codex MCP server would still start: " .. tostring(server.name)
		)
	end
	return args
end

---@class orc.ProviderRequest
---@field kind "claude"|"codex" Native provider executable.
---@field role "main"|"implementer"|"scoper" Existing workflow role.
---@field cwd? string Working directory.
---@field flags? table Orc-owned launcher options.
---@field args? string[] Native arguments, passed through without shell parsing.
---@field prompt? string Worker assignment appended as one argument.
---@field workerFile? string Durable record passed to worker hooks.
---@field transport? 'tui'|'exec' Codex-only headless worker transport; defaults to tui.
---@field mcp? string[] MCP servers a worker may start; workers start none by default.

---@class orc.LaunchSpec
---@field argv string[] Provider executable and native arguments.
---@field cwd string Working directory.
---@field env table<string,string|boolean> Environment changes; false removes a variable.

---Build a native provider launch without starting its process or managing a shared service.
---Shared mode performs a bounded connection/configuration preflight and never falls back to STDIO.
---Worker launches remove caller-known secret names except harness auth prefixes;
---Codex additionally filters secret patterns from model-run shell environments.
---Codex launches send default Neovim logs to a file in the system temp directory.
---Claude high/max levels share elevated role models; explicit native models win.
---@param rt orc.Runtime
---@param request orc.ProviderRequest
---@return orc.LaunchSpec
function M.plan(rt, request)
	local kind, role = request.kind, request.role
	assert(kind == "claude" or kind == "codex", "orc: unknown provider")
	assert(role == "main" or role == "implementer" or role == "scoper", "orc: unknown provider role")
	local transport = request.transport or "tui"
	assert(transport == "tui" or transport == "exec", "orc: transport must be tui or exec")
	assert(
		transport ~= "exec" or kind == "codex" and role ~= "main",
		"orc: exec transport requires a Codex worker"
	)
	local flags, args, cwd = request.flags or {}, request.args or {}, request.cwd or rt.cwd
	---@type table<string,string|false>
	local env = { ORC = "1", ORC_ROLE = role, ORC_CODEX_CONTEXT_FINGERPRINT = false }
	if role == "main" then
		env.ORC_ROLE = ""
		env.ORC_PAIR, env.ORC_PANES = flags.pair and "1" or false, flags.panes and "1" or false
		if flags.level then
			env.ORC_LEVEL = flags.level
		end
	else
		env.ORC_WORKER_FILE, env.PATH = request.workerFile, rt.env.PATH or ""
		for name in pairs(rt.env) do
			if worker_secret(name) then
				env[name] = false
			end
		end
	end
	local mcp = require("orc.inkdrop_mcp")
	local config = mcp.resolve(rt, flags["inkdrop-mcp"])
	env.ORC_INKDROP_MCP_MODE = config.mode
	if config.paths and config.paths.config then
		env.ORC_INKDROP_MCP_CONFIG = config.paths.config
	end
	---@type string[]
	local command = { kind }
	if kind == "codex" then
		local log = rt.env.NVIM_LOG_FILE
		local default_log = rt.path(vim.fn.stdpath("state"), "nvim.log")
		if not log or log == "" or log == "nvim.log" or log == default_log then
			local fd, path = vim.uv.fs_mkstemp(rt.path(vim.uv.os_tmpdir() or "/tmp", "orc-nvim-XXXXXX"))
			log = "/dev/null"
			if fd then
				vim.uv.fs_close(fd)
				log = path
			end
		end
		env.NVIM_LOG_FILE = log
		-- Keep hooks and model shell commands in the launch environment, not a shared daemon's.
		command[#command + 1] = "--no-daemon"
		if transport == "exec" then
			vim.list_extend(command, { "exec", "--json" })
		end
	end
	local allowed = {}
	for _, name in ipairs(request.mcp or {}) do
		allowed[name] = true
	end
	local shared
	if config.mode == "shared" and (role == "main" or allowed.inkdrop) then
		local extra = shared_args(rt, kind, cwd, args, config)
		local health = mcp.check(rt, config)
		assert(
			health.ok,
			"orc: shared Inkdrop MCP is unavailable: "
				.. tostring(health.error)
				.. "; check orc inkdrop-mcp status, then start, repair or retry"
		)
		if kind == "codex" then
			vim.list_extend(command, extra)
		elseif role == "main" then
			vim.list_extend(command, { "--mcp-config", rt.encode({ mcpServers = { inkdrop = extra } }) })
		else
			shared = extra
		end
		for _, name in ipairs(credential_names) do
			env[name] = false
		end
		-- Rex's daemon environment may differ from the caller whose provider config was checked.
		env.HOME = rt.env.HOME
		env.CODEX_HOME = rt.env.CODEX_HOME or false
		env.CLAUDE_CONFIG_DIR = rt.env.CLAUDE_CONFIG_DIR or false
	end
	if role ~= "main" then
		vim.list_extend(command, worker_mcp(rt, kind, cwd, allowed, shared, request.workerFile))
	end
	local run_rt = vim.tbl_extend("force", {}, rt, {
		cwd = cwd,
		env = vim.tbl_extend("force", {}, rt.env, env),
	})
	for name, value in pairs(run_rt.env) do
		if value == false then
			run_rt.env[name] = nil
		end
	end
	if kind == "claude" then
		local elevated = run_rt.env.ORC_LEVEL == "high" or run_rt.env.ORC_LEVEL == "max"
		-- --mcp-config and --disallowedTools are variadic, so a following option must
		-- precede any positional prompt; --plugin-dir always follows them.
		if role == "scoper" then
			vim.list_extend(command, { "--disallowedTools", "Edit,Write,NotebookEdit" })
		end
		vim.list_extend(command, { "--plugin-dir", rt.root })
		local model = false
		for _, word in ipairs(args) do
			model = model or word == "--model" or word:match("^%-%-model=") ~= nil
		end
		if not model then
			local selected = "sonnet"
			if role == "scoper" then
				if not elevated then
					selected = "haiku"
				end
			elseif role == "main" or elevated then
				selected = "opus"
			end
			vim.list_extend(command, { "--model", selected })
		end
		if flags.yolo then
			command[#command + 1] = "--dangerously-skip-permissions"
		end
		if role == "main" and elevated then
			local definitions = {}
			local function list(value)
				return vim.tbl_map(vim.trim, vim.split(value or "", ",", { trimempty = true }))
			end
			for _, file in ipairs(rt.list(rt.path(rt.root, "agents"))) do
				if file:match("%.md$") then
					local data, body =
						require("orc.generator").parse(assert(rt.read(rt.path(rt.root, "agents", file))))
					definitions[data.name] = {
						description = data.description,
						prompt = body,
						tools = list(data.tools),
						-- A missing preloaded skill is skipped with a debug-log warning.
						skills = data.skills and list(data.skills) or nil,
						model = (data.name == "implementer" or data.name == "reviewer") and "opus" or "sonnet",
					}
				end
			end
			vim.list_extend(command, { "--agents", rt.encode(definitions) })
		end
	elseif role == "implementer" then
		vim.list_extend(command, { "--sandbox", "workspace-write" })
	elseif role == "scoper" then
		vim.list_extend(command, { "--sandbox", "read-only" })
	else
		local context, fingerprint = require("orc.hooks").context(run_rt, cwd)
		if fingerprint then
			env.ORC_CODEX_CONTEXT_FINGERPRINT = vim.uv.os_getpid() .. ":" .. fingerprint
		end
		for _, word in ipairs(args) do
			if word == "--" then
				break
			elseif word:match("^%-c") or word == "--config" or word:match("^%-%-config=") then
				env.ORC_CODEX_CONTEXT_FINGERPRINT = false
				break
			end
		end
		vim.list_extend(command, { "-c", "developer_instructions=" .. rt.encode(context) })
		for _, file in ipairs(rt.list(rt.path(rt.root, "codex", "agents"))) do
			if file:match("%.toml$") then
				local name, path = file:gsub("%.toml$", ""), rt.path(rt.root, "codex", "agents", file)
				vim.list_extend(command, { "-c", "agents." .. name .. ".config_file=" .. rt.encode(path) })
				local description = (rt.read(path) or ""):match("\ndescription = ([^\n]+)")
				if description then
					vim.list_extend(command, { "-c", "agents." .. name .. ".description=" .. description })
				end
			end
		end
		local common = require("orc.worktrees").common(rt, cwd)
		if common then
			vim.list_extend(command, { "--add-dir", common })
		end
		if flags.yolo then
			command[#command + 1] = "--dangerously-bypass-approvals-and-sandbox"
		end
	end
	if kind == "codex" and role ~= "main" then
		local exclude = { "INKDROP_LOCAL_*" }
		for _, fragment in ipairs(secret_fragments) do
			exclude[#exclude + 1] = "*" .. fragment .. "*"
		end
		vim.list_extend(command, {
			"-c",
			"shell_environment_policy.ignore_default_excludes=false",
			"-c",
			"shell_environment_policy.exclude=" .. rt.encode(exclude),
		})
	end
	vim.list_extend(command, args)
	if request.prompt then
		command[#command + 1] = request.prompt
	end
	return { argv = command, cwd = cwd, env = env }
end

return M
