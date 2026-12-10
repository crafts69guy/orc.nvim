local util = require("orc.util")
local M = {}

---@param rt orc.Runtime
---@param code integer
---@param value table
---@return table
function M.result(rt, code, value)
	return { code = code, out = rt.encode(value) .. "\n", err = "", result = value }
end

---@param path string
---@return string
function M.quote_path(path)
	return "'" .. path:gsub("[\\']", [['\%0']]) .. "'"
end

---@param task string
---@param path string
---@param ... string?
---@return string[]
function M.worker_target_args(task, path, ...)
	local args = { "--path", path, ... }
	if task:sub(1, 1) == "-" then
		util.list_extend(args, { "--", task })
	else
		table.insert(args, 1, task)
	end
	return args
end

---@param task string
---@param path string
---@param ... string?
---@return string
function M.worker_target_hint(task, path, ...)
	return table.concat(M.worker_target_args(task, M.quote_path(path), ...), " ")
end

---@param record orc.Worker
---@return string
function M.independent_review_hint(record)
	return "run no-comments if the project uses it, then orc pane review-begin "
		.. M.worker_target_hint(record.task, record.path, "--review", "<new-file>", "[--prompt <file>]")
		.. " to create the package for independent review; read and accept its verdict, then run orc pane close "
		.. M.worker_target_hint(record.task, record.path, "--review", "<saved report>")
end

return M
