{ config, pkgs, lib, unstablePkgs, ... }:

let
  registrationPath = "/run/discord-registration.yaml";
  bridgeConfigPath = "/var/lib/mautrix-discord/bridge-config.yaml";
  discordEnvPath = config.sops.templates."discord-env".path;

  # Also check this room for missed Discord messages when a message is sent or
  # received, so the bridge does not need a restart to recover a gap.
  mautrixDiscord = unstablePkgs.mautrix-discord.overrideAttrs (old: {
    patches = (old.patches or [ ]) ++ [ ./mautrix-discord-backfill-on-message.patch ];
  });

in
{
  sops.secrets = {
    "matrix_as_token" = { owner = "mautrix-discord"; };
    "matrix_hs_token" = { owner = "mautrix-discord"; };
    "discord_bot_token" = { owner = "mautrix-discord"; };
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
        # Without this the bridge listens on every interface; only the
        # homeserver (loopback) ever needs to reach it.
        hostname: 127.0.0.1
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
        # Allow replies in bridged DMs even when the Discord user is not on the
        # friend list. Discord may still refuse if the user blocks DMs.
        forbid_dming_strangers: false
        double_puppet_server_map:
          "moonburst.net": "http://127.0.0.1:6167"
        # Continuwuity has no shared-secret password login, so use the separate
        # doublepuppet appservice token. 0.7.x is the legacy bridge, so the
        # value goes in this map with the `as_token:` prefix.
        login_shared_secret_map:
          "moonburst.net": "as_token:${config.sops.placeholder.matrix_double_puppet_secret}"
        # Restore Discord messages missed while the bridge was offline.
        # -1 means fetch all messages since the last bridged message.
        backfill:
          forward_limits:
            initial:
              dm: 0
              channel: 0
              thread: 0
            missed:
              dm: -1
              channel: -1
              thread: -1
          max_guild_members: -1
        # End-to-bridge encryption has to stay off: turning it on makes the
        # bridge log in as @discordbot:moonburst.net to create a crypto device,
        # and that account is deactivated on the homeserver (M_USER_DEACTIVATED),
        # which aborts startup. Reactivate the bot with
        # `!admin users reactivate @discordbot:moonburst.net` first, then set
        # these to true.
        encryption:
          allow: false
          default: false
        permissions:
          "moonburst.net": "user"
          "@moonburst:moonburst.net": "admin"
      logging:
        print_level: debug
    '';
  };

  sops.templates."discord-env" = {
    owner = "mautrix-discord";
    content = ''
      MAUTRIX_DISCORD_DISCORD_TOKEN=${config.sops.placeholder.discord_bot_token}
      MATRIX_AS_TOKEN=${config.sops.placeholder.matrix_as_token}
      MATRIX_HS_TOKEN=${config.sops.placeholder.matrix_hs_token}
    '';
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
      rate_limited: true
      de.sorunome.msc2409.push_ephemeral: true
      receive_ephemeral: true
    '';
  };

  # The bridge reads the sops-rendered config, not the module-generated one, so
  # this is the only place its settings live.
  services.mautrix-discord = {
    enable = true;
    package = mautrixDiscord;
    registerToSynapse = false;
    environmentFile = discordEnvPath;
    # Only here to satisfy the module's homeserver assertion: the bridge runs
    # from the sops-rendered config, which repeats these two values.
    settings.homeserver = {
      address = "http://127.0.0.1:6167";
      domain = "moonburst.net";
    };
  };

  systemd.services.mautrix-discord = {
    after = [ "postgresql.service" ];
    serviceConfig = {
      ExecStart = lib.mkForce "${mautrixDiscord}/bin/mautrix-discord --config=${bridgeConfigPath}";
      SupplementaryGroups = [ "continuwuity" "postgres" ];
    };
  };

  # Same numeric IDs on both website servers so replicated files keep access.
  users.groups.mautrix-discord = { gid = 981; };
  users.groups.mautrix-discord-registration = { gid = 980; };
  users.users.mautrix-discord = { uid = 987; };

  systemd.tmpfiles.rules = [
    "d /var/lib/mautrix-discord 0750 mautrix-discord mautrix-discord -"
  ];
}
