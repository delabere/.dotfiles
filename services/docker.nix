{ config, pkgs, ... }: {

  # In /etc/nixos/configuration.nix
  virtualisation.docker = {
    enable = true;

    # Rootless daemon for delabere; setSocketVariable points DOCKER_HOST at the user socket.
    rootless = {
      enable = true;
      setSocketVariable = true;
    };
  };

  virtualisation.oci-containers.backend = "docker";

  # Optional: Add your user to the "docker" group to run docker without sudo
  users.users.delabere.extraGroups = [ "docker" ];

  users.users.delabere.linger = true;

}
