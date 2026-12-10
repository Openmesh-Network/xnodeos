{
  description = "XnodeOS Modules";

  inputs = {
    nixpkgs.url = "https://channels.nixos.org/nixos-unstable/nixexprs.tar.xz";
    xnode-builders = {
      url = "github:Openmesh-Network/xnode-builders";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    disko = {
      url = "github:nix-community/disko/latest";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    xnode-manager = {
      url = "github:Openmesh-Network/xnode-manager/v2";
      inputs.xnode-builders.follows = "xnode-builders";
    };
    xnode-auth = {
      url = "github:Openmesh-Network/xnode-auth/v2";
      inputs.xnode-builders.follows = "xnode-builders";
    };
  };

  nixConfig = {
    extra-substituters = [
      "https://openmesh.cachix.org"
      "https://nix-community.cachix.org"
    ];
    extra-trusted-public-keys = [
      "openmesh.cachix.org-1:du4NDeMWxcX8T5GddfuD0s/Tosl3+6b+T2+CLKHgXvQ="
      "nix-community.cachix.org-1:mB9FSh9qf2dCimDSUo8Zy7bkq5CX+/rkCWyvRCYg3Fs="
    ];
  };

  outputs =
    inputs@{ self, nixpkgs, ... }:
    {
      nixosModules = {
        default = import ./nix/os.nix { inherit inputs; };
        app = import ./nix/app.nix { inherit inputs; };
        dns = ./nix/dns.nix;
        reverse-proxy = ./nix/reverse-proxy.nix;
      };

      checks = nixpkgs.lib.genAttrs [ "x86_64-linux" ] (
        system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
        in
        {
          xnodeos-install = import ./tests/xnodeos-install.nix {
            inherit inputs self pkgs system;
          };
        }
      );
    };
}
