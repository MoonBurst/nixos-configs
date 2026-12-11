{ config, pkgs, lib, inputs ? { }, ... }:

let
  # One package set for the unstable parts of the Matrix stack (continuwuity,
  # both bridges, cloudflared). Shared through _module.args so the per-service
  # files do not each import nixpkgs-unstable on their own.
  unstablePkgs = import (if inputs ? nixpkgs-unstable then inputs.nixpkgs-unstable else pkgs.path) {
    system = pkgs.stdenv.hostPlatform.system;
    config = {
      permittedInsecurePackages = [ "olm-3.2.16" ];
    };
  };
in
{
  _module.args.unstablePkgs = unstablePkgs;

  imports = [
    ./matrix.nix
    ./mautrix-discord.nix
    ./tumblr-bridge.nix
    ./nginx.nix
    ./navidrome.nix
    ./microbin.nix
    ./share-approver.nix
    ./audiobookshelf.nix
    ./register.nix
  ];

  services.postgresql = {
    enable = true;
    package = pkgs.postgresql_16;

    ensureDatabases = [
      "mautrix-discord"
    ];

    ensureUsers = [
      { name = "mautrix-discord"; ensureDBOwnership = true; }
    ];

    authentication = pkgs.lib.mkForce ''
      local   all             all                                     trust
      host    all             all             127.0.0.1/32            trust
      host    all             all             ::1/128                 trust
    '';

    settings = {
      log_checkpoints = false;
      log_min_messages = "error";
    };
  };

  services.nginx = {
    enable = true;
    clientMaxBodySize = "10G";
    recommendedProxySettings = true;

    commonHttpConfig = ''
      proxy_headers_hash_max_size 1024;
      proxy_headers_hash_bucket_size 128;
      add_header Strict-Transport-Security "max-age=63072000; includeSubDomains; preload" always;
    '';
  };
}
