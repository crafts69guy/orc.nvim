local function exercise()
	assert(rawget(_G, "vim") == nil, "run this check with standalone LuaJIT")
	local parser = require("test.support.treesitter_lua")

	local function condition()
		local root = parser.parse('if "é" and\n   ready then\n  return [=[ok]=]\nend')
		assert(root:type() == "chunk" and not root:has_error())
		local statement = assert(root:iter_children()())
		assert(statement:type() == "if_statement")
		assert(statement:field("missing") == nil)
		return assert(statement:field("condition"))
	end

	local node = condition()
	collectgarbage("collect")
	assert(node:type() == "binary_expression")
	local sr, sc, er, ec = node:range()
	assert(sr == 0 and sc == 3 and er == 1 and ec == 8, "incorrect multiline range")

	local left = assert(node:field("left"))
	local _, left_start, _, left_end = left:range()
	assert(left:named() and left:type() == "string" and left_start == 3 and left_end == 7)
	local children = node:iter_children()
	local first = assert(children())
	assert(first:type() == "string")
	local token = assert(children())
	assert(not token:named() and token:type() == "and", "missing anonymous operator")
	local right = assert(children())
	assert(right:type() == "identifier" and right:start() == 1 and children() == nil)

	assert(parser.parse("if x then"):has_error(), "syntax error was lost")
	assert(not parser.parse("return 1"):has_error(), "valid parse after syntax error failed")
	assert(rawget(_G, "vim") == nil)
end

if Test then
	Test.test("coverage standalone parser preserves ranges, nodes and errors", exercise)
else
	exercise()
	print("ok standalone coverage parser")
end
