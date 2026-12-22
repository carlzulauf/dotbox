{ config, pkgs, nixpkgs-master, ... }:

{
  environment.systemPackages = with pkgs; [
    slack
    zoom-us
    libreoffice
    acli

    # nixpkgs puts gtk2 (marked broken ahead of its removal) in Horizon's FHS
    #  env, but the client only links GTK3, so leave it out
    (omnissa-horizon-client.override {
      buildFHSEnv = args: buildFHSEnv (args // {
        targetPkgs = p: builtins.filter (d: (d.pname or "") != "gtk+") (args.targetPkgs p);
      });
    })
  ];

  networking.firewall.allowedTCPPorts = [
    # default and common rails server ports:
    3000
    3111
    3222
    3333
  ];

  services.netbird.enable = true;
}
