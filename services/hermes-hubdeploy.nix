{ config, lib, pkgs, ... }:

# Let Brian change the wand hub (github.com/delabere/wand) and deploy it, with
# Jack's approval in the Wand app as the gate, the same way hermes-selfdeploy.nix
# lets him change brain. When something's wrong hub-side (or with what the hub
# does for the stick), Brian (or Claude Code for him) can fix and ship it, and
# Jack approves from his phone, anywhere.
#
#   1. Brian edits his clone of the wand repo (/var/lib/hermes/wand), commits,
#      and writes the commit to /var/lib/hermes/deploy-hub/request.
#   2. hermes-hubdeploy-prepare (root) checks the commit sits on top of GitHub's
#      main, builds the hub's deploy from it as Brian's user (the hub's Go
#      tests run in that build), and writes the proposal, its patch and each
#      stage to the hub's outbox (/var/lib/wand-hub-deploy, delabere's alone):
#      the Wand app shows "Brian wants to deploy to the hub" with the diff.
#      Jack's told on Telegram too.
#   3. Jack taps Deploy in the app; the hub writes the commit to the outbox's
#      approve file. hermes-hubdeploy-approve (root) checks it's the waiting
#      commit, in time, once, then runs that build's deploy as delabere, just
#      as `wand deploy` from the Mac does (its secrets, its user services, the
#      health check that the new commit answers), and pushes the commit to
#      GitHub main. Reject and Roll back work the same way; Roll back deploys
#      the commit the hub was on before.
#
# Brian can't push (approvals.deny in services/hermes.nix), can't read or write
# the outbox, and never sees an approval: only the app's tap deploys.

