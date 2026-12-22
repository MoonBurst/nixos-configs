{ pkgs, config, lib, nixpkgs-unstable, inputs, ... }:

let
  unstable = import nixpkgs-unstable {
    system = pkgs.stdenv.hostPlatform.system;
    config.allowUnfree = true;
  };

  horizon-electron = pkgs.writeShellScriptBin "horizon-electron" ''
    exec ${inputs.horizon.packages.${pkgs.stdenv.hostPlatform.system}.horizon-electron}/bin/horizon-electron --ozone-platform=wayland --password-store=gnome-libsecret "$@"
  '';

  # The upstream dusklight flake turns on FETCHCONTENT_FULLY_DISCONNECTED but
  # does not pass the libcurl source that borealis now vendors. Give it the
  # exact curl 8.22.0 tarball that borealis asks for.
  borealisCurlSrc = pkgs.runCommand "borealis-curl-8.22.0-src" { } ''
    mkdir -p $out
    tar -xJf ${pkgs.fetchurl {
      url = "https://github.com/curl/curl/releases/download/curl-8_22_0/curl-8.22.0.tar.xz";
      hash = "sha256-9+866KIuUh8omAP+k1Q+tkwym1iqc6niJN/ZFaKl9Pc=";
    }} -C $out --strip-components=1
  '';

  # Same problem for PicoSHA2, which the build fetches even without code mods.
  picosha2Src = pkgs.runCommand "picosha2-1.0.1-src" { } ''
    mkdir -p $out
    tar -xzf ${pkgs.fetchurl {
      url = "https://github.com/okdshin/PicoSHA2/archive/refs/tags/v1.0.1.tar.gz";
      hash = "sha256-mYMTZUQjTlc/4HzBoi/fl4rXl5BD574ukIL21Jkf+Kg=";
    }} -C $out --strip-components=1
  '';

  # Sable desktop has no add-email UI and its recovery flow opens a browser.
  # Inject the same in-app recovery/email script used by the web Sable vhost
  # into the static dist files; app.asar and Electron stay unchanged.
  customSableJs = pkgs.writeText "custom-sable.js" (builtins.readFile ../common/custom-sable.js);
  sableDesktopBase = inputs.sable.packages.${pkgs.stdenv.hostPlatform.system}.sable-desktop;
  sableDesktop = pkgs.runCommand "sable-desktop-moonburst" { } ''
    mkdir -p $out/bin $out/share
    cp -a ${sableDesktopBase}/share/. $out/share/
    cp -a ${sableDesktopBase}/bin/sable $out/bin/sable
    chmod -R u+w $out/share $out/bin
    cp ${customSableJs} $out/share/sable/dist/custom-sable.js
    for f in $out/share/sable/dist/*.html; do
      ${pkgs.gnused}/bin/sed -i 's#</head>#<script src="/custom-sable.js?v=20261221c"></script></head>#' "$f"
    done
    ${pkgs.gnused}/bin/sed -i "s#${sableDesktopBase}#$out#g" $out/bin/sable
    if [ -d $out/share/applications ]; then
      ${pkgs.gnused}/bin/sed -i "s#${sableDesktopBase}#$out#g" $out/share/applications/*.desktop
    fi
  '';

  # Code mods need funchook (fetches capstone over the network) and a downloaded
  # symgen binary, so they cannot build in the Nix sandbox. Turn them off.
  dusklight = inputs.dusklight.packages.${pkgs.stdenv.hostPlatform.system}.dusklight.overrideAttrs (old: {
    cmakeFlags = (old.cmakeFlags or [ ]) ++ [
      "-DFETCHCONTENT_SOURCE_DIR_BOREALIS_CURL=${borealisCurlSrc}"
      "-DFETCHCONTENT_SOURCE_DIR_PICOSHA2=${picosha2Src}"
      "-DDUSK_ENABLE_CODE_MODS=OFF"
    ];
    postPatch = (old.postPatch or "") + ''
      # Dawn's C++ wrapper only accepts plain (non-noexcept) lambdas here.
      substituteInPlace extern/aurora/lib/webgpu/gpu.cpp \
        --replace-fail "[](std::span<const std::byte> key, std::span<std::byte> value) noexcept -> size_t {" "[](std::span<const std::byte> key, std::span<std::byte> value) -> size_t {" \
        --replace-fail "[](std::span<const std::byte> key, std::span<const std::byte> value) noexcept {" "[](std::span<const std::byte> key, std::span<const std::byte> value) {"
      # With GCC 15, including nlohmann/json.hpp after cxxopts fails to
      # instantiate its bool constructor. Put nlohmann first in the two files
      # that include it after dusk/logging.h (which pulls in cxxopts).
      substituteInPlace src/dusk/config.cpp src/dusk/imgui/ImGuiStateShare.cpp \
        --replace-fail '#include "dusk/logging.h"' '#include <nlohmann/json.hpp>
#include "dusk/logging.h"'
    '';
  });

  # Squadala! is the only launcher for Ocarina of Time here: the co-op kit
  # with the randomizer mod. Wrap it so the kit never writes its own menu
  # entries (such as "Squadala Local Co-op"), and the menu entry below is
  # the one place that starts it.
  squadalaBase = inputs.squadala.packages.${pkgs.stdenv.hostPlatform.system}.squadala-launcher;
  squadala = pkgs.writeShellScriptBin "squadala" ''
    export OOT_COOP_NO_SHORTCUT=1
    exec ${squadalaBase}/bin/squadala "$@"
  '';

in
{
  home.packages = with pkgs; [
    horizon-electron

    # --- Unstable Packages ---
    unstable.dolphin-emu
    unstable.archipelago
    unstable.poptracker
    #unstable.quickshell
    sableDesktop
    inputs.llm-agents.packages.${pkgs.stdenv.hostPlatform.system}.freebuff
    inputs.luffy.packages.${pkgs.stdenv.hostPlatform.system}.luffy
    squadala
    dusklight

    # --- Communication & Social ---
    jami
    nicotine-plus
    mission-center

    # --- Media & Graphics ---
    krita
    lmstudio

    # --- System & Utilities ---
    btrfs-assistant

    # --- Gaming & Compatibility ---
    unstable.protonup-qt

    # --- 3D Printing & CAD ---
    cura-appimage
    orca-slicer
    openscad
  ];

  # --- Desktop Entry for Launcher ---
  xdg.desktopEntries = {
    squadala = {
      name = "Squadala";
      genericName = "Ocarina of Time co-op randomizer";
      comment = "Ocarina of Time co-op randomizer on Longshot: host or join in the game";
      exec = "${squadala}/bin/squadala";
      icon = "${config.home.homeDirectory}/.local/share/squadala-launcher/kit/data/squadala-icon.png";
      terminal = false;
      categories = [ "Game" ];
      settings = {
        StartupWMClass = "squadala";
      };
    };
    horizon = {
      name = "Horizon";
      genericName = "Horizon Launcher";
      exec = "${horizon-electron}/bin/horizon-electron --render-node-override=/dev/dri/renderD129 %U";
      icon = "fchat-horizon";
      terminal = false;
      categories = [ "Game" ];
    };
  };
}
