{ config, pkgs, ... }:

{
  networking.hostName = "childsol";

  imports = [
    ./childsol-hardware.nix
    ../common/default.nix
    ./website
    ./website/failover.nix
  ];

  # GRUB on the ADATA SSD. Use by-id: /dev/sda can become the USB stick.
  boot.loader.grub = {
    enable = true;
    device = "/dev/disk/by-id/ata-ADATA_SX900_2E1720034989";
    efiSupport = true;
    efiInstallAsRemovable = true;
  };
  boot.loader.efi.efiSysMountPoint = "/boot";


  system.stateVersion = "26.05";
}
