{ config, pkgs, lib, nixos-hardware, pkgs-unstable, ... }:
let
  # Both cached: nixos-unstable's ollama-rocm (newer), and the stable
  # release's ollama-vulkan (see includes/ai.nix for the unstable one, which
  # builds locally through ../pkgs/ollama-vulkan). ollama-rocm is built for
  # nixpkgs' default ROCm GPU targets, which include the 8060S's gfx1151; one
  # scoped to gfx1151 alone isn't cached, so all of ROCm would compile here.
  ollamaRocm = pkgs-unstable.ollama-rocm;
  ollamaVulkan = pkgs.ollama-vulkan;

  # ROCm prefilled 12-14% faster than vulkan on muse-glimmer-1.5:30b with
  # ollama 0.40.25 (8k/32k prompts); decode was even. Earlier benchmarks on
  # older models favored vulkan.
  ollamaBackend = "rocm";

  ollamaSwitcher = pkgs.writeShellScriptBin "ollama" ''
    case "''${OLLAMA_BACKEND:-${ollamaBackend}}" in
      vulkan)
        exec ${lib.getExe ollamaVulkan} "$@"
        ;;
      rocm)
        # ROCm 7.2 supports gfx1151 natively, so this override is an identity
        # mapping; kept because it is what the benchmarked ROCm configuration
        # ran with. Overridable from the environment.
        export HSA_OVERRIDE_GFX_VERSION="''${HSA_OVERRIDE_GFX_VERSION:-11.5.1}"
        exec ${lib.getExe ollamaRocm} "$@"
        ;;
      *)
        echo "ollama: OLLAMA_BACKEND must be 'vulkan' or 'rocm', got '$OLLAMA_BACKEND'" >&2
        exit 1
        ;;
    esac
  '';
