local rt = require("orc.runtime").new()
local uv = require("luv")
local runner = rt.path(rt.root, "test", "run.lua")

local function run_specs(specs, args, coverage_source)
	local caller, fixtures = Test.temp(), Test.temp()
	for index, body in ipairs(specs) do
		rt.write(("%s/test/%02d_spec.lua"):format(fixtures, index), body)
	end
	if coverage_source then
		rt.write(rt.path(fixtures, "lua", "sample.lua"), coverage_source)
	end
	local command = { assert(uv.exepath()), runner }
	for _, value in ipairs(args or {}) do
		command[#command + 1] = value
	end
	local result = rt.exec(command, {
		timeout = 20000,
		cwd = caller,
		env = {
			ORC_TEST_ROOT = fixtures,
			ORC_OWNED = "session",
			REX_SESSION = "session",
			INKDROP_USER = "session",
			CLAUDE_CONFIG_DIR = "session",
			CODEX_HOME = "session",
			TMPDIR = fixtures,
		},
	})
	Test.eq(result.signal, 0)
	Test.eq(rt.list(caller), {})
	return result, fixtures
end

Test.test("runner isolates invoking session variables in the test host and its children", function()
	local result = run_specs({
		[[Test.test("isolated", function()
			local rt = require("orc.runtime").new()
			local child = rt.exec({"/usr/bin/env"})
			assert(child.code == 0 and child.signal == 0, child.stderr)
			for _, name in ipairs({"ORC_TEST_ROOT", "ORC_OWNED", "REX_SESSION", "INKDROP_USER", "CLAUDE_CONFIG_DIR", "CODEX_HOME"}) do
				assert(os.getenv(name) == nil, name)
				assert(rt.env[name] == nil, name)
				assert(not child.stdout:find(name .. "=", 1, true), name)
			end
		end)]],
	})
	assert(result.code == 0, result.stdout .. result.stderr)
end)

Test.test("runner discovers specs in order and supports literal filters", function()
	local result = run_specs({
		'Test.test("[fine] first", function() end)',
		'Test.test("excluded", function() error("filter missed") end)\nTest.test("[fine] second", function() end)',
	}, { "--filter", "[fine]" })
	Test.eq(result.code, 0)
	Test.eq(result.stdout, "ok [fine] first\nok [fine] second\n# pass 2\n# fail 0\n")
end)

Test.test("runner rejects filters with no matching tests", function()
	local result = run_specs({ 'Test.test("fine", function() end)' }, { "--filter", "never matches" })
	Test.eq(result.code, 1)
	assert(result.stderr:find("no tests matched", 1, true), result.stderr)
	assert(not result.stdout:find("# pass", 1, true), result.stdout)
end)

Test.test("runner fails on an instrumentation error before running any tests", function()
	local result, fixtures = run_specs(
		{ 'Test.test("fine", function() end)' },
		{ "--coverage" },
		"local function incomplete("
	)
	Test.eq(result.code, 1)
	assert(result.stderr:find("coverage: unsupported Lua syntax", 1, true), result.stderr)
	assert(not result.stdout:find("ok fine", 1, true), result.stdout)
	assert(not rt.exists(rt.path(fixtures, "coverage")))
end)

Test.test(
	"runner reports all three coverage metrics and fails a passing spec below the floor",
	function()
		local result, fixtures = run_specs({
			[[Test.test("covered branch", function() Test.eq(require("sample")(true), 1) end)]],
		}, { "--coverage" }, "return function(flag) if flag then return 1 end end")
		Test.eq(result.code, 1)
		assert(result.stdout:find("ok covered branch\n", 1, true), result.stdout)
		assert(result.stderr:find("branches 50.00% < 90.00% (1/2)", 1, true), result.stderr)
		local report = rt.decode(assert(rt.read(rt.path(fixtures, "coverage", "report.json"))))
		for _, name in ipairs({ "lines", "branches", "functions" }) do
			local metric = name == "branches" and { hit = 1, total = 2, percent = 50 }
				or { hit = 1, total = 1, percent = 100 }
			Test.eq(report[name], metric)
			local expected = ("# coverage %s %d/%d %.2f%%"):format(
				name,
				metric.hit,
				metric.total,
				metric.percent
			)
			assert(result.stdout:find(expected, 1, true), result.stdout)
		end
	end
)

Test.test("runner exits 1 for a failing test", function()
	local result = run_specs({ 'Test.test("bad", function() error("boom") end)' })
	Test.eq(result.code, 1)
	assert(result.stderr:find("not ok bad", 1, true), result.stderr)
end)

Test.test("runner restores Test.replace values in stack order after every test", function()
	local result = run_specs({
		[[_G.orc_probe = "orig"
		Test.test("nested exercise", function()
			Test.replace(_G, "orc_probe", "A", function()
				Test.replace(_G, "orc_probe", "B")
			end)
			Test.eq(_G.orc_probe, "orig")
		end)
		Test.test("early restore", function()
			local restore = Test.replace(_G, "orc_probe", "A")
			Test.replace(_G, "orc_probe", "B")
			restore()
			restore()
			Test.eq(_G.orc_probe, "orig")
			Test.replace(_G, "orc_probe", "C")
			restore()
			Test.eq(_G.orc_probe, "C")
		end)
		Test.test("failing", function()
			Test.replace(_G, "orc_probe", "A")
			Test.replace(_G, "orc_probe", "B")
			error("boom")
		end)
		Test.test("after failure", function()
			Test.eq(_G.orc_probe, "orig")
		end)]],
	})
	Test.eq(result.code, 1)
	for _, name in ipairs({ "nested exercise", "early restore", "after failure" }) do
		assert(result.stdout:find("ok " .. name .. "\n", 1, true), result.stdout .. result.stderr)
	end
	assert(result.stderr:find("not ok failing", 1, true), result.stderr)
	assert(result.stdout:find("# pass 3", 1, true), result.stdout)
end)

Test.test("runner fails and removes temporary files when a test exits early", function()
	local result, fixtures = run_specs({
		'Test.test("quitter", function() Test.temp(); os.exit(0) end)',
		'Test.test("later", function() end)',
	})
	Test.eq(result.code, 1)
	assert(
		result.stderr:find("exited before the run finished (last test: quitter)", 1, true),
		result.stderr
	)
	assert(not result.stdout:find("# pass", 1, true), result.stdout)
	Test.eq(rt.list(fixtures), { "test" })
end)

Test.test("runner cleans up after early exit even when coverage shutdown fails", function()
	local result, fixtures = run_specs({
		[[Test.test("quitter with nested coverage", function()
			Test.temp()
			local coverage = require("test.support.coverage")
			local _, manifest = coverage.instrument("return true", "nested.lua")
			coverage.collector({ manifest }).activate()
			os.exit(0)
		end)]],
	}, { "--coverage" }, "return true")
	Test.eq(result.code, 1)
	Test.eq(rt.list(fixtures), { "lua", "test" })
	assert(
		result.stderr:find(
			"exited before the run finished (last test: quitter with nested coverage)",
			1,
			true
		),
		result.stderr
	)
	assert(result.stderr:find("coverage shutdown failed", 1, true), result.stderr)
	assert(
		result.stderr:find("coverage: collectors must stop in reverse order", 1, true),
		result.stderr
	)
	assert(not result.stdout:find("# pass", 1, true), result.stdout)
end)
