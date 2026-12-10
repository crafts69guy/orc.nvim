# Coverage contract

The test-only instrumenter is Lua and parses with standalone Tree-sitter.
It instruments copies/in-memory chunks, never rewrites production files, and
registers the source inventory before executing tests. An unloaded module and an
uncalled nested function remain visible as uncovered.

The three thresholds are independent and are each at least 90%. They are a
tripwire for untested modules, not a target; test quality is judged by the red
evidence in [test-discipline](../skills/test-discipline/SKILL.md) and, for risky
tasks, the orchestrator's own mutant.
The metrics:

- **Lines:** original source lines containing executable statement sites. Several
  sites on the same line count as one line. Structural delimiters, comments and
  continuation-only expression lines are not executable statement sites. This is
  source-statement coverage, not VM instruction coverage or V8's definition.
- **Branches:** independently observed outcomes of conditions and short-circuit
  evaluation. For loops distinguish continuation from normal termination; a
  `break` or `return` does not count as normal termination. A line hit is never
  substituted for a branch hit.
- **Functions:** each Lua function body is a static site, including anonymous
  callbacks and functions whose containing module was never loaded.

The report retains original file/line identities. It must report missing source,
parse errors and unsupported constructs as failures, not omit them. Production
modules, entrypoints and scripts are included; test infrastructure is outside the
product inventory. Gates measure the statically inventoried copies in one test
session. Entrypoints are also exercised in that session; separate subprocess
smoke checks do not contribute fabricated or inferred counters.

A golden corpus verifies partial/complete outcomes,
same-line conditions, short-circuit side effects, nested functions, varargs,
multiple returns, coroutine behavior, zero-iteration loops, break and early return.
Counters must not alter the behavior of the source. Intentional missing-coverage
examples prove that each threshold can independently reject a passing test suite.

Instrumentation changes require their corpus tests as well as the full product
suite. Percentages from this tool are not claimed to be numerically equivalent to
the former Node implementation's coverage.

## Parser setup

Install LuaJIT, the shared Tree-sitter C library and a C compiler. On macOS,
install `luajit` and `tree-sitter` with Homebrew and use the Xcode Command Line
Tools for the compiler. On Linux, use the distribution's shared-library
development package if it provides Tree-sitter 0.25 or later with grammar
ABI 15. Ensure `libtree-sitter` is on the system's dynamic library search path.

Run these commands from the checkout.

```sh
sh test/support/install-coverage-parser.sh
luajit test/coverage_parser_standalone.lua
luajit test/run.lua --filter coverage
luajit test/run.lua --coverage
```

The setup script uses `curl` and `tar` to fetch the pinned Lua grammar and builds
a private library in `.scratch/coverage-parser/` in each checkout. Run setup
before running the coverage specs or collecting coverage.
[Upstream Lua grammar v0.5.0](https://github.com/tree-sitter-grammars/tree-sitter-lua/tree/10fe0054734eec83049514ea2e718b2a56acd0c9).
