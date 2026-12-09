# herdr on both machines: working plan

Living document. Update the status boxes as work lands so it can be picked up
cold (after context compaction, or in a new session).

## Goal

One herdr config, shared by the personal Mac (`darwinConfigurations.Mac`,
user `delabere`) and the work Mac (standalone home-manager, `switch.work`,
user `jackrickards`). herdr fully replaces tmux and workmux, and behaves like
the old tmux setup: same prefixes, splits, ctrl+hjkl through nvim, a sesh-style
picker on `prefix+o`.

Out of scope for this phase: worktree flows and layouts (Phase 3, below).

## Where things are

| Thing | Location |
|---|---|
| Shared herdr module | `users/modules/herdr.nix` (options `tools.herdr.*`) |
| herd-sesh colours | `users/modules/herdr-themes.json` |
| Personal machine enable | `flake.nix`, `mkMac` block: `tools.herdr = { enable = true; primary = true; }` |
| Work enable | `users/work.nix` |
| nvim side of ctrl+hjkl | `nvim/.config/nvim/lua/plugins/small_plugins.lua` (herdr-nvim-nav), `lua/config/keymaps.lua` (`setup()`) |
| Personal trial notes + rollback | `docs/herdr-trial.md` |
| Old work WIP (patches, task-session.py) | branch `work-herdr-wip`, commit `db96ba5`. Reference only |
| This work | branch `herdr-work` |

Facts established on 2026-12-06:
- The new nixpkgs pin ships herdr 0.9.5, which accepts `prefix = ["ctrl+a", "ctrl+b"]`.
  The old dual-prefix patch isn't needed.
- The workspace-navigation patch is replaced by the herdr-nvim-nav and
  herdr-navigator plugins plus herd-sesh.
- `go_1_27` exists in the new pin (1.27.3).
- Work repos live at depth 3 under `~/src` (`~/src/github.com/monzo/wearedev`).
  herd-sesh and the navigator only looked 2 deep under `~/src`.
- `primary = true` turns tmux off, which breaks workmux. That's accepted:
  herdr replaces both.

## Phase 1: shared module and work enablement (this branch)

- [x] Park the old WIP on `work-herdr-wip`, fast-forward `master` to `origin/master`
- [x] Branch `herdr-work`
- [x] `herdr.nix`: add a `tools.herdr.projectRoots` option (list of `{ dir; depth; }`,
      `dir` relative to `$HOME`). It feeds herd-sesh's project list and the
      navigator's `[[roots]]`. Default `[{ dir = "src"; depth = 2; }]` keeps the
      personal machine unchanged
- [x] `work.nix`:
  - [x] `tools.herdr = { enable = true; primary = true; projectRoots = [{ dir = "src"; depth = 3; }]; }`
  - [x] delete the `w` zsh function and the `workmux` package
  - [x] keep the `go_1_27` bump in `users/modules/go.nix`
