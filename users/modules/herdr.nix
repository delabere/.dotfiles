{ pkgs
, config
, lib
, inputs
, ...
}:
let
  mkOption = lib.mkOption;
  types = lib.types;

  cfg = config.tools.herdr;

  tmuxBin = "${config.programs.tmux.package}/bin/tmux";
  herdrBin = "${pkgs.herdr}/bin/herdr";

  # herdr half of herdr-nvim-nav: a tiny C action that, on ctrl+hjkl, forwards
  # the chord to Neovim when it owns the focused pane and moves herdr's focus
  # otherwise (what vim-tmux-navigator does with `if -F "#{@pane-is-vim}"`).
  # `herdr plugin install` would compile it on the fly; building it here keeps
  # it pinned by flake.lock. The Neovim half lives in the nvim config.
  herdrNvimNav = pkgs.stdenv.mkDerivation {
    pname = "herdr-nvim-nav";
    version = "0.1.0-unstable";
    src = inputs.herdr-nvim-nav;
    buildPhase = ''
      runHook preBuild
      $CC -O2 -Wall -o herdr-nvim-nav herdr-nvim-nav.c
      runHook postBuild
    '';
    installPhase = ''
      runHook preInstall
      mkdir -p $out
      cp herdr-plugin.toml herdr-nvim-nav $out/
      runHook postInstall
    '';
  };

  # herdr-navigator: the sesh replacement on prefix+o. Its manifest runs
  # ./target/release/herdr-navigator, so the plugin dir mirrors that layout.
  herdrNavigator = pkgs.rustPlatform.buildRustPackage {
    pname = "herdr-navigator";
    version = "0.3.6";
    src = inputs.herdr-navigator;
    cargoLock.lockFile = "${inputs.herdr-navigator}/Cargo.lock";
    doCheck = false;
    postInstall = ''
      mkdir -p $out/plugin/target/release
      cp herdr-plugin.toml $out/plugin/
      ln -s $out/bin/herdr-navigator $out/plugin/target/release/herdr-navigator
    '';
  };

  # Navigator writes its pins and jump-back history next to this file, so only
  # the file is linked in; the directory stays writable.
  navigatorConfig = pkgs.writeText "herdr-navigator-config.toml" ''
    # Managed by home-manager (users/modules/herdr.nix). Do not edit in place.

    [picker]
    reuse_existing = true
    create_missing = true
    prefix_workspace_labels = false
    engine = "nucleo"
    source_order = ["workspace", "agent", "zoxide", "root", "session", "server", "project", "quick", "plugin"]
    source_priority_boost = 5
    agent_sort = "herdr"
    preview = true
    detailed_rows = true
    # Versions come from flake.lock, not GitHub release checks
    check_updates = false
    vim_mode = false

    [notifications]
    enabled = true
    audio = false

    [jump_back]
    enabled = true
    pin_previous = true

    [sources]
    open_workspaces = true
    agents = true
    zoxide = true
    roots = true
    sessions = true
    servers = true
    # Herdr Plus isn't installed
    herdr_plus_projects = false
    herdr_plus_quick_actions = false

    [theme]
    inherit_herdr = true

    # Project roots come from tools.herdr.projectRoots; zoxide covers everything
    # else, ~/.dotfiles included.
    ${lib.concatMapStrings (r: ''
    [[roots]]
    path = "~/${r.dir}"
    max_depth = ${toString r.depth}
    '') cfg.projectRoots}

    [sessions]
    local = true
  '';

  # Plugins built from flake inputs, registered with herdr on every switch.
  herdrPlugins = {
    herdr-nvim-nav = herdrNvimNav;
    herdr-navigator = "${herdrNavigator}/plugin";
  };

  worktreeRoot = "${config.home.homeDirectory}/${cfg.worktreeDir}";

  # Monzo worktree flows in herd-sesh (users/modules/worktree.nix), work only
  wtBin = lib.optionalString config.tools.monzoWorktree.enable
    "${config.tools.monzoWorktree.package}/bin/wt";

  # Hands the terminal over from tmux to herdr and back again.
  #
  # tmux's `detach-client -E` replaces the detaching client's process with the
  # given command, so herdr ends up owning the bare terminal. Chaining an
  # `attach-session` after it means tmux comes back when herdr exits. Because
  # tmux is detached while herdr runs, it is out of the keyboard path entirely
  # and never swallows herdr's prefix.
  herd = pkgs.writeShellScriptBin "herd" ''
    set -uo pipefail

    config="$HOME/.config/herdr/config.toml"
    stamp="$HOME/.config/herdr/.herd-config-stamp"
    current=$(readlink "$config" 2>/dev/null || echo plain)

    restart=0
    args=()
    for a in "$@"; do
      if [ "$a" = "--restart" ]; then restart=1; else args+=("$a"); fi
    done

    if [ "$restart" -eq 1 ]; then
      ${herdrBin} server stop >/dev/null 2>&1 || true
      for _ in 1 2 3 4 5 6 7 8 9 10; do
        ${herdrBin} status server 2>/dev/null | grep -q "status: running" || break
        sleep 0.2
      done
    fi

    if ${herdrBin} status server 2>/dev/null | grep -q "status: running"; then
      # Live reload only covers theme and UI settings. The prefix and keybindings
      # are bound when the server starts, so a stale server keeps serving the old
      # keymap however many times the config is reloaded.
      ${herdrBin} server reload-config >/dev/null 2>&1 || true
      if [ -f "$stamp" ] && [ "$(cat "$stamp")" != "$current" ]; then
        echo "herd: config changed since the server started." >&2
        echo "herd: prefix/keybinding changes need: herd --restart" >&2
      fi
    else
      # About to start a fresh server, which will read the current config.
      printf '%s\n' "$current" > "$stamp"
      ${cfg.preStart}
    fi

    if [ -z "''${TMUX:-}" ]; then
      exec ${herdrBin} ''${args[@]+"''${args[@]}"}
    fi

    session=$(${tmuxBin} display-message -p '#{session_id}')
    client=$(${tmuxBin} display-message -p '#{client_tty}')

    # Quote the launch command so the shell tmux spawns re-parses it correctly.
    launch=$(printf '%q ' ${herdrBin} ''${args[@]+"''${args[@]}"})

    # The session id is single-quoted so the spawned shell treats it literally
    # rather than expanding it as a positional parameter.
    exec ${tmuxBin} detach-client -t "$client" -E \
      "$launch; ${tmuxBin} attach-session -t '$session' || ${tmuxBin} attach-session"
  '';

  # sesh for herdr, on prefix+o: one fzf list of open workspaces (worktrees
  # marked ⎇), zoxide folders and repos under projectRoots, best match at the bottom
  # next to the prompt. Enter focuses an open workspace or creates one for the
  # folder. Runs in a centred herdr popup.
  herd-sesh = pkgs.writeShellApplication {
    name = "herd-sesh";
    runtimeInputs = [ pkgs.herdr pkgs.jq pkgs.fzf pkgs.zoxide pkgs.fd pkgs.findutils pkgs.coreutils ];
    text = ''
      self="$0"
      wt=${lib.escapeShellArg wtBin}
      # "dir depth" pairs from tools.herdr.projectRoots; depth is how far below
      # the root a repo can sit.
      project_roots=(${lib.concatMapStringsSep " " (r: ''"$HOME/"${lib.escapeShellArg "${r.dir} ${toString r.depth}"}'') cfg.projectRoots})
      log="''${XDG_CACHE_HOME:-$HOME/.cache}/herdr/herd-sesh.log"

      # Colours follow herdr's own theme: read [theme] name from herdr's
      # config and look its palette up in herdr-themes.json (copied from the
      # palettes herdr ships). "terminal" or anything unknown falls back to
      # the terminal's ANSI colours.
      reset=$'\033[0m'
      herdr_config="''${XDG_CONFIG_HOME:-$HOME/.config}/herdr/config.toml"
      theme=$(awk '/^\[/ { s = ($0 == "[theme]") } s && /^name[[:space:]]*=/ { gsub(/^[^"]*"|".*$/, ""); print; exit }' \
        "$herdr_config" 2>/dev/null || true)
      theme_key=$(printf '%s' "$theme" | tr -cd '[:alnum:]' | tr '[:upper:]' '[:lower:]')
      palette=$(jq -c --arg k "$theme_key" '(.aliases[$k] // empty) as $t | .themes[$t] // empty' \
        ${./herdr-themes.json} 2>/dev/null || true)
      hex2esc() { printf '\033[38;2;%d;%d;%dm' "0x''${1:1:2}" "0x''${1:3:2}" "0x''${1:5:2}"; }
      if [ -n "$palette" ]; then
        p() { jq -r --arg k "$1" '.[$k]' <<<"$palette"; }
        bg=$(p panel_bg); sel=$(p surface0); text=$(p text); sub=$(p subtext0)
        muted=$(p overlay0); accent=$(p mauve); mark=$(p blue); hl=$(p red)
        blue=$(hex2esc "$mark"); mauve=$(hex2esc "$accent"); dim=$(hex2esc "$muted")
        fzf_colors="bg:$bg,bg+:$sel,fg:$sub,fg+:$text,hl:$hl,hl+:$hl,header:$muted,info:$muted,prompt:$accent,pointer:$accent,marker:$mark,gutter:$bg"
      else
        blue=$'\033[34m'; mauve=$'\033[35m'; dim=$'\033[90m'
        fzf_colors="16,bg:-1,gutter:-1,hl:red,hl+:red,header:bright-black,info:bright-black,prompt:magenta,pointer:magenta,marker:blue"
      fi
      mkdir -p "$(dirname "$log")"

      # Shows $HOME as ~ (display only).
      tilde() {
        local t='~'
        case "$1" in "$HOME") echo "$t" ;; "$HOME"/*) echo "$t/''${1#"$HOME"/}" ;; *) echo "$1" ;; esac
      }

      # id, label, path, linked-worktree, repo, focused; separated by \x1f
      # because read collapses empty tab-separated fields.
      open_workspaces() {
        local ws panes
        if ! ws=$(herdr workspace list 2>>"$log"); then
          echo "$(date '+%F %T') herdr workspace list failed: $ws" >>"$log"
          return 0
        fi
        if ! panes=$(herdr pane list 2>>"$log") || ! jq -e .result.panes >/dev/null 2>&1 <<<"$panes"; then
          echo "$(date '+%F %T') herdr pane list failed: $panes" >>"$log"
          panes='{"result":{"panes":[]}}'
        fi
        jq -r --argjson panes "$panes" '
          .result.workspaces[] as $w
          | ($w.worktree.checkout_path
             // ([$panes.result.panes[] | select(.workspace_id == $w.workspace_id) | .cwd][0])
             // "") as $path
          | [$w.workspace_id, $w.label, $path,
             (($w.worktree.is_linked_worktree // false) | tostring),
             ($w.worktree.repo_name // ""), ($w.focused | tostring)]
          | join("\u001f")' <<<"$ws" 2>>"$log" \
          || echo "$(date '+%F %T') jq failed on: $ws" >>"$log"
      }

      # Rows are: display <tab> kind <tab> target <tab> path
      list() {
        local which="''${1:-all}"
        declare -A seen=()
        local id label path linked repo focused here root depth

        while IFS=$'\x1f' read -r id label path linked repo focused; do
          [ -n "$path" ] && seen["$path"]=1
          case "$which" in all | open) ;; *) continue ;; esac
          here=""
          [ "$focused" = true ] && here=" $dim(here)$reset"
          if [ "$linked" = true ]; then
            printf '%s⎇%s %s %s›%s %s%s\topen\t%s\t%s\n' "$mauve" "$reset" "$repo" "$dim" "$reset" "$label" "$here" "$id" "$path"
          else
            printf '%s●%s %s%s\topen\t%s\t%s\n' "$blue" "$reset" "$label" "$here" "$id" "$path"
          fi
        done < <(open_workspaces)

        dir_row() {
          [ -z "''${seen["$1"]:-}" ] || return 0
          seen["$1"]=1
          printf '%s○%s %s\tdir\t%s\t%s\n' "$dim" "$reset" "$(tilde "$1")" "$1" "$1"
        }
        case "$which" in all | zoxide)
          while IFS= read -r d; do dir_row "$d"; done < <(zoxide query -l 2>/dev/null) ;;
        esac
        case "$which" in all | projects)
          for root in "''${project_roots[@]}"; do
            depth="''${root##* }"; root="''${root% *}"
            [ -d "$root" ] || continue
            while IFS= read -r d; do dir_row "$d"; done < <(
              find "$root" -mindepth 2 -maxdepth "$((depth + 1))" -name .git -printf '%h\n' 2>/dev/null | sort)
          done ;;
        esac
        case "$which" in find)
          while IFS= read -r d; do dir_row "''${d%/}"; done < <(
            fd -H -d 2 -t d -E .Trash -E .git . "$HOME" 2>/dev/null) ;;
        esac
      }

      go() {
        case "$1" in
          open) herdr workspace focus "$2" >/dev/null ;;
          dir) herdr workspace create --cwd "$2" --label "$(basename "$2")" --focus >/dev/null ;;
        esac
      }

      # With wt, closing a worktree workspace also removes the worktree.
      close() {
        [ "$1" = open ] || return 0
        if [ -n "$wt" ]; then
          "$wt" rm "$2" "$3" || true
        else
          herdr workspace close "$2" >/dev/null 2>&1 || true
        fi
      }

      # Enter on a ticket ID or Linear URL makes (or reopens) its worktree;
      # anything else picks the highlighted row as usual.
      enter_action() {
        local q
        q=$(printf '%s' "$1" | tr -d '[:space:]')
        if [[ "$q" =~ ^[A-Za-z]{2,10}-[0-9]+$ || "$q" =~ linear\.app/.*/issue/[A-Za-z]+-[0-9]+ ]]; then
          printf 'become:%q ticket %q\n' "$wt" "$q"
        else
          echo accept
        fi
      }

      case "''${1:-pick}" in
        list) list "''${2:-all}" ;;
        go) go "$2" "$3" ;;
        close) close "$2" "$3" "$4" ;;
        enter-action) enter_action "$2" ;;
        pick)
          header='^a all  ^t open  ^g projects  ^x zoxide  ^f find  ^d close'
          close_bind="ctrl-d:execute-silent($self close {2} {3} {4})+reload($self list all)"
          wt_binds=()
          if [ -n "$wt" ]; then
            header+=$'\nticket ⏎ or name ^n: new worktree   ^d also removes the worktree'
            close_bind="ctrl-d:execute($self close {2} {3} {4})+reload($self list all)"
            wt_binds=(
              --bind "enter:transform($self enter-action {q})"
              --bind "ctrl-n:become($wt new {q})"
            )
          fi
          sel=$(list all | fzf --ansi --delimiter=$'\t' --with-nth=1 --nth=1 \
            --tiebreak=index --no-scrollbar --info=inline-right \
            --border=none --no-separator --prompt '❯ ' --pointer '▌' --gutter ' ' \
            --color "$fzf_colors" \
            --header "$header" \
            --bind 'tab:down,btab:up' \
            --bind "ctrl-a:change-prompt(❯ )+reload($self list all)" \
            --bind "ctrl-t:change-prompt(open ❯ )+reload($self list open)" \
            --bind "ctrl-g:change-prompt(projects ❯ )+reload($self list projects)" \
            --bind "ctrl-x:change-prompt(zoxide ❯ )+reload($self list zoxide)" \
            --bind "ctrl-f:change-prompt(find ❯ )+reload($self list find)" \
            --bind "$close_bind" \
            ''${wt_binds[@]+"''${wt_binds[@]}"}) || exit 0
          IFS=$'\t' read -r _ kind target _ <<<"$sel"
          go "$kind" "$target"
          ;;
      esac
    '';
  };

  # Creates a worktree-backed herdr workspace and starts the agent in it.
  # herdr has no declarative startup layout, so the agent is launched over the
  # socket API once the new workspace has focus.
  herd-wt = pkgs.writeShellScriptBin "herd-wt" ''
    set -euo pipefail

    branch="''${1:-}"
    if [ -z "$branch" ]; then
      printf 'branch: '
      read -r branch
    fi
    if [ -z "$branch" ]; then
      echo "herd-wt: no branch given" >&2
      exit 1
    fi

    base="''${HERD_BASE_BRANCH:-${cfg.baseBranch}}"

    # Resolve the primary checkout rather than the current one: --show-toplevel
    # returns the worktree path when run from inside a linked worktree, which
    # would nest new worktrees inside each other.
    root=$(dirname "$(${pkgs.git}/bin/git rev-parse --path-format=absolute --git-common-dir)")
    repo=$(basename "$root")

    # Reproduce the repo's path relative to $HOME inside the worktree, so Go
    # tooling that depends on the src/github.com/... layout keeps working.
    rel=''${root#"$HOME"/}
    path="${worktreeRoot}/$repo/$branch/$rel"

    # A branch that only exists on origin (someone else's PR) gets a local
    # tracking branch first: `herdr worktree create` checks out an existing
    # local branch instead of creating a new one from the base.
    if ! ${pkgs.git}/bin/git -C "$root" show-ref --verify --quiet "refs/heads/$branch"; then
      ${pkgs.git}/bin/git -C "$root" fetch --quiet origin "$branch" 2>/dev/null || true
      if ${pkgs.git}/bin/git -C "$root" show-ref --verify --quiet "refs/remotes/origin/$branch"; then
        ${pkgs.git}/bin/git -C "$root" branch --quiet --track "$branch" "origin/$branch"
      fi
    fi

    # --cwd pins the source repo to the primary checkout, so this works from
    # inside a worktree workspace too, unlike the built-in new_worktree dialog.
    ${herdrBin} worktree create \
      --cwd "$root" \
      --branch "$branch" \
      --base "$base" \
      --path "$path" \
      --label "$branch" \
      --focus >/dev/null

    pane=$(${herdrBin} pane list \
      | ${pkgs.jq}/bin/jq -r '.result.panes[] | select(.focused) | .pane_id' \
      | head -n1)

    if [ -z "$pane" ]; then
      echo "herd-wt: could not resolve the focused pane" >&2
      exit 1
    fi

    # Agent names are unique per server and reject characters like "/", so
    # name it after the branch with anything unusual turned into "-".
    name="''${branch//[^A-Za-z0-9_-]/-}"
    exec ${herdrBin} agent start "$name" --kind ${cfg.agent} --pane "$pane"
  '';
in
{
  options = {
    tools.herdr.enable = mkOption {
      type = types.bool;
      default = false;
      description = "herdr agent multiplexer, launched from tmux via the herd wrapper";
    };

    tools.herdr.primary = mkOption {
      type = types.bool;
      default = false;
      description = "herdr replaces tmux: tmux is switched off and the terminal opens herdr";
    };

    tools.herdr.agent = mkOption {
      type = types.str;
      default = "claude";
      description = "Agent kind started in new worktree workspaces by herd-wt";
    };

    tools.herdr.baseBranch = mkOption {
      type = types.str;
      default = "master";
      description = "Default base ref for worktrees created by herd-wt";
    };

    tools.herdr.worktreeDir = mkOption {
      type = types.str;
      default = "projects/worktrees/herdr";
      description = "Worktree root, relative to the home directory";
    };

    tools.herdr.projectRoots = mkOption {
      type = types.listOf (types.submodule {
        options = {
          dir = mkOption {
            type = types.str;
            description = "Directory relative to the home directory";
          };
          depth = mkOption {
            type = types.ints.positive;
            description = "How many levels below dir a repository can sit";
          };
        };
      });
      default = [{ dir = "src"; depth = 2; }];
      description = "Where herd-sesh and herdr-navigator look for repositories";
    };

    tools.herdr.preStart = mkOption {
      type = types.lines;
      default = "";
      description = "Shell run by herd just before it starts a fresh herdr server (which restores sessions)";
    };

    tools.herdr.tmuxKey = mkOption {
      type = types.str;
      default = "H";
      description = "tmux prefix key that hands the terminal over to herdr";
    };
  };

  config = lib.mkIf cfg.enable {
    home.packages = [
      pkgs.herdr
      herd
      herd-wt
      herd-sesh
    ];

    # Trial: herdr is the multiplexer, tmux is gone. Undo by dropping `primary`.
    programs.tmux.enable = lib.mkIf cfg.primary (lib.mkForce false);

    # Starship's add_newline puts a blank line above every prompt, including
    # the first one in a new pane, which leaves a gap under herdr's pane
    # border. Print the gap ourselves instead: before every prompt except the
    # first in a shell (and the first after `clear`).
    programs.starship.settings.add_newline = lib.mkIf cfg.primary false;
    programs.zsh.initContent = lib.mkIf cfg.primary (lib.mkAfter ''
      _prompt_gap_skip=1
      _prompt_gap() { if (( _prompt_gap_skip )); then _prompt_gap_skip=0; else print; fi }
      precmd_functions=(_prompt_gap $precmd_functions)
      clear() { command clear "$@"; _prompt_gap_skip=1; }
    '');

    programs.tmux.extraConfig = lib.mkIf (!cfg.primary) (lib.mkAfter ''
      # Hand the terminal over to herdr; tmux reattaches when herdr exits.
      bind ${cfg.tmuxKey} run-shell -b "${herd}/bin/herd"
    '');

    # Register the plugins from the store. Relinked on every switch so a bumped
    # flake input is picked up; a running server needs `herd --restart`.
    home.activation.herdrPlugins = lib.hm.dag.entryAfter [ "writeBoundary" ] (
      lib.concatStrings (lib.mapAttrsToList
        (id: dir: ''
          run ${herdrBin} plugin unlink ${id} >/dev/null 2>&1 || true
          if ! run ${herdrBin} plugin link ${dir} </dev/null >/dev/null 2>&1; then
            echo "herdr: could not link ${id}; try: herdr plugin link ${dir}" >&2
          fi
        '')
        herdrPlugins)
      + ''
        # Ask herdr where the navigator's config lives rather than assuming.
        if navdir=$(${herdrBin} plugin config-dir herdr-navigator 2>/dev/null) && [ -n "$navdir" ]; then
          run mkdir -p "$navdir"
          run ln -sfn ${navigatorConfig} "$navdir/config.toml"
        else
          echo "herdr: could not find herdr-navigator's config dir" >&2
        fi
      ''
    );

    xdg.configFile."herdr/config.toml".text = ''
      # Managed by home-manager (users/modules/herdr.nix). Do not edit in place.
      # Theme/UI changes: switch && herdr server reload-config
      # Prefix/keybinding changes: switch && herd --restart

      # Skip first-run setup. herdr would write this itself, but the file is
      # read-only (it lives in the Nix store).
      onboarding = false

      [theme]
      # herd-sesh (prefix+o) picks up whatever is set here.
      # catppuccin, terminal, tokyo-night, dracula, nord, gruvbox, one-dark,
      # solarized, kanagawa, rose-pine, vesper (plus their light variants)
      name = "catppuccin"

      [worktrees]
      directory = "~/${cfg.worktreeDir}"

      [session]
      resume_agents_on_restore = true

      [ui]
      # prefix+b hides the sidebar completely instead of a narrow strip
      sidebar_collapsed_mode = "hidden"
      hide_tab_bar_when_single_tab = true
      show_agent_labels_on_pane_borders = true

      [ui.toast]
      delivery = "herdr"

      # Laid out to feel like the tmux config in core.nix. Anything not set here
      # keeps herdr's default (prefix+? lists them all).
      [keys]
      # Both tmux prefixes: ctrl+a on the laptop keyboard, ctrl+b on the split
      # keyboard where ctrl and a share a key.
      prefix = ["ctrl+a", "ctrl+b"]

      # Splits, as in tmux: v side by side, x stacked.
      split_vertical = "prefix+v"
      split_horizontal = "prefix+x"

      # tmux: prefix+m zooms, prefix+d detaches.
      zoom = "prefix+m"
      detach = "prefix+d"

      # tmux resized with a repeatable prefix+hjkl. herdr's equivalent is resize
      # mode: prefix+r, then hjkl as often as needed, esc to leave.
      resize_mode = "prefix+r"

      # Pane movement is ctrl+hjkl via herdr-nvim-nav (bottom of this file);
      # herdr's defaults prefix+hjkl still move focus as a fallback.

      # New tab moves off prefix+c, which is left unbound as in tmux (it kept
      # nuking the layout by accident there).
      new_tab = "prefix+t"

      # Closing things sits on shift so it is hard to hit by accident.
      close_pane = "prefix+shift+x"
      close_tab = "prefix+shift+q"
      close_workspace = "prefix+shift+d"

      # Workspace navigation (prefix+w, the sidebar's keyboard mode): j/k walk
      # the workspace list like any vim list. Panes are on ctrl+hjkl anyway, so
      # the mode's own pane up/down moves to shift.
      navigate_workspace_up = ["k", "up"]
      navigate_workspace_down = ["j", "down"]
      navigate_pane_up = "shift+k"
      navigate_pane_down = "shift+j"

      # Workspaces replace tmux sessions. prefix+o (herd-sesh, below) is the
      # sesh picker; prefix+w walks the workspace list, prefix+g jumps to any
      # pane or agent.
      new_workspace = "prefix+shift+e"

      # Moved off prefix+o, which is herd-sesh.
      open_notification_target = "prefix+a"

      # Worktree workspaces are the workmux replacement. open_worktree adopts
      # worktrees that already exist on disk, including workmux's.
      new_worktree = "prefix+shift+g"
      open_worktree = "prefix+shift+o"

      # alt chords are avoided throughout: they are terminal-dependent and this
      # terminal is known to mis-deliver them as a lone escape.

      # Create a worktree workspace with the agent already running in it.
      [[keys.command]]
      key = "prefix+shift+n"
      type = "pane"
      command = "${herd-wt}/bin/herd-wt"

      [[keys.command]]
      key = "prefix+f"
      type = "popup"
      command = "${pkgs.lazygit}/bin/lazygit"
      width = "90%"
      height = "90%"

      # sesh for herdr (herd-sesh): one fzf list of open workspaces, worktrees,
      # zoxide and ~/src, centred like sesh's popup. Enter on a folder reuses
      # its workspace or creates one.
      [[keys.command]]
      key = "prefix+o"
      type = "popup"
      command = "${herd-sesh}/bin/herd-sesh"
      width = "60%"
      height = "60%"

      # tmux's prefix+L: back to the previous workspace.
      [[keys.command]]
      key = "prefix+shift+b"
      type = "plugin_action"
      command = "herdr-navigator.jump-back"

      # vim-tmux-navigator for herdr. Neovim needs the herdr-nvim-nav plugin
      # (nvim/.config/nvim/lua/plugins/small_plugins.lua) for the other half.
      [[keys.command]]
      key = "ctrl+h"
      type = "plugin_action"
      command = "herdr-nvim-nav.left"

      [[keys.command]]
      key = "ctrl+j"
      type = "plugin_action"
      command = "herdr-nvim-nav.down"

      [[keys.command]]
      key = "ctrl+k"
      type = "plugin_action"
      command = "herdr-nvim-nav.up"

      [[keys.command]]
      key = "ctrl+l"
      type = "plugin_action"
      command = "herdr-nvim-nav.right"
    '';
  };
}
