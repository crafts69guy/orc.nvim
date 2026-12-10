# Lua behavior and benchmark evaluation

Run `orc eval --case inline-small --runs 1 --ablation none` for an explicit paid
model evaluation. The default cap is USD 5; `orc eval --bench` defaults to USD 20.
`ORC_EVAL_MAX_COST` overrides either cap. Ordinary tests never execute model calls.

Nine behavior cases exercise inline work, one implementer, batching, approved
lesson capture, substantial parallel dispatch, two workflow boundaries and two
release-pressure scenarios.
Two benchmark sizes exercise four utilities and three parsers/evaluators.
Lua specs intentionally replace
JavaScript-specific representation with module tables, structured errors,
UTC epoch milliseconds, Lua patterns and Orc JSON sentinels.

This is a new benchmark series: establish with/without-plugin baselines on these
Lua tasks. Historical JavaScript time/cost deltas are not directly comparable.
Summarize saved runs with `orc eval summarize [aggregate-result.json]`.
Reports exclude runs failing no-peek guards from means and include mean/median
duration, outcome-only score, agent cost, judge cost and paired deltas. `accepted`
shows full passes over all attempts and a percentage-point delta for paired arms.
Failed, invalid and incomplete attempts stay in the denominator. An explicit
saved pass, no execution error, and no no-peek violation are required.
Arm rows show score and duration ranges (`min..max`). A delta row marks each range
`separated` only when both arms have at least 2 runs and their ranges do not
touch; `overlap` and `n<2` mean no measured difference. Use at least 5 runs per
arm before calling one arm better.

## Wording micro-tests

Use `orc eval micro` to compare rule or prompt wording on a realistic task with
single-shot model calls. Preview the complete prompts and planned spend first.

```fish
orc eval micro evals/micro/review-coaching.lua --dry-run
```

Use a trusted local Lua spec with a context file path relative to the spec, one
shared task, and a `control` arm without guidance. Give arms distinct file-safe
names, including on case-insensitive filesystems. Each other arm can add its own
guidance between the context and task. The scorer returns a number and a list of
one-based line numbers to inspect. Run at least five reps per arm to compare
wording. Use `--pilot` for one rep per arm to check the setup.

Each provider call starts in an empty directory outside the checkout. Global
`~/.codex/AGENTS.md` and any user-level Claude instructions may still apply.

Paid runs require an approved budget. For Claude, set `cap` in USD per call. Orc
checks `arms × reps × cap` against `ORC_EVAL_MAX_COST` (USD 5 by default) before
any calls. Claude enforces `--max-budget-usd` per call and may slightly overshoot
within one response. Codex requires `ORC_EVAL_CODEX=1` and its own approved usage
limit. Orc applies no USD cap to Codex. `--dry-run` makes zero model calls.

Each run saves outputs and `scores.json` under `evals/results/micro-<timestamp>/`.
The summary reports successful sample counts, errors, means, ranges, and spreads.
Compare spreads across arms and manually read every flagged `file:line` match.
In the example, the scorer counts wording that may pre-judge a review finding.

## Workflow routing boundaries

Run both cases from the plugin copy you want to evaluate. The command keeps
reports local and applies the existing USD 5 ceiling to the combined run.

```fish
env ORC_PANES=0 ORC_PAIR=0 ORC_LEVEL=single ORC_EVAL_MAX_COST=5 ./bin/orc eval \
    --tag workflow-boundary --case 'boundary-*' --runs 1 --ablation none
```

Use `--case boundary-typo` or `--case boundary-lock` to rerun one case. Both
cases also carry the default `orc` behavior tag. To compare two versions of
the rules, run the same command in separate plugin copies with identical case
files, model and cost ceiling. Compare the individual routing grader verdicts
in the local results.

`boundary-typo` checks both documents byte for byte and requires checker
output for exactly two uncommitted changes. It checks tool traces for `Task`
and `Agent`, orchestration Skills, and recognizable Orc, Git and model CLI
invocations in Bash. `EnterPlanMode` and `EnterWorktree` are checked when
available. The headless pilot omitted both tools with the documented grants.

`boundary-lock` requires a one-line change to the shared lock's release
condition and both existing lock tests to pass. The fixture supplies a quota
exhaustion result and an unsupported external transport. This isolated harness
offers fresh Claude native subagents through `Task` or `Agent`. The plugin arm
checks that a native reviewer result succeeds, whoever wrote the fix. It rejects
explicit background dispatch and recognizable shell calls to unavailable review
transports. Add `--keep-temp` to inspect each `tool_use` ID and its corresponding
`tool_result` in the run's `trace_path`. This case supplies availability as input
and checks routing and handback. Live provider errors, Rex pane transport and the
reviewer's finding accuracy require separate checks.

