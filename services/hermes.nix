{ config, lib, pkgs, ... }:

# Hermes Agent (https://github.com/NousResearch/hermes-agent) - "Brian", Jack's
# assistant. Jack talks to him from the wand app and the stick, through the API
# server (wand-hub is its one client); Telegram is switched off below. The
# module comes from the hermes-agent
# flake input (pinned to a release tag in flake.nix: Nix support upstream is
# "best effort", so upgrade by bumping the tag deliberately).
#
# Runs as the `hermes` system user (no sudo, not in the docker group). All
# state lives in /var/lib/hermes: .hermes/ holds config.yaml (generated from
# `settings` below, deep-merged so runtime `hermes config set` changes to other
# keys survive), .env (rebuilt from the agenix secret on every activation),
# state.db (sessions), memories/, skills/, cron/ and OAuth tokens.
#
# Secrets (secrets/hermes-env.age, edit with `agenix -e hermes-env.age` from
# secrets/):
#   OPENROUTER_API_KEY=...
#   TELEGRAM_BOT_TOKEN=...
#   TELEGRAM_ALLOWED_USERS=<your numeric Telegram user id>
#
# Telegram uses long polling, so no domain, Caddy vhost or open port is needed.
#
# CLI on brain (shares state with the service):
#   sudo -u hermes hermes ...        e.g. `hermes mcp login notion`
#   journalctl -u hermes-agent -f

let
  # `python`/`python3` pointing at the venv the hermes package runs on.
  hermesPython = pkgs.runCommand "hermes-python" { } ''
    venv=$(grep -oE '/nix/store/[a-z0-9]+-hermes-agent-env' \
      ${config.services.hermes-agent.package}/bin/hermes | head -1)
    [ -x "$venv/bin/python3" ] || { echo "hermes venv not found" >&2; exit 1; }
    mkdir -p $out/bin
    ln -s "$venv/bin/python3" $out/bin/python3
    ln -s "$venv/bin/python3" $out/bin/python
  '';

  # Outlook/Hotmail via Microsoft Graph (Softeria ms-365-mcp-server, pinned;
  # npx caches it under the hermes user's ~/.npm). Personal-account mode,
  # `consumers` authority (refresh tokens from `common` stop working), token
  # cache as files under /var/lib/hermes/ms365 (backed up). One-time login:
  #   sudo -u hermes -E ms365-mcp --login     (device code at microsoft.com/devicelogin)
  ms365Mcp = pkgs.writeShellScriptBin "ms365-mcp" ''
    export MS365_MCP_TENANT_ID=consumers
    export MS365_MCP_USE_KEYTAR=0
    export MS365_MCP_TOKEN_CACHE_PATH=/var/lib/hermes/ms365/token-cache.json
    export MS365_MCP_SELECTED_ACCOUNT_PATH=/var/lib/hermes/ms365/selected-account.json
    export PATH=${pkgs.nodejs}/bin:$PATH
    exec npx -y @softeria/ms-365-mcp-server@0.193.0 --preset outlook --read-only "$@"
  '';

  # Real OpenRouter spend for the `spend` skill (the key stays out of the
  # agent's terminal env; this reads it from Hermes's own .env).
  openrouterSpend = pkgs.writeShellApplication {
    name = "openrouter-spend";
    runtimeInputs = [ pkgs.curl pkgs.jq pkgs.gnugrep pkgs.coreutils ];
    text = ''
      key=$(grep '^OPENROUTER_API_KEY=' "''${HERMES_HOME:-/var/lib/hermes/.hermes}/.env" | cut -d= -f2-)
      auth="Authorization: Bearer $key"
      jq -n --argjson key "$(curl -fsS https://openrouter.ai/api/v1/key -H "$auth" | jq .data)" \
            --argjson credits "$(curl -fsS https://openrouter.ai/api/v1/credits -H "$auth" | jq .data)" \
        '{key: ($key | {label, usage, usage_daily, usage_weekly, usage_monthly, limit, limit_remaining, limit_reset}),
          credits: ($credits + {left: ($credits.total_credits - $credits.total_usage)})}'
    '';
  };

  # Stickers, message effects and dice for Brian's personality skill.
  telegramFx = pkgs.writeShellApplication {
    name = "telegram-fx";
    runtimeInputs = [ pkgs.curl pkgs.jq pkgs.gnugrep pkgs.coreutils ];
    text = ''
      STICKER_DIR=${./hermes/mascot/stickers}
    '' + builtins.readFile ./hermes/telegram-fx.sh;
  };
