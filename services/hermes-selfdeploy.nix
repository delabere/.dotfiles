{ config, lib, pkgs, ... }:

# Let Hermes ("Brian") change its own setup through this repo, with Jack's
# approval as a real gate the agent can't fake.
#
#   1. Brian edits its clone of the dotfiles (/var/lib/hermes/dotfiles),
#      commits, and writes the commit hash to /var/lib/hermes/deploy/request.
#   2. hermes-deploy-prepare (root) checks the commit sits on top of GitHub's
#      master, test-builds it, and sends Jack the change summary plus a
#      one-time 6-digit code straight through the Telegram Bot API. The bot
#      never receives its own outgoing messages, so the agent can't see it.
#   3. Jack replies "deploy <code>"; Brian writes the code to
#      /var/lib/hermes/deploy/confirm.
#      Exception: if every changed file is services/hermes/SOUL.md or under
#      services/hermes/skills/ (instructions to Brian, not system config), it
#      is applied straight away and Jack is just told what changed.
#   4. hermes-deploy-apply (root) checks the code (one attempt, 15 minutes),
#      switches brain to the built system, pushes the commit to GitHub master
#      and reports back. Any wrong code cancels the request.
#
# The Wand app approves too, through the wand hub (which runs as delabere):
# every proposal, its patch, and each stage of a deploy (with the switch's
# own log) are written to the outbox (/var/lib/wand-deploy) for the hub, which
# shows them on Jack's phone. Tapping Deploy there makes the hub write the
# commit to the outbox's approve file; hermes-deploy-approve (root) checks
# it's the waiting commit, in time, once, and applies it. Reject and Roll
# back work the same way. The outbox belongs to delabere (0700): Brian's user
# can neither read a proposal there nor write an approval. Telegram's code
# still works.
#
# The agent itself can't push (approvals.deny in services/hermes.nix); only
# the apply step does, after Jack approved. Deploys from the Mac
# (`build-brain`) refuse to run if the Mac is behind GitHub, so they don't
# undo Brian's changes.

let
  home = "/var/lib/hermes";
  repo = "${home}/dotfiles";
  spool = "${home}/deploy";
  runDir = "/run/hermes-deploy";
  chat = config.services.hermes-agent.environment.TELEGRAM_HOME_CHANNEL;
  envFile = config.age.secrets.hermes-env.path;
  remote = "git@github.com:delabere/.dotfiles.git";
  outbox = "/var/lib/wand-deploy";  # for the wand hub (runs as delabere): see above

  common = ''
    set -euo pipefail
    as_hermes() { runuser -u hermes -- env HOME=${home} "$@"; }
    g() { as_hermes git -C ${repo} "$@"; }
    tg() {
      local token
      token=$(grep '^TELEGRAM_BOT_TOKEN=' ${envFile} | cut -d= -f2-)
      curl -fsS -o /dev/null "https://api.telegram.org/bot$token/sendMessage" \
        --data-urlencode "chat_id=${chat}" --data-urlencode "text=$1" || true
    }
    # ev STAGE STATUS [TEXT]: a line of progress for the wand hub (JSON lines
    # in the outbox's progress.jsonl). STAGE: proposed, build, approved,
    # switching, checking, pushing, done, rejected, cancelled, rollback;
    # STATUS: start, ok, fail, or log (a line of the switch's output, in TEXT).
    ev() {
      local f=${outbox}/progress.jsonl
      jq -cn --arg stage "$1" --arg status "$2" --arg text "''${3:-}" --arg rev "''${EV_REV:-}" \
        --argjson t "$(date +%s%3N)" '{t:$t, rev:$rev, stage:$stage, status:$status, text:$text}' >> "$f" || true
      chown delabere "$f" 2>/dev/null || true
      chmod 0600 "$f" 2>/dev/null || true
    }
    # outfile NAME: stdin to a file in the outbox, for the hub.
    outfile() {
      cat > ${outbox}/"$1".tmp
      chown delabere ${outbox}/"$1".tmp
      chmod 0600 ${outbox}/"$1".tmp
      mv ${outbox}/"$1".tmp ${outbox}/"$1"
    }
    # apply REV PATH: switch brain to the built system, push REV to master,
    # reporting each stage (and the switch's log) to the outbox as it goes.
    apply() {
      local rev=$1 path=$2 short prev t0 st failed
      short=$(g rev-parse --short "$rev")
      export EV_REV=$rev
      # Where it was, for Roll back.
      prev=$(readlink -f /nix/var/nix/profiles/system)
      jq -cn --arg rev "$rev" --arg path "$prev" --argjson t "$(date +%s)" '{rev:$rev, path:$path, t:$t}' | outfile previous.json
      ev switching start
      t0=$(date +%s)
      nix-env -p /nix/var/nix/profiles/system --set "$path"
      set +e
      "$path/bin/switch-to-configuration" switch 2>&1 | while IFS= read -r line; do
        printf '%s\n' "$line"
        ev switching log "$line"
      done
      st=''${PIPESTATUS[0]}
      set -e
      if [ "$st" != 0 ]; then
        ev switching fail "$(( $(date +%s) - t0 ))"
        tg "Deploying $short failed partway; check the deploy service's journal on brain."; return 1
      fi
      ev switching ok "$(( $(date +%s) - t0 ))"
      # Did what matters come back?
      ev checking start
      t0=$(date +%s)
      sleep 3
      failed=$(systemctl --failed --no-legend --plain | awk '{print $1}' | tr '\n' ' ')
      if ! curl -fsS -m 5 -o /dev/null http://127.0.0.1:3040/healthz; then failed="$failed wand-hub"; fi
      if [ -n "''${failed// /}" ]; then
        ev checking fail "$failed"
      else
        ev checking ok "$(( $(date +%s) - t0 ))"
      fi
      ev pushing start
      t0=$(date +%s)
      if g push -q origin "$rev:refs/heads/master"; then
        ev pushing ok "$(( $(date +%s) - t0 ))"
        ev done ok "https://github.com/delabere/.dotfiles/commit/$rev"
        tg "Deployed $short and pushed it to GitHub master: https://github.com/delabere/.dotfiles/commit/$rev"
      else
        ev pushing fail "pushing to GitHub failed: push it from brain by hand"
        ev done ok ""
        tg "Deployed $short, but pushing to GitHub failed. Push it from brain by hand."
      fi
    }
  '';

  tools = with pkgs; [ git nix coreutils curl gnugrep gawk util-linux openssh jq systemd ];
