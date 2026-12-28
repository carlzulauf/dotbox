{ config, pkgs, nixos-hardware, ... }:

{
  # rebuild of znr
  # Ryzen 5700G
  # 32GB DDR4
  # (x2) 16TB Seagate IronWolf Pro SATA HDD
  # 4TB Crucial P4 NVMe SSD (boot)
  networking.hostName = "nax";

  imports =
    [
      nixos-hardware.nixosModules.common-cpu-amd
      nixos-hardware.nixosModules.common-cpu-amd-pstate
      nixos-hardware.nixosModules.common-gpu-amd
      ../includes/ai.nix
      ../includes/gui.nix
      ../includes/tv.nix
    ];

  environment.systemPackages = with pkgs; [
    nvtopPackages.amd
    file # signal-decode-v2 identifies decrypted attachments with it

    # Transcribe old recordings: `transcribe a.m4a b.wav ...` writes .txt,
    # .srt, .vtt, .tsv and .json for each into the current directory. Any
    # whisperx option after the files overrides these defaults (last one
    # wins), e.g. --language es, --output_format txt, or speaker labels with
    # --diarize --hf_token <token>. CPU only, so slow but accurate: large-v3,
    # int8, 8 of the 16 threads, niced so jellyfin keeps priority.
    whisperx
    (writeShellScriptBin "transcribe" ''
      exec nice -n 10 ${whisperx}/bin/whisperx \
        --model large-v3 --device cpu --compute_type int8 --threads 8 \
        --language en --output_format all "$@"
    '')
  ];

  # Serves its Nix store to the other machines over the tailnet, so what it
  # builds for them (bin/install_nix --nax) is built once. See
  # includes/binary-cache.nix.
  dotbox.binaryCache.serve = true;

  # This machine is a --build-host for other nix machines. If we let nix-daemon
  # pick the number of concurrent build jobs, this machine will often encounter
  # an OOM situation on larger build jobs. Limit the nuber of concurrent build
  # processes to just a couple, and the halve the number of cores from the max
  # so that jellyfin and other services have resources available.
  nix.settings = {
    max-jobs = 2;
    cores = 8;
  };

  # allow nax to build ARM packages (for raspberry pi or pine64)
  boot.binfmt.emulatedSystems = [ "aarch64-linux" ];

  # lsblk --output NAME,SIZE,TYPE,MOUNTPOINTS,UUID
  fileSystems."/mnt/ocean1" = {
    device = "/dev/disk/by-uuid/3a2123a9-49bf-4786-b815-84e191158c3e";
    fsType = "btrfs";
    options = [
      "defaults"
      "subvol=/"
    ];
  };

  fileSystems."/mnt/files" = {
    device = "/dev/disk/by-uuid/3a2123a9-49bf-4786-b815-84e191158c3e";
    fsType = "btrfs";
    options = [
      "defaults"
      "subvol=/@files"
    ];
  };

  # vault is a plain directory inside @files, so SnapRAID sees all of sdb as a
  # single data disk (see services.snapraid below). Bind mounted here so its
  # old path keeps working.
  fileSystems."/mnt/vault" = {
    device = "/mnt/files/vault";
    fsType = "none";
    options = [ "bind" ];
    depends = [ "/mnt/files" ];
  };

  fileSystems."/mnt/downloads" = {
    device = "/dev/disk/by-uuid/3a2123a9-49bf-4786-b815-84e191158c3e";
    fsType = "btrfs";
    options = [
      "defaults"
      "subvol=/@downloads"
    ];
  };

  fileSystems."/mnt/ocean2" = {
    device = "/dev/disk/by-uuid/0ee89dbe-0149-429e-9cb0-4481da7694d2";
    fsType = "btrfs";
    options = [
      "defaults"
      "subvol=/"
    ];
  };

  fileSystems."/mnt/backup" = {
    device = "/dev/disk/by-uuid/0ee89dbe-0149-429e-9cb0-4481da7694d2";
    fsType = "btrfs";
    options = [
      "defaults"
      "subvol=/@backup"
    ];
  };

  # Parity on sda (ocean2) protects everything SnapRAID scans on sdb (ocean1).
  # Single parity rebuilds one failed data disk, so each physical disk must be
  # exactly one data disk: with two data disks on sdb, losing sdb loses both
  # and parity can't rebuild either. With one, parity is effectively a copy.
  # SnapRAID doesn't cross subvolume boundaries, so everything to protect must
  # live inside @files (/mnt/files). /mnt/downloads isn't protected.
  services.snapraid = {
    enable = true;

    parityFiles = [
      "/mnt/backup/snapraid.parity"
    ];

    dataDisks = {
      d1 = "/mnt/files";
    };

    contentFiles = [
      "/mnt/backup/snapraid.content"
      "/mnt/ocean1/snapraid.content"
      "/home/carl/snapraid.content"
    ];
  };

  # Watch drive health (SMART) on all disks, checking every 30 minutes.
  # `-n standby,q` skips a check, quietly, when an HDD is spun down, so smartd
  # never wakes the sleeping IronWolfs. Warnings go to the journal
  # (`journalctl -u smartd`) and to logged in terminals via wall.
  services.smartd = {
    enable = true;
    defaults.monitored = "-a -n standby,q";
  };

  # The one open-webui, for every machine: it's unfree, so never in
  # cache.nixos.org, and compiles locally on every update. Listens on every
  # interface with the firewall closed, so it's reachable over the tailnet (a
  # trusted interface, see defaults.nix) and not from the LAN. Other hosts'
  # ollama (frix, nixd, xtv listen on the tailnet too) can be added under
  # Admin Settings > Connections, which open-webui keeps in its own database.
  services.open-webui = {
    enable = true;
    host = "0.0.0.0";
    port = 4141; # AI! AI!
    environment = {
      ANONYMIZED_TELEMETRY = "False";
      DO_NOT_TRACK = "True";
      SCARF_NO_ANALYTICS = "True";
    };
  };

  services.searx = {
    enable = true;
    environmentFile = "/var/lib/searx-secret/env";
    settings = {
      # They need Tor, and only log that they couldn't load
      use_default_settings.engines.remove = [ "ahmia" "torch" ];
      general.instance_name = "nax";
      server = {
        bind_address = "0.0.0.0";
        port = 8888;
        secret_key = "$SEARX_SECRET_KEY"; # from environmentFile, by envsubst
        limiter = false;
        public_instance = false;
      };
      search.formats = [ "html" "json" ];
    };
  };

  systemd.services.searx-secret = {
    description = "Generate SearXNG's secret key";
    wantedBy = [ "multi-user.target" ];
    unitConfig.ConditionPathExists = "!/var/lib/searx-secret/env";
    path = [ pkgs.openssl ];
    serviceConfig = {
      Type = "oneshot";
      StateDirectory = "searx-secret";
      StateDirectoryMode = "0700";
    };
    script = ''
      umask 077
      echo "SEARX_SECRET_KEY=$(openssl rand -hex 32)" > /var/lib/searx-secret/env.tmp
      mv /var/lib/searx-secret/env.tmp /var/lib/searx-secret/env
    '';
  };
  systemd.services.searx-init = {
    requires = [ "searx-secret.service" ];
    after = [ "searx-secret.service" ];
  };

  services.jellyfin =
    let
      configBaseDir = "/home/carl/.local/share/jellyfin";
    in
    {
      enable = true;
      openFirewall = true;
      user = "carl";
      dataDir = configBaseDir;
      logDir = "${configBaseDir}/log";
      cacheDir = "${configBaseDir}/cache";
      configDir = "${configBaseDir}/config";
    };

  services.seerr = {
    enable = true;
    openFirewall = true;
    # configDir = "/var/lib/jellyseerr/config"; # default
    # port = 5055; # default
    # **BROKEN**
    # This doesn't work because service user doesn't have write permissions to /home/carl
    # configDir = "/home/carl/.local/share/jellyseerr";
  };

  ## daily backup to obak/mrks script
  systemd.services."sync-to-offsites" = {
    script = "files --execute sync_nax_to_offsites";
    serviceConfig = {
      Type = "oneshot";
      User = "carl";
    };
    environment = rec {
      GEM_HOME = "/home/carl/.local/share/gems/nix";
      # mkForce needed to take precedence over default systemd PATH value.
      # Default PATH contains direct nix store paths to a few bin directories,
      #  like coreutils, but is missing a lot like ruby+rsync
      PATH = pkgs.lib.mkForce "/run/current-system/sw/bin:/home/carl/.local/bin";
    };
  };
  systemd.timers."sync-to-offsites" = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "daily";
      Persistent = true;
    };
  };

  # Decodes the folder-format Signal backups (backup v2) that syncthing brings
  # over from the phone. Replaces the old signal-decode job: Signal's 8.x
  # on-device backup upgrade retired the single-file .backup format, and with it
  # the signal-decode binary that job depended on.
  systemd.services."signal-decode-v2" = {
    script = "ruby /home/carl/projects/scratch/rb/signal_v2_decode_cronjob.rb";
    serviceConfig = {
      Type = "oneshot";
      User = "carl";
    };
    environment = {
      # mkForce needed to take precedence over default systemd PATH value.
      # Needs ruby, plus file(1) to identify decrypted attachments.
      PATH = pkgs.lib.mkForce "/run/current-system/sw/bin:/home/carl/.local/bin";
    };
  };
  systemd.timers."signal-decode-v2" = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*-*-* 05:00:00";
      Persistent = true;
    };
  };

  time.timeZone = "America/Chicago";

  # The release this machine was first installed with. Never change it.
  # Keep this machine up to date by itself: rebuild nightly from what's been
  # pushed to GitHub, instead of running bin/install_nix here. Its hardware
  # config is checked in, so the flake builds without a local checkout.
  # flake.lock isn't updated here; it builds whatever lock was last pushed
  # (bump it with `bin/install_nix --update` elsewhere, then push).
  # system.autoUpgrade = {
  #   enable = true;
  #   flake = "github:carlzulauf/dotbox?dir=nix#nax";
  #   operation = "boot"; # or "switch" to activate right away
  #   dates = "04:00";
  #   randomizedDelaySec = "45min";
  #   allowReboot = false; # true (with rebootWindow) to boot into it unattended
  # };

  system.stateVersion = "24.05";
}
