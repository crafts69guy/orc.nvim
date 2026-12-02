---
name: plan
description: "orc workflow: record implementation decisions and task ownership before substantial separable work."
---

# Plan

Write `.scratch/<feature>/plan.md` in the main checkout's scratch directory.
Resolve interfaces and significant tradeoffs before handing work to implementers.
Read the main checkout's `.orc/backlog.md` and offer items touching planned files as tasks.

## Prerequisites

Verify claims such as "released", "merged" and "exported" before briefing, using
commands such as `npm view <package> version`, `git merge-base --is-ancestor <ref> HEAD`
and `rg <symbol> <source>`. Pass key checks as `orc pane start --precheck '<cmd>'`.
A precheck tests the worker's starting state: do not check for a version or export
that the worker must first add or bump.

## Plan format

Use this shape:

````markdown
# Feature

Base branch: feat/example

## Decisions

- Fixed interfaces, constraints and compatibility decisions.
- Edge cases each task's tests must cover.

## Tasks

```yaml
- id: T1
  goal: Observable behavior
  files: [lua/example.lua, test/example_spec.lua]
  depends_on: []
  size: substantial
  validate: "nvim --clean -l test/run.lua  # expect: exit 0, 0 failures"
```
````

The parser accepts flat task fields and inline dependency lists. Keep that format.
Each task's `validate` names done-evidence: the command and expected observable
output that prove its goal. When the goal is clear and you cannot name that
evidence, scope the task first. Use primary sources such as code, tests or raw
observations to identify a check and put its expected result in `validate`.
If a small experiment can settle a technical tradeoff within scope, run it in
planning and record what it showed and what you chose in `Decisions`. Take
unresolved product, preference or scope decisions to the user.
Prefer evidence that fails without the change, such as a named test that fails
on the base branch: `exit 0` alone also passes when the test never ran.
Parallel tasks need disjoint ownership, agreed interfaces and individual
acceptance checks. Shared state counts as ownership too. Tasks that touch the
same generated file, record or lock go on one dependency path. Keep sequential
work with one implementer. A substantial task is its own module or feature
needing multiple edit/test cycles. Batch small tasks. Show task ordering and
name a combined check that exercises changed contracts between parallel tasks.

## Scoping

Use a read-only `orc:scoper` (use `--role scoper` in pane mode) when ownership,
contracts or acceptance still need investigation, for a hard-to-reverse
decision, or when unfamiliar code needs more than three new files. Ask it to
identify what the brief still needs with source citations in the same pass.
Resolve those questions in the brief and take unresolved product or preference
decisions to the user.