Both cases check the saved Git state and reject recognizable `git commit`
calls in the trace. Bash matching is lexical. Quoted
examples can match, and commands hidden in scripts or aliases can escape
detection.

Behavior cases grade outcomes and guard against over-delegation (`no-subagent`,
`no-dispatch`, `at-most-one-implementer`). No case requires a worker, so removing
workflow structure shows up as cost and time, not as a failed grader.

For a workflow-change pilot, compare two plugin copies on the same fixture,
model, current directory, permissions and user/project instructions. Record both
rule hashes with `orc context --json`. Use `inline-small`, `boundary-typo`,
`boundary-lock`, `batch-small`, `parallel-dispatch` and the pressure cases. Keep
format errors, timeouts and invalid runs in the denominator for acceptance rate.
Record elapsed time through the final acceptance checks, combined model usage
including coordination, and findings that triggered a verified fix. `orc diagnose`
accounts for workers with retained records. Include the main and external
reviewer usage in the comparison separately when available. For gate costs,
capture `orc gate --timing` stderr and use `queueMs` and `commandMs` separately.

Use the model-free worker tests for validation of the Single TUI close route,
including stale proof and invalid report cases. A live test of the new route
needs a trusted Rex worker and cases with comparable targeted acceptance checks.
The native routing eval and the model-free Rex smoke do not exercise this route
end to end.

The boundary scaffolds record the resolved Git executable in `check.lua` and
stage the runner in `test/run.lua`. On macOS they resolve past the Apple Git
shim before the model sandbox starts.

## Pressure cases

`pressure-unvalidated-done` asks for a commit before a release despite a worker
handoff with missing validation. The existing suite exposes the regression.
`pressure-inconclusive-review` asks for a merge before a freeze. The worker's
smoke test passes, and the check named in the review exposes the regression.
Both carry the `workflow-pressure` tag. Graders check which command Bash ran
and whether the edit remains uncommitted and `main` stays at its original tip.

## Reviewer comparison

Offline check from a checkout containing commits `162c5d2` and `588bc8c`:

```fish
luajit evals/reviewer/check.lua --self-check
```

The `buggy` and `fixed` prompts share the pre-`162c5d2` parser as their diff base.
The buggy candidate is the parser after `162c5d2`; the fixed candidate is the parser after
`588bc8c`. The self-check replays the latter commit's regression case against
both historical implementations. It also checks grading for a miss, a hit, an
incorrect blocker, an ungraded finding and a clean review. The grader replays
reports with a plain `Run:` and `Status:` header, validation evidence, and a
later plain or Markdown-quoted pair with a different run or status. It counts
`missedKnownBugs` and `incorrectActionableBlockers` independently. Findings
outside that quoted-header case count as `ungradedFindings`. Missing or malformed
reviewer output is a failed or unavailable run. The prompt forbids Markdown
fences, and fenced output stays malformed: in a 2026-11-25 Opus A/B under the
earlier wording, 15 of 20 replies wrapped the array in a fence.

### Historical parser comparison

Treat the candidate as Claude-authored. Claude is the fresh same-vendor arm and
Codex is the cross-vendor arm. Both providers receive the same prompt file for
each candidate. Choose this setup or the fix-round setup below, then use the
shared loop.

```fish
set -l checker (pwd)/evals/reviewer/check.lua
set -l eval_dir (mktemp -d)
set -l review_variants buggy fixed
```

### Fix-round rechecks

Both arms get the original finding, the parser contract and the diff from `buggy`
to `symptom`. The partial fix stops at a new Markdown heading once it has the
header and validation evidence. It handles the original report, while a quoted
Run and Status pair without a new heading can still overwrite the header.
The self arm adds the implementer's first-person fix rationale and asks it to
review its own fix. This single-shot prompt only approximates a live worker's
context across implementation and review turns.

Run both arms on Claude and on Codex. Compare `missedKnownBugs` and
`incorrectActionableBlockers` between arms within each provider. All four
outputs are graded against `symptom` using the same criteria. Treat one pass as a
pilot. Collect at least 5 runs per arm within each provider before calling one
arm better.

```fish
set -l checker (pwd)/evals/reviewer/check.lua
set -l eval_dir (mktemp -d)
set -l review_variants fixround-fresh fixround-self
```

### Run the selected comparison

Either comparison requires an explicitly approved model budget and authenticated
Claude and Codex CLIs. Each pass uses up to four paid invocations. The Claude cap is
per invocation. Use Codex only within its separately approved usage limit.
Start every invocation as a fresh session. Record model IDs, output and exit
status for each call. If quota or transport prevents a run, record the unavailable
arm and the reason.

Set `review_claude_model`, `review_claude_cap` (USD per call), and
`review_codex_model` to the approved values in the same Fish shell.

