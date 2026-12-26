# system flake file
{
  inputs = {
    # primary channel: the current stable release. Bump the release twice a
    #  year (and read its release notes); between bumps it only gets fixes
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";

    # for what should be fresher than stable: kernels on the machines that
    #  want the latest (dotbox.kernel), and a few tools, as pkgs-unstable.
    #  Unlike master, Hydra builds it, so it comes from cache.nixos.org
    nixpkgs-unstable.url = "github:NixOS/nixpkgs/nixos-unstable";

    # shared by the inputs below that use it, so there is one copy
    flake-utils.url = "github:numtide/flake-utils";

    # used for better per-machine hardware support
    nixos-hardware.url = "github:NixOS/nixos-hardware/master";
    nixos-hardware.inputs.nixpkgs.follows = "nixpkgs";

    # reverse proxy that sets up per app subdomains on
    #  port 80/443 with SSL for locally running apps (ie: dev)
    puma-dev.url = "github:carlzulauf/puma-dev-flake";
    puma-dev.inputs.nixpkgs.follows = "nixpkgs";
    puma-dev.inputs.flake-utils.follows = "flake-utils";

    # Voxtype: local speech-to-text dictation (see includes/dictation.nix).
    #  nixpkgs packages it too, but without the ONNX engines (Cohere, Parakeet)
    voxtype.url = "github:peteonrails/voxtype";
    voxtype.inputs.nixpkgs.follows = "nixpkgs";
    voxtype.inputs.flake-utils.follows = "flake-utils";

    # AI coding agents (claude-code, pi, claude-desktop, ...), updated daily.
    #  No nixpkgs follows, so builds come from cache.numtide.com (see configuration.nix)
    llm-agents.url = "github:numtide/llm-agents.nix";

    # rbbot's CLI (overbee's rbbot-cli/), on every machine as rbbot, built
    #  from its own lock (see overbee's doc/rbbot-cli.md), and overbee's
    #  desktop app on AI desktops (includes/ai-desktop.nix)
    overbee.url = "github:carlzulauf/overbee";
    overbee.inputs.nixpkgs.follows = "nixpkgs";
    overbee.inputs.flake-utils.follows = "flake-utils";

    # Dell charge mode CLI, GTK app and udev rule (machines/xps.nix)
    xps-battery.url = "github:carlzulauf/xps-battery";
    xps-battery.inputs.nixpkgs.follows = "nixpkgs";
    xps-battery.inputs.flake-utils.follows = "flake-utils";

    # Declarative disk layouts (hardware/phx.nix). Their scripts also
    #  partition the disk from an installer stick (installer.nix)
    disko.url = "github:nix-community/disko";
    disko.inputs.nixpkgs.follows = "nixpkgs";
  };

  outputs = {
    self,
    nixpkgs,
    nixos-hardware,
    puma-dev,
    ...
  }@attrs:
  let
    # Workarounds for upstream breakage, one overlay per nixpkgs (see fixes.nix)
    fixes = import ./fixes.nix;
    fixesModule = { nixpkgs.overlays = [ fixes.nixpkgs ]; };
    specialArgs = attrs // {
      pkgs-unstable = import attrs.nixpkgs-unstable {
        system = "x86_64-linux";
        config.allowUnfree = true;
        overlays = [ fixes.nixpkgs-unstable ];
      };
    };
    # Every machines/<host>.nix is a host. See nix/README.md for what each is.
    hosts = map (nixpkgs.lib.removeSuffix ".nix") (
      builtins.filter (nixpkgs.lib.hasSuffix ".nix")
        (builtins.attrNames (builtins.readDir ./machines))
    );
    # Each machine's hardware-configuration.nix, checked in under hardware/ by
    # bin/install_nix. Hosts not checked in yet, and generic, use the one
    # generated in /etc/nixos, which needs --impure (install_nix adds it).
    hardwareConfig = host:
      if builtins.pathExists ./hardware/${host}.nix
      then ./hardware/${host}.nix
      else /etc/nixos/hardware-configuration.nix;
    # Public cert of each machine's puma-dev CA, generated in ~/.puma-dev-ssl
    # and checked in under puma-dev/ by bin/install_nix. The key stays on the
    # machine. builtins.path stores the cert on its own, so changes elsewhere in
    # the repo don't rebuild the CA bundle or restart puma-dev.
    pumaDevCa = host: {
      services.puma-dev.caCertificate =
        if builtins.pathExists ./puma-dev/${host}.pem
        then builtins.path { path = ./puma-dev/${host}.pem; name = "puma-dev-ca-${host}.pem"; }
        else null;
    };
    mkHost = host: nixpkgs.lib.nixosSystem {
      system = "x86_64-linux";
      inherit specialArgs;
      modules = [
        (hardwareConfig host)
        fixesModule
        ./configuration.nix
        ./includes/defaults.nix
        ./includes/carl.nix
        ./includes/binary-cache.nix
        ./machines/${host}.nix
        puma-dev.nixosModules.puma-dev
        (pumaDevCa host)
      ];
    };
    mkIso = nixpkgs.lib.nixosSystem {
      system = "x86_64-linux";
      inherit specialArgs;
      modules = [ fixesModule ./iso.nix ];
    };
    # A live ISO that wipes <host>'s disk with its disko layout and installs
    # its prebuilt system offline. See docs/rise-of-phx. Built --impure by
    # bin/installer_stick: the encrypted repo bundles come from
    # $INSTALLER_PAYLOAD.
    mkInstaller = host: nixpkgs.lib.nixosSystem {
      system = "x86_64-linux";
      specialArgs = specialArgs // { target = self.nixosConfigurations.${host}; };
      modules = [ fixesModule ./installer.nix ];
    };
  in
  {
    nixosConfigurations = nixpkgs.lib.genAttrs hosts mkHost // {
      iso = mkIso;
      install-phx = mkInstaller "phx";
    };
  };
}
