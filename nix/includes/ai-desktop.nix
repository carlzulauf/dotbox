{ config, pkgs, llm-agents, nixpkgs-master, overbee, ... }:

{
  environment.systemPackages = [
    llm-agents.packages.${pkgs.stdenv.hostPlatform.system}.claude-desktop
    (pkgs.callPackage ../pkgs/t3code-desktop { })
    # overbee's desktop app: electron wrapper for overbee dev manager
    overbee.packages.${pkgs.stdenv.hostPlatform.system}.desktop

    # herdr-desktop finds its own herdr-core in the store. Don't add herdr-core
    #  here: found in sw/bin, the app puts sw/bin ahead of /run/wrappers/bin in
    #  every pane's PATH, breaking sudo (herdrdev/herdr-app#671)
    nixpkgs-master.herdr
    nixpkgs-master.herdr-desktop # zstd fix in fixes.nix
  ];
}
