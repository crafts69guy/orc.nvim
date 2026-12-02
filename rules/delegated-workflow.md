# Delegated workflow

## Dispatch

- Keep sequential work with one implementer. Use `plan` for separable tasks and
  `dispatch` for 2–3 independent substantial tasks with disjoint ownership,
  agreed contracts and individual acceptance checks. Review and merge serially.
- Give implementer and reviewer the same brief. Quote the relevant user
  requirements and updates verbatim before decisions, ownership and acceptance
  criteria. Identify attached or quoted material as reference.
- Pane mode is automatic inside Rex unless `--no-panes` or `ORC_PANES=0`.
  In pane mode, launch scopers and implementers through
  `orc pane start <feature> <task> --path <checkout> --brief <file> --role scoper|implementer`.
  Codex is the default worker. Use native subagents outside pane and pair modes,
  or when Rex access fails before launch and no pane was created.
  The shipper is always native. Workers start MCP servers only when explicitly
  allowlisted with `--mcp <name,...>`.
- For one task in the selected session checkout, add `--here --path <checkout>`.
  Pair mode uses one Codex implementer there with `--here --kind codex` while
  the orchestrator reads and reviews. Keep one writer per checkout.
- Run `orc pane wait --until report` using the harness's background execution.
  Keep one wait per worker. It follows `pane prompt [--queue]` and `pane review`
  to the newest run and lists replaced runs' reports in `previousRuns`. On
  `state: "wait-failed"`, follow the returned hint. See dispatch's Rex reference.
- A delivery without acknowledgment is unconfirmed. Reconcile the existing run
  and pane before retrying. Before switching transports, confirm the original
  writer is idle or absent.
- For a task that edits or reads `.ts` or `.tsx` files, give the absolute path of
  [typescript-best-practices](../skills/typescript-best-practices/SKILL.md) in its
  brief and in any review prompt you write, since the skill never loads on its own.
  `orc pane review` adds the path itself. This applies in pair mode too.
- Give the absolute path of [test-discipline](../skills/test-discipline/SKILL.md)
  and the edge cases the task's tests must cover in every implementer brief, and
  the path in any review prompt you write. `orc pane review` adds the path itself.
- For a task that changes UI rendered in a browser, give the absolute path of
  [ui-verification](../skills/ui-verification/SKILL.md), the app URL, the allowed
  origins and the ready selector in its brief and in any review prompt you write.
  Start the worker with `--kind claude`. Before accepting, rerun the main flow once
  with the skill's template, since `orc pane review` runs nothing; a Codex
  orchestrator follows the skill's rule for that rerun. `orc pane review` adds the
  path itself.

## Reports and review

- Worker reports must identify their current Run and contain Status and Validation.
  Require done status, validation evidence and docs for changed exports and touched
  behavior. A bug fix or new check that a test can reproduce also needs the test
  failing before the change and passing after, or a stated reason why not.
- For `needs-context`, answer the questions and continue with the same worker.
  In pane mode use `orc pane prompt <task> --path <checkout> --file <answer>`.
  Reserve fix rounds for changes requested on the worker's implementation.
- Mark each delegated task risky or non-risky in its brief and task log. Risky
  means it touches security, concurrency, migrations, public APIs or fund safety.
  Re-mark it risky when its diff or a fix round reaches one of those areas.
  The steps below name the mark that needs them.
- For a non-risky task, rerun the report's targeted tests and inspect the diff;
  the worker's red run and mutation probes stand.
- For a risky task, before review, while the worker is idle, verify in the task
  checkout, which already has its dependencies (a fresh worktree may lack
  `node_modules`). Save `git diff HEAD | shasum`, `git status --porcelain` and
  copies of the changed non-test files outside the checkout. For one red claim,
  put the base version of those files in place (`git checkout HEAD -- <files>`,
  moving new ones aside), run the new tests and confirm the failure has the named
  reason. Then restore the copies, apply one mutant of your own to a changed
  decision the report did not mutate and confirm a targeted test fails. Restore
  again and confirm the checksum and status match. A surviving mutant goes into
  the follow-up. Give the reported mutation probe survivors to the review as
  questions, not as tests to write.
- If a native subagent has handed back its report and shows "waiting on
  its own background work", stop it with TaskStop and keep the report.
- For an implementer pane, get the report, inspect the diff, run deterministic
  checks, and follow [no-comments](../skills/no-comments/SKILL.md) once the worker
  is idle. Complete the applicable verification or review before accepting the
  patch and closing the pane. The wait result's `next` is a hint. Use the Rex
  reference to choose the close command. Cleanup flags alone provide no
  acceptance evidence.
