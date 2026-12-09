# Rex integration

Rex owns terminals, windows and sessions. Orc tracks tasks and worker records.
Configure personal keybindings in Rex.

Start a headless Codex block with `orc pane start <feature> <task> --path <dir>
--brief <file> --transport exec`. The Lua runner writes OSC 7501 root status with
`app=orc`, so Rex activity indicators and worker snapshots recognize it. Raw JSONL
events live in `<dir>/.orc/runs/<runId>.jsonl`; thread ID, usage and exit status
are saved on the worker record. The default `--transport tui` supports steering
and follow-up prompts; exec currently supports start/wait/close only. See the
[transport comparison](../README.md) for limitations and rate-limit recovery.

`pane start` requires the checkout's git toplevel unless `--allow-subdir` is given;
`--here` can target another repository's checkout. Optional
`--precheck '<cmd>'` runs in `--path` using `sh -c` before pane and record creation.
Failure returns `precheck-failed` and the last 40 output lines. The exit code is
128 plus the signal number when a signal terminates the command.
`pane validate --check '<cmd>'` also runs with `sh -c` in the worker checkout.
Use POSIX shell syntax in both flags and explicitly invoke any other interpreter
that a script requires.
A missing or malformed Rex create reply leaves the launch pending. Orc looks for
one terminal with the saved run label on the recorded Rex server and checks its
process and checkout. Retrying the same `pane start` can recover the existing pane.
While ownership is unresolved, it sends no new create request.
`pane close --force` closes a TUI pane when Rex verifies ownership. If the attempt
fails, Orc closes the record locally and returns `paneClosed: false` and a
`warning` with the reason. Records without a confirmed block ID and exec records
are released locally.

Both Codex and Claude load the shared `UserPromptSubmit` worker-event hook.
Its 70-second timeout covers the 60-second wait for a new pane's confirmed
block ID and allows time to start the hook and save the acknowledgment.
After updating the Codex plugin, re-approve the changed hook in `/hooks`.

For TUI follow-ups, `pane prompt --queue` queues on acknowledged working programs
using Codex Tab or Claude Enter, with the same ownership and hook checks. `queued`
awaits UserPromptSubmit; without the flag, a busy worker returns `not-sent`.
Every follow-up makes its run current at once; a running `pane wait` follows it to
the newest run and adds `previousRuns` (`runId`, `report` or null, `status`). A
snapshot of a replaced run is dropped, not saved. Before the queued prompt is
acknowledged, the first turn's Stop keeps only that turn's final-message report.
Wait failures are `state: "wait-failed"` with `stderr` and a `hint`.
`pane pause` interrupts a working TUI worker with Esc, or records a manual Esc, so a
later `pane prompt` can resume it; Esc emits no Stop hook.
`pane review` is a follow-up framed as a read-only review run under the reviewer role.
Before the paste it records a checkout fingerprint from HEAD, porcelain status,
the combined and staged binary diffs against HEAD, and untracked file hashes.
It skips ignored untracked paths. `pane wait` compares the fingerprint again and returns
`readOnly`, with a `violation` when they differ. It detects edits but
cannot prevent them: the worker keeps its sandbox and tools. `--queue` is refused,
because a baseline taken mid-turn would be meaningless.
A done review run is kept on the record as `reviewed` (`runId`, `baseline`, `tree`,
`stagedFingerprint`) across later runs. For a live TUI implementer, `pane close`
and `pane prune` accept a matching review fingerprint. When HEAD and the staged
diff match the review, they also accept a tree diff limited to deletions of whole
comments and blank lines in `.ts`, `.mts`, `.cts`, and `.lua` files. The tree
snapshot starts from a temporary copy of the real Git index, so it includes
working-copy edits to tracked files that match an ignore rule. The checkout
fingerprint must stay the same across the comparison. Every touched file must
also have the same code before and after, compared as stripped Lua bytecode or
TypeScript code tokens. Directive removals and file changes such as additions,
deletions or mode changes require a new review. Records missing a tree or staged
fingerprint require a matching checkout fingerprint. `pane close` reports
`reviewDelta: "comments-only"` when the deletion check authorizes closure. Scopers,
exec workers and exited processes are exempt from the review requirement. Use
`close --no-review` for an abandoned, stalled or failed task, an unavailable review
skill, or a non-risky fix round the orchestrator verified. Record the reason in the
task log.

