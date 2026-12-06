# Work Mac on nix-darwin: working plan

Living document. Update the status boxes as work lands so it can be picked up
cold (after context compaction, or in a new session).

## Goal

Run the work Mac on nix-darwin, the same way as the personal Mac: home-manager
as a nix-darwin module ("full", chosen 2026-12-06), one `mkMac`-style setup for
both machines, shared darwin settings. Must not break the work Mac: every step
is reversible and checked before the next.

## Constraints on this machine (checked 2026-12-06)

| Fact | Consequence |
|---|---|
| Determinate Nix 3.3.1 owns the daemon and `/etc/nix/nix.conf` (`!include nix.custom.conf`) | `nix.enable = false`. No `nix.gc` / `nix.settings` / `nix.optimise` at system level; Nix settings go in `/etc/nix/nix.custom.conf` (or Determinate's nix-darwin module later). home-manager's `nix.gc` in `work.nix` stays |
| User `jackrickards` isn't an admin; the Privileges app grants temporary admin | Every `darwin-rebuild switch` runs as root → elevate first (about 30s, fine) |
| Jamf MDM (monzo.jamfcloud.com), Santa, CrowdStrike | Don't set anything Jamf manages (hostname, restrictions, FileVault, screen lock) |
| `/etc/zshrc`, `/etc/zshenv` = Apple stock + Determinate's nix-daemon lines; `/etc/bashrc` stock | nix-darwin aborts on unrecognised `/etc` files *before* changing anything; rename them to `*.before-nix-darwin` |
| Hostname `Jacks-MacBook-Pro` (Jamf-managed) | Don't set `networking.hostName`; select the config explicitly: `--flake .#work` |
| Homebrew: 63 formulae, 16 casks, `Brewfile` applied by hand | Later phase: nix-darwin `homebrew` with `onActivation.cleanup = "none"` |
| nix-darwin rev `ff0e21a`, `system.maxStateVersion = 7` | `system.stateVersion = 7`; `system.primaryUser = "jackrickards"` |

Personal Mac safety check: `nix eval --raw .#darwinConfigurations.Mac.system.drvPath`
was `/nix/store/n0jcwwajram6ddvj886lknm6f9vxa0py-darwin-system-26.11.ff0e21a.drv`
before any of this. Any refactor of shared code must leave it unchanged (or
change it only in ways we intend).

## Phase 1: minimal system config, build only (no admin)

- [x] `darwin/work.nix`: `nix.enable = false`, `system.stateVersion = 7`,
      `system.primaryUser`, `users.users.jackrickards.home`. Nothing else
- [x] `flake.nix`: `darwinConfigurations.work` (aarch64-darwin, overlays, allowUnfree)
- [x] `nix build .#darwinConfigurations.work.system`, inspect `etc/` in the result
- [x] Personal Mac drvPath unchanged

Phase 1 findings:
- The build manages these `/etc` files: `zshrc`, `zshenv`, `zprofile`, `bashrc` (all
  four have hashes nix-darwin recognises, Determinate's edits included, so it moves
  them to `*.before-nix-darwin` itself; no manual renames), plus new files
  `pam.d/sudo_local` (empty), `sudoers.d/10-nix-darwin-extra-config` (keeps TERMINFO
  for root/admin), `ssl/certs/ca-certificates.crt`, and four `ssh/*_config.d/*nix-darwin*`
  files (default host keys, an empty authorized-keys source; macOS's `100-macos.conf`
  untouched). One launchd daemon: `org.nixos.activate-system`.
- `NIX_SSL_CERT_FILE` moves from Determinate's profile bundle to nixpkgs' bundle.
  Neither contains Monzo's internal CAs (Devproxy, Internal Tools, staff identity),
  which only `/etc/nix/macos-keychain.crt` has, so nothing gets worse. Possible later
  improvement: `environment.variables.NIX_SSL_CERT_FILE = "/etc/nix/macos-keychain.crt"`.
  The Nix daemon uses `ssl-cert-file` from nix.conf either way.

- nix-darwin's shell files don't run `path_helper`, so `/etc/paths` and `/etc/paths.d`
  (Monzo Developer Tools, ClaudeCodePolicyHelper, Go, Privileges, munki) would fall off
  PATH. `environment.extraInit` in `darwin/work.nix` appends them after the Nix entries.
  Tested in clean zsh and bash: every entry present. User-level entries (Homebrew via
  `~/.zprofile`, starter-pack, nvm, ~/.local/bin) come from user rc files, untouched.
  The personal Mac probably has the same gap; worth sharing in Phase 4.
- Apple's stock `/etc/zshrc` also set HISTFILE, Home/End/Delete bindkeys and PS1; nix-darwin's
  doesn't. home-manager's zsh config covers history; check the keys after the switch.

## Phase 2: first switch (admin)

Before:
- [x] Back up: `/etc/zshrc`, `/etc/zshenv`, `/etc/bashrc`, `/etc/nix/*` to `~/nix-darwin-backup/`
- [x] `brew bundle dump --file ~/nix-darwin-backup/Brewfile` (use HOMEBREW_NO_AUTO_UPDATE=1 next time)
- [ ] Open a fallback Terminal.app window running `/bin/bash --noprofile --norc`

Switch:
- [x] Elevate with Privileges
- [x] ~~Rename /etc files~~ not needed: all known hashes, nix-darwin backs them up itself
- [x] First time (uses the locked nix-darwin, like the personal `switch` script):
      `system=$(nix build --no-link --print-out-paths ~/.dotfiles#darwinConfigurations.work.system) && sudo "$system/sw/bin/darwin-rebuild" switch --flake ~/.dotfiles#work`
      Afterwards: `sudo darwin-rebuild switch --flake ~/.dotfiles#work`

Check:
- [x] Fresh login shell: `nix`, `herdr`, `nvim`, `git`, `worktree`, `brew`, `go`, `darwin-rebuild`,
      `lazygit`, `claude` all resolve. `/etc/{zshrc,zshenv,zprofile,bashrc}` → `/etc/static`,
      originals at `/etc/*.before-nix-darwin`. `/run/current-system` = `h89qffz4…`
- PATH order change (expected): path_helper used to put `/usr/bin` and `/etc/paths.d` ahead
  of Nix; now Nix comes first. Resolution changes: `bash`/`sh` → Nix bash 5 (scripts with
  `#!/bin/sh`/`#!/bin/bash` unaffected), `man`/`unzip`/`zip*` → home-manager's, `go`/`gofmt`
  → Nix go (same 1.27.3 as `/usr/local/go` today). Open: keep Nix go or let Monzo's win
- [ ] Home/End/Delete keys in zsh; history still saved
- [ ] `darwin-rebuild --list-generations`
- [ ] Jamf Self Service opens; Privileges still works
- [ ] After the next macOS update: Determinate's nix-hook and nix-darwin's `/etc/zshrc` don't fight

Rollback: `sudo darwin-rebuild --rollback`, or restore the `.before-nix-darwin`
files and run nix-darwin's uninstaller (`nix run github:LnL7/nix-darwin#darwin-uninstaller`).

## Phase 3: home-manager inside nix-darwin

- [x] Add `home-manager.darwinModules.home-manager` to `darwinConfigurations.work` with
      `users.jackrickards = import ./users/work.nix`. Our `name` special arg clashed with
      home-manager's own `name` (the username), invisible on personal where both are
      "delabere": renamed to `profileName` everywhere (personal and brain drvPaths unchanged)
- [x] Build, compare with the standalone generation: same managed files and binaries
      (minus the standalone `home-manager` CLI); only store paths differ, and fonts move
      from `~/.nix-profile` to `/etc/profiles/per-user/jackrickards`
- [x] Switch (admin): `sudo darwin-rebuild switch --flake ~/.dotfiles#work` (must run in a real terminal: `!` in Claude Code has no tty for sudo)
- [x] ~~Straight after: `nix profile remove home-manager-path`~~ home-manager removed it itself. PATH puts `~/.nix-profile/bin`
      before `/etc/profiles/per-user/$USER/bin`, so the stale standalone packages would
      shadow the new ones
- [x] `switch` script (`users/modules/shell/base.nix`): darwin-rebuild for work too (`darwinHost` map)
- [x] Verified from a fresh login shell: packages from `/etc/profiles/per-user/jackrickards`,
      `go` from `/usr/local/go`, herdr plugins linked, iTerm "Nix" profile default, HM nix-gc agent loaded.
      Already-open shells print "no such file: ~/.nix-profile/bin/starship" until restarted (`exec zsh`)
- [ ] Keep `apps.switch.work` working as a fallback until this has been lived with

## Phase 4: shared darwin config

- [ ] Factor the personal `mkMac` block into a shared darwin module + per-machine bits
      (Determinate vs upstream Nix, user, extras). Personal drvPath unchanged
- [x] `darwin/common.nix`: Touch ID sudo with reattach, used by both Macs (personal drvPath unchanged).
      `/etc/pam.d/sudo` includes `sudo_local`; reattach is optional and pam_tid sufficient, so the
      password stays the fallback. First switch with it: keep a `sudo -s` tab open until `sudo -v` works
- [ ] macOS defaults (shared)
- [x] Homebrew via nix-darwin on work: `cleanup = "none"`, no auto-update/upgrade; casks
      `alfred@5` (licence is per major version) and `android-studio`, picked by Jack from an audit
      of user-owned apps with casks (also offered: GoLand, Proxyman, Logi Options+, declined).
      Munki-managed apps stay off the list. One-time takeover before the switch, as admin:
      `HOMEBREW_NO_AUTO_UPDATE=1 brew install --cask --adopt alfred@5 android-studio`.
      Done: Alfred adopted (5.8.2). Android Studio's adopt failed with `chgrp: Operation not
      permitted` (macOS App Management protection: the terminal may not modify another app's
      bundle); fix was trashing the old app in Finder, then a clean cask install (2026.2).
      A failed `brew bundle` doesn't abort the rest of the nix-darwin activation
- [ ] Declare the 18 casks already installed via Homebrew (ask Jack per cask; some look personal)

## Open questions

- Does Monzo mind `/etc` changes on managed Macs? Ask in TechOps if unsure
- Personal Mac: upstream Nix or Determinate? (Its config uses `nix.gc`, so upstream)

## Log

- 2026-12-06: plan written, branch `nix-darwin-work` (stacked on `nvim-refresh` → `herdr-work`).
- 2026-12-06: Phase 1 built; /etc and nix backups in ~/nix-darwin-backup/. `brew bundle dump` auto-updated Homebrew (should have set HOMEBREW_NO_AUTO_UPDATE=1).
- 2026-12-06: first nix-darwin switch done by Jack; verified from a fresh login shell.
- 2026-12-06: Monzo's Munki Go preferred over Nix go at work. Phase 3 built and compared.
- 2026-12-06: Phase 3 switched (system z3x2…); home-manager now runs inside nix-darwin on work.
- 2026-12-06: Touch ID shared module and Homebrew (alfred@5, android-studio) committed; awaiting takeover + switch.
- 2026-12-06: Touch ID live; alfred@5 and android-studio now Homebrew-managed via nix-darwin.
