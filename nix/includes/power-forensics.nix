# Flight recorder for a machine that shuts off without a trace (phx, on
# battery). A sudden power cut loses whatever was still in the page cache, so
# the usual logs stop minutes before the actual death. Everything here is
# written to disk as it happens instead.
#
#   powerlog.service      one sample a second (battery V/A/W/%, package power,
#                         Tctl/edge/NVMe/Wi-Fi temps, fan, clocks, load, top
#                         processes, hhd's TDP) to /var/log/powerlog/<boot>.csv,
#                         fsynced line by line; logs the RAM speed and VRAM size
#                         (BIOS settings) to the journal when it starts
#   powerlog-marker       at boot, a postmortem of the previous boot in
#                         /var/log/powerlog/postmortem-<boot>.txt and the
#                         journal: clean shutdown or not, whether the RTC reset
#                         (the board lost all power, battery cut included), its
#                         RAM speed and VRAM size in both boots, its last
#                         minutes of samples, panics and hardware errors;
#                         at shutdown, marks the boot clean
#   journald              syncs every second instead of every five minutes
#   pstore + rasdaemon    kernel panics land in EFI vars (archived by
#                         systemd-pstore), MCEs and PCIe AER errors in rasdaemon
#
#   $ journalctl -t powerlog-postmortem       one line per boot
#   $ journalctl -u powerlog -g 'memory config'   RAM speed and VRAM per boot
#   $ powerlog report [--last 600]            thermals/battery of this boot
#   $ powerlog report /var/log/powerlog/<boot>.csv
#   $ powerlog tail                           follow live
{ pkgs, ... }:
let
  powerlog = pkgs.writeShellScriptBin "powerlog" ''
    exec ${pkgs.python3}/bin/python3 -I ${./powerlog.py} "$@"
  '';
in
{
  environment.systemPackages = [ powerlog pkgs.stress-ng ];

  systemd.services.powerlog = {
    description = "Power and thermal flight recorder";
    wantedBy = [ "multi-user.target" ];
    after = [ "local-fs.target" ];
    path = [ pkgs.dmidecode ];
    serviceConfig = {
      ExecStart = "${powerlog}/bin/powerlog run";
      Restart = "always";
      RestartSec = 2;
      # it must keep sampling while the machine is pegged
      Nice = -5;
    };
  };

  systemd.services.powerlog-marker = {
    description = "Postmortem of the previous boot; clean-shutdown marker";
    wantedBy = [ "multi-user.target" ];
    after = [ "local-fs.target" "systemd-journal-flush.service" "systemd-pstore.service" ];
    path = [ pkgs.systemd pkgs.rasdaemon pkgs.dmidecode ];
    # A restart on switch would mark this boot clean, then re-run the postmortem
    restartIfChanged = false;
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      SyslogIdentifier = "powerlog-postmortem";
      ExecStart = "${powerlog}/bin/powerlog postmortem";
      ExecStop = "${powerlog}/bin/powerlog mark-clean";
    };
  };

  services.journald.settings.Journal = {
    Storage = "persistent";
    SyncIntervalSec = "1s";
  };

  hardware.rasdaemon.enable = true;

  boot.kernel.sysctl = {
    # Reboot 10s after a panic instead of hanging on a frozen screen; the
    # panic's dmesg is already in EFI pstore by then.
    "kernel.panic" = 10;
    # Turn lockups into panics, so a freeze leaves a pstore record too.
    "kernel.softlockup_panic" = 1;
    "kernel.hardlockup_panic" = 1;
  };
}
