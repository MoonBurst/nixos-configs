{ config, pkgs, lib, inputs, ... }:

{
      imports = [
      ../common/default.nix
    #  ./automation.nix   # retired: the `agent` account and its sandbox are gone
    #                     # (also defined users.users.agent + llama-server)
    ./borg.nix
    ./ffmpeg.nix
    ./moonbeauty-hardware.nix
    ./mounts.nix
    ./sage.nix
    ./test.nix
    # Matrix data is copied from childsol. website-standby.nix imports the
    # website modules but gates them until the failover marker exists.
    ../childsol/website/website-standby.nix
    ./share-approver.nix
    ./sync-childsol.nix
    ./corectrl.nix
    ./sway-capture-patch.nix
  #  ./ai.nix
#    ./vm.nix
  ];

  home-manager.users.moonburst = {
    imports = [];
  };

  environment.sessionVariables = {
    WLR_DRM_DEVICES = "/dev/dri/card0";
  };

  environment.pathsToLink = [
    "/share/applications"
    "/share/xdg-desktop-portal"
  ];

  nix.settings.experimental-features = [ "nix-command" "flakes" ];
  networking.hostName = "moonbeauty";
  services.hardware.openrgb.enable = true;
  hardware.i2c.enable = true;

  programs.steam = {
    enable = true;
    dedicatedServer.openFirewall = true;
  };

  programs.gamemode.enable = true;
  programs.gamescope.capSysNice = true;
  hardware.steam-hardware.enable = true;

  programs.nix-ld = {
    enable = true;
    libraries = with pkgs; [
      stdenv.cc.cc.lib
      zlib
      SDL2
      libGL
      libX11
      libXext
      libXcursor
      libXi
      libXrandr
      libXfixes
      libXrender
      libxcb
      libxkbcommon
      wayland
      libdecor
      libpulseaudio
      alsa-lib
      vulkan-loader
    ];
  };

  programs.appimage = {
    enable = true;
    binfmt = true;
    package = inputs.nixpkgs-unstable.legacyPackages.${pkgs.stdenv.hostPlatform.system}.appimage-run.override { extraPkgs = p: [ p.libxshmfence ]; };
  };


  boot.kernel.sysctl = {
    "kernel.print_fatal_signals" = 0;
    "net.core.rmem_max" = 7500000;
    "net.core.wmem_max" = 7500000;
  };

  systemd.user.slices."steam-games" = {
    sliceConfig = {
      CPUAffinity = "2 3 4 5 6 7";
      MemorySwapMax = 0;
      CPUWeight = 1000;
    };
  };

  systemd.user.slices."app-steam" = {
    sliceConfig = {
      CPUAffinity = "2 3 4 5 6 7";
    };
  };

  system.stateVersion = "26.05";
}
