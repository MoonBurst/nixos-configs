{ config, pkgs, lib, ... }:

let
  matrixServices = [
    "postgresql"
    "postgresql-setup"
    "continuwuity"
    "continuwuity-smtp-uri"
    "mautrix-discord"
    "mautrix-discord-registration"
    "tumblr-bridge"
    "matrix-registration-portal"
    "nginx"
    "cloudflared-tunnel"
  ];
  # All website units stay gated on childsol until the primary gate runs.
  websiteServices = matrixServices ++ [
    "navidrome"
    "audiobookshelf"
    "microbin"
    "microbin-chunk-uploader"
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
      continuwuity.service continuwuity-smtp-uri.service mautrix-discord.service \
      mautrix-discord-registration.service tumblr-bridge.service \
      postgresql-setup.service postgresql.service >/dev/null 2>&1 || true
    stopped=0
    for attempt in 1 2 3 4 5 6 7 8 9 10; do
      stopped=1
      for unit in continuwuity.service mautrix-discord.service tumblr-bridge.service postgresql.service; do
        if ${pkgs.systemd}/bin/systemctl is-active --quiet "$unit"; then
          stopped=0
        fi
      done
      [ "$stopped" -eq 1 ] && break
      ${pkgs.coreutils}/bin/sleep 1
    done
    if [ "$stopped" -ne 1 ]; then
      echo "website-failback-prepare: Matrix services did not stop" >&2
      exit 1
    fi
    ${pkgs.coreutils}/bin/rm -f "$MARKER" /run/website-primary-guard-paused /run/website-primary-guard-misses
    echo "website-failback-prepare: childsol Matrix is passive" >&2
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
          continuwuity.service continuwuity-smtp-uri.service mautrix-discord.service \
          mautrix-discord-registration.service tumblr-bridge.service \
          postgresql-setup.service postgresql.service \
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
      matrix-registration-portal.service nginx.service cloudflared-tunnel.service
    echo "website-failback-activate: childsol Matrix is serving" >&2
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
      echo "website-primary-guard: class=$1; stopping childsol Matrix" >&2
      ${pkgs.coreutils}/bin/rm -f "$MARKER" "$PAUSED" "$MISSFILE"
      ${pkgs.systemd}/bin/systemctl stop \
        cloudflared-tunnel.service nginx.service matrix-registration-portal.service \
        continuwuity.service continuwuity-smtp-uri.service mautrix-discord.service \
        mautrix-discord-registration.service tumblr-bridge.service \
        postgresql-setup.service postgresql.service \
        >/dev/null 2>&1 || true
    }

    start_local() {
      ${pkgs.systemd}/bin/systemctl start postgresql.service
      ${pkgs.coreutils}/bin/sleep 2
      ${pkgs.systemd}/bin/systemctl start \
        postgresql-setup.service mautrix-discord-registration.service \
        continuwuity-smtp-uri.service continuwuity.service mautrix-discord.service \
        tumblr-bridge.service matrix-registration-portal.service \
        nginx.service cloudflared-tunnel.service \
        >/dev/null 2>&1 || true
    }

    if [ -e "$PAUSED" ]; then
      # Wait until moonbeauty answers before deciding to resume childsol.
      rc=255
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

      if [ "$rc" -ne 1 ]; then
        exit 0
      fi

      # If the public site is already up, moonbeauty is serving. Stay passive.
      if ${pkgs.curl}/bin/curl -fsS --max-time 3 "$PUBLIC_URL" 2>/dev/null \
           | ${pkgs.gnugrep}/bin/grep -q '"versions"'; then
        stop_local "moonbeauty-public"
        exit 0
      fi

      if ! ${pkgs.curl}/bin/curl -fsS --max-time 3 "$INTERNET_URL" >/dev/null 2>&1; then
        exit 0
      fi

      ${pkgs.coreutils}/bin/rm -f "$PAUSED" "$MISSFILE"
      start_local
      echo "website-primary-guard: childsol Matrix is active again" >&2
      exit 0
    fi

    # If moonbeauty reports that it has taken over, stop immediately.
    ${pkgs.openssh}/bin/ssh ${sshOpts} root@${moonbeautyHost} \
      "test -e /var/lib/website-standby/failover-active" >/dev/null 2>&1
    rc=$?
    if [ "$rc" -eq 0 ]; then
      stop_local "moonbeauty-active"
      exit 0
    fi

    internet_ok=0
    if ${pkgs.curl}/bin/curl -fsS --max-time 3 "$INTERNET_URL" >/dev/null 2>&1; then
      internet_ok=1
    fi

    # If moonbeauty is reachable and passive, childsol stays primary as long
    # as it has Internet.
    if [ "$rc" -eq 1 ] && [ "$internet_ok" -eq 1 ]; then
      ${pkgs.coreutils}/bin/rm -f "$MISSFILE"
      exit 0
    fi

    # If moonbeauty did not answer, keep serving only while the public Matrix
    # endpoint is healthy. A healthy public endpoint stops moonbeauty from
    # promoting. If it is also down, fence local writes so both hosts never
    # write Matrix data at the same time.
    if [ "$rc" -ne 1 ] && [ "$internet_ok" -eq 1 ]; then
      if ${pkgs.curl}/bin/curl -fsS --max-time 3 "$PUBLIC_URL" 2>/dev/null \
           | ${pkgs.gnugrep}/bin/grep -q '"versions"'; then
        ${pkgs.coreutils}/bin/rm -f "$MISSFILE"
        exit 0
      fi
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
      continuwuity.service continuwuity-smtp-uri.service mautrix-discord.service \
      mautrix-discord-registration.service tumblr-bridge.service \
      postgresql-setup.service postgresql.service \
      >/dev/null 2>&1 || true
    # Push one final Matrix snapshot now that Matrix has stopped writing.
    ${pkgs.systemd}/bin/systemctl --no-block start website-replication.service || true
    : > "$PAUSED"
    echo "website-primary-guard: childsol Matrix paused" >&2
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
      ${pkgs.coreutils}/bin/rm -f "$MARKER"
      echo "website-primary-gate: moonbeauty is active; keeping childsol Matrix stopped" >&2
    else
      touch "$MARKER"
      echo "website-primary-gate: childsol is the Matrix primary" >&2
    fi
    exit 0
  '';

  replicationScript = pkgs.writeShellScript "website-replication" ''
    set -Eeuo pipefail
    BASE=/var/lib/failover-snapshots
    STATE="$BASE/current"
    SNAPS=/var/lib/website-standby/snapshots
    NAME=$(${pkgs.coreutils}/bin/date -u +%Y%m%d-%H%M%S)
    ${pkgs.coreutils}/bin/mkdir -p "$BASE"
    if [ -e "$BASE/matrix-$NAME" ] || [ -e "$BASE/root-$NAME" ]; then
      NAME="$NAME-$$"
    fi
    ROOT="$BASE/root-$NAME"
    MATRIX="$BASE/matrix-$NAME"

    cleanup_new() {
      btrfs subvolume delete "$MATRIX" >/dev/null 2>&1 || true
      btrfs subvolume delete "$ROOT" >/dev/null 2>&1 || true
    }
    trap cleanup_new ERR

    # One atomic snapshot of the live filesystem, then copy out only the
    # Matrix directories with reflinks so the snapshot stays small.
    btrfs subvolume snapshot -r / "$ROOT"
    btrfs subvolume create "$MATRIX"
    for path in var/lib/continuwuity var/lib/mautrix-discord var/lib/tumblr-bridge var/lib/postgresql; do
      ${pkgs.coreutils}/bin/mkdir -p "$MATRIX/$(${pkgs.coreutils}/bin/dirname "$path")"
      ${pkgs.coreutils}/bin/cp -a --reflink=auto "$ROOT/$path" "$MATRIX/$path"
    done
    btrfs subvolume delete "$ROOT" >/dev/null 2>&1 || true
    btrfs property set -ts "$MATRIX" ro true

    PREV=""
    if [ -f "$STATE" ]; then
      PREV=$(${pkgs.coreutils}/bin/cat "$STATE" || true)
    fi
    USE_PARENT=0
    if [ -n "$PREV" ] && [ -d "$BASE/matrix-$PREV" ]; then
      if ${pkgs.openssh}/bin/ssh ${sshOpts} root@${moonbeautyHost} \
           "test -f /var/lib/website-standby/ready/$PREV && test -d '$SNAPS/matrix-$PREV'"; then
        USE_PARENT=1
      fi
    fi

    if [ "$USE_PARENT" -eq 1 ]; then
      btrfs send -p "$BASE/matrix-$PREV" "$MATRIX" \
        | ${pkgs.openssh}/bin/ssh ${sshOpts} root@${moonbeautyHost} /run/current-system/sw/bin/website-standby-receive
    else
      btrfs send "$MATRIX" \
        | ${pkgs.openssh}/bin/ssh ${sshOpts} root@${moonbeautyHost} /run/current-system/sw/bin/website-standby-receive
    fi

    ${pkgs.openssh}/bin/ssh ${sshOpts} root@${moonbeautyHost} \
      "/run/current-system/sw/bin/website-standby-finalize '$NAME'"

    printf '%s\n' "$NAME" > "$STATE"
    trap - ERR

    for old in "$BASE"/matrix-* "$BASE"/root-* "$BASE"/home-*; do
      [ -e "$old" ] || continue
      base=$(${pkgs.coreutils}/bin/basename "$old")
      if [ "$base" = "matrix-$NAME" ]; then
        continue
      fi
      btrfs subvolume delete "$old" >/dev/null 2>&1 || true
    done
    echo "website-replication: synced Matrix snapshot $NAME" >&2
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

    # Push a consistent btrfs snapshot of the Matrix data to moonbeauty.
    website-replication = {
      description = "Replicate Matrix data snapshots to moonbeauty";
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
      description = "Fence childsol Matrix when moonbeauty is active or the split risk is high";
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
    description = "Replicate Matrix data every 15 seconds";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      Unit = "website-replication.service";
      OnBootSec = "30s";
      OnUnitActiveSec = "15s";
      AccuracySec = "5s";
    };
  };
}
