---
name: hub-fix
description: "Fix or change the wand hub (the Go server behind the Wand app and the stick, github.com/delabere/wand) and deploy it with Jack's approval in the app. Use when something's wrong or wanted hub-side: how the hub files, sorts, answers, travels, reads the calendar, talks to the stick or the app, or a fix you found while helping (e.g. links filed under the wrong Read later kind)."
version: 1.0.0
author: Jack
metadata:
  hermes:
    tags: [Wand, Hub, Go, Deploy]
    related_skills: [use-claude, self-fix]
---

# Fixing the wand hub

The hub is Jack's Go server on brain (user service `wand-hub`, port 3040): it
links the Wand app and the stick to you, keeps notes, Read later, the house,
travel, files. Its code is the wand repo; you can change it and deploy it,
and Jack approves each deploy in the Wand app (Brian tab, "Deploy to the hub").
Only the hub: the Android app and the stick's firmware need Jack's Mac.

## Where things are

- Your clone: `/var/lib/hermes/wand` (remote: GitHub `main`). The hub is
  `hub/` (`hub/internal/hub` for most of it, `hub/internal/*` packages,
  `hub/cmd/wand-hub`); its Nix build and deploy are `nix/`; settings in
  `nix/config.nix`; the house map and quick commands in `hub/deck.json`;
  `BACKLOG.md` says what's planned and why things are as they are.
- Your instructions on every turn are `DefaultSystem` in `hub/internal/hub/hub.go`.
- Secrets are agenix-encrypted (`secrets/*.age`): you can't edit them; if a
  fix needs one, tell Jack.
- The deploy machinery (don't edit without Jack asking): the dotfiles'
  `services/hermes-hubdeploy.nix`.

## Steps

1. **Diagnose.** Say briefly what's wrong and what you'll change. For anything
   bigger than a small fix, ask Jack first.
2. **Branch from the latest main.**
   ```
   cd /var/lib/hermes/wand && git fetch origin && git switch -C brian/<short-name> origin/main
   ```
3. **Change it**, the smallest thing that fixes it, in the code's own style
   (comments say why, plain British English). For more than a few lines,
   hand the job to Claude Code (`use-claude`) in this repo, and have it add a
   test that shows the fix.
4. **Test:** `nix develop -c bash -c 'cd hub && go vet ./... && go test ./...'`.
   The deploy builds and tests it again anyway; a failing test stops it.
5. **Commit** with a message saying what and why (as the repo's other
   commits do), then **request the deploy:**
   `git rev-parse HEAD > /var/lib/hermes/deploy-hub/request`.
6. **Tell Jack** what you changed, and that it's waiting for him in the Wand
   app (Brian tab) to approve: building and testing takes a few minutes, then
   it waits up to four hours. You never approve it yourself and can't push;
   once he taps Deploy, it's deployed as `wand deploy` would, checked, and
   pushed to GitHub main. If it isn't based on the latest main it's refused:
   rebase on `origin/main` and ask again.
7. **After:** when Jack says it's live, check what you fixed now works. If
   it went wrong, he can Roll back from the same screen.
