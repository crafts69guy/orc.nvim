local test = Test and Test.test
if not test then
	assert(rawget(_G, "vim") == nil, "standalone codec tests require LuaJIT without Neovim")
	package.path = "./lua/?.lua;" .. package.path
	test = function(name, exercise)
		exercise()
		print("ok " .. name)
	end
end

test("codec matches generator and hook fingerprint bytes", function()
	local codec = require("orc.codec")
	local generator = 'Write "réponse" at C:\\temp/a\n\tNext line\r\n\26\127\\u001A'
	local context = {
		"0.1.0",
		'# Règles\nUse "quoted" rules.\n',
		"/tmp/orc repo",
		{ "note\tstep", "C:\\temp\0\31\127" },
	}
	local encoded_generator =
		[["Write \"réponse\" at C:\\temp/a\n\tNext line\r\n\u001a\u007f\\u001A"]]
	local encoded_context =
		[=[["0.1.0","# Règles\nUse \"quoted\" rules.\n","/tmp/orc repo",["note\tstep","C:\\temp\u0000\u001f\u007f"]]]=]
	local fingerprint = "8086af6e8c464d6b6bf0758d3871cbb8e15a8afdd48f05f0702c0e8d07e0a1bc"
	assert(codec.encode(generator) == encoded_generator, "generator string escape bytes changed")
	assert(codec.encode(context) == encoded_context, "hook context JSON bytes changed")
	assert(codec.sha256(codec.encode(context)) == fingerprint, "hook fingerprint changed")
end)

test("codec preserves JSON shapes and absent keys through round trips", function()
	local codec = require("orc.codec")
	local text = '[null,{},[],{"values":[null,{},[]]}]'
	local value = codec.decode(" " .. text .. " \t\r\n")
	assert(codec.islist(value) and #value == 4 and value[0] == nil)
	assert(value[1] == codec.null and not codec.islist(codec.null))
	assert(not codec.islist(value[2]) and next(value[2]) == nil)
	assert(codec.islist(value[3]) and next(value[3]) == nil)
	assert(not codec.islist(value[4]) and value[4].missing == nil)
	assert(codec.encode(value) == text)
	assert(codec.encode({ {}, codec.empty_object(), codec.null }) == "[[],{},null]")
	assert(not codec.islist(false) and not codec.islist({ [2] = true }))
	assert(not codec.islist({ true, named = true }))
	assert(codec.decode('"\\u00e9\\ud83d\\ude00\\u0000\\n\\/"') == "é😀\0\n/")
	assert(codec.decode('{"a\\u0000b":false}')["a\0b"] == false)
	assert(codec.decode("false") == false and codec.decode("null") == codec.null)
end)

test("codec preserves raw non-UTF-8 bytes in filenames and keys", function()
	local codec = require("orc.codec")
	local key, path = "name-\192\128", "/tmp/file-\255"
	local text = '{"' .. key .. '":"' .. path .. '"}'
	assert(codec.encode({ [key] = path }) == text)
	assert(codec.decode(text)[key] == path)
end)

test("codec applies the finite number check after duplicate keys are resolved", function()
	local codec = require("orc.codec")
	assert(codec.decode('{"n":1e999,"n":0}').n == 0)
	assert(not pcall(codec.decode, '{"n":0,"n":1e999}'))
end)

test("codec bounds shallow JSON structure and ignores punctuation in strings", function()
	local codec = require("orc.codec")
	local item = [=[{"nested":["[,{:\"\\",null]},]=]
	local count = 10922
	local at_limit = "[" .. item:rep(count) .. "null,null,null]"
	local over_limit = at_limit:sub(1, -2) .. ",null]"
	local ok, err = pcall(codec.decode, over_limit)
	assert(
		not ok and tostring(err):find("JSON structure exceeds", 1, true),
		"shallow JSON exceeded the budget without a structural error"
	)
	local decoded = codec.decode(at_limit)
	assert(#decoded == count + 3 and decoded[count + 3] == codec.null)
	assert(decoded[count].nested[1] == '[,{:"\\')
end)

test("codec rejects malformed documents and recovers on the next decode", function()
	local codec = require("orc.codec")
	for _, invalid in ipairs({
		"",
		"/* comment */ []",
		"[1,]",
		'{"a":1,}',
		"[] {}",
		"null\0",
		"[01]",
		"[1.]",
		'"raw\nline"',
		[["\ud800x"]],
		[["\ud800\u0000\udc00"]],
	}) do
		assert(
			not pcall(codec.decode, invalid),
			"accepted malformed JSON " .. string.format("%q", invalid)
		)
	end
	assert(codec.decode([["\ud800\udc00"]]) == "𐀀")
	local nested = string.rep("[", 1001) .. string.rep("]", 1001)
	local ok, err = pcall(codec.decode, nested)
	assert(not ok and tostring(err):find("too deeply nested", 1, true))
	ok, err = pcall(codec.decode, string.rep(" ", 16 * 1024 * 1024) .. "null")
	assert(not ok and tostring(err):find("16 MiB", 1, true))
	assert(not pcall(codec.decode, '{"value":1e999}'))
	assert(codec.decode("[1.5e+2]")[1] == 150)
end)

test("codec rejects unsupported tables without dropping values", function()
	local codec = require("orc.codec")
	local cycle = {}
	cycle[1] = cycle
	assert(not pcall(codec.encode, cycle))
	assert(not pcall(codec.encode, { [0] = 1 }))
	assert(not pcall(codec.encode, { "item", named = true }))
	assert(codec.encode(nil) == "null" and codec.encode(false) == "false")
end)

test("codec hashes and Base64-encodes bytes after NUL", function()
	local codec = require("orc.codec")
	assert(codec.sha256("") == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
	assert(codec.sha256("a\0b") == "59b271ae1bbcb1d31d41929817f4b16fb439eb4f31520b5ad1d5ce98920a7138")
	assert(codec.base64("") == "" and codec.base64("a\0b") == "YQBi")
	assert(codec.base64("\255") == "/w==" and codec.base64("ab") == "YWI=")
end)