in
{
  # Framework Desktop (Ryzen 9 395+ w/128GB RAM)
  networking.hostName = "frix";

  # keep unused wifi from rotating mac addresses, which trips up tailscaled
  networking.networkmanager.wifi = {
    macAddress = "permanent";
    scanRandMacAddress = false;
  };

  # br0 bridges the wired NIC so libvirt VMs (abridge's Ubuntu VMs) get their
  # own DHCP leases from the router and are reachable from the whole LAN.
  # frix's own address moves onto br0, which keeps enp191s0's MAC so the
  # router hands frix the same lease. The port profile outranks the older
  # stateful enp191s0 profile in /etc/NetworkManager/system-connections, which
  # stays as a fallback. STP is off so the bridge forwards immediately.
  # Docker here is rootless and br_netfilter isn't loaded, so bridged VM
  # traffic doesn't pass through the host firewall.
  # Attach a VM: virt-install ... --network bridge=br0,model=virtio
  networking.networkmanager.ensureProfiles.profiles = {
    br0 = {
      connection = {
        id = "br0";
        type = "bridge";
        interface-name = "br0";
        autoconnect = true;
      };
      bridge = {
        stp = false;
        mac-address = "9C:BF:0D:00:FA:7B";
      };
      ipv4 = {
        method = "auto";
        dhcp-client-id = "mac";
      };
      ipv6.method = "auto";
    };
    br0-port-enp191s0 = {
      connection = {
        id = "br0-port-enp191s0";
        type = "ethernet";
        interface-name = "enp191s0";
        controller = "br0";
        port-type = "bridge";
        autoconnect = true;
        autoconnect-priority = 100;
      };
    };
  };

  # VMs are started on demand: shut them down cleanly with frix and leave
  # them off at boot, instead of libvirt's default suspend-and-resume.
  virtualisation.libvirtd = {
    onBoot = "ignore";
    onShutdown = "shutdown";
  };

  # bleeding edge kernel
  dotbox.kernel = "latest";

  # Default is for 512MB /boot, but this one is 1GB
  boot.loader.systemd-boot.configurationLimit = 10;
  boot.binfmt.emulatedSystems = [ "aarch64-linux" ];

  imports =
    [
      nixos-hardware.nixosModules.common-pc-ssd
      nixos-hardware.nixosModules.common-cpu-amd
      nixos-hardware.nixosModules.common-cpu-amd-pstate
      nixos-hardware.nixosModules.common-gpu-amd
      nixos-hardware.nixosModules.framework-desktop-amd-ai-max-300-series
      ../includes/ai.nix
      ../includes/gui.nix
      ../includes/ai-desktop.nix
      ../includes/image-gen.nix
      ../includes/gnome.nix
      # ../includes/gnome-cosmic.nix
      ../includes/dev.nix
      ../includes/printing.nix
      ../includes/steam.nix
      ../includes/dictation.nix
    ];

  environment.systemPackages = with pkgs; [
    discord wavemon prismlauncher
    nvtopPackages.amd
    signal-cli
    xemu # Xbox emulator (Fuzion Frenzy)
  ];

  # lsblk --output NAME,SIZE,TYPE,MOUNTPOINTS,UUID
  fileSystems."/mnt/backup" = {
    device = "/dev/disk/by-uuid/8bc680b4-1c64-49b9-8b21-fcf38e5f652e";
    fsType = "ext4";
  };

  # expose /mnt/backup/carl via /home/carl/backup through a bind mount
  fileSystems."/home/carl/backup" = {
    depends = [
        "/mnt/backup"
    ];
    device = "/mnt/backup/carl";
    fsType = "none";
    options = [
      "bind"
    ];
  };

  programs.steam = {
    # Required for wayland desktop capture during game streaming
    package = pkgs.steam.override { extraArgs = "-pipewire"; };
    # better input handling for game streaming, without portals
    extest.enable = true;
  };

  programs.obs-studio.enable = true;

  services.fwupd.enable = true;

  # Boot straight into a desktop so it can be reached over RDP without
  # anyone at the greeter. With no defaultSession set, GDM starts whichever
  # session was used last. Autologin leaves the login keyring locked, which
  # remote-desktop-gnome.nix works around.
  services.displayManager.autoLogin = {
    enable = true;
    user = "carl";
  };

  # Super+Q dictates with Cohere Transcribe (CPU), Super+Shift+Q with Whisper
  # large-v3-turbo (GPU). Swap engine and alternateEngine to swap the keys.
  dotbox.dictation = {
    vulkan = true;
    models = {
      cohere = "cohere-transcribe-q4f16";
      whisper = "large-v3-turbo";
    };
    engine = "cohere";
    alternateEngine = "whisper";
  };

  services.ollama = {
    package = ollamaSwitcher;
    # The giant 8060S is technically an iGPU, and, yes, Ollama should use it
    environmentVariables.OLLAMA_IGPU_ENABLE = "1";
    environmentVariables.OLLAMA_CONTEXT_LENGTH = "1048576";
  };

  # The image generation server. Like ollama, it listens on every interface
  # with the firewall closed: reachable over the tailnet, not from the LAN.
  services.comfyui.listen = [ "0.0.0.0" ];
  dotbox.imageGen = {
    models = [ "klein" "z-image" "qwen" "mage" ];
    # At 1024x1024 ROCm took 11s on klein, 29s on qwen and 6s on mage, against
    # Vulkan's 26s, 84s and 10s. z-image went the other way: 97s to 63s.
    # (ComfyUI, once a model is loaded: 7s, 19s, 3s, and 17s for z-image.)
    sdPackage = pkgs.stable-diffusion-cpp-rocm;
    sdPackageFor.z-image = pkgs.stable-diffusion-cpp-vulkan;
  };

  # The 8060S has no VRAM of its own beyond the UMA carve-out: ollama's models
  # and context live in GTT, which the kernel otherwise caps at half of RAM
  # (64 GiB). Widen it to 124 GiB of the 128, enough for a big model at a 1M
  # context. IOMMU off for ROCm stability on Strix Halo. (These came with the
  # ds4 module, until ds4 was dropped on 2026-12-26.)
  boot.kernelParams = [
    "amd_iommu=off"
    "amdgpu.gttsize=126976" # 124 GiB, in MiB
    "ttm.pages_limit=32505856" # 124 GiB in 4 KiB pages
    "ttm.page_pool_size=32505856"
  ];

  # To keep ollama from starting at boot when something else needs the memory:
  # systemd.services.ollama.wantedBy = lib.mkForce [ ];
  # $ sudo systemctl start ollama

  # trying out experimental gnome features
  programs.dconf.profiles.user.databases = [
    {
      settings = {
        "org/gnome/mutter" = {
          experimental-features = [
            "scale-monitor-framebuffer" # Enables fractional scaling (125% 150% 175%)
            "variable-refresh-rate" # Enables Variable Refresh Rate (VRR) on compatible displays
            "xwayland-native-scaling" # Scales Xwayland applications to look crisp on HiDPI screens
            "autoclose-xwayland" # automatically terminates Xwayland if all relevant X11 clients are gone
          ];
        };
      };
    }
  ];

  services.puma-dev = {
    enable = true;
    user = "carl";
  };

  assertions = [
    {
      assertion = builtins.elem ollamaBackend [ "vulkan" "rocm" ];
      message = "frix: ollamaBackend must be \"vulkan\" or \"rocm\", got \"${ollamaBackend}\"";
    }
  ];

  time.timeZone = "America/Chicago";

  # The release this machine was first installed with. Never change it.
  system.stateVersion = "24.05";
}
