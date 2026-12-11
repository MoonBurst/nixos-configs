{ config, pkgs, lib, unstablePkgs, ... }:

let
  puppetSecretPath = config.sops.secrets.matrix_double_puppet_secret.path;

  # Both bridges publish appservice registrations that the homeserver loads.
  registrationPath = "/run/discord-registration.yaml";
  tumblrRegistrationPath = "/run/tumblr-registration.yaml";
in
{
  nixpkgs.config.permittedInsecurePackages = [
    "olm-3.2.16"
  ];

  sops.secrets = {
    "matrix_macaroon_secret" = { owner = "continuwuity"; };
    "matrix_registration_secret" = { owner = "continuwuity"; };
    "matrix_double_puppet_secret" = { owner = "continuwuity"; };
  };

  sops.templates."continuwuity-env" = {
    owner = "continuwuity";
    content = ''
      CONTINUWUITY_REGISTRATION_TOKEN=${config.sops.placeholder.matrix_registration_secret}
    '';
  };

  services.matrix-continuwuity = {
    enable = true;
    package = unstablePkgs.matrix-continuwuity;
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
        login_shared_secret_file = puppetSecretPath;
        url_preview = true;
        url_preview_ip_range_blacklist = [ "127.0.0.0/8" "10.0.0.0/8" "172.16.0.0/12" "192.168.0.0/16" "::1/128" ];
      };
      appservice.config_files = [
        registrationPath
        tumblrRegistrationPath
      ];
    };
  };


  systemd.services.continuwuity.serviceConfig = {
    DynamicUser = lib.mkForce false;
    User = "continuwuity";
    Group = "continuwuity";
    StateDirectory = "continuwuity";
    ReadWritePaths = [ "/var/lib/continuwuity" ];
    EnvironmentFile = config.sops.templates."continuwuity-env".path;
    # "warn" instead of "err": errors stay quiet but a broken federation or
    # media setup still shows up instead of failing silently.
    LogLevelMax = "warn";
  };

  users.groups.continuwuity = {};
  users.users.continuwuity = {
    isSystemUser = true;
    group = "continuwuity";
    extraGroups = [ "mautrix-discord" "tumblr-bridge" ];
  };

  systemd.tmpfiles.rules = [
    "d /var/lib/continuwuity 0700 continuwuity continuwuity -"
    "d /var/lib/continuwuity/media 0700 continuwuity continuwuity -"
  ];
}
