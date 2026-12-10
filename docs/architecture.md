# Architecture

## Responsibilities

```mermaid
flowchart TD
  user[Developer] --> cli[orc CLI]
  user --> agent[Claude or Codex orchestrator]
  agent --> cli
  cli --> core
  core --> git[Git and worktrunk]
  core --> rex[Rex adapter]
  rex --> workers[Harness workers in terminal blocks]
  workers --> report[Run-specific reports]
  report --> core
  core --> ink[Inkdrop managed notes]
```

The harness makes decisions using canonical Markdown roles, rules and skills.
The Lua workflow manages identities, files, subprocesses and reports. Rex owns
terminal processes, layout and events.
Execution levels select Single (`default`), Cascade (`high`) or Critique (`max`)
in the injected context. Worker records store the launch level. Claude
`high`/`max` share model routing while Codex uses native model selection.

## Modules

`bin/orc` builds a runtime and calls `orc.cli`; every module under `lua/orc/`
takes that runtime adapter, so tests swap in fakes. `test/docs_spec.lua` keeps
this table in step with the directory.

| Module | Job | Main tests |
|---|---|---|
| `cli.lua` | `orc` usage and command dispatch; launches Claude or Codex; `orc update` | `core_spec` |
| `args.lua` | Flag parsing for subcommands | `args_spec` |
| `runtime.lua` | Runtime adapter: filesystem, environment, processes, JSON | `runtime_spec` |
| `process.lua` | libuv process driver: capture, stream, timeout, `execve` replace | `process_standalone` |
| `util.lua` | Path, filesystem, string and table helpers | `util_spec` |
| `codec.lua` | JSON, base64 and SHA-256 | `codec_spec` |
| `hooks.lua` | `orc hook`: session context, command guard, worker events, handback | `core_spec`, `context_spec` |
| `providers.lua` | Harness launch plan: argv, scrubbed environment, role sandbox, MCP mode | `providers_spec` |
| `workers.lua` | `orc pane`: worker lifecycle from start to close, and `worker-run` | `workers_spec` |
| `workers/launch.lua` | Worker launch, prompts, follow-ups, pause, and Exec runner lifecycle | `workers_spec`, `exec_worker_standalone` |
| `workers/pane.lua` | Rex pane identity, observation, launch reconciliation, grid layout, and owned close | `workers_spec` |
| `workers/records.lua` | Durable worker records, locks, run IDs, and checkout ownership | `workers_spec` |
| `workers/response.lua` | Worker JSON envelopes, target arguments, and command hints | `workers_spec` |
| `workers/review.lua` | Git fingerprints, review packages, pins, and evidence matching | `workers_spec` |
| `workers/wait.lua` | Worker wait deadlines, Rex event stream lifecycle, and run replacement | `workers_spec` |
| `exec_worker.lua` | Codex `exec --json` runner behind `--transport exec` | `exec_worker_spec` |
| `rex.lua` | Rex CLI discovery and session/block identity | `workers_spec` |
| `rex_grid.lua` | Worker pane grid layout | `rex_grid_spec` |
| `review_delta.lua` | Checkout snapshots and reviewed-tree comparison, comment-only deltas | `review_delta_spec` |
| `worktrees.lua` | `orc wt`: sessions, task worktrees, merge and apply; main checkout root | `core_spec` |
| `status.lua` | `orc status`: features, tasks, worker records, merge records | `core_spec` |
| `gate.lua` | `orc gate`: machine-wide validation lock, log tee, timing | `gate_spec` |
| `doctor.lua` | `orc doctor`: launcher, harness and hook-trust prerequisites | `core_spec` |
| `context.lua` | `orc context`: audit of instructions, skills and agents each harness loads | `integrations_spec` |
| `diagnose.lua` | `orc diagnose`: per-feature runs, tokens and stumbles from records and transcripts | `diagnose_spec` |
| `lessons.lua` | Parse and select approved lessons from `.orc/lessons.md` | `core_spec` |
| `generator.lua` | Render `agents/*.md` into `codex/agents/*.toml` | `core_spec` |
| `completion.lua` | Fish completions | `core_spec` |
| `eval.lua` | `orc eval`: plugin copy, case scaffolds, paid runs and benchmarks | `evals_spec` |
| `micro.lua` | `orc eval micro`: wording micro-tests | `micro_spec` |
| `inkdrop.lua` | `orc inkdrop`: managed-note sync over the local REST server | `integrations_spec` |
| `inkdrop_mcp.lua` | Shared Inkdrop MCP paths, credentials and health checks | `inkdrop_mcp_spec` |
| `inkdrop_service.lua` | `orc inkdrop-mcp`: LaunchAgent install, migration and rollback | `inkdrop_service_spec` |

