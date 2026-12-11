{ config, pkgs, ... }:

{
  # Fixes kernel memory defragmentation stutters
  boot.kernelParams = [ "transparent_hugepage=madvise" ];

  # Ultra fast zero overhead ZRAM memory pool
  #
  # zstd, not lzo-rle. Measured on this host: lzo-rle held 14.1G of swapped
  # data in 6.07G of RAM (2.32:1) and was getting worse as the device filled.
  #
  # zstd measured 2.79:1 here under real pressure (4.26G of swapped data held
  # in 1.59G of RAM), against 2.32-2.62:1 for lzo-rle on the same host. That is
  # a real but modest 6-20% gain, NOT the 3.5-4.5:1 predicted when this was
  # switched over. Anonymous pages from a game client and Electron are full of
  # incompressible data (textures, JIT code, already-packed assets), which caps
  # the ratio well below what generic "anonymous memory" benchmarks suggest.
  #
  # Keep it anyway: zstd costs nothing on an idle CPU, and every percent of
  # ratio is free RAM. At 4.26G parked it frees 2.66G of RAM; a full 31.3G
  # device would free roughly 20G. But compression is not what sets the memory
  # ceiling on this host -- the game client's growth is.
  #
  # The previous approach -- lzo-rle primary plus a 15s watcher that marked all
  # pages idle and recompressed `type=idle` with zstd -- could not catch up:
  # under continuous swap churn almost no page stays untouched for the 90s
  # idle window, so each cycle converted a negligible slice while new
  # swap-outs kept arriving as lzo-rle. Compressing everything up-front is
  # both simpler and strictly better here. CPU is idle (16 cores, PSI ~0.01),
  # so zstd's extra cost is free.
  zramSwap = {
    enable = true;
    algorithm = "zstd";
    memoryPercent = 100;
  };

  # KSM was enabled here and then removed -- it measured zero.
  #
  # With ksmd running for 10+ minutes: pages_scanned=0, full_scans=0,
  # pages_sharing=0. KSM only walks VMAs explicitly marked MADV_MERGEABLE,
  # nothing on this host opts in, and kernel 7.3 exposes no cgroup
  # memory.ksm file to force it on wholesale. It merged nothing, so the
  # ksmd wakeups are pure overhead.
  #
  # (The tmpfiles rules that used to live here were also malformed -- `w`
  # takes mode/user/group/age/argument, and only four fields were given, so
  # systemd-tmpfiles rejected them with "Write file requires argument".)

  # Steam and gaming integration
  programs.steam.enable = true;
  programs.gamemode.enable = true;

  # Low latency kernel memory tuning and reserve thresholds
  boot.kernel.sysctl = {
    "vm.swappiness" = 150;
    "vm.compaction_proactiveness" = 0;
    "vm.page-cluster" = 0;
    "vm.watermark_boost_factor" = 0;
    "vm.min_free_kbytes" = 524288;
    "vm.watermark_scale_factor" = 300;
  };

  # Disable disk swap
  swapDevices = [ ];
}
