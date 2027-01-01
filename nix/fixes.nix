# Workarounds for upstream breakage, all in one place. Every entry is temporary:
# each says what broke (and when), so it can be deleted once nixpkgs fixes it.
# A fix whose --replace-fail or patch stops applying fails the build loudly,
# which is the signal to delete it.
#
# flake.nix applies `nixpkgs` to pkgs (the stable release) on every system,
# and `nixpkgs-unstable` to the pkgs-unstable import that includes reach for.
#
# The move to 26.11 (2026-12-26) emptied this. Everything else the unstable-era
# fixes patched (hid-parser, pykeepass, chromadb, opentelemetry,
# handheld-daemon, gnustep-base, Horizon's gtk2, herdr-desktop's zstd) builds
# as shipped there, and comes from cache.nixos.org.
#
# Customizations (vscode extensions, steam -pipewire, ollama ROCm/Vulkan, ...)
# stay with the include that wants them. This file is only for things that
# don't build or don't work as shipped.
{
  nixpkgs = final: prev: {
    # 2026-12-31, every host (also hit unstable on 2026-12-25): python3 is in
    #  systemPackages and NixOS installs its passthru.doc
    #  (documentation.doc.enable). sphinx opens conf.py's html_search_scorer
    #  relative to the working directory, not Doc/, so the docs build can't
    #  find tools/static/search_scorer.js. Build from Doc/. Only passthru
    #  changes, so python3 itself keeps its cached hash
    python314 = prev.python314.overrideAttrs (old: {
      passthru = old.passthru // {
        doc = old.passthru.doc.overrideAttrs {
          sphinxRoot = ".";
          postUnpack = ''sourceRoot="$sourceRoot/Doc"'';
          # Doc/ has a Makefile; the sphinx hook does the install
          dontInstall = true;
        };
      };
    });

    # 2027-01-01, every host: gnome-connections pegs a CPU core after an RDP
    #  disconnect (upstream: gnome-connections#88, #203, both still open).
    #  gtk-frdp's event pump (frdp-session.c update(), a GLib idle source)
    #  spins at 100% once the RDP transport dies: it returns early while the
    #  display widget is unmapped, and it ignores
    #  freerdp_check_event_handles() failures instead of disconnecting. The
    #  patch fixes both (the first hunk matches upstream gtk-frdp 08ed6c9c,
    #  newer than the rev nixpkgs pins; the second matches what FreeRDP's own
    #  clients do: a failed check means disconnect). Delete once nixpkgs pins
    #  a gtk-frdp rev with the first fix and upstream fixes the second.
    gtk-frdp = prev.gtk-frdp.overrideAttrs (old: {
      patches = (old.patches or [ ]) ++ [ ./gtk-frdp-rdp-disconnect.patch ];
    });
  };

  nixpkgs-unstable = final: prev: { };
}