- [x] Build: `nix build --no-link --print-out-paths .#apps.aarch64-darwin.switch.work.program`
      (homeConfigurations aren't flake outputs; only `apps.switch.*` is).
      Evaluates OK after fixing `nix.gc.frequency` → `dates` in `work.nix`.
      `nix build` rejects the `/activate` path; build the drv instead:
      `nix eval --raw .#apps.aarch64-darwin.switch.work.program --apply 'p: builtins.head (builtins.attrNames (builtins.getContext p))'`
      then `nix build --no-link '<drv>^out'`. Verified: herdr 0.9.5, no tmux/workmux,
      herd-sesh roots `src 3`, navigator `max_depth = 3`
- [x] iTerm from Nix: `users/modules/iterm.nix` (`tools.iterm.*`) writes a dynamic profile
      "Nix" (`~/Library/Application Support/iTerm2/DynamicProfiles/nix.json`) from
      `iterm_profile.json` + per-machine `overrides`, sets `Initial Text` to herdr when
      `tools.herdr.primary`, and makes it the default via
      `targets.darwin.defaults."com.googlecode.iterm2"."Default Bookmark Guid"`.
      Works with standalone home-manager and under nix-darwin alike. Enabled in
      `work.nix` (font override `RobotoMonoNFM 11`) and `delabere.nix` (darwin only)
- [x] Switch: `nix run .#switch.work` (done 2026-12-06; plugins linked, iTerm default GUID set, tmux/workmux gone)
- [x] nvim: herdr-nvim-nav installed (`nvim --headless "+Lazy! restore" +qa`).
      Side effect: `lazy-lock.json` rewritten to the work machine's (newer) plugin
      commits, plus a herdr-nvim-nav pin master never had. Not committed yet: decide
      whether to commit only the herdr-nvim-nav line or the lot

## Phase 2: verification on the work Mac

- [x] `herd --restart` (nothing important is running in herdr), or just `herdr`
- [x] Both prefixes work: `ctrl+a` and `ctrl+b`
- [x] Splits: `prefix+v` (beside), `prefix+x` (below); `prefix+m` zoom; `prefix+d` detach
- [x] ctrl+hjkl moves between herdr panes, and into and out of nvim splits, in all four directions
- [x] `prefix+o` (herd-sesh) lists open workspaces, zoxide entries and repos under
      `~/src` including `github.com/monzo/*`; Enter opens or focuses one
- [x] `prefix+f` lazygit popup; `prefix+shift+b` jumps back to the previous workspace
- [x] `prefix+w` then j/k walks workspaces
- [x] The first prompt in a new pane has no blank line above it
- [x] Restart iTerm after the switch; new tabs should open the "Nix" profile and land
      in herdr. The old hand-made "Jack" profile stays (it still sends `tmux`);
      delete it later once happy
- [ ] Manual, optional: herdr's settings screen → agent integrations (claude). On the
      personal Mac the claude integration failed with "Operation not permitted"; see if it
      works here
- [x] Delete the stale `~/bin/worktree` (15 May build). The Monzo App Store one at
      `/opt/monzo/...` wins on PATH anyway
- [x] Commit, push branch, open a PR (ask Jack first). Update `docs/herdr-trial.md`:
      herdr now applies to work as well

Rollback on work: set `tools.herdr.primary = false` in `work.nix` and switch. tmux
comes back and `prefix+H` hands over to herdr. Restore the `w`/workmux bits from
`git show master:users/work.nix` if needed.

## Phase 3 (later, own session): worktree flows and layouts

Decisions so far:
- Build on **Monzo's `worktree` CLI** (Monzo Developer Tools), not
  `herdr worktree create` or `herd-wt`. It's maintained centrally and has `tidy`,
  `protect`, `claim`, Claude Code `WorktreeCreate`/`WorktreeRemove` hooks, and
  APFS image worktrees (wearedev: about 3–8s to create, not 37s; under 5s to remove,
  not 81s). Docs: Notion "Worktrees for Claude Code", "Worktrees in seconds".
- `worktree` creates and removes worktrees; herdr only shows them as workspaces
  (`herdr workspace create --cwd` / `herdr worktree open --path`).
- `herd-wt` stays on `prefix+shift+n` until this replaces it. Don't build on it.
- `av-stacked-worktrees` is Jack's personal skill (`~/.claude/skills/`), not a Monzo
  standard. `__worktrees/` is just workmux's naming.

### Design (agreed with Jack 2026-12-06, branch `herdr-worktrees`)

Everything goes through herd-sesh on `prefix+o`, which is already muscle memory.
Work Mac only for now (the personal Mac has no Monzo `worktree`).

- **Ticket → worktree:** paste a ticket ID (`sav-9276`) or Linear URL, press Enter.
  An fzf `transform` on Enter spots the ticket pattern. If an open workspace or an
  existing worktree already matches the ticket, focus/open it. Otherwise:
  `linear-get <id>` → `branch-name` (e.g. `sav-9276-migrate-matured-fixed-term-pots-to-instant-access`)
  → `worktree switch wearedev -c <branch> --tmp-output=<file>` (progress shows in the
  popup) → `herdr workspace create --cwd <path> --label "<ID> <short title>" --focus`.
- **Arbitrary name → worktree:** type a name, press ctrl+n. Slugify it, then the same
  `worktree switch -c` + workspace create. An existing worktree of that name is reopened.
- **Label:** ticket ID + title, cut to fit the sidebar, e.g. `SAV-9276 Migrate matured fixed-term Pots…`.
- **Visibility:** a worktree shows in prefix+o only while it's open as a herdr
  workspace (1:1). Closed or other tools' worktrees (Codex, Claude, workmux; ~55 of
  them) stay out of the list. Re-entering the same ticket or name reopens it.
