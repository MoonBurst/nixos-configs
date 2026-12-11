# --- theme.nix ---
{ pkgs, lib, inputs, config, ... }:

let
  colorScheme = {
    base00 = "#0f0f0f";
    base01 = "#0F0F0F";
    base02 = "#1a1a1a";
    base03 = "#003399";
    base04 = "#4D4E93";
    base05 = "#ffff00";
    base06 = "#EBDBB2";
    base07 = "#cccccc";
    base08 = "#ff0000";
    base09 = "#fe8019";
    base0A = "#FABD2F";
    base0B = "#545454";
    base0C = "#00995b";
    base0D = "#003399";
    base0E = "#675DDB";
    base0F = "#FF8019";
  };

  nightDiamondMoon = pkgs.runCommand "night-diamond-moon-cursor" { } ''
    mkdir -p $out/share/icons/Night-Diamond-Moon
    cp -r ${inputs.night-diamond-moon}/cursors $out/share/icons/Night-Diamond-Moon/cursors
    cp ${inputs.night-diamond-moon}/index.theme $out/share/icons/Night-Diamond-Moon/index.theme
  '';

  fallbackFonts = [
    "DejaVu Sans"
    "Symbola"
    "STIX Two Math"
    "STIX Two Text"
    "Noto Sans"
    "Noto Sans Symbols"
    "Noto Sans Symbols 2"
    "Noto Sans Egyptian Hieroglyphs"
    "Noto Sans Bamum"
    "Unifont"
    "Unifont Upper"
  ];
in
{
  imports = [ inputs.stylix.nixosModules.stylix ];

  programs.dconf.enable = true;
  programs.gdk-pixbuf.modulePackages = [ pkgs.librsvg ];

  environment.systemPackages = [
    inputs.moon-numix.packages.${pkgs.stdenv.hostPlatform.system}.default
    pkgs.glib
    pkgs.gsettings-desktop-schemas
    pkgs.quickshell
  ];

  fonts = {
    packages = with pkgs; [
      noto-fonts
      noto-fonts-cjk-sans
      noto-fonts-cjk-serif
      noto-fonts-color-emoji
      stix-two
      dejavu_fonts
      symbola
      unifont
      unifont_upper
    ];

    fontconfig = {
      enable = true;
      defaultFonts = {
        sansSerif = lib.mkAfter fallbackFonts;
        serif = lib.mkAfter fallbackFonts;
        monospace = lib.mkAfter fallbackFonts;
      };
      localConf = ''
        <?xml version="1.0"?>
        <!DOCTYPE fontconfig SYSTEM "urn:fontconfig:fonts.dtd">
        <fontconfig>
          <match target="pattern">
            <test name="charset" compare="contains">
              <charset>
                <int>0x25C9</int>
              </charset>
            </test>
            <edit name="family" mode="prepend" binding="strong">
              <string>DejaVu Sans</string>
              <string>Symbola</string>
            </edit>
          </match>
          <match target="pattern">
            <test name="charset" compare="contains">
              <charset>
                <int>0x20DD</int>
              </charset>
            </test>
            <edit name="family" mode="prepend" binding="strong">
              <string>DejaVu Sans</string>
              <string>Symbola</string>
            </edit>
          </match>
        </fontconfig>
      '';
    };
  };

  stylix = {
    enable = true;
    autoEnable = true;
    polarity = "dark";
    image = pkgs.runCommand "logo.png" { } "${pkgs.imagemagick}/bin/magick -size 1x1 xc:#1E1E1E $out";
    homeManagerIntegration = { autoImport = true; followSystem = true; };
    base16Scheme = colorScheme;

    icons = {
      enable = true;
      package = lib.mkForce inputs.moon-numix.packages.${pkgs.stdenv.hostPlatform.system}.default;
      dark = "Numix"; light = "Numix-Light";
    };

    cursor = { package = nightDiamondMoon; name = "Night-Diamond-Moon"; size = 48; };

    fonts = {
      sizes = { applications = 20; desktop = 20; popups = 20; };
      serif = { package = pkgs.roboto; name = "Roboto Serif"; };
      sansSerif = { package = pkgs.fira-sans; name = "Fira Sans"; };
      monospace = { package = pkgs.nerd-fonts.jetbrains-mono; name = "JetBrainsMono Nerd Font"; };
      emoji = { package = pkgs.noto-fonts-color-emoji; name = "Noto Color Emoji"; };
    };
  };

  home-manager.users.moonburst = {
    home.file.".local/share/icons/Numix".source = "${inputs.moon-numix.packages.${pkgs.stdenv.hostPlatform.system}.default}/share/icons/Numix";
    home.file.".local/share/icons/Numix-Light".source = "${inputs.moon-numix.packages.${pkgs.stdenv.hostPlatform.system}.default}/share/icons/Numix-Light";
  };
}
