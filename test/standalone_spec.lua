local rt = require("orc.runtime").new()
local uv = require("luv")

for _, name in ipairs({ "coverage_parser", "exec_worker", "gate", "launcher", "process" }) do
	local path = rt.path(rt.root, "test", name .. "_standalone.lua")
	if name == "exec_worker" then
		Test.test("exec_worker standalone cleans up after pane closure", function()
			local result = rt.exec({ assert(uv.exepath()), path }, { cwd = rt.root })
			assert(result.code == 0, result.stdout .. result.stderr)
		end)
	else
		dofile(path)
	end
end
