local rt = require("orc.runtime").new()

for _, name in ipairs({ "coverage_parser", "gate", "launcher", "process" }) do
	dofile(rt.path(rt.root, "test", name .. "_standalone.lua"))
end
