{
  description = "Moonburst's NixOS flake config";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.05";
    nixpkgs-unstable.url = "github:nixos/nixpkgs/nixos-unstable";
    nur.url = "github:nix-community/NUR";
    fluxer.url = "github:Hy4Ri/fluxer-flake";
    luffy.url = "github:DemonKingSwarn/luffy";
	chromexup.url = "github:crabdancing/chromexup-flake";

  tumblr-dms = {
    url = "github:beeper/tumblr-dms/13b71e464c7e172ffd8272fd47cf605402b89f5a";
    flake = false;
  };

    stylix = {
      url = "github:danth/stylix/release-26.05";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    home-manager = {
      url = "github:nix-community/home-manager/release-26.05";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    flake-parts.url = "github:hercules-ci/flake-parts";

    sops-nix.url = "github:Mic92/sops-nix";
    moon-numix.url = "github:moonburst/moon-numix-icons";
    night-diamond-moon = {
      url = "git+ssh://git@github.com/MoonBurst/Night-Diamond-Moon?ref=main";
      flake = false;
    };


    horizon = {
      url = "github:Fchat-Horizon/Horizon?ref=main";
    };

    sable = {
      url = "git+https://git.sable.moe/SableClient/sable-next?ref=refs/tags/latest";
      inputs.nixpkgs.follows = "nixpkgs-unstable";
    };

    dusklight = {
      url = "git+https://github.com/TwilitRealm/dusklight?submodules=1";
    };

    llm-agents.url = "github:numtide/llm-agents.nix";

    # Squadala! co-op launcher (self-updating release kit, builds from your own
    # .nup). The flake lives in the repo so every host can check the flake.
    # Only moonbeauty installs the package.
    squadala = {
      url = "path:./hosts/moonbeauty/squadala";
      inputs.nixpkgs.follows = "nixpkgs-unstable";
    };


  };

  outputs = { self, nixpkgs, flake-parts, ... } @ inputs:
    flake-parts.lib.mkFlake { inherit inputs; } ({ ... }: {
      systems = [ "x86_64-linux" ];
      flake = {
        nixosConfigurations = {

          moonbeauty = nixpkgs.lib.nixosSystem {
            specialArgs = { inherit inputs; };
            modules = [
              { nixpkgs.hostPlatform = "x86_64-linux"; }
              ./hosts/moonbeauty/default.nix
              { nixpkgs.overlays = [ inputs.nur.overlays.default ]; }
              inputs.home-manager.nixosModules.home-manager {
                home-manager.useGlobalPkgs = true;
                home-manager.useUserPackages = true;
                home-manager.backupFileExtension = "backup";
                home-manager.extraSpecialArgs = { inherit inputs; inherit (inputs) nixpkgs-unstable; };
                home-manager.users.moonburst = { pkgs, ... }: {
                  imports = [ ./hosts/moonbeauty/packages.nix ];
                  home.stateVersion = "26.05";
                };
              }
            ];
          };

          lunarchild = nixpkgs.lib.nixosSystem {
            specialArgs = { inherit inputs; };
            modules = [
              { nixpkgs.hostPlatform = "x86_64-linux"; }
              ./hosts/lunarchild/default.nix
              { nixpkgs.overlays = [ inputs.nur.overlays.default ]; }
              inputs.home-manager.nixosModules.home-manager {
                home-manager.useGlobalPkgs = true;
                home-manager.useUserPackages = true;
                home-manager.backupFileExtension = "backup";
                home-manager.extraSpecialArgs = { inherit inputs; inherit (inputs) nixpkgs-unstable; };
                home-manager.users.moonburst = { pkgs, ... }: {
                  home.stateVersion = "26.05";
                };
              }
            ];
          };

          childsol = nixpkgs.lib.nixosSystem {
            specialArgs = { inherit inputs; };
            modules = [
              { nixpkgs.hostPlatform = "x86_64-linux"; }
              ./hosts/childsol/default.nix
              { nixpkgs.overlays = [ inputs.nur.overlays.default ]; }
              inputs.home-manager.nixosModules.home-manager {
                home-manager.useGlobalPkgs = true;
                home-manager.useUserPackages = true;
                home-manager.backupFileExtension = "backup";
                home-manager.extraSpecialArgs = { inherit inputs; inherit (inputs) nixpkgs-unstable; };
                home-manager.users.moonburst = { pkgs, ... }: {
                  home.stateVersion = "26.05";
                };
              }
            ];
          };

        };
      };
    }
  );
}