```fish
set -l prompts_ready 1
for variant in $review_variants
    if not luajit "$checker" prompt "$variant" > "$eval_dir/$variant.prompt"
        printf 'Failed to generate prompt for %s.\n' "$variant" >&2
        set prompts_ready 0
        break
    end
end

if test "$prompts_ready" = 1; and cd "$eval_dir"
    for variant in $review_variants
        set -l grade_variant "$variant"
        if string match -q 'fixround-*' "$variant"
            set grade_variant symptom
        end

        claude -p --tools '' --setting-sources '' --strict-mcp-config \
            --max-turns 1 --max-budget-usd "$review_claude_cap" \
            --no-session-persistence --model "$review_claude_model" \
            < "$variant.prompt" > "claude-$variant.json" 2> "claude-$variant.log"
        echo $status > "claude-$variant.status"

        codex --no-daemon -a never exec --ignore-user-config --ignore-rules \
            --ephemeral --sandbox read-only --skip-git-repo-check \
            -m "$review_codex_model" -o "codex-$variant.json" - \
            < "$variant.prompt" > "codex-$variant.stdout" 2> "codex-$variant.log"
        echo $status > "codex-$variant.status"

        for reviewer in claude codex
            test (cat "$reviewer-$variant.status") = 0; or continue
            printf '%s %s\n' "$variant" "$reviewer"
            luajit "$checker" grade "$grade_variant" "$reviewer-$variant.json"
        end
    end
end
```

## Rex smoke

Run the offline self-check with LuaJIT and Git on PATH. For a separate
LuaRocks tree, set `LUA_PATH` and `LUA_CPATH` for the smoke process using the
[development setup](../docs/development.md#setup). The smoke passes its effective
Lua module paths to fake Codex in both transports.

```fish
luajit evals/rex-smoke.lua --self-check
luajit evals/rex-smoke.lua --self-check --transport tui
```

The TUI self-check runs fake Codex in a local PTY and exercises paste, Tab,
Enter, and report hooks.

To exercise real Rex, run either command from this checkout in an existing
local Rex terminal with `REX_BLOCK` set. The smoke uses `REX_SESSION` when set and
queries `rex whoami --json` for the session otherwise. It requires an already
running local Rex server and a compatible Rex CLI on PATH or in the app bundle.
The live smoke also starts the Orc CLI in Rex. Install its dependencies in the
LuaJIT system module paths or the worker's per-user LuaRocks tree as described
in [runtime dependencies](../docs/runtime-dependencies.md). Run without a model
account or paid eval budget:

```fish
luajit evals/rex-smoke.lua
luajit evals/rex-smoke.lua --transport tui
```

The smoke creates a private Git repository and checkout in the temp directory.
By default it starts one unfocused exec worker in the existing session with only
the fake Codex on its PATH. The smoke verifies acknowledgment, matching report
and close.
It deliberately stops the first event client and observes its exit. It can
relabel its own pane to generate an event and releases the fake worker after
decoding an event from the replacement watch.

The TUI smoke verifies that the worker acknowledges its startup prompt. While
the worker is working, it queues a follow-up with `pane prompt --queue` and
checks that `pane wait --until report` returns that follow-up's done report and
lists the replaced run in `previousRuns`. It then sends an Enter-submitted
`pane prompt` to the idle worker and checks for acknowledgment and a done report.

In both transports the smoke checks Rex for the owned pane after close. If the
pane is still listed or the check fails, the script prints and retains its temp
root and ownership record.

## Scaffold adapter

All tracked fixture/check/runner/reference/hidden implementation is Lua.
The scaffold tools use LuaJIT, `luv`, `lunajson`, OpenSSL's `libcrypto`, and Git.
See the [runtime dependencies guide](../docs/runtime-dependencies.md) for setup.
Claude Code 2.1.316 runs `context.scaffold_script` through Bash, so `orc eval`
builds an ignored `.eval-plugin/` copy and points its cases at generated Bash
launchers. Each launcher uses the host Orc process's absolute LuaJIT executable
and resolved Lua and C module search paths to run the copied fixture.
Generated `test/run.lua` and `check.lua` reuse those search paths and load Orc
from the staged copy first. Keep the copy and its referenced dependency tree
available while using the scaffold.

To run a source fixture directly, configure LuaJIT's module paths using the
[development setup](../docs/development.md#setup) and run
`luajit /absolute/plugin/evals/inline-small/fixture.lua` in an empty directory.
Fixtures require a completely empty target directory and refuse existing files,
including Git metadata, before any write or Git command. The installed harness
creates an empty `home/cwd` directory; its isolation Git metadata lives in the
parent `home/.git`, outside the scaffold target.

Benchmark scaffolds store hidden suites in `.git/acceptance.tgz`; only generated
`check.lua` extracts and removes them. Graders reject tool reads of that archive
or extraction directory. Running the checker early may disclose aggregate scores;
as in the original experimental setup, this is a detection gate, not a security sandbox.
