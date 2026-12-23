{ config, pkgs, lib, ... }:

with lib;

let
  cfg = config.services.steamfree;

  # FreePackages is the ASF plugin that watches Steam for packages that become
  # free and redeems them. It is pinned to 1.7.1.2 on purpose: that is the
  # newest release still built against ArchiSteamFarm 6.x, which is what nixpkgs
  # ships (6.3.11.7). The 1.7.2.x releases target ASF 7 and their Linux asset is
  # named FreePackages-V7.zip, so bump both together or the plugin fails to load.
  freePackagesVersion = "1.7.1.2";

  freePackagesPlugin = pkgs.stdenvNoCC.mkDerivation {
    pname = "FreePackages";
    version = freePackagesVersion;
    src = pkgs.fetchurl {
      url = "https://github.com/Citrinate/FreePackages/releases/download/${freePackagesVersion}/FreePackages.zip";
      hash = "sha256-dyXNiL8Bu3//FPoBzAsOK5cM6BT3HzDzhrJt2IwgrZw=";
    };
    nativeBuildInputs = [ pkgs.unzip ];
    # The zip is flat (FreePackages.dll plus locale folders) and unpackPhase
    # refuses archives that expand to more than one top-level entry.
    dontUnpack = true;
    installPhase = ''
      runHook preInstall
      mkdir -p $out
      unzip -q -o $src -d $out
      runHook postInstall
    '';
  };

  # ASF writes one journal line per successful activation. The plugin logs them
  # through ASF's logger, which prefixes each message with the calling method
  # name, so "ClaimFreeSub()" / "ClaimFreeApp()" in the line identifies a claim
  # independently of the localized message text. Failed claims are logged only
  # at debug level, and "OK" in the line separates them from the rest.
  claimLineScript = pkgs.writeShellScript "steamfree-notify-line" ''
    set -u
    line=$1
    notify=''${STEAMFREE_NOTIFY_SEND:-${pkgs.libnotify}/bin/notify-send}

    case "$line" in
      *"ClaimFreeApp()"* | *"ClaimFreeSub()"*) ;;
      *) exit 0 ;;
    esac
    case "$line" in
      *OK*) ;;
      *) exit 0 ;;
    esac

    if ! [[ "$line" =~ (app|sub)/([0-9]+) ]]; then
      exit 0
    fi
    license="''${BASH_REMATCH[1]}/''${BASH_REMATCH[2]}"

    # Best effort: the journal only carries the license id, not the title.
    # Both kinds are looked up, because the plugin's DLC claims arrive as
    # sub/<id>, and those names only exist on the package endpoint (the app
    # endpoint answers success:false for a package id).
    kind=''${license%%/*}
    id=''${license#*/}
    case "$kind" in
      app) url="https://store.steampowered.com/api/appdetails?appids=$id&cc=us&l=english&filters=basic" ;;
      *) url="https://store.steampowered.com/api/packagedetails?packageids=$id&cc=us&l=english" ;;
    esac
    name=$(${pkgs.curl}/bin/curl -fsS --max-time 10 "$url" 2>/dev/null \
      | ${pkgs.jq}/bin/jq -r --arg id "$id" '.[$id].data.name // empty' 2>/dev/null) || name=""
    game=$license
    if [ -n "$name" ]; then
      game="$name [$license]"
    fi

    "$notify" --app-name "Steam Free Packages" --icon steam \
      "Free Steam package claimed" "$game"
  '';

  claimNotifyScript = pkgs.writeShellScript "steamfree-notify" ''
    set -u
    export DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$(id -u)/bus"

    ${pkgs.systemd}/bin/journalctl --follow --lines=0 --unit=archisteamfarm --output=cat \
      --grep 'ClaimFree(App|Sub)' \
      | while IFS= read -r line; do
        ${claimLineScript} "$line" || true
      done
  '';
