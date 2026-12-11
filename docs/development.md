# Development

Contributor workflow for this repository: setup, validation, tests, what else a
change must touch, and release. User-facing behavior lives in the
[README](../README.md); module boundaries live in [architecture](architecture.md#modules).

## Setup

Install the [runtime dependencies](runtime-dependencies.md) and the development tools
listed in the [README requirements](../README.md#requirements). Build the pinned coverage grammar
once per checkout using the [coverage parser setup](coverage.md#parser-setup).
Task worktrees get it from the main checkout: the `pre-start` hook in
[`.config/wt.toml`](../.config/wt.toml) copies what
[`.worktreeinclude`](../.worktreeinclude) selects, read from the main checkout.
Direct LuaJIT scripts such as the eval tools use LuaJIT's standard module search
paths. For rocks installed in a separate tree, export absolute paths first:

```fish
set orc_rocks "$HOME/.local/share/orc/rocks"
set -gx LUA_PATH "$orc_rocks/share/lua/5.1/?.lua;$orc_rocks/share/lua/5.1/?/init.lua;;"
set -gx LUA_CPATH "$orc_rocks/lib/lua/5.1/?.so;;"
```

Develop in a separate checkout and keep the plugin marketplaces on the
`~/.local/share/orc.nvim` clone. Claude and Codex copy the whole marketplace
folder into their plugin cache, untracked `.scratch`, `.orc` and `.worktrees`
included.

## Validation

| Tier | Who | Commands |
|---|---|---|
| edit | anyone, after each edit | `stylua --check <touched Lua files>`, `git diff --check`; after editing `agents/`, `luajit scripts/gen-agents.lua` |
| task | workers | `luajit test/run.lua --filter <name>` for each touched module, then the whole-tree LuaLS check below |
| gate | orchestrator, once before commit | the `[pre-merge]` script in [`.config/wt.toml`](../.config/wt.toml), through `orc gate` |

The full set of checks, from the repository root:

```fish
luajit test/run.lua
luajit test/run.lua --coverage
luajit scripts/gen-agents.lua --check
luajit evals/rex-smoke.lua --self-check
luajit evals/rex-smoke.lua --self-check --transport tui
stylua --check lua test scripts bin/orc evals
sh -c '
lua_ls_dir=$(mktemp -d "${TMPDIR:-/tmp}/orc-luals.XXXXXX") &&
trap "rm -rf -- \"\$lua_ls_dir\"" EXIT &&
lua-language-server --check . --checklevel=Warning \
  --metapath="$lua_ls_dir/meta" --logpath="$lua_ls_dir/log"
'
```

Releases add `claude plugin validate .`.

## Tests

- `test/run.lua` loads every `test/*_spec.lua`; `test/standalone_spec.lua` runs
  the `*_standalone.lua` files. Shared helpers live in `test/support/`.
- Tests validate behavior, including errors and recovery, using fake process and
  network adapters and temporary repositories. They never call a model or need a
  Rex server.
- Pass deliberately wrong-typed values to production code only through
  `Test.invalid`, so every place that bypasses LuaLS type checks is searchable.
- Coverage reports lines, branches and functions separately, each at least 90%
  ([definitions](coverage.md)). The floor catches untested modules; it is not a
  target. Do not add tests only to raise coverage; follow
  [test-discipline](../skills/test-discipline/SKILL.md). Never replace missing
  coverage with estimates or exclude production modules.
- Paid model evals are separate from ordinary checks: `orc eval` enforces a cost
  cap (`ORC_EVAL_MAX_COST`, default 5 USD). See [evals](../evals/README.md).

## Change impact

| If you change | Also |
|---|---|
| `agents/*.md` | Run `luajit scripts/gen-agents.lua` and commit `codex/agents/*.toml` (`lua/orc/generator.lua:64`). Every `.md` there is loaded as an agent, so put no other Markdown in `agents/` (`lua/orc/context.lua:229`). |
| `rules/orchestrator.md`, `rules/delegated-workflow.md` | Session context prints their absolute paths and the orchestrator rule's SHA-256 (`lua/orc/hooks.lua:262`, `:299`). Keep both paths. |
| `skills/<name>/` | Review prompts hardcode the `test-discipline` and `typescript-best-practices` paths (the review prompt in `lua/orc/workers/launch.lua`); rules link skills by relative path. Credit vendored skills in `THIRD_PARTY_NOTICES.md`. |
| `hooks/hooks.json` | Eval builds rewrite every hook command (`lua/orc/eval.lua:86`); `orc doctor` checks Codex trust per hook event and the trusted plugin-cache fingerprint (`lua/orc/doctor.lua:62`), so a new event needs approval. |
| A top-level plugin directory | Plugin loaders find `agents/`, `skills/`, `hooks/` by convention; eval copies a fixed list (`lua/orc/eval.lua:68`). Do not move or rename them. |
| The version | `.claude-plugin/plugin.json`, `.claude-plugin/marketplace.json`, `.codex-plugin/plugin.json`, `lua/orc/cli.lua:4` and the version assertions in `test/core_spec.lua`. |
| A `lua/orc` module added or removed | Add or remove its row in [architecture](architecture.md#modules) (`test/docs_spec.lua` fails otherwise), a spec, and LuaLS annotations on exports. |
| A CLI command | `lua/orc/cli.lua` usage and dispatch table (`:242`), `lua/orc/completion.lua`, README Commands. |
| An eval case | `evals/<case>/case.yaml` and `fixture.lua`, the `cases` table (`lua/orc/eval.lua:5`), and [evals](../evals/README.md). |
| A runtime dependency | [runtime dependencies](runtime-dependencies.md) and the launcher hint in `bin/orc` and `scripts/gen-agents.lua`. |
| `AGENTS.md` | Keep it a short router: Codex truncates project docs over `project_doc_max_bytes` (`lua/orc/context.lua:441`) and `test/runtime_spec.lua` requires it at the root. |

## Release

Release by pushing the tag, then run `orc update`.
