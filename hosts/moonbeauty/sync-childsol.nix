{ config, pkgs, lib, ... }:

let
  repo = "/home/moonburst/nix";
  childsolHost = "childsol";
  sshKey = "/etc/ssh/ssh_host_ed25519_key";
  ssh = "${pkgs.openssh}/bin/ssh";
  # Root SSH to childsol uses the moonbeauty host key, the same trust that
  # failover uses. Childsol only accepts it from the Tailscale network.
  sshOpts = "-i ${sshKey} -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=yes -o UserKnownHostsFile=/etc/ssh/ssh_known_hosts";

  syncScript = pkgs.writeShellScriptBin "update-childsol" ''
    set -Eeuo pipefail

    if [ "$(${pkgs.coreutils}/bin/id -u)" -ne 0 ]; then
      echo "update-childsol: run as root (sudo update-childsol)" >&2
      exit 1
    fi

    BRANCH="''${1:-main}"

    echo "== Pulling origin/$BRANCH and rebuilding ${childsolHost} =="
    ${ssh} ${sshOpts} "root@${childsolHost}" "
      set -Eeuo pipefail
      /run/wrappers/bin/sudo -u moonburst -H /run/current-system/sw/bin/git -C ${repo} fetch origin
      /run/wrappers/bin/sudo -u moonburst -H /run/current-system/sw/bin/git -C ${repo} reset --hard 'origin/$BRANCH'
      /run/current-system/sw/bin/nixos-rebuild switch --flake 'path:${repo}#${childsolHost}' --option warn-dirty false --log-format bar-with-logs --quiet
    "
  '';
in
{
  environment.systemPackages = [ syncScript ];
}
