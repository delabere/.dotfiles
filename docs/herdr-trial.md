# herdr trial (Mac) — and how to go back to tmux

Started 2026-12-04. herdr replaces tmux as the main multiplexer on the Mac.
Since 2026-12-06 the `work` home config does the same (`tools.herdr.primary` in
`users/work.nix`; workmux is gone too). brain still uses tmux.

iTerm's default profile now comes from Nix (`users/modules/iterm.nix`): a dynamic
profile whose "Send text at start" follows `tools.herdr.primary`. The manual iTerm
step below only applies to the old hand-made profile.

## What changed

All in commit `e4d2755` ("herdr: trial as the main multiplexer on the Mac"):

- `flake.nix`: `darwinConfigurations.Mac` sets `tools.herdr = { enable = true; primary = true; }`,
  plus flake inputs `herdr-nvim-nav` and `herdr-navigator`.
- `users/modules/herdr.nix`: `primary` turns `programs.tmux` off; herdr keybindings
  mirror the tmux config in `users/modules/core.nix`; both plugins are built from the
  flake inputs and linked into herdr on every switch (`home.activation.herdrPlugins`).
- `nvim/.config/nvim/lua/plugins/small_plugins.lua`: vim-tmux-navigator replaced by
  `aimdevlee/herdr-nvim-nav` (it falls back to vim-tmux-navigator when `$TMUX` is set).
  Note the old mappings had `<C-h>`/`<C-l>` swapped (C-h went right); the new one uses
  the standard directions.
- `iterm_profile.json`: "Initial Text" `tmux` -> `herdr`.

Done outside the repo, so a revert does **not** undo these:

- **iTerm live profile**: Settings -> Profiles -> General -> "Send text at start" set to
  `herdr`. `iterm_profile.json` is only an export; iTerm doesn't read it.
- **Agent integrations** installed by herdr's settings screen (they add hooks so herdr
  gets agent status directly):
  - codex: `~/.codex/herdr-agent-st…` hook script, entries in `~/.codex/hooks.json` and
    `~/.codex/config.toml`
  - antigravity-cli: hook in `~/.gemini/config/`, entries in `~/.gemini/config/hooks.json`
  - claude: install failed with "Operation not permitted" (not yet resolved)
- **herdr state** in `~/.config/herdr/` (session, logs, plugin registrations in
  `plugins.json`, navigator pins in `plugins/config/herdr-navigator/`).
- **Worktrees** made by `herd-wt` live under `~/projects/worktrees/herdr/`.

Later fix on top: LazyVim binds `<C-hjkl>` to plain window moves after plugins load,
which swallowed the keys inside nvim. `herdr-nvim-nav`'s `setup()` therefore runs from
`nvim/.config/nvim/lua/config/keymaps.lua` (loaded after LazyVim's defaults). The same
commit adds `onboarding = false` to the herdr config (herdr can't write it itself: the
file is read-only in the Nix store).

## Going back to tmux

1. Stop herdr and remove what it put outside the repo (while herdr is still installed):

   ```sh
   herdr integration uninstall codex
   herdr integration uninstall antigravity-cli
   herdr integration uninstall claude   # only if it was installed later
   herdr plugin unlink herdr-navigator
   herdr plugin unlink herdr-nvim-nav
   herdr server stop
   ```

   Check `~/.codex/hooks.json`, `~/.codex/config.toml` and `~/.gemini/config/hooks.json`
   no longer mention herdr.

2. Revert the trial and switch:

   ```sh
   cd ~/.dotfiles
   git revert 0541721 c537fdb 2a9e964 8ea93c8 a198aa2 4028a0b bc47ae0 3baa525 e4d2755
   switch
   ```

   That brings tmux (prefix C-a / C-b, sesh on prefix o/p, vim-tmux-navigator) back.
   To keep herdr installed alongside tmux instead (`prefix H` hands over, as before the
   trial), set only `primary = false` instead of reverting.

3. iTerm: Settings -> Profiles -> General -> "Send text at start" back to `tmux`.

4. Neovim: open nvim and run `:Lazy sync` so vim-tmux-navigator's own mappings come back
   and herdr-nvim-nav is removed. Check `<C-h>` / `<C-l>` move the way you expect
   (see the swapped-mapping note above).

5. Optional clean-up: `rm -rf ~/.config/herdr` and any worktrees under
   `~/projects/worktrees/herdr/` you no longer need (`git worktree prune` in the repo
   afterwards).

## Checking tmux is healthy again

- New iTerm tab lands in tmux; `prefix v` / `prefix x` split; `prefix o` opens sesh.
- `ctrl+hjkl` moves between tmux panes and nvim splits in both directions.
- `which herdr` is empty (after a full revert) and `~/.codex/hooks.json` has no herdr hook.
