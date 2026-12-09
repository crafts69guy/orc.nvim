# orc.nvim

Visible, isolated multi-agent coding for Claude Code and Codex in
[Rex](https://www.superlogical.com/rex/docs).

One orchestrator agent scopes, delegates, reviews and ships. Implementers work in
separate Git worktrees inside Rex terminals you can watch and steer. Use
`orc status` to inspect task state. The orchestrator reads the diff and reruns
validation before accepting changes.

The CLI, harness hooks and agent generator run on standalone LuaJIT.

## Architecture

```mermaid
flowchart LR
  dev([Developer])
  subgraph harness[Claude Code / Codex]
    orch[Orchestrator<br/>rules · skills · hooks]
  end
  subgraph orc[orc.nvim · Lua]
    cli[orc CLI]
    core[Workflow core<br/>runs · records · reports]
  end
  subgraph rex[Rex]
    w1[Worker pane]
    w2[Worker pane]
  end
  wt[(Git worktrees<br/>via worktrunk)]
  state[(.scratch/ plans<br/>.orc/ records)]
  ink[(Inkdrop notes<br/>optional)]

  dev --> orch
  dev --> cli
  orch --> cli --> core
  core --> wt
  core -->|spawn · prompt| rex
  w1 & w2 -->|edit| wt
  w1 & w2 -->|run-specific report| core
  core --> state
  core -.-> ink
```

- **Harness** makes decisions from canonical Markdown roles, rules and skills.
- **orc** owns identities (`runId`), worktrees, subprocesses and report validation.
- **Rex** owns terminal processes, layout and events.

Details: [architecture](docs/architecture.md) · [Rex integration](docs/rex-integration.md).

## Requirements

- LuaJIT 2.1, luv, lunajson 1.2.3-1 and OpenSSL libcrypto. See [runtime dependencies](docs/runtime-dependencies.md).
- Git and [worktrunk](https://worktrunk.dev).
- Claude Code or Codex.
- [Rex](https://www.superlogical.com/rex/docs) for pane and pair workers.
- Optional: curl for the Inkdrop local-server integration.
- Development: StyLua 2.6, LuaLS 3.19.2 with its bundled luv annotations, and
  [standalone Tree-sitter for coverage](docs/coverage.md#parser-setup).

## Installation

Install the [runtime dependencies](docs/runtime-dependencies.md), then clone once
and put `bin` on PATH (fish shown).

```fish
git clone https://github.com/crafts69guy/orc.nvim ~/.local/share/orc.nvim
fish_add_path ~/.local/share/orc.nvim/bin
orc doctor
```

Register the checkout as a plugin marketplace for each harness you use:

```fish
claude plugin marketplace add ~/.local/share/orc.nvim
claude plugin install orc@orc-nvim
codex plugin marketplace add ~/.local/share/orc.nvim
codex plugin add orc@orc-nvim
```

The CLI also loads the local Claude plugin explicitly. Restart agent sessions and
approve new or changed hooks through the harness's normal trust controls before
relying on hook-driven automation. `orc update` fast-forwards its own clean
checkout and each local marketplace checkout orc installs from, then updates the
installed plugins in every Claude scope (user, project or local) that has orc.
After `orc update` changes hooks, re-trust them in Codex's `/hooks` before
workers can be acknowledged.

The `UserPromptSubmit` context hook warns the main agent when the latest input
usage reaches `ORC_CONTEXT_WARN` tokens (default `200000`; `0` disables it;
invalid values use the default). It reads only the last 512 KiB of a Claude
transcript or Codex rollout and ignores sidechains and workers (`ORC_ROLE` set).
At task boundaries, log progress in `.scratch/<feature>/log.md`, then `/clear`
and resume from the plan and log; use `/compact <focus>` mid-task.

Fresh orchestrator context from the Codex launcher or the SessionStart hook
includes the startup routing rule and its provenance. On a fresh Codex launch,
the hook skips equivalent guidance already supplied by the launcher. Make small,
low-risk edits directly, inspect the diff, and run the targeted checks. The
orchestrator may commit those edits in its current dedicated local session
worktree after verifying the staged diff and passing the required commit gates,
subject to user and repository approval requirements. Reassess the route when
the change crosses a risky boundary.
Before delegating, read the absolute workflow guide path in the session context.
The guide comes from the same Orc runtime and loads on demand.

[Plan](skills/plan/SKILL.md) fills gaps in the brief's done-evidence and runs
small in-scope experiments when they can settle a technical tradeoff. To revise
the prompt before planning, call [sharpen](skills/sharpen/SKILL.md) with
`/orc:sharpen` in Claude Code or select `orc:sharpen` from the `$` menu in Codex.
This explicit-only skill returns a revised prompt with primary sources, a method
and an independent check. It can propose a prototype within the task's scope
and leaves product and preference decisions to you.

[ICM Architect](skills/icm-architect/SKILL.md) builds a workspace from a process
or idea, or maps and restructures an existing folder, repository or vault. Run
`/orc:icm-architect` in Claude Code or select `orc:icm-architect` from Codex's
`$` menu. Both require explicit invocation. The skill includes templates and
optional local Python helpers for note indexes, link checks, JSONL graph export
and quote verification. Orc runs on LuaJIT independently of those helpers.

## Commands

| Command | Purpose |
| --- | --- |
| `orc claude`, `orc codex` | Start an orchestrator with shared rules and approved lessons |
| `orc claude --pair` | One Codex worker beside the orchestrator in Rex |
| `orc claude --panes`, `orc codex --panes` | Force pane delegation (automatic inside Rex) |
| `orc claude --no-panes`, `orc codex --no-panes` | Disable automatic pane mode |
| `orc wt new\|merge\|apply\|remove\|list\|session` | Manage isolated worktrees and serial merges; `apply` stages a task in the current checkout without committing on base; re-running it after a fix round stages only the delta; `new` reuses live task worktrees; a merge whose cleanup fails still reports `merged` with a `warning` |
| `orc pane close <task> --path <dir> [--force] [--no-review \| --review <file> \| --validated]` | Close a live TUI implementer after review or with current targeted validation. Reviewed closure checks the Git fingerprint and supports verified comment-only deletions in TypeScript and Lua. `--no-review` and `--force` support cleanup and existing workflow exceptions. Closure alone does not mark a task accepted. |
| `orc pane prune --path <dir>` | Close successful exits or idle/done workers with a matching done report and evidence, skipping unreviewed live TUI implementers; print closed/skipped JSON with reasons |
| `orc pane start ... [--allow-subdir] [--precheck '<cmd>']` | Require a checkout toplevel by default; check prerequisites before pane creation |
| `orc pane start ... [--mcp <name,...>]` | Workers start no MCP servers, configured or Codex-plugin, unless allowlisted; a Codex worker refuses to launch if Codex rejects the overrides or would still start one; the orchestrator keeps its own |
| `orc pane prompt ... --queue` | Queue follow-ups on acknowledged working TUI workers; await hook acknowledgment |
| `orc pane review <task> --path <dir> [--skill ponytail-review\|ponytail-audit] [--target <range\|paths>]` | Send an idle TUI worker a read-only review of its uncommitted diff (else `<base>...HEAD`). `pane wait` reports whether the checkout changed. Recheck fix-round paths with `--target` unless a new risky area requires independent review. |
| `orc pane review-begin <task> --path <dir> --review <new-file> [--prompt <file>]` | Pin the current run and write its review package to `<new-file>.diff`. The JSON result gives the absolute `package` path. The checkout must have changes or task commits. Pass `--prompt` to check the reviewer prompt for wording that pre-judges findings. Save the verdict at `--review` and pass that path to `pane close --review` after accepting it. |
| `orc pane validate <task> --path <dir> --check '<cmd>'` | Run a trusted targeted check with `sh -c` in the checkout of an idle Single TUI implementer started with `--risk non-risky`. A successful check authorizes `close --validated` for the same run and Git fingerprint. |
| `orc pane wait ... --until report` | Wait for a matching report, user-action block, exit/error, missing ACK or report, stall, or timeout. A done report may provide a `next` hint with its primary command in `nextArgv`. The hint may be accompanied by `validationEligible`. Follows new runs and lists replaced ones in `previousRuns`. Failures return `state: "wait-failed"` with a `hint`. |
| `orc pane pause <task> --path <dir>` | Interrupt a working TUI worker with Esc (or record a manual Esc); resume with `orc pane prompt` |
| `orc gate [--label <name>] [--log <file>] [--timing] -- <cmd...>` | Serialize heavy commands across the machine, stream output, and optionally record logs or emit queue and command timing |
| `orc status --json` | Feature/task/worker snapshot with warnings for shared stash entries, unclaimed task worktrees, and features ready to archive. Also usable outside Rex. |
| `orc diagnose <feature> [--json]` | Read worker costs by role and model and find stumbles with path and line evidence. |
| `orc doctor --json` | Prerequisite and integration checks |
| `orc context --scope all --json` | Audit static Claude/Codex context sources and report the invoked Orc runtime's rule provenance |
| `orc inkdrop init\|inbox\|claim\|push\|pull\|lessons` | Mirror managed feature blocks and approved lessons |
| `orc inkdrop-mcp` | Explicit shared Inkdrop service setup, migration and lifecycle |
| `orc completion fish` | Print fish completion definitions |
| `orc eval` | Explicitly run model-based behavior evaluations; `orc eval micro <spec.lua>` runs capped wording experiments with a control arm |
| `orc update` | Fast-forward the clean Git checkout and update installed plugins |

Run `orc --help` for arguments.

`orc claude` and `orc codex` replace the LuaJIT launcher with the harness in the
same process.

Choose `--level default|high|max` (or `ORC_LEVEL`; the flag wins):

| Level | Routing after deterministic checks |
| --- | --- |
| `default` (Single) | For explicitly non-risky TUI work, accept sufficient targeted evidence after diff inspection and the comment pass. Use pane self-review when that evidence is insufficient. Use independent review for security, concurrency, migrations, public APIs or fund safety. |
| `high` (Cascade) | Escalate kind or Claude model after a failed review round; record why |
| `max` (Critique) | Two independent reviews in parallel where available for every substantial diff, with one combined follow-up to the same implementer. |

Claude `high` and `max` share elevated role models; Codex model selection stays
native. Worker records in `orc status --json` show the level captured at start.
Older records show `default`. Prefer the other vendor for independent review.
If quota or unsupported transport prevents it, start a fresh same-vendor reviewer and
record the reason. If none can run, record the blocker and leave independent
review pending. Review and deterministic gates still apply when nothing can run
in parallel. If the implementer hits a usage limit, restart the same brief and
worktree with the other `--kind`.

Reviewers end with a `pass`, `fail` or `inconclusive` verdict, and inconclusive
is not a pass. For risky diffs they name the premise the change's safety rests
on and try to break it, including readers that grep misses. Implementers show a
reproducible bug fix or new check failing before the change and passing after.
When a fix round leaves its finding open, the orchestrator records the shared
assumption of the failed fixes and checks it before the next attempt.

Before any model review of a delegated diff, once the worker is idle, the orchestrator
follows the `no-comments` skill (explicit only, never invoked implicitly), which runs
the `comment-sicko` role with fresh context. It deletes every comment in scope except
legal or license headers; non-obvious behavior forced by an external dependency,
platform, vendor or protocol we cannot reshape; `prettier-ignore` and
`stylua: ignore`; lint suppressions whose rule is faulty, pedantic or style-only;
doc comments that define a public API contract; LuaLS type annotations; and issue
or RFC links that explain a constraint code cannot express. It flags our own
surprising code `MUST KILL` for a rename, extraction or type instead of prose. The
orchestrator merges accepted flags with the review findings into one follow-up and
offers to encode claimed constraints as checks. Roles write no comments outside these
exceptions; this overrides Ponytail's why-comments and `shortcut:` notes.

For `.ts` and `.tsx` work, orc ships pstack's `typescript-best-practices` skill with
its `principle-type-system-discipline` and `principle-boundary-discipline` skills.
As in pstack, all three are explicit-only: Claude honors `disable-model-invocation`,
Codex honors `agents/openai.yaml`, and the TypeScript skill links the principles.
The delegated guide puts the TypeScript skill's path in briefs and review prompts
for tasks that touch `.ts` or `.tsx` files, and `orc pane review` adds it. See
[third-party notices](THIRD_PARTY_NOTICES.md).

Every implementer brief and review prompt names orc's explicit-only
[test-discipline](skills/test-discipline/SKILL.md) skill: protect existing tests,
red before green, brief edge cases, a bounded mutation probe, deterministic tests,
property tests and coverage as a diagnostic. The orchestrator reruns one red claim
itself. Its JavaScript and TypeScript section adapts fast-check's
`javascript-testing-expert` skill. When the root `package.json` lists no
`fast-check`, session context asks the orchestrator to recommend the library once;
it installs it only with the user's approval. The upstream skill is not recommended
because it asks for test comments and self-installs packages, against orc's rules.

Tasks that change browser UI also name the explicit-only
[ui-verification](skills/ui-verification/SKILL.md) skill. It drives the page with ego
lite (`ego-browser`) across a viewport and color-scheme matrix and reports screenshots,
an overflow, target-size and alt/label audit, and console errors. It runs only in Claude
workers and the orchestrator; `orc pane review` adds its path.

Inside Rex (`REX_BLOCK` set), pane mode turns on automatically
unless pair mode, `--no-panes`, or `ORC_PANES=0` applies. `--panes` or `ORC_PANES=1`
forces it; `--panes` conflicts with `--no-panes`. Start workers with
`orc pane start <feature> <task> --path <checkout> --brief <file>`: Codex and
`--role implementer` are defaults. Use `--role scoper` for read-only scoping or
`--kind claude` for Claude. Scopers return reports in their final message; the
Stop hook saves a matching Run report when its file is absent.
Orc uses a non-empty `REX_SESSION` when present and otherwise resolves the session
from `REX_BLOCK` with `rex whoami`.

Choose a worker transport with `--transport tui|exec`:

| Transport | Providers | Trade-off |
| --- | --- | --- |
| `tui` (default, including older records) | Codex, Claude | Interactive steering, approvals, `pane prompt` follow-ups and hook-based reports |
| `exec` (opt-in for bounded one-turn work) | Codex | Headless JSONL events, token usage and start/wait/close |

For example, add `--transport exec` to `orc pane start`. Exec workers save raw
events to `<checkout>/.orc/runs/<runId>.jsonl` and store `threadId`, last-turn
`usage`, `exitCode` and `rateLimited` on the worker record. They retain the same
hook acknowledgement and Markdown report checks. `pane wait` returns
`rate-limited` with a restart hint when an exec error or stderr indicates a quota,
usage or rate limit. Close that worker and restart the same brief and worktree
with `--kind claude --transport tui`. Exec follow-ups currently require closing
and starting a new worker; the saved thread ID is diagnostic metadata, not an
automatic resume. Workers never answer approvals.

In pane mode, scopers and implementers use pane workers (Codex by default).
Independent review follows the vendor preference above and shippers stay native.
For one task add `--here --path <checkout>` and leave the checkout to its
implementer. Starting, closing, or pruning `--here` workers arranges the
orchestrator and its tiled orc workers in an equal grid. If the tiled layer
contains another pane, orc keeps Rex's existing placement. Closing from outside
the worker's tiled window also skips the grid. Parallel tasks use dispatch worktrees.
An implementer owns its checkout until it closes or exits successfully. For a failed
worker, run `orc pane close <task> --path <checkout> --no-review` before starting another
implementer there. If the worker has stopped and its pane is gone, use `--force` to mark its
record closed.
Start requires the checkout's git toplevel; `--allow-subdir` explicitly permits a
subdirectory. `--here` also supports a checkout in another repository.
`--precheck '<cmd>'` runs in `--path` using `sh -c` before creation;
failure returns `precheck-failed`, `exitCode` and the last 40 output lines without
creating a pane or worker record. Check prerequisites that already exist, not a
version bump or export assigned to the worker.
Use POSIX shell syntax in `--precheck` and `--check`. For scripts that require
another shell, name it explicitly, for example `--check 'bash scripts/check.bash'`.

Run `orc pane wait --until report` with the harness's background execution. It
continues through missing-evidence stops until the current run has a report with
Status and Validation, a native user-action block, process exit/error or timeout.
A worker that stays idle without that report for five minutes returns
`turn-ended-no-report` with a hint, because pane workers never resume on their own.
Plain wait reports `turn-ended-no-report` as soon as a turn ends without evidence.
Both wait modes return `unacknowledged` after 60 seconds without prompt
acknowledgment, with `evidence: false`, `report: null` and a hint. Check hook trust
in Codex (`/hooks`) or Claude and look for "Hook failed" messages in the pane.
Prune uses the same ownership/process checks as non-force close and a lock per task
across the repository.
A follow-up (`pane prompt`, with or without `--queue`, or `pane review`) makes its
run current at once. A running wait follows the newest run and restarts the
acknowledgment window. The `previousRuns` array lists each replaced run's `runId`,
`report` (or null) and `status`. Keep one wait running per worker. Wait failures
return `status: "error"`, `state: "wait-failed"`, `stderr` and a `hint`.
`pane prompt --queue` uses Codex Tab or Claude Enter on acknowledged working TUI
workers; `queued` awaits the same UserPromptSubmit acknowledgment as other delivery.
Until then the first turn's Stop keeps only that turn's final-message report, and
both wait modes count the 60-second acknowledgment window only after the running turn ends.
Without `--queue`, busy workers still return `not-sent`. `sent: true` means the
terminal write completed; `status` stays `unconfirmed` until the hook acknowledges it.

To pause, run `orc pane pause <task> --path <dir>`: it sends Esc to a working TUI
worker it owns, waits for the native idle state and records the ended turn, because
an interrupted turn emits no Stop hook. After a manual Esc it only records the idle
turn. It refuses permission or user-action dialogs. Resume with `orc pane prompt`,
which starts a new run with its own report path; never type into the pane by hand.

### Validation profile

Place optional free Markdown in the main checkout's `.orc/validation.md`, beside
`.orc/lessons.md`. Context audits list it as project memory and implementer prompts
tell workers to read it; it overrides the brief's Validate section. Describe three
tiers with concrete commands, for example:

```markdown
# Validation
- edit: run syntax and formatting checks on touched files.
- task: run focused behavior tests for the task.
- gate: run the full suite and coverage once before commit.
```

Workers run only edit and task tiers. After integration, the orchestrator runs the
gate tier once through `orc gate` against the exact tree to be committed. A gate
run covering that tree and the required checks can be reused. `orc gate` preserves
the child exit code, streams stdout/stderr and tees both to `--log` when supplied.
Its lock is `$ORC_GATE_LOCK`, otherwise `${XDG_CACHE_HOME:-~/.cache}/orc/gate.lock`.
The private JSON lock records pid, label, cwd and start time; waiting prints the
holder and age once, then sleeps. Dead owners and owners predating the last boot
by more than five seconds are recovered with a diagnostic. If uptime is unavailable,
live owners are retained.

Pass `--timing` to get an `orc gate: timing {…}` line on stderr after cleanup.
`queueMs` and `commandMs` are whole milliseconds from a monotonic clock. `commandMs`
is omitted if no child completion was observed. `exitCode` is included when the
gate has one. This summary is separate from child output and the `--log` file.

**Safety defaults:** permission bypass is explicit (`--yolo`), never the default.
Workers must not commit or push. A terminal's `done` indicator is not validation —
review the diff and rerun checks before accepting a task.

## Terminal workflow

- Run `orc status` to list feature tasks, or `orc status --json` for worker
  records, including pair workers without a plan. Worker records include the
  checkout, brief and report paths.
- Use `orc pane wait <task> --path <dir> --until report` to wait for a report
  and `orc pane prompt <task> --path <dir> --file <file>` for a TUI follow-up.
- Use Rex to focus a worker pane by its recorded session and block IDs or start
  a shell session in another project. See the
  [Rex command examples](docs/rex-integration.md#terminal-workflow).

## State and integrations

- Plans and capture logs live in the main checkout's `.scratch/<feature>/`.
  `status` lists only `.scratch/<feature>/plan.md`; move finished features to
  `.scratch/.archive/<feature>` to drop them from the snapshot.
  Approved lessons and worker records live in `.orc/`, excluded from Git.
- Every assignment has a `runId`; reports must identify it. An unconfirmed
  delivery is never resent automatically, and a failed follow-up never erases the
  previous report.
- Worker scans skip records whose root or file identity no longer matches; `status`
  lists their file paths in `warnings`. Unreadable or invalid JSON records remain errors.
- `status`, `doctor` and `context` emit `schemaVersion: 1` JSON. New fields are
  additive; consumers should ignore unknown fields and keep the distinction
  between `null`, empty arrays and empty objects. Each task carries a `state`
  (merged, agent, report status, `worktree` or `pending`); plain-text `orc status`
  prints it. Task report status comes from the matching worker's run-specific report,
  never a shared checkout report. A worker report counts only with `Status:` (`done|partial|needs-context|blocked`)
  and a nonempty `Validation`; markdown bold labels are accepted, and a headed
  `Validation` may hold deeper sub-headings.
- `orc context` reports `orchestratorRule` in JSON and prints the same provenance
  in text. Compare its absolute `path`, CLI `version`, and content `sha256` with
  the values in the fresh session context to identify which Orc runtime supplied
  the session rule. `--scope` filters the Claude/Codex audit findings and sources.
  Runtime provenance and any unscoped `orc` warnings describe the invoked runtime
  independently of that filter. An unreadable rule produces a warning and omits
  the fingerprint.

**Inkdrop** (optional) reads `INKDROP_LOCAL_USERNAME`, `INKDROP_LOCAL_PASSWORD`
and `INKDROP_LOCAL_SERVER_URL` (default `http://localhost:19840`). Keep
credentials in an untracked local file. Only loopback HTTP is accepted, redirects
are refused, and only the managed `<!-- orc:begin -->` block is replaced. For an
opt-in LaunchAgent shared by Claude, Codex and Rex workers, see
[shared Inkdrop MCP](docs/shared-inkdrop.md).

## Development

Build the pinned coverage grammar once per checkout, using the
[coverage parser setup](docs/coverage.md#parser-setup). Direct LuaJIT scripts such
as the eval tools use LuaJIT's standard module search paths. For rocks installed
in a separate tree, export absolute paths before running the checks below.

```fish
set orc_rocks "$HOME/.local/share/orc/rocks"
set -gx LUA_PATH "$orc_rocks/share/lua/5.1/?.lua;$orc_rocks/share/lua/5.1/?/init.lua;;"
set -gx LUA_CPATH "$orc_rocks/lib/lua/5.1/?.so;;"
```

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

Develop in a separate checkout and keep the plugin marketplaces on the
`~/.local/share/orc.nvim` clone. Claude and Codex copy the whole marketplace
folder into their plugin cache, untracked `.scratch`, `.orc` and `.worktrees`
included. Release by pushing the tag, then run `orc update`.

Tests use fake process/network adapters and temporary repositories; they never
call a model or need a Rex server. Coverage has separate 90% floors for lines,
branches and functions ([definitions](docs/coverage.md)). They catch untested
modules; they are not a target.

Paid evaluations are separate: `orc eval` enforces a model cost cap
(`ORC_EVAL_MAX_COST`, default 5 USD).

### Worktrunk project hooks

Use project hooks in `.config/wt.toml` as the deterministic gate before agent
review. For this project's validation, the recommended configuration is:

```toml
[pre-merge]
validate = '''
orc gate --label orc-pre-merge -- sh -c '
luajit test/run.lua --coverage &&
luajit scripts/gen-agents.lua --check &&
stylua --check lua test scripts bin/orc evals &&
lua_ls_dir=$(mktemp -d "${TMPDIR:-/tmp}/orc-luals.XXXXXX") &&
trap "rm -rf -- \"\$lua_ls_dir\"" EXIT &&
lua-language-server --check . --checklevel=Warning \
  --metapath="$lua_ls_dir/meta" --logpath="$lua_ls_dir/log"
'
'''

[pre-start]
copy = "wt step copy-ignored"
```

With project hooks approved, `orc wt merge` refuses a failing `pre-merge` check.
Approve them before relying on the gate: declining approval skips project hooks.
`pre-start` blocks worktree creation until it finishes, so dependencies exist before
`orc pane start`; `post-start` runs in the background and can race a worker or
`--precheck`. `copy-ignored` copies ignored build caches and dependencies such as
`node_modules` from the primary worktree; a package install (for example
`bun install`) also works. Limit
copies to intended caches with `.worktreeinclude`.

Task worktrees live in `.worktrees/` inside the main checkout, so they inherit the
project's Codex trust and stay within the orchestrator's project directory. Git and
rg skip them through `.git/info/exclude`; tools that walk the tree themselves do not.
Exclude `.worktrees/` from watchers, type checkers and test runners (for example
tsconfig `exclude`, Jest `modulePathIgnorePatterns`, Metro `resolver.blockList`,
ESLint ignores), or the main checkout indexes and runs in-flight tasks, and Metro
reports duplicate modules once `copy-ignored` copies `node_modules`.

Verified with Worktrunk v0.81.0 (`wt --help`, `wt hook --help`,
`wt step copy-ignored --help`) and the official
[hook](https://worktrunk.dev/hook/) and
[copy-ignored](https://worktrunk.dev/step/#wt-step-copy-ignored) documentation.

See also [cutover](docs/cutover.md) for migrating from the earlier Orchestra plugin.

## License

[MIT](LICENSE)
