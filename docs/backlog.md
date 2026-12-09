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

## herdr worktree flows and layouts

Phase 3 in `docs/herdr-work-plan.md`, built on Monzo's `worktree` CLI.