## Runtime

The LuaJIT runtime uses `luv` for filesystem and process support, `orc.util`
for paths, and `orc.codec` for JSON. The CLI and generator resolve their own real
paths and load Orc modules from that checkout or plugin cache. Their startup
uses LuaJIT's `-E` flag and removes relative module search entries. Hooks write
machine-readable stdout and send diagnostics to stderr. See [runtime dependencies](runtime-dependencies.md).

The `UserPromptSubmit` context hook checks only a 512 KiB transcript tail for the
latest main-thread input usage (Claude usage plus cache tokens, or Codex rollout
`event_msg` / `token_count` → `info.last_token_usage.input_tokens`). It emits a
user warning and orchestration context at `ORC_CONTEXT_WARN`, which is off unless
it is a positive number; workers skip it. Missing or unusable usage produces no output.

Captured commands receive an argv list. Interactive harnesses inherit file
descriptors 0/1/2 and propagate exit/signal status. No shell is used to concatenate
user input into commands. Business modules accept a runtime adapter for tests.

Each runtime owns one `orc.process.new(defaults)` driver. The driver reads
the current `cwd` and `env` fields at each launch, including after either
field is reassigned. Command options can override cwd and environment values.
Numeric values become strings and `false` removes a variable. On macOS and
Linux, stdin is streamed with `MSG_NOSIGNAL` on the owned socket, preserving
the launcher's SIGPIPE disposition. Call `sleep` to
dispatch async and streaming callbacks outside libuv. A callback can run
synchronous commands or call `sleep` to pump libuv. Queued callbacks run after
the current callback returns. Normal completion follows child exit and output
drainage. On timeout or stop, the driver sends SIGTERM, escalates to SIGKILL
after 250 ms, and allows another 250 ms for pipes held by descendants.
Interactive launches inherit terminal descriptors, and `replace` uses
`execve` to keep the launcher PID. Failure to enter the launch directory
returns status 1. A missing executable returns 127. When execution fails after
entering the launch directory, `replace` attempts to restore the caller's
directory and reports the original execution error. If that directory is
unavailable, the caller remains in the launch directory.

If SIGKILL fails for a reason other than ESRCH, the driver closes its I/O and
reports `stop_error` and a diagnostic in `stderr` with code 1 and signal 0.
The exit watcher remains active, and a stream or async handle's `running()`
stays true until that watcher observes exit. The gate keeps pumping libuv and
holds the lock until the child exits. A closed output pipe uses the same cleanup
path as other write failures. The Exec worker stops Codex when pane output fails
and waits for the child before marking the run finished.

Every Codex launch uses `--no-daemon` so hooks and model shell commands inherit
the launch's `ORC_*` and Rex identity variables. The shared app-server daemon can
retain another session's environment, preventing worker acknowledgement. Bypassing
it means no shared daemon MCP connections and slower startup.

`pane start --transport exec` opts Codex workers into a Lua runner in the owned
Rex block: `orc worker-run <record-file>`. `providers.plan` builds the same
scrubbed environment and role sandbox with `codex --no-daemon exec --json`.
The prompt keeps the run marker and hook/report protocol. TUI remains the default
for both providers and for records written before the transport field existed.

