# Workarounds for upstream breakage, all in one place. Every entry is temporary:
# each says what broke (and when), so it can be deleted once nixpkgs fixes it.
# A fix whose --replace-fail or patch stops applying fails the build loudly,
# which is the signal to delete it.
#
# flake.nix applies `nixpkgs` to pkgs (the stable release) on every system,
# and `nixpkgs-unstable` to the pkgs-unstable import that includes reach for.
#
# Empty since the move to 26.11 (2026-12-26): everything the unstable-era fixes
# patched (python docs, hid-parser, pykeepass, chromadb, opentelemetry,
# handheld-daemon, gnustep-base, Horizon's gtk2, herdr-desktop's zstd) builds
# as shipped there, and comes from cache.nixos.org.
#
# Not here, because they patch a package another flake builds:
#  - includes/dictation.nix: voxtype's missing oniguruma/sqlite inputs and two
#    flaky tests
#
# Customizations (vscode extensions, steam -pipewire, ollama ROCm/Vulkan, ...)
# stay with the include that wants them. This file is only for things that
# don't build or don't work as shipped.
{
  nixpkgs = final: prev: { };

  nixpkgs-unstable = final: prev: { };
}
