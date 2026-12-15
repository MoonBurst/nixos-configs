{ config, pkgs, lib, ... }:

let
  musicDomain = "music.moonburst.net";
in
{
  services.navidrome = {
    enable = true;
    settings = {
      Address = "127.0.0.1";
      Port = 4533;
      MusicFolder = "/home/moonburst/Music";
      LogLevel = "INFO";
      DefaultTheme = "Dark";
      EnableCoverAnimation = true;
      EnableTranscodingConfig = true;
      EnableSharing = true;

      ReverseProxyUserHeader = "Remote-User";
      ReverseProxyWhitelist = "127.0.0.1/32, ::1/128";
      "ExtAuth.UserHeader" = "Remote-User";
      "ExtAuth.TrustedSources" = "127.0.0.1/32, ::1/128";
    };
  };

  # Keep the module's system IDs stable on both hosts even though the service
  # itself runs as moonburst to read the music library.
  users.groups.navidrome = { gid = 978; };
  users.users.navidrome = { uid = 985; };

  systemd.services.navidrome.serviceConfig = {
    DynamicUser = lib.mkForce false;
    User = lib.mkForce "moonburst";
    Group = lib.mkForce "users";
    ProtectHome = lib.mkForce false;
    ProtectSystem = lib.mkForce false;
    PrivateUsers = lib.mkForce false;
  };

  systemd.tmpfiles.rules = [
    "Z /var/lib/navidrome 0755 moonburst users -"
  ];

  services.nginx.virtualHosts."${musicDomain}" = {
    listen = [ { addr = "0.0.0.0"; port = 80; } { addr = "[::]"; port = 80; } ];
    locations."/" = {
      proxyPass = "http://127.0.0.1:4533";
      # Note: No duplicate Host header here!
      extraConfig = ''
        proxy_set_header Remote-User "guest";
        add_header X-Robots-Tag "noindex, nofollow, noarchive" always;
      '';
    };
  };
}