The runner tees stdout bytes to `<checkout>/.orc/runs/<runId>.jsonl`, emits short
event summaries, and reports root `app=orc` working/done/error states using
[OSC 7501](https://www.superlogical.com/rex/docs/build/program-status).
Thread identity, last-turn usage, exit status and rate-limit detection use the
same atomic state lock and run-ID checks as hooks and snapshots. The runner
saves completion once after attempting the final pane status write. If the
write fails after a successful child exit, the completion records a failure.
Terminal metadata survives concurrent hook updates. A closed record stays closed.
An exec usage/rate limit takes precedence over native status and `pane wait`
returns `rate-limited` with an alternate-provider restart hint. Exec does not
send stdin or answer approvals. `pane prompt` rejects exec workers; resume with
a new Rex block is deferred, so close/start creates a fresh thread.

The [Codex JSONL event definitions at 0.167.0](https://github.com/openai/codex/blob/rust-v0.167.0/codex-rs/exec/src/exec_events.rs)
define top-level `error.message`, nested `turn.failed.error.message`,
`thread.started.thread_id` and `turn.completed.usage`. These shapes were checked
alongside local `codex exec --help` and `codex exec resume --help`; no paid model
smoke is part of ordinary validation.

## Identity and recovery

Every assignment has a distinct `runId`. A durable record associates its feature,
task and worktree with the Rex server/session/block and acknowledged prompt.
The record's block ID, not its label, identifies a terminal the workflow may close.
If a create response is lost, Orc uses a run-specific label to locate candidates
and verifies the Rex server, terminal and worker process before saving the block
ID. Retrying an unresolved launch checks the same run for its pane.
`pane wait` waits for its Rex event process to exit before reconnecting or
returning. Reconnecting triggers a fresh snapshot even if the new stream is quiet.

Process state, self-reported program state and reviewed task outcome are separate.
Unknown delivery stays unconfirmed until the receiving harness acknowledges it;
retrying an ambiguous send must not type a duplicate prompt. Report validation
checks the current run ID and required sections. Only the orchestrator accepts
work after reading the diff and rerunning the task's validation.
For a saved independent review, `pane review-begin` binds a new report path to the
current run and Git fingerprint, writes `<review-file>.diff`, and returns its
absolute path as `package`. The package includes the checkout status, stat and
patch, with untracked files shown as additions. A clean task branch uses its
commit log, stat and patch against its base. An empty review or an unreadable or
pre-judging `--prompt` file prevents the pin and package from being created.
The report and package paths must be outside the task checkout or Git-ignored.
`pane close --review` checks the pin against the current checkout and the chosen
report after the orchestrator reads the verdict.

Single TUI implementers may start with `--risk non-risky`. After inspecting the
diff and its acceptance criteria, the orchestrator can supply a trusted targeted
shell command to `pane validate --check`. It requires a current acknowledged
done report and an idle owned worker. Success records the run, hook revision
and Git fingerprint. `pane close --validated` checks those against live state
before it closes. A failed recheck clears previous evidence. A new run, worktree
or index change, or worker activity makes old proof unusable. Ignored files are
outside the Git fingerprint. `validationEligible` in a wait response advertises
the route, and a validated close includes `validation: "validated"`.

`pane start` guards the checkout's own git toplevel (`--allow-subdir` is explicit),
including `--here` starts in another repository. `--precheck` runs via `sh -c`
before pane or record creation. Failure includes its exit code and last 40
output lines. A signal exit reports 128 plus the signal number.
Queued TUI prompts retain process/owner and hook revision checks, submit using
Codex Tab or Claude Enter, and await the next run's UserPromptSubmit acknowledgment.
Runs on one worker record form a single compare-and-swap chain, so `pane wait`
follows a follow-up to the newest run and reports replaced runs in `previousRuns`.
`wait --until report` ignores missing-evidence stops; plain wait exposes them as
`turn-ended-no-report`. Native user-action blocks remain distinct from turn endings.
Both wait modes return `unacknowledged` with a recovery hint after 60 seconds
without prompt acknowledgment. For queued prompts, the window starts when Rex
reports the running turn as `idle` or `done`.
Native `working` clears an observed hook block after an auto-resolved permission.

The Codex launcher includes guidance even when the SessionStart hook is missing
or untrusted. At fresh startup, the hook can skip equivalent guidance when the
direct parent PID matches the launcher and its fingerprint matches the hook's
rule version, rule content, checkout and dynamic guidance. Installation paths
in the provenance display are excluded. Resume, clear, compaction and mismatched
launches still use normal hook context. Orc omits the launch fingerprint when
the caller supplies a Codex config override.

`orc diagnose <feature> [--json]` reads the main checkout's worker records,
Codex and Claude transcripts, available exec logs, and guard denies within the
feature's observed time window. It counts runs, turns, tool calls, failures and
tokens, and measures elapsed time from the earliest and latest recorded
timestamps. Totals group workers by role and last recorded model. For a run
identified in both sources, the rollout supplies the counts. Codex uses
`input_tokens`, which already includes cached input. Claude sums `input_tokens`,
`cache_read_input_tokens`, and `cache_creation_input_tokens` once per assistant
message ID. Both providers use `output_tokens` for output. Stumbles cite the
source path and line, with command previews capped at 80 characters. Raw prompts,
tool output and file contents stay in their source files. JSON reports use
`schemaVersion: 1`.

The shared main checkout's `.orc/validation.md` is optional project memory and is
injected into implementer prompts. Workers run edit/task tiers. The orchestrator
runs the gate tier on the integrated tree before commit through `orc gate`. The
gate uses an exclusive private machine-wide JSON lock with owner metadata,
sleeps between polls, recovers
dead pids and pre-boot owners, streams both output channels and releases on
command/error/handled exit. `--timing` reports the time to acquire the lock and
the time to observe command completion on stderr. It does not change the lock
or log format.

Use Worktrunk project hooks in `.config/wt.toml` as the deterministic gate before
agent review: an approved `pre-merge` hook runs the project's validation and
aborts `orc wt merge` on failure. A `post-start` hook running
`wt step copy-ignored` copies ignored build caches from the primary worktree in
the background when a worktree is created. Hook names, location and lifecycle
were verified against Worktrunk v0.81.0's `wt --help` and `wt hook --help` and its
[hook documentation](https://worktrunk.dev/hook/); see the
[recommended configuration](../README.md#worktrunk-project-hooks).

## Permissions

The workflow never answers trust or approval dialogs. Restricted roles do not
receive the orchestrator's shared Git-directory access. Hook command guards prevent
accidental workflow violations; they are not a security sandbox against arbitrary
same-user programs or access to a terminal server. Real restrictions come from the
harness/OS sandbox and available credentials.

The command guard blocks restricted roles from changing the Git stash shared by all worktrees.
Push and pull request commands need the user: for the main Claude agent the guard
returns `ask`, and it denies them for every other role. For the main agent in
Codex, which rejects `ask` (its payload carries `turn_id`), and under
`bypassPermissions`, it returns nothing and the harness's permissions decide.
It also warns the main Claude agent, without blocking, when a top-level `cd` targets a
folder other than `$CLAUDE_PROJECT_DIR`, because that `cd` persists in its shell; `cd` inside
`( )` or `$( )` runs in a subshell and does not warn.
Restricted roles may rename the current Rex session, which worker panes share with the
orchestrator, with `rex session rename <label>`; other Rex control commands stay with the
orchestrator.

## Persistence and external interfaces

Plans and managed-note links belong to the main checkout; task reports belong to
their run-specific paths. Task status uses the matching worker's report status; there
is no shared checkout report copy. Worker scans skip mismatched record identities and
status warns with their paths; unreadable or invalid records remain errors.

Status assigns a task worktree to one feature by plan task ID, then by a worker
record for that checkout, then by a unique feature using the base branch. Tasks
with a worktree report its current branch. Status warns about unclaimed
task worktrees and entries in the stash shared by all worktrees. When all tasks
in a nonempty feature are merged or closed, it suggests moving the feature to
`.scratch/.archive/<feature>`. Warnings appear in JSON and on stderr in text mode.

State writes are atomic. No UI process is required for worker
liveness. JSON command fields keep their established schemaVersion 1 meaning,
with additive worker metadata for new clients.

Inkdrop requests use a five-second timeout (shorter for doctor), refuse redirects
and non-loopback hosts, and never expose credentials through argv or logs.
Revision conflicts retry once from a fresh GET, preserving edits outside the managed
block.

## Rex configuration

Rex keybindings can invoke the Orc CLI to inspect worktrees and workers. Orc uses
recorded session and block IDs to find worker terminals. See [Rex integration](rex-integration.md).

## Shared Inkdrop MCP

`providers.plan` is the shared launch interface for the orchestrator and Rex
workers. It returns native argv, cwd and explicit environment changes. Provider
transport configuration stays separate from process execution and task state.
The `inherit` default keeps existing MCP behavior; explicit `shared` mode checks
the endpoint/configuration and fails rather than starting another STDIO backend.

The user LaunchAgent owns mcp-proxy, and mcp-proxy owns one Inkdrop backend.
Worker/panel shutdown never controls that service. Installation, migration and
service start are explicit user operations. Config/credential reads, protocol
health checks and launchd mutations have separate interfaces and tests.

Inkdrop REST mirroring remains independent of MCP transport and can read the
same private credential source without exporting secrets to providers. HTTP
session separation does not provide per-user authorization, note-write
serialization or a workspace filesystem sandbox for attachment tools.
See [setup, migration and security limits](shared-inkdrop.md).