in
{
  systemd.tmpfiles.rules = [ "d /var/lib/hermes/ms365 0700 hermes hermes -" ];

  age.secrets.hermes-env = {
    file = ./../secrets/hermes-env.age;
    owner = config.services.hermes-agent.user;
  };

  # The wand's speech-to-text: Hermes's dashboard serves /api/audio/transcribe,
  # which runs the same Whisper setup (`stt` below) as Telegram voice notes.
  # Loopback only and never proxied; wand-hub authenticates with this fixed
  # session token (also in the wand repo's hub-env.age).
  age.secrets.wand-dashboard-token = {
    file = ./../secrets/wand-dashboard-token.age;
    owner = config.services.hermes-agent.user;
  };
  systemd.services.hermes-dashboard = {
    description = "Hermes dashboard (wand speech-to-text), loopback only";
    after = [ "hermes-agent.service" ];
    wantedBy = [ "multi-user.target" ];
    inherit (config.systemd.services.hermes-agent) path;
    # Hermes's own environment (HERMES_HOME, HOME, TZDIR…); PATH comes from `path`.
    environment = builtins.removeAttrs config.systemd.services.hermes-agent.environment [ "PATH" ] // {
      HERMES_DASHBOARD_SESSION_TOKEN = "file:${config.age.secrets.wand-dashboard-token.path}";
    };
    serviceConfig = {
      User = config.services.hermes-agent.user;
      Group = config.services.hermes-agent.group;
      WorkingDirectory = "/var/lib/hermes";
      ExecStart = "${config.services.hermes-agent.package}/bin/hermes dashboard --host 127.0.0.1 --port 9119 --skip-build --no-open";
      Restart = "always";
      RestartSec = 5;
      ProtectSystem = "strict";
      ReadWritePaths = [ "/var/lib/hermes" ];
    };
  };

  # Bundled skills are copied out of the Nix store read-only, so the agent's
  # self-improvement (skill_manage patching a bundled skill) fails with EACCES.
  # Make the copies writable before each start; personal/ (root-owned, from
  # hermesHomeFiles) stays read-only on purpose.
  systemd.services.hermes-skills-writable = {
    description = "Make Hermes's bundled skill copies writable";
    before = [ "hermes-agent.service" ];
    requiredBy = [ "hermes-agent.service" ];
    serviceConfig.Type = "oneshot";
    script = ''
      d=/var/lib/hermes/.hermes/skills
      [ -d "$d" ] || exit 0
      find "$d" -mindepth 1 -path "$d/personal" -prune -o -user hermes -print0 \
        | xargs -0r chmod u+w,g+w
    '';
  };

  # The gateway reads config.yaml once, at startup. A deploy that changes the
  # settings would otherwise sit unused until something restarted it by hand
  # (that's how a "Telegram off" change can look like it did nothing), so
  # restart it whenever the generated config changes.
  systemd.services.hermes-agent.restartTriggers = [ "/var/lib/hermes/.hermes/config.yaml" ];

  services.hermes-agent = {
    enable = true;
    addToSystemPackages = true;
    environmentFiles = [ config.age.secrets.hermes-env.path ];
    # Only used when Telegram is switched back on (platforms.telegram.enabled
    # below): the gateway's home channel. (`/sethome` writes this to .env,
    # which activation rewrites.)
    environment.TELEGRAM_HOME_CHANNEL = "6212723587";
    # The wand (~/src/wand) talks to Brian through the API server, on loopback
    # only; wand-hub is its one client. API_SERVER_KEY is in hermes-env.age
    # (and the wand repo's hub-env.age).
    environment.API_SERVER_HOST = "127.0.0.1";
    environment.API_SERVER_PORT = "8642";

    # SOUL.md plus every file under ./hermes/skills/ (installed as
    # skills/personal/...), so a new skill is just a new folder there. Changes
    # confined to these files are auto-deployed by hermes-selfdeploy.nix.
    hermesHomeFiles =
      let
        skillsDir = ./hermes/skills;
        skillFiles = lib.filesystem.listFilesRecursive skillsDir;
        rel = f: lib.removePrefix "${toString skillsDir}/" (toString f);
      in
      { "SOUL.md" = ./hermes/SOUL.md; }
      // lib.listToAttrs (map (f: lib.nameValuePair "skills/personal/${rel f}" f) skillFiles);

    # The google-workspace skill (Gmail, Calendar, Drive, Docs, Sheets) prefers
    # the gws CLI and points it at Hermes's own google_token.json; its Python
    # fallback libraries are already in the default package.
    # Skill scripts (google_api.py, setup.py) run via the terminal tool and
    # import Hermes's own modules, so `python3` must be Hermes's sealed venv.
    # claude: the bundled claude-code skill delegates coding jobs to Claude
    # Code, signed in with Jack's subscription (CLAUDE_CODE_OAUTH_TOKEN, a
    # 1-year `claude setup-token` token in hermes-env.age; renew by Nov 2027).
    extraPackages = [ pkgs.gws hermesPython pkgs.claude-code pkgs.git ms365Mcp openrouterSpend telegramFx ];

    # Official vendor-hosted MCP servers (OAuth with dynamic client
    # registration; tokens land in .hermes/mcp-tokens/, which restic covers).
    # Log in once from the Mac, tunnelling the callback port:
    #   ssh -L 27891:127.0.0.1:27891 brain \
    #     sudo -u hermes -E hermes mcp login notion     (27892 for todoist)
    # then open the printed URL in the Mac's browser and approve.
    mcpServers = {
      notion = {
        url = "https://mcp.notion.com/mcp";
        auth = "oauth";
      };
      todoist = {
        url = "https://ai.todoist.net/mcp";
        auth = "oauth";
        # search/fetch duplicate the find-* tools; templates are niche
        tools.exclude = [ "search" "fetch" "export-project-template" "import-project-template" ];
      };
      # Hotmail mail + calendar (read-only for now); see ms365Mcp above.
      outlook = {
        command = "${ms365Mcp}/bin/ms365-mcp";
        timeout = 60;
      };
      # Home Assistant on this host via ha-mcp (states, history, statistics,
      # service calls). Token: long-lived token "hermes-brain" on Jack's HA
      # user, in hermes-env.age; Hermes substitutes ${...} at connect time.
      homeassistant = {
        command = "${pkgs.ha-mcp}/bin/ha-mcp";
        env = {
          HOMEASSISTANT_URL = "http://127.0.0.1:8123";
          HOMEASSISTANT_TOKEN = "\${HOMEASSISTANT_TOKEN}";
        };
        # Read and control only. HA's config is code in this repo
        # (services/home-assistant/), so no tools that edit automations,
        # dashboards, devices, zones, or that restart/update/back up HA.
        # (ha_call_service can still call any service, which is the point.)
        tools.include = [
          # reading
          "ha_get_overview" "ha_search" "ha_get_state" "ha_get_entity"
          "ha_get_device" "ha_list_floors_areas" "ha_get_history"
          "ha_eval_template" "ha_get_camera_image" "ha_get_zone"
          "ha_config_get_calendar_events" "ha_get_todo"
          "ha_config_get_automation" "ha_config_get_scene" "ha_config_get_script"
          "ha_config_list_helpers" "ha_config_list_groups"
          "ha_get_automation_traces" "ha_get_logs" "ha_get_system_health"
          "ha_get_skill_guide"
          # controlling (lights, heating, scenes, scripts, helpers...)
          "ha_list_services" "ha_call_service" "ha_bulk_control"
          "ha_get_operation_status"
        ];
      };
    };

    settings = {
      # One OpenRouter balance for every model; switch from Telegram with /model.
      model = {
        provider = "openrouter";
        # DeepSeek V4.1 Flash: accurate in our side-by-side tests (Nov 2026) at
        # ~1/40 of Sonnet 5.5's price. `/model` switches up for hard jobs.
        default = "deepseek/deepseek-v4.1-flash";
      };

      timezone = config.time.timeZone;

      # The browser (browser_exec) is brain's own Chromium: Hermes can't
      # download its own on NixOS, so without this Brian had no browser and
      # screenshotted pages through thum.io. When to use which: the browsing
      # skill (public research there; anything private, internal or
      # long-running here). No Browser Use cloud key is set, so it's local only.
      browser.executable_path = "${pkgs.chromium}/bin/chromium";

      # Hermes refuses to send files from under /var/lib (a guard for system
      # dirs), which on NixOS is where its whole home lives, so every image or
      # document it made was silently dropped. Allow its working folders
      # (the gateway reads this key, not HERMES_MEDIA_ALLOW_DIRS). Credential
      # files (.env, ~/.ssh, tokens) stay blocked regardless.
      gateway.media_delivery_allow_dirs = [
        "/var/lib/hermes/workspace"
        "/var/lib/hermes/.hermes/cache/scratch"
        "/var/lib/hermes/dotfiles"
      ];

      # Self-fix (services/hermes-selfdeploy.nix): pushing and switching brain
      # happen only in the root deploy service after Jack's code, never from
      # the agent's own terminal, even if a command is approved.
      approvals.deny = [
        "*git push*"
        "*nixos-rebuild*"
        "*switch-to-configuration*"
        "*nix-env*--set*"
      ];

      # Secrets are stripped from terminal commands unless listed here;
      # Claude Code needs its token.
      terminal.env_passthrough = [ "CLAUDE_CODE_OAUTH_TOKEN" ];

      # Fixed OAuth callback ports so the login can be tunnelled over SSH.
      mcp_servers = {
        notion.oauth = { redirect_host = "localhost"; redirect_port = 27891; };
        todoist.oauth = { redirect_host = "localhost"; redirect_port = 27892; };
      };

      # Side jobs (compaction summaries, titles, the every-10-turns memory
      # review, risky-command approval checks) go to a cheap model.
      auxiliary =
        let cheap = { provider = "openrouter"; model = "deepseek/deepseek-v4.1-flash"; };
        in {
          compression = cheap;
          title_generation = cheap;
          background_review = cheap;
          approval = cheap;
          voice_chat = cheap;
        };

      # If the main model errors or is rate-limited, carry on with this.
      # GPT-6 Luna: as cheap as DeepSeek and as accurate in our tests, from a
      # different model family in case DeepSeek is down or rate-limited.
      fallback_providers = [
        { provider = "openrouter"; model = "openai/gpt-6-luna"; }
      ];

      # Voice replies: free Microsoft Edge voices, British. Whether a chat gets
      # voice notes back is per chat: `/voice on` (only after a voice note) or
      # `/voice tts` (always); Hermes keeps that in gateway_voice_mode.json.
      tts = {
        provider = "edge";
        edge.voice = "en-GB-RyanNeural";
      };

      # Voice notes are transcribed on brain (faster-whisper), privately.
      stt = {
        provider = "local";
        # Echo each voice note's transcript back (🎙️) while checking Whisper's accuracy.
        echo_transcripts = true;
        # small.en: English-only Whisper small (~0.5 GB), several times faster
        # than turbo on brain's CPU; the 🎙️ echo shows if it mishears. Back to
        # "turbo" if accuracy isn't good enough (or for non-English notes).
        # Freed after 10 idle minutes since brain is short on RAM.
        local.model = "small.en";
        local.unload_after_idle_seconds = 600;
      };

      # Telegram is switched off: Jack talks to Brian in the wand app, and the
      # hub already brings every scheduled run and alert into it, so the bot
      # was only a duplicate. The credentials stay in .env and the settings
      # below stay here, so turning it back on is this one line (an explicit
      # `enabled: false` beats credentials found in the environment).
      platforms.telegram.enabled = false;

      # Telegram: stream replies as they're written, 👀/✅/❌ reactions while
      # working, and keep the model's reasoning out of the chat. (Kept for
      # when Telegram is switched back on.)
      streaming.enabled = true;
      telegram.reactions = true;
      display = {
        show_reasoning = false;
        # On Telegram, just the answer: no "🔧 tool…" progress bubbles or
        # "let me check…" interim messages (the 👀 reaction shows it's working).
        platforms.telegram = {
          show_reasoning = false;
          tool_progress = "off";
          interim_assistant_messages = false;
        };
      };

      # Cost is driven by how much chat history rides along on every call (the
      # fixed prompt is only ~13.5k tokens). Keep the long Telegram chat small:
      # - compact (summarise) at 150k tokens instead of near the 1M window
      #   (cheap on DeepSeek; 50k compacted mid-task too often),
      # - drop bulky old tool output (emails, HA dumps) past 100k, no LLM needed,
      # - after 30 idle minutes compact before replying (the prompt cache has
      #   gone cold by then anyway, so it costs nothing extra).
      compression = {
        enabled = true;
        threshold_tokens = 150000;
        proactive_prune_tokens = 100000;
        idle_compact_after_seconds = 1800;
      };

      # Built-in memory only (MEMORY.md + USER.md); no external providers.
      memory = {
        memory_enabled = true;
        user_profile_enabled = true;
      };

      # state.db otherwise grows forever.
      sessions = {
        auto_prune = true;
        retention_days = 365;
      };
    };
  };
}
