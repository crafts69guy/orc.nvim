if not Test then
	local source = debug.getinfo(1, "S").source:sub(2)
	local root = assert(source:match("^(.*)test/util_spec%.lua$"))
	package.path = root .. "lua/?.lua;" .. package.path
end

local editor = rawget(_G, "vim")

---@param name string
---@param run fun()
local function test(name, run)
	name = "standalone util " .. name
	if Test then
		Test.test(name, run)
	else
		local ok, err = xpcall(run, debug.traceback)
		assert(ok, name .. "\n" .. tostring(err))
		print("ok " .. name)
	end
end

---@param actual unknown
---@param expected unknown
local function eq(actual, expected)
	assert(actual == expected, "expected " .. tostring(expected) .. ", got " .. tostring(actual))
end

test("rejects sibling prefixes at the review boundary", function()
	local fs = require("orc.util").fs
	eq(fs.relpath("/repo", "/repo-copy/review.md"), nil)
	eq(fs.relpath("/repo//", "/repo/notes/../review.md"), "review.md")
	eq(fs.relpath("/repo", "/repo/./"), ".")
	eq(fs.relpath("/", "/repo/review.md"), "repo/review.md")
	eq(fs.relpath(".", "repo/../review.md"), "review.md")
	eq(fs.relpath(".", "../review.md"), nil)
end)

