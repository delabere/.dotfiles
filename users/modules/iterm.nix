{ pkgs
, config
, lib
, ...
}:
let
  cfg = config.tools.iterm;

  # A fixed GUID, distinct from the hand-made "Jack" profile it is based on, so
  # both can exist side by side and the default can point at this one.
  guid = "6B1E2C5A-0D7F-4E8B-9A3C-4F2D1E0B7A61";

  base = builtins.fromJSON (builtins.readFile ../../iterm_profile.json);

  # iTerm's Claude Code integration turns a tab running `claude` into a
  # workgroup with a Chat/Diff/Code Review bar. Defining its triggers as
  # disabled keeps the bar away; the settings window can't do it here because
  # dynamic profiles are read-only.
  claudeTriggers = [
    {
      action = "iTermEnterWorkgroupTrigger";
      matchType = 113;
      parameter = "builtin.claudeCode";
      partial = false;
      eventParams.jobName = "claude";
      contentregex = "";
      regex = "";
      disabled = true;
    }
    {
      action = "iTermExitWorkgroupTrigger";
      matchType = 114;
      parameter = "";
      partial = false;
      eventParams = { jobName = "claude"; leaderOnly = true; };
      contentregex = "";
      regex = "";
      disabled = true;
    }
  ];

  profile = base // {
    Name = "Nix";
    Guid = guid;
    "Initial Text" = cfg.initialText;
    Triggers = claudeTriggers;
  } // cfg.overrides;
in
{
  options = {
    tools.iterm.enable = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Manage the default iTerm2 profile as a dynamic profile";
    };

    tools.iterm.initialText = lib.mkOption {
      type = lib.types.str;
      # herd rather than herdr: it runs tools.herdr.preStart before a fresh
      # server restores sessions, and warns when the server needs a restart.
      default = if config.tools.herdr.primary then "herd" else "tmux";
      description = "Text sent to each new session, normally the multiplexer to start";
    };

    tools.iterm.overrides = lib.mkOption {
      type = lib.types.attrsOf lib.types.anything;
      default = { };
      description = "Per-machine profile keys layered over iterm_profile.json";
    };
  };

  # Dynamic profiles are read-only in iTerm's settings window: change them here.
  # iterm_profile.json is an export of the profile, refreshed by hand.
  config = lib.mkIf (cfg.enable && pkgs.stdenv.hostPlatform.isDarwin) {
    home.file."Library/Application Support/iTerm2/DynamicProfiles/nix.json".text =
      builtins.toJSON { Profiles = [ profile ]; };

    targets.darwin.defaults."com.googlecode.iterm2"."Default Bookmark Guid" = guid;
  };
}
