# phx: GPD Win Max 2 (2023), Ryzen 7 7840U, one 2 TB NVMe SSD.
#
# Hand-written, like nirvm's: phx was reinstalled onto a blank disk, with no
# old install left to generate this from. The disk layout is disko's, which
# also partitions the SSD from the installer stick (installer.nix, see
# docs/rise-of-phx), so the two can't disagree. bin/install_nix leaves this
# file alone. Don't replace it with nixos-generate-config output; diff
# against `nixos-generate-config --no-filesystems --show-hardware-config`
# and fold in what's missing instead.
{ config, lib, modulesPath, disko, ... }:

{
  imports = [
    (modulesPath + "/installer/scan/not-detected.nix")
    disko.nixosModules.disko
  ];

  # The usual set for an AMD laptop with USB4, erring wide: modules the
  # hardware doesn't need are just never loaded. Either card reader driver.
  boot.initrd.availableKernelModules = [
    "nvme" "xhci_pci" "thunderbolt" "usb_storage" "usbhid" "sd_mod"
    "sdhci_pci" "rtsx_pci_sdmmc"
  ];
  boot.kernelModules = [ "kvm-amd" ];

  disko.devices.disk.main = {
    type = "disk";
    # The only NVMe disk in phx. Partitions are mounted by partlabel, so this
    # only matters to the installer, which also checks DMI and the disk count.
    device = "/dev/nvme0n1";
    content = {
      type = "gpt";
      partitions = {
        ESP = {
          size = "1G";
          type = "EF00";
          content = {
            type = "filesystem";
            format = "vfat";
            mountpoint = "/boot";
            mountOptions = [ "umask=0077" ];
          };
        };
        root = {
          size = "100%";
          content = {
            type = "filesystem";
            format = "ext4";
            mountpoint = "/";
          };
        };
      };
    };
  };

  nixpkgs.hostPlatform = lib.mkDefault "x86_64-linux";
  hardware.cpu.amd.updateMicrocode = lib.mkDefault config.hardware.enableRedistributableFirmware;
}
