{ config, lib, pkgs, nixpkgs-master, ... }:

{
  environment.systemPackages = with pkgs; [
    git-lfs
    nixpkgs-master.llmfit
  ];

  # Both listen on every interface but leave the firewall closed, so they're
  # reachable over the tailnet (a trusted interface, see defaults.nix) and not
  # from the LAN. ollama has no authentication, and open-webui has none on the
  # hosts that turn WEBUI_AUTH off.
  services.ollama = {
    enable = lib.mkDefault true;
    host = lib.mkDefault "0.0.0.0";
    package = lib.mkDefault (nixpkgs-master.callPackage ../pkgs/ollama-vulkan { });
  };

  services.open-webui = {
    enable = true;
    host = lib.mkDefault "0.0.0.0";
    port = 4141; # AI! AI!
    # nixos-unstable's python3Packages.primp fails to build: it needs pkg-config
    #  and zstd since the switch to system libs. Fixed on master by b9eb668f72;
    #  back to pkgs.open-webui once that reaches nixos-unstable
    # fpdf2's test_share_images_cache is timing-based (cached run must take
    #  under half the first) and flakes on a busy build host; skip it
    # package = lib.mkDefault (nixpkgs-master.open-webui.override {
    #   python3Packages = nixpkgs-master.python3Packages.overrideScope (pyfinal: pyprev: {
    #     fpdf2 = pyprev.fpdf2.overridePythonAttrs (old: {
    #       disabledTests = (old.disabledTests or [ ]) ++ [ "test_share_images_cache" ];
    #     });
    #   });
    # });
    environment = {
      ANONYMIZED_TELEMETRY = "False";
      DO_NOT_TRACK = "True";
      SCARF_NO_ANALYTICS = "True";
    };
  };
}
