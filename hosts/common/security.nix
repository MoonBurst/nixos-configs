# --- security.nix ---
{ config, pkgs, inputs, lib, ... }: {
  imports = [
    inputs.sops-nix.nixosModules.sops
  ];

  # --- Shared Secrets (SOPS) ---
  sops = {
    defaultSopsFile = ../../secrets.yaml;
    defaultSopsFormat = "yaml";

    age.keyFile = "/home/moonburst/.config/sops/age/moon_keys.txt";
    age.sshKeyPaths = [ "/etc/ssh/ssh_host_ed25519_key" ];

    secrets = {
      # --- System & User Secrets ---
      moonburst_password = { neededForUsers = true; };
      git_token.owner = "moonburst";
      sops_key = { neededForUsers = true; };
      borg_passphrase = { };
      nextcloud_url = { };
      nextcloud_user = { };
      nextcloud_pass = { };
      weather_api_key.owner = "moonburst";
      weather_city.owner = "moonburst";
      gemini_token.owner = "moonburst";
    };
  };

  programs.git = {
    enable = true;
    config = {
      credential = {
        helper = "!f() { echo \"username=MoonBurst\"; echo \"password=$(cat /run/secrets/git_token)\"; }; f";
      };
    };
  };

  systemd.tmpfiles.rules = [
    "d /home/moonburst/.config/sops/age 0700 moonburst users - -"
  ];

  # --- SSH Server Settings ---
  services.openssh = {
    enable = true;
    listenAddresses = [
      { addr = "0.0.0.0"; port = 22; }
    ];
    settings = {
      PasswordAuthentication = false;
      KbdInteractiveAuthentication = false;
      PermitRootLogin = "no";
      GatewayPorts = "yes";
    };
  };

  # --- Tailscale Private Network (Global Remote Access) ---
  services.tailscale.enable = true;
  services.tailscale.extraSetFlags = [ "--accept-dns=true" ];
  networking.firewall.trustedInterfaces = [ "tailscale0" ];

  # --- Local Network Autodiscovery (mDNS Fallback) ---
  services.avahi = {
    enable = true;
    nssmdns4 = true;
    publish = {
      enable = true;
      addresses = true;
      workstation = true;
    };
  };

  # --- SSH Client Configuration ---
  programs.ssh = {
    startAgent = false;
    extraConfig = ''
      Host moonbeauty
        HostName moonbeauty
        User moonburst

      Host childsol
        HostName childsol
        User moonburst

      Host lunarchild
        HostName lunarchild
        User moonburst
    '';
  };
services.adguardhome = {
  enable = true;
  # The web interface has no password, so it must not leave the box: a LAN
  # client could otherwise read every device's query history and rewrite the
  # DNS upstreams. `host` is the knob that binds it (settings.http.address is
  # ignored by the module); `openFirewall` only ever opened this UI, not DNS.
  host = "127.0.0.1";
  port = 3000;
  openFirewall = false;
  settings = {
    dns = {
      bind_hosts = [ "0.0.0.0" ];
      # Cloudflare first: it is authoritative for our own proxied zone and is
      # never holding a stale negative for a just-added record. Quad9 stays in
      # rotation and as the fallback for its filtering.
      upstream_dns = [
        "https://cloudflare-dns.com/dns-query"
        "https://dns10.quad9.net/dns-query"
      ];
      fallback_dns = [ "https://dns10.quad9.net/dns-query" ];
      # Cap how long any cached answer (including a negative one) is served.
      cache_ttl_min = 60;
      cache_ttl_max = 300;
    };
  };
};
networking.nameservers = [ "127.0.0.1" ];

  # --- PAM Lockscreen Configuration ---
  security.pam.services.quickshell.enableGnomeKeyring = true;
  security.pam.services.swaylock.enableGnomeKeyring = true;

  services.gnome.gnome-keyring.enable = true;
  services.gnome.gcr-ssh-agent.enable = false;
  security.pam.services.greetd.enableGnomeKeyring = true;
  services.xserver.displayManager.lightdm.enable = false;

  programs.gnupg.agent = {
    enable = true;
    enableSSHSupport = true;
  };

  services.gvfs.enable = true;
  services.udisks2.enable = true;
  programs.fuse.userAllowOther = true;
  security.polkit.enable = true;
  security.rtkit.enable = true;
  boot.tmp.useTmpfs = true;
  environment.systemPackages = with pkgs; [
    sops age pass authenticator cloudflared gnome-keyring
  ];
}
