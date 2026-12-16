{ config, pkgs, lib, ... }:

let
  websiteServices = [
    "postgresql"
    "postgresql-setup"
    "continuwuity"
    "continuwuity-smtp-uri"
    "mautrix-discord"
    "mautrix-discord-registration"
    "tumblr-bridge"
    "navidrome"
    "audiobookshelf"
    "microbin"
    "microbin-chunk-uploader"
    "matrix-registration-portal"
    "nginx"
    "cloudflared-tunnel"
  ];
  websiteUnits = map (name: "${name}.service") websiteServices;

  moonbeautyHost = "moonbeauty";
  moonbeautyHostKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIEYK26igcXy3uSzfdZcG2prior2bY92b2YNjyWYn4QlO root@nixos";
  sshKey = "/etc/ssh/ssh_host_ed25519_key";
  sshOpts = "-i ${sshKey} -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=4 -o StrictHostKeyChecking=yes -o UserKnownHostsFile=/etc/ssh/ssh_known_hosts";

  failbackPrepareScript = pkgs.writeShellScriptBin "website-failback-prepare" ''
    set -u
    MARKER=/run/website-primary-active
    ${pkgs.systemd}/bin/systemctl stop \
      cloudflared-tunnel.service nginx.service matrix-registration-portal.service \
      microbin-chunk-uploader.service microbin.service audiobookshelf.service \
      navidrome.service tumblr-bridge.service mautrix-discord.service \
      mautrix-discord-registration.service continuwuity.service \
      continuwuity-smtp-uri.service postgresql-setup.service postgresql.service >/dev/null 2>&1 || true
    ${pkgs.coreutils}/bin/rm -f "$MARKER" /run/website-primary-guard-paused /run/website-primary-guard-misses
    echo "website-failback-prepare: childsol is passive" >&2
    exit 0
  '';

  failbackActivateScript = pkgs.writeShellScriptBin "website-failback-activate" ''
    set -Eeuo pipefail
    MARKER=/run/website-primary-active
    if [ -e "$MARKER" ]; then
      exit 0
    fi
    on_exit() {
      rc=$?
      trap - EXIT
      if [ "$rc" -ne 0 ]; then
        ${pkgs.coreutils}/bin/rm -f "$MARKER"
        ${pkgs.systemd}/bin/systemctl stop \
          cloudflared-tunnel.service nginx.service matrix-registration-portal.service \
          microbin-chunk-uploader.service microbin.service audiobookshelf.service \
          navidrome.service tumblr-bridge.service mautrix-discord.service \
          mautrix-discord-registration.service continuwuity.service \
          continuwuity-smtp-uri.service postgresql-setup.service postgresql.service \
          >/dev/null 2>&1 || true
        echo "website-failback-activate: failed (rc=$rc)" >&2
      fi
      exit "$rc"
    }
    trap on_exit EXIT
    : > "$MARKER"
    ${pkgs.systemd}/bin/systemctl start postgresql.service
    ${pkgs.coreutils}/bin/sleep 2
    ${pkgs.systemd}/bin/systemctl start postgresql-setup.service \
      mautrix-discord-registration.service continuwuity-smtp-uri.service \
      continuwuity.service mautrix-discord.service tumblr-bridge.service \
      navidrome.service audiobookshelf.service microbin.service \
      microbin-chunk-uploader.service matrix-registration-portal.service \
      nginx.service cloudflared-tunnel.service
    echo "website-failback-activate: childsol is serving" >&2
  '';

  guardScript = pkgs.writeShellScript "website-primary-guard" ''
    set -u
    MARKER=/run/website-primary-active
    PAUSED=/run/website-primary-guard-paused
    MISSFILE=/run/website-primary-guard-misses
    PUBLIC_URL="https://moonburst.net/_matrix/client/versions"
    INTERNET_URL="https://www.cloudflare.com/cdn-cgi/trace"

    [ -e "$MARKER" ] || exit 0

    stop_local() {
      echo "website-primary-guard: class=$1; stopping childsol website" >&2
      ${pkgs.coreutils}/bin/rm -f "$MARKER" "$PAUSED" "$MISSFILE"
      ${pkgs.systemd}/bin/systemctl stop \
        cloudflared-tunnel.service nginx.service matrix-registration-portal.service \
        microbin-chunk-uploader.service microbin.service audiobookshelf.service \
        navidrome.service tumblr-bridge.service mautrix-discord.service \
        mautrix-discord-registration.service continuwuity.service \
        continuwuity-smtp-uri.service postgresql-setup.service postgresql.service \
        >/dev/null 2>&1 || true
    }

    start_local() {
      ${pkgs.systemd}/bin/systemctl start postgresql.service
      ${pkgs.coreutils}/bin/sleep 2
      ${pkgs.systemd}/bin/systemctl start \
        postgresql-setup.service mautrix-discord-registration.service \
        continuwuity-smtp-uri.service continuwuity.service mautrix-discord.service \
        tumblr-bridge.service navidrome.service audiobookshelf.service \
        microbin.service microbin-chunk-uploader.service \
        matrix-registration-portal.service nginx.service cloudflared-tunnel.service \
        >/dev/null 2>&1 || true
    }

    if [ -e "$PAUSED" ]; then
      # Check whether moonbeauty has taken over. Retry when Tailscale is
      # still reconnecting before we decide to resume childsol.
      for attempt in 1 2 3 4 5; do
        ${pkgs.openssh}/bin/ssh ${sshOpts} root@${moonbeautyHost} \
          "test -e /var/lib/website-standby/failover-active" >/dev/null 2>&1
        rc=$?
        if [ "$rc" -eq 0 ]; then
          stop_local "moonbeauty-active"
          exit 0
        fi
        if [ "$rc" -eq 1 ]; then
          break
        fi
        ${pkgs.coreutils}/bin/sleep 3
      done

      if ! ${pkgs.curl}/bin/curl -fsS --max-time 3 "$INTERNET_URL" >/dev/null 2>&1; then
        exit 0
      fi

      # If the public site is already up, moonbeauty is serving. Stay passive.
      if ${pkgs.curl}/bin/curl -fsS --max-time 3 "$PUBLIC_URL" 2>/dev/null \
           | ${pkgs.gnugrep}/bin/grep -q '"versions"'; then
        stop_local "moonbeauty-public"
        exit 0
      fi

      ${pkgs.coreutils}/bin/rm -f "$PAUSED" "$MISSFILE"
      start_local
      echo "website-primary-guard: Internet is back; resuming childsol website" >&2
      exit 0
    fi

    # If moonbeauty reports that it has taken over, stop immediately.
    ${pkgs.openssh}/bin/ssh ${sshOpts} root@${moonbeautyHost} \
      "test -e /var/lib/website-standby/failover-active" >/dev/null 2>&1
    if [ "$?" -eq 0 ]; then
      stop_local "moonbeauty-active"
      exit 0
    fi

    # If childsol loses Internet access, pause writes before moonbeauty promotes.
    if ${pkgs.curl}/bin/curl -fsS --max-time 3 "$INTERNET_URL" >/dev/null 2>&1; then
      ${pkgs.coreutils}/bin/rm -f "$MISSFILE"
      exit 0
    fi

    misses=0
    if [ -f "$MISSFILE" ]; then
      misses=$(${pkgs.coreutils}/bin/cat "$MISSFILE" 2>/dev/null || echo 0)
    fi
    case "$misses" in
      ""|*[!0-9]*) misses=0 ;;
    esac
    misses=$((misses + 1))
    echo "$misses" > "$MISSFILE"
    if [ "$misses" -lt 6 ]; then
      exit 0
    fi

    ${pkgs.coreutils}/bin/rm -f "$MISSFILE"
    ${pkgs.systemd}/bin/systemctl stop \
      cloudflared-tunnel.service nginx.service matrix-registration-portal.service \
      microbin-chunk-uploader.service microbin.service audiobookshelf.service \
      navidrome.service tumblr-bridge.service mautrix-discord.service \
      mautrix-discord-registration.service continuwuity.service \
      continuwuity-smtp-uri.service postgresql-setup.service postgresql.service \
      >/dev/null 2>&1 || true
    : > "$PAUSED"
    echo "website-primary-guard: Internet is unreachable; childsol website paused" >&2
  '';

  primaryGateScript = pkgs.writeShellScript "website-primary-gate" ''
    set -u
    MARKER=/run/website-primary-active
    if [ -e "$MARKER" ]; then
      exit 0
    fi

    blocked=0
    answered=0
    for attempt in 1 2 3 4 5; do
      ${pkgs.openssh}/bin/ssh ${sshOpts} root@${moonbeautyHost} \
        "test -e /var/lib/website-standby/failover-active" 2>/dev/null
      rc=$?
      if [ "$rc" -eq 0 ]; then
        blocked=1
        answered=1
        break
      fi
      if [ "$rc" -eq 1 ]; then
        answered=1
        break
      fi
      sleep 2
    done

    if [ "$answered" -eq 0 ]; then
      for attempt in 1 2 3 4 5 6; do
        if ${pkgs.curl}/bin/curl -fsS --max-time 3 \
             https://moonburst.net/_matrix/client/versions 2>/dev/null \
             | ${pkgs.gnugrep}/bin/grep -q '"versions"'; then
          blocked=1
          break
        fi
        sleep 2
      done
    fi

    if [ "$blocked" -eq 1 ]; then
      rm -f "$MARKER"
      echo "website-primary-gate: moonbeauty is active; keeping childsol website stopped" >&2
    else
      touch "$MARKER"
      echo "website-primary-gate: childsol is the website primary" >&2
    fi
    exit 0
  '';

  replicationScript = pkgs.writeShellScript "website-replication" ''
    set -Eeuo pipefail
    BASE=/var/lib/failover-snapshots
    STATE="$BASE/current"
    SNAPS=/var/lib/website-standby/snapshots
    REMOTE=root@${moonbeautyHost}
    NAME=$(${pkgs.coreutils}/bin/date -u +%Y%m%d-%H%M%S)
    ${pkgs.coreutils}/bin/mkdir -p "$BASE"
    if [ -e "$BASE/root-$NAME" ] || [ -e "$BASE/home-$NAME" ]; then
      NAME="$NAME-$$"
    fi

    cleanup_new() {
      btrfs subvolume delete "$BASE/root-$NAME" >/dev/null 2>&1 || true
      btrfs subvolume delete "$BASE/home-$NAME" >/dev/null 2>&1 || true
    }
    trap cleanup_new ERR

    btrfs subvolume snapshot -r / "$BASE/root-$NAME"
    btrfs subvolume snapshot -r /home "$BASE/home-$NAME"

    PREV=""
    if [ -f "$STATE" ]; then
      PREV=$(${pkgs.coreutils}/bin/cat "$STATE" || true)
    fi
    USE_PARENT=0
    if [ -n "$PREV" ] && [ -d "$BASE/root-$PREV" ] && [ -d "$BASE/home-$PREV" ]; then
      if ${pkgs.openssh}/bin/ssh ${sshOpts} root@${moonbeautyHost} \
           "test -f /var/lib/website-standby/ready/$PREV && test -d '$SNAPS/root-$PREV' && test -d '$SNAPS/home-$PREV'"; then
        USE_PARENT=1
      fi
    fi

    send_sub() {
      sub="$1"
      if [ "$USE_PARENT" -eq 1 ]; then
        btrfs send -p "$BASE/$sub-$PREV" "$BASE/$sub-$NAME" \
          | ${pkgs.openssh}/bin/ssh ${sshOpts} root@${moonbeautyHost} /run/current-system/sw/bin/website-standby-receive
      else
        btrfs send "$BASE/$sub-$NAME" \
          | ${pkgs.openssh}/bin/ssh ${sshOpts} root@${moonbeautyHost} /run/current-system/sw/bin/website-standby-receive
      fi
    }

    send_sub root
    send_sub home

    ${pkgs.openssh}/bin/ssh ${sshOpts} root@${moonbeautyHost} \
      "/run/current-system/sw/bin/website-standby-finalize '$NAME'"

    printf '%s\n' "$NAME" > "$STATE"
    trap - ERR

    for old in "$BASE"/root-* "$BASE"/home-*; do
      [ -e "$old" ] || continue
      base=$(${pkgs.coreutils}/bin/basename "$old")
      if [ "$base" = "root-$NAME" ] || [ "$base" = "home-$NAME" ]; then
        continue
      fi
      btrfs subvolume delete "$old" >/dev/null 2>&1 || true
    done
    echo "website-replication: synced $NAME" >&2
  '';
