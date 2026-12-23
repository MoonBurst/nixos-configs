{ config, pkgs, lib, unstablePkgs, ... }:

let
  registrationPath = "/run/discord-registration.yaml";
  bridgeConfigPath = "/var/lib/mautrix-discord/bridge-config.yaml";
  discordEnvPath = config.sops.templates."discord-env".path;

  # Also check this room for missed Discord messages when a message is sent or
  # received, so the bridge does not need a restart to recover a gap.
  # The source patch is inline so no separate patch file is needed.
  # This bridge (0.7.x) has no goolm support. Bridge encryption is already
  # disabled in the config below (the bot account is deactivated), so build
  # with nocrypto. That drops the libolm dependency (an insecure package) and
  # the result does not link libolm.
  mautrixDiscord = unstablePkgs.buildGoModule {
    pname = "mautrix-discord";
    inherit (unstablePkgs.mautrix-discord) version src;
    vendorHash = unstablePkgs.mautrix-discord.vendorHash;
    ldflags = [ "-s" "-w" ];
    tags = [ "nocrypto" ];
    doCheck = false;
    meta.mainProgram = "mautrix-discord";
    postPatch = ''
      patch -p1 <<'PATCH_EOF'
      diff --git a/backfill.go b/backfill.go
      index c4966bd..8c36d10 100644
      --- a/backfill.go
      +++ b/backfill.go
      @@ -52,6 +52,14 @@ func (portal *Portal) forwardBackfillInitial(source *User, thread *Thread) {
       }
       
       func (portal *Portal) ForwardBackfillMissed(source *User, serverLastMessageID string, thread *Thread) {
      +	portal.forwardBackfillLock.Lock()
      +	defer portal.forwardBackfillLock.Unlock()
      +	portal.forwardBackfillMissedLocked(source, serverLastMessageID, thread)
      +}
      +
      +// forwardBackfillMissedLocked runs missed-message backfill when the caller
      +// already holds forwardBackfillLock.
      +func (portal *Portal) forwardBackfillMissedLocked(source *User, serverLastMessageID string, thread *Thread) {
       	if portal.MXID == "" {
       		return
       	}
      @@ -75,9 +83,6 @@ func (portal *Portal) ForwardBackfillMissed(source *User, serverLastMessageID st
       	}
       	log := with.Logger()
       
      -	portal.forwardBackfillLock.Lock()
      -	defer portal.forwardBackfillLock.Unlock()
      -
       	var lastMessage *database.Message
       	if thread != nil {
       		lastMessage = portal.bridge.DB.Message.GetLastInThread(portal.Key, thread.ID)
      diff --git a/portal.go b/portal.go
      index db26a0e..572e99a 100644
      --- a/portal.go
      +++ b/portal.go
      @@ -583,6 +583,11 @@ func (portal *Portal) handleDiscordMessages(msg portalDiscordMessage) {
       
       	switch convertedMsg := msg.msg.(type) {
       	case *discordgo.MessageCreate:
      +		// Before bridging a new message, fill any gap since the last
      +		// bridged message in this room. This only checks this portal, and
      +		// the duplicate check in handleDiscordMessageCreate skips messages
      +		// that the backfill already inserted.
      +		portal.forwardBackfillMissedLocked(msg.user, convertedMsg.Message.ID, msg.thread)
       		portal.handleDiscordMessageCreate(msg.user, convertedMsg.Message, msg.thread)
       	case *discordgo.MessageUpdate:
       		portal.handleDiscordMessageUpdate(msg.user, convertedMsg.Message)
      @@ -1618,6 +1623,25 @@ func (portal *Portal) handleMatrixMessage(sender *User, evt *event.Event) {
       		channelID = threadID
       	}
       
      +	// A Matrix message in this room is a chance to catch missed Discord
      +	// messages before sending it. Only this portal is checked.
      +	if !isWebhookSend {
      +		meta, err := sess.Channel(channelID)
      +		if err != nil {
      +			portal.log.Warn().Err(err).
      +				Str("channel_id", channelID).
      +				Msg("Failed to fetch channel metadata to check for missed messages")
      +		} else {
      +			var thread *Thread
      +			if threadID != "" {
      +				thread = portal.bridge.GetThreadByID(threadID, nil)
      +			}
      +			if threadID == "" || thread != nil {
      +				portal.forwardBackfillMissedLocked(sender, meta.LastMessageID, thread)
      +			}
      +		}
      +	}
      +
       	var sendReq discordgo.MessageSend
       
       	var description string
      PATCH_EOF
      # Discord's Cloudflare edge blocks mautrix-discord's impersonated Chrome
      # TLS fingerprint (HTTP 403, code 40333) from this host, while the normal
      # Go HTTP transport works. Keep the Chrome fingerprint only for the
      # gateway HTTP/1.1 web socket handshake; use a plain transport for REST.
      substituteInPlace http.go \
        --replace-fail 'func compileTransport(onlyAdvertiseHTTP1InALPN bool, proxy *url.URL) http.RoundTripper {' \
          'func compileTransport(onlyAdvertiseHTTP1InALPN bool, proxy *url.URL) http.RoundTripper {
      	if !onlyAdvertiseHTTP1InALPN {
      		transport := &http.Transport{}
      		if proxy != nil {
      			transport.Proxy = http.ProxyURL(proxy)
      		}
      		return transport
      	}'
      # The gateway handshake also goes through Cloudflare. Use the plain
      # transport there too; a custom http.Transport uses HTTP/1.1 only, which
      # is what the websocket handshake needs.
      substituteInPlace user.go \
        --replace-fail 'compileTransport(true, proxyURL)' \
          'compileTransport(false, proxyURL)'
    '';
  };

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
