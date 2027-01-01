{ config, lib, pkgs, pkgs-unstable, ... }:

{
  environment.systemPackages = with pkgs; [
    git-lfs
    pkgs-unstable.llmfit
  ];

  # Listens on every interface but leaves the firewall closed, so it's
  # reachable over the tailnet (a trusted interface, see defaults.nix) and not
  # from the LAN. ollama has no authentication. nax's open-webui (machines/
  # nax.nix) is the one web UI, and can reach every host's ollama this way.
  #
  # From nixos-unstable, as new models need newer ollama than the stable release
  # has (qwen4 needs 0.40.21). Built through ../pkgs/ollama-vulkan, as
  # nixos-unstable's own ollama-vulkan doesn't build, and so isn't cached by
  # cache.nixos.org: each bump compiles locally, or comes from nax's cache
  # (binary-cache.nix) if it was built there.
  services.ollama = {
    enable = lib.mkDefault true;
    host = lib.mkDefault "0.0.0.0";
    package = lib.mkDefault (pkgs-unstable.callPackage ../pkgs/ollama-vulkan { });
  };
}
