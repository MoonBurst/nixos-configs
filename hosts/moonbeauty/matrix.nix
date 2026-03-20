# --- matrix.nix ---
{ config, pkgs, lib, ... }:

let
  registrationPath = "/run/discord-registration.yaml";
  bridgeConfigPath = "/var/lib/mautrix-discord/bridge-config.yaml";
  puppetSecretPath = config.sops.secrets.matrix_double_puppet_secret.path;
  discordEnvPath = config.sops.templates."discord-env".path;

  element-web-config = pkgs.writeTextDir "config.json" (builtins.toJSON {
    default_server_config = {
      "m.homeserver" = { "base_url" = "https://moonburst.net"; "server_name" = "moonburst.net"; };
    };
    "element_call" = { "url" = "https://call.element.io"; "use_excalidraw" = true; };
    "features" = { "feature_group_calls" = true; "feature_video_rooms" = true; };
    disable_custom_urls = true;
    disable_guests = true;
    show_labs_settings = true;
  });
in
{
  nixpkgs.config.permittedInsecurePackages = [ "olm-3.2.16" ];

  sops.secrets = {
    "matrix_as_token" = { owner = "mautrix-discord"; };
    "matrix_hs_token" = { owner = "mautrix-discord"; };
    "discord_bot_token" = { owner = "mautrix-discord"; };
    "matrix_macaroon_secret" = { owner = "continuwuity"; };
    "matrix_registration_secret" = { owner = "continuwuity"; };
    "matrix_double_puppet_secret" = { owner = "continuwuity"; };
    "cloudflare_token" = { owner = "continuwuity"; };
  };

  sops.templates."mautrix-discord-config" = {
    path = bridgeConfigPath;
    owner = "mautrix-discord";
    content = ''
      homeserver:
        address: http://127.0.0.1:6167
        domain: moonburst.net
        verify_ssl: false
      appservice:
        address: http://127.0.0.1:29334
        port: 29334
        database:
          type: postgres
          uri: postgres:///mautrix-discord?host=/run/postgresql
        id: discord-bridge
        as_token: ${config.sops.placeholder.matrix_as_token}
        hs_token: ${config.sops.placeholder.matrix_hs_token}
        bot:
          username: discordbot
          displayname: Discord Bridge
      bridge:
        username_template: "discord_{{.}}"
        displayname_template: "{{.DisplayName}}"
        sync_with_custom_puppets: true
        get_embeds: true
        media_h_f_v: true
        disable_discord_reply_mention: false
        private_chat_portal_meta: true
        double_puppet_server_map:
          "moonburst.net": "http://127.0.0.1:6167"
        login_shared_secret_file:
          "moonburst.net": ${puppetSecretPath}
        permissions:
          "moonburst.net": "user"
          "@moonburst:moonburst.net": "admin"
      logging:
        print_level: debug
    '';
  };

  sops.templates."discord-env" = {
    owner = "mautrix-discord";
    content = "MAUTRIX_DISCORD_DISCORD_TOKEN=${config.sops.placeholder.discord_bot_token}";
  };

  sops.templates."discord-registration.yaml" = {
    path = registrationPath;
    owner = "continuwuity";
    content = ''
      id: discord-bridge
      as_token: ${config.sops.placeholder.matrix_as_token}
      hs_token: ${config.sops.placeholder.matrix_hs_token}
      namespaces:
        users:
          - exclusive: true
            regex: "@discord_.*:moonburst.net"
          - exclusive: true
            regex: "@discordbot:moonburst.net"
        aliases: [{ exclusive: true, regex: "#discord_.*:moonburst.net" }]
      url: "http://127.0.0.1:29334"
      sender_localpart: discordbot
      rate_limited: false
    '';
  };

  services.matrix-continuwuity = {
    enable = true;
    settings = {
      global = {
        server_name = "moonburst.net";
        port = [ 6167 ];
        address = [ "127.0.0.1" ];
        allow_registration = false;
        registration_token_file = config.sops.secrets.matrix_registration_secret.path;
        login_shared_secret_file = puppetSecretPath;
      };
      appservice.config_files = [ registrationPath ];
    };
  };

  systemd.services.continuwuity.serviceConfig = {
    DynamicUser = lib.mkForce false;
    User = "continuwuity";
    Group = "continuwuity";
    ReadWritePaths = [ "/var/lib/continuwuity" ];
  };

  services.mautrix-discord = {
    enable = true;
    registerToSynapse = false;
    environmentFile = discordEnvPath;
    settings = {
      homeserver = { address = "http://127.0.0.1:6167"; domain = "moonburst.net"; };
      appservice.database.type = "postgres";
    };
  };

  systemd.services.mautrix-discord = {
    after = [ "postgresql.service" ];
    serviceConfig = {
      ExecStart = lib.mkForce "${pkgs.mautrix-discord}/bin/mautrix-discord --config=${bridgeConfigPath}";
      SupplementaryGroups = [ "continuwuity" "postgres" ];
    };
  };

  services.postgresql = {
    enable = true;
    package = pkgs.postgresql_16;
    ensureDatabases = [ "mautrix-discord" ];
    ensureUsers = [{ name = "mautrix-discord"; ensureDBOwnership = true; }];
  };

  services.nginx = {
    enable = true;
    virtualHosts."moonburst.net" = {
      locations = {
        "= /.well-known/matrix/server".extraConfig = ''
          add_header Content-Type application/json;
          add_header Access-Control-Allow-Origin *;
          return 200 '{"m.server":"moonburst.net:443"}';
        '';
        "= /.well-known/matrix/client".extraConfig = ''
          add_header Content-Type application/json;
          add_header Access-Control-Allow-Origin *;
          return 200 '{
            "m.homeserver": {"base_url":"https://moonburst.net"},
            "org.matrix.msc4143.rtc_foci": [
              {
                "type": "livekit",
                "livekit_service_url": "https://livekit-jwt.call.matrix.org"
              }
            ]
          }';
        '';
        "/_matrix" = { proxyPass = "http://127.0.0.1:6167"; proxyWebsockets = true; };
        "= /config.json".alias = "${element-web-config}/config.json";
        "/" = { root = pkgs.element-web; index = "index.html"; };
      };
    };
  };

  systemd.services.cloudflared-tunnel = {
    wantedBy = [ "multi-user.target" ];
    serviceConfig = {
      EnvironmentFile = config.sops.secrets.cloudflare_token.path;
      ExecStart = "${pkgs.cloudflared}/bin/cloudflared tunnel --no-autoupdate run";
      Restart = "always";
      User = "continuwuity";
    };
  };

  users.groups.continuwuity = {};
  users.users.continuwuity = {
    isSystemUser = true;
    group = "continuwuity";
    extraGroups = [ "mautrix-discord" ];
  };

  systemd.tmpfiles.rules = [
    "d /var/lib/mautrix-discord 0750 mautrix-discord mautrix-discord -"
    "d /var/lib/continuwuity 0700 continuwuity continuwuity -"
  ];
}