in
{
  systemd.tmpfiles.rules = [
    "d ${spool} 0770 hermes hermes -"
    "d ${home}/.ssh 0700 hermes hermes -"
    "d ${outbox} 0700 delabere users -"
  ];

  programs.ssh.knownHosts."github.com".publicKey =
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl";

  # Brian's push key (add the .pub as a write deploy key on the repo) and its
  # clone of the dotfiles. Both live in /var/lib/hermes, so they're backed up.
  systemd.services.hermes-dotfiles = {
    description = "Hermes's deploy key and dotfiles clone";
    wantedBy = [ "multi-user.target" ];
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    path = tools;
    serviceConfig.Type = "oneshot";
    serviceConfig.RemainAfterExit = true;
    script = common + ''
      key=${home}/.ssh/dotfiles_deploy
      [ -f "$key" ] || as_hermes ssh-keygen -q -t ed25519 -N "" -C "hermes@brain dotfiles" -f "$key"
      # github-wand: the wand repo's own deploy key (services/hermes-hubdeploy.nix).
      printf 'Host github.com\n  IdentityFile %s\n  IdentitiesOnly yes\nHost github-wand\n  HostName github.com\n  IdentityFile %s/.ssh/wand_deploy\n  IdentitiesOnly yes\n' "$key" "${home}" > ${home}/.ssh/config
      chown hermes:hermes ${home}/.ssh/config
      if [ ! -d ${repo}/.git ]; then
        as_hermes git clone -q ${remote} ${repo} || { echo "clone failed (is the deploy key added?)"; exit 0; }
      fi
      g config user.name "Brian (Hermes)"
      g config user.email "hermes@brain"
    '';
  };

  systemd.paths.hermes-deploy-prepare = {
    wantedBy = [ "multi-user.target" ];
    pathConfig.PathModified = "${spool}/request";
  };
  systemd.services.hermes-deploy-prepare = {
    description = "Test-build Brian's proposed change and send Jack an approval code";
    path = tools;
    serviceConfig.Type = "oneshot";
    script = common + ''
      req=${spool}/request
      [ -s "$req" ] || exit 0
      want=$(tr -dc '0-9a-f' < "$req" | head -c 40); rm -f "$req"
      install -d -m 0700 ${runDir}; rm -f ${runDir}/*
      : | outfile progress.jsonl

      g fetch -q origin master
      if ! rev=$(g rev-parse --verify -q "$want^{commit}"); then
        tg "Brian's deploy request was rejected: commit $want doesn't exist."; exit 0
      fi
      short=$(g rev-parse --short "$rev")
      if ! g merge-base --is-ancestor origin/master "$rev"; then
        tg "Brian's deploy request ($short) was rejected: it isn't based on GitHub's latest master. Brian should rebase and ask again."; exit 0
      fi
      if [ "$(g rev-parse origin/master)" = "$rev" ]; then
        tg "Brian's deploy request was rejected: $short is already master."; exit 0
      fi

      export EV_REV=$rev
      base=$(g rev-parse origin/master)
      # The proposal, for the wand hub: what changed, file by file, and the patch.
      g log --format='%s' "origin/master..$rev" | jq -R . | jq -s . > ${runDir}/summary.json
      g diff --numstat origin/master "$rev" \
        | jq -R 'split("\t") | {add: (.[0] | tonumber? // null), del: (.[1] | tonumber? // null), path: .[2]}' \
        | jq -s . > ${runDir}/files.json
      g diff origin/master "$rev" | head -c 204800 | outfile patch.diff
      patchBytes=$(g diff origin/master "$rev" | wc -c)
      proposal() {  # proposal STATUS NEEDS_APPROVAL EXPIRES BUILD_SECS
        jq -n --arg rev "$rev" --arg short "$short" --arg base "$base" --arg status "$1" \
          --argjson needs "$2" --argjson expires "$3" --argjson built "$4" --argjson patchBytes "$patchBytes" \
          --arg link "https://github.com/delabere/.dotfiles/compare/$base...$rev" \
          --slurpfile summary ${runDir}/summary.json --slurpfile files ${runDir}/files.json \
          '{rev:$rev, short:$short, base:$base, status:$status, needsApproval:$needs, expires:$expires,
            buildSecs:$built, link:$link, summary:$summary[0], files:$files[0], patchBytes:$patchBytes}' | outfile proposal.json
      }
      proposal building false 0 0
      ev proposed ok

      tg "Brian proposed a change ($short). Test-building it now…"
      log=$(mktemp)
      t0=$(date +%s)
      if ! path=$(as_hermes nix build --no-link --print-out-paths \
            "git+file://${repo}?rev=$rev#nixosConfigurations.brain.config.system.build.toplevel" 2>"$log"); then
        proposal build-failed false 0 "$(( $(date +%s) - t0 ))"
        ev build fail "$(tail -c 1500 "$log")"
        tg "$(printf 'Brian%ss change %s failed to build, so nothing was deployed:\n\n%s' "'" "$short" "$(tail -c 1500 "$log")")"
        exit 0
      fi
      built=$(( $(date +%s) - t0 ))
      ev build ok "$built"

      summary=$(g log --format='• %s' "origin/master..$rev")
      stat=$(g diff --stat origin/master "$rev" | tail -15)
      # Put the proposal on GitHub so Jack can read the full diff on his
      # phone (highlighted, per file) before deciding.
      g push -q -f origin "$rev:refs/heads/brian/proposed" || true
      link="https://github.com/delabere/.dotfiles/compare/$base...$rev"

      # Changes confined to Brian's personality and personal skills are just
      # instructions to Brian, not system config: apply them without a code
      # and tell Jack what changed. Anything else needs his code.
      changed=$(g diff --name-only origin/master "$rev")
      other=$(printf '%s\n' "$changed" | grep -vE '^services/hermes/(SOUL\.md|skills/.+)$' | grep -c . || true)
      if [ -n "$changed" ] && [ "$other" = 0 ]; then
        tg "$(printf 'Brian updated his personality/skills (no system changes), applying automatically:\n%s\n\n%s\n\nSee the changes: %s' \
          "$summary" "$stat" "$link")"
        proposal applying false 0 "$built"
        ev approved ok "automatic: Brian's personality and skills only"
        apply "$rev" "$path" || true
        exit 0
      fi

      code=$(shuf -i 100000-999999 -n 1)
      echo "$code" > ${runDir}/code
      echo "$rev" > ${runDir}/rev
      echo "$path" > ${runDir}/path
      echo $(( $(date +%s) + 900 )) > ${runDir}/expires
      proposal waiting true "$(cat ${runDir}/expires)" "$built"

      tg "$(printf 'Brian wants to deploy to brain:\n%s\n\n%s\n\nSee the changes: %s\n\nTo approve, send Brian:  deploy %s\nValid 15 minutes, one try. Ignore it to cancel.' \
        "$summary" "$stat" "$link" "$code")"
    '';
  };

  # From the Wand app, through the hub (see the top): the commit to deploy,
  # to reject, or to roll back.
  systemd.paths.hermes-deploy-approve = {
    wantedBy = [ "multi-user.target" ];
    pathConfig.PathModified = [ "${outbox}/approve" "${outbox}/reject" "${outbox}/rollback" ];
  };
  systemd.services.hermes-deploy-approve = {
    description = "Apply, reject or roll back Brian's change, as the Wand app asked";
    path = tools;
    serviceConfig.Type = "oneshot";
    script = common + ''
      take() { local f=${outbox}/$1; [ -s "$f" ] || return 1; tr -dc '0-9a-f' < "$f" | head -c 40; rm -f "$f"; }
      if asked=$(take approve); then
        if [ ! -s ${runDir}/rev ]; then ev cancelled ok "no deploy was waiting"; exit 0; fi
        rev=$(cat ${runDir}/rev); path=$(cat ${runDir}/path); expires=$(cat ${runDir}/expires)
        export EV_REV=$rev
        if [ "$asked" != "$rev" ]; then ev cancelled ok "the app approved a different commit"; exit 0; fi
        rm -f ${runDir}/*   # one attempt only
        if [ "$(date +%s)" -gt "$expires" ]; then ev cancelled ok "the approval came too late"; tg "A deploy approval from the Wand app came too late; nothing was deployed."; exit 0; fi
        ev approved ok "in the Wand app"
        tg "Approved in the Wand app. Deploying $(g rev-parse --short "$rev") to brain…"
        apply "$rev" "$path" || true
      elif asked=$(take reject); then
        if [ -s ${runDir}/rev ] && [ "$asked" = "$(cat ${runDir}/rev)" ]; then
          export EV_REV=$asked
          rm -f ${runDir}/*
          ev rejected ok "in the Wand app"
          tg "Rejected in the Wand app; nothing was deployed."
        fi
      elif asked=$(take rollback); then
        export EV_REV=$asked
        prev=$(jq -r --arg rev "$asked" 'select(.rev == $rev) | .path' ${outbox}/previous.json 2>/dev/null || true)
        if [ -z "$prev" ] || [ ! -e "$prev" ]; then ev rollback fail "there's no earlier build to go back to"; exit 0; fi
        ev rollback start
        t0=$(date +%s)
        nix-env -p /nix/var/nix/profiles/system --set "$prev"
        set +e
        "$prev/bin/switch-to-configuration" switch 2>&1 | while IFS= read -r line; do printf '%s\n' "$line"; ev rollback log "$line"; done
        st=''${PIPESTATUS[0]}
        set -e
        if [ "$st" = 0 ]; then
          ev rollback ok "$(( $(date +%s) - t0 ))"
          tg "Rolled brain back from $(g rev-parse --short "$asked") to the build before it, from the Wand app."
        else
          ev rollback fail "$(( $(date +%s) - t0 ))"
          tg "Rolling brain back from the Wand app failed partway; check the journal on brain."
        fi
      fi
    '';
  };

  systemd.paths.hermes-deploy-apply = {
    wantedBy = [ "multi-user.target" ];
    pathConfig.PathModified = "${spool}/confirm";
  };
  systemd.services.hermes-deploy-apply = {
    description = "Apply Brian's approved change";
    path = tools;
    serviceConfig.Type = "oneshot";
    script = common + ''
      conf=${spool}/confirm
      [ -s "$conf" ] || exit 0
      got=$(tr -dc '0-9' < "$conf" | head -c 6); rm -f "$conf"
      if [ ! -s ${runDir}/code ]; then tg "There's no deploy waiting for approval."; exit 0; fi
      want=$(cat ${runDir}/code); rev=$(cat ${runDir}/rev); path=$(cat ${runDir}/path)
      expires=$(cat ${runDir}/expires)
      rm -f ${runDir}/*   # one attempt only
      export EV_REV=$rev
      if [ "$(date +%s)" -gt "$expires" ]; then ev cancelled ok "the code had expired"; tg "That deploy code had expired; nothing was deployed."; exit 0; fi
      if [ "$got" != "$want" ]; then ev cancelled ok "a wrong code was sent"; tg "Wrong deploy code, so the request was cancelled and nothing was deployed."; exit 0; fi

      ev approved ok "on Telegram"
      tg "Approved. Deploying $(g rev-parse --short "$rev") to brain…"
      apply "$rev" "$path" || true
    '';
  };
}
