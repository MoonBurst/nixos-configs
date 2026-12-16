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

  childsolHost = "childsol";
  childsolHostKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMbp080Lq55pFwkQTWEwm1QHad+G0MoCmjtxa+9+EbEy root@nixos";
  sshKey = "/etc/ssh/ssh_host_ed25519_key";
  sshOpts = "-i ${sshKey} -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=yes -o UserKnownHostsFile=/etc/ssh/ssh_known_hosts";

  base = "/var/lib/website-standby";
  snapshots = "${base}/snapshots";
  ready = "${base}/ready";
  flag = "${base}/failover-active";

  receiveScript = pkgs.writeShellScriptBin "website-standby-receive" ''
    exec ${pkgs.btrfs-progs}/bin/btrfs receive ${snapshots}
  '';

  finalizeScript = pkgs.writeShellScriptBin "website-standby-finalize" ''
    set -eu
    READY=${ready}
    SNAPS=${snapshots}
    NAME="$1"
    ${pkgs.coreutils}/bin/mkdir -p "$READY"
    ${pkgs.coreutils}/bin/touch "$READY/$NAME"

    # Keep only the two newest complete snapshots on the standby.
    cd "$READY"
    for old in $(${pkgs.coreutils}/bin/ls -1 | ${pkgs.coreutils}/bin/sort -r | ${pkgs.coreutils}/bin/tail -n +3); do
      ${pkgs.coreutils}/bin/rm -f "$READY/$old"
      ${pkgs.btrfs-progs}/bin/btrfs subvolume delete "$SNAPS/root-$old" >/dev/null 2>&1 || true
      ${pkgs.btrfs-progs}/bin/btrfs subvolume delete "$SNAPS/home-$old" >/dev/null 2>&1 || true
    done

    # Remove partial receives that have no complete marker.
    for snap in "$SNAPS"/root-* "$SNAPS"/home-*; do
      [ -e "$snap" ] || continue
      snapbase=$(${pkgs.coreutils}/bin/basename "$snap")
      case "$snapbase" in
        root-*) n="''${snapbase#root-}" ;;
        home-*) n="''${snapbase#home-}" ;;
      esac
      if [ ! -f "$READY/$n" ]; then
        ${pkgs.btrfs-progs}/bin/btrfs subvolume delete "$snap" >/dev/null 2>&1 || true
      fi
    done
  '';

  mountScript = pkgs.writeShellScript "website-standby-mount" ''
    set -eu
    FLAG=${flag}
    ROOT=${base}/active-root
    ACTIVE_HOME=${base}/active-home
    [ -e "$FLAG" ] || exit 0
    if [ ! -d "$ROOT/var/lib/continuwuity" ] || [ ! -d "$ACTIVE_HOME/moonburst/Music" ]; then
      echo "website-standby-mount: active snapshot is missing" >&2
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

    bind_mount "$ROOT/var/lib/continuwuity" /var/lib/continuwuity
    bind_mount "$ROOT/var/lib/mautrix-discord" /var/lib/mautrix-discord
    bind_mount "$ROOT/var/lib/tumblr-bridge" /var/lib/tumblr-bridge
    bind_mount "$ROOT/var/lib/navidrome" /var/lib/navidrome
    bind_mount "$ROOT/var/lib/audiobookshelf" /var/lib/audiobookshelf
    bind_mount "$ROOT/var/lib/postgresql" /var/lib/postgresql
    bind_mount "$ROOT/var/lib/private/microbin" /var/lib/private/microbin
    bind_mount "$ROOT/var/lib/microbin-storage" /mnt/3TBHDD/microbin-storage
    bind_mount "$ROOT/var/lib/microbin-tmp" /mnt/3TBHDD/microbin-tmp
    bind_mount "$ROOT/mnt/nvme1tb/Audio Books" "/mnt/nvme1tb/Audio Books"
    bind_mount "$ACTIVE_HOME/moonburst/Music" /home/moonburst/Music
    echo "website-standby-mount: bind mounts ready" >&2
  '';

  promoteScript = pkgs.writeShellScript "website-standby-promote" ''
    set -eu
    BASE=${base}
    SNAPS=${snapshots}
    READY=${ready}
    FLAG=${flag}
    ACTIVE_ROOT="$BASE/active-root"
    ACTIVE_HOME="$BASE/active-home"

    latest=$(${pkgs.coreutils}/bin/ls -1 "$READY" 2>/dev/null | ${pkgs.coreutils}/bin/sort | ${pkgs.coreutils}/bin/tail -n 1 || true)
    if [ -z "$latest" ]; then
      echo "website-standby-promote: no complete snapshot is ready" >&2
      exit 1
    fi
    if [ ! -d "$SNAPS/root-$latest" ] || [ ! -d "$SNAPS/home-$latest" ]; then
      echo "website-standby-promote: snapshot $latest is incomplete" >&2
      exit 1
    fi

    for dst in /var/lib/continuwuity /var/lib/mautrix-discord /var/lib/tumblr-bridge \
               /var/lib/navidrome /var/lib/audiobookshelf /var/lib/postgresql \
               /var/lib/private/microbin /mnt/3TBHDD/microbin-storage \
               /mnt/3TBHDD/microbin-tmp "/mnt/nvme1tb/Audio Books" /home/moonburst/Music; do
      if ${pkgs.util-linux}/bin/findmnt -M "$dst" >/dev/null 2>&1; then
        ${pkgs.util-linux}/bin/umount "$dst" || true
      fi
    done

    if [ -e "$ACTIVE_ROOT" ]; then
      ${pkgs.btrfs-progs}/bin/btrfs subvolume delete "$ACTIVE_ROOT" >/dev/null 2>&1 || true
    fi
    if [ -e "$ACTIVE_HOME" ]; then
      ${pkgs.btrfs-progs}/bin/btrfs subvolume delete "$ACTIVE_HOME" >/dev/null 2>&1 || true
    fi

    ${pkgs.btrfs-progs}/bin/btrfs subvolume snapshot "$SNAPS/root-$latest" "$ACTIVE_ROOT"
    ${pkgs.btrfs-progs}/bin/btrfs subvolume snapshot "$SNAPS/home-$latest" "$ACTIVE_HOME"

    # Moonburst has a different UID/GID on moonbeauty. Fix the writable
    # copies that Navidrome needs and the music library it reads.
    ${pkgs.coreutils}/bin/chown -R moonburst:users "$ACTIVE_ROOT/var/lib/navidrome"
    ${pkgs.coreutils}/bin/chown -R moonburst:moonburst "$ACTIVE_HOME/moonburst/Music"

    ${pkgs.coreutils}/bin/rm -f /run/website-standby-misses
    : > "$FLAG"
    ${pkgs.systemd}/bin/systemctl start website-standby-mount.service
    ${pkgs.systemd}/bin/systemctl start postgresql.service
    ${pkgs.coreutils}/bin/sleep 2
    ${pkgs.systemd}/bin/systemctl start postgresql-setup.service \
      mautrix-discord-registration.service continuwuity-smtp-uri.service \
      continuwuity.service mautrix-discord.service tumblr-bridge.service \
      navidrome.service audiobookshelf.service microbin.service \
      microbin-chunk-uploader.service matrix-registration-portal.service \
      nginx.service cloudflared-tunnel.service
    echo "website-standby-promote: promoted snapshot $latest" >&2
  '';

  failbackScript = pkgs.writeShellScript "website-standby-failback" ''
    set -Eeuo pipefail
    BASE=${base}
    FLAG=${flag}
    BUSY=/run/website-standby-failback-busy
    HEALTH=/run/website-standby-healthy
    ACTIVE_ROOT="$BASE/active-root"
    ACTIVE_HOME="$BASE/active-home"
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
        tumblr-bridge.service navidrome.service audiobookshelf.service \
        microbin.service microbin-chunk-uploader.service \
        matrix-registration-portal.service nginx.service cloudflared-tunnel.service
    }

    stop_website() {
      ${pkgs.systemd}/bin/systemctl stop \
        cloudflared-tunnel.service nginx.service matrix-registration-portal.service \
        microbin-chunk-uploader.service microbin.service audiobookshelf.service \
        navidrome.service tumblr-bridge.service mautrix-discord.service \
        mautrix-discord-registration.service continuwuity.service \
        continuwuity-smtp-uri.service postgresql-setup.service postgresql.service || true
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
    [ -d "$ACTIVE_ROOT/var/lib/continuwuity" ] || { echo "website-standby-failback: active root is missing" >&2; exit 1; }
    [ -d "$ACTIVE_HOME/moonburst/Music" ] || { echo "website-standby-failback: active home is missing" >&2; exit 1; }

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
      owner=''${3:-}
      args=(-aHAX --numeric-ids --delete --partial --rsync-path=/run/current-system/sw/bin/rsync -e "${pkgs.openssh}/bin/ssh $SSH_OPTS")
      if [ -n "$owner" ]; then
        args+=(--chown="$owner")
      fi
      rc=0
      "$RSYNC" "''${args[@]}" "$src/" "$CHILD:$dst/" || rc=$?
      if [ "$rc" -ne 0 ] && [ "$rc" -ne 24 ]; then
        echo "website-standby-failback: rsync failed for $src (rc=$rc)" >&2
        return "$rc"
      fi
      return 0
    }

    sync_all() {
      sync_path "$ACTIVE_ROOT/var/lib/continuwuity" /var/lib/continuwuity
      sync_path "$ACTIVE_ROOT/var/lib/mautrix-discord" /var/lib/mautrix-discord
      sync_path "$ACTIVE_ROOT/var/lib/tumblr-bridge" /var/lib/tumblr-bridge
      sync_path "$ACTIVE_ROOT/var/lib/navidrome" /var/lib/navidrome moonburst:users
      sync_path "$ACTIVE_ROOT/var/lib/audiobookshelf" /var/lib/audiobookshelf
      sync_path "$ACTIVE_ROOT/var/lib/postgresql" /var/lib/postgresql
      sync_path "$ACTIVE_ROOT/var/lib/private/microbin" /var/lib/private/microbin
      sync_path "$ACTIVE_ROOT/var/lib/microbin-storage" /var/lib/microbin-storage
      sync_path "$ACTIVE_ROOT/var/lib/microbin-tmp" /var/lib/microbin-tmp
      sync_path "$ACTIVE_ROOT/mnt/nvme1tb/Audio Books" "/mnt/nvme1tb/Audio Books"
      sync_path "$ACTIVE_HOME/moonburst/Music" /home/moonburst/Music moonburst:moonburst
    }

    # First copy while moonbeauty still serves. Files may change during this pass;
    # the second pass runs after the services are stopped and must be consistent.
    sync_all

    stop_website
    PAUSED=1
    sync_all

    # Remove the moonbeauty role flag before childsol starts, so a moonbeauty
    # reboot during the handoff leaves it passive.
    ${pkgs.coreutils}/bin/rm -f "$FLAG"
    FLAG_REMOVED=1

    ${pkgs.openssh}/bin/ssh $SSH_OPTS "$CHILD" /run/current-system/sw/bin/website-failback-activate

    DONE=1
    ${pkgs.coreutils}/bin/rm -f "$FLAG" "$HEALTH" "$BUSY"
    ${pkgs.systemd}/bin/systemctl stop website-standby-mount.service >/dev/null 2>&1 || true
    for dst in /var/lib/continuwuity /var/lib/mautrix-discord /var/lib/tumblr-bridge \
               /var/lib/navidrome /var/lib/audiobookshelf /var/lib/postgresql \
               /var/lib/private/microbin /mnt/3TBHDD/microbin-storage \
               /mnt/3TBHDD/microbin-tmp "/mnt/nvme1tb/Audio Books" /home/moonburst/Music; do
      if ${pkgs.util-linux}/bin/findmnt -M "$dst" >/dev/null 2>&1; then
        ${pkgs.util-linux}/bin/umount "$dst" || true
      fi
    done
    if [ -e "$ACTIVE_ROOT" ]; then
      ${pkgs.btrfs-progs}/bin/btrfs subvolume delete "$ACTIVE_ROOT" >/dev/null 2>&1 || true
    fi
    if [ -e "$ACTIVE_HOME" ]; then
      ${pkgs.btrfs-progs}/bin/btrfs subvolume delete "$ACTIVE_HOME" >/dev/null 2>&1 || true
    fi
    echo "website-standby-failback: childsol is active again" >&2
  '';

  watchdogScript = pkgs.writeShellScript "website-standby-watchdog" ''
    set -u
    FLAG=${flag}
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
      ${pkgs.coreutils}/bin/rm -f "$MISSFILE"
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
      if [ "$healthy" -lt 12 ]; then
        echo "website-standby-watchdog: childsol is back ($healthy/12)" >&2
        exit 0
      fi
      ${pkgs.coreutils}/bin/rm -f "$HEALTHFILE"
      ${pkgs.systemd}/bin/systemctl --no-block start website-standby-failback.service
      exit 0
    fi

    ${pkgs.coreutils}/bin/rm -f "$HEALTHFILE"
    if [ "$reachable" -eq 1 ]; then
      ${pkgs.coreutils}/bin/rm -f "$MISSFILE"
      exit 0
    fi

    # Do not promote while moonbeauty has no Internet connection. It cannot
    # serve publicly or judge whether childsol's site is still reachable.
    if ! ${pkgs.curl}/bin/curl -fsS --max-time 3 "$INTERNET_URL" >/dev/null 2>&1; then
      echo "website-standby-watchdog: moonbeauty has no Internet; not promoting" >&2
      ${pkgs.coreutils}/bin/rm -f "$MISSFILE"
      exit 0
    fi

    # If the public site is still up, childsol is serving. Do not promote.
    if ${pkgs.curl}/bin/curl -fsS --max-time 3 "$PUBLIC_URL" 2>/dev/null \
         | ${pkgs.gnugrep}/bin/grep -q '"versions"'; then
      echo "website-standby-watchdog: public site is up; not promoting" >&2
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
    if [ "$misses" -lt 12 ]; then
      echo "website-standby-watchdog: childsol unreachable and public site down ($misses/12)" >&2
      exit 0
    fi
    ${pkgs.coreutils}/bin/rm -f "$MISSFILE"
    ${pkgs.systemd}/bin/systemctl --no-block start website-standby-promote.service
  '';
in
{
  # Keep the website modules on moonbeauty, but all website units stay gated
  # until the failover marker exists.
  imports = [ ../childsol/website ];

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

  environment.systemPackages = [ receiveScript finalizeScript ];

  systemd.tmpfiles.rules = [
    "d ${base} 0700 root root -"
    "d ${snapshots} 0700 root root -"
    "d ${ready} 0700 root root -"
  ];

  systemd.services = (lib.genAttrs websiteServices (name: {
    unitConfig.ConditionPathExists = flag;
    after = [ "website-standby-mount.service" ];
    requires = [ "website-standby-mount.service" ];
  })) // {
    website-standby-mount = {
      description = "Bind the promoted website snapshot into place";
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
      description = "Promote the latest complete snapshot and start the website";
      path = [ pkgs.coreutils pkgs.util-linux pkgs.btrfs-progs pkgs.systemd ];
      serviceConfig = {
        Type = "oneshot";
        ExecStart = promoteScript;
        TimeoutStartSec = "300";
      };
    };

    website-standby-failback = {
      description = "Copy newer moonbeauty data back to childsol and return the primary role";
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
