{ config, pkgs, ... }:
{
  services.caddy = {
    enable = true;
    virtualHosts."www.delabere.com".extraConfig = ''
      reverse_proxy 127.0.0.1:3002
    '';
    virtualHosts."delabere.com".extraConfig = ''
      reverse_proxy 127.0.0.1:3002
    '';
    virtualHosts."wubalubadubdub.delabere.com".extraConfig = ''
      respond "Hello, world wubalubadubdub!!"
    '';
    virtualHosts."breathe.delabere.com".extraConfig = ''
      reverse_proxy 127.0.0.1:3001
    '';
    virtualHosts."property-pulse.delabere.com".extraConfig = ''
      reverse_proxy 127.0.0.1:3003
    '';
    virtualHosts."pulse.delabere.com".extraConfig = ''
      reverse_proxy 127.0.0.1:3003
    '';
    virtualHosts."roam.delabere.com".extraConfig = ''
      reverse_proxy 127.0.0.1:3004
    '';
    virtualHosts."www.get-roaming.com".extraConfig = ''
      reverse_proxy 127.0.0.1:3010
    '';
    virtualHosts."get-roaming.com".extraConfig = ''
      reverse_proxy 127.0.0.1:3010
    '';
    virtualHosts."staging.get-roaming.com".extraConfig = ''
      reverse_proxy 127.0.0.1:3013
    '';
    virtualHosts."jimmy.delabere.com".extraConfig = ''
      reverse_proxy 127.0.0.1:3006
    '';
    virtualHosts."dev.roam.delabere.com".extraConfig = ''
      reverse_proxy 127.0.0.1:3007
    '';
    virtualHosts."staging.delabere.com".extraConfig = ''
      reverse_proxy 127.0.0.1:3009
    '';
    virtualHosts."production.delabere.com".extraConfig = ''
      reverse_proxy 127.0.0.1:3011
    '';
    virtualHosts."trmnl.delabere.com".extraConfig = ''
      reverse_proxy 127.0.0.1:3012
    '';
    virtualHosts."compactor.delabere.com".extraConfig = ''
      reverse_proxy 127.0.0.1:3014
    '';
    virtualHosts."ha.delabere.com".extraConfig = ''
      reverse_proxy 127.0.0.1:8123
    '';
    # The wand hub (~/src/wand, deployed with `wand deploy`): only the
    # WandLink WebSocket, pictures in replies and the health check are
    # public; devices authenticate with their own tokens.
    virtualHosts."wand.delabere.com".extraConfig = ''
      @public path /v1/link /v1/media/* /healthz
      handle @public {
        reverse_proxy 127.0.0.1:3040
      }
      handle {
        respond 404
      }
    '';
    virtualHosts."brain.degu-vega.ts.net".extraConfig = ''
      # btop (ttyd) over HTTPS: *.ts.net is HSTS-preloaded, so the raw
      # http :7681 link can't work in browsers. ttyd is bound to tailscale0
      # only (not loopback), hence the tailnet IP. ttyd builds its websocket
      # URL from the page path, so handle_path stripping /btop is enough.
      redir /btop /btop/ permanent
      handle_path /btop/* {
        reverse_proxy 100.122.31.50:7681
      }
      handle {
        reverse_proxy 0.0.0.0:4040
      }
    '';
    virtualHosts."podcasts.delabere.com".extraConfig = ''
      # RSS, enclosures, transcripts, chapters, and artwork are public so
      # third-party podcast clients can fetch them. Administration stays on
      # the Tailscale-only listener below until MinusPod login is configured.
      @admin path /api /api/* /ui /ui/*
      handle @admin {
        respond 404
      }
      handle {
        header X-Robots-Tag "noindex, nofollow"
        reverse_proxy 127.0.0.1:8000
      }
    '';
    virtualHosts."https://brain.degu-vega.ts.net:8443".extraConfig = ''
      reverse_proxy 127.0.0.1:8000
    '';
    # Flashfriend's marketing site (flashfriend repo: nix/deploy.nix, flashfriend-<env>-site units).
    virtualHosts."flashfriend.app".extraConfig = ''
      reverse_proxy 127.0.0.1:3017
    '';
    virtualHosts."www.flashfriend.app".extraConfig = ''
      redir https://flashfriend.app{uri} permanent
    '';
    virtualHosts."staging.flashfriend.app".extraConfig = ''
      reverse_proxy 127.0.0.1:3018
    '';
    virtualHosts."app.flashfriend.app".extraConfig = ''
      reverse_proxy 127.0.0.1:3015
    '';
    virtualHosts."app-staging.flashfriend.app".extraConfig = ''
      reverse_proxy 127.0.0.1:3016
    '';
  };
  # 80/443 for the public vhosts, 8443 for the tailnet HTTPS vhost above.
  networking.firewall.allowedTCPPorts = [ 80 443 8443 ];

}
#
# services.caddy = {
#   enable = true;
#   # Optional: your global Caddy options
#   # globalConfig = {
#   #   email = "jack.rickards@hotmail.co.uk"; # For Let's Encrypt notifications
#   # };
#   virtualHosts."localhost".extraConfig = ''
#     respond "Hello, world!"
#   '';
#   # Define the virtual hosts
#   virtualHosts = {
#     # This is your existing main domain configuration (as an example)
#     "delabere.com" = {
#       # Optional: extra configuration for the main domain
#       extraConfig = ''
#         root * /var/www/yourdomain.com
#         file_server
#       '';
#     };

# # --- Add your new subdomain configuration here ---
# "blog.yourdomain.com" = {
#   # This section uses the Caddyfile format
#   extraConfig = ''
#     # Set the root directory for your subdomain's files
#     root * /var/www/blog.yourdomain.com
#
#     # Enable the static file server
#     file_server
#   '';
# };

# You can add more subdomains by creating new entries
# "wiki.yourdomain.com" = { ... };

# }

# ... other NixOS configurations ...
