# Dotbox — Agent Guide

## Repo Organization

* bin/ - `install_nix`, `install_dotfiles`, `nirvm` (creates the niri VM),
  `puma_dev_ca` (generates a machine's puma-dev CA), and `installer_stick`
  (builds a host's offline USB installer, see docs/rise-of-phx).
* nix/ - NixOS flake. Every `nix/machines/<host>.nix` is a host, built with
  `nix/includes/` modules. See nix/README.md.
* nix/fixes.nix - Every workaround for upstream breakage (a package that won't
  build or work as shipped), as overlays for nixpkgs (the stable release) and
  nixpkgs-unstable (fresher kernels and tools, as pkgs-unstable). Each
  says what broke and is deleted once upstream fixes it. Customizations stay in
  the include that wants them.
* nix/pkgs - Local packages; upstream releases are pinned in `nvfetcher.toml`.
* nix/hardware, nix/puma-dev - Each machine's hardware-configuration.nix and
  puma-dev CA cert, checked in by `bin/install_nix`. Commit them when they change.
  nirvm's and phx's hardware files are hand-written (phx's holds its disko
  layout); never replace them with nixos-generate-config output.
* home/ - Dotfiles symlinked to the user's home directory. `git-worktree-start`
  and `git-worktree-stop` share home/.local/lib/git_worktrees.rb; run
  `ruby test/git_worktrees_test.rb` after changing any of them.
* home-files/ - Dotfiles copied to the user's home directory.
* hooks/ - Scripts executed after dotfiles are installed.

## Install Scripts

`bin/install_nix` rebuilds with `nh os boot|switch` straight from `nix/`
(plain `nh os switch` works too), after syncing this machine's hardware config
and puma-dev cert into the repo. The flake only sees git-tracked files, so
`git add` new ones. Hosts without a checked-in hardware config need `--impure`.

`bin/install_dotfiles` installs `home/` and `home-files/` into `$HOME`, then
layers private directories on top (last write wins).