let
  home = "/var/lib/hermes";
  repo = "${home}/wand";
  spool = "${home}/deploy-hub";
  runDir = "/run/hermes-hubdeploy";
  outbox = "/var/lib/wand-hub-deploy";
  chat = config.services.hermes-agent.environment.TELEGRAM_HOME_CHANNEL;
  envFile = config.age.secrets.hermes-env.path;
  # The wand repo's own deploy key, through an alias (the dotfiles key is github.com's).
  remote = "git@github-wand:delabere/wand.git";
  user = "delabere";  # the hub runs as Jack's user, with his secrets
  approveFor = 4 * 3600;  # seconds: Jack may be out; the app counts it down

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
    # ev STAGE STATUS [TEXT]: a line of progress for the hub (as hermes-selfdeploy.nix).
    ev() {
      local f=${outbox}/progress.jsonl
      jq -cn --arg stage "$1" --arg status "$2" --arg text "''${3:-}" --arg rev "''${EV_REV:-}" \
        --argjson t "$(date +%s%3N)" '{t:$t, rev:$rev, stage:$stage, status:$status, text:$text}' >> "$f" || true
      chown ${user} "$f" 2>/dev/null || true
      chmod 0600 "$f" 2>/dev/null || true
    }
    outfile() {
      cat > ${outbox}/"$1".tmp
      chown ${user} ${outbox}/"$1".tmp
      chmod 0600 ${outbox}/"$1".tmp
      mv ${outbox}/"$1".tmp ${outbox}/"$1"
    }
    # The hub's commit now (short), from its own health check.
    live() { curl -fsS -m 5 http://127.0.0.1:3040/healthz | jq -r '.commit // empty' 2>/dev/null || true; }
    # deploy PATH STAGE: run a built deploy as Jack (as `wand deploy` does), its output as STAGE log lines.
    deploy() {
      local path=$1 stage=$2 st
      set +e
      runuser -u ${user} -- env HOME=/home/${user} "$path/bin/wand-deploy-production" 2>&1 | while IFS= read -r line; do
        printf '%s\n' "$line"
        ev "$stage" log "$line"
      done
      st=''${PIPESTATUS[0]}
      set -e
      return "$st"
    }
    # apply REV PATH: deploy the hub from the built REV, then push REV to main.
    apply() {
      local rev=$1 path=$2 short prev t0
      short=$(g rev-parse --short "$rev")
      export EV_REV=$rev
      # Where it was, for Roll back.
      prev=$(live)
      jq -cn --arg rev "$rev" --arg prev "$prev" --argjson t "$(date +%s)" '{rev:$rev, prev:$prev, t:$t}' | outfile previous.json
      ev switching start
      t0=$(date +%s)
      if ! deploy "$path" switching; then
        ev switching fail "$(( $(date +%s) - t0 ))"
        tg "Deploying $short to the hub failed (its health check didn't pass). Roll back from the Wand app, or check the hub's journal."
        return 1
      fi
      ev switching ok "$(( $(date +%s) - t0 ))"
      ev checking start
      if [ "$(live)" = "$short" ]; then ev checking ok 0; else ev checking fail "wand-hub"; fi
      ev pushing start
      t0=$(date +%s)
      if g push -q origin "$rev:refs/heads/main"; then
        ev pushing ok "$(( $(date +%s) - t0 ))"
        ev done ok "https://github.com/delabere/wand/commit/$rev"
        tg "Deployed $short to the hub and pushed it to GitHub main: https://github.com/delabere/wand/commit/$rev"
      else
        ev pushing fail "pushing to GitHub failed (main moved on?): it's live, push it by hand"
        ev done ok ""
        tg "Deployed $short to the hub, but pushing to GitHub main failed. It's live; push it by hand."
      fi
    }
  '';

  tools = with pkgs; [ git nix coreutils curl gnugrep gawk util-linux openssh jq systemd ];
in
{
  systemd.tmpfiles.rules = [
    "d ${spool} 0770 hermes hermes -"
    "d ${outbox} 0700 ${user} users -"
  ];

  # Brian's push key for the wand repo (add the .pub as a write deploy key on
  # delabere/wand) and his clone. The SSH alias github-wand is in the config
  # hermes-dotfiles writes.
  systemd.services.hermes-wand = {
    description = "Hermes's wand deploy key and clone";
    wantedBy = [ "multi-user.target" ];
    after = [ "network-online.target" "hermes-dotfiles.service" ];
    wants = [ "network-online.target" ];
    path = tools;
    serviceConfig.Type = "oneshot";
    serviceConfig.RemainAfterExit = true;
    script = common + ''
      key=${home}/.ssh/wand_deploy
      [ -f "$key" ] || as_hermes ssh-keygen -q -t ed25519 -N "" -C "hermes@brain wand" -f "$key"
      if [ ! -d ${repo}/.git ]; then
        as_hermes git clone -q ${remote} ${repo} || { echo "clone failed (is the wand deploy key added?)"; exit 0; }
      fi
      g config user.name "Brian (Hermes)"
      g config user.email "hermes@brain"
    '';
  };

  systemd.paths.hermes-hubdeploy-prepare = {
    wantedBy = [ "multi-user.target" ];
    pathConfig.PathModified = "${spool}/request";
  };
  systemd.services.hermes-hubdeploy-prepare = {
    description = "Build Brian's proposed change to the wand hub and put it in the Wand app for approval";
    path = tools;
    serviceConfig.Type = "oneshot";
    serviceConfig.TimeoutStartSec = "45min";
    script = common + ''
      req=${spool}/request
      [ -s "$req" ] || exit 0
      want=$(tr -dc '0-9a-f' < "$req" | head -c 40); rm -f "$req"
      install -d -m 0700 ${runDir}; rm -f ${runDir}/*
      : | outfile progress.jsonl

      g fetch -q origin main
      if ! rev=$(g rev-parse --verify -q "$want^{commit}"); then
        tg "Brian's hub deploy request was rejected: commit $want doesn't exist."; exit 0
      fi
      short=$(g rev-parse --short "$rev")
      if ! g merge-base --is-ancestor origin/main "$rev"; then
        tg "Brian's hub deploy request ($short) was rejected: it isn't based on GitHub's latest main. Brian should rebase and ask again."; exit 0
      fi
      if [ "$(g rev-parse origin/main)" = "$rev" ]; then
        tg "Brian's hub deploy request was rejected: $short is already main."; exit 0
      fi

      export EV_REV=$rev
      base=$(g rev-parse origin/main)
      g log --format='%s' "origin/main..$rev" | jq -R . | jq -s . > ${runDir}/summary.json
      g diff --numstat origin/main "$rev" \
        | jq -R 'split("\t") | {add: (.[0] | tonumber? // null), del: (.[1] | tonumber? // null), path: .[2]}' \
        | jq -s . > ${runDir}/files.json
      g diff origin/main "$rev" | head -c 204800 | outfile patch.diff
      patchBytes=$(g diff origin/main "$rev" | wc -c)
      proposal() {  # proposal STATUS NEEDS_APPROVAL EXPIRES BUILD_SECS
        jq -n --arg rev "$rev" --arg short "$short" --arg base "$base" --arg status "$1" \
          --argjson needs "$2" --argjson expires "$3" --argjson built "$4" --argjson patchBytes "$patchBytes" \
          --arg link "https://github.com/delabere/wand/compare/$base...$rev" \
          --slurpfile summary ${runDir}/summary.json --slurpfile files ${runDir}/files.json \
          '{rev:$rev, short:$short, base:$base, status:$status, needsApproval:$needs, expires:$expires,
            buildSecs:$built, link:$link, summary:$summary[0], files:$files[0], patchBytes:$patchBytes}' | outfile proposal.json
      }
      proposal building false 0 0
      ev proposed ok

      tg "Brian proposed a change to the hub ($short). Building and testing it now…"
      log=$(mktemp)
      t0=$(date +%s)
      if ! path=$(as_hermes nix build --no-link --print-out-paths \
            "git+file://${repo}?rev=$rev#deploy-production" 2>"$log"); then
        proposal build-failed false 0 "$(( $(date +%s) - t0 ))"
        ev build fail "$(tail -c 1500 "$log")"
        tg "$(printf 'Brian%ss hub change %s failed to build or its tests failed, so nothing was deployed:\n\n%s' "'" "$short" "$(tail -c 1500 "$log")")"
        exit 0
      fi
      built=$(( $(date +%s) - t0 ))
      ev build ok "$built"
      g push -q -f origin "$rev:refs/heads/brian/proposed" || true

      echo "$rev" > ${runDir}/rev
      echo "$path" > ${runDir}/path
      echo $(( $(date +%s) + ${toString approveFor} )) > ${runDir}/expires
      proposal waiting true "$(cat ${runDir}/expires)" "$built"
      tg "$(printf 'Brian wants to deploy to the hub:\n%s\n\n%s\n\nApprove it in the Wand app (Brian tab).' \
        "$(g log --format='• %s' "origin/main..$rev")" "$(g diff --stat origin/main "$rev" | tail -15)")"
    '';
  };

  # From the Wand app, through the hub: the commit to deploy, reject or roll back.
  systemd.paths.hermes-hubdeploy-approve = {
    wantedBy = [ "multi-user.target" ];
    pathConfig.PathModified = [ "${outbox}/approve" "${outbox}/reject" "${outbox}/rollback" ];
  };
  systemd.services.hermes-hubdeploy-approve = {
    description = "Deploy, reject or roll back Brian's change to the wand hub, as the Wand app asked";
    path = tools;
    serviceConfig.Type = "oneshot";
    serviceConfig.TimeoutStartSec = "45min";
    script = common + ''
      take() { local f=${outbox}/$1; [ -s "$f" ] || return 1; tr -dc '0-9a-f' < "$f" | head -c 40; rm -f "$f"; }
      if asked=$(take approve); then
        if [ ! -s ${runDir}/rev ]; then ev cancelled ok "no hub deploy was waiting"; exit 0; fi
        rev=$(cat ${runDir}/rev); path=$(cat ${runDir}/path); expires=$(cat ${runDir}/expires)
        export EV_REV=$rev
        if [ "$asked" != "$rev" ]; then ev cancelled ok "the app approved a different commit"; exit 0; fi
        rm -f ${runDir}/*   # one attempt only
        if [ "$(date +%s)" -gt "$expires" ]; then ev cancelled ok "the approval came too late"; tg "A hub deploy approval came too late; nothing was deployed."; exit 0; fi
        ev approved ok "in the Wand app"
        tg "Approved in the Wand app. Deploying $(g rev-parse --short "$rev") to the hub…"
        apply "$rev" "$path" || true
      elif asked=$(take reject); then
        if [ -s ${runDir}/rev ] && [ "$asked" = "$(cat ${runDir}/rev)" ]; then
          export EV_REV=$asked
          rm -f ${runDir}/*
          ev rejected ok "in the Wand app"
          tg "Hub change rejected in the Wand app; nothing was deployed."
        fi
      elif asked=$(take rollback); then
        export EV_REV=$asked
        prev=$(jq -r --arg rev "$asked" 'select(.rev == $rev) | .prev' ${outbox}/previous.json 2>/dev/null || true)
        if [ -z "$prev" ] || ! full=$(g rev-parse --verify -q "$prev^{commit}"); then
          ev rollback fail "there's no earlier hub commit to go back to"; exit 0
        fi
        ev rollback start
        t0=$(date +%s)
        if path=$(as_hermes nix build --no-link --print-out-paths "git+file://${repo}?rev=$full#deploy-production" 2>/dev/null) \
            && deploy "$path" rollback; then
          ev rollback ok "$(( $(date +%s) - t0 ))"
          tg "Rolled the hub back from $(g rev-parse --short "$asked") to $prev, from the Wand app."
        else
          ev rollback fail "$(( $(date +%s) - t0 ))"
          tg "Rolling the hub back from the Wand app failed; check the hub's journal on brain."
        fi
      fi
    '';
  };
}
