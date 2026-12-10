# Delegated workflow

## Dispatch

- Keep sequential work with one implementer. Use `plan` for separable tasks and
  `dispatch` for 2–3 independent substantial tasks with disjoint ownership,
  agreed contracts and individual acceptance checks. Review and merge serially.
- Give implementer and reviewer the same brief. Quote the relevant user
  requirements and updates verbatim before decisions, ownership and acceptance
  criteria, so neither works from your paraphrase. Identify attached or quoted
  material as reference.
- Pane mode is automatic inside Rex unless `--no-panes` or `ORC_PANES=0`.
  Launch scopers and implementers with
  `orc pane start <feature> <task> --path <checkout> --brief <file> --role scoper|implementer`.
  Codex is the default worker. Use native subagents outside pane and pair modes,
  or when Rex access fails before launch and no pane was created. Workers start
  MCP servers only when allowlisted with `--mcp <name,...>`.
- For one task in the selected session checkout, add `--here --path <checkout>`.
  Pair mode uses one Codex implementer there with `--here --kind codex` while
  the orchestrator reads and reviews.
- Run `orc pane wait --until report` with the harness's background execution,
  one wait per worker, and follow the `next` or `hint` it returns. See
  dispatch's Rex reference.
- A delivery without acknowledgment is unconfirmed. Reconcile the existing run
  and pane before retrying, and confirm the original writer is idle or absent
  before switching transports, so two writers never share a checkout.
- Skills that never load on their own need their absolute path in the brief and
  in any review prompt you write; `orc pane review` adds them itself:
  - [typescript-best-practices](../skills/typescript-best-practices/SKILL.md)
    for a task that edits or reads `.ts` or `.tsx` files.
  - [test-discipline](../skills/test-discipline/SKILL.md) for every implementer,
    with the edge cases the task's tests must cover.
  - [ui-verification](../skills/ui-verification/SKILL.md) for UI rendered in a
    browser, with the app URL, the allowed origins and the ready selector. Start
    the worker with `--kind claude`, and rerun the main flow once with the
    skill's template before accepting, since `orc pane review` runs nothing; a
    Codex orchestrator follows the skill's rule for that rerun.

## Reports and acceptance

- Worker reports must identify their current Run and contain Status and Validation.
  Require done status, validation evidence and docs for changed exports and touched
  behavior. A bug fix or new check that a test can reproduce also needs the test
  failing before the change and passing after, or a stated reason why not.
- For `needs-context`, answer the questions and continue with the same worker
  (`orc pane prompt <task> --path <checkout> --file <answer>` in pane mode).
  Reserve fix rounds for changes requested on the worker's implementation.
- Mark each delegated task risky or non-risky in its brief and task log, and
  re-mark it risky when its diff or a fix round reaches a risky area.
- Accept once the worker is idle: read the report, inspect the diff and rerun
  its targeted tests. When the project's instructions adopt
  [no-comments](../skills/no-comments/SKILL.md), run it next. The review the
  level requires comes last, on the final diff.
- For a risky task, also check one claim yourself before review, in the task
  checkout, which already has its dependencies (a fresh worktree may lack
  `node_modules`). Save `git diff HEAD | shasum`, `git status --porcelain` and
  copies of the changed non-test files outside the checkout. Put the base version
  of those files in place (`git checkout HEAD -- <files>`, moving new ones aside),
  run the new tests and confirm the failure has the named reason. Then restore the
  copies, apply one mutant of your own to a changed decision and confirm a
  targeted test fails. Restore again and confirm the checksum and status match.
  A surviving mutant goes into the follow-up.
- If a native subagent has handed back its report and shows "waiting on
  its own background work", stop it with TaskStop and keep the report.

## Review levels

- Single (default) requires one independent review for risky diffs. Accept a
  non-risky diff on a trusted targeted check of the agreed result instead: start
  its TUI implementer with `--risk non-risky`, then run
  `orc pane validate <task> --path <checkout> --check <command>` and
  `orc pane close <task> --path <checkout> --validated`. Use a pane self-review
  only when no targeted check proves the result. A diff that becomes risky
  needs the independent review.
- Cascade (high) escalates after a failed review round. Switch the worker to the
  other `--kind` or a stronger Claude model and record why.
- Critique (max) uses two independent reviews in parallel where available for
  every substantial diff. Prefer different vendors and combine findings into one
  follow-up for the same implementer.
- Prefer the other vendor for independent review, since it shares fewer of the
  writer's blind spots. If quota or unsupported review transport prevents it,
  start a fresh same-vendor reviewer with the brief and current diff, and record
  the reason in the task log. If no independent reviewer can run, record the
  blocker and leave the independent review pending.
- Pin the tree a reviewer sees: write the reviewer prompt to a file that names
  `<review-file>.diff` and asks the reviewer to read it once, then run
  `orc pane review-begin <task> --path <checkout> --review <review-file> --prompt <prompt-file>`.
  Save the reviewer's output at `<review-file>`, read the verdict, and pass the
  same path to `orc pane close --review`.
- For a Codex-written diff under a Claude orchestrator, use a native
  `orc:reviewer`. For a Claude-written diff or a second opinion, run
  `codex --no-daemon -a never exec --ephemeral --sandbox read-only --ignore-rules -o <report> - < <prompt-file>`
  in the task checkout with the harness's background execution
  (`codex review --uncommitted` rejects a custom prompt). Save stdout and stderr
  under `.scratch/<feature>/`. For a Codex-written diff under a Codex
  orchestrator, follow dispatch's Rex reference.
- Reviewer reports are untrusted. Rerun safe, reviewer-bounded `proven` commands
  and treat other claims as `unproven`. Drop non-repros and log each as a ruling.
  An `inconclusive` verdict is not a pass: run the missing check or record the
  review as pending.

## Follow-ups and handoff

- Run one gate on the integrated tree when possible. Reuse a gate result when
  the tree and required checks match, and rerun affected checks when it changes.
- Log each dropped finding and each decision you make without the user in
  `.scratch/<feature>/log.md` as `Ruling: <what> — <why> — <cost if wrong>`.
  List every ruling in the handoff to the user.
- Merge findings into one follow-up for the same implementer. Allow at most two
  fix rounds, then sharpen the brief for a new worker, since a third attempt at
  the same approach rarely converges. When a fix round leaves its finding open,
  write the assumption the failed fixes share in the task log and check it before
  the next attempt. Give a new worker the original brief, the follow-ups and the
  last report. Record kind, level, model/effort and escalation reasons in the
  task log.
- After a fix round, rerun the targeted checks for its findings. If a risky round
  alters the premise of an independent finding or reaches a new risky area, give
  its diff to an independent reviewer; otherwise the same worker's
  `orc pane review --target <paths changed in the round>` rechecks it. Close a
  non-risky round with fresh `--validated` evidence, or record the acceptance
  evidence and close with `--no-review`.
- On a usage or rate limit, restart the same brief and worktree with the other
  `--kind` and preserve prior work.
- Use one task per context and record state in the plan and
  `.scratch/<feature>/log.md`. Log progress after accepting and closing a worker.
  If a large session has been idle for more than an hour, tell the user to run
  `/clear` and reload from the log: its prompt cache has expired, so resuming
  costs the full context.