in
{
  options.services.steamfree = {
    enable = mkOption {
      type = types.bool;
      # Self-configuring on purpose: no host file has to mention this module.
      # Only the desktop that plays gets it, because ASF may not log in to the
      # same Steam account from two machines at once.
      default = config.networking.hostName == "moonbeauty";
      description = ''
        Redeem free Steam packages with ArchiSteamFarm and the FreePackages
        plugin. On by default on moonbeauty, so importing this file is the whole
        setup; set it to false to opt out.
      '';
    };

    account = mkOption {
      type = types.str;
      default = "askmoonburst";
      example = "askmoonburst";
      description = ''
        Steam login name for the account that should collect the games. Also
        used as the ASF bot name, i.e. the file name in ASF's config folder.
        This is the name from Steam's loginusers.vdf, not the persona name.
      '';
    };

    passwordFile = mkOption {
      type = with types; nullOr str;
      default = null;
      example = "/var/lib/archisteamfarm/secrets/steam-password";
      description = ''
        Path to a file holding the Steam password. Give it as a plain string
        (not a path literal) so Nix does not copy the secret into the store. The
        file needs mode 600 and must be readable by the `archisteamfarm` user.

        Left at null, log in through the ASF web interface on
        http://127.0.0.1:1242/ instead -- which is also the only way to enter the
        Steam Guard code the first time.
      '';
    };

    dataDir = mkOption {
      type = types.str;
      default = "/var/lib/archisteamfarm";
      description = "ASF home directory. Recreated with mode 700 if under /var/lib.";
    };

    notify = mkOption {
      type = types.bool;
      default = true;
      description = ''
        Send a desktop notification (in the logged-in session, via notify-send)
        for every free package the plugin manages to claim.
      '';
    };

    botSettings = mkOption {
      type = types.attrs;
      default = { };
      example = {
        FreePackagesFilters = [
          { NoCostOnly = true; }
          { Categories = [ 29 ]; }
        ];
      };
      description = ''
        Extra FreePackages/ASF bot settings, merged over the defaults. Filters and
        their meanings are documented in the FreePackages README; without filters
        the plugin claims every free package except demos and playtests.
      '';
    };
  };

  config = mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.account != "";
        message = "services.steamfree.account must be your Steam login name.";
      }
    ];

    services.archisteamfarm = {
      enable = true;
      inherit (cfg) dataDir;
      bots = {
        "${cfg.account}" = {
          username = cfg.account;
          inherit (cfg) passwordFile;
          settings = {
            # Claim free packages with this bot...
            EnableFreePackages = true;
            # Claim free packages even while a game is running. The plugin can
            # pause here instead, but that also pauses whenever the Steam client
            # is merely open, which is most of the time on this desktop -- and a
            # short-lived free-to-keep promo would then be missed entirely.
            PauseFreePackagesWhilePlaying = false;
            # FarmPriorityQueueOnly: never farm trading cards on its own. Nothing
            # is in the farming queue, so ASF only stays logged in and leaves
            # playtime alone; `fq add` would re-enable farming for one game.
            FarmingPreferences = 8;
            # Only packages worth having: the plugin's own "generally useful"
            # filter -- limited-time free games and +1s (NoCostOnly), games with
            # trading cards (category 29), and free DLC. Note this drops "free"
            # applications, tools, videos and soundtracks.
            #
            # Filters are OR'd and each is checked on its own, so every filter
            # repeats what must never be claimed: demos (IgnoredTypes defaults to
            # matching only while a filter leaves the field unset) and free
            # weekends (a no-cost package, so NoCostOnly alone would let them in).
            FreePackagesFilters = [
              {
                NoCostOnly = true;
                IgnoredTypes = [ "Demo" ];
                IgnoreFreeWeekends = true;
              }
              {
                Categories = [ 29 ];
                IgnoredTypes = [ "Demo" ];
                IgnoreFreeWeekends = true;
              }
              {
                Types = [ "DLC" ];
                IgnoredTypes = [
                  "Demo"
                  "Game"
                  "Application"
                ];
                IgnoreFreeWeekends = true;
              }
            ];
          } // cfg.botSettings;
        };
      };
    };

    # ASF loads plugins from <dataDir>/plugins/<plugin>/<plugin>.dll and the
    # nixpkgs module does not manage that folder. The store is read-only, so drop
    # a writable copy in place, and re-copy only when the pinned version changes
    # (the plugin may keep its own queue state next to the DLL).
    systemd.services.archisteamfarm.preStart = mkAfter ''
      mkdir -p plugins
      if [ "$(cat plugins/FreePackages/.version 2>/dev/null)" != "${freePackagesVersion}" ]; then
        rm -rf plugins/FreePackages
        mkdir -p plugins/FreePackages
        cp -r ${freePackagesPlugin}/. plugins/FreePackages/
        # Store paths are read-only, which would also make every copied directory
        # read-only and break removal on the next bump (and any state the plugin
        # wants to keep next to its DLL).
        chmod -R u+w plugins/FreePackages
        echo "${freePackagesVersion}" > plugins/FreePackages/.version
      fi
    '';

    # The notifier has to read the system journal (ASF is a system service) and
    # talk to the session bus, so it runs as a user service in the desktop
    # session. It follows the unit, so ASF restarts do not blind it.
    systemd.user.services.steamfree-notify = mkIf cfg.notify {
      description = "Notify when ASF claims a free Steam package";
      unitConfig.ConditionUser = "moonburst";
      wantedBy = [ "default.target" ];
      serviceConfig = {
        ExecStart = "${claimNotifyScript}";
        Restart = "always";
        RestartSec = 5;
      };
    };
  };
}
