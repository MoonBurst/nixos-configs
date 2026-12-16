{ config, pkgs, lib, ... }:

let
  moonbeautyHost = "192.168.12.196";
  sshOpts = "-i /etc/ssh/ssh_host_ed25519_key -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=4 -o StrictHostKeyChecking=yes -o UserKnownHostsFile=/etc/ssh/ssh_known_hosts";

  # Notify every logged-in desktop session on this host.
  notifyLocal = pkgs.writeShellScriptBin "smartd-notify-local" ''
    TITLE="''${1:-SMART Disk Alert}"
    MESSAGE=$(cat)
    for bus in /run/user/*/bus; do
      [ -S "$bus" ] || continue
      UID_NUM=$(${pkgs.coreutils}/bin/basename "$(${pkgs.coreutils}/bin/dirname "$bus")")
      USER_NAME=$(${pkgs.coreutils}/bin/id -nu "$UID_NUM" 2>/dev/null) || continue
      PID=$(${pkgs.procps}/bin/pgrep -u "$UID_NUM" -n 2>/dev/null) || PID=""
      USER_DISPLAY=""
      USER_WAYLAND=""
      if [ -n "$PID" ] && [ -r "/proc/$PID/environ" ]; then
        USER_DISPLAY=$(${pkgs.gnugrep}/bin/grep -z '^DISPLAY=' "/proc/$PID/environ" 2>/dev/null | ${pkgs.coreutils}/bin/cut -d= -f2- | ${pkgs.coreutils}/bin/tr -d '\0' || true)
        USER_WAYLAND=$(${pkgs.gnugrep}/bin/grep -z '^WAYLAND_DISPLAY=' "/proc/$PID/environ" 2>/dev/null | ${pkgs.coreutils}/bin/cut -d= -f2- | ${pkgs.coreutils}/bin/tr -d '\0' || true)
      fi
      ${pkgs.sudo}/bin/sudo -u "$USER_NAME" \
        DBUS_SESSION_BUS_ADDRESS="unix:path=$bus" \
        DISPLAY="$USER_DISPLAY" \
        WAYLAND_DISPLAY="$USER_WAYLAND" \
        ${pkgs.libnotify}/bin/notify-send -u critical "$TITLE" "$MESSAGE" || true
    done
  '';

  notifyScript = pkgs.writeShellScript "smartd-notify" ''
    printf '%s\n' "''${SMARTD_MESSAGE:-}" | ${notifyLocal}/bin/smartd-notify-local "SMART Disk Alert" || true
    ${lib.optionalString (config.networking.hostName == "childsol") ''
      # Childsol has no desktop session, so also alert moonbeauty over SSH.
      printf '%s\n' "''${SMARTD_MESSAGE:-}" | ${pkgs.coreutils}/bin/timeout 8 \
        ${pkgs.openssh}/bin/ssh ${sshOpts} root@${moonbeautyHost} \
        "/run/current-system/sw/bin/smartd-notify-local 'SMART Disk Alert on childsol'" || true
    ''}
  '';
in
{
  environment.systemPackages = [ notifyLocal ];

  services.smartd = {
    enable = true;
    defaults.monitored = ''
      -a -o on -S on -n standby,q -s (S/../.././02) -M exec ${notifyScript}
    '';
  };
}
