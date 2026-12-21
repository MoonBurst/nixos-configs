{ config, pkgs, lib, ... }:

let
  dnsOptimizerScript = pkgs.writeShellScriptBin "dns-optimizer" ''
    # DNS Providers to test
    declare -A DNS_SERVERS=(
      ["1.1.1.1"]="Cloudflare"
      ["8.8.8.8"]="Google"
      ["9.9.9.9"]="Quad9"
    )

    get_latency() {
      # Ping 3 times, timeout 2s, extract the average RTT (5th field when split by '/')
      local latency=$(ping -c 3 -W 2 "$1" 2>/dev/null | awk -F'/' '/rtt/ {print $5}')
      if [ -z "$latency" ]; then
        echo "999.9" # Fallback high latency if ping fails
      else
        echo "$latency"
      fi
    }

    TMPDIR=$(mktemp -d)
    trap 'rm -rf "$TMPDIR"' EXIT

    # Ping all providers at the same time so a down server cannot stall the rest.
    for ip in "''${!DNS_SERVERS[@]}"; do
      get_latency "$ip" > "$TMPDIR/$ip" &
    done
    wait

    echo "=== Starting DNS Latency Optimization ==="

    # Collect all results in one file, then read it once.
    RESULTS="$TMPDIR/results"
    for ip in "''${!DNS_SERVERS[@]}"; do
      echo "$ip ''${DNS_SERVERS[$ip]} $(cat "$TMPDIR/$ip")" >> "$RESULTS"
    done

    while read -r ip name latency; do
      echo "Provider: $name ($ip) | Latency: $latency ms"
    done < "$RESULTS"

    # One awk pass picks the lowest latency (the first row sets the start).
    read -r FASTEST_IP FASTEST_NAME MIN_LATENCY < <(awk '{ if (NR == 1 || $3 + 0 < min) { min = $3 + 0; ip = $1; name = $2 } } END { print ip, name, min }' "$RESULTS")

    echo "Fastest DNS determined: $FASTEST_NAME ($FASTEST_IP) at $MIN_LATENCY ms"

    # Find active default network interface
    INTERFACE=$(ip route show | grep default | awk '{print $5}' | head -n1)
    if [ -z "$INTERFACE" ]; then
      echo "Error: No default network interface found."
      exit 1
    fi

    # Dynamically apply the change depending on the network stack active
    if systemctl is-active --quiet systemd-resolved.service; then
      echo "Applying changes via systemd-resolved on interface $INTERFACE..."
      resolvectl dns "$INTERFACE" "$FASTEST_IP"
      resolvectl flush-caches
      echo "Successfully updated systemd-resolved."
      
    elif systemctl is-active --quiet NetworkManager.service; then
      echo "Applying changes via NetworkManager on interface $INTERFACE..."
      nmcli device modify "$INTERFACE" ipv4.dns "$FASTEST_IP"
      echo "Successfully updated NetworkManager."
      
    else
      echo "Warning: Neither systemd-resolved nor NetworkManager is active. DNS cannot be safely updated at runtime."
      exit 1
    fi
  '';
in
{
  environment.systemPackages = [
    dnsOptimizerScript
    pkgs.bind.dnsutils # Installs 'dig' for testing resolution speeds
  ];

  # 1. Systemd Service Definition with Explicit Path Dependencies
  systemd.services.dns-optimizer = {
    description = "Measure and optimize DNS resolver latency";
    after = [ "network.target" ]; # Corrected placement (unit-level)
    
    # This imports the required binary runtimes directly into the service environment
    path = [
      pkgs.coreutils      # Provides 'mktemp' / 'cat' / 'rm'
      pkgs.iproute2       # Provides 'ip'
      pkgs.gawk           # Provides 'awk'
      pkgs.iputils        # Provides 'ping'
      pkgs.gnugrep        # Provides 'grep'
      pkgs.systemd        # Provides 'resolvectl' / 'systemctl'
      pkgs.networkmanager # Provides 'nmcli'
    ];

    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${dnsOptimizerScript}/bin/dns-optimizer";
    };
  };

  # 2. Systemd Timer to run the service periodically
  systemd.timers.dns-optimizer = {
    description = "Timer to run the DNS Latency Optimizer every 6 hours";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "2m";         
      OnUnitActiveSec = "6h";   
      AccuracySec = "1m";
    };
  };
}
