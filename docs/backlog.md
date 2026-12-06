# Backlog

Pieces of work we've agreed to pick up later. Each one needs its own planning
session first.

## Rethink notes

How notes work across machines and tools. Facts from 2026-12-06:
- nvim uses `epwalsh/obsidian.nvim` (`nvim/.config/nvim/lua/plugins/obsidian.lua`)
  on the `~/notes` vault. It's been unmaintained since July 2024; the maintained
  fork is `obsidian-nvim/obsidian.nvim`. It also pulls in `nvim-cmp` alongside
  blink.cmp, which can go when obsidian.nvim does.
- brain runs SilverBullet (`services/silverbullet.nix`) and a notes git sync
  (`services/notes-git.nix`).
- `shell/base.nix` has `todo`, `note` and `learnit` helpers.

## Work Mac on nix-darwin

The work Mac uses standalone home-manager (`nix run .#switch.work`); the personal
Mac uses nix-darwin (`darwinConfigurations.Mac` in `flake.nix`, `switch` wraps
`darwin-rebuild`). Move work onto nix-darwin too, so both Macs share system
settings (Touch ID sudo, nix gc, nix settings) and home-manager runs as a
nix-darwin module. Check first what Monzo's device management allows to change
at system level.

## herdr worktree flows and layouts

Phase 3 in `docs/herdr-work-plan.md`, built on Monzo's `worktree` CLI.

## herdr: minimap while zoomed

When a pane is zoomed (`prefix+m`) and ctrl+hjkl moves between panes, show a
small minimap in a corner: the workspace's pane layout with the current pane
highlighted, so it's clear where you are while only one pane is visible.
Not explored yet (idea from 2026-12-06).
