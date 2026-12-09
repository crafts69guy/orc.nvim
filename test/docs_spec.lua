local runtime = require("orc.runtime")

Test.test("architecture module table lists exactly the lua/orc modules", function()
	local rt = runtime.new()
	local doc = assert(rt.read(rt.path(rt.root, "docs", "architecture.md")))
	local section =
		assert(doc:match("\n## Modules\n(.-)\n## "), "docs/architecture.md has no ## Modules section")
	local listed, actual = {}, {}
	for name in section:gmatch("\n| `([^`\n]+%.lua)` |") do
		listed[#listed + 1] = name
	end
	for _, name in ipairs(rt.list(rt.path(rt.root, "lua", "orc"))) do
		if name:match("%.lua$") then
			actual[#actual + 1] = name
		end
	end
	for _, name in ipairs(rt.list(rt.path(rt.root, "lua", "orc", "workers"))) do
		if name:match("%.lua$") then
			actual[#actual + 1] = "workers/" .. name
		end
	end
	table.sort(listed)
	table.sort(actual)
	Test.eq(listed, actual)
end)
