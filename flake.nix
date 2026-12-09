{
  description = "Home Manager configuration of delabere";

  inputs = {
    nixpkgs.url = "nixpkgs/nixos-unstable";
    home-manager = {
      url = "github:nix-community/home-manager";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    brag = {
      url = "github:delabere/brag";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    goprotomocker = {
      url = "github:delabere/goprotomocker";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    workmux = {
      url = "github:raine/workmux";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    # vim-tmux-navigator for herdr: ctrl+hjkl across herdr panes and nvim splits
    # (users/modules/herdr.nix builds the C action and links the plugin)
    herdr-nvim-nav = {
      url = "github:aimdevlee/herdr-nvim-nav";
      flake = false;
    };
    # sesh for herdr: one picker over open workspaces, zoxide and project dirs
    herdr-navigator = {
      url = "github:thanhdat77/herdr-navigator/v0.3.6";
      flake = false;
    };
    flake-utils = {
      url = "github:numtide/flake-utils";
    };
    session-x = {
      url = "github:omerxx/tmux-sessionx";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    agenix = {
      url = "github:ryantm/agenix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    nixarr = {
      url = "github:rasmus-kirk/nixarr";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    darwin = {
      url = "github:LnL7/nix-darwin";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    # Linux VM on the Mac that builds x86_64-linux (brain) through Rosetta 2
    nix-rosetta-builder = {
      url = "github:cpick/nix-rosetta-builder";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    # Hermes Agent on brain (services/hermes.nix). Pinned to a release tag and
    # left on its own nixpkgs lock: upstream Nix support is best effort, so
    # build what they tested and bump the tag deliberately.
    hermes-agent.url = "github:NousResearch/hermes-agent/v0.23.4";
  };

  outputs =
    { nixpkgs
    , flake-utils
    , home-manager
    , brag
    , agenix
    , nixarr
    , darwin
    , ...
    } @ inputs:
    let
      # nix-darwin config for the Mac; `extra` adds the Linux builder variant
      mkMac = extra:
        darwin.lib.darwinSystem {
          system = "aarch64-darwin";
          specialArgs = { inherit inputs; };
          modules = [
            home-manager.darwinModules.home-manager
            ./darwin/common.nix
            {
              ids.gids.nixbld = 30000;
              system.stateVersion = 7;
              nix.settings.trusted-users = [ "root" "delabere" ];
              nix.settings.experimental-features = [ "nix-command" "flakes" ];
              # keep /nix/store from filling the disk: drop system generations
              # older than two weeks and collect garbage every Sunday at 03:00
              nix.gc = {
                automatic = true;
                interval = { Weekday = 0; Hour = 3; Minute = 0; };
                options = "--delete-older-than 14d";
              };
              nix.optimise.automatic = true;
              nixpkgs.config.allowUnfree = true;
              nixpkgs.overlays = [ (import ./overlay.nix inputs) ];
              users.users.delabere.home = "/Users/delabere";
              home-manager.useGlobalPkgs = true;
              home-manager.useUserPackages = true;
              home-manager.users.delabere = import ./users/delabere.nix;
              home-manager.extraSpecialArgs = { inherit inputs brag; profileName = "delabere"; };
            }
            {
              # Trying herdr as the main multiplexer on the Mac only; brain and
              # work stay on tmux until this has been lived with for a while.
              # Roll back by deleting this block.
              home-manager.users.delabere.tools.herdr = {
                enable = true;
                primary = true;
              };
            }
          ] ++ extra;
        };
    in
    flake-utils.lib.eachDefaultSystem
      (
        system:
        let
          pkgs = import nixpkgs {
            inherit system;
            overlays = [ (import ./overlay.nix inputs) ];
            config.allowUnfree = true;
          };
          mkHomeManagerConfig = module: name:
            home-manager.lib.homeManagerConfiguration {
              inherit pkgs;
              modules = [
                module
              ];

              extraSpecialArgs = {
                inherit inputs brag;
                profileName = name;
              };
            };
          homeConfigurations = {
            delabere = mkHomeManagerConfig ./users/delabere.nix "delabere";
            lakeview = mkHomeManagerConfig ./users/lakeview.nix "lakeview";
            work = mkHomeManagerConfig ./users/work.nix "work";
          };
        in
        {
          # `nix run .#switch.<name>` activates a home-manager config (see README).
          apps.switch =
            nixpkgs.lib.mapAttrs
              (
                name: config:
                  flake-utils.lib.mkApp {
                    drv = config.activationPackage;
                    exePath = "/activate";
                  }
              )
              homeConfigurations;

        }
      ) // {
        nixosConfigurations.nixos =
          nixpkgs.lib.nixosSystem {
            system = "x86_64-linux";
            modules = [
              ./machines/oracle-free/configuration.nix
              {
                nixpkgs.config.allowUnfree = true;
                nixpkgs.overlays = [ (import ./overlay.nix inputs) ];
              }
              home-manager.nixosModules.home-manager
              {
                home-manager.useGlobalPkgs = true;
                home-manager.useUserPackages = true;
                home-manager.users.delabere = import ./users/delabere.nix;
                home-manager.extraSpecialArgs = { inherit inputs brag; profileName = "delabere"; };
              }
            ];
          };

        nixosConfigurations.brain =
          nixpkgs.lib.nixosSystem {
            system = "x86_64-linux";
            specialArgs = { inherit inputs; };
            modules = [
              ./machines/brain/configuration.nix
              agenix.nixosModules.default
              nixarr.nixosModules.default
              inputs.hermes-agent.nixosModules.default
              {
                nixpkgs.config.allowUnfree = true;
                nixpkgs.overlays = [ (import ./overlay.nix inputs) ];
              }
              home-manager.nixosModules.home-manager
              {
                home-manager.useGlobalPkgs = true;
                home-manager.useUserPackages = true;
                home-manager.users.delabere = import ./users/delabere.nix;
                home-manager.extraSpecialArgs = { inherit inputs brag; profileName = "delabere"; };
              }
              {
                # herdr for phone access: SSH in over Tailscale and run `herdr`
                # (see docs/herdr-brain.md). tmux stays the default here.
                home-manager.users.delabere.tools.herdr.enable = true;
              }
              ({ pkgs, ... }:
                let
                  # The herdr phone app runs `herdr-core connect` over SSH. Its
                  # backend is a separate program from the herdr TUI (own
                  # terminals, not the TUI's workspaces). nixpkgs is behind, so
                  # this is the static upstream 0.1.23 build. To bump: take url
                  # and sha256 from https://releases.herdr.dev/core/latest.json
                  herdr-core = pkgs.stdenvNoCC.mkDerivation {
                    pname = "herdr-core";
                    version = "0.1.23";
                    src = pkgs.fetchurl {
                      url = "https://releases.herdr.dev/core/0.1.23/herdr-core-linux-x86_64.tar.gz";
                      sha256 = "c2779a183d8dae5183e08a3492b7fcb24e95d5da26386428365a884a9c02066d";
                    };
                    sourceRoot = ".";
                    dontFixup = true;
                    installPhase = ''
                      install -Dm755 herdr-core $out/bin/herdr-core
                      ln -s herdr-core $out/bin/hc
                    '';
                  };
                in
                {
                  # The app falls back to ~/.local/bin/herdr-core, since a
                  # non-interactive SSH session has no Nix profile on its PATH.
                  home-manager.users.delabere.home.packages = [ herdr-core ];
                  home-manager.users.delabere.home.file.".local/bin/herdr-core".source =
                    "${herdr-core}/bin/herdr-core";
                })
            ];
          };

        # The Rosetta builder rebuilds its own VM image. On a fresh Mac it needs
        # another Linux builder the first time: switch once with
        # `{ nix.linux-builder.enable = true; }` in place of the module below.
        darwinConfigurations.Mac = mkMac [
          ./darwin/mount-brain.nix
          inputs.nix-rosetta-builder.darwinModules.default
          {
            nix-rosetta-builder = {
              # boot the VM when a Linux build is queued, power it off when idle
              onDemand = true;
              onDemandLingerMinutes = 30;
              # the Mac has 10 cores / 16GB; leave it room while building
              cores = 8;
              memory = "8GiB";
              diskSize = "60GiB";
            };
          }
        ];

        # The work Mac (docs/nix-darwin-work-plan.md):
        #   sudo darwin-rebuild switch --flake ~/.dotfiles#work
        darwinConfigurations.work = darwin.lib.darwinSystem {
          system = "aarch64-darwin";
          specialArgs = { inherit inputs; };
          modules = [
            ./darwin/common.nix
            ./darwin/work.nix
            home-manager.darwinModules.home-manager
            {
              nixpkgs.config.allowUnfree = true;
              nixpkgs.overlays = [ (import ./overlay.nix inputs) ];
              home-manager.useGlobalPkgs = true;
              home-manager.useUserPackages = true;
              home-manager.users.jackrickards = import ./users/work.nix;
              home-manager.extraSpecialArgs = { inherit inputs brag; profileName = "work"; };
            }
          ];
        };
      };
}
