{ config, pkgs, lib, unstablePkgs, ... }:

let
  # The two bridges and the double-puppet helper each have an appservice
  # registration that the homeserver loads.
  registrationPath = "/run/discord-registration.yaml";
  tumblrRegistrationPath = "/run/tumblr-registration.yaml";
  doublePuppetRegistrationPath = "/run/doublepuppet-registration.yaml";

  # continuwuity PR #2539 adds per-room incoming event queues. Without it, one
  # slow room transaction blocks federation across the whole server (bug
  # #2644), which makes clients show "waiting for this message". The fix is
  # not in release 26.11.1 yet, so build the PR head commit until it lands.
  continuwuityPatched = unstablePkgs.matrix-continuwuity.overrideAttrs (_: {
    version = "26.11.1-pr2539";
    src = unstablePkgs.fetchFromGitea {
      domain = "forgejo.ellis.link";
      owner = "continuwuation";
      repo = "continuwuity";
      rev = "f28c1cef93906ae9656e6bab49e70ec45353985a";
      hash = "sha256-sPS9MQNF34BWAgtcuwbI3C3oqlggKpry6Cj1nJSu0AA=";
    };
    cargoHash = "sha256-8/TyOcpo5STgivZcwxrCit8xg8bmZYoE0tlHJo9xDGU=";
  });

  # lettre wants the Gmail address and app password URL-encoded inside the SMTP
  # URI, which sops cannot do, so build the URI at start-up. The file sits next
  # to the state directory, which is writable for the service user on every
  # start (a private runtime directory is not created before ExecStartPre).
  smtpUriScript = pkgs.writeShellScript "continuwuity-smtp-uri" ''
    set -u
    enc() {
      local s=$1 out= c i
      for ((i = 0; i < ''${#s}; i++)); do
        c=''${s:i:1}
        case $c in
          [[:alnum:]._~-]) out+=$c ;;
          *) out+=$(printf '%%%02X' "'$c") ;;
        esac
      done
      printf '%s' "$out"
    }
    addr=
    password=
    # Activation rewrites /run/secrets while units are restarting, so the files
    # can read as empty for several seconds. Wait for real values.
    for ((i = 0; i < 30; i++)); do
      addr=$(cat ${config.sops.secrets.gmail_address_website.path}) || addr=
      password=$(cat ${config.sops.secrets.gmail_code_website.path}) || password=
      if [ -n "$addr" ] && [ -n "$password" ]; then break; fi
      sleep 1
    done
    path=/var/lib/continuwuity/smtp-uri
    if [ -z "$addr" ] || [ -z "$password" ]; then
      # Never replace a working URI with a credential-less one: continuwuity's
      # start-up test passes without credentials and then every send fails.
      echo "<3>smtp-uri: secrets still empty, keeping the existing URI file" >&2
      exit 0
    fi
    umask 077
    install_uri() {
      printf '%s' "$1" > "$path"
      chown continuwuity:continuwuity "$path" 2>/dev/null || true
      chmod 600 "$path"
    }
    # continuwuity refuses to start when its own start-up SMTP check fails, so
    # a rejected password must never reach it: verify with curl first and fall
    # back to a credential-less URI (server runs, email disabled) if it fails.
    probe_out=
    auth_ok() {
      probe_out=$(${pkgs.curl}/bin/curl -sS -m 25 --connect-timeout 15 --ssl-reqd \
        --url smtps://smtp.gmail.com:465 --user "$addr:$1" \
        --mail-from "$addr" --mail-rcpt "$addr" -T /dev/null -o /dev/null -v \
        2>&1) || true
      printf '%s' "$probe_out" | grep -qE '^< 235'
    }
    pass=$password
    if ! auth_ok "$pass"; then
      # Google displays app passwords with spaces; some servers reject them in
      # that form, so retry without them before declaring the credential dead.
      pass_nospace=$(printf '%s' "$password" | tr -d ' ')
      if [ "$pass_nospace" != "$password" ] && auth_ok "$pass_nospace"; then
        pass=$pass_nospace
      else
        detail=$(printf '%s' "$probe_out" | grep -E '^< 5' | head -2 | tr -d '\r' | tr '\n' ' ')
        install_uri "smtps://:@smtp.gmail.com:465"
        echo "<3>smtp-uri: Gmail rejected the app password (''${detail:-no SMTP response}); installed a placeholder URI so continuwuity starts (email disabled)" >&2
        exit 0
      fi
    fi
    uri="smtps://$(enc "$addr"):$(enc "$pass")@smtp.gmail.com:465"
    install_uri "$uri"
    echo "<3>smtp-uri: verified and wrote ''${#uri} bytes (addr=''${#addr} pass=''${#pass})" >&2
  '';
in
{
  sops.secrets = {
    "matrix_macaroon_secret" = { owner = "continuwuity"; };
    "matrix_registration_secret" = { owner = "continuwuity"; };
    "matrix_double_puppet_secret" = { owner = "continuwuity"; };
    "matrix_double_puppet_hs_token" = { owner = "continuwuity"; };
  };

  sops.templates."continuwuity-env" = {
    owner = "continuwuity";
    content = ''
      CONTINUWUITY_REGISTRATION_TOKEN=${config.sops.placeholder.matrix_registration_secret}
      CONTINUWUITY_SMTP__CONNECTION_URI_FILE=/var/lib/continuwuity/smtp-uri
      CONTINUWUITY_SMTP__SENDER=${config.sops.placeholder.gmail_address_website}
    '';
  };

  # Continuwuity has no shared-secret password login. The bridges use this
  # second appservice's as_token to act as local users for double puppeting.
  sops.templates."doublepuppet-registration.yaml" = {
    path = doublePuppetRegistrationPath;
    owner = "continuwuity";
    content = ''
      id: doublepuppet
      url:
      as_token: ${config.sops.placeholder.matrix_double_puppet_secret}
      hs_token: ${config.sops.placeholder.matrix_double_puppet_hs_token}
      sender_localpart: doublepuppet
      rate_limited: false
      namespaces:
        users:
          - regex: '@.*:moonburst\\.net'
            exclusive: false
    '';
  };

  services.matrix-continuwuity = {
    enable = true;
    package = continuwuityPatched;
    settings = {
      global = {
        server_name = "moonburst.net";
        port = [ 6167 ];
        address = [ "127.0.0.1" ];
        well_known = {
          client = "https://moonburst.net";
          server = "moonburst.net:443";
        };
        max_request_size = 800000000;
        allow_registration = true;
        # Current URL preview keys: previews need a domain allowlist, and the
        # IP denylist blocks private, loopback, and link-local targets.
        url_preview_domain_explicit_allowlist = [ "*" ];
        ip_range_denylist = [
          "0.0.0.0/8"
          "10.0.0.0/8"
          "100.64.0.0/10"
          "127.0.0.0/8"
          "169.254.0.0/16"
          "172.16.0.0/12"
          "192.0.0.0/24"
          "192.0.2.0/24"
          "192.88.99.0/24"
          "192.168.0.0/16"
          "198.18.0.0/15"
          "198.51.100.0/24"
          "203.0.113.0/24"
          "224.0.0.0/4"
          "::/128"
          "::1/128"
          "fc00::/7"
          "fe80::/10"
          "fec0::/10"
          "ff00::/8"
          "2001:db8::/32"
        ];
      };
      appservice.config_files = [
        registrationPath
        tumblrRegistrationPath
        doublePuppetRegistrationPath
      ];
    };
  };


  # Ordering lives in [Unit]; putting After/Requires in serviceConfig emits
  # them into [Service], where systemd ignores them ("Unknown key").
  systemd.services.continuwuity = {
    after = [ "continuwuity-smtp-uri.service" ];
    requires = [ "continuwuity-smtp-uri.service" ];
  };

  systemd.services.continuwuity.serviceConfig = {
    DynamicUser = lib.mkForce false;
    User = "continuwuity";
    Group = "continuwuity";
    StateDirectory = "continuwuity";
    RuntimeDirectory = "continuwuity";
    RuntimeDirectoryMode = lib.mkForce "0700";
    ReadWritePaths = [ "/var/lib/continuwuity" ];
    EnvironmentFile = config.sops.templates."continuwuity-env".path;
    # Self-service password resets are sent by the homeserver itself; the URI
    # is written by continuwuity-smtp-uri.service below.
    StandardError = "journal";
    # Keep full logging so stuck federation transactions show up in the
    # journal. Release builds drop debug/trace, so "info" is the most detail
    # available. (systemd rejects "warn" and ignores the whole setting.)
    LogLevelMax = "info";
  };

  # lettre wants the Gmail address and app password URL-encoded inside the SMTP
  # URI, which sops cannot express, so a root oneshot writes it before
  # continuwuity starts: root can read the 0400 secrets and write into the 0700
  # state directory, and the script chowns the file to the service user.
  systemd.services.continuwuity-smtp-uri = {
    description = "Write the continuwuity SMTP connection URI";
    after = [ "sops-install-secrets.service" ];
    before = [ "continuwuity.service" ];
    requiredBy = [ "continuwuity.service" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = smtpUriScript;
    };
  };

  # Explicit IDs keep file ownership valid when moonbeauty boots a copy of
  # this host's data. 975 is unused on both machines (982 is uinput there).
  users.groups.continuwuity = { gid = 975; };
  users.users.continuwuity = {
    isSystemUser = true;
    uid = 988;
    group = "continuwuity";
    extraGroups = [ "mautrix-discord" "tumblr-bridge" ];
  };

  systemd.tmpfiles.rules = [
    "d /var/lib/continuwuity 0700 continuwuity continuwuity -"
    "d /var/lib/continuwuity/media 0700 continuwuity continuwuity -"
  ];
}
