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
  # The stable release's ollama-vulkan, from cache.nixos.org. Newer ollama
  # builds from nixos-unstable with ../pkgs/ollama-vulkan, which works around
  # its Vulkan build fetching shaderc's sources in the sandbox (nixos-unstable's
  # own ollama-vulkan still fails that way as of 2026-12-26, and so isn't
  # cached). To switch back to it, compiled locally:
  #
  #   package = lib.mkDefault (pkgs-unstable.callPackage ../pkgs/ollama-vulkan { });
  services.ollama = {
    enable = lib.mkDefault true;
    host = lib.mkDefault "0.0.0.0";
    package = lib.mkDefault pkgs.ollama-vulkan;
  };
}
