{ pkgs
, config
, ...
}:
let
  mkOption = pkgs.lib.mkOption;
  types = pkgs.lib.types;

  go_pkgs = with pkgs; [
    go
    gopls
  ];

  # No go here: Monzo's Munki installs and updates /usr/local/go, so work
  # builds use the same Go as Monzo's tooling and CI.
  go_work_pkgs = with pkgs; [
    gotest
    # goprotomocker
    gopls
  ];

in
{
  options = {
    languages.go.enable = mkOption {
      type = types.bool;
      default = false;
      description = "..."; # TODO:
    };
    languages.go.work = mkOption {
      type = types.bool;
      default = false;
      description = "..."; # TODO:
    };
  };

  config = {
    home.packages =
      if config.languages.go.enable && config.languages.go.work then
        go_work_pkgs
      else if config.languages.go.enable then
        go_pkgs
      else [ ];
  };
}