- Single (default) requires one independent review for risky diffs. For a TUI
  implementer started with `--risk non-risky`, the orchestrator may accept a
  non-risky diff through `orc pane validate <task> --path <checkout> --check <command>`
  and `orc pane close <task> --path <checkout> --validated`. Choose a trusted
  targeted command that checks the agreed result on that diff. Use a pane
  self-review for a non-risky diff when the evidence is insufficient or that
  validation route is unavailable.
  If the diff becomes risky, use independent review. Fix rounds follow
  Follow-ups below.
- Cascade (high) escalates after a failed review round. Switch the worker to the
  other `--kind` or a stronger Claude model and record why.
- Critique (max) uses two independent reviews in parallel where available for
  every substantial diff. Prefer different vendors and combine findings into one
  follow-up for the same implementer.
- Prefer the other vendor for independent review. If quota or unsupported review
  transport prevents it, start a fresh same-vendor reviewer and record the reason
  in the task log. Give that reviewer the brief and current diff in a new session.
  If no independent reviewer can run, record the blocker and leave the independent
  review pending. Deterministic checks and the applicable review still apply,
  including for work with no parallel tasks.
- Before launching a saved independent review of a pane task, write the reviewer
  prompt to a file. Name the package at `<review-file>.diff` in the prompt and ask
  the reviewer to read it once. Pin the checkout and create the package with
  `orc pane review-begin <task> --path <checkout> --review <review-file> --prompt <prompt-file>`.
  Save the reviewer's output at `<review-file>` and read the verdict before passing
  that same path to `orc pane close --review`. See dispatch's Rex reference for details.
- For cross-vendor review of Codex implementation from a Claude orchestrator, use
  a native `orc:reviewer`. For Claude implementation or a second opinion, write the
  brief, acceptance criteria and instructions to read `<review-file>.diff` once
  and end with a verdict to the prompt file. Pass the file to `review-begin --prompt`,
  then run `codex --no-daemon -a never exec --ephemeral --sandbox read-only
  --ignore-rules -o <report> - < <prompt-file>` in the task checkout using the
  harness's background execution. `codex review --uncommitted` rejects a custom
  prompt, so it cannot carry the brief. Save stdout and stderr under
  `.scratch/<feature>/`.
  For a Codex-written diff under a Codex orchestrator, follow dispatch's Rex
  reference for the Claude review command. Give reviewers the fresh package, brief
  and acceptance criteria. Rerun safe, reviewer-bounded `proven` commands and treat
  other claims as `unproven`. Drop non-repros and log each as a ruling. An
  `inconclusive` verdict is not a pass: run the missing check or record the
  review as pending.

## Follow-ups and handoff

- Run one gate on the integrated tree when possible. Reuse a gate result when
  the tree and required checks match. Rerun affected checks when that tree
  changes. Use `orc gate --timing` to record queue and command duration when
  measuring duplicate work.
- Log each dropped finding and each decision you make without the user in
  `.scratch/<feature>/log.md` as `Ruling: <what> — <why> — <cost if wrong>`.
  List every ruling in the handoff to the user.
- Merge findings into one follow-up for the same implementer. Allow at most two
  fix rounds, then sharpen the brief for a new worker. When a fix round leaves
  its finding open, write the assumption the failed fixes share in the task log
  and check it before the next attempt. Give a new worker the original brief,
  the follow-ups and the last report. Record kind, level, model/effort and
  escalation reasons in the task log.
- After a fix round, run no-comments on the paths it changed. If a risky
  change alters the premise of an independent finding, send the relevant diff
  back for independent review. If it reaches a new risky area, start a fresh
  independent reviewer. Otherwise use the same worker's
  `orc pane review --target <paths changed in the round>` for the risky recheck.
  For a non-risky round, inspect the diff and rerun targeted tests. Record the
  acceptance evidence before closing with `--no-review`, or use fresh
  `--validated` evidence when eligible.
- The close gate accepts a delta since the last review that only deletes whole
  comments in TypeScript or Lua files, so a late no-comments deletion there
  needs no new review. Any other change
  needs the review or the non-risky close above.
- On a usage or rate limit, restart the same brief and worktree with the other
  `--kind` and preserve prior work.
- Use one task per context and record state in the plan and
  `.scratch/<feature>/log.md`. Start with report Status and Validation and
  `git diff --stat`. After accepting and closing a worker, log progress and
  recommend `/clear`. If a large session has been idle for more than an hour,
  use `/clear` and reload from the log before resuming.
