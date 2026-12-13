{ config, pkgs, lib, ... }:

{
  # 1. Podman backend (needed for OCI containers + auto-update + auto-prune)
  virtualisation.podman = {
    enable = true;
    dockerCompat = true;
    defaultNetwork.settings.dns_enabled = lib.mkForce false;

    autoPrune = {
      enable = true;
      dates = "weekly";
    };
  };

  # Podman Auto-Update Timer
  systemd.timers.podman-auto-update = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "weekly";
      Persistent = true;
    };
  };

  # 2. The miner web UIs have no authentication, so they are deliberately NOT
  # opened in the firewall: from the LAN they are unreachable. tailscale0 is a
  # trusted interface, so the UIs stay usable from your own devices at
  # http://100.126.102.63:5800 (MoonBurst) and :5801 (Berrydrop).

  # 2b. No Twitch password on disk. The web UI saves whatever you type into
  # config.json, so a password entered once would sit there in cleartext across
  # reboots. Strip it on every activation and let the saved device session
  # (cookies/ + imported-session.json) carry the login; when that expires, sign
  # in through the UI's device-code flow, which stores a token instead of a
  # password. The restart makes the running process pick up the stripped config.
  system.activationScripts.twitch-miner-no-plaintext.text = ''
    for acct in main berrydrop; do
      cfg=/var/lib/twitch-drops-miner/$acct/config.json
      [ -f "$cfg" ] || continue
      ${pkgs.python3}/bin/python3 -c 'import json,sys
p=sys.argv[1]
try:
    d=json.load(open(p))
except Exception:
    sys.exit(0)
if isinstance(d,dict) and d.get("password"):
    d["password"]=""
    json.dump(d,open(p,"w"),indent=2)
    print("twitch-miner: cleared stored Twitch password in "+p)' "$cfg" || true
      chown 1000:100 "$cfg" 2>/dev/null || true
      chmod 600 "$cfg" 2>/dev/null || true
    done
  '';

  # 3. Writable data dirs. The containers run as root but the app writes as
  # uid 1000, so the directories must belong to that uid. 0700 rather than 0777:
  # config.json holds the Twitch username and password in cleartext, and the old
  # world-writable mode let any local account swap in a config the miner obeys.
  # The directory mode is what protects the files, since the app rewrites them
  # with its own umask whenever a setting changes.
  systemd.tmpfiles.rules = [
    "d /var/lib/twitch-drops-miner 0700 1000 users -"
    "d /var/lib/twitch-drops-miner/main 0700 1000 users -"
    "d /var/lib/twitch-drops-miner/berrydrop 0700 1000 users -"
    "z /var/lib/twitch-drops-miner/main/config.json 0600 - - -"
    "z /var/lib/twitch-drops-miner/main/settings.json 0600 - - -"
    "z /var/lib/twitch-drops-miner/main/cookies.jar 0600 - - -"
    "z /var/lib/twitch-drops-miner/berrydrop/config.json 0600 - - -"
    "z /var/lib/twitch-drops-miner/berrydrop/settings.json 0600 - - -"
    "z /var/lib/twitch-drops-miner/berrydrop/cookies.jar 0600 - - -"
  ];

  # 4. Declarative OCI containers
  virtualisation.oci-containers = {
    backend = "podman";
    containers = {
      "twitch-miner" = {
        image = "docker.io/dungfu/twitch-drops-miner:latest";
        extraOptions = [ "--dns=10.88.0.1" ];
        autoStart = true;
        labels = {
          "io.containers.autoupdate" = "registry";
        };
        ports = [
          "8082:8082"
          "5800:5800"
        ];
        volumes = [
          "/var/lib/twitch-drops-miner/main:/TwitchDropsMiner/config"
        ];
        environment = {
          TZ = "America/Chicago";
        };
      };

      "twitchminer-berrydrop" = {
        image = "docker.io/dungfu/twitch-drops-miner:latest";
        extraOptions = [ "--dns=10.88.0.1" ];
        autoStart = true;
        labels = {
          "io.containers.autoupdate" = "registry";
        };
        ports = [
          "8084:8082"
          "5801:5800"
        ];
        volumes = [
          "/var/lib/twitch-drops-miner/berrydrop:/TwitchDropsMiner/config"
        ];
        environment = {
          TZ = "America/Chicago";
        };
      };
    };
  };

  # 5. Passwordless sudo for podman (used by the miner's auto-heal + by you for management)
  security.sudo.extraRules = [
    {
      users = [ "moonburst" ];
      commands = [
        {
          command = "/run/current-system/sw/bin/podman";
          options = [ "NOPASSWD" ];
        }
        {
          command = "${pkgs.podman}/bin/podman";
          options = [ "NOPASSWD" ];
        }
      ];
    }
  ];
}
