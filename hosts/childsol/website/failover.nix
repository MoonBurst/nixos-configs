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
    ${pkgs.systemd}/bin/systemctl stop website-replication.service >/dev/null 2>&1 || true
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
    ${pkgs.coreutils}/bin/rm -f "$MARKER" /run/website-primary-fenced \
      /run/website-fence-confirmed /run/website-primary-guard-paused \
      /run/website-primary-guard-misses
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
    FENCED=/run/website-primary-fenced
    CONFIRMED=/run/website-fence-confirmed
    MISSFILE=/run/website-primary-guard-misses
    PUBLIC_URL="https://moonburst.net/_matrix/client/versions"
    INTERNET_URL="https://www.cloudflare.com/cdn-cgi/trace"

    if [ ! -e "$MARKER" ] && [ ! -e "$FENCED" ]; then
      exit 0
    fi

    stop_matrix() {
      ${pkgs.systemd}/bin/systemctl stop \
        cloudflared-tunnel.service nginx.service matrix-registration-portal.service \
        continuwuity.service continuwuity-smtp-uri.service mautrix-discord.service \
        mautrix-discord-registration.service tumblr-bridge.service \
        postgresql-setup.service postgresql.service \
        >/dev/null 2>&1 || true
      stopped=0
      for attempt in 1 2 3 4 5 6 7 8 9 10; do
        stopped=1
        for unit in continuwuity.service mautrix-discord.service tumblr-bridge.service postgresql.service; do
          if ${pkgs.systemd}/bin/systemctl is-active --quiet "$unit"; then
            stopped=0
          fi
        done
        if [ "$stopped" -eq 1 ]; then return 0; fi
        ${pkgs.coreutils}/bin/sleep 1
      done
      return 1
    }

    stop_local() {
      echo "website-primary-guard: class=$1; stopping childsol Matrix" >&2
      ${pkgs.coreutils}/bin/rm -f "$MARKER" "$FENCED" "$CONFIRMED" "$MISSFILE"
      stop_matrix || true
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

    if [ -e "$FENCED" ]; then
      # Childsol is fenced. Matrix must stay stopped until moonbeauty confirms
      # that childsol may resume. Moonbeauty only promotes from the final
      # snapshot made after this fence.
      if [ -e "$MARKER" ]; then
        ${pkgs.coreutils}/bin/rm -f "$MARKER"
      fi
      for unit in continuwuity.service mautrix-discord.service tumblr-bridge.service postgresql.service; do
        if ${pkgs.systemd}/bin/systemctl is-active --quiet "$unit"; then
          stop_matrix || exit 0
          break
        fi
      done
      if [ -e "$CONFIRMED" ]; then
        if ${pkgs.systemd}/bin/systemctl is-active --quiet website-replication.service; then
          exit 0
        fi
        decision=$(${pkgs.openssh}/bin/ssh ${sshOpts} root@${moonbeautyHost} \
          "/run/current-system/sw/bin/website-standby-resume-check" 2>/dev/null) || decision=fail
        case "$decision" in
          active)
            stop_local "moonbeauty-active"
            ;;
          resume)
            ${pkgs.coreutils}/bin/rm -f "$FENCED" "$CONFIRMED" "$MISSFILE"
            ${pkgs.coreutils}/bin/touch "$MARKER"
            start_local
            echo "website-primary-guard: childsol Matrix is active again" >&2
            ;;
          *)
            ;;
        esac
      else
        if ! ${pkgs.systemd}/bin/systemctl is-active --quiet website-replication.service; then
          ${pkgs.systemd}/bin/systemctl --no-block start website-replication.service || true
        fi
      fi
      exit 0
    fi

    # Childsol is primary. If moonbeauty reports that it has taken over, stop.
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
    if [ "$misses" -lt 3 ]; then
      exit 0
    fi

    # Fence: stop Matrix first. Only when every writer is stopped do we mark
    # the host fenced and queue the final snapshot.
    if stop_matrix; then
      ${pkgs.coreutils}/bin/rm -f "$MARKER" "$CONFIRMED" "$MISSFILE"
      : > "$FENCED"
      ${pkgs.systemd}/bin/systemctl --no-block start website-replication.service || true
      echo "website-primary-guard: childsol Matrix fenced; final snapshot queued" >&2
    else
      echo "website-primary-guard: Matrix services did not stop; retrying" >&2
      ${pkgs.coreutils}/bin/echo 3 > "$MISSFILE"
    fi
    exit 0
  '';

  primaryGateScript = pkgs.writeShellScript "website-primary-gate" ''
    set -u
    MARKER=/run/website-primary-active
    if [ -e "$MARKER" ]; then
      exit 0
    fi

    # Only make childsol primary when moonbeauty confirms over SSH that it is
    # passive. If moonbeauty does not answer, keep childsol stopped so both
    # hosts can never write Matrix data at the same time.
    blocked=1
    for attempt in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
      ${pkgs.openssh}/bin/ssh ${sshOpts} root@${moonbeautyHost} \
        "test -e /var/lib/website-standby/failover-active" >/dev/null 2>&1
      rc=$?
      if [ "$rc" -eq 1 ]; then
        blocked=0
        break
      fi
      if [ "$rc" -eq 0 ]; then
        blocked=1
        break
      fi
      ${pkgs.coreutils}/bin/sleep 2
    done

    if [ "$blocked" -eq 1 ]; then
      ${pkgs.coreutils}/bin/rm -f "$MARKER"
      echo "website-primary-gate: moonbeauty is active or could not be confirmed passive; keeping childsol Matrix stopped" >&2
    else
      ${pkgs.coreutils}/bin/touch "$MARKER"
      echo "website-primary-gate: childsol is the Matrix primary" >&2
    fi
    exit 0
  '';

  matrixDataPrepareScript = pkgs.writeShellScript "matrix-data-prepare" ''
    set -euo pipefail
    DATA=/var/lib/matrix-data
    NAMES="continuwuity mautrix-discord tumblr-bridge postgresql"

    if ! btrfs subvolume show "$DATA" >/dev/null 2>&1; then
      if [ -e "$DATA" ] && [ -n "$(ls -A "$DATA" 2>/dev/null || true)" ]; then
        echo "matrix-data-prepare: $DATA exists and is not a btrfs subvolume" >&2
        exit 1
      fi
      if [ -d "$DATA" ]; then
        rmdir "$DATA"
      fi
      btrfs subvolume create "$DATA"
      chmod 0755 "$DATA"
    fi

    needs_stop=0
    for name in $NAMES; do
      src="$DATA/$name"
      dst="/var/lib/$name"
      if findmnt -M "$dst" >/dev/null 2>&1; then
        continue
      fi
      if [ -d "$dst" ] && [ -n "$(ls -A "$dst" 2>/dev/null || true)" ]; then
        needs_stop=1
      fi
    done
    if [ "$needs_stop" -eq 1 ]; then
      ${pkgs.systemd}/bin/systemctl stop ${lib.concatStringsSep " " (websiteUnits ++ [ "website-replication.service" ])} >/dev/null 2>&1 || true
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
        echo "matrix-data-prepare: Matrix services did not stop" >&2
        exit 1
      fi
    fi

    for name in $NAMES; do
      src="$DATA/$name"
      dst="/var/lib/$name"
      if findmnt -M "$dst" >/dev/null 2>&1; then
        continue
      fi
      if [ -d "$dst" ] && [ ! -d "$src" ]; then
        cp -a --reflink=auto "$dst" "$src"
        sync
        rm -rf "$dst"
      elif [ -d "$dst" ] && [ -d "$src" ]; then
        if [ -n "$(ls -A "$dst" 2>/dev/null || true)" ] && [ -z "$(ls -A "$src" 2>/dev/null || true)" ]; then
          cp -a --reflink=auto "$dst/." "$src/"
          chown --reference="$dst" "$src"
          chmod --reference="$dst" "$src"
          sync
          rm -rf "$dst"
        elif [ -n "$(ls -A "$dst" 2>/dev/null || true)" ]; then
          echo "matrix-data-prepare: both $dst and $src contain data" >&2
          exit 1
        fi
      fi
      if [ ! -d "$src" ]; then
        mkdir -p "$src"
      fi
      if [ ! -d "$dst" ]; then
        mkdir -p "$dst"
      fi
      mount --bind "$src" "$dst"
    done
  '';

  btrbkConfig = pkgs.writeText "btrbk.conf" ''
    timestamp_format        long-iso
    snapshot_dir            var/lib/failover-snapshots
    snapshot_preserve_min   latest
    snapshot_preserve       no
    target_preserve_min     latest
    target_preserve         24h 7d 4w 6m 1y
    ssh_identity            /etc/ssh/ssh_host_ed25519_key
    ssh_user                root
    ssh_compression         no
    stream_compress         no
    lockfile                /run/website-btrbk.lock

    volume /
      subvolume var/lib/matrix-data
        snapshot_name matrix
        target send-receive ssh://${moonbeautyHost}/var/lib/website-standby/snapshots
  '';

  replicationScript = pkgs.writeShellScript "website-replication" ''
    set -Eeuo pipefail
    BASE=/var/lib/failover-snapshots
    FENCED=0
    if [ -e /run/website-primary-fenced ]; then
      FENCED=1
      if [ -e /run/website-fence-confirmed ]; then
        exit 0
      fi
    elif [ ! -e /run/website-primary-active ]; then
      exit 0
    fi
    ${pkgs.coreutils}/bin/mkdir -p "$BASE"

    if ! btrfs subvolume show /var/lib/matrix-data >/dev/null 2>&1; then
      echo "website-replication: /var/lib/matrix-data is not a btrfs subvolume" >&2
      exit 1
    fi

    ${pkgs.btrbk}/bin/btrbk run -c ${btrbkConfig}

    latest=$(${pkgs.coreutils}/bin/ls -1 "$BASE" \
      | ${pkgs.gnugrep}/bin/grep '^matrix\.' \
      | ${pkgs.coreutils}/bin/sort \
      | ${pkgs.coreutils}/bin/tail -n 1)
    if [ -z "$latest" ]; then
      echo "website-replication: no btrbk snapshot found" >&2
      exit 1
    fi

    if [ "$FENCED" -eq 1 ]; then
      ${pkgs.openssh}/bin/ssh ${sshOpts} root@${moonbeautyHost} \
        "/run/current-system/sw/bin/website-standby-finalize '$latest' fenced"
    else
      ${pkgs.openssh}/bin/ssh ${sshOpts} root@${moonbeautyHost} \
        "/run/current-system/sw/bin/website-standby-finalize '$latest'"
    fi

    # Remove snapshots left by the old hand-written replication format.
    for old in "$BASE"/matrix-* "$BASE"/root-* "$BASE"/home-*; do
      [ -e "$old" ] || continue
      btrfs subvolume delete "$old" >/dev/null 2>&1 || true
    done
    ${pkgs.coreutils}/bin/rm -f "$BASE/current"
    if [ "$FENCED" -eq 1 ]; then
      printf '%s\n' "$latest" > /run/website-fence-confirmed
      echo "website-replication: synced fenced Matrix snapshot $latest" >&2
    else
      echo "website-replication: synced Matrix snapshot $latest" >&2
    fi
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
  programs.ssh.extraConfig = lib.mkAfter ''
    Host ${moonbeautyHost}
      ConnectTimeout 4
      StrictHostKeyChecking yes
      UserKnownHostsFile /etc/ssh/ssh_known_hosts
  '';

  environment.systemPackages = [ failbackPrepareScript failbackActivateScript ];

  # At boot decide whether childsol or moonbeauty should serve the sites.
  # If moonbeauty is already serving (failover marker or live public site),
  # childsol keeps its website units stopped until moonbeauty fails back
  # with a fresh copy of the data.
  systemd.services = {
    # Put the Matrix data in one btrfs subvolume and bind it onto the service
    # paths, so replication can snapshot Matrix data without snapshotting /.
    matrix-data-prepare = {
      description = "Create the Matrix data subvolume and bind it into place";
      wantedBy = [ "multi-user.target" ];
      before = [ "website-primary-gate.service" ];
      path = [ pkgs.btrfs-progs pkgs.coreutils pkgs.util-linux pkgs.systemd ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = matrixDataPrepareScript;
      };
    };

    website-primary-gate = {
      description = "Decide whether childsol runs the website stack";
      wantedBy = [ "multi-user.target" ];
      wants = [ "network-online.target" "tailscaled-set.service" ];
      after = [ "matrix-data-prepare.service" "network-online.target" "tailscaled-set.service" ];
      requires = [ "matrix-data-prepare.service" ];
      before = websiteUnits;
      path = [ pkgs.coreutils pkgs.openssh pkgs.curl pkgs.gnugrep ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = primaryGateScript;
        TimeoutStartSec = "180";
      };
    };

    # Push a consistent btrfs snapshot of the Matrix data to moonbeauty.
    website-replication = {
      description = "Replicate Matrix data snapshots to moonbeauty";
      wants = [ "network-online.target" "website-primary-gate.service" ];
      after = [ "network-online.target" "website-primary-gate.service" "matrix-data-prepare.service" ];
      path = [ pkgs.btrbk pkgs.btrfs-progs pkgs.openssh pkgs.coreutils pkgs.gnugrep ];
      environment.TZ = "UTC";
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
        TimeoutStartSec = "120";
      };
    };
  } // lib.genAttrs websiteServices (name: {
    # Services wait for the gate and only start when it allowed childsol.
    unitConfig.ConditionPathExists = "/run/website-primary-active";
    after = [ "website-primary-gate.service" "matrix-data-prepare.service" ];
    requires = [ "website-primary-gate.service" "matrix-data-prepare.service" ];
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