For an independent review, first run
`orc pane review-begin <task> --path <dir> --review <new-file> [--prompt <file>]`.
Choose a new report path, such as a file under the orchestrator's `.scratch/`.
Orc requires checkout changes or task commits, pins the review, and writes
`<new-file>.diff`. The JSON result gives its absolute path as `package`. Ask the
reviewer to read that package. Pass the prompt with `--prompt` to check for
wording that pre-judges findings. Use the same procedure for an independent
fallback. Save the verdict at the report path and accept it before running
`orc pane close <task> --path <dir> --review <file>`. After verifying Rex ownership,
close checks the pin, a fresh nonempty report at that path and the reviewed checkout
under the same fingerprint and comment-deletion rules. A follow-up run or a change
outside those rules requires a new pin and review.
Use `pane wait --until report` to continue until a matching report with Status and
Validation, native user-action block, exit/error or timeout. Plain wait distinguishes
`turn-ended-no-report` from `blocked`; a report wait returns it with a hint only after
five idle minutes without the run's report.
For Exec workers, plain wait uses the saved runner result or Rex's observed
process exit to confirm completion. Wait reads saved completion on its next poll
even when the Rex event stream is quiet. `--until report` can return valid report
evidence while the runner is still finishing. After reconnecting to Rex, wait
refreshes worker state before checking acknowledgment or sleeping again.
If a report wait times out before acknowledgment, its hint explains how to trust the hooks.
When the `next` hint gives a complete primary review or close command, wait JSON
also provides `nextArgv` as an array of strings starting with `orc`. Automation
can pass that array directly to a subprocess after the preconditions in `next`
are met. Hints that still need input, such as an answer file, omit `nextArgv`.

## Setup

Orc looks for the CLI in `$REX_BIN_DIR` first, then on `PATH`, then in the
macOS app's bundled Rex Server. In a Rex terminal running fish, select the CLI
for the examples below and verify the connection.

```fish
set -l rex_cli "$REX_BIN_DIR/rex"
"$rex_cli" whoami --json
```

A path such as `Rex.app/Contents/MacOS/rex` can launch the GUI on a case-insensitive
volume, including when a `PATH` entry is a symlink.

Run `ORC_PANES=1 orc doctor` to check CLI discovery and the server connection
separately. If the socket reports `operation not permitted`, run the specific
CLI command in a terminal with Rex socket access or use the harness's
per-command approval flow.

## Terminal workflow

Run `orc status` from a project checkout for planned tasks and their states.
Use `orc status --json` for worker records, including pair workers without a
plan. The `workers` array includes each worker's checkout `path`, `brief` and
run-specific `report`. Use `previousReport` while a follow-up is awaiting
acknowledgment when that field is present. Open those paths in your editor,
or use `git -C "$checkout" --no-pager diff HEAD` to inspect tracked changes.

Use `orc pane wait <task> --path <dir> --until report` to wait for the current
report and `orc pane prompt <task> --path <dir> --file <file>` to send a
follow-up to a TUI worker.

### Focus a worker pane

Find the worker's `sessionId` and confirmed `blockId` in the status JSON.
Use `"$rex_cli" whoami --json` to check that `host_id` and `instance_id` match the
worker's `hostId` and `instanceId`, then focus the block in its session.

```fish
"$rex_cli" block focus -s "$session_id" "$block_id"
```

To display the session in a specific Rex app, use `"$rex_cli" -C "$client_id" actions`
to verify it supports `session.select`, then run
`"$rex_cli" -C "$client_id" do session.select session_id="$session_id"`. The target
app must allow Remote Control for client actions.

### Open a project session

Choose the repository directory (`ghq list -p` lists local GHQ repositories if
you use GHQ), then create a Rex session in it.

```fish
"$rex_cli" session new project --cwd "$project_dir"
```

The command prints the new session ID. Select that session in Rex to display
its shell. If creation times out, inspect `"$rex_cli" ls` before retrying to avoid
duplicate sessions.

## Rex configuration

Orc never writes, installs, stows or reloads the user's Rex config. Validate a
draft with `"$rex_cli" config check "$config_path"`. To exercise the draft, run
`"$rex_cli" do "$config_path" --action "$action_name"` in a test session or client.
This executes the action without replacing the running config. Clean up only the
IDs it creates. Keep a backup for rollback, then activate the validated config
with `"$rex_cli" config reload`.

See the official [config execution model](https://www.superlogical.com/rex/docs/customize/config)
and [action context and errors](https://www.superlogical.com/rex/docs/customize/actions).
