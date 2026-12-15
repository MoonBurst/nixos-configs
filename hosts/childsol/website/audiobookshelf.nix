{ config, pkgs, lib, ... }: {
  services.audiobookshelf = {
    enable = true;
    host = "127.0.0.1";
    port = 8000;
  };

  # Stable IDs shared by childsol and moonbeauty for the replicated data.
  users.groups.audiobookshelf = { gid = 983; };
  users.users.audiobookshelf = { uid = 989; };

  systemd.services.audiobookshelf.serviceConfig = {
    SupplementaryGroups = [ "users" ];
  };

  services.nginx.virtualHosts."audiobooks.moonburst.net" = {
    locations."/" = {
      proxyPass = "http://127.0.0.1:${toString config.services.audiobookshelf.port}";
      proxyWebsockets = true;
              extraConfig = ''
          proxy_buffering off;
          proxy_read_timeout 86400s;
          proxy_send_timeout 86400s;
          add_header X-Content-Type-Options "nosniff" always;
          add_header X-Frame-Options "SAMEORIGIN" always;
          add_header Referrer-Policy "strict-origin-when-cross-origin" always;
        '';
    };
  };
}