in
{
  # childsol has /home on a separate subvolume. The common age key file
  # under /home is not available during early boot secret setup, so childsol
  # decrypts with its SSH host key (added as a recipient in .sops.yaml).
  sops.age.keyFile = lib.mkForce null;

  # Root key login is only allowed from the Tailscale network, and only with a key.
  services.openssh.settings.PermitRootLogin = lib.mkForce "prohibit-password";
  users.users.root.openssh.authorizedKeys.keys = [
    "from=\"100.64.0.0/10,fd7a:115c:a1e0::/48\" ${moonbeautyHostKey}"
  ];

  # Let root on childsol reach moonbeauty for replication and the role gate.
  programs.ssh.knownHosts.moonbeauty-failover = {
    hostNames = [ moonbeautyHost ];
    publicKey = moonbeautyHostKey;
  };

  environment.systemPackages = [ failbackPrepareScript failbackActivateScript ];

  # At boot decide whether childsol or moonbeauty should serve the sites.
  # If moonbeauty is already serving (failover marker or live public site),
  # childsol keeps its website units stopped until moonbeauty fails back
  # with a fresh copy of the data.
  systemd.services = {
    website-primary-gate = {
      description = "Decide whether childsol runs the website stack";
      wantedBy = [ "multi-user.target" ];
      wants = [ "network-online.target" "tailscaled-set.service" ];
      after = [ "network-online.target" "tailscaled-set.service" ];
      before = websiteUnits;
      path = [ pkgs.coreutils pkgs.openssh pkgs.curl pkgs.gnugrep ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = primaryGateScript;
      };
    };

    # Push a consistent btrfs snapshot of the website data to moonbeauty.
    # Both / (var/lib, /mnt/nvme1tb) and /home are separate btrfs subvolumes.
    website-replication = {
      description = "Replicate website data snapshots to moonbeauty";
      unitConfig.ConditionPathExists = "/run/website-primary-active";
      wants = [ "network-online.target" "website-primary-gate.service" ];
      after = [ "network-online.target" "website-primary-gate.service" ];
      path = [ pkgs.btrfs-progs pkgs.openssh pkgs.coreutils ];
      serviceConfig = {
        Type = "oneshot";
        ExecStart = replicationScript;
        TimeoutStartSec = "2h";
        Nice = 10;
        IOSchedulingClass = "idle";
      };
    };

    website-primary-guard = {
      description = "Fence childsol when moonbeauty is active or the Internet is gone";
      wants = [ "tailscaled-set.service" ];
      after = [ "tailscaled-set.service" ];
      path = [ pkgs.coreutils pkgs.openssh pkgs.curl pkgs.gnugrep pkgs.systemd pkgs.bash ];
      serviceConfig = {
        Type = "oneshot";
        ExecStart = guardScript;
        TimeoutStartSec = "60";
      };
    };
  } // lib.genAttrs websiteServices (name: {
    # Services wait for the gate and only start when it allowed childsol.
    unitConfig.ConditionPathExists = "/run/website-primary-active";
    after = [ "website-primary-gate.service" ];
    requires = [ "website-primary-gate.service" ];
  });

  systemd.timers.website-primary-guard = {
    description = "Check childsol role and Internet every 10 seconds";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      Unit = "website-primary-guard.service";
      OnBootSec = "30s";
      OnUnitActiveSec = "10s";
      AccuracySec = "2s";
    };
  };

  systemd.timers.website-replication = {
    description = "Replicate website data every minute";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      Unit = "website-replication.service";
      OnBootSec = "60s";
      OnUnitActiveSec = "1min";
      AccuracySec = "15s";
    };
  };
}
