# Monzo's `worktree` tool (Monzo Developer Tools) wired into herdr: `wt` creates
# a worktree for a Linear ticket or a typed name and opens it as a herdr
# workspace, removes one, and tidies stale ones on a daily launchd job.
# herd-sesh (prefix+o, users/modules/herdr.nix) calls it. Design notes:
# docs/herdr-work-plan.md, Phase 3.
{ pkgs
, config
, lib
, ...
}:
let
  mkOption = lib.mkOption;
  types = lib.types;

  cfg = config.tools.monzoWorktree;
  home = config.home.homeDirectory;

  repoPath = "${home}/${cfg.repo}";
  worktreesPath = "${home}/${cfg.worktreesDir}";
  tidyRoots = [ worktreesPath ] ++ map (d: "${home}/${d}") cfg.tidy.extraRoots;

  wt = pkgs.writeShellApplication {
    name = "wt";
    runtimeInputs = [ pkgs.herdr pkgs.jq pkgs.git pkgs.gh ];
    text = ''
      worktree=${lib.escapeShellArg cfg.command}
      project=${lib.escapeShellArg cfg.project}
      repo=${lib.escapeShellArg repoPath}
      worktrees=${lib.escapeShellArg worktreesPath}
      tidy_roots=(${lib.escapeShellArgs tidyRoots})
      min_age_days=${toString cfg.tidy.minAgeDays}
      idle_days=${toString cfg.tidy.idleDays}

      log() { printf '%s %s\n' "$(date '+%F %T')" "$*"; }

      # Keeps the popup open on failure so the error can be read.
      fail() {
        echo "wt: $*" >&2
        if [ -t 0 ]; then
          read -rsn1 -p "press any key to close" || true
        fi
        exit 1
      }

      # Worktree root for a path, or nothing when it isn't a checkout of $repo.
      project_toplevel() {
        local top common
        top=$(git -C "$1" rev-parse --show-toplevel 2>/dev/null) || return 0
        common=$(git -C "$top" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || return 0
        [ "$common" = "$repo/.git" ] && echo "$top"
        return 0
      }

      # Workspace id whose panes sit in the given worktree.
      workspace_for() {
        local id cwd
        while IFS=$'\t' read -r id cwd; do
          [ "$(project_toplevel "$cwd")" = "$1" ] && { echo "$id"; return 0; }
        done < <(herdr pane list 2>/dev/null | jq -r '.result.panes[] | [.workspace_id, .cwd] | @tsv')
        return 0
      }

      # Create (or reuse) worktree $1 and open it as a workspace labelled $2.
      open_worktree() {
        local name="$1" label="$2" tmp path ws
        tmp=$(mktemp)
        echo "worktree: $name"
        "$worktree" switch "$project" -c "$name" --tmp-output="$tmp" </dev/null \
          || fail "worktree switch failed"
        path=$(head -n1 "$tmp")
        rm -f "$tmp"
        [ -d "$path" ] || fail "worktree switch gave no path"
        ws=$(workspace_for "$path")
        if [ -n "$ws" ]; then
          herdr workspace focus "$ws" >/dev/null
        else
          herdr workspace create --cwd "$path" --label "$label" --focus >/dev/null
        fi
      }

      ticket() {
        local input="$1" id json branch title label ws
        if [[ "$input" =~ /issue/([A-Za-z]+-[0-9]+) ]]; then
          id="''${BASH_REMATCH[1]}"
        else
          id="$input"
        fi
        id=$(tr '[:lower:]' '[:upper:]' <<<"$id")

        ws=$(herdr workspace list | jq -r --arg id "$id" '
          .result.workspaces[] | select((.label | ascii_upcase) as $l
            | $l == $id or ($l | startswith($id + " "))) | .workspace_id' | head -n1)
        if [ -n "$ws" ]; then
          herdr workspace focus "$ws" >/dev/null
          return
        fi

        echo "linear: $id"
        json=$(linear-get "$id") || fail "linear-get $id failed: $json"
        branch=$(jq -r '."branch-name" // empty' <<<"$json")
        title=$(jq -r '.title // empty' <<<"$json")
        [ -n "$branch" ] || fail "no branch name for $id"

        label="$id $title"
        if [ "''${#label}" -gt 40 ]; then
          label="''${label:0:39}…"
        fi
        open_worktree "$branch" "$label"
      }

      new() {
        local name="$*" slug
        slug=$(tr '[:upper:]' '[:lower:]' <<<"$name" | tr -cs 'a-z0-9._-' '-' | sed 's/^-*//; s/-*$//')
        [ -n "$slug" ] || fail "type a name first"
        open_worktree "$slug" "$name"
      }

      # Remove the worktree behind a path. Monzo's tool handles its own
      # worktrees (disk images included); older ones go through git.
      remove_worktree() {
        local top="$1" force="''${2:-}"
        case "$top" in
          "$worktrees"/*) "$worktree" remove "$project" "$(basename "$top")" ''${force:+-f} </dev/null ;;
          *) git -C "$repo" worktree remove ''${force:+--force} "$top" ;;
        esac
      }

      # prefix+o ctrl+d: close the workspace, and remove its worktree when it
      # is one of $repo's (never the main checkout).
      rm_workspace() {
        local ws="$1" path="$2" top force=""
        top=$(project_toplevel "$path")
        if [ -z "$top" ] || [ "$top" = "$repo" ]; then
          herdr workspace close "$ws" >/dev/null 2>&1 || true
          return
        fi
        if [ -n "$(git -C "$top" status --porcelain)" ]; then
          echo "$(basename "$top") has changes that aren't committed:"
          git -C "$top" status --short | head -n 20
          read -rn1 -p "remove anyway and lose them? [y/N] " answer
          echo
          [ "$answer" = y ] || return 0
          force=1
        fi
        herdr workspace close "$ws" >/dev/null 2>&1 || true
        sleep 0.5
        remove_worktree "$top" "$force" || fail "could not remove $top"
      }

      in_tidy_roots() {
        local root
        for root in "''${tidy_roots[@]}"; do
          case "$1" in "$root"/*) return 0 ;; esac
        done
        return 1
      }

      # Daily: remove clean, unprotected worktrees that aren't open in herdr and
      # either merged or have sat untouched past the thresholds.
      tidy() {
        local dry_run=""
        [ "''${1:-}" = "--dry-run" ] && dry_run=1
        local now open_json name path branch class top gitdir index_mtime created commit
        local last idle age head oid reason
        local -A open=() merged=()
        local removed=()
        now=$(date +%s)

        if ! open_json=$(herdr pane list 2>/dev/null); then
          log "herdr isn't running, skipping (can't tell which worktrees are open)"
          return 0
        fi
        while IFS= read -r cwd; do
          top=$(project_toplevel "$cwd")
          [ -n "$top" ] && open["$top"]=1
        done < <(jq -r '.result.panes[].cwd' <<<"$open_json")

        local merged_tsv=""
        if ! merged_tsv=$(gh pr list --repo monzo/"$project" --author @me --state merged --limit 300 \
          --json headRefName,headRefOid --jq '.[] | [.headRefName, .headRefOid] | @tsv' 2>&1); then
          log "gh pr list failed, only idle worktrees will be removed: $merged_tsv"
          merged_tsv=""
        fi
        while IFS=$'\t' read -r branch oid; do
          [ -n "$branch" ] && merged["$branch"]="$oid"
        done <<<"$merged_tsv"

        while IFS=$'\t' read -r name path branch class; do
          in_tidy_roots "$path" || continue
          case "$class" in temporary) ;; *) continue ;; esac
          [ -d "$path" ] || { log "skip $path: missing (unmounted image?)"; continue; }
          [ -z "''${open["$path"]:-}" ] || continue

          # Read the index time before git status, which can rewrite the index.
          gitdir=$(git -C "$path" rev-parse --absolute-git-dir 2>/dev/null) || continue
          index_mtime=$(/usr/bin/stat -f %m "$gitdir/index" 2>/dev/null || echo 0)
          created=$(/usr/bin/stat -f %B "$gitdir")
          commit=$(git -C "$path" log -1 --format=%ct 2>/dev/null || echo 0)
          if [ -n "$(git -C "$path" status --porcelain 2>/dev/null)" ]; then
            continue
          fi

          last=$created
          [ "$commit" -gt "$last" ] && last=$commit
          [ "$index_mtime" -gt "$last" ] && last=$index_mtime
          idle=$(( (now - last) / 86400 ))
          age=$(( (now - created) / 86400 ))

          reason=""
          head=$(git -C "$path" rev-parse HEAD)
          oid="''${merged["$branch"]:-}"
          if [ -n "$branch" ] && [ -n "$oid" ] \
            && { [ "$head" = "$oid" ] || git -C "$path" merge-base --is-ancestor "$head" "$oid" 2>/dev/null; }; then
            reason="merged"
          elif [ "$age" -ge "$min_age_days" ] && [ "$idle" -ge "$idle_days" ]; then
            reason="idle ''${idle}d"
          fi
          [ -n "$reason" ] || continue

          if [ -n "$dry_run" ]; then
            log "would remove $path ($reason)"
          elif remove_worktree "$path"; then
            log "removed $path ($reason)"
            removed+=("$name")
          else
            log "could not remove $path ($reason)"
          fi
        done < <("$worktree" list "$project" </dev/null | awk -F '  +' '{
          b = $3; gsub(/^\[|\]$/, "", b); print $1 "\t" $2 "\t" b "\t" $4 }')

        if [ -n "$dry_run" ]; then
          return 0
        fi

        # git leaves the empty parent folders of nested (herd-wt style) worktrees
        local root
        for root in "''${tidy_roots[@]}"; do
          [ -d "$root" ] && [ "$root" != "$worktrees" ] && find "$root" -mindepth 1 -type d -empty -delete 2>/dev/null
        done
        git -C "$repo" worktree prune

        log "tidy done: removed ''${#removed[@]}"
        if [ "''${#removed[@]}" -gt 0 ]; then
          herdr notification show "Tidied ''${#removed[@]} worktree(s)" \
            --body "''${removed[*]}" --sound none >/dev/null 2>&1 || true
        fi
      }

      maintain() {
        tidy
        ${lib.optionalString cfg.imageWorktrees ''
          log "refreshing the $project image template"
          "$worktree" template "$project" </dev/null || log "worktree template failed"
        ''}
      }

      case "''${1:-}" in
        ticket) shift; ticket "$1" ;;
        new) shift; new "$@" ;;
        rm) shift; rm_workspace "$1" "$2" ;;
        tidy) shift; tidy "''${1:-}" ;;
        maintain) maintain ;;
        *)
          echo "usage: wt ticket <id-or-url> | new <name> | rm <workspace-id> <path> | tidy [--dry-run] | maintain" >&2
          exit 1
          ;;
      esac
    '';
  };
in
{
  options.tools.monzoWorktree = {
    enable = mkOption {
      type = types.bool;
      default = false;
      description = "Monzo's worktree tool: wt, prefix+o ticket/new flows, daily tidy";
    };

    command = mkOption {
      type = types.str;
      default = "/opt/monzo/Monzo Developer Tools.app/Contents/MacOS/worktree";
      description = "Monzo's worktree binary (absolute, so launchd jobs find it)";
    };

    project = mkOption {
      type = types.str;
      default = "wearedev";
      description = "Project new worktrees are made in";
    };

    repo = mkOption {
      type = types.str;
      default = "src/github.com/monzo/wearedev";
      description = "Main checkout, relative to the home directory";
    };

    worktreesDir = mkOption {
      type = types.str;
      default = "src/github.com/monzo/worktrees/wearedev";
      description = "Where the worktree tool puts new worktrees, relative to the home directory";
    };

    imageWorktrees = mkOption {
      type = types.bool;
      default = true;
      description = "Create worktrees in APFS disk images, refreshing the template daily";
    };

    tidy = {
      minAgeDays = mkOption {
        type = types.ints.unsigned;
        default = 7;
        description = "Idle worktrees younger than this are kept";
      };
      idleDays = mkOption {
        type = types.ints.unsigned;
        default = 7;
        description = "Days without a commit or git activity before a worktree counts as idle";
      };
      extraRoots = mkOption {
        type = types.listOf types.str;
        default = [ "projects/worktrees" ]; # herd-wt's
        description = "Other folders (relative to home) whose worktrees tidy may remove";
      };
    };

    package = mkOption {
      type = types.package;
      readOnly = true;
      internal = true;
      default = wt;
    };
  };

  config = lib.mkIf cfg.enable {
    home.packages = [ wt ];

    # The tool reads this; `worktree init` would write the same thing by hand.
    xdg.configFile."monzo/worktree.toml" = {
      force = true;
      text = ''
        # Managed by home-manager (users/modules/worktree.nix). Do not edit in place.
        [projects]

        [projects.${cfg.project}]
        default_branch = "master"
        path = "${repoPath}"
        worktrees_path = "${worktreesPath}"
        image_worktrees = ${lib.boolToString cfg.imageWorktrees}
      '';
    };

    # Disk-image worktrees are unmounted after a reboot. Mount them at login,
    # and again before herd starts a fresh herdr server in case herdr wins the
    # race, so restored workspaces land in real folders.
    launchd.agents.wt-attach = lib.mkIf cfg.imageWorktrees {
      enable = true;
      config = {
        ProgramArguments = [ cfg.command "attach" cfg.project ];
        RunAtLoad = true;
        StandardOutPath = "${home}/Library/Logs/wt-maintain.log";
        StandardErrorPath = "${home}/Library/Logs/wt-maintain.log";
      };
    };
    tools.herdr.preStart = lib.mkIf cfg.imageWorktrees ''
      ${lib.escapeShellArg cfg.command} attach ${lib.escapeShellArg cfg.project} >/dev/null 2>&1 || true
    '';

    launchd.agents.wt-maintain = {
      enable = true;
      config = {
        ProgramArguments = [ "${wt}/bin/wt" "maintain" ];
        StartCalendarInterval = [{ Hour = 9; Minute = 0; }];
        EnvironmentVariables.PATH = "${config.home.profileDirectory}/bin:/etc/profiles/per-user/${config.home.username}/bin:/usr/bin:/bin:/usr/sbin:/sbin";
        StandardOutPath = "${home}/Library/Logs/wt-maintain.log";
        StandardErrorPath = "${home}/Library/Logs/wt-maintain.log";
        LowPriorityIO = true;
        Nice = 10;
      };
    };
  };
}
