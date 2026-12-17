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
  extraWebsiteServices = [
    "navidrome"
    "audiobookshelf"
    "microbin"
    "microbin-chunk-uploader"
  ];
  websiteServices = matrixServices ++ extraWebsiteServices;
  websiteUnits = map (name: "${name}.service") websiteServices;

  childsolHost = "childsol";
  childsolHostKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMbp080Lq55pFwkQTWEwm1QHad+G0MoCmjtxa+9+EbEy root@nixos";
  sshKey = "/etc/ssh/ssh_host_ed25519_key";
  sshOpts = "-i ${sshKey} -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=yes -o UserKnownHostsFile=/etc/ssh/ssh_known_hosts";

  base = "/var/lib/website-standby";
  snapshots = "${base}/snapshots";
  ready = "${base}/ready";
  fenced = "${base}/fenced";
  flag = "${base}/failover-active";

  receiveScript = pkgs.writeShellScriptBin "website-standby-receive" ''
    exec ${pkgs.btrfs-progs}/bin/btrfs receive ${snapshots}
  '';

  finalizeScript = pkgs.writeShellScriptBin "website-standby-finalize" ''
    set -eu
    READY=${ready}
    FENCED=${fenced}
    SNAPS=${snapshots}
    NAME="$1"
    MODE=normal
    if [ "$#" -ge 2 ]; then
      MODE="$2"
    fi
    if [ -d "$SNAPS/$NAME" ]; then
      :
    elif [ -d "$SNAPS/matrix-$NAME" ]; then
      :
    else
      echo "website-standby-finalize: Matrix snapshot $NAME is missing" >&2
      exit 1
    fi
    ${pkgs.coreutils}/bin/mkdir -p "$READY" "$FENCED"
    ${pkgs.coreutils}/bin/touch "$READY/$NAME"
    if [ "$MODE" = "fenced" ]; then
      ${pkgs.coreutils}/bin/touch "$FENCED/$NAME"
    else
      # A normal snapshot means childsol is active. Remove stale fence markers.
      ${pkgs.coreutils}/bin/rm -f "$FENCED"/*
    fi

    # Once the first btrbk snapshot is complete, remove old-format copies.
    case "$NAME" in
      matrix.*)
        for legacy in "$SNAPS"/matrix-* "$SNAPS"/root-* "$SNAPS"/home-*; do
          [ -e "$legacy" ] || continue
          ${pkgs.btrfs-progs}/bin/btrfs subvolume delete "$legacy" >/dev/null 2>&1 || true
        done
        ;;
    esac

    # Drop ready and fence markers for snapshots btrbk has already removed.
    for marker in "$READY"/*; do
      [ -e "$marker" ] || continue
      marker_name=$(${pkgs.coreutils}/bin/basename "$marker")
      if [ ! -d "$SNAPS/$marker_name" ] && [ ! -d "$SNAPS/matrix-$marker_name" ]; then
        ${pkgs.coreutils}/bin/rm -f "$marker"
      fi
    done
    for marker in "$FENCED"/*; do
      [ -e "$marker" ] || continue
      marker_name=$(${pkgs.coreutils}/bin/basename "$marker")
      if [ ! -d "$SNAPS/$marker_name" ] && [ ! -d "$SNAPS/matrix-$marker_name" ]; then
        ${pkgs.coreutils}/bin/rm -f "$marker"
      fi
    done
  '';

  mountScript = pkgs.writeShellScript "website-standby-mount" ''
    set -eu
    FLAG=${flag}
    ACTIVE=${base}/active-matrix
    [ -e "$FLAG" ] || exit 0
    if [ -d "$ACTIVE/continuwuity" ]; then
      ACTIVE_DIR="$ACTIVE"
    elif [ -d "$ACTIVE/var/lib/continuwuity" ]; then
      ACTIVE_DIR="$ACTIVE/var/lib"
    else
      echo "website-standby-mount: active Matrix snapshot is missing" >&2
      exit 1
    fi
    if [ ! -d "$ACTIVE_DIR/continuwuity" ] || [ ! -d "$ACTIVE_DIR/postgresql" ]; then
      echo "website-standby-mount: active Matrix snapshot is incomplete" >&2
      exit 1
    fi

    bind_mount() {
      src="$1"
      dst="$2"
      ${pkgs.coreutils}/bin/mkdir -p "$dst"
      if ! ${pkgs.util-linux}/bin/findmnt -M "$dst" >/dev/null 2>&1; then
        ${pkgs.util-linux}/bin/mount --bind "$src" "$dst"
      fi
    }

    bind_mount "$ACTIVE_DIR/continuwuity" /var/lib/continuwuity
    bind_mount "$ACTIVE_DIR/mautrix-discord" /var/lib/mautrix-discord
    bind_mount "$ACTIVE_DIR/tumblr-bridge" /var/lib/tumblr-bridge
    bind_mount "$ACTIVE_DIR/postgresql" /var/lib/postgresql
    echo "website-standby-mount: Matrix bind mounts ready" >&2
  '';

  promoteScript = pkgs.writeShellScriptBin "website-standby-promote" ''
    set -eu
    BASE=${base}
    SNAPS=${snapshots}
    READY=${ready}
    FENCED=${fenced}
    FLAG=${flag}
    REQUEST=/run/website-standby-promote-request
    ACTIVE_MATRIX="$BASE/active-matrix"
    FORCE=0
    if [ "$#" -gt 0 ] && [ "$1" = "--force" ]; then
      FORCE=1
    fi
    cleanup_request() { ${pkgs.coreutils}/bin/rm -f "$REQUEST"; }
    trap cleanup_request EXIT

    exec 9>/run/website-standby-role.lock
    if ! ${pkgs.util-linux}/bin/flock -w 15 9; then
      echo "website-standby-promote: role lock is busy" >&2
      exit 1
    fi

    if [ -e "$FLAG" ]; then
      echo "website-standby-promote: moonbeauty is already active" >&2
      exit 0
    fi

    latest=""
    if [ "$FORCE" -eq 0 ]; then
      for marker in $(${pkgs.coreutils}/bin/ls -1 "$FENCED" 2>/dev/null | ${pkgs.coreutils}/bin/sort); do
        if { [ -d "$SNAPS/$marker" ] || [ -d "$SNAPS/matrix-$marker" ]; } && [ -e "$READY/$marker" ]; then
          latest="$marker"
        fi
      done
      if [ -z "$latest" ]; then
        if [ -e "$REQUEST" ]; then
          # Childsol has been down for 60 seconds. Verify that moonbeauty can
          # still serve and that the public site is still down.
          if ! ${pkgs.curl}/bin/curl -fsS --max-time 3 "https://www.cloudflare.com/cdn-cgi/trace" >/dev/null 2>&1; then
            echo "website-standby-promote: moonbeauty has no Internet; refusing timeout promote" >&2
            exit 1
          fi
          if ${pkgs.curl}/bin/curl -fsS --max-time 3 "https://moonburst.net/_matrix/client/versions" 2>/dev/null \
               | ${pkgs.gnugrep}/bin/grep -q '"versions"'; then
            echo "website-standby-promote: public site is up; refusing timeout promote" >&2
            exit 1
          fi
          latest=$(${pkgs.coreutils}/bin/ls -1 "$READY" 2>/dev/null | ${pkgs.coreutils}/bin/sort | ${pkgs.coreutils}/bin/tail -n 1 || true)
          if [ -z "$latest" ]; then
            echo "website-standby-promote: no complete snapshot is ready" >&2
            exit 1
          fi
          echo "website-standby-promote: childsol down for 60 seconds; promoting latest ready snapshot $latest" >&2
        else
          echo "website-standby-promote: no confirmed fence snapshot from childsol; refusing to promote" >&2
          exit 1
        fi
      fi
    else
      latest=$(${pkgs.coreutils}/bin/ls -1 "$READY" 2>/dev/null | ${pkgs.coreutils}/bin/sort | ${pkgs.coreutils}/bin/tail -n 1 || true)
      if [ -z "$latest" ]; then
        echo "website-standby-promote: no complete snapshot is ready" >&2
        exit 1
      fi
      echo "website-standby-promote: FORCE requested by operator" >&2
    fi
    if [ -d "$SNAPS/$latest" ]; then
      SNAP_NAME="$latest"
    elif [ -d "$SNAPS/matrix-$latest" ]; then
      SNAP_NAME="matrix-$latest"
    else
      echo "website-standby-promote: Matrix snapshot $latest is incomplete" >&2
      exit 1
    fi
    if [ ! -d "$SNAPS/$SNAP_NAME/continuwuity" ] && [ ! -d "$SNAPS/$SNAP_NAME/var/lib/continuwuity" ]; then
      echo "website-standby-promote: Matrix snapshot $SNAP_NAME has no Matrix data" >&2
      exit 1
    fi

    for dst in /var/lib/continuwuity /var/lib/mautrix-discord \
               /var/lib/tumblr-bridge /var/lib/postgresql; do
      if ${pkgs.util-linux}/bin/findmnt -M "$dst" >/dev/null 2>&1; then
        ${pkgs.util-linux}/bin/umount "$dst" || true
      fi
    done

    if [ -e "$ACTIVE_MATRIX" ]; then
      ${pkgs.btrfs-progs}/bin/btrfs subvolume delete "$ACTIVE_MATRIX" >/dev/null 2>&1 || true
    fi
    if [ -e "$BASE/active-root" ]; then
      ${pkgs.btrfs-progs}/bin/btrfs subvolume delete "$BASE/active-root" >/dev/null 2>&1 || true
    fi
    if [ -e "$BASE/active-home" ]; then
      ${pkgs.btrfs-progs}/bin/btrfs subvolume delete "$BASE/active-home" >/dev/null 2>&1 || true
    fi

    ${pkgs.btrfs-progs}/bin/btrfs subvolume snapshot "$SNAPS/$SNAP_NAME" "$ACTIVE_MATRIX"

    ${pkgs.coreutils}/bin/rm -f /run/website-standby-misses
    : > "$FLAG"
    ${pkgs.coreutils}/bin/rm -f "$FENCED"/*
    ${pkgs.systemd}/bin/systemctl start website-standby-mount.service
    ${pkgs.systemd}/bin/systemctl start postgresql.service
    ${pkgs.coreutils}/bin/sleep 2
    ${pkgs.systemd}/bin/systemctl start postgresql-setup.service \
      mautrix-discord-registration.service continuwuity-smtp-uri.service \
      continuwuity.service mautrix-discord.service tumblr-bridge.service \
      matrix-registration-portal.service nginx.service cloudflared-tunnel.service
    echo "website-standby-promote: promoted Matrix snapshot $SNAP_NAME" >&2
  '';

  resumeCheckScript = pkgs.writeShellScriptBin "website-standby-resume-check" ''
    set -u
    FLAG=${flag}
    FENCED=${fenced}
    REQUEST=/run/website-standby-promote-request
    PUBLIC_URL="https://moonburst.net/_matrix/client/versions"
    INTERNET_URL="https://www.cloudflare.com/cdn-cgi/trace"

    exec 9>/run/website-standby-role.lock
    if ! ${pkgs.util-linux}/bin/flock -w 15 9; then
      echo wait
      exit 0
    fi
    if [ -e "$FLAG" ]; then
      echo active
      exit 0
    fi
    if ${pkgs.systemd}/bin/systemctl is-active --quiet website-standby-promote.service \
       || ${pkgs.systemd}/bin/systemctl is-active --quiet website-standby-failback.service \
       || [ -e "$REQUEST" ]; then
      echo wait
      exit 0
    fi
    if [ -z "$(${pkgs.coreutils}/bin/ls -1 "$FENCED" 2>/dev/null || true)" ]; then
      echo resume
      exit 0
    fi
    # If moonbeauty has Internet and the public site is down, keep childsol
    # fenced so moonbeauty can promote from the confirmed fence snapshot.
    if ${pkgs.curl}/bin/curl -fsS --max-time 3 "$INTERNET_URL" >/dev/null 2>&1; then
      if ! ${pkgs.curl}/bin/curl -fsS --max-time 3 "$PUBLIC_URL" 2>/dev/null \
           | ${pkgs.gnugrep}/bin/grep -q '"versions"'; then
        echo wait
        exit 0
      fi
    fi
    # Moonbeauty cannot promote. Clear the fence and let childsol resume.
    ${pkgs.coreutils}/bin/rm -f "$FENCED"/* /run/website-standby-misses
    echo resume
    exit 0
  '';

  failbackScript = pkgs.writeShellScript "website-standby-failback" ''
    set -Eeuo pipefail
    BASE=${base}
    FLAG=${flag}
    FENCED=${fenced}
    BUSY=/run/website-standby-failback-busy
    HEALTH=/run/website-standby-healthy
    ACTIVE_MATRIX="$BASE/active-matrix"
    SSH_OPTS="${sshOpts}"
    RSYNC="${pkgs.rsync}/bin/rsync"
    CHILD="root@${childsolHost}"

    PAUSED=0
    FLAG_REMOVED=0
    DONE=0

    start_website() {
      ${pkgs.systemd}/bin/systemctl start postgresql.service
      ${pkgs.coreutils}/bin/sleep 2
      ${pkgs.systemd}/bin/systemctl start \
        postgresql-setup.service mautrix-discord-registration.service \
        continuwuity-smtp-uri.service continuwuity.service mautrix-discord.service \
        tumblr-bridge.service matrix-registration-portal.service \
        nginx.service cloudflared-tunnel.service
    }

    stop_website() {
      ${pkgs.systemd}/bin/systemctl stop \
        cloudflared-tunnel.service nginx.service matrix-registration-portal.service \
        continuwuity.service continuwuity-smtp-uri.service mautrix-discord.service \
        mautrix-discord-registration.service tumblr-bridge.service \
        postgresql-setup.service postgresql.service || true
      stopped=0
      for attempt in 1 2 3 4 5 6 7 8 9 10; do
        stopped=1
        for unit in continuwuity.service mautrix-discord.service tumblr-bridge.service postgresql.service; do
          if ${pkgs.systemd}/bin/systemctl is-active --quiet "$unit"; then
            stopped=0
          fi
        done
        [ "$stopped" -eq 1 ] && return 0
        ${pkgs.coreutils}/bin/sleep 1
      done
      echo "website-standby-failback: Matrix services did not stop" >&2
      return 1
    }

    public_up() {
      ${pkgs.curl}/bin/curl -fsS --max-time 3 \
        https://moonburst.net/_matrix/client/versions 2>/dev/null \
        | ${pkgs.gnugrep}/bin/grep -q '"versions"'
    }

    on_exit() {
      rc=$?
      trap - EXIT
      if [ "$DONE" -ne 1 ] && [ "$rc" -ne 0 ]; then
        echo "website-standby-failback: failed (rc=$rc); choosing active host" >&2
        if [ "$FLAG_REMOVED" -eq 1 ]; then
          up=0
          for attempt in 1 2 3 4 5; do
            if public_up; then
              up=1
              break
            fi
            ${pkgs.coreutils}/bin/sleep 3
          done
          if [ "$up" -eq 1 ]; then
            echo "website-standby-failback: childsol is serving; leaving moonbeauty passive" >&2
          else
            ${pkgs.openssh}/bin/ssh $SSH_OPTS "$CHILD" /run/current-system/sw/bin/website-failback-prepare >/dev/null 2>&1 || true
            : > "$FLAG"
            if [ "$PAUSED" -eq 1 ]; then
              start_website || true
            fi
          fi
        else
          if [ "$PAUSED" -eq 1 ]; then
            start_website || true
          fi
        fi
      fi
      ${pkgs.coreutils}/bin/rm -f "$BUSY" "$HEALTH"
      exit "$rc"
    }
    trap on_exit EXIT

    [ -e "$FLAG" ] || exit 0
    if [ -d "$ACTIVE_MATRIX/continuwuity" ]; then
      ACTIVE_DIR="$ACTIVE_MATRIX"
    else
      ACTIVE_DIR="$ACTIVE_MATRIX/var/lib"
    fi
    [ -d "$ACTIVE_DIR/continuwuity" ] || { echo "website-standby-failback: active Matrix snapshot is missing" >&2; exit 1; }
    [ -d "$ACTIVE_DIR/postgresql" ] || { echo "website-standby-failback: active Matrix database is missing" >&2; exit 1; }

    : > "$BUSY"

    prep_rc=0
    ${pkgs.openssh}/bin/ssh $SSH_OPTS "$CHILD" /run/current-system/sw/bin/website-failback-prepare || prep_rc=$?
    if [ "$prep_rc" -ne 0 ]; then
      echo "website-standby-failback: childsol prepare failed (rc=$prep_rc)" >&2
      exit 1
    fi

    sync_path() {
      src=$1
      dst=$2
      rc=0
      "$RSYNC" -aHAX --numeric-ids --delete --partial \
        --rsync-path=/run/current-system/sw/bin/rsync \
        -e "${pkgs.openssh}/bin/ssh $SSH_OPTS" \
        "$src/" "$CHILD:$dst/" || rc=$?
      if [ "$rc" -ne 0 ] && [ "$rc" -ne 24 ]; then
        echo "website-standby-failback: rsync failed for $src (rc=$rc)" >&2
        return "$rc"
      fi
      return 0
    }

    sync_all() {
      sync_path "$ACTIVE_DIR/continuwuity" /var/lib/continuwuity
      sync_path "$ACTIVE_DIR/mautrix-discord" /var/lib/mautrix-discord
      sync_path "$ACTIVE_DIR/tumblr-bridge" /var/lib/tumblr-bridge
      sync_path "$ACTIVE_DIR/postgresql" /var/lib/postgresql
    }

    # First copy while moonbeauty still serves. Files may change during this pass;
    # the second pass runs after the services are stopped and must be consistent.
    sync_all

    PAUSED=1
    stop_website
    sync_all

    # Remove the moonbeauty role flag before childsol starts, so a moonbeauty
    # reboot during the handoff leaves it passive.
    ${pkgs.coreutils}/bin/rm -f "$FLAG"
    FLAG_REMOVED=1

    ${pkgs.openssh}/bin/ssh $SSH_OPTS "$CHILD" /run/current-system/sw/bin/website-failback-activate

    DONE=1
    ${pkgs.coreutils}/bin/rm -f "$FLAG" "$HEALTH" "$BUSY"
    ${pkgs.coreutils}/bin/rm -f "$FENCED"/*
    ${pkgs.systemd}/bin/systemctl stop website-standby-mount.service >/dev/null 2>&1 || true
    for dst in /var/lib/continuwuity /var/lib/mautrix-discord \
               /var/lib/tumblr-bridge /var/lib/postgresql; do
      if ${pkgs.util-linux}/bin/findmnt -M "$dst" >/dev/null 2>&1; then
        ${pkgs.util-linux}/bin/umount "$dst" || true
      fi
    done
    if [ -e "$ACTIVE_MATRIX" ]; then
      ${pkgs.btrfs-progs}/bin/btrfs subvolume delete "$ACTIVE_MATRIX" >/dev/null 2>&1 || true
    fi
    if [ -e "$BASE/active-root" ]; then
      ${pkgs.btrfs-progs}/bin/btrfs subvolume delete "$BASE/active-root" >/dev/null 2>&1 || true
    fi
    if [ -e "$BASE/active-home" ]; then
      ${pkgs.btrfs-progs}/bin/btrfs subvolume delete "$BASE/active-home" >/dev/null 2>&1 || true
    fi
    echo "website-standby-failback: childsol Matrix is active again" >&2
  '';

  watchdogScript = pkgs.writeShellScript "website-standby-watchdog" ''
    set -u
    FLAG=${flag}
    FENCED=${fenced}
    REQUEST=/run/website-standby-promote-request
    MISSFILE=/run/website-standby-misses
    HEALTHFILE=/run/website-standby-healthy
    BUSY=/run/website-standby-failback-busy
    PUBLIC_URL="https://moonburst.net/_matrix/client/versions"
    INTERNET_URL="https://www.cloudflare.com/cdn-cgi/trace"
    reachable=0
    if ${pkgs.iputils}/bin/ping -c1 -W2 ${childsolHost} >/dev/null 2>&1; then
      reachable=1
    elif ${pkgs.coreutils}/bin/timeout 2 ${pkgs.bash}/bin/bash -c 'exec 3<>/dev/tcp/${childsolHost}/22' >/dev/null 2>&1; then
      reachable=1
    fi

    if [ -e "$FLAG" ]; then
      ${pkgs.coreutils}/bin/rm -f "$MISSFILE" "$REQUEST"
      if [ -e "$BUSY" ] || ${pkgs.systemd}/bin/systemctl is-active --quiet website-standby-failback.service; then
        exit 0
      fi
      if [ "$reachable" -eq 0 ]; then
        ${pkgs.coreutils}/bin/rm -f "$HEALTHFILE"
        exit 0
      fi
      if ! ${pkgs.openssh}/bin/ssh ${sshOpts} root@${childsolHost} true >/dev/null 2>&1; then
        ${pkgs.coreutils}/bin/rm -f "$HEALTHFILE"
        exit 0
      fi
      healthy=0
      if [ -f "$HEALTHFILE" ]; then
        healthy=$(${pkgs.coreutils}/bin/cat "$HEALTHFILE" 2>/dev/null || echo 0)
      fi
      case "$healthy" in
        ""|*[!0-9]*) healthy=0 ;;
      esac
      healthy=$((healthy + 1))
      echo "$healthy" > "$HEALTHFILE"
      if [ "$healthy" -lt 6 ]; then
        echo "website-standby-watchdog: childsol is back ($healthy/6)" >&2
        exit 0
      fi
      ${pkgs.coreutils}/bin/rm -f "$HEALTHFILE"
      ${pkgs.systemd}/bin/systemctl --no-block start website-standby-failback.service
      exit 0
    fi

    ${pkgs.coreutils}/bin/rm -f "$HEALTHFILE"
    if ${pkgs.systemd}/bin/systemctl is-active --quiet website-standby-promote.service; then
      exit 0
    fi

    # Do not promote while moonbeauty has no Internet connection. It cannot
    # serve publicly or judge whether childsol's site is still reachable.
    if ! ${pkgs.curl}/bin/curl -fsS --max-time 3 "$INTERNET_URL" >/dev/null 2>&1; then
      echo "website-standby-watchdog: moonbeauty has no Internet; not promoting" >&2
      ${pkgs.coreutils}/bin/rm -f "$MISSFILE" "$REQUEST"
      exit 0
    fi

    # If the public site is still up, childsol is serving. Do not promote.
    if ${pkgs.curl}/bin/curl -fsS --max-time 3 "$PUBLIC_URL" 2>/dev/null \
         | ${pkgs.gnugrep}/bin/grep -q '"versions"'; then
      ${pkgs.coreutils}/bin/rm -f "$MISSFILE" "$REQUEST"
      exit 0
    fi

    # Promote at once from a confirmed fence snapshot if one exists.
    if [ -n "$(${pkgs.coreutils}/bin/ls -1 "$FENCED" 2>/dev/null || true)" ]; then
      ${pkgs.coreutils}/bin/rm -f "$MISSFILE"
      echo "website-standby-watchdog: confirmed fence snapshot found; promoting" >&2
      ${pkgs.systemd}/bin/systemctl --no-block start website-standby-promote.service
      exit 0
    fi

    # No fence snapshot: promote after the public site has been down for 60 seconds.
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
      echo "website-standby-watchdog: public Matrix endpoint is down ($misses/6); not promoting yet" >&2
      exit 0
    fi

    exec 9>/run/website-standby-role.lock
    if ! ${pkgs.util-linux}/bin/flock -w 15 9; then
      exit 0
    fi
    if [ -e "$FLAG" ]; then
      exit 0
    fi
    : > "$REQUEST"
    echo "website-standby-watchdog: public Matrix endpoint down for 60 seconds; promoting" >&2
    ${pkgs.systemd}/bin/systemctl --no-block start website-standby-promote.service
  '';
in
{
  # Keep the website modules on moonbeauty, but only Matrix units run during
  # failover. The other site units stay gated and are not started on moonbeauty.
  imports = [ ./default.nix ];

  # Root key login is only allowed from the Tailscale network, and only with a key.
  services.openssh.settings.PermitRootLogin = lib.mkForce "prohibit-password";
  users.users.root.openssh.authorizedKeys.keys = [
    "from=\"100.64.0.0/10,fd7a:115c:a1e0::/48\" ${childsolHostKey}"
  ];

  # Root SSH from moonbeauty to childsol is used only for automatic failback.
  programs.ssh.knownHosts.childsol-failover = {
    hostNames = [ childsolHost ];
    publicKey = childsolHostKey;
  };

  environment.systemPackages = [ receiveScript finalizeScript promoteScript resumeCheckScript ];

  systemd.tmpfiles.rules = [
    "d ${base} 0700 root root -"
    "d ${snapshots} 0700 root root -"
    "d ${ready} 0700 root root -"
    "d ${fenced} 0700 root root -"
  ];

  systemd.services = (lib.genAttrs matrixServices (name: {
    unitConfig.ConditionPathExists = flag;
    after = [ "website-standby-mount.service" ];
    requires = [ "website-standby-mount.service" ];
  })) // (lib.genAttrs extraWebsiteServices (name: {
    # Non-Matrix services never run on moonbeauty during Matrix failover.
    wantedBy = lib.mkForce [ ];
    unitConfig.ConditionPathExists = flag;
  })) // {
    website-standby-mount = {
      description = "Bind the promoted Matrix snapshot into place";
      wantedBy = [ "multi-user.target" ];
      wants = [ "tailscaled-set.service" ];
      after = [ "tailscaled-set.service" ];
      before = websiteUnits;
      unitConfig = {
        ConditionPathExists = flag;
        RequiresMountsFor = "/mnt/3TBHDD /mnt/nvme1tb";
      };
      path = [ pkgs.coreutils pkgs.util-linux ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = mountScript;
      };
    };

    website-standby-promote = {
      description = "Promote the latest complete Matrix snapshot and start the Matrix stack";
      path = [ pkgs.coreutils pkgs.util-linux pkgs.btrfs-progs pkgs.systemd ];
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${promoteScript}/bin/website-standby-promote";
        TimeoutStartSec = "300";
      };
    };

    website-standby-failback = {
      description = "Copy newer moonbeauty Matrix data back to childsol and return the primary role";
      wants = [ "tailscaled-set.service" ];
      after = [ "tailscaled-set.service" ];
      path = [ pkgs.coreutils pkgs.openssh pkgs.systemd pkgs.util-linux pkgs.findutils pkgs.btrfs-progs pkgs.rsync pkgs.bash pkgs.curl pkgs.gnugrep ];
      serviceConfig = {
        Type = "oneshot";
        ExecStart = failbackScript;
        TimeoutStartSec = "2h";
        Nice = 10;
        IOSchedulingClass = "idle";
      };
    };

    website-standby-watchdog = {
      description = "Watch childsol and promote moonbeauty after a missed heartbeat";
      wants = [ "tailscaled-set.service" ];
      after = [ "tailscaled-set.service" ];
      path = [ pkgs.coreutils pkgs.iputils pkgs.openssh pkgs.curl pkgs.gnugrep pkgs.bash pkgs.systemd ];
      serviceConfig = {
        Type = "oneshot";
        ExecStart = watchdogScript;
        TimeoutStartSec = "30";
      };
    };
  };

  systemd.timers.website-standby-watchdog = {
    description = "Watch childsol every 10 seconds";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      Unit = "website-standby-watchdog.service";
      OnBootSec = "30s";
      OnUnitActiveSec = "10s";
      AccuracySec = "2s";
    };
  };
}