test("preserves Git NUL record boundaries without changing the host global", function()
	local util = require("orc.util")
	eq(rawget(_G, "vim"), editor)
	local records = "\0\0 M first file\0\0?? second\nfile\0\0"
	local expected = " M first file||?? second\nfile"
	eq(table.concat(util.split(records, "\0", { trimempty = true }), "|"), expected)
	eq(table.concat(util.split(records, "\0", { plain = true, trimempty = true }), "|"), expected)
	eq(table.concat(util.split(records, "\0"), "|"), "||" .. expected .. "||")
	eq(#util.split("\0\0", "\0", { trimempty = true }), 0)
	eq(#util.split("", "\0"), 1)
	eq(table.concat(util.split("first*second", "*", { plain = true }), "|"), "first|second")
	eq(table.concat(util.split("first \t second", "[ \t]+"), "|"), "first|second")
	local ok, err = pcall(util.split, "first", "z*")
	eq(ok, false)
	assert(tostring(err):find("separator must consume input", 1, true))
	eq(util.trim(" \t first  second\r\n"), "first  second")
	eq(util.trim(" \r\n\t"), "")
	local literal = "T.1+[x]%(?)^$-"
	eq(("topic--" .. literal):match("^topic%-%-" .. util.pesc(literal) .. "$"), "topic--" .. literal)
end)

test("slices and extends lists across nil entries while retaining false", function()
	local util = require("orc.util")
	local source = { false, true, "tail", true }
	source[2] = nil
	local slice = util.list_slice(source, 1, 3)
	eq(#slice, 2)
	eq(slice[1], false)
	eq(slice[2], "tail")
	eq(util.list_slice(source, 4)[1], true)
	eq(#util.list_slice(source, 3, 2), 0)
	local dst = { "head" }
	eq(util.list_extend(dst, source), dst)
	eq(#dst, 4)
	eq(dst[2], false)
	eq(dst[3], "tail")
	eq(dst[4], true)
	slice[1] = true
	eq(source[1], false)
	eq(source[2], nil)
end)

test("maps, filters and merges table values without overwriting inputs", function()
	local util = require("orc.util")
	local original = { enabled = true, optional = false, label = "old" }
	local update = { enabled = false, nested = { 1 } }
	local merged = util.tbl_extend("force", {}, original, update)
	eq(merged.enabled, false)
	eq(merged.nested, update.nested)
	merged.label = "new"
	eq(original.enabled, true)
	eq(original.label, "old")
	eq(util.tbl_count(merged), 4)
	local keys = util.tbl_keys(merged)
	table.sort(keys)
	eq(table.concat(keys, ","), "enabled,label,nested,optional")
	eq(util.tbl_contains(merged, false), true)
	eq(util.tbl_contains(merged, nil), false)
	local mapped = util.tbl_map(function(value)
		if type(value) == "boolean" then
			return false
		end
	end, original)
	eq(mapped.enabled, false)
	eq(mapped.label, nil)
	local filtered = util.tbl_filter(function(value)
		return value == false
	end, original)
	eq(#filtered, 1)
	eq(filtered[1], false)
end)

test("deep copies nested values and distinguishes missing fields from false", function()
	local util = require("orc.util")
	local shared = { enabled = false }
	local original = { shared, shared }
	local copy = util.deepcopy(original)
	eq(util.deep_equal(copy, original), true)
	eq(copy[1], copy[2])
	copy[1].enabled = true
	eq(original[1].enabled, false)
	eq(util.deep_equal(copy, original), false)
	eq(util.deep_equal(original, { {}, {} }), false)
	eq(util.deep_equal({ {}, {} }, original), false)
	eq(util.deep_equal(false, nil), false)
	local cycle = {}
	cycle[1] = cycle
	local copied_cycle = util.deepcopy(cycle)
	eq(rawequal(copied_cycle, cycle), false)
	eq(copied_cycle[1], copied_cycle)
	eq(util.deep_equal(copied_cycle, cycle), true)
end)

test("normalizes POSIX paths and keeps join, dirname and basename lexical", function()
	local fs = require("orc.util").fs
	eq(fs.normalize(""), "")
	eq(fs.normalize("./dir/.."), ".")
	eq(fs.normalize("one/../../../two//."), "../../two")
	eq(fs.normalize("/../../"), "/")
	eq(fs.normalize("///repo//a/../file/"), "/repo/file")
	eq(fs.normalize("//repo//a"), "//repo/a")
	eq(fs.joinpath("", "/repo/", "/a//", ""), "/repo/a/")
	eq(fs.joinpath("relative", "a/../.", "file"), "relative/a/.././file")
	eq(fs.dirname("file"), ".")
	eq(fs.dirname("/"), "/")
	eq(fs.dirname("/repo//file"), "/repo/")
	eq(fs.dirname("/repo/"), "/repo")
	eq(fs.dirname(nil), nil)
	eq(fs.basename("/repo/file"), "file")
	eq(fs.basename("/repo/"), "")
	eq(fs.basename("/"), "")
	eq(fs.basename(nil), nil)
end)

test("normalizes paths with HOME set, empty and unset", function()
	local fs = require("orc.util").fs
	local uv = require("luv")
	local home = os.getenv("HOME")
	local ok, err = xpcall(function()
		assert(uv.os_setenv("HOME", "/orc-util-home"))
		eq(fs.normalize("~/file"), "/orc-util-home/file")
		eq(fs.normalize("$HOME/file"), "/orc-util-home/file")
		assert(uv.os_setenv("HOME", ""))
		eq(fs.normalize("$HOME/file"), "/file")
		assert(uv.os_unsetenv("HOME"))
		eq(fs.normalize("$HOME/file"), "$HOME/file")
	end, debug.traceback)
	if home == nil then
		assert(uv.os_unsetenv("HOME"))
	else
		assert(uv.os_setenv("HOME", home))
	end
	assert(ok, err)
end)

test("keeps symlink resolution at the call site", function()
	local fs = require("orc.util").fs
	local uv = require("luv")
	local root = assert(uv.fs_mkdtemp(assert(uv.os_tmpdir()) .. "/orc-util-XXXXXX"))
	local repo, outside = root .. "/repo", root .. "/outside"
	local link = repo .. "/link"
	local ok, err = xpcall(function()
		assert(uv.fs_mkdir(repo, 448))
		assert(uv.fs_mkdir(outside, 448))
		assert(uv.fs_symlink(outside, link))
		eq(fs.relpath(repo, link .. "/review.md"), "link/review.md")
		eq(fs.normalize(link .. "/../review.md"), repo .. "/review.md")
		eq(fs.relpath(assert(uv.fs_realpath(repo)), assert(uv.fs_realpath(link)) .. "/review.md"), nil)
	end, debug.traceback)
	uv.fs_unlink(link)
	uv.fs_rmdir(repo)
	uv.fs_rmdir(outside)
	assert(uv.fs_rmdir(root))
	assert(ok, err)
end)
