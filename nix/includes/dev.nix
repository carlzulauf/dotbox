{ config, pkgs, ... }:

{
  environment.systemPackages = with pkgs; [
    slack
    zoom-us
    libreoffice
    acli

    omnissa-horizon-client
  ];

  networking.firewall.allowedTCPPorts = [
    # default and common rails server ports:
    3000
    3111
    3222
    3333
  ];

  services.netbird.enable = true;
  # keep off WireGuard's usual 51820, which the wg0 (surfshark) profile listens on
  services.netbird.clients.default.port = 51821;
}
