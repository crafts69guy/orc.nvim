local codec = require("orc.codec")
local uv = require("luv")
local M = {}

---@param value unknown
---@return string
function M.describe(value)
	local ok, json = pcall(codec.encode, value)
	return ok and json or tostring(value)
end

---@param rt orc.Runtime
---@param timeout integer
---@param ready fun(): unknown
---@return boolean
function M.wait(rt, timeout, ready)
	local deadline = uv.hrtime() + timeout * 1000000
	while not ready() do
		if uv.hrtime() >= deadline then
			return false
		end
		rt.sleep(5)
	end
	return true
end

return M
