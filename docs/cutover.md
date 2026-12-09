# Local cutover

The new project is `orc.nvim`; its sole CLI is `orc`. The old source repository
is kept unchanged as historical source, without a runtime compatibility bridge.

1. Pass the offline suite, all three coverage gates, generated-agent freshness and
   formatting checks.
2. Confirm the CLI resolves its modules through a symlink and works from another
   directory without loading personal Neovim configuration.
3. Smoke-test Rex using a dedicated temporary session and harmless commands. Verify
   create, process exit, event/snapshot reads and ownership-safe cleanup. Live
   harness dialogs and model runs remain explicit checks.
4. Put the new absolute `bin` directory ahead of the npm-installed `orc` in PATH.
   Update fish wrappers/completions and load the local Neovim plugin checkout.
5. Replace the old enabled harness plugin with the new local plugin registration.
   Restart agent sessions and approve new/changed hooks through normal harness
   trust controls. Do not bypass hook trust.

The dotfiles removal includes semantic-search skills/routing and the Neovim
CocoIndex plugin, keymaps and statusline. Binary installations, private indexes,
cache files and external source checkouts are left alone. Ignore patterns that
protect private indexes remain in place.

Local installation must work before any remote repository exists. Publishing,
pushes and marketplace installation from GitHub are separate actions; do not
point an active configuration at a remote that has not been created.

Approved lessons and user documents are not rewritten during cutover. Old live
workers are not adopted automatically; finish or close those sessions explicitly.

Exec workers with a recorded Rex child keep their existing process identity
across the launcher change. For a new Exec worker, `orc` confirms the Rex child
PID against readiness published by the runner for that run and block. If Rex
omits the create reply before readiness is available, retry the same `orc pane start`
within about 60 seconds of the runner starting. For an unconfirmed launch from
before the handshake, or after the runner stops waiting, use
`orc pane close <task> --path <worktree> --force` to mark the Orc record closed
and release the checkout. Close any remaining Rex pane manually. A live runner
continues after a force close, and Orc ignores its later metadata for that
closed record.
