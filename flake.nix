{
  description = "Intel Arc Pro fan control and GPU tuning tools";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  outputs = { self, nixpkgs }:
    let
      system = "x86_64-linux";
      pkgs = import nixpkgs { inherit system; };
      package = pkgs.callPackage ./nix/package.nix { };
    in
    {
      packages.${system} = {
        default = package;
        intel-arc-pro-fan-control = package;
      };

      nixosModules.default = import ./nix/module.nix;
      nixosModules.intel-arc-pro-fan-control = self.nixosModules.default;

      checks.${system}.package = package;
    };
}
