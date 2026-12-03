{ config, pkgs, ... }: {

  # Local-only Grafana on :3000; Prometheus scrapes the node exporter on the same host.
  services.grafana = {
    enable = true;
    settings = {
      server = {
        port = 3000;
        domain = "localhost";
        protocol = "http";
        dataDir = "/var/lib/grafana";
        http_addr = "";
      };
    };
  };
  services.grafana.settings.security.secret_key = "";

  services.prometheus = {
    enable = true;
    exporters = {
      node = {
        enable = true;
        enabledCollectors = [ "systemd" ];
        port = 9002;
      };
    };
    scrapeConfigs = [
      {
        job_name = "chrysalis";
        static_configs = [{
          targets = [ "127.0.0.1:${toString config.services.prometheus.exporters.node.port}" ];
        }];
      }
    ];
  };
}
