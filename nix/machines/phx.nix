{ config, pkgs, lib, nixos-hardware, ... }:

{
  # GPD Win Max 2 (2023) w/ Ryzen 7 7840U, Radeon 780M
  networking.hostName = "phx";

  imports =
    [
      # brings common cpu/amd, amd-pstate, gpu/amd, laptop, ssd, hidpi and GPD PPT
      nixos-hardware.nixosModules.gpd-win-max-2-2023

      ../includes/ai.nix
      ../includes/ai-desktop.nix
      ../includes/gui.nix
      ../includes/gnome.nix
      ../includes/gaming.nix
      ../includes/dev.nix
      ../includes/printing.nix
      ../includes/dictation.nix

      # Logs every second to disk to catch the sudden shutdowns on battery
      ../includes/power-forensics.nix
    ];

  # Handheld Daemon: gamepad and back buttons, gyro, power button, and TDP
  # through its adjustor (acpi_call), with a UI. hhd knows this machine as
  # G1619-04. Its adjustor serves power profiles itself and reports a
  # conflict while power-profiles-daemon runs, so ppd goes. With ppd off,
  # nixos-hardware's laptop profile would turn TLP on, which fights hhd.
  services.handheld-daemon = {
    enable = true;
    user = "carl";
    adjustor.enable = true;
    # Upstream's pyproject names the project "hhd", so nixpkgs' new python
    # metadata check can't find "handheld-daemon" and fails the build. Remove
    # once nixpkgs fixes it
    package = pkgs.handheld-daemon.overridePythonAttrs {
      dontCheckPythonMetadata = true;
    };
  };
  services.power-profiles-daemon.enable = false;
  services.tlp.enable = false;

  # GPD's ryzenadj PPT limits, off while hhd owns TDP. enable defaults to true
  # in nixos-hardware, so commenting out the limits alone isn't enough.
  hardware.gpd.ppt.enable = false;
  # hardware.gpd.ppt = {
  #   adapter = { # plugged in
  #     fast-limit  = 28000; # was 35000
  #     slow-limit  = 26000; # was 32000
  #     stapm-limit = 22000; # was 28000
  #   };
  #   battery = {
  #     fast-limit  = 24000; # was 35000
  #     slow-limit  = 22000; # was 32000
  #     stapm-limit = 18000; # was 28000
  #   };
  # };

  # The kernel drives the BMI260 IMU in-tree now: bmi270_i2c claims BMI0160,
  # the ACPI id GPD ships it under. nixos-hardware's out-of-tree bmi260 module
  # races it, and rebuilds against every latest kernel. bmi160 claims BMI0160
  # too, so keep it off as nixos-hardware does. iio-sensor-proxy (auto-rotate,
  # hhd's gyro) was only on as a side effect of the module's driver.
  hardware.sensor.iio.bmi260.enable = false;
  hardware.sensor.iio.enable = true;
  boot.blacklistedKernelModules = [ "bmi160_spi" "bmi160_i2c" "bmi160_core" ];

  # bleeding edge kernel
  boot.kernelPackages = pkgs.linuxPackages_latest;

  # Let the 780M borrow up to 48GiB of system RAM (GTT)
  boot.kernelParams = [ "ttm.pages_limit=12582912" ]; # 48GiB in 4KiB pages

  # Default is for 512MB /boot, but this one is 1GB (hardware/phx.nix)
  boot.loader.systemd-boot.configurationLimit = 10;

  zramSwap.enable = true;

  # Super+Q: Parakeet on the CPU (fine even on enix's 5800U).
  # Super+Shift+Q: Whisper on the 780M through Vulkan.
  dotbox.dictation = {
    vulkan = true;
    models = {
      parakeet = "parakeet-tdt-0.6b-v2";
      whisper = "large-v3-turbo";
    };
    engine = "parakeet";
    alternateEngine = "whisper";
  };

  # The 780M is an iGPU, which Ollama's Vulkan backend skips unless told to,
  # silently running on the CPU instead. Local only: this machine roams.
  services.ollama = {
    host = "127.0.0.1";
    environmentVariables.OLLAMA_IGPU_ENABLE = "1";
  };
  services.open-webui.host = "127.0.0.1";
  # Don't auto-start open-webui; it's a battery hog.
  systemd.services.open-webui.wantedBy = lib.mkForce [ ];
  # $ sudo systemctl start open-webui

  # fractional scaling (125% 150% 175%) for the high-DPI panel
  programs.dconf.profiles.user.databases = [
    {
      settings."org/gnome/mutter".experimental-features = [
        "scale-monitor-framebuffer"
        "xwayland-native-scaling"
        "autoclose-xwayland"
      ];
    }
  ];

  environment.systemPackages = with pkgs; [ wavemon ];

  # Make the lid just lock, not suspend. I'll have to enter suspend manually.
  # services.logind.settings.Login.HandleLidSwitch = "lock";

  services.fwupd.enable = true;

  # The release this machine was (re)installed with, from a blank disk
  # (2026-12, docs/rise-of-phx). Never change it without a reinstall.
  system.stateVersion = "27.05";
}
