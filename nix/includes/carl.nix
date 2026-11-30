# For systems that should have the `carl` user set up
{ config, pkgs, ... }:

{
  # Allow 'carl' (and the agents running as carl) to run these with sudo
  # without a password. smartctl is for reading drive health
  # (smartmontools is installed in defaults.nix); it can also change drive
  # settings and start self-tests, but it can't read or write file data.
  security.sudo.extraRules = [
    {
      users = [ "carl" ];
      commands = [
        {
          command = "/run/current-system/sw/bin/nmap";
          options = [ "NOPASSWD" ];
        }
        {
          command = "/run/current-system/sw/bin/smartctl";
          options = [ "NOPASSWD" ];
        }
      ];
    }
  ];

  # Define a user account. Don't forget to set a password with ‘passwd’.
  users.users.carl = {
    isNormalUser = true;
    description = "Carl Zulauf";
    extraGroups = [ "networkmanager" "video" "wheel" "libvirtd" ];
    packages = with pkgs; [
      # maybe add some user specific pkgs
    ];
    linger = true;
  };

  # Setup syncthing as service for 'carl'
  services.syncthing = {
    enable = true;
    user = "carl";
    dataDir = "/home/carl";
    # Listens everywhere, but only the sync ports are opened, so the GUI is
    # reachable over the tailnet (trusted, see defaults.nix) and not the LAN.
    guiAddress = "0.0.0.0:8384";
    openDefaultPorts = true;
  };
}
