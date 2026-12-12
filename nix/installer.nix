# The installer stick for one host (docs/rise-of-phx): a live GNOME ISO that
# carries the host's prebuilt system and disko script, so `install-<host>`
# wipes its disk and installs it with no network and no evaluation.
#
# `target` is the host's nixosConfiguration (mkInstaller in flake.nix). Build
# it with bin/installer_stick, which also makes the encrypted payload of repo
# bundles this reads from $INSTALLER_PAYLOAD (so the build is --impure).
{ config, lib, pkgs, modulesPath, target, ... }:
let
  host = target.config.networking.hostName;
  toplevel = target.config.system.build.toplevel;
  # unmount, wipe, partition, mkfs and mount on /mnt, with every tool it needs
  diskoScript = target.config.system.build.destroyFormatMount;
  disk = target.config.disko.devices.disk.main.device;
  user = "carl";

  # Refuse to run on anything but the host's hardware: a glob on
  # /sys/class/dmi/id/product_name, or null to skip the check.
  dmiProducts = {
    phx = "G1619-*"; # GPD Win Max 2
  };
  dmiProduct = dmiProducts.${host} or null;

  # age-encrypted tarball of git bundles and repos.txt, from bin/installer_stick.
  # Pure evaluation sees "" here, and the ISO is built without one.
  payload = builtins.getEnv "INSTALLER_PAYLOAD";
  payloadOnIso = "/iso/rise/payload.tar.age";

  install = pkgs.writeShellApplication {
    name = "install-${host}";
    runtimeInputs = with pkgs; [
      age git gnutar gnugrep coreutils util-linux
      # the live system's own, rather than whatever PATH sudo leaves
      config.system.build.nixos-install
      pkgs.nixos-enter
    ];
    text = ''
      [[ $EUID -eq 0 ]] || exec sudo "$0" "$@"

      fail() { echo "install-${host}: $*" >&2; exit 1; }

      ${lib.optionalString (dmiProduct != null) ''
        product=$(cat /sys/class/dmi/id/product_name)
        # shellcheck disable=SC2053 # a glob, on purpose
        [[ $product == ${dmiProduct} ]] || fail "this is a '$product', not ${host} (${dmiProduct})"
      ''}
      [[ -b ${disk} ]] || fail "no ${disk} here"
      nvmes=$(lsblk --nodeps --noheadings --output NAME | grep -c '^nvme' || true)
      [[ $nvmes -eq 1 ]] || fail "expected exactly one NVMe disk, found $nvmes"
      [[ -f ${payloadOnIso} ]] || fail "no ${payloadOnIso}: build the stick with bin/installer_stick"

      echo
      lsblk --output NAME,SIZE,MODEL,SERIAL,FSTYPE,LABEL ${disk}
      echo
      read -rp "Everything on ${disk} will be erased. Type '${host}' to continue: " answer
      [[ $answer == "${host}" ]] || fail "not confirmed, nothing changed"

      # Decrypt before touching the disk, so a wrong passphrase stops here.
      work=$(mktemp -d)
      trap 'rm -rf "$work"' EXIT
      echo "Payload passphrase:"
      age --decrypt ${payloadOnIso} | tar -C "$work" -x
      [[ -f $work/repos.txt ]] || fail "payload has no repos.txt"

      echo ">>> Partitioning and formatting ${disk}"
      ${lib.getExe diskoScript} --yes-wipe-all-disks

      echo ">>> Installing ${toplevel}"
      nixos-install --system ${toplevel} --no-root-passwd --no-channel-copy

      echo ">>> Cloning repos into ~${user}/projects"
      projects=/mnt/home/${user}/projects
      mkdir -p "$projects"
      while read -r name url branch; do
        git clone --branch "$branch" "$work/$name.bundle" "$projects/$name"
        git -C "$projects/$name" remote set-url origin "$url"
      done < "$work/repos.txt"

      echo ">>> Setting up ${user}"
      # runuser, not su: setuid wrappers aren't set up inside nixos-enter
      nixos-enter --root /mnt -c '
        export PATH=/run/current-system/sw/bin
        chown -R ${user}:users /home/${user}
        echo "Login password for ${user}:"
        until passwd ${user}; do :; done
        runuser -u ${user} -- env HOME=/home/${user} USER=${user} \
          /home/${user}/projects/dotbox/bin/install_dotfiles --yes
      '

      echo
      echo "Done. Remove the stick and reboot."
    '';
  };
in
{
  imports = [ "${modulesPath}/installer/cd-dvd/installation-cd-graphical-gnome.nix" ];

  # The host's whole system and partitioning script, already built, so
  # nixos-install copies them from the stick.
  isoImage.storeContents = [ toplevel diskoScript ];
  # The default, zstd -19, crawls over a whole desktop closure; -6 is much
  # faster to build for a slightly bigger image.
  isoImage.squashfsCompression = "zstd -Xcompression-level 6";
  isoImage.contents = lib.optional (payload != "") {
    source = builtins.path { path = payload; name = "payload.tar.age"; };
    target = "/rise/payload.tar.age";
  };
  image.baseName = lib.mkForce "install-${host}-${config.system.nixos.label}";

  environment.systemPackages = [ install ];

  networking.hostName = "install-${host}";
}