- **Image worktrees:** `image_worktrees = true` in `~/.config/monzo/worktree.toml`
  (Nix-managed), one-off `worktree template wearedev`, then a daily launchd job
  refreshes the template. Binary: `/opt/monzo/Monzo Developer Tools.app/Contents/MacOS/worktree`.
- `herd-wt` and `prefix+shift+n` go once this works.

Facts:
- `worktree switch [project] -c <name> --tmp-output=<file>` writes the new path to
  the file (that's how `~/.config/monzo/worktree.zsh` cds).
- `worktree remove [project] <name>` refuses with local changes unless `-f`.
- `worktree tidy [project] [--dry-run]` removes clean temporary worktrees whose
  HEAD has merged (squash merges too). Asks to confirm when nothing is protected.
- `linear-get` (users/modules/shell/work.nix) returns `{title, body, branch-name}`.

Cleanup:
- **ctrl+d in prefix+o** on a worktree workspace: close it and `worktree remove`;
  ask before `-f` when there are local changes. Plain workspaces just close.
- **Auto-tidy, daily launchd job** (same Nix module as the template refresh). Removes
  a worktree when it's clean, not protected, **not open in herdr**, and either its
  branch has merged, or it's older than 7 days with no activity for 7 days.
  Activity = newest of: last commit on HEAD, worktree creation, git index mtime
  (bumped by git status/lazygit/gitsigns/prompt while working there). Never `-f`.
  Logs every run; herdr toast when it removed something.
- Scope: this flow's folder (`src/github.com/monzo/worktrees/wearedev`) plus herd-wt's
  old `projects/worktrees/`. (All 32 workmux worktrees were removed by hand on 2026-12-06;
  uncommitted changes backed up to `~/wearedev-worktree-backups-2026-12-06/`.)
  Codex (`~/.codex`) and Claude Code (`.claude/worktrees`) worktrees are left to those tools.
- To check before relying on it: `worktree remove` keeps the branch.

Later:
- Layout as a separate "apply to this workspace" step: nvim | agent / lazygit.
  The old `task_layout()` in `work-herdr-wip:users/modules/task-session.py` shows the
  herdr pane API calls
- Done: `worktree attach wearedev` runs at login (launchd `wt-attach`) and in `herd` before a fresh server restores sessions (`tools.herdr.preStart`); iTerm now starts `herd`
- Install Monzo's `worktree claude-code-hook` hooks in `~/.claude/settings.json`

## Log

- 2026-12-06: plan written; WIP parked on `work-herdr-wip`; `master` fast-forwarded
  to `origin/master` (8a91132); branch `herdr-work` created.
- 2026-12-06: projectRoots option + work.nix changes made; eval passes; build started.
- 2026-12-06: iTerm dynamic profile module added; work generation builds; waiting for Jack's go-ahead to switch.
- 2026-12-06: switched work to herdr primary. Next: Jack restarts iTerm and runs Phase 2 checks.
- 2026-12-06: Jack restarted iTerm, herdr works. Disabled iTerm's Claude Code workgroup triggers in the Nix profile (the Chat/Diff/Code Review bar).
- 2026-12-06: PR #18 opened. Stale ~/bin/worktree removed; only the Monzo App Store binary remains, and it supports `worktree template`.
- 2026-12-06: minimap dropped (herdr toasts are one line; overlays/popups take focus). Phase 3 designed and built on `herdr-worktrees`: `users/modules/worktree.nix` (`wt`, worktree.toml with image worktrees, daily `wt maintain` launchd job), herd-sesh ticket/ctrl+n/ctrl+d. All workmux worktrees removed (backups in `~/wearedev-worktree-backups-2026-12-06/`). Next: Jack switches, run `worktree template wearedev`, test prefix+o.
