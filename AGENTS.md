# orc.nvim

Standalone Lua 5.1 implementation on LuaJIT 2.1 with Rex integration, shipped as
a Claude Code and Codex plugin. All owned runtime code is Lua; there is no
Node/JavaScript or legacy orc runtime bridge. The optional shared Inkdrop service
uses pinned external proxy/backend dependencies. No Herdr or semantic-index
integration.

## Rules

- Codex: use apply_patch for edits and run shell commands with shell="fish" on macOS.
- Do not overwrite user changes. Work only in your assigned ownership; do not
  edit another task's files.
- Documentation and exported Lua interfaces need LuaLS annotations.
- Markdown is canonical for roles, rules and skills.
- Comments: write none outside the exceptions listed in
  [comment-sicko](agents/comment-sicko.md), even where Ponytail asks for
  why-comments or `shortcut:` notes. Run
  [no-comments](skills/no-comments/SKILL.md) on delegated diffs before model review.
- Before finishing, run the checks for your tier in
  [development](docs/development.md#validation).

## Where to go

| Task | Read |
|---|---|
| Find the module for a behavior | [architecture](docs/architecture.md#modules) |
| Set up, validate, test, release | [development](docs/development.md) |
| What else a change must touch | [change impact](docs/development.md#change-impact) |
| Worker roles | `agents/*.md` (source of the generated `codex/agents/*.toml`) |
| Orchestrator and delegation rules | `rules/orchestrator.md`, `rules/delegated-workflow.md` |
| Skills | `skills/<name>/SKILL.md` |
| Harness hooks | `hooks/hooks.json`, then `lua/orc/hooks.lua` |
| Paid evals and benchmarks | [evals](evals/README.md) |
| Rex, Inkdrop, runtime dependencies, coverage | `docs/rex-integration.md`, `docs/shared-inkdrop.md`, `docs/runtime-dependencies.md`, `docs/coverage.md` |
| User-facing commands and behavior | [README](README.md) |

## Layout

Plugin loaders and installed caches resolve `agents/`, `skills/`, `hooks/`,
`rules/`, `bin/`, `codex/`, `.claude-plugin/` and `.codex-plugin/` from the
repository root, so these paths are fixed. For the same reason there is no
`CONTEXT.md` in `agents/` or `skills/`: every Markdown file in `agents/` loads as
an agent. Folder contracts for code live in
[development](docs/development.md) instead.
